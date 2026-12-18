#!/bin/bash
# ============================================================================
# 把手动起的隧道守护 + 保活 交给 supervisord 托管（一次性迁移）
#
# 为什么需要这一步：
#   手动 setsid 拉起的守护不会在容器重启后自动恢复。容器重启时进程全没，
#   但 /root 保留，需要有人再跑一次 bootstrap。交给 supervisord 后，
#   容器重启 → supervisord 起来 → autostart 拉起守护 → 全自动。
#
# 用法（在 A 容器里）：
#   setsid nohup bash /root/migrate-to-supervisor.sh >/root/migrate.log 2>&1 </dev/null &
#
# 为什么要 detach：脚本会停掉手动起的隧道守护，而你可能正通过那条隧道登录。
#
# 幂等：可以重复执行；已在 supervisord 下的不会重复添加。
# ============================================================================
set -u

LOG=/root/migrate.log

say() { printf '[%(%F %T)T] %s\n' -1 "$*" | tee -a "$LOG"; }

say "===== 开始迁移 ====="

# 1) 找出 supervisord 配置里的**所有** include 目录（可能不止一个）。
#
# 坑（2026-12 实测）：CloudStudio 的 include 行有两个目录：
#   files = %(ENV_IDE_EDITOR_SERVER_DIR)s_run/supervisord-conf/*.conf /usr/local/share/supervisor/*.conf
# 第一个（平台目录，%ENV 展开后）**在容器重建时会被清空**，只剩平台自己的
# vs-code.conf；第二个 /usr/local/share/supervisor 是**持久的**（重建后还在）。
#
# 第一次迁移时只把配置放进第一个目录 → 容器重建后配置没了 → supervisord
# 拉不起 tunnel-remote/keepalive → WB1 断了 39 小时（watchdog 告警 474 次）。
#
# 所以：必须把配置放到**持久**的那个目录；如果分不清哪个持久，就两个都放。
SCONF=$(ps -eo args | sed -n 's#.*supervisord -c \([^ ]*\).*#\1#p' | head -1)
if [ -z "${SCONF:-}" ] || [ ! -f "$SCONF" ]; then
    say "!! 找不到 supervisord 配置（进程里没有 supervisord -c ...）"
    exit 1
fi
say "supervisord.conf = $SCONF"

INCDIRS=""
for d in $(sed -n 's/^files *= *//p' "$SCONF" | tr ' ' '\n' | grep -v '^$' | sed 's#/[^/]*$##'); do
    # 展开 %(ENV_XXX)s
    if printf '%s' "$d" | grep -q '%('; then
        V=$(printf '%s' "$d" | sed -n 's/.*%(\\(ENV_[A-Za-z0-9_]*\\))s.*/\\1/p')
        if [ -n "$V" ]; then
            VAL=$(tr '\0' '\n' < /proc/1/environ | grep "^$V=" | cut -d= -f2)
            d=$(printf '%s' "$d" | sed "s#%($V)s#$VAL#g")
        fi
    fi
    [ -d "$d" ] && INCDIRS="$INCDIRS $d"
done
[ -z "$INCDIRS" ] && INCDIRS=" /usr/local/share/supervisor"
say "include 目录:$INCDIRS"

# 持久目录的判据：看目录里有没有「平台之外的旧文件」（mtime 早于本次容器启动）。
# 简单起见：优先用 /usr/local/share/supervisor（平台持久目录），两个都放最保险。
PERSIST_DIR=""
for d in $INCDIRS; do
    case "$d" in
        /usr/local/share/supervisor*) PERSIST_DIR="$d" ;;
    esac
done
[ -z "$PERSIST_DIR" ] && PERSIST_DIR=$(echo $INCDIRS | awk '{print $NF}')
say "持久 include 目录 = $PERSIST_DIR"

SOCK=$(grep -m1 '^serverurl=unix://' "$SCONF" | sed 's#^serverurl=unix://##; s# *;.*##')
case "$SOCK" in
    *'%('*) SOCK=$(find / -maxdepth 5 -name '*supervisor*.sock' 2>/dev/null \
                   | grep -v '/\.oldroot/' | head -1) ;;
esac
SOCK="${SOCK:-/var/run/supervisor.sock}"
say "socket = $SOCK"

# 2) 确认源配置存在，并把它复制到**所有** include 目录（尤其持久的那个）
RELOAD=/root/supervisor-reload.py
SRC_CONF=/root/reverse-tunnel-supervisor.conf

if [ ! -f "$SRC_CONF" ]; then
    say "!! 缺少 $SRC_CONF（先把 scripts/reverse-tunnel-supervisor.conf 拷到 /root/）"
    exit 1
fi
if [ ! -f "$RELOAD" ]; then
    say "!! 缺少 $RELOAD（先放 scripts/supervisor-reload.py）"
    exit 1
fi

for d in $INCDIRS; do
    cp "$SRC_CONF" "$d/reverse-tunnel-supervisor.conf" && say "  已放入 $d"
done

# 持久目录也单独确认一次（防止 INCDIRS 解析漏掉）
if [ -d "$PERSIST_DIR" ] && [ ! -f "$PERSIST_DIR/reverse-tunnel-supervisor.conf" ]; then
    cp "$SRC_CONF" "$PERSIST_DIR/reverse-tunnel-supervisor.conf" && say "  已放入 $PERSIST_DIR"
fi

# 3) 停掉手动起的守护（它们持有 flock，不先停 supervisord 拉不起来）
say "停止手动守护..."
for pat in '[b]ash /root/tunnel-remote\.sh$' '[b]ash /root/keepalive\.sh$'; do
    pids=$(ps -eo pid,args | awk -v p="$pat" '$0 ~ p {print $1}')
    for pid in $pids; do
        say "  kill $pid"
        kill "$pid" 2>/dev/null
    done
done
sleep 3
for pat in '[b]ash /root/tunnel-remote\.sh$' '[b]ash /root/keepalive\.sh$'; do
    pids=$(ps -eo pid,args | awk -v p="$pat" '$0 ~ p {print $1}')
    for pid in $pids; do kill -9 "$pid" 2>/dev/null; done
done
say "旧守护已停"

# 3b) 清理「孤儿 ssh -R」——关键一步！
#
# 守护被杀后，它派生的 ssh -R 子进程会变成 PPID=1 的孤儿并**继续占着 B 上的端口**。
# 此时 supervisord 拉起的新隧道会一直报：
#     Error: remote port forwarding failed for listen port 10022
# 结果"看起来通"（端口确实有人监听）但其实是孤儿在顶着，新隧道永远连不上，
# 孤儿一死就全断。
#
# 判据：PPID=1 + 命令行含本隧道目标 IP（从 /root/tunnel-remote.sh 提取）
# 注意：不要用 '127.0.0.1:' 这种宽泛匹配——会误伤香港等其他中继机的隧道。
say "清理孤儿 ssh -R ..."
# 从 tunnel-remote.sh 里取 B_HOST（形如 B_HOST="1.2.3.4" 或 root@1.2.3.4）
TARGET_IP=$(grep -oE 'root@[0-9.]+' /root/tunnel-remote.sh 2>/dev/null | head -1 | sed 's/root@//')
if [ -z "$TARGET_IP" ]; then
    TARGET_IP=$(grep -oE 'B_HOST="[0-9.]+"' /root/tunnel-remote.sh 2>/dev/null | head -1 | grep -oE '[0-9.]+')
fi
say "  本隧道目标 IP = ${TARGET_IP:-未知}"
orphans=""
if [ -n "$TARGET_IP" ]; then
    for pid in $(ps -eo pid,ppid,args | awk '/^ *[0-9]+ +1 ssh -N -T/ {print $1}'); do
        cmd=$(ps -o args= -p "$pid" 2>/dev/null)
        if printf '%s' "$cmd" | grep -qF "$TARGET_IP"; then
            orphans="$orphans $pid"
        fi
    done
fi
if [ -n "$orphans" ]; then
    say "  发现孤儿:$orphans"
    echo $orphans | xargs -r kill 2>/dev/null
    sleep 2
    for pid in $orphans; do kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null; done
    say "  孤儿已清理"
else
    say "  无孤儿"
fi
sleep 1

# 4) 热加载 supervisord 配置（不重启 supervisord 本身）
say "热加载 supervisord..."
python3 "$RELOAD" "$SOCK" tunnel-remote keepalive 2>&1 | tee -a "$LOG"

sleep 8

# 5) 验证
say "===== 验证 ====="
python3 - "$SOCK" <<'PY' 2>&1 | tee -a "$LOG"
import socket, sys, xmlrpc.client
def rpc(sock, method, *params):
    body = xmlrpc.client.dumps(params, method)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sock)
    s.sendall(("POST /RPC2 HTTP/1.0\r\nHost: localhost\r\nContent-Type: text/xml\r\n"
               "Content-Length: %d\r\n\r\n%s" % (len(body), body)).encode())
    buf = b""
    while True:
        d = s.recv(65536)
        if not d: break
        buf += d
    s.close()
    return xmlrpc.client.loads(buf.partition(b"\r\n\r\n")[2])[0][0]
sock = sys.argv[1]
for p in ("tunnel-remote", "keepalive"):
    try:
        i = rpc(sock, "supervisor.getProcessInfo", p)
        print("  %-14s state=%s pid=%s" % (p, i.get("statename"), i.get("pid")))
    except Exception as e:
        print("  %-14s ERROR %s" % (p, e))
PY

say "进程表（PPID 应为 supervisord 的 pid）："
ps -eo pid,ppid,args | grep -E '[b]ash /root/(tunnel-remote|keepalive)' | tee -a "$LOG"

say "===== 迁移结束 ====="
