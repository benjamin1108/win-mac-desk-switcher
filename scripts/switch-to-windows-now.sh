#!/bin/zsh

set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOG_PATH="${LOG_PATH:-$ROOT_DIR/logs/switch-to-windows-now.log}"
DISPLAY_INDEX="${DISPLAY_INDEX:-1}"
INPUT_SOURCE="${INPUT_SOURCE:-15}"
LG_ALT_INPUT_SOURCE="${LG_ALT_INPUT_SOURCE:-0xD0}"
DDC_BACKEND="${DDC_BACKEND:-auto}"
DDC_METHOD="${DDC_METHOD:-auto}"
CHECK_DISPLAY=0
INPUT_HELPER="$ROOT_DIR/bin/samsung-input"
RETURN_HELPER="$ROOT_DIR/bin/samsung-cec"
MOUSE_BLUETOOTH=0
KEYBOARD_RECEIVER=0
DISPLAY_FIRST="${DISPLAY_FIRST:-0}"
DRY_RUN="${DRY_RUN:-0}"
DDC_COMMAND="${DDC_COMMAND:-}"
LOGI_COMMAND="${LOGI_COMMAND:-}"
LOGI_ENABLED="${LOGI_ENABLED:-1}"
LOGI_TARGET_CHANNEL="${LOGI_TARGET_CHANNEL:-1}"
BETTERDISPLAY_PATH="${BETTERDISPLAY_PATH:-/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay}"

usage() {
  cat <<'EOF'
Usage: scripts/switch-to-windows-now.sh [options]

Options:
  --display N          Display index for m1ddc/ddcctl. Default: 1
  --input N            Standard DDC input source value. Default: 15 (0x0f, DP1)
  --lg-alt-input N     LG alternate input source value. Default: 0xD0 (DP1)
  --backend NAME       auto, m1ddc, betterdisplay, or ddcctl. Default: auto
  --method NAME        auto (detect monitor), lg-alt or standard. Default: auto
  --check-display      Identify the display and check its control path only.
  --setup-samsung IP   Save a local G80SD identity and check sources, no switching.
  --ddc-command CMD    Custom display switch command.
  --logi-command CMD   Optional Logitech switch command.
  --no-logi            Skip Logitech switch.
  --logi-channel N     Logitech Easy-Switch target channel. Default: 1.
  --display-first      Switch display before running Logitech command.
  --dry-run            List displays and print the plan without switching.
  -h, --help           Show this help.

Environment variables with the same names are also supported:
  DISPLAY_INDEX, INPUT_SOURCE, LG_ALT_INPUT_SOURCE, DDC_BACKEND, DDC_METHOD,
  DDC_COMMAND, LOGI_COMMAND, LOGI_ENABLED, LOGI_TARGET_CHANNEL,
  DISPLAY_FIRST, DRY_RUN, LOG_PATH, INTER_DEVICE_DELAY (seconds, G80SD channel 1: 0; others: 3)

Examples:
  scripts/switch-to-windows-now.sh
  scripts/switch-to-windows-now.sh --method standard --input 15
  scripts/switch-to-windows-now.sh --method lg-alt --lg-alt-input 0xD0
  scripts/switch-to-windows-now.sh --backend m1ddc --method lg-alt --lg-alt-input 0xD0
  LOGI_COMMAND='hidapitester ...' scripts/switch-to-windows-now.sh
  DDC_COMMAND='/opt/homebrew/bin/ddcctl -d 1 -i 15' scripts/switch-to-windows-now.sh
EOF
}

log() {
  local level="$1"
  shift
  local message="$*"
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [$level] $message"
  mkdir -p "$(dirname "$LOG_PATH")"
  printf '%s\n' "$line" >> "$LOG_PATH"
  printf '%s\n' "$line"
}

run_shell_command() {
  local label="$1"
  local command="$2"

  if [[ -z "$command" ]]; then
    log "WARN" "$label command is empty; skipped"
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log "ACTION" "dry run: $command"
    return 0
  fi

  log "ACTION" "$label: $command"
  local output_file
  output_file="$(mktemp "${TMPDIR:-/tmp}/win-mac-desk-switcher.XXXXXX")"
  /bin/zsh -lc "$command" >"$output_file" 2>&1
  local exit_code=$?
  local output_line
  while IFS= read -r output_line; do
    log "OUTPUT" "$label: $output_line"
    if [[ "$label" == "Logitech switch" && "$output_line" == "mouse transport=bluetooth" ]]; then
      MOUSE_BLUETOOTH=1
    fi
    if [[ "$label" == "Logitech switch" && "$output_line" == "keyboard transport=receiver" ]]; then
      KEYBOARD_RECEIVER=1
    fi
  done < "$output_file"
  rm -f "$output_file"
  log "ACTION" "$label exit code: $exit_code"
  return "$exit_code"
}

# Invoke the bundled tool directly. Do not use a login shell for monitor control.
samsung_input() {
  local output code
  if [[ "$DRY_RUN" == 1 ]]; then
    log "ACTION" "dry run: G80SD local network -> DisplayPort, verify current source before Logitech"
    return 0
  fi
  if [[ ! -x "$INPUT_HELPER" ]]; then
    log "ERROR" "Missing samsung-input. Build the Mac app first."
    return 20
  fi
  output="$("$INPUT_HELPER" "$@" 2>&1)"
  code=$?
  log "OUTPUT" "Samsung $1: $output"
  return "$code"
}

restore_mac() {
  log "WARN" "Requesting HDMI 2 after unsuccessful switch."
  "$RETURN_HELPER" --restore-mac >>"$LOG_PATH" 2>&1 || log "ERROR" "Select HDMI 2 on the monitor."
}

prepare_display() {
  if [[ -n "$DDC_COMMAND" ]]; then
    log "INFO" "Using custom display command"
    return 0
  fi

  if [[ "$DDC_BACKEND" == "auto" && "$(command -v m1ddc)" != "" ]]; then
    DDC_BACKEND="m1ddc"
  elif [[ "$DDC_BACKEND" == "auto" && -x "$BETTERDISPLAY_PATH" ]]; then
    DDC_BACKEND="betterdisplay"
  elif [[ "$DDC_BACKEND" == "auto" ]]; then
    DDC_BACKEND="ddcctl"
  fi

  if [[ "$DDC_METHOD" != "auto" ]]; then
    [[ "$DDC_METHOD" == "standard" || "$DDC_METHOD" == "lg-alt" ]] && return 0
    log "ERROR" "Unknown display method: $DDC_METHOD"
    return 2
  fi
  if ! command -v m1ddc >/dev/null 2>&1; then
    if [[ "$DDC_BACKEND" == "m1ddc" ]]; then
      log "ERROR" "m1ddc not found"
      return 127
    fi
    DDC_METHOD=standard
    return 0
  fi

  # Inspect just the requested row, including the index. Never infer that
  # display 1 is an LG from the presence of an LG elsewhere in the list.
  local listing row monitor=""
  listing="$(m1ddc display list)" || return 1
  for row in "${(@f)listing}"; do
    if [[ "$row" == "[$DISPLAY_INDEX] "* ]]; then
      monitor="${row#*] }"
      monitor="${monitor% (*)}"
      break
    fi
  done
  if [[ -z "$monitor" ]]; then
    log "ERROR" "Display $DISPLAY_INDEX not found. No devices switched."
    return 1
  fi
  DDC_METHOD=standard
  case "$monitor" in
    "LG ULTRAGEAR"*) DDC_METHOD=lg-alt ;;
    "Odyssey G80SD")
      DDC_METHOD=samsung
      DISPLAY_FIRST=1
      if [[ "$CHECK_DISPLAY" == 1 ]]; then
        samsung_input --check || return 20
        if [[ -x "$RETURN_HELPER" ]]; then
          local probe
          if probe="$("$RETURN_HELPER" --check 2>&1)"; then
            log "INFO" "$probe"
          else
            log "WARN" "HDMI-CEC backup unavailable: $probe"
          fi
        fi
      fi
      ;;
  esac
  log "INFO" "monitor=$monitor method=$DDC_METHOD"
}

switch_display() {
  if [[ -n "$DDC_COMMAND" ]]; then
    run_shell_command "display switch" "$DDC_COMMAND"
    return $?
  fi
  if [[ "$DDC_METHOD" == samsung ]]; then
    samsung_input --dp
    return $?
  fi

  if [[ "$DDC_BACKEND" == "m1ddc" ]]; then
    if [[ "$DRY_RUN" != "1" ]] && ! command -v m1ddc >/dev/null 2>&1; then
      log "ERROR" "m1ddc not found. Install it with: brew install m1ddc"
      log "ERROR" "Or pass a custom command with --ddc-command or DDC_COMMAND."
      return 127
    fi

    local m1ddc_path="m1ddc"
    if [[ "$DRY_RUN" != "1" ]]; then
      m1ddc_path="$(command -v m1ddc)"
    fi

    if [[ "$DDC_METHOD" == "lg-alt" ]]; then
      local lg_alt_input_decimal=$(( LG_ALT_INPUT_SOURCE ))
      run_shell_command "display switch" "${(q)m1ddc_path} display $DISPLAY_INDEX set input-alt $lg_alt_input_decimal"
    elif [[ "$DDC_METHOD" == "standard" ]]; then
      local input_decimal=$(( INPUT_SOURCE ))
      run_shell_command "display switch" "${(q)m1ddc_path} display $DISPLAY_INDEX set input $input_decimal"
    else
      log "ERROR" "Unknown DDC method: $DDC_METHOD"
      return 2
    fi
    return $?
  fi

  if [[ "$DDC_BACKEND" == "betterdisplay" ]]; then
    if [[ "$DDC_METHOD" == "lg-alt" ]]; then
      run_shell_command "display switch" "\"$BETTERDISPLAY_PATH\" set --ddcAlt=$LG_ALT_INPUT_SOURCE --vcp=inputSelectAlt"
    elif [[ "$DDC_METHOD" == "standard" ]]; then
      run_shell_command "display switch" "\"$BETTERDISPLAY_PATH\" set --ddc=$INPUT_SOURCE --vcp=inputSelect"
    else
      log "ERROR" "Unknown DDC method: $DDC_METHOD"
      return 2
    fi
    return $?
  fi

  if [[ "$DDC_BACKEND" != "ddcctl" ]]; then
    log "ERROR" "Unknown DDC backend: $DDC_BACKEND"
    return 2
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    run_shell_command "display switch" "ddcctl -d $DISPLAY_INDEX -i $INPUT_SOURCE"
    return $?
  fi

  if ! command -v ddcctl >/dev/null 2>&1; then
    log "ERROR" "ddcctl not found. Install it with: brew install ddcctl"
    log "ERROR" "Or pass a custom command with --ddc-command or DDC_COMMAND."
    return 127
  fi

  local ddcctl_path
  ddcctl_path="$(command -v ddcctl)"
  run_shell_command "display switch" "${(q)ddcctl_path} -d $DISPLAY_INDEX -i $INPUT_SOURCE"
}

switch_logitech() {
  if [[ "$LOGI_ENABLED" != "1" ]]; then
    log "WARN" "Logitech switch disabled; skipped."
    return 0
  fi

  if [[ -z "$LOGI_COMMAND" ]]; then
    local logi_script="$ROOT_DIR/scripts/switch-logitech-to-windows-macos.sh"
    # DP has already been verified. An explicit wake delay opts back
    # into the serial keyboard-first path.
    if [[ "$DDC_METHOD" == samsung && "$LOGI_TARGET_CHANNEL" == 1 && "${INTER_DEVICE_DELAY:-0}" == 0 ]]; then
      local -x INTER_DEVICE_DELAY=0 LOGI_PARALLEL=1
      log "INFO" "Parallel keyboard and mouse switch on independent HID interfaces"
    else
      log "INFO" "Keyboard to mouse delay: ${INTER_DEVICE_DELAY:-3}s"
    fi
    if [[ "$DRY_RUN" == "1" ]]; then
      /bin/zsh "$logi_script" --target-channel "$LOGI_TARGET_CHANNEL" --dry-run
      return $?
    fi
    local default_logi="/bin/zsh ${(q)logi_script} --target-channel ${(q)LOGI_TARGET_CHANNEL}"
    run_shell_command "Logitech switch" "$default_logi"
    local exit_code=$?
    if [[ "$exit_code" -ne 0 ]]; then
      log "ERROR" "Logitech switch failed."
    fi
    return "$exit_code"
  fi

  run_shell_command "Logitech switch" "$LOGI_COMMAND"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --display)
      DISPLAY_INDEX="$2"
      shift 2
      ;;
    --input)
      INPUT_SOURCE="$2"
      shift 2
      ;;
    --lg-alt-input)
      LG_ALT_INPUT_SOURCE="$2"
      shift 2
      ;;
    --backend)
      DDC_BACKEND="$2"
      shift 2
      ;;
    --method)
      DDC_METHOD="$2"
      shift 2
      ;;
    --ddc-command)
      DDC_COMMAND="$2"
      shift 2
      ;;
    --logi-command)
      LOGI_COMMAND="$2"
      shift 2
      ;;
    --no-logi)
      LOGI_ENABLED="0"
      shift
      ;;
    --logi-channel)
      LOGI_TARGET_CHANNEL="$2"
      shift 2
      ;;
    --display-first)
      DISPLAY_FIRST="1"
      shift
      ;;
    --dry-run)
      DRY_RUN="1"
      shift
      ;;
    --setup-samsung)
      [[ $# == 2 && "$DRY_RUN" != 1 ]] || exit 2
      samsung_input --setup "$2"
      exit $?
      ;;
    --check-display)
      CHECK_DISPLAY=1
      shift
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

if [[ "$DISPLAY_INDEX" != <1-999> && -z "$DDC_COMMAND" ]]; then
  log "ERROR" "Expected a numeric display index"
  exit 2
fi
prepare_display || exit $?
[[ "$CHECK_DISPLAY" == 1 ]] && exit 0
log "INFO" "manual switch to Windows started"
log "INFO" "display=$DISPLAY_INDEX input=$INPUT_SOURCE lg_alt_input=$LG_ALT_INPUT_SOURCE backend=$DDC_BACKEND method=$DDC_METHOD display_first=$DISPLAY_FIRST dry_run=$DRY_RUN"

display_ok=0
logi_ok=0

if [[ "$DISPLAY_FIRST" == "1" ]]; then
  # Validate the devices before hiding the Mac. The original signed helper
  # also validates them again immediately before issuing CHANGE_HOST.
  if [[ "$DDC_METHOD" == samsung && "$LOGI_ENABLED" == 1 && "$DRY_RUN" != 1 && -z "$LOGI_COMMAND" ]]; then
    logi_check="$ROOT_DIR/scripts/switch-logitech-to-windows-macos.sh"
    run_shell_command "Logitech preflight" "/bin/zsh ${(q)logi_check} --check" || exit 1
  fi
  switch_display
  display_ok=$?
  if [[ "$display_ok" != 0 ]]; then
    log "ERROR" "Display switch failed. No Logitech changes sent."
    if [[ "$DDC_METHOD" == samsung ]]; then
      [[ "$display_ok" == 20 ]] && exit 20
      restore_mac
      exit 21
    fi
    exit 1
  fi
  switch_logitech
  logi_ok=$?
  if [[ "$logi_ok" != 0 && "$DDC_METHOD" == samsung ]]; then
    restore_mac
  fi
else
  switch_logitech
  logi_ok=$?
  if [[ "$logi_ok" -ne 0 ]]; then
    log "ERROR" "Display left unchanged because Logitech switch failed."
    exit 1
  fi
  switch_display
  display_ok=$?
fi

if [[ "$display_ok" -eq 0 && "$logi_ok" -eq 0 ]]; then
  if [[ "$DDC_METHOD" == samsung && "$DRY_RUN" != 1 && "$MOUSE_BLUETOOTH" == 1 &&
        "$KEYBOARD_RECEIVER" == 1 && "$LOGI_TARGET_CHANNEL" == 1 && -x "$RETURN_HELPER" ]]; then
    log "INFO" "Watching for both devices to return to Mac."
    "$RETURN_HELPER" --watch-return </dev/null >>"$LOG_PATH" 2>&1 &!
  fi
  log "ACTION" "manual switch to Windows finished"
  exit 0
fi

log "ERROR" "manual switch to Windows finished with errors: logitech=$logi_ok display=$display_ok"
exit 1
