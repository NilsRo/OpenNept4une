#!/usr/bin/env bash
# Purpose: Robust power-loss monitor with boot-grace and confirmation safeguards.

set -euo pipefail

# ===== Configuration =====
DEBUG="${DEBUG:-false}"
SAFE_TEST_MODE="${SAFE_TEST_MODE:-true}"
ENABLE_SHUTDOWN="${ENABLE_SHUTDOWN:-false}"
CHIP="${CHIP:-gpiochip1}"
LINE_SUPERCAP="${LINE_SUPERCAP:-21}"
LINE_PWRLOSS="${LINE_PWRLOSS:-10}"   # rising = loss
LINE_PWRGOOD="${LINE_PWRGOOD:-19}"   # falling = loss
WATCH_PWRGOOD="${WATCH_PWRGOOD:-false}"
LOG_TAG="${LOG_TAG:-power_monitor}"
BOOT_GRACE_SECONDS="${BOOT_GRACE_SECONDS:-30}"
VERIFY_SAMPLES="${VERIFY_SAMPLES:-9}"
VERIFY_INTERVAL_MS="${VERIFY_INTERVAL_MS:-100}"
VERIFY_CONSECUTIVE="${VERIFY_CONSECUTIVE:-7}"
DEBOUNCE="${DEBOUNCE:-100ms}"
GLITCH_BACKOFF_MAX="${GLITCH_BACKOFF_MAX:-30}"

log() { echo "$1" | systemd-cat -t "$LOG_TAG" -p info; echo "$1" >&2; }
die() { log "ERROR: $*"; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command '$1' not found"; }
ms_sleep() { python3 - "$1" <<'PY'
import sys, time
try:
    time.sleep(int(sys.argv[1]) / 1000.0)
except ValueError:
    time.sleep(0)
PY
}

need_cmd gpioinfo; need_cmd gpioget; need_cmd gpioset; need_cmd gpiomon; need_cmd systemctl
[ "$(id -u)" -eq 0 ] || die "This script must be run as root"

log "Detected libgpiod: $(gpioinfo --version 2>&1 | head -n1)"
if [ "$SAFE_TEST_MODE" = "true" ] || [ "$ENABLE_SHUTDOWN" != "true" ]; then
  log "SAFE TEST MODE: shutdown is disabled (set SAFE_TEST_MODE=false and ENABLE_SHUTDOWN=true only after validation)"
fi

USE_V2=false
if gpioget --help 2>&1 | grep -q '\-c, \-\-chip'; then
  USE_V2=true; log "Using libgpiod v2 tool syntax"
else
  log "Using libgpiod v1 tool syntax"
fi

DEBOUNCE_ARGS=()
if $USE_V2 && [ -n "$DEBOUNCE" ] && gpiomon --help 2>&1 | grep -q -- '--debounce-period'; then
  DEBOUNCE_ARGS=(--debounce-period "$DEBOUNCE")
fi

MON_PIDS=()
SUPERCAP_PID=""
cleanup() {
  for p in "${MON_PIDS[@]:-}"; do kill "$p" >/dev/null 2>&1 || true; done
  if [ -n "$SUPERCAP_PID" ] && kill -0 "$SUPERCAP_PID" >/dev/null 2>&1; then
    kill "$SUPERCAP_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

enable_supercap() {
  if $USE_V2; then
    gpioset -c "$CHIP" --daemonize "${LINE_SUPERCAP}=1"
    sleep 0.2
    SUPERCAP_PID="$(pgrep -n -x gpioset || true)"
  else
    gpioset "$CHIP" "${LINE_SUPERCAP}=1" &
    SUPERCAP_PID=$!
  fi
  log "Super-capacitor charging enabled (GPIO ${LINE_SUPERCAP}=HIGH)"
}

read_states() {
  local out pl pg
  if $USE_V2; then
    out="$(gpioget -c "$CHIP" "$LINE_PWRLOSS" "$LINE_PWRGOOD" 2>&1)" || true
  else
    out="$(gpioget "$CHIP" "$LINE_PWRLOSS" "$LINE_PWRGOOD" 2>&1)" || true
  fi

  if $USE_V2; then
    if echo "$out" | grep -Eq '("'"${LINE_PWRLOSS}"'"|'"${CHIP}"'[[:space:]]+'"${LINE_PWRLOSS}"')=active'; then pl=1
    elif echo "$out" | grep -Eq '("'"${LINE_PWRLOSS}"'"|'"${CHIP}"'[[:space:]]+'"${LINE_PWRLOSS}"')=inactive'; then pl=0
    else pl=2; fi
    if echo "$out" | grep -Eq '("'"${LINE_PWRGOOD}"'"|'"${CHIP}"'[[:space:]]+'"${LINE_PWRGOOD}"')=active'; then pg=1
    elif echo "$out" | grep -Eq '("'"${LINE_PWRGOOD}"'"|'"${CHIP}"'[[:space:]]+'"${LINE_PWRGOOD}"')=inactive'; then pg=0
    else pg=2; fi
  else
    read -r pl pg <<<"$out" || true
    [[ "$pl" =~ ^[01]$ ]] || pl=2
    [[ "$pg" =~ ^[01]$ ]] || pg=2
  fi
  echo "$pl $pg"
}

PL_OK=true
PG_OK=$WATCH_PWRGOOD
is_loss() { { $PL_OK && [ "$1" = "1" ]; } || { $PG_OK && [ "$2" = "0" ]; }; }

start_monitors() {
  MON_PIDS=()
  if $USE_V2; then
    gpiomon -c "$CHIP" --edges=rising -n 1 "${DEBOUNCE_ARGS[@]}" "$LINE_PWRLOSS" & local pid1=$!
    MON_PIDS+=("$pid1")
    local pid2=""
    if $PG_OK; then
      gpiomon -c "$CHIP" --edges=falling -n 1 "${DEBOUNCE_ARGS[@]}" "$LINE_PWRGOOD" & pid2=$!
      MON_PIDS+=("$pid2")
    fi
    sleep 0.1
    if ! kill -0 "$pid1" 2>/dev/null || { [ -n "$pid2" ] && ! kill -0 "$pid2" 2>/dev/null; }; then
      die "Failed to start v2 monitors"
    fi
  else
    gpiomon --num-events=1 --rising-edge "$CHIP" "$LINE_PWRLOSS" & MON_PIDS+=("$!")
    if $PG_OK; then gpiomon --num-events=1 --falling-edge "$CHIP" "$LINE_PWRGOOD" & MON_PIDS+=("$!"); fi
  fi
  log "Monitors armed: PWRLOSS(${LINE_PWRLOSS})$($PG_OK && echo " PWRGOOD(${LINE_PWRGOOD})")"
}

stop_monitors() {
  local p
  for p in "${MON_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" >/dev/null 2>&1 || true; done
  for p in "${MON_PIDS[@]:-}"; do [ -n "$p" ] && wait "$p" 2>/dev/null || true; done
  MON_PIDS=()
}

wait_any_event() {
  if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then wait -n "${MON_PIDS[@]}" 2>/dev/null || true
  else wait 2>/dev/null || true; fi
}

verify_loss() {
  local cnt=0 consecutive=0 max_consecutive=0 pl pg
  log "Verifying candidate power loss (${VERIFY_CONSECUTIVE}/${VERIFY_SAMPLES} required consecutive)"
  while [ "$cnt" -lt "$VERIFY_SAMPLES" ]; do
    read -r pl pg < <(read_states)
    if is_loss "$pl" "$pg"; then
      consecutive=$((consecutive+1)); [ "$consecutive" -gt "$max_consecutive" ] && max_consecutive=$consecutive
    else
      consecutive=0
    fi
    log "Verification sample $((cnt+1))/${VERIFY_SAMPLES}: PWRLOSS=${pl} PWRGOOD=${pg}, consecutive=${consecutive}"
    cnt=$((cnt+1))
    [ "$cnt" -lt "$VERIFY_SAMPLES" ] && ms_sleep "$VERIFY_INTERVAL_MS"
  done
  [ "$max_consecutive" -ge "$VERIFY_CONSECUTIVE" ]
}

handle_power_cut() {
  if [ "$SAFE_TEST_MODE" != "true" ] && [ "$ENABLE_SHUTDOWN" = "true" ] && [ "$DEBUG" != "true" ]; then
    log "Power loss verified. Initiating safe shutdown"
    systemctl poweroff
  else
    log "POWER LOSS VERIFIED: shutdown suppressed by safe test mode"
  fi
}

enable_supercap
sleep 0.5
read -r pl pg < <(read_states)
log "Initial states — PWRLOSS(${LINE_PWRLOSS})=${pl}, PWRGOOD(${LINE_PWRGOOD})=${pg}"

if [ "$pl" = "0" ] && { ! $PG_OK || [ "$pg" = "1" ]; }; then
  log "Pins in stable state. Boot grace period: ${BOOT_GRACE_SECONDS}s"
else
  log "Unexpected initial state; ignoring abnormal PWRLOSS/PWRGOOD lines for this run"
  [ "$pl" = "0" ] || PL_OK=false
  if $PG_OK && [ "$pg" != "1" ]; then PG_OK=false; fi
  $PL_OK || $PG_OK || die "No valid power-loss line remains; safe shutdown disabled"
fi

sleep "$BOOT_GRACE_SECONDS"
log "Boot grace complete; monitoring for verified power loss"

backoff=0
last_glitch=-1000
safe_mode_latched=false
while true; do
  read -r pl pg < <(read_states)
  if ! is_loss "$pl" "$pg"; then
    start_monitors
    wait_any_event
    stop_monitors
  fi

  if verify_loss; then
    handle_power_cut
    if [ "$SAFE_TEST_MODE" = "true" ] || [ "$ENABLE_SHUTDOWN" != "true" ]; then
      safe_mode_latched=true
      log "SAFE TEST: latched monitoring disabled; no further shutdown attempts"
      while true; do sleep 3600; done
    fi
    break
  fi

  [ $((SECONDS-last_glitch)) -gt 60 ] && backoff=0
  last_glitch=$SECONDS
  if [ "$backoff" -gt 0 ]; then
    log "Glitch ignored; re-arming in ${backoff}s"
    sleep "$backoff"
  else
    log "Glitch ignored; re-arming immediately"
  fi
  backoff=$((backoff == 0 ? 1 : backoff*2))
  [ "$backoff" -gt "$GLITCH_BACKOFF_MAX" ] && backoff=$GLITCH_BACKOFF_MAX
done
