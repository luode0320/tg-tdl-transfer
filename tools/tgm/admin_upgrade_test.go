package main

import (
	"testing"

	"github.com/gotd/td/tg"
)

// rightsFrom 按权限名构造权限表，未列出的项为 false。
func rightsFrom(names ...string) *tg.ChatAdminRights {
	r := &tg.ChatAdminRights{}
	known := map[string]RightsField{}
	for _, f := range rightsFields {
		known[f.Name] = f
	}
	for _, n := range names {
		if f, ok := known[n]; ok {
			f.Set(r, true)
		}
	}
	return r
}

// grantableFullNames 返回频道可授予的全部权限名（13 项）。
func grantableFullNames() []string {
	return ChannelGrantableNames()
}

// TestBuildUpgradePlanSkipsSatisfied 守住「已有权限就跳过」：权限齐备且头衔一致时不得产生写请求。
func TestBuildUpgradePlanSkipsSatisfied(t *testing.T) {
	existing := rightsFrom(grantableFullNames()...)
	plan, decision, added := buildUpgradePlan(existing, "", FullRights(), "")
	if decision != grantDecisionNoop {
		t.Fatalf("权限已齐备应判定为跳过，实际 decision=%d plan=%+v", decision, plan)
	}
	if len(added) != 0 {
		t.Errorf("跳过时不应有新增权限：%v", added)
	}
}

// TestBuildUpgradePlanOnlyAdds 守住「只增不减」：目标自己保留的额外权限不能被模板抹掉。
func TestBuildUpgradePlanOnlyAdds(t *testing.T) {
	// 目标当前有「管理评论区」，本次要求里没有它，但必须以 OR 方式保留。
	existing := rightsFrom("post_messages", "manage_other")
	plan, decision, added := buildUpgradePlan(existing, "", rightsFrom("post_messages", "delete_messages"), "")
	if decision != grantDecisionWrite {
		t.Fatalf("缺少 delete_messages 应需要写一次，实际 decision=%d", decision)
	}
	if !plan.Other {
		t.Error("目标自带的 manage_other 不应被覆盖掉")
	}
	if !plan.PostMessages || !plan.DeleteMessages {
		t.Errorf("应同时保留原权限并补齐新权限，实际 %s", DescribeRights(plan))
	}
	if len(added) != 1 || added[0] != "delete_messages" {
		t.Errorf("新增权限只应包含 delete_messages，实际 %v", added)
	}
}

// TestBuildUpgradePlanRankUpgrade 验证档位升级路径：本次多出来的权限如果全是「档位位」，
// 说明只是演示档位没提上来，应当按 rankOnly 处理（写失败仍算已达标，不报授权失败）。
func TestBuildUpgradePlanRankUpgrade(t *testing.T) {
	// 现状：发布/编辑/删除消息 + 添加管理员 + 管理视频通话 + 管理频道信息，
	// 只差「管理评论区」，档位因此停在「管理频道信息」（频道后台的下拉框显示值）。
	existing := rightsFrom("post_messages", "edit_messages", "delete_messages", "add_admins", "manage_call", "change_info")
	// 本次要求 = 现状 + 管理评论区，其余权限不动：缺口恰好是档位位。
	full := rightsFrom("post_messages", "edit_messages", "delete_messages", "add_admins", "manage_call", "change_info", "manage_other")
	plan, decision, added := buildUpgradePlan(existing, "", full, "完整管理")
	if decision != grantDecisionRankOnly {
		t.Fatalf("多出的权限全落在档位位上，应判定为 rankOnly，实际 decision=%d", decision)
	}
	if !plan.Other {
		t.Errorf("应补齐档位所需权限，实际 %s", DescribeRights(plan))
	}
	if len(added) != 1 || added[0] != "manage_other" {
		t.Errorf("新增权限应只有 manage_other，实际 %v", added)
	}

	// 对照组：多出档位位之外的权限时，必须是普通写入，写失败要如实报错。
	mixed := rightsFrom("post_messages", "delete_stories")
	plan2, decision2, _ := buildUpgradePlan(rightsFrom("post_messages"), "", mixed, "完整管理")
	if decision2 != grantDecisionWrite {
		t.Fatalf("含档位位之外的缺口时应为普通写入，实际 decision=%d", decision2)
	}
	if !plan2.DeleteStories {
		t.Error("缺失的 delete_stories 应被补齐")
	}
}

// TestBuildUpgradePlanLegacyRankLabel 兼容早期版本把界面档位文字写进头衔的情况：
// 权限已齐备时不应因为历史头衔而反复写请求。
func TestBuildUpgradePlanLegacyRankLabel(t *testing.T) {
	existing := rightsFrom(grantableFullNames()...)
	_, decision, _ := buildUpgradePlan(existing, "完整管理", FullRights(), "")
	if decision != grantDecisionNoop {
		t.Fatalf("历史档位文字不应触发写请求，实际 decision=%d", decision)
	}
}

// TestLevelOfMatchesChannelDropdown 守住档位推导顺序：任意勾选组合都要落到频道后台
// 能显示的那几个档位上，不能出现「全勾了却显示发布消息」的错位。
func TestLevelOfMatchesChannelDropdown(t *testing.T) {
	cases := []struct {
		names []string
		want  string
	}{
		{nil, "自定义"},
		{[]string{"post_messages"}, "发布消息"},
		{[]string{"post_messages", "edit_messages"}, "编辑他人消息"},
		{[]string{"post_messages", "edit_messages", "delete_messages"}, "删除消息"},
		{[]string{"post_messages", "edit_messages", "delete_messages", "add_admins"}, "添加管理员"},
		{[]string{"post_messages", "edit_messages", "delete_messages", "add_admins", "manage_call"}, "管理视频通话"},
		{[]string{"post_messages", "edit_messages", "delete_messages", "add_admins", "manage_call", "change_info"}, "管理频道信息"},
		{grantableFullNames(), "完整管理"},
	}
	for _, c := range cases {
		if got := LevelOf(rightsFrom(c.names...)); got != c.want {
			t.Errorf("%v 的档位应为 %s，实际 %s", c.names, c.want, got)
		}
	}
}

// TestParticipantRightsCreatorIsFull 创建者没有权限上界，预检时必须按全权限处理，
// 否则会对创建者所在的频道发起多余的写请求。
func TestParticipantRightsCreatorIsFull(t *testing.T) {
	rights, rank := participantRights(&tg.ChannelParticipantCreator{UserID: 1}, "")
	if LevelOf(rights) != "完整管理" {
		t.Errorf("创建者应视作完整管理，实际 %s", LevelOf(rights))
	}
	if rank != "" {
		t.Errorf("创建者没有头衔，实际 %q", rank)
	}
}
