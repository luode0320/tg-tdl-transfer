package main

import (
	"os"
	"strings"
	"testing"
	"time"
)

// TestDialTimeoutConfigured 守住"建连不会无限挂起"：DialTimeout 为 0 时 gotd 会一直重试拨号，
// 外部表现就是日志停在「正在连接 Telegram…」不动，直到整个任务 ctx 到期。
func TestDialTimeoutConfigured(t *testing.T) {
	if dialTimeoutMTProto <= 0 {
		t.Fatalf("DialTimeout 必须显式设置，当前 %v", dialTimeoutMTProto)
	}
	// gotd 内部默认 35 秒；大于 2 分钟就没有兜底意义了。
	if dialTimeoutMTProto > 2*time.Minute {
		t.Errorf("DialTimeout 过大（%v），卡死场景下等待太久", dialTimeoutMTProto)
	}
}

// TestAdminPrecheckTimeoutBounds 守住"读管理员表"有独立超时，且明显短于整轮任务超时，
// 否则一次不回来的请求会把整批拖到任务超时才报错。
func TestAdminPrecheckTimeoutBounds(t *testing.T) {
	if adminPrecheckTimeout <= 0 || adminPrecheckTimeout > 60*time.Second {
		t.Fatalf("预检超时应在 (0, 60s] 内，当前 %v", adminPrecheckTimeout)
	}
}

// readSourceFile 读取同包源码，用于断言"关键调用点没把日志出口回退成 nil"。
func readSourceFile(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile(name)
	if err != nil {
		t.Fatalf("读取 %s 失败：%v", name, err)
	}
	return string(data)
}

// TestStallObservabilityWiring 守住卡死可观测性：
// 1) SetAdminsTo 的调用点必须传入 logf；
// 2) 建连阶段必须用带日志的 runWithClientLog；
// 3) 读管理员表之前必须有一行日志，否则卡住时外部完全无输出。
func TestStallObservabilityWiring(t *testing.T) {
	channelSrc := readSourceFile(t, "channel_admins.go")
	if !strings.Contains(channelSrc, "SetAdminsTo(ctx, client, ref.Input, adminList, adminRights, *rank, lookup, logf)") {
		t.Error("channel_admins.go 调用 SetAdminsTo 时必须把 logf 传进去")
	}
	if !strings.Contains(channelSrc, "runWithClientLog(sigCtx, sess, opts, logf,") {
		t.Error("建连阶段日志必须使用 runWithClientLog")
	}

	adminSrc := readSourceFile(t, "admin.go")
	if !strings.Contains(adminSrc, "正在读取频道 %d 的现有管理员表") {
		t.Error("读管理员表之前应输出一行进度日志")
	}
	if !strings.Contains(adminSrc, "context.WithTimeout(ctx, adminPrecheckTimeout)") {
		t.Error("channels.getParticipants 必须带独立超时")
	}
}
