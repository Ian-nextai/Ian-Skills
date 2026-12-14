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
