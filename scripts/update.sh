#!/bin/zsh
# Hearth 检查更新 / 一键从源码更新。App 调用它，也可以在终端里单独跑（方便测试）。
#
#   update.sh check     <源码目录> <当前版本>         拉取 v* tag，看有没有比当前版本新的
#   update.sh preflight <源码目录> <tag>              检查能不能更新：只读，不改源码目录
#   update.sh run       <源码目录> <tag> [<App pid>]  git merge --ff-only <tag>，再跑 ./app/build.sh
#
# 输出每行一个 key=value（App 解析）：
#   check     → status=available tag=… version=…  |  status=uptodate latest=…  |  status=error msg=…
#   preflight → status=ok  |  status=refused msg=…  |  status=error msg=…
# 退出码：0 = 正常（available / uptodate / ok），2 = 拒绝更新，1 = 出错。
#
# run 的过程写到运行目录的 update.log，状态写到 update-status（state=running|failed|succeeded），
# App 运行中会轮询它，下次启动时也会读它来显示上次更新的结果。
# App 用脱离自己的方式（新会话，posix_spawn + SETSID）启动 run：build.sh 会先退出 App，再装新的、再启动，
# 同时只有一个后台桥的顺序完全由 build.sh 保证，这里不绕过它。
#
# 版本 tag 只认 vX.Y.Z（如 v0.2.0）；v1.0.0-rc1 这类不参与比较。
# 环境变量：HEARTH_RUNTIME 覆盖运行目录，HEARTH_INSTALL_DIR 覆盖安装目录（和 build.sh 一致），
# HEARTH_FETCH_TIMEOUT 拉取超时秒数（默认 30）。
set -uo pipefail

CMD=${1:-}
RUNTIME=${HEARTH_RUNTIME:-$HOME/Library/Application Support/Hearth}
INSTALL_DIR=${HEARTH_INSTALL_DIR:-/Applications}
APP_PROCESS=${HEARTH_APP_PROCESS:-Hearth}  # 只给测试用：换成别的进程名，避免碰到真在运行的 Hearth
export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/usr/bin/false SSH_ASKPASS=/usr/bin/false
export GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-"ssh -o BatchMode=yes -o ConnectTimeout=15"}

# run 期间 git merge 和 build.sh 都会改写这个脚本文件本身；zsh 是边读边执行的，所以先复制一份再跑
if [[ $CMD == run && -z ${HEARTH_UPDATE_COPY:-} ]]; then
  TMP_COPY=$(mktemp -t hearth-update) && cp "$0" "$TMP_COPY" || { echo "status=error"; echo "msg=无法复制更新脚本"; exit 1; }
  HEARTH_UPDATE_COPY=$TMP_COPY exec /bin/zsh -f "$TMP_COPY" "$@"
fi

out() { print -r -- "$1=${2//$'\n'/ }"; }
die() { out status error; out msg "$1"; exit 1; }
refuse() { out status refused; out msg "$1"; exit 2; }

# 源码目录必须本身就是仓库顶层；返回规范化后的绝对路径
repo_root() {
  local src=${1:A} top
  [[ -d $src ]] || return 1
  top=$(git -C "$src" rev-parse --show-toplevel 2>/dev/null) || return 1
  [[ ${top:A} == $src ]] || return 1
  print -r -- "$src"
}

# X.Y.Z → 可比较的整数；不是 X.Y.Z 时当成 0.0.0
semver_key() {
  local v=${1#v}
  if [[ $v =~ '^([0-9]+)\.([0-9]+)\.([0-9]+)$' ]]; then
    print -r -- $(( match[1] * 1000000 + match[2] * 1000 + match[3] ))
  else
    print -r -- 0
  fi
}

# 本地已有的 vX.Y.Z tag 里最大的那个
latest_tag() {
  git -C "$1" tag -l 'v*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' |
    sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 | sed 's/^/v/'
}

# 带超时的 git fetch --tags（macOS 没有 timeout 命令）
fetch_tags() {
  local src=$1 secs=${HEARTH_FETCH_TIMEOUT:-30} pid watcher rc
  git -C "$src" remote get-url origin >/dev/null 2>&1 || { echo "源码目录没有 origin 远端"; return 1; }
  git -C "$src" fetch --quiet --tags origin 2>&1 &
  pid=$!
  ( sleep $secs; kill $pid 2>/dev/null ) >/dev/null 2>&1 &  # 不能占着 $(...) 的输出管道
  watcher=$!
  wait $pid; rc=$?
  kill $watcher 2>/dev/null; wait $watcher 2>/dev/null
  (( rc == 0 )) || { echo "git fetch 失败或超时（${secs} 秒）"; return 1; }
}

cmd_check() {
  local src current latest err
  src=$(repo_root "${1:-}") || die "源码目录不是 git 仓库：${1:-（未设置）}"
  current=${2:-unknown}
  err=$(fetch_tags "$src") || die "${err:-拉取 tag 失败}"
  latest=$(latest_tag "$src")
  if [[ -n $latest ]] && (( $(semver_key "$latest") > $(semver_key "$current") )); then
    out status available; out tag "$latest"; out version "${latest#v}"
  else
    out status uptodate; out latest "${latest:-无}"
  fi
}

# 只读检查，满足条件返回 0；不满足时把原因写到 stdout 并返回 2（出错返回 1）
check_ready() {
  local src=$1 tag=$2 branch dirty
  [[ $tag =~ '^v[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "不是版本 tag：$tag"; return 1; }
  git -C "$src" rev-parse -q --verify "refs/tags/$tag^{commit}" >/dev/null || { echo "源码目录里没有 tag $tag，请先检查更新"; return 1; }
  branch=$(git -C "$src" symbolic-ref -q --short HEAD) || { echo "源码目录不在任何分支上（分离 HEAD），请先切回 main"; return 2; }
  [[ $branch == main ]] || { echo "源码目录在 $branch 分支上，只能在 main 上更新"; return 2; }
  dirty=$(git -C "$src" status --porcelain 2>/dev/null | head -3 | sed 's/^...//' | tr '\n' ' ')
  [[ -z $dirty ]] || { echo "源码目录有未提交的改动或未跟踪的文件（${dirty% }），请先提交或清理"; return 2; }
  git -C "$src" merge-base --is-ancestor HEAD "refs/tags/$tag" ||
    { echo "本地 main 有 $tag 里没有的提交，不能快进到 $tag"; return 2; }
  return 0
}

cmd_preflight() {
  local src reason rc
  src=$(repo_root "${1:-}") || die "源码目录不是 git 仓库：${1:-（未设置）}"
  reason=$(check_ready "$src" "${2:-}"); rc=$?
  case $rc in
    0) out status ok ;;
    2) refuse "$reason" ;;
    *) die "$reason" ;;
  esac
}

# ---------- run ----------
STATUS=$RUNTIME/update-status
LOG=$RUNTIME/update.log
TAG=""

write_status() {  # write_status <state> [msg]
  local tmp="$STATUS.tmp.$$"
  {
    out state "$1"; out tag "$TAG"; out version "${TAG#v}"; out pid $$; out ts $(date +%s)
    if [[ -n ${2:-} ]]; then out msg "$2"; fi
  } > "$tmp" && mv -f "$tmp" "$STATUS"
}
log() { print -r -- "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

fail() {
  log "更新失败：$1"
  write_status failed "$1"
  # 如果 App 已经被 build.sh 退出了又没能装上新的，把（旧的）App 打开，让它显示失败原因
  if ! pgrep -xq "$APP_PROCESS" && [[ -d $INSTALL_DIR/Hearth.app ]]; then
    log "Hearth 没有在运行，重新打开 $INSTALL_DIR/Hearth.app"
    open "$INSTALL_DIR/Hearth.app" || true
  fi
  exit 1
}

cmd_run() {
  local src app_pid reason rc new_pid installed i
  TAG=${2:-}
  app_pid=${3:-}
  mkdir -p "$RUNTIME"
  exec >>"$LOG" 2>&1
  [[ -n ${HEARTH_UPDATE_COPY:-} ]] && trap 'rm -f "$HEARTH_UPDATE_COPY"' EXIT
  # App 从 launchd 继承的 PATH 很短，build.sh 要用的 uv 等工具常在这些目录里
  export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
  log "===== 开始更新到 $TAG（源码目录 ${1:-}，App pid ${app_pid:-无}）"
  write_status running

  src=$(repo_root "${1:-}") || fail "源码目录不是 git 仓库：${1:-（未设置）}"
  reason=$(check_ready "$src" "$TAG"); rc=$?
  (( rc == 0 )) || fail "$reason"

  log "git merge --ff-only $TAG"
  git -C "$src" merge --ff-only "refs/tags/$TAG" || fail "git merge --ff-only $TAG 失败"
  log "源码目录现在在 $(git -C "$src" rev-parse --short HEAD)"

  # build.sh 负责「先退出 App → 等它退出 → 安装 → 再启动」，保证同时只有一个后台桥
  log "运行 ./app/build.sh"
  (cd "$src" && ./app/build.sh) || fail "./app/build.sh 失败（源码已经在 $TAG，可以在源码目录手动重跑 ./app/build.sh），详见 update.log"

  # 确认旧 App 已退出、新 App 已启动且版本对
  installed=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALL_DIR/Hearth.app/Contents/Info.plist" 2>/dev/null)
  [[ $installed == ${TAG#v} ]] || fail "装好的 App 版本是 ${installed:-未知}，不是 ${TAG#v}"
  for i in {1..20}; do
    new_pid=$(pgrep -x "$APP_PROCESS" | grep -vx "${app_pid:-0}" | head -1)
    [[ -n $new_pid ]] && break
    sleep 0.5
  done
  if [[ -n $app_pid ]] && kill -0 "$app_pid" 2>/dev/null && [[ $(ps -p "$app_pid" -o comm=) == */$APP_PROCESS ]]; then
    fail "旧的 Hearth（pid $app_pid）没有退出"
  fi
  [[ -n $new_pid ]] || fail "新的 Hearth 没有启动"
  log "更新完成：$TAG，新 Hearth pid $new_pid"
  write_status succeeded
}

case $CMD in
  check) cmd_check "${@:2}" ;;
  preflight) cmd_preflight "${@:2}" ;;
  run) cmd_run "${@:2}" ;;
  *) print -u2 "用法：update.sh check <源码目录> <当前版本> | preflight <源码目录> <tag> | run <源码目录> <tag> [<App pid>]"; exit 1 ;;
esac
