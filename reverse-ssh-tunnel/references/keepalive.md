# 保活：让容器长期活着，且隧道能自己回来

## 为什么需要单独讨论

反向隧道能建起来 ≠ 能一直活着。云沙箱（CloudStudio、Codespaces、Gitpod、Colab 类）有三种独立的"死亡方式"，必须分别对付：

| 死亡方式 | 触发条件 | 症状 | 对付手段 |
|---|---|---|---|
| **① 平台回收闲置沙箱** | 一段时间无活动（分钟级到小时级，各平台不同） | 整个容器消失，所有进程一起没 | 心跳脚本（本文件 §1） |
| **② 容器被重建** | 平台重启/迁移/更新镜像 | 新 hostname，`/root` 清空 | 重建脚本存 B 上（`scripts/a-side-rebuild.sh`） |
| **③ 隧道进程自己退出** | 网络抖动、SSH 超时、对端重启 | 容器还在，但 B 上端口消失 | flock 循环重连（`scripts/a-side-tunnel-multi.sh`） |

三者**互不替代**。只做 ③ 的话，沙箱照样被回收；只做 ① 的话，隧道断了不会自己回来。

---

## §1 心跳保活（防平台回收）

### 核心原则

平台判断"闲置"的依据通常是**多维度**的，不同平台权重不同。只做网络请求可能不够（有些平台看 CPU，有些看 IO，有些看是否有人连终端）。**同时制造 CPU / 网络 / IO 三种活动**覆盖范围最广。

### 脚本（实测有效的版本）

```bash
#!/bin/bash
# /root/keepalive.sh —— 沙箱防休眠
# 每 25 秒一轮：CPU 计算 + 网络探测 + 磁盘写入，覆盖平台可能的检测指标
HB=/root/.keepalive-heartbeat
LOG=/root/keepalive.log

while true; do
    # 1. CPU 活动：轻量但真实的计算
    echo "hb-$(date +%s)" | sha256sum > /dev/null 2>&1

    # 2. 网络活动：选国内低延迟目标，最小流量
    #    不要打 B 的 22 端口——那样会被 sshd 日志刷屏，也难以区分真实连接
    curl -s -o /dev/null --max-time 5 https://mirrors.aliyun.com/ 2>/dev/null

    # 3. IO + 内存活动：写心跳文件，同时证明进程和文件系统活着
    echo "$(date '+%F %T') alive pid=$$" > "$HB"

    sleep 25
done
```

### 起停

```bash
# 启动（脱离会话）
setsid nohup /root/keepalive.sh >/dev/null 2>&1 </dev/null &
disown

# 确认在跑（必须看到进程 + 心跳文件时间在变）
pgrep -af keepalive.sh
cat /root/.keepalive-heartbeat
```

### 判定保活是否真的有效

**不要只看进程在不在**，要看心跳文件的时间戳：

```bash
# 两次查看，间隔 30 秒以上，时间戳应该变了
stat -c '%y' /root/.keepalive-heartbeat
sleep 35
stat -c '%y' /root/.keepalive-heartbeat    # 必须比上一次新
```

进程在、但时间戳不变 = 脚本卡住了（比如 `curl` 没设超时在干等）。

### 常见错误

| 错误 | 后果 |
|---|---|
| `sleep 300` 或更长 | 很多平台闲置判定窗口是几分钟，太长的间隔会被判定为闲置 |
| 只写心跳文件不做事 | 部分平台看 CPU/网络而非文件，可能无效 |
| `curl` 不设 `--max-time` | 网络卡住时整个循环停摆，心跳停止但进程还在（最隐蔽的失败） |
| 用 `nohup ... &` 但没 `setsid` | 终端关闭时收 SIGHUP，跟着退出 |
| 心跳间隔设成 1 秒 | 无谓消耗，且可能触发平台的异常检测 |

### 平台差异备忘

| 平台 | 闲置判定倾向 | 实测建议间隔 |
|---|---|---|
| CloudStudio（腾讯） | 综合活跃度 | 25–60 秒 |
| GitHub Codespaces | 无操作超时（默认 30 分钟） | 60–300 秒，且必须保持会话 |
| Gitpod | 工作区活跃度 | 10–60 秒 |
| Colab | 浏览器交互为主 | 脚本保活效果有限，需配合前端 |

间隔宁短勿长：多花的那点 CPU 远比重新建环境便宜。

---

## §2 让保活和隧道都"开机自启"

容器重建后 `/root` 被清空，**任何放在 A 上的自启配置都会一起消失**。所以分两种情况：

### 情况 A：容器有 supervisord（PID1 的后代）

把程序注册进 supervisord，平台重建时如果是同镜像重启，`/root` 里如果还有脚本就会自动拉起（但通常 `/root` 也丢了，所以主要靠 B 侧重贴重建脚本）。

```ini
; 放到 supervisord 的 include 目录
[program:keepalive]
command=/bin/bash /root/keepalive.sh
autostart=true
autorestart=true
startsecs=3
startretries=1000
stdout_logfile=/root/keepalive-supervisor.log
stdout_logfile_maxbytes=1MB
redirect_stderr=true

[program:reverse-tunnel]
command=/bin/bash /root/tunnel.sh
autostart=true
autorestart=true
startsecs=3
startretries=1000
stopasgroup=true
killasgroup=true
stdout_logfile=/root/tunnel-supervisor.log
stdout_logfile_maxbytes=1MB
redirect_stderr=true
```

用 XML-RPC 热加载，**不要重启 supervisord**（它常是 PID1 的后代，重启会带走整个容器）：

```bash
python3 /root/supervisor-reload.py <socket> keepalive
python3 /root/supervisor-reload.py <socket> reverse-tunnel
```

### 情况 B：什么都没有（纯容器）

放在 B 上的重建脚本里，同时拉起两个：

```bash
# 在重建脚本末尾
setsid nohup /root/keepalive.sh    >/dev/null 2>&1 </dev/null &
setsid nohup /root/tunnel.sh       >/dev/null 2>&1 </dev/null &
```

### 幂等性很重要

重建脚本会被反复执行，每个启动动作都要先判断"是不是已经在跑"：

```bash
pgrep -f '[k]eepalive.sh' >/dev/null || setsid nohup /root/keepalive.sh >/dev/null 2>&1 </dev/null &
pgrep -f '[t]unnel.sh'    >/dev/null || setsid nohup /root/tunnel.sh    >/dev/null 2>&1 </dev/null &
```

`[k]eepalive` 的方括号写法让 `pgrep` 的 pattern 不匹配到自己这条命令。

---

## §3 从 B 侧确认 A 还活着

不要等到 "连不上" 才发现沙箱没了。**在 B 上做例行检查**：

```bash
#!/bin/bash
# /root/check-tunnels.sh —— 放 B 上，可加进 cron 每 10 分钟跑一次
for spec in "10022 target_login_1 WB1" "10023 target_login_2 WB2"; do
    set -- $spec
    port=$1; key=$2; name=$3
    if ! ss -lnt | grep -q ":$port "; then
        echo "[$(date '+%F %T')] $name 端口 $port 无监听 —— 隧道断了或容器没了"
        continue
    fi
    out=$(ssh -p "$port" -i ~/.ssh/$key -o BatchMode=yes -o ConnectTimeout=8 \
            -o UserKnownHostsFile=~/.ssh/known_hosts_tunnel 127.0.0.1 \
            'hostname; cat /proc/uptime' 2>&1)
    if [ $? -ne 0 ]; then
        echo "[$(date '+%F %T')] $name 监听在但登录失败：$out"
    else
        echo "[$(date '+%F %T')] $name OK: $out"
    fi
done
```

**`hostname` 变化 = 容器被重建**（不是隧道问题），要按重建流程处理。

---

## §4 反向：B 侧也要保活吗

B 是长期 VPS，通常不需要心跳。但要注意两件事：

1. **B 的 sshd 要开机自启**（`systemctl enable ssh`），否则 B 重启后所有隧道都连不上
2. **`ClientAliveInterval` 别设太短**：太短会误杀正常但空闲的隧道连接

```bash
# B 上检查
sshd -T | grep -E 'clientaliveinterval|clientalivecountmax'
# 建议：ClientAliveInterval 60~300，CountMax 3
```

隧道本身就带 `ServerAliveInterval=20` + `ServerAliveCountMax=3`，双向探测，不需要额外的 keepalive 机制。

---

## §5 检查清单

部署完成后逐条打勾：

- [ ] `keepalive.sh` 在跑，且**心跳文件时间戳在更新**（间隔 35 秒看两次）
- [ ] `tunnel.sh` 在跑，B 上对应端口有监听
- [ ] 两个脚本都用了 `setsid nohup ... & disown`
- [ ] 重建脚本里两个启动动作都带 `pgrep` 幂等判断
- [ ] 重建脚本存在 **B** 上（不是 A 上）
- [ ] B 的 `sshd` 已 `enable`
- [ ] B 上有 `check-tunnels.sh`，能区分"隧道断"和"容器没了"
- [ ] 心跳间隔 ≤ 60 秒

---

## §6 真实翻车记录

**2026-12，CloudStudio 沙箱，两台 A（WB1 / WB2）**

- WB1 上原本有 `keepalive.sh`（25 秒一轮）和 `keepalive-session.sh`（3600 秒一轮）
- 实际在跑的**只有 `keepalive-session.sh`**，间隔 1 小时；真正的 25 秒心跳脚本从未被拉起
- 结果：WB1 活了 2 天 23 小时，WB2 在 12-14 因平台重启被重建（uptime 从 2 天变成 1 天）
- 教训：**"脚本存在"不等于"脚本在跑"**，必须有进程检查 + 心跳时间戳检查两道验证
- 另一个教训：多个保活脚本并存时，容易误以为"有一个在跑就够了"，实际跑的是间隔最长、效果最弱的那个

---

## §7 定时巡检：别等用户来问"是不是又断了"

§1 的心跳解决的是"容器被回收"，但**隧道断了（容器还活着）心跳救不了**——
心跳只证明容器活着，不证明隧道通。

2026-12 实测：WB1 的隧道在 09:33 断了，到 20:00 用户来问才发现，**空了近 10 小时**。
这中间心跳一直在正常跳（容器活着），但隧道早就没了。

### 巡检和心跳的分工

| | 心跳（A 侧） | 巡检（B 侧） |
|---|---|---|
| 位置 | A 容器内 | B 公网机 |
| 证明什么 | 容器活着、没被回收 | **隧道真的能通** |
| 能发现隧道断吗 | ❌ 不能 | ✅ 能 |
| 能发现容器没了吗 | 不能（自己也没了） | ✅ 能 |

**两个都要有，缺一不可。**

### 巡检脚本的行为

`scripts/tunnel-watchdog.sh` 每次运行：

1. 检查 B 上端口有没有监听
2. 尝试真实 SSH 登录（不是只测端口）
3. 比对 hostname（识别容器重建）
4. 失败计数 + 防抖告警
5. 日志轮转

三档状态：

| 状态 | 判据 | 退出码 |
|---|---|---|
| `OK` | 端口在 + 能登录 + hostname 未变 | 0 |
| `DEGRADED` | 能登录但 hostname 变了（容器重建） | 1 |
| `DOWN` | 端口无监听 或 登录失败 | 2 |

### 安装 cron

```bash
# 每 5 分钟一次
crontab -e
```

```cron
*/5 * * * * /root/tunnel/tunnel-watchdog.sh >>/root/tunnel/watchdog-cron.log 2>&1
```

或一行命令：

```bash
( crontab -l 2>/dev/null; echo '*/5 * * * * /root/tunnel/tunnel-watchdog.sh >>/root/tunnel/watchdog-cron.log 2>&1' ) | crontab -
```

**验证 cron 真的在跑**（不要只看 crontab 内容）：

```bash
# 等过一个整 5 分钟点，然后看输出
cat /root/tunnel/watchdog-cron.log
# 期望：[时间] WB1  OK       host=xxx
```

### 告警怎么接

`ALERT_CMD` 是个钩子，脚本会把消息作为第一个参数传进去：

```bash
# 写系统日志
ALERT_CMD='logger -t tunnel' ./tunnel-watchdog.sh

# 企业微信 / 钉钉 / Slack webhook
ALERT_CMD='curl -s -X POST -H "Content-Type: application/json" \
  -d "{\"text\":\"$1\"}" https://your-webhook-url' ./tunnel-watchdog.sh

# 邮件
ALERT_CMD='mail -s "tunnel alert" you@example.com' ./tunnel-watchdog.sh
```

> webhook 那条里的 `$1` 需要脚本自己展开，注意引号层级。
> 更稳妥的做法是写一个小包装脚本，在里面读 `$1` 再发请求。

### 防抖：连续失败才告警

网络抖动会导致偶发失败，每次都告警会让人麻木。脚本用 `ALERT_AFTER`（默认 2）控制：

```
第 1 次 DOWN  -> 只记录，不告警
第 2 次 DOWN  -> 告警
恢复 OK       -> 计数清零
```

状态存在 `$STATE_DIR/<name>.fails`，可以手工查看当前连败次数。

### 能自动恢复吗

**大部分情况下不能**，这是协议决定的：

```
B ──X──> A        A 在 NAT 后，B 无法主动连
A ──→ B           A 主动出站，才能建隧道
```

隧道断了，说明 **A 那边的出站能力或守护进程出了问题**，B 这边无能为力。
`AUTO_RECOVER=1` 目前只会在日志里提示"需要人工在 A 上跑 bootstrap"。

**真正的自动恢复**需要满足以下之一：

1. A 侧还有另一条可达路径（例如同时连着两台中继机，可以从另一台进去）
2. A 有 systemd/supervisord 且守护被它们托管（进程级自愈，不用外部介入）
3. 平台提供 API 可以在容器内执行命令

第 2 条是最实用的：把 `tunnel.sh` 注册进 supervisord，进程死了它自己拉起来。

### 巡检日志示例

```
[2026-12-14 22:45:02] WB1  OK       host=a1c0ffee1234
[2026-12-14 22:45:02] WB2  OK       host=b2deadbeef5678

[2026-12-15 03:10:01] WB1  DOWN     端口 10022 无监听
[2026-12-15 03:15:01] WB1  DOWN     端口 10022 无监听
[2026-12-15 03:15:01] ALERT: WB1 已连续 2 次 DOWN：端口 10022 无监听

[2026-12-15 09:02:01] WB1  DEGRADED hostname 变了: a1c0ffee1234 -> c3f00dba9876（容器重建）
```

`DEGRADED` 是重要信号：**隧道现在能用，但容器换过了**，意味着 `/root` 可能已清空，
下次重启就恢复不了，应该尽快跑一遍重建。

---

## §8 真正的自启：交给 supervisord 托管

§7 的巡检只能**发现**问题，不能**修复**。要让容器重启后自动恢复，必须让守护进程
由容器里的常驻进程管理器托管。云沙箱里通常有这个：

| 平台 | 常驻进程管理器 | 是否可用 |
|---|---|---|
| CloudStudio（腾讯） | supervisord（PID 1 的后代） | ✅ |
| 一般 Docker 容器 | 无（需要自己装） | 看镜像 |
| systemd 主机 | systemd | ✅ |

### 为什么之前"没失效"是错觉

`a-rebuild-selfcontained.sh` 生成的 `.rebuild-bootstrap.sh` 是**手动执行**的脚本，
不是开机钩子。所以：

```
容器重启 → /root 保留 → 进程全没 → 没有任何东西拉起它们
```

实测记录（WB1）：

```
容器启动时间 : 2026-12-14 12:11:00
守护进程启动 : 2026-12-14 20:05:45   ← 晚了 8 小时，是手动 -f 拉起的
```

WB2（12-16）：

```
09:10 OK → 09:15 DOWN → 09:35 告警 → 10:00 告警 → 10:01 用户手动跑 bootstrap 才恢复
```

### 检查容器里有没有 supervisord

```bash
ps -p 1 -o pid,args            # 看 PID1
ps -eo pid,ppid,args | grep '[s]upervisord'
```

CloudStudio 的形态：

```
PID 1  /sbin/docker-init -- ... exec /.../supervisord -c /.../supervisord.conf
PID 62 /.../supervisord -c /.../supervisord.conf
```

### 配置步骤

**1) 找到 include 目录和 socket**（路径常带 `%(ENV_XXX)s`，要展开）

```bash
SCONF=$(ps -eo args | sed -n 's#.*supervisord -c \([^ ]*\).*#\1#p' | head -1)
echo "conf: $SCONF"
grep -n 'files' "$SCONF"
# 若看到 %(ENV_IDE_EDITOR_SERVER_DIR)s_run/supervisord-conf/*.conf
tr '\0' '\n' < /proc/1/environ | grep IDE_EDITOR_SERVER_DIR
# 实测：IDE_EDITOR_SERVER_DIR=/opt/ide
# 于是 include 目录 = /opt/ide_run/supervisord-conf
```

**2) 放配置文件**（模板 `scripts/reverse-tunnel-supervisor.conf`）

```ini
[program:tunnel-remote]
command=/bin/bash /root/tunnel-remote.sh
autostart=true
autorestart=true
startsecs=3
startretries=1000
stopasgroup=true
killasgroup=true
stdout_logfile=/root/tunnel-supervisor.log
redirect_stderr=true

[program:keepalive]
command=/bin/bash /root/keepalive.sh
autostart=true
autorestart=true
startsecs=3
startretries=1000
stdout_logfile=/root/keepalive-supervisor.log
redirect_stderr=true
```

**3) 迁移（必须 detach）**

```bash
setsid nohup bash /root/migrate-to-supervisor.sh >/root/migrate.log 2>&1 </dev/null &
```

脚本做的事：停掉手动起的守护（它们持有 flock）→ 用 XML-RPC 热加载 →
验证进程 PPID 是否指向 supervisord。

**为什么要 detach**：停掉手动守护会掐断你当前通过那条隧道建立的 SSH 会话。
detach 后脚本 PPID=1，不受影响。

### 验证标准

```bash
ps -eo pid,ppid,args | grep -E '[b]ash /root/(tunnel-remote|keepalive)'
#  228171      62 /bin/bash /root/tunnel-remote.sh   ← 62 是 supervisord 的 pid
#  228172      62 /bin/bash /root/keepalive.sh
```

**PPID 必须是 supervisord 的 pid，不是 1。** 如果是 1，说明还是手动起的，没托管。

再做一次**自动拉起测试**：

```bash
kill 228171            # 杀掉隧道守护
sleep 10
ps -eo pid,ppid,args | grep '[b]ash /root/tunnel-remote.sh'
# 期望：出现新 pid，PPID 仍是 62
```

### 边界情况

- **supervisord 自己也会被容器重启带走**，但它由平台的启动脚本重新拉起（它本来就是
  PID1 的后代），所以 `autostart=true` 的 program 会跟着起来。
- **include 目录在重建后是否保留**：实测 `/root` 保住了，include 目录
  （`/var/run/ide-run/supervisord-conf/`）也保住了。若平台彻底重装镜像，
  可能都会丢——那种情况仍需要 `a-rebuild.sh` 完整重建，重建完记得再跑一次迁移。
- **迁移脚本重复执行是安全的**（幂等）。

### 迁移后的最终形态

```
PID 1  docker-init
 └─ PID 62  supervisord
      ├─ tunnel-remote (PID A)   ← autostart + autorestart
      └─ keepalive     (PID B)   ← autostart + autorestart
```

容器重启 → supervisord 重新拉起 → 守护自动恢复 → 隧道自动重连，全程无需人工。

### 迁移后的隐藏坑：孤儿 ssh -R 占着端口

**现象**：迁移到 supervisord 后，`ss -lnt` 看端口在监听、也能登录，
但隧道日志一直在刷：

```
Error: remote port forwarding failed for listen port 10022
[...] disconnected rc=255; retry in 5s
```

**根因**：迁移脚本停掉手动守护（`tunnel-remote.sh`）时，它派生的
`ssh -R` 子进程**没有一起死**，变成了 `PPID=1` 的孤儿，继续占着 B 的端口。

```
37239     1  ssh -N -T ...        ← 孤儿，占着 10022（看起来"通"就是它在顶）
272935 228171 ssh -N -T ...        ← supervisord 拉的新隧道，永远抢不到
```

**危险在于它是"假通"**：端口确实有人监听，登录也正常，所以 watchdog 报 `OK`；
但那是孤儿在顶着。一旦孤儿退出（比如容器重启），就彻底断了，
而 supervisord 那边其实一直没连上。

**诊断**：

```bash
# 看有几个 ssh -N -T，PPID 是 1 的就是孤儿
ps -eo pid,ppid,args | grep "ssh -N -T" | grep -v grep

# 日志里如果反复出现 remote port forwarding failed → 几乎肯定是孤儿占着
tail -5 /root/tunnel-remote-*.log
```

**修复**：清掉孤儿，让 supervisord 的隧道接管（它每 5 秒重试，会自己连上）：

```bash
# 注意：如果当前会话正通过这条隧道，杀掉孤儿会断线，用 detach 方式
setsid nohup bash -c "sleep 2; kill <孤儿pid>" >/dev/null 2>&1 </dev/null &
```

**已修复到迁移脚本**：`scripts/migrate-to-supervisor.sh` 的 3b 步会
自动清理 `PPID=1` 且命令行含本隧道目标 IP 的 `ssh -N -T`。

判据要精确——**不要用 `127.0.0.1:` 这种宽泛匹配**（会误伤香港等其他中继机的隧道），
要从 `/root/tunnel-remote.sh` 里提取 `root@<B_IP>` 的 IP 再匹配：

```bash
TARGET_IP=$(grep -oE 'root@[0-9.]+' /root/tunnel-remote.sh | head -1 | sed 's/root@//')
for pid in $(ps -eo pid,ppid,args | awk '/^ *[0-9]+ +1 ssh -N -T/ {print $1}'); do
    ps -o args= -p "$pid" | grep -qF "$TARGET_IP" && kill "$pid"
done
```

### 迁移后另一个坑：include 目录不是持久的

**现象**：迁移成功、验证通过、跑了一天多。然后容器被平台重建（hostname 变了），
**隧道又断了**，supervisord 里 `tunnel-remote` / `keepalive` 两个 program 不见了。

**根因**：CloudStudio 的 supervisord include 行有**两个**目录：

```ini
files = %(ENV_IDE_EDITOR_SERVER_DIR)s_run/supervisord-conf/*.conf /usr/local/share/supervisor/*.conf
```

| 目录 | 持久性 | 说明 |
|---|---|---|
| `/var/run/ide-run/supervisord-conf/`（`%ENV` 展开） | ❌ **容器重建时被清空** | 只剩平台自己的 `vs-code.conf` |
| `/usr/local/share/supervisor/` | ✅ **持久** | 重建后旧文件都还在（mtime 还是几个月前） |

第一次迁移时（脚本取 include 行的**最后一个**目录……但实际放到的是第一个），
配置落在会被清空的目录里 → 重建后没了 → supervisord 拉不起 program。

**实测证据**（WB1，2026-12-18）：

```
/var/run/ide-run/supervisord-conf/  → 只剩 vs-code.conf（Dec 17 15:41 重建）
/usr/local/share/supervisor/               → 4 个旧 conf 都在（Nov 16/18）
```

**怎么判断哪个是持久目录**：

```bash
# 看 include 行的两个目录，哪个里面有「早于本次容器启动」的文件
ls -la /usr/local/share/supervisor/     # 有几个月前的文件 → 持久
ls -la /var/run/.../supervisord-conf/   # 只有今天的 → 会被重置
```

**修法**：把 `reverse-tunnel-supervisor.conf` 复制到**所有** include 目录，尤其持久那个：

```bash
cp /root/reverse-tunnel-supervisor.conf /usr/local/share/supervisor/
cp /root/reverse-tunnel-supervisor.conf /var/run/ide-run/supervisord-conf/
```

`scripts/migrate-to-supervisor.sh` 已改为：解析 include 行的**全部**目录，
逐个复制，并优先确认 `/usr/local/share/supervisor` 里也有一份。

**如果重建后还是丢了配置**，恢复只要两步（`/root` 里的源文件还在）：

```bash
cp /root/reverse-tunnel-supervisor.conf /usr/local/share/supervisor/
python3 /root/supervisor-reload.py <socket> tunnel-remote keepalive
```

**教训**：判断"配置放对地方了吗"的标准不是"现在能用"，而是
"**放进去的文件 mtime 比容器启动时间早**"——只有这种目录才是真正持久的。
