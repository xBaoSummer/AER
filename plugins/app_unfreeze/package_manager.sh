#!/system/bin/sh
# ==============================================================================
# AER 插件 2 底层库：带超时的安全包管理无损解冻接口
# 文件位置: plugins/app_unfreeze/package_manager.sh
# 说明: 替代高危删除 package-restrictions.xml 做法，逐包执行 enable/unhide/unsuspend
# ==============================================================================

PM_TIMEOUT="${PM_TIMEOUT:-5}"
AM_TIMEOUT="${AM_TIMEOUT:-5}"

pm_t() {
    if command -v timeout >/dev/null 2>&1; then
        timeout "$PM_TIMEOUT" pm "$@"
    else
        pm "$@"
    fi
}

am_t() {
    if command -v timeout >/dev/null 2>&1; then
        timeout "$AM_TIMEOUT" am "$@"
    else
        am "$@"
    fi
}

valid_package_name() {
    printf '%s\n' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$'
}

enumerate_package_states() {
    local user_id="${1:-0}"
    case "$user_id" in ''|*[!0-9]*) return 64 ;; esac
    pm_t list packages -d --user "$user_id" 2>/dev/null | while IFS= read -r line; do
        local package_name="${line#package:}"
        valid_package_name "$package_name" || continue
        printf '%s|%s|disable-user|disabled|package_manager|low\n' "$package_name" "$user_id"
    done
}

snapshot_package_state() {
    local user_id="$1"
    local package_name="$2"
    case "$user_id" in ''|*[!0-9]*) return 64 ;; esac
    valid_package_name "$package_name" || return 64
    if pm_t list packages -d --user "$user_id" 2>/dev/null | grep -Fxq "package:$package_name"; then
        printf '%s|%s|disable-user|disabled|package_manager|low\n' "$package_name" "$user_id"
    else
        return 1
    fi
}

restore_package_state() {
    local record="$1"
    local old_ifs=$IFS
    IFS='|'
    set -- $record
    IFS=$old_ifs
    [ "$#" -eq 6 ] || return 64

    local package_name="$1"
    local user_id="$2"
    local method="$3"
    local before_state="$4"
    local source="$5"
    local confidence="$6"

    valid_package_name "$package_name" || return 64
    case "$user_id" in ''|*[!0-9]*) return 64 ;; esac
    case "$source:$confidence:$before_state" in *[!A-Za-z0-9_:.-]*) return 64 ;; esac
    case "$source" in module|icebox|hail|scene|thanox|package_manager) ;; *) return 65 ;; esac

    local command=""
    case "$method" in
        disable|disable-user) command=enable ;;
        hide) command=unhide ;;
        suspend) command=unsuspend ;;
        *) return 64 ;;
    esac

    local adapter_dir="${PLUGIN_DIR:-${MODDIR:-${0%/*}/../..}/plugins}/app_unfreeze/freeze_adapters"
    if [ "$source" = "hail" ] && [ -f "$adapter_dir/hail.sh" ]; then
        . "$adapter_dir/hail.sh"
        adapter_unfreeze_hail "$record" && return 0
    fi

    if command -v aer_is_dry_run >/dev/null 2>&1 && aer_is_dry_run; then
        command -v aer_plugin_log >/dev/null 2>&1 && aer_plugin_log "UNFREEZE" "[DRY_RUN 演练] 模拟执行: pm $command --user $user_id $package_name"
        return 0
    fi

    pm_t "$command" --user "$user_id" "$package_name" >/dev/null 2>&1
}
