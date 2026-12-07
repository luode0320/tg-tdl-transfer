package main

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// maxBatchCount 是允许的最大频道数量，防止误输入（如「小说 1-9999」）产生灾难性批量创建。
// Telegram 对建频道本身有频率限制，这里只做粗粒度兜底，真正的限流靠 FLOOD_WAIT 退避。
const maxBatchCount = 50

// batchRangePattern 匹配「数字区间」：13-15、3-5、7、1-3。
// 只认 ASCII 数字与连字符，避免把中文「一」等误判成区间。
var batchRangePattern = regexp.MustCompile(`^(\d+)(?:-(\d+))?$`)

// BatchExpansion 是名称展开结果。
type BatchExpansion struct {
	// Titles 是按顺序展开后的频道标题列表。
	Titles []string
	// Ranges 记录被展开的区间，用于向用户回显（例如 13-15 展开为 3 个）。
	Ranges []string
}

// ExpandChannelTitles 把「小说保存 13-15」展开为 小说保存13、小说保存14、小说保存15。
//
// 支持三种写法，可混用逗号分隔：
//   - 「小说 13-15」  → 小说13 / 小说14 / 小说15
//   - 「小说 13」     → 小说13
//   - 「小说」        → 小说（保持原样，即单频道）
//
// 设计要点：
//  1. 只在**最后一个空白分隔段**是纯数字或数字区间时才展开。这样「2024 年度总结」这类
//     标题不会被误拆，「A 1-2 计划」也不会因为末尾不是数字而失效。
//  2. 前缀原样保留（含末尾空格），保证「小说 保存 13-15」得到「小说 保存 13」而不是粘连。
//  3. 区间左端大于右端时视为错误，不静默交换——用户写错顺序往往意味着想法写错。
func ExpandChannelTitles(input string) (*BatchExpansion, error) {
	raw := strings.TrimSpace(input)
	if raw == "" {
		return nil, fmt.Errorf("频道名称不能为空")
	}

	result := &BatchExpansion{}
	seen := make(map[string]bool, 8)

	for _, segment := range strings.Split(raw, ",") {
		segment = strings.TrimSpace(segment)
		if segment == "" {
			continue
		}

		titles, rangeNote, err := expandSegment(segment)
		if err != nil {
			return nil, err
		}
		if rangeNote != "" {
			result.Ranges = append(result.Ranges, rangeNote)
		}
		for _, t := range titles {
			// 1. 去重：用户可能写「小说13, 小说 13-15」导致重叠，重复建同名频道没有意义。
			if seen[t] {
				continue
			}
			seen[t] = true
			result.Titles = append(result.Titles, t)
		}
	}

	if len(result.Titles) == 0 {
		return nil, fmt.Errorf("频道名称不能为空")
	}
	if len(result.Titles) > maxBatchCount {
		return nil, fmt.Errorf("一次最多创建 %d 个频道，当前输入展开为 %d 个", maxBatchCount, len(result.Titles))
	}
	return result, nil
}

// expandSegment 展开单个逗号段。
func expandSegment(segment string) ([]string, string, error) {
	prefix, spec, ok := splitTrailingNumeric(segment)
	if !ok {
		// 1. 末尾不是数字/区间，按原样当作单个标题。
		return []string{segment}, "", nil
	}

	match := batchRangePattern.FindStringSubmatch(spec)
	if match == nil {
		return []string{segment}, "", nil
	}

	start, err := strconv.Atoi(match[1])
	if err != nil {
		return []string{segment}, "", nil
	}
	if match[2] == "" {
		// 2. 单数字：「小说 13」→ 小说13。这里要还原用户写的补零宽度。
		return []string{prefix + spec}, "", nil
	}

	end, err := strconv.Atoi(match[2])
	if err != nil {
		return []string{segment}, "", nil
	}
	if end < start {
		return nil, "", fmt.Errorf("区间 %q 的结束值小于起始值，请检查输入", spec)
	}

	// 3. 补零宽度跟随起始值的写法：「01-10」得到 01..10，而不是 1..10。
	width := len(match[1])
	if len(match[2]) > width {
		width = len(match[2])
	}

	count := end - start + 1
	if count > maxBatchCount {
		return nil, "", fmt.Errorf("区间 %q 展开为 %d 个频道，超过单次上限 %d", spec, count, maxBatchCount)
	}

	titles := make([]string, 0, count)
	for i := start; i <= end; i++ {
		number := strconv.Itoa(i)
		// 4. 只有用户显式补零时才补零，避免「小说 7-9」变成「小说07」这种意外。
		if width > len(strconv.Itoa(i)) && (match[1][0] == '0' || match[2][0] == '0') {
			number = fmt.Sprintf("%0*d", width, i)
		}
		titles = append(titles, prefix+number)
	}

	return titles, fmt.Sprintf("%s%d-%d（%d 个）", prefix, start, end, count), nil
}

// splitTrailingNumeric 把「小说保存 13-15」拆成前缀「小说保存 」与数字段「13-15」。
// 如果整段本身就是数字区间（如「13-15」），前缀为空字符串。
func splitTrailingNumeric(segment string) (string, string, bool) {
	trimmed := strings.TrimRight(segment, " \t")
	if trimmed == "" {
		return "", "", false
	}

	// 1. 从尾部向前扫描，取出连续的数字与连字符片段。
	idx := len(trimmed)
	for idx > 0 {
		ch := trimmed[idx-1]
		if (ch >= '0' && ch <= '9') || ch == '-' {
			idx--
			continue
		}
		break
	}

	spec := trimmed[idx:]
	if spec == "" {
		return "", "", false
	}
	if !batchRangePattern.MatchString(spec) {
		return "", "", false
	}

	// 2. 前缀保留到数字段之前的全部字符（含空白），这样「小说 保存 13-15」→「小说 保存 13」。
	return trimmed[:idx], spec, true
}
