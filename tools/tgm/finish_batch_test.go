package main

import (
	"fmt"
	"strings"
	"testing"
)

// collectBatchLogs 调用 finishBatch 并回收全部日志行，asJSON 固定 false 以免污染测试输出。
func collectBatchLogs(output createOutput, runErr error) ([]string, int) {
	var lines []string
	logf := func(format string, args ...any) {
		lines = append(lines, fmt.Sprintf(format, args...))
	}
	code := finishBatch(output, runErr, logf, false)
	return lines, code
}

// idsAfterHeader 返回「创建成功的频道 ID」标题之后连续出现的纯数字行。
func idsAfterHeader(lines []string) []string {
	const header = "创建成功的频道 ID"
	started := false
	var ids []string
	for _, line := range lines {
		if !started {
			if strings.HasPrefix(line, header) {
				started = true
			}
			continue
		}
		trimmed := strings.TrimSpace(line)
		// 1. 清单到下一个非纯数字行（例如部分失败提示）即结束。
		if trimmed == "" {
			break
		}
		if !isAllDigits(trimmed) {
			break
		}
		ids = append(ids, trimmed)
	}
	return ids
}

func isAllDigits(text string) bool {
	if text == "" {
		return false
	}
	for _, r := range text {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

// TestFinishBatchPrintsIdsOnePerLine 覆盖全成功的批量创建：末尾必须一行一个打印频道 ID。
func TestFinishBatchPrintsIdsOnePerLine(t *testing.T) {
	output := createOutput{
		Count: 3,
		Channels: []channelResult{
			{Title: "小说保存13", ChannelID: 5700888890, InviteLink: "https://t.me/+a"},
			{Title: "小说保存14", ChannelID: 5700888891, InviteLink: "https://t.me/+b"},
			{Title: "小说保存15", ChannelID: 5700888892, InviteLink: "https://t.me/+c"},
		},
	}

	lines, code := collectBatchLogs(output, nil)
	if code != 0 {
		t.Fatalf("全成功时退出码应为 0，实际 %d", code)
	}

	ids := idsAfterHeader(lines)
	want := []string{"5700888890", "5700888891", "5700888892"}
	if len(ids) != len(want) {
		t.Fatalf("ID 行数应为 %d，实际 %d：%v", len(want), len(ids), ids)
	}
	for i := range want {
		if ids[i] != want[i] {
			t.Fatalf("第 %d 行 ID 应为 %s，实际 %s", i+1, want[i], ids[i])
		}
	}

	// 2. 每个 ID 必须独占一行，不能把多个 ID 挤在同一行。
	for _, line := range lines {
		if strings.Count(line, "5700888890") > 0 && strings.Count(line, "5700888891") > 0 {
			t.Fatalf("多个 ID 出现在同一行：%q", line)
		}
	}

	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, "共 3 个，一行一个") {
		t.Fatalf("ID 汇总标题应带数量，实际日志：\n%s", joined)
	}
}

// TestFinishBatchSkipsFailedChannels 覆盖混合结果：失败的频道不进 ID 清单，部分失败另有提示。
func TestFinishBatchSkipsFailedChannels(t *testing.T) {
	output := createOutput{
		Count: 4,
		Channels: []channelResult{
			{Title: "小说保存16", ChannelID: 5700888893},
			{Title: "小说保存17", ChannelID: 5700888894, Error: "设置管理员失败"},
			{Title: "小说保存18", Error: "CHANNEL_TITLE_EMPTY"},
		},
	}

	lines, code := collectBatchLogs(output, nil)
	if code != 1 {
		t.Fatalf("存在失败项时退出码应为 1，实际 %d", code)
	}

	ids := idsAfterHeader(lines)
	if len(ids) != 1 || ids[0] != "5700888893" {
		t.Fatalf("ID 清单应只含完全成功的 5700888893，实际 %v", ids)
	}

	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, "另有 1 个频道已创建但后续步骤失败") {
		t.Fatalf("部分失败应单独提示，实际日志：\n%s", joined)
	}
	if strings.Contains(joined, "ID 清单") {
		t.Fatalf("不应出现多余文案：\n%s", joined)
	}
}

// TestFinishBatchNoSuccessNoIdBlock 覆盖全失败：没有成功频道时不输出 ID 清单标题。
func TestFinishBatchNoSuccessNoIdBlock(t *testing.T) {
	output := createOutput{
		Count:    1,
		Channels: []channelResult{{Title: "小说保存19", Error: "CHANNEL_TITLE_EMPTY"}},
	}

	lines, code := collectBatchLogs(output, nil)
	if code != 1 {
		t.Fatalf("全失败时退出码应为 1，实际 %d", code)
	}
	if ids := idsAfterHeader(lines); len(ids) != 0 {
		t.Fatalf("全失败时不应输出 ID 清单，实际 %v", ids)
	}
	joined := strings.Join(lines, "\n")
	if strings.Contains(joined, "创建成功的频道 ID") {
		t.Fatalf("全失败时不应出现 ID 清单标题：\n%s", joined)
	}
}

// TestFinishBatchKeepsIdsAfterInterrupt 覆盖中断场景：已创建的频道仍要列在 ID 清单里。
func TestFinishBatchKeepsIdsAfterInterrupt(t *testing.T) {
	output := createOutput{
		Count: 3,
		Channels: []channelResult{
			{Title: "小说保存20", ChannelID: 5700888895},
			{Title: "小说保存21", ChannelID: 5700888896},
		},
	}

	lines, code := collectBatchLogs(output, fmt.Errorf("context canceled"))
	if code != 1 {
		t.Fatalf("中断时退出码应为 1，实际 %d", code)
	}
	ids := idsAfterHeader(lines)
	if len(ids) != 2 {
		t.Fatalf("中断后仍应列出已创建的 2 个 ID，实际 %v", ids)
	}
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, "批量过程中被中断") {
		t.Fatalf("中断提示缺失：\n%s", joined)
	}
}
