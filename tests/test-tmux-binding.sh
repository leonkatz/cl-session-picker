#!/usr/bin/env bash
# tmux_claude_binding — run: tests/test-tmux-binding.sh
#
# The stop kills a whole tmux session, so it may do so silently only when that
# session runs this Claude session and no other. These run the real function
# against a private tmux server and real processes. session_pid is stubbed to
# name the process standing in for this session's Claude; Claude Code's
# registry is a fixture directory, written the way lib-fake-claude.sh does.
set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CL="$HERE/../bin/claude-session"
FIX="$(mktemp -d "${TMPDIR:-/tmp}/cl-binding.XXXXXX")"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "$2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
setup_failed() { printf 'FIXTURE SETUP FAILED: %s\n' "$1" >&2; exit 2; }
command -v jq   >/dev/null 2>&1 || setup_failed "jq is required by the code under test"
command -v tmux >/dev/null 2>&1 || setup_failed "tmux is needed for real panes"

# A private tmux server: nothing here can reach a real session's pane.
unset TMUX
export TMUX_TMPDIR="$FIX/tmux-tmp"; mkdir -p "$TMUX_TMPDIR"
trap 'tmux kill-server >/dev/null 2>&1; rm -rf "$FIX"' EXIT
export CL_CLAUDE_SESSIONS_DIR="$FIX/sessions"
. "$HERE/lib-fake-claude.sh"

LIB="$FIX/binding.sh"
for fn in sid_shape_ok claude_registry_other_pids pid_under_panes tmux_claude_binding; do
  awk -v fn="$fn" '$0 ~ "^"fn"\\(\\) \\{"{f=1} f{print} f && /^}$/{exit}' "$CL" >> "$LIB"
  grep -q "^$fn()" "$LIB" || setup_failed "could not extract $fn"
done
. "$LIB"
THIS_PID=""
session_pid() { printf '%s\n' "$THIS_PID"; }

pane_pid() { tmux list-panes -t "=$1" -F '#{pane_pid}' 2>/dev/null | head -1; }
# A pane whose process starts a child and records its pid: the child stands in
# for a Claude run from that pane's shell.
child_of_pane() { # <tmux-session> <pidfile>
  local f
  for (( f=0; f<50; f++ )); do [ -s "$2" ] && break; sleep 0.1; done
  [ -s "$2" ] || setup_failed "no child pid for $1"
  cat "$2"
}
reset() { tmux kill-server >/dev/null 2>&1; rm -rf "$CL_CLAUDE_SESSIONS_DIR" "$FIX"/*.pid; }

echo "one Claude session in the tmux session"
reset
tmux new-session -d -s Solo "exec sleep 300" || setup_failed "Solo"
THIS_PID=$(pane_pid Solo)
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$THIS_PID" sid-solo || setup_failed "register Solo"
check "it is bound" "bound" "$(tmux_claude_binding Solo sid-solo Solo)"

echo "another session's Claude in a second window of it"
reset
tmux new-session -d -s Pair "exec sleep 300" || setup_failed "Pair"
tmux new-window -t "=Pair:" "exec sleep 301" || setup_failed "Pair window"
# By the session-wide pane list: pane_pid would give the active (new) window.
THIS_PID=$(tmux list-panes -s -t "=Pair" -F '#{pane_pid}' | sed -n 1p)
other=$(tmux list-panes -s -t "=Pair" -F '#{pane_pid}' | sed -n 2p)
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$THIS_PID" sid-mine || setup_failed "register mine"
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$other" sid-other || setup_failed "register other"
check "the premise: two different processes" "1" "$([ "$THIS_PID" != "$other" ] && echo 1)"
check "it is shared, naming the other" "shared:$other" "$(tmux_claude_binding Pair sid-mine Pair)"

echo "this session's Claude started from inside another's"
reset
tmux new-session -d -s Host "sleep 300 & echo \$! > '$FIX/inner.pid'; wait" || setup_failed "Host"
outer=$(pane_pid Host)
THIS_PID=$(child_of_pane Host "$FIX/inner.pid")
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$outer" sid-outer || setup_failed "register outer"
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$THIS_PID" sid-inner || setup_failed "register inner"
check "it is shared, naming the outer one" "shared:$outer" "$(tmux_claude_binding Host sid-inner Host)"

echo "a Claude this session ran itself"
reset
tmux new-session -d -s Parent "sleep 300 & echo \$! > '$FIX/kid.pid'; wait" || setup_failed "Parent"
THIS_PID=$(pane_pid Parent)
kid=$(child_of_pane Parent "$FIX/kid.pid")
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$THIS_PID" sid-parent || setup_failed "register parent"
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$kid" sid-kid || setup_failed "register kid"
check "it is this session's own work: bound" "bound" "$(tmux_claude_binding Parent sid-parent Parent)"

echo "another Claude in a different tmux session"
reset
tmux new-session -d -s Mine "exec sleep 300" || setup_failed "Mine"
tmux new-session -d -s Theirs "exec sleep 301" || setup_failed "Theirs"
THIS_PID=$(pane_pid Mine)
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$THIS_PID" sid-mine || setup_failed "register mine"
reg_claude "$CL_CLAUDE_SESSIONS_DIR" "$(pane_pid Theirs)" sid-theirs || setup_failed "register theirs"
check "it does not count: bound" "bound" "$(tmux_claude_binding Mine sid-mine Mine)"

echo "a stale registry entry for a pane's pid"
reset
tmux new-session -d -s Stale "exec sleep 300" || setup_failed "Stale"
tmux new-window -t "=Stale:" "exec sleep 301" || setup_failed "Stale window"
THIS_PID=$(tmux list-panes -s -t "=Stale" -F '#{pane_pid}' | sed -n 1p)
second=$(tmux list-panes -s -t "=Stale" -F '#{pane_pid}' | sed -n 2p)
mkdir -p "$CL_CLAUDE_SESSIONS_DIR"
printf '{"pid":%s,"sessionId":"sid-dead","procStart":"Thu Jan  1 00:00:00 1970"}\n' "$second" \
  > "$CL_CLAUDE_SESSIONS_DIR/$second.json"
check "its start time does not match, so it is ignored: bound" "bound" "$(tmux_claude_binding Stale sid-mine Stale)"

echo "this session's process not in the tmux session"
reset
tmux new-session -d -s Away "exec sleep 300" || setup_failed "Away"
sleep 300 & stray=$!
THIS_PID=$stray
check "it is unbound" "unbound" "$(tmux_claude_binding Away sid-away Away)"
kill "$stray" 2>/dev/null; wait "$stray" 2>/dev/null

echo
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
