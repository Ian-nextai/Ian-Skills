#!/usr/bin/env bash
# 用 Cloudflare Quick Tunnel 为本地文件/目录生成临时公网分享链接。
# 用法: cf-share.sh <文件或目录> [端口]
# 输出: SHARE_URL=... 和 CLEANUP_CMD=...
# 说明:
#   - 只把目标复制/链接到一个临时目录再对外提供，不会暴露父目录内容。
#   - 链接在隧道进程存活期间有效；执行 CLEANUP_CMD 即销毁。
set -euo pipefail

TARGET="${1:-.}"
PORT="${2:-}"
CLOUDFLARED="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"

if [ ! -e "$TARGET" ]; then
  echo "Error: 目标不存在: $TARGET" >&2
  exit 1
fi
if [ ! -x "$CLOUDFLARED" ]; then
  CLOUDFLARED=$(command -v cloudflared || true)
fi
if [ -z "${CLOUDFLARED:-}" ] || [ ! -x "$CLOUDFLARED" ]; then
  echo "Error: 找不到 cloudflared" >&2
  exit 1
fi

# 独立分享目录：只暴露目标本身
SHARE_DIR=$(mktemp -d /tmp/cf-share.XXXXXX)
cleanup() {
  [ -n "${HTTP_PID:-}" ] && kill "$HTTP_PID" 2>/dev/null || true
  [ -n "${CF_PID:-}" ] && kill "$CF_PID" 2>/dev/null || true
  rm -rf "$SHARE_DIR"
}
trap 'cleanup' EXIT

if [ -f "$TARGET" ]; then
  BASE=$(basename "$TARGET")
  ln -s "$(realpath "$TARGET")" "$SHARE_DIR/$BASE"
  SUFFIX="/$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$BASE")"
else
  cp -a "$TARGET"/. "$SHARE_DIR"/
  SUFFIX="/"
fi

if [ -z "$PORT" ]; then
  PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
fi
LOG_FILE="/tmp/cf_share_$$_${PORT}.log"

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$SHARE_DIR" >/dev/null 2>&1 &
HTTP_PID=$!

"$CLOUDFLARED" tunnel --no-autoupdate --url "http://127.0.0.1:${PORT}" >"$LOG_FILE" 2>&1 &
CF_PID=$!

# 等本地服务起来
for _ in $(seq 1 10); do
  code=$(curl -s -m 2 -o /dev/null -w "%{http_code}" "http://127.0.0.1:${PORT}${SUFFIX}" 2>/dev/null || true)
  [ "$code" = "200" ] && break
  sleep 0.5
done

URL=""
for _ in $(seq 1 30); do
  URL=$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$LOG_FILE" 2>/dev/null | head -n 1 || true)
  [ -n "$URL" ] && break
  if ! kill -0 "$CF_PID" 2>/dev/null; then break; fi
  sleep 1
done

if [ -z "$URL" ]; then
  echo "Error: 获取隧道链接超时，日志如下：" >&2
  tail -n 30 "$LOG_FILE" >&2 || true
  exit 1
fi

# 成功后让隧道继续在后台运行，别再触发清理
trap - EXIT

echo "SHARE_URL=${URL}${SUFFIX}"
echo "CLEANUP_CMD=kill ${HTTP_PID} ${CF_PID}; rm -rf ${SHARE_DIR}"
