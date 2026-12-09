#!/system/bin/sh
# ==============================================================================
# AER 插件 3A：通用底层分区镜像备份、跨版本安全校验与防断电回滚库
# 文件位置: plugins/part_rescue/part_backup.sh
# 支持分区: boot / init_boot / dtbo / vendor_boot（自动兼容 VAB 双槽位与单槽位机型）
# 安全防线:
#   1. 备份目录统一收拢至 /data/adb/aer_data/part_backup（自动无损导入旧模块备份）
#   2. 还原前五重铁检：文件非空 + 字节大小一致 + A/B 槽位匹配 + 系统版本号一致 + 备份文件 SHA-256 一致
#   3. 刷写中持有 aer_write_lock_acquire 防断电锁，严禁看门狗中途重启
#   4. 刷写后强制回读块设备 SHA-256 二次校验，确保落盘比特级无损
#   5. 完整支持 DRY_RUN 演练模式（完整跑完五重校验，仅跳过最终 dd 写盘）
# ==============================================================================

if ! command -v aer_init_paths >/dev/null 2>&1; then
    _env_file="${MODDIR:-${0%/*}/../..}/core/aer_env.sh"
    [ -f "$_env_file" ] && . "$_env_file"
    unset _env_file
fi
aer_init_paths

PART_BACKUP_DIR="${PART_BACKUP_DIR:-$PERSIST_DIR/part_backup}"
PART_MONITORED="${PART_MONITORED:-boot init_boot dtbo vendor_boot}"

aer_system_build_version() {
    local ver=""
    ver=$(getprop ro.system.build.version.incremental 2>/dev/null)
    [ -n "$ver" ] || ver=$(getprop ro.build.version.incremental 2>/dev/null)
    [ -n "$ver" ] || ver=$(getprop ro.build.display.id 2>/dev/null)
    printf '%s' "$ver"
}

part_current_suffix() {
    if [ -n "${PART_SLOT:-}" ]; then
        printf '%s\n' "$PART_SLOT"
        return 0
    fi
    local s=""
    for s in \
        "$(getprop ro.boot.slot_suffix 2>/dev/null)" \
        "$(getprop ro.boot.slot 2>/dev/null)" \
        "$(tr '[:space:]' '\n' < /proc/cmdline 2>/dev/null | sed -n 's/^androidboot\.slot_suffix=//p' | head -n 1)" \
        "$(tr '[:space:]' '\n' < /proc/cmdline 2>/dev/null | sed -n 's/^androidboot\.slot=//p' | head -n 1)"
    do
        case "$s" in
            _a|a|A) printf '_a\n'; return 0 ;;
            _b|b|B) printf '_b\n'; return 0 ;;
        esac
    done
    printf '\n'
}

part_slot_label() {
    local s="${1:-$(part_current_suffix)}"
    case "$s" in
        _a|a|A) printf 'A' ;;
        _b|b|B) printf 'B' ;;
        *) printf '单分区' ;;
    esac
}

part_device() {
    local name="$1"
    if [ -n "${PART_DEV_DIR:-}" ] && [ -e "$PART_DEV_DIR/$name" ]; then
        printf '%s/%s\n' "$PART_DEV_DIR" "$name"
        return 0
    fi
    local prefix
    for prefix in \
        /dev/block/by-name \
        /dev/block/bootdevice/by-name \
        /dev/block/platform/soc/by-name \
        /dev/block/platform/*/by-name
    do
        if [ -e "$prefix/$name" ]; then
            printf '%s/%s\n' "$prefix" "$name"
            return 0
        fi
    done
    printf '/dev/block/by-name/%s\n' "$name"
    return 1
}

part_exists() {
    local dev
    dev=$(part_device "$1" 2>/dev/null) && [ -e "$dev" ]
}

part_size() {
    local dev size resolved block_name sectors
    dev=$(part_device "$1" 2>/dev/null) || return 1
    [ -e "$dev" ] || return 1

    if command -v blockdev >/dev/null 2>&1; then
        size=$(blockdev --getsize64 "$dev" 2>/dev/null) || size=""
        case "$size" in ''|*[!0-9]*) size="" ;; esac
        if [ -n "$size" ] && [ "$size" -gt 0 ]; then
            printf '%s\n' "$size"
            return 0
        fi
    fi

    resolved=$(readlink -f "$dev" 2>/dev/null)
    [ -n "$resolved" ] || resolved="$dev"
    block_name="${resolved##*/}"
    if [ -n "$block_name" ] && [ -r "/sys/class/block/$block_name/size" ]; then
        sectors=$(cat "/sys/class/block/$block_name/size" 2>/dev/null | tr -d '[:space:]')
        case "$sectors" in
            ''|*[!0-9]*) ;;
            *)
                size=$((sectors * 512))
                [ "$size" -gt 0 ] && { printf '%s\n' "$size"; return 0; }
                ;;
        esac
    fi

    if [ -f "$dev" ]; then
        size=$(wc -c < "$dev" 2>/dev/null | tr -d '[:space:]') || size=""
        case "$size" in ''|*[!0-9]*) return 1 ;; esac
        [ "$size" -gt 0 ] && { printf '%s\n' "$size"; return 0; }
    fi
    return 1
}

part_sha256() {
    aer_sha256 "$1"
}

part_meta_get() {
    local name="$1"
    local key="$2"
    local meta="$PART_BACKUP_DIR/$name.meta"
    [ -f "$meta" ] || return 1
    sed -n "s/^${key}=//p" "$meta" | tail -n 1
}

part_has_backup() {
    local name="$1"
    [ -s "$PART_BACKUP_DIR/$name.img" ] && [ -f "$PART_BACKUP_DIR/$name.meta" ]
}

# 无损导入旧版神仙救砖 (/data/adb/part_backup 与 /data/adb/gpu_rescue_backup) 已有的备份
aer_migrate_legacy_backups() {
    mkdir -p "$PART_BACKUP_DIR" 2>/dev/null || return 1
    local imported=0 f base stem suffix slot_lbl sz h ver ctime

    if [ -d "/data/adb/part_backup" ] && [ "/data/adb/part_backup" != "$PART_BACKUP_DIR" ]; then
        for f in /data/adb/part_backup/*.img; do
            [ -s "$f" ] || continue
            base="${f##*/}"
            stem="${base%.img}"
            [ -s "$PART_BACKUP_DIR/$base" ] && continue
            cp -f "$f" "$PART_BACKUP_DIR/$base" 2>/dev/null || continue
            if [ -f "/data/adb/part_backup/$stem.meta" ]; then
                cp -f "/data/adb/part_backup/$stem.meta" "$PART_BACKUP_DIR/$stem.meta" 2>/dev/null
            elif [ -f "/data/adb/part_backup/backup_info.txt" ] && printf '%s' "$stem" | grep -q '^vendor_boot'; then
                sz=$(wc -c < "$PART_BACKUP_DIR/$base" 2>/dev/null | tr -d '[:space:]')
                h=$(grep '^SHA256=' /data/adb/part_backup/backup_info.txt 2>/dev/null | tail -n 1 | cut -d= -f2)
                [ -n "$h" ] || h=$(part_sha256 "$PART_BACKUP_DIR/$base" 2>/dev/null)
                slot_lbl=$(grep '^SLOT=' /data/adb/part_backup/backup_info.txt 2>/dev/null | tail -n 1 | cut -d= -f2)
                ver=$(grep '^SYSTEM_VERSION=' /data/adb/part_backup/backup_info.txt 2>/dev/null | tail -n 1 | cut -d= -f2)
                ctime=$(grep '^CREATED_AT=' /data/adb/part_backup/backup_info.txt 2>/dev/null | tail -n 1 | cut -d= -f2-)
                {
                    echo "PARTITION=$stem"
                    echo "DEVICE=$(part_device "$stem" 2>/dev/null)"
                    echo "SIZE=$sz"
                    echo "SHA256=$h"
                    echo "SLOT=${slot_lbl:-$(part_slot_label)}"
                    echo "SYSTEM_VERSION=$ver"
                    echo "CREATED_AT=${ctime:-$(aer_stamp_now)}"
                    echo "IMPORTED_FROM=/data/adb/part_backup/$base"
                } > "$PART_BACKUP_DIR/$stem.meta"
                cp -f /data/adb/part_backup/backup_info.txt "$PART_BACKUP_DIR/backup_info.txt" 2>/dev/null || true
            fi
            imported=$((imported + 1))
        done
    fi

    if [ -d "/data/adb/gpu_rescue_backup" ]; then
        suffix=$(part_current_suffix)
        stem="vendor_boot${suffix}"
        if [ -s "/data/adb/gpu_rescue_backup/${stem}.img" ] && [ ! -s "$PART_BACKUP_DIR/${stem}.img" ]; then
            cp -f "/data/adb/gpu_rescue_backup/${stem}.img" "$PART_BACKUP_DIR/${stem}.img" 2>/dev/null && {
                sz=$(wc -c < "$PART_BACKUP_DIR/${stem}.img" 2>/dev/null | tr -d '[:space:]')
                h=$(part_sha256 "$PART_BACKUP_DIR/${stem}.img" 2>/dev/null)
                ver=$(grep '^SYSTEM_VERSION=' /data/adb/gpu_rescue_backup/backup_info.txt 2>/dev/null | tail -n 1 | cut -d= -f2)
                ctime=$(grep '^CREATED_AT=' /data/adb/gpu_rescue_backup/backup_info.txt 2>/dev/null | tail -n 1 | cut -d= -f2-)
                {
                    echo "PARTITION=$stem"
                    echo "DEVICE=$(part_device "$stem" 2>/dev/null)"
                    echo "SIZE=$sz"
                    echo "SHA256=$h"
                    echo "SLOT=$(part_slot_label "$suffix")"
                    echo "SYSTEM_VERSION=$ver"
                    echo "CREATED_AT=${ctime:-$(aer_stamp_now)}"
                    echo "IMPORTED_FROM=/data/adb/gpu_rescue_backup/${stem}.img"
                } > "$PART_BACKUP_DIR/${stem}.meta"
                imported=$((imported + 1))
            }
        fi
    fi

    [ "$imported" -gt 0 ] && aer_plugin_log "PART" "已无损导入 $imported 个旧版分区镜像备份至 $PART_BACKUP_DIR"
    return 0
}

# 输出格式: name|size|backed|created|sha_prefix|slot|sys_ver
part_list() {
    local mode="${1:-current}"
    local suffix base s name size backed created sha slot ver meta meta_line sha_prefix
    suffix=$(part_current_suffix)

    for base in $PART_MONITORED; do
        if [ -n "$suffix" ]; then
            for s in _a _b; do
                [ "$mode" != "--all-slots" ] && [ "$suffix" != "$s" ] && continue
                name="${base}${s}"
                part_exists "$name" || continue
                size=$(part_size "$name" 2>/dev/null) || continue
                _part_emit_row "$name" "$size"
            done
        else
            name="$base"
            part_exists "$name" || continue
            size=$(part_size "$name" 2>/dev/null) || continue
            _part_emit_row "$name" "$size"
        fi
    done
}

_part_emit_row() {
    local name="$1"
    local size="$2"
    local backed=0 created="" sha="" slot="" ver="" sha_prefix="" meta_line=""
    local meta="$PART_BACKUP_DIR/$name.meta"

    if part_has_backup "$name"; then
        backed=1
        if [ -r "$meta" ]; then
            while IFS= read -r meta_line; do
                case "$meta_line" in
                    CREATED_AT=*) created="${meta_line#CREATED_AT=}" ;;
                    SHA256=*) sha="${meta_line#SHA256=}" ;;
                    SLOT=*) slot="${meta_line#SLOT=}" ;;
                    SYSTEM_VERSION=*) ver="${meta_line#SYSTEM_VERSION=}" ;;
                esac
            done < "$meta"
        fi
        sha_prefix=$(printf '%.8s' "$sha")
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$name" "$size" "$backed" "$created" "$sha_prefix" "$slot" "$ver"
}

part_backup() {
    local name="$1"
    local dev size img tmp got hash suffix slot_name meta sys_ver
    dev=$(part_device "$name" 2>/dev/null) || { echo "partition missing: $name" >&2; return 1; }
    [ -e "$dev" ] || { echo "partition missing: $name" >&2; return 1; }

    mkdir -p "$PART_BACKUP_DIR" || return 1
    size=$(part_size "$name" 2>/dev/null) || size=""
    [ -n "$size" ] || { echo "cannot read size: $name" >&2; return 1; }

    img="$PART_BACKUP_DIR/$name.img"
    tmp="$img.tmp.$$"
    rm -f "$tmp"

    aer_plugin_log "PART" "开始备份底层分区: $name ($dev, ${size} bytes)"
    if ! dd if="$dev" of="$tmp" bs=4M 2>/dev/null; then
        rm -f "$tmp"
        aer_plugin_log "PART" "备份失败: dd 读取失败 ($name)"
        echo "dd failed: $name" >&2
        return 1
    fi

    got=$(wc -c < "$tmp" 2>/dev/null | tr -d '[:space:]') || got=""
    if [ "$got" != "$size" ]; then
        rm -f "$tmp"
        aer_plugin_log "PART" "备份失败: 大小不匹配 ($name got=$got want=$size)"
        echo "size mismatch: $name got=$got want=$size" >&2
        return 1
    fi

    hash=$(part_sha256 "$tmp") || hash=""
    [ -n "$hash" ] || { rm -f "$tmp"; echo "sha256 unavailable" >&2; return 1; }

    [ -f "$img" ] && cp -f "$img" "${img}.previous" 2>/dev/null
    mv -f "$tmp" "$img" || { rm -f "$tmp"; return 1; }

    suffix=$(part_current_suffix)
    slot_name=$(part_slot_label "$suffix")
    sys_ver=$(aer_system_build_version)
    meta="$PART_BACKUP_DIR/$name.meta"
    {
        echo "PARTITION=$name"
        echo "DEVICE=$dev"
        echo "SIZE=$size"
        echo "SHA256=$hash"
        echo "SLOT=$slot_name"
        echo "SYSTEM_VERSION=$sys_ver"
        echo "CREATED_AT=$(aer_stamp_now)"
    } > "${meta}.tmp.$$"
    mv -f "${meta}.tmp.$$" "$meta" || return 1
    rm -f "${img}.previous" 2>/dev/null

    aer_plugin_log "PART" "分区备份完成: $name (slot=$slot_name, sha256=$(printf '%.12s' "$hash"))"
    echo "ok $name $size $hash"
}

part_validate() {
    local name="$1"
    local allow_cross_ver="${2:-0}"
    local img="$PART_BACKUP_DIR/$name.img"
    local meta="$PART_BACKUP_DIR/$name.meta"

    [ -s "$img" ] || { echo "backup missing: $name" >&2; return 1; }
    [ -f "$meta" ] || { echo "meta missing: $name" >&2; return 1; }

    local want_size want_hash want_slot want_ver got_size dev_size got_hash cur_slot cur_ver
    want_size=$(part_meta_get "$name" SIZE)
    want_hash=$(part_meta_get "$name" SHA256)
    want_slot=$(part_meta_get "$name" SLOT)
    want_ver=$(part_meta_get "$name" SYSTEM_VERSION)

    got_size=$(wc -c < "$img" 2>/dev/null | tr -d '[:space:]') || got_size=""
    [ "$got_size" = "$want_size" ] || { echo "size mismatch: $name" >&2; return 1; }

    part_exists "$name" || { echo "partition missing: $name" >&2; return 1; }
    dev_size=$(part_size "$name" 2>/dev/null) || dev_size=""
    [ -z "$dev_size" ] || [ "$dev_size" = "$want_size" ] || { echo "partition size changed: $name" >&2; return 1; }

    cur_slot=$(part_slot_label "$(part_current_suffix)")
    [ -z "$want_slot" ] || [ "$want_slot" = "$cur_slot" ] || {
        echo "slot mismatch: $name (backup=$want_slot current=$cur_slot)" >&2
        return 1
    }

    cur_ver=$(aer_system_build_version)
    if [ "$allow_cross_ver" != "1" ] && [ -n "$want_ver" ] && [ -n "$cur_ver" ] && [ "$want_ver" != "$cur_ver" ]; then
        echo "system version mismatch: $name (backup=$want_ver current=$cur_ver)" >&2
        return 1
    fi

    got_hash=$(part_sha256 "$img") || got_hash=""
    [ "$got_hash" = "$want_hash" ] || { echo "sha256 mismatch: $name" >&2; return 1; }

    return 0
}

part_restore() {
    local name="$1"
    local allow_cross_ver="${2:-0}"
    if ! part_validate "$name" "$allow_cross_ver"; then
        aer_plugin_log "PART" "拒绝还原分区 $name：安全前置校验未通过"
        return 1
    fi

    local img="$PART_BACKUP_DIR/$name.img"
    local dev want_hash got_hash dd_rc=0
    dev=$(part_device "$name") || return 1
    want_hash=$(part_meta_get "$name" SHA256)

    if aer_is_dry_run; then
        aer_plugin_log "PART" "[DRY_RUN 演练] 分区 $name 五重校验通过！已模拟还原（跳过真实 dd 写盘）"
        echo "dry_run_ok $name"
        return 0
    fi

    aer_plugin_log "PART" "加锁并开始刷回分区镜像: $name -> $dev"
    aer_write_lock_acquire "$name"
    if command -v timeout >/dev/null 2>&1; then
        timeout 120 dd if="$img" of="$dev" bs=4M conv=fsync 2>/dev/null
        dd_rc=$?
    else
        dd if="$img" of="$dev" bs=4M conv=fsync 2>/dev/null
        dd_rc=$?
    fi

    if [ "$dd_rc" -ne 0 ]; then
        aer_write_lock_release "$name"
        aer_plugin_log "PART" "严重错误：分区 $name dd 写入失败 (rc=$dd_rc)"
        echo "dd failed: $name" >&2
        return 1
    fi

    got_hash=$(part_sha256 "$dev") || got_hash=""
    aer_write_lock_release "$name"

    if [ "$got_hash" != "$want_hash" ]; then
        aer_plugin_log "PART" "严重错误：分区 $name 写入后回读 SHA-256 校验不一致！"
        echo "verify failed: $name" >&2
        return 1
    fi

    aer_plugin_log "PART" "分区 $name 还原成功且回读 SHA-256 校验完全一致"
    echo "ok $name"
    return 0
}

# 按配置的分区列表或全部当前槽位已备份分区执行还原
part_restore_selected() {
    local csv="${1:-}"
    local suffix ok=0 fail=0 base name item old_ifs
    suffix=$(part_current_suffix)

    if [ -z "$csv" ]; then
        for base in $PART_MONITORED; do
            name="${base}${suffix}"
            part_has_backup "$name" || continue
            if part_restore "$name" >/dev/null 2>&1; then
                ok=$((ok + 1))
            else
                fail=$((fail + 1))
            fi
        done
    else
        old_ifs=$IFS
        IFS=','
        for item in $csv; do
            IFS=$old_ifs
            item=$(printf '%s' "$item" | tr -d '[:space:]')
            [ -n "$item" ] || continue
            case "$item" in
                *_a|*_b) name="$item" ;;
                *) name="${item}${suffix}" ;;
            esac
            if ! part_has_backup "$name"; then
                aer_plugin_log "PART" "跳过未备份分区: $name"
                continue
            fi
            if part_restore "$name" >/dev/null 2>&1; then
                ok=$((ok + 1))
            else
                fail=$((fail + 1))
            fi
        done
        IFS=$old_ifs
    fi

    printf 'restored=%s failed=%s\n' "$ok" "$fail"
    [ "$ok" -gt 0 ] && [ "$fail" -eq 0 ]
}

part_check_magic() {
    local name="$1"
    local img="$2"
    local want="" n=0 got=""
    [ -s "$img" ] || return 1
    case "$name" in
        vendor_boot*) want="564e4452424f4f54"; n=8 ;;
        boot*|init_boot*) want="414e44524f494421"; n=8 ;;
        dtbo*) want="d7b7ab1e"; n=4 ;;
        *) return 1 ;;
    esac
    got=$(dd if="$img" bs=1 count="$n" 2>/dev/null | od -An -tx1 | tr -d ' \n') || got=""
    [ "$got" = "$want" ]
}

part_pending_dir() { printf '%s/pending\n' "$PART_BACKUP_DIR"; }
part_pending_list() { printf '%s/pending.list\n' "$PART_BACKUP_DIR"; }

part_snapshot_pending() {
    local name="$1"
    local dev pdir img tmp list
    dev=$(part_device "$name") || return 1
    [ -e "$dev" ] || return 1
    pdir=$(part_pending_dir)
    mkdir -p "$pdir" || return 1
    img="$pdir/$name.img"
    tmp="$img.tmp.$$"
    rm -f "$tmp"
    dd if="$dev" of="$tmp" bs=4M 2>/dev/null || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$img" || return 1
    list=$(part_pending_list)
    grep -qxF "$name" "$list" 2>/dev/null || printf '%s\n' "$name" >> "$list"
    return 0
}

part_flash() {
    local name="$1"
    local src="$2"
    local psize isize tmp want_hash dev got_hash dd_rc=0

    [ -s "$src" ] || { echo "image missing: $src" >&2; return 1; }
    part_exists "$name" || { echo "partition missing: $name" >&2; return 1; }
    part_check_magic "$name" "$src" || { echo "image type mismatch: $name" >&2; return 2; }

    psize=$(part_size "$name" 2>/dev/null) || psize=""
    [ -n "$psize" ] || { echo "cannot read partition size: $name" >&2; return 1; }
    isize=$(wc -c < "$src" 2>/dev/null | tr -d '[:space:]') || isize=""
    [ -n "$isize" ] && [ "$isize" -gt 0 ] || { echo "empty image" >&2; return 1; }
    [ "$isize" -le "$psize" ] || { echo "image larger than partition: $name" >&2; return 1; }

    if aer_is_dry_run; then
        aer_plugin_log "PART" "[DRY_RUN 演练] 镜像 $src 魔数与大小校验通过，跳过真实刷入 $name"
        echo "dry_run_ok $name"
        return 0
    fi

    part_snapshot_pending "$name" || { echo "snapshot failed: $name" >&2; return 1; }

    tmp="$PART_BACKUP_DIR/.flash.$$"
    cp -f "$src" "$tmp" || { rm -f "$tmp"; return 1; }
    if [ "$isize" -lt "$psize" ]; then
        truncate -s "$psize" "$tmp" 2>/dev/null || dd if=/dev/zero bs=1 count=0 seek="$psize" of="$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    fi

    want_hash=$(part_sha256 "$tmp") || want_hash=""
    [ -n "$want_hash" ] || { rm -f "$tmp"; return 1; }

    dev=$(part_device "$name") || { rm -f "$tmp"; return 1; }
    aer_write_lock_acquire "$name"
    dd if="$tmp" of="$dev" bs=4M conv=fsync 2>/dev/null
    dd_rc=$?
    rm -f "$tmp"

    if [ "$dd_rc" -ne 0 ]; then
        aer_write_lock_release "$name"
        echo "dd failed: $name" >&2
        return 1
    fi

    got_hash=$(part_sha256 "$dev") || got_hash=""
    aer_write_lock_release "$name"
    if [ "$got_hash" != "$want_hash" ]; then
        echo "verify failed: $name" >&2
        return 1
    fi

    aer_plugin_log "PART" "手动刷入镜像完成并通过校验: $name"
    echo "ok $name"
}

part_pending_clear() {
    rm -f "$(part_pending_list)" 2>/dev/null
    rm -rf "$(part_pending_dir)" 2>/dev/null
}

part_pending_restore() {
    local list pdir ok=0 fail=0 name src dev
    list=$(part_pending_list)
    [ -f "$list" ] || return 1
    pdir=$(part_pending_dir)

    if aer_is_dry_run; then
        aer_plugin_log "PART" "[DRY_RUN 演练] 模拟回滚待恢复分区快照"
        echo "rolled_back=0 failed=0 dry_run=1"
        return 0
    fi

    while IFS= read -r name; do
        [ -n "$name" ] || continue
        src="$pdir/$name.img"
        if [ -s "$src" ]; then
            dev=$(part_device "$name" 2>/dev/null) || { fail=$((fail + 1)); continue; }
            aer_write_lock_acquire "$name"
            if dd if="$src" of="$dev" bs=4M conv=fsync 2>/dev/null; then
                ok=$((ok + 1))
            else
                fail=$((fail + 1))
            fi
            aer_write_lock_release "$name"
        fi
    done < "$list"

    [ "$ok" -gt 0 ] && [ "$fail" -eq 0 ] && part_pending_clear
    printf 'rolled_back=%s failed=%s\n' "$ok" "$fail"
    [ "$ok" -gt 0 ]
}
