#!/bin/bash
# ============================================================================
# 公网机 B 侧一键部署：为多台无公网目标机开反向隧道入口
#
# 用法（在 B 上执行，每个目标机跑一次）:
#   bash b-side-onboard.sh <别名> <监听端口>
#   bash b-side-onboard.sh wb1 10022
#   bash b-side-onboard.sh wb2 10023
#
# 作用:
#   1) 生成/复用"B 登 A"的私钥 target_login_<别名>
#   2) 打印该私钥的公钥（拿去贴到 A 的 authorized_keys，带 from="127.0.0.1,::1"）
#   3) 打印命令清单：A 侧要做什么、怎么起隧道
#   4) 建立独立的 known_hosts_tunnel 文件
#
# 它不做的事（必须人工/A 侧完成）:
#   - 往 A 写公钥（B 此时还进不去 A）
#   - 把 A 的隧道公钥加进 B 的 authorized_keys（要等 A 生成）
# ============================================================================
set -euo pipefail

ALIAS="${1:?用法: $0 <别名> <监听端口>}"
RPORT="${2:?用法: $0 <别名> <监听端口>}"

case "$RPORT" in
  ''|*[!0-9]*) echo "端口必须是数字" >&2; exit 1 ;;
esac
if [ "$RPORT" -lt 1024 ] || [ "$RPORT" -gt 65535 ]; then
  echo "端口需在 1024-65535" >&2; exit 1
fi

SSHDIR=/root/.ssh
LOGIN_KEY="$SSHDIR/target_login_$ALIAS"
KNOWN="$SSHDIR/known_hosts_tunnel"

mkdir -p "$SSHDIR"; chmod 700 "$SSHDIR"

echo "==== 1/4 检查 B 侧前置 ===="
sshd -T | grep -qE '^gatewayports no' && echo "  ✓ GatewayPorts no" || echo "  !! GatewayPorts 不是 no，请改"
sshd -T | grep -qE '^allowtcpforwarding yes' && echo "  ✓ AllowTcpForwarding yes" || echo "  !! AllowTcpForwarding 不是 yes"
ss -lnt | grep -q ":$RPORT " && { echo "  !! 端口 $RPORT 已被占用，换一个"; exit 1; } || echo "  ✓ 端口 $RPORT 空闲"

echo "==== 2/4 生成/复用登录私钥 ===="
if [ -f "$LOGIN_KEY" ]; then
  echo "  ✓ 已存在，复用 $LOGIN_KEY"
else
  umask 077
  ssh-keygen -q -t ed25519 -N '' -f "$LOGIN_KEY" -C "B-to-A-$ALIAS"
  echo "  ✓ 新生成 $LOGIN_KEY"
fi
echo "  指纹: $(ssh-keygen -lf "$LOGIN_KEY.pub" | awk '{print $2}')"

echo "==== 3/4 建立独立 known_hosts ===="
touch "$KNOWN"; chmod 600 "$KNOWN"
echo "  ✓ $KNOWN"

echo "==== 4/4 下一步 ===="
cat <<EOF

在目标机 A（$ALIAS）上执行，把下面这一整行追加到 ~/.ssh/authorized_keys：

  from="127.0.0.1,::1" $(cat "$LOGIN_KEY.pub") B-to-A-$ALIAS

然后确认指纹一致（必须等于 $(ssh-keygen -lf "$LOGIN_KEY.pub" | awk '{print $2}')）。

A 侧生成出站密钥并把公钥发回来后，在 B 上追加受限授权（注意：不含 from=）：

  command="/bin/false",no-pty,no-agent-forwarding,no-X11-forwarding,no-user-rc,permitlisten="127.0.0.1:${RPORT}",permitopen="127.0.0.1:1" <A 的 tunnel_key.pub>

之后 A 侧用下面的命令起隧道（存成 supervisor 脚本，用 flock 单实例 + 循环重连）：
  ssh -N -T -F /dev/null -i /root/.ssh/tunnel_key -o IdentitiesOnly=yes -o BatchMode=yes \\
      -o ExitOnForwardFailure=yes -o ConnectTimeout=15 \\
      -o ServerAliveInterval=20 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=yes \\
      -o UserKnownHostsFile=/root/.ssh/known_hosts_<B别名> \\
      -R 127.0.0.1:${RPORT}:127.0.0.1:22 root@<B_IP>

验证（B 上）：
  ss -lntp | grep :${RPORT}
  ssh -p ${RPORT} -i $LOGIN_KEY -o BatchMode=yes -o UserKnownHostsFile=$KNOWN \\
      127.0.0.1 'hostname; id -un'
  期望 hostname 是 A 的名字，不是 B 自己的。

安全边界负向测试（B 上，应失败）：
  ssh -i $LOGIN_KEY -o BatchMode=yes 127.0.0.1 'echo SHOULD-NOT-PRINT'
EOF
