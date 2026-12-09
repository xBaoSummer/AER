#!/system/bin/sh
# ==============================================================================
# AER (Android Emergency Rescue) - 安全卸载与清理脚本
# 兼容 Magisk / KernelSU / APatch
# 贴心保护：清理状态与守护进程，但若 /data/adb/aer_data/part_backup 中存有原厂分区镜像备份，
#           自动为您保留镜像文件，避免误删救命底包！
# ==============================================================================

MODID="AER"

MODDIR=""
for base in /data/adb/modules /data/adb/ksu/modules /data/adb/ap/modules /data/adb/ap_modules; do
    if [ -d "$base/$MODID" ]; then
        MODDIR="$base/$MODID"
        break
    fi
done
[ -z "$MODDIR" ] && MODDIR="$(cd "${0%/*}" 2>/dev/null && pwd)"
[ -z "$MODDIR" ] && MODDIR="${0%/*}"

echo "AER 全能应急救砖 卸载中..."

STATE_DIR="$MODDIR/webroot/state"
PERSIST_DIR="/data/adb/aer_data"

# 1. 停止看门狗、完整性守护与音量键监听进程
if [ -f "$MODDIR/common.sh" ]; then
    . "$MODDIR/common.sh" 2>/dev/null || true
    command -v stop_watchdog >/dev/null 2>&1 && stop_watchdog
    command -v stop_integrity_daemon >/dev/null 2>&1 && stop_integrity_daemon
fi

for p in /proc/[0-9]*; do
    wp="${p#/proc/}"
    [ -f "$p/cmdline" ] || continue
    wc_line=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
    case "$wc_line" in
        *"${MODDIR}/watchdog.sh"*|*"${MODDIR}/webroot/arm64-v8a/aer-watchdog"*|*"${MODDIR}/plugins/volume_key/listener.sh"*|*"${MODDIR}/integrity.sh"*)
            kill -9 "$wp" 2>/dev/null || true
            ;;
    esac
done

# 2. 清理模块内状态目录
[ -d "$STATE_DIR" ] && rm -rf "$STATE_DIR" 2>/dev/null

# 3. 清理外部持久化状态（若存在分区备份镜像则贴心保留 part_backup 目录）
if [ -d "$PERSIST_DIR" ]; then
    has_img=0
    for img in "$PERSIST_DIR"/part_backup/*.img; do
        if [ -s "$img" ]; then
            has_img=1
            break
        fi
    done
    if [ "$has_img" -eq 1 ]; then
        for item in "$PERSIST_DIR"/*; do
            [ -e "$item" ] || continue
            [ "${item##*/}" = "part_backup" ] && continue
            rm -rf "$item" 2>/dev/null
        done
        echo "- 已清理运行状态，并为您安全保留了分区镜像备份: $PERSIST_DIR/part_backup"
    else
        rm -rf "$PERSIST_DIR" 2>/dev/null
        echo "- 已彻底清理持久化目录: $PERSIST_DIR"
    fi
fi

rm -rf "/data/local/tmp/$MODID" 2>/dev/null
rm -f "$MODDIR/module.prop.tmp"* 2>/dev/null

echo "AER 已安全卸载完成。"
