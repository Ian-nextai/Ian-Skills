---
name: reverse-ssh-tunnel
description: 用 SSH 反向隧道让一台有公网 IP 的 Linux 主动"反向"连进无公网/仅 NAT 出站的机器（容器、局域网主机、内网服务器），从而在公网侧用 localhost:端口 直接 SSH 过去。当用户提到反向隧道、内网穿透、把内网/局域网的 SSH 暴露到公网、无公网机器远程运维、-R 转发、或容器/云沙箱（无 systemd、会被重建）里做隧道保活时使用。也覆盖"只让公网机控制内网机、内网机不得反向接触公网机"的权限隔离诉求。
---

# 公网 Linux 反向隧道连接局域网 SSH

## 一句话原理

**由"没有入口"的那一端主动连出去，在公网机上开一个监听口，再把该口的流量送回来。**

```
[无公网机器 A]  ──① 主动出站 SSH──>  [公网机器 B]
  私钥 A 留在 A                     B 只存公钥 A（受限：permitlisten）
                                   B 监听 127.0.0.1:10022
[B]  ──② ssh -p 10022 -i keyB 127.0.0.1──>  [A 的 sshd:22]
  私钥 B 留在 B                     A 只存公钥 B（受限：from）
```

**两把密钥、两个方向，缺一不可。** 只配一把会出现"两边都显示配置好了、实际连不上"：

| 缺什么 | 具体症状 |
|---|---|
| 缺 ①（A 的密钥） | B 上 `ss -ltnp` 看不到 10022；A 侧日志 `Permission denied (publickey)` |
| 缺 ②（B 的密钥） | 10022 有监听，但登录报 `Permission denied (publickey)`，A 侧 sshd 日志会写 `not from a permitted host` 或直接拒 |

先读 `references/topology.md` 确认两端角色（最容易搞反的地方），再按 `references/setup.md` 逐条执行。

## 最容易踩的坑（都有实测证据）

1. **公钥在跨机器传递时被抄错。** base64 里 `0`/`O`、`I`/`l`、`H`/`h` 极易混淆，**改一个字符就是另一把钥匙**，
   而 sshd 只会平静地回 `Permission denied (publickey)`。实测案例：手抄时错 3 个字符，
   发送侧指纹 `SHA256:zvOApc…`、接收侧算出 `SHA256:e81+2N…`，两边各自"验证通过"、链路永远不通。
   **规矩：公钥与指纹一律复制不许手打；写入后必须 `ssh-keygen -lf` 自证指纹一致**，对不上就先怀疑字节，
   不要怀疑 sshd 配置或算法。详见 `references/troubleshooting.md` 第 1 节。
2. **`from=` 不要加在"出站那一跳"的密钥上。** 出站方源地址是它的 NAT 出口（会变），不是 127.0.0.1。实测拒绝：
   `Authentication tried for root with correct key but not from a permitted host (host=::1, ip=::1, required=127.0.0.1)`
3. **`localhost` 可能解析成 `::1`，而 `-R` 只监听了 IPv4。** 所有连接与转发目标一律显式写 `127.0.0.1`；对端 `from=` 若必须写，就写 `from="127.0.0.1,::1"`。
4. **`GatewayPorts` 保持 `no`。** 监听只在公网机的 127.0.0.1 上，本来就够用；开 `yes` 等于把内网 SSH 直接挂到公网网卡。
5. **清理旧隧道时绝对不要用 `pkill -f "ssh ... <B_IP>"`。** 你**当前这条登录会话**的命令行里
   同样含有 `<B_IP>`（因为你正是通过隧道 `-p 10022 ... 127.0.0.1` 进来的，
   或正在 B 上执行命令），`pkill -f` 匹配的是完整命令行，会把自己一起杀掉：
   结果**隧道和你唯一的入口同时消失**，且 A 侧没有别的通道可救。
   实测一次：一条 `pkill` 后 10022/10023 双双失联，只能人工回容器重启。
   **正确做法**：先 `pgrep -af tunnel-aliyun` 拿到 supervisor 的 PID，再 `kill <PID>`；
   或者给脚本名加前缀用 `pgrep -f '^/bin/bash /root/tunnel'` 精确匹配。
   不要用 `[s]sh` 的括号技巧——它对 ssh **客户端**命令行无效，因为你自己那行里就有 IP。
6. **启动常驻进程必须脱离会话，否则窗口一关就断。** 前台 `ssh -N -R` 在终端关闭时收到 SIGHUP 即退出。
   一律 `setsid nohup /root/tunnel.sh >/dev/null 2>&1 </dev/null &` 再 `disown`，
   并用 `flock -n` 保证单实例（重复执行不会起第二份）。
7. **zsh 的 bracketed paste 会污染粘贴内容。** 粘贴多行脚本时终端可能插入 `^[[200~` / `200~`，
   导致 `zsh: bad pattern:` 且命令被拆成几段执行、静默失败。**给用户的命令一律要求逐条手动输入**，
   或提示先执行 `unset zle_bracketed_paste` 再粘贴。
8. **两台目标机必须用不同的 `-R` 端口。** 第二台会报 `remote port forwarding failed for listen port 10022`，
   而 `ExitOnForwardFailure=yes` 会让它直接退出、看起来像"连不上"。约定 10022/10023/… 顺延。

## 不要用这些"看起来能用"的验证方式

- `-L`/`-D` 的本地监听能起来**不代表被授权**——SSH 的限制在**开通道时**才判定。必须走真实数据通路（连上去看有没有 banner / 能不能执行命令）。
- 只看 `ss` 有没有监听，会漏掉"监听在但没有完整登录链路"的情况。最低验证标准是**在 B 上跑一条命令并拿到输出**。
- 只看某一端的日志下结论。用**客户端 `-vv` 的三行**定位卡点最可靠：`kex: host key algorithm:` → `Server host key:` → `Authentications that can continue:`。
  有了后两行就说明 KEX 已经成功，问题必然在认证/授权，**不可能是算法协商**。
- 拿自己为"演示故障"而制造的日志当证据（例如在 A 上跑 `ssh -o HostKeyAlgorithms=sk-ssh-ed25519@openssh.com …` 留下的 `Their offer: sk-*`）。
  日志每条都要能对上**时间戳 + 源端口**，对不上的不是这次故障产生的。

## 分阶段工作流

1. **定角色**：确认哪台有公网入口（B）、哪台是目标（A）。用 `ip -4 addr` + `curl ifconfig.me` 双确认；很多环境里"沙箱"其实就是公网那台，别照抄教程里的名字。
2. **B 侧准备**：生成 `target_login`（B 登 A 用），把 A 的受限公钥写进 `authorized_keys`（`permitlisten="127.0.0.1:端口"`），确认 `gatewayports no`、`allowtcpforwarding yes`。
3. **A 侧准备**：生成 `tunnel_key`（A 出站用），把 B 的公钥写进 A 的 `authorized_keys`（`from="127.0.0.1,::1"`）。
   **两侧写入后都跑一次 `ssh-keygen -lf` 并互相比对指纹**——这是最省时间的一步，跳过后可能在"配置看起来全对"里泡一小时。
4. **A 侧起隧道**：`ssh -N -T -o ExitOnForwardFailure=yes -R 127.0.0.1:10022:127.0.0.1:22 ...`
5. **B 侧验证**：`ssh -p 10022 -i target_login 127.0.0.1 'hostname; id'`，并确认打印的是**对端**的 hostname。
6. **做持久化**（见下）：这一步不做，机器一重启就得人工再拉一次。
7. **做保活**：容器类目标机没有保活会被平台回收，见「保活」一节。
8. **写重建脚本并存在 B 上**：A 是容器时，重建会连脚本一起抹掉（见"易变环境"一节）。

细节命令见 `references/setup.md`；受限公钥的完整选项清单见 `references/hardening.md`；
分段排错（四段判据 + 决策树）见 `references/troubleshooting.md`。

多台目标机时直接用脚本，别手抄：

```bash
# B 侧，每台跑一次
bash scripts/b-side-onboard.sh wb1 10022
bash scripts/b-side-onboard.sh wb2 10023

# A 侧，改好顶部 4 个变量后
setsid nohup /root/tunnel-112_124_37_78.sh >/dev/null 2>&1 </dev/null &
disown
tail -2 /root/tunnel-112_124_37_78.log   # 必须看到 "supervisor started pid=..."
```

脚本模板：`scripts/a-side-tunnel-multi.sh`（A 侧守护）、`scripts/b-side-onboard.sh`（B 侧开户）。

## 持久化：先看对端有没有 systemd

| 对端情况 | 做法 |
|---|---|
| 有 systemd | `Restart=always` 的 unit（模板见 `scripts/target-tunnel.service`），`systemctl enable --now` |
| 容器内无 systemd，但 PID1 是 supervisord | 写一个 `[program:xxx]` 到它的 include 目录（模板见 `scripts/reverse-tunnel.conf`），用 XML-RPC 热加载，**不要重启 supervisord**（它常是 PID1 后代，重启会带走整个容器） |
| 什么都没有 | `flock -n` 单实例 + `while :; do ssh ...; sleep 5; done` 的循环脚本（见 `scripts/tunnel.sh`），`setsid nohup` 拉起 |

**热加载 supervisord 会连带重启某些 program group，可能把 sshd 一起带走**（实测导致隧道瞬断、报 `connect_to 127.0.0.1 port 22: failed`）。加载后等 10 秒再验证。

## 保活：容器会被平台回收，和隧道重连是两件事

云沙箱有**三种**独立的死亡方式，必须分别对付，**互不替代**：

| 死亡方式 | 症状 | 对付手段 |
|---|---|---|
| ① 平台回收闲置沙箱 | 整个容器消失，所有进程一起没 | **心跳保活脚本** |
| ② 容器被重建 | 新 hostname，`/root` 清空 | 重建脚本存 **B** 上 |
| ③ 隧道进程自己退出 | 容器还在，B 上端口消失 | flock 循环重连 |

**只做 ③ 的话沙箱照样被回收；只做 ① 的话隧道断了不会自己回来。**

### 第四种死亡：容器重启但 `/root` 保留 → 需要真正的自启

这是最容易漏掉的一种：容器重启后 `/root` 还在（脚本、密钥都在），
但**所有进程都没了**。如果守护只是手动 `setsid` 拉起的，不会自己回来。

**实测**：WB1 容器 12-14 12:11 重启，守护直到 20:05 才被手动拉起——中间断了 8 小时。
WB2 在 12-16 09:10 重启，watchdog 连续 10 次报 DOWN，直到用户手动跑 bootstrap 才恢复。

**唯一可靠的解法：交给容器里的 supervisord 托管。**

```bash
# 1) 把 conf 放到 include 目录（路径带 %(ENV_XXX)s，要展开）
#    见 scripts/reverse-tunnel-supervisor.conf
# 2) 迁移（会停掉手动守护 → 热加载 → 验证）
setsid nohup bash /root/migrate-to-supervisor.sh >/root/migrate.log 2>&1 </dev/null &
```

验证标准：守护进程的 **PPID 等于 supervisord 的 pid**，不是 1：

```bash
ps -eo pid,ppid,args | grep -E '[b]ash /root/(tunnel-remote|keepalive)'
#  228171      62 /bin/bash /root/tunnel-remote.sh   ← 62 = supervisord
#  228172      62 /bin/bash /root/keepalive.sh
```

**再验证一次自动拉起**：`kill <tunnel pid>`，10 秒内应出现新 pid（PPID 仍 62）。

> ⚠️ **迁移后要检查孤儿 `ssh -R`**：停掉手动守护时，它的 `ssh -R` 子进程会变成
> `PPID=1` 的孤儿继续占着端口，新隧道永远报 `remote port forwarding failed`。
> 此时端口看起来"通"（其实是孤儿在顶），一旦孤儿死了就全断。
> 诊断：`ps -eo pid,ppid,args | grep "ssh -N -T"` 看有没有 PPID=1 的。
> 清理：`kill <孤儿pid>`（detach 执行，否则断自己会话）。
> `scripts/migrate-to-supervisor.sh` 已内置这步。详见 `references/keepalive.md` §8。

> ⚠️ **配置必须放进持久的 include 目录**：supervisord 的 include 行可能有
> **两个**目录，其中一个（`%ENV` 展开的平台目录）**容器重建时会被清空**。
> 实测 WB1 因此断了 39 小时（watchdog 告警 474 次）。
> 判断持久性的方法：看目录里有没有 **mtime 早于本次容器启动**的文件。
> 常见持久目录是 `/usr/local/share/supervisor/`，**两个都放最保险**：
> ```bash
> cp /root/reverse-tunnel-supervisor.conf /usr/local/share/supervisor/
> cp /root/reverse-tunnel-supervisor.conf "$IDE_EDITOR_SERVER_DIR"run/supervisord-conf/
> ```
> 详见 `references/keepalive.md` §8。

> 迁移脚本**必须 detach**（它要停掉你正在用的隧道）。
> 具体做法与 `scripts/migrate-to-supervisor.sh` 的实现见
> `references/keepalive.md` §8。

心跳脚本要**同时**制造 CPU / 网络 / IO 三种活动（不同平台的闲置判定维度不同），间隔宁短勿长（25–60 秒）：

```bash
setsid nohup /root/keepalive.sh >/dev/null 2>&1 </dev/null &
disown
```

`curl` **必须带 `--max-time`**，否则网络卡住时整个循环停摆——进程还在、心跳不动，是最隐蔽的失效。

**验证不能只看进程在不在**，要看心跳时间戳是否在更新：

```bash
stat -c '%y' /root/.keepalive-heartbeat
sleep 35
stat -c '%y' /root/.keepalive-heartbeat    # 必须变了
```

多台 A 时，**在 B 上一并巡检**，且要能区分故障类型：

```bash
./scripts/check-tunnels.sh
# [WB1] OK     host=a1c0ffee1234 uptime=2.9d
# [WB2] REBUILT  hostname 变了：b2deadbeef5678 -> c3f00dba9876
```

端口无监听 = 隧道断或容器没了；端口在但登录失败 = A 侧 sshd 问题；
登录成功但 hostname 变了 = **容器重建**，不是隧道问题。

### 定时巡检：心跳证明不了隧道通

**心跳和巡检是两件事，缺一不可：**

| | 心跳（A 侧） | 巡检（B 侧） |
|---|---|---|
| 证明什么 | 容器活着、没被回收 | **隧道真的能通** |
| 能发现隧道断吗 | ❌ 不能 | ✅ 能 |
| 能发现容器没了吗 | 不能（自己也没了） | ✅ 能 |

实测教训：WB1 隧道在 09:33 断了，心跳一直正常跳（容器活着），
**到 20:00 用户来问才发现，空了近 10 小时**。

在 B 上装 cron，每 5 分钟跑一次：

```cron
*/5 * * * * /root/tunnel/tunnel-watchdog.sh >>/root/tunnel/watchdog-cron.log 2>&1
```

脚本输出三档状态，退出码可直接用于告警：

| 状态 | 判据 | 退出码 |
|---|---|---|
| `OK` | 端口在 + 能登录 + hostname 未变 | 0 |
| `DEGRADED` | 能登录但 hostname 变了（容器重建，需尽快跑重建） | 1 |
| `DOWN` | 端口无监听 或 登录失败 | 2 |

告警用 `ALERT_CMD` 钩子，防抖用 `ALERT_AFTER`（默认连续 2 次才告警）：

```bash
ALERT_CMD='logger -t tunnel' ALERT_AFTER=2 /root/tunnel/tunnel-watchdog.sh
```

**验证 cron 真的在跑**：等过一个整 5 分钟点，看 `watchdog-cron.log` 有没有新行——
只看 `crontab -l` 的内容不算数。

**注意**：巡检**不能自动修复隧道**。A 在 NAT 后，B 无法主动连它；
真正的自愈要靠 A 侧进程托管（supervisord/systemd），见下。

完整说明见 `references/keepalive.md` §7，脚本见 `scripts/tunnel-watchdog.sh`。

### 持久化选型：多台目标机时的命名与隔离

一台公网机对多台 A 时，按「一台一个 supervisor、一台一个端口」拆开，不要复用：

| 资源 | 约定 | 为什么 |
|---|---|---|
| 监听口 | `10022`、`10023`、`10024`… 顺延 | 同一端口只能被一个 `-R` 占用，第二个会直接失败退出 |
| 守护脚本 | `/root/tunnel-<B别名>-<A别名>.sh` | 名字不同才能精确匹配（**不要用 pgrep 判断，见下**） |
| pid 文件 | `/var/run/tunnel-<A别名>.pid` | 判断"是否在跑"的主依据，比进程名匹配可靠 |
| 锁文件 | `/var/run/ssh-tunnel-<A别名>.lock` | `flock` 必须按实例分锁，共用锁会让第二台静默不启动（`flock -n 9 \|\| exit 0` 直接返回 0，看起来"成功"其实没跑） |
| 日志 | `/root/tunnel-<A别名>.log` | 混在一起排障时分不清是谁在重连 |

> `flock -n ... || exit 0` 的静默退出是个隐蔽陷阱：脚本返回 0、终端没有任何输出，
> 管理员会误以为已启动。给脚本加一行可辨识的启动日志（含 `pid`）能立刻分辨"已在运行"与"从未启动"。

#### 判断"进程是否在跑"：别用 `pgrep -f` / `pkill -f`

这是本 skill 里**最容易致残**的一个细节，实测栽过两次：

```bash
pgrep -f "/root/tunnel-remote.sh"     # ❌ 永远返回真：匹配到执行它的那条命令行本身
pkill  -f "ssh ... <B_IP>"            # ❌ 会杀掉你自己当前的登录会话
```

`-f` 匹配的是**完整命令行**，而执行判断的那条命令，其命令行里就含有被匹配的字符串。
`[s]sh` 的方括号技巧只防"匹配到 grep 自己"，防不了"匹配到你这个 shell"。

**正确做法**（三选一，按可靠性排序）：

```bash
# ① pid 文件 + kill -0（最可靠）
[ -f /var/run/tunnel-$LABEL.pid ] && kill -0 "$(cat /var/run/tunnel-$LABEL.pid)" 2>/dev/null && echo RUNNING

# ② ps + awk 双重过滤（awk 自身会被 !/awk/ 排除，但你的 shell 仍可能被匹配）
ps -eo pid,args | awk -v s="$script" 'index($0,s)>0 && /(^|\/)bash / && !/awk/ {print $1}'

# ③ 进程树判断：从 $$ 向上收集祖先，kill 时跳过
```

要停进程时，先 `pgrep -af` 看清楚，再用**明确的 PID** `kill`。

#### 进程匹配的 pattern 一定要兼容两种写法

实际命令行可能是 `bash /root/x.sh`（无 `/bin/`）或 `/bin/bash /root/x.sh`：

```bash
# ❌ 只匹配一种
pattern="^/bin/bash /root/x\.sh$"
# ✅ 两种都吃，且 [b] 顺带规避 grep 自身
pattern="[b]ash /root/x\.sh$"
```

### 验证顺序：先端口，再数据通路

```bash
# ① 只看端口是假象
ss -lntp | grep -E ':1002[23]\b'
# ② 真数据通路（必须拿到对端 hostname）
ssh -p 10022 -i ~/.ssh/target_login_1 -o BatchMode=yes \
    -o UserKnownHostsFile=~/.ssh/known_hosts_tunnel 127.0.0.1 'hostname; id -un'
```

`hostname` 输出**必须是对端容器名**（如 `<A1 的 hostname>`），不是 `B` 自己。
只过 ① 不过 ② 的典型原因是：`permitlisten` 端口写错、`command="/bin/false"` 生效但授权行漏了公钥、
或 B 上 `target_login` 与 A 上授权的公钥不是一对。

### 安全边界：怎么确认"目标机碰不到公网机"

用户常见需求是「只让 B 控制 A，不让 A 反过来碰 B」。反向隧道本身**天然满足**这一点
（A 只能出站开一个监听口），但要**用负向测试证明**，别只靠配置看起来对：

```bash
# 在 B 上，模拟 A 的那把隧道私钥去开 shell（应失败）
ssh -i ~/.ssh/target_login_1 -o BatchMode=yes root@127.0.0.1 'echo SHOULD-NOT-PRINT'
# 期望：Permission denied (publickey,password)

# 再确认授权行里确实带限制
grep -c 'command="/bin/false"' ~/.ssh/authorized_keys   # 应等于隧道密钥条数
```

三个限制缺一不可：`command="/bin/false"`（开不了 shell）、
`permitlisten="127.0.0.1:<该端口>"`（只能开这一个口）、
`permitopen="127.0.0.1:1"`（把 `-L` 能力占位封死）。
`no-pty`/`no-agent-forwarding`/`no-X11-forwarding`/`no-user-rc` 一并加上。

## 易变环境：容器会被重建

目标端是容器/云沙箱时，重建会换 hostname、换 IP、**换 ssh host key**，还会抹掉 `/root/.ssh`、sshd 安装、supervisord 配置——
**连你放在 A 上的重建脚本也一起没了**。所以：

- **一键重建脚本必须存在 B 上**（模板：`scripts/a-side-rebuild.sh`，也可放在 B 的 `/root/tunnel/` 下），需要时贴进新容器执行；
- 脚本要能**自动发现** supervisord 的 include 目录与 socket——它们常带 `%(ENV_XXX)s` 展开式，且该变量只存在于 PID1 环境里；
- 重建后 A 的出站密钥是新的，要在 B 上重新追加授权行（`permitlisten` 端口不变）；
- B 侧用独立 known_hosts 文件 + `StrictHostKeyChecking=accept-new`，别写进主 `known_hosts`；
- 留一个一键重置入口（`ssh-keygen -R "[127.0.0.1]:10022" -f 该文件`），否则重建后直接撞 host key 变更报错。

反方向（A 连 B）的 host key 通常稳定，可以用 `StrictHostKeyChecking=yes` 钉死。

### 自包含重建：一条命令恢复全部

`scripts/a-rebuild-selfcontained.sh` 把「sshd + 隧道 + 保活 + 自愈引导」全部内联，
重建后只需：

```bash
scp /root/tunnel/a-rebuild-selfcontained.sh root@<新容器>:/root/
ssh root@<新容器> 'bash /root/a-rebuild-selfcontained.sh -p 10022 -b <B_IP> -l wb1'
```

**默认幂等**：已在跑的守护保持不动，只补缺的。需要强制重启加 `-f`。

#### 三个必须知道的设计约束（都是实测踩出来的）

**① SSH 会话里的自举悖论 —— 脚本必须自动 detach。**

你若通过隧道登录 A 再执行脚本，脚本清理隧道时会**掐断自己的控制通道**，
执行到一半失联，后续步骤（启动守护、写 bootstrap）都不会完成。

解决：脚本检测到 `$SSH_CONNECTION` 非空时，用
`setsid nohup env AREBUILD_DETACHED=1 bash "$0" <原始参数> &` 转后台副本，
自己立即返回。副本 PPID=1，与你的会话无关，清理隧道不再影响控制通道。

实测：不 detach 时每次执行必断线；加了之后全程稳定。

**② 进程匹配不能用 `^/bin/bash`。**

实际命令行是 `bash /root/x.sh`（无 `/bin/` 前缀）或 `/bin/bash /root/x.sh`，
两种都可能出现。pattern 要写成 `[b]ash /root/x\.sh$`（方括号还顺带规避 grep 自身）。

**③ 「孤儿」判据是 `PPID=1`，不是「名字像」。**

容器重启/守护被强杀后，`ssh -R` 会变成 PPID=1 的孤儿并**继续占着 B 的端口**，
新守护会无限报 `remote port forwarding failed for listen port <PORT>`。

判据：

```bash
ps -eo pid,ppid,args | awk '/^ *[0-9]+ +1 ssh -N -T/ && /<B_IP>/ {print $1}'
```

正常工作的隧道其 PPID 指向守护（不是 1），因此不会被误杀。
**孤儿必须清理**（不管有没有 `-f` 都要清），否则新隧道永远起不来。

#### 幂等启动的判定

`pid` 文件 + 进程表双判据，任一为真都算「已在运行」：

```bash
if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then 已在运行; fi
found=$(ps -eo pid,args | awk -v s="$script" 'index($0,s)>0 && /(^|\/)bash / && !/awk/{print $1}')
```

**不要用 `pgrep -f "$script"`**：它会匹配到自己这条命令行，永远返回真，
于是脚本永远不启动（本次实测踩到，表现为“日志显示已在运行但实际没有进程”）。

#### 两个会静默失败的陷阱

**① bootstrap 路径必须用变量，不要手拼。**

生成时写 `/root/tunnel-remote-$LABEL.sh`，而实际脚本叫 `/root/tunnel-remote.sh`
（没有后缀）——`[ -f ] || continue` 会静默跳过，**没有任何报错**。
生成后必须 grep 自检：

```bash
grep -o 'tunnel-remote[^:]*' /root/.rebuild-bootstrap.sh   # 期望 tunnel-remote.sh
```

**② `flock` 的 fd 会被子进程继承，锁释放有延迟。**

`exec 9>"$LOCK"` 打开的 fd 会被 `curl`、`ssh` 等子进程继承。父进程被杀后，
子进程（最多再活 8 秒）仍持有锁，新实例 `flock -n` 立刻失败，表现为
"杀了旧进程但新进程起不来"，而 `ps` 里看不到任何旧进程。

修法：带重试等锁（15 秒足够覆盖 `curl --max-time 8`）：

```bash
exec 9>"$LOCK"
for i in $(seq 1 15); do flock -n 9 && { acquired=1; break; }; sleep 1; done
```

或启动子进程时 `9>&-` 关闭继承。详见 `references/troubleshooting.md` §16。

#### 重启自愈：`.rebuild-bootstrap.sh`

脚本会在 A 上生成 `/root/.rebuild-bootstrap.sh`，只做「确保在跑」不做重建：

```bash
for pair in "/root/tunnel-remote-<label>.sh:/var/run/tunnel-<label>.pid" \
            "/root/keepalive.sh:/var/run/keepalive.pid"; do
    ...
done
```

容器再次重启（`/root` 未清空的情况）时执行它即可，比完整重建快得多。
若 `/root` 被清空，则需要跑完整重建脚本。

## 交付前自检

```bash
# B 侧
ss -lntH | grep 10022                     # 有监听，且绑 127.0.0.1 而非 0.0.0.0
ssh-keygen -lf /root/.ssh/authorized_keys  # 指纹必须与 A 手里那把公钥一致（复制，不许手打）
ssh -p 10022 -i target_login 127.0.0.1 'hostname; id'   # 能执行命令，且 hostname 是对端
# A 侧
ps -eo pid,ppid,args | grep '[s]sh -N -T'  # 只有一个实例，ppid 指向守护进程
# 负向（安全边界）
ssh -i ~/.ssh/target_login 127.0.0.1 'echo SHOULD-NOT-PRINT'  # 必须 Permission denied
```

五项全过才算完成。只过前两项属于"看起来通了"。改 `authorized_keys` 之前先挂自动回滚（`references/troubleshooting.md` 第 4 节）。

## 交付物：三份东西 + 一个投递源

隧道跑起来只是开始——容器一重建、或隧道一断，用户需要能**自己**恢复。
每次交付至少留下这些，**全部存在 B 上**（A 会被清空，放 A 等于没放）：

| 交付物 | 定位 | 谁看 |
|---|---|---|
| `a-rebuild.sh` | **投递源**：容器重建时 scp 进去执行的可执行脚本 | 运维（复制粘贴） |
| `quickcard.md` | **速查卡**：按紧急程度组织，一页看完 | 半夜出事时的自己 |
| `recover.md` | **详细手册**：完整背景、原理、排障树 | 出复杂问题时的自己 |

### 为什么拆成三份而不是一份

实测下来的分工：

- **速查卡**要能在**慌乱状态下**读——所以按「情况 A/B/C」组织，不是按功能；
  每条命令都能直接复制执行，不解释原理。
- **详细手册**要有原理和因果，但排版可以长；它是背景资料的形态。
- **投递源**必须是**可执行的纯脚本**（无外部依赖），因为它是唯一在
  `/root` 被清空后还能把整套环境重建出来的东西。

三者内容会有重叠，这是**故意的**：冗余在故障场景里比"单一真相源"更实用。

### 速查卡的组织原则

按**紧急程度和动作**排，不按功能模块：

```markdown
## 一句话判断        <- 先定位，30 秒内知道自己在哪
## 情况 A：隧道断了   <- 最常见的，3 条命令解决
## 情况 B：容器重建   <- 次常见，投递+执行
## 情况 C：密钥丢了   <- 较少见，含 authorized_keys 操作
## 日常巡检          <- 没事时确认
## 禁止操作          <- 用 ❌ 表格，写清"为什么"
## 关键文件位置      <- 哪个文件在哪台机器
```

**「禁止操作」必须有**，而且每条都要写清后果，不能只写"不要用 pkill"：

```markdown
| ❌ 不要 | 为什么 |
|---|---|
| `pkill -f "ssh ... <B_IP>"` | 会杀掉你自己当前的登录会话 |
| `pkill -f keepalive` | pattern 会匹配到执行它的那条命令本身 |
| 手工 kill 守护后不重启 | 兜底会断，要跑 `.rebuild-bootstrap.sh` |
```

### 投递源必须能自证完整性

跨机器复制脚本时，用 md5 双向比对，别假设传输成功：

```bash
# 本地
md5sum a-rebuild.sh
# 目标机
md5sum /root/a-rebuild.sh
# 两边必须一致，否则重传
```

实测遇到过 scp 静默失败（`Connection closed` 但退出码 0 的变体），
靠 md5 才发现文件是旧的。

模板见 `references/recovery-playbook.md`。

## 附带的安全面

反向隧道把内网 SSH 引到了公网机，公网机的安全水位就是内网机器的安全水位：

- 隧道密钥一律加 `command="/bin/false"` + `no-pty` + `permitlisten` 白名单，让它**只能转发、不能开 shell**；
- 公网机建议 `PasswordAuthentication no` + `PermitRootLogin prohibit-password`（`references/hardening.md` 有完整命令和回滚）；
- 公网机的 22 端口常年被爆破，封禁思路见 `references/hardening.md` 的 nftables 段。
