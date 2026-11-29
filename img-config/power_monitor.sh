#!/usr/bin/env bash
# Purpose: Robust power-loss monitor with correct v1/v2 semantics and debounce.

set -euo pipefail

# ===== Configuration =====
DEBUG="${DEBUG:-false}"
CHIP="${CHIP:-gpiochip1}"
LINE_SUPERCAP="${LINE_SUPERCAP:-21}"
LINE_PWRLOSS="${LINE_PWRLOSS:-10}"   # rising = loss
LINE_PWRGOOD="${LINE_PWRGOOD:-19}"   # falling = loss
# GPIO1_C3 (line 19) is HOST-PW_DET on the ZNP K1 schematic: the MT_DET1 filament-sensor
# signal (via R379), not a supply rail. It drops on power loss only because the sensor
# pull-up loses power, and it also drops on filament runout/unload. Line 10
# (HOST-BREAK_SAVE_DET) is the optocoupler on the 24 V input and is the real detector.
WATCH_PWRGOOD="${WATCH_PWRGOOD:-false}"
LOG_TAG="${LOG_TAG:-power_monitor}"
VERIFY_SAMPLES="${VERIFY_SAMPLES:-5}"
VERIFY_INTERVAL_MS="${VERIFY_INTERVAL_MS:-40}"
DEBOUNCE="${DEBOUNCE:-20ms}"          # v2 gpiomon only; empty disables
GLITCH_BACKOFF_MAX="${GLITCH_BACKOFF_MAX:-10}"  # seconds between re-arms after repeated glitches

# ===== Helpers =====
log() { echo "$1" | systemd-cat -t "$LOG_TAG" -p info; echo "$1" >&2; }
die() { log "ERROR: $*"; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command '$1' not found"; }
ms_sleep() { python3 - <<PY || sleep 0
import time; time.sleep(${1}/1000.0)
PY
}

# ===== Pre-flight =====
need_cmd gpioinfo; need_cmd gpioget; need_cmd gpioset; need_cmd gpiomon; need_cmd systemctl
[ "$(id -u)" -eq 0 ] || die "This script must be run as root"
[[ "$DEBUG" == true || "$DEBUG" == false ]] || die "DEBUG must be true or false (got '$DEBUG')"
[[ "$WATCH_PWRGOOD" == true || "$WATCH_PWRGOOD" == false ]] || die "WATCH_PWRGOOD must be true or false (got '$WATCH_PWRGOOD')"
[[ "$VERIFY_SAMPLES" =~ ^[1-9][0-9]*$ ]] || die "VERIFY_SAMPLES must be a positive integer (got '$VERIFY_SAMPLES')"
[[ "$VERIFY_INTERVAL_MS" =~ ^[0-9]+$ ]] || die "VERIFY_INTERVAL_MS must be a non-negative integer (got '$VERIFY_INTERVAL_MS')"
[[ "$GLITCH_BACKOFF_MAX" =~ ^[1-9][0-9]*$ ]] || die "GLITCH_BACKOFF_MAX must be a positive integer (got '$GLITCH_BACKOFF_MAX')"
for line in "$LINE_SUPERCAP" "$LINE_PWRLOSS" "$LINE_PWRGOOD"; do
  [[ "$line" =~ ^[0-9]+$ ]] || die "GPIO line offsets must be non-negative integers (got '$line')"
done

log "Detected libgpiod: $(gpioinfo --version 2>&1 | head -n1)"
log "Configuration: chip=$CHIP supercap=$LINE_SUPERCAP PWRLOSS=$LINE_PWRLOSS(rising) PWRGOOD=$LINE_PWRGOOD(falling) WATCH_PWRGOOD=$WATCH_PWRGOOD DEBUG=$DEBUG samples=$VERIFY_SAMPLES interval=${VERIFY_INTERVAL_MS}ms debounce=${DEBOUNCE:-disabled} glitch_backoff_max=${GLITCH_BACKOFF_MAX}s"
$DEBUG && log "===== DEBUG MODE (no destructive ops) ====="

# Detect v2 tool syntax
USE_V2=false
if gpioget --help 2>&1 | grep -q '\-c, \-\-chip'; then
  USE_V2=true; log "Using libgpiod v2 tool syntax"
else
  USE_V2=false; log "Using libgpiod v1 tool syntax"
fi

# Debounce filters sub-${DEBOUNCE} pulses that otherwise trigger a verify cycle (v2 only)
DEBOUNCE_ARGS=()
if $USE_V2 && [ -n "$DEBOUNCE" ] && gpiomon --help 2>&1 | grep -q -- '--debounce-period'; then
  DEBOUNCE_ARGS=(--debounce-period "$DEBOUNCE")
  log "gpiomon debounce enabled: $DEBOUNCE"
elif [ -n "$DEBOUNCE" ]; then
  log "gpiomon debounce unavailable for this libgpiod/tool version; relying on sample verification"
fi

# Log GPIO line ownership, direction, consumer, and active state for wiring/debugging.
log_gpioinfo() {
  local info line
  if $USE_V2; then info="$(gpioinfo -c "$CHIP" 2>&1)" || true
  else info="$(gpioinfo "$CHIP" 2>&1)" || true; fi
  for line in "$LINE_SUPERCAP" "$LINE_PWRLOSS" "$LINE_PWRGOOD"; do
    local detail
    detail="$(printf '%s\n' "$info" | grep -E "line[[:space:]]+$line:" || true)"
    if [ -n "$detail" ]; then log "GPIO diagnostic: $detail"
    else log "WARNING: gpioinfo has no entry matching line $line on $CHIP; raw output: $info"; fi
  done
}
log_gpioinfo

# Track background processes for cleanup
MON_PIDS=()
SUPERCAP_PID=""

cleanup() {
  # Kill monitors on exit
  for p in "${MON_PIDS[@]:-}"; do
    kill "$p" >/dev/null 2>&1 || true
  done
  # Kill supercap holder if it exists
  if [ -n "${SUPERCAP_PID}" ] && kill -0 "$SUPERCAP_PID" >/dev/null 2>&1; then
    kill "$SUPERCAP_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# ===== Supercap enable =====
enable_supercap() {
  if $DEBUG; then
    log "[DEBUG] gpioset ${CHIP} ${LINE_SUPERCAP}=1 (no-op)"
    return
  fi

  if $USE_V2; then
    # v2: daemonize mode keeps the line held
    gpioset -c "$CHIP" --daemonize "${LINE_SUPERCAP}=1"
    sleep 0.2  # Give daemon time to fork
    # Try to find PID (best-effort for cleanup)
    SUPERCAP_PID="$(pgrep -n -x gpioset || true)"
    log "Super-capacitor charging enabled (GPIO ${LINE_SUPERCAP} HIGH) [v2 daemonized, pid=${SUPERCAP_PID:-unknown}]"
  else
    # v1: Run gpioset in background to HOLD the line
    gpioset "$CHIP" "${LINE_SUPERCAP}=1" &
    SUPERCAP_PID=$!
    log "Super-capacitor charging enabled (GPIO ${LINE_SUPERCAP} HIGH) [v1, pid=${SUPERCAP_PID}]"
  fi
}

# ===== Read states =====
read_states() {
  local out rc pl pg
  if $DEBUG; then
    if $USE_V2; then out="\"${LINE_PWRLOSS}\"=inactive \"${LINE_PWRGOOD}\"=active"
    else out="0 1"; fi
  else
    # Retain and report command failures instead of silently turning them into a pin state.
    if $USE_V2; then
      if out="$(gpioget -c "$CHIP" "$LINE_PWRLOSS" "$LINE_PWRGOOD" 2>&1)"; then rc=0; else rc=$?; fi
    else
      if out="$(gpioget "$CHIP" "$LINE_PWRLOSS" "$LINE_PWRGOOD" 2>&1)"; then rc=0; else rc=$?; fi
    fi
    if [ "$rc" -ne 0 ]; then log "WARNING: gpioget failed (exit=$rc, chip=$CHIP, lines=$LINE_PWRLOSS,$LINE_PWRGOOD): $out"; fi
  fi

  if $USE_V2; then
    # Handle both "LINE"=state and chip LINE=state formats
    if echo "$out" | grep -Eq "(\"${LINE_PWRLOSS}\"|${CHIP}[[:space:]]+${LINE_PWRLOSS})=active"; then pl=1
    elif echo "$out" | grep -Eq "(\"${LINE_PWRLOSS}\"|${CHIP}[[:space:]]+${LINE_PWRLOSS})=inactive"; then pl=0
    else
      log "WARNING: Could not parse PWRLOSS line $LINE_PWRLOSS from gpioget output: $out"
      pl=2
    fi

    if echo "$out" | grep -Eq "(\"${LINE_PWRGOOD}\"|${CHIP}[[:space:]]+${LINE_PWRGOOD})=active"; then pg=1
    elif echo "$out" | grep -Eq "(\"${LINE_PWRGOOD}\"|${CHIP}[[:space:]]+${LINE_PWRGOOD})=inactive"; then pg=0
    else
      log "WARNING: Could not parse PWRGOOD line $LINE_PWRGOOD from gpioget output: $out"
      pg=2
    fi
  else
    pl=""; pg=""
    read -r pl pg <<<"$out" || true
    if ! [[ "$pl" =~ ^[01]$ && "$pg" =~ ^[01]$ ]]; then
      log "WARNING: Could not parse GPIO states for lines $LINE_PWRLOSS,$LINE_PWRGOOD from gpioget output: $out"
      pl=2; pg=2
    fi
  fi

  echo "$pl $pg"
}

# ===== Monitors (per-line, correct polarity) =====
start_monitors() {
  MON_PIDS=()
  local pid_pl="" pid_pg="" description=""

  # Never arm a line that was invalid at startup (or is configured not to be watched).
  if ! $PL_OK && ! $PG_OK; then
    log "No valid power-loss lines are enabled; not starting GPIO monitors."
    return 1
  fi

  if $DEBUG; then
    $PL_OK && description="PWRLOSS(rising)"
    $PG_OK && { [ -n "$description" ] && description+=", "; description+="PWRGOOD(falling)"; }
    log "[DEBUG] would start: gpiomon $description on $CHIP"
    return 0
  fi

  if $USE_V2; then
    # v2: separate invocations for different edge directions
    if $PL_OK; then
      gpiomon -c "$CHIP" --edges=rising -n 1 "${DEBOUNCE_ARGS[@]}" "$LINE_PWRLOSS" &
      pid_pl=$!
      MON_PIDS+=("$pid_pl")
    fi
    if $PG_OK; then
      gpiomon -c "$CHIP" --edges=falling -n 1 "${DEBOUNCE_ARGS[@]}" "$LINE_PWRGOOD" &
      pid_pg=$!
      MON_PIDS+=("$pid_pg")
    fi

    # Verify monitors started
    sleep 0.1
    if { [ -n "$pid_pl" ] && ! kill -0 "$pid_pl" 2>/dev/null; } || { [ -n "$pid_pg" ] && ! kill -0 "$pid_pg" 2>/dev/null; }; then
      log_gpioinfo
      die "Failed to start v2 monitors (PWRLOSS pid=${pid_pl:-disabled}, PWRGOOD pid=${pid_pg:-disabled}); check prior gpiomon errors and GPIO line ownership"
    fi

    [ -n "$pid_pl" ] && description="PWRLOSS(${LINE_PWRLOSS} rising pid=$pid_pl)"
    if [ -n "$pid_pg" ]; then
      [ -n "$description" ] && description+=" "
      description+="PWRGOOD(${LINE_PWRGOOD} falling pid=$pid_pg)"
    fi
    log "Monitors started: chip=$CHIP $description debounce=${DEBOUNCE_ARGS[*]:-disabled}"
  else
    if $PL_OK; then
      gpiomon --num-events=1 --rising-edge "$CHIP" "$LINE_PWRLOSS" &
      pid_pl=$!
      MON_PIDS+=("$pid_pl")
    fi
    if $PG_OK; then
      gpiomon --num-events=1 --falling-edge "$CHIP" "$LINE_PWRGOOD" &
      pid_pg=$!
      MON_PIDS+=("$pid_pg")
    fi
    $PL_OK && description="PWRLOSS(${LINE_PWRLOSS} rising)"
    if $PG_OK; then
      [ -n "$description" ] && description+=" and "
      description+="PWRGOOD(${LINE_PWRGOOD} falling)"
    fi
    log "Monitors started: chip=$CHIP $description, PIDs: ${MON_PIDS[*]}"
  fi
}

wait_any_event() {
  if $DEBUG; then
    log "[DEBUG] simulate waiting 30s"
    sleep 30
    return 0
  fi

  # Bash 4.3+ returns when any one-shot monitor exits. Older Bash waits for all;
  # use a polling loop so an edge on either pin is handled promptly.
  if [ "${BASH_VERSINFO[0]}" -ge 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 3 ]; }; then
    wait -n "${MON_PIDS[@]}"
  else
    while :; do
      local p
      for p in "${MON_PIDS[@]}"; do
        if ! kill -0 "$p" 2>/dev/null; then
          wait "$p"
          return $?
        fi
      done
      sleep 0.05
    done
  fi
}

# The monitor that did not fire still holds its line, so stop and reap monitors before sampling.
stop_monitors() {
  local p
  for p in "${MON_PIDS[@]:-}"; do
    if [ -n "$p" ]; then kill "$p" >/dev/null 2>&1 || true; fi
  done
  for p in "${MON_PIDS[@]:-}"; do
    if [ -n "$p" ]; then wait "$p" 2>/dev/null || true; fi
  done
  MON_PIDS=()
}

# A line that was not in its normal state at startup is ignored, so a board that idles
# that way (or a line that cannot be read) is never taken as a power cut.
PL_OK=true
PG_OK=$WATCH_PWRGOOD
is_loss() { { $PL_OK && [ "$1" = "1" ]; } || { $PG_OK && [ "$2" = "0" ]; }; }

# ===== Verify event (simple debounce/confirm) =====
verify_loss() {
  local ok=0 cnt=0
  log "Verifying power loss condition (PWRLOSS=$PL_OK, PWRGOOD=$PG_OK, samples=$VERIFY_SAMPLES, interval=${VERIFY_INTERVAL_MS}ms)..."

  while [ "$cnt" -lt "$VERIFY_SAMPLES" ]; do
    local pl pg
    read -r pl pg < <(read_states)
    if is_loss "$pl" "$pg"; then ok=$((ok+1)); fi
    $DEBUG && log "[DEBUG] Verification sample $((cnt+1))/$VERIFY_SAMPLES: PWRLOSS=$pl PWRGOOD=$pg loss=$(is_loss "$pl" "$pg" && echo yes || echo no)"
    cnt=$((cnt+1))
    [ "$cnt" -lt "$VERIFY_SAMPLES" ] && ms_sleep "$VERIFY_INTERVAL_MS"
  done

  log "Verification: ${ok}/${VERIFY_SAMPLES} samples confirmed loss (required=$(( (VERIFY_SAMPLES+1)/2 )))"
  # Require majority true
  [ "$ok" -ge $(( (VERIFY_SAMPLES+1)/2 )) ]
}

handle_power_cut() {
  log "Power loss verified. Initiating safe shutdown..."
  if $DEBUG; then
    log "[DEBUG] Would execute: systemctl poweroff"
  else
    systemctl poweroff
  fi
  # Don't exit in real mode - let systemd handle it
  $DEBUG && exit 0
}

# ===== Main =====
enable_supercap

# Give supercap a moment to stabilize
sleep 0.5

read -r pl pg < <(read_states)
log "Initial states — chip=$CHIP PWRLOSS(line $LINE_PWRLOSS)=$pl, PWRGOOD(line $LINE_PWRGOOD)=$pg"

$PG_OK || log "PWRGOOD(${LINE_PWRGOOD}) not watched (WATCH_PWRGOOD=false); using PWRLOSS(${LINE_PWRLOSS}) only."

if [ "$pl" = "0" ] && { ! $PG_OK || [ "$pg" = "1" ]; }; then
  log "Pins in expected stable state. Starting monitors."
else
  log "WARNING: Unexpected initial state (PWRLOSS=${pl}, PWRGOOD=${pg}); checking GPIO configuration and disabling only lines without a valid normal level."
  [ "$pl" = "0" ] || { PL_OK=false; log "WARNING: Ignoring PWRLOSS(${LINE_PWRLOSS}) for power-loss detection (startup value=$pl)."; }
  if $PG_OK && [ "$pg" != "1" ]; then PG_OK=false; log "WARNING: Ignoring PWRGOOD(${LINE_PWRGOOD}) for power-loss detection (startup value=$pg)."; fi
  $PL_OK || $PG_OK || log "WARNING: No power-loss line is being watched; safe shutdown is disabled."
fi

backoff=0
last_glitch=-1000
while true; do
  # An edge between verification and re-arming would be missed; check the level instead
  read -r pl pg < <(read_states)
  if ! $PL_OK && ! $PG_OK; then
    log "No valid power-loss lines are enabled; monitor startup is disabled. Rechecking in 60s."
    sleep 60
    continue
  fi
  if ! is_loss "$pl" "$pg"; then
    start_monitors
    event_status=0
    wait_any_event || event_status=$?
    log "Monitor wait ended (status=$event_status; zero usually indicates a GPIO edge, non-zero may indicate a gpiomon/monitor error)."
    stop_monitors
  else
    log "Loss level already active before arming (PWRLOSS=$pl, PWRGOOD=$pg); verifying without starting edge monitors."
  fi

  if verify_loss; then
    handle_power_cut
    break
  fi

  [ $(( SECONDS - last_glitch )) -gt 60 ] && backoff=0
  last_glitch=$SECONDS
  if [ "$backoff" -gt 0 ]; then
    log "Glitch or unconfirmed monitor event ignored. Re-arming monitors in ${backoff}s."
    sleep "$backoff"
  else
    log "Glitch or unconfirmed monitor event ignored. Re-arming monitors."
  fi
  backoff=$(( backoff == 0 ? 1 : backoff * 2 ))
  [ "$backoff" -gt "$GLITCH_BACKOFF_MAX" ] && backoff=$GLITCH_BACKOFF_MAX
done
