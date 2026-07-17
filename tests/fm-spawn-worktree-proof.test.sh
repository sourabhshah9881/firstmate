#!/usr/bin/env bash
# tests/fm-spawn-worktree-proof.test.sh - regression for fm-spawn.sh's
# worktree-discovery poll (the server-cwd race).
#
# For ~1s after a new tmux window opens, the pane reports the tmux SERVER's cwd
# rather than the `-c` start dir. That path also differs from the project, so the
# old "first path that differs from the project" rule latched onto it - recording
# a foreign checkout (or a non-worktree directory) as the task worktree and
# mis-installing the crew's turn-end hook there. The fix requires POSITIVE PROOF:
# an accepted pane path must be a git worktree ROOT whose git common dir is the
# project's own. A treehouse worktree satisfies both; a server cwd that is a
# separate clone or a plain directory does not.
#
# This drives the REAL fm-spawn with a fake tmux whose pane_current_path walks a
# scripted sequence - a non-git dir, then a foreign repo, then the real worktree -
# and asserts the poll skips the two impostors and records only the proven
# worktree. Hermetic: a fake home, fake tmux, and real isolated git repos.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-proof)

# A fake tmux whose pane_current_path pops the next line of $FM_FAKE_PANE_SEQ on
# each call (repeating the last once exhausted), so a single fm-spawn run sees the
# pane "move" from an impostor path to the real worktree. Everything else is a
# best-effort stub, mirroring the other fm-spawn suites' fake tmux.
make_fake_tmux() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*)
    seq_file=${FM_FAKE_PANE_SEQ:-}
    if [ -n "$seq_file" ] && [ -f "$seq_file" ]; then
      cnt_file="$seq_file.n"
      n=$(cat "$cnt_file" 2>/dev/null || echo 1)
      line=$(sed -n "${n}p" "$seq_file")
      [ -n "$line" ] || line=$(tail -n1 "$seq_file")
      printf '%s\n' "$((n + 1))" > "$cnt_file"
      printf '%s\n' "$line"
    else
      printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    fi
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  new-window) printf '@1\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|set-window-option|kill-window|send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

run_spawn() {  # <home> <fakebin> <seq-file> <args...>
  local home=$1 fakebin=$2 seq=$3
  shift 3
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_SEQ="$seq" TMUX="fake,1,0" \
    GROK_HOME="$home/grok-home" PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

# --- the impostor paths are never accepted; only the proven worktree is -------

CASE="$TMP_ROOT/proof"
HOME_DIR="$CASE/home"
PROJ="$CASE/project"
WT="$CASE/wt"
FOREIGN="$CASE/foreign"       # a DIFFERENT git repo (the "server cwd" impostor)
PLAIN="$CASE/plain"           # a plain, non-git directory
SEQ="$CASE/pane.seq"
ID=proof-x1

mkdir -p "$HOME_DIR/data/$ID" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config" "$PLAIN"
printf 'claude\n' > "$HOME_DIR/config/crew-harness"
printf 'brief for %s\n' "$ID" > "$HOME_DIR/data/$ID/brief.md"
touch "$HOME_DIR/state/.last-watcher-beat"
fm_git_worktree "$PROJ" "$WT" "wt-proof"   # real worktree of PROJ
fm_git_init_commit "$FOREIGN"              # unrelated repo, different common dir

FAKEBIN=$(make_fake_tmux "$CASE/fake")

# Physical forms, matching how fm-spawn canonicalizes pane paths.
PLAIN_REAL=$(cd "$PLAIN" && pwd -P)
FOREIGN_REAL=$(cd "$FOREIGN" && pwd -P)
WT_REAL=$(cd "$WT" && pwd -P)

# The pane "moves": non-git dir, then foreign repo, then the real worktree.
printf '%s\n%s\n%s\n' "$PLAIN_REAL" "$FOREIGN_REAL" "$WT_REAL" > "$SEQ"

out=$(run_spawn "$HOME_DIR" "$FAKEBIN" "$SEQ" "$ID" "$PROJ")
status=$?
[ "$status" -eq 0 ] || fail "fm-spawn exited $status; output:"$'\n'"$out"

META="$HOME_DIR/state/$ID.meta"
[ -f "$META" ] || fail "fm-spawn wrote no meta at $META; output:"$'\n'"$out"

recorded=$(grep '^worktree=' "$META" | cut -d= -f2-)
[ "$recorded" = "$WT" ] || fail "poll recorded worktree='$recorded', expected the proven worktree '$WT'"$'\n'"$out"
assert_not_contains "$recorded" "$PLAIN_REAL" "poll must never accept a non-worktree pane path"
assert_not_contains "$recorded" "$FOREIGN_REAL" "poll must never accept a foreign-repo pane path"
pass "poll skips the non-git and foreign-repo impostor paths and records only the proven worktree"

# The turn-end hook must have been installed in the proven worktree, not an impostor.
assert_present "$WT/.claude/settings.local.json" "turn-end hook not installed in the proven worktree"
assert_absent "$FOREIGN/.claude/settings.local.json" "turn-end hook leaked into the foreign repo"
assert_absent "$PLAIN/.claude/settings.local.json" "turn-end hook leaked into the non-git directory"
pass "the crew turn-end hook lands in the proven worktree, never in an impostor path"

echo "# all fm-spawn-worktree-proof tests passed"
