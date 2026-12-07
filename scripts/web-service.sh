#!/usr/bin/env bash
#
# web-service.sh — own the web client PAGE service: the `vite preview` that
# serves dist/ on :4173, which `tailscale serve` fronts as the https URL a phone
# opens. (The relay is a separate job: scripts/relay-service.sh.)
#
# WHY THIS EXISTS
# Every other long-lived piece of this deployment is supervised — the relay by
# launchd/systemd, pi's daemon by the launcher. The page was the one piece you
# had to start by hand and remember. When it is not running, `tailscale serve`
# answers `502` with an empty body and NO Content-Type, and iOS/WebKit will not
# render a response that is not HTML: it hands the body to QuickLook as a file
# and, with no filename in the URL, calls it `document.txt`. So the whole
# symptom was "my iPad downloads document.txt instead of showing the app", while
# Android Chrome printed the same error in the tab and looked fine. One dead
# process, two completely different-looking failures, and the phone is the one
# that cannot tell you what happened.
#
# The page itself is not fragile. The PROCESS holding it up is, and a reboot
# takes it down silently. This installs it as a user service so it comes back.
#
# WHY THE SERVICE RUNS THIS SCRIPT AND NOT VITE DIRECTLY
# `ProgramArguments` cannot express "cd first", and launchd starts jobs with cwd
# = $HOME; Vite resolves vite.config.ts, node_modules and dist/ relative to the
# package directory. So launchd execs `web-service.sh serve`, which checks the
# build, cd's into web-client/, and `exec`s node — leaving launchd's pid as the
# real server, so `status` and `launchctl` agree about what is running.
#
# The wrapper also refuses to start when there is no build. That is not
# bookkeeping: `vite preview` with a missing dist/ does NOT fail loudly (it only
# throws when no plugin registers `configurePreviewServer`, and this package has
# one), so it happily binds the port and answers 404 forever — a server that
# looks healthy from the outside and shows an error page to every visitor.
#
# WHY ABSOLUTE node AND vite PATHS ARE BAKED IN
# launchd's PATH is /usr/bin:/bin:/usr/sbin:/sbin. On a mac, node usually is not
# there (Homebrew, nvm, volta, corepack). A unit that says `node` spawns nothing
# and the job sits there crash-looping at the throttle interval with a log full
# of "command not found". So install resolves the paths once and writes them in,
# and `status` re-checks them: the same command can vanish later when a version
# manager upgrades or removes it, and that failure looks identical to this one.
#
# WHAT IT TOUCHES
#   macOS    ~/Library/LaunchAgents/com.georgeharker.unbien.web.plist
#   Linux    ~/.config/systemd/user/unbien-web.service   (systemd --user)
#   logs     <state-dir>/web.log   (macOS; Linux uses the journal)
# It writes nothing inside the repo, and never touches the relay's unit.
#
# LINUX: LINGER, OR THE PAGE IS NOT ALWAYS-ON
# A systemd USER service runs only while that user has a session: on a headless
# hub it is down from boot until someone logs in. Turn lingering on once —
#   sudo loginctl enable-linger "$USER"
# `status` reports it; `install` says so when it is off. Same rule as
# scripts/relay-service.sh.
#
# THE PORT IS A CONTRACT, AND IT IS NOT HELD LOCALLY
# `tailscale serve` maps https://<node> → 127.0.0.1:4173 (scripts/https.sh).
# Change --port here without changing UNBIEN_WEB_TARGET there and you get a
# healthy server nobody can reach. `status` compares the two and says which one
# is lying.
#
# Usage:
#   scripts/web-service.sh status              # running? serving what? reachable?
#   scripts/web-service.sh install             # write unit + start (RunAtLoad, KeepAlive)
#   scripts/web-service.sh start|stop|restart  # control it
#                                   (`stop` unloads the job, so it stays stopped — until the next login
#                                   re-loads LaunchAgents; `uninstall` removes the plist entirely)
#   scripts/web-service.sh unit                # PRINT the unit, write nothing
#   scripts/web-service.sh uninstall           # stop; keep unit as .disabled
#   scripts/web-service.sh uninstall --purge   # also delete the unit
#   scripts/web-service.sh serve               # INTERNAL: foreground, launchd's argv
#
# Flags:
#   --port N        page port (default 4173, must match https.sh's UNBIEN_WEB_TARGET)
#   --node PATH     node binary to bake into the unit (default: the one on PATH)
#   --root DIR      repo root containing web-client/ (default: this script's repo)
#   --state-dir DIR log dir (default ~/.local/state/un-bien)
#   --backend B     launchd | systemd (default per OS)
#   --force         install even though something else already holds the port
#   --no-verify     skip the "is it actually serving HTML" wait
#
set -euo pipefail

REPO_ROOT="${UNBIEN_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
WEB_DIR="$REPO_ROOT/web-client"
VITE_JS="$WEB_DIR/node_modules/vite/bin/vite.js"
DIST_DIR="$WEB_DIR/dist"

LABEL="com.georgeharker.unbien.web"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

SYSTEMD_UNIT="unbien-web.service"
SYSTEMD_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
UNIT_PATH="$SYSTEMD_DIR/$SYSTEMD_UNIT"

case "$(uname -s)" in
  Darwin) BACKEND_DEFAULT="launchd" ;;
  Linux) BACKEND_DEFAULT="systemd" ;;
  *) BACKEND_DEFAULT="" ;;
esac
BACKEND="${UNBIEN_SERVICE_BACKEND:-$BACKEND_DEFAULT}"

PORT="${UNBIEN_WEB_PORT:-4173}"
# The relay's TLS front, mentioned only so the final message can warn about
# opening it in a browser. Keep in sync with scripts/https.sh and
# web-client/src/framing.ts (RELAY_TLS_PORT).
RELAY_PORT="${UNBIEN_RELAY_TLS_PORT:-3443}"
STATE_DIR="${UNBIEN_STATE_DIR:-$HOME/.local/state/un-bien}"
LOG_PATH="$STATE_DIR/web.log"
NODE_BIN="${UNBIEN_NODE:-}"
FORCE=0
PURGE=0
VERIFY=1

usage() { sed -n '3,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d'; }

say() { printf '%s\n' "$*"; }
note() { printf '  %s\n' "$*"; }

# ── backends ───────────────────────────────────────────────────────────────

require_backend() {
  case "$BACKEND" in
    launchd | systemd) return 0 ;;
    "")
      say "!! unsupported OS ($(uname -s)) — this drives launchd or systemd-user."
      exit 1
      ;;
    *) say "!! --backend must be launchd or systemd (got: $BACKEND)"; exit 1 ;;
  esac
}

have_systemctl() { command -v systemctl >/dev/null 2>&1; }

plist_exists() { [[ -f "$PLIST" ]]; }
unit_exists() { [[ -f "$UNIT_PATH" ]]; }

loaded() {
  case "$BACKEND" in
    systemd) have_systemctl && systemctl --user is-active --quiet "$SYSTEMD_UNIT" 2>/dev/null ;;
    *) launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 ;;
  esac
}

# ── the thing the service runs ─────────────────────────────────────────────

# Resolved at call time: the wrapper path must be absolute (launchd does not
# inherit a relative cwd), and node must be absolute for the reason in the
# header. Empty when unresolvable — callers decide how loud to be.
resolve_node() {
  if [[ -n "$NODE_BIN" ]]; then printf '%s' "$NODE_BIN"; return 0; fi
  command -v node 2>/dev/null || printf ''
}

resolve_node_label() {
  local n; n="$(resolve_node)"
  [[ -n "$n" ]] || { printf '%s' "(node not found)"; return 0; }
  local v; v="$("$n" --version 2>/dev/null || echo '(not runnable)')"
  printf '%s  (%s)' "$n" "$v"
}

# Which build is live. `dist` is a symlink maintained by
# web-client/scripts/build-swap.sh, so resolving it answers the question with
# what is on disk, not with what the unit was written against. `cd` + pwd is
# deliberate: `readlink -f` is a GNU extension that BSDs grew only recently, and
# a status line that errors on macOS is worse than one that is slightly vague.
describe_build() {
  local real base
  if [[ ! -e "$DIST_DIR" ]]; then printf '%s' "(no build at $DIST_DIR)"; return 0; fi
  real="$(cd "$DIST_DIR" 2>/dev/null && pwd -P || printf '%s' "$DIST_DIR")"
  base="${real##*/}"
  case "$base" in
    dist.build-*) printf '%s' "${base#dist.build-}" ;;
    *) printf '%s' "$base  (unswapped build — no stamp)" ;;
  esac
}

listening_pid() { lsof -nP -tiTCP:"$1" -sTCP:LISTEN 2>/dev/null | head -1; }

# ── serve (what the service manager execs) ─────────────────────────────────

cmd_serve() {
  local node; node="$(resolve_node)"
  [[ -n "$node" && -x "$node" ]] || {
    say "!! node is not runnable (resolved to '${node:-empty}')."
    say "   the unit baked in a path that no longer exists — re-run:"
    say "     scripts/web-service.sh install"
    exit 1
  }
  [[ -f "$VITE_JS" ]] || {
    say "!! no vite at $VITE_JS — run: pnpm install   (from $REPO_ROOT)"
    exit 1
  }
  if [[ ! -f "$DIST_DIR/index.html" ]]; then
    say "!! no build: $DIST_DIR/index.html is missing."
    say "   not starting — a preview server with nothing to serve binds the port,"
    say "   looks healthy from the outside, and 404s every visitor."
    say "   build one:  $WEB_DIR/scripts/build-swap.sh"
    exit 1
  fi
  # cd BEFORE exec: launchd starts us in $HOME, and vite resolves its config,
  # node_modules and dist relative to the package directory.
  cd "$WEB_DIR"
  say "serving $(describe_build) on :$PORT (node $("$node" --version 2>/dev/null))"
  exec "$node" "$VITE_JS" preview --host --port "$PORT"
}

# ── unit rendering ─────────────────────────────────────────────────────────

# XML escaping for the plist values: a path with & or < would otherwise produce
# a plist launchd refuses to parse, and the failure looks like "the service is
# not installed".
xml_escape() {
  printf '%s' "$1" |
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

# systemd quoting, which is NOT XML quoting: a double-quoted value may contain
# spaces (a repo under "~/Documents/My Projects/"), so only backslash and the
# double quote itself need escaping. Applying the XML escaper here would write
# `&amp;` into an ExecStart path.
sysd_quote() {
  local v="${1//\\/\\\\}"
  v="${v//\"/\\\"}"
  printf '"%s"' "$v"
}

sysd_env() { printf 'Environment=%s=%s\n' "$1" "$(sysd_quote "$2")"; }

render_plist() {
  local node="$1" out="${2:-$PLIST}" self
  self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  cat >"$out" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$(xml_escape "$LABEL")</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>$(xml_escape "$self")</string>
		<string>serve</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>EnvironmentVariables</key>
	<dict>
		<key>HOME</key>
		<string>$(xml_escape "$HOME")</string>
		<key>PATH</key>
		<string>$(xml_escape "$(dirname "$node"):/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")</string>
		<key>UNBIEN_NODE</key>
		<string>$(xml_escape "$node")</string>
		<key>UNBIEN_WEB_PORT</key>
		<string>$(xml_escape "$PORT")</string>
		<key>UNBIEN_STATE_DIR</key>
		<string>$(xml_escape "$STATE_DIR")</string>
		<key>UNBIEN_REPO_ROOT</key>
		<string>$(xml_escape "$REPO_ROOT")</string>
	</dict>
	<key>StandardOutPath</key>
	<string>$(xml_escape "$LOG_PATH")</string>
	<key>StandardErrorPath</key>
	<string>$(xml_escape "$LOG_PATH")</string>
</dict>
</plist>
PLIST
}

# KeepAlive=true rather than the relay's {Crashed, SuccessfulExit=false}: the
# page has no deliberate-stop path the way `start.sh relay down` does, and the
# whole point is that it comes back after a reboot, a crash, or a `kill`. A
# deliberate stop goes through `stop`, which unloads the job so it STAYS stopped.
render_unit() {
  local node="$1" out="${2:-$UNIT_PATH}" self
  self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  {
    printf '[Unit]\n'
    printf 'Description=un-bien web client page server (vite preview, port %s)\n' "$PORT"
    printf 'After=network-online.target\n\n'
    printf '[Service]\n'
    printf 'Type=simple\n'
    printf 'WorkingDirectory=%s\n' "$(sysd_quote "$WEB_DIR")"
    printf 'ExecStart=%s %s serve\n' "$(sysd_quote /bin/bash)" "$(sysd_quote "$self")"
    sysd_env HOME "$HOME"
    sysd_env UNBIEN_NODE "$node"
    sysd_env UNBIEN_WEB_PORT "$PORT"
    sysd_env UNBIEN_STATE_DIR "$STATE_DIR"
    sysd_env UNBIEN_REPO_ROOT "$REPO_ROOT"
    printf 'Restart=always\n'
    printf 'RestartSec=5\n'
    printf 'SyslogIdentifier=unbien-web\n\n'
    printf '[Install]\n'
    printf 'WantedBy=default.target\n'
  } >"$out"
}

# What the unit will exec, from whichever definition is on disk. Used by the
# "pointing at a file that is gone" check.
unit_argv() {
  case "$BACKEND" in
    systemd)
      unit_exists || return 1
      sed -n 's/^ExecStart=//p' "$UNIT_PATH" | head -1
      ;;
    *)
      plist_exists || return 1
      local i out="" a
      for i in 0 1 2 3 4 5; do
        a="$(/usr/libexec/PlistBuddy -c "Print :ProgramArguments:$i" "$PLIST" 2>/dev/null || true)"
        [[ -n "$a" ]] || break
        out+="${out:+ }$a"
      done
      printf '%s' "$out"
      ;;
  esac
}

plist_field() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }

# ── start / stop ───────────────────────────────────────────────────────────

stop_service() {
  case "$BACKEND" in
    systemd)
      have_systemctl || { say "!! no systemctl on PATH"; return 1; }
      say "==> systemctl --user stop $SYSTEMD_UNIT"
      systemctl --user stop "$SYSTEMD_UNIT" 2>/dev/null || true
      ;;
    *)
      # bootout, not kill: KeepAlive=true means a killed vite is back in ten
      # seconds. Unloading is the only way "stop" means stop.
      if loaded; then
        say "==> launchctl bootout $DOMAIN/$LABEL"
        launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null ||
          launchctl bootout "$DOMAIN" "$PLIST" 2>/dev/null || true
      else
        say "==> not loaded (ok)"
      fi
      ;;
  esac
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    listening_pid "$PORT" >/dev/null || break
    sleep 0.5
  done
}

start_service() {
  mkdir -p "$STATE_DIR"
  case "$BACKEND" in
    systemd)
      unit_exists || { say "!! no unit at $UNIT_PATH — run install first"; exit 1; }
      say "==> systemctl --user daemon-reload && enable --now $SYSTEMD_UNIT"
      systemctl --user daemon-reload 2>/dev/null || true
      systemctl --user enable --now "$SYSTEMD_UNIT" 2>/dev/null || {
        say "!! could not enable/start — inspect with: systemctl --user status $SYSTEMD_UNIT"
        say "   if that mentioned the user bus: systemd --user needs a login session"
        say "   and XDG_RUNTIME_DIR; on a headless box, enable linger."
        exit 1
      }
      systemctl --user restart "$SYSTEMD_UNIT" 2>/dev/null || true
      ;;
    *)
    [[ -f "$PLIST" ]] || { say "!! no plist at $PLIST — run install first"; exit 1; }
      say "==> launchctl bootstrap $DOMAIN $LABEL"
      launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null ||
        launchctl load "$PLIST" 2>/dev/null ||
        { say "!! bootstrap failed — inspect with: launchctl print $DOMAIN/$LABEL"; exit 1; }
      launchctl kickstart -k "$DOMAIN/$LABEL" 2>/dev/null || true
      ;;
  esac
}

# ── health ─────────────────────────────────────────────────────────────────
# What we assert is "answered with HTML", not "port is open". That is the whole
# lesson of the incident: a 502 or an empty 404 with no Content-Type is a
# perfectly open port, and it is exactly what makes a tablet download a
# document instead of loading the app. Status code plus content type is the
# smallest check that cannot pass on a broken deployment.
probe_page() {
  curl -sS -o /dev/null -w '%{http_code} %{content_type}' \
    --max-time 3 "http://127.0.0.1:$PORT/" 2>/dev/null || true
}

verify_running() {
  [[ "$VERIFY" == "1" ]] || return 0
  local i out code type
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    out="$(probe_page)"
    code="${out%% *}"
    type="${out#* }"
    [[ "$code" == "200" && "$type" == *html* ]] && {
      say "==> serving: GET http://127.0.0.1:$PORT/ -> $code $type  (build $(describe_build))"
      return 0
    }
    sleep 0.5
  done
  say "!! after 6s, GET http://127.0.0.1:$PORT/ answered '${out:-nothing}'."
  say "   need 200 + text/html. Anything else is what a phone downloads as a file:"
  case "$BACKEND" in
    systemd) say "   journalctl --user -u $SYSTEMD_UNIT -n 40" ;;
    *) say "   tail -40 $LOG_PATH; launchctl print $DOMAIN/$LABEL | head -30" ;;
  esac
  return 1
}

# ── status ─────────────────────────────────────────────────────────────────

LAUNCHD_DUMP=""
lfield() {
  local t=$'\t'"$1 = "
  awk -v t="$t" 'substr($0, 1, length(t)) == t { print substr($0, length(t) + 1); exit }' \
    <<<"$LAUNCHD_DUMP"
}

state_line() {
  local pid up
  case "$BACKEND" in
    systemd)
      if ! unit_exists; then say "state         not installed (no unit at $UNIT_PATH)"; return; fi
      if ! have_systemctl; then say "state         unknown (no systemctl on PATH)"; return; fi
      local st; st="$(systemctl --user is-active "$SYSTEMD_UNIT" 2>/dev/null || true)"
      pid="$(systemctl --user show "$SYSTEMD_UNIT" -p MainPID --value 2>/dev/null || true)"
      case "$st" in
        active)
          up="$(ps -o etime= -p "${pid:-0}" 2>/dev/null | tr -d ' ' || true)"
          say "state         running (pid ${pid:-?}${up:+, up $up})"
          ;;
        activating) say "state         starting" ;;
        failed) say "state         FAILED — systemd stopped retrying: systemctl --user status $SYSTEMD_UNIT" ;;
        *) say "state         stopped (${st:-inactive})" ;;
      esac
      ;;
    *)
      if ! plist_exists; then say "state         not installed (no plist at $PLIST)"; return; fi
      LAUNCHD_DUMP="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null || true)"
      if [[ -z "$LAUNCHD_DUMP" ]]; then
        say "state         stopped (plist installed, not loaded by launchd)"
        say "              start:  scripts/web-service.sh start"
        return
      fi
      local st last
      st="$(lfield state)"
      pid="$(lfield pid)"
      last="$(lfield 'last exit code')"
      case "$st" in
        running)
          up="$(ps -o etime= -p "${pid:-0}" 2>/dev/null | tr -d ' ' || true)"
          say "state         running (pid ${pid:-?}${up:+, up $up})"
          ;;
        "not running")
          say "state         stopped (loaded, no process${last:+, last exit code=$last})"
          say "              KeepAlive is on, so this is a crash loop launchd is"
          say "              throttling to one spawn per 10s:  tail -40 $LOG_PATH"
          ;;
        "spawn scheduled") say "state         starting (queued)" ;;
        *) say "state         ${st:-unknown} (pid ${pid:-none})" ;;
      esac
      ;;
  esac
}

# Does `tailscale serve` still front this port? A mismatch is invisible from the
# page side: the server is healthy, the URL is dead, and https.sh owns the edge.
edge_check() {
  command -v tailscale >/dev/null 2>&1 || return 0
  local out
  out="$( { tailscale serve status 2>/dev/null || true; } | head -40)"
  [[ -n "$out" ]] || return 0
  if grep -q "127.0.0.1:$PORT" <<<"$out"; then
    say "edge          tailscale serve fronts 127.0.0.1:$PORT"
  else
    say "edge          !! tailscale serve does NOT front 127.0.0.1:$PORT — the"
    say "              server may be fine while the https URL is dead. The edge is"
    say "              scripts/https.sh (UNBIEN_WEB_TARGET there vs --port $PORT here):"
    say "                scripts/https.sh status"
  fi
}

cmd_status() {
  state_line
  say "repo          $REPO_ROOT"
  say "serving       $DIST_DIR -> $(describe_build)"
  say "node          $(resolve_node_label)"
  say "port          $PORT (http://127.0.0.1:$PORT, tailscale-fronted as https)"
  say "backend       $BACKEND"
  case "$BACKEND" in
    systemd)
      say "unit          $UNIT_PATH"
      say "ExecStart     $(unit_argv || echo '(no unit installed)')"
      say "enabled       $(have_systemctl && systemctl --user is-enabled "$SYSTEMD_UNIT" 2>/dev/null || echo '(no unit, or no systemctl)')"
      say "logs          journalctl --user -u $SYSTEMD_UNIT -n 50"
      local lg
      lg="$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null || echo unknown)"
      say "linger        ${lg:-unknown} — without 'yes' this is down at boot and at logout"
      ;;
    *)
      say "plist         $PLIST"
      say "runs          $(unit_argv || echo '(no plist installed)')"
      if plist_exists; then
        say "RunAtLoad     $(plist_field RunAtLoad || echo '(unset)')"
        say "KeepAlive     $(plist_field KeepAlive || echo '(unset)')"
      fi
      say "logs          tail -40 $LOG_PATH"
      ;;
  esac
  local argv
  argv="$(unit_argv || true)"
  if [[ -n "$argv" && "$argv" != *"$REPO_ROOT"* && -n "$REPO_ROOT" ]]; then
    say ""
    say "!! the unit points outside this checkout ($REPO_ROOT)."
    say "   If the repo moved, the service runs a path that no longer exists:"
    say "     scripts/web-service.sh install"
  fi

  local probe code type pid
  probe="$(probe_page)"
  code="${probe%% *}"
  type="${probe#* }"
  if [[ -z "$probe" || "$code" == "000" ]]; then
    say "health        nothing listening on $PORT"
  elif [[ "$code" == "200" && "$type" == *html* ]]; then
    say "health        GET / -> $code $type   OK for a browser"
  else
    say "health        GET / -> $code ${type:-(no content-type)}   NOT renderable"
    say "              a phone turns this into a downloaded document: expect"
    say "              \`document.txt\` on iOS, an error page on Android."
  fi

  pid="$(listening_pid "$PORT" || true)"
  if [[ -n "$pid" ]] && ! loaded; then
    say ""
    say "!! port $PORT is answered but this service is NOT loaded (pid $pid,"
    say "   $(ps -o command= -p "$pid" 2>/dev/null | cut -c1-60)) — something is"
    say "   serving the page by hand: no supervision, and it is gone after a"
    say "   reboot or a logout. Make it the service instead:"
    say "     kill $pid && scripts/web-service.sh install"
  elif [[ -z "$pid" ]] && loaded; then
    say ""
    say "!! the service is loaded but nothing listens on $PORT — it is either"
    say "   crash-looping (see the log) or bound elsewhere (--port here is $PORT)."
  fi
  edge_check
}

# ── install / uninstall ────────────────────────────────────────────────────

backup_unit_file() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  local bak
  bak="$f.bak-$(date +%Y%m%d-%H%M%S)"
  cp "$f" "$bak"
  note "previous unit kept at $(basename "$bak")"
}

cmd_install() {
  local node; node="$(resolve_node)"
  if [[ -z "$node" ]]; then
    say "!! cannot find node on PATH. launchd's own PATH is /usr/bin:/bin:"
    say "   install must bake an absolute path into the unit."
    say "   pass one:  scripts/web-service.sh install --node /abs/path/to/node"
    exit 1
  fi
  [[ -x "$node" ]] || { say "!! node not runnable: $node"; exit 1; }
  [[ -f "$VITE_JS" ]] || {
    say "!! no vite at $VITE_JS — run: pnpm install   (from $REPO_ROOT)"
    exit 1
  }
  [[ -f "$DIST_DIR/index.html" ]] || {
    say "!! no build at $DIST_DIR — install will still work, but the service will"
    say "   refuse to start until one exists. Build it with:"
    say "     $WEB_DIR/scripts/build-swap.sh"
  }

  local pid; pid="$(listening_pid "$PORT" || true)"
  if [[ -n "$pid" ]] && ! loaded && [[ "$FORCE" != "1" ]]; then
    say "!! :$PORT is already held by pid $pid ($(ps -o command= -p "$pid" 2>/dev/null | cut -c1-70)),"
    say "   which this service does not own. vite preview uses strictPort: it will"
    say "   refuse the port and the job will crash-loop against it."
    say "   either hand that process over:"
    say "     kill $pid && scripts/web-service.sh install"
    say "   or force it anyway: --force"
    exit 1
  fi

  say "==> install $LABEL ($BACKEND, port $PORT, node $node)"
  case "$BACKEND" in
    systemd)
      mkdir -p "$SYSTEMD_DIR" "$STATE_DIR"
      backup_unit_file "$UNIT_PATH"
      render_unit "$node"
      note "unit written to $UNIT_PATH"
      stop_service
      start_service
      verify_running
      if [[ "$(loginctl show-user "$(id -un)" --property=Linger --value 2>/dev/null || echo unknown)" != "yes" ]]; then
        say ""
        note "linger is OFF: this unit is down from boot until you log in, and down"
        note "  again at every logout. For an always-on hub:"
        note "    sudo loginctl enable-linger $(id -un)"
      fi
      ;;
    *)
      mkdir -p "$(dirname "$PLIST")" "$STATE_DIR"
      backup_unit_file "$PLIST"
      render_plist "$node"
      note "plist written to $PLIST"
      stop_service
      start_service
      verify_running
      ;;
  esac
  say ""
  say "==> done. Open the tailnet URL with NO port after it: tailscale serve"
  say "    fronts $PORT as https. Both URLs and the edge config, in one view:"
  say "      scripts/https.sh status"
  say ""
  say "    A wrong port here is its own failure mode: :$RELAY_PORT is the RELAY's"
  say "    front, and it answers a browser's GET with text/plain. iOS turns any"
  say "    non-HTML response into a downloaded document.txt — which is how a"
  say "    perfectly healthy relay looks like a broken web client."
}

cmd_uninstall() {
  say "==> uninstall $LABEL"
  stop_service
  case "$BACKEND" in
    systemd)
      have_systemctl && systemctl --user disable "$SYSTEMD_UNIT" 2>/dev/null || true
      if unit_exists; then
        if [[ "$PURGE" == "1" ]]; then rm -f "$UNIT_PATH"; note "unit deleted"
        else
          mv "$UNIT_PATH" "$UNIT_PATH.disabled"
          note "unit kept as $(basename "$UNIT_PATH").disabled; restore: mv it back, re-run install"
        fi
      fi
      have_systemctl && systemctl --user daemon-reload 2>/dev/null || true
      ;;
    *)
      if plist_exists; then
        if [[ "$PURGE" == "1" ]]; then rm -f "$PLIST"; note "plist deleted"
        else
          mv "$PLIST" "$PLIST.disabled"
          note "plist kept as $(basename "$PLIST").disabled; restore: mv it back, re-run install"
        fi
      fi
      ;;
  esac
  say "==> dist/ and the relay were left alone"
}

# ── args ───────────────────────────────────────────────────────────────────
# The command may come before OR after the flags. `--backend systemd unit` is
# the order the flag list suggests and the order people type it; a parser that
# requires the command at $1 silently eats `--backend` as the command and then
# reports "unknown flag: systemd" — a confusing error for a correct command.
CMD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help | help)
      usage
      exit 0
      ;;
    --port) PORT="$2"; shift 2 ;;
    --node) NODE_BIN="$2"; shift 2 ;;
    --root)
      REPO_ROOT="$2"
      WEB_DIR="$REPO_ROOT/web-client"
      VITE_JS="$WEB_DIR/node_modules/vite/bin/vite.js"
      DIST_DIR="$WEB_DIR/dist"
      shift 2
      ;;
    --state-dir)
      STATE_DIR="$2"
      LOG_PATH="$STATE_DIR/web.log"
      shift 2
      ;;
    --backend) BACKEND="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --purge) PURGE=1; shift ;;
    --no-verify) VERIFY=0; shift ;;
    --*)
      say "unknown flag: $1"
      usage
      exit 2
      ;;
    *)
      if [[ -n "$CMD" ]]; then
        say "unexpected argument: $1 (command is already '$CMD')"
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
  serve) cmd_serve ;;
  install) cmd_install ;;
  uninstall) cmd_uninstall ;;
  start) start_service; verify_running ;;
  stop) stop_service ;;
  restart) stop_service; start_service; verify_running ;;
  unit)
    case "$BACKEND" in
      systemd) render_unit "$(resolve_node)" /dev/stdout ;;
      *) render_plist "$(resolve_node)" /dev/stdout ;;
    esac
    ;;
  *) say "unknown command: $CMD"; usage; exit 2 ;;
esac
