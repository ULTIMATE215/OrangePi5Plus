#!/usr/bin/env bash
#
# orangepi-fanctl — PWM fan control utility for Orange Pi 5 Plus (RK3588)
#
# Provides runtime fan speed control via the pwm-fan hwmon interface.
# No device-tree changes needed — works with the mainline kernel's
# built-in pwm-fan node (cooling-levels + thermal trips).
#
# Usage:
#   orangepi-fanctl                       # show current status
#   orangepi-fanctl auto                  # restore kernel thermal control
#   orangepi-fanctl manual <0-255>        # set fixed PWM duty cycle
#   orangepi-fanctl profile <name>        # apply a preset curve
#   orangepi-fanctl daemon                # run as background daemon
#   orangepi-fanctl install               # install systemd service
#   orangepi-fanctl uninstall             # remove systemd service
#
# Profiles:
#   default     — kernel defaults (9-level: 0/32/64/96/128/160/192/224/255)
#   quiet       — silent until 45°C, gentle ramp, max at 70°C
#   balanced    — moderate, starts at 40°C, max at 65°C
#   aggressive  — early start at 30°C, aggressive ramp, max at 55°C
#   max         — 100% fan all the time (255)
#   off         — fan off (0) — NOT recommended, may overheat
#
# The daemon polls temperature every 2s and sets PWM accordingly.
# Manual mode writes directly to hwmon; daemon mode uses sysfs.
#
# Requirements: pwm-fan kernel driver (built-in on mainline rk3588)

set -euo pipefail

# --- Paths ---
PWM_FAN_HWMON="/sys/devices/platform/pwm-fan/hwmon/hwmon0"
PWM="${PWM_FAN_HWMON}/pwm1"
PWM_ENABLE="${PWM_FAN_HWMON}/pwm1_enable"
THERMAL_ZONE="/sys/class/thermal/thermal_zone0"  # package-thermal

# Daemon state
PIDFILE="/run/orangepi-fanctl.pid"
INTERVAL=2  # seconds between temperature checks

# --- Colors (if terminal supports) ---
if [[ -t 1 ]]; then
    C_RED='\033[0;31m'; C_GRN='\033[0;32m'; C_YEL='\033[0;33m'
    C_BLU='\033[0;34m'; C_DIM='\033[2m'; C_RST='\033[0m'
else
    C_RED=''; C_GRN=''; C_YEL=''; C_BLU=''; C_DIM=''; C_RST=''
fi

# --- Helpers ---
pwm_read()  { cat "$PWM" 2>/dev/null || echo "?"; }
pwm_enable_read() { cat "$PWM_ENABLE" 2>/dev/null || echo "?"; }
temp_read() { cat "${THERMAL_ZONE}/temp" 2>/dev/null || echo "?"; }

# Clamp PWM 0-255
clamp_pwm() {
    local val="$1"
    if [[ "$val" -lt 0 ]];   then echo 0
    elif [[ "$val" -gt 255 ]]; then echo 255
    else echo "$val"
    fi
}

# Convert temperature (milli°C) to PWM based on a profile curve.
# Arguments: profile_name  -> echoes PWM value 0-255
profile_to_pwm() {
    local profile="$1"
    local temp_mc temp_c

    temp_mc="$(temp_read)"
    [[ "$temp_mc" == "?" ]] && { echo 128; return; }  # fallback if no sensor
    temp_c=$((temp_mc / 1000))

    case "$profile" in
        default)
            # Kernel default: cooling-levels = <0 32 64 96 128 160 192 224 255>
            # Thermal trips: 30->1, 45->2, 55->3, 55->4, 65->5, 65->6... 
            # Simplified to match the 9-level curve:
            if   (( temp_c >= 65 )); then echo 255
            elif (( temp_c >= 60 )); then echo 224
            elif (( temp_c >= 55 )); then echo 192
            elif (( temp_c >= 50 )); then echo 160
            elif (( temp_c >= 45 )); then echo 128
            elif (( temp_c >= 40 )); then echo 96
            elif (( temp_c >= 35 )); then echo 64
            elif (( temp_c >= 30 )); then echo 32
            else echo 0
            fi
            ;;
        quiet)
            # Silent until 45°C, gentle ramp, max at 70°C
            if   (( temp_c >= 70 )); then echo 255
            elif (( temp_c >= 65 )); then echo 180
            elif (( temp_c >= 60 )); then echo 128
            elif (( temp_c >= 55 )); then echo 80
            elif (( temp_c >= 50 )); then echo 50
            elif (( temp_c >= 45 )); then echo 32
            else echo 0
            fi
            ;;
        balanced)
            # Moderate: starts at 40°C, max at 65°C
            if   (( temp_c >= 65 )); then echo 255
            elif (( temp_c >= 60 )); then echo 200
            elif (( temp_c >= 55 )); then echo 160
            elif (( temp_c >= 50 )); then echo 120
            elif (( temp_c >= 45 )); then echo 80
            elif (( temp_c >= 40 )); then echo 50
            else echo 0
            fi
            ;;
        aggressive)
            # Early start at 30°C, aggressive ramp, max at 55°C
            if   (( temp_c >= 55 )); then echo 255
            elif (( temp_c >= 50 )); then echo 220
            elif (( temp_c >= 45 )); then echo 180
            elif (( temp_c >= 40 )); then echo 140
            elif (( temp_c >= 35 )); then echo 100
            elif (( temp_c >= 30 )); then echo 64
            else echo 32  # never fully off — minimum trickle
            fi
            ;;
        max)    echo 255 ;;
        off)    echo 0   ;;
        *)
            echo "Unknown profile: $profile" >&2
            return 1
            ;;
    esac
}

# --- Commands ---

cmd_status() {
    local pwm en temp_c temp_mc policy
    pwm="$(pwm_read)"
    en="$(pwm_enable_read)"
    temp_mc="$(temp_read)"
    temp_c="$((temp_mc / 1000))"

    case "$en" in
        0) en_str="disabled" ;;
        1) en_str="${C_YEL}manual${C_RST}" ;;
        2) en_str="${C_GRN}auto (thermal)${C_RST}" ;;
        *) en_str="unknown($en)" ;;
    esac

    echo -e "${C_BLU}╔════════════════════════════════════════╗${C_RST}"
    echo -e "${C_BLU}║  Orange Pi 5 Plus — Fan Control Status  ║${C_RST}"
    echo -e "${C_BLU}╚════════════════════════════════════════╝${C_RST}"
    echo -e "  PWM duty:    ${C_GRN}${pwm}${C_RST}/255 ($(( pwm * 100 / 255 ))%)"
    echo -e "  Mode:        ${en_str}"
    echo -e "  Temperature: ${C_YEL}${temp_c}°C${C_RST} (raw: ${temp_mc})"
    echo ""
    echo -e "  ${C_DIM}PWM 0=off, 255=full speed${C_RST}"
    echo -e "  ${C_DIM}Mode 0=disabled, 1=manual, 2=auto(thermal zone)${C_RST}"
    echo ""

    if [[ -f "$PIDFILE" ]]; then
        local pid
        pid="$(cat "$PIDFILE" 2>/dev/null)"
        if kill -0 "${pid:-0}" 2>/dev/null; then
            echo -e "  ${C_GRN}Daemon active${C_RST} (PID ${pid}, profile: $(cat /run/orangepi-fanctl.profile 2>/dev/null || echo 'default'))"
        else
            echo -e "  ${C_DIM}Daemon PID file stale${C_RST}"
        fi
    fi
}

cmd_auto() {
    echo 2 | sudo tee "$PWM_ENABLE" > /dev/null 2>&1 && echo 2 | tee "$PWM_ENABLE" > /dev/null 2>&1 || true
    # Try without sudo first (if running as root or hwmon is writable)
    if ! echo 2 > "$PWM_ENABLE" 2>/dev/null; then
        sudo bash -c "echo 2 > '$PWM_ENABLE'" 2>/dev/null
    fi
    echo -e "${C_GRN}✓ Fan set to auto (kernel thermal control)${C_RST}"
    rm -f "$PIDFILE" /run/orangepi-fanctl.profile 2>/dev/null || true
}

cmd_manual() {
    local pwm_val
    pwm_val="$(clamp_pwm "${1:-128}")"
    # Switch to manual mode first
    if ! echo 1 > "$PWM_ENABLE" 2>/dev/null; then
        sudo bash -c "echo 1 > '$PWM_ENABLE'" 2>/dev/null
    fi
    # Set PWM value
    if ! echo "$pwm_val" > "$PWM" 2>/dev/null; then
        sudo bash -c "echo '$pwm_val' > '$PWM'" 2>/dev/null
    fi
    echo -e "${C_GRN}✓ Fan set to manual: ${pwm_val}/255 ($(( pwm_val * 100 / 255 ))%)${C_RST}"
    rm -f "$PIDFILE" /run/orangepi-fanctl.profile 2>/dev/null || true
}

cmd_profile() {
    local profile="${1:-default}"
    # Validate profile name
    case "$profile" in
        default|quiet|balanced|aggressive|max|off) ;;
        *) echo "Unknown profile: $profile" >&2; echo "Available: default, quiet, balanced, aggressive, max, off" >&2; exit 1 ;;
    esac
    echo "$profile" > /run/orangepi-fanctl.profile 2>/dev/null || sudo tee /run/orangepi-fanctl.profile > /dev/null <<< "$profile"
    # Apply once immediately
    local pwm_val
    pwm_val="$(profile_to_pwm "$profile")"
    if ! echo 1 > "$PWM_ENABLE" 2>/dev/null; then
        sudo bash -c "echo 1 > '$PWM_ENABLE'" 2>/dev/null
    fi
    if ! echo "$pwm_val" > "$PWM" 2>/dev/null; then
        sudo bash -c "echo '$pwm_val' > '$PWM'" 2>/dev/null
    fi
    echo -e "${C_GRN}✓ Profile '${profile}' applied: PWM=${pwm_val}/255${C_RST}"
    echo -e "  ${C_DIM}(Use 'orangepi-fanctl daemon' for continuous monitoring)${C_RST}"
}

cmd_daemon() {
    local profile="${1:-default}"
    case "$profile" in
        default|quiet|balanced|aggressive|max|off) ;;
        *) echo "Unknown profile: $profile" >&2; exit 1 ;;
    esac
    
    # Kill existing daemon
    if [[ -f "$PIDFILE" ]]; then
        local old_pid
        old_pid="$(cat "$PIDFILE" 2>/dev/null)"
        if kill -0 "${old_pid:-0}" 2>/dev/null; then
            kill "$old_pid" 2>/dev/null || true
            echo -e "${C_DIM}Stopped previous daemon (PID ${old_pid})${C_RST}"
            sleep 1
        fi
    fi

    echo "$$" > "$PIDFILE" 2>/dev/null || echo "$$" | sudo tee "$PIDFILE" > /dev/null
    echo "$profile" > /run/orangepi-fanctl.profile 2>/dev/null || sudo tee /run/orangepi-fanctl.profile > /dev/null <<< "$profile"

    trap 'rm -f "$PIDFILE" /run/orangepi-fanctl.profile 2>/dev/null; exit 0' INT TERM EXIT

    echo -e "${C_GRN}Fan daemon started${C_RST} — profile: ${profile}, interval: ${INTERVAL}s"
    echo -e "  ${C_DIM}PID: $$${C_RST}"
    echo -e "  ${C_DIM}Ctrl+C or kill $$ to stop${C_RST}"

    while true; do
        local pwm_val temp_c
        pwm_val="$(profile_to_pwm "$profile")"
        temp_c="$(($(temp_read) / 1000))"

        if ! echo 1 > "$PWM_ENABLE" 2>/dev/null; then
            sudo bash -c "echo 1 > '$PWM_ENABLE'" 2>/dev/null
        fi
        if ! echo "$pwm_val" > "$PWM" 2>/dev/null; then
            sudo bash -c "echo '$pwm_val' > '$PWM'" 2>/dev/null
        fi

        sleep "$INTERVAL"
    done
}

cmd_install() {
    local svc_src="$0"
    if [[ ! -f "$svc_src" ]]; then
        # If invoked via PATH, find the real script
        svc_src="$(command -v orangepi-fanctl 2>/dev/null || echo "$(dirname "$0")/orangepi-fanctl")"
    fi

    echo "Installing orangepi-fanctl systemd service..."

    # Install the script itself
    local script_dest="/usr/local/bin/orangepi-fanctl"
    sudo install -m 0755 "$svc_src" "$script_dest"

    # Install systemd service
    sudo tee /etc/systemd/system/orangepi-fanctl.service > /dev/null <<'UNIT'
[Unit]
Description=Orange Pi 5 Plus Fan Control Daemon
After=multi-user.target
ConditionPathExists=/sys/devices/platform/pwm-fan/hwmon/hwmon0/pwm1

[Service]
Type=simple
ExecStart=/usr/local/bin/orangepi-fanctl daemon balanced
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

    # systemd overlay to pass the profile name
    sudo mkdir -p /etc/systemd/system/orangepi-fanctl.service.d
    sudo tee /etc/systemd/system/orangepi-fanctl.service.d/profile.conf > /dev/null <<'OVERRIDE'
# Change "balanced" to any profile: default, quiet, balanced, aggressive, max, off
# To override, edit ExecStart below:
# [Service]
# ExecStart=
# ExecStart=/usr/local/bin/orangepi-fanctl daemon aggressive
OVERRIDE

    sudo systemctl daemon-reload
    sudo systemctl enable --now orangepi-fanctl.service

    echo -e "${C_GRN}✓ Installed and started.${C_RST}"
    echo -e "  Service: ${C_BLU}orangepi-fanctl.service${C_RST} (profile: balanced)"
    echo -e "  CLI:     ${C_BLU}orangepi-fanctl status${C_RST}"
    echo ""
    echo -e "  ${C_DIM}To change profile:${C_RST}"
    echo -e "  ${C_DIM}  sudo systemctl edit orangepi-fanctl.service${C_RST}"
    echo -e "  ${C_DIM}  → set ExecStart=/usr/local/bin/orangepi-fanctl daemon <profile>${C_RST}"
    echo -e "  ${C_DIM}  sudo systemctl restart orangepi-fanctl.service${C_RST}"
}

cmd_uninstall() {
    echo "Removing orangepi-fanctl..."
    sudo systemctl disable --now orangepi-fanctl.service 2>/dev/null || true
    sudo rm -f /etc/systemd/system/orangepi-fanctl.service
    sudo rm -rf /etc/systemd/system/orangepi-fanctl.service.d
    sudo rm -f /usr/local/bin/orangepi-fanctl
    sudo systemctl daemon-reload
    rm -f "$PIDFILE" /run/orangepi-fanctl.profile 2>/dev/null || true
    # Restore auto mode
    echo 2 > "$PWM_ENABLE" 2>/dev/null || sudo bash -c "echo 2 > '$PWM_ENABLE'" 2>/dev/null || true
    echo -e "${C_GRN}✓ Uninstalled. Fan restored to kernel auto mode.${C_RST}"
}

cmd_help() {
    cat <<'HELP'
orangepi-fanctl — PWM fan control for Orange Pi 5 Plus (RK3588)

Usage:
  orangepi-fanctl                       Show current status
  orangepi-fanctl auto                  Restore kernel thermal auto-control
  orangepi-fanctl manual <0-255>        Set fixed PWM duty cycle
  orangepi-fanctl profile <name>        Apply a preset curve (one-shot)
  orangepi-fanctl daemon [profile]      Run as background daemon (continuous)
  orangepi-fanctl install               Install systemd service (balanced)
  orangepi-fanctl uninstall             Remove service + restore auto

Profiles:
  default     Kernel defaults (0/32/64/96/128/160/192/224/255)
  quiet       Silent until 45°C, gentle ramp, max at 70°C
  balanced    Starts at 40°C, max at 65°C  ← recommended
  aggressive  Starts at 30°C, aggressive ramp, max at 55°C
  max         100% fan (255)
  off         Fan off (0) — NOT recommended

Examples:
  orangepi-fanctl                        # check status
  orangepi-fanctl manual 128             # 50% fan
  orangepi-fanctl profile quiet          # apply quiet curve once
  sudo orangepi-fanctl daemon balanced   # run daemon with balanced curve
  sudo orangepi-fanctl install           # install as system service

Files:
  /sys/devices/platform/pwm-fan/hwmon/hwmon0/pwm1         PWM duty (0-255)
  /sys/devices/platform/pwm-fan/hwmon/hwmon0/pwm1_enable   0=off 1=manual 2=auto
  /sys/class/thermal/thermal_zone0/temp                    Temperature (milli°C)
  /run/orangepi-fanctl.pid                                 Daemon PID
  /run/orangepi-fanctl.profile                             Active profile name
HELP
}

# --- Main ---

main() {
    local cmd="${1:-status}"
    shift || true
    case "$cmd" in
        status)   cmd_status "$@" ;;
        auto)     cmd_auto "$@" ;;
        manual)   cmd_manual "$@" ;;
        profile)  cmd_profile "$@" ;;
        daemon)   cmd_daemon "$@" ;;
        install)  cmd_install "$@" ;;
        uninstall) cmd_uninstall "$@" ;;
        -h|--help|help) cmd_help ;;
        *)
            echo "Unknown command: $cmd" >&2
            echo "Run 'orangepi-fanctl help' for usage." >&2
            exit 1
            ;;
    esac
}

main "$@"
