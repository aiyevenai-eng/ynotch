#!/bin/bash
set -u

APP_DIR="$HOME/Desktop/抖音字幕"
PORT="7860"
URL="http://127.0.0.1:${PORT}"
PID_FILE="$APP_DIR/server.pid"
LOG_FILE="$APP_DIR/server.log"

cd "$APP_DIR" || exit 1

is_ready() {
  /usr/bin/curl -fsS "$URL/" 2>/dev/null | /usr/bin/grep -q "抖音字幕提取"
}

if is_ready; then
  echo "服务已经在运行：$URL"
  /usr/bin/open "$URL"
  exit 0
fi

if [ -f "$PID_FILE" ]; then
  OLD_PID="$(cat "$PID_FILE")"
  if [ -n "$OLD_PID" ] && /bin/kill -0 "$OLD_PID" 2>/dev/null; then
    echo "发现旧服务进程 $OLD_PID，但页面暂时不可访问，等待它恢复..."
  else
    rm -f "$PID_FILE"
  fi
fi

if [ ! -f "$PID_FILE" ]; then
  echo "正在启动抖音字幕提取服务..."
  # 把服务输出写到日志文件，避免终端窗口关闭后 pty 失效导致 [Errno 5] Input/output error
  /usr/bin/nohup python3 -u server.py > "$LOG_FILE" 2>&1 &
  echo $! > "$PID_FILE"
fi

for _ in {1..30}; do
  if is_ready; then
    echo "服务已启动：$URL"
    /usr/bin/open "$URL"
    exit 0
  fi
  sleep 1
done

echo "服务启动超时，请查看日志：$LOG_FILE"
/usr/bin/open "$LOG_FILE"
exit 1
