#!/bin/bash
# ============================================================================
# A 侧一键重建（容器被平台重建后执行）
#
# 设计目标：容器重建后，在新容器里执行**一条命令**，恢复全部能力：
#   sshd + 出站隧道 + 保活心跳 + 重启后自愈
#
# 用法（把本文件放到 B 上，通过 B 的内网/隧道投递到新容器执行）：
#   B 上：scp /root/tunnel/a-rebuild.sh root@<新容器地址>:/root/
#   新容器：bash /root/a-rebuild.sh <参数>
#
# 参数（也可用环境变量）：
#   REMOTE_PORT   B 上要开的监听口，如 10022
#   B_HOST        B 的公网地址
#   LABEL         本机别名（写日志用），如 wb1
#
# 例：
#   bash a-rebuild.sh -p 10022 -b 203.0.113.10 -l wb1
#
# 幂等：重复执行不会重复生成密钥、不会重复起进程。
# ============================================================================
set -u

# ---------------- 参数解析 ----------------
REMOTE_PORT="${REMOTE_PORT:-}"
B_HOST="${B_HOST:-}"
LABEL="${LABEL:-$(hostname | cut -c1-8)}"

ORIG_ARGS=("$@")          # 保存原始参数，detach 时要用
FORCE_RESTART=0

while getopts "p:b:l:fh" opt; do
    case $opt in
        p) REMOTE_PORT="$OPTARG" ;;
        b) B_HOST="$OPTARG" ;;
        l) LABEL="$OPTARG" ;;
        f) FORCE_RESTART=1 ;;
        h) sed -n '2,32p' "$0"; exit 0 ;;
        *) echo "用法: $0 -p <监听端口> -b <B的IP> [-l 别名] [-f]"; exit 1 ;;
    esac
done

if [ -z "$REMOTE_PORT" ] || [ -z "$B_HOST" ]; then
    echo "错误：必须提供 -p <监听端口> 和 -b <B的IP>"
    exit 1
fi

# ---------------- 常量 ----------------
SSHDIR=/root/.ssh
KEY="$SSHDIR/tunnel_key"
KNOWN="$SSHDIR/known_hosts_$LABEL"
KEEPALIVE=/root/keepalive.sh
TUNNEL=/root/tunnel-remote.sh
LOGDIR=/root
BOOTSTRAP=/root/.rebuild-bootstrap.sh

say()  { printf '\n\033[1m[%s] %s\033[0m\n' "$(date '+%H:%M:%S')" "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }

# ---------------------------------------------------------------------------
# 自举悖论保护：本脚本要重启「隧道守护」，而你可能正通过那条隧道登录这台机器。
# 杀掉隧道 = 掐断自己的控制通道，脚本执行到一半就失联。
#
# 解决：若检测到自己是通过 SSH 会话执行的（PPID 链上有 sshd），
# 就 fork 一个完全脱离会话的副本到后台继续跑，前台立即返回。
# 这样清理隧道时不会影响控制通道（副本的 PPID 已经是 1）。
# ---------------------------------------------------------------------------
if [ "${AREBUILD_DETACHED:-}" != "1" ] && [ -n "${SSH_CONNECTION:-}" ]; then
    echo "检测到通过 SSH 会话执行，切换到后台副本以免断开控制通道..."
    export AREBUILD_DETACHED=1
    LOGF=/root/a-rebuild-$(date +%Y%m%d-%H%M%S).log
    # 传原始参数（getopts 已经把 $@ 移位了，用 ORIG_ARGS）
    setsid nohup env AREBUILD_DETACHED=1 bash "$0" "${ORIG_ARGS[@]}" >"$LOGF" 2>&1 </dev/null &
    echo "已转入后台执行，日志：$LOGF"
    echo "约 20 秒后可用下面命令确认："
    echo "  tail -f $LOGF"
    echo "  ps -eo args | grep '[t]unnel-remote'"
    exit 0
fi

say "0/8 运行环境"
[ "${AREBUILD_DETACHED:-}" = "1" ] && echo "  模式: 后台副本（已脱离 SSH 会话）"
echo "  pid  : $$"
echo "  PPID : $(cat /proc/$$/status 2>/dev/null | awk '/^PPid/{print $2}')"

say "1/8 环境检查"
echo "  hostname : $(hostname)"
echo "  kernel   : $(uname -r)"
echo "  PID1     : $(ps -p 1 -o comm=)"
echo "  cgroup   : $(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo n/a)"
if [ "$(ps -p 1 -o comm=)" != "systemd" ]; then
    warn "无 systemd，用 setsid 守护（符合预期）"
fi

say "2/8 确保 sshd 在跑"
export DEBIAN_FRONTEND=noninteractive
if dpkg -s openssh-server >/dev/null 2>&1; then
    ok "openssh-server 已安装"
else
    warn "安装 openssh-server"
    apt-get update -qq && apt-get install -y -qq openssh-server
fi
mkdir -p /run/sshd

# 容器内 sshd 常常没启动（无 systemd）
if ! ss -lnt 2>/dev/null | grep -q ':22 '; then
    /usr/sbin/sshd
    sleep 1
    ok "已启动 sshd"
else
    ok "sshd 已在监听"
fi
ss -lnt | grep ':22 ' | sed 's/^/    /'

say "3/8 处理 sshd 监听地址"
# 重要：sshd 若只监听 127.0.0.1，反向隧道转发 127.0.0.1:22 仍然可用，
# 但如果是 0.0.0.0 更稳妥。这里不改配置，只报告实际情况。
if ss -lnt | grep -q '0\.0\.0\.0:22'; then
    ok "sshd 监听 0.0.0.0:22"
elif ss -lnt | grep -q '127\.0\.0\.1:22'; then
    warn "sshd 只监听 127.0.0.1:22 —— 隧道可用（-R 目标也是 127.0.0.1），无需修改"
fi

say "4/8 出站密钥"
mkdir -p "$SSHDIR" && chmod 700 "$SSHDIR"
if [ -f "$KEY" ]; then
    ok "复用已有 $KEY"
else
    ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C "tunnel-$LABEL"
    ok "新生成 $KEY"
fi
chmod 600 "$KEY"; chmod 644 "$KEY.pub" 2>/dev/null || true
echo "  指纹: $(ssh-keygen -lf "$KEY.pub" | awk '{print $2}')"

say "5/8 钉住 B 的 host key"
ssh-keyscan -t ed25519 "$B_HOST" > "$KNOWN" 2>/dev/null
chmod 600 "$KNOWN"
if [ -s "$KNOWN" ]; then
    ok "$KNOWN ($(wc -l < "$KNOWN") 条)"
else
    warn "ssh-keyscan 失败，退回 accept-new（首次连接仍需验证指纹）"
    : > "$KNOWN"
fi

say "6/8 写隧道守护"
cat > "$TUNNEL" <<TEOF
#!/bin/bash
set -u
LOG=$LOGDIR/tunnel-remote-$LABEL.log
LOCK=/var/run/ssh-tunnel-$LABEL.lock
exec 9>"\$LOCK"
# flock 的 fd 会被子进程（ssh）继承；父进程死后要等子进程退出才释放锁。
# 所以带重试地等，最多 15 秒，避免"杀了旧守护但新守护起不来"。
acquired=0
for i in \$(seq 1 15); do
    if flock -n 9; then acquired=1; break; fi
    sleep 1
done
if [ "\$acquired" != "1" ]; then
    echo "[\$(date '+%F %T')] another instance holds \$LOCK after 15s, exit" >>"\$LOG"
    exit 0
fi
printf '[%(%F %T)T] supervisor started pid=%s port=%s\n' -1 "\$\$" "$REMOTE_PORT" >>"\$LOG"
while :; do
    printf '[%(%F %T)T] connecting %s :%s\n' -1 "$B_HOST" "$REMOTE_PORT" >>"\$LOG"
    ssh -N -T -F /dev/null -i $KEY \\
        -o IdentitiesOnly=yes -o BatchMode=yes -o ExitOnForwardFailure=yes \\
        -o ConnectTimeout=15 -o ServerAliveInterval=20 -o ServerAliveCountMax=3 \\
        -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$KNOWN \\
        -R 127.0.0.1:$REMOTE_PORT:127.0.0.1:22 root@$B_HOST >>"\$LOG" 2>&1
    rc=\$?
    printf '[%(%F %T)T] disconnected rc=%s; retry in 5s\n' -1 "\$rc" >>"\$LOG"
    sleep 5
done
TEOF
chmod +x "$TUNNEL"
bash -n "$TUNNEL" && ok "$TUNNEL 语法通过"

say "7/8 写保活脚本"
# 内联写入，避免依赖外部文件（容器重建后 /root 是空的）
cat > "$KEEPALIVE" <<'KEOF'
#!/bin/bash
set -u
HB=/root/.keepalive-heartbeat
LOG=/root/keepalive.log
INTERVAL="${KEEPALIVE_INTERVAL:-25}"
PROBE_URL="${KEEPALIVE_PROBE_URL:-https://www.baidu.com/}"
LOCK=/var/run/keepalive.lock
log() { printf '[%(%F %T)T] %s\n' -1 "$*" >> "$LOG"; }
exec 9>"$LOCK"
# 同隧道守护：flock fd 会被 curl 等子进程继承，带重试地等锁
acquired=0
for i in $(seq 1 15); do
    if flock -n 9; then acquired=1; break; fi
    sleep 1
done
if [ "$acquired" != "1" ]; then
    log "another instance holds $LOCK after 15s, exit 0 (NOT started)"
    exit 0
fi
[ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ] \
    && tail -2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
log "keepalive started pid=$$ interval=${INTERVAL}s"
round=0
while :; do
    round=$((round + 1))
    printf 'hb-%s-%s' "$(date +%s)" "$round" | sha256sum > /dev/null 2>&1
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$PROBE_URL" 2>/dev/null || echo 000)
    printf '%s alive pid=%s round=%s net=%s\n' "$(date '+%F %T')" "$$" "$round" "$code" > "$HB"
    [ $((round % 40)) -eq 0 ] && log "alive round=$round net=$code"
    sleep "$INTERVAL"
done
KEOF
chmod +x "$KEEPALIVE"
bash -n "$KEEPALIVE" && ok "$KEEPALIVE 语法通过"

say "8/8 启动并生成自愈引导"

# 清理陈旧的锁文件：容器重建后 /var/run 里可能残留 flock 用的文件，
# 而 flock 只判断"文件是否被持有"，残留文件本身不影响——但残留的 pid 文件
# 会让我们误判"已在运行"。这里统一清掉，让启动逻辑从干净状态开始。
for f in /var/run/keepalive.lock /var/run/tunnel-$LABEL.pid /var/run/keepalive.pid; do
    [ -f "$f" ] || continue
    # 只有确认没有进程持有时才删
    case "$f" in
        *.lock) ;;
        *.pid)
            p=$(cat "$f" 2>/dev/null)
            if [ -z "$p" ] || ! kill -0 "$p" 2>/dev/null; then
                rm -f "$f"; echo "  清理陈旧 pid 文件 $f"
            fi
            ;;
    esac
done

# 幂等启动：用 PID 文件判断，不用 pgrep（pgrep -f 会匹配到自身命令行）
start_if_down() {
    local script="$1" pidfile="$2" name="$3"

    # ① pid 文件有效 -> 已在跑
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile" 2>/dev/null)" 2>/dev/null; then
        ok "$name 已在运行 (pid $(cat "$pidfile"))"
        return
    fi

    # ② pid 文件失效 -> 清掉，继续尝试启动
    [ -f "$pidfile" ] && { rm -f "$pidfile"; echo "  移除失效 pid 文件 $pidfile"; }

    setsid nohup "$script" >/dev/null 2>&1 </dev/null &
    local bgpid=$!
    sleep 3

    # ③ 用「进程表里有没有这个脚本」判断，比 $! 可靠
    local found
    found=$(ps -eo pid,args | awk -v s="$script" '
        index($0, s) > 0 && /(^|\/)bash / && !/awk/ {print $1}' | head -1)

    if [ -n "$found" ]; then
        echo "$found" > "$pidfile"
        ok "$name 已启动 (pid $found)"
        return 0
    fi

    # ④ 没起来 -> 打印原因
    warn "$name 启动失败"
    case "$name" in
        保活心跳) [ -f /root/keepalive.log ] && tail -3 /root/keepalive.log | sed 's/^/      /' ;;
        隧道守护) [ -f "$LOGDIR/tunnel-remote-$LABEL.log" ] && tail -3 "$LOGDIR/tunnel-remote-$LABEL.log" | sed 's/^/      /' ;;
    esac
    return 1
}

# 启动前清理旧的隧道/保活进程，避免端口与锁冲突。
#
# 关键：必须排除「当前这条 SSH 会话」及其子进程，否则脚本会把自己的入口杀掉。
# 做法：从 $$ 向上收集 PPID 链，把所有祖先 pid 放进白名单，kill 时跳过。
# 为什么不能只靠 pattern 排除：登录会话的命令行里可能包含 B_HOST（例如
# `ssh -p 10023 127.0.0.1` 这条本身不含，但用户在 B 上执行时会有），
# 更稳妥的是用进程树的父子关系判断。
build_self_tree() {
    SELF_PIDS=" $$ "
    local p=$$
    while [ "$p" -gt 1 ] 2>/dev/null; do
        p=$(awk -v pid="$p" '$1==pid {print $4}' /proc/$p/stat 2>/dev/null)
        [ -z "$p" ] && break
        SELF_PIDS="$SELF_PIDS$p "
    done
    # 再把当前会话的 sshd 子进程（notty）也算进去
    local sshd_pid
    sshd_pid=$(awk '$1==pid {print $4}' /proc/$$/stat 2>/dev/null)
    [ -n "$sshd_pid" ] && SELF_PIDS="$SELF_PIDS$sshd_pid "
}

cleanup_stale() {
    local name="$1" pattern="$2"
    local pids pid
    pids=$(ps -eo pid,args | awk -v pat="$pattern" '$0 ~ pat && !/awk/ {print $1}')
    [ -z "$pids" ] && return

    local to_kill=""
    for pid in $pids; do
        case "$SELF_PIDS" in
            *" $pid "*) echo "  跳过自身/$name pid=$pid"; continue ;;
        esac
        to_kill="$to_kill $pid"
    done
    [ -z "$to_kill" ] && return

    echo "  清理旧 $name: $to_kill"
    echo $to_kill | xargs -r kill 2>/dev/null
    sleep 2
    for pid in $to_kill; do
        kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
    done
    sleep 1
}

build_self_tree
echo "  自身进程树（不会误杀）: $SELF_PIDS"

# ---------------------------------------------------------------------------
# 关键设计：默认**不杀**正在运行的守护。
#
# 原因：你很可能正通过这条隧道登录本机，杀掉隧道守护 = 掐断自己的控制通道，
# 脚本执行到一半失联，剩下的步骤不会完成（实测会断线）。
#
# 所以策略是「只补不换」：
#   - 守护在跑   -> 保持不变（幂等，什么都不做）
#   - 守护没跑   -> 只清理孤儿残留，然后启动
#
# 需要真正重启时用 -f（会安全地借助 detach 副本执行，不影响控制通道）。
# ---------------------------------------------------------------------------
say "8a 检查并处理旧进程"
if [ "$FORCE_RESTART" = "1" ]; then
    echo "  [--force] 强制重启模式"
    cleanup_stale "tunnel-aliyun" "[b]ash /root/tunnel-aliyun\.sh$"
    cleanup_stale "tunnel-remote" "[b]ash /root/tunnel-remote\.sh$"
    cleanup_stale "keepalive"     "[b]ash /root/keepalive\.sh$"
else
    echo "  保留在跑的守护（如需重启请加 -f）"
fi

# 清理「孤儿」ssh -R（PPID=1）。
#
# 什么是孤儿：父进程已消失（通常是容器重启/守护被强杀后残留），它仍然
# 占着 B 上的监听端口，会让新守护永远报 `remote port forwarding failed`。
#
# 判据：
#   PPID=1 且 命令行含本 B_HOST  且 不是本脚本的祖先
#   -> 必然是残留，直接清理（无论是否 -f）
#
# 反例保护：如果守护还活着，ssh -R 的 PPID 会指向该守护（不是 1），不会误杀。
pids=$(ps -eo pid,ppid,args | awk -v b="$B_HOST" '
    /^ *[0-9]+ +1 ssh -N -T/ && index($0, b) > 0 {print $1}
')
if [ -n "$pids" ]; then
    to_kill=""
    for pid in $pids; do
        case "$SELF_PIDS" in *" $pid "*) continue ;; esac
        to_kill="$to_kill $pid"
    done
    if [ -n "$to_kill" ]; then
        echo "  清理孤儿 ssh -R（占着端口，必删）:$to_kill"
        echo $to_kill | xargs -r kill 2>/dev/null
        sleep 2
        for pid in $to_kill; do kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null; done
        sleep 1
    fi
else
    echo "  无孤儿 ssh -R"
fi
ok "检查完成"

start_if_down "$TUNNEL"    /var/run/tunnel-$LABEL.pid    "隧道守护"
start_if_down "$KEEPALIVE" /var/run/keepalive.pid        "保活心跳"

# 启动后必须确认 B 上端口真的被本机占住，否则说明旧隧道还在
sleep 5
if ss -tn 2>/dev/null | grep -q "$B_HOST:22"; then
    ok "到 $B_HOST 的隧道连接已建立"
else
    warn "尚未建立到 $B_HOST 的连接（守护每 5 秒重试，稍后可用 check-tunnels 复核）"
fi

sleep 5
echo
echo '  ---- 验证 ----'
echo -n '  隧道日志: '; tail -2 "$LOGDIR/tunnel-remote-$LABEL.log" 2>/dev/null | tail -1
echo -n '  心跳     : '; cat /root/.keepalive-heartbeat 2>/dev/null || echo '无'
echo -n '  隧道进程 : '; ps -eo args | grep -c "^ssh -N -T.*$B_HOST" || true

# ---- 生成重建后的自愈引导（如果容器又重启，跑这个就恢复） ----
# 注意：隧道脚本的实际路径是 $TUNNEL（/root/tunnel-remote.sh，**没有** -$LABEL 后缀）。
# 早期版本这里误写成 /root/tunnel-remote-$LABEL.sh，导致 bootstrap 静默跳过隧道
# （`[ -f "$script" ] || continue` 直接 continue，不报错）。2026-12 实测踩到。
cat > "$BOOTSTRAP" <<BEOF
#!/bin/bash
# 容器重启后的自愈入口：只做"确保在跑"，不重建密钥与配置
set -u
for pair in "$TUNNEL:/var/run/tunnel-$LABEL.pid:隧道" \\
            "$KEEPALIVE:/var/run/keepalive.pid:保活"; do
    IFS=: read -r script pidfile name <<< "\$pair"
    if [ ! -f "\$script" ]; then
        echo "!! \$name 脚本不存在: \$script" >&2
        continue
    fi
    if [ -f "\$pidfile" ] && kill -0 "\$(cat "\$pidfile" 2>/dev/null)" 2>/dev/null; then
        continue
    fi
    setsid nohup "\$script" >/dev/null 2>&1 </dev/null &
    sleep 2
    # 记录真实 pid（setsid 可能换 pid，用进程表确认）
    real=\$(ps -eo pid,args | awk -v s="\$script" 'index(\$0,s)>0 && /(^|\/)bash / && !/awk/ {print \$1; exit}')
    if [ -n "\$real" ]; then
        echo "\$real" > "\$pidfile"
        echo "✓ \$name 已启动 (pid \$real)"
    else
        echo "!! \$name 启动失败" >&2
    fi
done
BEOF
chmod +x "$BOOTSTRAP"
ok "$BOOTSTRAP"

echo
echo '════════════════════════════════════════════════════════'
echo ' 下一步：把本机出站的公钥加入 B 的 authorized_keys'
echo '════════════════════════════════════════════════════════'
echo
echo "在 B（$B_HOST）上执行，追加这一整行："
echo
printf 'command="/bin/false",no-pty,no-agent-forwarding,no-X11-forwarding,no-user-rc,permitlisten="127.0.0.1:%s",permitopen="127.0.0.1:1" %s\n' \
    "$REMOTE_PORT" "$(cat "$KEY.pub")"
echo
echo "注意：不要加 from=（出站方是 NAT 出口，IP 会变）。"
echo "加完后本机隧道会自动连上（守护每 5 秒重试）。"
