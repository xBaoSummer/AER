#!/system/bin/sh
# ==============================================================================
# AER 插件 1：开机动画阶段音量键主动救砖监听器
# 文件位置: plugins/volume_key/listener.sh
# 源自: 神仙自动救砖 v6 (Automatic_brick_rescue.sh) 音量键流式捕获与 SELinux 自适应逻辑
# 改进与解耦:
#   1. 完全去除旧模块名硬编码，统一接入 core/aer_env.sh
#   2. 原子目录锁 + PID 存活校验，杜绝重复实例导致按一次触发两次
#   3. 常驻 mkfifo + getevent -ql 无缝流式监听，单次按键绝不漏捕
#   4. 支持 SEPOLICY_INJECT_MODE = AUTO | ALWAYS | OFF 跨管理器动态注入权限
#   5. 触发后回调 AER 中枢入口 (action.sh --trigger-rescue volume_key)，不越权直接重启
# ==============================================================================

if ! command -v aer_init_paths >/dev/null 2>&1; then
    _env_file="${MODDIR:-${0%/*}/../..}/core/aer_env.sh"
    [ -f "$_env_file" ] && . "$_env_file"
    unset _env_file
fi
aer_init_paths

aer_vibrate() {
    local duration="${1:-120}"
    (
        trap 'command -v cmd >/dev/null 2>&1 && cmd vibrator_manager cancel >/dev/null 2>&1' EXIT INT TERM
        local done=1
        if command -v cmd >/dev/null 2>&1; then
            if cmd vibrator_manager synced oneshot "$duration" >/dev/null 2>&1; then
                done=0
            elif cmd vibrator vibrate "$duration" >/dev/null 2>&1; then
                done=0
            fi
        fi
        if [ "$done" -ne 0 ]; then
            local sys_vib
            for sys_vib in \
                /sys/class/timed_output/vibrator/enable \
                /sys/devices/virtual/timed_output/vibrator/enable
            do
                if [ -w "$sys_vib" ]; then
                    echo "$duration" > "$sys_vib" 2>/dev/null && done=0
                    sleep 0.2 2>/dev/null || sleep 1
                    echo 0 > "$sys_vib" 2>/dev/null
                    break
                fi
            done
        fi
    ) &
}

_vol_acquire_lock() {
    local lock_dir="$1"
    local pid_file="$lock_dir/pid"
    local old_pid=""
    local attempts=0

    mkdir -p "${lock_dir%/*}" 2>/dev/null
    while [ "$attempts" -lt 5 ]; do
        if mkdir "$lock_dir" 2>/dev/null; then
            echo "$$" > "$pid_file"
            return 0
        fi
        sleep 0.2 2>/dev/null || sleep 1
        if [ -f "$pid_file" ]; then
            old_pid=$(cat "$pid_file" 2>/dev/null)
            if printf '%s' "$old_pid" | grep -qE '^[0-9]+$' && kill -0 "$old_pid" 2>/dev/null; then
                return 1
            fi
        else
            attempts=$((attempts + 1))
            continue
        fi
        rm -rf "$lock_dir" 2>/dev/null
        if mkdir "$lock_dir" 2>/dev/null; then
            echo "$$" > "$pid_file"
            return 0
        fi
        attempts=$((attempts + 1))
    done
    return 1
}

_vol_selinux_domain() {
    local ctx dom
    if command -v id >/dev/null 2>&1; then
        ctx=$(id -Z 2>/dev/null | tr -d '\r')
        if [ -n "$ctx" ]; then
            dom=$(printf '%s' "$ctx" | awk -F: 'NF >= 3 {print $3; exit}')
            [ -n "$dom" ] && { printf '%s\n' "$dom"; return 0; }
        fi
    fi
    return 1
}

_vol_find_policy_bin() {
    if command -v magiskpolicy >/dev/null 2>&1; then
        command -v magiskpolicy
    elif [ -x "/data/adb/magisk/magiskpolicy" ]; then
        echo "/data/adb/magisk/magiskpolicy"
    elif [ -x "/data/adb/ksu/bin/magiskpolicy" ]; then
        echo "/data/adb/ksu/bin/magiskpolicy"
    elif [ -x "/data/adb/ap/bin/magiskpolicy" ]; then
        echo "/data/adb/ap/bin/magiskpolicy"
    fi
}

_vol_inject_input_policy() {
    local bin="$1"
    local dom="$2"
    [ -n "$bin" ] && [ -n "$dom" ] || return 1
    "$bin" --live "allow $dom input_device dir search" >/dev/null 2>&1 || return 1
    "$bin" --live "allow $dom input_device chr_file { read open ioctl getattr }" >/dev/null 2>&1 || return 1
    return 0
}

_vol_load_config() {
    VOLUME_RESCUE_ENABLED="${VOLUME_RESCUE_ENABLED:-true}"
    VOLUME_TRIGGER_COUNT="${VOLUME_TRIGGER_COUNT:-2}"
    SEPOLICY_INJECT_MODE="${SEPOLICY_INJECT_MODE:-AUTO}"

    if [ -f "$CONF_FILE" ]; then
        local k v
        while IFS='=' read -r k v; do
            case "$k" in
                ENABLED)
                    if [ "$(aer_bool "$v")" != "true" ]; then
                        VOLUME_RESCUE_ENABLED="false"
                    fi
                    ;;
                VOLUME_RESCUE_ENABLED) VOLUME_RESCUE_ENABLED="$(aer_bool "$v")" ;;
                VOLUME_TRIGGER_COUNT) VOLUME_TRIGGER_COUNT="$v" ;;
                SEPOLICY_INJECT_MODE) SEPOLICY_INJECT_MODE=$(printf '%s' "$v" | tr '[:lower:]' '[:upper:]') ;;
            esac
        done < "$CONF_FILE"
    fi

    case "$VOLUME_TRIGGER_COUNT" in
        ''|*[!0-9]*) VOLUME_TRIGGER_COUNT=2 ;;
    esac
    [ "$VOLUME_TRIGGER_COUNT" -lt 1 ] && VOLUME_TRIGGER_COUNT=1
    [ "$VOLUME_TRIGGER_COUNT" -gt 10 ] && VOLUME_TRIGGER_COUNT=10

    case "$SEPOLICY_INJECT_MODE" in
        AUTO|ALWAYS|OFF) ;;
        *) SEPOLICY_INJECT_MODE="AUTO" ;;
    esac
}

aer_volume_listener_run() {
    _vol_load_config

    if [ "$(aer_bool "$VOLUME_RESCUE_ENABLED")" != "true" ]; then
        aer_plugin_log "VOL" "音量键主动救砖未启用，跳过监听"
        return 0
    fi

    if [ -f "$STATE_DIR/meltdown.lock" ] || [ -f "$PERSIST_DIR/meltdown.lock" ]; then
        aer_plugin_log "VOL" "检测到第 4 级熔断锁 (meltdown.lock)，停止自动音量键监听"
        return 0
    fi

    if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
        aer_plugin_log "VOL" "系统已完成启动，无需运行开机动画音量键监听"
        return 0
    fi

    local lock_dir="$WRITE_LOCK_DIR/volume_key_listener.lock"
    if ! _vol_acquire_lock "$lock_dir"; then
        aer_plugin_log "VOL" "音量键监听实例已在运行，跳过重复拉起"
        return 0
    fi

    if ! command -v getevent >/dev/null 2>&1; then
        aer_plugin_log "VOL" "错误：系统缺少 getevent 命令，音量键监听不可用"
        rm -rf "$lock_dir" 2>/dev/null
        return 1
    fi

    local selinux_enforcing=0
    if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
        selinux_enforcing=1
    fi

    local policy_bin current_domain policy_attempted=false
    policy_bin=$(_vol_find_policy_bin)
    current_domain=$(_vol_selinux_domain)

    if [ "$SEPOLICY_INJECT_MODE" = "ALWAYS" ]; then
        policy_attempted=true
        if _vol_inject_input_policy "$policy_bin" "$current_domain"; then
            aer_plugin_log "VOL" "已按 ALWAYS 策略注入 input_device 读取权限 ($current_domain)"
        elif [ "$selinux_enforcing" = "1" ]; then
            aer_plugin_log "VOL" "警告：ALWAYS 策略注入 input_device 权限失败"
        fi
    fi

    mkdir -p "$STATE_DIR" 2>/dev/null
    local fifo="$STATE_DIR/.vol_evt_fifo.$$"
    local err_file="$STATE_DIR/.vol_evt_err.$$"
    local stop_flag="$STATE_DIR/.vol_stop.$$"
    trap 'rm -f "$fifo" "$err_file" "$stop_flag" 2>/dev/null; rm -rf "$lock_dir" 2>/dev/null' EXIT INT TERM

    aer_plugin_log "VOL" "开机动画音量键监听已启动（需按 ${VOLUME_TRIGGER_COUNT} 次任意音量键触发救援）"

    local count=0 attempt=0 ge_pid="" wd_pid="" event_line=""
    while [ "$attempt" -lt 3 ] && [ "$count" -lt "$VOLUME_TRIGGER_COUNT" ]; do
        attempt=$((attempt + 1))
        [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && break

        rm -f "$fifo" "$err_file" "$stop_flag" 2>/dev/null
        if ! mkfifo "$fifo" 2>/dev/null; then
            aer_plugin_log "VOL" "错误：无法创建 mkfifo 命名管道，音量键监听退出"
            return 1
        fi

        getevent -ql > "$fifo" 2> "$err_file" &
        ge_pid=$!

        (
            while [ ! -f "$stop_flag" ]; do
                if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
                    kill "$ge_pid" 2>/dev/null
                    exit 0
                fi
                sleep 1
            done
        ) &
        wd_pid=$!

        while [ "$count" -lt "$VOLUME_TRIGGER_COUNT" ] && IFS= read -r event_line; do
            case "$event_line" in
                *KEY_VOLUME*DOWN*)
                    count=$((count + 1))
                    aer_plugin_log "VOL" "捕获音量键按下 (${count}/${VOLUME_TRIGGER_COUNT})"
                    aer_vibrate 80
                    ;;
            esac
        done < "$fifo"

        : > "$stop_flag"
        kill "$wd_pid" 2>/dev/null
        kill "$ge_pid" 2>/dev/null
        rm -f "$fifo" 2>/dev/null

        [ "$count" -ge "$VOLUME_TRIGGER_COUNT" ] && break
        [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && break

        if [ "$SEPOLICY_INJECT_MODE" = "AUTO" ] && [ "$policy_attempted" != "true" ] && [ -s "$err_file" ]; then
            policy_attempted=true
            if _vol_inject_input_policy "$policy_bin" "$current_domain"; then
                aer_plugin_log "VOL" "检测到 getevent 受限，已按 AUTO 策略自动注入 input_device 权限并重试"
            elif [ "$selinux_enforcing" = "1" ]; then
                aer_plugin_log "VOL" "警告：getevent 访问受限且无法注入 SELinux 规则"
            fi
        fi
        sleep 0.3 2>/dev/null || sleep 1
    done

    rm -f "$fifo" "$err_file" "$stop_flag" 2>/dev/null

    if [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
        aer_plugin_log "VOL" "系统已正常进入桌面，音量键监听器安全退出"
        return 0
    fi

    if [ "$count" -lt "$VOLUME_TRIGGER_COUNT" ]; then
        aer_plugin_log "VOL" "音量键监听结束（计数 ${count}/${VOLUME_TRIGGER_COUNT}），未达触发阈值"
        return 0
    fi

    aer_plugin_log "VOL" "音量键达到触发阈值 (${count}/${VOLUME_TRIGGER_COUNT})！立即通知 AER 大脑执行主动救援"
    aer_vibrate 800

    # 回调中枢触发接口（解耦设计：第3步在 action.sh / watchdog.sh 实现统一四级救援调度）
    if [ -n "${AER_VOLUME_TRIGGER_CMD:-}" ]; then
        /system/bin/sh -c "$AER_VOLUME_TRIGGER_CMD"
    elif [ -f "$MODDIR/watchdog.sh" ]; then
        MODDIR="$MODDIR" /system/bin/sh "$MODDIR/watchdog.sh" --trigger volume_key
    elif [ -f "$MODDIR/action.sh" ]; then
        MODDIR="$MODDIR" /system/bin/sh "$MODDIR/action.sh" --cli rescue trigger volume_key
    else
        aer_plugin_log "VOL" "提示：中枢调度脚本尚未就绪（将在第3步接入）"
    fi
    return 0
}

case "${1:-}" in
    --start|start)
        aer_volume_listener_run
        ;;
    --info|info)
        _vol_load_config
        printf 'enabled=%s\ntrigger_count=%s\nsepolicy_mode=%s\ngetevent=%s\npolicy_bin=%s\n' \
            "$VOLUME_RESCUE_ENABLED" \
            "$VOLUME_TRIGGER_COUNT" \
            "$SEPOLICY_INJECT_MODE" \
            "$(command -v getevent 2>/dev/null || echo missing)" \
            "$(_vol_find_policy_bin)"
        ;;
esac
