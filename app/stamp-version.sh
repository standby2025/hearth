#!/bin/zsh
# 把版本信息写进 App 的 Info.plist：
#   CFBundleShortVersionString = 仓库根目录 VERSION 文件的内容
#   CFBundleVersion            = git rev-list --count HEAD
#   HearthGitCommit            = 短 commit hash；有未提交的改动（只看已跟踪的文件，和 git describe --dirty 一致）时加 -dirty
# 不在 git 仓库里（比如源码压缩包）时，拿不到的值都写 unknown，不会失败。
# 用法：stamp-version.sh <源码根目录> <Info.plist>
set -euo pipefail
ROOT=${1:?用法：stamp-version.sh <源码根目录> <Info.plist>}
PLIST=${2:?用法：stamp-version.sh <源码根目录> <Info.plist>}
ROOT=${ROOT:A}

VERSION=unknown
if [[ -r $ROOT/VERSION ]]; then
  VERSION=$(tr -d '[:space:]' < "$ROOT/VERSION")
  [[ -n $VERSION ]] || VERSION=unknown
fi

BUILD=unknown
COMMIT=unknown
# 只认"源码根目录本身就是仓库顶层"：压缩包解压到别的仓库里时，不能拿外层仓库的信息
TOP=$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null || true)
if [[ -n $TOP && ${TOP:A} == $ROOT ]]; then
  BUILD=$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo unknown)
  COMMIT=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
  if [[ $COMMIT != unknown ]]; then
    git -C "$ROOT" update-index -q --refresh >/dev/null 2>&1 || true
    git -C "$ROOT" diff-index --quiet HEAD -- 2>/dev/null || COMMIT="$COMMIT-dirty"
  fi
fi

set_key() {  # 键已存在就改，不存在就加
  /usr/libexec/PlistBuddy -c "Set :$1 $2" "$PLIST" 2>/dev/null ||
    /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$PLIST"
}
set_key CFBundleShortVersionString "$VERSION"
set_key CFBundleVersion "$BUILD"
set_key HearthGitCommit "$COMMIT"
echo "version $VERSION ($BUILD · $COMMIT)"
