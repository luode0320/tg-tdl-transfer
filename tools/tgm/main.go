package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/gotd/td/telegram"
	"github.com/gotd/td/tg"
)

const version = "1.0.0"

func main() {
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(2)
	}

	command := os.Args[1]
	switch command {
	case "channel", "ch":
		os.Exit(runChannelCommand(os.Args[2:]))
	case "version", "-v", "--version":
		fmt.Printf("tgm %s\n", version)
	case "help", "-h", "--help":
		printUsage()
	default:
		fmt.Fprintf(os.Stderr, "未知命令：%s\n\n", command)
		printUsage()
		os.Exit(2)
	}
}

func printUsage() {
	fmt.Print(`tgm - Telegram 频道管理工具（复用 tdl 登录态）

用法：
  tgm channel create --title <标题> [--admins <用户列表>] [选项]
  tgm channel addadmins --channels <频道列表> --admins <用户列表> [选项]
  tgm channel resolve --channels <频道列表> [选项]

子命令：
  channel create        创建频道并批量设置管理员
  channel addadmins     给一批已存在的频道批量添加管理员（别名 setadmins）
  channel resolve       只读解析频道标识（链接/@用户名/ID）→ ID、标题、用户名，不修改任何设置

resolve 选项：
  --channels <列表>       待解析标识，逗号或换行分隔；支持数字 ID、@用户名、t.me 链接
  --json                  以 JSON 输出（供 GUI 调用）

addadmins 选项：
  --channels <列表>       目标频道，逗号或换行分隔；支持数字 ID、@用户名、t.me 链接、频道标题
  --channels-file <路径>  频道列表文件，每行一个（与 --channels 合并，自动去重）
  --admins <列表>         要添加的管理员（必填），逗号分隔
  --preset <档位>         权限预设：readonly / standard / full（默认 full）
  --rights <覆盖项>       细粒度权限，如 ban_users=false,anonymous=true
  --rank <文本>           管理员头衔
  --dry-run               只联网解析频道、校验权限，不实际授权

创建选项：
  --title <文本>          频道标题（必填）；末段为数字区间时批量创建，
                          如「小说保存 13-15」→ 小说保存13/14/15，
                          逗号可写多个，「小说 1-2,备份」→ 小说1/小说2/备份
  --about <文本>          频道简介
  --public                创建公开频道（需同时给 --username）
  --username <名称>       公开频道的用户名，不带 @
  --admins <列表>         管理员，逗号分隔，支持 @user、t.me/user、数字 ID
  --preset <档位>         权限预设：readonly / standard / full（默认 full）
  --rights <覆盖项>       细粒度权限，如 ban_users=false,anonymous=true
  --rank <文本>           管理员头衔，如「运营」
  --invite-ttl <秒>       邀请链接有效期，0 表示永久（默认 0）
  --mute                  创建后把频道设为静音（不再推送新消息）
  --mute-until <时间>     静音到期时间，默认永久；如 2026-12-31 23:59:59

通用选项：
  --session <路径>        指定 tdl 会话文件，默认自动探测
  --ns <命名空间>         tdl 命名空间，默认 default
  --proxy <地址>          代理，如 socks5://127.0.0.1:7890
  --app-id <数字>         覆盖 Telegram api_id
  --app-hash <字符串>     覆盖 Telegram api_hash
  --timeout <秒>          整体超时，默认 180
  --json                  以 JSON 输出结果（供程序调用）
  --dry-run               只校验与解析，不实际创建

示例：
  tgm channel create --title "备用频道" --admins "@alice,t.me/bob,123456789"
  tgm channel create --title "公开站" --public --username mystation --admins "@alice" --preset standard
  tgm channel create --title "小说保存" --admins "@alice" --mute
  tgm channel create --title "小说保存 13-15" --admins "@alice" --mute
  tgm channel addadmins --channels "小说保存13,小说保存14,@mychannel" --admins "@alice"
  tgm channel addadmins --channels-file channels.txt --admins "@alice" --preset standard --dry-run
  tgm channel resolve --channels "https://t.me/huanshexiaoshuo" --json
`)
}

func runChannelCommand(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "缺少 channel 子命令，例如：tgm channel create ...")
		return 2
	}

	switch args[0] {
	case "create":
		return runCreate(args[1:])
	case "addadmins", "setadmins":
		return runAddAdmins(args[1:])
	case "resolve":
		return runChannelResolve(args[1:])
	default:
		fmt.Fprintf(os.Stderr, "未知 channel 子命令：%s\n", args[0])
		return 2
	}
}

func runCreate(args []string) int {
	fs := flag.NewFlagSet("channel create", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)

	var (
		title    = fs.String("title", "", "频道标题")
		about    = fs.String("about", "", "频道简介")
		public   = fs.Bool("public", false, "创建公开频道")
		username = fs.String("username", "", "公开频道用户名")
		admins   = fs.String("admins", "", "管理员列表，逗号分隔")
		preset   = fs.String("preset", string(PresetFull), "权限预设")
		rights   = fs.String("rights", "", "细粒度权限覆盖")
		rank     = fs.String("rank", "", "管理员头衔")

		mute      = fs.Bool("mute", false, "创建后把频道设为静音")
		muteUntil = fs.String("mute-until", "", "静音到期时间，默认永久")

		// 批量连续创建容易触发 FLOOD_WAIT，默认每个频道之间留 3 秒间隔。
		intervalSec = fs.Int("interval", 3, "批量创建时两个频道之间的间隔秒数，0 表示不等待")

		sessionPath = fs.String("session", "", "tdl 会话文件路径")
		namespace   = fs.String("ns", "default", "tdl 命名空间")
		proxyAddr   = fs.String("proxy", "", "代理地址")
		appID       = fs.Int("app-id", 0, "覆盖 api_id")
		appHash     = fs.String("app-hash", "", "覆盖 api_hash")
		timeoutSec  = fs.Int("timeout", 180, "整体超时秒数")
		jsonOutput  = fs.Bool("json", false, "JSON 输出")
		dryRun      = fs.Bool("dry-run", false, "只校验不执行")
	)

	if err := fs.Parse(args); err != nil {
		return 2
	}

	logf := func(format string, a ...any) {
		if !*jsonOutput {
			fmt.Printf(format+"\n", a...)
		} else {
			fmt.Fprintf(os.Stderr, format+"\n", a...)
		}
	}

	if strings.TrimSpace(*title) == "" {
		fmt.Fprintln(os.Stderr, "错误：--title 必填")
		return 2
	}
	if *public && strings.TrimSpace(*username) == "" {
		fmt.Fprintln(os.Stderr, "错误：--public 需要同时提供 --username")
		return 2
	}

	// 1. 先构造权限，参数错误在联网前就暴露，避免浪费一次登录。
	adminRights, err := PresetRights(AdminPreset(*preset))
	if err != nil {
		fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		return 2
	}
	if err := ApplyRightsOverrides(adminRights, *rights); err != nil {
		fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		return 2
	}

	// 2. 标题可能是批量写法（「小说保存 13-15」），展开后再逐个创建。
	//    展开在联网前完成，区间写错（如 15-13）不会留下任何半成品。
	expansion, err := ExpandChannelTitles(*title)
	if err != nil {
		fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		return 2
	}
	titles := expansion.Titles
	batch := len(titles) > 1

	// 2.1 批量之间要插入间隔，整体超时按间隔总数补足预算，避免间隔吃掉真正的创建时间。
	if batch && *timeoutSec > 0 && *intervalSec > 0 {
		*timeoutSec += (len(titles) - 1) * *intervalSec
	}

	adminList := splitList(*admins)

	// 3. 预校验所有用户标识格式，格式错误不必等联网才发现。
	for _, raw := range adminList {
		if _, _, err := ParseUserInput(raw); err != nil {
			fmt.Fprintf(os.Stderr, "错误：管理员 %q 格式无效：%v\n", raw, err)
			return 2
		}
	}

	// 4. 静音到期时间同样在联网前解析，避免频道建好才发现参数写错。
	notifyOpts := NotifyOptions{Mute: *mute}
	if *mute && strings.TrimSpace(*muteUntil) != "" {
		until, err := parseMuteUntil(*muteUntil)
		if err != nil {
			fmt.Fprintf(os.Stderr, "错误：%v\n", err)
			return 2
		}
		notifyOpts.Until = until
	}

	logf("权限：%s", DescribeRights(adminRights))
	logf("通知：%s", describeNotify(notifyOpts))
	if batch {
		logf("批量创建 %d 个频道：%s", len(titles), strings.Join(titles, ", "))
	}
	if len(adminList) > 0 {
		logf("待设置管理员 %d 个：%s", len(adminList), strings.Join(adminList, ", "))
	}

	if *dryRun {
		result := map[string]any{
			"dry_run":  true,
			"title":    *title,
			"titles":   titles,
			"count":    len(titles),
			"public":   *public,
			"admins":   adminList,
			"rights":   RightsToMap(adminRights),
			"mute":     notifyOpts.Mute,
			"notify":   describeNotify(notifyOpts),
			"interval": *intervalSec,
		}
		emitResult(result, *jsonOutput)
		logf("dry-run：参数校验通过，未实际执行。")
		return 0
	}

	// 5. 读取 tdl 会话。
	logf("正在读取 tdl 登录会话…")
	sess, usedPath, notes, err := LoadTdlSession(*sessionPath, *namespace, true)
	if err != nil {
		fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		return 1
	}
	for _, n := range notes {
		logf("%s", n)
	}
	logf("已加载会话：%s（DC %d）", usedPath, sess.DCID)

	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(*timeoutSec)*time.Second)
	defer cancel()

	// 4. 支持 Ctrl+C 中断，已创建的资源不会回滚，结果会如实输出。
	sigCtx, stop := signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM)
	defer stop()

	opts := ClientOptions{
		AppID:   *appID,
		AppHash: *appHash,
		Proxy:   *proxyAddr,
	}

	output := createOutput{
		Title:    *title,
		Public:   *public,
		Count:    len(titles),
		Channels: []channelResult{},
	}

	err = runWithClient(sigCtx, sess, opts, func(ctx context.Context, client *telegram.Client) error {
		// 1. 批量时逐个创建：某个标题失败不影响后面的频道，最后统一汇总。
		for i, titleText := range titles {
			if ctx.Err() != nil {
				// 2. 用户中断或整体超时后不再继续，已创建的部分照常输出。
				return ctx.Err()
			}

			if batch {
				logf("── 第 %d/%d 个：%s ──", i+1, len(titles), titleText)
			}

			item := createOneChannel(ctx, client, titleText, createContext{
				About:      *about,
				Public:     *public,
				Username:   *username,
				Admins:     adminList,
				Rights:     adminRights,
				Rank:       *rank,
				Notify:     notifyOpts,
				Index:      i,
				Total:      len(titles),
				JSONOutput: *jsonOutput,
			})
			output.Channels = append(output.Channels, item)

			// 3. 单频道模式保持旧行为：创建的频道信息直接落在顶层字段上。
			if !batch {
				output.ChannelID = item.ChannelID
				output.InviteLink = item.InviteLink
				output.Username = item.Username
				output.Title = item.Title
				output.Muted = item.Muted
				output.Notify = item.Notify
				output.NotifyError = item.NotifyError
				output.Admins = item.Admins
			}

			if item.Error != "" && item.ChannelID == 0 {
				// 4. 单频道模式沿用旧语义：创建本身失败即整体失败。
				//    批量模式继续尝试后续标题，避免一个重名错误拖垮整批。
				if !batch {
					return fmt.Errorf("%s", item.Error)
				}
			}

			// 5. 批量时逐个创建，频道之间留出间隔；等待期间保持 Ctrl+C 可中断。
			if batch && i < len(titles)-1 {
				if !waitBetweenChannels(ctx, *intervalSec, logf) {
					return ctx.Err()
				}
			}
		}
		return nil
	})

	if batch {
		return finishBatch(output, err, logf, *jsonOutput)
	}

	if err != nil {
		output.Error = err.Error()
		if output.ChannelID != 0 {
			// 5. 频道已建好但后续步骤失败时，把已有信息一并输出，便于用户直接使用。
			logf("频道已创建但后续步骤失败（ID %d，链接 %s）：%v", output.ChannelID, output.InviteLink, err)
		} else {
			fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		}
		emitResult(output, *jsonOutput)
		return 1
	}

	emitResult(output, *jsonOutput)
	return 0
}

// waitBetweenChannels 在两个频道之间等待指定秒数，返回 false 表示等待期间被中断。
// 批量连续建频道容易触发 FLOOD_WAIT，默认留 3 秒间隔；seconds <= 0 时直接返回。
func waitBetweenChannels(ctx context.Context, seconds int, logf func(string, ...any)) bool {
	if seconds <= 0 {
		return true
	}
	logf("等待 %d 秒后创建下一个…", seconds)
	timer := time.NewTimer(time.Duration(seconds) * time.Second)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

// createContext 是单次创建的入参集合，避免 createOneChannel 参数过多。
type createContext struct {
	About      string
	Public     bool
	Username   string
	Admins     []string
	Rights     *tg.ChatAdminRights
	Rank       string
	Notify     NotifyOptions
	Index      int
	Total      int
	JSONOutput bool
}

// createOneChannel 创建一个频道并完成静音、授权，返回结构化结果。
// 任何步骤失败都写进返回值的 Error 字段，不向上抛异常——批量场景要的是“继续下一个”。
func createOneChannel(ctx context.Context, client *telegram.Client, title string, in createContext) channelResult {
	logf := func(format string, a ...any) {
		if !in.JSONOutput {
			fmt.Printf(format+"\n", a...)
		} else {
			fmt.Fprintf(os.Stderr, format+"\n", a...)
		}
	}

	item := channelResult{
		Title:  title,
		Admins: []AdminResult{},
		Muted:  in.Notify.Mute,
		Notify: describeNotify(in.Notify),
	}

	// 1. 公开频道要求每个频道有唯一用户名；批量时无人能满足，直接拒绝而不是建一半。
	if in.Public && in.Total > 1 {
		item.Error = "批量创建不支持公开频道（每个频道需要唯一用户名）"
		logf("[失败] %s：%s", title, item.Error)
		return item
	}

	logf("正在创建频道：%s", title)
	var created *CreatedChannel
	// 2. 创建频道受 Telegram 频率限制，遇到 FLOOD_WAIT 自动退避重试。
	err := withFloodWaitRetry(ctx, 3, "创建频道", logf, func(ctx context.Context) error {
		c, err := createChannel(ctx, client, CreateChannelOptions{
			Title:    title,
			About:    in.About,
			Public:   in.Public,
			Username: in.Username,
		})
		created = c
		return err
	})

	// 3. 只要服务端已经把频道建出来了，就要把 ID 与链接交出去，不能因为后续步骤失败而丢弃。
	if created != nil {
		item.ChannelID = created.ID
		item.InviteLink = created.InviteLink
		item.Username = created.Username
		item.Title = created.Title
		// 批量时带上进度序号，GUI 日志里一眼能看出建到第几个、ID 是多少。
		if in.Total > 1 {
			logf("[%d/%d] 频道已创建：%s（ID %d）", in.Index+1, in.Total, created.Title, created.ID)
		} else {
			logf("频道已创建：%s（ID %d）", created.Title, created.ID)
		}
		if created.InviteLink != "" {
			logf("邀请链接：%s", created.InviteLink)
		}
	}
	if err != nil {
		item.Error = err.Error()
		logf("[失败] %s：%v", title, err)
		return item
	}

	// 4. 静音失败不阻断后续设管理员：频道已经建好，用户更需要拿到 ID 与链接。
	logf("正在设置通知（%s）…", item.Notify)
	if err := withFloodWaitRetry(ctx, 3, "设置通知", logf, func(ctx context.Context) error {
		channel := &tg.Channel{ID: created.ID, AccessHash: created.AccessHash}
		return applyNotifySettings(ctx, client, channel, in.Notify)
	}); err != nil {
		item.NotifyError = err.Error()
		logf("设置通知失败（不影响频道使用）：%v", err)
	} else {
		logf("通知已设置：%s", item.Notify)
	}

	if len(in.Admins) == 0 {
		logf("未指定管理员，跳过。")
		return item
	}

	logf("正在设置管理员…")
	var results []AdminResult
	// 5. 逐个设置管理员，单个失败不影响其余用户。
	err = withFloodWaitRetry(ctx, 3, "设置管理员", logf, func(ctx context.Context) error {
		r, err := SetAdmins(ctx, client, created.ID, created.AccessHash, in.Admins, in.Rights, in.Rank)
		results = r
		return err
	})
	item.Admins = results
	if err != nil && len(results) == 0 {
		item.Error = err.Error()
		logf("[失败] %s 设置管理员：%v", title, err)
		return item
	}

	successCount := 0
	skippedCount := 0
	for _, r := range results {
		if r.Success {
			successCount++
			if r.Skipped {
				skippedCount++
				continue
			}
			logf("  [成功] %s（ID %d，%s）", r.Name, r.UserID, r.Input)
		} else {
			logf("  [失败] %s：%s", r.Input, r.Error)
		}
	}
	if skippedCount > 0 {
		logf("管理员设置完成：成功 %d / 共 %d（其中 %d 个已具备权限、跳过）", successCount, len(results), skippedCount)
	} else {
		logf("管理员设置完成：成功 %d / 共 %d", successCount, len(results))
	}
	return item
}

// finishBatch 汇总批量结果并决定退出码。
func finishBatch(output createOutput, runErr error, logf func(string, ...any), asJSON bool) int {
	okCount := 0
	for _, c := range output.Channels {
		if c.ChannelID != 0 && c.Error == "" {
			okCount++
		}
	}

	logf("")
	logf("批量创建完成：成功 %d / 共 %d", okCount, len(output.Channels))
	for _, c := range output.Channels {
		switch {
		case c.ChannelID != 0 && c.Error == "":
			logf("  [成功] %s（ID %d）%s", c.Title, c.ChannelID, c.InviteLink)
		case c.ChannelID != 0:
			// 1. 频道建出来了但后续步骤失败，仍要把 ID 报出来，用户可以直接去客户端处理。
			logf("  [部分失败] %s（ID %d）：%s", c.Title, c.ChannelID, c.Error)
		default:
			logf("  [失败] %s：%s", c.Title, c.Error)
		}
	}

	// 2. 末尾把创建成功的频道 ID 单独汇总一遍，一行一个，便于整块复制到后续的批量操作里。
	if okCount > 0 {
		logf("创建成功的频道 ID（共 %d 个，一行一个）：", okCount)
		for _, c := range output.Channels {
			if c.ChannelID != 0 && c.Error == "" {
				logf("%d", c.ChannelID)
			}
		}
		// 3. 部分失败的频道 ID 同样有效，但不在上面的清单里，避免与「成功」口径混淆。
		partialCount := 0
		for _, c := range output.Channels {
			if c.ChannelID != 0 && c.Error != "" {
				partialCount++
			}
		}
		if partialCount > 0 {
			logf("另有 %d 个频道已创建但后续步骤失败，ID 见上方 [部分失败] 行。", partialCount)
		}
	}

	if runErr != nil {
		output.Error = runErr.Error()
		if okCount == 0 {
			fmt.Fprintf(os.Stderr, "错误：%v\n", runErr)
		} else {
			logf("批量过程中被中断：%v（已创建的 %d 个频道仍然有效）", runErr, okCount)
		}
	}

	emitResult(output, asJSON)
	if okCount == len(output.Channels) && runErr == nil {
		return 0
	}
	return 1
}

// createOutput 是面向调用方的结构化结果。
type createOutput struct {
	Title       string          `json:"title"`
	ChannelID   int64           `json:"channel_id,omitempty"`
	InviteLink  string          `json:"invite_link,omitempty"`
	Username    string          `json:"username,omitempty"`
	Public      bool            `json:"public"`
	Muted       bool            `json:"muted"`
	Notify      string          `json:"notify,omitempty"`
	NotifyError string          `json:"notify_error,omitempty"`
	Admins      []AdminResult   `json:"admins"`
	Count       int             `json:"count,omitempty"`
	Channels    []channelResult `json:"channels,omitempty"`
	Error       string          `json:"error,omitempty"`
}

// channelResult 是批量场景下单个频道的结果。
type channelResult struct {
	Title       string        `json:"title"`
	ChannelID   int64         `json:"channel_id,omitempty"`
	InviteLink  string        `json:"invite_link,omitempty"`
	Username    string        `json:"username,omitempty"`
	Muted       bool          `json:"muted"`
	Notify      string        `json:"notify,omitempty"`
	NotifyError string        `json:"notify_error,omitempty"`
	Admins      []AdminResult `json:"admins,omitempty"`
	Error       string        `json:"error,omitempty"`
}

func emitResult(v any, asJSON bool) {
	if !asJSON {
		return
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	_ = enc.Encode(v)
}

func splitList(text string) []string {
	text = strings.TrimSpace(text)
	if text == "" {
		return nil
	}
	parts := strings.Split(text, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}
