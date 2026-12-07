package main

import (
	"bufio"
	"encoding/base64"
	"fmt"
	"net"
	"net/url"
	"strings"
	"time"

	"golang.org/x/net/proxy"
)

// parseProxyURL 把 tdl 风格代理地址转成拨号器。
// 支持 socks5://、http://、https://，可带 username:password。
func parseProxyURL(raw string) (func(network, addr string) (net.Conn, error), error) {
	text := strings.TrimSpace(raw)
	if text == "" {
		return nil, nil
	}

	u, err := url.Parse(text)
	if err != nil {
		return nil, fmt.Errorf("代理地址解析失败（%q）：%w", raw, err)
	}

	// 1. 允许省略协议前缀，按 socks5 处理。
	if u.Scheme == "" || !strings.Contains(text, "://") {
		u, err = url.Parse("socks5://" + text)
		if err != nil {
			return nil, fmt.Errorf("代理地址解析失败（%q）：%w", raw, err)
		}
	}

	scheme := strings.ToLower(u.Scheme)
	host := u.Host
	if host == "" {
		return nil, fmt.Errorf("代理地址缺少主机：%q", raw)
	}
	if _, _, err := net.SplitHostPort(host); err != nil {
		return nil, fmt.Errorf("代理地址缺少端口（应为 host:port）：%q", raw)
	}

	switch scheme {
	case "socks5", "socks5h":
		var auth *proxy.Auth
		if u.User != nil {
			password, _ := u.User.Password()
			auth = &proxy.Auth{User: u.User.Username(), Password: password}
		}
		dialer, err := proxy.SOCKS5("tcp", host, auth, proxy.Direct)
		if err != nil {
			return nil, fmt.Errorf("构建 SOCKS5 代理失败：%w", err)
		}
		return func(network, addr string) (net.Conn, error) {
			return dialer.Dial(network, addr)
		}, nil

	case "http", "https":
		// 2. MTProto 需要到 Telegram DC 的原始 TCP 长连接，因此必须走 CONNECT 隧道，
		//    不能简单替换目标地址，否则协议帧会被代理当成 HTTP 请求解析。
		authHeader := ""
		if u.User != nil {
			password, _ := u.User.Password()
			token := base64.StdEncoding.EncodeToString([]byte(u.User.Username() + ":" + password))
			authHeader = "Proxy-Authorization: Basic " + token + "\r\n"
		}
		proxyAddr := host
		return func(network, addr string) (net.Conn, error) {
			if !strings.HasPrefix(network, "tcp") {
				return nil, fmt.Errorf("HTTP 代理仅支持 TCP 连接，收到 %s", network)
			}
			dialer := net.Dialer{Timeout: 30 * time.Second}
			conn, err := dialer.Dial("tcp", proxyAddr)
			if err != nil {
				return nil, fmt.Errorf("连接代理 %s 失败：%w", proxyAddr, err)
			}

			request := "CONNECT " + addr + " HTTP/1.1\r\n" +
				"Host: " + addr + "\r\n" +
				authHeader +
				"Proxy-Connection: Keep-Alive\r\n\r\n"
			if _, err := conn.Write([]byte(request)); err != nil {
				_ = conn.Close()
				return nil, fmt.Errorf("向代理发送 CONNECT 失败：%w", err)
			}

			reader := bufio.NewReader(conn)
			statusLine, err := reader.ReadString('\n')
			if err != nil {
				_ = conn.Close()
				return nil, fmt.Errorf("读取代理响应失败：%w", err)
			}
			if !strings.Contains(statusLine, " 200 ") {
				_ = conn.Close()
				return nil, fmt.Errorf("代理拒绝建立隧道：%s", strings.TrimSpace(statusLine))
			}
			// 3. 丢弃剩余响应头，之后连接即为纯 TCP 隧道。
			for {
				line, err := reader.ReadString('\n')
				if err != nil {
					_ = conn.Close()
					return nil, fmt.Errorf("读取代理响应头失败：%w", err)
				}
				if line == "\r\n" || line == "\n" {
					break
				}
			}
			return conn, nil
		}, nil

	default:
		return nil, fmt.Errorf("不支持的代理协议：%s（支持 socks5 / http / https）", scheme)
	}
}
