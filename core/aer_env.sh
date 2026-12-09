#!/system/bin/sh
# ==============================================================================
# AER (Android Emergency Rescue) - 全局环境契约与防砖安全锁基座
# 文件位置: core/aer_env.sh
# ==============================================================================

AER_ID="AER"
AER_NAME="AER"
AER_VERSION="v1.1.1"
AER_VERSION_CODE=10101
AER_CONFIG_SCHEMA=1

# 历史上游模块 ID（用于安装冲突检测与旧备份迁移识别）
AER_LEGACY_CONFLICT_IDS="RescueX Automatic_brick_rescue"

aer_init_paths() {
    if [ -z "${MODDIR:-}" ] || [ ! -f "${MODDIR}/module.prop" ]; then
        _caller_dir="$(cd "${0%/*}" 2>/dev/null && pwd)"
        for _rel in "" "/.." "/../.." "/../../.."; do
            _try="${_caller_dir}${_rel}"
            if [ -n "$_caller_dir" ] && [ -f "$_try/module.prop" ] && grep -q '^id=AER$' "$_try/module.prop" 2>/dev/null; then
                MODDIR="$(cd "$_try" 2>/dev/null && pwd)"
                break
            fi
        done
        unset _caller_dir _rel _try
    fi

    if [ -z "${MODDIR:-}" ] || [ ! -f "$MODDIR/module.prop" ]; then
        for _d in \
            /data/adb/modules/AER \
            /data/adb/ksu/modules/AER \
            /data/adb/ap/modules/AER \
            /data/adb/ap_modules/AER
        do
            if [ -d "$_d" ]; then
                MODDIR="$_d"
                break
            fi
        done
        unset _d
    fi

    SELF_ID="$AER_ID"
    CORE_DIR="$MODDIR/core"
    PLUGIN_DIR="$MODDIR/plugins"
    STATE_DIR="$MODDIR/webroot/state"

    # 外部持久化根目录（模块更新/重装不丢失配置、快照与分区备份）
    PERSIST_DIR="${AER_PERSIST_DIR:-/data/adb/aer_data}"
    PART_BACKUP_DIR="${AER_PART_BACKUP_DIR:-$PERSIST_DIR/part_backup}"

    # 统一核心配置文件、白名单与日志
    CONF_FILE="$STATE_DIR/config.conf"
    WHITELIST_FILE="$STATE_DIR/whitelist.conf"
    LOG_FILE="$STATE_DIR/rescue.log"

    # 全局写盘保护锁目录（防止 dd 刷写底层分区期间被看门狗强杀重启）
    WRITE_LOCK_DIR="$STATE_DIR/locks"
}

# 读取布尔值归一化为 true / false
aer_bool() {
    case "${1:-}" in
        1|true|TRUE|yes|YES|on|ON) printf 'true' ;;
        *) printf 'false' ;;
    esac
}

# 判断当前是否处于演练模式（默认安全兜底：未显式设为 false/0 前如配置指定 DRY_RUN=true 则只演练不破坏）
aer_is_dry_run() {
    if [ -n "${DRY_RUN:-}" ]; then
        [ "$(aer_bool "$DRY_RUN")" = "true" ] && return 0
        return 1
    fi
    if [ -n "${CONF_FILE:-}" ] && [ -f "$CONF_FILE" ]; then
        _dr=$(grep -E '^DRY_RUN=' "$CONF_FILE" 2>/dev/null | tail -n 1 | cut -d'=' -f2-)
        [ "$(aer_bool "$_dr")" = "true" ] && return 0
    fi
    return 1
}

# 早期阶段安全时间戳（post-fs-data 墙钟未同步时自动回退为 开机+Ns）
aer_stamp_now() {
    local wall out up
    wall=$(date +%s 2>/dev/null)
    case "$wall" in ''|*[!0-9]*) wall=0 ;; esac
    if [ "$wall" -ge 1577836800 ]; then
        out=$(date -d "@$wall" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
        [ -n "$out" ] || out=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
        printf '%s' "$out"
        return 0
    fi
    up=$(cut -d. -f1 /proc/uptime 2>/dev/null | tr -d '[:space:]')
    case "$up" in ''|*[!0-9]*) up=0 ;; esac
    printf '开机+%ss' "$up"
}

# 统一文件/块设备 SHA-256 计算
aer_sha256() {
    local target="$1"
    [ -e "$target" ] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$target" 2>/dev/null | awk '{print $1}'
    elif command -v toybox >/dev/null 2>&1; then
        toybox sha256sum "$target" 2>/dev/null | awk '{print $1}'
    elif command -v busybox >/dev/null 2>&1; then
        busybox sha256sum "$target" 2>/dev/null | awk '{print $1}'
    else
        return 127
    fi
}

# 统一插件日志写入
aer_plugin_log() {
    local tag="${1:-AER}"
    local msg="${2:-}"
    [ -n "${STATE_DIR:-}" ] || aer_init_paths
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf '[%s] [%s] %s\n' "$(aer_stamp_now)" "$tag" "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# 全局底层分区写盘保护锁（防硬砖核心防线）
# ------------------------------------------------------------------------------
aer_write_lock_acquire() {
    local target="${1:-partition}"
    [ -n "${WRITE_LOCK_DIR:-}" ] || aer_init_paths
    mkdir -p "$WRITE_LOCK_DIR" 2>/dev/null
    printf 'PID=%s\nTARGET=%s\nUPTIME=%s\n' \
        "$$" "$target" "$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)" \
        > "$WRITE_LOCK_DIR/.writing.${target}" 2>/dev/null
    sync 2>/dev/null || true
}

aer_write_lock_release() {
    local target="${1:-partition}"
    [ -n "${WRITE_LOCK_DIR:-}" ] || aer_init_paths
    rm -f "$WRITE_LOCK_DIR/.writing.${target}" 2>/dev/null
    sync 2>/dev/null || true
}

# 返回 0 表示当前有底层分区正在刷写（此时严禁触发 reboot！）
# 自动清理持有者进程已退出的陈旧锁，防止异常崩溃后死锁
aer_write_lock_active() {
    [ -n "${WRITE_LOCK_DIR:-}" ] || aer_init_paths
    [ -d "$WRITE_LOCK_DIR" ] || return 1
    local _lk _pid
    for _lk in "$WRITE_LOCK_DIR"/.writing.*; do
        [ -e "$_lk" ] || continue
        _pid=$(grep -E '^PID=' "$_lk" 2>/dev/null | head -n 1 | cut -d'=' -f2)
        if [ -n "$_pid" ] && printf '%s' "$_pid" | grep -qE '^[0-9]+$'; then
            if kill -0 "$_pid" 2>/dev/null; then
                return 0
            else
                rm -f "$_lk" 2>/dev/null
            fi
        else
            return 0
        fi
    done
    return 1
}

# 等待所有底层分区写盘与校验完成（上限默认 130 秒）
aer_wait_write_locks_clear() {
    local max_wait="${1:-130}"
    local waited=0
    while aer_write_lock_active; do
        if [ "$waited" -ge "$max_wait" ]; then
            aer_plugin_log "LOCK" "警告：等待底层分区写盘锁释放已达上限 ${max_wait}s"
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
    return 0
}

# ------------------------------------------------------------------------------
# 旧模块共存冲突扫描（避免双看门狗同时运行）
# ------------------------------------------------------------------------------
aer_detect_conflicting_modules() {
    local _base _id _dir
    for _base in /data/adb/modules /data/adb/ksu/modules /data/adb/ap/modules /data/adb/ap_modules; do
        [ -d "$_base" ] || continue
        for _id in $AER_LEGACY_CONFLICT_IDS; do
            _dir="$_base/$_id"
            if [ -d "$_dir" ] && [ ! -f "$_dir/disable" ] && [ ! -f "$_dir/remove" ]; then
                printf '%s\n' "$_id"
            fi
        done
    done | sort -u
}
