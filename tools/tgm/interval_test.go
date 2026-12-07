package main

import (
	"context"
	"testing"
	"time"
)

// TestWaitBetweenChannelsZeroSkips 验证间隔为 0 时不等待、不输出日志。
func TestWaitBetweenChannelsZeroSkips(t *testing.T) {
	logs := 0
	if !waitBetweenChannels(context.Background(), 0, func(string, ...any) { logs++ }) {
		t.Fatal("间隔 0 应立即返回 true")
	}
	if logs != 0 {
		t.Fatalf("间隔 0 不应输出日志，实际 %d 条", logs)
	}
}

// TestWaitBetweenChannelsCanceled 验证等待期间被中断时立即返回 false，不拖满整个间隔。
func TestWaitBetweenChannelsCanceled(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	start := time.Now()
	if waitBetweenChannels(ctx, 3, func(string, ...any) {}) {
		t.Fatal("已取消的上下文应返回 false")
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("取消应立即返回，实际耗时 %v", elapsed)
	}
}

// TestWaitBetweenChannelsWaits 验证正常等待满指定秒数后返回 true。
func TestWaitBetweenChannelsWaits(t *testing.T) {
	start := time.Now()
	if !waitBetweenChannels(context.Background(), 1, func(string, ...any) {}) {
		t.Fatal("正常等待应返回 true")
	}
	if elapsed := time.Since(start); elapsed < 900*time.Millisecond {
		t.Fatalf("等待时长不足：%v", elapsed)
	}
}
