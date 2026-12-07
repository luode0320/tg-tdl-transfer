package main

import (
	"reflect"
	"testing"
)

func TestExpandChannelTitles(t *testing.T) {
	cases := []struct {
		name    string
		input   string
		want    []string
		wantErr bool
	}{
		// 1. 基本区间展开。
		{name: "带空格的后缀区间", input: "小说保存 13-15", want: []string{"小说保存 13", "小说保存 14", "小说保存 15"}},
		{name: "无空格的后缀区间", input: "小说保存13-15", want: []string{"小说保存13", "小说保存14", "小说保存15"}},
		{name: "单个数字", input: "小说保存 13", want: []string{"小说保存 13"}},
		{name: "无数字保持原样", input: "小说保存", want: []string{"小说保存"}},
		{name: "区间只有一位", input: "测试 3-3", want: []string{"测试 3"}},

		// 2. 中间含数字但不该展开的场景，防止误伤。
		{name: "数字在中间不展开", input: "2024 年度总结", want: []string{"2024 年度总结"}},
		{name: "中文数字不展开", input: "小说 十三到十五", want: []string{"小说 十三到十五"}},
		{name: "末尾带字母不展开", input: "小说 13a", want: []string{"小说 13a"}},

		// 3. 逗号混写。
		{name: "逗号多段区间", input: "小说 1-2,备份", want: []string{"小说 1", "小说 2", "备份"}},
		{name: "逗号区间去重", input: "小说 1-2,小说 2-3", want: []string{"小说 1", "小说 2", "小说 3"}},
		{name: "逗号与全角逗号混用", input: "A1-2, B", want: []string{"A1", "A2", "B"}},

		// 4. 补零宽度跟随用户写法。
		{name: "起始补零", input: "章节 01-03", want: []string{"章节 01", "章节 02", "章节 03"}},
		{name: "不补零时不强制补零", input: "章节 7-9", want: []string{"章节 7", "章节 8", "章节 9"}},

		// 5. 边界与前缀保留。
		{name: "纯区间无前缀", input: "13-15", want: []string{"13", "14", "15"}},
		{name: "前缀带多个空格", input: "小说 保存 13-14", want: []string{"小说 保存 13", "小说 保存 14"}},

		// 6. 错误输入。
		{name: "空输入", input: "   ", wantErr: true},
		{name: "区间倒序", input: "小说 15-13", wantErr: true},
		{name: "超过上限", input: "小说 1-100", wantErr: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := ExpandChannelTitles(tc.input)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("输入 %q 期望报错，实际得到 %v", tc.input, got.Titles)
				}
				return
			}
			if err != nil {
				t.Fatalf("输入 %q 意外报错：%v", tc.input, err)
			}
			if !reflect.DeepEqual(got.Titles, tc.want) {
				t.Fatalf("输入 %q\n期望 %v\n实际 %v", tc.input, tc.want, got.Titles)
			}
		})
	}
}

// TestExpandChannelTitlesLimit 单独校验数量上限：49 个通过、51 个拒绝，边界不差一。
func TestExpandChannelTitlesLimit(t *testing.T) {
	if got, err := ExpandChannelTitles("x 1-49"); err != nil || len(got.Titles) != 49 {
		t.Fatalf("49 个应通过：len=%d err=%v", len(got.Titles), err)
	}
	if _, err := ExpandChannelTitles("x 1-51"); err == nil {
		t.Fatal("51 个应被拒绝")
	}
}
