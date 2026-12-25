#!/bin/zsh

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Optional signed 1.2.0 component. Only use its documented check or switch
# action, and leave all display policy to the enclosing application.
OLD_APP="$ROOT_DIR/../Helpers/Logitech.app"
if [[ -d "$OLD_APP" && "${DRY_RUN:-0}" != 1 && ( "${1:-}" == "--check" || "${1:-}" == "--target-channel" ) && $# -le 2 ]]; then
  open_env=()
  if [[ "$1" == "--check" && $# == 1 ]]; then
    args=(--check)
    expect='mouse transport='
  elif [[ "$1" == "--target-channel" && "${2:-}" == [1-3] ]]; then
    # Launch Services does not inherit shell variables reliably. Pass the
    # value only to this invocation of the original, signed HID component.
    delay="${INTER_DEVICE_DELAY:-3}"
    [[ "$delay" =~ '^[0-9]+([.][0-9]+)?$' ]] || exit 2
    open_env=(--env "INTER_DEVICE_DELAY=$delay")
    args=(--logi-channel "$2" --ddc-command /usr/bin/true)
    if [[ "${LOGI_PARALLEL:-0}" == 1 ]]; then
      # The signed 1.2.0 component's built-in sequence is serial. Use its
      # documented command hook with this bundle's dispatcher and its own
      # HID executable. The explicit --parallel option runs the worker
      # directly, so this launches the signed app only once.
      worker="${0:A}"
      hid="$OLD_APP/Contents/Resources/bin/hid-send"
      args+=(--logi-command "HID_SEND=${(q)hid} /bin/zsh ${(q)worker} --parallel --target-channel $2")
    fi
    expect='manual switch to Windows finished'
  else
    exit 2
  fi
  check_dir="$(mktemp -d "${TMPDIR:-/tmp}/logitech-switch.XXXXXXXX")" || exit 1
  trap 'rm -f "$check_dir/out" "$check_dir/err"; rmdir "$check_dir"' EXIT
  /usr/bin/open -n -W -g "${open_env[@]}" --stdout "$check_dir/out" --stderr "$check_dir/err" "$OLD_APP" --args "${args[@]}" || exit 1
  sed -e 's/^.*\[OUTPUT\] Logitech switch: //' "$check_dir/out"
  cat "$check_dir/err" >&2
  if [[ "$1" == "--check" ]]; then
    grep -q '^keyboard transport=' "$check_dir/out" && grep -q "^$expect" "$check_dir/out"
  else
    grep -q " $expect\$" "$check_dir/out"
  fi
  exit $?
fi
if [[ -z "${HID_SEND:-}" ]]; then
  if [[ -x "$ROOT_DIR/bin/hid-send-macos" ]]; then
    HID_SEND="$ROOT_DIR/bin/hid-send-macos"
  else
    HID_SEND="$ROOT_DIR/bin/hid-send"
  fi
fi
TARGET_CHANNEL="${TARGET_CHANNEL:-1}"
DRY_RUN="${DRY_RUN:-0}"
PROBE_RECEIVER="${PROBE_RECEIVER:-0}"
CHECK_ONLY=0
PARALLEL="${LOGI_PARALLEL:-0}"
LOGI_TRANSPORT="${LOGI_TRANSPORT:-auto}"
RECEIVER_VIDPID="${RECEIVER_VIDPID:-046D:C548}"
RECEIVER_PRODUCT="${RECEIVER_PRODUCT:-USB Receiver}"
RECEIVER_USAGE="${RECEIVER_USAGE:-0x0001}"
KEYBOARD_SLOT="${KEYBOARD_SLOT:-2}"
MOUSE_SLOT="${MOUSE_SLOT:-3}"
HIDPP_TIMEOUT_MS="${HIDPP_TIMEOUT_MS:-1500}"
KEYBOARD_VIDPID="${KEYBOARD_VIDPID:-046D:B38E}"
MOUSE_VIDPID="${MOUSE_VIDPID:-046D:B042}"
KEYBOARD_PRODUCT="${KEYBOARD_PRODUCT:-Alto Keys K98M}"
MOUSE_PRODUCT="${MOUSE_PRODUCT:-MX Master 4}"
INTER_DEVICE_DELAY="${INTER_DEVICE_DELAY:-3}"

usage() {
  cat <<'EOF'
Usage: scripts/switch-logitech-to-windows-macos.sh [options]

Options:
  --target-channel N       Physical Easy-Switch channel. Default: 1.
  --transport MODE         auto, receiver, or bluetooth. Default: auto (per device).
  --keyboard-slot N        Logitech receiver HID++ slot for keyboard. Default: 2.
  --mouse-slot N           Logitech receiver HID++ slot for mouse. Default: 3.
  --hidpp-timeout-ms N     HID++ reply timeout. Default: 1500.
  --probe-receiver         Read online receiver devices, names and host information.
  --check                  Verify both configured devices without switching.
  --parallel               Dispatch both changes together on distinct HID interfaces.
  --inter-delay SECONDS    Seconds to wait between keyboard and mouse switch
                           so a sleeping Windows host has time to wake via
                           HID before the mouse probes the new channel.
                           Default: 3. Set 0 to disable.
  --dry-run                Print commands without sending HID reports.
  --list                   List HID devices using bin/hid-send.
  -h, --help               Show this help.

Environment overrides:
  LOGI_TRANSPORT, RECEIVER_VIDPID, RECEIVER_PRODUCT, RECEIVER_USAGE, KEYBOARD_SLOT,
  MOUSE_SLOT, HIDPP_TIMEOUT_MS, KEYBOARD_VIDPID, MOUSE_VIDPID,
  KEYBOARD_PRODUCT, MOUSE_PRODUCT, INTER_DEVICE_DELAY, HID_SEND

Auto checks Bolt first, then direct Bluetooth for each missing device.
Both device names and HID++ features are verified before switching.
EOF
}

log() {
  printf '%s\n' "$*"
}

# Keep the validated route for each device. Never try an alternate route
# after sending a host change, even if the device disconnects immediately.
typeset -A routes

device_command() {
  local action="$1" transport="$2" label="$3"
  local slot="$KEYBOARD_SLOT" product="$KEYBOARD_PRODUCT" vidpid="$KEYBOARD_VIDPID"
  if [[ "$label" == "mouse" ]]; then
    slot="$MOUSE_SLOT"
    product="$MOUSE_PRODUCT"
    vidpid="$MOUSE_VIDPID"
  fi

  local -a cmd=("$HID_SEND" "--$transport-$action")
  if [[ "$transport" == "receiver" ]]; then
    cmd+=(--vidpid "$RECEIVER_VIDPID" --usage-page 0xff00 --usage "$RECEIVER_USAGE"
          --product "$RECEIVER_PRODUCT" --device "$slot")
  else
    cmd+=(--vidpid "$vidpid")
  fi
  cmd+=(--expect-name "$product" --timeout-ms "$HIDPP_TIMEOUT_MS")
  if [[ "$action" == "change-host" ]]; then
    cmd+=(--target-host-index "$(( TARGET_CHANNEL - 1 ))")
    log "Switching $label via $transport to channel $TARGET_CHANNEL"
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    log "dry run: ${(q)cmd[@]}"
    return 0
  fi
  "${cmd[@]}"
}

select_transport() {
  local label="$1" transport details
  local -a candidates=("$LOGI_TRANSPORT") failures=()
  if [[ "$LOGI_TRANSPORT" == "auto" ]]; then
    candidates=(receiver bluetooth)
  fi
  for transport in "${candidates[@]}"; do
    if details="$(device_command info "$transport" "$label" 2>&1)"; then
      routes[$label]="$transport"
      log "$details"
      log "$label transport=$transport"
      return 0
    fi
    failures+=("$label ($transport): $details")
  done
  printf '%s\n' "${failures[@]}" >&2
  return 1
}

probe_receiver() {
  local probe_status=1
  local usage
  local device

  for usage in 0x0001 0x0002; do
    for device in 1 2 3 4 5 6; do
      log "Probing receiver usage=$usage device=$device"
      if [[ "$DRY_RUN" == "1" ]]; then
        log "dry run: probe receiver usage=$usage slot=$device (ping/info only)"
        probe_status=0
        continue
      fi
      if "$HID_SEND" \
        --receiver-ping \
        --vidpid "$RECEIVER_VIDPID" \
        --usage-page 0xff00 \
        --usage "$usage" \
        --product "$RECEIVER_PRODUCT" \
        --device "$device" \
        --timeout-ms "$HIDPP_TIMEOUT_MS"; then
        probe_status=0
        "$HID_SEND" --receiver-info --vidpid "$RECEIVER_VIDPID" \
          --usage-page 0xff00 --usage "$usage" --product "$RECEIVER_PRODUCT" \
          --device "$device" --timeout-ms "$HIDPP_TIMEOUT_MS" || probe_status=1
      fi
    done
  done

  return "$probe_status"
}

hid_send_supports_bluetooth() {
  [[ -x "$HID_SEND" ]] && "$HID_SEND" --help 2>&1 | grep -q -- '--bluetooth-change-host'
}

build_hid_send() {
  if [[ "$(uname -s)" == "Darwin" && -f "$ROOT_DIR/tools/hid-send-macos.c" ]] && command -v cc >/dev/null 2>&1; then
    if [[ "$HID_SEND" == "$ROOT_DIR/bin/hid-send" && -e "$HID_SEND" && ! -w "$HID_SEND" ]]; then
      HID_SEND="$ROOT_DIR/bin/hid-send-macos"
    fi
    log "Building $HID_SEND"
    cc "$ROOT_DIR/tools/hid-send-macos.c" -framework IOKit -framework CoreFoundation -o "$HID_SEND" || exit 1
  elif [[ -f "$ROOT_DIR/tools/hid-send.c" ]] && command -v cc >/dev/null 2>&1; then
    log "Building $HID_SEND"
    cc "$ROOT_DIR/tools/hid-send.c" -I/opt/homebrew/include -L/opt/homebrew/lib -lhidapi -o "$HID_SEND" || exit 1
  else
    log "Missing executable: $HID_SEND" >&2
    exit 1
  fi
}

wait_for_host() {
  if [[ "$DRY_RUN" != "1" && "$INTER_DEVICE_DELAY" != "0" ]]; then
    log "Waiting ${INTER_DEVICE_DELAY}s for target host to wake before switching mouse"
    sleep "$INTER_DEVICE_DELAY"
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target-channel|--transport|--keyboard-slot|--mouse-slot|--hidpp-timeout-ms|--inter-delay)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        log "Missing value for $1" >&2
        exit 2
      fi
      ;;
  esac
  case "$1" in
    --target-channel)
      TARGET_CHANNEL="$2"
      shift 2
      ;;
    --transport)
      LOGI_TRANSPORT="$2"
      shift 2
      ;;
    --keyboard-slot)
      KEYBOARD_SLOT="$2"
      shift 2
      ;;
    --mouse-slot)
      MOUSE_SLOT="$2"
      shift 2
      ;;
    --hidpp-timeout-ms)
      HIDPP_TIMEOUT_MS="$2"
      shift 2
      ;;
    --check)
      CHECK_ONLY=1
      shift
      ;;
    --probe-receiver)
      PROBE_RECEIVER="1"
      shift
      ;;
    --parallel)
      PARALLEL=1
      shift
      ;;
    --inter-delay)
      INTER_DEVICE_DELAY="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN="1"
      shift
      ;;
    --list)
      [[ -x "$HID_SEND" ]] || build_hid_send
      "$HID_SEND" --list
      exit $?
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$LOGI_TRANSPORT" in
  auto|receiver|bluetooth) ;;
  *) log "Transport must be auto, receiver, or bluetooth." >&2; exit 2 ;;
esac
case "$TARGET_CHANNEL" in
  1|2|3) ;;
  *) log "Target channel must be 1, 2, or 3." >&2; exit 2 ;;
esac
if [[ "$KEYBOARD_SLOT" != [1-6] || "$MOUSE_SLOT" != [1-6] || "$KEYBOARD_SLOT" == "$MOUSE_SLOT" ]]; then
  log "Keyboard and mouse slots must be distinct numbers from 1 to 6." >&2
  exit 2
fi
if [[ "$HIDPP_TIMEOUT_MS" != <1-60000> || ! "$INTER_DEVICE_DELAY" =~ '^[0-9]+([.][0-9]+)?$' ]]; then
  log "Invalid timeout or inter-device delay." >&2
  exit 2
fi

if [[ ! -x "$HID_SEND" ]]; then
  build_hid_send
elif ! hid_send_supports_bluetooth; then
  log "$HID_SEND lacks Bluetooth HID++ support; rebuilding"
  build_hid_send
fi

if [[ "$PROBE_RECEIVER" == "1" ]]; then
  probe_receiver
  exit $?
fi

if [[ "$DRY_RUN" == "1" && "$LOGI_TRANSPORT" == "auto" ]]; then
  log "dry run: showing Bolt plan. If needed, verify Bluetooth per device (keyboard $KEYBOARD_VIDPID, mouse $MOUSE_VIDPID)."
fi
select_transport keyboard || exit 1
select_transport mouse || exit 1
[[ "$CHECK_ONLY" == "1" ]] && exit 0

# Never run two HID++ transactions concurrently on one Bolt receiver.
# Complete both identity checks above before allowing either host change.
if [[ "$PARALLEL" == 1 && "$DRY_RUN" != 1 && ( "$routes[keyboard]" != "$routes[mouse]" ||
        ( "$routes[keyboard]" == bluetooth && "$KEYBOARD_VIDPID" != "$MOUSE_VIDPID" ) ) ]]; then
  log "Dispatching keyboard and mouse in parallel"
  device_command change-host "$routes[keyboard]" keyboard &
  keyboard_pid=$!
  device_command change-host "$routes[mouse]" mouse &
  mouse_pid=$!
  wait "$keyboard_pid"
  keyboard_rc=$?
  wait "$mouse_pid"
  mouse_rc=$?
  log "Host change results: keyboard=$keyboard_rc mouse=$mouse_rc"
  (( keyboard_rc == 0 && mouse_rc == 0 )) || exit 1
  exit 0
fi

device_command change-host "$routes[keyboard]" keyboard || exit 1
wait_for_host
device_command change-host "$routes[mouse]" mouse
exit $?
