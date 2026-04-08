#!/usr/bin/env bash
# Export Chrome's cookie jar via DevTools (CDP). Not stealthy: kills Chrome, relaunches with debugging.
#
# Usage: ./cookie_crimes.sh
# Requires: macOS, Google Chrome, curl, rsync (for profile copy; bundled on macOS), mktemp, chmod.
# DevTools /json: Bash string heuristic first; if that misses, jq is used (PATH, or auto-download to ~/.local/share/…, no sudo).
# websocat is also auto-downloaded to $TMPDIR per run.
#
# Env:
#   REMOTE_DEBUGGING_PORT           default 9222
#   CHROME                          path to Chrome binary
#   USER_DATA_DIR                   Chrome profile root (folder containing Default/)
#   COOKIE_CRIMES_RESTORE_SESSION=1  also pass --restore-last-session (slower; can delay DevTools)
#   COOKIE_CRIMES_BIND_DEBUG_ADDR=1    pass --remote-debugging-address=127.0.0.1 (try if DevTools never appears)
#   COOKIE_CRIMES_EXTRA_CHROME_FLAGS   extra args (quoted string) before the startup URL
#   COOKIE_CRIMES_SKIP_PROFILE_COPY=1  use an empty temp profile (fast; no real cookies)
#   COOKIE_CRIMES_JQ                  use this jq binary (skip auto-download when set and executable)
#   COOKIE_CRIMES_NO_EMBED_JQ=1       do not download jq; require bash heuristic or jq in PATH
#   COOKIE_CRIMES_JQ_VERSION          default 1.7.1 (jqlang/jq release tag suffix, e.g. 1.7.1)
#   COOKIE_CRIMES_JQ_CACHE           directory for downloaded jq (default: ~/.local/share/cookie_crimes/bin)
#
# Current Chromium refuses remote debugging when --user-data-dir is the *default* install path.
# This script clones your profile under $TMPDIR, launches Chrome against the clone, then deletes it.

set -euo pipefail

REMOTE_DEBUGGING_PORT="${REMOTE_DEBUGGING_PORT:-9222}"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
USER_DATA_DIR="${USER_DATA_DIR:-$HOME/Library/Application Support/Google/Chrome}"
WEBSOCAT_VERSION="${WEBSOCAT_VERSION:-v1.14.1}"
TMPROOT="${TMPDIR:-/tmp}"
WEBSOCAT_PATH="${WEBSOCAT_PATH:-$TMPROOT/cookie_crimes_websocat.$$}"
CHROME_ERR_LOG="${TMPROOT}/cookie_crimes_chrome_$$.log"
RUNTIME_USER_DATA_DIR=""
JQ_CMD=""
_JQ_BOOTSTRAPPED=0

# ------------------------------------------------------------------------------
shutdown_chrome_before_profile_rm() {
  # Chrome keeps the temp user-data-dir open; rm -rf then fails or leaves junk.
  killall "Google Chrome" 2>/dev/null || true
  local _
  for _ in $(seq 1 40); do
    pgrep -f "Google Chrome\\.app" >/dev/null 2>&1 || return 0
    sleep 0.25
  done
}

cleanup() {
  [[ -n "${WEBSOCAT_PATH:-}" && -f "$WEBSOCAT_PATH" ]] && rm -f "$WEBSOCAT_PATH"
  if [[ -n "${RUNTIME_USER_DATA_DIR:-}" && -d "${RUNTIME_USER_DATA_DIR:-}" ]]; then
    shutdown_chrome_before_profile_rm
    rm -rf "$RUNTIME_USER_DATA_DIR" 2>/dev/null || true
  fi
  # CHROME_ERR_LOG removed on success path only
}
trap cleanup EXIT

die() { echo "error: $*" >&2; exit 1; }

jq_download_url() {
  local ver="${COOKIE_CRIMES_JQ_VERSION:-1.7.1}"
  case "$(uname -m)" in
    arm64)  echo "https://github.com/jqlang/jq/releases/download/jq-${ver}/jq-macos-arm64" ;;
    x86_64) echo "https://github.com/jqlang/jq/releases/download/jq-${ver}/jq-macos-amd64" ;;
    *)      die "jq auto-download: unsupported CPU $(uname -m)" ;;
  esac
}

# Resolve jq: $COOKIE_CRIMES_JQ, then PATH, else curl binary to ~/.local/share/… (no sudo).
ensure_jq_once() {
  [[ "$_JQ_BOOTSTRAPPED" == "1" ]] && return 0
  _JQ_BOOTSTRAPPED=1

  if [[ -n "${COOKIE_CRIMES_JQ:-}" && -x "${COOKIE_CRIMES_JQ}" ]]; then
    JQ_CMD="${COOKIE_CRIMES_JQ}"
    return 0
  fi
  if command -v jq >/dev/null 2>&1; then
    JQ_CMD="$(command -v jq)"
    return 0
  fi
  if [[ "${COOKIE_CRIMES_NO_EMBED_JQ:-}" == "1" ]]; then
    return 1
  fi

  local ver url dir bin
  ver="${COOKIE_CRIMES_JQ_VERSION:-1.7.1}"
  dir="${COOKIE_CRIMES_JQ_CACHE:-$HOME/.local/share/cookie_crimes/bin}"
  bin="${dir}/jq-${ver}-$(uname -m)"
  if [[ -x "$bin" ]]; then
    JQ_CMD="$bin"
    return 0
  fi
  url="$(jq_download_url)"
  echo "info: downloading jq ${ver} for /json parsing (no sudo) → ${bin}" >&2
  mkdir -p "$dir"
  curl -fSL "$url" -o "$bin" || die "failed to download jq from $url (install jq or fix network)"
  chmod +x "$bin"
  xattr -c "$bin" 2>/dev/null || true
  JQ_CMD="$bin"
}

# ------------------------------------------------------------------------------
websocat_download_url() {
  case "$(uname -m)" in
    arm64)  echo "https://github.com/vi/websocat/releases/download/${WEBSOCAT_VERSION}/websocat.aarch64-apple-darwin" ;;
    x86_64) echo "https://github.com/vi/websocat/releases/download/${WEBSOCAT_VERSION}/websocat.x86_64-apple-darwin" ;;
    *)      die "unsupported arch $(uname -m); install websocat and set WEBSOCAT_PATH" ;;
  esac
}

# Stop Chrome so the profile is not locked; wait until no relevant processes remain.
purge_chrome_sessions() {
  local i
  for i in $(seq 1 40); do
    killall "Google Chrome" 2>/dev/null || true
    if ! pgrep -f "Google Chrome\\.app" >/dev/null 2>&1; then
      sleep 1
      # Stale single-instance files can block the next launch after a force-kill.
      rm -f "$USER_DATA_DIR/SingletonLock" \
            "$USER_DATA_DIR/SingletonSocket" \
            "$USER_DATA_DIR/SingletonCookie" 2>/dev/null || true
      return 0
    fi
    sleep 0.5
  done
  die 'Google Chrome still running after kill attempts — quit it manually, then retry.'
}

devtools_http_ok() {
  local p="$REMOTE_DEBUGGING_PORT"
  curl -sf "http://127.0.0.1:${p}/json" >/dev/null 2>&1 \
    || curl -sf "http://127.0.0.1:${p}/json/version" >/dev/null 2>&1 \
    || curl -sf "http://127.0.0.1:${p}/json/list" >/dev/null 2>&1 \
    || curl -sf "http://localhost:${p}/json" >/dev/null 2>&1
}

# ----------- /json parsing: Bash heuristic, then jq (system or auto-downloaded) -----------

# After the first "type":"page", take the next "webSocketDebuggerUrl":"…" (typical key order from Chrome).
cc_bash_pick_page_ws() {
  local json="$1"
  local marker='"type":"page"'
  [[ "$json" == *"$marker"* ]] || return 1
  local after="${json#*$marker}"
  local pref='"webSocketDebuggerUrl":"'
  [[ "$after" == *"$pref"* ]] || return 1
  local tail="${after#*$pref}"
  printf '%s' "${tail%%\"*}"
}

# stdin: JSON array. stdout: webSocket URL or empty.
cc_jq_pick_ws_stream() {
  ensure_jq_once || return 1
  "$JQ_CMD" -r '
    ([.[] | select(.type == "page") | .webSocketDebuggerUrl]
      | map(select(. != null and . != "")) | first)
    // ([.[] | select((.type // "") != "service_worker" and (.type // "") != "shared_worker")
          | .webSocketDebuggerUrl]
      | map(select(. != null and . != "")) | first)
    // empty
  ' 2>/dev/null
}

# Pick a *page* DevTools WebSocket (Network.getAllCookies needs this on current Chrome).
page_websocket_url() {
  local port="$REMOTE_DEBUGGING_PORT" json base u
  local -a urls=(
    "http://127.0.0.1:${port}/json"
    "http://127.0.0.1:${port}/json/list"
    "http://localhost:${port}/json"
  )
  for base in "${urls[@]}"; do
    json="$(curl -sf --max-time 3 "$base" 2>/dev/null)" || continue
    [[ -n "$json" ]] || continue

    u="$(cc_bash_pick_page_ws "$json" 2>/dev/null || true)"
    [[ -n "$u" ]] && { printf '%s' "$u"; return 0; }

    u="$(printf '%s' "$json" | cc_jq_pick_ws_stream || true)"
    [[ -n "$u" ]] && { printf '%s' "$u"; return 0; }
  done
  return 1
}

normalize_ws_url() {
  local u="$1"
  u="${u//ws:\/\/localhost:/ws://127.0.0.1:}"
  u="${u//wss:\/\/localhost:/wss://127.0.0.1:}"
  printf '%s' "$u"
}

# Chrome will not enable DevTools on the canonical default profile directory. Clone to a temp path.
prepare_runtime_user_data_dir() {
  local src="$1"
  RUNTIME_USER_DATA_DIR="$(mktemp -d "${TMPROOT%/}/cookie_crimes_ud.XXXXXX")"
  [[ -d "$RUNTIME_USER_DATA_DIR" ]] || die "mktemp -d failed"

  if [[ "${COOKIE_CRIMES_SKIP_PROFILE_COPY:-}" == "1" ]]; then
    return 0
  fi

  echo "info: copying Chrome profile for DevTools (may take a bit)…" >&2
  command -v rsync >/dev/null 2>&1 || die "rsync is required for profile copy (/usr/bin/rsync on macOS)"
  rsync -a \
    --exclude '**/Cache/**' \
    --exclude '**/Code Cache/**' \
    --exclude '**/GPUCache/**' \
    --exclude '**/DawnWebGPUCache/**' \
    --exclude '**/DawnGraphiteCache/**' \
    --exclude '**/Service Worker/**' \
    "$src/" "$RUNTIME_USER_DATA_DIR/"

  rm -f "$RUNTIME_USER_DATA_DIR/SingletonLock" \
        "$RUNTIME_USER_DATA_DIR/SingletonSocket" \
        "$RUNTIME_USER_DATA_DIR/SingletonCookie" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
[[ -f "$CHROME" ]] || die "Chrome not found: $CHROME"
[[ -d "$USER_DATA_DIR" ]] || die "Chrome user data dir missing: $USER_DATA_DIR"
command -v curl >/dev/null 2>&1 || die "curl is required (install Xcode CLT or use a Mac with curl in PATH)"

: >"$CHROME_ERR_LOG"

WEBSOCAT_URL="$(websocat_download_url)"
curl -fsSL "$WEBSOCAT_URL" -o "$WEBSOCAT_PATH" || die "failed to download websocat from $WEBSOCAT_URL"
chmod +x "$WEBSOCAT_PATH"
xattr -c "$WEBSOCAT_PATH" 2>/dev/null || true

purge_chrome_sessions
prepare_runtime_user_data_dir "$USER_DATA_DIR"

launch_argv=(
  "$CHROME"
  --user-data-dir="$RUNTIME_USER_DATA_DIR"
  --remote-debugging-port="$REMOTE_DEBUGGING_PORT"
  # Quoted so * is not pathname-expanded by the shell.
  '--remote-allow-origins=*'
  --no-first-run
  --disable-background-networking
  --disable-component-update
  --crash-dumps-dir=/tmp
)

# Some Mac/Chrome builds never expose DevTools with an explicit bind address; others need it.
if [[ "${COOKIE_CRIMES_BIND_DEBUG_ADDR:-}" == "1" ]]; then
  launch_argv+=(--remote-debugging-address=127.0.0.1)
fi

# Session restore can sit on “Restoring…” for a long time before DevTools answers.
if [[ "${COOKIE_CRIMES_RESTORE_SESSION:-}" == "1" ]]; then
  launch_argv+=(--restore-last-session)
fi

# Always open a tab so a *page* target exists even with an empty/fresh session.
launch_argv+=(about:blank)

if [[ -n "${COOKIE_CRIMES_EXTRA_CHROME_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  launch_argv+=(${COOKIE_CRIMES_EXTRA_CHROME_FLAGS})
fi

# Tee Chrome’s own errors to a file (was hidden; made “nothing happens” impossible to debug).
"${launch_argv[@]}" >>"$CHROME_ERR_LOG" 2>&1 &
disown 2>/dev/null || true

# Wait for DevTools HTTP (long cap: heavy profiles / disk).
for i in $(seq 1 240); do
  if devtools_http_ok; then
    break
  fi
  if [[ "$i" -eq 240 ]]; then
    echo "error: DevTools never became ready on port ${REMOTE_DEBUGGING_PORT} (waited ~120s)." >&2
    echo "If the log says remote debugging needs a non-default user-data-dir, ensure this script is up to date (it copies your profile to /tmp)." >&2
    echo "Hints: busy port: REMOTE_DEBUGGING_PORT=9223  |  try: COOKIE_CRIMES_BIND_DEBUG_ADDR=1" >&2
    echo "--- tail of Chrome stderr (${CHROME_ERR_LOG}) ---" >&2
    tail -n 80 "$CHROME_ERR_LOG" >&2 || true
    exit 1
  fi
  sleep 0.5
done

# Wait for a *page* target (session restore can take a moment).
WS_RAW=""
for _ in $(seq 1 120); do
  WS_RAW="$(page_websocket_url || true)"
  [[ -n "$WS_RAW" ]] && break
  sleep 0.5
done
if [[ -z "$WS_RAW" ]]; then
  echo "error: no DevTools page WebSocket after DevTools HTTP was up." >&2
  tail -n 80 "$CHROME_ERR_LOG" >&2 || true
  exit 1
fi

WS="$(normalize_ws_url "$WS_RAW")"

# CDP wants JSON-RPC with a params object; --jsonrpc on websocat can mangle frames (-32700 parse errors).
REQ_NET='{"id":1,"method":"Network.getAllCookies","params":{}}'
REQ_STOR='{"id":2,"method":"Storage.getCookies","params":{}}'

cdp_request() {
  # -t: text frames (CDP JSON-RPC); -n1: one message each way; -B: large reply buffer.
  printf '%s\n' "$1" | "$WEBSOCAT_PATH" -n1 -t -B 50000000 "$2" 2>/dev/null || true
}

OUT="$(cdp_request "$REQ_NET" "$WS")"

if echo "$OUT" | grep -q '"error"'; then
  OUT="$(cdp_request "$REQ_STOR" "$WS")"
fi

[[ -n "$OUT" ]] || die "empty response from DevTools WebSocket"
if echo "$OUT" | grep -q '"error"'; then
  die "CDP error (check Chrome): $OUT"
fi

rm -f "$CHROME_ERR_LOG"
echo "$OUT"
