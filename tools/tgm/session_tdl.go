package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// tdlSession 对应 tdl 会话文件里的 session{...} JSON 结构。
// tdl 基于 gotd/td，其 Data 字段与 gotd 的 session.Data 同构。
type tdlSession struct {
	Version int `json:"Version"`
	Data    struct {
		Config    json.RawMessage `json:"Config"`
		DC        int             `json:"DC"`
		Addr      string          `json:"Addr"`
		AuthKey   string          `json:"AuthKey"`
		AuthKeyID string          `json:"AuthKeyID"`
		Salt      int64           `json:"Salt"`
	} `json:"Data"`
}

// TgSession 是本工具内部使用的可序列化会话，字段与 gotd session.Data 一一对应。
type TgSession struct {
	DCID    int    `json:"dc_id"`
	Addr    string `json:"addr"`
	AuthKey []byte `json:"auth_key"`
	AuthID  []byte `json:"auth_key_id"`
	Salt    int64  `json:"salt"`
	// SourcePath 记录会话来源文件，便于报错时指明位置。
	SourcePath string `json:"-"`
	// ConfigDate 是 tdl 记录的会话配置时间戳（秒），用于判断新旧。
	ConfigDate int64 `json:"-"`
	// RawConfig 是 tdl 会话中的 Config 原文，含 ThisDC 等关键字段。
	// 缺失 ThisDC 会让客户端误判所在数据中心，表现为 AUTH_KEY_UNREGISTERED。
	RawConfig json.RawMessage `json:"-"`
}

const sessionPrefix = "session"

// extractSessionFromBolt 从 tdl 的 bolt 存文件中提取会话。
// tdl 把 session JSON 以 "session" 为前缀直接写入 KV 页数据区，
// 因此这里不解析 bolt 的 B+ 树结构，而是定位 "{...}" 边界。
func extractSessionFromBolt(path string) (*TgSession, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("读取 tdl 会话文件失败（%s）：%w", path, err)
	}

	marker := []byte(sessionPrefix + "{")
	idx := bytes.Index(raw, marker)
	if idx < 0 {
		return nil, fmt.Errorf("未在 %s 中找到会话数据。请确认该文件是 tdl 的登录会话，且命名空间为 default", path)
	}

	payload := raw[idx+len(sessionPrefix):]
	end, err := matchJSONObject(payload)
	if err != nil {
		return nil, fmt.Errorf("会话 JSON 结构不完整（可能文件正在被 tdl 写入）：%w", err)
	}

	var parsed tdlSession
	if err := json.Unmarshal(payload[:end], &parsed); err != nil {
		return nil, fmt.Errorf("解析会话 JSON 失败：%w", err)
	}

	authKey, err := base64.StdEncoding.DecodeString(parsed.Data.AuthKey)
	if err != nil {
		return nil, fmt.Errorf("AuthKey 不是合法 base64：%w", err)
	}
	authID, err := base64.StdEncoding.DecodeString(parsed.Data.AuthKeyID)
	if err != nil {
		return nil, fmt.Errorf("AuthKeyID 不是合法 base64：%w", err)
	}

	// 1. 校验长度：gotd 要求 AuthKey 为 256 字节、AuthKeyID 为 8 字节，否则会在建连时才暴露难懂的协议错误。
	if len(authKey) != 256 {
		return nil, fmt.Errorf("AuthKey 长度异常：期望 256 字节，实际 %d 字节", len(authKey))
	}
	if len(authID) != 8 {
		return nil, fmt.Errorf("AuthKeyID 长度异常：期望 8 字节，实际 %d 字节", len(authID))
	}
	if parsed.Data.DC <= 0 {
		return nil, fmt.Errorf("会话中的 DC 编号异常：%d", parsed.Data.DC)
	}

	configDate := parseConfigDate(parsed.Data.Config)

	return &TgSession{
		DCID:       parsed.Data.DC,
		Addr:       parsed.Data.Addr,
		AuthKey:    authKey,
		AuthID:     authID,
		Salt:       parsed.Data.Salt,
		SourcePath: path,
		ConfigDate: configDate,
		RawConfig:  parsed.Data.Config,
	}, nil
}

// parseConfigDate 从 Config 中读取 Date 字段（秒级时间戳），读取失败返回 0。
func parseConfigDate(raw json.RawMessage) int64 {
	if len(raw) == 0 {
		return 0
	}
	var cfg struct {
		Date int64 `json:"Date"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return 0
	}
	return cfg.Date
}

// matchJSONObject 返回从 data 起始处开始、第一个完整 JSON 对象的结束位置（不含）。
// 只统计数据区，不做转义解析，足以覆盖 session 结构。
func matchJSONObject(data []byte) (int, error) {
	depth := 0
	inString := false
	escaped := false
	for i, b := range data {
		if inString {
			if escaped {
				escaped = false
				continue
			}
			switch b {
			case '\\':
				escaped = true
			case '"':
				inString = false
			}
			continue
		}
		switch b {
		case '"':
			inString = true
		case '{':
			depth++
		case '}':
			depth--
			if depth == 0 {
				return i + 1, nil
			}
		}
	}
	return 0, fmt.Errorf("括号未闭合")
}

// DefaultTdlSessionPaths 返回按优先级排列的 tdl 会话文件候选路径。
// 说明：同一台机器上可能存在多份 tdl 会话：
//   - 本项目 GUI 通过 --storage 把数据目录重定向到 app/.tdl/data，这是实际在用的那一份；
//   - tdl.exe 的默认位置 ~/.tdl/data 可能残留早期登录、且已失效的会话。
//
// 因此必须让项目内目录优先，否则会连上一个过期会话，表现为"会话已失效"的误判。
func DefaultTdlSessionPaths(namespace string) []string {
	if namespace == "" {
		namespace = "default"
	}

	var paths []string
	seen := map[string]bool{}
	add := func(p string) {
		if p == "" {
			return
		}
		abs, err := filepath.Abs(p)
		if err != nil {
			abs = p
		}
		key := strings.ToLower(abs)
		if seen[key] {
			return
		}
		seen[key] = true
		paths = append(paths, abs)
	}

	// 1. 环境变量显式指定的根目录，优先级最高。
	if root := os.Getenv("TDL_ROOT"); root != "" {
		add(filepath.Join(root, ".tdl", "data", namespace))
	}

	// 2. 从可执行文件位置向上回溯，找到含 .tdl/data 的项目根。
	//    本工具位于 <项目>/tools/tgm/，GUI 位于 <项目>/app/，所以要向上多找几层。
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		for i := 0; i < 5 && dir != ""; i++ {
			add(filepath.Join(dir, "app", ".tdl", "data", namespace))
			add(filepath.Join(dir, ".tdl", "data", namespace))
			parent := filepath.Dir(dir)
			if parent == dir {
				break
			}
			dir = parent
		}
	}

	// 3. 当前工作目录下的项目布局（便于在项目根直接运行）。
	if cwd, err := os.Getwd(); err == nil {
		add(filepath.Join(cwd, "app", ".tdl", "data", namespace))
		add(filepath.Join(cwd, ".tdl", "data", namespace))
	}

	// 4. 用户主目录下的 tdl 默认位置，放在最后，仅作为兜底。
	if home, err := os.UserHomeDir(); err == nil {
		add(filepath.Join(home, ".tdl", "data", namespace))
	}

	return paths
}

// LoadTdlSession 依次尝试候选路径，返回第一个可解析的会话。
func LoadTdlSession(explicitPath, namespace string, verbose bool) (*TgSession, string, []string, error) {
	candidates := []string{}
	if explicitPath != "" {
		candidates = append(candidates, explicitPath)
	} else {
		candidates = DefaultTdlSessionPaths(namespace)
	}

	var errs []string
	var notes []string
	for _, path := range candidates {
		info, err := os.Stat(path)
		if err != nil || info.IsDir() || info.Size() == 0 {
			continue
		}
		session, err := extractSessionFromBolt(path)
		if err != nil {
			errs = append(errs, fmt.Sprintf("%s: %v", path, err))
			continue
		}
		if verbose {
			notes = append(notes, fmt.Sprintf("使用会话 %s（DC %d，AuthKeyID %x）", path, session.DCID, session.AuthID))
		}
		return session, path, notes, nil
	}

	if len(errs) > 0 {
		return nil, "", notes, fmt.Errorf("找到会话文件但解析失败：\n  %s", strings.Join(errs, "\n  "))
	}
	return nil, "", notes, fmt.Errorf(
		"未找到 tdl 登录会话。请先在 GUI 中登录，或用 --session 指定会话文件路径。\n已尝试：\n  %s",
		strings.Join(candidates, "\n  "),
	)
}
