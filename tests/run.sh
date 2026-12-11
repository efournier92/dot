#!/usr/bin/env bash
# Black-box tests for the dotfiles environment bootstrap. Every run uses a
# throwaway HOME and fixture repos under a private mktemp root; the real HOME
# and the real repo tree are never written to (the real-repo test only reads
# the repo and writes into a fake HOME).
set -u

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$REPO_ROOT/files/.zsh/scripts/environment/bootstrap"
ZSH_BIN=${ZSH_BIN:-zsh}

if [ ! -f "$SCRIPT" ]; then
  printf 'HARNESS-ERROR: installer not found: %s\n' "$SCRIPT" >&2
  exit 2
fi

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/dot-bootstrap-tests.XXXXXX") || {
  printf 'HARNESS-ERROR: could not create temp root\n' >&2
  exit 2
}
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT HUP INT TERM

total=0
failures=0
CASE_ROOT=""
TEST_PATH_PREFIX=""
BASE_MANIFEST='.zshenv
.zsh/.zshrc'

fail() {
  printf '  %s\n' "$*" >&2
  return 1
}

write_file() {
  _path=$1
  _content=$2
  mkdir -p "$(dirname "$_path")" || return 1
  printf '%s' "$_content" >"$_path"
}

new_home() {
  _name=$1
  _home="$CASE_ROOT/home.$_name"
  mkdir -p "$_home" || return 1
  printf '%s\n' "$_home"
}

# Whole-tree digest: paths, contents, symlink targets, and directory presence,
# so mtime-preserving rewrites (rsync -a), in-place rewrites, retargeted links,
# and new empty directories are all caught. An optional second arg prunes one
# path, used to ignore the lock/state scaffolding a refused run may create.
snap_tree() {
  _excl=${2:-}
  (
    cd "$1" || exit 1
    if [ -n "$_excl" ]; then
      find . -path "$_excl" -prune -o -print
    else
      find . -print
    fi
  ) | LC_ALL=C sort | while IFS= read -r _p; do
    if [ -L "$_p" ]; then
      printf 'L %s -> %s\n' "$_p" "$(readlink "$_p")"
    elif [ -d "$_p" ]; then
      printf 'D %s\n' "$_p"
    elif [ -f "$_p" ]; then
      printf 'F %s %s\n' "$_p" "$(shasum -a 256 "$_p" | awk '{print $1}')"
    fi
  done | shasum -a 256 | awk '{print $1}'
}

# new_repo <dir> <manifest-text>
# Fixture repos carry a copy of the real bootstrap so the deployed symlink
# has something real to point at. A `fixture` env profile keeps _validate_env
# happy for the many tests that do not care about env selection.
new_repo() {
  _repo=$1
  _manifest=$2
  mkdir -p "$_repo/docs/installer" "$_repo/files/.zsh/scripts/environment" "$_repo/files/.zsh/env" || return 1
  cp "$SCRIPT" "$_repo/files/.zsh/scripts/environment/bootstrap" || return 1
  write_file "$_repo/files/.zsh/env/fixture" 'fixture-env' || return 1
  write_file "$_repo/docs/installer/manifest" "$_manifest" || return 1

  printf '%s\n' "$_manifest" | while IFS= read -r _line; do
    _src=$(printf '%s' "$_line" | sed 's/[[:space:]]@[^[:space:]]*//g' \
      | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$_src" in
      ''|\#*) continue ;;
    esac
    case "$_src" in
      *' -> '*) _src=${_src%% -> *} ;;
    esac
    _src=$(printf '%s' "$_src" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    # minimalist: escape-artist and directory-shaped srcs are deliberate
    # fixtures in the src-validation test; never auto-create them
    case "$_src" in
      *..*|*/) continue ;;
    esac
    if [ -n "$_src" ] && [ ! -e "$_repo/files/$_src" ]; then
      write_file "$_repo/files/$_src" "fixture:$_src" || return 1
    fi
  done
}

# invoke_install <home> <repo> [flags...]
# Sets RC, OUT, ERR. TEST_PATH_PREFIX is prepended to PATH when set.
# A valid --env-name is supplied by default; NO_ENV=1 suppresses it.
# stdin is always /dev/null so TTY detection is deterministic.
invoke_install() {
  _home=$1
  _repo=$2
  shift 2
  _outfile="$CASE_ROOT/stdout.$$"
  _errfile="$CASE_ROOT/stderr.$$"
  _path=$PATH
  if [ -n "$TEST_PATH_PREFIX" ]; then
    _path="$TEST_PATH_PREFIX:$PATH"
  fi
  if [ -z "${NO_ENV:-}" ]; then
    set -- --env-name "${TEST_ENV_NAME:-fixture}" "$@"
  fi
  # State and lock metadata live under the fake HOME's default state path.
  PATH="$_path" HOME="$_home" XDG_STATE_HOME="$_home/.local/state" \
    "$ZSH_BIN" "$SCRIPT" --repo "$_repo" "$@" >"$_outfile" 2>"$_errfile" </dev/null
  RC=$?
  OUT=$(cat "$_outfile")
  ERR=$(cat "$_errfile")
  rm -f "$_outfile" "$_errfile"
}

# The installer decorates every line with a colored [x]/[!]/[+]/[*] marker;
# strip the ANSI escapes so assertions match the real text.
strip_ansi() {
  sed $'s/\x1b\\[[0-9;]*m//g'
}

combined_output() {
  printf '%s\n%s\n' "$OUT" "$ERR" | strip_ansi
}

has_action_line() {
  combined_output | grep -Eq '^\[[+*]\] (installed|updated|pruned|archived|would install|would update|would prune|would archive) '
}

# Require the actual log_err [x] marker so bare usage output never passes.
has_error_line() {
  printf '%s\n' "$ERR" | strip_ansi | grep -Eq '^\[x\] '
}

test_sentinel_survival() {
  _home=$(new_home sentinel) || return 1
  _repo="$CASE_ROOT/repo.sentinel"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf
.zsh/bar.conf" || return 1
  write_file "$_repo/files/.zsh/foo.conf" 'foo-bytes' || return 1
  write_file "$_repo/files/.zsh/bar.conf" 'bar-bytes' || return 1

  _expected="$CASE_ROOT/expected.sentinel"
  _paths='mnt/bnk/sentinel
Desktop/sentinel
Library/sentinel
.dotfiles.bak/sentinel
.zsh/untracked
.config/opencode/untracked'
  while IFS= read -r _rel; do
    [ -n "$_rel" ] || continue
    write_file "$_home/$_rel" "sentinel-bytes-$_rel" || return 1
    write_file "$_expected/$(printf '%s' "$_rel" | tr '/' '_')" "sentinel-bytes-$_rel" || return 1
  done <<EOF
$_paths
EOF

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "install exited $RC: $ERR"
    return 1
  fi

  while IFS= read -r _rel; do
    [ -n "$_rel" ] || continue
    if [ ! -f "$_home/$_rel" ]; then
      fail "sentinel missing: $_home/$_rel"
      return 1
    fi
    if ! cmp -s "$_expected/$(printf '%s' "$_rel" | tr '/' '_')" "$_home/$_rel"; then
      fail "sentinel bytes changed: $_home/$_rel"
      return 1
    fi
  done <<EOF
$_paths
EOF
}

test_dry_run_writes_nothing() {
  _home=$(new_home dryrun) || return 1
  _repo="$CASE_ROOT/repo.dryrun"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1

  _before=$(snap_tree "$_home")
  invoke_install "$_home" "$_repo"
  _after=$(snap_tree "$_home")
  if [ "$_before" != "$_after" ]; then
    fail "default dry-run wrote under HOME"
    return 1
  fi
  if [ -e "$_home/.local/state" ]; then
    fail "default dry-run created installer state"
    return 1
  fi

  invoke_install "$_home" "$_repo" --dry-run
  if [ "$RC" -ne 0 ]; then
    fail "explicit --dry-run exited $RC: $ERR"
    return 1
  fi
  if [ "$_before" != "$(snap_tree "$_home")" ]; then
    fail "explicit --dry-run wrote under HOME"
    return 1
  fi
}

test_idempotency() {
  _home=$(new_home idem) || return 1
  _repo="$CASE_ROOT/repo.idem"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf
.zsh/bar.conf" || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "first install exited $RC: $ERR"
    return 1
  fi

  _before=$(snap_tree "$_home")
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "second install exited $RC: $ERR"
    return 1
  fi

  _after=$(snap_tree "$_home")
  if [ "$_before" != "$_after" ]; then
    fail "second install wrote under HOME"
    return 1
  fi
  if has_action_line; then
    fail "second install reported an install/update/prune action: $(combined_output | tr '\n' ' ')"
    return 1
  fi
}

test_prune_safety() {
  _home=$(new_home prune) || return 1
  _repo="$CASE_ROOT/repo.prune"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/old.conf
.zsh/edited.conf" || return 1
  write_file "$_repo/files/.zsh/old.conf" 'old-bytes' || return 1
  write_file "$_repo/files/.zsh/edited.conf" 'edited-bytes' || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "first install exited $RC: $ERR"
    return 1
  fi
  if [ ! -f "$_home/.zsh/old.conf" ] || [ ! -f "$_home/.zsh/edited.conf" ]; then
    fail "initial install did not deploy both files"
    return 1
  fi

  write_file "$_home/.zsh/edited.conf" 'user-edit-bytes' || return 1
  write_file "$_repo/docs/installer/manifest" "$BASE_MANIFEST" || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "prune install exited $RC: $ERR"
    return 1
  fi
  if [ -e "$_home/.zsh/old.conf" ]; then
    fail "unmodified pruned file still exists: $_home/.zsh/old.conf"
    return 1
  fi
  _today=$(date +%F)
  _arch="$_home/.dotfiles_archive/$_today/.zsh/old.conf"
  if [ ! -f "$_arch" ]; then
    fail "pruned file missing from archive: $_arch"
    return 1
  fi
  _old="$CASE_ROOT/expected.prune.old"
  write_file "$_old" 'old-bytes' || return 1
  if ! cmp -s "$_old" "$_arch"; then
    fail "archived prune bytes differ: $_arch"
    return 1
  fi
  if [ ! -f "$_home/.zsh/edited.conf" ]; then
    fail "user-edited pruned file was deleted: $_home/.zsh/edited.conf"
    return 1
  fi
  _expected="$CASE_ROOT/expected.edited"
  write_file "$_expected" 'user-edit-bytes' || return 1
  if ! cmp -s "$_expected" "$_home/.zsh/edited.conf"; then
    fail "user-edited pruned file bytes changed"
    return 1
  fi
}

guard_case() {
  _dest=$1
  _tag=$(printf '%s' "$_dest" | tr '/.' '__')
  _home=$(new_home "guard.$_tag") || return 1
  _repo="$CASE_ROOT/repo.guard.$_tag"
  new_repo "$_repo" "$BASE_MANIFEST
guard.conf -> $_dest" || return 1
  write_file "$_repo/files/guard.conf" 'guard-bytes' || return 1

  _before=$(snap_tree "$_home" './.local')
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -eq 0 ]; then
    fail "unsafe destination accepted: $_dest"
    return 1
  fi
  if ! has_error_line; then
    fail "no [x] error line for unsafe destination: $_dest => $ERR"
    return 1
  fi
  if [ "$_before" != "$(snap_tree "$_home" './.local')" ]; then
    fail "unsafe destination run still wrote under HOME: $_dest"
    return 1
  fi
}

test_guards() {
  guard_case '/' || return 1
  guard_case '.' || return 1
  # $HOME/mnt is the proxy for a forbidden mount root.
  guard_case 'mnt/x' || return 1

  _home=$(new_home root) || return 1
  _repo="$CASE_ROOT/repo.root"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  _fakebin="$CASE_ROOT/fakebin"
  mkdir -p "$_fakebin" || return 1
  write_file "$_fakebin/id" '#!/bin/sh
case "$1" in
  -u|-ru|--user) echo 0; exit 0 ;;
esac
exec /usr/bin/id "$@"
' || return 1
  chmod +x "$_fakebin/id" || return 1
  TEST_PATH_PREFIX="$_fakebin"
  invoke_install "$_home" "$_repo" --apply --yes
  TEST_PATH_PREFIX=""
  if [ "$RC" -eq 0 ]; then
    fail "root user was not refused"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eqi 'root'; then
    fail "root refusal stderr unclear: $ERR"
    return 1
  fi

  _home=$(new_home stateoutside) || return 1
  _repo="$CASE_ROOT/repo.stateoutside"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  _outfile="$CASE_ROOT/stdout.stateoutside"
  _errfile="$CASE_ROOT/stderr.stateoutside"
  HOME="$_home" XDG_STATE_HOME="$CASE_ROOT/outside-state" \
    "$ZSH_BIN" "$SCRIPT" --repo "$_repo" --apply --yes \
    >"$_outfile" 2>"$_errfile" </dev/null
  RC=$?
  ERR=$(cat "$_errfile")
  if [ "$RC" -eq 0 ]; then
    fail "state dir outside HOME was accepted"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eqi 'state|outside|HOME|refus|forbidden'; then
    fail "state-outside-HOME refusal unclear: $ERR"
    return 1
  fi
  rm -f "$_outfile" "$_errfile"
  if [ -e "$CASE_ROOT/outside-state" ]; then
    fail "state dir created outside HOME"
    return 1
  fi
}

test_stale_entrypoint() {
  _home=$(new_home stale) || return 1
  _old="$CASE_ROOT/repo.stale.old"
  _new="$CASE_ROOT/repo.stale.new"
  new_repo "$_old" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  new_repo "$_new" "$BASE_MANIFEST
.zsh/foo.conf" || return 1

  invoke_install "$_home" "$_old" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "old-repo install exited $RC: $ERR"
    return 1
  fi
  if [ ! -f "$_home/.zsh/scripts/environment/bootstrap" ]; then
    fail "deployed entrypoint missing"
    return 1
  fi

  invoke_install "$_home" "$_new" doctor
  if [ "$RC" -eq 0 ]; then
    fail "doctor accepted entrypoint baked to an old repo"
    return 1
  fi
  if ! combined_output | grep -Eqi 'entrypoint|deployed|DOTFILES_DIR|repo|drift|stale|mismatch|outdated'; then
    fail "stale-entrypoint output unclear: $(combined_output | tr '\n' ' ')"
    return 1
  fi
}

# C-20261028-02, C-20261028-08: manifest src validation must refuse before any
# write — escape out of files/, missing src file, directory-shaped src.
src_refusal_case() {
  _label=$1
  _line=$2
  _home=$(new_home "src.$_label") || return 1
  _repo="$CASE_ROOT/repo.src.$_label"
  new_repo "$_repo" "$BASE_MANIFEST
$_line" || return 1
  rm -f "$_repo/files/missing.conf"
  _before=$(snap_tree "$_home" './.local')
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -eq 0 ]; then
    fail "invalid src accepted ($_label): $_line"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'manifest src'; then
    fail "no 'manifest src' error for $_label: $ERR"
    return 1
  fi
  if [ "$_before" != "$(snap_tree "$_home" './.local')" ]; then
    fail "src refusal wrote under HOME anyway ($_label)"
    return 1
  fi
}

test_src_validation() {
  src_refusal_case escape '../outside -> dest' || return 1
  src_refusal_case missing 'missing.conf -> dest' || return 1
  src_refusal_case dirsrc 'somedir/ -> dest' || return 1
}

# C-20261028-07, C-20261028-20: dest lint rejects dotdot and trailing-slash
# components at manifest load, before any write.
dest_lint_case() {
  _label=$1
  _dest=$2
  _home=$(new_home "dest.$_label") || return 1
  _repo="$CASE_ROOT/repo.dest.$_label"
  new_repo "$_repo" "$BASE_MANIFEST
guard.conf -> $_dest" || return 1
  _before=$(snap_tree "$_home" './.local')
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -eq 0 ]; then
    fail "lint-invalid dest accepted: $_dest"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'refusing manifest dest'; then
    fail "no dest-lint refusal for $_dest: $ERR"
    return 1
  fi
  if [ "$_before" != "$(snap_tree "$_home" './.local')" ]; then
    fail "dest-lint refusal wrote under HOME anyway: $_dest"
    return 1
  fi
}

test_dest_lint() {
  dest_lint_case dotdot 'd/../secret.conf' || return 1
  dest_lint_case trailslash 'trailing/' || return 1
}

# C-20261028-07: an existing directory at a managed dest refuses the run and
# leaves the directory contents untouched.
test_dest_dir_conflict() {
  _home=$(new_home destdir) || return 1
  _repo="$CASE_ROOT/repo.destdir"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/conflict" || return 1
  write_file "$_home/.zsh/conflict/inner" 'inner-bytes' || return 1
  _before=$(snap_tree "$_home" './.local')
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -eq 0 ]; then
    fail "existing directory at managed dest accepted"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'destination exists and is a directory'; then
    fail "no dir-conflict error: $ERR"
    return 1
  fi
  if [ "$_before" != "$(snap_tree "$_home" './.local')" ]; then
    fail "dir-conflict refusal mutated HOME"
    return 1
  fi
}

# C-20261028-03: a case-variant state key of a managed rel is treated as an
# alias — managed file survives, warning logged, canonical key in state after.
test_case_alias_prune() {
  _home=$(new_home alias) || return 1
  _repo="$CASE_ROOT/repo.alias"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  _state="$_home/.local/state/dot/installed.manifest"

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "first install exited $RC: $ERR"
    return 1
  fi

  sed 's/\.zsh\/foo\.conf$/.ZSH\/FOO.conf/' "$_state" >"$_state.new" || return 1
  mv -f "$_state.new" "$_state" || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "alias run exited $RC: $ERR"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'case alias'; then
    fail "no case-alias warning: $ERR"
    return 1
  fi
  if [ ! -f "$_home/.zsh/foo.conf" ]; then
    fail "managed file was pruned via its case-alias state key"
    return 1
  fi
  if grep -q '\.ZSH/FOO\.conf' "$_state"; then
    fail "case-alias key still present in state after apply"
    return 1
  fi
  if ! grep -q $'\t''\.zsh/foo\.conf$' "$_state"; then
    fail "canonical key missing from state after apply"
    return 1
  fi
}

# C-20261028-10, C-20261028-18: lock lifecycle — dead pid recovery, live
# foreign pid refusal, empty-dir recovery (deliverable 1), clean exit removes
# the lock, and one real SIGKILL mid-apply observed as stale recovery.
test_lock_lifecycle() {
  # (a) leaked lock with a dead pid
  _home=$(new_home lockdead) || return 1
  _repo="$CASE_ROOT/repo.lockdead"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  mkdir -p "$_home/.local/state/dot/lock" || return 1
  printf '999999\n' >"$_home/.local/state/dot/lock/pid"
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "dead-pid lock was not recovered: $ERR"
    return 1
  fi
  if ! combined_output | grep -Eq 'stale lock'; then
    fail "no stale-lock warning for dead pid: $(combined_output | tr '\n' ' ')"
    return 1
  fi
  # (d) clean apply leaves no lock dir
  if [ -e "$_home/.local/state/dot/lock" ]; then
    fail "lock dir survived a clean apply"
    return 1
  fi

  # (b) live foreign pid
  _home=$(new_home locklive) || return 1
  _repo="$CASE_ROOT/repo.locklive"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  sleep 60 &
  _sleeppid=$!
  mkdir -p "$_home/.local/state/dot/lock" || return 1
  printf '%s\n' "$_sleeppid" >"$_home/.local/state/dot/lock/pid"
  invoke_install "$_home" "$_repo" --apply --yes
  kill "$_sleeppid" 2>/dev/null
  wait "$_sleeppid" 2>/dev/null
  if [ "$RC" -eq 0 ]; then
    fail "live foreign pid lock was not refused"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'another run is active'; then
    fail "live-pid refusal message unclear: $ERR"
    return 1
  fi

  # (c) empty lock dir — SIGKILL in the mkdir-to-pid-write window (deliverable 1)
  _home=$(new_home lockempty) || return 1
  _repo="$CASE_ROOT/repo.lockempty"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  mkdir -p "$_home/.local/state/dot/lock" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "empty lock dir was not recovered: $ERR"
    return 1
  fi
  if ! combined_output | grep -Eq 'stale lock .no pid.'; then
    fail "no stale-lock (no pid) warning: $(combined_output | tr '\n' ' ')"
    return 1
  fi

  # SIGKILL mid-apply: enough files that the run outlives our kill delay; a
  # leaked lock with a dead owner must be recovered on rerun.
  _home=$(new_home lockkill) || return 1
  _repo="$CASE_ROOT/repo.lockkill"
  _manifest=$BASE_MANIFEST
  _i=0
  while [ "$_i" -lt 400 ]; do
    _manifest="$_manifest
.zsh/kill/file$_i.conf"
    _i=$((_i + 1))
  done
  new_repo "$_repo" "$_manifest" || return 1
  _leaked=0
  _try=0
  while [ "$_try" -lt 6 ]; do
    HOME="$_home" XDG_STATE_HOME="$_home/.local/state" \
      "$ZSH_BIN" "$SCRIPT" --repo "$_repo" --apply --yes --env-name fixture \
      >"$CASE_ROOT/kill.out" 2>"$CASE_ROOT/kill.err" </dev/null &
    _bpid=$!
    # minimalist: poll for the lock dir, then kill — a fixed sleep races the
    # mkdir-to-install window on fast machines
    _w=0
    while [ ! -e "$_home/.local/state/dot/lock" ] && kill -0 "$_bpid" 2>/dev/null && [ "$_w" -lt 200 ]; do
      sleep 0.02
      _w=$((_w + 1))
    done
    if kill -9 "$_bpid" 2>/dev/null && [ -e "$_home/.local/state/dot/lock" ]; then
      _leaked=1
      break
    fi
    wait "$_bpid" 2>/dev/null
    _try=$((_try + 1))
  done
  if [ "$_leaked" -ne 1 ]; then
    fail "could not leak a lock via SIGKILL in $_try tries"
    return 1
  fi
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "post-SIGKILL rerun failed: $ERR"
    return 1
  fi
  if ! combined_output | grep -Eq 'stale lock'; then
    fail "post-SIGKILL rerun showed no stale recovery: $(combined_output | tr '\n' ' ')"
    return 1
  fi
}

# C-20261028-18: --apply without --yes off a TTY exits 2.
test_nontty_apply() {
  _home=$(new_home nontty) || return 1
  _repo="$CASE_ROOT/repo.nontty"
  new_repo "$_repo" "$BASE_MANIFEST" || return 1
  invoke_install "$_home" "$_repo" --apply
  if [ "$RC" -ne 2 ]; then
    fail "non-TTY --apply exited $RC (want 2): $ERR"
    return 1
  fi
  if ! has_error_line; then
    fail "non-TTY --apply produced no [x] error: $ERR"
    return 1
  fi
}

# The entrypoint is a symlink to the repo script; doctor flags a retargeted
# link as drift.
test_symlink_entrypoint() {
  _home=$(new_home symlink) || return 1
  _repo="$CASE_ROOT/repo.symlink"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "apply exited $RC: $ERR"
    return 1
  fi
  _ep="$_home/.zsh/scripts/environment/bootstrap"
  if [ ! -L "$_ep" ]; then
    fail "entrypoint is not a symlink: $_ep"
    return 1
  fi
  _exp_tgt=$(CDPATH= cd -- "$_repo/files/.zsh/scripts/environment" && pwd -P)/bootstrap
  if [ "$(readlink "$_ep")" != "$_exp_tgt" ]; then
    fail "entrypoint target $(readlink "$_ep") != $_exp_tgt"
    return 1
  fi

  invoke_install "$_home" "$_repo" doctor
  if [ "$RC" -ne 0 ]; then
    fail "doctor not clean after apply: $(combined_output | tr '\n' ' ')"
    return 1
  fi
  if ! combined_output | grep -q 'doctor: clean'; then
    fail "doctor did not report clean: $(combined_output | tr '\n' ' ')"
    return 1
  fi

  ln -sfn /bin/true "$_ep" || return 1
  invoke_install "$_home" "$_repo" doctor
  if [ "$RC" -eq 0 ]; then
    fail "doctor accepted a retargeted entrypoint"
    return 1
  fi
  if ! combined_output | grep -Eqi 'entrypoint'; then
    fail "retargeted-entrypoint drift unclear: $(combined_output | tr '\n' ' ')"
    return 1
  fi
}

# Independent oracle for the real manifest: replica of the OS and personal
# gates, emitting the dest paths expected for one OS.
expected_dests() {
  _os=$1
  _personal=$2
  while IFS= read -r _line || [ -n "$_line" ]; do
    _line=${_line%$'\r'}
    case "$_line" in ''|\#*) continue ;; esac
    _ann=""
    while :; do
      case "$_line" in
        *[[:space:]]@*) ;;
        *) break ;;
      esac
      _tok=${_line##*[[:space:]]}
      case "$_tok" in
        @*) _ann="$_ann $_tok"; _line=${_line%[[:space:]]$_tok} ;;
        *) break ;;
      esac
    done
    case "$_line" in
      *' -> '*) _dest=${_line##* -> } ;;
      *) _dest=$_line ;;
    esac
    _b=${_dest##*/}
    _osann=""
    case " $_ann " in
      *' @macos '*) _osann=macos ;;
      *' @linux '*) _osann=linux ;;
      *' @wsl '*) _osann=wsl ;;
    esac
    if [ -z "$_osann" ]; then
      case "$_b" in
        *_mac*) _osann=macos ;;
        *_linux*) _osann=linux ;;
        *_wsl*) _osann=wsl ;;
      esac
    fi
    if [ -n "$_osann" ] && [ "$_osann" != "$_os" ]; then continue; fi
    case " $_ann " in
      *' @personal '*) [ "$_personal" = 1 ] || continue ;;
    esac
    printf '%s\n' "$_dest"
  done < "$REPO_ROOT/docs/installer/manifest"
}

# C-20261028-16: the real repo installs the per-OS expected set, idempotently,
# and leaves HOME (including the archive tree) byte-identical on reapply.
test_real_repo() {
  _home=$(new_home real) || return 1
  _os=linux
  _osenv=primary_linux_ubuntu_gnome
  case "$(uname -s)" in
    Darwin) _os=macos; _osenv=work_macos_silicon ;;
  esac
  TEST_ENV_NAME="$_osenv"
  invoke_install "$_home" "$REPO_ROOT" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "real-repo install exited $RC: $ERR"
    return 1
  fi

  { expected_dests "$_os" 0; printf '%s\n' '.zsh/scripts/environment/bootstrap'; } \
    | sort >"$CASE_ROOT/expected.real"
  sed -n 's/^[^\t]*\t//p' "$_home/.local/state/dot/installed.manifest" \
    | sort >"$CASE_ROOT/actual.real"
  if ! diff -u "$CASE_ROOT/expected.real" "$CASE_ROOT/actual.real" >"$CASE_ROOT/real.diff"; then
    fail "real-repo installed set wrong: $(tr '\n' ' ' <"$CASE_ROOT/real.diff")"
    return 1
  fi
  _n=$(wc -l <"$CASE_ROOT/expected.real" | tr -d ' ')
  if ! combined_output | grep -Eq "$_n installed"; then
    fail "real-repo install count wrong (want $_n): $(combined_output | grep 'installed' | tr '\n' ' ')"
    return 1
  fi

  invoke_install "$_home" "$REPO_ROOT" doctor
  if [ "$RC" -ne 0 ]; then
    fail "real-repo doctor not clean after apply: $OUT"
    return 1
  fi

  _before=$(snap_tree "$_home")
  invoke_install "$_home" "$REPO_ROOT" --apply --yes
  if [ "$RC" -ne 0 ]; then
    fail "real-repo second apply exited $RC: $ERR"
    return 1
  fi
  if ! combined_output | grep -Eq '0 installed, 0 updated'; then
    fail "real-repo second apply not idempotent: $(combined_output | grep 'installed' | tr '\n' ' ')"
    return 1
  fi
  if [ "$_before" != "$(snap_tree "$_home")" ]; then
    fail "real-repo second apply changed HOME or the archive tree"
    return 1
  fi

  _home2=$(new_home realnosuch) || return 1
  invoke_install "$_home2" "$REPO_ROOT" --apply --yes --env-name nosuchenv
  # fail-closed (C-20261028-19): unknown profile aborts rc=2 before any install
  if [ "$RC" -ne 2 ]; then
    fail "nosuchenv apply exited $RC (want 2): $ERR"
    return 1
  fi
}

# C-20261028-17: escaped (\040), macOS-style, and plain spaced mount lines all
# parse; a dest under an escaped mount name inside HOME is refused.
test_mount_parsing() {
  _home=$(new_home mount) || return 1
  _repo="$CASE_ROOT/repo.mount"
  new_repo "$_repo" "$BASE_MANIFEST
mydisk.conf -> My Disk/x" || return 1
  _fakebin="$CASE_ROOT/fakebin.mount"
  mkdir -p "$_fakebin" || return 1
  # minimalist: unquoted heredoc, not write_file — the stub needs $_home
  # expanded and \040 kept as four literal bytes
  cat >"$_fakebin/mount" <<EOF
#!/bin/sh
printf '%s\n' \\
  "tmpfs on $_home/My\\040Disk type tmpfs (rw,relatime)" \\
  "/dev/disk1s1 on / (apfs, local)" \\
  "tmpfs on $_home/plain disk type tmpfs (rw,relatime)"
EOF
  chmod +x "$_fakebin/mount" || return 1

  _before=$(snap_tree "$_home" './.local')
  TEST_PATH_PREFIX="$_fakebin"
  invoke_install "$_home" "$_repo" --apply --yes
  TEST_PATH_PREFIX=""
  if [ "$RC" -eq 0 ]; then
    fail "dest under escaped mount point accepted"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eqi 'mount point|forbidden'; then
    fail "mount refusal message unclear: $ERR"
    return 1
  fi
  if [ "$_before" != "$(snap_tree "$_home" './.local')" ]; then
    fail "mount refusal wrote under HOME anyway"
    return 1
  fi
}

# The overwrite path archives the old bytes before writing the new version;
# no .dotbak is ever created and an idempotent apply skips the archive.
test_archive_on_update() {
  _home=$(new_home arch) || return 1
  _repo="$CASE_ROOT/repo.arch"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "first install exited $RC: $ERR"; return 1; fi
  _today=$(date +%F)
  _arch="$_home/.dotfiles_archive/$_today/.zsh/foo.conf"
  if [ -e "$_arch" ]; then fail "install created an archive copy"; return 1; fi

  write_file "$_repo/files/.zsh/foo.conf" 'repo-v2-bytes' || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "update apply exited $RC: $ERR"; return 1; fi
  if ! combined_output | grep -Eq 'archived \.zsh/foo\.conf'; then
    fail "no archived line: $(combined_output | tr '\n' ' ')"; return 1
  fi
  if ! combined_output | grep -Eq 'updated \.zsh/foo\.conf'; then
    fail "no update line: $(combined_output | tr '\n' ' ')"; return 1
  fi
  _old="$CASE_ROOT/expected.arch.old"
  write_file "$_old" 'fixture:.zsh/foo.conf' || return 1
  if ! cmp -s "$_old" "$_arch"; then
    fail "archive does not hold the old content: $_arch"; return 1
  fi
  _new="$CASE_ROOT/expected.arch.new"
  write_file "$_new" 'repo-v2-bytes' || return 1
  if ! cmp -s "$_new" "$_home/.zsh/foo.conf"; then
    fail "managed file not updated to repo content"; return 1
  fi
  if [ -e "$_home/.zsh/foo.conf.dotbak" ]; then
    fail "update created a .dotbak"; return 1
  fi

  _archhash=$(shasum -a 256 "$_arch" | awk '{print $1}')
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "second apply exited $RC: $ERR"; return 1; fi
  if has_action_line; then
    fail "idempotent apply reported an action: $(combined_output | tr '\n' ' ')"; return 1
  fi
  if [ "$_archhash" != "$(shasum -a 256 "$_arch" | awk '{print $1}')" ]; then
    fail "archive changed on idempotent apply"; return 1
  fi
}

# Two same-day opt-in replacements of one path keep both archived versions.
test_archive_same_day() {
  _home=$(new_home sameday) || return 1
  _repo="$CASE_ROOT/repo.sameday"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  _today=$(date +%F)
  _dir="$_home/.dotfiles_archive/$_today/.zsh"

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "install exited $RC: $ERR"; return 1; fi

  write_file "$_home/.zsh/foo.conf" 'edit-one' || return 1
  invoke_install "$_home" "$_repo" --apply --yes --overwrite-local
  if [ "$RC" -ne 0 ]; then fail "first update exited $RC: $ERR"; return 1; fi

  write_file "$_home/.zsh/foo.conf" 'edit-two' || return 1
  invoke_install "$_home" "$_repo" --apply --yes --overwrite-local
  if [ "$RC" -ne 0 ]; then fail "second update exited $RC: $ERR"; return 1; fi

  _one="$CASE_ROOT/expected.sameday.one"
  _two="$CASE_ROOT/expected.sameday.two"
  write_file "$_one" 'edit-one' || return 1
  write_file "$_two" 'edit-two' || return 1
  if ! cmp -s "$_one" "$_dir/foo.conf"; then
    fail "first same-day archive missing or wrong: $_dir/foo.conf"; return 1
  fi
  if ! cmp -s "$_two" "$_dir/foo.conf.1"; then
    fail "second same-day archive missing or wrong: $_dir/foo.conf.1"; return 1
  fi
}

# F2: a local edit with an unchanged repo source is held, archived, and kept.
test_local_edit_same_source_holds() {
  _home=$(new_home holdsame) || return 1
  _repo="$CASE_ROOT/repo.holdsame"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "install exited $RC: $ERR"; return 1; fi

  write_file "$_home/.zsh/foo.conf" 'local-edit' || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "hold apply exited $RC: $ERR"; return 1; fi
  if ! combined_output | grep -q 'kept local \.zsh/foo\.conf'; then
    fail "local edit was not held: $(combined_output | tr '\n' ' ')"; return 1
  fi
  _exp="$CASE_ROOT/expected.holdsame"
  write_file "$_exp" 'local-edit' || return 1
  if ! cmp -s "$_exp" "$_home/.zsh/foo.conf"; then
    fail "local edit was overwritten"; return 1
  fi
  _arch=$(find "$_home/.dotfiles_archive" -type f -name 'foo.conf*' | head -n1)
  if [ -z "$_arch" ] || ! cmp -s "$_exp" "$_arch"; then
    fail "local edit was not archived"; return 1
  fi
  _state="$_home/.local/state/dot/installed.manifest"
  if ! grep -q $'\t''\.zsh/foo\.conf'$'\t''local$' "$_state"; then
    fail "state line not local: $(grep foo "$_state")"; return 1
  fi
}

# Dry-run creates no archive root at all.
test_dry_run_no_archive() {
  _home=$(new_home dryarch) || return 1
  _repo="$CASE_ROOT/repo.dryarch"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1

  invoke_install "$_home" "$_repo" --dry-run
  if [ "$RC" -ne 0 ]; then fail "dry-run exited $RC: $ERR"; return 1; fi
  if [ -e "$_home/.dotfiles_archive" ]; then
    fail "dry-run created ~/.dotfiles_archive"
    return 1
  fi
  if [ -e "$_home/.local/state" ]; then
    fail "dry-run created installer state"
    return 1
  fi
}

# OS-scoped scripts: @linux is absent on macOS, untagged and `_macos` install.
test_script_os_filter() {
  _home=$(new_home osfilter) || return 1
  _repo="$CASE_ROOT/repo.osfilter"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/scripts/sound/pulseaudio_set_default_sink @linux
.zsh/scripts/env/untagged
.zsh/scripts/filesystem/rm_mac" || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "apply exited $RC: $ERR"; return 1; fi
  if [ ! -f "$_home/.zsh/scripts/env/untagged" ]; then
    fail "untagged script did not install"
    return 1
  fi
  case "$(uname -s)" in
    Darwin)
      if [ -e "$_home/.zsh/scripts/sound/pulseaudio_set_default_sink" ]; then
        fail "@linux script installed on macOS"
        return 1
      fi
      if [ ! -f "$_home/.zsh/scripts/filesystem/rm_mac" ]; then
        fail "_macos script missing on macOS"
        return 1
      fi
      ;;
    *)
      if [ ! -f "$_home/.zsh/scripts/sound/pulseaudio_set_default_sink" ]; then
        fail "@linux script missing on Linux"
        return 1
      fi
      if [ -e "$_home/.zsh/scripts/filesystem/rm_mac" ]; then
        fail "_macos script installed on Linux"
        return 1
      fi
      ;;
  esac
}

# @personal entries install only for PERSONAL_ENV_PROFILES.
test_personal_gate() {
  _home=$(new_home personal) || return 1
  _repo="$CASE_ROOT/repo.personal"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/scripts/rc/rc_test @personal
.zsh/scripts/plain" || return 1

  TEST_ENV_NAME=primary_macos
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "personal apply exited $RC: $ERR"; return 1; fi
  if [ ! -f "$_home/.zsh/scripts/rc/rc_test" ]; then
    fail "@personal entry missing for primary_macos"
    return 1
  fi

  _home2=$(new_home nonpersonal) || return 1
  TEST_ENV_NAME=fixture
  invoke_install "$_home2" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "non-personal apply exited $RC: $ERR"; return 1; fi
  if [ -e "$_home2/.zsh/scripts/rc/rc_test" ]; then
    fail "@personal entry installed for a non-personal profile"
    return 1
  fi
  if [ ! -f "$_home2/.zsh/scripts/plain" ]; then
    fail "untagged entry missing for a non-personal profile"
    return 1
  fi
}

# No ~/.env_name and no --env-name exits 2 before any install.
test_env_required() {
  _home=$(new_home noenv) || return 1
  _repo="$CASE_ROOT/repo.noenv"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1

  NO_ENV=1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 2 ]; then
    fail "missing env exited $RC (want 2): $ERR"
    return 1
  fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'no env profile'; then
    fail "no env-profile error: $ERR"
    return 1
  fi
  if [ -e "$_home/.zsh/foo.conf" ]; then
    fail "install wrote a file without an env profile"
    return 1
  fi
}

# C-20261028-19: env selection fails closed — comment-only ~/.env_name and an
# unknown --env-name both abort rc=2 (the latter listing valid profiles).
test_env_fail_closed() {
  _home=$(new_home envcomment) || return 1
  _repo="$CASE_ROOT/repo.envcomment"
  new_repo "$_repo" "$BASE_MANIFEST" || return 1
  write_file "$_home/.env_name" '# only a comment' || return 1
  NO_ENV=1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 2 ]; then fail "comment-only env exited $RC (want 2): $ERR"; return 1; fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'env name unreadable'; then
    fail "no unreadable-env error: $ERR"; return 1
  fi

  _home=$(new_home envbad) || return 1
  invoke_install "$_home" "$REPO_ROOT" --apply --yes --env-name nosuchenv
  if [ "$RC" -ne 2 ]; then fail "nosuchenv exited $RC (want 2): $ERR"; return 1; fi
  if ! combined_output | grep -Eq 'unknown env profile: nosuchenv \(valid: '; then
    fail "no unknown-profile error with valid list: $(combined_output | tr '\n' ' ')"; return 1
  fi
  if ! combined_output | grep -q 'primary_macos'; then
    fail "valid list missing personal profile: $(combined_output | tr '\n' ' ')"; return 1
  fi
}

# First apply with --env-name seeds ~/.env_name only when absent; later applies
# and dry-runs never create or overwrite it.
test_env_seed() {
  _home=$(new_home envseed) || return 1
  _repo="$CASE_ROOT/repo.envseed"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  write_file "$_repo/files/.zsh/env/other" 'other-env' || return 1

  invoke_install "$_home" "$_repo" --apply --yes --env-name fixture
  if [ "$RC" -ne 0 ]; then fail "apply exited $RC: $ERR"; return 1; fi
  if [ ! -f "$_home/.env_name" ]; then fail "apply did not seed ~/.env_name"; return 1; fi
  if [ "$(head -n 1 "$_home/.env_name")" != "fixture" ]; then
    fail "seeded first line: $(head -n 1 "$_home/.env_name")"
    return 1
  fi

  invoke_install "$_home" "$_repo" --apply --yes --env-name other
  if [ "$RC" -ne 0 ]; then fail "second apply exited $RC: $ERR"; return 1; fi
  if [ "$(cat "$_home/.env_name")" != "fixture" ]; then
    fail "second apply overwrote ~/.env_name: $(cat "$_home/.env_name")"
    return 1
  fi

  _fresh=$(new_home envseeddry) || return 1
  invoke_install "$_fresh" "$_repo" --dry-run --env-name fixture
  if [ "$RC" -ne 0 ]; then fail "dry-run exited $RC: $ERR"; return 1; fi
  if [ -e "$_fresh/.env_name" ]; then
    fail "dry-run seeded ~/.env_name"
    return 1
  fi
}

# C-20261028-01/05: forged state hash never prunes an unmanaged file; the
# state dir is created 0700.
test_state_trust() {
  _home=$(new_home trust) || return 1
  _repo="$CASE_ROOT/repo.trust"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  write_file "$_home/.zsh/unmanaged" 'precious-bytes' || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "first install exited $RC: $ERR"; return 1; fi

  _state="$_home/.local/state/dot/installed.manifest"
  _wrong=$(printf 'not-the-real-content' | shasum -a 256 | awk '{print $1}')
  printf '%s\t%s\n' "$_wrong" '.zsh/unmanaged' >>"$_state"

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "forged-state apply exited $RC: $ERR"; return 1; fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'keeping modified file: \.zsh/unmanaged'; then
    fail "no keep warning for forged state: $ERR"; return 1
  fi
  _exp="$CASE_ROOT/expected.trust"
  write_file "$_exp" 'precious-bytes' || return 1
  if ! cmp -s "$_exp" "$_home/.zsh/unmanaged"; then
    fail "unmanaged file pruned or mutated via forged state"; return 1
  fi

  _mode=$(stat -f %Lp "$_home/.local/state/dot")
  if [ "$_mode" != "700" ]; then
    fail "state dir mode is $_mode (want 700)"; return 1
  fi
}

# F1: the plan header and per-file verbs print before any installed line.
test_plan_before_apply() {
  _home=$(new_home plan) || return 1
  _repo="$CASE_ROOT/repo.plan"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "apply exited $RC: $ERR"; return 1; fi
  _out=$(combined_output)
  if ! printf '%s\n' "$_out" | grep -Eq '^\[\*\] plan: [0-9]+ install, [0-9]+ adopt, [0-9]+ update, [0-9]+ conflict, [0-9]+ prune, [0-9]+ unchanged$'; then
    fail "missing plan header: $(printf '%s' "$_out" | tr '\n' ' ')"
    return 1
  fi
  if ! printf '%s\n' "$_out" | grep -Eq '^\[\*\]   install \.zsh/foo\.conf$'; then
    fail "missing per-file plan line: $(printf '%s' "$_out" | tr '\n' ' ')"
    return 1
  fi
  _plan_ln=$(printf '%s\n' "$_out" | grep -n '^\[\*\] plan:' | head -n1 | cut -d: -f1)
  _inst_ln=$(printf '%s\n' "$_out" | grep -n '^\[+\] installed \.zsh/foo\.conf$' | head -n1 | cut -d: -f1)
  if [ -z "$_plan_ln" ] || [ -z "$_inst_ln" ] || [ "$_plan_ln" -ge "$_inst_ln" ]; then
    fail "plan not printed before installed line ($_plan_ln/$_inst_ln)"
    return 1
  fi
}

# F2: a locally edited managed file whose repo source also changed is kept;
# the local bytes are archived and the state line records local.
test_conflict_keeps_local() {
  _home=$(new_home conflict) || return 1
  _repo="$CASE_ROOT/repo.conflict"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "install exited $RC: $ERR"; return 1; fi

  write_file "$_home/.zsh/foo.conf" 'local-edit' || return 1
  write_file "$_repo/files/.zsh/foo.conf" 'repo-v2' || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "conflict apply exited $RC: $ERR"; return 1; fi

  _exp="$CASE_ROOT/expected.conflict.local"
  write_file "$_exp" 'local-edit' || return 1
  if ! cmp -s "$_exp" "$_home/.zsh/foo.conf"; then
    fail "conflict clobbered the local file"; return 1
  fi
  _arch=$(find "$_home/.dotfiles_archive" -type f -name 'foo.conf*' | head -n1)
  if [ -z "$_arch" ] || ! cmp -s "$_exp" "$_arch"; then
    fail "conflict did not archive the local bytes"; return 1
  fi
  _state="$_home/.local/state/dot/installed.manifest"
  if ! grep -q $'\t''\.zsh/foo\.conf'$'\t''local$' "$_state"; then
    fail "state line does not record local: $(grep foo "$_state")"; return 1
  fi

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "second apply exited $RC: $ERR"; return 1; fi
  if ! cmp -s "$_exp" "$_home/.zsh/foo.conf"; then
    fail "second apply clobbered the local file"; return 1
  fi

  invoke_install "$_home" "$_repo" doctor
  if [ "$RC" -ne 0 ]; then fail "doctor exited $RC for a local override: $(combined_output | tr '\n' ' ')"; return 1; fi
  if ! combined_output | grep -q 'doctor: local override \.zsh/foo\.conf'; then
    fail "doctor did not report the local override: $(combined_output | tr '\n' ' ')"; return 1
  fi
}

# F2: --overwrite-local replaces the local file and returns state to managed.
test_overwrite_local_flag() {
  _home=$(new_home overwrite) || return 1
  _repo="$CASE_ROOT/repo.overwrite"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "install exited $RC: $ERR"; return 1; fi

  write_file "$_home/.zsh/foo.conf" 'local-edit' || return 1
  write_file "$_repo/files/.zsh/foo.conf" 'repo-v2' || return 1
  invoke_install "$_home" "$_repo" --apply --yes --overwrite-local
  if [ "$RC" -ne 0 ]; then fail "overwrite apply exited $RC: $ERR"; return 1; fi

  if ! cmp -s "$_repo/files/.zsh/foo.conf" "$_home/.zsh/foo.conf"; then
    fail "--overwrite-local did not install the repo bytes"; return 1
  fi
  _state="$_home/.local/state/dot/installed.manifest"
  if ! grep -q $'\t''\.zsh/foo\.conf$' "$_state"; then
    fail "state not back to 2 fields: $(grep foo "$_state")"; return 1
  fi
}

# F2: an existing unmanaged file at a manifest path is adopted (archived+overwritten).
test_adoption_archives() {
  _home=$(new_home adopt) || return 1
  _repo="$CASE_ROOT/repo.adopt"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  write_file "$_home/.zsh/foo.conf" 'preexisting' || return 1

  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "adopt apply exited $RC: $ERR"; return 1; fi
  if ! combined_output | grep -q 'adopted \.zsh/foo\.conf'; then
    fail "no adopted line: $(combined_output | tr '\n' ' ')"; return 1
  fi
  if ! cmp -s "$_repo/files/.zsh/foo.conf" "$_home/.zsh/foo.conf"; then
    fail "adopt did not install repo bytes"; return 1
  fi
  _exp="$CASE_ROOT/expected.adopt"
  write_file "$_exp" 'preexisting' || return 1
  _arch=$(find "$_home/.dotfiles_archive" -type f -name 'foo.conf*' | head -n1)
  if [ -z "$_arch" ] || ! cmp -s "$_exp" "$_arch"; then
    fail "adopt did not archive the pre-existing bytes"; return 1
  fi
}

# F3: a manifest entry under a secret root is refused before any write.
test_forbidden_secret_roots() {
  _home=$(new_home forbidden) || return 1
  _repo="$CASE_ROOT/repo.forbidden"
  new_repo "$_repo" "$BASE_MANIFEST
.ssh/config" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -eq 0 ]; then fail ".ssh destination was accepted"; return 1; fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'forbidden'; then
    fail "no forbidden-root error: $ERR"; return 1
  fi
  if [ -e "$_home/.ssh/config" ]; then
    fail "secret-root file was written"; return 1
  fi
}

# F4: a FIFO at a managed path is refused and left in place.
test_nonregular_dest_refused() {
  _home=$(new_home fifo) || return 1
  _repo="$CASE_ROOT/repo.fifo"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  mkdir -p "$_home/.zsh" || return 1
  mkfifo "$_home/.zsh/foo.conf" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -eq 0 ]; then fail "FIFO destination was accepted"; return 1; fi
  if ! printf '%s\n' "$ERR" | strip_ansi | grep -Eq 'not a regular file or symlink'; then
    fail "no non-regular refusal: $ERR"; return 1
  fi
  if [ ! -p "$_home/.zsh/foo.conf" ]; then
    fail "FIFO was removed or replaced"; return 1
  fi
}

# F5/F6: update writes index.tsv and run.log; identical old bytes reuse the copy.
test_archive_index_and_dedupe() {
  _home=$(new_home index) || return 1
  _repo="$CASE_ROOT/repo.index"
  new_repo "$_repo" "$BASE_MANIFEST
.zsh/foo.conf" || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "install exited $RC: $ERR"; return 1; fi

  write_file "$_repo/files/.zsh/foo.conf" 'repo-v2' || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "update exited $RC: $ERR"; return 1; fi
  _today=$(date +%F)
  _index="$_home/.dotfiles_archive/index.tsv"
  _runlog="$_home/.dotfiles_archive/$_today/run.log"
  if [ ! -f "$_index" ] || [ ! -f "$_runlog" ]; then
    fail "index.tsv or run.log missing"; return 1
  fi
  if ! grep -q 'update' "$_index"; then
    fail "index has no update row: $(cat "$_index" | tr '\n' ' ')"; return 1
  fi

  _before=$(find "$_home/.dotfiles_archive" -type f -name 'foo.conf*' | wc -l | tr -d ' ')
  write_file "$_home/.zsh/foo.conf" 'fixture:.zsh/foo.conf' || return 1
  invoke_install "$_home" "$_repo" --apply --yes
  if [ "$RC" -ne 0 ]; then fail "dedupe apply exited $RC: $ERR"; return 1; fi
  if ! combined_output | grep -q 'already archived \.zsh/foo\.conf'; then
    fail "no dedupe reuse line: $(combined_output | tr '\n' ' ')"; return 1
  fi
  _after=$(find "$_home/.dotfiles_archive" -type f -name 'foo.conf*' | wc -l | tr -d ' ')
  if [ "$_before" != "$_after" ]; then
    fail "dedupe added an archive copy ($_before -> $_after)"; return 1
  fi
}

# F6: archive-prune is dry-run by default, removes only old dated dirs on apply,
# and never touches today's dir or a non-date dir.
test_archive_prune() {
  _home=$(new_home archprune) || return 1
  _repo="$CASE_ROOT/repo.archprune"
  new_repo "$_repo" "$BASE_MANIFEST" || return 1
  _root="$_home/.dotfiles_archive"
  _today=$(date +%F)
  mkdir -p "$_root/2020-01-01/.zsh" "$_root/not-a-date" "$_root/$_today" || return 1
  touch -t 202001010000 "$_root/2020-01-01" "$_root/not-a-date" "$_root/$_today" || return 1

  invoke_install "$_home" "$_repo" archive-prune --older-than 30
  if [ "$RC" -ne 0 ]; then fail "dry-run prune exited $RC: $ERR"; return 1; fi
  if [ ! -d "$_root/2020-01-01" ]; then
    fail "dry-run removed an archive dir"; return 1
  fi
  if ! combined_output | grep -q 'would remove .*2020-01-01'; then
    fail "no would-remove line: $(combined_output | tr '\n' ' ')"; return 1
  fi

  invoke_install "$_home" "$_repo" archive-prune --older-than 30 --apply --yes
  if [ "$RC" -ne 0 ]; then fail "apply prune exited $RC: $ERR"; return 1; fi
  if [ -e "$_root/2020-01-01" ]; then
    fail "apply did not remove the old dated dir"; return 1
  fi
  if [ ! -d "$_root/not-a-date" ]; then
    fail "non-date dir was removed"; return 1
  fi
  if [ ! -d "$_root/$_today" ]; then
    fail "today's dir was removed"; return 1
  fi
}

run_test() {
  _name=$1
  CASE_ROOT=$(mktemp -d "$TMP_ROOT/case.XXXXXX") || {
    printf 'FAIL: %s (could not create case temp dir)\n' "$_name"
    failures=$((failures + 1))
    total=$((total + 1))
    return
  }
  TEST_PATH_PREFIX=""
  NO_ENV=""
  TEST_ENV_NAME=""
  total=$((total + 1))
  if "$_name"; then
    printf 'PASS: %s\n' "$_name"
  else
    printf 'FAIL: %s\n' "$_name"
    failures=$((failures + 1))
  fi
}

test_new_scripts_syntax() {
  local rel
  for rel in \
    files/.zsh/scripts/environment/tmux_agent_setup \
    files/.zsh/scripts/environment/tmux_sidebar_session; do
    [ -f "$REPO_ROOT/$rel" ] || { fail "missing script: $rel"; return 1; }
    bash -n "$REPO_ROOT/$rel" || { fail "syntax error: $rel"; return 1; }
    [ -x "$REPO_ROOT/$rel" ] || { fail "not executable: $rel"; return 1; }
  done
  return 0
}

test_ensure_repo_converges() {
  local src="$CASE_ROOT/pin-src"
  mkdir -p "$src"
  git -C "$src" init --quiet || { fail "git init"; return 1; }
  git -C "$src" config user.email t@t
  git -C "$src" config user.name t
  printf 'one\n' > "$src/f"
  git -C "$src" add f
  git -C "$src" commit -qm one
  git -C "$src" tag v1
  printf 'two\n' > "$src/f"
  git -C "$src" add f
  git -C "$src" commit -qm two
  git -C "$src" tag v2
  (
    source "$REPO_ROOT/files/.zsh/scripts/environment/tmux_agent_setup"
    PLUGIN_ROOT="$CASE_ROOT/plugins"
    export PLUGIN_ROOT
    mkdir -p "$PLUGIN_ROOT/demo"
    ensure_repo demo "$src" v1 >/dev/null
    [ "$(git -C "$PLUGIN_ROOT/demo" describe --tags --exact-match)" = v1 ]
    ensure_repo demo "$src" v2 >/dev/null
    [ "$(git -C "$PLUGIN_ROOT/demo" describe --tags --exact-match)" = v2 ]
    ensure_repo demo "$src" v2 >/dev/null
    [ "$(git -C "$PLUGIN_ROOT/demo" describe --tags --exact-match)" = v2 ]
  ) || { fail "ensure_repo did not converge or repair"; return 1; }
  return 0
}

# Every file tracked under files/ must be a manifest source, so a new config
# file cannot silently skip bootstrap. Untracked files only reach HOME once
# committed, which this check enforces at commit time.
test_manifest_coverage() {
  local exempt='.env_name.example
.zsh/.secrets.example
.zsh/scripts/environment/bootstrap' missing
  command -v git >/dev/null 2>&1 || { printf '  skip: git not installed\n'; return 0; }
  sed -e '/^[[:space:]]*$/d' -e '/^#/d' -e 's/\r$//' -e 's/[[:space:]]@[^[:space:]]*//g' -e 's/ -> .*//' \
    "$REPO_ROOT/docs/installer/manifest" | sort -u >"$CASE_ROOT/sources"
  git -C "$REPO_ROOT" ls-files -- files | sed 's|^files/||' | sort -u >"$CASE_ROOT/tracked"
  missing=$(comm -23 "$CASE_ROOT/tracked" "$CASE_ROOT/sources" | grep -vxF -f <(printf '%s\n' "$exempt"))
  [ -z "$missing" ] || { fail "tracked but not in manifest: $(printf '%s ' $missing)"; return 1; }
  return 0
}

test_tmux_config_parses() {
  command -v tmux >/dev/null 2>&1 || { printf '  skip: tmux not installed\n'; return 0; }
  local sock="dot-test-$$-$RANDOM" home="$CASE_ROOT/home-tmux" keys
  mkdir -p "$home"
  if ! HOME="$home" tmux -L "$sock" -f "$REPO_ROOT/files/.tmux.conf" new-session -d -s t 2>"$CASE_ROOT/tmux.err"; then
    fail "tmux config failed to parse: $(cat "$CASE_ROOT/tmux.err")"
    HOME="$home" tmux -L "$sock" kill-server 2>/dev/null
    return 1
  fi
  keys=$(HOME="$home" tmux -L "$sock" list-keys -T root 2>/dev/null)
  local hooks
  hooks=$(HOME="$home" tmux -L "$sock" show-hooks -g 2>/dev/null)
  HOME="$home" tmux -L "$sock" kill-server 2>/dev/null
  printf '%s\n' "$hooks" | grep -q 'session-window-changed.*select-pane -l' || { fail "missing window unfocus hook"; return 1; }
  printf '%s\n' "$hooks" | grep -q 'client-session-changed.*select-pane -l' || { fail "missing session unfocus hook"; return 1; }
  printf '%s\n' "$hooks" | grep -q 'after-new-window.*tmux_sidebar_session sync' || { fail "missing sidebar sync hook"; return 1; }
  printf '%s\n' "$keys" | grep -q 'M-\\\\.*tmux_sidebar_session focus' || { fail "missing M-\\ focus binding"; return 1; }
  printf '%s\n' "$keys" | grep -q 'M-|.*tmux_sidebar_session toggle' || { fail "missing M-| toggle binding"; return 1; }
  return 0
}

run_test test_sentinel_survival
run_test test_dry_run_writes_nothing
run_test test_idempotency
run_test test_prune_safety
run_test test_guards
run_test test_stale_entrypoint
run_test test_src_validation
run_test test_dest_lint
run_test test_dest_dir_conflict
run_test test_case_alias_prune
run_test test_lock_lifecycle
run_test test_nontty_apply
run_test test_symlink_entrypoint
run_test test_real_repo
run_test test_mount_parsing
run_test test_archive_on_update
run_test test_archive_same_day
run_test test_local_edit_same_source_holds
run_test test_dry_run_no_archive
run_test test_script_os_filter
run_test test_personal_gate
run_test test_env_required
run_test test_env_fail_closed
run_test test_env_seed
run_test test_state_trust
run_test test_plan_before_apply
run_test test_conflict_keeps_local
run_test test_overwrite_local_flag
run_test test_adoption_archives
run_test test_forbidden_secret_roots
run_test test_nonregular_dest_refused
run_test test_archive_index_and_dedupe
run_test test_archive_prune
run_test test_new_scripts_syntax
run_test test_ensure_repo_converges
run_test test_tmux_config_parses
run_test test_manifest_coverage

if [ "$failures" -ne 0 ]; then
  printf 'RESULT: FAIL (%d/%d passed)\n' "$((total - failures))" "$total"
  exit 1
fi
printf 'RESULT: PASS (%d/%d passed)\n' "$total" "$total"
exit 0
