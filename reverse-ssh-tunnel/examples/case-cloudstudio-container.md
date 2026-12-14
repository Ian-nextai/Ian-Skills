# 实战案例：公网 VPS ← 反向隧道 ← 无公网 CloudStudio 容器

一次真实落地，含双方最终参数和踩过的坑。

## 双方信息

| | B 侧（公网机） | A 侧（目标，无公网入口） |
|---|---|---|
| 地址 | 公网 IP 直接绑在网卡 `ens17` | `eth0 172.24.0.x/24`，仅 NAT 出站 |
| 系统 | Debian 12 / OpenSSH 9.2p1 | Ubuntu 24.04.3 / 内核 6.6.117-*.tl4 |
| 初始化 | systemd | **无 systemd**（PID1 = docker-init → bash → supervisord） |
| 形态 | 长期 VPS | 云沙箱容器，**会被重建**（hostname/IP/host key 都变） |
| sshd | 22，`GatewayPorts no`，`AllowTcpForwarding yes` | 22，`PasswordAuthentication no`，`AllowUsers root` |
| 出口 | 固定公网 IP | 共享 NAT 池（两个不同出口 IP，会变） |

## 最终配置

B 侧 `~/.ssh/authorized_keys`（A 的隧道公钥，**没有 `from=`**）：

```
command="/bin/false",no-pty,no-agent-forwarding,no-X11-forwarding,no-user-rc,permitlisten="127.0.0.1:10022",permitopen="127.0.0.1:1" ssh-ed25519 AAAA...A target-tunnel
```

A 侧 `~/.ssh/authorized_keys`（B 的登录公钥）：

```
from="127.0.0.1,::1" ssh-ed25519 AAAA...B sandbox->target
```

A 侧隧道命令（`-R` 两端都写 `127.0.0.1`）：

```bash
ssh -N -T -F /dev/null -i /root/.ssh/tunnel_key \
  -o IdentitiesOnly=yes -o BatchMode=yes -o ExitOnForwardFailure=yes \
  -o ConnectTimeout=15 -o ServerAliveInterval=20 -o ServerAliveCountMax=3 \
  -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts_target \
  -R 127.0.0.1:10022:127.0.0.1:22 root@<B_IP>
```

B 侧登录：

```bash
ssh -p 10022 -i ~/.ssh/target_login -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=~/.ssh/known_hosts_tunnel \
    127.0.0.1 'hostname; uname -a; id'
```

## 踩过的坑（按发生顺序）

1. **角色搞反**：教程假设"沙箱无公网、VPS 有公网"，实际 `ip addr` 显示公网 IP 就在被称作"沙箱"的那台上。靠 `ip -4 addr` + `curl ifconfig.me` 才纠正。
2. **`from="127.0.0.1"` 拒绝**：`-R` 的转发目标写了 `localhost:22` → 解析成 `::1` → 日志
   `Authentication tried for root with correct key but not from a permitted host (host=::1, ip=::1, required=127.0.0.1)`。
   修法：转发目标写 `127.0.0.1:22`，且 `from="127.0.0.1,::1"`。
3. **`-L`/`-D` 的假阳性**：本地监听能起来、`/dev/tcp` 能连上，但一取 banner 就空 —— 限制在开通道时才判定，必须走真实数据通路测。
4. **`GatewayPorts yes` 是多余且有害的**：监听本来只在 127.0.0.1，开 yes 等于把内网 SSH 挂到公网网卡。
5. **supervisord 热加载导致 sshd 被连带重启**：`reloadConfig` 后隧道瞬断，日志出现 `connect_to 127.0.0.1 port 22: failed`（正好是 sshd 重启窗口）。加载后等 10 秒再验证。
6. **容器重建**：hostname `b9ecebee4ae3` → `5ccb5720bb28`，IP `.12` → `.3`，内核 `45.7` → `45.11.3`。supervisord 配置在重建后自动生效，隧道自己回来了；但 B 侧 known_hosts 需要用独立文件 + 重置入口。
7. **迷你镜像没有 `supervisorctl`**：只有 `supervisord` 二进制，改用 XML-RPC over unix socket 热加载（`scripts/supervisor-reload.py`）。

## 结论

能跑通的最小闭环 = 两把受限密钥 + `-R 127.0.0.1:10022:127.0.0.1:22` + 一行"能执行命令"的验证。
持久化和 known_hosts 治理决定了它能不能活过第一次重启/重建。

---

## 第二轮（2026-12）：从"能跑"到"能自己活过来"

第一轮做通了隧道，但运行几天后暴露出**运维期**的问题——这些在初次搭建时完全看不出来。

### 现象

| 时间 | 事件 |
|---|---|
| 12-12 | 两台都建好，手动 `setsid nohup` 拉起守护，验证通过 |
| 12-14 | WB2 的 uptime 归零（被平台重建），WB1 撑到 2 天 23 小时 |

### 根因（逐个查出来的）

**① 保活是假装的。**
WB1 上同时存在两个保活脚本：

```
keepalive.sh          25 秒一轮   <- 从未运行
keepalive-session.sh  3600 秒一轮 <- 在跑的只有这个
```

真正起作用的是间隔 1 小时的那个，等于没有。教训：**"脚本存在"≠"脚本在跑"**，
必须看心跳文件的时间戳在不在变。

**② 守护进程会变孤儿，占着 B 的端口。**
容器重启后，`ssh -R` 的父进程（守护）没了，它自己变成 `PPID=1` 的孤儿，
**继续占着 B 上的 10022/10023**。新起的守护无限报：

```
Error: remote port forwarding failed for listen port 10023
```

判据必须是 `PPID=1`，不能靠"名字像就杀"——正常工作的隧道其 PPID 指向守护。

**③ 重建脚本会掐断自己的控制通道。**
最危险的一个。脚本要重启隧道，而你正**通过那条隧道**登录：

```
你的 ssh ──> B:10022 ──> A 的 sshd
                    ^ 由 A 上那个 ssh -R 提供
```

脚本 kill 掉它 = 你自己掉线，后续步骤（启动守护、写 bootstrap）全不执行。
表现为"每次执行必断线、日志写一半"。

修法：检测 `$SSH_CONNECTION`，`setsid nohup env AREBUILD_DETACHED=1 bash "$0" <args> &`
转后台副本（PPID=1），前台立即返回。

**④ `pgrep -f` 判断进程永远为真。**

```bash
pgrep -f "/root/tunnel-remote.sh"   # 匹配到执行它的那条命令行本身
```

于是"启动守护"的逻辑认为已经在跑，实际什么都没启动。改成 pidfile + `kill -0`。

**⑤ 进程匹配 pattern 漏了 `/bin/` 前缀。**
实际命令行是 `bash /root/x.sh`（无 `/bin/`），而 pattern 写的是 `^/bin/bash`，永远匹配不到。

### 最终形态

| 交付物 | 位置 | 作用 |
|---|---|---|
| `a-rebuild.sh` | **B** `/root/tunnel/` | 投递源，一条命令重建全部 |
| `quickcard.md` | **B** `/root/tunnel/` | 按紧急程度组织的速查卡 |
| `recover.md` | **B** `/root/tunnel/` | 详细手册 |
| `tunnel-remote.sh` | A `/root/` | 脚本生成 |
| `keepalive.sh` | A `/root/` | 脚本生成 |
| `.rebuild-bootstrap.sh` | A `/root/` | 重启自愈（`/root` 未清空时用） |

重建后的验证序列（三项全过才算恢复）：

```bash
ps -eo pid,ppid,args | grep -E '[b]ash /root/(tunnel-remote|keepalive)'   # PPID=1
cat /root/.keepalive-heartbeat                                             # 时间戳在变
ssh -p 10022 -i target_login_1 127.0.0.1 'hostname'                        # 容器名
```

### 这一轮最大的教训

**初次搭建成功只完成了一半。** 容器类目标机的运维成本主要在：

1. 平台会回收闲置 → 必须心跳
2. `/root` 会清空 → 交付物必须在 B 上
3. 清理动作会伤到自己 → 必须 detach

这三条在"能连上"的那一天完全看不到，只有在跑了几天、遇到第一次重启后才会暴露。
