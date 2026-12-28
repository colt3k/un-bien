#!/usr/bin/env bash
#
# unbien.sh — one control surface for the whole deployment.
#
# The pieces of an un-bien machine are supervised by different mechanisms —
# launchd/systemd units for the relay and the page, the launcher daemon's own
# unit, and (when nobody installed the service) the component's own process —
# so "what is actually up right now?" meant running four scripts and
# cross-reading lsof against launchctl. This answers that in one screen, and
# starts, stops, installs and uninstalls all of it in one command.
#
# WHAT IT MANAGES
#   relay      WebSocket relay          :3000   unit: com.georgeharker.unbien.relay / unbien-relay.service
#   web        the page (vite preview)  :4173   unit: com.georgeharker.unbien.web  / unbien-web.service
#   launcher   launch-from-phone daemon (none)  unit: com.georgeharker.unbien.launcher / unbien-launcher.service
# It also REPORTS but never manages: the pi extension (loaded per pi session —
# no daemon) and the tailscale serve edge (scripts/https.sh owns that).
#
# THE MODE FOLLOWS THE INSTALL
# Each component has exactly one of two shapes, and start/stop follow it:
#
#   unit installed            unit NOT installed
#   ─────────────────────     ─────────────────────────────────────────────
#   start: service            start: standalone — the component's own process,
#          (no-op if running)        nohup'd, appended to the SAME log the
#   stop:  boot out           service would use, unsupervised (gone at
#          (no-op if stopped)        reboot; `install` fixes that)
#                                     stop: kill it (no-op if not running)
#
# Mixed states are handled, not hoped for: `start` refuses to put a service
# next to a running standalone (the port or control room would conflict —
# stop first); `stop` takes down whichever shape is actually running;
# `install` stops standalones so the service can take over; `uninstall`
# leaves nothing running.
#
# Usage:
#   scripts/unbien.sh status              # default
#   scripts/unbien.sh start               # all three up (service or standalone)
#   scripts/unbien.sh stop                # all three down (service or standalone)
#   scripts/unbien.sh install             # all three as user services
#   scripts/unbien.sh uninstall           # remove all three services
#
# Flags:
#   --dry-run    print what would run, change nothing (status is already read-only)
#   --backend B  launchd | systemd  (default per OS; UNBIEN_SERVICE_BACKEND too)
#   -h|--help
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WEB="$ROOT/web-client"
STATE_DIR="${UNBIEN_STATE_DIR:-$HOME/.local/state/un-bien}"

RELAY_PORT="${UNBIEN_RELAY_PORT:-3000}"
WEB_PORT="${UNBIEN_WEB_PORT:-4173}"

RELAY_LABEL="com.georgeharker.unbien.relay"
WEB_LABEL="com.georgeharker.unbien.web"
LAUNCHER_LABEL="com.georgeharker.unbien.launcher"
RELAY_UNIT="unbien-relay.service"
WEB_UNIT="unbien-web.service"
LAUNCHER_UNIT="unbien-launcher.service"
SYSTEMD_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
LAUNCHER_JS="$ROOT/extension/dist/bin/launcher.js"

case "$(uname -s)" in
  Darwin) BACKEND_DEFAULT="launchd" ;;
  Linux) BACKEND_DEFAULT="systemd" ;;
  *) BACKEND_DEFAULT="" ;;
esac
BACKEND="${UNBIEN_SERVICE_BACKEND:-$BACKEND_DEFAULT}"

DRY=0

usage() { sed -n '3,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d'; }

say()  { printf '%s\n' "$*"; }
note() { printf '  %s\n' "$*"; }
ok()   { printf '✓ %s\n' "$*"; }
warn() { printf '! %s\n' "$*"; }
bad()  { printf '✗ %s\n' "$*"; }

require_backend() {
  case "$BACKEND" in
    launchd | systemd) return 0 ;;
    "")
      bad "unsupported OS ($(uname -s)) — this drives launchd or systemd-user."
      exit 1
      ;;
    *) bad "--backend must be launchd or systemd (got: $BACKEND)"; exit 1 ;;
  esac
}

# Every mutation goes through run(): under --dry-run it prints the exact
# command instead of executing it. Reads (status) never go through run().
run() {
  if [[ "$DRY" == 1 ]]; then
    say "  [dry-run] $*"
    return 0
  fi
  "$@"
}

# ── service inspection ─────────────────────────────────────────────────────
# One vocabulary for both backends: SVC_STATE is one of
#   running | stopped | not-loaded | starting | failed | disabled | masked |
#   not-installed
# SVC_PID when there is one, SVC_EXTRA for the backend's own words.

DOMAIN="gui/$(id -u)"

unit_path() { # label systemd-unit
  case "$BACKEND" in
    systemd) printf '%s/%s' "$SYSTEMD_DIR" "$2" ;;
    *) printf '%s/Library/LaunchAgents/%s.plist' "$HOME" "$1" ;;
  esac
}

LAUNCHD_DUMP=""
lfield() {
  local t=$'\t'"$1 = "
  awk -v t="$t" 'substr($0, 1, length(t)) == t { print substr($0, length(t) + 1); exit }' \
    <<<"$LAUNCHD_DUMP"
}

svc_inspect() { # label systemd-unit
  SVC_STATE="not-installed"
  SVC_PID=""
  SVC_EXTRA=""
  local upath; upath="$(unit_path "$1" "$2")"
  [[ -f "$upath" ]] || return 0
  case "$BACKEND" in
    systemd)
      local st pid result en
      st="$(systemctl --user is-active "$2" 2>/dev/null || true)"
      pid="$(systemctl --user show "$2" -p MainPID --value 2>/dev/null || true)"
      case "$st" in
        active) SVC_STATE="running"; SVC_PID="${pid:-}" ;;
        activating) SVC_STATE="starting" ;;
        failed)
          SVC_STATE="failed"
          result="$(systemctl --user show "$2" -p Result --value 2>/dev/null || true)"
          SVC_EXTRA="result=${result:-?}"
          ;;
        inactive | unknown)
          SVC_STATE="stopped"
          en="$(systemctl --user is-enabled "$2" 2>/dev/null || true)"
          if [[ "$en" == "masked" ]]; then
            SVC_STATE="masked"
          fi
          ;;
        *) SVC_STATE="${st:-unknown}" ;;
      esac
      ;;
    *)
      if ! launchctl print "$DOMAIN/$1" >/dev/null 2>&1; then
        # Absent AND disabled is its own shape: bootstrapping a disabled
        # label fails with a bare "5: Input/output error" that reads like a
        # corrupt plist. Name the real cause instead of guessing. (Capture
        # before grep: under pipefail, grep -q exiting early can SIGPIPE the
        # writer and turn a match into a pipeline failure.)
        local disabled_list
        disabled_list="$(launchctl print-disabled "$DOMAIN" 2>/dev/null || true)"
        if grep -q "\"$1\" => disabled" <<<"$disabled_list"; then
          SVC_STATE="disabled"
        else
          SVC_STATE="not-loaded"
        fi
        return 0
      fi
      LAUNCHD_DUMP="$(launchctl print "$DOMAIN/$1" 2>/dev/null || true)"
      local st pid last
      st="$(lfield state)"
      pid="$(lfield pid)"
      last="$(lfield 'last exit code')"
      case "$st" in
        running) SVC_STATE="running"; SVC_PID="${pid:-}" ;;
        "not running") SVC_STATE="stopped"; SVC_EXTRA="last exit code=${last:-?}" ;;
        "spawn scheduled") SVC_STATE="starting" ;;
        *) SVC_STATE="${st:-unknown}" ;;
      esac
      ;;
  esac
}

uptime_of() { # pid
  local p="${1:-}" out=""
  [[ -n "$p" && "$p" != "0" ]] || return 0
  out="$(ps -o etime= -p "$p" 2>/dev/null | tr -d ' ' || true)"
  printf '%s' "$out"
}

port_pid() { # port — empty when nothing listens
  lsof -nP -tiTCP:"$1" -sTCP:LISTEN 2>/dev/null | head -1 || true
}

relay_health() { curl -fsS -m 2 "http://127.0.0.1:$RELAY_PORT/health" 2>/dev/null || true; }

web_health() { # "code type" — 200+html is the only answer a browser accepts
  curl -sS -o /dev/null -w '%{http_code} %{content_type}' \
    -m 3 "http://127.0.0.1:$WEB_PORT/" 2>/dev/null || true
}

# ── standalone ─────────────────────────────────────────────────────────────
# "Standalone" = the component's own process, run by hand: nohup'd, appended
# to the same log the service would use, no supervision. Found by EXACT
# command-line path match — the service runs the same binary as a standalone
# does, so the service's pid is always subtracted before anything is called
# standalone. (No pid files: a pid file can go stale onto a recycled pid; a
# path match cannot — a reused pid running something else simply doesn't
# match.)

relay_bin() { # the binary a standalone relay runs: the installed copy, else the repo build
  if [[ -x "$HOME/.cargo/bin/unbien-relay" ]]; then
    printf '%s' "$HOME/.cargo/bin/unbien-relay"
  else
    printf '%s' "$ROOT/relay/target/release/unbien-relay"
  fi
}

# Pids whose command line contains the component's exact path — standalone OR
# service (callers subtract the service pid via standalone_pids).
component_pids() { # relay|web|launcher
  local -a pats
  case "$1" in
    relay) pats=("$HOME/.cargo/bin/unbien-relay" "$ROOT/relay/target/release/unbien-relay") ;;
    # Two shapes for the same server: the service execs vite canonically
    # (node_modules/vite/bin/vite.js); a standalone goes through pnpm, whose
    # shim resolves as node_modules/.bin/../vite/bin/vite.js. Matching only
    # one means status/stop miss the other — and `start` would spawn a
    # duplicate that strictPort silently refuses.
    web) pats=("$WEB/node_modules/vite/bin/vite.js preview"
               "$WEB/node_modules/.bin/../vite/bin/vite.js preview"
               "$WEB/node_modules/vite/bin/vite.js dev") ;;
    launcher) pats=("$LAUNCHER_JS") ;;
    *) return 0 ;;
  esac
  local pat out=""
  for pat in "${pats[@]}"; do
    out+="$(pgrep -f "${pat//./\\.}" 2>/dev/null || true)"$'\n'
  done
  printf '%s' "$out" | awk 'NF && !seen[$0]++'
}

# Standalone pids: the component's processes minus the service's own.
standalone_pids() { # component  service-pid(may be empty)
  local comp="$1" svc="${2:-}" pid out=""
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    if [[ -n "$svc" && "$pid" == "$svc" ]]; then
      continue
    fi
    out+="$pid"$'\n'
  done <<<"$(component_pids "$comp")"
  printf '%s' "$out" | awk 'NF'
}

spawn_standalone() { # log-name  argv...
  local log="$STATE_DIR/$1"; shift
  mkdir -p "$STATE_DIR"
  if [[ "$DRY" == 1 ]]; then
    say "  [dry-run] nohup $* >> $log 2>&1 &"
    return 0
  fi
  # nohup execs its command, so $! is the real process — except through a
  # wrapper script (start.sh execs pnpm, which spawns vite), which is why
  # detection is by command line and never by remembering $!. </dev/null so a
  # backgrounded daemon never reads the terminal's input.
  nohup "$@" >>"$log" 2>&1 </dev/null &
  say "  spawned pid $! — log: $log"
}

log_size() { # log-name -> byte count (0 when absent)
  local f="$STATE_DIR/$1"
  if [[ -f "$f" ]]; then
    wc -c <"$f" | tr -d ' '
  else
    printf '0'
  fi
}

new_log_tail() { # log-name  mark-bytes — lines appended since the mark
  tail -c +"$(( $2 + 1 ))" "$STATE_DIR/$1" 2>/dev/null | head -4 || true
}

# Kill standalone processes, reporting each (pid + command) so a stop is never
# a mystery. Returns 0 when something was found.
take_down_standalone() { # name  pids(newline-separated)
  local name="$1" pid cmd found=0 waited
  for pid in $2; do
    found=1
    cmd="$(ps -p "$pid" -o command= 2>/dev/null | cut -c1-60 | sed 's/^ *//')"
    if [[ "$DRY" == 1 ]]; then
      say "  [dry-run] kill $pid ($name — $cmd)"
      continue
    fi
    if ! kill "$pid" 2>/dev/null; then
      warn "could not kill $name (pid $pid — may have exited already)"
      continue
    fi
    ok "stopped $name (pid $pid — $cmd)"
    # Wait for it to actually exit before returning: the caller may be about
    # to bind the same port (install's takeover) or re-spawn the component,
    # and "stopped" that still holds :3000 for two more seconds is a lie.
    # SIGTERM first, then SIGKILL after ~3s — the systemd contract.
    waited=0
    while kill -0 "$pid" 2>/dev/null; do
      if ((waited >= 20)); then
        kill -9 "$pid" 2>/dev/null || true
        warn "$name (pid $pid) ignored SIGTERM — SIGKILL sent"
        break
      fi
      sleep 0.15
      waited=$((waited + 1))
    done
  done
  [[ "$found" == 1 ]]
}

# ── status ─────────────────────────────────────────────────────────────────
# RELAY_UP/WEB_UP/LAUNCHER_UP feed the summary; "up" counts a service OR a
# standalone process (flagged, because unsupervised means gone at reboot).

RELAY_UP=0
WEB_UP=0
LAUNCHER_UP=0

status_relay() {
  svc_inspect "$RELAY_LABEL" "$RELAY_UNIT"
  local upath pp up pids h
  upath="$(unit_path "$RELAY_LABEL" "$RELAY_UNIT")"
  say "relay"
  if [[ "$SVC_STATE" == "running" ]]; then
    up="$(uptime_of "$SVC_PID")"
    say "  how      service ($BACKEND $RELAY_LABEL)"
    say "  state    running — pid ${SVC_PID:-?}${up:+, up $up}"
    RELAY_UP=1
    pids=""
  else
    pids="$(standalone_pids relay "")"
    if [[ -n "$pids" ]]; then
      say "  how      standalone (${pids//$'\n'/, } — unsupervised)"
      if [[ "$SVC_STATE" == "not-installed" ]]; then
        say "  state    running, no unit installed — gone at reboot"
        note "install to supervise:  scripts/unbien.sh install"
      else
        say "  state    running by hand while the service is ${SVC_STATE}"
        note "start would begin a SECOND relay against :$RELAY_PORT — stop first"
      fi
      RELAY_UP=1
    elif [[ "$SVC_STATE" == "not-installed" ]]; then
      say "  how      —"
      say "  state    not running, no unit installed"
      note "start will run it standalone — install to supervise"
    else
      say "  how      service ($BACKEND $RELAY_LABEL)"
      say "  state    ${SVC_STATE}${SVC_EXTRA:+ — $SVC_EXTRA}"
      if [[ "$SVC_STATE" == "not-loaded" ]]; then
        note "unit installed, $BACKEND has not loaded it — scripts/unbien.sh start"
      elif [[ "$SVC_STATE" == "disabled" || "$SVC_STATE" == "masked" ]]; then
        note "the unit is ${SVC_STATE} in the service manager — start re-enables it"
      elif [[ "$BACKEND" == "launchd" && "$SVC_STATE" == "stopped" ]]; then
        warn "job is loaded but no process — launchd is throttling a crash loop"
      fi
    fi
  fi
  # The port and the processes can disagree, and each disagreement is its own
  # bug (a foreign process squatting the port; a service up but not serving).
  pp="$(port_pid "$RELAY_PORT")"
  if [[ -n "$pp" && "$SVC_STATE" != "running" && -z "$pids" ]]; then
    warn "port $RELAY_PORT is held by pid $pp that is not a relay of this checkout"
  elif [[ -z "$pp" && "$SVC_STATE" == "running" ]]; then
    warn "service is running but nothing listens on :$RELAY_PORT"
  fi
  h="$(relay_health)"
  if [[ -n "$h" ]]; then
    say "  health   :$RELAY_PORT/health -> $h"
  else
    say "  health   :$RELAY_PORT not answering"
  fi
  [[ "$SVC_STATE" == "not-installed" ]] || say "  unit     $upath"
  say "  more     scripts/relay-service.sh status"
}

status_web() {
  svc_inspect "$WEB_LABEL" "$WEB_UNIT"
  local upath pp up pids probe code type
  upath="$(unit_path "$WEB_LABEL" "$WEB_UNIT")"
  say "web"
  if [[ "$SVC_STATE" == "running" ]]; then
    up="$(uptime_of "$SVC_PID")"
    say "  how      service ($BACKEND $WEB_LABEL)"
    say "  state    running — pid ${SVC_PID:-?}${up:+, up $up}"
    WEB_UP=1
    pids=""
  else
    pids="$(standalone_pids web "")"
    if [[ -n "$pids" ]]; then
      say "  how      standalone (${pids//$'\n'/, } — unsupervised)"
      if [[ "$SVC_STATE" == "not-installed" ]]; then
        say "  state    running, no unit installed — gone at reboot"
        note "install to supervise:  scripts/unbien.sh install"
      else
        say "  state    running by hand while the service is ${SVC_STATE}"
        note "start would begin a SECOND server against :$WEB_PORT — stop first"
      fi
      WEB_UP=1
    elif [[ "$SVC_STATE" == "not-installed" ]]; then
      say "  how      —"
      say "  state    not running, no unit installed"
      note "start will run it standalone — install to supervise"
    else
      say "  how      service ($BACKEND $WEB_LABEL)"
      say "  state    ${SVC_STATE}${SVC_EXTRA:+ — $SVC_EXTRA}"
      if [[ "$SVC_STATE" == "not-loaded" ]]; then
        note "unit installed, $BACKEND has not loaded it — scripts/unbien.sh start"
      elif [[ "$SVC_STATE" == "disabled" || "$SVC_STATE" == "masked" ]]; then
        note "the unit is ${SVC_STATE} in the service manager — start re-enables it"
      fi
    fi
  fi
  pp="$(port_pid "$WEB_PORT")"
  if [[ -n "$pp" && "$SVC_STATE" != "running" && -z "$pids" ]]; then
    warn "port $WEB_PORT is held by pid $pp that is not a page server of this checkout"
  fi
  probe="$(web_health)"
  code="${probe%% *}"
  type="${probe#* }"
  if [[ -z "$probe" || "$code" == "000" ]]; then
    say "  health   nothing listening on :$WEB_PORT"
  elif [[ "$code" == "200" && "$type" == *html* ]]; then
    say "  health   GET / -> $code $type   OK for a browser"
  else
    say "  health   GET / -> $code ${type:-(no content-type)}   NOT renderable"
    note "a phone turns this into a downloaded document — see web-service.sh"
  fi
  [[ "$SVC_STATE" == "not-installed" ]] || say "  unit     $upath"
  say "  more     scripts/web-service.sh status"
}

status_launcher() {
  svc_inspect "$LAUNCHER_LABEL" "$LAUNCHER_UNIT"
  local upath up pids line
  upath="$(unit_path "$LAUNCHER_LABEL" "$LAUNCHER_UNIT")"
  say "launcher"
  if [[ "$SVC_STATE" == "running" ]]; then
    up="$(uptime_of "$SVC_PID")"
    say "  how      service ($BACKEND $LAUNCHER_LABEL)"
    say "  state    running — pid ${SVC_PID:-?}${up:+, up $up}"
    LAUNCHER_UP=1
    pids=""
  else
    pids="$(standalone_pids launcher "")"
    if [[ -n "$pids" ]]; then
      say "  how      standalone (${pids//$'\n'/, } — unsupervised)"
      if [[ "$SVC_STATE" == "not-installed" ]]; then
        say "  state    running, no unit installed — gone at reboot"
        note "install to supervise:  scripts/unbien.sh install"
      else
        say "  state    running by hand while the service is ${SVC_STATE}"
        note "start would begin a SECOND daemon (two control rooms) — stop first"
      fi
      LAUNCHER_UP=1
      while IFS= read -r line; do
        if [[ -n "$line" ]]; then
          note "process: $line"
        fi
      done <<<"$(component_pids launcher | while read -r p; do ps -p "$p" -o command= 2>/dev/null | sed "s/^/$p /"; done | cut -c1-90)"
    elif [[ "$SVC_STATE" == "not-installed" ]]; then
      say "  how      —"
      say "  state    not running, no unit installed"
      note "start will run it standalone — install to supervise"
    else
      say "  how      service ($BACKEND $LAUNCHER_LABEL)"
      say "  state    ${SVC_STATE}${SVC_EXTRA:+ — $SVC_EXTRA}"
      if [[ "$SVC_STATE" == "not-loaded" ]]; then
        note "unit installed, $BACKEND has not loaded it — scripts/unbien.sh start"
      elif [[ "$SVC_STATE" == "disabled" || "$SVC_STATE" == "masked" ]]; then
        note "the unit is ${SVC_STATE} in the service manager — start re-enables it"
      elif [[ "$BACKEND" == "launchd" && "$SVC_STATE" == "stopped" ]]; then
        warn "job is loaded but no process — launchd is throttling a crash loop"
      fi
    fi
  fi
  # No health endpoint: the daemon's liveness is its log and its relay side.
  say "  logs     tail -40 $STATE_DIR/launcher.log"
}

status_also() {
  say ""
  say "also (reported, not managed)"
  if [[ -f "$ROOT/extension/dist/index.js" ]]; then
    say "  extension  built — pi loads it per session (no daemon)"
  else
    say "  extension  NOT built — pi has nothing to load: scripts/setup-from-clone.sh"
  fi
  if command -v tailscale >/dev/null 2>&1; then
    local s
    s="$( { tailscale serve status 2>/dev/null || true; } | head -40)"
    if [[ -z "$s" ]]; then
      say "  edge       tailscale serve: nothing visible — scripts/https.sh status"
    elif grep -q "127.0.0.1:$WEB_PORT" <<<"$s"; then
      say "  edge       tailscale serve fronts 127.0.0.1:$WEB_PORT"
    else
      say "  edge       tailscale serve does NOT front :$WEB_PORT — scripts/https.sh status"
    fi
  fi
}

cmd_status() {
  say "un-bien deployment — backend: $BACKEND"
  say "repo       $ROOT"
  say ""
  status_relay
  say ""
  status_web
  say ""
  status_launcher
  status_also
  say ""
  local total=3 up=0 miss=""
  [[ "$RELAY_UP" == 1 ]] && up=$((up + 1)) || miss+="relay "
  [[ "$WEB_UP" == 1 ]] && up=$((up + 1)) || miss+="web "
  [[ "$LAUNCHER_UP" == 1 ]] && up=$((up + 1)) || miss+="launcher "
  if [[ "$up" == "$total" ]]; then
    ok "all $total running"
  else
    warn "$up of $total running — down: ${miss% }"
    note "start everything:  scripts/unbien.sh start"
  fi
}

# ── start ──────────────────────────────────────────────────────────────────

wait_relay_health() {
  local i
  for ((i = 0; i < 10; i++)); do
    [[ -n "$(relay_health)" ]] && return 0
    sleep 0.5
  done
  return 1
}

wait_web_html() { # 30s — the standalone path may be building first
  local i probe
  for ((i = 0; i < 60; i++)); do
    probe="$(web_health)"
    [[ "${probe%% *}" == "200" ]] && return 0
    sleep 0.5
  done
  return 1
}

wait_standalone_up() { # component — process alive within 5s
  local i
  for ((i = 0; i < 10; i++)); do
    [[ -n "$(component_pids "$1")" ]] && return 0
    sleep 0.5
  done
  return 1
}

# Re-enable a unit that the service manager refuses (launchd disable / systemd
# mask). Nothing in this repo disables them; this state is a hand-me-down from
# a debug session, and `start` is the moment to undo it. Returns 0 on success.
reenable_unit() { # label systemd-unit
  note "the unit is ${SVC_STATE} in the service manager — re-enabling it"
  if [[ "$BACKEND" == "systemd" ]]; then
    run systemctl --user unmask "$2"
  else
    run launchctl enable "$DOMAIN/$1"
  fi
  if [[ "$DRY" == 1 ]]; then
    SVC_STATE="not-loaded" # so the printed plan shows bootstrap, not kickstart
  else
    svc_inspect "$1" "$2"
  fi
}

start_relay() {
  local upath bin pids pp
  upath="$(unit_path "$RELAY_LABEL" "$RELAY_UNIT")"
  svc_inspect "$RELAY_LABEL" "$RELAY_UNIT"
  if [[ -f "$upath" ]]; then
    # ── service world ──────────────────────────────────────────────
    if [[ "$SVC_STATE" == "running" ]]; then
      if [[ -n "$(relay_health)" ]]; then
        ok "relay already running (service, pid ${SVC_PID:-?})"
        return 0
      fi
      warn "relay service is running but :$RELAY_PORT is not answering — restarting"
    else
      pids="$(standalone_pids relay "")"
      if [[ -n "$pids" ]]; then
        bad "relay: standalone process (pid ${pids//$'\n'/, }) is running — stop it first (scripts/unbien.sh stop) so the service can take :$RELAY_PORT"
        return 1
      fi
      if [[ "$SVC_STATE" == "disabled" || "$SVC_STATE" == "masked" ]]; then
        reenable_unit "$RELAY_LABEL" "$RELAY_UNIT"
      fi
      pp="$(port_pid "$RELAY_PORT")"
      if [[ -n "$pp" ]]; then
        bad "relay: :$RELAY_PORT is held by pid $pp outside the service — stop it first (scripts/unbien.sh stop)"
        return 1
      fi
    fi
    if [[ "$BACKEND" == "systemd" ]]; then
      run systemctl --user start "$RELAY_UNIT"
    else
      # start.sh's relay up = bootstrap (the unit is RunAtLoad=false) +
      # kickstart -k + a health wait, with the right "not installed" pointers.
      run "$WEB/scripts/start.sh" relay up
    fi
    [[ "$DRY" == 1 ]] && return 0
    if wait_relay_health; then
      ok "relay healthy on :$RELAY_PORT (service)"
      return 0
    fi
    bad "relay did not answer on :$RELAY_PORT after start"
    note "launchd: launchctl print $DOMAIN/$RELAY_LABEL | head -30; tail -40 $STATE_DIR/relay.log"
    note "systemd: systemctl --user status $RELAY_UNIT; journalctl --user -u $RELAY_UNIT -n 40"
    return 1
  fi
  # ── standalone world ─────────────────────────────────────────────
  pids="$(standalone_pids relay "")"
  if [[ -n "$pids" ]]; then
    ok "relay already running standalone (pid ${pids//$'\n'/, })"
    return 0
  fi
  bin="$(relay_bin)"
  if [[ ! -x "$bin" ]]; then
    bad "relay: no binary at $bin"
    note "build one: scripts/setup-from-clone.sh   (or install the service: scripts/unbien.sh install)"
    return 1
  fi
  say "  no unit installed — starting standalone (unsupervised: gone at reboot)"
  spawn_standalone relay.log env "RUST_LOG=${RUST_LOG:-info}" "$bin"
  [[ "$DRY" == 1 ]] && return 0
  if wait_relay_health; then
    ok "relay up standalone on :$RELAY_PORT (pid $(component_pids relay | head -1))"
    return 0
  fi
  bad "relay did not answer on :$RELAY_PORT within 5s"
  note "tail -40 $STATE_DIR/relay.log"
  return 1
}

start_web() {
  local upath pids pp probe mark
  upath="$(unit_path "$WEB_LABEL" "$WEB_UNIT")"
  svc_inspect "$WEB_LABEL" "$WEB_UNIT"
  if [[ -f "$upath" ]]; then
    # ── service world ──────────────────────────────────────────────
    if [[ "$SVC_STATE" == "running" ]]; then
      probe="$(web_health)"
      if [[ "${probe%% *}" == "200" ]]; then
        ok "web already running (service, pid ${SVC_PID:-?})"
        return 0
      fi
      warn "web service is running but :$WEB_PORT is not serving — restarting"
    else
      pids="$(standalone_pids web "")"
      if [[ -n "$pids" ]]; then
        bad "web: standalone page server (pid ${pids//$'\n'/, }) is running — stop it first so the service can take :$WEB_PORT"
        return 1
      fi
      if [[ "$SVC_STATE" == "disabled" || "$SVC_STATE" == "masked" ]]; then
        reenable_unit "$WEB_LABEL" "$WEB_UNIT"
      fi
      pp="$(port_pid "$WEB_PORT")"
      if [[ -n "$pp" ]]; then
        bad "web: :$WEB_PORT is held by pid $pp outside the service — stop it first (scripts/unbien.sh stop)"
        return 1
      fi
    fi
    # web-service.sh start: bootstrap/kickstart (or enable --now), then waits
    # for 200 + text/html — the only answer a browser accepts.
    run "$ROOT/scripts/web-service.sh" start
    [[ "$DRY" == 1 ]] && return 0
    ok "web up (service)"
    return 0
  fi
  # ── standalone world ─────────────────────────────────────────────
  pids="$(standalone_pids web "")"
  if [[ -n "$pids" ]]; then
    ok "web already running standalone (pid ${pids//$'\n'/, })"
    return 0
  fi
  # The page needs the relay answering before it starts: start.sh dials it,
  # and with no relay unit installed its relay_up would try to bootstrap a
  # service that isn't there and die.
  if [[ -z "$(relay_health)" ]]; then
    bad "web: the relay isn't answering on :$RELAY_PORT — start the relay first (scripts/unbien.sh start handles the order)"
    return 1
  fi
  pp="$(port_pid "$WEB_PORT")"
  if [[ -n "$pp" ]]; then
    bad "web: :$WEB_PORT is held by pid $pp — stop it first (scripts/unbien.sh stop)"
    return 1
  fi
  if [[ ! -f "$WEB/node_modules/vite/bin/vite.js" ]]; then
    bad "web: no vite at $WEB/node_modules — run scripts/setup-from-clone.sh (or pnpm install)"
    return 1
  fi
  say "  no unit installed — starting standalone (unsupervised: gone at reboot)"
  say "  (start.sh builds first — the wait below covers the build)"
  mark="$(log_size web.log)"
  spawn_standalone web.log "$WEB/scripts/start.sh" preview
  [[ "$DRY" == 1 ]] && return 0
  if wait_web_html; then
    ok "web up standalone on :$WEB_PORT (pid $(standalone_pids web | head -1))"
    return 0
  fi
  bad "web did not serve 200+html on :$WEB_PORT within 30s"
  note "new log lines:"
  new_log_tail web.log "$mark" | sed 's/^/    /'
  note "full log: tail -40 $STATE_DIR/web.log"
  return 1
}

start_launcher() {
  local upath pids mark
  upath="$(unit_path "$LAUNCHER_LABEL" "$LAUNCHER_UNIT")"
  svc_inspect "$LAUNCHER_LABEL" "$LAUNCHER_UNIT"
  if [[ -f "$upath" ]]; then
    # ── service world ──────────────────────────────────────────────
    if [[ "$SVC_STATE" == "running" ]]; then
      ok "launcher already running (service, pid ${SVC_PID:-?})"
      return 0
    fi
    pids="$(standalone_pids launcher "")"
    if [[ -n "$pids" ]]; then
      bad "launcher: a standalone daemon is already running (pid ${pids//$'\n'/, })"
      note "two daemons would be two control rooms — stop it first: scripts/unbien.sh stop"
      return 1
    fi
    if [[ "$SVC_STATE" == "disabled" || "$SVC_STATE" == "masked" ]]; then
      reenable_unit "$LAUNCHER_LABEL" "$LAUNCHER_UNIT"
    fi
    if [[ "$BACKEND" == "systemd" ]]; then
      run systemctl --user start "$LAUNCHER_UNIT"
    elif [[ "$SVC_STATE" == "not-loaded" ]]; then
      # RunAtLoad=true: bootstrap alone starts it.
      run launchctl bootstrap "$DOMAIN" "$HOME/Library/LaunchAgents/$LAUNCHER_LABEL.plist"
    else
      # Loaded but not running (crash loop launchd is throttling, or a clean
      # stop that left the job in): force an immediate spawn.
      run launchctl kickstart "$DOMAIN/$LAUNCHER_LABEL"
    fi
    [[ "$DRY" == 1 ]] && return 0
    sleep 1
    svc_inspect "$LAUNCHER_LABEL" "$LAUNCHER_UNIT"
    if [[ "$SVC_STATE" == "running" ]]; then
      ok "launcher running (service, pid ${SVC_PID:-?})"
      return 0
    fi
    bad "launcher did not come up (${SVC_STATE}${SVC_EXTRA:+ — $SVC_EXTRA})"
    note "tail -40 $STATE_DIR/launcher.log"
    note "empty log + non-zero exit usually means the unit's node path is gone: scripts/unbien.sh install"
    return 1
  fi
  # ── standalone world ─────────────────────────────────────────────
  pids="$(standalone_pids launcher "")"
  if [[ -n "$pids" ]]; then
    ok "launcher already running standalone (pid ${pids//$'\n'/, })"
    return 0
  fi
  if ! command -v node >/dev/null 2>&1; then
    bad "launcher: no node on PATH"
    return 1
  fi
  if [[ ! -f "$LAUNCHER_JS" ]]; then
    bad "launcher: $LAUNCHER_JS missing — build the extension (scripts/setup-from-clone.sh)"
    return 1
  fi
  say "  no unit installed — starting standalone (unsupervised: gone at reboot)"
  mark="$(log_size launcher.log)"
  spawn_standalone launcher.log node "$LAUNCHER_JS"
  [[ "$DRY" == 1 ]] && return 0
  if wait_standalone_up launcher; then
    ok "launcher up standalone (pid $(standalone_pids launcher | head -1))"
    new_log_tail launcher.log "$mark" | sed 's/^/  log: /'
    return 0
  fi
  bad "launcher process did not stay up"
  note "tail -40 $STATE_DIR/launcher.log"
  return 1
}

cmd_start() {
  local fails=0
  say "==> relay"
  start_relay || fails=$((fails + 1))
  say ""
  say "==> web page"
  start_web || fails=$((fails + 1))
  say ""
  say "==> launcher daemon"
  start_launcher || fails=$((fails + 1))
  say ""
  if [[ "$fails" == 0 ]]; then
    ok "everything is up"
    return 0
  fi
  bad "$fails component(s) did not start — see above"
  return 1
}

# ── stop ───────────────────────────────────────────────────────────────────

# Boot out / systemctl-stop the unit when it is loaded enough to hold a
# process. Sets STOP_SVC_PID (the pid it owned, if running) and STOPPED_SVC
# (whether anything was stopped at all) for the caller's standalone sweep.
# Under KeepAlive a plain kill is not a stop — booting the job out is.
STOP_SVC_PID=""
STOPPED_SVC=0

stop_unit() { # label  systemd-unit  display-name
  local label="$1" unit="$2" name="$3" upath svc=""
  upath="$(unit_path "$label" "$unit")"
  STOP_SVC_PID=""
  STOPPED_SVC=0
  [[ -f "$upath" ]] || return 0
  svc_inspect "$label" "$unit"
  case "$SVC_STATE" in
    running) svc="${SVC_PID:-}"; STOPPED_SVC=1 ;;
    stopped | starting | failed) STOPPED_SVC=1 ;;
    *) return 0 ;; # not-installed / not-loaded / disabled / masked: nothing holds a process
  esac
  if [[ "$BACKEND" == "systemd" ]]; then
    say "  stopping $name service (systemctl --user stop $unit)"
    run systemctl --user stop "$unit"
  else
    say "  booting out $label"
    run launchctl bootout "$DOMAIN/$label" ||
      run launchctl bootout "$DOMAIN" "$upath" || true
  fi
  STOP_SVC_PID="$svc"
}

# Kill the standalone of <component> so the service can take over. Install's
# contract: after `install`, the service IS how it runs.
take_over_standalone() { # component
  local pids
  pids="$(standalone_pids "$1" "")"
  if [[ -n "$pids" ]]; then
    note "stopping standalone $1 — the service takes over"
    take_down_standalone "$1" "$pids"
  fi
}

stop_relay() {
  stop_unit "$RELAY_LABEL" "$RELAY_UNIT" "relay"
  local pids
  pids="$(standalone_pids relay "$STOP_SVC_PID")"
  if [[ -n "$pids" ]]; then
    take_down_standalone relay "$pids"
  elif [[ "$STOPPED_SVC" == 0 ]]; then
    say "  relay was not running"
  fi
}

stop_web() {
  stop_unit "$WEB_LABEL" "$WEB_UNIT" "web"
  local pids
  pids="$(standalone_pids web "$STOP_SVC_PID")"
  if [[ -n "$pids" ]]; then
    take_down_standalone web "$pids"
  elif [[ "$STOPPED_SVC" == 0 ]]; then
    say "  web was not running"
  fi
}

stop_launcher() {
  stop_unit "$LAUNCHER_LABEL" "$LAUNCHER_UNIT" "launcher"
  local pids
  pids="$(standalone_pids launcher "$STOP_SVC_PID")"
  if [[ -n "$pids" ]]; then
    take_down_standalone launcher "$pids"
  elif [[ "$STOPPED_SVC" == 0 ]]; then
    say "  launcher was not running"
  fi
}

cmd_stop() {
  say "==> web page"
  stop_web
  say ""
  say "==> launcher daemon"
  stop_launcher
  say ""
  say "==> relay (last: let clients notice the pipe going, not mid-turn)"
  stop_relay
  say ""
  ok "everything is stopped"
  note "services stay stopped until \`scripts/unbien.sh start\` (a loaded LaunchAgent also returns at the next login; stop unloads it for this session)"
}

# ── install / uninstall ────────────────────────────────────────────────────

cmd_install() {
  local fails=0
  if ! command -v node >/dev/null 2>&1; then
    bad "node is not on PATH — every unit here bakes an absolute node path"
    return 1
  fi
  if [[ ! -f "$ROOT/extension/dist/index.js" ]]; then
    bad "extension/dist is missing — build everything first: scripts/setup-from-clone.sh"
    return 1
  fi
  say "==> relay service (relay-service.sh: copies the repo build to ~/.cargo/bin, writes the unit, starts)"
  take_over_standalone relay
  if [[ -x "$ROOT/relay/target/release/unbien-relay" ]]; then
    run "$ROOT/scripts/relay-service.sh" install || fails=$((fails + 1))
  else
    bad "no repo build at relay/target/release/unbien-relay"
    note "build it: scripts/setup-from-clone.sh   (or: scripts/relay-service.sh install --build, needs cargo)"
    fails=$((fails + 1))
  fi
  say ""
  say "==> web page service (web-service.sh: writes the unit, starts, verifies it serves HTML)"
  take_over_standalone web
  run "$ROOT/scripts/web-service.sh" install || fails=$((fails + 1))
  say ""
  say "==> launcher daemon (this checkout's dist — a global npm copy would point the unit at itself)"
  take_over_standalone launcher
  run node "$ROOT/extension/dist/index.js" install launcher || fails=$((fails + 1))
  if [[ "$DRY" == 1 ]]; then
    say ""
    say "(dry-run: nothing changed)"
    return 0
  fi
  say ""
  cmd_status
  say ""
  if [[ "$fails" == 0 ]]; then
    ok "installed: all three are user services"
    return 0
  fi
  bad "$fails install step(s) failed — see above"
  return 1
}

cmd_uninstall() {
  local fails=0 c pids
  say "==> launcher daemon (removes the unit outright)"
  if [[ -f "$(unit_path "$LAUNCHER_LABEL" "$LAUNCHER_UNIT")" ]]; then
    run node "$ROOT/extension/dist/index.js" uninstall launcher || fails=$((fails + 1))
  else
    say "  not installed — nothing to do"
  fi
  say ""
  say "==> relay service (stops; unit kept as .disabled, restorable)"
  run "$ROOT/scripts/relay-service.sh" uninstall || fails=$((fails + 1))
  say ""
  say "==> web page service (stops; unit kept as .disabled, restorable)"
  run "$ROOT/scripts/web-service.sh" uninstall || fails=$((fails + 1))
  say ""
  say "==> standalone processes (uninstall leaves nothing running)"
  for c in relay web launcher; do
    pids="$(standalone_pids "$c" "")"
    if [[ -n "$pids" ]]; then
      take_down_standalone "$c" "$pids"
    fi
  done
  if [[ "$DRY" == 1 ]]; then
    say ""
    say "(dry-run: nothing changed)"
    return 0
  fi
  say ""
  note "state untouched: $STATE_DIR — pairing.db, relay-keypair.json, peers.json survive"
  note "devices stay paired; revoke one with: scripts/revoke-peer.sh audit"
  say ""
  cmd_status
  say ""
  if [[ "$fails" == 0 ]]; then
    ok "uninstalled: no un-bien services or processes remain"
    return 0
  fi
  bad "$fails uninstall step(s) failed — see above"
  return 1
}

# ── args ───────────────────────────────────────────────────────────────────
# The command may come before OR after the flags (web-service.sh's lesson):
# a parser that requires it at $1 eats `--dry-run` as the command.

CMD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help | help)
      usage
      exit 0
      ;;
    --dry-run) DRY=1; shift ;;
    --backend)
      BACKEND="$2"
      shift 2
      ;;
    --*)
      bad "unknown flag: $1"
      usage
      exit 2
      ;;
    *)
      if [[ -n "$CMD" ]]; then
        bad "unexpected argument: $1 (command is already '$CMD')"
        exit 2
      fi
      CMD="$1"
      shift
      ;;
  esac
done
CMD="${CMD:-status}"

require_backend
case "$CMD" in
  status) cmd_status ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  install) cmd_install ;;
  uninstall) cmd_uninstall ;;
  *)
    bad "unknown command: $CMD"
    usage
    exit 2
    ;;
esac