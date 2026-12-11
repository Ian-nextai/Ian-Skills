---
name: cf-share
description: >-
  用 Cloudflare Quick Tunnel 给本地文件或单个目录生成临时公网下载链接（*.trycloudflare.com）。当聊天工具或 webhook 发不了附件、需要把一个报表 / 图片 / 压缩包临时发给别人下载，或任何只能通过 URL 交付文件的场景时使用。触发场景：发文件链接、临时公网下载地址、webhook 发不了文件、把本地文件变成链接、cloudflared 快速隧道。
---

# cf-share：把本地文件临时变成公网链接

用 Cloudflare Quick Tunnel 把本地一个文件或目录临时暴露成公网 URL，适合发给只能在聊天里贴文本、收不到附件的地方。

**核心原则：只暴露目标本身，用完立刻销毁。**

## 何时使用

- 聊天工具 / webhook 只能发文本，附件通道不可用
- 需要把本地报表（Excel、PDF、图片、压缩包）发给别人点链接下载
- 临时演示一份本地生成的 HTML / 静态文件

若对方能接收附件，或文件本来就在可分享的网盘上，不必启动本 skill。

## 用法

```bash
scripts/cf-share.sh <文件或目录> [端口]
```

脚本输出两行：

```
SHARE_URL=https://xxxx-xxxx.trycloudflare.com/report.xlsx
CLEANUP_CMD=kill <http_pid> <cf_pid>; rm -rf /tmp/cf-share.xxxx
```

- `SHARE_URL` 直接发给对方，或写进消息里。
- 对方下载完，执行 `CLEANUP_CMD` 销毁隧道，链接立即失效。

## 它做了什么

| 步骤 | 行为 |
|---|---|
| 1 隔离 | 在 `/tmp` 下建独立分享目录，文件软链进去、目录复制进去，**不暴露父目录** |
| 2 本地起服务 | `python3 -m http.server` 只绑 `127.0.0.1`，端口默认随机 |
| 3 建隧道 | `cloudflared tunnel --url` 指到这个本地端口，拿到 `trycloudflare.com` 域名 |
| 4 自检 | 先 curl 本地确认 200，再等日志里出现隧道地址，超时则报错并打印 cloudflared 日志 |

## 依赖

- `cloudflared`：默认找 `/usr/local/bin/cloudflared`，找不到就查 `PATH`；可用环境变量 `CLOUDFLARED_BIN` 指定
- `python3`、`curl`、`realpath`

安装 cloudflared（Linux x86_64 示例，其他架构换对应包）：

```bash
curl -L -o cloudflared https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64
chmod +x cloudflared && sudo mv cloudflared /usr/local/bin/
cloudflared --version
```

## 容易踩的坑

- **链接是公开的**：任何拿到 URL 的人都能下载。不要分享含密钥、账号或客户隐私的文件。
- **域名每次都不一样**：Quick Tunnel 不需要 Cloudflare 账号，但域名随机，重启即变，不能当固定地址用。
- **进程会常驻**：脚本成功后隧道继续在后台跑。同一台机器长期自动跑时，每次生成新链接前先清理上一次的进程，否则会越积越多。
- **依赖能直连 Cloudflare**：cloudflared 走 QUIC / HTTP2，设 `https_proxy` 通常不生效；网络受限时要另外解决出口。
- **报“获取隧道链接超时”**：先看脚本打印的 cloudflared 日志，多半是网络出不去或端口被占。

> ⚠️ 目录模式会复制整个目标目录再对外提供。分享大目录前先确认里面没有 `.env`、日志、备份之类的杂物。

## 返回给用户

拿到 `SHARE_URL` 后用 Markdown 链接返回，并提醒什么时候会失效：

```
[下载报表](https://xxxx-xxxx.trycloudflare.com/report.xlsx)（临时链接，下载完请告诉我，我会关掉）
```
