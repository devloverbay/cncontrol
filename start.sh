#!/usr/bin/env bash
# 启动豆包视频通话 Demo，并自动打开浏览器。
# 用法：
#   ./start.sh                 # 页面里粘贴 API Key
#   VOLC_API_KEY=xxx ./start.sh
#   或把 VOLC_API_KEY=xxx 写进同目录 .env 文件
set -euo pipefail
cd "$(dirname "$0")"

if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

exec python3 server.py --open "$@"
