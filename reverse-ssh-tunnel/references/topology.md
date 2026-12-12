# 两端角色判定（最容易搞反的一步）

## 先做判定，再动手

在**每台**机器上各跑一次：

```bash
ip -4 -o addr show scope global          # 真实网卡地址（不是 hostname -I 的缓存）
timeout 8 curl -s https://ifconfig.me    # 公网出口（可能失败，见下）
sshd -T | grep -E 'gatewayports|allowtcpforwarding|passwordauthentication'
ss -lntp | grep -E ':22\b|:10022'
```

判定规则：

| 现象 | 结论 |
|---|---|
| 网卡上直接是公网地址，且 `curl ifconfig.me` 与之相同 | 这台是 **B（公网机）** |
| 只有私有地址（10./172.16-31./192.168.），或出口 IP 属于 NAT 池且会变 | 这台是 **A（要被连进去的）** |
| `curl` 拿不到出口 IP、但能连出去 | 典型 NAT/白名单环境，仍属 A |

## 三个真实案例，说明名字有多不可靠

1. **"沙箱"其实就是公网机。** 有环境把 AI 运行容器和公网 VPS 说成两台机器，实际 `ip addr` 显示公网 IP 就绑在容器的 `ens17` 上，`curl` 出口也是它。此时 ①② 会塌缩成同机自连，必须重新判定。
2. **"目标机"日志里出现 `from=127.0.0.1` 被判失败。** 真相是 `-R` 的转发目标写了 `localhost:22`，被解析成 `::1`。
3. **容器重建后 hostname/IP 全变**（如 `b9ecebee4ae3` → `5ccb5720bb28`，`172.24.0.12` → `172.24.0.3`）。B 侧的 known_hosts 会因此失效，A 侧的 known_hosts 也会失效。

## 谁该主动连谁

**只有 A 能发起**。理由：A 没有公网入口，B 无法主动到达 A。所以：

```
A（主动出站）──①──> B        <- 建立隧道，B 上才出现监听口
B（连本地回环）──②──> 穿透到 A 的 sshd
```

任何"由 B 主动连 A"的写法都是错的，包括把 systemd unit 装在 B 上。

## 端口命名约定

- B 侧监听：`127.0.0.1:10022`（避开 22，且只绑回环）
- A 侧 sshd：`127.0.0.1:22`
- **不要**使用 `GatewayPorts yes`；不要监听 `0.0.0.0`
