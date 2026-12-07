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

// resolveOutput 是频道在线解析的结构化结果。
type resolveOutput struct {
	Channels []resolveResult `json:"channels"`
	Error    string          `json:"error,omitempty"`
}

// resolveResult 是单个频道标识解析后的信息。
type resolveResult struct {
	Input     string `json:"input"`
	Kind      string `json:"kind,omitempty"`
	ChannelID int64  `json:"channel_id,omitempty"`
	Title     string `json:"title,omitempty"`
	Username  string `json:"username,omitempty"`
	Type      string `json:"type,omitempty"`
	Error     string `json:"error,omitempty"`
}

// runChannelResolve 实现 tgm channel resolve：只做只读解析，不修改任何频道设置。
//
// 用途：GUI 的「链接检索」需要把 t.me 链接 / @用户名 换成频道 ID，写入本地聊天列表。
// 这里只调用 channels.getChannels 与 contacts.resolveUsername，全程不发出任何写请求。
func runChannelResolve(args []string) int {
	fs := flag.NewFlagSet("channel resolve", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)

	var (
		channelInput = fs.String("channels", "", "频道标识列表，逗号或换行分隔；支持 ID、@用户名、t.me 链接")

		sessionPath = fs.String("session", "", "tdl 会话文件路径")
		namespace   = fs.String("ns", "default", "tdl 命名空间")
		proxyAddr   = fs.String("proxy", "", "代理地址")
		appID       = fs.Int("app-id", 0, "覆盖 api_id")
		appHash     = fs.String("app-hash", "", "覆盖 api_hash")
		timeoutSec  = fs.Int("timeout", 60, "整体超时秒数")
		jsonOutput  = fs.Bool("json", false, "JSON 输出")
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

	inputs := splitList(*channelInput)
	if len(inputs) == 0 {
		fmt.Fprintln(os.Stderr, "错误：--channels 必填")
		return 2
	}

	// 1. 格式错误在联网前就暴露，避免为一次明显无效的输入建立连接。
	for _, raw := range inputs {
		if _, _, err := ParseChannelInput(raw); err != nil {
			fmt.Fprintf(os.Stderr, "错误：频道 %q 格式无效：%v\n", raw, err)
			return 2
		}
	}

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
	output := resolveOutput{Channels: []resolveResult{}}

	runErr := runWithClientLog(sigCtx, sess, opts, logf, func(ctx context.Context, client *telegram.Client) error {
		api := client.API()
		for _, raw := range inputs {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			logf("正在解析：%s", raw)
			output.Channels = append(output.Channels, resolveOne(ctx, api, raw, logf))
		}
		return nil
	})

	failed := 0
	for _, r := range output.Channels {
		if r.Error != "" {
			failed++
			logf("[失败] %s：%s", r.Input, r.Error)
			continue
		}
		suffix := ""
		if r.Username != "" {
			suffix = " @" + r.Username
		}
		logf("[成功] %s（ID %d，%s）%s", r.Title, r.ChannelID, r.Type, suffix)
	}

	if runErr != nil {
		output.Error = runErr.Error()
		fmt.Fprintf(os.Stderr, "错误：%v\n", runErr)
	}
	emitResult(output, *jsonOutput)

	if runErr != nil || failed > 0 {
		return 1
	}
	return 0
}

// resolveOne 解析单个频道标识：只读，不写任何频道设置。
func resolveOne(ctx context.Context, api *tg.Client, raw string, logf func(string, ...any)) resolveResult {
	item := resolveResult{Input: raw}
	kind, value, err := ParseChannelInput(raw)
	if err != nil {
		item.Error = err.Error()
		return item
	}
	item.Kind = kind

	switch kind {
	case "id":
		// 1. 裸 ID 拿不到 access_hash，必须走 channels.getChannels：tdl 存下的就是这种裸 ID。
		numeric, err := normalizeChannelID(value)
		if err != nil {
			item.Error = err.Error()
			return item
		}
		ch, err := getChannelByID(ctx, api, numeric)
		if err != nil {
			item.Error = err.Error()
			return item
		}
		fillResolveResult(&item, ch)
		return item

	case "username":
		var peer *tg.ContactsResolvedPeer
		err := withFloodWaitRetry(ctx, 3, "解析用户名", logf, func(ctx context.Context) error {
			p, err := api.ContactsResolveUsername(ctx, &tg.ContactsResolveUsernameRequest{Username: value})
			peer = p
			return err
		})
		if err != nil {
			item.Error = fmt.Sprintf("解析 @%s 失败：%s", value, explainTelegramError(err).Error())
			return item
		}
		if peer == nil {
			item.Error = fmt.Sprintf("解析 @%s 没有返回结果", value)
			return item
		}
		for _, c := range peer.Chats {
			if ch, ok := c.(*tg.Channel); ok {
				fillResolveResult(&item, ch)
				return item
			}
		}
		item.Error = fmt.Sprintf("@%s 不是频道或群组（可能是用户或机器人）", value)
		return item

	default:
		item.Error = fmt.Sprintf("「%s」不是链接、@用户名 或 数字 ID，无法在线解析", value)
		return item
	}
}

// normalizeChannelID 把带 -100 前缀的客户端 ID 换成 Telegram 内部频道 ID。
func normalizeChannelID(value string) (int64, error) {
	text := strings.TrimPrefix(value, "-100")
	id, err := strconv.ParseInt(text, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("%q 不是有效的频道 ID", value)
	}
	return id, nil
}

// getChannelByID 用裸 ID 取回频道（含 access_hash）。
// 只调用只读的 channels.getChannels；ID 无效或账号不可见时如实返回错误。
func getChannelByID(ctx context.Context, api *tg.Client, id int64) (*tg.Channel, error) {
	var chats tg.ChatClassArray
	err := withFloodWaitRetry(ctx, 3, "按 ID 查询频道", func(string, ...any) {}, func(ctx context.Context) error {
		res, err := api.ChannelsGetChannels(ctx, []tg.InputChannelClass{&tg.InputChannel{ChannelID: id}})
		if err != nil {
			return err
		}
		chats = res.GetChats()
		return nil
	})
	if err != nil {
		return nil, fmt.Errorf("按 ID 查询频道 %d 失败：%s", id, explainTelegramError(err).Error())
	}
	for _, c := range chats {
		if ch, ok := c.(*tg.Channel); ok && ch.ID == id {
			return ch, nil
		}
	}
	return nil, fmt.Errorf("频道 ID %d 查询不到（可能 ID 写错，或当前账号无法看到该频道）", id)
}

// fillResolveResult 把 tg.Channel 的信息写进解析结果。
func fillResolveResult(item *resolveResult, ch *tg.Channel) {	item.ChannelID = ch.ID
	item.Title = strings.TrimSpace(ch.GetTitle())
	item.Username, _ = ch.GetUsername()
	// 1. 没有 username 的频道基本都是私密频道，标出来方便用户判断能否用链接定位。
	switch {
	case ch.Broadcast:
		item.Type = "channel"
	case ch.Megagroup:
		item.Type = "group"
	default:
		item.Type = "chat"
	}
}
