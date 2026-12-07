package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/gotd/td/telegram"
	"github.com/gotd/td/tg"
)

// addAdminsOutput 是批量设管理员的结构化结果。
type addAdminsOutput struct {
	DryRun   bool                 `json:"dry_run,omitempty"`
	Count    int                  `json:"count"`
	Admins   []string             `json:"admins"`
	Rights   map[string]bool      `json:"rights,omitempty"`
	Rank     string               `json:"rank,omitempty"`
	Channels []channelAdminResult `json:"channels"`
	Error    string               `json:"error,omitempty"`
}

// channelAdminResult 是单个频道的授权结果。
type channelAdminResult struct {
	Input        string        `json:"input"`
	Kind         string        `json:"kind,omitempty"`
	Resolved     string        `json:"resolved,omitempty"`
	ChannelID    int64         `json:"channel_id,omitempty"`
	Title        string        `json:"title,omitempty"`
	Username     string        `json:"username,omitempty"`
	Admins       []AdminResult `json:"admins,omitempty"`
	SuccessCount int           `json:"success_count,omitempty"`
	// SkippedCount 是本就已具备所需权限、本次未发出写请求的目标数。
	SkippedCount int `json:"skipped_count,omitempty"`
	// Downgraded 是本频道因当前账号自身权限不足而未能授予的权限项。
	Downgraded []string `json:"downgraded,omitempty"`
	Error      string   `json:"error,omitempty"`
}

// runAddAdmins 实现 tgm channel addadmins：给一批已存在的频道批量设置管理员。
func runAddAdmins(args []string) int {
	fs := flag.NewFlagSet("channel addadmins", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)

	var (
		channels     = fs.String("channels", "", "频道列表，逗号或换行分隔；支持 ID、@用户名、t.me 链接、频道标题")
		channelsFile = fs.String("channels-file", "", "频道列表文件，每行一个（与 --channels 合并）")
		admins       = fs.String("admins", "", "管理员列表，逗号分隔")
		preset       = fs.String("preset", string(PresetFull), "权限预设")
		rights       = fs.String("rights", "", "细粒度权限覆盖")
		rank         = fs.String("rank", "", "管理员头衔")

		sessionPath = fs.String("session", "", "tdl 会话文件路径")
		namespace   = fs.String("ns", "default", "tdl 命名空间")
		proxyAddr   = fs.String("proxy", "", "代理地址")
		appID       = fs.Int("app-id", 0, "覆盖 api_id")
		appHash     = fs.String("app-hash", "", "覆盖 api_hash")
		timeoutSec  = fs.Int("timeout", 300, "整体超时秒数")
		jsonOutput  = fs.Bool("json", false, "JSON 输出")
		dryRun      = fs.Bool("dry-run", false, "只解析并校验，不实际设置")
	)

	if err := fs.Parse(args); err != nil {
		return 2
	}

	logf := makeLogger(*jsonOutput)

	// 1. 权限在联网前构造，参数错误不必浪费一次登录。
	adminRights, err := PresetRights(AdminPreset(*preset))
	if err != nil {
		fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		return 2
	}
	if err := ApplyRightsOverrides(adminRights, *rights); err != nil {
		fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		return 2
	}

	adminList := splitList(*admins)
	if len(adminList) == 0 {
		fmt.Fprintln(os.Stderr, "错误：--admins 必填（要添加的管理员，逗号分隔）")
		return 2
	}
	for _, raw := range adminList {
		if _, _, err := ParseUserInput(raw); err != nil {
			fmt.Fprintf(os.Stderr, "错误：管理员 %q 格式无效：%v\n", raw, err)
			return 2
		}
	}

	// 2. 频道列表来自命令行与文件两处，合并后去重，保留用户输入顺序。
	channelInputs, err := collectChannelInputs(*channels, *channelsFile)
	if err != nil {
		fmt.Fprintf(os.Stderr, "错误：%v\n", err)
		return 2
	}
	if len(channelInputs) == 0 {
		fmt.Fprintln(os.Stderr, "错误：没有指定频道，请用 --channels 或 --channels-file")
		return 2
	}
	if len(channelInputs) > maxChannelBatch {
		fmt.Fprintf(os.Stderr, "错误：单次最多处理 %d 个频道，当前 %d 个\n", maxChannelBatch, len(channelInputs))
		return 2
	}

	// 3. 逐个预校验标识格式，格式错误（如邀请链接）不必等联网。
	for _, raw := range channelInputs {
		if _, _, err := ParseChannelInput(raw); err != nil {
			fmt.Fprintf(os.Stderr, "错误：频道 %q 无法识别：%v\n", raw, err)
			return 2
		}
	}

	logf("目标频道 %d 个：%s", len(channelInputs), strings.Join(channelInputs, ", "))
	logf("待设置管理员 %d 个：%s", len(adminList), strings.Join(adminList, ", "))
	logf("权限：%s", DescribeRights(adminRights))
	if *rank != "" {
		logf("头衔：%s", *rank)
	}

	output := addAdminsOutput{
		DryRun:   *dryRun,
		Count:    len(channelInputs),
		Admins:   adminList,
		Rights:   RightsToMap(adminRights),
		Rank:     *rank,
		Channels: []channelAdminResult{},
	}

	// 4. 试运行只做本地校验：不读会话、不联网。几百个频道秒级完成，也不会被限流或
	//    网络抖动干扰判断；真实的可定位性在正式运行时逐频道反馈。
	if *dryRun {
		for _, raw := range channelInputs {
			kind, value, _ := ParseChannelInput(raw)
			output.Channels = append(output.Channels, channelAdminResult{Input: raw, Kind: kind, Resolved: value})
		}
		return finishAddAdmins(output, nil, logf, *jsonOutput)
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

	sigCtx, stop := signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM)
	defer stop()

	opts := ClientOptions{AppID: *appID, AppHash: *appHash, Proxy: *proxyAddr}

	runErr := runWithClientLog(sigCtx, sess, opts, logf, func(ctx context.Context, client *telegram.Client) error {
		api := client.API()

		// 1. 只有出现「数字 ID」或「频道标题」时才需要对话列表：@用户名可以直接
		//    contacts.resolveUsername 拿到 access_hash，跳过全量拉取能显著降低限流风险。
		needDialogs := false
		for _, raw := range channelInputs {
			kind, _, _ := ParseChannelInput(raw)
			if kind != "username" {
				needDialogs = true
				break
			}
		}

		var allChannels []*tg.Channel
		if needDialogs {
			logf("正在读取对话列表以获取频道 access_hash…")
			fetched, err := fetchAllChannels(ctx, api, logf, buildWantedFunc(channelInputs))
			if err != nil {
				return err
			}
			allChannels = fetched
			logf("对话列表中检测到 %d 个频道/群组", len(allChannels))
		} else {
			logf("目标均为 @用户名，跳过对话列表拉取，直接解析。")
		}
		idx := buildChannelIndex(allChannels)

		// 2. 用户解析缓存跨频道复用：N 个频道 × M 个管理员，只解析 M 次。
		lookup := map[string]*ResolvedUser{}

		for i, raw := range channelInputs {
			if ctx.Err() != nil {
				return ctx.Err()
			}

			item := channelAdminResult{Input: raw}
			logf("")
			logf("── 第 %d/%d 个频道：%s ──", i+1, len(channelInputs), raw)

			ref, err := resolveChannel(ctx, api, idx, raw)
			if err != nil {
				item.Error = err.Error()
				logf("[失败] %s：%v", raw, err)
				output.Channels = append(output.Channels, item)
				continue
			}

			item.ChannelID = ref.ID
			item.Title = ref.Title
			item.Username = ref.Username
			logf("已定位：%s（ID %d）%s", ref.Title, ref.ID, usernameSuffix(ref.Username))

			var results []AdminResult
			err = withFloodWaitRetry(ctx, 3, "设置管理员", logf, func(ctx context.Context) error {
				r, err := SetAdminsTo(ctx, client, ref.Input, adminList, adminRights, *rank, lookup, logf)
				results = r
				return err
			})
			item.Admins = results

			successCount := 0
			skippedCount := 0
			downgraded := []string{}
			seenDowngraded := map[string]bool{}
			for _, r := range results {
				if r.Success {
					successCount++
					if r.Skipped {
						skippedCount++
						continue
					}
					logf("  [成功] %s（ID %d）", r.Name, r.UserID)
				} else {
					logf("  [失败] %s：%s", r.Input, r.Error)
				}
				// 2. 汇总本频道被下调的权限项：Telegram 只允许授予自己拥有的权限，
				//    当前账号权限不足时按可授予范围下发，必须让用户看见少了哪几项。
				for _, name := range r.Downgraded {
					if !seenDowngraded[name] {
						seenDowngraded[name] = true
						downgraded = append(downgraded, name)
					}
				}
			}
			item.SuccessCount = successCount
			item.SkippedCount = skippedCount
			item.Downgraded = downgraded
			if skippedCount > 0 {
				logf("  [跳过] 另有 %d 个目标已具备所需权限，未重复设置", skippedCount)
			}
			if len(downgraded) > 0 {
				logf("  [提示] 当前账号在此频道缺少 %s，已按可授予范围下发", strings.Join(downgraded, "、"))
			}

			if err != nil && len(results) == 0 {
				item.Error = err.Error()
				logf("[失败] %s：%v", raw, err)
			} else if successCount == 0 {
				item.Error = "全部管理员设置失败"
			}
			output.Channels = append(output.Channels, item)
		}

		return nil
	})

	if runErr != nil {
		output.Error = runErr.Error()
	}

	return finishAddAdmins(output, runErr, logf, *jsonOutput)
}

// finishAddAdmins 汇总结果并决定退出码。
func finishAddAdmins(output addAdminsOutput, runErr error, logf func(string, ...any), asJSON bool) int {
	okChannels := 0
	failedChannels := 0
	for _, c := range output.Channels {
		if c.Error == "" {
			okChannels++
		} else {
			failedChannels++
		}
	}

	logf("")
	if output.DryRun {
		logf("试运行完成：本地校验通过 %d / 共 %d 个频道（未联网、未做任何修改）", okChannels, len(output.Channels))
	} else {
		logf("批量设管理员完成：频道成功 %d / 共 %d", okChannels, len(output.Channels))
	}
	for _, c := range output.Channels {
		name := c.Title
		if name == "" {
			name = c.Input
		}
		if c.Error == "" {
			if output.DryRun {
				logf("  [通过] %s（识别为 %s：%s）", name, describeChannelKind(c.Kind), c.Resolved)
				continue
			}
			detail := fmt.Sprintf("管理员成功 %d/%d", c.SuccessCount, len(c.Admins))
			if c.SkippedCount > 0 {
				detail = fmt.Sprintf("管理员成功 %d/%d（其中 %d 个已具备权限、跳过）", c.SuccessCount, len(c.Admins), c.SkippedCount)
			}
			logf("  [成功] %s（ID %d）%s", name, c.ChannelID, detail)
		} else {
			logf("  [失败] %s：%s", name, c.Error)
		}
	}

	if runErr != nil {
		if len(output.Channels) == 0 {
			fmt.Fprintf(os.Stderr, "错误：%v\n", runErr)
		} else {
			logf("过程中断：%v（已处理的频道结果仍然有效）", runErr)
		}
	}

	emitResult(output, asJSON)

	if runErr != nil || failedChannels > 0 {
		return 1
	}
	return 0
}

// collectChannelInputs 合并命令行与文件中的频道列表，去重并保留顺序。
func collectChannelInputs(inline string, filePath string) ([]string, error) {
	var merged []string

	// 1. 命令行里的列表允许逗号、分号、换行混用，方便直接粘贴。
	merged = append(merged, splitMultilineList(inline)...)

	if strings.TrimSpace(filePath) != "" {
		data, err := os.ReadFile(filePath)
		if err != nil {
			return nil, fmt.Errorf("读取频道列表文件失败：%w", err)
		}
		// 2. 去掉可能的 UTF-8 BOM，否则首行标识会带前缀导致解析失败。
		text := strings.TrimPrefix(string(data), "\ufeff")
		merged = append(merged, splitMultilineList(text)...)
	}

	seen := map[string]bool{}
	out := make([]string, 0, len(merged))
	for _, item := range merged {
		key := strings.ToLower(item)
		if key == "" || seen[key] {
			continue
		}
		seen[key] = true
		out = append(out, item)
	}
	return out, nil
}

// splitMultilineList 按逗号、分号、换行拆分列表。
func splitMultilineList(text string) []string {
	text = strings.TrimSpace(text)
	if text == "" {
		return nil
	}
	fields := strings.FieldsFunc(text, func(r rune) bool {
		return r == ',' || r == ';' || r == '，' || r == '；' || r == '\n' || r == '\r'
	})
	out := make([]string, 0, len(fields))
	for _, f := range fields {
		f = strings.TrimSpace(f)
		if f != "" {
			out = append(out, f)
		}
	}
	return out
}

func usernameSuffix(username string) string {
	if username == "" {
		return ""
	}
	return " @" + username
}

// describeChannelKind 把内部 kind 翻译成用户能看懂的说法，试运行回显时用。
func describeChannelKind(kind string) string {
	switch kind {
	case "id":
		return "频道 ID"
	case "username":
		return "@用户名"
	case "title":
		return "频道标题"
	default:
		return kind
	}
}

// buildWantedFunc 生成"目标是否已找齐"的判定函数，供对话列表翻页时提前停止。
//
// 只关心需要索引的两类输入：数字 ID 与频道标题。@用户名 走实时解析，不参与判定。
// 返回 nil 表示无需提前停止（没有需要索引的目标）。
func buildWantedFunc(inputs []string) func([]*tg.Channel) bool {
	needIDs := map[int64]bool{}
	needTitles := map[string]bool{}
	for _, raw := range inputs {
		kind, value, err := ParseChannelInput(raw)
		if err != nil {
			continue
		}
		switch kind {
		case "id":
			if id, err := strconv.ParseInt(value, 10, 64); err == nil {
				needIDs[id] = true
			}
		case "title":
			needTitles[strings.ToLower(strings.TrimSpace(value))] = true
		}
	}
	if len(needIDs) == 0 && len(needTitles) == 0 {
		return nil
	}

	return func(collected []*tg.Channel) bool {
		for id := range needIDs {
			found := false
			for _, ch := range collected {
				if ch.ID == id {
					found = true
					break
				}
			}
			if !found {
				return false
			}
		}
		for title := range needTitles {
			found := false
			for _, ch := range collected {
				if strings.ToLower(strings.TrimSpace(ch.GetTitle())) == title {
					found = true
					break
				}
			}
			if !found {
				return false
			}
		}
		return true
	}
}

// makeLogger 统一 json 模式下的日志走向：JSON 输出到 stdout 时必须保持纯净，日志走 stderr。
func makeLogger(jsonOutput bool) func(string, ...any) {
	return func(format string, a ...any) {
		if !jsonOutput {
			fmt.Printf(format+"\n", a...)
			return
		}
		fmt.Fprintf(os.Stderr, format+"\n", a...)
	}
}
