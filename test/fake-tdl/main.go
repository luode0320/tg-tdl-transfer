// fake-tdl 是测试替身：模拟 tdl 的输出行为，用于验证 GUI 的流式读取与分段导出链路。
//
// 两个场景：
//  1. chat ls（默认）：先往 stderr 灌满 4KB 以上的内容，再往 stdout 输出表格。
//     若 GUI 只读 stdout，stderr 管道会被写满，进程阻塞 —— 正是刷新聊天列表超时的形态。
//  2. chat export：按 --input 时间窗口返回一份固定的 200 条消息数据（2023-11-14 起每天 1 条），
//     偶数 id 为 .txt 文档、奇数 id 为 .jpg 图片。数据与墙钟无关，可离线断言"筛选后补导"逻辑。
//  3. forward：按 --from 批次文件里的消息 id 决定行为，用环境变量 FAKE_TDL_HANG_IDS /
//     FAKE_TDL_FAIL_IDS / FAKE_TDL_AUTH_IDS（逗号分隔）注入"挂起"、"失败"与"登录态失效"，
//     用于验证单批超时跳过、失败跳过，以及授权失效时立即中止而不是逐批空转。
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// fakeForwardPayload 对应 tdl forward --from 读取的批次文件结构。
type fakeForwardPayload struct {
	ID       int64         `json:"id"`
	Messages []fakeMessage `json:"messages"`
}

const (
	// fakeBaseDate 是数据的起点（2023-11-14 22:13:20 UTC），测试里作为窗口下界基准。
	fakeBaseDate int64 = 1700000000
	// fakeTotal 是固定数据条数：200 天、每天 1 条，其中偶数 id 共 100 条 .txt。
	fakeTotal = 200
	// fakeInterval 是相邻消息的间隔：1 天，足以让分段窗口自适应放大时跨多段。
	fakeInterval int64 = 86400
)

// fakeMessage 与 tdl 导出 JSON 中 messages 元素的字段保持一致。
type fakeMessage struct {
	ID   int64  `json:"id"`
	Type string `json:"type"`
	File string `json:"file"`
	Date int64  `json:"date"`
}

func main() {
	args := os.Args[1:]

	// 1. 按子命令分派。不能用子串匹配：批次文件路径里带着工作目录名，
	//    目录一旦含 " forward" 字样（例如「多目标转发测试」的临时目录），chat export 也会被误派到 forward。
	if command := resolveCommand(args); command != "" {
		switch command {
		case "export":
			runExport(args, strings.Join(args, " "))
			return
		case "forward":
			runForward(args)
			return
		}
	}

	// 场景 1：chat ls —— 先往 stderr 写 300 行（约 12KB），远高于 4KB 管道缓冲。
	joined := strings.Join(args, " ")
	for i := 0; i < 300; i++ {
		fmt.Fprintf(os.Stderr, "fake-tdl stderr 进度行 %03d ................................\n", i)
	}
	if strings.Contains(joined, "--fail") {
		fmt.Fprintln(os.Stderr, "Error: not authorized. please login first")
		os.Exit(1)
	}

	fmt.Println("ID         Type     VisibleName          Username             Topics")
	fmt.Println("2073138396 channel  smH小说              hwmate60pro          -")
	time.Sleep(200 * time.Millisecond)
	fmt.Println("5700888890 channel  小说保存13            -                    -")

	// 模拟耗时，让流式读取有机会多轮轮询。
	time.Sleep(600 * time.Millisecond)
}

// runExport 模拟 tdl chat export：按 --input 窗口筛选固定数据集并写出 tdl 同构 JSON。
func runExport(args []string, joined string) {
	if strings.Contains(joined, "--fail") {
		fmt.Fprintln(os.Stderr, "Error: not authorized. please login first")
		os.Exit(1)
	}

	lower, upper := parseInput(flagValue(args, "--input", "-i"))
	output := flagValue(args, "--output", "-o")
	if output == "" {
		output = "tdl-export.json"
	}

	messages := make([]fakeMessage, 0, fakeTotal)
	for i := 0; i < fakeTotal; i++ {
		date := fakeBaseDate + int64(i)*fakeInterval
		if date < lower || date > upper {
			continue
		}
		id := int64(i + 1)
		message := fakeMessage{ID: id, Type: "messageText", Date: date}
		if id%2 == 0 {
			message.Type = "messageMediaDocument"
			message.File = fmt.Sprintf("novel-%03d.txt", id)
		} else {
			message.Type = "messageMediaPhoto"
			message.File = fmt.Sprintf("photo-%03d.jpg", id)
		}
		messages = append(messages, message)
	}

	// 1. 顶层 id 保持数字形态：GUI 会原样读回并做 tdl forward 的 float64 断言。
	chatID := flagValue(args, "--chat", "-c")
	payload := map[string]any{"messages": messages}
	if chatID != "" {
		if n, err := strconv.ParseInt(chatID, 10, 64); err == nil {
			payload["id"] = n
		} else {
			payload["id"] = chatID
		}
	}

	encoded, err := json.Marshal(payload)
	if err != nil {
		fmt.Fprintln(os.Stderr, "fake-tdl: marshal export:", err)
		os.Exit(2)
	}
	if err := os.WriteFile(output, encoded, 0644); err != nil {
		fmt.Fprintln(os.Stderr, "fake-tdl: write export:", err)
		os.Exit(2)
	}

	// 2. 输出 tdl 形态的进度行，覆盖 GUI 的进度解析分支。
	fmt.Printf("Type: time Input: [%d %d]\n", lower, upper)
	fmt.Printf("done! [%d in 0.1s; %d/s]\n", len(messages), len(messages)*10)
}

// runForward 模拟 tdl forward：按批次文件中的消息 id 触发挂起或失败。
//
// 注入方式（环境变量，逗号分隔的 id）：
//   - FAKE_TDL_HANG_IDS：命中则先打一行进度再睡眠到被 GUI 硬超时杀掉，模拟"批内卡住"。
//   - FAKE_TDL_FAIL_IDS：命中则以退出码 1 结束，模拟"非超时类失败"。
//
// 多目标并发测试用的两个开关：
//   - FAKE_TDL_CALL_LOG：共享调用日志路径，每次调用写 S/E 两行，测试据此还原真实并行度。
//   - FAKE_TDL_FORWARD_SLEEP_MS：每次转发的固定耗时，保证并发窗口足够观测到重叠。
func runForward(args []string) {
	from := flagValue(args, "--from", "-f")
	to := flagValue(args, "--to")
	if from == "" {
		fmt.Fprintln(os.Stderr, "fake-tdl: forward 缺少 --from")
		os.Exit(2)
	}
	callLog := os.Getenv("FAKE_TDL_CALL_LOG")
	appendCallLog(callLog, "S", to, from)
	if sleepMs, err := strconv.Atoi(os.Getenv("FAKE_TDL_FORWARD_SLEEP_MS")); err == nil && sleepMs > 0 {
		time.Sleep(time.Duration(sleepMs) * time.Millisecond)
	}
	raw, err := os.ReadFile(from)
	if err != nil {
		appendCallLog(callLog, "E", to, from)
		fmt.Fprintln(os.Stderr, "fake-tdl: read batch:", err)
		os.Exit(2)
	}
	var payload fakeForwardPayload
	if err := json.Unmarshal(raw, &payload); err != nil {
		appendCallLog(callLog, "E", to, from)
		fmt.Fprintln(os.Stderr, "fake-tdl: decode batch:", err)
		os.Exit(2)
	}

	hangIDs := parseIDSet(os.Getenv("FAKE_TDL_HANG_IDS"))
	failIDs := parseIDSet(os.Getenv("FAKE_TDL_FAIL_IDS"))
	// 2026-12-06 登录态失效注入：复刻 gotd 的多行错误链，同时验证「原因行被过滤」和「立即中止」两处修复。
	authIDs := parseIDSet(os.Getenv("FAKE_TDL_AUTH_IDS"))

	for _, message := range payload.Messages {
		switch {
		case hangIDs[message.ID]:
			fmt.Printf("forwarding message %d ...\n", message.ID)
			os.Stdout.Sync()
			time.Sleep(30 * time.Minute)
			return
		case failIDs[message.ID]:
			fmt.Printf("forwarding message %d ... failed\n", message.ID)
			fmt.Fprintln(os.Stderr, "Error: rpc error: FLOOD_WAIT_X")
			appendCallLog(callLog, "E", to, from)
			os.Exit(1)
		case authIDs[message.ID]:
			fmt.Printf("forwarding message %d ... failed\n", message.ID)
			fmt.Fprintln(os.Stderr, "Error: callback:")
			fmt.Fprintln(os.Stderr, "    github.com/gotd/td/telegram.(*Client).Run.func3")
			fmt.Fprintln(os.Stderr, "        C:/go/pkg/mod/github.com/gotd/td@v0.140.0/telegram/connect.go:180")
			fmt.Fprintln(os.Stderr, "  - not authorized. please login first")
			appendCallLog(callLog, "E", to, from)
			os.Exit(1)
		}
	}

	appendCallLog(callLog, "E", to, from)
	fmt.Printf("done! [%d forwarded]\n", len(payload.Messages))
}

// appendCallLog 把一次转发调用的开始/结束追加到共享日志，供并发测试还原并行度。
// 每行格式：S|目标|批次文件名|Unix 毫秒。多进程各写一行短内容，追加语义足够判断重叠区间。
func appendCallLog(path, phase, target, from string) {
	if path == "" {
		return
	}
	line := fmt.Sprintf("%s|%s|%s|%d\n", phase, target, filepath.Base(from), time.Now().UnixMilli())
	file, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644)
	if err != nil {
		return
	}
	defer file.Close()
	_, _ = file.WriteString(line)
}

// resolveCommand 找出 tdl 的实际子命令（"chat export" / "forward" / "chat ls" 等）。
//
// 判定只看三个位置：命令头、全局选项 --storage/--ns 的取值被跳过，以及第一个不以 "-" 开头的单词。
// 这样既不依赖子串（会被批次路径里的目录名骗到），也不依赖选项顺序。
func resolveCommand(args []string) string {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "" {
			continue
		}
		if strings.HasPrefix(arg, "-") {
			// 跳过带值选项的值，避免把 "type=bolt,path=..." 当成子命令。
			if (arg == "--storage" || arg == "--ns" || arg == "--proxy") && i+1 < len(args) {
				i++
			}
			continue
		}
		switch arg {
		case "chat":
			if i+1 < len(args) && args[i+1] == "export" {
				return "export"
			}
			return "chat"
		case "forward":
			return "forward"
		default:
			return arg
		}
	}
	return ""
}

// parseIDSet 把 "1,2,3" 解析成集合，空串返回空集合。
func parseIDSet(value string) map[int64]bool {
	set := make(map[int64]bool)
	for _, part := range strings.Split(value, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		if n, err := strconv.ParseInt(part, 10, 64); err == nil {
			set[n] = true
		}
	}
	return set
}

// parseInput 解析 --input 的 "lower,upper" 形式；缺省时返回全量窗口。
func parseInput(value string) (int64, int64) {
	parts := strings.Split(value, ",")
	if len(parts) != 2 {
		return 0, 1 << 62
	}
	lower, errLower := strconv.ParseInt(strings.TrimSpace(parts[0]), 10, 64)
	upper, errUpper := strconv.ParseInt(strings.TrimSpace(parts[1]), 10, 64)
	if errLower != nil || errUpper != nil {
		return 0, 1 << 62
	}
	return lower, upper
}

// flagValue 依次尝试若干别名，支持 "--flag value" 与 "--flag=value" 两种写法。
func flagValue(args []string, names ...string) string {
	for i := 0; i < len(args); i++ {
		for _, name := range names {
			if args[i] == name && i+1 < len(args) {
				return args[i+1]
			}
			if strings.HasPrefix(args[i], name+"=") {
				return strings.TrimPrefix(args[i], name+"=")
			}
		}
	}
	return ""
}
