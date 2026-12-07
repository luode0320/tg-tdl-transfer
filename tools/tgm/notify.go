package main

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/gotd/td/telegram"
	"github.com/gotd/td/tg"
)

// NotifyOptions 描述新频道的通知（静音）设置。
type NotifyOptions struct {
	// Mute 为 true 时，把服务端通知设置改为"静音"，新消息不推送。
	Mute bool
	// Until 是静音到期时间；零值表示永久静音。
	// 注意 Telegram 的语义是 MuteUntil=2147483647（约 2038 年）才代表永久，0 反而表示"开启通知"。
	Until time.Time
}

// permanentMuteUntil 是 Telegram 表示"永久静音"的哨兵值。
const permanentMuteUntil = 2147483647

// applyNotifySettings 把频道加入服务端会话（置顶到对话列表）并按需要设置为静音。
// 仅设置服务端状态即可保证客户端同步，不依赖本机任何客户端配置。
func applyNotifySettings(ctx context.Context, client *telegram.Client, channel *tg.Channel, opts NotifyOptions) error {
	api := client.API()
	peer := &tg.InputPeerChannel{
		ChannelID:  channel.ID,
		AccessHash: channel.AccessHash,
	}

	// 1. 静音是"账号级服务端设置"，写入后所有客户端（手机、桌面、网页）同步生效，
	//    不依赖本机任何客户端配置，也不影响频道本身的可见性。
	settings := &tg.InputPeerNotifySettings{}
	settings.SetShowPreviews(true)
	settings.SetSilent(true)

	if opts.Mute {
		muteUntil := permanentMuteUntil
		if !opts.Until.IsZero() {
			muteUntil = int(opts.Until.Unix())
			if muteUntil <= int(time.Now().Unix()) {
				return fmt.Errorf("静音到期时间必须晚于当前时间")
			}
		}
		settings.SetMuteUntil(muteUntil)
	} else {
		// 2. 不静音也要显式写 0，否则服务端可能沿用"静音"的旧值。
		settings.SetMuteUntil(0)
	}

	_, err := api.AccountUpdateNotifySettings(ctx, &tg.AccountUpdateNotifySettingsRequest{
		Peer:     &tg.InputNotifyPeer{Peer: peer},
		Settings: *settings,
	})
	if err != nil {
		return fmt.Errorf("设置频道通知失败：%w", explainTelegramError(err))
	}
	return nil
}

// describeNotify 生成可读的通知设置描述，用于日志与结果回显。
func describeNotify(opts NotifyOptions) string {
	if !opts.Mute {
		return "正常提醒"
	}
	if opts.Until.IsZero() {
		return "已静音（永久）"
	}
	return fmt.Sprintf("已静音至 %s", opts.Until.Format("2006-01-02 15:04"))
}

// parseMuteUntil 解析命令行给出的静音到期时间。
// 支持 "forever"/"0"/"" 表示永久，或 RFC3339、2006-01-02、2006-01-02 15:04:05 三种时间格式。
func parseMuteUntil(text string) (time.Time, error) {
	text = strings.TrimSpace(text)
	if text == "" || text == "0" || strings.EqualFold(text, "forever") {
		return time.Time{}, nil
	}
	layouts := []string{
		time.RFC3339,
		"2006-01-02 15:04:05",
		"2006-01-02T15:04:05",
		"2006-01-02 15:04",
		"2006-01-02",
	}
	for _, layout := range layouts {
		if parsed, err := time.ParseInLocation(layout, text, time.Local); err == nil {
			return parsed, nil
		}
	}
	return time.Time{}, fmt.Errorf("无法解析静音到期时间：%q（支持 forever、2026-12-31、2026-12-31 23:59:59）", text)
}
