#!/usr/bin/env bash
# tests/fm-backend-tmux-container-ensure.test.sh - real tmux test that crew
# windows are routed to a dedicated "<base>-crews" session, ALWAYS distinct
# from the session firstmate/the captain sit in (bin/backends/tmux.sh's
# fm_backend_tmux_container_ensure). The console must never move into a crew
# window, so a crew spawn must never reuse the current session.
#
# Isolated on a private tmux socket (`-L`) so it never touches the host's real
# sessions. A tmux shim on PATH forwards has-session/new-session to that socket
# and deterministically answers `display-message -p '#S'` with the base session
# name, exercising the inside-tmux branch without depending on tmux's
# server-side current-session heuristic.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup_all; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
REAL_TMUX=$(command -v tmux)
SOCKET="fm-tmux-crews-$$"
SHIM_DIR=
trap cleanup_all EXIT

cleanup_all() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  [ -n "${SHIM_DIR:-}" ] && rm -rf "$SHIM_DIR"
}

SHIM_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-tmux-crews.XXXXXX")
cat > "$SHIM_DIR/tmux" <<SH
#!/usr/bin/env bash
if [ "\$1" = "display-message" ]; then
  # Emulate '#{session_name}' (#S): the session firstmate/captain sits in.
  printf '%s\n' "\${FM_TEST_BASE_SESSION:-cap}"
  exit 0
fi
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$SHIM_DIR/tmux"
PATH="$SHIM_DIR:$PATH"
export PATH

# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "fm_backend_source tmux failed"

session_exists() {  # <name>
  "$REAL_TMUX" -L "$SOCKET" has-session -t "=$1" 2>/dev/null
}

# --- inside tmux: crews route to <base>-crews, never the base session --------

# The captain's own session is live; the crew spawn must not reuse it.
"$REAL_TMUX" -L "$SOCKET" new-session -d -s cap -x 120 -y 40 \
  || fail "real tmux: could not create the base 'cap' session"

ses=$(FM_TEST_BASE_SESSION=cap TMUX=fake-inside-tmux fm_backend_tmux_container_ensure) \
  || fail "container_ensure failed inside tmux"
[ "$ses" = "cap-crews" ] || fail "inside tmux, container_ensure must return 'cap-crews', got '$ses'"
[ "$ses" != "cap" ] || fail "container_ensure must NEVER return the current session 'cap'"
session_exists cap-crews || fail "container_ensure did not create the detached 'cap-crews' session"
session_exists cap || fail "container_ensure must not disturb the captain's base 'cap' session"
pass "inside tmux: container_ensure returns the dedicated 'cap-crews' session, never the current 'cap'"

# --- idempotent: a second call reuses the same crew session, no error --------

before=$("$REAL_TMUX" -L "$SOCKET" list-sessions -F '#{session_name}' | sort | tr '\n' ',')
ses2=$(FM_TEST_BASE_SESSION=cap TMUX=fake-inside-tmux fm_backend_tmux_container_ensure) \
  || fail "second container_ensure failed"
[ "$ses2" = "cap-crews" ] || fail "container_ensure is not idempotent: got '$ses2' on the second call"
after=$("$REAL_TMUX" -L "$SOCKET" list-sessions -F '#{session_name}' | sort | tr '\n' ',')
[ "$before" = "$after" ] || fail "second container_ensure changed the session set: '$before' -> '$after'"
pass "inside tmux: container_ensure reuses the existing crew session (idempotent, no duplicate)"

# --- outside tmux: crews route to firstmate-crews ---------------------------

unset TMUX
ses=$(fm_backend_tmux_container_ensure) || fail "container_ensure failed outside tmux"
[ "$ses" = "firstmate-crews" ] || fail "outside tmux, container_ensure must return 'firstmate-crews', got '$ses'"
session_exists firstmate-crews || fail "container_ensure did not create the detached 'firstmate-crews' session"
pass "outside tmux: container_ensure returns the detached 'firstmate-crews' session"

# --- FM_CREW_TMUX_SESSION override wins over the derived name ----------------

ses=$(FM_CREW_TMUX_SESSION=my-crew-box TMUX=fake-inside-tmux FM_TEST_BASE_SESSION=cap \
  fm_backend_tmux_container_ensure) || fail "container_ensure failed with the override set"
[ "$ses" = "my-crew-box" ] || fail "FM_CREW_TMUX_SESSION must override the crew session name, got '$ses'"
[ "$ses" != "cap" ] || fail "override must still never be the current session"
session_exists my-crew-box || fail "container_ensure did not create the overridden crew session"
pass "FM_CREW_TMUX_SESSION overrides the crew session name and is still separate from the current session"

cleanup_all
trap - EXIT
