#!/bin/bash
# ============================================================================
# B 侧巡检：区分「隧道断了」和「容器没了」
#
# 用法：
#   ./check-tunnels.sh                 # 用默认配置
#   ./check-tunnels.sh 10022:login1:WB1 10023:login2:WB2
#
# 退出码：0 = 全部正常；1 = 至少一台异常
#
# 判定逻辑：
#   端口无监听        -> 隧道断了 或 容器没了
#   端口在但登录失败  -> 隧道在，A 侧 sshd 有问题
#   登录成功但 hostname 变了 -> 容器被重建（不是隧道问题）
# ============================================================================
set -u

SSHDIR="${SSHDIR:-$HOME/.ssh}"
KNOWN="$SSHDIR/known_hosts_tunnel"
HOST_IP="${HOST_IP:-127.0.0.1}"

# 默认目标：端口:密钥文件:名称
if [ $# -eq 0 ]; then
    set -- "10022:target_login_1:WB1" "10023:target_login_2:WB2"
fi

# 记录上一次看到的 hostname，用于判断是否重建
STATE_FILE="${STATE_FILE:-/root/.tunnel-check-state}"
touch "$STATE_FILE"

rc=0
for spec in "$@"; do
    IFS=: read -r port key name <<< "$spec"
    keypath="$SSHDIR/$key"

    if ! ss -lnt 2>/dev/null | grep -q ":$port "; then
        echo "[$name] DOWN  端口 $port 无监听 —— 隧道断了或容器已被回收"
        rc=1
        continue
    fi

    out=$(ssh -p "$port" -i "$keypath" -o BatchMode=yes -o ConnectTimeout=8 \
            -o UserKnownHostsFile="$KNOWN" -o StrictHostKeyChecking=accept-new \
            "$HOST_IP" 'hostname; cut -d" " -f1 /proc/uptime' 2>&1)
    if [ $? -ne 0 ]; then
        echo "[$name] AUTH  端口在但登录失败：$(echo "$out" | tail -1)"
        rc=1
        continue
    fi

    hname=$(echo "$out" | sed -n 1p)
    uptime_s=$(echo "$out" | sed -n 2p)
    prev=$(grep "^$name=" "$STATE_FILE" 2>/dev/null | cut -d= -f2-)

    if [ -n "$prev" ] && [ "$prev" != "$hname" ]; then
        echo "[$name] REBUILT  hostname 变了：$prev -> $hname（不是隧道问题，需跑重建流程）"
        rc=1
    else
        days=$(awk -v s="$uptime_s" 'BEGIN{printf "%.1f", s/86400}')
        echo "[$name] OK     host=$hname uptime=${days}d"
    fi

    # 更新状态
    if [ -n "$prev" ]; then
        sed -i "s|^$name=.*|$name=$hname|" "$STATE_FILE"
    else
        echo "$name=$hname" >> "$STATE_FILE"
    fi
done

exit $rc
