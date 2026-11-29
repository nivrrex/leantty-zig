#!/bin/bash
# 配置热加载（Windows）：改配置文件后不重启应生效；live_config_reload=false 时不生效。
#
# 断言方式：APP_DUMP_SNAPSHOT 首行的 bg= 值（Windows 侧同样支持这个钩子）。
#
# 用法（Git Bash）：bash scripts/e2e/win/run_reload.sh [exe]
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

CFG="$(winpath "$(unixpath "$WORK")/reload.toml")"
# 必须让被测进程指向这份配置：start_instance 只负责 dump 路径与日志，
# 不设 LEANTTY_CONFIG 时应用读默认配置（bg=000000），热加载就无从谈起。
export LEANTTY_CONFIG="$CFG"
cfg_bg() { # $1=背景色 $2=live_config_reload(true/false)
  cat >"$CFG" <<TOMLEOF
[general]
live_config_reload = $2

[colors.primary]
background = "#$1"
TOMLEOF
}

header_bg() { # $1=dump 路径
  head -1 "$1" 2>/dev/null | grep -o 'bg=[0-9a-f]*' | cut -d= -f2
}

echo "== A 开启热加载：改文件后不重启即变色 =="
cfg_bg 111111 true
rm -f "$(dump_file reload-on)"
start_instance reload-on
pid=$(instance_pid reload-on)
if [ -z "$pid" ]; then
  echo "FAIL 启动: 实例没起来"
  FAIL=$((FAIL + 1))
else
  sleep 1
  got=$(header_bg "$(dump_file reload-on)")
  assert_eq "A 初始配色" "111111" "$got"
  cfg_bg 223344 true
  sleep 1.5
  got=$(header_bg "$(dump_file reload-on)")
  assert_eq "A 改文件后自动生效" "223344" "$got"
  # instance_pid 返回的是 Windows PID，MSYS 的 kill -0 认的是 MSYS PID，
  # 拿 Windows PID 去做 kill -0 必然 ESRCH（假失败）。改为再查一次 pid 是否仍是同一个。
  pid2=$(instance_pid reload-on)
  if [ -n "$pid2" ] && [ "$pid2" = "$pid" ]; then
    echo "PASS A 进程未重启（pid=$pid）"
    PASS=$((PASS + 1))
  else
    echo "FAIL A 进程被重启了（before=$pid after=${pid2:-<gone>}）"
    FAIL=$((FAIL + 1))
  fi
  stop_instance reload-on
fi

echo "== B 关闭热加载：改文件保持原样 =="
cfg_bg 101010 false
rm -f "$(dump_file reload-off)"
start_instance reload-off
if [ -z "$(instance_pid reload-off)" ]; then
  echo "FAIL 启动: 实例没起来"
  FAIL=$((FAIL + 1))
else
  sleep 1
  got=$(header_bg "$(dump_file reload-off)")
  assert_eq "B 初始配色" "101010" "$got"
  cfg_bg abcdef false
  sleep 1.5
  got=$(header_bg "$(dump_file reload-off)")
  assert_eq "B 关闭热加载后不生效" "101010" "$got"
  stop_instance reload-off
fi

echo "== C 非法配置与超长配置：保留旧配置且进程不崩溃 =="
cfg_bg 334455 true
rm -f "$(dump_file reload-errors)"
start_instance reload-errors
pid=$(instance_pid reload-errors)
if [ -z "$pid" ]; then
  echo "FAIL C 启动: 实例没起来"
  FAIL=$((FAIL + 1))
else
  sleep 1
  got=$(header_bg "$(dump_file reload-errors)")
  assert_eq "C 初始配色" "334455" "$got"
  # UTF-16 解码错误路径（非法代理）必须保留旧配置。
  printf '\377\376\000\334' >"$CFG"
  sleep 1.2
  got=$(header_bg "$(dump_file reload-errors)")
  assert_eq "C 非法编码保留旧配色" "334455" "$got"
  pid2=$(instance_pid reload-errors)
  if [ -n "$pid2" ] && [ "$pid2" = "$pid" ]; then
    echo "PASS C 非法编码后进程存活"
    PASS=$((PASS + 1))
  else
    echo "FAIL C 非法编码后进程退出"
    FAIL=$((FAIL + 1))
  fi
  cfg_bg 334455 true
  sleep 0.8
  head -c 600000 /dev/zero | tr '\0' '#' >"$CFG"
  sleep 1.2
  got=$(header_bg "$(dump_file reload-errors)")
  assert_eq "C 超长配置保留旧配色" "334455" "$got"
  pid3=$(instance_pid reload-errors)
  if [ -n "$pid3" ] && [ "$pid3" = "$pid" ]; then
    echo "PASS C 超长配置后进程存活"
    PASS=$((PASS + 1))
  else
    echo "FAIL C 超长配置后进程退出"
    FAIL=$((FAIL + 1))
  fi
  stop_instance reload-errors
fi

echo
echo "===== reload: PASS=$PASS FAIL=$FAIL ====="
[ "$FAIL" -eq 0 ] || exit 1
