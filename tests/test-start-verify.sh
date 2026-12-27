#!/usr/bin/env bash
# cl start lets a row go only once its agent is seen up — run: tests/test-start-verify.sh
#
# A tmux session that exists says only that tmux ran a command. These run the
# real `cl start` against a private tmux server, with the compiled Claude
# stand-in on PATH; where a case wants it, the stand-in registers itself in
# the fixture's registry the way Claude Code does (lib-fake-claude.sh).
set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CL="$HERE/../bin/claude-session"
FIX="$(mktemp -d "${TMPDIR:-/tmp}/cl-startv.XXXXXX")"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "$2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "wanted [$3] in: $2" ;; esac; }
not_contains() { case "$2" in *"$3"*) bad "$1" "did NOT want [$3] in: $2" ;; *) ok "$1" ;; esac; }
setup_failed() { printf 'FIXTURE SETUP FAILED: %s\n' "$1" >&2; exit 2; }
command -v jq   >/dev/null 2>&1 || setup_failed "jq is required by the code under test"
command -v tmux >/dev/null 2>&1 || setup_failed "tmux is needed for real panes"

export HOME="$FIX/home"
STATEDIR="$HOME/.config/claude-session"
REG="$HOME/.claude/sessions"
mkdir -p "$STATEDIR" "$FIX/work" "$FIX/bin" "$FIX/store" || setup_failed "fixture HOME"
unset TMUX
export TMUX_TMPDIR="$FIX/tmux-tmp"; mkdir -p "$TMUX_TMPDIR"
rtmux() { tmux "$@"; }
trap 'rtmux kill-server >/dev/null 2>&1; [ -n "${STRAY:-}" ] && kill "$STRAY" 2>/dev/null; rm -rf "$FIX"' EXIT
. "$HERE/lib-fake-claude.sh"
need_fake_claude "$FIX/bin/claude"
BASEPATH="$FIX/bin:/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"

reset() { rtmux kill-server >/dev/null 2>&1; rm -rf "$REG" "$STATEDIR/state.json"; mkdir -p "$REG"; }
autoreg() { : > "$REG/.autoregister"; }
rows() { printf '['; local first=1 r; for r in "$@"; do [ "$first" = 1 ] || printf ','; first=0; printf '%s' "$r"; done; printf ']\n'; }
row() { printf '{"name":"%s","sid":"%s","cwd":"%s","agent":"claude"%s}' "$1" "$2" "$FIX/work" "${3:+,$3}"; }
start_run() { # [extra env...]
  env -i HOME="$HOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" CL_TMUX=1 \
    CL_HANDOFF_DIR="$FIX/store" CL_START_CHECK="${CHECK:-3}" "$@" bash "$CL" start 2>&1 </dev/null
}
kept() { jq -r '.[]?.name' "$STATEDIR/state.json" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }

echo "a resumed session seen up on its own id lets its row go"
reset; autoreg
rows "$(row Up sid-up)" > "$STATEDIR/state.json"
out=$(start_run)
contains "it is prepared" "$out" "prepared Up"
not_contains "…with no warning" "$out" "could not confirm"
check "…and its row is consumed" "" "$(kept)"
check "premise: the stand-in did register on its id" "1" \
  "$(grep -l '"sid-up"' "$REG"/*.json 2>/dev/null | grep -c .)"

echo "an agent never seen up keeps its row, and nothing is killed"
reset
rows "$(row Quiet sid-quiet)" > "$STATEDIR/state.json"
t0=$(date +%s); out=$(CHECK=2 start_run); el=$(( $(date +%s) - t0 ))
contains "it says it could not confirm the session" "$out" "Quiet: could not confirm claude is up on session sid-quiet within 2s"
check "…its row is kept for the next start" "Quiet" "$(kept)"
check "…the tmux session is left running" "0" "$(rtmux has-session -t "=Quiet" 2>/dev/null; echo $?)"
check "…and the wait is bounded by CL_START_CHECK (${el}s)" "1" "$([ "$el" -le 6 ] && echo 1 || echo 0)"
# Kept, it is simply live to the next start: left alone, row still kept.
out=$(start_run)
contains "the next start sees it live" "$out" "Quiet already live"
check "…and keeps its row" "Quiet" "$(kept)"

echo "an agent that exits at once keeps its row, without the full wait"
reset; autoreg
printf '#!/bin/sh\necho "claude: not logged in" >&2\nexit 1\n' > "$FIX/bin2-claude"; chmod +x "$FIX/bin2-claude"
mkdir -p "$FIX/bin2"; cp "$FIX/bin2-claude" "$FIX/bin2/claude"
rows "$(row Gone sid-gone)" > "$STATEDIR/state.json"
t0=$(date +%s)
out=$(env -i HOME="$HOME" PATH="$FIX/bin2:/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" TMUX_TMPDIR="$TMUX_TMPDIR" \
  CL_TMUX=1 CL_HANDOFF_DIR="$FIX/store" CL_START_CHECK=10 bash "$CL" start 2>&1 </dev/null)
el=$(( $(date +%s) - t0 ))
contains "it says the agent exited" "$out" "Gone exited right after it was launched"
check "…its row is kept" "Gone" "$(kept)"
check "…and the start did not wait out CL_START_CHECK (${el}s)" "1" "$([ "$el" -lt 8 ] && echo 1 || echo 0)"

echo "the session's id registered by a process OUTSIDE the tmux session does not count"
reset
"$FIX/bin/claude" --resume sid-out </dev/null >/dev/null 2>&1 & STRAY=$!
sleep 0.3
reg_claude "$REG" "$STRAY" sid-out || setup_failed "register the stray"
rows "$(row Outside sid-out)" > "$STATEDIR/state.json"
out=$(CHECK=2 start_run)
contains "it is not confirmed" "$out" "Outside: could not confirm"
check "…and its row is kept" "Outside" "$(kept)"
kill "$STRAY" 2>/dev/null; wait "$STRAY" 2>/dev/null; STRAY=""

echo "a fresh start is seen up on the new id it chose"
reset; autoreg
rows "$(row Fresh sid-old-fresh '"mode":"fresh"')" > "$STATEDIR/state.json"
out=$(start_run)
contains "it is prepared as a new session" "$out" "prepared Fresh as a new session"
not_contains "…with no warning" "$out" "could not confirm"
check "…and its row is consumed" "" "$(kept)"

echo "several launches share one wait, and only the unconfirmed row stays"
reset; autoreg
# C3's id is one the registry lookup refuses (sid_shape_ok), so although its
# stand-in registers, it is never seen up.
rows "$(row A1 sid-a1)" "$(row B2 sid-b2)" "$(row C3 'sid_c3')" > "$STATEDIR/state.json"
t0=$(date +%s); out=$(CHECK=3 start_run); el=$(( $(date +%s) - t0 ))
check "only the unconfirmed one is kept" "C3" "$(kept)"
check "…one warning, for it" "1" "$(printf '%s\n' "$out" | grep -c 'could not confirm')"
check "…and the wait was shared, not one per session (${el}s)" "1" "$([ "$el" -le 7 ] && echo 1 || echo 0)"

echo "a Codex resume is seen up by its resume process in the pane"
# The compiled sleeper, named codex: its real image ends in /codex and its argv
# is the `codex … resume <id>` cl built, which is what the check reads.
fake_claude_bin "$FIX/cx/codex" || setup_failed "codex stand-in"
reset
CXID=11111111-2222-3333-4444-555555555555
printf '[{"name":"Cx","sid":"%s","cwd":"%s","agent":"codex"}]\n' "$CXID" "$FIX/work" > "$STATEDIR/state.json"
out=$(env -i HOME="$HOME" PATH="$FIX/cx:$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" CL_TMUX=1 \
  CL_HANDOFF_DIR="$FIX/store" CL_START_CHECK=3 bash "$CL" start 2>&1 </dev/null)
not_contains "no warning" "$out" "could not confirm"
check "…and its row is consumed" "" "$(kept)"
echo "…and one whose pane runs something else is not"
reset
mkdir -p "$FIX/cx2"; printf '#!/bin/sh\nexec sleep 30\n' > "$FIX/cx2/codex"; chmod +x "$FIX/cx2/codex"
printf '[{"name":"Cx","sid":"%s","cwd":"%s","agent":"codex"}]\n' "$CXID" "$FIX/work" > "$STATEDIR/state.json"
out=$(env -i HOME="$HOME" PATH="$FIX/cx2:$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" CL_TMUX=1 \
  CL_HANDOFF_DIR="$FIX/store" CL_START_CHECK=2 bash "$CL" start 2>&1 </dev/null)
contains "it is not confirmed" "$out" "Cx: could not confirm codex is up on session $CXID"
check "…and its row is kept" "Cx" "$(kept)"

echo
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
