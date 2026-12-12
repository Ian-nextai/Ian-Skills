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
