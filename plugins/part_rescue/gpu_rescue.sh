#!/system/bin/sh
# ==============================================================================
# AER 插件 3B：GPU 超频/降压专用救砖工具 (vendor_boot 专管入口)
# 文件位置: plugins/part_rescue/gpu_rescue.sh
# 说明: 底层直接复用 part_backup.sh 的五重校验与 aer_write_lock_* 防断电锁，
#       专门面向 KonaBess 等修改 vendor_boot 导致的卡开机救砖与 OTA 自动重备份。
# ==============================================================================

if ! command -v aer_init_paths >/dev/null 2>&1; then
    _env_file="${MODDIR:-${0%/*}/../..}/core/aer_env.sh"
    [ -f "$_env_file" ] && . "$_env_file"
    unset _env_file
fi
aer_init_paths
. "$PLUGIN_DIR/part_rescue/part_backup.sh"

EXIT_UNSUPPORTED=2
GPU_COUNT_FILE="$PERSIST_DIR/gpu_rescue_count"

aer_gpu_target_name() {
    local suffix candidate
    suffix=$(part_current_suffix)
    candidate="vendor_boot${suffix}"
    if part_exists "$candidate"; then
        printf '%s\n' "$candidate"
        return 0
    fi
    if [ -n "$suffix" ] && part_exists "vendor_boot"; then
        printf 'vendor_boot\n'
        return 0
    fi
    return 1
}

aer_gpu_read_count() {
    local c=0
    if [ -f "$GPU_COUNT_FILE" ]; then
        c=$(cat "$GPU_COUNT_FILE" 2>/dev/null | tr -d '[:space:]')
        case "$c" in ''|*[!0-9]*) c=0 ;; esac
    fi
    printf '%s' "$c"
}

aer_gpu_inc_count() {
    local c
    c=$(aer_gpu_read_count)
    c=$((c + 1))
    mkdir -p "$PERSIST_DIR" 2>/dev/null
    printf '%s\n' "$c" > "$GPU_COUNT_FILE"
    printf '%s' "$c"
}

case "${1:-}" in
    --backup|backup)
        aer_migrate_legacy_backups
        target=$(aer_gpu_target_name) || {
            aer_plugin_log "GPU" "当前设备不存在 vendor_boot 分区，不支持 GPU 镜像备份"
            exit $EXIT_UNSUPPORTED
        }
        part_backup "$target"
        exit $?
        ;;
    --restore|restore)
        aer_migrate_legacy_backups
        target=$(aer_gpu_target_name) || {
            aer_plugin_log "GPU" "当前设备不存在 vendor_boot 分区，不支持 GPU 镜像还原"
            exit $EXIT_UNSUPPORTED
        }
        if part_restore "$target"; then
            if ! aer_is_dry_run; then
                cnt=$(aer_gpu_inc_count)
                aer_plugin_log "GPU" "GPU (vendor_boot) 救砖还原完成，累计还原 ${cnt} 次"
            fi
            exit 0
        fi
        exit 1
        ;;
    --info|info)
        aer_migrate_legacy_backups
        if ! target=$(aer_gpu_target_name); then
            echo "supported=false"
            echo "message=当前设备无 vendor_boot 分区"
            exit 0
        fi
        dev=$(part_device "$target" 2>/dev/null)
        slot_lbl=$(part_slot_label "$(part_current_suffix)")
        echo "supported=true"
        echo "partition=$target"
        echo "device=$dev"
        echo "slot=$slot_lbl"
        echo "backup_dir=$PART_BACKUP_DIR"
        echo "rescue_count=$(aer_gpu_read_count)"
        if part_has_backup "$target"; then
            echo "backed_up=true"
            cat "$PART_BACKUP_DIR/$target.meta" 2>/dev/null
        else
            echo "backed_up=false"
        fi
        exit 0
        ;;
    *)
        echo "用法: gpu_rescue.sh [--backup | --restore | --info]"
        exit 0
        ;;
esac
