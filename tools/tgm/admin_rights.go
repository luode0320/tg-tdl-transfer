package main

import (
	"fmt"
	"strings"

	"github.com/gotd/td/tg"
)

// AdminPreset 是管理员权限档位名称。
type AdminPreset string

const (
	// PresetReadonly 只读管理：能看后台数据，不改动内容与成员。
	PresetReadonly AdminPreset = "readonly"
	// PresetStandard 常规管理：可发帖、删帖、邀请、管理直播，不能封禁。
	// 说明：频道下不提供置顶消息权限位，纳入会整单 403，因此不进 standard 档。
	PresetStandard AdminPreset = "standard"
	// PresetFull 完整管理：授予 Telegram 可行的全部权限（含添加管理员、管理私信、动态、话题等）。
	PresetFull AdminPreset = "full"
)

// RightsField 描述一个可单独开关的权限项，用于命令行与界面回显。
type RightsField struct {
	Name  string
	Label string
	Set   func(*tg.ChatAdminRights, bool)
	Get   func(*tg.ChatAdminRights) bool
}

// rightsFields 是细粒度权限清单，顺序即界面展示顺序。
// 覆盖 tg.ChatAdminRights 的全部 16 个布尔字段，避免出现「勾了全部却还有几项是红的」。
// 说明：Other 是频道评论区的"管理消息 3/3"总开关；AddAdmins 对应界面上的「添加新的管理员」；
// ManageDirectMessages 对应「管理私信」；Post/Edit/DeleteStories 是频道动态（Stories）。
var rightsFields = []RightsField{
	{"change_info", "修改频道信息", func(r *tg.ChatAdminRights, v bool) { r.ChangeInfo = v }, func(r *tg.ChatAdminRights) bool { return r.ChangeInfo }},
	{"post_messages", "发布消息", func(r *tg.ChatAdminRights, v bool) { r.PostMessages = v }, func(r *tg.ChatAdminRights) bool { return r.PostMessages }},
	{"edit_messages", "编辑他人消息", func(r *tg.ChatAdminRights, v bool) { r.EditMessages = v }, func(r *tg.ChatAdminRights) bool { return r.EditMessages }},
	{"delete_messages", "删除消息", func(r *tg.ChatAdminRights, v bool) { r.DeleteMessages = v }, func(r *tg.ChatAdminRights) bool { return r.DeleteMessages }},
	{"ban_users", "封禁用户", func(r *tg.ChatAdminRights, v bool) { r.BanUsers = v }, func(r *tg.ChatAdminRights) bool { return r.BanUsers }},
	{"invite_users", "邀请用户", func(r *tg.ChatAdminRights, v bool) { r.InviteUsers = v }, func(r *tg.ChatAdminRights) bool { return r.InviteUsers }},
	{"pin_messages", "置顶消息", func(r *tg.ChatAdminRights, v bool) { r.PinMessages = v }, func(r *tg.ChatAdminRights) bool { return r.PinMessages }},
	{"add_admins", "添加管理员", func(r *tg.ChatAdminRights, v bool) { r.AddAdmins = v }, func(r *tg.ChatAdminRights) bool { return r.AddAdmins }},
	{"manage_call", "管理视频通话", func(r *tg.ChatAdminRights, v bool) { r.ManageCall = v }, func(r *tg.ChatAdminRights) bool { return r.ManageCall }},
	{"anonymous", "匿名发言", func(r *tg.ChatAdminRights, v bool) { r.Anonymous = v }, func(r *tg.ChatAdminRights) bool { return r.Anonymous }},
	{"manage_topics", "管理话题", func(r *tg.ChatAdminRights, v bool) { r.ManageTopics = v }, func(r *tg.ChatAdminRights) bool { return r.ManageTopics }},
	{"post_stories", "发布动态", func(r *tg.ChatAdminRights, v bool) { r.PostStories = v }, func(r *tg.ChatAdminRights) bool { return r.PostStories }},
	{"edit_stories", "编辑他人动态", func(r *tg.ChatAdminRights, v bool) { r.EditStories = v }, func(r *tg.ChatAdminRights) bool { return r.EditStories }},
	{"delete_stories", "删除动态", func(r *tg.ChatAdminRights, v bool) { r.DeleteStories = v }, func(r *tg.ChatAdminRights) bool { return r.DeleteStories }},
	{"manage_direct_messages", "管理私信", func(r *tg.ChatAdminRights, v bool) { r.ManageDirectMessages = v }, func(r *tg.ChatAdminRights) bool { return r.ManageDirectMessages }},
	{"manage_other", "管理评论区", func(r *tg.ChatAdminRights, v bool) { r.Other = v }, func(r *tg.ChatAdminRights) bool { return r.Other }},
}

// channelUnsupportedRights 是广播频道下不可授予、且会毒化整次请求的权限位。
//
// 实测（2026-12-06，同一频道 / 同一目标 / 同一登录态的对照实验）：
// 下发 16 项 → rpc error 403 RIGHT_FORBIDDEN；去掉这三项下发 13 项 → 成功。
// 频道后台本身也不提供这三项开关（匿名发言、管理话题是群组语义，置顶消息在频道里的
// 权限模型中被"管理消息"覆盖），因此频道场景下应默认不下发。
var channelUnsupportedRights = map[string]bool{
	"pin_messages":  true,
	"anonymous":     true,
	"manage_topics": true,
}

// ChannelGrantableNames 返回广播频道下可授予的权限项（16 项减去频道不支持的 3 项）。
func ChannelGrantableNames() []string {
	names := make([]string, 0, len(rightsFields))
	for _, f := range rightsFields {
		if channelUnsupportedRights[f.Name] {
			continue
		}
		names = append(names, f.Name)
	}
	return names
}

// AllRights 返回 ChatAdminRights 的全部 16 个权限位。
//
// 用途严格限定为"自身权限对照"（如频道创建者的权限上界）与测试基准；
// 不作为下发集合使用——直接下发会因频道不支持的位被整单拒绝。
func AllRights() *tg.ChatAdminRights {
	rights := &tg.ChatAdminRights{}
	for _, f := range rightsFields {
		f.Set(rights, true)
	}
	return rights
}

// FullRights 返回「完整管理」档位：频道可授予的全部 13 项。
//
// 这是 --preset full 与界面"全部勾选"的共同事实来源。频道场景下这 13 项即等效于全权：
// 被排除的 3 项在广播频道里要么不存在、要么无实际动作。
func FullRights() *tg.ChatAdminRights {
	rights := &tg.ChatAdminRights{}
	for _, f := range rightsFields {
		if channelUnsupportedRights[f.Name] {
			continue
		}
		f.Set(rights, true)
	}
	return rights
}

// PresetRights 返回指定档位对应的权限集合。
// 频道（broadcast）与群组（megagroup）可用权限不同，这里按频道语义给默认值。
func PresetRights(preset AdminPreset) (*tg.ChatAdminRights, error) {
	switch preset {
	case PresetReadonly, "":
		return &tg.ChatAdminRights{}, nil
	case PresetStandard:
		return &tg.ChatAdminRights{
			ChangeInfo:     true,
			PostMessages:   true,
			EditMessages:   true,
			DeleteMessages: true,
			InviteUsers:    true,
			ManageCall:     true,
		}, nil
	case PresetFull:
		// 1. full 档位 = Telegram 全部权限，直接复用 FullRights，避免手写清单漏字段。
		return FullRights(), nil
	default:
		return nil, fmt.Errorf("未知的权限档位：%s（可选：readonly / standard / full）", preset)
	}
}

// ApplyRightsOverrides 在预设基础上应用细粒度覆盖。
// spec 形如 "ban_users=true,delete_messages=false"。
func ApplyRightsOverrides(rights *tg.ChatAdminRights, spec string) error {
	spec = strings.TrimSpace(spec)
	if spec == "" {
		return nil
	}

	known := map[string]RightsField{}
	for _, f := range rightsFields {
		known[f.Name] = f
	}

	for _, pair := range strings.Split(spec, ",") {
		pair = strings.TrimSpace(pair)
		if pair == "" {
			continue
		}
		parts := strings.SplitN(pair, "=", 2)
		if len(parts) != 2 {
			return fmt.Errorf("权限覆盖项格式错误：%q，应为 name=true/false", pair)
		}
		name := strings.ToLower(strings.TrimSpace(parts[0]))
		valueText := strings.ToLower(strings.TrimSpace(parts[1]))

		field, ok := known[name]
		if !ok {
			return fmt.Errorf("未知权限项：%s。可用项：%s", name, strings.Join(rightsFieldNames(), ", "))
		}

		var value bool
		switch valueText {
		case "true", "1", "yes", "on":
			value = true
		case "false", "0", "no", "off":
			value = false
		default:
			return fmt.Errorf("权限 %s 的取值无效：%q，应为 true 或 false", name, parts[1])
		}
		field.Set(rights, value)
	}
	return nil
}

func rightsFieldNames() []string {
	names := make([]string, 0, len(rightsFields))
	for _, f := range rightsFields {
		names = append(names, f.Name)
	}
	return names
}

// DescribeRights 生成可读的权限描述，用于结果回显与日志。
func DescribeRights(rights *tg.ChatAdminRights) string {
	enabled := []string{}
	for _, f := range rightsFields {
		if f.Get(rights) {
			enabled = append(enabled, f.Label)
		}
	}
	if len(enabled) == 0 {
		return "无任何权限（仅可见）"
	}
	return strings.Join(enabled, "、")
}

// RightsToMap 转成便于 JSON 输出的键值表。
func RightsToMap(rights *tg.ChatAdminRights) map[string]bool {
	out := make(map[string]bool, len(rightsFields))
	for _, f := range rightsFields {
		out[f.Name] = f.Get(rights)
	}
	return out
}

// HasAnyRight 判断权限表里是否至少有一项为 true。
// 用于兜底：裁剪后一项不剩时，不应该真的调用 editAdmin（会给出一个没有任何权限的"管理员"）。
func HasAnyRight(rights *tg.ChatAdminRights) bool {
	for _, f := range rightsFields {
		if f.Get(rights) {
			return true
		}
	}
	return false
}

// IntersectGrantable 把「想要授予的权限」裁到「调用者自身拥有的权限」范围内。
//
// Telegram 规则：channels.editAdmin 不能授予调用者自己都没有的权限，否则整次调用直接
// 返回 RIGHT_FORBIDDEN（实测：当前账号在频道里缺少置顶消息/匿名发言/管理话题三项时，
// full 档位对这 10 个频道全部失败，而在自己是创建者的频道里同样的 full 档位全部成功）。
// 返回裁剪后的权限，以及因自身权限不足被放弃的字段名（按 rightsFields 顺序）。
func IntersectGrantable(target, self *tg.ChatAdminRights) (*tg.ChatAdminRights, []string) {
	granted := &tg.ChatAdminRights{}
	removed := make([]string, 0, len(rightsFields))
	for _, f := range rightsFields {
		if !f.Get(target) {
			continue
		}
		if f.Get(self) {
			f.Set(granted, true)
			continue
		}
		removed = append(removed, f.Name)
	}
	return granted, removed
}
