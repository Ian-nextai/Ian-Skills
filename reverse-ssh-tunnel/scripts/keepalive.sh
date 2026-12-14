#!/bin/bash
# ============================================================================
# A 侧保活：防止云沙箱因闲置被平台回收
#
# 用：setsid nohup /root/keepalive.sh >/dev/null 2>&1 </dev/null & disown
#
# 设计要点：
#   1. 同时制造 CPU / 网络 / IO 三种活动，覆盖不同平台的闲置判定维度
#   2. 每轮都设超时（curl --max-time），避免网络卡住导致循环停摆
#   3. 心跳文件带时间戳，用于验证「脚本真的在跑」而不只是「进程存在」
#   4. 间隔 25 秒（大多数平台闲置窗口是分钟级，宁短勿长）
# ============================================================================
set -u

HB=/root/.keepalive-heartbeat
LOG=/root/keepalive.log
INTERVAL="${KEEPALIVE_INTERVAL:-25}"
PROBE_URL="${KEEPALIVE_PROBE_URL:-https://mirrors.aliyun.com/}"
LOCK=/var/run/keepalive.lock

log() { printf '[%(%F %T)T] %s\n' -1 "$*" >> "$LOG"; }

# 单实例锁。
#
# 坑：flock 的 fd 会被子进程继承（本脚本每轮会起 curl / sha256sum）。
# 父进程被杀后，正在跑的 curl 仍持有 fd 9，锁要等它退出（最多 --max-time 8s）才释放。
# 直接 flock -n 会立刻失败 -> 表现为"杀掉了旧进程但新进程起不来"。
#
# 解法：带重试地等锁（最多 15 秒），期间每秒试一次。
exec 9>"$LOCK"
acquired=0
for i in $(seq 1 15); do
    if flock -n 9; then acquired=1; break; fi
    sleep 1
done
if [ "$acquired" != "1" ]; then
    log "another instance holds $LOCK after 15s, exit 0 (NOT started)"
    exit 0
fi
[ "$i" -gt 1 ] && log "lock acquired after ${i}s wait (previous holder was exiting)"

# 启动噪音控制：日志超过 1MB 就截断
[ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ] && tail -2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"

log "keepalive started pid=$$ interval=${INTERVAL}s"

round=0
while :; do
    round=$((round + 1))

    # 1. CPU：真实计算，非空转
    printf 'hb-%s-%s' "$(date +%s)" "$round" | sha256sum > /dev/null 2>&1

    # 2. 网络：必须带超时，否则断网时整个循环卡死
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$PROBE_URL" 2>/dev/null || echo 000)

    # 3. IO：写心跳（同时证明文件系统可用）
    printf '%s alive pid=%s round=%s net=%s\n' "$(date '+%F %T')" "$$" "$round" "$code" > "$HB"

    # 每 40 轮（约 16 分钟）记一次日志，避免刷屏
    [ $((round % 40)) -eq 0 ] && log "alive round=$round net=$code"

    sleep "$INTERVAL"
done
