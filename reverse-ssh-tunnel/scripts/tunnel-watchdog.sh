#!/bin/bash
# ============================================================================
# B 侧定时巡检：检查所有反向隧道目标是否健康
#
# 设计目标：不只是"报告"，还要能"自愈"和"告警"。
#
# 三种故障分级：
#   OK       端口在 + 能登录 + hostname 未变
#   DEGRADED 端口在 + 能登录 + hostname 变了（容器重建，隧道仍可用）
#   DOWN     端口无监听 或 登录失败
#
# 对 DOWN 的处理：
#   1. 记录到状态文件（用于判断"持续多久"）
#   2. 可选自动恢复（AUTO_RECOVER=1，尝试通过其他路径重启 A 侧守护）
#   3. 可选告警（ALERT_CMD，交给外部命令，如 webhook）
#
# 用法：
#   ./tunnel-watchdog.sh                  # 默认配置
#   AUTO_RECOVER=1 ./tunnel-watchdog.sh   # 开启自动恢复尝试
#   ALERT_CMD='curl -s -X POST ...' ./tunnel-watchdog.sh
#
# 退出码：0 全部正常；1 有 DEGRADED；2 有 DOWN
# ============================================================================
set -u

SSHDIR="${SSHDIR:-$HOME/.ssh}"
KNOWN="$SSHDIR/known_hosts_tunnel"
HOST_IP="${HOST_IP:-127.0.0.1}"
STATE_DIR="${STATE_DIR:-/root/tunnel/state}"
LOG="${WATCHDOG_LOG:-/root/tunnel/watchdog.log}"
AUTO_RECOVER="${AUTO_RECOVER:-0}"
ALERT_CMD="${ALERT_CMD:-}"
ALERT_AFTER="${ALERT_AFTER:-2}"   # 连续失败几次才告警（防抖）

mkdir -p "$STATE_DIR"

# 默认目标：端口:密钥文件:名称
if [ $# -eq 0 ]; then
    set -- "10022:target_login_1:WB1" "10023:target_login_2:WB2"
fi

log() { printf '[%(%F %T)T] %s\n' -1 "$*" >> "$LOG"; }
now() { date '+%F %T'; }

alert() {
    local msg="$1"
    log "ALERT: $msg"
    if [ -n "$ALERT_CMD" ]; then
        # shellcheck disable=SC2086
        $ALERT_CMD "$msg" >>"$LOG" 2>&1 || log "alert command failed"
    fi
}

worst=0
for spec in "$@"; do
    IFS=: read -r port key name <<< "$spec"
    keypath="$SSHDIR/$key"
    statefile="$STATE_DIR/$name.state"
    failfile="$STATE_DIR/$name.fails"

    status="OK"
    detail=""

    # ① 端口在不在
    if ! ss -lnt 2>/dev/null | grep -q ":$port "; then
        status="DOWN"
        detail="端口 $port 无监听"
    else
        # ② 能不能登录（真实数据通路）
        out=$(ssh -p "$port" -i "$keypath" -o BatchMode=yes -o ConnectTimeout=8 \
                -o UserKnownHostsFile="$KNOWN" -o StrictHostKeyChecking=accept-new \
                "$HOST_IP" 'hostname' 2>&1)
        if [ $? -ne 0 ]; then
            status="DOWN"
            detail="登录失败: $(echo "$out" | tail -1)"
        else
            hname=$(echo "$out" | tail -1 | tr -d '\r')
            prev=""
            [ -f "$statefile" ] && prev=$(cat "$statefile")
            if [ -n "$prev" ] && [ "$prev" != "$hname" ]; then
                status="DEGRADED"
                detail="hostname 变了: $prev -> $hname（容器重建）"
            else
                detail="host=$hname"
            fi
            echo "$hname" > "$statefile"
        fi
    fi

    # 失败计数（用于告警防抖）
    fails=0
    [ -f "$failfile" ] && fails=$(cat "$failfile" 2>/dev/null || echo 0)
    if [ "$status" = "DOWN" ]; then
        fails=$((fails + 1))
    else
        fails=0
    fi
    echo "$fails" > "$failfile"

    # 输出
    printf '[%s] %-4s %-8s %s\n' "$(now)" "$name" "$status" "$detail"
    log "$name $status $detail"

    # 告警（连续失败达到阈值）
    if [ "$status" = "DOWN" ] && [ "$fails" -ge "$ALERT_AFTER" ]; then
        alert "$name 已连续 ${fails} 次 DOWN：$detail"
    fi

    # 自动恢复（可选）
    if [ "$status" = "DOWN" ] && [ "$AUTO_RECOVER" = "1" ]; then
        log "$name 尝试自动恢复（AUTO_RECOVER=1）"
        # 注意：B 无法主动连 A（A 在 NAT 后），所以这里只能做"提示"而非真正修复。
        # 若 A 还有其他可达路径（如另一台中继机），在此处追加。
        log "$name 需要人工介入：在 A 上跑 /root/.rebuild-bootstrap.sh"
    fi

    case "$status" in
        DOWN)     worst=2 ;;
        DEGRADED) [ "$worst" -lt 2 ] && worst=1 ;;
    esac
done

# 日志轮转
if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 2097152 ]; then
    tail -2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

exit $worst
