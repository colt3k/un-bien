#!/usr/bin/env bash
#
# web-service.test.sh — exercise web-service.sh without touching the real
# service manager, the real LaunchAgents, or the real dist/.
#
# WHY A TEST FOR A SERVICE SCRIPT
# `status` is what you type when the iPad is downloading a text file instead of
# loading the app, so its first line has to be true. Its job is to tell apart
# cases that look identical from the browser and completely different from the
# box: service not installed, installed and stopped, crash-looping, and — the
# one that actually happened — a page served by a process nobody supervises,
# which is up right now and gone after the next reboot. Those words come out of
# launchctl/systemctl parsing and a curl, so both are shimmed: a fake
# launchctl/systemctl on PATH, HOME in a temp root, and a throwaway HTTP server
# on a free port as the "page".
#
# Run: scripts/web-service.test.sh
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/web-service.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/web-service-test-XXXXXX")"
STUB_PIDS=()
# The stub servers outlive a failed assertion (they exit on their own after two
# minutes); killing them keeps a run of this test from leaving listeners behind.
cleanup() {
  local p
  for p in "${STUB_PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done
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
  printf '       got:    %s\n' "$(head -3 <<<"$OUT" | tr '\n' ' ')" >&2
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
mkdir -p "$FAKE_HOME" "$SHIM"

# Fake launchctl. `print` is the only verb `status` parses; `bootstrap`,
# `bootout` and `kickstart` are recorded so install/stop can be checked without
# launchd being involved at all.
cat >"$SHIM/launchctl" <<'SHIM'
#!/usr/bin/env bash
case "${1:-}" in
  print)
    case "${FAKE_LAUNCHD:-absent}" in
      running)
        printf '%s\n' \
          "$2:" \
          $'\tstate = running' \
          $'\tpid = 4242' \
          $'\truns = 3' \
          $'\t\tpid = 9999' \
          $'\t\tstate = active'
        ;;
      looping)
        printf '%s\n' \
          "$2:" \
          $'\tstate = not running' \
          $'\tlast exit code = 1' \
          $'\tKeepAlive = <dictionary>'
        ;;
      *) exit 3 ;; # not loaded
    esac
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
      show) echo "MainPID=4242" ;;
    esac
    ;;
esac
exit 0
SHIM

chmod +x "$SHIM/launchctl" "$SHIM/systemctl"

# A stand-in for the page. Two ports, because the two failure modes differ only
# by response: HTML on one (a healthy server), and a bodiless 404 on the other
# (exactly what an iPad turns into document.txt).
start_stub() {
  # args: port_file status content_type body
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

STUB_HTML="$TMP/port_html"
STUB_BODILESS="$TMP/port_bodiless"
start_stub "$STUB_HTML" 200 "text/html" "<!doctype html>" || {
  echo "could not start the html stub" >&2
  exit 1
}
STUB_PIDS+=("$!")
start_stub "$STUB_BODILESS" 404 "-" "-" || {
  echo "could not start the 404 stub" >&2
  exit 1
}
STUB_PIDS+=("$!")
sleep 0.2
PORT_HTML="$(cat "$STUB_HTML")"
PORT_BODILESS="$(cat "$STUB_BODILESS")"

run() { # args… — run the script under test, isolated
  OUT="$(
    HOME="$FAKE_HOME" \
      PATH="$SHIM:$PATH" \
      UNBIEN_STATE_DIR="$FAKE_STATE" \
      FAKE_LAUNCHD="${FAKE_LAUNCHD:-absent}" \
      FAKE_SYSTEMD="${FAKE_SYSTEMD:-inactive}" \
      bash "$SCRIPT" "$@" 2>&1
  )"
  RC=$?
}

# A repo root with a vite present but no build, so `serve` reaches the
# missing-build guard instead of exec'ing a real preview server.
FAKE_ROOT="$TMP/fakerepo"
mkdir -p "$FAKE_ROOT/scripts" "$FAKE_ROOT/web-client/node_modules/vite/bin"
cp "$SCRIPT" "$FAKE_ROOT/scripts/web-service.sh"
: >"$FAKE_ROOT/web-client/node_modules/vite/bin/vite.js"

printf '\nweb-service.sh\n'

# ── status ─────────────────────────────────────────────────────────────────

run status --port "$PORT_HTML"
has "not installed" "status: no plist says 'not installed'"

PLIST_DIR="$FAKE_HOME/Library/LaunchAgents"
mkdir -p "$PLIST_DIR"
run unit --port "$PORT_HTML"
printf '%s\n' "$OUT" >"$PLIST_DIR/com.georgeharker.unbien.web.plist"
OUT="$(cat "$PLIST_DIR/com.georgeharker.unbien.web.plist")"
has "com.georgeharker.unbien.web" "unit: label"
has "<string>serve</string>" "unit: runs the serve subcommand (not vite directly)"
has "/bin/bash" "unit: launched through bash, which can cd first"
has "<key>RunAtLoad</key>" "unit: RunAtLoad key present (up at login/reboot)"
has "<key>KeepAlive</key>" "unit: KeepAlive key present (comes back when killed)"
has "$PORT_HTML" "unit: carries the port"

# launchd's PATH is /usr/bin:/bin:/usr/sbin:/sbin, and node is usually none of
# those (Homebrew, nvm, volta). A bare `node` in the unit spawns nothing and the
# job sits in a throttled crash loop.
NODE_LINE="$(awk '/UNBIEN_NODE/{f=1;next} f && /<string>/{print;exit}' \
  "$PLIST_DIR/com.georgeharker.unbien.web.plist")"
case "$NODE_LINE" in
  *"<string>/"*) ok "unit: node is an absolute path (launchd's PATH has no node)" ;;
  *) no "unit: node is an absolute path" "got: ${NODE_LINE:-<empty>}" ;;
esac

if command -v plutil >/dev/null 2>&1; then
  if plutil -lint "$PLIST_DIR/com.georgeharker.unbien.web.plist" >/dev/null 2>&1; then
    ok "unit: plist parses (launchd will accept it)"
  else
    no "unit: plist parses"
  fi
fi

run status --port "$PORT_HTML"
has "stopped (plist installed, not loaded" "status: plist on disk, not loaded by launchd"

FAKE_LAUNCHD=running run status --port "$PORT_HTML"
has "state         running (pid 4242" "status: running job reports the JOB pid, 4242"
hasnt "9999" "status: ignores the nested coalition pid"
has "OK for a browser" "status: 200 + text/html reads as healthy"

FAKE_LAUNCHD=looping run status --port "$PORT_HTML"
has "crash loop" "status: loaded-but-dead is called a crash loop, not 'stopped'"

# The bug this whole script exists for: a page answering on the port with
# nothing supervising it. Up today, gone after a reboot — and status has to say
# so unprompted.
FAKE_LAUNCHD=absent run status --port "$PORT_BODILESS"
has "NOT renderable" "status: a bodiless 404 is called out as a download, not a page"
has "document.txt" "status: names the iOS symptom the user actually reports"
has "NOT loaded" "status: a hand-started server is reported as unmanaged"
has "install" "status: the fix is on the screen, not something to look up"

# ── the internal serve path ────────────────────────────────────────────────

run --root "$FAKE_ROOT" --state-dir "$FAKE_STATE" serve
has "no build" "serve: refuses to start with no dist/ (would bind the port and 404)"
[[ "$RC" -ne 0 ]] && ok "serve: refuses with a non-zero exit (launchd logs it, retries)" ||
  no "serve: refuses with a non-zero exit"

# ── args, backends ─────────────────────────────────────────────────────────

UNIT_DIR="$FAKE_HOME/.config/systemd/user"
mkdir -p "$UNIT_DIR"
run --backend systemd unit
printf '%s\n' "$OUT" >"$UNIT_DIR/unbien-web.service"
has "ExecStart=" "systemd: unit renders"
has "Restart=always" "systemd: unit restarts"
hasnt "&amp;" "systemd: unit does not XML-escape paths"

FAKE_SYSTEMD=active run status --backend systemd --port "$PORT_HTML"
has "state         running" "systemd: an active unit reports running"

run --bogus-flag status
has "unknown flag" "args: an unknown flag is refused, not ignored"

# `--backend systemd unit` is the order the flag list suggests; a parser that
# demands the command first eats the flag as the command and blames the next
# word.
OUT="$(bash "$SCRIPT" --backend systemd unit >/dev/null 2>&1; echo $?)"
[[ "$OUT" == "0" ]] && ok "args: flags may precede the command" ||
  no "args: flags may precede the command" "exit $OUT"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
