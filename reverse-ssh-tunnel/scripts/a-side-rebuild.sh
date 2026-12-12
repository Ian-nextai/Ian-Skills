#!/bin/bash
# ============================================================================
# A 侧（容器/无 systemd、会被重建的那台）一键重建脚本
#
# 用途：容器被重建后（/root/.ssh、sshd、supervisord 配置全部消失），把整个
#       "被反向 SSH 的目标端" 一次性恢复出来。
#
# 用法：把本文件内容粘到新容器的 shell 里执行，或：
#         bash /root/a-side-rebuild.sh
#       跑完它会打印一行 A 的出站公钥，拿去 B 上追加授权即可。
#
# 幂等：重复执行不会重复生成密钥、不会重复追加配置。
# ============================================================================
set -euo pipefail

B_HOST="${B_HOST:-198.51.100.20}"     # B 的公网地址
B_PORT="${B_PORT:-22}"               # B 的 SSH 端口
B_USER="${B_USER:-root}"             # B 上接收隧道的账号
REMOTE_PORT="${REMOTE_PORT:-10023}"  # B 上要开的监听口（只绑 127.0.0.1）
LOCAL_PORT="${LOCAL_PORT:-22}"       # A 本地 sshd 端口
SSHD_DIR=/etc/ssh/sshd_config.d
KEY=/root/.ssh/tunnel_key

say() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
ok()  { printf '   \033[32m✓\033[0m %s\n' "$*"; }

say "1/7 安装 openssh-server"
export DEBIAN_FRONTEND=noninteractive
if dpkg -s openssh-server >/dev/null 2>&1; then
    ok "已安装：$(dpkg -l openssh-server | awk '/^ii/{print $3}')"
else
    apt-get update -qq && apt-get install -y -qq openssh-server
    ok "安装完成"
fi
mkdir -p /run/sshd

say "2/7 写 sshd 配置（只认公钥、禁转发、禁 root 密码）"
mkdir -p "$SSHD_DIR"
cat >"$SSHD_DIR/99-target-tunnel.conf" <<EOF
# 由 a-side-rebuild.sh 生成：本机是"被反向 SSH 的目标端"
AddressFamily inet
Port ${LOCAL_PORT}
PermitRootLogin prohibit-password
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AllowTcpForwarding no
X11Forwarding no
PermitTunnel no
AllowAgentForwarding no
MaxAuthTries 3
LoginGraceTime 20
ClientAliveInterval 30
ClientAliveCountMax 3
EOF
sshd -t && ok "sshd -t 通过"

say "3/7 生成本机出站密钥（A → B 那一跳）"
mkdir -p /root/.ssh && chmod 700 /root/.ssh
if [ -f "$KEY" ]; then
    ok "已存在，复用：$KEY"
else
    ssh-keygen -t ed25519 -N '' -f "$KEY" -C "target-tunnel" -q
    ok "新生成：$KEY"
fi
chmod 600 "$KEY"; chmod 644 "$KEY.pub"

say "4/7 写隧道配置与守护脚本（flock 单实例 + 断线重连）"
cat >/root/reverse-tunnel.env <<EOF
# 由 a-side-rebuild.sh 生成。改完让 supervisord 重启 reverse-tunnel 即可生效。
TUNNEL_HOST="${B_HOST}"
TUNNEL_USER="${B_USER}"
TUNNEL_PORT="${B_PORT}"
TUNNEL_REMOTE="${REMOTE_PORT}"
TUNNEL_LOCAL="${LOCAL_PORT}"
TUNNEL_STRICT="yes"
TUNNEL_KEY="${KEY}"
EOF
chmod 600 /root/reverse-tunnel.env

cat >/root/start-sshd.sh <<'EOF'
#!/bin/bash
# 容器内没有 systemd，用 supervisord 托管 sshd
mkdir -p /run/sshd
exec /usr/sbin/sshd -D -e
EOF

cat >/root/tunnel.sh <<'EOF'
#!/bin/bash
# A 侧隧道守护：flock 单实例 + 断线重连（由 supervisord 的 reverse-tunnel 拉起）
set -u
ENVFILE=/root/reverse-tunnel.env
LOG=/root/tunnel.log
LOCK=/var/run/ssh-reverse-tunnel.lock
KNOWN=/root/.ssh/known_hosts_target
log() { echo "[$(date '+%F %T')] $*" >>"$LOG"; }

exec 9>"$LOCK"
flock -n 9 || { log "another instance holds $LOCK, exit"; exit 0; }
log "tunnel supervisor started (pid $$)"

while :; do
    . "$ENVFILE" 2>/dev/null || { log "cannot read $ENVFILE"; sleep 30; continue; }
    HOST="${TUNNEL_HOST:-}"; USER="${TUNNEL_USER:-root}"; PORT="${TUNNEL_PORT:-22}"
    REMOTE="${TUNNEL_REMOTE:-10023}"; LOCAL="${TUNNEL_LOCAL:-22}"
    KEY="${TUNNEL_KEY:-/root/.ssh/tunnel_key}"

    [ -z "$HOST" ] && { log "TUNNEL_HOST 未配置，30s 后重试"; sleep 30; continue; }
    [ -f "$KEY" ] || { log "私钥 $KEY 不存在，30s 后重试"; sleep 30; continue; }

    if [ "${TUNNEL_STRICT:-no}" = "yes" ]; then
        STRICT_OPT="StrictHostKeyChecking=yes"
    else
        STRICT_OPT="StrictHostKeyChecking=accept-new"
    fi
    touch "$KNOWN"; chmod 600 "$KNOWN"

    log "connecting ${USER}@${HOST}:${PORT} remote 127.0.0.1:${REMOTE} -> local 127.0.0.1:${LOCAL}"
    ssh -N -T -F /dev/null -p "$PORT" -i "$KEY" \
        -o IdentitiesOnly=yes -o BatchMode=yes -o ExitOnForwardFailure=yes \
        -o ConnectTimeout=15 -o ServerAliveInterval=20 -o ServerAliveCountMax=3 \
        -o "$STRICT_OPT" -o UserKnownHostsFile="$KNOWN" \
        -R "127.0.0.1:${REMOTE}:127.0.0.1:${LOCAL}" \
        "${USER}@${HOST}" >>"$LOG" 2>&1
    log "disconnected rc=$?; retry in 5s"
    sleep 5
done
EOF
chmod 700 /root/start-sshd.sh /root/tunnel.sh
ok "已写入 /root/reverse-tunnel.env、/root/tunnel.sh、/root/start-sshd.sh"

say "5/7 注册到 supervisord（自动发现 include 目录与 socket，不重启 supervisord）"
SCONF=$(ps -eo args | sed -n 's#.*supervisord -c \([^ ]*\).*#\1#p' | head -1)
if [ -z "${SCONF:-}" ] || [ ! -f "$SCONF" ]; then
    echo "   !! 找不到 supervisord 配置文件，退化为后台 setsid 启动（重建后需重跑）"
    setsid nohup /root/tunnel.sh >/dev/null 2>&1 </dev/null &
    setsid nohup /root/start-sshd.sh >/dev/null 2>&1 </dev/null &
    ok "已用 setsid 拉起 sshd 与 tunnel"
else
    INCDIR=$(sed -n 's/^files *= *//p' "$SCONF" | tr ' ' '\n' | grep -v '^$' | sed 's#/[^/]*$##' | tail -1)
    [ -d "${INCDIR:-}" ] || INCDIR=/usr/local/share/supervisor
    # socket 路径里可能带 %(ENV_XXX)s 展开式，展不开就直接找
    SOCK=$(grep -m1 '^serverurl=unix://' "$SCONF" | sed 's#^serverurl=unix://##; s# *;.*##')
    case "$SOCK" in
        *'%('*) SOCK=$(find / -maxdepth 5 -name '*supervisor*.sock' 2>/dev/null | grep -v '/\.oldroot/' | head -1) ;;
    esac
    SOCK="${SOCK:-/var/run/supervisor.sock}"
    ok "supervisord.conf=$SCONF"
    ok "include 目录=$INCDIR  socket=$SOCK"

    mkdir -p "$INCDIR"
    cat >"$INCDIR/reverse-tunnel.conf" <<EOF
; 由 a-side-rebuild.sh 生成
[program:sshd]
command=/bin/bash /root/start-sshd.sh
autostart=true
autorestart=true
startsecs=2
startretries=1000
stopsignal=TERM
stopwaitsecs=3
stdout_logfile=/root/sshd-supervisor.log
stdout_logfile_maxbytes=1MB
stdout_logfile_backups=2
redirect_stderr=true

[program:reverse-tunnel]
command=/bin/bash /root/tunnel.sh
autostart=true
autorestart=true
startsecs=3
startretries=1000
stopasgroup=true
killasgroup=true
stopsignal=TERM
stopwaitsecs=5
stdout_logfile=/root/tunnel-supervisor.log
stdout_logfile_maxbytes=1MB
stdout_logfile_backups=2
redirect_stderr=true
EOF

    cat >/root/supervisor-reload.py <<'PYEOF'
#!/usr/bin/env python3
"""用 XML-RPC 让 supervisord 热加载配置（无需重启 supervisord）。
用法: python3 supervisor-reload.py <socket路径> [program名称]
"""
import socket, sys, xmlrpc.client

def rpc(sock, method, *params):
    body = xmlrpc.client.dumps(params, method)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock)
    s.sendall(("POST /RPC2 HTTP/1.0\r\nHost: localhost\r\nContent-Type: text/xml\r\n"
               "Content-Length: %d\r\n\r\n%s" % (len(body), body)).encode())
    buf = b""
    while True:
        d = s.recv(65536)
        if not d: break
        buf += d
    s.close()
    return xmlrpc.client.loads(buf.partition(b"\r\n\r\n")[2])[0][0]

if __name__ == "__main__":
    sock = sys.argv[1]
    prog = sys.argv[2] if len(sys.argv) > 2 else "reverse-tunnel"
    print("reloadConfig:", rpc(sock, "supervisor.reloadConfig"))
    print("addProcessGroup:", rpc(sock, "supervisor.addProcessGroup", prog))
    i = rpc(sock, "supervisor.getProcessInfo", prog)
    print("state=%s pid=%s spawnerr=%r" % (i.get("statename"), i.get("pid"), i.get("spawnerr")))
PYEOF
    # sshd 若已由 supervisord 之外的途径跑着，先确保有一个；热加载会顺带拉起两个 program
    python3 /root/supervisor-reload.py "$SOCK" sshd || true
    python3 /root/supervisor-reload.py "$SOCK" reverse-tunnel || true
    sleep 3
    ok "已热加载（等 10 秒再验证，热加载可能瞬断 sshd）"
fi

say "6/7 自检"
(ss -lntH | grep -q ":${LOCAL_PORT} " && ok "本地 sshd 在 ${LOCAL_PORT} 监听") || echo "   !! sshd 未监听 ${LOCAL_PORT}"
pgrep -f 'sshd -D' >/dev/null && ok "sshd 进程在" || echo "   !! sshd 进程不在"
pgrep -f 'tunnel.sh' >/dev/null && ok "tunnel.sh 守护在" || echo "   !! tunnel.sh 未运行"

say "7/7 收尾：把下面这一整行加到 B 的 authorized_keys"
echo
printf '%s\n' "command=\"/bin/false\",no-pty,no-agent-forwarding,no-X11-forwarding,no-user-rc,permitlisten=\"127.0.0.1:${REMOTE_PORT}\",permitopen=\"127.0.0.1:1\" $(cat "$KEY.pub")"
echo
cat <<EOF
在 B（${B_HOST}）上执行，把上面那一行写进授权：
  bash /root/tunnel/b-side-apply.sh '<上面那一行>'
然后 B 侧验证：
  ss -lntH | grep ${REMOTE_PORT}
  ssh -p ${REMOTE_PORT} -i /root/tunnel/target_login -o BatchMode=yes \\
      -o UserKnownHostsFile=/root/tunnel/known_hosts_tunnel 127.0.0.1 'hostname; id'
EOF
