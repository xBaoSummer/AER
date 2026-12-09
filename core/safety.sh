#!/system/bin/sh
# AER v1.1.1 safety & 4-stage progressive rescue layer.
# Loaded after common.sh and features-v35.sh.  It intentionally overrides only
# boundary functions whose pre-v3.5.1 semantics could report a false success.

RX_CONFIG_SCHEMA_VERSION=3
RX_STATE_SCHEMA_VERSION=3

rx_is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
rx_bool() { case "$1" in true|1|yes) printf true ;; *) printf false ;; esac; }

# Keep unknown user keys, replace only the schema marker, and add new defaults
# atomically.  This may run on every boot; it writes only when migration is due.
rx_config_migrate_runtime() {
    [ -n "${CONF_FILE:-}" ] || return 1
    mkdir -p "${CONF_FILE%/*}" 2>/dev/null || return 1
    local current tmp key value changed=0
    current=$(grep '^CONFIG_SCHEMA_VERSION=' "$CONF_FILE" 2>/dev/null | head -n1 | cut -d= -f2)
    [ "$current" = "$RX_CONFIG_SCHEMA_VERSION" ] && return 0
    tmp="${CONF_FILE}.migrate.$$"
    if [ -f "$CONF_FILE" ]; then
        grep -v '^CONFIG_SCHEMA_VERSION=' "$CONF_FILE" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    else
        : > "$tmp" || return 1
    fi
    printf 'CONFIG_SCHEMA_VERSION=%s\n' "$RX_CONFIG_SCHEMA_VERSION" >> "$tmp" || { rm -f "$tmp"; return 1; }
    while IFS='|' read -r key value; do
        grep -q "^${key}=" "$tmp" 2>/dev/null || { printf '%s=%s\n' "$key" "$value" >> "$tmp"; changed=1; }
    done <<'RX_DEFAULTS'
BOOT_TIMEOUT_ADAPTIVE|true
BOOT_TIMEOUT_MIN_SEC|90
BOOT_TIMEOUT_MAX_SEC|1200
BOOT_TIMEOUT_HISTORY_SIZE|5
WATCHDOG_ENGINE|shell
WATCHDOG_HEALTH_GRACE_SEC|30
PATCH_FLAG_TTL_SEC|1800
INTEGRITY_CHECK_ENABLED|true
RX_DEFAULTS
    chmod 0600 "$tmp" 2>/dev/null
    sync "$tmp" 2>/dev/null
    mv "$tmp" "$CONF_FILE" || { rm -f "$tmp"; return 1; }
    chmod 0600 "$CONF_FILE" 2>/dev/null
    log "[CONFIG] 已迁移到 schema=${RX_CONFIG_SCHEMA_VERSION}${changed:+ 并补全缺失字段}"
    return 0
}

# Repair only the watchdog key. Older v3.5.4 builds could append malformed
# duplicate lines such as WATCHDOG_ENGINE=shell= during schema migration.
# Keep the last valid user value, remove all duplicates, and mirror it.
rx_config_repair_watchdog_engine() {
    [ -f "$CONF_FILE" ] || return 0
    local configured tmp
    configured=$(awk -F= '$1 == "WATCHDOG_ENGINE" && NF == 2 && ($2 == "native" || $2 == "shell") { value=$2 } END { print value }' "$CONF_FILE" 2>/dev/null)
    case "$configured" in native|shell) ;; *) configured=shell ;; esac
    tmp="${CONF_FILE}.watchdog.$$"
    awk -F= '$1 != "WATCHDOG_ENGINE" { print }' "$CONF_FILE" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    printf 'WATCHDOG_ENGINE=%s\n' "$configured" >> "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 0600 "$tmp" 2>/dev/null
    sync "$tmp" 2>/dev/null
    mv -f "$tmp" "$CONF_FILE" 2>/dev/null || { rm -f "$tmp"; return 1; }
    chmod 0600 "$CONF_FILE" 2>/dev/null
    sync_config_to_persist 2>/dev/null || true
    return 0
}

# Schema-aware config loader. The legacy loader remains the source of all
# historical fields, then this layer adds strictly validated v3.5.1 fields.
_aer_v351_read_config() {
    _read_config_legacy
    CONFIG_SCHEMA_VERSION=0
    BOOT_TIMEOUT_ADAPTIVE=true
    BOOT_TIMEOUT_MIN_SEC=90
    BOOT_TIMEOUT_MAX_SEC=1200
    BOOT_TIMEOUT_HISTORY_SIZE=5
    WATCHDOG_ENGINE=shell
    PATCH_FLAG_TTL_SEC=1800
    WATCHDOG_HEALTH_GRACE_SEC=30
    APP_UNFREEZE_MANUAL_ENABLED=false
    if [ "${RESCUEX_READ_ONLY:-false}" != true ]; then
        rx_config_migrate_runtime || log "[CONFIG] 警告：运行时 schema 迁移失败，继续使用内存安全默认值"
        rx_config_repair_watchdog_engine || log "[CONFIG] 警告：WATCHDOG_ENGINE 修复失败，继续使用安全默认值"
    fi
    [ -f "$CONF_FILE" ] && {
        local k v
        while IFS='=' read -r k v; do
            case "$k" in
                CONFIG_SCHEMA_VERSION) CONFIG_SCHEMA_VERSION="$v" ;;
                BOOT_TIMEOUT_ADAPTIVE) BOOT_TIMEOUT_ADAPTIVE="$v" ;;
                BOOT_TIMEOUT_MIN_SEC) BOOT_TIMEOUT_MIN_SEC="$v" ;;
                BOOT_TIMEOUT_MAX_SEC) BOOT_TIMEOUT_MAX_SEC="$v" ;;
                BOOT_TIMEOUT_HISTORY_SIZE) BOOT_TIMEOUT_HISTORY_SIZE="$v" ;;
                WATCHDOG_ENGINE)
                    case "$v" in native|shell) WATCHDOG_ENGINE="$v" ;; esac
                    ;;
                PATCH_FLAG_TTL_SEC) PATCH_FLAG_TTL_SEC="$v" ;;
                WATCHDOG_HEALTH_GRACE_SEC) WATCHDOG_HEALTH_GRACE_SEC="$v" ;;
                APP_UNFREEZE_MANUAL_ENABLED) APP_UNFREEZE_MANUAL_ENABLED="$v" ;;
            esac
        done < "$CONF_FILE"
    }
    rx_is_uint "$CONFIG_SCHEMA_VERSION" || CONFIG_SCHEMA_VERSION=0
    rx_is_uint "$BOOT_TIMEOUT_MIN_SEC" || BOOT_TIMEOUT_MIN_SEC=90
    rx_is_uint "$BOOT_TIMEOUT_MAX_SEC" || BOOT_TIMEOUT_MAX_SEC=1200
    rx_is_uint "$BOOT_TIMEOUT_HISTORY_SIZE" || BOOT_TIMEOUT_HISTORY_SIZE=5
    rx_is_uint "$PATCH_FLAG_TTL_SEC" || PATCH_FLAG_TTL_SEC=1800
    rx_is_uint "$WATCHDOG_HEALTH_GRACE_SEC" || WATCHDOG_HEALTH_GRACE_SEC=30
    [ "$BOOT_TIMEOUT_MIN_SEC" -lt 60 ] 2>/dev/null && BOOT_TIMEOUT_MIN_SEC=60
    [ "$BOOT_TIMEOUT_MIN_SEC" -gt 600 ] 2>/dev/null && BOOT_TIMEOUT_MIN_SEC=600
    [ "$BOOT_TIMEOUT_MAX_SEC" -lt "$BOOT_TIMEOUT_MIN_SEC" ] 2>/dev/null && BOOT_TIMEOUT_MAX_SEC="$BOOT_TIMEOUT_MIN_SEC"
    [ "$BOOT_TIMEOUT_MAX_SEC" -gt 1800 ] 2>/dev/null && BOOT_TIMEOUT_MAX_SEC=1800
    [ "$BOOT_TIMEOUT_HISTORY_SIZE" -lt 3 ] 2>/dev/null && BOOT_TIMEOUT_HISTORY_SIZE=3
    [ "$BOOT_TIMEOUT_HISTORY_SIZE" -gt 10 ] 2>/dev/null && BOOT_TIMEOUT_HISTORY_SIZE=10
    [ "$PATCH_FLAG_TTL_SEC" -lt 300 ] 2>/dev/null && PATCH_FLAG_TTL_SEC=300
    [ "$PATCH_FLAG_TTL_SEC" -gt 7200 ] 2>/dev/null && PATCH_FLAG_TTL_SEC=7200
    [ "$WATCHDOG_HEALTH_GRACE_SEC" -lt 10 ] 2>/dev/null && WATCHDOG_HEALTH_GRACE_SEC=10
    [ "$WATCHDOG_HEALTH_GRACE_SEC" -gt 120 ] 2>/dev/null && WATCHDOG_HEALTH_GRACE_SEC=120
    BOOT_TIMEOUT_ADAPTIVE=$(rx_bool "$BOOT_TIMEOUT_ADAPTIVE")
    case "$WATCHDOG_ENGINE" in native|shell) ;; *) WATCHDOG_ENGINE=shell ;; esac
    APP_UNFREEZE_MANUAL_ENABLED=false
}

rx_boot_history_file() { printf '%s' "$STATE_DIR/boot_duration_history"; }

# A valid successful duration is persisted in an atomic rolling window. RTC is
# not used: service provides the uptime-derived value already stored in status.
record_boot_duration() {
    local duration="$1" file tmp count=0 line
    rx_is_uint "$duration" || return 1
    [ "$duration" -ge 20 ] 2>/dev/null || return 1
    [ "$duration" -le 3600 ] 2>/dev/null || return 1
    file=$(rx_boot_history_file); tmp="${file}.tmp.$$"
    mkdir -p "$STATE_DIR" 2>/dev/null || return 1
    : > "$tmp" || return 1
    if [ -f "$file" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            rx_is_uint "$line" || continue
            [ "$line" -ge 20 ] 2>/dev/null || continue
            [ "$line" -le 3600 ] 2>/dev/null || continue
            printf '%s\n' "$line" >> "$tmp"
            count=$((count + 1))
            [ "$count" -ge "$BOOT_TIMEOUT_HISTORY_SIZE" ] && break
        done < "$file"
    fi
    # Newest first. Keep exactly the requested moving average window.
    { printf '%s\n' "$duration"; cat "$tmp"; } > "${tmp}.new" || { rm -f "$tmp" "${tmp}.new"; return 1; }
    sed -n "1,${BOOT_TIMEOUT_HISTORY_SIZE}p" "${tmp}.new" > "$tmp"
    rm -f "${tmp}.new"
    chmod 0600 "$tmp" 2>/dev/null; sync "$tmp" 2>/dev/null; mv "$tmp" "$file" || return 1
    chmod 0600 "$file" 2>/dev/null
}

get_effective_boot_timeout() {
    local base avg=0 sum=0 count=0 line candidate file
    base="$BOOT_TIMEOUT_SEC"; rx_is_uint "$base" || base=90
    [ "$BOOT_TIMEOUT_ADAPTIVE" = true ] || { printf '%s' "$base"; return 0; }
    file=$(rx_boot_history_file)
    if [ -f "$file" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            rx_is_uint "$line" || continue
            [ "$line" -ge 20 ] 2>/dev/null || continue
            [ "$line" -le 3600 ] 2>/dev/null || continue
            sum=$((sum + line)); count=$((count + 1))
            [ "$count" -ge "$BOOT_TIMEOUT_HISTORY_SIZE" ] && break
        done < "$file"
    fi
    if [ "$count" -gt 0 ]; then
        avg=$((sum / count))
        # 2x mean gives slow devices a cushion but is capped by an explicit
        # user-controlled maximum. Never lower an existing manual timeout.
        candidate=$((avg * 2))
        [ "$candidate" -gt "$base" ] && base="$candidate"
    fi
    [ "$base" -lt "$BOOT_TIMEOUT_MIN_SEC" ] 2>/dev/null && base="$BOOT_TIMEOUT_MIN_SEC"
    [ "$base" -gt "$BOOT_TIMEOUT_MAX_SEC" ] 2>/dev/null && base="$BOOT_TIMEOUT_MAX_SEC"
    printf '%s' "$base"
}

# The native binary is deliberately optional. A prebuilt is used only after
# architecture, execute bit and launcher self-test pass; otherwise shell stays
# authoritative. Native binary invokes watchdog.sh once at its deadline.
# KSU-compatible installers may unpack the binary as 0644 even when
# the ZIP entry is 0755. Repair the exact module-owned file before checking or
# launching it; a noexec mount still fails later at the real self-test.
ensure_watchdog_executable() {
    local bin="$MODDIR/webroot/arm64-v8a/aer-watchdog"
    [ -f "$bin" ] || return 1
    chmod 0755 "$bin" 2>/dev/null || true
    [ -x "$bin" ]
}

get_watchdog_engine() {
    local bin="$MODDIR/webroot/arm64-v8a/aer-watchdog"
    [ "$WATCHDOG_ENGINE" = native ] || { printf shell; return 0; }
    [ "$(getprop ro.product.cpu.abi 2>/dev/null)" = arm64-v8a ] || { printf shell; return 0; }
    ensure_watchdog_executable || { printf shell; return 0; }
    "$bin" --self-test >/dev/null 2>&1 || { printf shell; return 0; }
    printf native
}

get_watchdog_engine_status() {
    local configured="${WATCHDOG_ENGINE:-shell}" effective=shell reason=shell_selected
    local bin="$MODDIR/webroot/arm64-v8a/aer-watchdog" abi
    case "$configured" in native|shell) ;; *) configured=shell ;; esac
    abi=$(getprop ro.product.cpu.abi 2>/dev/null || true)
    if [ "$configured" = native ]; then
        if [ "$abi" != arm64-v8a ]; then
            reason=not_arm64
        elif [ ! -e "$bin" ]; then
            reason=missing_binary
        elif ! ensure_watchdog_executable; then
            reason=not_executable
        elif ! "$bin" --self-test >/dev/null 2>&1; then
            reason=self_test_failed
        else
            effective=native
            reason=ready
        fi
    fi
    printf 'CONFIGURED=%s\nEFFECTIVE=%s\nREASON=%s\nABI=%s\n' "$configured" "$effective" "$reason" "$abi"
}

# Full rescue is successful only when an actual disable marker was verified.
# DRY_RUN produces an explicit simulation result but cannot be committed as
# RESCUED by automated watchdog paths.
full_rescue() {
    local disabled=0 skipped=0 failed=0 base mod_id mod_dir auto_snap
    read_whitelist
    log "全量救砖：禁用所有非白名单模块（AER 验证模式）"
    auto_snap=$(take_snapshot auto); [ -n "$auto_snap" ] && log "救砖前自动快照: $(basename "$auto_snap")"
    for base in "$MODULE_BASE" "$MODULE_BASE_KSU" "$MODULE_BASE_AP"; do
        [ -n "$base" ] && [ -d "$base" ] || continue
        for mod_dir in "$base"/*/; do
            [ -d "$mod_dir" ] || continue
            mod_id=$(basename "$mod_dir")
            case "$mod_id" in ''|*[!A-Za-z0-9._-]*|"$SELF_ID") skipped=$((skipped + 1)); continue ;; esac
            is_whitelisted "$mod_id" && { skipped=$((skipped + 1)); continue; }
            [ -f "${mod_dir}disable" ] && { skipped=$((skipped + 1)); continue; }
            if [ "$DRY_RUN" = true ]; then
                log "[DRY_RUN] 将禁用: $mod_id"; disabled=$((disabled + 1)); continue
            fi
            if disable_module_at_dir "$mod_dir" "$mod_id" && [ -f "${mod_dir}disable" ]; then
                printf '%s\n' "$mod_id" >> "$RESCUED_DISABLED_LIST" 2>/dev/null
                disabled=$((disabled + 1))
            else
                failed=$((failed + 1)); log "禁用失败: $mod_id"
            fi
        done
    done
    log_rescue_action FULL_RESCUE "verified_disabled=$disabled,skipped=$skipped,failed=$failed,dry_run=$DRY_RUN"
    if [ "$DRY_RUN" = true ]; then
        log "[WD] DRY_RUN 不提交 RESCUED；仅完成模拟"; return 2
    fi
    [ "$disabled" -gt 0 ] || { log "[WD] 全量救砖未验证任何 disable 标记，拒绝提交成功"; return 1; }
    [ "$failed" -eq 0 ] || { log "[WD] 部分模块禁用失败，拒绝提交成功"; return 1; }
    return 0
}

full_rescue_with_scripts() {
    log "===== 级别 1: 全量救砖（验证写入）====="
    full_rescue || return $?
    write_rescue_level 2 || return 1
    log_rescue_action FULL_RESCUE_VERIFIED "exact_disable_markers_verified"
    return 0
}

_three_level_rescue_unlocked() {
    read_rescue_level
    case "$RESCUE_LEVEL" in
        0)
            log "当前救砖级别: 0 → 尝试精准嫌疑禁用"
            suspect_rescue && return 0
            log "嫌疑禁用未产生已验证动作，升级到全量救砖"
            full_rescue_with_scripts
            ;;
        1) full_rescue_with_scripts ;;
        2) log "级别 2 的 APP 解冻已永久退役；拒绝伪成功"; app_unfreeze; return 1 ;;
        *) write_rescue_level 1; full_rescue_with_scripts ;;
    esac
}

# Expand non-cryptographic integrity coverage. This remains tamper detection,
# not anti-root attestation; release signatures are handled outside the module.
# module.prop is excluded because service.sh intentionally refreshes its description.
# [Replaced by AER integrity_target_files below]

# A boot is healthy only after a committed SUCCESS state, never merely because
# service began. This prevents the watchdog from accepting a partial boot.
boot_health_confirmed() {
    local result end
    [ -f "$STATUS_FILE" ] || return 1
    result=$(grep '^LAST_BOOT_RESULT=' "$STATUS_FILE" 2>/dev/null | cut -d= -f2)
    end=$(grep '^BOOT_END=' "$STATUS_FILE" 2>/dev/null | cut -d= -f2)
    rx_is_uint "$end" || end=0
    [ "$result" = SUCCESS ] && [ "$end" -gt 0 ]
}

# Run only after the watchdog's final health check. A dry-run, lock conflict,
# failed action or stale invocation is never promoted to RESCUED.
watchdog_trigger() {
    boot_health_confirmed && { log "[WD] 已提交 SUCCESS，忽略迟到触发"; return 0; }
    rescue_lock_acquire watchdog || { log "[WD] 锁被占用，拒绝重复救砖"; return 1; }
    rescue_transaction_begin WATCHDOG_RESCUE || { rescue_lock_release; return 1; }
    _watchdog_trigger_unlocked
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        rescue_transaction_end WATCHDOG_RESCUE || rc=1
    else
        rescue_transaction_fail WATCHDOG_RESCUE_FAILED
    fi
    rescue_lock_release
    return "$rc"
}

# Avoid treating DRY_RUN's simulated module changes as a real rescue action.
_three_level_rescue_unlocked() {
    [ "$DRY_RUN" = true ] && { log "[WD] DRY_RUN：拒绝提交自动救砖或重启"; log_rescue_action RESCUE_SIMULATED watchdog; return 2; }
    read_rescue_level
    case "$RESCUE_LEVEL" in
        0)
            log "当前救砖级别: 0 → 尝试精准嫌疑禁用"
            suspect_rescue && return 0
            log "嫌疑禁用未产生已验证动作，升级到全量救砖"
            full_rescue_with_scripts
            ;;
        1) full_rescue_with_scripts ;;
        2) log "级别 2 的 APP 解冻已永久退役；拒绝伪成功"; app_unfreeze; return 1 ;;
        *) write_rescue_level 1; full_rescue_with_scripts ;;
    esac
}


# ==============================================================================
# AER v1.0 融合安全与四级全能救援覆盖层
# 说明：
#   本段最后加载，打通「大脑层 (core/)」与「三大武器库 (plugins/)」：
#   - 级别 0 -> 第 1 级：微创排障（精准禁用刚装/刚改的嫌疑模块）
#   - 级别 1 -> 第 2 级：全面隔离（禁用非白名单模块）+ 预约无损应用解冻
#   - 级别 2 -> 第 3 级：底层分区镜像防断电回滚（boot/init_boot/dtbo/vendor_boot）
#   - 级别 3 -> 第 4 级：熔断休眠保护（写入 meltdown.lock，停止无限重启折腾硬件）
# ==============================================================================

MELTDOWN_LOCK_FILE="$STATE_DIR/meltdown.lock"
PERSIST_MELTDOWN_LOCK_FILE="$PERSIST_DIR/meltdown.lock"

aer_migrate_extended_config() {
    [ -f "$CONF_FILE" ] || return 0
    local tmp="${CONF_FILE}.aer.$$" changed=0 key val
    cp -f "$CONF_FILE" "$tmp" 2>/dev/null || return 1
    while IFS='|' read -r key val; do
        [ -n "$key" ] || continue
        if ! grep -q "^${key}=" "$tmp" 2>/dev/null; then
            printf '%s=%s\n' "$key" "$val" >> "$tmp"
            changed=1
        fi
    done <<'AER_DEFAULTS'
VOLUME_RESCUE_ENABLED|true
VOLUME_TRIGGER_COUNT|2
SEPOLICY_INJECT_MODE|AUTO
UNFREEZE_APPS_ON_RESCUE|true
PART_RESCUE_ENABLED|false
IMAGE_RESCUE_PARTS|vendor_boot
AUTO_BACKUP_ON_OTA|true
AER_DEFAULTS
    if [ "$changed" -eq 1 ]; then
        chmod 0600 "$tmp" 2>/dev/null
        sync "$tmp" 2>/dev/null || true
        mv -f "$tmp" "$CONF_FILE" 2>/dev/null || { rm -f "$tmp"; return 1; }
        chmod 0600 "$CONF_FILE" 2>/dev/null
        sync_config_to_persist 2>/dev/null || true
    else
        rm -f "$tmp" 2>/dev/null
    fi
    return 0
}

read_config() {
    _aer_v351_read_config

    VOLUME_RESCUE_ENABLED=true
    VOLUME_TRIGGER_COUNT=2
    SEPOLICY_INJECT_MODE=AUTO
    UNFREEZE_APPS_ON_RESCUE=true
    PART_RESCUE_ENABLED=false
    IMAGE_RESCUE_PARTS="vendor_boot"
    AUTO_BACKUP_ON_OTA=true

    if [ "${RESCUEX_READ_ONLY:-false}" != true ]; then
        aer_migrate_extended_config 2>/dev/null || true
    fi

    if [ -f "$CONF_FILE" ]; then
        local k v
        while IFS='=' read -r k v; do
            case "$k" in
                VOLUME_RESCUE_ENABLED) VOLUME_RESCUE_ENABLED=$(rx_bool "$v") ;;
                VOLUME_TRIGGER_COUNT) VOLUME_TRIGGER_COUNT="$v" ;;
                SEPOLICY_INJECT_MODE) SEPOLICY_INJECT_MODE=$(printf '%s' "$v" | tr '[:lower:]' '[:upper:]') ;;
                UNFREEZE_APPS_ON_RESCUE) UNFREEZE_APPS_ON_RESCUE=$(rx_bool "$v") ;;
                PART_RESCUE_ENABLED) PART_RESCUE_ENABLED=$(rx_bool "$v") ;;
                IMAGE_RESCUE_PARTS) IMAGE_RESCUE_PARTS=$(printf '%s' "$v" | tr -cd 'A-Za-z0-9_,.-') ;;
                AUTO_BACKUP_ON_OTA) AUTO_BACKUP_ON_OTA=$(rx_bool "$v") ;;
            esac
        done < "$CONF_FILE"
    fi

    rx_is_uint "$VOLUME_TRIGGER_COUNT" || VOLUME_TRIGGER_COUNT=2
    [ "$VOLUME_TRIGGER_COUNT" -lt 1 ] 2>/dev/null && VOLUME_TRIGGER_COUNT=1
    [ "$VOLUME_TRIGGER_COUNT" -gt 10 ] 2>/dev/null && VOLUME_TRIGGER_COUNT=10
    case "$SEPOLICY_INJECT_MODE" in AUTO|ALWAYS|OFF) ;; *) SEPOLICY_INJECT_MODE=AUTO ;; esac
    APP_UNFREEZE_MANUAL_ENABLED=true
}

# 扩展救砖级别支持 0..4 (0=待命/嫌疑隔离, 1=全模块+应用解冻, 2=分区回滚, 3=待熔断, 4=已熔断休眠)
read_rescue_level() {
    RESCUE_LEVEL=0
    if [ -f "$RESCUE_LEVEL_FILE" ]; then
        local lvl
        lvl=$(cat "$RESCUE_LEVEL_FILE" 2>/dev/null | tr -d '[:space:]')
        case "$lvl" in
            0|1|2|3|4) RESCUE_LEVEL="$lvl" ;;
            *) RESCUE_LEVEL=0 ;;
        esac
    fi
}

write_rescue_level() {
    local lvl="${1:-0}"
    case "$lvl" in 0|1|2|3|4) ;; *) lvl=0 ;; esac
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf '%s\n' "$lvl" > "${RESCUE_LEVEL_FILE}.tmp.$$" 2>/dev/null || return 1
    chmod 0600 "${RESCUE_LEVEL_FILE}.tmp.$$" 2>/dev/null
    mv -f "${RESCUE_LEVEL_FILE}.tmp.$$" "$RESCUE_LEVEL_FILE" 2>/dev/null || {
        rm -f "${RESCUE_LEVEL_FILE}.tmp.$$" 2>/dev/null
        return 1
    }
    mkdir -p "$PERSIST_DIR" 2>/dev/null
    cp -f "$RESCUE_LEVEL_FILE" "$PERSIST_DIR/rescue_level" 2>/dev/null || true
    RESCUE_LEVEL="$lvl"
    return 0
}

# 第 4 级熔断锁管理
aer_meltdown_active() {
    [ -f "$MELTDOWN_LOCK_FILE" ] || [ -f "$PERSIST_MELTDOWN_LOCK_FILE" ]
}

aer_enter_meltdown() {
    local reason="${1:-exhausted_all_stages}"
    mkdir -p "$STATE_DIR" "$PERSIST_DIR" 2>/dev/null
    {
        printf 'MELTDOWN=true\n'
        printf 'REASON=%s\n' "$reason"
        printf 'TIME=%s\n' "$(aer_stamp_now)"
        printf 'BOOT_TOKEN=%s\n' "$(get_boot_token)"
    } > "$MELTDOWN_LOCK_FILE" 2>/dev/null
    cp -f "$MELTDOWN_LOCK_FILE" "$PERSIST_MELTDOWN_LOCK_FILE" 2>/dev/null || true
    write_rescue_level 4 || true
    log_rescue_action "STAGE4_MELTDOWN" "reason=$reason"
    log "[AER 熔断] 已执行完前三级救援仍无法进入系统，写入第 4 级熔断休眠锁 (meltdown.lock)，停止无限重启保护硬件！"
}

aer_clear_meltdown() {
    rm -f "$MELTDOWN_LOCK_FILE" "$PERSIST_MELTDOWN_LOCK_FILE" 2>/dev/null
    log "[AER] 已清除第 4 级熔断休眠锁"
    return 0
}

reset_rescue_level_state() {
    aer_clear_meltdown
    write_rescue_level 0
    log_rescue_action "RESCUE_LEVEL_RESET" "manual"
    return 0
}

# 用无损应用解冻插件替代旧版高危删 xml 实现
app_unfreeze() {
    local runner="$MODDIR/plugins/app_unfreeze/unfreeze_runner.sh"
    if [ ! -f "$runner" ]; then
        APP_UNFREEZE_LAST_RESULT="PLUGIN_MISSING"
        return 1
    fi
    # 始终先写入开机预约解冻标记（保证若当前在 post-fs-data 阶段也能在下次进系统时完成解冻）
    MODDIR="$MODDIR" DRY_RUN="$DRY_RUN" sh "$runner" schedule-on-boot "stage2_rescue" >/dev/null 2>&1 || true
    # 仅当 PackageManager 服务已在线时才同步尝试即时解冻；post-fs-data 早期阶段不阻塞等待 20s
    local out=""
    if command -v pm >/dev/null 2>&1 && service check package 2>/dev/null | grep -v 'not found' | grep -q 'package'; then
        out=$(MODDIR="$MODDIR" DRY_RUN="$DRY_RUN" sh "$runner" unfreeze-all safe 0 2>/dev/null) || true
    fi
    APP_UNFREEZE_LAST_RESULT="${out:-SCHEDULED_ON_BOOT}"
    log "[AER] 应用无损解冻已部署 (${APP_UNFREEZE_LAST_RESULT})"
    log_rescue_action "APP_UNFREEZE_SAFE" "${APP_UNFREEZE_LAST_RESULT}"
    return 0
}

manual_unfreeze_apps() {
    local mode="${1:-safe}"
    local runner="$MODDIR/plugins/app_unfreeze/unfreeze_runner.sh"
    [ -f "$runner" ] || { printf 'RESULT=ERROR\nDETAIL=unfreeze_runner.sh missing\n'; return 1; }
    local out rc
    out=$(MODDIR="$MODDIR" DRY_RUN="$DRY_RUN" sh "$runner" unfreeze-all "$mode" 0 2>&1)
    rc=$?
    printf 'RESULT=OK\nDETAIL=%s\n' "$out"
    return "$rc"
}

# 第 2 级：全量模块隔离 + 无损应用解冻预约
aer_stage2_modules_and_unfreeze() {
    log "===== AER 第 2 级救援：非白名单模块隔离 + 冻结应用无损解冻 ====="
    local mod_rc=1 unfreeze_done=0
    full_rescue
    mod_rc=$?

    if [ "$UNFREEZE_APPS_ON_RESCUE" = true ]; then
        if app_unfreeze; then
            unfreeze_done=1
        fi
    fi

    if [ "$DRY_RUN" = true ]; then
        log "[AER] DRY_RUN 演练：第 2 级模块隔离与应用解冻模拟完毕"
        return 2
    fi

    # 即使当前没有可禁用的第三方模块（例如纯粹是雹/冰箱冻错系统组件导致卡开机），
    # 只要成功部署了应用解冻，第 2 级依然视为有效救援动作！
    if [ "$mod_rc" -eq 0 ] || [ "$unfreeze_done" -eq 1 ]; then
        write_rescue_level 2 || return 1
        log_rescue_action "STAGE2_ISOLATE_AND_UNFREEZE" "mod_rc=$mod_rc,unfreeze=$unfreeze_done"
        return 0
    fi

    log "[AER] 第 2 级未产生有效模块禁用且未开启应用解冻，继续升级至第 3 级"
    write_rescue_level 2 || true
    return 1
}

# 第 3 级：底层分区镜像五重校验防断电回滚
aer_stage3_partition_rollback() {
    log "===== AER 第 3 级救援：底层分区镜像安全回滚 ====="
    if [ "$PART_RESCUE_ENABLED" != true ]; then
        log "[AER] 分区镜像自动回滚开关 (PART_RESCUE_ENABLED) 未启用，跳过第 3 级"
        return 1
    fi

    local part_lib="$MODDIR/plugins/part_rescue/part_backup.sh"
    if [ ! -f "$part_lib" ]; then
        log "[AER] 错误：缺少分区回滚插件 $part_lib"
        return 1
    fi

    local res rc
    res=$(
        MODDIR="$MODDIR" DRY_RUN="$DRY_RUN"
        . "$part_lib"
        aer_migrate_legacy_backups >/dev/null 2>&1 || true
        part_restore_selected "$IMAGE_RESCUE_PARTS"
    )
    rc=$?

    log "[AER] 第 3 级分区回滚结果: ${res:-none} (rc=$rc, parts=${IMAGE_RESCUE_PARTS:-all})"
    log_rescue_action "STAGE3_PARTITION_ROLLBACK" "parts=${IMAGE_RESCUE_PARTS:-all},result=${res:-none},rc=$rc,dry_run=$DRY_RUN"

    if [ "$DRY_RUN" = true ]; then
        [ "$rc" -eq 0 ] && return 2
        return 1
    fi

    if [ "$rc" -eq 0 ]; then
        write_rescue_level 3 || return 1
        return 0
    fi
    return 1
}

# AER 四级渐进式全能救援编排器（无缝接管原 _three_level_rescue_unlocked）
_three_level_rescue_unlocked() {
    if aer_meltdown_active && [ "${AER_FORCE_BYPASS_MELTDOWN:-0}" != "1" ]; then
        log "[AER] 当前处于第 4 级熔断休眠保护状态，拒绝自动循环救砖"
        return 1
    fi

    if [ "$DRY_RUN" = true ]; then
        log "[AER] DRY_RUN 演练模式激活：开始全链路模拟评估（不会真实修改模块/应用/分区或重启）"
        read_rescue_level
        case "$RESCUE_LEVEL" in
            0) suspect_rescue || aer_stage2_modules_and_unfreeze ;;
            1) aer_stage2_modules_and_unfreeze ;;
            2) aer_stage3_partition_rollback ;;
            *) log "[AER] DRY_RUN 模拟到达第 4 级熔断边界" ;;
        esac
        log_rescue_action "RESCUE_SIMULATED" "level=$RESCUE_LEVEL,source=${AER_TRIGGER_SOURCE:-watchdog}"
        return 2
    fi

    read_rescue_level
    log "[AER] 启动四级渐进式救援链（当前救援级别=$RESCUE_LEVEL，触发源=${AER_TRIGGER_SOURCE:-auto}）"

    case "$RESCUE_LEVEL" in
        0)
            log "[AER] 尝试第 1 级：微创排障（精准嫌疑模块禁用）"
            if suspect_rescue; then
                return 0
            fi
            log "[AER] 第 1 级无明确嫌疑模块可禁用，立即平滑升级至第 2 级"
            if aer_stage2_modules_and_unfreeze; then
                return 0
            fi
            if aer_stage3_partition_rollback; then
                return 0
            fi
            aer_enter_meltdown "stage1_to_3_unavailable"
            return 1
            ;;
        1)
            if aer_stage2_modules_and_unfreeze; then
                return 0
            fi
            log "[AER] 第 2 级未产生新动作，尝试升级至第 3 级分区回滚"
            if aer_stage3_partition_rollback; then
                return 0
            fi
            aer_enter_meltdown "stage2_to_3_unavailable"
            return 1
            ;;
        2)
            if aer_stage3_partition_rollback; then
                return 0
            fi
            log "[AER] 第 3 级分区回滚不可用或未开启，进入第 4 级熔断保护"
            aer_enter_meltdown "stage3_unavailable_or_disabled"
            return 1
            ;;
        3|4|*)
            aer_enter_meltdown "all_stages_exhausted"
            return 1
            ;;
    esac
}

# 安全重启覆盖：严禁在底层分区写盘期间重启，严禁在系统已进入桌面后误重启！
request_reboot_after_verified_rescue() {
    if command -v aer_write_lock_active >/dev/null 2>&1 && aer_write_lock_active; then
        log "[AER] 检测到底层分区正在写入，强制等待写盘与 SHA-256 校验完成后再重启..."
        aer_wait_write_locks_clear 130
    fi

    if [ "${AER_ALLOW_POST_BOOT_REBOOT:-0}" != "1" ] && [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
        log "[AER] 临门一脚检测到系统已成功开机 (sys.boot_completed=1)！立即中止重启，避免误打断用户"
        return 0
    fi

    if [ "$DRY_RUN" = true ]; then
        log "[AER] [DRY_RUN 演练] 已跳过真实系统重启"
        return 0
    fi

    log "[AER] 救援动作与写盘锁核验完毕，请求系统重启"
    sync &
    local sync_pid=$!
    sleep 2
    kill -9 "$sync_pid" 2>/dev/null || true
    wait "$sync_pid" 2>/dev/null || true
    setprop sys.powerctl reboot 2>/dev/null || reboot 2>/dev/null || {
        log "[AER] 普通重启指令未响应，保留 RESCUED 状态等待人工重启"
        return 1
    }
    return 0
}

# 支持音量键与 CLI 统一调用的触发入口（与看门狗共享同一把 rescue_lock 与事务日志）
aer_trigger_rescue() {
    local source="${1:-watchdog}"
    AER_TRIGGER_SOURCE="$source"
    export AER_TRIGGER_SOURCE

    if [ "$source" != "manual_force" ] && boot_health_confirmed; then
        log "[AER] 系统已提交 SUCCESS 健康状态，忽略迟到的救砖触发 ($source)"
        return 0
    fi

    rescue_lock_acquire "$source" || {
        log "[AER] 救砖互斥锁已被占用，拒绝并发重复触发 ($source)"
        return 1
    }
    rescue_transaction_begin "AER_RESCUE_${source}" || {
        rescue_lock_release
        return 1
    }

    read_config
    read_whitelist

    local rc=0
    _three_level_rescue_unlocked
    rc=$?

    if [ "$rc" -eq 0 ]; then
        if commit_verified_rescue "$source"; then
            rescue_transaction_end "AER_RESCUE_${source}" || rc=1
            rescue_lock_release
            request_reboot_after_verified_rescue || true
            return "$rc"
        fi
        rc=1
    fi

    if [ "$rc" -eq 2 ]; then
        log "[AER] 演练模式 (DRY_RUN) 模拟执行完成 ($source)"
        rescue_transaction_fail "AER_RESCUE_DRY_RUN_${source}"
        rescue_lock_release
        return 0
    fi

    rescue_transaction_fail "AER_RESCUE_FAILED_${source}"
    rescue_lock_release
    return "$rc"
}

watchdog_trigger() {
    aer_trigger_rescue "${1:-watchdog}"
}

# 扩展完整性守护清单，纳入 AER 的 core/ 与 plugins/ 全部关键脚本
integrity_target_files() {
    local f
    for f in \
        common.sh watchdog.sh integrity.sh post-fs-data.sh service.sh action.sh uninstall.sh \
        core/aer_env.sh core/rescue_txn.sh core/common.sh core/ota-detection.sh core/features-v35.sh core/safety.sh \
        plugins/volume_key/listener.sh \
        plugins/app_unfreeze/package_manager.sh plugins/app_unfreeze/unfreeze_runner.sh plugins/app_unfreeze/freeze_adapters/hail.sh \
        plugins/part_rescue/part_backup.sh plugins/part_rescue/gpu_rescue.sh
    do
        [ -f "$MODDIR/$f" ] && printf '%s\n' "$f"
    done
    for f in webroot/index.html webroot/script.js webroot/style.css webroot/workspace-v2.css; do
        [ -f "$MODDIR/$f" ] && printf '%s\n' "$f"
    done
}
