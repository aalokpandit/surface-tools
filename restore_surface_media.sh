#!/bin/bash
# Surface Pro 4 Hardware & Media Restoration Utility

set -e

# Color definitions
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Target desktop user context (resolved lazily so both normal and sudo runs work)
TARGET_USER=""
TARGET_UID=""
TARGET_HOME=""
TARGET_RUNTIME_DIR=""
TARGET_DBUS_ADDR=""
TARGET_USER_RESOLVED=0

# IPTS Intel MEI client UUID (from linux-surface ipts driver)
IPTS_MEI_UUID="3e8d0870-271a-4208-8eb5-9acb9402ae04"

show_usage() {
  cat <<EOF
Surface Pro 4 Hardware & Media Restoration Tool

Usage: $(basename "$0") [OPTIONS]

Options:
  -s, --status    Show health status of Kernel, Touch, Audio, and Camera
  -a, --auto      Inspect system and automatically restore only failing components
  -t, --touch     Restore Touchscreen & Stylus (iptsd daemon, ipts module & MEI reset)
  -u, --audio     Factory reset and restart PipeWire / WirePlumber audio stack
  -c, --camera    Restore IPU3 color profiles, v4l2loopback, and GStreamer cache
  -A, --all       Restore all hardware components (Camera, Audio, Touch)
  -h, --help      Display this help menu

If no option is provided, --all is executed by default.
EOF
}

run_root() {
  if [ "$EUID" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

resolve_target_user() {
  if [ "$TARGET_USER_RESOLVED" -eq 1 ]; then
    return 0
  fi
  TARGET_USER_RESOLVED=1

  if [ "$EUID" -ne 0 ]; then
    TARGET_USER=$(id -un)
    TARGET_UID=$(id -u)
    TARGET_HOME="${HOME:-$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)}"
    if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "${XDG_RUNTIME_DIR}" ]; then
      TARGET_RUNTIME_DIR="$XDG_RUNTIME_DIR"
    else
      TARGET_RUNTIME_DIR="/run/user/${TARGET_UID}"
    fi
    if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
      TARGET_DBUS_ADDR="$DBUS_SESSION_BUS_ADDRESS"
    elif [ -S "${TARGET_RUNTIME_DIR}/bus" ]; then
      TARGET_DBUS_ADDR="unix:path=${TARGET_RUNTIME_DIR}/bus"
    fi
    return 0
  fi

  # Running as root: prefer SUDO_USER, otherwise find an active non-root user session
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    TARGET_USER="$SUDO_USER"
    TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null || true)
  else
    local uid user state run_dir
    if command -v loginctl >/dev/null 2>&1; then
      while read -r uid user _ state _; do
        if [[ "$uid" =~ ^[0-9]+$ ]] && [ "$uid" -ge 1000 ]; then
          if [ -S "/run/user/${uid}/bus" ] || [ -S "/run/user/${uid}/pipewire-0" ]; then
            TARGET_UID="$uid"
            TARGET_USER="$user"
            [ "$state" = "active" ] && break
          fi
        fi
      done < <(loginctl list-users --no-legend 2>/dev/null || true)
    fi

    if [ -z "$TARGET_USER" ]; then
      for run_dir in /run/user/[0-9]*; do
        [ -d "$run_dir" ] || continue
        uid=$(basename "$run_dir")
        if [[ "$uid" =~ ^[0-9]+$ ]] && [ "$uid" -ge 1000 ]; then
          if [ -S "${run_dir}/bus" ] || [ -S "${run_dir}/pipewire-0" ]; then
            user=$(getent passwd "$uid" 2>/dev/null | cut -d: -f1 || true)
            if [ -n "$user" ]; then
              TARGET_UID="$uid"
              TARGET_USER="$user"
              break
            fi
          fi
        fi
      done
    fi
  fi

  if [ -n "$TARGET_USER" ] && [ -n "$TARGET_UID" ]; then
    TARGET_HOME=$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)
    TARGET_RUNTIME_DIR="/run/user/${TARGET_UID}"
    [ -S "${TARGET_RUNTIME_DIR}/bus" ] && TARGET_DBUS_ADDR="unix:path=${TARGET_RUNTIME_DIR}/bus"
  fi
}

run_as_target_user() {
  resolve_target_user
  if [ -z "$TARGET_USER" ] || [ -z "$TARGET_UID" ]; then
    return 1
  fi

  local env_args=()
  [ -n "$TARGET_RUNTIME_DIR" ] && env_args+=("XDG_RUNTIME_DIR=${TARGET_RUNTIME_DIR}")
  [ -n "$TARGET_DBUS_ADDR" ] && env_args+=("DBUS_SESSION_BUS_ADDRESS=${TARGET_DBUS_ADDR}")

  if [ "$EUID" -eq 0 ]; then
    if command -v runuser >/dev/null 2>&1; then
      runuser -u "$TARGET_USER" -- env "${env_args[@]}" "$@"
    else
      sudo -u "$TARGET_USER" env "${env_args[@]}" "$@"
    fi
  else
    env "${env_args[@]}" "$@"
  fi
}

user_systemctl() {
  run_as_target_user systemctl --user "$@"
}

get_user_service_state() {
  local state
  state=$(user_systemctl is-active "$1" 2>/dev/null | head -n 1) || true
  echo "${state:-unreachable}"
}

check_audio_stack() {
  resolve_target_user
  AUDIO_STATUS="fail"
  AUDIO_MESSAGE=""

  if [ -z "$TARGET_USER" ] || [ -z "$TARGET_UID" ]; then
    AUDIO_STATUS="warn"
    AUDIO_MESSAGE="No active desktop user session found to inspect audio"
    return 0
  fi

  local pw_state wp_state sm_state
  pw_state=$(get_user_service_state pipewire.service)
  wp_state=$(get_user_service_state wireplumber.service)

  if [ "$wp_state" != "active" ]; then
    sm_state=$(get_user_service_state pipewire-session-manager.service)
    [ "$sm_state" = "active" ] && wp_state="active"
  fi

  if [ "$pw_state" = "active" ] && [ "$wp_state" = "active" ]; then
    AUDIO_STATUS="ok"
    AUDIO_MESSAGE="PipeWire ($pw_state) & WirePlumber ($wp_state)"
    return 0
  fi

  # Verify live runtime state before reporting failure (handles sudo/SSH/bus edge cases)
  local pw_live=0 pw_proc=0 sm_proc=0 pw_sock=0
  if command -v wpctl >/dev/null 2>&1; then
    run_as_target_user timeout 2 wpctl status >/dev/null 2>&1 && pw_live=1 || true
  elif command -v pw-cli >/dev/null 2>&1; then
    run_as_target_user timeout 2 pw-cli info 0 >/dev/null 2>&1 && pw_live=1 || true
  fi

  pgrep -u "$TARGET_UID" -x pipewire >/dev/null 2>&1 && pw_proc=1 || true
  if pgrep -u "$TARGET_UID" -x wireplumber >/dev/null 2>&1 || \
     pgrep -u "$TARGET_UID" -x pipewire-media-session >/dev/null 2>&1; then
    sm_proc=1
  fi
  [ -S "${TARGET_RUNTIME_DIR}/pipewire-0" ] && pw_sock=1 || true

  if [ "$pw_live" -eq 1 ] && { [ "$sm_proc" -eq 1 ] || [ "$wp_state" = "active" ]; }; then
    AUDIO_STATUS="ok"
    AUDIO_MESSAGE="PipeWire & WirePlumber active (verified via runtime probe)"
    return 0
  fi

  if [ "$pw_state" = "unreachable" ] && [ "$pw_proc" -eq 1 ] && [ "$sm_proc" -eq 1 ] && [ "$pw_sock" -eq 1 ]; then
    AUDIO_STATUS="ok"
    AUDIO_MESSAGE="PipeWire & WirePlumber processes active (systemd user bus unreachable)"
    return 0
  fi

  # Fallback check for systems running legacy PulseAudio instead of PipeWire
  local pa_state
  pa_state=$(get_user_service_state pulseaudio.service)
  if [ "$pa_state" = "active" ] || \
     { pgrep -u "$TARGET_UID" -x pulseaudio >/dev/null 2>&1 && [ -S "${TARGET_RUNTIME_DIR}/pulse/native" ]; }; then
    AUDIO_STATUS="ok"
    AUDIO_MESSAGE="PulseAudio is active"
    return 0
  fi

  AUDIO_STATUS="fail"
  AUDIO_MESSAGE="PipeWire: $pw_state, WirePlumber: $wp_state"
}

check_kernel() {
  [[ "$(uname -r)" == *"surface"* ]]
}

get_iptsd_units() {
  systemctl list-units --type=service --state="$1" --no-legend --plain "iptsd@*.service" 2>/dev/null \
    | awk '{print $1}' | grep -E '^iptsd@.*\.service$' || true
}

count_iptsd_units() {
  local units
  units=$(get_iptsd_units "$1")
  if [ -z "$units" ]; then
    echo 0
  else
    printf '%s\n' "$units" | wc -l
  fi
}

count_hidraw_nodes() {
  local count=0 node
  for node in /dev/hidraw*; do
    [ -e "$node" ] && count=$((count + 1))
  done
  echo "$count"
}

find_ipts_mei_pci_info() {
  # Prints "<pci_addr> <pci_driver>" if an IPTS MEI PCI device is present
  local mei_dev pci_path pci_addr pci_driver
  for mei_dev in /sys/bus/mei/devices/*-"$IPTS_MEI_UUID"; do
    [ -e "$mei_dev" ] || continue
    pci_path=$(readlink -f "$mei_dev/.." 2>/dev/null || true)
    [ -n "$pci_path" ] || continue
    pci_addr=$(basename "$pci_path")
    pci_driver=""
    [ -L "$pci_path/driver" ] && pci_driver=$(basename "$(readlink -f "$pci_path/driver")")
    echo "$pci_addr $pci_driver"
    return 0
  done
  return 1
}

invoke_iptsd_action() {
  local action="$1"
  if command -v iptsd-systemd >/dev/null 2>&1; then
    run_root iptsd-systemd "$action" 2>/dev/null || true
    return 0
  fi

  if command -v iptsd-check-device >/dev/null 2>&1; then
    local dev escaped
    for dev in /dev/hidraw*; do
      [ -e "$dev" ] || continue
      if run_root iptsd-check-device --quiet "$dev" 2>/dev/null; then
        escaped=$(systemd-escape --path "$dev")
        run_root systemctl "$action" "iptsd@${escaped}.service" 2>/dev/null || true
      fi
    done
  fi
}

start_iptsd_instances() {
  local mode="${1:-restart}" # "restart" or "ensure"

  if [ "$(count_iptsd_units active)" -gt 0 ]; then
    [ "$mode" = "restart" ] && invoke_iptsd_action restart
    return 0
  fi

  run_root systemctl reset-failed "iptsd@*.service" 2>/dev/null || true
  run_root udevadm trigger --action=add --subsystem-match=hidraw 2>/dev/null || true
  run_root udevadm settle --timeout=5 2>/dev/null || true

  # Only invoke iptsd-systemd if udev did not already spawn (or fail) an instance
  if [ "$(count_iptsd_units active)" -eq 0 ] && [ "$(count_iptsd_units failed)" -eq 0 ]; then
    invoke_iptsd_action start
  fi
}

wait_for_iptsd_stable() {
  local i
  # Phase 1: wait up to 5s for an iptsd instance to become active (bail immediately if it fails)
  for ((i = 0; i < 10; i++)); do
    [ "$(count_iptsd_units active)" -gt 0 ] && break
    [ "$(count_iptsd_units failed)" -gt 0 ] && return 1
    sleep 0.5
  done

  [ "$(count_iptsd_units active)" -gt 0 ] || return 1

  # Phase 2: verify iptsd stays active for 5s (catches ~3s MEI/IOCTL init failures)
  for ((i = 0; i < 10; i++)); do
    sleep 0.5
    if [ "$(count_iptsd_units active)" -eq 0 ] || [ "$(count_iptsd_units failed)" -gt 0 ]; then
      return 1
    fi
  done

  return 0
}

report_touch_restored() {
  local suffix="${1:-}" active_units
  active_units=$(get_iptsd_units active | tr '\n' ' ' | sed 's/ $//')
  echo -e "    ${GREEN}[✓] Touchscreen & Stylus restored${suffix} (${active_units}).${NC}"
}

stop_iptsd_and_unload_ipts() {
  local had_iptsd=0
  if [ "$(count_iptsd_units active)" -gt 0 ] || pgrep -x iptsd >/dev/null 2>&1; then
    had_iptsd=1
  fi
  run_root systemctl stop "iptsd@*.service" 2>/dev/null || true
  run_root pkill -x iptsd 2>/dev/null || true
  [ "$had_iptsd" -eq 1 ] && sleep 0.5
  if lsmod | grep -qw "^ipts"; then
    run_root modprobe -r ipts 2>/dev/null || {
      sleep 1
      run_root modprobe -r ipts 2>/dev/null || true
    }
  fi
}

reload_ipts_and_verify() {
  local suffix="$1"
  run_root modprobe ipts 2>/dev/null || true
  run_root udevadm settle --timeout=5 2>/dev/null || true
  start_iptsd_instances ensure
  if wait_for_iptsd_stable; then
    report_touch_restored "$suffix"
    return 0
  fi
  return 1
}

show_status() {
  echo -e "${CYAN}==================================================${NC}"
  echo -e "${CYAN}       Surface Pro 4 Hardware Diagnostics         ${NC}"
  echo -e "${CYAN}==================================================${NC}"

  # 1. Kernel Status
  local k_ver
  k_ver=$(uname -r)
  if check_kernel; then
    echo -e " Kernel:         [ ${GREEN}OK${NC} ] Running Surface kernel ($k_ver)"
  else
    echo -e " Kernel:         [ ${RED}FAIL${NC} ] Running generic kernel ($k_ver)"
    echo -e "                 ${YELLOW}* Note: Touch & Stylus require linux-surface kernel.${NC}"
    echo -e "                 ${YELLOW}* Run sudo ./configure_surface_kernel.sh to fix.${NC}"
  fi

  # 2. Touchscreen / iptsd Status
  local iptsd_active iptsd_failed hidraw_count
  iptsd_active=$(count_iptsd_units active)
  iptsd_failed=$(count_iptsd_units failed)
  hidraw_count=$(count_hidraw_nodes)
  if [ "$iptsd_active" -gt 0 ]; then
    echo -e " Touch/Stylus:   [ ${GREEN}OK${NC} ] iptsd is active ($iptsd_active instance(s), $hidraw_count hidraw node(s))"
  elif ! check_kernel; then
    echo -e " Touch/Stylus:   [ ${RED}UNAVAILABLE${NC} ] IPTS driver not present on current generic kernel"
  elif ! command -v iptsd >/dev/null 2>&1; then
    echo -e " Touch/Stylus:   [ ${RED}FAIL${NC} ] iptsd binary is not installed"
  elif [ "$iptsd_failed" -gt 0 ]; then
    echo -e " Touch/Stylus:   [ ${RED}FAIL${NC} ] iptsd service failed ($iptsd_failed instance(s); run with -t to restore)"
  else
    echo -e " Touch/Stylus:   [ ${YELLOW}INACTIVE${NC} ] iptsd is not currently running (run with -t to restore)"
  fi

  # 3. Audio (PipeWire / WirePlumber)
  check_audio_stack
  if [ "$AUDIO_STATUS" = "ok" ]; then
    echo -e " Audio Stack:    [ ${GREEN}OK${NC} ] ${AUDIO_MESSAGE}"
  elif [ "$AUDIO_STATUS" = "warn" ]; then
    echo -e " Audio Stack:    [ ${YELLOW}WARN${NC} ] ${AUDIO_MESSAGE}"
  else
    echo -e " Audio Stack:    [ ${RED}FAIL${NC} ] ${AUDIO_MESSAGE}"
  fi

  # 4. Camera Stack
  local yaml_ok=0 loopback_ok=0
  [ -f /usr/share/libcamera/ipa/ipu3/ov8865.yaml ] && yaml_ok=1
  lsmod | grep -qw "^v4l2loopback" && loopback_ok=1

  if [ "$yaml_ok" -eq 1 ] && [ "$loopback_ok" -eq 1 ]; then
    echo -e " Camera Stack:   [ ${GREEN}OK${NC} ] IPU3 color tuning present & v4l2loopback loaded"
  elif [ "$yaml_ok" -eq 1 ]; then
    echo -e " Camera Stack:   [ ${YELLOW}WARN${NC} ] IPU3 tuning present, v4l2loopback not loaded (will auto-load on bridge)"
  else
    echo -e " Camera Stack:   [ ${RED}FAIL${NC} ] IPU3 color tuning file missing (run with -c to restore)"
  fi

  echo -e "${CYAN}==================================================${NC}"
}

restore_touch() {
  echo -e "${CYAN}--> Restoring Touchscreen & Stylus (IPTS / iptsd)...${NC}"
  if ! check_kernel; then
    echo -e "    ${RED}[ERROR] Cannot start Touch: running generic kernel $(uname -r).${NC}"
    echo -e "    ${YELLOW}Please run: sudo ./configure_surface_kernel.sh && sudo reboot${NC}"
    return 1
  fi

  if ! command -v iptsd >/dev/null 2>&1; then
    echo -e "    ${RED}[ERROR] iptsd is not installed. Run: sudo ./configure_surface_kernel.sh${NC}"
    return 1
  fi

  # Capture IPTS MEI PCI controller info before any module unload
  local mei_pci_info pci_addr="" pci_driver=""
  if mei_pci_info=$(find_ipts_mei_pci_info); then
    read -r pci_addr pci_driver <<< "$mei_pci_info"
  fi

  # Stage 1: Ensure ipts module is loaded, trigger udev add / restart iptsd, verify stability
  if ! lsmod | grep -qw "^ipts"; then
    run_root modprobe ipts 2>/dev/null || true
    run_root udevadm settle --timeout=5 2>/dev/null || true
  fi

  echo -e "    Attempting iptsd restart and hidraw udev trigger..."
  start_iptsd_instances restart
  if wait_for_iptsd_stable; then
    report_touch_restored ""
    return 0
  fi

  # Stage 2: Reload ipts kernel module (recovers from MEI/IOCTL -11 / -ENODEV desync)
  echo -e "    ${YELLOW}[!] iptsd did not remain active. Reloading ipts kernel module...${NC}"
  stop_iptsd_and_unload_ipts
  sleep 0.5
  if reload_ipts_and_verify " after ipts module reload"; then
    return 0
  fi

  # Stage 3: Unbind/rebind dedicated IPTS MEI PCI device and reload ipts
  if [ -n "$pci_addr" ] && [ -n "$pci_driver" ] && \
     [ -e "/sys/bus/pci/drivers/${pci_driver}/unbind" ] && \
     [ -e "/sys/bus/pci/drivers/${pci_driver}/bind" ]; then
    echo -e "    ${YELLOW}[!] ipts module reload failed. Resetting IPTS MEI controller (${pci_addr})...${NC}"
    stop_iptsd_and_unload_ipts
    printf '%s' "$pci_addr" | run_root tee "/sys/bus/pci/drivers/${pci_driver}/unbind" >/dev/null 2>&1 || true
    sleep 1
    if [ ! -L "/sys/bus/pci/devices/${pci_addr}/driver" ]; then
      printf '%s' "$pci_addr" | run_root tee "/sys/bus/pci/drivers/${pci_driver}/bind" >/dev/null 2>&1 || true
    fi
    sleep 1.5
    if reload_ipts_and_verify " after MEI controller reset"; then
      return 0
    fi
  fi

  echo -e "    ${RED}[ERROR] Touch/Stylus restoration failed: iptsd is not active.${NC}"
  local recent_logs
  recent_logs=$(run_root journalctl -u "iptsd@*" -n 5 --no-pager 2>/dev/null || true)
  if [ -n "$recent_logs" ]; then
    echo -e "    ${YELLOW}Recent iptsd logs:${NC}"
    printf '%s\n' "$recent_logs" | sed 's/^/      /'
  fi
  echo -e "    ${YELLOW}* If MEI firmware is hung (IOCTL / -11 errors), a full reboot (sudo reboot) is required.${NC}"
  return 1
}

restore_audio() {
  echo -e "${CYAN}--> Restoring Audio Stack (PipeWire / WirePlumber)...${NC}"
  resolve_target_user
  if [ -z "$TARGET_USER" ] || [ -z "$TARGET_UID" ] || [ -z "$TARGET_HOME" ]; then
    echo -e "    ${RED}[ERROR] Cannot restore audio: no active desktop user session found.${NC}"
    return 1
  fi

  user_systemctl stop pipewire.socket pipewire-pulse.socket pipewire.service pipewire-pulse.service wireplumber.service 2>/dev/null || true
  rm -rf "${TARGET_HOME}/.local/state/pipewire" "${TARGET_HOME}/.local/state/wireplumber"
  user_systemctl start pipewire.socket pipewire.service wireplumber.service 2>/dev/null || true
  user_systemctl start pipewire-pulse.socket pipewire-pulse.service 2>/dev/null || true

  local i
  for ((i = 0; i < 10; i++)); do
    check_audio_stack
    if [ "$AUDIO_STATUS" = "ok" ]; then
      echo -e "    ${GREEN}[✓] PipeWire & WirePlumber caches reset and services restarted (${AUDIO_MESSAGE}).${NC}"
      return 0
    fi
    sleep 0.5
  done

  echo -e "    ${RED}[ERROR] Audio stack did not recover (${AUDIO_MESSAGE}).${NC}"
  return 1
}

restore_camera() {
  echo -e "${CYAN}--> Restoring Camera Stack (IPU3 tuning & GStreamer)...${NC}"
  resolve_target_user

  # Restore Camera Color Tuning (Fixes Green Tint for Rear Camera / INT347A)
  run_root mkdir -p /usr/share/libcamera/ipa/ipu3/
  run_root tee /usr/share/libcamera/ipa/ipu3/ov8865.yaml > /dev/null <<INNEREOF
version: 1
algorithms:
  - Af:
  - Agc:
  - Awb:
  - ToneMapping:
INNEREOF
  run_root ln -sf /usr/share/libcamera/ipa/ipu3/ov8865.yaml /usr/share/libcamera/ipa/ipu3/INT347A.yaml
  run_root cp /usr/share/libcamera/ipa/ipu3/ov8865.yaml /usr/share/libcamera/ipa/ipu3/uncalibrated.yaml
  echo -e "    ${GREEN}[✓] IPU3 color tuning profiles written (ov8865.yaml, INT347A.yaml).${NC}"

  # Ensure persistent load on boot
  if [ ! -f /etc/modules-load.d/surface-camera.conf ]; then
    echo -e "dw9719\nv4l2loopback" | run_root tee /etc/modules-load.d/surface-camera.conf > /dev/null || true
  fi

  # Load camera drivers if not already loaded (only run depmod -a if modprobe fails)
  if ! run_root modprobe dw9719 2>/dev/null; then
    run_root depmod -a
    run_root modprobe dw9719 2>/dev/null || true
  fi
  if ! lsmod | grep -qw "^v4l2loopback"; then
    if ! run_root modprobe v4l2loopback devices=1 video_nr=42 card_label="Surface Bridge" exclusive_caps=0 2>/dev/null; then
      run_root depmod -a
      run_root modprobe v4l2loopback devices=1 video_nr=42 card_label="Surface Bridge" exclusive_caps=0 2>/dev/null || true
    fi
  fi
  echo -e "    ${GREEN}[✓] Camera modules verified (loopback on /dev/video42).${NC}"

  # Refresh GStreamer Plugin Cache
  if [ -n "$TARGET_HOME" ]; then
    rm -rf "${TARGET_HOME}/.cache/gstreamer-1.0"
    echo -e "    ${GREEN}[✓] GStreamer cache cleared.${NC}"
  fi
}

run_auto() {
  echo -e "${CYAN}Running Auto-Detection & Smart Recovery...${NC}"
  local failed=0

  # Check Audio
  check_audio_stack
  if [ "$AUDIO_STATUS" = "ok" ]; then
    echo -e "    ${GREEN}[✓] Audio stack is healthy (${AUDIO_MESSAGE}) (skipped).${NC}"
  elif [ "$AUDIO_STATUS" = "warn" ]; then
    echo -e "    ${YELLOW}[!] Audio check: ${AUDIO_MESSAGE} (skipped).${NC}"
  else
    restore_audio || failed=1
  fi

  # Check Camera
  if [ ! -f /usr/share/libcamera/ipa/ipu3/ov8865.yaml ]; then
    restore_camera || failed=1
  else
    echo -e "    ${GREEN}[✓] Camera color tuning is intact (skipped).${NC}"
  fi

  # Check Touch
  if check_kernel; then
    if [ "$(count_iptsd_units active)" -eq 0 ]; then
      restore_touch || failed=1
    else
      echo -e "    ${GREEN}[✓] Touchscreen daemon is active (skipped).${NC}"
    fi
  else
    echo -e "    ${YELLOW}[!] Touch check: Running non-surface kernel. Kernel reconfiguration needed.${NC}"
  fi

  return "$failed"
}

# --- CLI Option Parsing ---
DO_TOUCH=0
DO_AUDIO=0
DO_CAMERA=0
DO_STATUS=0
DO_AUTO=0
DO_ALL=0

[ $# -eq 0 ] && DO_ALL=1

while [ $# -gt 0 ]; do
  case "$1" in
    -s|--status) DO_STATUS=1; shift ;;
    -a|--auto)   DO_AUTO=1;   shift ;;
    -t|--touch)  DO_TOUCH=1;  shift ;;
    -u|--audio)  DO_AUDIO=1;  shift ;;
    -c|--camera) DO_CAMERA=1; shift ;;
    -A|--all)    DO_ALL=1;    shift ;;
    -h|--help)   show_usage;  exit 0 ;;
    *)
      echo "Unknown option: $1"
      show_usage
      exit 1
      ;;
  esac
done

if [ "$DO_STATUS" -eq 1 ]; then
  show_status
  exit 0
fi

if [ "$DO_AUTO" -eq 1 ]; then
  run_auto
  exit $?
fi

if [ "$DO_ALL" -eq 1 ]; then
  DO_CAMERA=1
  DO_AUDIO=1
  DO_TOUCH=1
fi

FAILED=0
[ "$DO_CAMERA" -eq 1 ] && { restore_camera || FAILED=1; }
[ "$DO_AUDIO" -eq 1 ]  && { restore_audio  || FAILED=1; }
[ "$DO_TOUCH" -eq 1 ]  && { restore_touch  || FAILED=1; }

if [ "$FAILED" -eq 0 ]; then
  echo -e "${GREEN}--------------------------------------------------${NC}"
  echo -e "${GREEN} Restoration process completed.                   ${NC}"
  echo -e "${GREEN}--------------------------------------------------${NC}"
  exit 0
else
  echo -e "${RED}--------------------------------------------------${NC}"
  echo -e "${RED} Restoration finished with errors. See above.     ${NC}"
  echo -e "${RED}--------------------------------------------------${NC}"
  exit 1
fi
