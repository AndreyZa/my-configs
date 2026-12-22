#!/usr/bin/env bash
# Behavioural regression tests; native mise integration runs separately in CI.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BASH_BIN=$BASH
PYTHON_BIN=$(command -v python3)
FIXTURE=$(mktemp -d "${TMPDIR:-/tmp}/my-configs-devops-test.XXXXXX")
trap 'rm -rf "$FIXTURE"' EXIT
BIN="$FIXTURE/bin"
TARGET="$FIXTURE/target"
LOG="$FIXTURE/calls"
mkdir -p "$BIN"
: > "$LOG"
cat > "$FIXTURE/mise-model.py" <<'PY'
import json, os, re, stat, sys
from pathlib import Path
args = sys.argv[1:]
with open(os.environ['FAKE_LOG'], 'a') as stream:
    stream.write(' '.join(args) + '\n')
profile = Path(os.environ['MISE_GLOBAL_CONFIG_FILE'])
data = Path(os.environ['MISE_DATA_DIR'])
shims = Path(os.environ['MISE_SHIMS_DIR'])
# Installing or resolving against the live config is itself a regression.
assert profile != Path(os.environ['FAKE_LIVE_PROFILE'])
assert Path(os.environ['MISE_CONFIG_DIR']) != Path(os.environ['FAKE_LIVE_PROFILE']).parent.parent

def read_tools():
    tools = {}
    for line in profile.read_text().splitlines():
        match = re.match(r'^("[^"]+"|[\w:/-]+)\s*=\s*(.*)$', line)
        if not match:
            continue
        name = match[1].strip('"')
        value = match[2]
        if value.startswith('{'):
            tools[name] = dict(re.findall(r'(\w+)\s*=\s*"([^"]*)"', value))
        else:
            tools[name] = json.loads(value)
    return tools

def parse_key(key):
    # mise 2026.8.x interprets embedded CLI quotes as part of the tool name.
    # Reject that spelling instead of silently normalizing it in this model.
    assert '"' not in key, 'Quoted CLI key breaks older mise: ' + key
    match = re.fullmatch(r'tools\.([\w:/-]+)(?:\.(\w+))?', key)
    assert match, key
    return match[1], match[2]

def names(tool):
    if tool == 'pipx:ansible-core':
        return ['ansible', 'ansible-playbook', 'ansible-galaxy', 'ansible-vault']
    if tool == 'pipx:ansible-lint':
        return ['ansible-lint']
    if tool in ('pipx:yamllint', 'pipx:pre-commit'):
        return [tool.split(':')[1]]
    if tool == 'github:mirceanton/kubectl-switch':
        return ['kubectl-switch']
    if tool == 'krew':
        return ['krew', 'kubectl-krew']
    if tool == 'uv':
        return ['uv', 'uvx']
    if tool == 'pulumi':
        # Release 2.0.0 drops a command that 1.0.0 shipped.
        dropped = ['pulumi-language-yaml'] if read_tools()[tool].startswith('1.') else []
        return ['pulumi', 'pulumi-language-go'] + dropped
    return [tool]

def location(name):
    if name in ('ansible-lint', 'yamllint', 'pre-commit'):
        tool = 'pipx:' + name
    elif name == 'kubectl-krew':
        tool = 'krew'
    elif name == 'kubectl-switch':
        tool = 'github:mirceanton/kubectl-switch'
    elif name.startswith('pulumi-'):
        tool = 'pulumi'
    else:
        tool = 'pipx:ansible-core' if name.startswith('ansible') else ('uv' if name == 'uvx' else name)
    value = read_tools()[tool]
    version = value['version'] if isinstance(value, dict) else value
    return data / 'installs' / re.sub('[:/]', '-', tool) / version / 'bin' / name

def fail_requested(tool, phase):
    if os.environ.get('FAKE_FAIL_TOOL') != tool or os.environ.get('FAKE_FAILURE_PHASE', 'install') != phase:
        return
    kind = os.environ.get('FAKE_FAILURE_KIND', '404')
    prefix = 'mise ERROR Failed to install aqua:' + tool + '@1.0.0: '
    if kind in ('404', '403', '500'):
        status = {'404': ('client', 'Not Found'), '403': ('client', 'Forbidden'), '500': ('server', 'Internal Server Error')}[kind]
        print(prefix + 'HTTP status ' + status[0] + ' error (' + kind + ' ' + status[1] + ') for url (https://example.invalid/release)', file=sys.stderr)
    elif kind == 'checksum':
        print('mise ERROR checksum mismatch for downloaded archive', file=sys.stderr)
    elif kind == 'mixed':
        print(prefix + 'HTTP status client error (404 Not Found) for url (https://example.invalid/release)', file=sys.stderr)
        print('mise ERROR checksum verification failed', file=sys.stderr)
    else:
        print('mise ERROR connection timed out for https://example.invalid/build-404', file=sys.stderr)
    print('mise ERROR Version: 2026.11.7 linux-x64', file=sys.stderr)
    print('mise ERROR Run with --verbose for more information', file=sys.stderr)
    sys.exit(7)

def create_shim(name):
    shims.mkdir(parents=True, exist_ok=True)
    destination = shims / name
    if destination.exists() or destination.is_symlink():
        destination.unlink()
    destination.symlink_to(os.environ['FAKE_MISE_REAL'])

if args[0] == '--version':
    print(os.environ.get('FAKE_MISE_VERSION', '2026.12.6') + ' linux-x64 (2026-12-09)')
elif args[0] == 'latest':
    fail_requested(args[1].split('@')[0], 'latest')
    print(os.environ.get('FAKE_LATEST_VERSION', '1.0.0'))
elif args[:2] == ['config', 'get']:
    name, field = parse_key(args[-1])
    value = read_tools().get(name)
    if field:
        value = value.get(field) if isinstance(value, dict) else None
    if value is None:
        sys.exit(1)
    print(value)
elif args[:2] == ['config', 'set']:
    name, field = parse_key(args[-2]); value = args[-1]
    tools = read_tools()
    if field:
        entry = tools.get(name, {})
        if isinstance(entry, str):
            entry = {'version': entry}
        entry[field] = value
        value = entry
    rendered = ('{ ' + ', '.join(k + ' = ' + json.dumps(v) for k, v in value.items()) + ' }') if isinstance(value, dict) else json.dumps(value)
    replacement = json.dumps(name) + ' = ' + rendered
    lines = profile.read_text().splitlines()
    for number, line in enumerate(lines):
        if re.match(r'^("' + re.escape(name) + r'"|' + re.escape(name) + r')\s*=', line):
            lines[number] = replacement
            break
    else:
        lines.append(replacement)
    profile.write_text('\n'.join(lines) + '\n')
elif args[0] == 'use' and '--remove' in args:
    tool = args[args.index('--remove') + 1]
    lines = [line for line in profile.read_text().splitlines()
             if not re.match(r'^("' + re.escape(tool) + r'"|' + re.escape(tool) + r')\s*=', line)]
    profile.write_text('\n'.join(lines) + '\n')
elif args[0] == 'install':
    force = '--force' in args
    for tool in [arg for arg in args[1:] if not arg.startswith('-')]:
        # Simulate an automatically-created shim before a download fails.
        if os.environ.get('FAKE_FAIL_TOOL') == tool:
            create_shim(names(tool)[0])
        fail_requested(tool, 'install')
        for name in names(tool):
            executable = location(name)
            if force or not executable.exists():
                executable.parent.mkdir(parents=True, exist_ok=True)
                executable.write_text('#!/bin/sh\nprintf "' + name + '\\n"\n')
                executable.chmod(0o755)
                if os.environ.get('FAKE_NONEXEC_TOOL') == tool:
                    executable.chmod(0o644)
            create_shim(name)
        if os.environ.get('FAKE_INSTALL_FAIL') == '1':
            sys.exit(7)
elif args[0] == 'reshim':
    # Like mise, cover every installed version, not only the selected one.
    for executable in (data / 'installs').glob('*/*/bin/*'):
        create_shim(executable.name)
elif args[0] == 'which':
    if not location(args[1]).exists():
        print('mise ERROR ' + args[1] + ' is a mise bin however it is not currently active.', file=sys.stderr)
        sys.exit(1)
    print(location(args[1]))
else:
    raise RuntimeError('Unexpected mise invocation: ' + repr(args))
PY
cat > "$BIN/mise" <<'EOF'
#!/usr/bin/env bash
exec "$FAKE_PYTHON" "$FAKE_MISE_MODEL" "$@"
EOF
chmod +x "$BIN/mise"
run_profile() {
  env PATH="$BIN:/usr/bin:/bin" FAKE_LOG="$LOG" FAKE_INSTALL_FAIL="${FAKE_INSTALL_FAIL:-0}" \
    FAKE_LATEST_VERSION="${FAKE_LATEST_VERSION:-1.0.0}" FAKE_PYTHON="$PYTHON_BIN" \
    FAKE_FAIL_TOOL="${FAKE_FAIL_TOOL:-}" FAKE_FAILURE_KIND="${FAKE_FAILURE_KIND:-404}" \
    FAKE_FAILURE_PHASE="${FAKE_FAILURE_PHASE:-install}" FAKE_NONEXEC_TOOL="${FAKE_NONEXEC_TOOL:-}" \
    FAKE_MISE_VERSION="${FAKE_MISE_VERSION:-2026.12.6}" \
    FAKE_MISE_MODEL="$FIXTURE/mise-model.py" FAKE_MISE_REAL="$BIN/mise" \
    FAKE_LIVE_PROFILE="$TARGET/.config/mise/conf.d/my-configs-devops.toml" \
    "$BASH_BIN" "$ROOT/scripts/devops.sh" --target-dir "$TARGET" --skip-packages "$@"
}
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
snapshot() {
  "$PYTHON_BIN" - "$TARGET" <<'PY'
import hashlib, json, os, stat, sys
from pathlib import Path
root=Path(sys.argv[1]); result={}
for p in [root, *sorted(root.rglob('*'))]:
    s=p.lstat(); row={'mode':stat.S_IMODE(s.st_mode),'mtime_ns':s.st_mtime_ns,'size':s.st_size}
    if p.is_symlink(): row['target']=os.readlink(p)
    elif p.is_file(): row['sha256']=hashlib.sha256(p.read_bytes()).hexdigest()
    result[str(p.relative_to(root))]=row
print(json.dumps(result,sort_keys=True))
PY
}

if run_profile --check > "$FIXTURE/output" 2>&1; then fail 'missing profile check succeeded'; fi
[ ! -e "$TARGET" ] || fail '--check created target'
[ ! -s "$LOG" ] || fail '--check executed mise'

# An older mise would leave krew without kubectl-krew: stop before installing.
for old_version in 2026.12.5 2026.9.30 2025.12.6; do
  if FAKE_MISE_VERSION=$old_version run_profile > "$FIXTURE/output" 2>&1; then fail "mise $old_version accepted"; fi
  grep -q "mise $old_version is too old" "$FIXTURE/output" || fail 'old mise was not explained'
done
if grep -Eq '^(install|latest) ' "$LOG"; then fail 'old mise resolved or installed tools'; fi
[ ! -e "$TARGET" ] || fail 'old mise created target'
for new_version in 2026.12.10 2027.1.0; do
  TARGET="$FIXTURE/mise-$new_version"
  FAKE_MISE_VERSION=$new_version run_profile > "$FIXTURE/output" 2>&1 || fail "mise $new_version rejected"
done

# A partial first install must not expose shims or replace existing commands.
for failed_case in fresh existing; do
  TARGET="$FIXTURE/failed-$failed_case"
  if [ "$failed_case" = existing ]; then
    mkdir -p "$TARGET/.local/share/mise/shims"
    printf '#!/bin/sh\nexit 42\n' > "$TARGET/.local/share/mise/shims/kubectl"
    chmod +x "$TARGET/.local/share/mise/shims/kubectl"
    cp "$TARGET/.local/share/mise/shims/kubectl" "$FIXTURE/original-shim"
  fi
  if FAKE_INSTALL_FAIL=1 run_profile > "$FIXTURE/output" 2>&1; then fail 'failed first install succeeded'; fi
  [ ! -e "$TARGET/.config/mise/conf.d/my-configs-devops.toml" ] || fail 'failed install exposed profile'
  [ ! -e "$TARGET/.local/share/mise/shims/helm" ] || fail 'failed install exposed shim'
  if [ "$failed_case" = existing ]; then
    cmp -s "$TARGET/.local/share/mise/shims/kubectl" "$FIXTURE/original-shim" || fail 'existing shim changed'
  else
    [ ! -e "$TARGET/.local/share/mise/shims" ] || fail 'failed install created live shims'
  fi
done
TARGET="$FIXTURE/target"
: > "$LOG"
mkdir -p "$TARGET/.config/mise/conf.d"
printf '[tools]\nnode = "24"\n' > "$TARGET/.config/mise/config.toml"
printf '[tools]\nrust = "stable"\n' > "$TARGET/.config/mise/conf.d/user.toml"
cp "$TARGET/.config/mise/config.toml" "$FIXTURE/user-config"
cp "$TARGET/.config/mise/conf.d/user.toml" "$FIXTURE/user-fragment"
run_profile > "$FIXTURE/output"
grep -q 'tools.pipx:ansible-core.uvx_args' "$LOG" || fail 'backend option path was not exercised'
grep -q 'tools.pipx:ansible-lint.uvx_args' "$LOG" || fail 'ansible-lint did not get the isolated Python'
[ "$(readlink "$TARGET/.local/share/mise/shims/ansible-lint")" = "$BIN/mise" ] || fail 'ansible-lint shim missing'
grep -q '^exe:ansible-lint	.*/pipx-ansible-lint/' "$TARGET/.local/state/my-configs/devops-executables.tsv" \
  || fail 'ansible-lint resolved to the wrong package'
[ "$(readlink "$TARGET/.local/share/mise/shims/yamllint")" = "$BIN/mise" ] || fail 'yamllint shim missing'
grep -q '^"pipx:yamllint" = .*uvx_args = "--python 3.14"' "$TARGET/.config/mise/conf.d/my-configs-devops.toml" \
  || fail 'yamllint did not get its own isolated Python'
[ "$(readlink "$TARGET/.local/share/mise/shims/pre-commit")" = "$BIN/mise" ] || fail 'pre-commit shim missing'
grep -q '^"pipx:pre-commit" = .*uvx_args = "--python 3.14"' "$TARGET/.config/mise/conf.d/my-configs-devops.toml" \
  || fail 'pre-commit did not get its own isolated Python'
[ "$(readlink "$TARGET/.local/share/mise/shims/kubectl-krew")" = "$BIN/mise" ] || fail 'kubectl-krew shim missing'
grep -q '^exe:kubectl-krew	.*/installs/krew/' "$TARGET/.local/state/my-configs/devops-executables.tsv" \
  || fail 'kubectl-krew resolved to the wrong tool'
[ "$(readlink "$TARGET/.local/share/mise/shims/kubectl-switch")" = "$BIN/mise" ] || fail 'kubectl-switch shim missing'
grep -q '^exe:kubectl-switch	.*/installs/github-mirceanton-kubectl-switch/' "$TARGET/.local/state/my-configs/devops-executables.tsv" \
  || fail 'kubectl-switch resolved to the wrong tool'
if grep -q 'tools\."' "$LOG"; then fail 'quoted CLI tool key was used'; fi
PROFILE="$TARGET/.config/mise/conf.d/my-configs-devops.toml"
MANIFEST="$TARGET/.local/state/my-configs/devops-executables.tsv"
[ -f "$PROFILE" ] || fail 'profile missing'
# Upgrade legacy path-only metadata without reinstalling healthy tools.
awk -F '\t' 'BEGIN {OFS="\t"} $1 == "profile_sha256" {print $1,$2} /^exe:/ && $1 != "exe:uv" && $1 != "exe:ansible-playbook" {sub(/^exe:/,"",$1); print $1,$2}' "$MANIFEST" > "$FIXTURE/v1-manifest"
cp "$FIXTURE/v1-manifest" "$MANIFEST"
: > "$LOG"
run_profile > "$FIXTURE/output"
if grep -q '^install ' "$LOG"; then fail 'metadata migration reinstalled healthy tools'; fi
grep -q '^schema' "$MANIFEST" || fail 'legacy manifest was not upgraded'
snapshot > "$FIXTURE/before.json"
cp "$LOG" "$FIXTURE/previous-log"
run_profile > "$FIXTURE/output"
snapshot > "$FIXTURE/after.json"
cmp -s "$FIXTURE/before.json" "$FIXTURE/after.json" || fail 'default repeat wrote managed tree'
cmp -s "$LOG" "$FIXTURE/previous-log" || fail 'default repeat called mise'
run_profile --check > "$FIXTURE/output"
cmp -s "$LOG" "$FIXTURE/previous-log" || fail '--check called mise'

# Resolving identical releases must preserve modes, contents and nanosecond mtimes.
: > "$LOG"
run_profile --update > "$FIXTURE/output"
snapshot > "$FIXTURE/after.json"
cmp -s "$FIXTURE/before.json" "$FIXTURE/after.json" || fail 'same-version update wrote managed tree'
if grep -Eq '^(install|reshim|config set) ' "$LOG"; then fail 'same-version update installed or rewrote config'; fi
[ -z "$(find "$TARGET/.local/state/my-configs" -name 'devops-backup-*' -print)" ] || fail 'same-version backup'

# Missing/corrupted binaries must be repaired, not mistaken for a no-op.
executable=$(awk -F '\t' '$1 == "exe:kubectl" {print $2}' "$MANIFEST")
rm "$executable"
if run_profile --check > "$FIXTURE/output" 2>&1; then fail 'missing binary check succeeded'; fi
: > "$LOG"
run_profile > "$FIXTURE/output"
grep -q '^install --force kubectl$' "$LOG" || fail 'missing binary was not repaired specifically'
run_profile --check > "$FIXTURE/output"
printf 'corrupt\n' >> "$executable"
: > "$LOG"
run_profile > "$FIXTURE/output"
grep -q '^install --force kubectl$' "$LOG" || fail 'corrupted binary was not repaired'
run_profile --check > "$FIXTURE/output"

# Broken shims require reshimming, without redownloading working tools.
rm "$TARGET/.local/share/mise/shims/ansible"
: > "$LOG"
run_profile > "$FIXTURE/output"
grep -q '^reshim$' "$LOG" || fail 'missing shim not repaired'
if grep -q '^install ' "$LOG"; then fail 'shim repair unnecessarily installed tools'; fi
rm "$TARGET/.local/share/mise/shims/helm"
ln -s /bin/true "$TARGET/.local/share/mise/shims/helm"
: > "$LOG"
run_profile > "$FIXTURE/output"
if grep -q '^install ' "$LOG"; then fail 'wrong shim target unnecessarily installed tools'; fi
[ "$(readlink "$TARGET/.local/share/mise/shims/helm")" = "$BIN/mise" ] || fail 'wrong shim target retained'

# A newer release creates exactly one backup, while a failed update stays private.
cp "$PROFILE" "$FIXTURE/old-profile"
FAKE_LATEST_VERSION=2.0.0 run_profile --update > "$FIXTURE/output"
[ "$(find "$TARGET/.local/state/my-configs" -name 'devops-backup-*' -print | wc -l | tr -d ' ')" -eq 1 ] || fail 'new release backup count'
backup=$(find "$TARGET/.local/state/my-configs" -path '*/devops-backup-*/my-configs-devops.toml' -print)
cmp -s "$backup" "$FIXTURE/old-profile" || fail 'backup content mismatch'
cp "$PROFILE" "$FIXTURE/good-profile"
cp "$MANIFEST" "$FIXTURE/good-manifest"
shim_before=$(readlink "$TARGET/.local/share/mise/shims/kubectl")
if FAKE_LATEST_VERSION=3.0.0 FAKE_INSTALL_FAIL=1 run_profile --update > "$FIXTURE/output" 2>&1; then fail 'failed update succeeded'; fi
cmp -s "$PROFILE" "$FIXTURE/good-profile" || fail 'failed update exposed profile'
cmp -s "$MANIFEST" "$FIXTURE/good-manifest" || fail 'failed update changed manifest'
[ "$(readlink "$TARGET/.local/share/mise/shims/kubectl")" = "$shim_before" ] || fail 'failed update changed shim'
[ "$(find "$TARGET/.local/state/my-configs" -name 'devops-backup-*' -print | wc -l | tr -d ' ')" -eq 1 ] || fail 'failed update made backup'

printf '\n# User edit\n' >> "$PROFILE"
cp "$PROFILE" "$FIXTURE/edited-profile"
cp "$LOG" "$FIXTURE/previous-log"
if run_profile > "$FIXTURE/output" 2>&1; then fail 'local edits accepted without update'; fi
cmp -s "$PROFILE" "$FIXTURE/edited-profile" || fail 'local edits lost'
cmp -s "$LOG" "$FIXTURE/previous-log" || fail 'conflict invoked mise'
printf 'foreign lock\n' > "$TARGET/.config/mise/mise.lock"
if run_profile --update > "$FIXTURE/output" 2>&1; then fail 'foreign global lock accepted'; fi
cmp -s "$TARGET/.config/mise/config.toml" "$FIXTURE/user-config" || fail 'foreign global config changed'
cmp -s "$TARGET/.config/mise/conf.d/user.toml" "$FIXTURE/user-fragment" || fail 'foreign fragment changed'

# A confirmed HTTP 404 is optional, but produces an explicitly partial profile.
TARGET="$FIXTURE/http404-fresh"
: > "$LOG"
FAKE_FAIL_TOOL=terraform run_profile > "$FIXTURE/output" 2>&1
grep -q 'WARNING: terraform: HTTP 404' "$FIXTURE/output" || fail '404 warning missing'
[ ! -e "$TARGET/.local/share/mise/shims/terraform" ] || fail '404 exposed a broken Terraform shim'
if grep -q '^"terraform"' "$TARGET/.config/mise/conf.d/my-configs-devops.toml"; then fail 'unavailable tool stayed selected'; fi
for name in kubectl helm kubecolor kubectl-krew kubectl-switch terragrunt uv ansible ansible-playbook ansible-lint yamllint pre-commit; do
  [ -x "$TARGET/.local/share/mise/shims/$name" ] || fail "404 prevented $name installation"
done
if run_profile --check > "$FIXTURE/output" 2>&1; then fail 'partial profile reported healthy'; fi
grep -q 'Missing terraform:' "$FIXTURE/output" || fail '--check did not name the missing CLI'
# Persistent 404 is tried once; healthy tools are never reinstalled or resolved.
: > "$LOG"
FAKE_FAIL_TOOL=terraform run_profile > "$FIXTURE/output" 2>&1
[ "$(grep -c '^install ' "$LOG")" -eq 1 ] || fail 'partial repeat installed more than the missing tool'
grep -q '^install --force terraform$' "$LOG" || fail 'partial repeat skipped missing Terraform'
[ "$(grep -c '^latest ' "$LOG")" -eq 1 ] || fail 'partial repeat resolved healthy tools'
: > "$LOG"
run_profile > "$FIXTURE/output"
[ "$(grep -c '^install ' "$LOG")" -eq 1 ] || fail 'recovery installed healthy tools'
run_profile --check > "$FIXTURE/output"
cp "$LOG" "$FIXTURE/recovered-log"
run_profile > "$FIXTURE/output"
cmp -s "$LOG" "$FIXTURE/recovered-log" || fail 'recovered full profile lost no-op'

# Version resolution can also fail with 404; never attempt installation afterwards.
TARGET="$FIXTURE/http404-latest"
: > "$LOG"
FAKE_FAIL_TOOL=terraform FAKE_FAILURE_PHASE=latest run_profile > "$FIXTURE/output" 2>&1
if grep -Eq '^install( --force)? terraform$' "$LOG"; then fail 'attempted install after resolver 404'; fi
[ -x "$TARGET/.local/share/mise/shims/ansible" ] || fail 'resolver 404 stopped later tools'
if run_profile --check > "$FIXTURE/output" 2>&1; then fail 'resolver 404 profile reported healthy'; fi

# A foreign shim must survive; only unchanged shims owned by our manifest are removed.
TARGET="$FIXTURE/http404-foreign"
mkdir -p "$TARGET/.local/share/mise/shims"
printf '#!/bin/sh\nexit 42\n' > "$TARGET/.local/share/mise/shims/terraform"
chmod +x "$TARGET/.local/share/mise/shims/terraform"
cp "$TARGET/.local/share/mise/shims/terraform" "$FIXTURE/foreign-terraform"
FAKE_FAIL_TOOL=terraform run_profile > "$FIXTURE/output" 2>&1
cmp -s "$TARGET/.local/share/mise/shims/terraform" "$FIXTURE/foreign-terraform" || fail '404 deleted/replaced a foreign shim'
TARGET="$FIXTURE/http404-owned"
run_profile > "$FIXTURE/output"
owned_manifest="$TARGET/.local/state/my-configs/devops-executables.tsv"
owned_executable=$(awk -F '\t' '$1 == "exe:terraform" {print $2}' "$owned_manifest")
rm "$owned_executable"
FAKE_FAIL_TOOL=terraform run_profile > "$FIXTURE/output" 2>&1
[ ! -e "$TARGET/.local/share/mise/shims/terraform" ] || fail '404 retained an owned broken shim'
if run_profile --check > "$FIXTURE/output" 2>&1; then fail 'owned missing tool reported healthy'; fi
run_profile > "$FIXTURE/output"
run_profile --check > "$FIXTURE/output"

# An update's 404 keeps a healthy previous version while other tools move forward.
TARGET="$FIXTURE/http404-update"
run_profile > "$FIXTURE/output"
old_terraform=$(awk -F '\t' '$1 == "exe:terraform" {print $2}' "$TARGET/.local/state/my-configs/devops-executables.tsv")
FAKE_FAIL_TOOL=terraform FAKE_LATEST_VERSION=2.0.0 run_profile --update > "$FIXTURE/output" 2>&1
grep -q 'keeping installed version 1.0.0' "$FIXTURE/output" || fail 'old-version fallback warning missing'
update_profile="$TARGET/.config/mise/conf.d/my-configs-devops.toml"
grep -q '^"terraform" = "1.0.0"$' "$update_profile" || fail '404 replaced the working Terraform version'
grep -q '^"terragrunt" = "2.0.0"$' "$update_profile" || fail '404 rolled back a successful later update'
[ -x "$old_terraform" ] || fail '404 destroyed the previous Terraform executable'
run_profile --check > "$FIXTURE/output"

# A command dropped by a new release lives on only in the old version, which
# "mise prune" removes together with its shim. The profile must not expect it.
TARGET="$FIXTURE/dropped-command"
run_profile > "$FIXTURE/output"
dropped_manifest="$TARGET/.local/state/my-configs/devops-executables.tsv"
grep -q '^shim:pulumi-language-yaml	' "$dropped_manifest" || fail 'auxiliary command was not recorded'
FAKE_LATEST_VERSION=2.0.0 run_profile --update > "$FIXTURE/output"
grep -q '^shim:pulumi-language-go	' "$dropped_manifest" || fail 'update lost a current auxiliary command'
if grep -q '^shim:pulumi-language-yaml	' "$dropped_manifest"; then fail 'update recorded a command of the old version'; fi
rm -rf "$TARGET"/.local/share/mise/installs/*/1.0.0
rm -f "$TARGET/.local/share/mise/shims/pulumi-language-yaml"
run_profile --check > "$FIXTURE/output" || fail 'pruning the old version broke the profile'

# Without uv, do not enter Python tool installation or retry it indefinitely.
TARGET="$FIXTURE/http404-uv"
: > "$LOG"
FAKE_FAIL_TOOL=uv run_profile > "$FIXTURE/output" 2>&1
if grep -E '^(install|latest) .*pipx:' "$LOG" >/dev/null; then fail 'Python tool attempted without uv'; fi
[ ! -e "$TARGET/.local/share/mise/shims/uv" ] || fail '404 uv shim published'
[ ! -e "$TARGET/.local/share/mise/shims/ansible" ] || fail 'Ansible shim published without uv'
[ ! -e "$TARGET/.local/share/mise/shims/ansible-lint" ] || fail 'ansible-lint shim published without uv'
[ ! -e "$TARGET/.local/share/mise/shims/yamllint" ] || fail 'yamllint shim published without uv'
[ ! -e "$TARGET/.local/share/mise/shims/pre-commit" ] || fail 'pre-commit shim published without uv'
[ -x "$TARGET/.local/share/mise/shims/terraform" ] || fail 'uv failure stopped independent tools'
if run_profile --check > "$FIXTURE/output" 2>&1; then fail 'missing uv/Ansible reported healthy'; fi
: > "$LOG"
run_profile > "$FIXTURE/output"
[ "$(grep -c '^install ' "$LOG")" -eq 5 ] || fail 'uv recovery reinstalled independent tools'
run_profile --check > "$FIXTURE/output"

# Changed uv options for the same version must rebuild that Python environment.
TARGET="$FIXTURE/options-change"
run_profile > "$FIXTURE/output"
options_profile="$TARGET/.config/mise/conf.d/my-configs-devops.toml"
sed -i.bak -E '/^"pipx:ansible-(core|lint)"/s/uvx_args = "[^"]*"/uvx_args = "--python 3.13"/' "$options_profile"
rm -f "$options_profile.bak"
: > "$LOG"
run_profile --update > "$FIXTURE/output"
grep -q '^install --force pipx:ansible-core$' "$LOG" || fail 'changed uv options did not rebuild Ansible'
grep -q '^install --force pipx:ansible-lint$' "$LOG" || fail 'changed uv options did not rebuild ansible-lint'
if grep -Eq '^install( --force)? (kubectl|helm|terraform)$' "$LOG"; then fail 'option change reinstalled unrelated tools'; fi
if grep -q 'python 3.13' "$options_profile"; then fail 'stale uv options kept in profile'; fi
run_profile --check > "$FIXTURE/output"

# kubectl can follow a cluster's minor version; the choice persists across runs.
TARGET="$FIXTURE/kubectl-track"
run_profile > "$FIXTURE/output"
for name in gh glab vault k9s kubectx kubens pulumi crane shellcheck kubeconform tflint; do
  [ -x "$TARGET/.local/share/mise/shims/$name" ] || fail "$name shim missing"
done
track_file="$TARGET/.local/state/my-configs/devops-kubectl-track"
[ ! -e "$track_file" ] || fail 'default profile pinned a kubectl track'
if run_profile --kubectl-track 1.36 > "$FIXTURE/output" 2>&1; then fail 'track change applied without --update'; fi
grep -q 'rerun with --update' "$FIXTURE/output" || fail 'track change did not ask for --update'
[ ! -e "$track_file" ] || fail 'rejected track change was remembered'
: > "$LOG"
FAKE_LATEST_VERSION=1.36.9 run_profile --update --kubectl-track 1.36 > "$FIXTURE/output"
grep -q '^latest kubectl@1.36$' "$LOG" || fail 'kubectl track was not resolved'
grep -q '^latest helm@latest$' "$LOG" || fail 'other tools left the latest channel'
[ "$(cat "$track_file")" = 1.36 ] || fail 'kubectl track not remembered'
: > "$LOG"
run_profile > "$FIXTURE/output"
[ ! -s "$LOG" ] || fail 'remembered track did not keep the profile current'
run_profile --check > "$FIXTURE/output"
: > "$LOG"
run_profile --update > "$FIXTURE/output"
grep -q '^latest kubectl@1.36$' "$LOG" || fail 'plain --update forgot the kubectl track'
run_profile --update --kubectl-track latest > "$FIXTURE/output"
[ ! -e "$track_file" ] || fail 'latest kept a kubectl track'
run_profile --check > "$FIXTURE/output"
if run_profile --kubectl-track 1.36.1 > "$FIXTURE/output" 2>&1; then fail 'patch-level track accepted'; fi

# Release archives can contain a regular binary without its executable bit.
TARGET="$FIXTURE/nonexec-terragrunt"
FAKE_NONEXEC_TOOL=terragrunt run_profile > "$FIXTURE/output"
nonexec_executable=$(awk -F '\t' '$1 == "exe:terragrunt" {print $2}' "$TARGET/.local/state/my-configs/devops-executables.tsv")
[ -x "$nonexec_executable" ] || fail 'non-executable Terragrunt was not repaired'
run_profile --check > "$FIXTURE/output"

# HTTP 403/500, integrity errors and unrelated text containing 404 remain fatal.
for kind in 403 500 checksum mixed timeout; do
  TARGET="$FIXTURE/fatal-$kind"
  if FAKE_FAIL_TOOL=terraform FAKE_FAILURE_KIND="$kind" run_profile > "$FIXTURE/output" 2>&1; then fail "$kind was ignored"; fi
  [ ! -e "$TARGET/.config/mise/conf.d/my-configs-devops.toml" ] || fail "$kind exposed a partial live profile"
  [ ! -e "$TARGET/.local/share/mise/shims" ] || fail "$kind exposed live shims"
done
# A failed tee/log write must be fatal even if the complete text mentions 404.
TARGET="$FIXTURE/http404-owned"
owned_executable=$(awk -F '\t' '$1 == "exe:terraform" {print $2}' "$TARGET/.local/state/my-configs/devops-executables.tsv")
rm "$owned_executable"
cat > "$BIN/tee" <<'EOF'
#!/bin/sh
/usr/bin/tee "$@"
exit 9
EOF
chmod +x "$BIN/tee"
if FAKE_FAIL_TOOL=terraform run_profile > "$FIXTURE/output" 2>&1; then fail 'tee failure was ignored'; fi
grep -q 'cannot save the complete mise download log' "$FIXTURE/output" || fail 'tee failure was not distinguished'
rm "$BIN/tee"

# APT/Homebrew dispatch remains covered without invoking real package managers.
if [ ! -x /opt/homebrew/bin/mise ] && [ ! -x /usr/local/bin/mise ] && [ ! -x /usr/bin/mise ]; then
  cp "$BIN/mise" "$FIXTURE/mise-template"
  cat > "$BIN/uname" <<'EOF'
#!/bin/sh
printf '%s\n' "$FAKE_PLATFORM"
EOF
  cat > "$BIN/id" <<'EOF'
#!/bin/sh
printf '0\n'
EOF
  cat > "$BIN/apt-get" <<'EOF'
#!/bin/sh
printf 'apt-get %s\n' "$*" >> "$FAKE_LOG"
case "$*" in 'install -y mise') cp "$FAKE_TEMPLATE" "$FAKE_BIN/mise"; chmod +x "$FAKE_BIN/mise" ;; esac
EOF
  cat > "$BIN/extrepo" <<'EOF'
#!/bin/sh
printf 'extrepo %s\n' "$*" >> "$FAKE_LOG"
EOF
  cat > "$BIN/brew" <<'EOF'
#!/bin/sh
printf 'brew %s\n' "$*" >> "$FAKE_LOG"
case "$*" in 'install mise') cp "$FAKE_TEMPLATE" "$FAKE_BIN/mise"; chmod +x "$FAKE_BIN/mise" ;; esac
EOF
  chmod +x "$BIN/uname" "$BIN/id" "$BIN/apt-get" "$BIN/extrepo" "$BIN/brew"
  for platform in Linux Darwin; do
    TARGET="$FIXTURE/dispatch-$platform"
    rm -f "$BIN/mise"
    : > "$LOG"
    env PATH="$BIN:/usr/bin:/bin" FAKE_LOG="$LOG" FAKE_PLATFORM="$platform" \
      FAKE_TEMPLATE="$FIXTURE/mise-template" FAKE_BIN="$BIN" FAKE_PYTHON="$PYTHON_BIN" \
      FAKE_MISE_MODEL="$FIXTURE/mise-model.py" FAKE_MISE_REAL="$BIN/mise" \
      FAKE_LIVE_PROFILE="$TARGET/.config/mise/conf.d/my-configs-devops.toml" \
      "$BASH_BIN" "$ROOT/scripts/devops.sh" --target-dir "$TARGET" > "$FIXTURE/output"
    if [ "$platform" = Linux ]; then
      grep -q '^extrepo enable mise$' "$LOG" || fail 'APT repository skipped'
      grep -q '^apt-get install -y mise$' "$LOG" || fail 'APT mise skipped'
    else
      grep -q '^brew install mise$' "$LOG" || fail 'Homebrew mise skipped'
      if grep -q '^apt-get ' "$LOG"; then fail 'macOS called APT'; fi
    fi
  done
fi
printf 'DevOps no-op, update, repair and ownership tests passed.\n'
