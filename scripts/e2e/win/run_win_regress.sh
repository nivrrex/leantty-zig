#!/bin/bash
# Windows 回归：长中文 Tab 补全→Backspace→光标位置，以及普通单键绑定。
# 只按 exe 完整路径 + 唯一 tag 启动/清理实例，不碰用户正在使用的窗口。
set -u
# shellcheck source=scripts/e2e/win/lib.sh
. "$(dirname "$0")/lib.sh"

case "$(uname -s)" in
  *MSYS* | *MINGW* | *CYGWIN*) ;;
  *)
    echo "SKIP: 仅 Windows（Git Bash）可跑"
    exit 0
    ;;
esac

TAG=win-regress-a-0125
TAG_B=win-regress-b-0125
NAME='cn-测试图片备份2026-素材-abcdefghijklmnopqrstuvwxyz-ABCDEFGHIJKLMNOPQRSTUVWXYZ-0123456789-末端长文件名回归测试-ABCDE'
EXPECTED="${NAME%ABCDE}a"
DIR="$(unixpath "$WORK")/i/$TAG"
DUMP="$(dump_file "$TAG")"
OUT="$(unixpath "$WORK")/$TAG.out"
mkdir -p "$DIR/$NAME"
stop_instance "$TAG"
rm -f "$DUMP" "$OUT"

echo "== A 长中文文件名：非第2行 + Tab + Backspace =="
LEANTTY_OUT_DUMP="$(winpath "$OUT")" start_instance "$TAG" --cols 240 --rows 30 -e cmd.exe
pid=$(instance_pid "$TAG")
if [ -z "$pid" ]; then
  echo "FAIL $TAG: 实例没起来"
  FAIL=$((FAIL + 1))
else
  if ! powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/focus.ps1" -processId "$pid" 2>/dev/null | grep -q FOCUS_OK; then
    echo "FAIL $TAG: 窗口未获得前台，停止注入"
    FAIL=$((FAIL + 1))
    stop_instance "$TAG"
  else
    # 先输出两行，把提示符推到非第 2 行；再输入 ASCII 前缀，让 cmd 自己补全中文长名。
    powershell -NoProfile -ExecutionPolicy Bypass -File "$SEND" -processId "$pid" -keys 'echo MARKER1{ENTER}echo MARKER2{ENTER}cd cn-{TAB}' >/dev/null 2>&1
    sleep 0.5
    for _ in $(seq 1 20); do
      grep -Fq "cd $NAME" "$DUMP" 2>/dev/null && break
      sleep 0.2
    done
    if grep -Fq "cd $NAME" "$DUMP" 2>/dev/null; then
      echo "PASS $TAG-tab-completion"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG-tab-completion: 未看到完整长中文名"
      FAIL=$((FAIL + 1))
    fi

    powershell -NoProfile -ExecutionPolicy Bypass -File "$SEND" -processId "$pid" -keys '{BS}{BS}{BS}{BS}{BS}abc{BS}{BS}' >/dev/null 2>&1
    sleep 1
    line=$(grep -F "cd $EXPECTED" "$DUMP" 2>/dev/null | tail -1 | tr -d '\r')
    if [ -n "$line" ]; then
      echo "PASS $TAG-backspace-text: $line"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG-backspace-text: 期望以 cd $EXPECTED 结尾"
      FAIL=$((FAIL + 1))
    fi
    if [ -z "$line" ] || [ "${line##*>}" != "cd $EXPECTED" ]; then
      echo "FAIL $TAG-no-tail: 旧文件名 ABCDE 仍残留或终态缺失"
      FAIL=$((FAIL + 1))
    else
      echo "PASS $TAG-no-tail"
      PASS=$((PASS + 1))
    fi

    if [ -n "$line" ]; then
      printf '%s' "$line" >"$(unixpath "$WORK")/$TAG-line.txt"
      want_x=$(python -c 'import sys,unicodedata; s=open(sys.argv[1],encoding="utf-8").read(); print(sum(0 if unicodedata.combining(c) else (2 if unicodedata.east_asian_width(c) in "WF" else 1) for c in s))' "$(cygpath -m "$(unixpath "$WORK")/$TAG-line.txt")")
      line_no=$(grep -nF "cd $EXPECTED" "$DUMP" | tail -1 | cut -d: -f1)
      want_y=$((line_no - 2))
      got_xy=$(head -1 "$DUMP" | grep -o 'cursor_xy=[-0-9]*,[-0-9]*' | cut -d= -f2)
      assert_eq "$TAG-cursor-adjacent" "$want_x,$want_y" "$got_xy"
    fi

    if [ -s "$OUT" ] && python - "$(cygpath -m "$OUT")" <<'PY'; then
import re, sys
data = open(sys.argv[1], 'rb').read()
rows = [int(m.group(1)) for m in re.finditer(rb'\x1b\[(\d+);\d+H', data)]
sys.exit(0 if any(row > 2 for row in rows) else 1)
PY
      echo "PASS $TAG-out-dump-non-row2"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG-out-dump-non-row2: OUT 为空或未捕获非第2行 CUP"
      FAIL=$((FAIL + 1))
    fi
  fi
  stop_instance "$TAG"
fi

echo "== C 多候选 Tab 循环：长/短候选切换无脏数据 =="
TAG_C=win-regress-c-0125
BASE='cn-测试图片备份2026-素材-ABCDE'
LONG="$BASE-abcdefghijklmnopqrstuvwxyz-ABCDEFGHIJKLMNOPQRSTUVWXYZ-0123456789-末端长文件名回归测试"
SHORT="$BASE-short"
DIR_C="$(unixpath "$WORK")/i/$TAG_C"
DUMP_C="$(dump_file "$TAG_C")"
mkdir -p "$DIR_C/$BASE" "$DIR_C/$LONG" "$DIR_C/$SHORT"
stop_instance "$TAG_C"
rm -f "$DUMP_C"
start_instance "$TAG_C" --cols 240 --rows 30 -e cmd.exe
pid=$(instance_pid "$TAG_C")
if [ -z "$pid" ]; then
  echo "FAIL $TAG_C: 实例没起来"
  FAIL=$((FAIL + 1))
else
  if ! powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/focus.ps1" -processId "$pid" 2>/dev/null | grep -q FOCUS_OK; then
    echo "FAIL $TAG_C: 窗口未获得前台，停止注入"
    FAIL=$((FAIL + 1))
    stop_instance "$TAG_C"
  else
    powershell -NoProfile -ExecutionPolicy Bypass -File "$SEND" -processId "$pid" -keys 'cd cn-' >/dev/null 2>&1
    idx=0
    for candidate in "$BASE" "$LONG" "$SHORT" "$BASE" "$LONG" "$SHORT"; do
      idx=$((idx + 1))
      powershell -NoProfile -ExecutionPolicy Bypass -File "$SEND" -processId "$pid" -keys '{TAB}' >/dev/null 2>&1
      line=""
      for _ in $(seq 1 20); do
        line=$(awk 'NF{last=$0} END{print last}' "$DUMP_C" 2>/dev/null | tr -d '\r')
        [ "${line##*>}" = "cd $candidate" ] && break
        sleep 0.2
      done
      if [ "${line##*>}" != "cd $candidate" ]; then
        echo "FAIL $TAG_C-tab-$idx: 候选文本不符或残留旧名"
        FAIL=$((FAIL + 1))
        continue
      fi
      printf '%s' "$line" >"$(unixpath "$WORK")/$TAG_C-line.txt"
      want_x=$(python -c 'import sys,unicodedata; s=open(sys.argv[1],encoding="utf-8").read(); print(sum(0 if unicodedata.combining(c) else (2 if unicodedata.east_asian_width(c) in "WF" else 1) for c in s))' "$(cygpath -m "$(unixpath "$WORK")/$TAG_C-line.txt")")
      got_xy=$(head -1 "$DUMP_C" | grep -o 'cursor_xy=[-0-9]*,[-0-9]*' | cut -d= -f2)
      got_x=${got_xy%,*}
      if [ "$got_x" = "$want_x" ]; then
        echo "PASS $TAG_C-tab-$idx"
        PASS=$((PASS + 1))
      else
        echo "FAIL $TAG_C-tab-$idx-cursor: want_x=$want_x got=$got_xy"
        FAIL=$((FAIL + 1))
      fi
    done
  fi
  stop_instance "$TAG_C"
fi

echo "== B 普通单键绑定：q=Quit，x 仍进子进程 =="
CFG="$(unixpath "$WORK")/$TAG_B-keybind.toml"
B_DUMP="$(dump_file "$TAG_B")"
cat >"$CFG" <<'TOMLEOF'
[[keyboard.bindings]]
key = "q"
action = "Quit"
TOMLEOF
LEANTTY_CONFIG="$(winpath "$CFG")"
export LEANTTY_CONFIG
rm -f "$B_DUMP"
start_instance "$TAG_B" --cols 80 --rows 24 -e cmd.exe
pid=$(instance_pid "$TAG_B")
if [ -z "$pid" ]; then
  echo "FAIL $TAG_B-keybind: 实例没起来"
  FAIL=$((FAIL + 1))
else
  if ! powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/focus.ps1" -processId "$pid" 2>/dev/null | grep -q FOCUS_OK; then
    echo "FAIL $TAG_B-keybind: 窗口未获得前台"
    FAIL=$((FAIL + 1))
  else
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/inject_key.ps1" -Mode post -ProcessId "$pid" -Vk 0x58 -Char 0x78 >/dev/null 2>&1
    sleep 0.5
    if grep -Fq '>x' "$B_DUMP" 2>/dev/null; then
      echo "PASS $TAG_B-unbound-char"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG_B-unbound-char: x 未进入 cmd"
      FAIL=$((FAIL + 1))
    fi
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/inject_key.ps1" -Mode post -ProcessId "$pid" -Vk 0x51 -Char 0x71 >/dev/null 2>&1
    sleep 0.8
    pid2=$(instance_pid "$TAG_B")
    if [ -z "$pid2" ]; then
      echo "PASS $TAG_B-single-key-quit"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG_B-single-key-quit: q 绑定未生效"
      FAIL=$((FAIL + 1))
      stop_instance "$TAG_B"
    fi
  fi
fi
unset LEANTTY_CONFIG

echo "== D Shift+PgUp/PgDn/Home/End scrollback =="
TAG_D=win-regress-scroll-0126
D_DUMP="$(dump_file "$TAG_D")"
stop_instance "$TAG_D"
rm -f "$D_DUMP"
start_instance "$TAG_D" --cols 100 --rows 24 -e powershell -NoProfile -Command "1..100 | % { 'L' + \$_ }; Start-Sleep 30"
pid=$(instance_pid "$TAG_D")
if [ -z "$pid" ]; then
  echo "FAIL $TAG_D: 实例没起来"
  FAIL=$((FAIL + 1))
else
  for _ in $(seq 1 40); do
    grep -q '^L100$' "$D_DUMP" 2>/dev/null && break
    sleep 0.25
  done
  if ! grep -q '^L100$' "$D_DUMP" 2>/dev/null; then
    echo "FAIL $TAG_D-output: 未看到 L100"
    FAIL=$((FAIL + 1))
  elif ! powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/focus.ps1" -processId "$pid" 2>/dev/null | grep -q FOCUS_OK; then
    echo "FAIL $TAG_D-focus: 窗口未获得前台"
    FAIL=$((FAIL + 1))
  else
    bottom=$(tail -n +2 "$D_DUMP" | sed -n '1p' | tr -d '\r')
    powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/inject_key.ps1" -Mode keybd_event -ProcessId "$pid" -Vk 0x21 -Mods 1 >/dev/null 2>&1
    sleep 0.5
    up=$(tail -n +2 "$D_DUMP" | sed -n '1p' | tr -d '\r')
    if [ "$bottom" != "$up" ]; then
      echo "PASS $TAG_D-shift-pageup"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG_D-shift-pageup: 视口未变化"
      FAIL=$((FAIL + 1))
    fi

    powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/inject_key.ps1" -Mode keybd_event -ProcessId "$pid" -Vk 0x24 -Mods 1 >/dev/null 2>&1
    sleep 0.5
    top=$(tail -n +2 "$D_DUMP" | sed -n '1p' | tr -d '\r')
    if [ "$top" != "$up" ]; then
      echo "PASS $TAG_D-shift-home"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG_D-shift-home: 未滚到顶部"
      FAIL=$((FAIL + 1))
    fi

    powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/inject_key.ps1" -Mode keybd_event -ProcessId "$pid" -Vk 0x23 -Mods 1 >/dev/null 2>&1
    sleep 0.5
    back=$(tail -n +2 "$D_DUMP" | sed -n '1p' | tr -d '\r')
    if [ "$back" = "$bottom" ]; then
      echo "PASS $TAG_D-shift-end"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG_D-shift-end: 未回到底部"
      FAIL=$((FAIL + 1))
    fi

    powershell -NoProfile -ExecutionPolicy Bypass -File "$HERE/tools/inject_key.ps1" -Mode keybd_event -ProcessId "$pid" -Vk 0x22 -Mods 1 >/dev/null 2>&1
    sleep 0.5
    down=$(tail -n +2 "$D_DUMP" | sed -n '1p' | tr -d '\r')
    if [ "$down" = "$bottom" ]; then
      echo "PASS $TAG_D-shift-pagedown-at-bottom"
      PASS=$((PASS + 1))
    else
      echo "FAIL $TAG_D-shift-pagedown-at-bottom: 底部继续下翻改变了视口"
      FAIL=$((FAIL + 1))
    fi
  fi
  stop_instance "$TAG_D"
fi

echo
echo "===== win-regress: PASS=$PASS FAIL=$FAIL ====="
[ "$FAIL" -eq 0 ]
