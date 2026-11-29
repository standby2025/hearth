#!/bin/zsh
# 编译 Hearth.app（含图标）→ 签名 → 安装到 /Applications，并准备后台桥的运行目录。
# 只需要 Xcode Command Line Tools（xcode-select --install），不需要完整的 Xcode。
#
# 签名身份（按顺序）：环境变量 HEARTH_SIGN_IDENTITY → app/.signing-identity 文件 →
# 钥匙串里名为 "Hearth Local Signing" 的证书 → 临时签名（ad-hoc）。
# 用固定的证书签名，重新编译后系统授予的"本地网络""通知"权限才不会失效；
# 可以用 scripts/create-signing-identity.sh 生成一个本地自签证书。
set -euo pipefail
HERE=${0:A:h}
ROOT=${HERE:h}
BUILD=$HERE/build
APP=$BUILD/Hearth.app
RUNTIME="$HOME/Library/Application Support/Hearth"
INSTALL_DIR=${HEARTH_INSTALL_DIR:-/Applications}

# ---------- 签名身份 ----------
IDENTITY=${HEARTH_SIGN_IDENTITY:-}
if [[ -z $IDENTITY && -f $HERE/.signing-identity ]]; then IDENTITY=$(<"$HERE/.signing-identity"); fi
if [[ -z $IDENTITY ]] && security find-identity -p codesigning 2>/dev/null | grep -q '"Hearth Local Signing"'; then
  IDENTITY="Hearth Local Signing"
fi
if [[ -z $IDENTITY ]]; then
  IDENTITY="-"
  echo "⚠️  没有找到固定的签名证书，使用临时签名：每次重新编译后都要重新授权本地网络和通知。" >&2
fi

# ---------- 编译 App ----------
rm -rf "$BUILD" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$BUILD/tmp"

# 图标：make_icon.swift 画 1024 的 PNG，再生成 .icns
cp "$HERE/make_icon.swift" "$BUILD/tmp/main.swift"
swiftc -swift-version 5 "$BUILD/tmp/main.swift" "$HERE/HearthGlyph.swift" -o "$BUILD/tmp/make_icon"
"$BUILD/tmp/make_icon" "$BUILD/tmp/icon_1024.png" >/dev/null
ICONSET=$BUILD/tmp/AppIcon.iconset && mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$BUILD/tmp/icon_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$BUILD/tmp/icon_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cp "$BUILD/tmp/icon_1024.png" "$BUILD/icon_1024.png"

swiftc -parse-as-library -swift-version 5 -target arm64-apple-macos15.0 -O \
  -o "$APP/Contents/MacOS/Hearth" "$HERE/HearthApp.swift" "$HERE/HearthGlyph.swift" "$HERE/Updater.swift"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
"$HERE/stamp-version.sh" "$ROOT" "$APP/Contents/Info.plist"  # 版本号来自 VERSION + git，见 stamp-version.sh
codesign --force --options runtime -s "$IDENTITY" "$APP"
rm -rf "$BUILD/tmp"

# ---------- 后台桥运行目录（不会动 config.json、配对密钥和日志）----------
mkdir -p "$RUNTIME/devices"
cp "$ROOT/bridge/hearth_bridge.py" "$RUNTIME/hearth_bridge.py"
cp "$ROOT/bridge/devices/lgtv.py" "$RUNTIME/devices/lgtv.py"
# 检查更新 / 一键更新用：更新脚本（先写临时文件再改名，正在跑的更新不会读到半个文件）和源码目录的位置
cp "$ROOT/scripts/update.sh" "$RUNTIME/update.sh.tmp" && chmod +x "$RUNTIME/update.sh.tmp" && mv -f "$RUNTIME/update.sh.tmp" "$RUNTIME/update.sh"
print -r -- "$ROOT" > "$RUNTIME/source-path"
if [[ ! -x $RUNTIME/.venv/bin/python ]]; then
  echo "创建 Python 虚拟环境：$RUNTIME/.venv"
  if command -v uv >/dev/null; then uv venv -q --python 3.12 "$RUNTIME/.venv"; else python3 -m venv "$RUNTIME/.venv"; fi
fi
if command -v uv >/dev/null; then
  uv pip install -q --python "$RUNTIME/.venv/bin/python" -r "$ROOT/requirements.txt"
else
  "$RUNTIME/.venv/bin/python" -m pip install -q -r "$ROOT/requirements.txt"
fi

# ---------- 安装并启动 ----------
osascript -e 'quit app "Hearth"' 2>/dev/null || true
for i in {1..10}; do pgrep -xq Hearth || break; sleep 0.5; done
rm -rf "$INSTALL_DIR/Hearth.app"
cp -R "$APP" "$INSTALL_DIR/"
open "$INSTALL_DIR/Hearth.app"
echo "installed $INSTALL_DIR/Hearth.app (signed with: $IDENTITY)"
