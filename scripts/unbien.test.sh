#!/usr/bin/env bash
#
# unbien.test.sh — exercise unbien.sh's status without touching the real
# service manager, the real LaunchAgents, the real ports, or the real
# processes.
#
# WHY A TEST FOR THE CONTROL SURFACE
# status is what you type when the deployment is behaving strangely: is the
# relay up, is the page answering, is that a supervised service or a
# hand-started process that dies at reboot. unbien.sh answers for three
# components at once, each in two shapes (service OR standalone), plus the
# reported-but-unmanaged pieces (the extension build, the tailscale edge).
# Every word comes out of launchctl/systemctl parsing, lsof, pgrep, ps and
# two curls — so the service managers are shimmed, HOME and the state dir
# live in a temp root, the two endpoints are throwaway HTTP servers on free
# ports, and the standalone processes are sleep-scripts at the exact paths
# pgrep matches.
#
# The mutation verbs (start/stop/install/uninstall) are out of scope here:
# status is the read path, and the read path is what has to be true.
#
# Run: scripts/unbien.test.sh
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/unbien.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/unbien-test-XXXXXX")"
# macOS TMPDIR ends with a slash, so the path above carries a double slash
# (".../T//unbien-test-X"). mktemp preserves it and the spawned processes'
# command lines carry it verbatim — but the script under test normalizes via
# its own `cd && pwd`, and pgrep -f substring matching then finds nothing:
# standalone detection fails silently. Normalize once, here, so both sides
# agree. (Production never hits this: launchd units bake clean absolute
# paths.)
TMP="$(cd "$TMP" && pwd -P)"
STUB_PIDS=()
FAKE_PIDS=()
# The stub servers outlive a failed assertion (they exit on their own after
# two minutes); killing them keeps a run of this test from leaving listeners
# or stray processes behind.
cleanup() {
  local p
  for p in "${STUB_PIDS[@]:-}" "${FAKE_PIDS[@]:-}"; do
    [[ -n "$p" ]] && kill "$p" 2>/dev/null || true
  done
  return 0
}
trap 'cleanup; rm -rf "$TMP"' EXIT

# Guard, not decoration: anything the script under test writes must land under
# the temp root, resolved for symlinks (/var ↔ /private/var on macOS).
case "$TMP" in
  /*) : ;;
  *) printf 'mktemp gave a relative path: %s\n' "$TMP" >&2; exit 1 ;;
esac
want="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
got="$(cd "$TMP" 2>/dev/null && pwd -P || true)"
[[ -n "$got" ]] || { printf 'mktemp path vanished: %s\n' "$TMP" >&2; exit 1; }
case "$got" in
  "$want"/*) : ;;
  *) printf 'refusing to write outside the temp root: %s\n' "$got" >&2; exit 1 ;;
esac

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  printf '  ok   %s\n' "$1"
}
no() {
  fail=$((fail + 1))
  printf '  FAIL %s\n' "$1"
  [[ -n "${2:-}" ]] && printf '       %s\n' "$2"
}

# Does `needle` appear in $OUT?
has() {
  if grep -qF -- "$1" <<<"$OUT"; then
    ok "$2"
    return 0
  fi
  no "$2"
  printf '       wanted: %s\n' "$1" >&2
  printf '       got:    %s\n' "$(head -5 <<<"$OUT" | tr '\n' ' ')" >&2
  return 1
}
hasnt() {
  if grep -qF -- "$1" <<<"$OUT"; then
    no "$2" "unexpectedly present: $1"
    return 1
  fi
  ok "$2"
}

# ── shims ───────────────────────────────────────────────────────────────────
FAKE_HOME="$TMP/home"
SHIM="$TMP/shim"
FAKE_STATE="$TMP/state"
PLIST_DIR="$FAKE_HOME/Library/LaunchAgents"
mkdir -p "$FAKE_HOME" "$SHIM" "$FAKE_STATE"

# Fake launchctl. `print` is keyed per label (FAKE_RELAY / FAKE_WEB /
# FAKE_LAUNCHER: running | stopped | absent) because unbien.sh drives three
# units at once and their states differ by design. `print-disabled` feeds the
# shape svc_inspect names explicitly: bootstrapping a disabled label fails
# with a bare I/O error, so status checks the disabled list before guessing.
cat >"$SHIM/launchctl" <<'SHIM'
#!/usr/bin/env bash
case "${1:-}" in
  print)
    state="absent"
    case "${2:-}" in
      *relay) state="${FAKE_RELAY:-absent}" ;;
      *web) state="${FAKE_WEB:-absent}" ;;
      *launcher) state="${FAKE_LAUNCHER:-absent}" ;;
    esac
    case "$state" in
      running)
        printf '%s\n' "$2:" $'\tstate = running' $'\tpid = 4242'
        ;;
      stopped)
        printf '%s\n' "$2:" $'\tstate = not running' $'\tlast exit code = 1'
        ;;
      *) exit 3 ;; # not loaded
    esac
    ;;
  print-disabled)
    printf '%s\n' "${FAKE_DISABLED_LIST:-}"
    ;;
  bootstrap | bootout | kickstart | load)
    printf '%s\n' "$*" >>"${FAKE_STATE:-/dev/null}/launchctl.calls"
    ;;
esac
exit 0
SHIM

# Fake systemctl, only enough for the systemd backend's read paths.
cat >"$SHIM/systemctl" <<'SHIM'
#!/usr/bin/env bash
case "${1:-}" in
  --user)
    case "${2:-}" in
      is-active) [[ "${FAKE_SYSTEMD:-inactive}" == "active" ]] && {
        echo active
        exit 0
      } || {
        echo inactive
        exit 3
      } ;;
      is-enabled) echo enabled ;;
      show) echo "4242" ;; # unbien.sh passes --value: bare value, no "MainPID=" key
    esac
    ;;
esac
exit 0
SHIM

# Fake tailscale: the edge is reported, not managed, but status reads its
# output to decide whether :WEB_PORT is fronted. Empty unless asked.
cat >"$SHIM/tailscale" <<'SHIM'
#!/usr/bin/env bash
case "${FAKE_TAILSCALE:-}" in
  fronts)
    printf 'Proxy:\n    http://127.0.0.1:%s (web)\n' "${FAKE_TAILSCALE_PORT:-1}"
    ;;
  *) : ;;
esac
exit 0
SHIM

chmod +x "$SHIM/launchctl" "$SHIM/systemctl" "$SHIM/tailscale"

# ── throwaway endpoints ─────────────────────────────────────────────────────
# Two real HTTP servers (the curls are real; only the ports are ours) and one
# port nothing listens on. The web stubs differ only by response: HTML is the
# answer a browser accepts; a bodiless 200 is the document.txt case.
start_stub() { # args: port_file status content_type body
  node -e '
    const http = require("node:http");
    const [portFile, status, type, body] = process.argv.slice(1);
    const srv = http.createServer((req, res) => {
      res.statusCode = Number(status);
      if (type !== "-") res.setHeader("Content-Type", type);
      res.end(body === "-" ? "" : body);
    });
    srv.listen(0, "127.0.0.1", () => {
      require("node:fs").writeFileSync(portFile, String(srv.address().port));
    });
    setTimeout(() => process.exit(0), 120000);
  ' "$1" "$2" "$3" "$4" &
  local i
  for i in $(seq 40); do
    [[ -s "$1" ]] && return 0
    sleep 0.1
  done
  return 1
}

RELAY_PORT_ENV="$TMP/port_relay"
WEB_PORT_ENV="$TMP/port_web_ok"
WEB_BAD_PORT_ENV="$TMP/port_web_bad"
start_stub "$RELAY_PORT_ENV" 200 "text/plain" "OK" || { echo "relay stub died" >&2; exit 1; }
STUB_PIDS+=("$!")
start_stub "$WEB_PORT_ENV" 200 "text/html" "<!doctype html>" || { echo "web stub died" >&2; exit 1; }
STUB_PIDS+=("$!")
start_stub "$WEB_BAD_PORT_ENV" 200 "-" "-" || { echo "bad web stub died" >&2; exit 1; }
STUB_PIDS+=("$!")
sleep 0.2
RELAY_PORT_ENV="$(cat "$RELAY_PORT_ENV")"
WEB_PORT_ENV="$(cat "$WEB_PORT_ENV")"
WEB_BAD_PORT_ENV="$(cat "$WEB_BAD_PORT_ENV")"

# A port nothing listens on: bind, read the port, close. The window is
# milliseconds; the failure mode (a stranger grabs it first) would show up as
# a confusing diff, not a silent pass.
CLOSED_PORT="$(node -e 'const s=require("node:net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close();})')"

# ── the fake repo ───────────────────────────────────────────────────────────
# unbien.sh derives ROOT from its own location, so the script under test is a
# copy inside a throwaway repo — that is what makes the pgrep patterns
# (web-client's vite, extension's launcher.js) point at files nobody runs.
FAKE_ROOT="$TMP/fakerepo"
mkdir -p "$FAKE_ROOT/scripts"
cp "$SCRIPT" "$FAKE_ROOT/scripts/unbien.sh"
SCRIPT_UNDER_TEST="$FAKE_ROOT/scripts/unbien.sh"

# A process whose command line contains a given path — the shape pgrep -f
# matches for the standalone detection. A sleep-script at the exact path is
# enough; the contents never execute meaningfully.
spawn_fake() { # path  [args…]
  local path="$1"
  shift
  mkdir -p "$(dirname "$path")"
  printf '#!/bin/bash\nsleep 60\n' >"$path"
  chmod +x "$path"
  "$path" "$@" &
  FAKE_PIDS+=("$!")
  sleep 0.2
}

reset_plists() { rm -rf "$PLIST_DIR"; mkdir -p "$PLIST_DIR"; }
put_plist() { printf '<?xml version="1.0"?>\n' >"$PLIST_DIR/$1.plist"; }

run() { # args… — run the script under test, isolated
  OUT="$(
    HOME="$FAKE_HOME" \
      XDG_CONFIG_HOME="$FAKE_HOME/.config" \
      PATH="$SHIM:$PATH" \
      UNBIEN_STATE_DIR="$FAKE_STATE" \
      UNBIEN_RELAY_PORT="${RELAY_ENV_OVERRIDE:-$CLOSED_PORT}" \
      UNBIEN_WEB_PORT="${WEB_ENV_OVERRIDE:-$CLOSED_PORT}" \
      FAKE_RELAY="${FAKE_RELAY:-absent}" \
      FAKE_WEB="${FAKE_WEB:-absent}" \
      FAKE_LAUNCHER="${FAKE_LAUNCHER:-absent}" \
      FAKE_SYSTEMD="${FAKE_SYSTEMD:-inactive}" \
      FAKE_DISABLED_LIST="${FAKE_DISABLED_LIST:-}" \
      FAKE_TAILSCALE="${FAKE_TAILSCALE:-}" \
      FAKE_TAILSCALE_PORT="${FAKE_TAILSCALE_PORT:-}" \
      bash "$SCRIPT_UNDER_TEST" "$@" 2>&1
  )"
  RC=$?
}

printf '\nunbien.sh\n'

# ── status: nothing installed ───────────────────────────────────────────────
# The cold box. No plists, no stubs on the ports, no extension build. Every
# component must say "not installed" in its own words, and the summary must
# name all three as down — this is the screen a first-time user lands on.
reset_plists
rm -rf "$FAKE_ROOT/extension"
run status
has "not running, no unit installed" "status: cold relay says not-installed"
[[ "$(grep -c 'not running, no unit installed' <<<"$OUT")" == 3 ]] &&
  ok "status: all three components say not-installed" ||
  no "status: all three components say not-installed" "count: $(grep -c 'not running, no unit installed' <<<"$OUT")"
has ":$CLOSED_PORT not answering" "status: cold relay health is 'not answering'"
has "nothing listening on :$CLOSED_PORT" "status: cold web health is 'nothing listening'"
has "extension  NOT built" "status: the missing build is reported, not managed"
has "0 of 3 running — down: relay web launcher" "status: summary names every down component"
has "start everything:  scripts/unbien.sh start" "status: the fix is on the screen"
[[ "$RC" == 0 ]] && ok "status: a cold box exits 0 (it is a report, not a failure)" ||
  no "status: a cold box exits 0" "exit $RC"

# ── status: all three services running, healthy ─────────────────────────────
reset_plists
put_plist com.georgeharker.unbien.relay
put_plist com.georgeharker.unbien.web
put_plist com.georgeharker.unbien.launcher
mkdir -p "$FAKE_ROOT/extension/dist"
: >"$FAKE_ROOT/extension/dist/index.js"
FAKE_RELAY=running FAKE_WEB=running FAKE_LAUNCHER=running \
  RELAY_ENV_OVERRIDE="$RELAY_PORT_ENV" WEB_ENV_OVERRIDE="$WEB_PORT_ENV" \
  FAKE_TAILSCALE=fronts FAKE_TAILSCALE_PORT="$WEB_PORT_ENV" \
  run status
has "state    running — pid 4242" "status: a running job reports its pid"
[[ "$(grep -c 'running — pid 4242' <<<"$OUT")" == 3 ]] &&
  ok "status: all three jobs report running" ||
  no "status: all three jobs report running" "count: $(grep -c 'running — pid 4242' <<<"$OUT")"
has ":$RELAY_PORT_ENV/health -> OK" "status: the relay health body is shown verbatim"
has "OK for a browser" "status: 200 + text/html reads as healthy"
has "extension  built" "status: the built extension is reported"
has "tailscale serve fronts 127.0.0.1:$WEB_PORT_ENV" "status: the edge line names the fronted port"
has "all 3 running" "status: the all-green summary"
[[ "$RC" == 0 ]] && ok "status: all-green exits 0" || no "status: all-green exits 0" "exit $RC"

# ── status: mixed shapes — the case the script exists for ───────────────────
# relay as a service, web as an installed-but-unloaded unit, launcher as a
# hand-started process with no unit at all. Each must be described as the
# shape it actually is, and the summary must count the standalone launcher as
# up (it IS up) while flagging what it is not (supervised).
reset_plists
put_plist com.georgeharker.unbien.relay
put_plist com.georgeharker.unbien.web
spawn_fake "$FAKE_ROOT/extension/dist/bin/launcher.js"
FAKE_RELAY=running RELAY_ENV_OVERRIDE="$RELAY_PORT_ENV" run status
has "state    running — pid 4242" "mixed: the relay service is running"
has "state    not-loaded" "mixed: the unloaded web unit is not-loaded, not 'stopped'"
has "launchd has not loaded it" "mixed: the unloaded unit says how to load it"
has "how      standalone" "mixed: the hand-started launcher is called standalone"
has "unsupervised" "mixed: standalone is flagged unsupervised"
has "running, no unit installed — gone at reboot" "mixed: the reboot hazard is named"
has "install to supervise:  scripts/unbien.sh install" "mixed: the fix is on the screen"
has "2 of 3 running — down: web" "mixed: standalone counts as up; only web is down"

# ── status: the disabled shape ──────────────────────────────────────────────
# print fails AND the disabled list names the label: status must say
# "disabled", not guess "corrupt plist" from the bare I/O error.
reset_plists
put_plist com.georgeharker.unbien.relay
FAKE_DISABLED_LIST='"com.georgeharker.unbien.relay" => disabled' \
  RELAY_ENV_OVERRIDE="$RELAY_PORT_ENV" run status
has "state    disabled" "disabled: named as disabled, not guessed"
has "start re-enables it" "disabled: start's re-enable behaviour is promised"

# ── status: loaded but dead (the crash loop) ────────────────────────────────
# The job is loaded and launchd reports it not running: that is throttling,
# and status must say so instead of a bare "stopped".
reset_plists
put_plist com.georgeharker.unbien.relay
FAKE_RELAY=stopped RELAY_ENV_OVERRIDE="$RELAY_PORT_ENV" run status
has "state    stopped — last exit code=1" "crash loop: the last exit code is shown"
has "throttling a crash loop" "crash loop: named as a crash loop, not 'stopped'"

# ── status: the page that is not a page ─────────────────────────────────────
# A 200 with no content-type: the iPad downloads document.txt. Plus the port
# is held by a process that is not this checkout's server — each disagreement
# gets its own line.
reset_plists
WEB_ENV_OVERRIDE="$WEB_BAD_PORT_ENV" run status
has "NOT renderable" "unrenderable: the bodiless 200 is called out"
has "downloaded document" "unrenderable: names the iOS symptom"
has "held by pid" "unrenderable: a foreign process on the port is called out"

# ── status: standalone while the service is installed ───────────────────────
# The duplicate-launch hazard: a hand-started vite next to an installed but
# unloaded unit. start would bind a SECOND server; status must warn first.
reset_plists
put_plist com.georgeharker.unbien.web
spawn_fake "$FAKE_ROOT/web-client/node_modules/vite/bin/vite.js" preview
WEB_ENV_OVERRIDE="$WEB_PORT_ENV" run status
has "running by hand while the service is not-loaded" "hazard: hand-started next to an installed unit"
has "SECOND server" "hazard: start would duplicate the server — warned"
has "stop first" "hazard: the warning says what to do"

# ── status: the systemd backend ─────────────────────────────────────────────
# Same vocabulary, other service manager: the unit file under XDG_CONFIG_HOME
# and an active systemctl read as running.
reset_plists
mkdir -p "$FAKE_HOME/.config/systemd/user"
: >"$FAKE_HOME/.config/systemd/user/unbien-relay.service"
FAKE_SYSTEMD=active RELAY_ENV_OVERRIDE="$RELAY_PORT_ENV" \
  run --backend systemd status
has "backend: systemd" "systemd: the backend is named"
has "state    running — pid 4242" "systemd: an active unit reports running with its pid"

# ── args ────────────────────────────────────────────────────────────────────
run --bogus-flag status
has "unknown flag" "args: an unknown flag is refused, not ignored"
[[ "$RC" != 0 ]] && ok "args: an unknown flag exits non-zero" ||
  no "args: an unknown flag exits non-zero" "exit $RC"

run status extra
has "unexpected argument" "args: a second positional is refused"
[[ "$RC" != 0 ]] && ok "args: a second positional exits non-zero" ||
  no "args: a second positional exits non-zero" "exit $RC"

run -h
has "WHAT IT MANAGES" "args: -h prints the header, which is the manual"
[[ "$RC" == 0 ]] && ok "args: -h exits 0" || no "args: -h exits 0" "exit $RC"

run bogus
has "unknown command" "args: an unknown command is refused"
[[ "$RC" == 2 ]] && ok "args: an unknown command exits 2" ||
  no "args: an unknown command exits 2" "exit $RC"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]