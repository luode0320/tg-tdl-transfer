package main

import (
	"reflect"
	"testing"

	"github.com/gotd/td/tg"
)

// TestFullRightsIsChannelGrantable 守住"full 档位 = 频道可授予的 13 项"这条约定。
// 历史缺陷：rightsFields 只列了 10 项，AddAdmins / ManageDirectMessages / Stories / Other
// 从未被置 true；另一个方向的缺陷是把 16 项全下发，频道下必被整单 403。
func TestFullRightsIsChannelGrantable(t *testing.T) {
	names := ChannelGrantableNames()
	if len(names) != 13 {
		t.Fatalf("频道可授予权限项 = %d，期望 13：%v", len(names), names)
	}
	for _, bad := range []string{"pin_messages", "anonymous", "manage_topics"} {
		if containsString(names, bad) {
			t.Errorf("频道可授予清单不应包含 %s", bad)
		}
	}

	// 1. FullRights 必须与 ChannelGrantableNames 逐项一致，且不含任何频道不支持的位。
	full := FullRights()
	for _, forbidden := range []string{"pin_messages", "anonymous", "manage_topics"} {
		for _, f := range rightsFields {
			if f.Name == forbidden && f.Get(full) {
				t.Errorf("FullRights 不应置 true：%s", forbidden)
			}
		}
	}
	enabled := 0
	for _, f := range rightsFields {
		if f.Get(full) {
			enabled++
			if !containsString(names, f.Name) {
				t.Errorf("FullRights 含非频道可授予权限：%s", f.Name)
			}
		}
	}
	if enabled != 13 {
		t.Errorf("FullRights 置 true 的项 = %d，期望 13", enabled)
	}

	// 2. AllRights 必须覆盖 ChatAdminRights 的全部布尔字段，否则对照/裁剪会漏项。
	all := AllRights()
	value := reflect.ValueOf(all).Elem()
	checked := 0
	for i := 0; i < value.NumField(); i++ {
		field := value.Type().Field(i)
		if field.Type.Kind() != reflect.Bool {
			continue
		}
		checked++
		if !value.Field(i).Bool() {
			t.Errorf("AllRights 未置 true 的权限字段：%s", field.Name)
		}
	}
	const want = 16
	if checked != want {
		t.Fatalf("ChatAdminRights 布尔字段数 = %d，期望 %d（若升级 gotd/td 需同步核对新字段）", checked, want)
	}

	// 3. 每个布尔字段都应能在 rightsFields 里找到对应项，否则命令行与界面无法单独开关它。
	covered := map[string]bool{}
	for _, f := range rightsFields {
		covered[f.Name] = true
	}
	if len(rightsFields) != checked {
		t.Errorf("rightsFields 项数 = %d，与字段数 %d 不一致", len(rightsFields), checked)
	}
	if !covered["add_admins"] {
		t.Error("rightsFields 缺少 add_admins（界面「添加新的管理员」）")
	}
}

// TestPresetFullMatchesFullRights 确认 full 档位与全部权限完全一致。
func TestPresetFullMatchesFullRights(t *testing.T) {
	preset, err := PresetRights(PresetFull)
	if err != nil {
		t.Fatalf("PresetRights(full) 返回错误：%v", err)
	}
	if !reflect.DeepEqual(preset, FullRights()) {
		t.Fatalf("full 档位与 FullRights 不一致：\npreset=%+v\nfull=%+v", preset, FullRights())
	}
}

// TestPresetStandardIsSubset 确认 standard 档位不含封禁、添加管理员等敏感权限。
func TestPresetStandardIsSubset(t *testing.T) {
	rights, err := PresetRights(PresetStandard)
	if err != nil {
		t.Fatalf("PresetRights(standard) 返回错误：%v", err)
	}
	for _, name := range []string{"ban_users", "add_admins", "manage_direct_messages", "manage_other"} {
		for _, f := range rightsFields {
			if f.Name == name && f.Get(rights) {
				t.Errorf("standard 档位不应包含权限 %s", name)
			}
		}
	}
	if !rights.PostMessages || !rights.DeleteMessages {
		t.Error("standard 档位应包含发布消息与删除消息")
	}
}

// TestRightsOverridesRoundTrip 确认新增权限项能被 --rights 覆盖解析。
func TestRightsOverridesRoundTrip(t *testing.T) {
	rights := &tg.ChatAdminRights{}
	err := ApplyRightsOverrides(rights, "add_admins=true,manage_direct_messages=true,manage_other=1")
	if err != nil {
		t.Fatalf("解析覆盖项失败：%v", err)
	}
	result := RightsToMap(rights)
	for _, name := range []string{"add_admins", "manage_direct_messages", "manage_other"} {
		if !result[name] {
			t.Errorf("覆盖项 %s 未生效", name)
		}
	}

	if err := ApplyRightsOverrides(rights, "not_a_right=true"); err == nil {
		t.Error("未知权限项应返回错误")
	}
}

// TestDescribeRightsListsAll 确认 full 档位的描述覆盖 13 项、且不出现频道不支持的 3 项。
func TestDescribeRightsListsAll(t *testing.T) {
	text := DescribeRights(FullRights())
	for _, f := range rightsFields {
		supported := containsString(ChannelGrantableNames(), f.Name)
		if supported && !contains(text, f.Label) {
			t.Errorf("权限描述缺少：%s", f.Label)
		}
		if !supported && contains(text, f.Label) {
			t.Errorf("权限描述不应包含频道不支持的项：%s", f.Label)
		}
	}
}

// TestIntersectGrantable 守住「授予范围不能超过自己权限」这条 Telegram 规则。
// 历史缺陷：full 档位对自身缺权限的频道全部返回 RIGHT_FORBIDDEN，整批 20 个频道里
// 10 个管理员身份的频道全部失败（实测缺 pin_messages / anonymous / manage_topics）。
func TestIntersectGrantable(t *testing.T) {
	// 1. 目标 16 项全要，自身缺三项（复现实测的频道管理员情形）→ 裁掉三项。
	self := AllRights()
	self.PinMessages = false
	self.Anonymous = false
	self.ManageTopics = false

	granted, removed := IntersectGrantable(AllRights(), self)
	if len(removed) != 3 {
		t.Fatalf("应裁掉 3 项，实际 %d 项：%v", len(removed), removed)
	}
	for _, want := range []string{"pin_messages", "anonymous", "manage_topics"} {
		if !containsString(removed, want) {
			t.Errorf("裁剪清单缺少 %s：%v", want, removed)
		}
	}
	for _, f := range rightsFields {
		if f.Get(granted) && !f.Get(self) {
			t.Errorf("裁剪后仍包含自身没有的权限：%s", f.Name)
		}
	}

	// 1. 目标权限本来就比自己小时，不应凭空增加权限。
	target := &tg.ChatAdminRights{PostMessages: true}
	granted, removed = IntersectGrantable(target, &tg.ChatAdminRights{})
	if len(removed) != 1 || removed[0] != "post_messages" {
		t.Errorf("自身无权限时应裁掉 post_messages，实际：%v", removed)
	}
	if granted.PostMessages {
		t.Error("裁剪结果不应包含自身没有的 post_messages")
	}

	// 3. 自身权限上界（创建者）时一项都不裁。
	granted, removed = IntersectGrantable(AllRights(), AllRights())
	if len(removed) != 0 {
		t.Errorf("自身全权限时不应裁剪，实际：%v", removed)
	}
	if !granted.AddAdmins || !granted.PinMessages {
		t.Error("自身全权限时应保留全部权限位")
	}
}

// TestHasAnyRight 守住"裁剪后一项不剩就不该重试"的兜底：否则会造出零权限管理员。
func TestHasAnyRight(t *testing.T) {
	if HasAnyRight(&tg.ChatAdminRights{}) {
		t.Error("空权限表应返回 false")
	}
	if !HasAnyRight(&tg.ChatAdminRights{PostMessages: true}) {
		t.Error("只要有任意权限项就应返回 true")
	}
}

func containsString(list []string, want string) bool {
	for _, item := range list {
		if item == want {
			return true
		}
	}
	return false
}

func contains(haystack, needle string) bool {
	return len(needle) > 0 && len(haystack) >= len(needle) && (func() bool {
		for i := 0; i+len(needle) <= len(haystack); i++ {
			if haystack[i:i+len(needle)] == needle {
				return true
			}
		}
		return false
	})()
}
