package main

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/gotd/td/tg"
)

func TestParseChannelInput(t *testing.T) {
	cases := []struct {
		name      string
		input     string
		wantKind  string
		wantValue string
		wantErr   bool
	}{
		// 1. 数字 ID 的各种写法。
		{name: "裸数字 ID", input: "1234567890", wantKind: "id", wantValue: "1234567890"},
		{name: "客户端 -100 前缀", input: "-1001234567890", wantKind: "id", wantValue: "1234567890"},
		{name: "带空格的 ID", input: "  1234567890  ", wantKind: "id", wantValue: "1234567890"},

		// 2. 用户名与链接。
		{name: "@用户名", input: "@mychannel", wantKind: "username", wantValue: "mychannel"},
		{name: "t.me 链接", input: "t.me/mychannel", wantKind: "username", wantValue: "mychannel"},
		{name: "https 链接", input: "https://t.me/mychannel", wantKind: "username", wantValue: "mychannel"},
		{name: "链接带参数", input: "https://t.me/mychannel?start=1", wantKind: "username", wantValue: "mychannel"},
		{name: "用户名含下划线数字", input: "my_channel_01", wantKind: "username", wantValue: "my_channel_01"},

		// 3. 标题（含空格或中文）。
		{name: "中文标题", input: "小说保存13", wantKind: "title", wantValue: "小说保存13"},
		{name: "带空格标题", input: "小说保存 13", wantKind: "title", wantValue: "小说保存 13"},

		// 4. 错误输入。
		{name: "空输入", input: "   ", wantErr: true},
		{name: "邀请链接", input: "https://t.me/+lbMK5y_yq8MxZjQ1", wantErr: true},
		{name: "裸 -100", input: "-100", wantErr: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			kind, value, err := ParseChannelInput(tc.input)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("输入 %q 期望报错，实际得到 kind=%s value=%s", tc.input, kind, value)
				}
				return
			}
			if err != nil {
				t.Fatalf("输入 %q 意外报错：%v", tc.input, err)
			}
			if kind != tc.wantKind || value != tc.wantValue {
				t.Fatalf("输入 %q\n期望 kind=%s value=%s\n实际 kind=%s value=%s",
					tc.input, tc.wantKind, tc.wantValue, kind, value)
			}
		})
	}
}

func TestSplitMultilineList(t *testing.T) {
	cases := []struct {
		name  string
		input string
		want  []string
	}{
		{name: "空字符串", input: "", want: nil},
		{name: "逗号", input: "a,b,c", want: []string{"a", "b", "c"}},
		{name: "换行", input: "a\nb\r\nc", want: []string{"a", "b", "c"}},
		{name: "中英文逗号混用", input: "a，b;c；d", want: []string{"a", "b", "c", "d"}},
		{name: "多余空白", input: "  a ,  b  ", want: []string{"a", "b"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := splitMultilineList(tc.input)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("输入 %q\n期望 %v\n实际 %v", tc.input, tc.want, got)
			}
		})
	}
}

func TestCollectChannelInputs(t *testing.T) {
	dir := t.TempDir()
	filePath := filepath.Join(dir, "channels.txt")
	// 1. 文件带 UTF-8 BOM，首行不应因 BOM 变成无法解析的标识。
	content := "\ufeff1234567890\n@mychannel\n小说保存13\n\n1234567890\n"
	if err := os.WriteFile(filePath, []byte(content), 0o644); err != nil {
		t.Fatalf("写入测试文件失败：%v", err)
	}

	got, err := collectChannelInputs("小说保存14, @another", filePath)
	if err != nil {
		t.Fatalf("意外报错：%v", err)
	}
	want := []string{"小说保存14", "@another", "1234567890", "@mychannel", "小说保存13"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("期望 %v\n实际 %v", want, got)
	}
}

func TestCollectChannelInputsMissingFile(t *testing.T) {
	if _, err := collectChannelInputs("", filepath.Join(t.TempDir(), "nope.txt")); err == nil {
		t.Fatal("文件不存在时应报错")
	}
}

// TestBuildWantedFunc 验证「目标找齐即停止翻页」的判定逻辑。
func TestBuildWantedFunc(t *testing.T) {
	// 1. 纯 @用户名 不需要索引，返回 nil 表示无需提前停止。
	if fn := buildWantedFunc([]string{"@alice", "https://t.me/bob"}); fn != nil {
		t.Fatalf("纯用户名输入应返回 nil，实际非 nil")
	}

	// 2. 部分找齐不应停止，全部找齐才停止。
	fn := buildWantedFunc([]string{"111", "222"})
	if fn == nil {
		t.Fatal("含数字 ID 的输入不应返回 nil")
	}
	if fn([]*tg.Channel{{ID: 111}}) {
		t.Error("只找到一半目标时不应判定为找齐")
	}
	if !fn([]*tg.Channel{{ID: 111}, {ID: 222}}) {
		t.Error("两个目标都在时应判定为找齐")
	}

	// 3. 标题匹配忽略首尾空格。
	titleFn := buildWantedFunc([]string{"小说保存13"})
	if titleFn == nil {
		t.Fatal("含标题的输入不应返回 nil")
	}
	if !titleFn([]*tg.Channel{{ID: 1, Title: "  小说保存13 "}}) {
		t.Error("标题匹配应忽略首尾空格")
	}
	if titleFn([]*tg.Channel{{ID: 1, Title: "小说保存14"}}) {
		t.Error("标题不同不应判定为找齐")
	}

	// 4. 非法输入被忽略，不影响其余目标。
	mixed := buildWantedFunc([]string{"", "   ", "333"})
	if mixed == nil {
		t.Fatal("合法 ID 仍应生效")
	}
	if !mixed([]*tg.Channel{{ID: 333}}) {
		t.Error("合法目标应参与判定")
	}
}

// TestNextDialogCursor 验证翻页游标选取：跳过无法构造游标的对话，并带出 top message 日期。
func TestNextDialogCursor(t *testing.T) {
	dialogs := []tg.DialogClass{
		&tg.Dialog{Peer: &tg.PeerChannel{ChannelID: 1}, TopMessage: 100},
		&tg.Dialog{Peer: &tg.PeerChannel{ChannelID: 2}, TopMessage: 200},
		&tg.Dialog{Peer: &tg.PeerUser{UserID: 999}, TopMessage: 300},
	}
	chats := []tg.ChatClass{
		&tg.Channel{ID: 1, AccessHash: 11},
		&tg.Channel{ID: 2, AccessHash: 22},
	}
	userHashes := map[int64]int64{}
	dates := map[int]int{100: 1700000000, 200: 1700000100}

	// 1. 末尾的 user 对话拿不到 access_hash，应回退到前一条 channel 对话。
	peer, id, date := nextDialogCursor(dialogs, chats, userHashes, dates)
	if id != 200 {
		t.Fatalf("应回退到 top_message=200 的对话，实际 %d", id)
	}
	if date != 1700000100 {
		t.Fatalf("应带出该消息的日期，实际 %d", date)
	}
	channelPeer, ok := peer.(*tg.InputPeerChannel)
	if !ok || channelPeer.ChannelID != 2 || channelPeer.AccessHash != 22 {
		t.Fatalf("游标 peer 构造错误：%+v", peer)
	}

	// 2. 补上 user 的 access_hash 后应改用末尾对话。
	userHashes[999] = 99
	peer, id, _ = nextDialogCursor(dialogs, chats, userHashes, dates)
	userPeer, ok := peer.(*tg.InputPeerUser)
	if !ok || userPeer.UserID != 999 || userPeer.AccessHash != 99 {
		t.Fatalf("应使用带 hash 的 user 游标，实际 %+v", peer)
	}
	if id != 300 {
		t.Fatalf("top_message 应为 300，实际 %d", id)
	}
}
