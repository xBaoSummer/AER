#!/system/bin/sh
# ==============================================================================
# AER 独立看门狗守护进程 & 主动救援触发入口
# 文件位置: watchdog.sh
# 支持调用:
#   sh watchdog.sh <timeout_sec>            (常规开机倒计时轮询)
#   sh watchdog.sh --trigger [source_name]  (原生等待器到期 或 音量键主动触发回调)
# ==============================================================================

MODDIR="$(cd "${0%/*}" 2>/dev/null && pwd)"
[ -z "$MODDIR" ] && MODDIR="${0%/*}"

if [ ! -f "$MODDIR/common.sh" ]; then
    echo "[AER watchdog] common.sh not found, abort" >&2
    exit 1
fi
. "$MODDIR/common.sh"

read_config

if [ "${1:-}" = "--trigger" ]; then
    TRIGGER_SRC="${2:-watchdog}"
    if [ "$TRIGGER_SRC" = "watchdog" ]; then
        printf '%s\n' "$$" > "$WATCHDOG_PID_FILE" 2>/dev/null
        chmod 0600 "$WATCHDOG_PID_FILE" 2>/dev/null
    fi
    log "[WD] 收到触发信号 (source=$TRIGGER_SRC)，进入受控四级救援调度"
    watchdog_trigger "$TRIGGER_SRC"
    exit $?
fi

TIMEOUT="${1:-120}"
case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=120 ;; esac

POLL_INTERVAL="$WATCHDOG_POLL_INTERVAL_SEC"
if [ "$TIMEOUT" -ge 600 ] && [ "$POLL_INTERVAL" -lt 5 ]; then
    POLL_INTERVAL=8
elif [ "$TIMEOUT" -ge 300 ] && [ "$POLL_INTERVAL" -lt 3 ]; then
    POLL_INTERVAL=5
fi

echo $$ > "$WATCHDOG_PID_FILE"
chmod 0600 "$WATCHDOG_PID_FILE" 2>/dev/null

cleanup_watchdog_pid_file() {
    local current_pid
    current_pid=$(cat "$WATCHDOG_PID_FILE" 2>/dev/null)
    [ "$current_pid" = "$$" ] && rm -f "$WATCHDOG_PID_FILE" 2>/dev/null
}

cleanup_watchdog() {
    cleanup_watchdog_pid_file
    log "[WD] 看门狗收到停止信号，安全退出"
    exit 0
}

trap cleanup_watchdog TERM INT
trap cleanup_watchdog_pid_file EXIT

log "[WD] 看门狗启动 (PID=$$, timeout=${TIMEOUT}s, poll=${POLL_INTERVAL}s)"

elapsed=0
health_seen=0

while [ "$elapsed" -lt "$TIMEOUT" ]; do
    sleep "$POLL_INTERVAL"
    elapsed=$((elapsed + POLL_INTERVAL))

    if boot_health_confirmed; then
        health_seen=$((health_seen + POLL_INTERVAL))
        if [ "$health_seen" -ge "$WATCHDOG_HEALTH_GRACE_SEC" ]; then
            log "[WD] 系统健康信号持续确认 ${health_seen}s，看门狗安全退出"
            cleanup_watchdog_pid_file
            exit 0
        fi
    else
        health_seen=0
    fi
done

# 若此时其他插件正在刷写底层分区，看门狗必须等待写盘结束
if command -v aer_write_lock_active >/dev/null 2>&1 && aer_write_lock_active; then
    log "[WD] 超时到达但检测到底层分区正在写入，等待写盘完成后再判定..."
    aer_wait_write_locks_clear 130
fi

if boot_health_confirmed; then
    log "[WD] 等待期间系统已完成启动，取消超时触发"
    cleanup_watchdog_pid_file
    exit 0
fi

if [ -f "$STATUS_FILE" ]; then
    last_result=$(grep "^LAST_BOOT_RESULT=" "$STATUS_FILE" 2>/dev/null | cut -d= -f2)
    if [ "$last_result" = "RESCUED" ]; then
        log "[WD] 状态已是 RESCUED（例如已由音量键救援完成），看门狗不重复触发"
        cleanup_watchdog_pid_file
        exit 0
    fi
fi

log "[WD] 开机超时 ${TIMEOUT}s 未完成启动，触发四级渐进式救援"
watchdog_trigger "watchdog"
exit 0
