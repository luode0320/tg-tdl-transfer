# tgm - Telegram 频道管理工具

tdl 是下载器，不具备写操作能力（`chat` 只有 `export` / `ls` / `users`）。本工具补齐两项能力：

- 新增频道（私有/公开）
- 批量设置管理员（支持细粒度权限）

**关键设计：复用 tdl 的登录态**，不需要二次扫码。

## 构建

```powershell
cd tools\tgm
go build -o tgm.exe .
```

国内网络建议设置代理源：

```powershell
$env:GOPROXY = "https://goproxy.cn,direct"
$env:GOSUMDB = "sum.golang.google.cn"
```

## 用法

```powershell
# 创建私有频道并设置多个管理员
tgm.exe channel create --title "备用频道" --admins "@alice,t.me/bob,123456789"

# 常规管理档位 + 额外开放封禁
tgm.exe channel create --title "运营频道" --admins "@alice" --preset standard --rights "ban_users=true"

# 公开频道
tgm.exe channel create --title "公开站" --public --username mystation --admins "@alice"

# 只校验参数，不实际创建
tgm.exe channel create --title "测试" --admins "@a,@b" --dry-run

# 程序调用：stdout 为纯 JSON，日志走 stderr
tgm.exe channel create --title "自动化" --admins "@a" --json
```

## 参数

| 参数 | 说明 |
|---|---|
| `--title` | 频道名称（必填） |
| `--about` | 频道简介 |
| `--public` / `--username` | 创建公开频道，需同时提供用户名 |
| `--admins` | 管理员列表，逗号分隔，支持 `@user`、`t.me/user`、数字 ID |
| `--preset` | 权限档位：`readonly` / `standard` / `full`（默认） |
| `--rights` | 细粒度覆盖，如 `ban_users=false,anonymous=true` |
| `--rank` | 管理员头衔 |
| `--session` | 指定 tdl 会话文件，默认自动探测 |
| `--proxy` | 代理，如 `socks5://127.0.0.1:7890` |
| `--timeout` | 整体超时秒数，默认 180 |
| `--json` | JSON 输出 |

## 权限档位

| 档位 | 权限 |
|---|---|
| `readonly` | 无管理权限（仅可见） |
| `standard` | 修改信息、发布/编辑/删除消息、邀请、置顶、管理通话 |
| `full` | 在 standard 基础上增加封禁用户、匿名发言、管理话题 |

细粒度权限项：`change_info`、`post_messages`、`edit_messages`、`delete_messages`、`ban_users`、`invite_users`、`pin_messages`、`manage_call`、`anonymous`、`manage_topics`。

## 会话复用原理

tdl 基于 `gotd/td`，会话存放在 bolt 文件 `{存储目录}/{命名空间}` 中，内容为：

```
session{"Version":1,"Data":{"Config":{...},"DC":5,"Addr":"","AuthKey":"<base64 256B>","AuthKeyID":"<base64 8B>","Salt":...}}
```

本工具直接读取该 JSON，并补上 gotd `session.Loader` 要求的外层 `{"Version":1,"Data":{...}}` 包装后注入内存存储。两个易错点：

1. **`Version` 必须为 1**。只序列化 `session.Data` 会导致 `Version=0`，`Loader` 返回 `ErrNotFound`，客户端改以空会话建连，服务端报 `AUTH_KEY_UNREGISTERED`（401）。
2. **会话来源要选对**。同一机器可能存在多份 tdl 会话，GUI 用 `app/.tdl/data`（`--storage` 重定向），tdl 默认用 `~/.tdl/data`。后者可能残留已失效的旧会话，必须优先使用项目内那份。

应用凭据默认使用 Telegram 官方桌面客户端（`2040` / `b18441a1ff607e10a989891a5462e627`），与 tdl 的 `desktop` 选项一致。

## 错误处理

- `FLOOD_WAIT (N)`：自动等待 N+1 秒后重试，最多 3 次
- `USER_NOT_MUTUAL_CONTACT`：Telegram 限制把非联系人设为管理员，需先互加好友
- `@username 不是用户`：目标为群组/频道/机器人，无法设为频道管理员
- 会话失效类错误统一提示重新扫码登录

## 已实测

| 场景 | 结果 |
|---|---|
| 私有频道创建 + 邀请链接 | 通过 |
| 公开频道 + 用户名 | 通过 |
| 管理员 `@username` 解析与授权 | 通过（`standard` 档位权限下发正确） |
| 管理员数字 ID 解析 | 通过（bot ID 被正确拒绝） |
| 细粒度权限覆盖 | 通过 |
| JSON 输出可解析 | 通过（stdout 纯净） |
| FLOOD_WAIT 自动重试 | 通过 |
