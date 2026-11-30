#!/bin/sh
# dsh 容器的守护包装：dsh web 进程没了就结束容器，让 Docker 的 restart 策略拉起。
#
# 为什么需要：镜像自带的 /app/entrypoint.sh 把 `dsh web` 放后台，前台 exec 成
# node 代理（容器主进程）。它只在启动后 120 秒内检查 dsh 是否退出，之后 dsh
# 再崩（实际遇到过：2026-10-27 宿主内存不足，内核 OOM 杀掉了 dsh），代理还活着，
# 容器一直是 Up，restart 策略不会触发，所有请求都回
# 「502 Bad Gateway: 上游 DSH 不可达或已退出」，直到有人手工重启。
#
# 做法：原样跑镜像的 entrypoint（不复制它的逻辑，镜像升级时自动跟上），本脚本
# 每 DSH_WATCH_INTERVAL 秒扫一次 /proc，连续 DSH_WATCH_MISSES 次找不到
# `dsh web` 进程就停掉代理、以非零码退出。镜像里没有 ps，所以直接读 /proc。
# 连续多次才判定，是给 dshmarket「立即重启」重新 spawn dsh 的间隙留余量。
#
# 配合 compose 里的 `init: true` 使用：tini 做 PID 1，负责回收孤儿进程
# （dsh 拉起的 logseq db-worker 等）和转发停止信号。

set -u

INTERVAL="${DSH_WATCH_INTERVAL:-15}"
MISSES_MAX="${DSH_WATCH_MISSES:-2}"

/app/entrypoint.sh &
CHILD=$!   # entrypoint 最终 exec 成 node 代理，这个 PID 就是代理

# 输出 `dsh web` 进程的 PID（可能为空）。匹配 cmdline 里的 "/dsh web "，
# 实际形如 "node /usr/local/bin/dsh web --port 3079"。
dsh_pids() {
  for d in /proc/[0-9]*; do
    case "$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null)" in
      *"/dsh web "*) echo "${d#/proc/}" ;;
    esac
  done
}

# 子进程还在且不是僵尸。不能只用 kill -0：子进程退出后、被 wait 回收前，
# kill -0 对僵尸进程仍然返回成功。
child_alive() {
  s=$(sed -n 's/^State:[[:space:]]*\([A-Z]\).*/\1/p' "/proc/$CHILD/status" 2>/dev/null)
  [ -n "$s" ] && [ "$s" != "Z" ]
}

stop_all() {
  pids=$(dsh_pids)
  # shellcheck disable=SC2086 # 需要按空白拆成多个 PID
  [ -n "$pids" ] && kill -TERM $pids 2>/dev/null
  kill -TERM "$CHILD" 2>/dev/null
  wait "$CHILD" 2>/dev/null
}

on_term() {
  echo "[watchdog] 收到停止信号，关闭 dsh 和代理 ..."
  stop_all
  exit 0
}
trap on_term INT TERM

misses=0
while :; do
  # 后台 sleep + wait，收到信号时能立刻进 trap，不用等 sleep 走完
  sleep "$INTERVAL" &
  wait $!

  if ! child_alive; then
    wait "$CHILD"
    rc=$?
    echo "[watchdog] entrypoint/代理已退出（exit $rc），容器随之退出"
    exit "$rc"
  fi

  if [ -n "$(dsh_pids)" ]; then
    misses=0
    continue
  fi

  misses=$((misses + 1))
  echo "[watchdog] 未找到 dsh web 进程（$misses/$MISSES_MAX）"
  if [ "$misses" -ge "$MISSES_MAX" ]; then
    echo "[watchdog] dsh web 已退出，结束容器交给 Docker 重启"
    stop_all
    exit 1
  fi
done
