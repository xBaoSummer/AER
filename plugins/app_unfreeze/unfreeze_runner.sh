#!/system/bin/sh
# ==============================================================================
# AER 插件 2 调度器：冻结应用扫描、快照记忆与开机无损解冻
# 文件位置: plugins/app_unfreeze/unfreeze_runner.sh
# 核心能力:
#   - scan-live [user_id]       : 并发扫描当前停用/隐藏/挂起的应用（覆盖 Hail 等来源）
#   - snapshot [user_id]        : 开机正常运行时保存冻结快照到 state & persist（解决卡开机未解密读不到 /data/data 问题）
#   - remember <pkg> [user_id]  : 手动登记待保护/记忆包名
#   - schedule-on-boot          : 在第 2/3 级救砖触发时写入预约解冻标记（下一次进 service 阶段立即执行）
#   - run-scheduled             : 开机后若存在预约标记，等待 pm 就绪后合并快照与实时列表无损解冻
#   - unfreeze-all [--all]      : WebUI 手动一键解冻（默认仅解冻有记录应用，--all 解冻全部 user 0 停用包）
# ==============================================================================

if ! command -v aer_init_paths >/dev/null 2>&1; then
    _env_file="${MODDIR:-${0%/*}/../..}/core/aer_env.sh"
    [ -f "$_env_file" ] && . "$_env_file"
    unset _env_file
fi
aer_init_paths

UNFREEZE_DIR="$PLUGIN_DIR/app_unfreeze"
. "$UNFREEZE_DIR/package_manager.sh"
[ -f "$UNFREEZE_DIR/freeze_adapters/hail.sh" ] && . "$UNFREEZE_DIR/freeze_adapters/hail.sh"

FROZEN_RECORDS_FILE="$STATE_DIR/frozen_packages.list"
FROZEN_SNAPSHOT_FILE="$STATE_DIR/frozen_snapshot.list"
FREEZE_CHANGES_LOG="$STATE_DIR/freeze_changes.log"
PENDING_UNFREEZE_FLAG="$STATE_DIR/pending_unfreeze.flag"

_sync_freeze_files_to_persist() {
    mkdir -p "$PERSIST_DIR" 2>/dev/null
    local f
    for f in frozen_packages.list frozen_snapshot.list freeze_changes.log pending_unfreeze.flag; do
        if [ -f "$STATE_DIR/$f" ]; then
            cp -f "$STATE_DIR/$f" "$PERSIST_DIR/$f" 2>/dev/null || true
        else
            rm -f "$PERSIST_DIR/$f" 2>/dev/null || true
        fi
    done
}

_restore_freeze_files_from_persist() {
    [ -d "$PERSIST_DIR" ] || return 0
    mkdir -p "$STATE_DIR" 2>/dev/null
    local f
    for f in frozen_packages.list frozen_snapshot.list freeze_changes.log pending_unfreeze.flag; do
        if [ -f "$PERSIST_DIR/$f" ] && [ ! -f "$STATE_DIR/$f" ]; then
            cp -f "$PERSIST_DIR/$f" "$STATE_DIR/$f" 2>/dev/null || true
        fi
    done
}

aer_freeze_wait_pm_ready() {
    local max_wait="${1:-20}"
    local waited=0
    while [ "$waited" -lt "$max_wait" ]; do
        if pm_t list packages --user 0 2>/dev/null | head -n 1 | grep -q .; then
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    return 1
}

aer_freeze_scan_live() {
    local user_id="${1:-0}"
    case "$user_id" in ''|*[!0-9]*) return 64 ;; esac

    local hail_list hail_wl
    hail_list=$(adapter_list_hail 2>/dev/null) || hail_list=""
    [ -n "$hail_list" ] || return 0
    hail_wl=$(adapter_whitelist_hail 2>/dev/null)

    mkdir -p "$STATE_DIR" 2>/dev/null
    local work="$STATE_DIR/.aer_scan.$$"
    rm -rf "$work" 2>/dev/null
    mkdir -p "$work" 2>/dev/null

    local n=0 pkg
    while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue
        valid_package_name "$pkg" || continue
        if [ -n "$hail_wl" ] && printf '%s\n' "$hail_wl" | grep -Fxq "$pkg"; then
            continue
        fi
        (
            uline=$(dumpsys package "$pkg" 2>/dev/null | grep -m1 "^    User ${user_id}:")
            [ -n "$uline" ] || exit 0
            out=""
            case "$uline" in *suspended=true*) out="${out}${pkg}|${user_id}|suspend|suspended|hail|high\n" ;; esac
            case "$uline" in *hidden=true*) out="${out}${pkg}|${user_id}|hide|hidden|hail|high\n" ;; esac
            case "$uline" in *enabled=2*|*enabled=3*|*enabled=4*) out="${out}${pkg}|${user_id}|disable-user|disabled|hail|high\n" ;; esac
            [ -n "$out" ] && printf '%b' "$out" > "$work/$pkg"
        ) &
        n=$((n + 1))
        [ $((n % 6)) -eq 0 ] && wait
    done <<EOF
$hail_list
EOF
    wait
    cat "$work"/* 2>/dev/null
    rm -rf "$work" 2>/dev/null
    return 0
}

aer_freeze_take_snapshot() {
    local user_id="${1:-0}"
    case "$user_id" in ''|*[!0-9]*) return 64 ;; esac
    mkdir -p "$STATE_DIR" 2>/dev/null
    _restore_freeze_files_from_persist

    local out
    out=$(aer_freeze_scan_live "$user_id" 2>/dev/null)

    local new_pkgs="$FROZEN_SNAPSHOT_FILE.new.$$"
    if [ -z "$out" ]; then
        : > "$new_pkgs"
    else
        printf '%s\n' "$out" | cut -d'|' -f1 | sort -u > "$new_pkgs"
    fi

    local added="" removed=""
    if [ -f "$FROZEN_SNAPSHOT_FILE" ]; then
        local old_pkgs="$FROZEN_SNAPSHOT_FILE.old.$$"
        cut -d'|' -f1 "$FROZEN_SNAPSHOT_FILE" | sort -u > "$old_pkgs"
        added=$(grep -Fxvf "$old_pkgs" "$new_pkgs" 2>/dev/null || :)
        removed=$(grep -Fxvf "$new_pkgs" "$old_pkgs" 2>/dev/null || :)
        rm -f "$old_pkgs"
    else
        added=$(cat "$new_pkgs" 2>/dev/null)
    fi
    rm -f "$new_pkgs"

    local ts
    ts="$(aer_stamp_now)"
    if [ -n "$added" ]; then
        printf '%s\n' "$added" | while IFS= read -r p; do
            [ -n "$p" ] && printf '%s  新增  %s\n' "$ts" "$p" >> "$FREEZE_CHANGES_LOG"
        done
    fi
    if [ -n "$removed" ]; then
        printf '%s\n' "$removed" | while IFS= read -r p; do
            [ -n "$p" ] && printf '%s  解除  %s\n' "$ts" "$p" >> "$FREEZE_CHANGES_LOG"
        done
    fi
    if [ -f "$FREEZE_CHANGES_LOG" ]; then
        local lines
        lines=$(wc -l < "$FREEZE_CHANGES_LOG" 2>/dev/null | tr -d '[:space:]')
        if [ -n "$lines" ] && [ "$lines" -gt 200 ]; then
            tail -n 200 "$FREEZE_CHANGES_LOG" > "$FREEZE_CHANGES_LOG.tmp.$$" && mv -f "$FREEZE_CHANGES_LOG.tmp.$$" "$FREEZE_CHANGES_LOG"
        fi
    fi

    if [ -z "$out" ]; then
        rm -f "$FROZEN_SNAPSHOT_FILE" 2>/dev/null
    else
        printf '%s\n' "$out" > "$FROZEN_SNAPSHOT_FILE.tmp.$$" 2>/dev/null && mv -f "$FROZEN_SNAPSHOT_FILE.tmp.$$" "$FROZEN_SNAPSHOT_FILE"
    fi

    _sync_freeze_files_to_persist
    local cnt
    cnt=$(printf '%s\n' "$out" | sed '/^$/d' | wc -l | tr -d '[:space:]')
    printf 'snapshot_count=%s\n' "${cnt:-0}"
    return 0
}

aer_freeze_schedule_on_boot() {
    mkdir -p "$STATE_DIR" "$PERSIST_DIR" 2>/dev/null
    printf 'SCHEDULED_AT=%s\nREASON=%s\n' "$(aer_stamp_now)" "${1:-rescue}" > "$PENDING_UNFREEZE_FLAG"
    cp -f "$PENDING_UNFREEZE_FLAG" "$PERSIST_DIR/pending_unfreeze.flag" 2>/dev/null || true
    aer_plugin_log "UNFREEZE" "已写入开机自动解冻预约标记 (原因=${1:-rescue})"
}

aer_freeze_unfreeze_execute() {
    local mode="${1:-safe}"
    local user_id="${2:-0}"
    mkdir -p "$STATE_DIR" 2>/dev/null
    _restore_freeze_files_from_persist

    if ! aer_freeze_wait_pm_ready 20; then
        aer_plugin_log "UNFREEZE" "警告：PackageManager 20 秒内未响应，本轮跳过应用解冻"
        return 1
    fi

    local merged="$STATE_DIR/.unfreeze_merged.$$"
    local live_out=""
    : > "$merged"
    [ -f "$FROZEN_RECORDS_FILE" ] && cat "$FROZEN_RECORDS_FILE" >> "$merged"
    [ -f "$FROZEN_SNAPSHOT_FILE" ] && cat "$FROZEN_SNAPSHOT_FILE" >> "$merged"
    live_out=$(aer_freeze_scan_live "$user_id" 2>/dev/null)
    [ -n "$live_out" ] && printf '%s\n' "$live_out" >> "$merged"

    sort -u "$merged" | sed '/^$/d' > "${merged}.u"
    rm -f "$merged"

    local ok=0 failed=0 extra=0
    local remaining="$FROZEN_RECORDS_FILE.tmp.$$"
    : > "$remaining"

    if [ -s "${merged}.u" ]; then
        local record
        while IFS= read -r record; do
            [ -n "$record" ] || continue
            if restore_package_state "$record"; then
                ok=$((ok + 1))
            else
                failed=$((failed + 1))
                printf '%s\n' "$record" >> "$remaining"
            fi
        done < "${merged}.u"
    fi
    rm -f "${merged}.u"

    if [ "$failed" -eq 0 ]; then
        : > "$FROZEN_RECORDS_FILE"
        rm -f "$remaining"
    else
        mv -f "$remaining" "$FROZEN_RECORDS_FILE"
    fi

    if [ "$mode" = "--all" ]; then
        local all_tmp="$STATE_DIR/.unfreeze_all.$$"
        : > "$all_tmp"
        pm_t list packages -d --user "$user_id" 2>/dev/null | sed -n 's/^package://p' | while IFS= read -r pkg; do
            valid_package_name "$pkg" || continue
            if aer_is_dry_run; then
                aer_plugin_log "UNFREEZE" "[DRY_RUN 演练] 模拟全量启用停用包: $pkg"
                printf '%s\n' "$pkg" >> "$all_tmp"
            else
                pm_t enable --user "$user_id" "$pkg" >/dev/null 2>&1 && printf '%s\n' "$pkg" >> "$all_tmp"
            fi
        done
        extra=$(wc -l < "$all_tmp" 2>/dev/null | tr -d '[:space:]')
        rm -f "$all_tmp"
        extra="${extra:-0}"
    fi

    _sync_freeze_files_to_persist
    aer_plugin_log "UNFREEZE" "无损应用解冻完成: restored=$ok failed=$failed extra=$extra (mode=$mode)"
    printf 'restored=%s failed=%s extra=%s\n' "$ok" "$failed" "$extra"
    [ "$failed" -eq 0 ]
}

aer_freeze_run_scheduled() {
    _restore_freeze_files_from_persist
    if [ ! -f "$PENDING_UNFREEZE_FLAG" ]; then
        return 0
    fi
    aer_plugin_log "UNFREEZE" "检测到救砖预约解冻标记，开始执行无损应用解冻..."
    if aer_freeze_unfreeze_execute "safe" "0"; then
        rm -f "$PENDING_UNFREEZE_FLAG" "$PERSIST_DIR/pending_unfreeze.flag" 2>/dev/null
        aer_plugin_log "UNFREEZE" "预约应用解冻全部成功，已清除预约标记"
        return 0
    fi
    aer_plugin_log "UNFREEZE" "部分应用解冻未完成，保留预约标记供下次重试"
    return 1
}

case "${1:-}" in
    scan-live)
        aer_freeze_scan_live "${2:-0}"
        ;;
    snapshot)
        aer_freeze_take_snapshot "${2:-0}"
        ;;
    changes)
        _restore_freeze_files_from_persist
        [ -f "$FREEZE_CHANGES_LOG" ] && tail -n "${2:-20}" "$FREEZE_CHANGES_LOG"
        ;;
    remember)
        pkg="${2:-}"
        uid="${3:-0}"
        valid_package_name "$pkg" || exit 64
        mkdir -p "$STATE_DIR" 2>/dev/null
        rec="${pkg}|${uid}|disable-user|disabled|module|high"
        touch "$FROZEN_RECORDS_FILE"
        grep -qxF "$rec" "$FROZEN_RECORDS_FILE" 2>/dev/null || printf '%s\n' "$rec" >> "$FROZEN_RECORDS_FILE"
        _sync_freeze_files_to_persist
        echo "ok"
        ;;
    schedule-on-boot)
        aer_freeze_schedule_on_boot "${2:-rescue}"
        ;;
    run-scheduled)
        aer_freeze_run_scheduled
        ;;
    unfreeze-all)
        aer_freeze_unfreeze_execute "${2:-safe}" "${3:-0}"
        ;;
    list-disabled)
        enumerate_package_states "${2:-0}"
        ;;
esac
