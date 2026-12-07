package main

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/gotd/td/tg"
)

// maxChannelBatch 是单次批量操作的频道数量上限，避免误输入（如粘贴整个聊天列表）导致长时间跑批。
const maxChannelBatch = 200

// maxDialogPages 是对话列表翻页上限。账号可能有上千个对话，但对"给已知频道设管理员"
// 这个场景，找到目标即可停止；上限只用于兜住"目标压根不在列表里"的情况。
const maxDialogPages = 20

// fetchAllChannels 拉取当前账号对话列表里的频道与群组，建立可用的 peer 索引。
//
// 为什么需要这一步：channels.editAdmin 要求 InputChannel 携带 access_hash，而用户手上
// 通常只有裸 ID（来自 GUI 聊天列表或客户端）。access_hash 无法凭空构造，只能从已有
// 对话/聊天缓存里取，messages.getDialogs 是唯一覆盖面最广的来源。
//
// wanted 非空时每页都会回调一次，返回 true 表示目标已找齐、无需继续翻页。这能把
// "给 3 个频道设管理员"从拉取全部对话（实测 7 页、多次触发限流）压缩到 1 页。
func fetchAllChannels(ctx context.Context, api *tg.Client, logf func(string, ...any), wanted func([]*tg.Channel) bool) ([]*tg.Channel, error) {
	var channels []*tg.Channel
	seen := map[int64]bool{}
	// 1. 记录已处理过的 dialog，用于发现"游标没前进"——服务端重复返回同一页时若继续翻，
	//    会白拉 100 页并反复触发 FLOOD_WAIT（实测一次耗时近 5 分钟）。
	seenDialogs := map[string]bool{}
	// 2. 用户 ID → access_hash，用于构造 InputPeerUser 翻页游标。
	userHashes := map[int64]int64{}
	// 3. 消息 ID → 日期。翻页游标必须带 offset_date：不同 peer 的消息 ID 空间互不相干，
	//    只传 (offset_peer, offset_id) 时服务端无法排序，会原样重放第一页。
	messageDates := map[int]int{}

	// 4. 分页参数：offset_date/offset_id 取上一页最后一条可定位 dialog 的 top message。
	offsetPeer := tg.InputPeerClass(&tg.InputPeerEmpty{})
	offsetID := 0
	offsetDate := 0

	for page := 0; page < maxDialogPages; page++ {
		var res tg.MessagesDialogsClass
		// 3. 分页过程同样可能被限流（账号近期操作频繁时尤其容易），单页被拒不应让整批放弃。
		if err := withFloodWaitRetry(ctx, 3, "读取对话列表", logf, func(ctx context.Context) error {
			r, err := api.MessagesGetDialogs(ctx, &tg.MessagesGetDialogsRequest{
				OffsetPeer: offsetPeer,
				OffsetID:   offsetID,
				OffsetDate: offsetDate,
				Limit:      100,
				Hash:       0,
			})
			if err == nil {
				res = r
			}
			return err
		}); err != nil {
			return channels, fmt.Errorf("读取对话列表失败：%w", explainTelegramError(err))
		}

		var dialogs []tg.DialogClass
		var chats []tg.ChatClass
		var users []tg.UserClass
		var messages []tg.MessageClass
		switch d := res.(type) {
		case *tg.MessagesDialogs:
			dialogs, chats, users, messages = d.Dialogs, d.Chats, d.Users, d.Messages
		case *tg.MessagesDialogsSlice:
			dialogs, chats, users, messages = d.Dialogs, d.Chats, d.Users, d.Messages
		case *tg.MessagesDialogsNotModified:
			// 4. 未修改说明服务端认为客户端缓存已是最新，本次拿不到新数据。
			return channels, nil
		default:
			return channels, fmt.Errorf("对话列表返回了非预期类型：%T", res)
		}

		// 5. 用户对象在 users 里（不在 chats 里），累积起来供翻页游标取 access_hash。
		for _, u := range users {
			if user, ok := u.(*tg.User); ok {
				userHashes[user.ID] = user.AccessHash
			}
		}
		// 6. top message 的日期，翻页时作为 offset_date。
		for _, m := range messages {
			switch msg := m.(type) {
			case *tg.Message:
				messageDates[msg.ID] = msg.Date
			case *tg.MessageService:
				messageDates[msg.ID] = msg.Date
			}
		}

		for _, c := range chats {
			ch, ok := c.(*tg.Channel)
			if !ok {
				continue
			}
			// 6. 同一频道可能出现在多页（置顶、移动位置），按 ID 去重。
			if seen[ch.ID] {
				continue
			}
			seen[ch.ID] = true
			channels = append(channels, ch)
		}

		if len(dialogs) == 0 {
			return channels, nil
		}

		// 6. 本页没有出现任何新的对话 → 游标未前进，继续翻只会重复拉同一批。
		freshInPage := 0
		for _, d := range dialogs {
			key := dialogKey(d)
			if key == "" || seenDialogs[key] {
				continue
			}
			seenDialogs[key] = true
			freshInPage++
		}
		if freshInPage == 0 {
			logf("对话列表游标未前进，已停止翻页（本页与前页重复）。")
			return channels, nil
		}

		// 7. 目标已找齐就不再翻页：这是把"设几个频道的管理员"从数分钟压到数秒的关键。
		if wanted != nil && wanted(channels) {
			logf("目标频道已在对话列表前 %d 页内找齐，停止翻页。", page+1)
			return channels, nil
		}

		nextPeer, nextID, nextDate := nextDialogCursor(dialogs, chats, userHashes, messageDates)
		if nextPeer == nil {
			// 8. 无法构造下一页游标时停止，宁可少拉也不死循环。
			logf("本页末尾 5 条对话都无法构造翻页游标，停止翻页（可能未拉全）。")
			return channels, nil
		}
		offsetPeer = nextPeer
		offsetID = nextID
		offsetDate = nextDate

		// 8. 翻页之间留一点间隔，降低连续请求被判定为刷接口的概率。
		select {
		case <-ctx.Done():
			return channels, ctx.Err()
		case <-time.After(300 * time.Millisecond):
		}
	}

	logf("对话列表已达到 %d 页上限，仅使用已拉取的结果。", maxDialogPages)
	return channels, nil
}

// dialogKey 用 peer 类型 + ID 唯一标识一个对话，用于判断翻页是否真的前进了。
func dialogKey(dialog tg.DialogClass) string {
	switch p := dialog.GetPeer().(type) {
	case *tg.PeerChannel:
		return fmt.Sprintf("c%d", p.ChannelID)
	case *tg.PeerChat:
		return fmt.Sprintf("g%d", p.ChatID)
	case *tg.PeerUser:
		return fmt.Sprintf("u%d", p.UserID)
	}
	return ""
}

// peerOfDialog 把 dialog 的 peer 转成带 access_hash 的 InputPeer，用于翻页游标。
//
// 关键点：InputPeerUser 必须带 AccessHash，否则服务端把它当成无效游标，原样重放第一页——
// 表现为「翻页永远拿到同一批对话」，后续对话全部拉不到。所以取不到 hash 时返回 nil，
// 由调用方回退到更靠前的 dialog，而不是硬发一个残缺游标。
func peerOfDialog(dialog tg.DialogClass, chats []tg.ChatClass, userHashes map[int64]int64) tg.InputPeerClass {
	peer := dialog.GetPeer()
	switch p := peer.(type) {
	case *tg.PeerChannel:
		for _, c := range chats {
			if ch, ok := c.(*tg.Channel); ok && ch.ID == p.ChannelID {
				return &tg.InputPeerChannel{ChannelID: ch.ID, AccessHash: ch.AccessHash}
			}
		}
		return nil
	case *tg.PeerChat:
		// 1. 普通群组不需要 access_hash，ID 本身即完整游标。
		return &tg.InputPeerChat{ChatID: p.ChatID}
	case *tg.PeerUser:
		hash, ok := userHashes[p.UserID]
		if !ok {
			return nil
		}
		return &tg.InputPeerUser{UserID: p.UserID, AccessHash: hash}
	}
	return nil
}

// nextDialogCursor 从本页末尾倒着找第一个能构造出合法游标的 dialog。
//
// 为什么倒着找：需要尽量贴近页尾，否则会重复拉取大量已处理对话；同时必须跳过那些
// 拿不到 access_hash 的（不在本页 chats 列表里的用户/频道）。
func nextDialogCursor(dialogs []tg.DialogClass, chats []tg.ChatClass, userHashes map[int64]int64, messageDates map[int]int) (tg.InputPeerClass, int, int) {
	lookback := len(dialogs) - 5
	if lookback < 0 {
		lookback = 0
	}
	for i := len(dialogs) - 1; i >= lookback; i-- {
		peer := peerOfDialog(dialogs[i], chats, userHashes)
		if peer == nil {
			continue
		}
		// 1. top_message 为 0（空对话）时游标仍可用：offset_peer 本身就能定位起点。
		topID := dialogs[i].GetTopMessage()
		return peer, topID, messageDates[topID]
	}
	return nil, 0, 0
}

// ChannelRef 是解析后的目标频道。
type ChannelRef struct {
	Input    *tg.InputChannel
	ID       int64
	Title    string
	Username string
	// Source 是用户原始输入，回显时用。
	Source string
}

// channelIndex 是频道解析索引，支持按 ID、username、标题三种方式查找。
type channelIndex struct {
	byID       map[int64]*tg.Channel
	byUsername map[string]*tg.Channel
	byTitle    map[string][]*tg.Channel
}

// buildChannelIndex 建立解析索引。
func buildChannelIndex(channels []*tg.Channel) *channelIndex {
	idx := &channelIndex{
		byID:       make(map[int64]*tg.Channel, len(channels)),
		byUsername: make(map[string]*tg.Channel, len(channels)),
		byTitle:    make(map[string][]*tg.Channel, len(channels)),
	}
	for _, ch := range channels {
		idx.byID[ch.ID] = ch
		if username, ok := ch.GetUsername(); ok && username != "" {
			idx.byUsername[strings.ToLower(username)] = ch
		}
		title := strings.TrimSpace(ch.GetTitle())
		if title != "" {
			idx.byTitle[title] = append(idx.byTitle[title], ch)
		}
	}
	return idx
}

// ParseChannelInput 提取频道标识，返回 kind（id / username / title）与规整后的值。
//
// 支持：裸数字 ID、客户端里带 -100 前缀的 ID、@username、t.me/xxx、https://t.me/xxx、频道标题。
func ParseChannelInput(raw string) (kind string, value string, err error) {
	text := strings.TrimSpace(raw)
	if text == "" {
		return "", "", fmt.Errorf("空的频道标识")
	}

	// 1. 去掉 URL 前缀，只取路径第一段；t.me/+hash 是邀请链接，无法用于定位已有频道。
	lower := strings.ToLower(text)
	looksLikeURL := false
	for _, prefix := range []string{"https://", "http://"} {
		if strings.HasPrefix(lower, prefix) {
			text = text[len(prefix):]
			lower = text
			looksLikeURL = true
			break
		}
	}
	if strings.HasPrefix(lower, "t.me/") || strings.HasPrefix(lower, "telegram.me/") {
		text = text[strings.Index(text, "/")+1:]
		text = strings.TrimPrefix(text, "/")
		if idx := strings.IndexAny(text, "/?#"); idx >= 0 {
			text = text[:idx]
		}
		looksLikeURL = true
	}
	if looksLikeURL && strings.HasPrefix(text, "+") {
		return "", "", fmt.Errorf("%q 是邀请链接，无法直接定位频道；请改用频道 ID 或 @用户名", raw)
	}

	text = strings.TrimPrefix(text, "@")
	text = strings.TrimSpace(text)
	if text == "" {
		return "", "", fmt.Errorf("无法从 %q 解析出频道标识", raw)
	}

	// 2. 数字 ID：兼容客户端显示的 -100 前缀写法（-1001234567890 → 1234567890）。
	numeric := text
	if strings.HasPrefix(numeric, "-") {
		numeric = strings.TrimPrefix(numeric, "-")
		numeric = strings.TrimPrefix(numeric, "100")
	}
	if numeric == "" {
		return "", "", fmt.Errorf("%q 不是有效的频道 ID", raw)
	}
	if _, err := strconv.ParseInt(numeric, 10, 64); err == nil {
		return "id", numeric, nil
	}

	// 3. 纯 ASCII 按 username 处理；含空格或中文则当作标题。
	isUsername := true
	for _, r := range text {
		if !(r == '_' || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')) {
			isUsername = false
			break
		}
	}
	if isUsername {
		return "username", text, nil
	}
	return "title", text, nil
}

// resolveChannel 把用户输入解析成可传给 channels.editAdmin 的 InputChannel。
func resolveChannel(ctx context.Context, api *tg.Client, idx *channelIndex, raw string) (*ChannelRef, error) {
	kind, value, err := ParseChannelInput(raw)
	if err != nil {
		return nil, err
	}

	switch kind {
	case "id":
		id, _ := strconv.ParseInt(value, 10, 64)
		ch, ok := idx.byID[id]
		if !ok {
			return nil, fmt.Errorf("频道 ID %s 不在当前账号的对话列表中（可能未加入，或 ID 写错）", value)
		}
		return channelRefOf(ch, raw), nil

	case "username":
		if ch, ok := idx.byUsername[strings.ToLower(value)]; ok {
			return channelRefOf(ch, raw), nil
		}
		// 1. 对话列表里没有时再走一次精确解析：账号可能是频道管理员但未加入对话列表。
		peer, err := api.ContactsResolveUsername(ctx, &tg.ContactsResolveUsernameRequest{Username: value})
		if err != nil {
			return nil, fmt.Errorf("解析 @%s 失败：%w", value, explainTelegramError(err))
		}
		for _, c := range peer.Chats {
			if ch, ok := c.(*tg.Channel); ok {
				return channelRefOf(ch, raw), nil
			}
		}
		return nil, fmt.Errorf("@%s 不是频道或群组", value)

	default:
		matches := idx.byTitle[value]
		if len(matches) == 0 {
			return nil, fmt.Errorf("找不到标题为「%s」的频道，请改用频道 ID 或 @用户名", value)
		}
		if len(matches) > 1 {
			// 2. 重名时列出现有候选，让用户改用 ID，避免"以为改对了"。
			ids := make([]string, 0, len(matches))
			for _, m := range matches {
				ids = append(ids, fmt.Sprintf("%d", m.ID))
			}
			return nil, fmt.Errorf("标题「%s」匹配到 %d 个频道，请改用 ID：%s", value, len(matches), strings.Join(ids, ", "))
		}
		return channelRefOf(matches[0], raw), nil
	}
}

// channelRefOf 把 tg.Channel 转成 ChannelRef。
func channelRefOf(ch *tg.Channel, source string) *ChannelRef {
	username, _ := ch.GetUsername()
	return &ChannelRef{
		Input:    &tg.InputChannel{ChannelID: ch.ID, AccessHash: ch.AccessHash},
		ID:       ch.ID,
		Title:    strings.TrimSpace(ch.GetTitle()),
		Username: username,
		Source:   source,
	}
}
