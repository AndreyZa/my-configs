#!/usr/bin/env bash
# Behavioural tests for scripts/update.sh with fake APT, Homebrew, mise and
# devops.sh. No sudo, packages or network; HOME is replaced only for the child.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FIXTURE=$(mktemp -d "${TMPDIR:-/tmp}/my-configs-update-test.XXXXXX")
trap 'rm -rf "$FIXTURE"' EXIT
BIN="$FIXTURE/bin"
HOME_DIR="$FIXTURE/home"
REPO="$FIXTURE/repo"
LOG="$FIXTURE/calls"
OUT="$FIXTURE/output"
PASS=0
pass() { PASS=$((PASS + 1)); printf 'ok %s - %s\n' "$PASS" "$1"; }
mkdir -p "$BIN" "$REPO/scripts" "$HOME_DIR/.config/mise/conf.d" "$HOME_DIR/project"
cp "$ROOT/scripts/update.sh" "$REPO/scripts/update.sh"
chmod 755 "$REPO/scripts/update.sh"
cat > "$REPO/scripts/devops.sh" <<'EOF'
#!/usr/bin/env bash
printf 'devops %s\n' "$*" >> "$FAKE_LOG"
EOF
# The installed command is a symlink; the script must find devops.sh via it.
COMMAND="$HOME_DIR/.local/share/my-configs/bin/my-configs-update"
mkdir -p "$(dirname "$COMMAND")"
ln -s "$REPO/scripts/update.sh" "$COMMAND"

cat > "$BIN/uname" <<'EOF'
#!/bin/sh
printf '%s\n' "$FAKE_UNAME"
EOF
cat > "$BIN/sudo" <<'EOF'
#!/bin/sh
exec "$@"
EOF
cat > "$BIN/apt-get" <<'EOF'
#!/bin/sh
printf 'apt-get %s\n' "$*" >> "$FAKE_LOG"
case "$*" in
  "upgrade -y") [ "${FAKE_FAIL:-}" != apt-upgrade ] || exit 100 ;;
  "-s autoremove")
    printf 'Reading package lists...\nRemv old-lib [1.0]\nRemv old-tool [2.0]\nNOTE: simulation\n' ;;
esac
EOF
cat > "$BIN/brew" <<'EOF'
#!/bin/sh
printf 'brew %s\n' "$*" >> "$FAKE_LOG"
if [ "$*" = "autoremove --dry-run" ]; then
  printf '==> Would autoremove 1 unneeded formula:\nold-formula\n'
fi
EOF
cat > "$BIN/mise" <<'EOF'
#!/bin/sh
printf 'mise %s @ %s\n' "$*" "$(pwd)" >> "$FAKE_LOG"
if [ "$*" = "ls --global --json" ]; then cat "$FAKE_MISE_JSON"; fi
EOF
chmod +x "$BIN"/*

# Personal tools live in config.toml; conf.d fragments and projects are not ours.
CONFIG="$HOME_DIR/.config/mise/config.toml"
PINNED="$HOME_DIR/.config/mise/conf.d/pinned.toml"
PROFILE="$HOME_DIR/.config/mise/conf.d/my-configs-devops.toml"
: > "$CONFIG"; : > "$PINNED"; : > "$PROFILE"; : > "$HOME_DIR/project/mise.toml"
python3 - "$FIXTURE/mise.json" "$CONFIG" "$PINNED" "$PROFILE" "$HOME_DIR/project/mise.toml" <<'PY'
import json, sys
out, config, pinned, profile, project = sys.argv[1:]
def entry(requested, version, path):
    return {"requested_version": requested, "version": version, "installed": True,
            "source": {"type": "mise.toml", "path": path}}
json.dump({
    "go": [entry("1.27.4", "1.27.4", config)],
    "node": [entry("22", "22.23.5", config)],
    "pipx:black": [entry("26.10.1", "26.10.1", config)],
    "python": [entry("3.12.9", "3.12.9", config), entry("3.11.4", "3.11.4", config)],
    "github:github/github-mcp-server": [entry("latest", "2.3.0", config)],
    "doctl": [entry("2.14.0", "2.14.0", pinned)],
    "kubectl": [entry("1.37.3", "1.37.3", profile)],
    "terraform": [entry("1.16.7", "1.16.7", project)],
    "mixed": [entry("1.0.0", "1.0.0", config), entry("2.0.0", "2.0.0", pinned)],
}, open(out, "w"))
PY

# A pty answers the removal question like a person at the terminal.
cat > "$FIXTURE/answer.py" <<'PY'
import os, pty, sys
answer = sys.argv[1].encode()
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[2], sys.argv[2:])
output, sent = b"", False
while True:
    try:
        data = os.read(fd, 1024)
    except OSError:
        break
    if not data:
        break
    output += data
    if not sent and b"[y/N]" in output:
        os.write(fd, answer)
        sent = True
_, status = os.waitpid(pid, 0)
sys.stdout.write(output.decode(errors="replace"))
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 1)
PY

run_update() {
  local platform=$1
  shift
  : > "$LOG"
  (cd "$HOME_DIR/project" && env -u XDG_CONFIG_HOME -u MISE_CONFIG_DIR -u MISE_GLOBAL_CONFIG_FILE \
    HOME="$HOME_DIR" PATH="$BIN:$PATH" FAKE_LOG="$LOG" FAKE_UNAME="$platform" \
    FAKE_MISE_JSON="$FIXTURE/mise.json" FAKE_FAIL="${FAKE_FAIL:-}" "$@") > "$OUT" 2>&1
}
expect_log() {
  printf '%s\n' "$@" > "$FIXTURE/expected"
  if ! diff -u "$FIXTURE/expected" "$LOG"; then cat "$OUT" >&2; exit 1; fi
}
MISE_STEPS=(
  'mise ls --global --json @ /'
  'mise upgrade --bump go pipx:black @ /'
  'mise upgrade github:github/github-mcp-server node python @ /'
  'mise prune --yes @ /'
)

run_update Linux "$COMMAND" < /dev/null
expect_log 'apt-get update' 'apt-get upgrade -y' 'apt-get -s autoremove' \
  'devops --update --skip-packages' "${MISE_STEPS[@]}" 'apt-get autoclean'
grep -q 'APT autoremove would remove (2): old-lib old-tool' "$OUT"
grep -q 'Kept: no terminal' "$OUT"
pass 'APT, DevOps profile and personal mise tools update in order; removal needs a terminal'

run_update Linux python3 "$FIXTURE/answer.py" y "$COMMAND"
expect_log 'apt-get update' 'apt-get upgrade -y' 'apt-get -s autoremove' 'apt-get autoremove -y' \
  'devops --update --skip-packages' "${MISE_STEPS[@]}" 'apt-get autoclean'
run_update Linux python3 "$FIXTURE/answer.py" $'\r' "$COMMAND"
expect_log 'apt-get update' 'apt-get upgrade -y' 'apt-get -s autoremove' \
  'devops --update --skip-packages' "${MISE_STEPS[@]}" 'apt-get autoclean'
pass 'autoremove runs only after an explicit y'

run_update Darwin python3 "$FIXTURE/answer.py" y "$COMMAND"
expect_log 'brew update' 'brew upgrade --yes' 'brew autoremove --dry-run' 'brew autoremove' \
  'devops --update --skip-packages' "${MISE_STEPS[@]}" 'brew cleanup'
grep -q 'Homebrew autoremove would remove (1): old-formula' "$OUT"
pass 'macOS uses Homebrew, never APT'

run_update Linux "$COMMAND" --skip-packages < /dev/null
expect_log 'devops --update --skip-packages' "${MISE_STEPS[@]}"
pass '--skip-packages updates only mise tools'

rm "$PROFILE"
run_update Linux "$COMMAND" --skip-packages < /dev/null
expect_log "${MISE_STEPS[@]}"
: > "$PROFILE"
pass 'an absent DevOps profile is not installed by update'

if FAKE_FAIL=apt-upgrade run_update Linux "$COMMAND" < /dev/null; then
  echo 'a failed APT upgrade must fail the update' >&2; exit 1
fi
expect_log 'apt-get update' 'apt-get upgrade -y'
pass 'a failed package upgrade stops before mise'

printf '%s update tests passed.\n' "$PASS"
