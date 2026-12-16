#!/usr/bin/env bash
# 构建（如有需要）并启动原生 macOS App「cncontrol」。
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/cncontrol.app"
BIN="$APP/Contents/MacOS/cncontrol"
NEED_BUILD=0
if [[ ! -x "$BIN" ]]; then
  NEED_BUILD=1
else
  for f in tools/app.swift tools/voiceprint.swift tools/audio_io.swift tools/hud_ui.swift server.py bin/skyctl assets/AppIcon.icns assets/voiceprint_fbank.bin assets/EcapaEmbedding.mlmodelc build_app.sh; do
    if [[ -e "$f" && "$f" -nt "$BIN" ]]; then
      NEED_BUILD=1
      break
    fi
  done
fi
if [[ "$NEED_BUILD" == "1" ]]; then
  ./build_app.sh
fi
open "$APP"
