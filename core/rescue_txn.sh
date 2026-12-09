#!/system/bin/sh
# ==============================================================================
# AER 可取消救砖事务链 (Ported & Enhanced from 神仙自动救砖 v6 rescue_txn.sh)
# 文件位置: core/rescue_txn.sh
# 核心机制:
#   1. 将「判定 → 执行 → 重启」收敛为单调时钟受控事务
#   2. 任意等待期间每 200ms 检查系统是否已进桌面 (sys.boot_completed=1)，已开机立即中止救砖
#   3. 唯一重启出口 txn_commit_reboot 强制等待底层分区写盘锁释放，杜绝刷写半截断电变硬砖
#   4. 完整支持 DRY_RUN 演练模式（演练模式下记录审计轨迹但不真实重启）
# ==============================================================================

if ! command -v aer_init_paths >/dev/null 2>&1; then
    _env_cand="${MODDIR:-${0%/*}/..}/core/aer_env.sh"
    [ -f "$_env_cand" ] && . "$_env_cand"
    unset _env_cand
fi
command -v aer_init_paths >/dev/null 2>&1 && aer_init_paths

TXN_DIR="${STATE_DIR:-/data/adb/modules/AER/webroot/state}"
TXN_FILE="${TXN_DIR}/rescue_txn.state"
TXN_CANCEL="${TXN_DIR}/rescue_txn.cancel"
TXN_JSONL="${TXN_DIR}/rescue_txn.jsonl"
TXN_POLL="${TXN_POLL:-0.2}"
TXN_ABORT_REASON=""

txn_now() {
    if command -v aer_stamp_now >/dev/null 2>&1; then
        aer_stamp_now
    else
        date '+%Y-%m-%d %H:%M:%S'
    fi
}

txn_mono() {
    local m
    m=$(cut -d. -f1 /proc/uptime 2>/dev/null | tr -d '[:space:]')
    case "$m" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$m" ;; esac
}

txn_boot_id() {
    cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '[:space:]'
}

txn_get() {
    local key="$1"
    [ -f "$TXN_FILE" ] || return 1
    grep -E "^${key}=" "$TXN_FILE" 2>/dev/null | tail -n 1 | cut -d'=' -f2-
}

txn_log() {
    local event="$1"
    local extra="${2:-}"
    mkdir -p "$TXN_DIR" 2>/dev/null
    printf '{"ts":"%s","mono":%s,"boot":"%s","level":"%s","source":"%s","event":"%s"%s}\n' \
        "$(txn_now)" "$(txn_mono)" "$(txn_boot_id)" "$(txn_get LEVEL)" "$(txn_get SOURCE)" "$event" "$extra" \
        >> "$TXN_JSONL" 2>/dev/null || :
}

txn_begin() {
    local level="${1:-1}"
    local source="${2:-watchdog}"
    mkdir -p "$TXN_DIR" 2>/dev/null
    rm -f "$TXN_CANCEL" 2>/dev/null
    {
        echo "BOOT_ID=$(txn_boot_id)"
        echo "LEVEL=$level"
        echo "SOURCE=$source"
        echo "START_MONO=$(txn_mono)"
        echo "START_AT=$(txn_now)"
    } > "$TXN_FILE" 2>/dev/null
    TXN_ABORT_REASON=""
    txn_log "begin"
}

txn_cancel_request() {
    mkdir -p "$TXN_DIR" 2>/dev/null
    : > "$TXN_CANCEL" 2>/dev/null
}

txn_elapsed() {
    local start now
    start=$(txn_get START_MONO)
    now=$(txn_mono)
    case "$start" in ''|*[!0-9]*) echo 0; return 0 ;; esac
    case "$now" in ''|*[!0-9]*) echo 0; return 0 ;; esac
    [ "$now" -ge "$start" ] || { echo 0; return 0; }
    echo $((now - start))
}

txn_should_continue() {
    local ttl="${TXN_TTL:-180}"
    TXN_ABORT_REASON=""
    [ -f "$TXN_FILE" ] || { TXN_ABORT_REASON="no_txn"; return 1; }
    [ -f "$TXN_CANCEL" ] && { TXN_ABORT_REASON="cancelled"; return 1; }
    if [ "${TXN_ALLOW_POST_BOOT:-0}" != "1" ] && [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
        TXN_ABORT_REASON="booted"
        return 1
    fi
    case "$ttl" in ''|*[!0-9]*) ttl=180 ;; esac
    [ "$(txn_elapsed)" -ge "$ttl" ] && { TXN_ABORT_REASON="budget"; return 1; }
    return 0
}

txn_wait() {
    local limit="$1"
    case "$limit" in ''|*[!0-9]*) limit=0 ;; esac
    local deadline=$(( $(txn_mono) + limit ))
    while [ "$(txn_mono)" -lt "$deadline" ]; do
        if ! txn_should_continue; then
            txn_log "wait_abort" ",\"reason\":\"${TXN_ABORT_REASON}\""
            return 1
        fi
        sleep "$TXN_POLL" 2>/dev/null || sleep 1
    done
    return 0
}

txn_abandon() {
    local reason="${1:-unknown}"
    txn_log "abandon" ",\"reason\":\"${reason}\""
    rm -f "$TXN_FILE" "$TXN_CANCEL" 2>/dev/null
    return 0
}

aer_execute_reboot_now() {
    sync 2>/dev/null || true
    setprop sys.powerctl reboot 2>/dev/null
    sleep 1
    reboot 2>/dev/null
    sleep 1
    cmd power reboot 2>/dev/null
    sleep 1
    echo b > /proc/sysrq-trigger 2>/dev/null
}

txn_commit_reboot() {
    # 第一重防线：如果底层分区正在 dd 刷写，绝不允许中断重启！必须等待刷写及回读校验结束
    if command -v aer_write_lock_active >/dev/null 2>&1 && aer_write_lock_active; then
        aer_plugin_log "TXN" "检测到底层分区正在写入，暂缓重启并等待写盘校验完成..."
        aer_wait_write_locks_clear 130
    fi

    # 第二重防线：临门一脚再次确认手机是否其实已经成功进桌面或被取消
    if ! txn_should_continue; then
        aer_plugin_log "TXN" "中止重启提交：原因=${TXN_ABORT_REASON}"
        txn_abandon "commit_skipped:${TXN_ABORT_REASON}"
        return 1
    fi

    # 第三重防线：演练模式拦截
    if command -v aer_is_dry_run >/dev/null 2>&1 && aer_is_dry_run; then
        txn_log "dry_run_reboot"
        aer_plugin_log "TXN" "[DRY_RUN 演练模式] 已完成救援流程模拟，跳过真实系统重启"
        rm -f "$TXN_FILE" 2>/dev/null
        return 0
    fi

    txn_log "commit_reboot"
    aer_plugin_log "TXN" "救砖事务提交完成，立即执行系统重启"
    rm -f "$TXN_FILE" 2>/dev/null
    aer_execute_reboot_now
    return 0
}
