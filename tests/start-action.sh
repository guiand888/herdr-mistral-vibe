#!/bin/sh
# Exercise the Start Vibe action against a disposable Herdr server.
# Usage: tests/start-action.sh [plugin-directory]
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
PLUGIN_DIR=${1:-"$SCRIPT_DIR/.."}
PLUGIN_DIR=$(CDPATH='' cd -- "$PLUGIN_DIR" && pwd)
HERDR_BIN=${HERDR_BIN:-$(command -v herdr)}
PYTHON_BIN=${PYTHON_BIN:-$(command -v python3)}
ORIGINAL_PATH=$PATH

[ -f "$PLUGIN_DIR/herdr-plugin.toml" ] || {
  echo "no herdr-plugin.toml in $PLUGIN_DIR" >&2
  exit 2
}

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/herdr-vibe-start-action.XXXXXX")
TEST_HOME="$TMP_ROOT/home"
FAKE_BIN="$TMP_ROOT/bin"
CONFIG_PATH="$TMP_ROOT/config.toml"
SOCKET_PATH="$TMP_ROOT/herdr.sock"
MARKER_PATH="$TMP_ROOT/vibe.started"
VIBE_PID_PATH="$TMP_ROOT/vibe.pid"
SERVER_LOG="$TMP_ROOT/server.log"
LOGS_JSON="$TMP_ROOT/logs.json"
SESSION_NAME="start-action-$$"
SERVER_PID=""
TEST_PATH="$FAKE_BIN:$ORIGINAL_PATH"

mkdir -p "$TEST_HOME/.config" "$TEST_HOME/.cache" "$TEST_HOME/.local/state" "$FAKE_BIN"
: > "$CONFIG_PATH"

cat > "$FAKE_BIN/vibe" <<'EOF'
#!/bin/sh
printf 'started\n' >> "$VIBE_TEST_MARKER"
printf '%s\n' "$$" > "$VIBE_TEST_PID_FILE"
exec sleep 300
EOF
chmod +x "$FAKE_BIN/vibe"

herdr_test() {
  env -i \
    PATH="$TEST_PATH" \
    HOME="$TEST_HOME" \
    USER=test \
    LOGNAME=test \
    SHELL=/bin/sh \
    TERM=xterm-256color \
    LANG=C.UTF-8 \
    XDG_CONFIG_HOME="$TEST_HOME/.config" \
    XDG_CACHE_HOME="$TEST_HOME/.cache" \
    XDG_STATE_HOME="$TEST_HOME/.local/state" \
    HERDR_CONFIG_PATH="$CONFIG_PATH" \
    HERDR_SOCKET_PATH="$SOCKET_PATH" \
    VIBE_TEST_MARKER="$MARKER_PATH" \
    VIBE_TEST_PID_FILE="$VIBE_PID_PATH" \
    "$HERDR_BIN" --session "$SESSION_NAME" "$@"
}

stop_pid() {
  pid=$1
  case $pid in
    ''|*[!0-9]*) return ;;
  esac
  kill "$pid" 2>/dev/null || true
  attempt=0
  while kill -0 "$pid" 2>/dev/null && [ "$attempt" -lt 50 ]; do
    sleep 0.1
    attempt=$((attempt + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  status=$?
  trap - EXIT INT TERM
  set +e
  if [ -n "$SERVER_PID" ]; then
    herdr_test server stop >/dev/null 2>&1
    stop_pid "$SERVER_PID"
    wait "$SERVER_PID" 2>/dev/null
  fi
  if [ -f "$VIBE_PID_PATH" ]; then
    stop_pid "$(cat "$VIBE_PID_PATH")"
  fi
  if [ "${HERDR_VIBE_TEST_KEEP_TMP:-0}" = "1" ]; then
    printf 'test artifacts: %s\n' "$TMP_ROOT" >&2
  else
    chmod -R u+w "$TMP_ROOT" 2>/dev/null
    rm -rf "$TMP_ROOT"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  printf 'not ok - %s\n' "$*" >&2
  exit 1
}

# Start the server with the fake vibe first on PATH. env -i prevents the
# caller's live Herdr socket, pane context, and configuration from leaking in.
env -i \
  PATH="$TEST_PATH" \
  HOME="$TEST_HOME" \
  USER=test \
  LOGNAME=test \
  SHELL=/bin/sh \
  TERM=xterm-256color \
  LANG=C.UTF-8 \
  XDG_CONFIG_HOME="$TEST_HOME/.config" \
  XDG_CACHE_HOME="$TEST_HOME/.cache" \
  XDG_STATE_HOME="$TEST_HOME/.local/state" \
  HERDR_CONFIG_PATH="$CONFIG_PATH" \
  HERDR_SOCKET_PATH="$SOCKET_PATH" \
  VIBE_TEST_MARKER="$MARKER_PATH" \
  VIBE_TEST_PID_FILE="$VIBE_PID_PATH" \
  "$HERDR_BIN" --session "$SESSION_NAME" server >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!

attempt=0
until herdr_test workspace list >"$TMP_ROOT/workspaces.json" 2>"$TMP_ROOT/ready.err"; do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    cat "$SERVER_LOG" "$TMP_ROOT/ready.err" >&2
    fail "isolated Herdr server exited before becoming ready"
  fi
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 200 ]; then
    cat "$SERVER_LOG" "$TMP_ROOT/ready.err" >&2
    fail "timed out waiting for the isolated Herdr server"
  fi
  sleep 0.1
done

herdr_test workspace create --cwd "$TMP_ROOT" --label start-action --focus \
  >"$TMP_ROOT/workspace.json"
WORKSPACE_ID=$("$PYTHON_BIN" -c \
  'import json,sys; print(json.load(open(sys.argv[1]))["result"]["workspace"]["workspace_id"])' \
  "$TMP_ROOT/workspace.json")

herdr_test plugin link "$PLUGIN_DIR" >"$TMP_ROOT/link.json"
herdr_test plugin action invoke start --plugin herdr-vibe >"$TMP_ROOT/invoke.json"
LOG_ID=$("$PYTHON_BIN" -c \
  'import json,sys; print(json.load(open(sys.argv[1]))["result"]["log"]["log_id"])' \
  "$TMP_ROOT/invoke.json")

# Invocation only acknowledges asynchronous execution. The action's own log
# is the authoritative result and is what this regression test must inspect.
attempt=0
while :; do
  herdr_test plugin log list --plugin herdr-vibe --limit 50 >"$LOGS_JSON"
  STATUS=$("$PYTHON_BIN" -c \
    'import json,sys; logs=json.load(open(sys.argv[1]))["result"]["logs"]; print(next((log.get("status", "missing") for log in logs if log["log_id"] == sys.argv[2]), "missing"))' \
    "$LOGS_JSON" "$LOG_ID")
  [ "$STATUS" = "running" ] || break
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 100 ]; then
    cat "$LOGS_JSON" >&2
    fail "timed out waiting for the start action"
  fi
  sleep 0.1
done

if [ "$STATUS" != "succeeded" ]; then
  cat "$TMP_ROOT/invoke.json" "$LOGS_JSON" >&2
  fail "start action status was $STATUS instead of succeeded"
fi

PANE_ID=$("$PYTHON_BIN" -c \
  'import json,sys; logs=json.load(open(sys.argv[1]))["result"]["logs"]; log=next(log for log in logs if log["log_id"] == sys.argv[2]); payload=json.loads(log["stdout"]); print(payload["result"]["plugin_pane"]["pane"]["pane_id"])' \
  "$LOGS_JSON" "$LOG_ID")

attempt=0
while [ ! -s "$MARKER_PATH" ]; do
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 50 ]; then
    cat "$LOGS_JSON" >&2
    fail "the pane opened but the isolated fake vibe was not executed"
  fi
  sleep 0.1
done

grep -q '^started$' "$MARKER_PATH" || fail "unexpected fake vibe marker"
herdr_test pane list --workspace "$WORKSPACE_ID" >"$TMP_ROOT/panes.json"
"$PYTHON_BIN" -c \
  'import json,sys; panes=json.load(open(sys.argv[1]))["result"]["panes"]; sys.exit(0 if any(pane["pane_id"] == sys.argv[2] for pane in panes) else 1)' \
  "$TMP_ROOT/panes.json" "$PANE_ID" || fail "opened pane $PANE_ID was not listed"

printf 'ok - start action opened %s and launched the isolated vibe\n' "$PANE_ID"
