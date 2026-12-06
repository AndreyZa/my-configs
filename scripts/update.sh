#!/usr/bin/env bash
# One update for the whole machine; the zsh command "update" runs this script
# through ~/.local/share/my-configs/bin/my-configs-update.
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

SKIP_PACKAGES=0
usage() {
  cat <<'EOF'
Usage: my-configs-update [--skip-packages]

Bring this machine up to date, in this order:
  1. APT (Ubuntu/Debian) or Homebrew: refresh and upgrade all packages. What
     autoremove would delete is listed first and removed only after "y".
  2. The my-configs DevOps profile, if installed: devops.sh --update.
  3. Personal mise tools from ~/.config/mise/config.toml. An exact version
     ("1.27.4") moves to the newest release and is rewritten in that file
     (mise upgrade --bump); a range ("22", "latest") is upgraded within it.
     Tools defined elsewhere (conf.d fragments, projects) are left as they are.
  4. mise prune, then the package manager's cache cleanup.
--skip-packages  Only the mise steps: no APT/Homebrew, sudo or questions.
EOF
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --skip-packages) SKIP_PACKAGES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

log() { printf 'update: %s\n' "$*"; }
die() { printf 'update: %s\n' "$*" >&2; exit 1; }

# The installed command is a symlink; devops.sh lives next to the real script.
script_dir() {
  local path=$1 dir link
  while [ -L "$path" ]; do
    dir=$(cd -P "$(dirname "$path")" && pwd)
    link=$(readlink "$path")
    case "$link" in /*) path=$link ;; *) path="$dir/$link" ;; esac
  done
  cd -P "$(dirname "$path")" && pwd
}
REPO=$(cd "$(script_dir "${BASH_SOURCE[0]}")/.." && pwd)
PLATFORM=$(uname -s)
# Same location as scripts/devops.sh.
DEVOPS_PROFILE="$HOME/.config/mise/conf.d/my-configs-devops.toml"
PERSONAL_CONFIG=${MISE_GLOBAL_CONFIG_FILE:-${MISE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/mise}/config.toml}

as_admin() {
  if [ "$(id -u)" -eq 0 ]; then "$@"
  else command -v sudo >/dev/null 2>&1 || die 'sudo is required for APT'; sudo "$@"
  fi
}
find_brew() {
  if command -v brew >/dev/null 2>&1; then command -v brew
  elif [ -x /opt/homebrew/bin/brew ]; then printf '%s\n' /opt/homebrew/bin/brew
  elif [ -x /usr/local/bin/brew ]; then printf '%s\n' /usr/local/bin/brew
  else return 1
  fi
}
find_mise() {
  if command -v mise >/dev/null 2>&1; then command -v mise
  elif [ -x /opt/homebrew/bin/mise ]; then printf '%s\n' /opt/homebrew/bin/mise
  elif [ -x /usr/local/bin/mise ]; then printf '%s\n' /usr/local/bin/mise
  else return 1
  fi
}
# Autoremove once deleted needed network packages: never remove unseen.
confirm_removal() {
  local manager=$1 answer=''
  shift
  log "$manager autoremove would remove ($#): $*"
  if [ ! -t 0 ]; then
    log 'Kept: no terminal to confirm the removal'
    return 1
  fi
  read -r -n 1 -p 'Remove them? [y/N] ' answer || true
  printf '\n'
  case "$answer" in y|Y) return 0 ;; *) return 1 ;; esac
}

CLEANUP=''
BREW=''
if [ "$SKIP_PACKAGES" -eq 0 ]; then
  case "$PLATFORM" in
    Linux)
      if command -v apt-get >/dev/null 2>&1; then
        log 'APT packages'
        as_admin apt-get update
        as_admin apt-get upgrade -y
        removable=()
        while IFS= read -r package; do
          [ -z "$package" ] || removable+=("$package")
        done <<EOF
$(apt-get -s autoremove 2>/dev/null | awk '/^Remv /{print $2}')
EOF
        if [ "${#removable[@]}" -gt 0 ] && confirm_removal APT "${removable[@]}"; then
          as_admin apt-get autoremove -y
        fi
        CLEANUP=apt
      else
        log 'No APT on this system; skipping OS packages'
      fi
      ;;
    Darwin)
      BREW=$(find_brew) || die 'Homebrew is missing'
      log 'Homebrew packages'
      "$BREW" update
      "$BREW" upgrade --yes
      removable=()
      while IFS= read -r package; do
        [ -z "$package" ] || removable+=("$package")
      done <<EOF
$("$BREW" autoremove --dry-run 2>/dev/null | grep -v '^==>' || true)
EOF
      if [ "${#removable[@]}" -gt 0 ] && confirm_removal Homebrew "${removable[@]}"; then
        "$BREW" autoremove
      fi
      CLEANUP=brew
      ;;
    *) die "Unsupported OS: $PLATFORM" ;;
  esac
fi

if [ -f "$DEVOPS_PROFILE" ]; then
  log 'DevOps profile'
  "$BASH" "$REPO/scripts/devops.sh" --update --skip-packages
fi

if MISE=$(find_mise); then
  # Run from / so that no project's mise.toml takes part in listing or --bump.
  mise_global() { (cd / && "$MISE" "$@"); }
  # One line per personal tool: "bump<TAB>tool" for an exact version, otherwise
  # "range<TAB>tool". Tools with any request outside the personal file are skipped.
  listing=$(mise_global ls --global --json | python3 -I -c '
import json, os, sys

config = sys.argv[1]

def personal(entry):
    path = (entry.get("source") or {}).get("path")
    return bool(path) and os.path.exists(path) and os.path.exists(config) \
        and os.path.samefile(path, config)

for tool, entries in sorted(json.load(sys.stdin).items()):
    if not entries or not all(personal(entry) for entry in entries):
        continue
    requested = entries[0].get("requested_version") or ""
    exact = len(entries) == 1 and requested[:1].isdigit() \
        and requested == entries[0].get("version")
    print(("bump" if exact else "range") + "\t" + tool)
' "$PERSONAL_CONFIG")
  bump=()
  range=()
  while IFS=$'\t' read -r mode tool; do
    case "$mode" in
      bump) bump+=("$tool") ;;
      range) range+=("$tool") ;;
    esac
  done <<EOF
$listing
EOF
  if [ "${#bump[@]}" -gt 0 ]; then
    log "mise: newest releases for ${bump[*]}"
    mise_global upgrade --bump "${bump[@]}"
  fi
  if [ "${#range[@]}" -gt 0 ]; then
    log "mise: within configured ranges for ${range[*]}"
    mise_global upgrade "${range[@]}"
  fi
  # Versions that no tracked config references any more.
  mise_global prune --yes
else
  log 'mise is not installed; skipping tools'
fi

case "$CLEANUP" in
  apt) as_admin apt-get autoclean >/dev/null ;;
  brew) "$BREW" cleanup ;;
esac
log 'Done'
