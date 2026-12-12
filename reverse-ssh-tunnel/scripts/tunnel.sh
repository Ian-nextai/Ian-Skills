#!/bin/bash
# A 侧（无公网机）隧道守护：flock 单实例 + 断线重连
# 用法: setsid nohup /root/tunnel.sh >/dev/null 2>&1 < /dev/null &
set -u

LOG=/root/tunnel.log
LOCK=/var/run/ssh-reverse-tunnel.lock
HOST="${TUNNEL_HOST:-198.51.100.20}"      # B 的地址
PORT="${TUNNEL_REMOTE_PORT:-10022}"      # B 上要开的监听口
KEY="${TUNNEL_KEY:-/root/.ssh/tunnel_key}"

exec 9>"$LOCK"
flock -n 9 || exit 0                     # 已有实例在跑，静默退出

echo "[$(date '+%F %T')] tunnel supervisor started (pid $$)" >>"$LOG"

while :; do
    echo "[$(date '+%F %T')] connecting ${HOST} 127.0.0.1:${PORT} -> 127.0.0.1:22" >>"$LOG"
    ssh -N -T -F /dev/null \
        -i "$KEY" \
        -o IdentitiesOnly=yes \
        -o BatchMode=yes \
        -o ExitOnForwardFailure=yes \
        -o ConnectTimeout=15 \
        -o ServerAliveInterval=20 \
        -o ServerAliveCountMax=3 \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile=/root/.ssh/known_hosts_target \
        -R 127.0.0.1:${PORT}:127.0.0.1:22 \
        root@"${HOST}" >>"$LOG" 2>&1
    rc=$?
    echo "[$(date '+%F %T')] disconnected rc=${rc}; retry in 5s" >>"$LOG"
    sleep 5
done
