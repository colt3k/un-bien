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
# The mutation verbs are covered too, in two modes: --dry-run asserts the
# printed plan changes nothing, and the real run executes against the shims
# (launchctl calls recorded, spawned processes killed by pid, plists under
# the fake HOME). start/stop/install/uninstall never touch real launchd,
# real ports, or real processes.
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
  # Processes the script itself spawned (nohup'd, so not in FAKE_PIDS) and
  # the responders they started: found by command line under the temp root,
  # and by pid file. The stub servers are excluded from the command-line
  # sweep on purpose — their `node -e` source embeds temp paths, and they
  # have their own pid list.
  kill_all_fakes 2>/dev/null || true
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
# units at once and their states differ by design. Stateful for the mutation
# tests: bootstrap marks the label launched so a later `print` reports
# running (the way a real bootstrap starts the job), bootout clears the mark,
# kickstart only records — the crash-loop test needs "kicked, still not up".
# `print-disabled` feeds the shape svc_inspect names explicitly: bootstrapping
# a disabled label fails with a bare I/O error, so status checks the disabled
# list before guessing.
cat >"$SHIM/launchctl" <<'SHIM'
#!/usr/bin/env bash
keyof() { case "${1:-}" in *relay*) echo relay ;; *web*) echo web ;; *launcher*) echo launcher ;; *) echo other ;; esac; }
flagof() { printf '%s/launched-%s' "${FAKE_STATE:-/tmp}" "$(keyof "${1:-}")"; }
rec() { if [[ -n "${FAKE_STATE:-}" ]]; then printf '%s\n' "$*" >>"$FAKE_STATE/launchctl.calls"; fi; }
case "${1:-}" in
  print)
    if [[ -f "$(flagof "${2:-}")" ]]; then
      printf '%s\n' "${2:-}:" $'\tstate = running' $'\tpid = 4242'
      exit 0
    fi
    state="absent"
    case "${2:-}" in
      *relay) state="${FAKE_RELAY:-absent}" ;;
      *web) state="${FAKE_WEB:-absent}" ;;
      *launcher) state="${FAKE_LAUNCHER:-absent}" ;;
    esac
    case "$state" in
      running)
        printf '%s\n' "${2:-}:" $'\tstate = running' $'\tpid = 4242'
        ;;
      stopped)
        printf '%s\n' "${2:-}:" $'\tstate = not running' $'\tlast exit code = 1'
        ;;
      *) exit 3 ;; # not loaded
    esac
    ;;
  print-disabled)
    printf '%s\n' "${FAKE_DISABLED_LIST:-}"
    ;;
  bootstrap)
    rec "$@"
    # bootstrap's shape is `bootstrap <domain> <plist>` — the label lives in $3
    if [[ -n "${FAKE_STATE:-}" ]]; then touch "$(flagof "${3:-}")"; fi
    ;;
  kickstart | enable)
    rec "$@"
    ;;
  bootout)
    rec "$@"
    for a in "$@"; do
      f="$(flagof "$a")"
      [[ -f "$f" ]] && rm -f "$f" || true
    done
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

# The pieces unbien.sh delegates to or checks for, all fake, all recording.
# start.sh stands in for web-client's: `relay up` and `preview` each
# background a responder on the port the environment names (the same port the
# wait loops poll), so the service and standalone start paths both reach a
# real 200 without a real vite.
mkdir -p "$FAKE_ROOT/web-client/scripts" "$FAKE_ROOT/web-client/node_modules/vite/bin" "$FAKE_ROOT/bin" "$FAKE_ROOT/extension/dist" "$FAKE_ROOT/relay/target/release"
cat >"$FAKE_ROOT/web-client/scripts/start.sh" <<'FAKE'
#!/bin/bash
echo "$*" >> "${UNBIEN_STATE_DIR:-/tmp}/web-start.calls"
case "${1:-}" in
  relay)
    RESPOND_PORT="${UNBIEN_RELAY_PORT:-0}" RESPOND_MODE=relay \
      node "$(dirname "$0")/../../bin/responder.js" \
      >>"${UNBIEN_STATE_DIR:-/tmp}/responder.log" 2>&1 &
    ;;
  preview)
    RESPOND_PORT="${UNBIEN_WEB_PORT:-0}" RESPOND_MODE=web \
      node "$(dirname "$0")/../../bin/responder.js" \
      >>"${UNBIEN_STATE_DIR:-/tmp}/responder.log" 2>&1 &
    ;;
esac
exit 0
FAKE
cat >"$FAKE_ROOT/bin/responder.js" <<'FAKE'
// Fake endpoint for the wait loops: relay mode answers anything with OK
// (what `curl -fsS /health` needs); web mode answers 200 + text/html (the
// only answer a browser accepts). Records its own pid for cleanup — the
// process may have replaced a wrapper script by exec, so $! is unreliable.
const http = require("node:http");
const fs = require("node:fs");
const mode = process.env.RESPOND_MODE || "relay";
fs.appendFileSync((process.env.UNBIEN_STATE_DIR || "/tmp") + "/responder.pids", process.pid + "\n");
http.createServer((req, res) => {
  if (mode === "web") {
    res.statusCode = 200;
    res.setHeader("Content-Type", "text/html");
    res.end("<!doctype html>");
  } else {
    res.statusCode = 200;
    res.end("OK");
  }
}).listen(Number(process.env.RESPOND_PORT || 0), "127.0.0.1");
FAKE
: >"$FAKE_ROOT/web-client/node_modules/vite/bin/vite.js"
# install's precondition (dist exists) and its launcher delegation, which
# runs through this entry point: it records its argv so the mutation
# scenarios can assert on it. A function because two places need it — the
# cold-box test deletes it, and the all-running test must restore the full
# recorder, not a truncated one, for the install tests that follow.
make_dist_recorder() {
  mkdir -p "$FAKE_ROOT/extension/dist"
  cat >"$FAKE_ROOT/extension/dist/index.js" <<'FAKE'
const fs = require("node:fs");
const dir = process.env.UNBIEN_STATE_DIR || "/tmp";
fs.appendFileSync(dir + "/node-index.calls", process.argv.slice(2).join(" ") + "\n");
console.log("fake extension index: " + process.argv.slice(2).join(" "));
FAKE
}
make_dist_recorder
printf '#!/bin/bash\necho "$*" >> "${UNBIEN_STATE_DIR:-/tmp}/relay-service.calls"\nexit 0\n' >"$FAKE_ROOT/scripts/relay-service.sh"
printf '#!/bin/bash\necho "$*" >> "${UNBIEN_STATE_DIR:-/tmp}/web-service.calls"\nexit 0\n' >"$FAKE_ROOT/scripts/web-service.sh"
printf '#!/bin/bash\nsleep 60\n' >"$FAKE_ROOT/relay/target/release/unbien-relay"
chmod +x "$FAKE_ROOT/scripts/relay-service.sh" "$FAKE_ROOT/scripts/web-service.sh" "$FAKE_ROOT/web-client/scripts/start.sh" "$FAKE_ROOT/relay/target/release/unbien-relay"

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

# A port nothing listens on: bind, read the port, close. Used where a check
# must see an empty port (the guards) before a fake binds it (the starts).
free_port() { node -e 'const s=require("node:net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close();})'; }

# Kill everything the script-under-test itself spawned: processes whose
# command line is under the temp root (the stub servers are excluded — their
# `node -e` source embeds temp paths but they have their own pid list), plus
# every responder by pid file.
# pids of processes under the temp root that are NOT the stub servers.
# The stubs' `node -e` source embeds temp port-file paths, so a content
# filter cannot tell them apart — exclude by pid instead.
fake_pids() {
  local q skip f
  for q in $(pgrep -f "${TMP//./\\.}" 2>/dev/null || true); do
    skip=0
    for f in "${STUB_PIDS[@]:-}"; do
      [[ "$q" == "$f" ]] && { skip=1; break; }
    done
    [[ "$skip" == 0 ]] && printf '%s\n' "$q"
  done
}

kill_all_fakes() {
  local q f
  for q in $(fake_pids); do
    kill "$q" 2>/dev/null || true
  done
  for f in "${FAKE_STATE:-/nonexistent}"/responder.pids; do
    [[ -f "$f" ]] && while read -r q; do [[ -n "$q" ]] && kill "$q" 2>/dev/null || true; done <"$f"
  done
  sleep 0.3
}

# Back to a clean slate between mutation scenarios: no recorded calls, no
# launchd flags, no plists, no leftover processes, no scenario-created
# binaries (the delegating scripts and the fake repo build stay — they are
# the shims, not the state).
reset_mutations() {
  kill_all_fakes
  rm -rf "$FAKE_STATE" "$FAKE_HOME/.cargo" 2>/dev/null || true
  rm -f "$FAKE_ROOT/extension/dist/bin/launcher.js" 2>/dev/null || true
  mkdir -p "$FAKE_STATE"
  reset_plists
  FAKE_PIDS=()
}

run() { # args… — run the script under test, isolated
  OUT="$(
    HOME="$FAKE_HOME" \
      XDG_CONFIG_HOME="$FAKE_HOME/.config" \
      PATH="$SHIM:$PATH" \
      UNBIEN_STATE_DIR="$FAKE_STATE" \
      FAKE_STATE="$FAKE_STATE" \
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
make_dist_recorder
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

# ── mutations: the dry-run plan ─────────────────────────────────────────────
# start --dry-run must print the plan and change nothing: no process spawned,
# no call recorded. The cold box also exercises the two guards web and
# launcher hit before any dry check — they are reads, so they run either way.
reset_mutations
run start --dry-run
has "[dry-run] nohup" "dry-run: the standalone relay spawn is printed, not executed"
has "start the relay first" "dry-run: web's relay-first guard runs (a read, not a mutation)"
has "missing — build the extension" "dry-run: launcher's build guard runs"
if [[ -z "$(fake_pids)" ]]; then
  ok "dry-run: nothing spawned"
else
  no "dry-run: nothing spawned" "survivors: $(fake_pids | tr '\n' ' ')"
fi

# ── mutations: start refuses to collide ─────────────────────────────────────
# The mixed-state contract: a service start next to a running standalone is
# refused, never papered over — the port or the control room would conflict.
reset_mutations
put_plist com.georgeharker.unbien.relay
spawn_fake "$FAKE_HOME/.cargo/bin/unbien-relay"
run start
has "so the service can take" "guard: the relay service refuses while a standalone relay runs"

reset_mutations
put_plist com.georgeharker.unbien.launcher
spawn_fake "$FAKE_ROOT/extension/dist/bin/launcher.js"
run start
has "two control rooms" "guard: the launcher service refuses while a standalone daemon runs"

# A foreign process on the page port: the port and the units disagree, and
# status/start each say so in their own words.
reset_mutations
put_plist com.georgeharker.unbien.web
WEB_ENV_OVERRIDE="$WEB_PORT_ENV" run start
has "held by pid" "guard: a foreign process on :WEB_PORT stops the web service start"

# ── mutations: start, service world ─────────────────────────────────────────
# All three units installed and stopped. The relay comes up through
# web-client's start.sh (faked: records, then binds a responder on the port
# the wait loop polls), the page through web-service.sh, the launcher through
# a real launchd bootstrap (the stateful shim reports it running after).
reset_mutations
put_plist com.georgeharker.unbien.relay
put_plist com.georgeharker.unbien.web
put_plist com.georgeharker.unbien.launcher
X="$(free_port)"
Y="$(free_port)"
RELAY_ENV_OVERRIDE="$X" WEB_ENV_OVERRIDE="$Y" \
  FAKE_RELAY=stopped FAKE_WEB=absent FAKE_LAUNCHER=absent \
  run start
has "relay healthy on :$X (service)" "start: the relay service answers on its port"
has "web up (service)" "start: the page service starts through web-service.sh"
has "launcher running (service, pid 4242)" "start: bootstrap starts the launcher and it is seen running"
has "everything is up" "start: all three up"
[[ "$RC" == 0 ]] && ok "start: exit 0 when everything is up" ||
  no "start: exit 0 when everything is up" "exit $RC"
grep -q "relay up" "$FAKE_STATE/web-start.calls" 2>/dev/null &&
  ok "start: the relay went through web-client's start.sh" ||
  no "start: the relay went through web-client's start.sh"
grep -q "^start$" "$FAKE_STATE/web-service.calls" 2>/dev/null &&
  ok "start: web-service.sh start was called" ||
  no "start: web-service.sh start was called"
grep -q "bootstrap" "$FAKE_STATE/launchctl.calls" 2>/dev/null &&
  ok "start: launchd bootstrap recorded" ||
  no "start: launchd bootstrap recorded"

# ── mutations: the launcher that will not stay up ───────────────────────────
# Loaded but dead: start kickstarts (it does not re-bootstrap a loaded job),
# waits, and when the shim still reports dead, says so with the hint.
reset_mutations
put_plist com.georgeharker.unbien.launcher
FAKE_LAUNCHER=stopped run start
has "did not come up" "start: a kicked launcher that stays dead is called out"
has "node path is gone" "start: the empty-log hint is on the failure"
grep -q "kickstart" "$FAKE_STATE/launchctl.calls" 2>/dev/null &&
  ok "start: a loaded-but-dead job is kickstarted, not re-bootstrapped" ||
  no "start: a loaded-but-dead job is kickstarted, not re-bootstrapped"

# ── mutations: start, standalone world ──────────────────────────────────────
# No units at all: each component runs as its own process. The relay is the
# installed copy answering /health; the page is start.sh preview serving HTML;
# the launcher is node on a launcher.js that stays alive (a bash script would
# die under node — this one must be valid JS).
reset_mutations
X="$(free_port)"
Y="$(free_port)"
mkdir -p "$FAKE_HOME/.cargo/bin"
printf '#!/bin/bash\nRESPOND_PORT="$UNBIEN_RELAY_PORT" RESPOND_MODE=relay exec node "%s/bin/responder.js"\n' "$FAKE_ROOT" \
  >"$FAKE_HOME/.cargo/bin/unbien-relay"
chmod +x "$FAKE_HOME/.cargo/bin/unbien-relay"
mkdir -p "$FAKE_ROOT/extension/dist/bin"
printf 'setInterval(() => {}, 1000);\n' >"$FAKE_ROOT/extension/dist/bin/launcher.js"
RELAY_ENV_OVERRIDE="$X" WEB_ENV_OVERRIDE="$Y" run start
has "relay up standalone on :$X" "start: the standalone relay answers"
has "web up standalone on :$Y" "start: the standalone page server serves HTML"
has "launcher up standalone" "start: the standalone launcher process stays up"
has "everything is up" "start: standalone world, all three up"
[[ "$RC" == 0 ]] && ok "start: standalone world exits 0" ||
  no "start: standalone world exits 0" "exit $RC"

# ── mutations: stop ─────────────────────────────────────────────────────────
# Boot-outs for the loaded units, a kill for the standalone page, and the
# order: web first, launcher second, relay last — clients should notice the
# pipe going, not mid-turn.
reset_mutations
put_plist com.georgeharker.unbien.relay
put_plist com.georgeharker.unbien.launcher
spawn_fake "$FAKE_ROOT/web-client/node_modules/vite/bin/vite.js" preview
FAKE_RELAY=running FAKE_LAUNCHER=running run stop
has "booting out com.georgeharker.unbien.launcher" "stop: the launcher unit is booted out"
has "booting out com.georgeharker.unbien.relay" "stop: the relay unit is booted out"
has "stopped web (pid" "stop: the standalone page server is killed, with its pid and command"
hasnt "relay was not running" "stop: the running relay is not reported as idle"
hasnt "launcher was not running" "stop: the running launcher is not reported as idle"
has "everything is stopped" "stop: the summary"
has "services stay stopped" "stop: the reload promise is on the screen"
[[ "$RC" == 0 ]] && ok "stop: exit 0" || no "stop: exit 0" "exit $RC"
L="$(grep -n launcher "$FAKE_STATE/launchctl.calls" 2>/dev/null | head -1 | cut -d: -f1)"
R="$(grep -n relay "$FAKE_STATE/launchctl.calls" 2>/dev/null | head -1 | cut -d: -f1)"
if [[ -n "$L" && -n "$R" && "$L" -lt "$R" ]]; then
  ok "stop: launcher booted out before relay — the relay goes last"
else
  no "stop: launcher booted out before relay" "launcher@$L relay@$R"
fi

# ── mutations: install ──────────────────────────────────────────────────────
# install's contract: after it, the service IS how it runs. A standalone
# daemon gets taken over (killed, announced), then the three delegations run.
reset_mutations
spawn_fake "$FAKE_ROOT/extension/dist/bin/launcher.js"
run install
has "stopping standalone launcher — the service takes over" "install: the standalone daemon is taken over"
has "stopped launcher (pid" "install: the takeover kills it, with its pid"
grep -q "install" "$FAKE_STATE/relay-service.calls" 2>/dev/null &&
  ok "install: relay-service.sh install called" ||
  no "install: relay-service.sh install called"
grep -q "install" "$FAKE_STATE/web-service.calls" 2>/dev/null &&
  ok "install: web-service.sh install called" ||
  no "install: web-service.sh install called"
grep -q "install launcher" "$FAKE_STATE/node-index.calls" 2>/dev/null &&
  ok "install: the extension installs the launcher unit" ||
  no "install: the extension installs the launcher unit"
has "installed: all three are user services" "install: the success summary"
[[ "$RC" == 0 ]] && ok "install: exit 0" || no "install: exit 0" "exit $RC"

# ── mutations: uninstall ────────────────────────────────────────────────────
# Leaves nothing running, keeps the state: the units go through their owners,
# the standalones are swept, and the screen says pairing survives.
reset_mutations
put_plist com.georgeharker.unbien.launcher
spawn_fake "$FAKE_HOME/.cargo/bin/unbien-relay"
run uninstall
grep -q "uninstall launcher" "$FAKE_STATE/node-index.calls" 2>/dev/null &&
  ok "uninstall: the launcher unit is removed through the extension" ||
  no "uninstall: the launcher unit is removed through the extension"
grep -q "uninstall" "$FAKE_STATE/relay-service.calls" 2>/dev/null &&
  ok "uninstall: relay-service.sh uninstall called" ||
  no "uninstall: relay-service.sh uninstall called"
grep -q "uninstall" "$FAKE_STATE/web-service.calls" 2>/dev/null &&
  ok "uninstall: web-service.sh uninstall called" ||
  no "uninstall: web-service.sh uninstall called"
has "stopped relay (pid" "uninstall: the standalone relay is swept"
has "state untouched" "uninstall: pairing state is promised to survive"
has "devices stay paired" "uninstall: the revocation pointer is on the screen"
has "uninstalled: no un-bien services or processes remain" "uninstall: the success summary"
[[ "$RC" == 0 ]] && ok "uninstall: exit 0" || no "uninstall: exit 0" "exit $RC"

# ── mutations: dry-run install / uninstall ──────────────────────────────────
# The plan prints, nothing executes: no call files appear, and the screen
# says so. uninstall on a box without the launcher unit names the skip.
reset_mutations
run install --dry-run
has "[dry-run]" "dry-run install: the delegations are printed"
has "(dry-run: nothing changed)" "dry-run install: says nothing changed"
if [[ ! -s "$FAKE_STATE/relay-service.calls" && ! -s "$FAKE_STATE/web-service.calls" && ! -s "$FAKE_STATE/node-index.calls" ]]; then
  ok "dry-run install: nothing was executed"
else
  no "dry-run install: nothing was executed" "a call file appeared"
fi
run uninstall --dry-run
has "not installed — nothing to do" "dry-run uninstall: the missing unit is named"
has "(dry-run: nothing changed)" "dry-run uninstall: says nothing changed"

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