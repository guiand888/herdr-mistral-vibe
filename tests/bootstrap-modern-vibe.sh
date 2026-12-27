#!/bin/sh
# Test bootstrap hook registration without network, real Vibe, or real Herdr.
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
ORIGINAL_PATH=$PATH
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/herdr-bootstrap-modern.XXXXXX")
CASE_DIR=""

cleanup() {
  status=$?
  trap - EXIT INT TERM
  chmod -R u+w "$TMP_ROOT" 2>/dev/null || true
  rm -rf "$TMP_ROOT"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  printf 'not ok - %s\n' "$*" >&2
  if [ -n "$CASE_DIR" ]; then
    for file in output calls.log git.log; do
      if [ -f "$CASE_DIR/$file" ]; then
        printf '%s\n' "--- $file ---" >&2
        cat "$CASE_DIR/$file" >&2
      fi
    done
  fi
  exit 1
}

assert_contains() {
  grep -F -- "$2" "$1" >/dev/null 2>&1 || fail "$1 does not contain: $2"
}

assert_not_contains() {
  if grep -F -- "$2" "$1" >/dev/null 2>&1; then
    fail "$1 unexpectedly contains: $2"
  fi
}

assert_empty() {
  [ ! -s "$1" ] || fail "$1 is not empty"
}

mkdir -p "$TMP_ROOT/bin"
cat > "$TMP_ROOT/bin/vibe" <<'EOF'
#!/bin/sh
printf 'vibe %s\n' "$FAKE_VIBE_VERSION"
EOF
cat > "$TMP_ROOT/bin/git" <<'EOF'
#!/bin/sh
if [ "$1" = "clone" ]; then
  shift
  for destination; do :; done
  mkdir -p "$destination/.git"
  printf '{"version":"1.2.0"}\n' > "$destination/plugin.json"
  cat > "$destination/install.sh" <<'INSTALL'
#!/bin/sh
printf '%s\n' "${1:-install}" >> "$CALL_LOG"
INSTALL
  chmod +x "$destination/install.sh"
  printf 'clone\n' >> "$GIT_LOG"
  exit 0
fi
printf 'unexpected %s\n' "$*" >> "$GIT_LOG"
exit 1
EOF
chmod +x "$TMP_ROOT/bin/vibe" "$TMP_ROOT/bin/git"

new_case() {
  CASE_DIR="$TMP_ROOT/$1"
  mkdir -p "$CASE_DIR/home" "$CASE_DIR/vibe-home" "$CASE_DIR/plugin-config"
  : > "$CASE_DIR/calls.log"
  : > "$CASE_DIR/git.log"
}

run_bootstrap() {
  version=$1
  shift
  if ! env \
    PATH="$TMP_ROOT/bin:$ORIGINAL_PATH" \
    HOME="$CASE_DIR/home" \
    VIBE_HOME="$CASE_DIR/vibe-home" \
    HERDR_PLUGIN_CONFIG_DIR="$CASE_DIR/plugin-config" \
    FAKE_VIBE_VERSION="$version" \
    CALL_LOG="$CASE_DIR/calls.log" \
    GIT_LOG="$CASE_DIR/git.log" \
    "$REPO_ROOT/scripts/bootstrap-vibe-integration.sh" "$@" \
    >"$CASE_DIR/output" 2>&1; then
    fail "bootstrap exited nonzero for Vibe $version"
  fi
}

new_case legacy
run_bootstrap 3.0.3
assert_contains "$CASE_DIR/calls.log" 'install'
assert_contains "$CASE_DIR/git.log" 'clone'

new_case native-boundary
run_bootstrap 3.0.4
assert_empty "$CASE_DIR/calls.log"
assert_contains "$CASE_DIR/output" 'Vibe 3.0.4 supports native plugin hooks; skipped the legacy user-hook installer'
assert_not_contains "$CASE_DIR/output" 'built-in herdr reporter'
[ -f "$CASE_DIR/vibe-home/plugins/herdr-vibe/plugin.json" ] || fail 'modern bootstrap did not clone the plugin'

new_case builtin-before
run_bootstrap 3.2.0
assert_empty "$CASE_DIR/calls.log"
assert_contains "$CASE_DIR/output" 'Vibe 3.2.0 supports native plugin hooks'
assert_not_contains "$CASE_DIR/output" 'built-in herdr reporter'

new_case builtin-boundary
run_bootstrap 3.2.1
assert_empty "$CASE_DIR/calls.log"
assert_contains "$CASE_DIR/output" 'Vibe 3.2.1 supports native plugin hooks'
assert_contains "$CASE_DIR/output" 'Vibe 3.2.1 includes the built-in herdr reporter'

new_case existing-legacy
mkdir -p "$CASE_DIR/vibe-home/herdr-vibe"
printf 'custom asset\n' > "$CASE_DIR/vibe-home/herdr-vibe/custom-script"
cat > "$CASE_DIR/vibe-home/hooks.toml" <<'EOF'
[[hooks]]
name = "unrelated-hook"
type = "post_agent"
command = "true"
# >>> herdr-vibe >>>
[[hooks]]
name = "herdr-vibe-report-idle"
type = "post_agent"
command = "true"
# <<< herdr-vibe <<<
EOF
cp "$CASE_DIR/vibe-home/hooks.toml" "$CASE_DIR/hooks.before"
run_bootstrap 3.2.9
assert_empty "$CASE_DIR/calls.log"
cmp "$CASE_DIR/hooks.before" "$CASE_DIR/vibe-home/hooks.toml" || fail 'existing hooks were modified'
[ -f "$CASE_DIR/vibe-home/herdr-vibe/custom-script" ] || fail 'custom asset was removed'
assert_contains "$CASE_DIR/output" 'legacy user hooks are present; leaving them unchanged'
assert_contains "$CASE_DIR/output" 'Vibe 3.2.9 includes the built-in herdr reporter'

new_case native-disabled
cat > "$CASE_DIR/vibe-home/config.toml" <<'EOF'
disabled_plugins = ["herdr-vibe"]
EOF
cp "$CASE_DIR/vibe-home/config.toml" "$CASE_DIR/config.before"
run_bootstrap 3.2.9
assert_empty "$CASE_DIR/calls.log"
cmp "$CASE_DIR/config.before" "$CASE_DIR/vibe-home/config.toml" || fail 'plugin configuration was modified'
assert_contains "$CASE_DIR/output" 'Verify herdr-vibe is enabled with /plugins'

new_case unknown-version
run_bootstrap unknown
assert_contains "$CASE_DIR/calls.log" 'install'

new_case opt-out
touch "$CASE_DIR/plugin-config/disable-vibe-integration-bootstrap"
run_bootstrap 3.2.9
assert_empty "$CASE_DIR/calls.log"
assert_empty "$CASE_DIR/git.log"
assert_contains "$CASE_DIR/output" 'opt-out marker present'
[ ! -e "$CASE_DIR/vibe-home/plugins/herdr-vibe" ] || fail 'opt-out cloned the plugin'

printf 'ok - bootstrap version boundaries, preservation, fallback, and opt-out\n'
