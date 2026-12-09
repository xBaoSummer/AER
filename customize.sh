#!/system/bin/sh
# ==============================================================================
# AER (Android Emergency Rescue) v1.1.1 - 安装与升级配置脚本
# 仓库: https://github.com/xBaoSummer/AER
# 兼容: Magisk 20.4+ / KernelSU / SukiSU Ultra / APatch / Aster (mmrs)
# ==============================================================================

MODID="AER"
AER_VERSION="v1.1.1"
AER_VERSION_CODE=10101

# 关键修复：Magisk / KernelSU / APatch / Aster 是通过 `. customize.sh` source 执行本脚本，
# 此时 $MODPATH 已由安装器预设，而 $0 是 "sh"！绝不可用 ${0%/*} 覆盖已有的 $MODPATH！
if [ -z "${MODPATH:-}" ] || [ ! -d "$MODPATH" ]; then
    MODPATH="$(cd "${0%/*}" 2>/dev/null && pwd)"
fi

if ! command -v ui_print >/dev/null 2>&1; then
    ui_print() { echo "$1"; }
fi

if ! command -v set_perm >/dev/null 2>&1; then
    set_perm() {
        local target="$1" owner="$2" group="$3" perm="$4"
        [ -e "$target" ] || return 0
        chown "${owner}:${group}" "$target" 2>/dev/null || true
        chmod "$perm" "$target" 2>/dev/null || true
    }
fi

ui_print "============================================"
ui_print "  AER (Android Emergency Rescue) $AER_VERSION"
ui_print "  四级全能应急救砖守护系统"
ui_print "  https://github.com/xBaoSummer/AER"
ui_print "============================================"

# === 1. 系统 SDK 版本检查 ===
API=$(getprop ro.build.version.sdk 2>/dev/null)
case "$API" in ''|*[!0-9]*) API=0 ;; esac
if [ "$API" -lt 28 ]; then
    ui_print "! 需要 Android 9.0 (API 28) 或更高版本（当前: ${API:-未知}）"
    exit 1
fi
MODEL=$(getprop ro.product.model 2>/dev/null | tr -cd 'A-Za-z0-9 ._-')
ui_print "- 设备型号: ${MODEL:-Unknown} (SDK $API)"

# === 2. Root 管理器环境识别 ===
MANAGER="magisk"
if [ -d "/data/adb/ksu" ]; then
    if pm list packages 2>/dev/null | grep -qi "sukisu"; then
        MANAGER="sukisuultra"
    else
        MANAGER="kernelsu"
    fi
elif [ -d "/data/adb/ap" ]; then
    if pm list packages 2>/dev/null | grep -qi "me.yuki.aster"; then MANAGER="aster (apatch)"; else MANAGER="apatch"; fi
fi
ui_print "- Root 管理器: $MANAGER"

# === 3. 自动检测并禁用旧版冲突救砖模块（杜绝双看门狗互搏）===
LEGACY_WHITELIST_CANDIDATES=""
for _mbase in /data/adb/modules /data/adb/ksu/modules /data/adb/ap/modules /data/adb/ap_modules; do
    [ -d "$_mbase" ] || continue
    for _legacy_id in RescueX Automatic_brick_rescue; do
        _ldir="$_mbase/$_legacy_id"
        [ -d "$_ldir" ] || continue
        if [ ! -f "$_ldir/disable" ] && [ ! -f "$_ldir/remove" ]; then
            : > "$_ldir/disable" 2>/dev/null || true
            ui_print "! 检测到旧救砖模块 [$_legacy_id]，已自动禁用以防冲突"
        fi
        [ -f "$_ldir/webroot/state/whitelist.conf" ] && LEGACY_WHITELIST_CANDIDATES="$LEGACY_WHITELIST_CANDIDATES $_ldir/webroot/state/whitelist.conf"
        [ -f "$_ldir/白名单.conf" ] && LEGACY_WHITELIST_CANDIDATES="$LEGACY_WHITELIST_CANDIDATES $_ldir/白名单.conf"
    done
done
unset _mbase _legacy_id _ldir

# === 4. 初始化状态目录与外部持久化目录 ===
PERSIST_DIR="/data/adb/aer_data"
STATE_DIR="$MODPATH/webroot/state"
SNAPSHOT_DIR="$STATE_DIR/snapshots"
PATCH_BACKUP_DIR="$STATE_DIR/patch_backup"
mkdir -p "$PERSIST_DIR" "$STATE_DIR" "$SNAPSHOT_DIR" "$PATCH_BACKUP_DIR" 2>/dev/null

rm -f "$PERSIST_DIR/webui_install_preference" 2>/dev/null
ui_print "- WebUI 控制台: MIUIX 亮暗自适应界面已内置启用"

# === 5. 查找已有 AER 安装以保留配置与统计 ===
OLD_STATE_DIR=""
for _old_base in /data/adb/modules /data/adb/ksu/modules /data/adb/ap/modules /data/adb/ap_modules; do
    if [ -d "$_old_base/$MODID/webroot/state" ] && [ "$_old_base/$MODID" != "$MODPATH" ]; then
        OLD_STATE_DIR="$_old_base/$MODID/webroot/state"
        break
    fi
done
unset _old_base

# 停止可能正在运行的旧完整性守护，避免升级期间哈希半更新目录
for _pf in "$OLD_STATE_DIR/integrity_pid" "$PERSIST_DIR/integrity_pid"; do
    [ -f "$_pf" ] || continue
    _pid=$(cat "$_pf" 2>/dev/null)
    case "$_pid" in ''|*[!0-9]*) continue ;; esac
    if tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -q "integrity.sh"; then
        kill "$_pid" 2>/dev/null || true
    fi
done
unset _pf _pid

printf 'VERSION_CODE=%s\n' "$AER_VERSION_CODE" > "$PERSIST_DIR/integrity_upgrade_pending" 2>/dev/null
chmod 0600 "$PERSIST_DIR/integrity_upgrade_pending" 2>/dev/null

# === 6. 建立跨厂商系统 OTA 构建基线 ===
OTA_BASELINE_FILE="$PERSIST_DIR/ota_build_baseline"
OTA_DETECTION_STATUS_FILE="$STATE_DIR/ota_detection_status"
export PERSIST_DIR OTA_BASELINE_FILE OTA_DETECTION_STATUS_FILE
if [ -f "$MODPATH/core/ota-detection.sh" ]; then
    . "$MODPATH/core/ota-detection.sh"
    if ota_initialize_baseline_if_missing; then
        ui_print "- 系统 OTA 构建基线: 已就绪"
    else
        ui_print "- 系统 OTA 构建基线: 将在首次成功启动后建立"
    fi
fi

# === 7. 配置、白名单与统计恢复/初始化 ===
CONFIG_PRESERVED=false
WHITELIST_PRESERVED=false
IS_UPGRADE=false

if [ -n "$OLD_STATE_DIR" ]; then
    IS_UPGRADE=true
    for _f in config.conf whitelist.conf boot_status boot_history boot_duration_history rescue.log patch_fail_count patch_update_flag auto_snapshot_session rescue_audit.log onboarding_ack good_modules.list rescue_level frozen_packages.list frozen_snapshot.list freeze_changes.log; do
        [ -f "$OLD_STATE_DIR/$_f" ] && cp -f "$OLD_STATE_DIR/$_f" "$STATE_DIR/$_f" 2>/dev/null
    done
    [ -f "$STATE_DIR/config.conf" ] && CONFIG_PRESERVED=true
    [ -f "$STATE_DIR/whitelist.conf" ] && WHITELIST_PRESERVED=true
elif [ -f "$PERSIST_DIR/config.conf" ]; then
    IS_UPGRADE=true
    for _f in config.conf whitelist.conf boot_status boot_history boot_duration_history patch_fail_count patch_update_flag auto_snapshot_session rescue_audit.log onboarding_ack good_modules.list rescue_level frozen_packages.list frozen_snapshot.list freeze_changes.log; do
        [ -f "$PERSIST_DIR/$_f" ] && cp -f "$PERSIST_DIR/$_f" "$STATE_DIR/$_f" 2>/dev/null
    done
    [ -f "$STATE_DIR/config.conf" ] && CONFIG_PRESERVED=true
    [ -f "$STATE_DIR/whitelist.conf" ] && WHITELIST_PRESERVED=true
fi
unset _f

if [ -d "$PERSIST_DIR/snapshots" ]; then
    for _snap in "$PERSIST_DIR/snapshots"/snap-*.txt "$PERSIST_DIR/snapshots"/auto-snap-*.txt; do
        [ -f "$_snap" ] && cp -f "$_snap" "$SNAPSHOT_DIR/" 2>/dev/null
    done
    unset _snap
fi

if [ "$CONFIG_PRESERVED" != "true" ]; then
    cat > "$STATE_DIR/config.conf" << 'CONF'
REBOOT_THRESHOLD=3
BOOT_TIMEOUT_SEC=90
OTA_TIMEOUT_SEC=900
ENABLED=true
LOG_ENABLED=true
DRY_RUN=true
PROGRESSIVE_RESCUE=true
AUTO_REENABLE=false
USER_REBOOT_GRACE_SEC=30
PATCH_UPDATE_TIMEOUT_SEC=180
PATCH_FAIL_THRESHOLD=2
PATCH_AUTO_ROLLBACK=true
WATCHDOG_POLL_INTERVAL_SEC=2
WATCHDOG_ENGINE=shell
INTEGRITY_CHECK_ENABLED=true
INTEGRITY_INTERVAL_MIN_SEC=60
VOLUME_RESCUE_ENABLED=true
VOLUME_TRIGGER_COUNT=2
SEPOLICY_INJECT_MODE=AUTO
UNFREEZE_APPS_ON_RESCUE=true
PART_RESCUE_ENABLED=false
IMAGE_RESCUE_PARTS=vendor_boot
AUTO_BACKUP_ON_OTA=true
CONF
    ui_print "- 默认配置已生成（首次默认开启 DRY_RUN 安全演练模式）"
else
    while IFS='|' read -r _k _v; do
        [ -n "$_k" ] || continue
        grep -q "^${_k}=" "$STATE_DIR/config.conf" 2>/dev/null || printf '%s=%s\n' "$_k" "$_v" >> "$STATE_DIR/config.conf"
    done << 'DEFAULTS'
PATCH_UPDATE_TIMEOUT_SEC|180
PATCH_FAIL_THRESHOLD|2
PATCH_AUTO_ROLLBACK|true
WATCHDOG_POLL_INTERVAL_SEC|2
WATCHDOG_ENGINE|shell
INTEGRITY_CHECK_ENABLED|true
INTEGRITY_INTERVAL_MIN_SEC|60
VOLUME_RESCUE_ENABLED|true
VOLUME_TRIGGER_COUNT|2
SEPOLICY_INJECT_MODE|AUTO
UNFREEZE_APPS_ON_RESCUE|true
PART_RESCUE_ENABLED|false
IMAGE_RESCUE_PARTS|vendor_boot
AUTO_BACKUP_ON_OTA|true
DEFAULTS
    unset _k _v
    ui_print "- 已保留现有用户配置并同步最新字段"
fi

if [ "$WHITELIST_PRESERVED" != "true" ]; then
    cat > "$STATE_DIR/whitelist.conf" << 'WL'
# AER 模块白名单（救砖时保留的模块 ID，每行一个，# 开头为注释）
WL
    for _lwl in $LEGACY_WHITELIST_CANDIDATES; do
        [ -f "$_lwl" ] || continue
        grep -E '^[A-Za-z0-9._-]+$' "$_lwl" 2>/dev/null | while IFS= read -r _wid; do
            [ -n "$_wid" ] || continue
            case "$_wid" in AER|RescueX|Automatic_brick_rescue) continue ;; esac
            grep -qxF "$_wid" "$STATE_DIR/whitelist.conf" 2>/dev/null || echo "$_wid" >> "$STATE_DIR/whitelist.conf"
        done
    done
    unset _lwl _wid
    ui_print "- 模块白名单已初始化"
else
    ui_print "- 已保留现有模块白名单"
fi

if [ ! -f "$STATE_DIR/boot_status" ]; then
    cat > "$STATE_DIR/boot_status" << 'STATUS'
BOOT_START=0
BOOT_END=0
SERVICE_STARTED=0
FAIL_COUNT=0
LAST_BOOT_RESULT=INIT
OTA_DETECTED=false
RESCUE_COUNT=0
LAST_RESCUE_TIME=0
BOOT_DURATION=0
UPTIME_START=0
UPTIME_END=0
PATCH_DETECTED=false
STATUS
fi

[ -f "$STATE_DIR/boot_history" ] || : > "$STATE_DIR/boot_history"
[ -f "$STATE_DIR/rescue.log" ] || : > "$STATE_DIR/rescue.log"
rm -f "$STATE_DIR/integrity.manifest" "$STATE_DIR/integrity_status" "$STATE_DIR/integrity_pid" "$PERSIST_DIR/integrity.manifest" 2>/dev/null

# 同步至持久化目录
for _f in config.conf whitelist.conf boot_status boot_history boot_duration_history patch_fail_count patch_update_flag rescue_audit.log onboarding_ack good_modules.list rescue_level; do
    [ -f "$STATE_DIR/$_f" ] && cp -f "$STATE_DIR/$_f" "$PERSIST_DIR/$_f" 2>/dev/null
done
unset _f

# 无损导入旧分区镜像备份
if [ -f "$MODPATH/plugins/part_rescue/part_backup.sh" ]; then
    (
        MODDIR="$MODPATH"
        AER_PERSIST_DIR="$PERSIST_DIR"
        . "$MODPATH/plugins/part_rescue/part_backup.sh"
        aer_migrate_legacy_backups
    ) 2>/dev/null
    ui_print "- 分区备份仓库: $PERSIST_DIR/part_backup"
fi

# === 8. 最小权限原则授权（全部校验真实存在的 AER 路径，绝无悬空报错）===
set_perm "$MODPATH" 0 0 0755
for _rsh in action.sh common.sh customize.sh integrity.sh post-fs-data.sh service.sh uninstall.sh watchdog.sh; do
    [ -f "$MODPATH/$_rsh" ] && set_perm "$MODPATH/$_rsh" 0 0 0700
done
for _dir in "$MODPATH/core" "$MODPATH/plugins" "$MODPATH/plugins/volume_key" "$MODPATH/plugins/app_unfreeze" "$MODPATH/plugins/app_unfreeze/freeze_adapters" "$MODPATH/plugins/part_rescue" "$MODPATH/native" "$MODPATH/webroot" "$MODPATH/webroot/arm64-v8a" "$MODPATH/webroot/assets"; do
    [ -d "$_dir" ] && set_perm "$_dir" 0 0 0755
done
for _psh in "$MODPATH"/core/*.sh "$MODPATH"/plugins/*/*.sh "$MODPATH"/plugins/*/*/*.sh "$MODPATH"/native/*.sh; do
    [ -f "$_psh" ] && set_perm "$_psh" 0 0 0700
done
for _doc in module.prop LICENSE README.md CHANGELOG.md ARCHITECTURE.md; do
    [ -f "$MODPATH/$_doc" ] && set_perm "$MODPATH/$_doc" 0 0 0644
done
for _web in index.html script.js style.css workspace-v2.css; do
    [ -f "$MODPATH/webroot/$_web" ] && set_perm "$MODPATH/webroot/$_web" 0 0 0644
done
if [ -f "$MODPATH/webroot/arm64-v8a/aer-watchdog" ]; then
    set_perm "$MODPATH/webroot/arm64-v8a/aer-watchdog" 0 0 0755
    chmod 0755 "$MODPATH/webroot/arm64-v8a/aer-watchdog" 2>/dev/null || true
fi
set_perm "$STATE_DIR" 0 0 0700
set_perm "$SNAPSHOT_DIR" 0 0 0700
set_perm "$PATCH_BACKUP_DIR" 0 0 0700
set_perm "$PERSIST_DIR" 0 0 0700
for _sf in config.conf whitelist.conf boot_status boot_history boot_duration_history rescue.log onboarding_ack; do
    [ -f "$STATE_DIR/$_sf" ] && set_perm "$STATE_DIR/$_sf" 0 0 0600
done
unset _rsh _dir _psh _doc _web _sf

ui_print "- 权限配置完成"
ui_print ""
ui_print "  AER v1.1.1 默认安全策略："
ui_print "  · 四级渐进救援: 已启用（嫌疑隔离→全模块+解冻→分区回滚→熔断）"
ui_print "  · 音量键主动救砖: 已启用（开机动画连按 2 次音量键）"
ui_print "  · DRY_RUN 演练模式: 开启（首次进 WebUI 确认正常后可关闭）"
ui_print "  · 持久化数据目录: /data/adb/aer_data"
ui_print ""
ui_print "  安装完成，请重启设备生效！"
ui_print "============================================"
