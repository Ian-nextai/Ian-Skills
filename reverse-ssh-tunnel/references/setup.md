# 分步执行清单

约定：`B` = 有公网入口的机器，`A` = 无公网/仅 NAT 出站的目标机。命令中的 `<B_IP>` `<USER>` 按实际替换。

## 0. 前置检查

```bash
# B 侧
sshd -T | grep -E 'gatewayports|allowtcpforwarding|passwordauthentication|permitrootlogin'
# 期望: gatewayports no / allowtcpforwarding yes
ss -lntp | grep 10022            # 必须为空，否则 -R 会因端口占用失败
```

## 1. B 侧：生成"B 登 A"的密钥

```bash
umask 077; cd ~/.ssh
[ -f target_login ] || ssh-keygen -t ed25519 -N '' -f target_login -C "B->A $(date +%F)"
cat target_login.pub              # 交给 A 侧，追加到 A 的 authorized_keys
```

## 2. A 侧：收 B 的公钥，并生成"出站用"密钥

```bash
mkdir -p ~/.ssh && chmod 700 ~/.ssh

# 2a. 允许 B 登进来（B 的连接经隧道后源地址是 A 自己的回环）
grep -q "$(cat /path/to/target_login.pub | awk '{print $2}')" ~/.ssh/authorized_keys 2>/dev/null || \
  printf '%s\n' 'from="127.0.0.1,::1" ssh-ed25519 AAAA...B_PUBKEY... B->A' >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys

# 2b. 出站隧道专用密钥（私钥留在 A）
[ -f ~/.ssh/tunnel_key ] || ssh-keygen -t ed25519 -N '' -f ~/.ssh/tunnel_key -C target-tunnel
cat ~/.ssh/tunnel_key.pub         # 交给 B 侧
```

> `from="127.0.0.1,::1"` 是给 **B→A 那一跳**用的，因为 B 是从 A 的回环发起的连接。
> 若 A 的 sshd 只监听 IPv4（`AddressFamily inet`），写 `from="127.0.0.1"` 即可。

## 3. B 侧：把 A 的公钥加进去，且必须受限

追加到 `~/.ssh/authorized_keys` 的**一整行**（不要加 `from=`，见下）：

```
command="/bin/false",no-pty,no-agent-forwarding,no-X11-forwarding,no-user-rc,permitlisten="127.0.0.1:10022",permitopen="127.0.0.1:1" ssh-ed25519 AAAA...A_PUBKEY... target-tunnel
```

各选项作用：

| 选项 | 作用 |
|---|---|
| `command="/bin/false"` | 有会话请求就立刻失败（`-N` 不受影响） |
| `no-pty` / `no-agent-forwarding` / `no-X11-forwarding` / `no-user-rc` | 关掉一切与转发无关的能力 |
| `permitlisten="127.0.0.1:10022"` | 只允许开这一个远端监听口 |
| `permitopen="127.0.0.1:1"` | 用一个不可达端口占位，等于禁止 `-L` |
| **不加 `from=`** | A 的源地址是 NAT 出口且会变，加了必被拒 |

## 4. A 侧：起隧道（先手动验证）

```bash
ssh -N -T \
  -o BatchMode=yes -o ExitOnForwardFailure=yes \
  -o ServerAliveInterval=20 -o ServerAliveCountMax=3 \
  -o StrictHostKeyChecking=accept-new \
  -i ~/.ssh/tunnel_key \
  -R 127.0.0.1:10022:127.0.0.1:22 \
  root@<B_IP>
```

- `-N` 只转发不开 shell；`-T` 不要 PTY
- `-R` 的**两端都写 `127.0.0.1`**，避免 `::1` 歧义
- `ExitOnForwardFailure=yes` 让端口占用/授权失败时立刻报错，而不是静默挂着

## 5. B 侧：验证（必须能执行命令）

```bash
ss -lntH | grep 10022                                   # 有监听
ssh -p 10022 -i ~/.ssh/target_login -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile=~/.ssh/known_hosts_tunnel \
    127.0.0.1 'hostname; uname -a; id'
```

四条都过才算通：监听在、能认证、能执行、退出码 0。

## 6. 持久化

见 SKILL.md 的持久化表；模板在 `scripts/`。

## 排错对照表

| 现象 | 原因 | 处理 |
|---|---|---|
| `remote port forwarding failed for listen port 10022` | `permitlisten` 不含该端口，或 B 上端口被占 | 广播授权行 / `ss -lntp` 查占用 |
| B 上无监听，A 侧 `Permission denied (publickey)` | A 的公钥未加到 B，或加错机器 | 核对 `ssh-keygen -lf` 指纹 |
| 有监听但登录失败，A 侧日志 `not from a permitted host` | A 的 `authorized_keys` 里 `from=` 只写了 `127.0.0.1`，实际是 `::1` | 改 `from="127.0.0.1,::1"` |
| 有监听、`-vv` 已显示 `Server host key:` 但仍 `Permission denied (publickey)` | **公钥字节在传递中抄错**（0/O、I/l、H/h），或 `from=` 不匹配，或权限/属主不对 | 先比指纹：发送侧 `ssh-keygen -y -f 私钥 \| ssh-keygen -lf -`，接收侧 `ssh-keygen -lf authorized_keys`，不一致就重贴 |
| 有监听但 `Connection reset` | A 的 sshd 正在重启/未就绪 | 等几秒重试；查 A 侧是否有守护脚本在重启 sshd |
| 隧道断了不恢复 | 无持久化 | 按持久化表处理 |
| 重建后 host key 报错 | 目标容器换了 host key | `ssh-keygen -R "[127.0.0.1]:10022" -f ~/.ssh/known_hosts_tunnel` |
| 重建后 A 侧配置全丢（含你放进去的重建脚本） | 容器重建抹盘 | 重建脚本要存在 B 上：`scripts/a-side-rebuild.sh` |

分段判据（隧道 / KEX / 认证 / 执行）与完整决策树见 `troubleshooting.md`。

