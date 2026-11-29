#!/bin/zsh
# scripts/update.sh 的离线测试：在临时目录里建一个本地 bare 仓库当 remote，不联网、不碰真仓库，
# 不碰真的运行目录和 /Applications，也不会碰正在运行的 Hearth（用假的进程名和假的 build.sh）。
# 用法：./scripts/test-update.sh     全部通过时退出码为 0
set -uo pipefail
UPDATE=${0:A:h}/update.sh
T=$(mktemp -d -t hearth-update-test)
FAKE=HUT$$                     # 假 App 的进程名（pgrep -x 只认前 16 个字符，别太长）
export HEARTH_RUNTIME=$T/runtime HEARTH_INSTALL_DIR=$T/install HEARTH_APP_PROCESS=$FAKE
export FAKE_APP=$T/bin/$FAKE GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
# 假 App：复制一份 sleep 换个名字（系统二进制复制出来要重新临时签名才能运行）
mkdir -p $T/bin $HEARTH_RUNTIME && cp /bin/sleep $FAKE_APP && codesign -f -s - $FAKE_APP 2>/dev/null
git config --file $T/gitconfig user.name test && git config --file $T/gitconfig user.email test@example.invalid
git config --file $T/gitconfig init.defaultBranch main && git config --file $T/gitconfig advice.detachedHead false
trap 'pkill -x $FAKE 2>/dev/null; [[ -n ${KEEP:-} ]] && echo "保留 $T" || rm -rf $T' EXIT

PASS=0 FAIL=0
ok()  { print -r -- "PASS  $1"; (( PASS++ )); }
bad() { print -r -- "FAIL  $1"; (( FAIL++ )); }
expect() {  # expect <名称> <期望退出码> <期望包含的输出> -- <命令…>
  local name=$1 want_rc=$2 want=$3; shift 4
  local o rc; o=$("$@" 2>&1); rc=$?
  if (( rc == want_rc )) && [[ $o == *"$want"* ]]; then ok "$name → ${o//$'\n'/ | }"
  else bad "$name：退出码 $rc（期望 $want_rc），输出：${o//$'\n'/ | }（期望包含 $want）"; fi
}
# 源码目录的快照：HEAD、分支、git status、所有文件内容（不含 .git）
snap() {
  { git -C $1 rev-parse HEAD; git -C $1 symbolic-ref -q HEAD; git -C $1 status --porcelain
    (cd $1 && find . -path ./.git -prune -o -type f -print | sort | xargs shasum); } 2>&1 | shasum
}
unchanged() {  # unchanged <名称> <快照> <目录>
  [[ $(snap $3) == $2 ]] && ok "$1：源码目录没有变化" || bad "$1：源码目录被改动了"
}

# ---------- 发布方仓库 + bare remote + 用户的源码目录 ----------
P=$T/publisher
mkdir -p $P/app && cd $P && git init -q
echo 0.1.0 > VERSION
cat > app/build.sh <<'EOF'
#!/bin/zsh
# 假的 build.sh：不编译不安装，只写一个带版本号的 Info.plist，再起一个假 App 进程
set -e
ROOT=${0:A:h:h}
[[ -z ${STUB_BUILD_FAIL:-} ]] || { echo "stub build failed"; exit 1; }
mkdir -p "$HEARTH_INSTALL_DIR/Hearth.app/Contents"
rm -f "$HEARTH_INSTALL_DIR/Hearth.app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $(<$ROOT/VERSION)" "$HEARTH_INSTALL_DIR/Hearth.app/Contents/Info.plist" >/dev/null
(nohup "$FAKE_APP" 30 >/dev/null 2>&1 &)
echo "stub build ok $(<$ROOT/VERSION)"
EOF
chmod +x app/build.sh
git add -A && git commit -qm "0.1.0" && git tag v0.1.0
git clone -q --bare $P $T/remote.git
git remote add origin $T/remote.git
git clone -q $T/remote.git $T/src
S=$T/src
release() {  # release <版本>：发布方改 VERSION → 提交 → tag → 推送 tag 和 main
  cd $P && echo $1 > VERSION && git commit -qam "$1" && git tag v$1 && git push -q origin main v$1 2>/dev/null; cd $T
}
cd $T

print "== 检查更新"
expect "没有更高的 tag" 0 "status=uptodate" -- zsh $UPDATE check $S 0.1.0
release 0.2.0
expect "有更高的 tag v0.2.0" 0 "tag=v0.2.0" -- zsh $UPDATE check $S 0.1.0
expect "当前就是 0.2.0" 0 "status=uptodate" -- zsh $UPDATE check $S 0.2.0
expect "本地比最新 tag 还新" 0 "status=uptodate" -- zsh $UPDATE check $S 0.3.0
(cd $P && echo wip > wip.txt && git add wip.txt && git commit -qm wip && git push -q origin main 2>/dev/null)
expect "main 上没打 tag 的提交不算更新" 0 "status=uptodate" -- zsh $UPDATE check $S 0.2.0
(cd $P && git tag v1.0.0-rc1 && git tag release-9 && git push -q origin v1.0.0-rc1 release-9 2>/dev/null)
expect "v1.0.0-rc1 这类 tag 不参与" 0 "status=uptodate" -- zsh $UPDATE check $S 0.2.0
release 0.9.0; release 0.10.0
expect "按数字比较：v0.10.0 > v0.9.0" 0 "tag=v0.10.0" -- zsh $UPDATE check $S 0.9.0
expect "当前版本 unknown 时有 tag 就算更新" 0 "tag=v0.10.0" -- zsh $UPDATE check $S unknown
expect "不是 git 仓库" 1 "status=error" -- zsh $UPDATE check $T/publisher/app 0.1.0
git clone -q $T/remote.git $T/noorigin && git -C $T/noorigin remote remove origin
expect "没有 origin 远端" 1 "没有 origin" -- zsh $UPDATE check $T/noorigin 0.1.0

print "== 拒绝更新（只读检查，源码目录不能有任何变化）"
expect "干净的 main 能更新" 0 "status=ok" -- zsh $UPDATE preflight $S v0.2.0
s0=$(snap $S)
echo changed >> $S/VERSION
s1=$(snap $S); expect "已跟踪文件有改动" 2 "未提交的改动" -- zsh $UPDATE preflight $S v0.2.0; unchanged "已跟踪文件有改动" $s1 $S
git -C $S checkout -q -- VERSION
echo note > $S/notes.txt
s1=$(snap $S); expect "有未跟踪的文件" 2 "notes.txt" -- zsh $UPDATE preflight $S v0.2.0; unchanged "有未跟踪的文件" $s1 $S
rm $S/notes.txt
git -C $S checkout -q -b feature
s1=$(snap $S); expect "不在 main 上" 2 "feature 分支" -- zsh $UPDATE preflight $S v0.2.0; unchanged "不在 main 上" $s1 $S
git -C $S checkout -q --detach
s1=$(snap $S); expect "分离 HEAD" 2 "分离 HEAD" -- zsh $UPDATE preflight $S v0.2.0; unchanged "分离 HEAD" $s1 $S
git -C $S checkout -q main && git -C $S branch -q -D feature
expect "没有这个 tag" 1 "没有 tag v9.9.9" -- zsh $UPDATE preflight $S v9.9.9
expect "不是版本 tag" 1 "不是版本 tag" -- zsh $UPDATE preflight $S main
[[ $(snap $S) == $s0 ]] && ok "所有拒绝之后源码目录和开始时一样" || bad "源码目录和开始时不一样"
# 本地 main 有自己的提交 → 不能快进
git clone -q $T/remote.git $T/diverged && git -C $T/diverged reset -q --hard v0.1.0
echo local > $T/diverged/local.txt && git -C $T/diverged add local.txt && git -C $T/diverged commit -qm local
s1=$(snap $T/diverged); expect "不能快进" 2 "不能快进" -- zsh $UPDATE preflight $T/diverged v0.2.0; unchanged "不能快进" $s1 $T/diverged
STATUS=$HEARTH_RUNTIME/update-status
expect "run 也会拒绝（不能快进）" 1 "" -- zsh $UPDATE run $T/diverged v0.2.0
unchanged "run 拒绝不能快进" $s1 $T/diverged
grep -q '^state=failed' $STATUS && grep -q '不能快进' $STATUS && ok "拒绝原因写进 update-status：$(grep ^msg= $STATUS)" || bad "update-status 里没有拒绝原因"

print "== 执行更新（假 build.sh）"
git -C $S reset -q --hard v0.1.0   # 用户停在 v0.1.0
expect "check 找到 v0.10.0" 0 "tag=v0.10.0" -- zsh $UPDATE check $S 0.1.0
STUB_BUILD_FAIL=1 expect "build.sh 失败时 run 失败" 1 "" -- zsh $UPDATE run $S v0.2.0
grep -q '^state=failed' $STATUS && grep -q 'build.sh 失败' $STATUS && ok "build.sh 失败写进 update-status" || bad "build.sh 失败没写进 update-status：$(cat $STATUS)"
[[ ! -e $HEARTH_INSTALL_DIR/Hearth.app ]] && ok "build.sh 失败时没有装上任何东西" || bad "build.sh 失败但装上了东西"
expect "从 v0.1.0 更新到 v0.2.0" 0 "" -- zsh $UPDATE run $S v0.2.0
grep -q '^state=succeeded' $STATUS && ok "update-status：$(tr '\n' ' ' < $STATUS)" || bad "更新没成功：$(cat $STATUS)"
[[ $(git -C $S rev-parse HEAD) == $(git -C $S rev-parse 'v0.2.0^{commit}') ]] && ok "源码目录快进到了 v0.2.0" || bad "源码目录不在 v0.2.0"
[[ $(git -C $S symbolic-ref --short HEAD) == main ]] && ok "仍然在 main 上" || bad "不在 main 上了"
grep -q 'stub build ok 0.2.0' $HEARTH_RUNTIME/update.log && ok "update.log 里有 build.sh 的输出" || bad "update.log 里没有 build.sh 的输出"
[[ -n $(print -l ${TMPDIR:-/tmp}/hearth-update.*(N)) ]] && bad "临时脚本副本没删" || ok "临时脚本副本已删除"
# 旧 App 没退出（假 build.sh 不会退出它）→ 必须报失败
"$FAKE_APP" 30 & OLD=$!
expect "旧 App 没退出时报失败" 1 "" -- zsh $UPDATE run $S v0.10.0 $OLD
grep -q "pid $OLD" $STATUS && ok "update-status：$(grep ^msg= $STATUS)" || bad "没检测到旧 App：$(cat $STATUS)"
kill $OLD 2>/dev/null
# 带注释的 tag（git tag -a）也要能检测、快进
(cd $P && echo 0.11.0 > VERSION && git commit -qam 0.11.0 && git tag -a v0.11.0 -m "0.11.0" && git push -q origin main v0.11.0 2>/dev/null)
expect "带注释的 tag 能检测到" 0 "tag=v0.11.0" -- zsh $UPDATE check $S 0.10.0
expect "带注释的 tag 能通过检查" 0 "status=ok" -- zsh $UPDATE preflight $S v0.11.0
expect "更新到带注释的 tag" 0 "" -- zsh $UPDATE run $S v0.11.0
[[ $(git -C $S rev-parse HEAD) == $(git -C $S rev-parse 'v0.11.0^{commit}') && $(git -C $S rev-list --merges --count HEAD) == 0 ]] &&
  ok "快进到 v0.11.0，没有产生合并提交" || bad "没有快进到 v0.11.0：$(git -C $S log --oneline -3 | tr '\n' ' ')"

print ""
print "通过 $PASS，失败 $FAIL"
(( FAIL == 0 ))
