#!/system/bin/sh
# AER 根目录共享库桥接入口（保持对 WebUI / CLI `. "$MODDIR/common.sh"` 100% 兼容）
if [ -z "${MODDIR:-}" ] || [ ! -f "${MODDIR}/core/common.sh" ]; then
    MODDIR="$(cd "${0%/*}" 2>/dev/null && pwd)"
fi
if [ -z "${MODDIR:-}" ] || [ ! -f "${MODDIR}/core/common.sh" ]; then
    for _d in /data/adb/modules/AER /data/adb/ksu/modules/AER /data/adb/ap/modules/AER /data/adb/ap_modules/AER; do
        if [ -f "$_d/core/common.sh" ]; then MODDIR="$_d"; break; fi
    done
    unset _d
fi
. "$MODDIR/core/common.sh"
