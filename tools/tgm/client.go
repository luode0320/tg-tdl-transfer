package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/gotd/td/session"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/telegram/dcs"
	"github.com/gotd/td/tg"
)

// Telegram 应用凭据。
// 说明：tdl 把所选应用标识存在 KV 的 "app" 键（值为 builtin/desktop），
// 凭据本身是 tdl 编译期常量。desktop 对应 Telegram 官方桌面客户端凭据，
// 沿用它可以与 tdl 已有会话保持同一应用身份，避免会话被判定为异常设备。
const (
	defaultAppID   = 2040
	defaultAppHash = "b18441a1ff607e10a989891a5462e627"
)

// ClientOptions 描述建连参数。
type ClientOptions struct {
	AppID       int
	AppHash     string
	Proxy       string
	DeviceModel string
	SystemVer   string
	AppVersion  string
}

// memorySessionStorage 实现 telegram.SessionStorage，把会话放在内存里。
// 本工具只读取 tdl 会话，不回写，避免与 tdl 争用同一份登录态。
type memorySessionStorage struct {
	data []byte
}

func (s *memorySessionStorage) LoadSession(_ context.Context) ([]byte, error) {
	return s.data, nil
}

func (s *memorySessionStorage) StoreSession(_ context.Context, data []byte) error {
	s.data = data
	return nil
}

// dialTimeoutMTProto 是单次 TCP 拨号上限，取自 gotd 自身默认值（mtproto 包 35 秒）。
// 显式写上是为了避免依赖库内默认值变化时行为漂移。
const dialTimeoutMTProto = 35 * time.Second

// newClient 依据 tdl 会话构建 gotd 客户端。
func newClient(sess *TgSession, opts ClientOptions) (*telegram.Client, error) {
	appID := opts.AppID
	if appID == 0 {
		appID = defaultAppID
	}
	appHash := opts.AppHash
	if appHash == "" {
		appHash = defaultAppHash
	}

	sessionBytes, err := marshalSessionData(sess)
	if err != nil {
		return nil, err
	}

	device := telegram.DeviceConfig{
		DeviceModel:    firstNonEmpty(opts.DeviceModel, "Desktop"),
		SystemVersion:  firstNonEmpty(opts.SystemVer, "Windows 10"),
		AppVersion:     firstNonEmpty(opts.AppVersion, "4.16.8"),
		SystemLangCode: "zh",
		LangCode:       "zh",
	}

	options := telegram.Options{
		SessionStorage: &memorySessionStorage{data: sessionBytes},
		Device:         device,
		DC:             sess.DCID,
		UpdateHandler:  telegram.UpdateHandlerFunc(noopUpdateHandler),
		// DialTimeout 只覆盖"建连"这一段：TCP 拨号 + 密钥交换。没有它，连接卡住时
		// 客户端会一直重试到整个任务 ctx 到期，外部表现就是进度停在"已加载会话"。
		DialTimeout: dialTimeoutMTProto,
	}

	// 2. 代理通过自定义 Resolver 注入：dcs.Plain 支持替换底层 TCP 拨号函数。
	if opts.Proxy != "" {
		dial, err := parseProxyURL(opts.Proxy)
		if err != nil {
			return nil, err
		}
		options.Resolver = dcs.Plain(dcs.PlainOptions{
			Dial: func(ctx context.Context, network, addr string) (net.Conn, error) {
				return dial(network, addr)
			},
		})
	}

	return telegram.NewClient(appID, appHash, options), nil
}

// marshalSessionData 把 TgSession 转成 gotd 可识别的会话字节流。
//
// 关键点：gotd 的 session.Loader 读取的是 jsonData{Version, Data} 外层包装，
// 其中 Version 必须等于 latestVersion(1)。只序列化 session.Data 会得到 Version=0，
// Loader 随即返回 ErrNotFound，客户端改以空会话建连，服务端则报
// AUTH_KEY_UNREGISTERED（401）。这里必须补全外层包装。
func marshalSessionData(sess *TgSession) ([]byte, error) {
	data := session.Data{
		DC:        sess.DCID,
		Addr:      sess.Addr,
		AuthKey:   sess.AuthKey,
		AuthKeyID: sess.AuthID,
		Salt:      sess.Salt,
	}

	// 1. 带上 tdl 原始 Config：ThisDC 决定客户端认为自己所在的数据中心，
	//    DCOptions 提供可连接的服务器列表。
	if len(sess.RawConfig) > 0 {
		var cfg session.Config
		if err := json.Unmarshal(sess.RawConfig, &cfg); err == nil {
			data.Config = cfg
		}
	}
	if data.Config.ThisDC == 0 {
		data.Config.ThisDC = sess.DCID
	}

	// 2. 外层结构与 session.Loader 的 jsonData 保持一致。
	wrapped := struct {
		Version int          `json:"Version"`
		Data    session.Data `json:"Data"`
	}{
		Version: 1,
		Data:    data,
	}

	raw, err := json.Marshal(wrapped)
	if err != nil {
		return nil, fmt.Errorf("序列化会话失败：%w", err)
	}
	return raw, nil
}

func noopUpdateHandler(context.Context, tg.UpdatesClass) error { return nil }

// runWithClient 建立连接并执行回调，统一处理连接生命周期与登录有效性。
func runWithClient(ctx context.Context, sess *TgSession, opts ClientOptions, fn func(context.Context, *telegram.Client) error) error {
	return runWithClientLog(ctx, sess, opts, nil, fn)
}

// runWithClientLog 与 runWithClient 相同，但会把建连阶段写进日志。
//
// 为什么需要：建连（TCP + 密钥交换 + 首个 Self 请求）在代理不稳时可能耗掉几十秒，
// 期间没有任何输出，用户只能看到界面"卡住不动"。把每个阶段打出来，才能区分
// "卡在建连"和"卡在业务请求"。
func runWithClientLog(ctx context.Context, sess *TgSession, opts ClientOptions, logf func(string, ...any), fn func(context.Context, *telegram.Client) error) error {
	client, err := newClient(sess, opts)
	if err != nil {
		return err
	}
	if logf != nil {
		logf("正在连接 Telegram（DC %d）…", sess.DCID)
	}

	return client.Run(ctx, func(ctx context.Context) error {
		// 1. 不依赖 Auth().Status：它面向新登录流程，对导入的外部会话可能返回未授权。
		//    直接调用 account.getUsers / users.getFullUser 更能反映会话的真实可用性。
		self, err := client.Self(ctx)
		if err != nil {
			classified := classifyAuthError(err)
			if classified != err {
				return classified
			}
			return fmt.Errorf("会话不可用（DC %d）：%w", sess.DCID, err)
		}
		if self == nil || self.ID == 0 {
			return fmt.Errorf("会话未授权（DC %d）：请先在 GUI 中重新扫码登录", sess.DCID)
		}
		if logf != nil {
			logf("连接就绪（账号 %d）", self.ID)
		}
		return fn(ctx, client)
	})
}

// classifyAuthError 把 MTProto 鉴权类错误翻译成可操作提示。
func classifyAuthError(err error) error {
	if err == nil {
		return nil
	}
	msg := err.Error()
	switch {
	case strings.Contains(msg, "AUTH_KEY_UNREGISTERED"):
		return fmt.Errorf("会话密钥已在服务端注销（AUTH_KEY_UNREGISTERED），需要在 GUI 中重新扫码登录")
	case strings.Contains(msg, "AUTH_KEY_DUPLICATED"):
		return fmt.Errorf("会话被判定为异常设备（AUTH_KEY_DUPLICATED），需要在 GUI 中重新扫码登录")
	case strings.Contains(msg, "SESSION_REVOKED"):
		return fmt.Errorf("会话已被撤销（SESSION_REVOKED），需要在 GUI 中重新扫码登录")
	case strings.Contains(msg, "AUTH_KEY_INVALID"):
		return fmt.Errorf("会话密钥无效（AUTH_KEY_INVALID），可能被其它进程覆盖，请在 GUI 中重新扫码登录")
	case strings.Contains(msg, "USER_DEACTIVATED"):
		return fmt.Errorf("账号已被注销（USER_DEACTIVATED）")
	case strings.Contains(msg, "connection refused"), strings.Contains(msg, "i/o timeout"), strings.Contains(msg, "no such host"):
		return fmt.Errorf("网络无法连接 Telegram（%v）。如果当前网络需要代理，请加 --proxy socks5://127.0.0.1:端口", err)
	default:
		return err
	}
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
