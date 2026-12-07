package main

import (
	"errors"
	"strings"
	"testing"
)

// TestIsRightForbiddenError 守住"只有权限类错误才触发按自身权限裁剪重试"这条边界：
// 把网络错误也当成权限问题去重试，会把一次偶发失败放大成两次写请求。
func TestIsRightForbiddenError(t *testing.T) {
	forbidden := []error{
		errors.New("rpcDoRequest: rpc error code 403: RIGHT_FORBIDDEN"),
		errors.New("CHAT_ADMIN_REQUIRED"),
	}
	for _, err := range forbidden {
		if !isRightForbiddenError(err) {
			t.Errorf("%v 应判定为权限不足", err)
		}
	}

	others := []error{
		nil,
		errors.New("FLOOD_WAIT (30)"),
		errors.New("连接被重置"),
		errors.New("USER_ID_INVALID"),
	}
	for _, err := range others {
		if isRightForbiddenError(err) {
			t.Errorf("%v 不应判定为权限不足", err)
		}
	}
}

// TestExplainRightForbiddenHasActionableHint 确认 RIGHT_FORBIDDEN 的提示能直接告诉用户原因，
// 而不是把原始英文错误原样抛给界面。
func TestExplainRightForbiddenHasActionableHint(t *testing.T) {
	explained := explainTelegramError(errors.New("rpcDoRequest: rpc error code 403: RIGHT_FORBIDDEN"))
	if !strings.Contains(explained.Error(), "授予自己没有的权限") {
		t.Errorf("提示缺少可操作说明：%s", explained.Error())
	}
	if !strings.Contains(explained.Error(), "RIGHT_FORBIDDEN") {
		t.Errorf("提示应保留原始错误便于排查：%s", explained.Error())
	}
}
