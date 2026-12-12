#!/bin/bash
# ============================================================================
# A 侧（无公网机 / 容器）隧道守护 —— 多目标机版
#
# 用法:
#   1) 把本文件放到 A 上：/root/tunnel-<B别名>.sh
#   2) 改下面三个变量（B 地址 / 监听口 / 锁文件）
#   3) 启动：
#        setsid nohup /root/tunnel-<B别名>.sh >/dev/null 2>&1 </dev/null &
#        disown
#   4) 验证日志里出现 "supervisor started pid=..." —— 没有这行就是没启动
#
# 特性: flock 单实例（多台机器请用不同的 LOCK）、断线 5 秒重连、ServerAlive 探测。
# 注意: 清理进程时**不要**用 `pkill -f "...<B_IP>..."`，会杀掉你自己的登录会话。
#       用 `pgrep -af tunnel-<B别名>` 拿 PID 再 kill。
# ============================================================================
set -u

# ---------------- 按实际修改 ----------------
B_HOST="203.0.113.10"                       # B 的公网地址
B_USER="root"                                # B 上接收隧道的账号
B_SSH_PORT=22                                # B 的 sshd 端口
REMOTE_PORT=10022                            # B 上要开的监听口（只绑 127.0.0.1）
LOCAL_PORT=22                                # A 本地 sshd 端口
KEY="/root/.ssh/tunnel_key"                  # A 的出站私钥
KNOWN="/root/.ssh/known_hosts_${B_HOST//./_}" # B 的 host key（钉死）
LOG="/root/tunnel-${B_HOST//./_}.log"
LOCK="/var/run/ssh-tunnel-${B_HOST//./_}-${REMOTE_PORT}.lock"
# -------------------------------------------

log() { printf '[%(%F %T)T] %s\n' -1 "$*" >>"$LOG"; }

exec 9>"$LOCK"
flock -n 9 || { log "another instance holds $LOCK, exit 0 (NOT started)"; exit 0; }

log "supervisor started pid=$$ remote=$REMOTE_PORT"

while :; do
    if [ ! -f "$KEY" ]; then
        log "private key missing: $KEY; retry in 30s"
        sleep 30; continue
    fi
    touch "$KNOWN"; chmod 600 "$KNOWN"

    log "connecting ${B_USER}@${B_HOST}:${B_SSH_PORT} -> 127.0.0.1:${REMOTE_PORT}"
    ssh -N -T -F /dev/null -p "$B_SSH_PORT" -i "$KEY" \
        -o IdentitiesOnly=yes -o BatchMode=yes -o ExitOnForwardFailure=yes \
        -o ConnectTimeout=15 -o ServerAliveInterval=20 -o ServerAliveCountMax=3 \
        -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN" \
        -R "127.0.0.1:${REMOTE_PORT}:127.0.0.1:${LOCAL_PORT}" \
        "${B_USER}@${B_HOST}" >>"$LOG" 2>&1
    rc=$?
    log "disconnected rc=$rc; retry in 5s"
    sleep 5
done
