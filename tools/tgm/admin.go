package main

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/gotd/td/telegram"
	"github.com/gotd/td/tg"
)

// ResolvedUser 是解析后的目标用户。
type ResolvedUser struct {
	Input   *tg.InputUser
	ID      int64
	Display string
	Source  string
}

// AdminResult 记录单个用户的设置结果。
type AdminResult struct {
	Input   string          `json:"input"`
	UserID  int64           `json:"user_id,omitempty"`
	Name    string          `json:"name,omitempty"`
	Success bool            `json:"success"`
	Error   string          `json:"error,omitempty"`
	Rights  map[string]bool `json:"rights,omitempty"`
	// Downgraded 记录因当前账号自身权限不足、实际未能授予的权限项。
	Downgraded []string `json:"downgraded,omitempty"`
	// Skipped 表示目标本就满足本次授权要求，未发出任何写请求。
	Skipped bool `json:"skipped,omitempty"`
	// Added 是本次新增授予的权限项（按 rightsFields 顺序），Skipped 时为空。
	Added []string `json:"added,omitempty"`
}

// ParseUserInput 从一行文本中提取用户标识。
// 支持 @username、t.me/username、https://t.me/username、纯数字 ID。
func ParseUserInput(raw string) (kind string, value string, err error) {
	text := strings.TrimSpace(raw)
	if text == "" {
		return "", "", fmt.Errorf("空的用户标识")
	}

	// 1. 去掉 URL 前缀。
	lower := strings.ToLower(text)
	for _, prefix := range []string{"https://", "http://"} {
		if strings.HasPrefix(lower, prefix) {
			text = text[len(prefix):]
			lower = text
			break
		}
	}
	if strings.HasPrefix(lower, "t.me/") || strings.HasPrefix(lower, "telegram.me/") {
		text = text[strings.Index(text, "/")+1:]
		text = strings.TrimPrefix(text, "/")
		// 2. 链接可能带 ?start= 之类参数，只取路径第一段。
		if idx := strings.IndexAny(text, "/?#"); idx >= 0 {
			text = text[:idx]
		}
	}

	text = strings.TrimPrefix(text, "@")
	text = strings.TrimSpace(text)
	if text == "" {
		return "", "", fmt.Errorf("无法从 %q 解析出用户标识", raw)
	}

	if _, err := strconv.ParseInt(text, 10, 64); err == nil {
		return "id", text, nil
	}

	// 3. username 只允许字母数字下划线。
	for _, r := range text {
		if !(r == '_' || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')) {
			return "", "", fmt.Errorf("%q 既不是合法用户名也不是数字 ID", raw)
		}
	}
	return "username", text, nil
}

// resolveUser 把用户标识解析成可传给 channels.editAdmin 的 InputUser。
func resolveUser(ctx context.Context, api *tg.Client, lookup map[string]*ResolvedUser, raw string) (*ResolvedUser, error) {
	kind, value, err := ParseUserInput(raw)
	if err != nil {
		return nil, err
	}

	// 1. 同名用户在一次任务内只解析一次，避免重复请求触发限流。
	cacheKey := kind + ":" + strings.ToLower(value)
	if cached, ok := lookup[cacheKey]; ok {
		return cached, nil
	}

	var resolved *ResolvedUser

	if kind == "id" {
		id, _ := strconv.ParseInt(value, 10, 64)
		// 2. 已知 ID 时可以通过 users.getUsers 拿到 access hash。
		users, err := api.UsersGetUsers(ctx, []tg.InputUserClass{&tg.InputUser{UserID: id}})
		if err != nil {
			return nil, fmt.Errorf("查询用户 ID %s 失败：%w", value, explainTelegramError(err))
		}
		for _, u := range users {
			if user, ok := u.(*tg.User); ok {
				resolved = &ResolvedUser{
					Input:   &tg.InputUser{UserID: user.ID, AccessHash: user.AccessHash},
					ID:      user.ID,
					Display: describeUser(user),
					Source:  raw,
				}
				break
			}
		}
		if resolved == nil {
			return nil, fmt.Errorf("用户 ID %s 不存在或当前账号无权查看", value)
		}
	} else {
		peer, err := api.ContactsResolveUsername(ctx, &tg.ContactsResolveUsernameRequest{Username: value})
		if err != nil {
			return nil, fmt.Errorf("解析用户名 @%s 失败：%w", value, explainTelegramError(err))
		}

		// 2. resolved.Peer 可能是 User/Channel/Chat，只有 User 才能设为管理员。
		targetID := int64(0)
		if userPeer, ok := peer.Peer.(*tg.PeerUser); ok {
			targetID = userPeer.UserID
		}

		var matched *tg.User
		for _, u := range peer.Users {
			user, ok := u.(*tg.User)
			if !ok {
				continue
			}
			if targetID == 0 || user.ID == targetID {
				matched = user
				break
			}
		}
		if matched == nil {
			return nil, fmt.Errorf("@%s 不是用户（可能是群组、频道或机器人），无法设为频道管理员", value)
		}

		resolved = &ResolvedUser{
			Input: &tg.InputUser{
				UserID:     matched.ID,
				AccessHash: matched.AccessHash,
			},
			ID:      matched.ID,
			Display: describeUser(matched),
			Source:  raw,
		}
	}

	lookup[cacheKey] = resolved
	return resolved, nil
}

// describeUser 生成用户的可读名称。
func describeUser(u *tg.User) string {
	name := strings.TrimSpace(u.FirstName + " " + u.LastName)
	if username, ok := u.GetUsername(); ok && username != "" {
		if name == "" {
			return "@" + username
		}
		return fmt.Sprintf("%s(@%s)", name, username)
	}
	if name == "" {
		return fmt.Sprintf("ID:%d", u.ID)
	}
	return name
}

// SetAdmins 批量把用户设为频道管理员，逐个返回结果而不因单个失败中断。
func SetAdmins(ctx context.Context, client *telegram.Client, channelID int64, channelHash int64, users []string, rights *tg.ChatAdminRights, rank string) ([]AdminResult, error) {
	target := &tg.InputChannel{ChannelID: channelID, AccessHash: channelHash}
	return SetAdminsTo(ctx, client, target, users, rights, rank, nil, nil)
}

// SetAdminsTo 是 SetAdmins 的底层实现。
//
// lookup 允许调用方跨频道复用同一份用户解析缓存：批量给 N 个频道设置同一批管理员时，
// 每个用户名只需向 Telegram 查询一次，否则 N 个频道会放大成 N 倍请求，极易触发 FLOOD_WAIT。
//
// logf 可为 nil；非 nil 时逐阶段输出进度，让外部（GUI 日志窗口）能分辨卡在哪个请求上。
func SetAdminsTo(ctx context.Context, client *telegram.Client, target *tg.InputChannel, users []string, rights *tg.ChatAdminRights, rank string, lookup map[string]*ResolvedUser, logf func(string, ...any)) ([]AdminResult, error) {
	api := client.API()
	if lookup == nil {
		lookup = map[string]*ResolvedUser{}
	}
	// 1. 现状快照先取：它决定"已具备权限就直接跳过"。必须在日志里留一行，
	//    否则一旦这一步卡住，外部只能看到授权前后都是空白，无从判断卡在哪个请求。
	var snapshot map[int64]tg.ChannelParticipantClass
	if logf != nil {
		logf("  正在读取频道 %d 的现有管理员表…", target.ChannelID)
	}

	results := make([]AdminResult, 0, len(users))

	// 1. 先整体去重，避免重复添加同一个人。
	seen := map[string]bool{}
	ordered := make([]string, 0, len(users))
	for _, u := range users {
		key := strings.ToLower(strings.TrimSpace(u))
		if key == "" || seen[key] {
			continue
		}
		seen[key] = true
		ordered = append(ordered, u)
	}

	// 2. 先用调用方要求的权限下发。被 RIGHT_FORBIDDEN 拒绝时，通常是因为当前账号自己也没有
	//    其中某项权限（Telegram 不允许授予自己没有的权限），此时按自身权限裁剪后重试一次。
	//    每个频道只探测一次：确定可授予范围后，同频道后续管理员直接复用裁剪结果。
	effective := rights
	downgraded := []string{}
	probedFallback := false
	fallbackUnavailable := false

	// 3. 管理员现状每个频道只查一次，逐个目标复用：已满足授权要求的目标直接跳过，
	//    批量重跑时不会因为对同一个人反复 editAdmin 而触发限流，也不会把对方
	//    自己后来改过的权限覆盖回旧模板。
	//
	//    快照在循环前就取：若等到"解析第一个用户名"之后再取，连接不可用时日志会停在
	//    「已定位：…」而看不到真正卡住的那一步。
	snapshot = fetchAdminSnapshot(ctx, api, target, logf)
	if logf != nil {
		logf("  现有管理员 %d 个，开始逐个处理目标", len(snapshot))
	}

	for _, raw := range ordered {
		result := AdminResult{Input: raw}
		resolved, err := resolveUser(ctx, api, lookup, raw)
		if err != nil {
			result.Error = err.Error()
			results = append(results, result)
			continue
		}

		result.UserID = resolved.ID
		result.Name = resolved.Display

		needRankOnly := false
		base := effective

		// 4. 已具备所需权限且头衔一致时，本次无需任何写操作。
		if participant, ok := snapshot[resolved.ID]; ok {
			existing, existingRank := participantRights(participant, rank)
			plan, decision, added := buildUpgradePlan(existing, existingRank, base, rank)
			if decision == grantDecisionNoop {
				result.Success = true
				result.Skipped = true
				result.Rights = RightsToMap(effective)
				results = append(results, result)
				continue
			}
			// 当前历史授权已覆盖本次要求、但演示档位不足时需要写一次；写失败则承认
			// 现状已满足要求，不把一个"其实已达标"的目标报成失败。
			needRankOnly = decision == grantDecisionRankOnly
			effective = plan
			result.Added = added
		}

		err = editAdminRights(ctx, api, target, resolved.Input, effective, rank)
		if err != nil && isRightForbiddenError(err) && !probedFallback && !fallbackUnavailable {
			probedFallback = true
			selfRights, selfErr := channelSelfRights(ctx, api, target)
			if selfErr != nil {
				fallbackUnavailable = true
			} else {
				granted, removed := IntersectGrantable(effective, selfRights)
				if len(removed) == 0 {
					// 自身权限足够，说明失败另有原因（例如对方已是同级管理员且 can_edit=false），
					// 不再重试，保留原始错误更利于排查。
					fallbackUnavailable = true
				} else if !HasAnyRight(granted) {
					// 一项都授不了：与其造出一个没有任何权限的"管理员"，不如保留原始报错。
					fallbackUnavailable = true
				} else {
					effective = granted
					downgraded = removed
					err = editAdminRights(ctx, api, target, resolved.Input, effective, rank)
				}
			}
		}
		// 5. 无论本目标成败，都从频道级基线重新规划，避免上一个目标按现状加出来的
		//    权限被后面的目标继承——随后才进来的新管理员不应该凭空多出权限。
		effective = base
		if err != nil {
			// 现状已覆盖本次要求、只差演示档位时，写失败不代表授权失败：目标本来就有权限。
			if needRankOnly {
				result.Success = true
				result.Skipped = true
				result.Rights = RightsToMap(effective)
				results = append(results, result)
				continue
			}
			result.Error = explainTelegramError(err).Error()
			results = append(results, result)
			continue
		}

		result.Success = true
		result.Rights = RightsToMap(effective)
		result.Downgraded = downgraded
		results = append(results, result)
	}

	return results, nil
}

// 授权计划的三态结果。
const (
	// grantDecisionWrite 需要写一次：有新增权限或头衔变化。
	grantDecisionWrite = 1 + iota
	// grantDecisionNoop 现状已满足全部要求，本次无需任何写请求。
	grantDecisionNoop
	// grantDecisionRankOnly 权限已全部覆盖，仅演示档位（Rank）需要提升；写失败可降级为跳过。
	grantDecisionRankOnly
)

// adminGrantLevel 是频道后台「管理员权限」下拉框对应的展示档位。
//
// Telegram 的演示档位是推导量：客户端按一定顺序检查这 7 个权限位，命中第一个即显示对应档位。
// 实测顺序（频道）：发布消息 → 编辑他人消息 → 删除消息 → 添加管理员 → 管理视频通话 →
// 管理频道信息 → 管理评论区（兜底）。因此 rank=full 却缺「添加管理员」时，客户端只会显示
// 「发布消息」，用户会以为权限没设全。把演示档位纳入比较，才能让界面状态与勾选一致。
type adminGrantLevel struct {
	// Label 是频道后台显示的档位名称。
	Label string
	// Higher 表示该档位高于目标档位，无需再提升。
	Higher func(*tg.ChatAdminRights) bool
	// Ensure 补齐目标档位所需的权限位。
	Ensure func(*tg.ChatAdminRights)
}

// channelGrantLevels 按从高到低排列，与频道后台下拉框的档位一一对应。
var channelGrantLevels = []adminGrantLevel{
	{
		Label:  "完整管理",
		Higher: func(r *tg.ChatAdminRights) bool { return r.Other },
		Ensure: func(r *tg.ChatAdminRights) { r.Other = true },
	},
	{
		Label:  "管理频道信息",
		Higher: func(r *tg.ChatAdminRights) bool { return r.ChangeInfo },
		Ensure: func(r *tg.ChatAdminRights) { r.ChangeInfo = true },
	},
	{
		Label:  "管理视频通话",
		Higher: func(r *tg.ChatAdminRights) bool { return r.ManageCall },
		Ensure: func(r *tg.ChatAdminRights) { r.ManageCall = true },
	},
	{
		Label:  "添加管理员",
		Higher: func(r *tg.ChatAdminRights) bool { return r.AddAdmins },
		Ensure: func(r *tg.ChatAdminRights) { r.AddAdmins = true },
	},
	{
		Label:  "删除消息",
		Higher: func(r *tg.ChatAdminRights) bool { return r.DeleteMessages },
		Ensure: func(r *tg.ChatAdminRights) { r.DeleteMessages = true },
	},
	{
		Label:  "编辑他人消息",
		Higher: func(r *tg.ChatAdminRights) bool { return r.EditMessages },
		Ensure: func(r *tg.ChatAdminRights) { r.EditMessages = true },
	},
	{
		Label:  "发布消息",
		Higher: func(r *tg.ChatAdminRights) bool { return r.PostMessages },
		Ensure: func(r *tg.ChatAdminRights) { r.PostMessages = true },
	},
}

// LevelOf 返回权限表在频道后台对应的展示档位；一项都没有时返回「自定义」。
func LevelOf(rights *tg.ChatAdminRights) string {
	for _, level := range channelGrantLevels {
		if level.Higher(rights) {
			return level.Label
		}
	}
	return "自定义"
}

// channelGrantLevelByName 按名称查档位。
func channelGrantLevelByName(label string) (adminGrantLevel, bool) {
	if label == "" {
		return adminGrantLevel{}, false
	}
	for _, level := range channelGrantLevels {
		if level.Label == label {
			return level, true
		}
	}
	return adminGrantLevel{}, false
}

// rightsOfLevel 返回某个档位下拉框本身会打开的权限位（集合语义，便于判子集）。
func rightsOfLevel(level adminGrantLevel) map[string]bool {
	bits := map[string]bool{}
	if level.Ensure == nil {
		return bits
	}
	probe := &tg.ChatAdminRights{}
	level.Ensure(probe)
	for _, f := range rightsFields {
		if f.Get(probe) {
			bits[f.Name] = true
		}
	}
	return bits
}

// buildUpgradePlan 依据目标当前状态，算出本次实际需要下发的权限集合。
//
// 返回：应下发的权限（在目标权限基础上只增不减）、三态决策、本次新增授予的权限名。
// 只增不减是关键——目标自己后来调的权限与本次要求无关，不能被模板覆盖回去。
// existingRank 是目标当前的头衔（Rank 是 ChannelParticipantAdmin 的字段，不在权限表里）。
func buildUpgradePlan(existing *tg.ChatAdminRights, existingRank string, rights *tg.ChatAdminRights, rank string) (*tg.ChatAdminRights, int, []string) {
	plan := &tg.ChatAdminRights{}
	// added 记录「本次要求比现状多出」的权限：档位比较只看这组，
	// 目标自带的额外权限不应让写判定提前成立。
	added := make([]string, 0, len(rightsFields))
	for _, f := range rightsFields {
		want := f.Get(existing) || f.Get(rights)
		f.Set(plan, want)
		if f.Get(rights) && !f.Get(existing) {
			added = append(added, f.Name)
		}
	}

	if len(added) > 0 {
		// 若多出来的权限全部落在目标档位的「档位位」上，说明只是档位没提上来，
		// 属于可降级为「已达标」的情形：写失败时不应报成授权失败。
		if level, ok := channelGrantLevelByName(strings.TrimSpace(rank)); ok && level.Ensure != nil {
			levelBits := rightsOfLevel(level)
			onlyLevelBits := true
			for _, name := range added {
				if !levelBits[name] {
					onlyLevelBits = false
					break
				}
			}
			if onlyLevelBits {
				return plan, grantDecisionRankOnly, added
			}
		}
		return plan, grantDecisionWrite, added
	}

	// 权限已覆盖，只剩演示档位：补齐档位所需位后，档位仍以权限为准。
	level := strings.TrimSpace(rank)
	if level == "" {
		// 未指定头衔时，档位取自权限本身，无需为此单独写一次。
		return nil, grantDecisionNoop, nil
	}
	for _, candidate := range channelGrantLevels {
		if candidate.Label != level || candidate.Ensure == nil {
			continue
		}
		candidate.Ensure(plan)
		rankAdded := make([]string, 0, len(rightsFields))
		for _, f := range rightsFields {
			if f.Get(plan) && !f.Get(existing) {
				rankAdded = append(rankAdded, f.Name)
			}
		}
		if len(rankAdded) > 0 {
			return plan, grantDecisionRankOnly, rankAdded
		}
		// 权限确实一项不缺，只有头衔文字不同：同一档位下无需为此再写一次。
		return nil, grantDecisionNoop, nil
	}
	return nil, grantDecisionNoop, nil
}

// participantRights 把管理员参与者还原成权限表；创建者没有权限上界，按全权限处理。
//
// rankHint 用于兼容早期版本：那时把界面档位文字（如「完整管理」）当管理员头衔写进了
// Rank 字段，这类历史头衔不应参与「头衔是否一致」的比较，否则每次重跑都会误判为需更新。
func participantRights(p tg.ChannelParticipantClass, rankHint string) (*tg.ChatAdminRights, string) {
	rights := &tg.ChatAdminRights{}
	rank := ""
	switch v := p.(type) {
	case *tg.ChannelParticipantCreator:
		rights = AllRights()
	case *tg.ChannelParticipantAdmin:
		rights = &v.AdminRights
		rank = v.Rank
	}
	for _, level := range channelGrantLevels {
		if rank == level.Label && strings.TrimSpace(rankHint) != level.Label {
			rank = ""
			break
		}
	}
	return rights, rank
}

// adminPrecheckTimeout 是单次"读管理员现状"的超时。
//
// 取 30 秒的理由：正常频道（管理员少于 200 个）这个请求在 1 秒内返回；超过 30 秒仍未回包，
// 说明连接虽然没断但已经不可用，继续等只会把整轮任务拖成"卡死"。超时后按"预检失败"处理，
// 退化为直接下发，不会丢数据。
const adminPrecheckTimeout = 30 * time.Second

// fetchAdminSnapshot 读取频道当前管理员表，键为用户 ID。
//
// 读失败不阻断主流程：返回空表意味着每个目标都会走正常下发路径，行为与未做预检时一致。
//
// 注意：这一步必须带独立超时。MTProto 的请求在连接存活但服务端不回包时不会自行失败，
// 会一直等到整个任务的 ctx 到期（默认 300 秒），表现就是"卡住不动"且日志一行不动。
func fetchAdminSnapshot(ctx context.Context, api *tg.Client, target *tg.InputChannel, logf func(string, ...any)) map[int64]tg.ChannelParticipantClass {
	snapshot := map[int64]tg.ChannelParticipantClass{}
	callCtx, cancel := context.WithTimeout(ctx, adminPrecheckTimeout)
	defer cancel()
	res, err := api.ChannelsGetParticipants(callCtx, &tg.ChannelsGetParticipantsRequest{
		Channel: target,
		Filter:  &tg.ChannelParticipantsAdmins{},
		Offset:  0,
		Limit:   200,
	})
	if err != nil {
		if logf != nil {
			logf("预检管理员现状失败（不影响后续设置）：%v", explainTelegramError(err))
		}
		return snapshot
	}
	// 2. channels.getParticipants 只返回管理员；创建者走 ChannelParticipantCreator
	//    不在同一次响应里，漏收会让"已是创建者"的目标白白多跑一次写请求。
	for _, p := range res.(*tg.ChannelsChannelParticipants).Participants {
		switch v := p.(type) {
		case *tg.ChannelParticipantAdmin:
			snapshot[v.UserID] = p
		case *tg.ChannelParticipantCreator:
			snapshot[v.UserID] = p
		}
	}
	return snapshot
}

// editAdminRights 是 channels.editAdmin 的薄封装，保持两处调用点的参数一致。
func editAdminRights(ctx context.Context, api *tg.Client, target *tg.InputChannel, user tg.InputUserClass, rights *tg.ChatAdminRights, rank string) error {
	_, err := api.ChannelsEditAdmin(ctx, &tg.ChannelsEditAdminRequest{
		Channel:     target,
		UserID:      user,
		AdminRights: *rights,
		Rank:        rank,
	})
	return err
}

// channelSelfRights 查询当前账号在某频道里的自身管理员权限。
//
// Telegram 允许频道创建者授予任何权限，因此创建者直接返回全权限；
// 普通管理员只能授予自己拥有的那部分，返回其真实权限表。
func channelSelfRights(ctx context.Context, api *tg.Client, channel *tg.InputChannel) (*tg.ChatAdminRights, error) {
	res, err := api.ChannelsGetParticipant(ctx, &tg.ChannelsGetParticipantRequest{
		Channel:     channel,
		Participant: &tg.InputPeerSelf{},
	})
	if err != nil {
		return nil, err
	}
	switch p := res.Participant.(type) {
	case *tg.ChannelParticipantCreator:
		// 创建者没有权限上界，用全部 16 位表示，避免裁剪时误伤群组语义的权限项。
		return AllRights(), nil
	case *tg.ChannelParticipantAdmin:
		rights := p.AdminRights
		return &rights, nil
	default:
		return &tg.ChatAdminRights{}, nil
	}
}

// isRightForbiddenError 判断是否为"权限不足"类拒绝，只有这类错误值得按自身权限裁剪重试。
func isRightForbiddenError(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "RIGHT_FORBIDDEN") || strings.Contains(msg, "CHAT_ADMIN_REQUIRED")
}

// explainTelegramError 把常见 MTProto 错误翻译成可操作的中文提示。
func explainTelegramError(err error) error {
	if err == nil {
		return nil
	}
	msg := err.Error()

	// 1. FLOOD_WAIT 带具体秒数，直接告诉用户要等多久，避免盲目重试。
	if secs, ok := parseFloodWait(msg); ok {
		return fmt.Errorf("被 Telegram 限流，需等待 %d 秒后重试（原始错误：%s）", secs, msg)
	}

	hints := []struct {
		keyword string
		hint    string
	}{
		{"USER_NOT_MUTUAL_CONTACT", "对方不是你的联系人，Telegram 限制把陌生人设为管理员，请先互加好友或在客户端中操作"},
		{"RIGHT_FORBIDDEN", "Telegram 拒绝该操作：当前账号缺少其中某项权限（如置顶消息、匿名发言、管理话题），或试图授予自己没有的权限"},
		{"CHAT_ADMIN_REQUIRED", "当前账号不是该频道管理员，无权设置管理员"},
		{"CHAT_CREATOR_REQUIRED", "只有频道创建者才能执行此操作"},
		{"USER_PRIVACY_RESTRICTED", "对方隐私设置不允许被添加为管理员"},
		{"USERNAME_NOT_OCCUPIED", "用户名不存在"},
		{"USERNAME_INVALID", "用户名格式不合法"},
		{"USERNAME_PURCHASE_AVAILABLE", "该用户名需要付费购买"},
		{"CHANNELS_TOO_MUCH", "账号已加入过多频道，无法再创建"},
		{"CHAT_TOO_BIG", "频道规模过大，该操作受限"},
		{"PHONE_NUMBER_BANNED", "该账号已被 Telegram 封禁"},
		{"AUTH_KEY_UNREGISTERED", "会话已失效，请重新扫码登录"},
		{"SESSION_REVOKED", "会话已被撤销，请重新扫码登录"},
		{"PEER_ID_INVALID", "目标用户或频道无效"},
		{"USER_ID_INVALID", "用户 ID 无效，可能不存在或未与当前账号建立过联系"},
		{"BOT_METHOD_INVALID", "该操作不能对机器人账号执行"},
	}
	for _, h := range hints {
		if strings.Contains(msg, h.keyword) {
			return fmt.Errorf("%s（原始错误：%s）", h.hint, msg)
		}
	}
	return err
}

// parseFloodWait 从 FLOOD_WAIT (N) 或 FLOOD_WAIT_N 中解析等待秒数。
func parseFloodWait(msg string) (int, bool) {
	// 形如 "FLOOD_WAIT (3)" 或 "FLOOD_WAIT_3"。
	idx := strings.Index(msg, "FLOOD_WAIT")
	if idx < 0 {
		return 0, false
	}
	rest := msg[idx+len("FLOOD_WAIT"):]
	start := -1
	end := -1
	for i, r := range rest {
		if r >= '0' && r <= '9' {
			if start < 0 {
				start = i
			}
			end = i + 1
		} else if start >= 0 {
			break
		}
	}
	if start < 0 {
		return 0, true
	}
	secs, err := strconv.Atoi(rest[start:end])
	if err != nil {
		return 0, true
	}
	return secs, true
}

// withFloodWaitRetry 在遇到 FLOOD_WAIT 时自动等待并重试，最多重试 maxRetries 次。
// Telegram 对创建频道与设置管理员都有严格频率限制，自动退避比让用户手动重试更可靠。
func withFloodWaitRetry(ctx context.Context, maxRetries int, label string, logf func(string, ...any), fn func(context.Context) error) error {
	var lastErr error
	for attempt := 0; attempt <= maxRetries; attempt++ {
		lastErr = fn(ctx)
		if lastErr == nil {
			return nil
		}
		secs, isFlood := parseFloodWait(lastErr.Error())
		if !isFlood {
			return lastErr
		}
		if attempt == maxRetries {
			break
		}
		// 1. 多等 1 秒容错，避免卡在边界上再次被拒。
		wait := time.Duration(secs+1) * time.Second
		if wait > 5*time.Minute {
			return fmt.Errorf("%s：Telegram 要求等待 %d 秒，超过自动重试上限，请稍后手动重试（%w）", label, secs, lastErr)
		}
		logf("%s 触发限流，等待 %d 秒后重试（第 %d/%d 次）…", label, secs+1, attempt+1, maxRetries)
		select {
		case <-ctx.Done():
			return fmt.Errorf("%s：等待限流期间被中断（%w）", label, ctx.Err())
		case <-time.After(wait):
		}
	}
	return lastErr
}
