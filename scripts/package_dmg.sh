#!/usr/bin/env bash
# Package a compiled QuoteTerminal.app into a drag-to-Applications DMG.
#
# Usage: scripts/package_dmg.sh [APP_PATH] [OUTPUT_DIR]
#   APP_PATH   compiled bundle (default: /Applications/QuoteTerminal.app)
#   OUTPUT_DIR output folder (default: dist)
#
# The staged bundle excludes local runtime state and backups, re-signs ad-hoc,
# and ships the current bridge baseline (quotes / K-lines / news caches) so a
# fresh install renders immediately. Runtime files (notes, logs, SQLite DBs)
# stay out of the image.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_SRC="${1:-/Applications/QuoteTerminal.app}"
OUT_DIR="${2:-$REPO_ROOT/dist}"
BUNDLE="$APP_SRC/Contents"

[ -d "$BUNDLE" ] || { echo "app bundle not found: $APP_SRC" >&2; exit 1; }
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUNDLE/Info.plist")"
ARCH="$(lipo -archs "$BUNDLE/MacOS/QuoteTermApp" | awk '{print $1}')"
NAME="QuoteTerminal-${VERSION}-${ARCH}.dmg"

WORK="$(mktemp -d /tmp/qt-dmg.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/stage"
VOL="$WORK/vol"
mkdir -p "$STAGE" "$VOL/QuoteTerminal"

# 1) Copy the bundle without backups, logs, or personal runtime state.
rsync -a \
  --exclude 'MacOS/*.bak*' \
  --exclude 'Resources/bridge/*.bak*' \
  --exclude 'Resources/bridge/__pycache__' \
  --exclude 'Resources/bridge/kline_cache' \
  --exclude 'Resources/bridge/notes' \
  --exclude 'Resources/bridge/*.sqlite3*' \
  --exclude 'Resources/bridge/observability.jsonl*' \
  --exclude 'Resources/bridge/*.log' \
  --exclude 'Resources/bridge/_refresh_signal.json' \
  --exclude 'Resources/bridge/.refresher.pid' \
  --exclude 'Resources/bridge/.kline_mode' \
  --exclude 'Resources/bridge/alerts.jsonl' \
  --exclude 'Resources/bridge/diag_*.png' \
  --exclude '.DS_Store' \
  "$APP_SRC" "$STAGE/"
APP="$STAGE/QuoteTerminal.app"
rm -f "$APP/Contents/Resources/QuoteTerminal.icns" 2>/dev/null || true

# 2) Ship the warm market baseline (no notes / no logs / no SQLite) if present.
BR="$APP/Contents/Resources/bridge"
for f in bridge.json live.json payload.json mcp_raw \
         _codes_state.json _ingest_state.json _news_cache.json \
         _supplementary_cache.json _kline_upgraded.json \
         _quote_no_data.json _minute_no_data.json _kline_no_data.json _tv_kline_fail.json; do
  if [ -f "$BUNDLE/Resources/bridge/$f" ]; then
    cp -Rp "$BUNDLE/Resources/bridge/$f" "$BR/"
  fi
done
# A stale zero-length sqlite WAL sidecar is harmless, but never ship DBs.
rm -f "$BR"/*.sqlite3* 2>/dev/null || true

# 3) Ad-hoc sign so the bundle seal is valid after stripping runtime files.
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
codesign -v --deep --strict "$APP"

# 4) Assemble the volume.
cp -R "$APP" "$VOL/QuoteTerminal/"
ln -sfn /Applications "$VOL/QuoteTerminal/Applications"
cat > "$VOL/QuoteTerminal/安装说明.txt" <<EOF
QuoteTerminal v${VERSION} 安装说明
==============================

1. 将 QuoteTerminal.app 拖入右侧「Applications（应用程序）」文件夹。
2. 首次启动：在「应用程序」中右键点击 QuoteTerminal → 选择「打开」，
   在弹窗中再次点击「打开」。
   （本版本未做 Apple 开发者公证签名，若系统提示"无法验证开发者"，
    这是正常现象，右键打开即可；如仍被拦截，可在
    「系统设置 → 隐私与安全性」底部点击「仍要打开」。）
   也可在终端执行：
     xattr -dr com.apple.quarantine /Applications/QuoteTerminal.app
3. 运行需要本机已有 Python 3（推荐 Anaconda 或 python.org 安装版，
   路径 /opt/anaconda3/bin/python3 或 /usr/local/bin/python3）。
4. 卸载：退出 App 后将 /Applications/QuoteTerminal.app 移入废纸篓即可。

版本：${VERSION}　架构：${ARCH}　最低系统：macOS 14
项目地址：https://github.com/idea-art/QuoteTerminal
EOF

# 5) Compress into a read-only UDZO image.
OUT="$OUT_DIR/$NAME"
rm -f "$OUT"
hdiutil create -volname "QuoteTerminal ${VERSION}" \
  -srcfolder "$VOL/QuoteTerminal" -ov -format UDZO -fs HFS+ "$OUT" >/dev/null
( cd "$OUT_DIR" && shasum -a 256 "$NAME" > "$NAME.sha256" )
echo "built: $OUT ($(du -h "$OUT" | awk '{print $1}'))"
cat "$OUT_DIR/$NAME.sha256"
