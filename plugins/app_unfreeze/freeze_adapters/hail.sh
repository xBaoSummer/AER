#!/system/bin/sh
# ==============================================================================
# AER 冻结应用适配器：雹 (Hail - com.aistra.hail)
# 文件位置: plugins/app_unfreeze/freeze_adapters/hail.sh
# ==============================================================================

if ! command -v pm_t >/dev/null 2>&1; then
    pm_t() {
        if command -v timeout >/dev/null 2>&1; then timeout 5 pm "$@"; else pm "$@"; fi
    }
fi
if ! command -v am_t >/dev/null 2>&1; then
    am_t() {
        if command -v timeout >/dev/null 2>&1; then timeout 5 am "$@"; else am "$@"; fi
    }
fi

valid_hail_package() {
    printf '%s\n' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$'
}

HAIL_DATA_DIR="/data/data/com.aistra.hail"
HAIL_APPS_JSON="$HAIL_DATA_DIR/files/v1/apps.json"

adapter_probe_hail() {
    command -v pm >/dev/null 2>&1 || return 1
    [ -r "$HAIL_APPS_JSON" ] && return 0
    pm_t list packages 2>/dev/null | grep -Fxq 'package:com.aistra.hail'
}

adapter_list_hail() {
    [ -r "$HAIL_APPS_JSON" ] || return 2
    tr ',' '\n' < "$HAIL_APPS_JSON" \
        | sed -n 's/.*"package":"\([^"]*\)".*/\1/p' \
        | while IFS= read -r pkg; do
            valid_hail_package "$pkg" || continue
            printf '%s\n' "$pkg"
        done
}

adapter_whitelist_hail() {
    [ -r "$HAIL_APPS_JSON" ] || return 2
    tr '}' '\n' < "$HAIL_APPS_JSON" \
        | grep '"whitelisted":true' \
        | sed -n 's/.*"package":"\([^"]*\)".*/\1/p' \
        | while IFS= read -r pkg; do
            valid_hail_package "$pkg" || continue
            printf '%s\n' "$pkg"
        done
}

adapter_read_hail() {
    local user_id="$1"
    case "$user_id" in ''|*[!0-9]*) return 64 ;; esac
    adapter_list_hail
}

_hail_record_parts() {
    local old_ifs=$IFS
    IFS='|'
    set -- $1
    IFS=$old_ifs
    [ "$#" -eq 6 ] || return 64
    HAIL_PACKAGE=$1
    HAIL_USER=$2
    HAIL_METHOD=$3
    HAIL_STATE=$4
    HAIL_SOURCE=$5
    HAIL_CONFIDENCE=$6
    valid_hail_package "$HAIL_PACKAGE" || return 64
    case "$HAIL_USER" in ''|*[!0-9]*) return 64 ;; esac
    case "$HAIL_METHOD" in disable|disable-user|hide|suspend) ;; *) return 64 ;; esac
    case "$HAIL_STATE:$HAIL_CONFIDENCE" in *[!A-Za-z0-9_.:-]*) return 64 ;; esac
    case "$HAIL_SOURCE" in hail) ;; *) return 65 ;; esac
}

_hail_state_restored() {
    case "$HAIL_METHOD" in
        disable|disable-user)
            pm_t list packages -d --user "$HAIL_USER" 2>/dev/null | grep -Fxq "package:$HAIL_PACKAGE" && return 1
            return 0
            ;;
        hide|suspend)
            command -v dumpsys >/dev/null 2>&1 || return 1
            local state
            state=$(dumpsys package "$HAIL_PACKAGE" 2>/dev/null) || return 1
            [ -n "$state" ] || return 1
            if [ "$HAIL_METHOD" = hide ]; then
                printf '%s\n' "$state" | grep -q "hidden=true" && return 1
            else
                printf '%s\n' "$state" | grep -q "suspended=true" && return 1
            fi
            return 0
            ;;
        *) return 1 ;;
    esac
}

adapter_unfreeze_hail() {
    local record="$1"
    _hail_record_parts "$record" || return $?

    if command -v aer_is_dry_run >/dev/null 2>&1 && aer_is_dry_run; then
        command -v aer_plugin_log >/dev/null 2>&1 && aer_plugin_log "UNFREEZE" "[DRY_RUN 演练] 模拟解冻 Hail 应用: $HAIL_PACKAGE ($HAIL_METHOD)"
        return 0
    fi

    local pm_rc=1
    case "$HAIL_METHOD" in
        disable|disable-user) pm_t enable --user "$HAIL_USER" "$HAIL_PACKAGE" >/dev/null 2>&1 && pm_rc=0 ;;
        hide) pm_t unhide --user "$HAIL_USER" "$HAIL_PACKAGE" >/dev/null 2>&1 && pm_rc=0 ;;
        suspend) pm_t unsuspend --user "$HAIL_USER" "$HAIL_PACKAGE" >/dev/null 2>&1 && pm_rc=0 ;;
    esac
    if [ "$pm_rc" -eq 0 ] && _hail_state_restored; then
        # 后台通知 Hail 同步状态，防止过几分钟被 Hail 自动重新冻结
        if [ "$HAIL_USER" = 0 ] && command -v am >/dev/null 2>&1; then
            ( am_t start -a com.aistra.hail.action.UNFREEZE -e package "$HAIL_PACKAGE" >/dev/null 2>&1 ) &
        fi
        return 0
    fi

    if [ "$HAIL_USER" = 0 ] && command -v am >/dev/null 2>&1; then
        am_t start -a com.aistra.hail.action.UNFREEZE -e package "$HAIL_PACKAGE" >/dev/null 2>&1
        sleep 1
        _hail_state_restored && return 0
    fi
    return 1
}
