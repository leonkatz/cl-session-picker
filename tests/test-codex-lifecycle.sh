#!/usr/bin/env bash
# `cl stop` / `cl start` for Codex sessions — run: tests/test-codex-lifecycle.sh
#
# The property: cl manages the Codex sessions IT launched, and says so about the
# ones it did not.
#
# That boundary is the point of the file. For Claude, an argv match
# (`--resume <sid>`) is a sound handle. For Codex it is not: threads also run
# through a shared app-server daemon, the Desktop app and --remote clients — none
# of which carry `resume <sid>` in argv — and the npm launcher is a node wrapper
# plus a native child that BOTH match. So the kill path accepts only the launch
# registry (a pid cl recorded, with a start token, under this agent and name),
# while `cl start` deliberately accepts weaker signals, because there a false
# positive costs a reopened tab and a false negative starts a second client on
# one transcript.
#
# ISOLATION: a throwaway HOME, fixture Codex storage, and real sleep processes
# as stand-ins. Nothing signals a process this test did not create.
set -u
# Run from inside tmux, $TMUX outranks TMUX_TMPDIR: every tmux call here,
# kill-server included, would reach the server the suite was started in.
unset TMUX

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CL="$HERE/../bin/claude-session"
FIX="$(mktemp -d "${TMPDIR:-/tmp}/cl-codex.XXXXXX")"

# ── NOR DOES $HOME FIXTURE THE tmux SERVER ──────────────────────────────────
#
# `cl start` wraps a restored session in tmux, and this suite had NO
# TMUX_TMPDIR, so every such launch went to the operator's REAL tmux server.
# On 2026-10-16 that left a live session named RearmProbe running
# `claude --resume <fixture-sid> --dangerously-skip-permissions` for hours —
# found only because its tabs were noticed.
#
# The leak predates the test that exposed it: the CL_TMUX=1 case below has
# always used the real server. Same class as the iTerm one above and as this
# project's earlier escapes into ~/.claude — a daemon, like an application, is
# not redirected by any path variable the code already honoured. TMUX_TMPDIR is
# the one tmux does honour, so the suite gets its own server and takes it with
# it. The sibling suite (test-handoff-budget.sh) has done this since it was
# written; this one simply never did.
export TMUX_TMPDIR="$FIX/tmux-tmp"
mkdir -p "$TMUX_TMPDIR"
# The REAL server's sessions, fingerprinted before anything runs, so the
# assertion at the end is about THIS suite rather than about what happens to be
# on the machine. Captured with the real TMUX_TMPDIR, i.e. none.
_real_tmux_before="$(TMUX_TMPDIR= tmux list-sessions -F '#{session_name}' 2>/dev/null | sort | tr '\n' ',')"

cleanup() {
  local v
  for v in "${VICTIM:-}" "${BYSTANDER:-}" "${LIVE:-}" "${OLDPROC:-}" "${NOTCODEX:-}" \
           "${WRAP:-}" "${KID:-}" "${CSHARED:-}" "${XSHARED:-}" "${STILLUP:-}"; do
    [ -n "$v" ] && kill "$v" 2>/dev/null
  done
  # The suite's OWN server, and only it — addressed by the fixture TMUX_TMPDIR,
  # never by name, so this can never reach the operator's sessions.
  TMUX_TMPDIR="$FIX/tmux-tmp" tmux kill-server >/dev/null 2>&1
  # tmux unlinks its socket directory asynchronously, so a single rm -rf races
  # it and reports "Directory not empty". One retry is enough and silence here
  # is correct: a leftover fixture directory is litter, not a test result.
  rm -rf "$FIX" 2>/dev/null || { sleep 0.5; rm -rf "$FIX" 2>/dev/null; }
  return 0
}
trap cleanup EXIT
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL %s\n       expected [%s] got [%s]\n' "$1" "$2" "$3"; fi; }
# Substring assertions, same definition as the sibling suites. Defined rather
# than assumed: a missing helper does not fail, it prints "command not found"
# to stderr and the assertion silently no-ops — which has bitten this project
# three times.
contains()     { case "$2" in *"$3"*) pass=$((pass+1)); printf '  ok   %s\n' "$1" ;; *) fail=$((fail+1)); printf '  FAIL %s\n       wanted [%s] in: %s\n' "$1" "$3" "$2" ;; esac; }
not_contains() { case "$2" in *"$3"*) fail=$((fail+1)); printf '  FAIL %s\n       did NOT want [%s] in: %s\n' "$1" "$3" "$2" ;; *) pass=$((pass+1)); printf '  ok   %s\n' "$1" ;; esac; }
setup_failed() { printf 'FIXTURE SETUP FAILED: %s\n' "$1" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || setup_failed "jq is required by the code under test"

export HOME="$FIX/home"; export CODEX_HOME="$HOME/.codex"
# ── FIXTURING $HOME DOES NOT FIXTURE THE GUI ─────────────────────────────────
#
# `cl start` opens a tab per saved session through open_iterm_tabs, which talks
# to the RUNNING iTerm over AppleScript. No HOME override sandboxes that: on
# 2026-10-16 a test here inherited TERM_PROGRAM=iTerm.app, in_iterm() was true,
# and every run opened real tabs in the operator's own window — each running
# `cl "RearmProbe"` for a fixture session that does not exist, so they sat there
# dead. Several suite runs left a screenful of them.
#
# Same class as this project's earlier leaks into ~/.claude/scripts and
# ~/.claude/settings.local.json, with a destination no path variable can
# redirect. The only lever is the condition in_iterm() tests, so it is cleared
# for the whole suite: a test must never be able to touch the terminal the
# person is using.
export TERM_PROGRAM=""
STATE="$HOME/.config/claude-session/state.json"
PIDDIR="$HOME/.config/claude-session/pids"
mkdir -p "$CODEX_HOME/sessions/2026/01/01" "$HOME/.claude/projects/p1" \
         "$FIX/work" "$FIX/bin" "$PIDDIR" || setup_failed mkdir

# Two discoverable Codex threads: Mine (cl launched it) and Theirs (it did not).
mk_thread() { # <sid> <name> [updated_at]
  # The timestamp matters: discovery is newest-wins, so two threads sharing a
  # name and a timestamp make "which one is current" ambiguous and every
  # assertion downstream becomes a coin toss.
  printf '{"id":"%s","thread_name":"%s","updated_at":"%s"}\n' "$1" "$2" "${3:-2026-01-01T00:00:00Z}" >> "$CODEX_HOME/session_index.jsonl"
  printf '{"type":"session_meta","payload":{"id":"%s","cwd":"%s"}}\n' "$1" "$FIX/work" \
    > "$CODEX_HOME/sessions/2026/01/01/rollout-2026-01-01T00-00-00-$1.jsonl"
}
SID_MINE=01aaaaaa-0000-7000-8000-00000000mine
SID_MINE=01aaaaaa-0000-7000-8000-0000000000aa
SID_THEIRS=01bbbbbb-0000-7000-8000-0000000000bb
mk_thread "$SID_MINE" Mine
mk_thread "$SID_THEIRS" Theirs

# PATH without tmux: the bare/iTerm shape, which is what this is for.
BASEPATH="$FIX/bin:/usr/bin:/bin"
# `cl stop` asks every live CLAUDE row for a handoff and waits up to
# CL_HANDOFF_BUDGET (300s by default) for one to land. This suite is about the
# CODEX lifecycle and provides no way to deliver a handoff, so on the default
# budget each of its stops would block for five minutes and the suite would
# look hung rather than failing. One second is enough to prove the request was
# made and gave up; rotation itself is covered in test-handoff.sh.
export CL_HANDOFF_BUDGET=1
# The stand-ins here are not real codex images, so cl start can never confirm
# one is up; what that costs is covered in test-start-verify.sh.
export CL_START_CHECK=2
cl() { ( cd "$FIX" && env -i HOME="$HOME" CODEX_HOME="$CODEX_HOME" CL_START_CHECK="$CL_START_CHECK" PATH="$BASEPATH" \
         CL_HANDOFF_BUDGET=1 bash "$CL" "$@" ) ; }
# Opening real tabs happens only when the shell is iTerm-hosted; elsewhere cl
# prints the commands instead. Both paths carry the agent, so both are checked.
cl_iterm() { ( cd "$FIX" && env -i HOME="$HOME" CODEX_HOME="$CODEX_HOME" CL_START_CHECK="$CL_START_CHECK" PATH="$BASEPATH" \
               CL_HANDOFF_BUDGET=1 TERM_PROGRAM=iTerm.app bash "$CL" "$@" ) ; }

# A real process to stand in for a running agent, and the registry record cl
# would have written when it launched it. Recording the START TOKEN is the whole
# mechanism: it is what proves a pid has not been recycled into something else.
reg_key() { printf '%s\037%s' "$2" "$1" | shasum -a 256 2>/dev/null | cut -c1-40; }
register() { # name agent pid [sid]
  local tok; tok=$(ps -o lstart= -p "$3" 2>/dev/null | tr -s ' ' | tr ' ' '_')
  [ -n "$tok" ] || setup_failed "could not read a start token for pid $3"
  # Five fields: the record binds the THREAD as well as the agent and name, so
  # a newer same-named thread cannot be saved while the older one is killed.
  printf '%s\t%s\t%s\t%s\t%s\n' "$3" "$tok" "$2" "$1" "${4:--}" > "$PIDDIR/$(reg_key "$1" "$2")"
}

# The stand-in has to LOOK like what it stands in for: stop now revalidates
# that the pid is still running this agent immediately before signalling, so a
# bare `sleep` is correctly refused. A fixture that ignores that tests nothing.
/bin/sh -c 'exec -a "codex resume '"$SID_MINE"'" sleep 600' & VICTIM=$!
disown "$VICTIM" 2>/dev/null || true
sleep 0.5
# The bystander's command line deliberately LOOKS like a codex resume of the
# thread cl did not launch, so an implementation that fell back to matching argv
# would find and signal it. A plain `sleep` here would survive either way, and
# the assertion below would prove nothing.
/bin/sh -c 'exec -a "codex resume '"$SID_THEIRS"'" sleep 600' & BYSTANDER=$!
disown "$BYSTANDER" 2>/dev/null || true
sleep 0.5
register Mine codex "$VICTIM" "$SID_MINE"
check "fixture: the launch record names the victim" "$VICTIM" \
  "$(cut -f1 "$PIDDIR/$(reg_key Mine codex)")"

printf 'stop: saves and kills the Codex session cl launched\n'
out=$(cl stop --keep-tabs 2>&1); STOP_RC=$?
sleep 1
check "the process cl launched is gone" "dead" \
  "$(kill -0 "$VICTIM" 2>/dev/null && echo alive || echo dead)"
case "$out" in *"killed Mine"*) pass=$((pass+1)); printf '  ok   %s\n' "…and it said so" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and it said so" "$out" ;; esac
check "…it was saved to state first" "Mine" "$(jq -r '.[] | select(.name=="Mine") | .name' "$STATE")"
check "…recorded as a codex session" "codex" "$(jq -r '.[] | select(.name=="Mine") | .agent' "$STATE")"
check "…with its thread id" "$SID_MINE" "$(jq -r '.[] | select(.name=="Mine") | .sid' "$STATE")"
check "…and the launch record is cleared" "0" \
  "$([ -e "$PIDDIR/$(reg_key Mine codex)" ] && echo 1 || echo 0)"

printf 'stop: refuses to guess at a Codex session it did not launch\n'
# THE safety assertion. An argv match could name the node wrapper, the native
# child, an app-server worker, or an unrelated process — so with no launch
# record there is no signal, and nothing is signalled.
check "fixture: an argv match WOULD find the bystander" "1" \
  "$(pgrep -f "codex.* resume $SID_THEIRS( |\$)" 2>/dev/null | grep -c . )"
check "…but it is untouched, because there is no launch record" "alive" \
  "$(kill -0 "$BYSTANDER" 2>/dev/null && echo alive || echo dead)"
case "$out" in *"no launch record"*) pass=$((pass+1)); printf '  ok   %s\n' "…and stop explains why it left it" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and stop explains why it left it" "$out" ;; esac
check "…and it is NOT saved to state" "" "$(jq -r '.[] | select(.name=="Theirs") | .name' "$STATE")"
# Not cl's to stop, so not a failure of this stop: counting it would fail every
# `cl stop` while the Codex app has a thread open (retire_session code 4).
check "…and leaving it does not fail the stop" "0" "$STOP_RC"
# Saving it would be worse than useless: `cl start` would later resume a thread
# already open somewhere cl cannot see — two clients on one transcript.

printf 'start: relaunches a Codex session as codex, not as claude\n'
mk_fake() { printf '#!/bin/sh\nfor a in "$@"; do printf "%%s\\n" "$a"; done > "%s"\nexit 0\n' "$2" > "$FIX/bin/$1"; chmod +x "$FIX/bin/$1"; }
mk_fake codex  "$FIX/argv.codex"
mk_fake claude "$FIX/argv.claude"
# osascript is handed the script on STDIN, not in argv — a fake that records
# arguments records nothing at all and every assertion below reads empty.
printf '#!/bin/sh\ncat > "%s"\nexit 0\n' "$FIX/osa.txt" > "$FIX/bin/osascript"
chmod +x "$FIX/bin/osascript"
rm -f "$FIX/argv.codex" "$FIX/argv.claude" "$FIX/osa.txt"
# Keep a copy of the state: each start consumes it.
cp "$STATE" "$FIX/state.codex.json"
out_print=$(cl start 2>&1)                       # not iTerm: prints commands
cp "$FIX/state.codex.json" "$STATE"
cl_iterm start >/dev/null 2>&1                   # iTerm: opens tabs
# Bare mode prepares nothing itself — each tab runs `cl <name>`. What start must
# get right is the COMMAND it hands the tab.
OSA="$(cat "$FIX/osa.txt" 2>/dev/null)"
case "$OSA" in *'cl --codex \"Mine\"'*) pass=$((pass+1)); printf '  ok   %s\n' "the tab is told to reopen it as codex" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "the tab is told to reopen it as codex" "$OSA" ;; esac
case "$OSA" in *'cl \"Mine\"'*) fail=$((fail+1)); printf '  FAIL %s\n' "…and never as a bare name (that would resume it as claude)" ;;
  *) pass=$((pass+1)); printf '  ok   %s\n' "…and never as a bare name (that would resume it as claude)" ;; esac
# The printed fallback (no iTerm) has to carry the flag too — it is what the
# user copies by hand, and a bare name there resumes the wrong agent.
case "$out_print" in *'cl --codex "Mine"'*) pass=$((pass+1)); printf '  ok   %s\n' "the printed fallback says --codex too" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "the printed fallback says --codex too" "$out_print" ;; esac

printf 'start: a claude session is unaffected by any of this\n'
printf '[{"name":"Alpha","sid":"abc","cwd":"%s","agent":"claude"}]\n' "$FIX/work" > "$STATE"
rm -f "$FIX/osa.txt"
cl_iterm start >/dev/null 2>&1
OSA="$(cat "$FIX/osa.txt" 2>/dev/null)"
case "$OSA" in *'cl \"Alpha\"'*) pass=$((pass+1)); printf '  ok   %s\n' "a claude row still reopens as a bare name" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "a claude row still reopens as a bare name" "$OSA" ;; esac
case "$OSA" in *'--codex'*) fail=$((fail+1)); printf '  FAIL %s\n' "…with no codex flag" ;;
  *) pass=$((pass+1)); printf '  ok   %s\n' "…with no codex flag" ;; esac

printf 'start: a row with no agent field is treated as claude\n'
# State written by an older version has no agent key. Defaulting it to codex —
# or to empty — would resume every such session with the wrong binary.
printf '[{"name":"Legacy","sid":"xyz","cwd":"%s"}]\n' "$FIX/work" > "$STATE"
rm -f "$FIX/osa.txt"
cl_iterm start >/dev/null 2>&1
OSA="$(cat "$FIX/osa.txt" 2>/dev/null)"
case "$OSA" in *'cl \"Legacy\"'*) pass=$((pass+1)); printf '  ok   %s\n' "an agent-less row reopens as claude" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "an agent-less row reopens as claude" "$OSA" ;; esac

printf 'start: a session that is already live is not opened twice\n'
/bin/sh -c 'exec -a "codex resume '"$SID_MINE"'" sleep 600' & LIVE=$!
disown "$LIVE" 2>/dev/null || true
register Live codex "$LIVE" "$SID_MINE"
printf '[{"name":"Live","sid":"%s","cwd":"%s","agent":"codex"}]\n' "$SID_MINE" "$FIX/work" > "$STATE"
rm -f "$FIX/osa.txt"
out=$(cl start 2>&1)
case "$out" in *"Live already live"*) pass=$((pass+1)); printf '  ok   %s\n' "start reports it as already live" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "start reports it as already live" "$out" ;; esac
check "…and opens no tab for it" "0" \
  "$([ -s "$FIX/osa.txt" ] && echo 1 || echo 0)"
kill "$LIVE" 2>/dev/null

printf 'the launch record names the THREAD, not just the name\n'
# Codex display names are not unique over time: a newer thread with the same
# name wins discovery. A name-only record let stop signal the OLDER thread's
# process while save recorded the NEWER thread's id — stopped process and
# restored transcript would be different sessions.
SID_NEW=01dddddd-0000-7000-8000-0000000000dd
mk_thread "$SID_NEW" Mine 2026-06-01T00:00:00Z   # same display name, NEWER thread
check "fixture: discovery now reports the newer thread for that name" "$SID_NEW" \
  "$(cl --discover 2>/dev/null | awk -F'\t' '$1=="Mine" && $5=="codex" {print $2}' | head -1)"
/bin/sh -c 'exec -a "codex resume '"$SID_MINE"'" sleep 600' & OLDPROC=$!
disown "$OLDPROC" 2>/dev/null || true
sleep 0.5
register Mine codex "$OLDPROC" "$SID_MINE"    # record bound to the OLD thread
rm -f "$STATE"
out=$(cl stop --keep-tabs 2>&1)
sleep 1
check "the old thread's process is not signalled" "alive" \
  "$(kill -0 "$OLDPROC" 2>/dev/null && echo alive || echo dead)"
check "…and the newer thread is not saved on the strength of that record" "" \
  "$(jq -r '.[] | select(.name=="Mine") | .sid' "$STATE" 2>/dev/null)"
kill "$OLDPROC" 2>/dev/null
# Restore a single "Mine" so the sections below are not testing ambiguity.
grep -v "$SID_NEW" "$CODEX_HOME/session_index.jsonl" > "$FIX/idx.tmp" && mv "$FIX/idx.tmp" "$CODEX_HOME/session_index.jsonl"

printf 'a pid that is no longer this agent is not signalled\n'
# The start token proves the pid was not recycled — to the second that ps
# prints. It does not prove what the process IS: a launcher can exec something
# else without changing pid or start time, and the record stays "valid".
rm -f "$PIDDIR"/* "$STATE"
sleep 600 & NOTCODEX=$!                      # a valid pid, wrong program
disown "$NOTCODEX" 2>/dev/null || true
sleep 0.5
register Mine codex "$NOTCODEX" "$SID_MINE"
out=$(cl stop --keep-tabs 2>&1)
sleep 1
check "a pid running something else survives" "alive" \
  "$(kill -0 "$NOTCODEX" 2>/dev/null && echo alive || echo dead)"
case "$out" in *"no longer running codex"*) pass=$((pass+1)); printf '  ok   %s\n' "…and stop says why" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and stop says why" "$out" ;; esac
kill "$NOTCODEX" 2>/dev/null

printf 'a surviving child means the stop is reported incomplete\n'
# The npm launcher is a node wrapper plus a native child. If the wrapper does
# not replace itself, SIGTERM removes the wrapper and the client keeps the
# transcript open — reporting "killed" hands back an untracked session.
rm -f "$PIDDIR"/* "$STATE"
cat > "$FIX/wrapper.sh" <<WRAP
#!/bin/sh
( exec -a "codex child of wrapper" sleep 600 ) &
echo \$! > "$FIX/child.pid"
exec -a "codex wrapper resume $SID_MINE" sleep 600
WRAP
chmod +x "$FIX/wrapper.sh"
"$FIX/wrapper.sh" & WRAP=$!
disown "$WRAP" 2>/dev/null || true
sleep 1
KID="$(cat "$FIX/child.pid" 2>/dev/null)"
check "fixture: the child is a child of the registered pid" "1" \
  "$(pgrep -P "$WRAP" 2>/dev/null | grep -c "^${KID}$")"
register Mine codex "$WRAP" "$SID_MINE"
out=$(cl stop --keep-tabs 2>&1)
sleep 1
check "the wrapper is gone" "dead" "$(kill -0 "$WRAP" 2>/dev/null && echo alive || echo dead)"
check "…the child is still up" "alive" "$(kill -0 "$KID" 2>/dev/null && echo alive || echo dead)"
case "$out" in *"child of it is still running"*) pass=$((pass+1)); printf '  ok   %s\n' "…so stop reports it incomplete, not killed" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…so stop reports it incomplete, not killed" "$out" ;; esac
case "$out" in *"killed Mine"*) fail=$((fail+1)); printf '  FAIL %s\n' "…and never claims it killed it" ;;
  *) pass=$((pass+1)); printf '  ok   %s\n' "…and never claims it killed it" ;; esac
check "…keeping ownership so a retry can finish it" "1" \
  "$([ -e "$PIDDIR/$(reg_key Mine codex)" ] && echo 1 || echo 0)"
kill "$KID" 2>/dev/null

printf 'a tmux session cl did not create is never killed\n'
# A tmux session NAME is derived from the display name and the derivation
# collides, so name equality is not proof of ownership. Only cl's own stamp is.
rm -f "$PIDDIR"/* "$STATE"
mkdir -p "$FIX/tmuxbin"
cat > "$FIX/tmuxbin/tmux" <<TMUXEOF
#!/bin/sh
printf '%s\n' "\$*" >> "$FIX/tmux.calls"
case "\$1" in
  has-session)  exit 0 ;;                        # something IS sitting there
  show-option)  [ -f "$FIX/stamped" ] || exit 0  # unstamped: print nothing
                # 'tmux show-option -qv -t <target> <option>': the option name
                # is the FIFTH argument, not the fourth (that is the target).
                case "\$5" in @cl_agent) echo codex ;; @cl_sid) echo "$SID_MINE" ;; esac ;;
esac
exit 0
TMUXEOF
chmod +x "$FIX/tmuxbin/tmux"
cl_tmux() { ( cd "$FIX" && env -i HOME="$HOME" CODEX_HOME="$CODEX_HOME" CL_START_CHECK="$CL_START_CHECK" CL_HANDOFF_BUDGET=1 \
              PATH="$FIX/tmuxbin:$BASEPATH" bash "$CL" "$@" ) ; }
rm -f "$FIX/tmux.calls" "$FIX/stamped"
out=$(cl_tmux stop --keep-tabs 2>&1)
check "an unstamped tmux session is not killed" "0" \
  "$(grep -c 'kill-session' "$FIX/tmux.calls" 2>/dev/null)"
case "$out" in *"no cl ownership stamp"*) pass=$((pass+1)); printf '  ok   %s\n' "…and stop says why it left it" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and stop says why it left it" "$out" ;; esac
# Not killing it is only half. Saving it would put a restart row in state for a
# session cl does not own — and `cl start` would then resume that thread beside
# whatever is already serving it.
check "…and it is not saved either" "" \
  "$(jq -r '.[] | select(.name=="Mine") | .name' "$STATE" 2>/dev/null)"
# …and the stop itself succeeds: that session is not cl's to stop.
rm -f "$FIX/tmux.calls" "$STATE"
cl_tmux stop --keep-tabs >/dev/null 2>&1; rc=$?
check "…and leaving a foreign tmux session does not fail the stop" "0" "$rc"
# BUT a foreign container at the name does not prove nothing of cl's runs: an
# exact launch record for this thread can name a bare process cl launched.
/bin/sh -c 'exec -a "codex resume '"$SID_MINE"'" sleep 600' </dev/null >/dev/null 2>&1 & OWNED=$!
disown "$OWNED" 2>/dev/null || true; sleep 0.5
register Mine codex "$OWNED" "$SID_MINE"
rm -f "$FIX/tmux.calls" "$STATE"
out=$(cl_tmux stop --keep-tabs 2>&1); rc=$?
check "with cl's own process beside it, the foreign tmux is still not killed" "0" \
  "$(grep -c 'kill-session' "$FIX/tmux.calls" 2>/dev/null)"
check "…cl's own process is left registered, not lost" "alive" "$(kill -0 "$OWNED" 2>/dev/null && echo alive || echo dead)"
check "…and the stop fails instead of exiting 0" "1" "$rc"
contains "…saying cl's own process is still running" "$out" "own Codex process for Mine is still running"
kill "$OWNED" 2>/dev/null; rm -f "$PIDDIR"/*
# …and one cl did stamp, for this thread, is killed as before.
rm -f "$FIX/tmux.calls" "$STATE"; touch "$FIX/stamped"
out=$(cl_tmux stop --keep-tabs 2>&1)
check "a stamped session IS killed" "1" \
  "$(grep -c 'kill-session' "$FIX/tmux.calls" 2>/dev/null)"
rm -f "$FIX/stamped"

printf 'launching into a name someone else holds does not stamp it\n'
# The stamp is the kill path's only authority, so the launch path must never
# write one onto a session it merely found. `new-session -A` did exactly that:
# it attached an existing session and the helper stamped the result, turning a
# name collision into ownership a later stop would act on.
rm -f "$PIDDIR"/* "$STATE" "$FIX/tmux.calls" "$FIX/stamped"
out=$(cl_tmux --codex Mine 2>&1 || true)
check "no ownership stamp is written" "0" \
  "$(grep -c 'set-option' "$FIX/tmux.calls" 2>/dev/null)"
check "…and nothing new is created" "0" \
  "$(grep -c 'new-session' "$FIX/tmux.calls" 2>/dev/null)"
check "…it attaches what is already there" "1" \
  "$(grep -c 'attach-session' "$FIX/tmux.calls" 2>/dev/null)"
case "$out" in *"cl did not create it"*) pass=$((pass+1)); printf '  ok   %s\n' "…and says so rather than pretending" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and says so rather than pretending" "$out" ;; esac

printf 'same-named Claude and Codex sessions both survive a stop\n'
# The launcher made agent part of session identity; the state union grouped by
# name alone and silently dropped one of them.
rm -f "$PIDDIR"/* "$STATE" "$FIX/tmux.calls"
printf '{"cwd":"%s"}\n{"customTitle":"Shared"}\n' "$FIX/work" > "$HOME/.claude/projects/p1/c-shared.jsonl"
SID_SHARED=01eeeeee-0000-7000-8000-0000000000ee
mk_thread "$SID_SHARED" Shared
/bin/sh -c 'exec -a "claude --resume shared-claude-sid" sleep 600' & CSHARED=$!
/bin/sh -c 'exec -a "codex resume '"$SID_SHARED"'" sleep 600' & XSHARED=$!
disown "$CSHARED" 2>/dev/null || true; disown "$XSHARED" 2>/dev/null || true
sleep 0.5
# Bound to its thread, as a resumed launch records it: an unbound record no
# longer answers for a given session id (see session_pid).
register Shared claude "$CSHARED" c-shared
register Shared codex  "$XSHARED" "$SID_SHARED"
cl stop --keep-tabs >/dev/null 2>&1
sleep 1
check "both rows are in the snapshot" "claude|codex" \
  "$(jq -r '[.[] | select(.name=="Shared") | .agent] | sort | join("|")' "$STATE" 2>/dev/null)"
check "…and both processes were stopped" "dead|dead" \
  "$(kill -0 "$CSHARED" 2>/dev/null && printf alive || printf dead)|$(kill -0 "$XSHARED" 2>/dev/null && printf alive || printf dead)"
kill "$CSHARED" "$XSHARED" 2>/dev/null

printf 'a cl new process that cannot be tied to its session is reported, not passed over\n'
# `cl new` records its owner before Claude has chosen an id, so the record is
# unbound. With no Claude registry entry and no id in argv, nothing proves which
# session that process runs. Stop must not kill it as this one — but treating
# it as absent left it running while stop reported success.
rm -f "$PIDDIR"/* "$STATE"
printf '{"cwd":"%s"}\n{"customTitle":"Loose"}\n' "$FIX/work" > "$HOME/.claude/projects/p1/c-loose.jsonl"
/bin/sh -c 'exec -a "claude --name Loose" sleep 600' & LOOSE=$!
disown "$LOOSE" 2>/dev/null || true
sleep 0.5
register Loose claude "$LOOSE"
check "premise: no Claude registry to place it" "" "$(ls "$HOME/.claude/sessions" 2>/dev/null)"
out=$(cl stop --keep-tabs 2>&1); rc=$?
sleep 0.5
check "the process is left running" "alive" "$(kill -0 "$LOOSE" 2>/dev/null && printf alive || printf dead)"
check "…stop does not report success" "1" "$rc"
check "…it says why" "1" "$(printf '%s' "$out" | grep -c 'cannot prove it runs this session')"
check "…and the row is kept for restart" "Loose" \
  "$(jq -r '.[] | select(.name=="Loose") | .name' "$STATE" 2>/dev/null)"
# A registry file with the right start time but no session id is a shape no
# lookup can use; it must not quietly turn the owner back into "nothing live".
mkdir -p "$HOME/.claude/sessions"; rm -f "$STATE"
printf '{"pid":%s,"procStart":"%s"}\n' "$LOOSE" \
  "$(TZ=UTC ps -p "$LOOSE" -o lstart= | tr -s ' ' | sed 's/^ //; s/ $//')" > "$HOME/.claude/sessions/$LOOSE.json"
out=$(cl stop --keep-tabs 2>&1); rc=$?
sleep 0.5
check "an id-less registry entry: still left running" "alive" "$(kill -0 "$LOOSE" 2>/dev/null && printf alive || printf dead)"
check "…and stop still does not report success" "1" "$rc"
check "…and still says why" "1" "$(printf '%s' "$out" | grep -c 'cannot prove it runs this session')"
rm -rf "$HOME/.claude/sessions"
# Control: once Claude's registry places the process on this session, it is
# proven and stopped normally — so the cases above are about the missing proof.
rm -f "$STATE"
mkdir -p "$HOME/.claude/sessions"
printf '{"pid":%s,"sessionId":"c-loose","procStart":"%s"}\n' "$LOOSE" \
  "$(TZ=UTC ps -p "$LOOSE" -o lstart= | tr -s ' ' | sed 's/^ //; s/ $//')" > "$HOME/.claude/sessions/$LOOSE.json"
out=$(cl stop --keep-tabs 2>&1); rc=$?
sleep 1
check "control: placed by the registry, it is stopped" "dead" "$(kill -0 "$LOOSE" 2>/dev/null && printf alive || printf dead)"
check "…and stop succeeds" "0" "$rc"
kill "$LOOSE" 2>/dev/null
rm -rf "$HOME/.claude/sessions"
# And start must not open a second client beside it: it cannot prove the
# process runs the saved session, but start's bias is to skip on any sign of life.
/bin/sh -c 'exec -a "claude --name Loose" sleep 600' & LOOSE=$!
disown "$LOOSE" 2>/dev/null || true
sleep 0.5
register Loose claude "$LOOSE"
printf '[{"name":"Loose","sid":"c-loose","cwd":"%s","agent":"claude"}]\n' "$FIX/work" > "$STATE"
rm -f "$FIX/osa.txt"
out=$(cl start 2>&1)
case "$out" in *"Loose already live"*) pass=$((pass+1)); printf '  ok   %s\n' "start skips the unproven owner as already live" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "start skips the unproven owner as already live" "$out" ;; esac
check "…and opens no tab for it" "0" "$([ -s "$FIX/osa.txt" ] && echo 1 || echo 0)"
kill "$LOOSE" 2>/dev/null
rm -rf "$HOME/.claude/sessions" "$HOME/.claude/projects/p1/c-loose.jsonl"

printf 'start keeps the rows it skipped instead of consuming them\n'
# agent_live is deliberately optimistic, so a stale signal can drop a session
# from the restart set. Deleting the whole file treated "skipped" as "handled",
# and recovery then required knowing to run cl restore.
rm -f "$PIDDIR"/*
/bin/sh -c 'exec -a "codex resume '"$SID_MINE"'" sleep 600' & STILLUP=$!
disown "$STILLUP" 2>/dev/null || true
sleep 0.5
register Live codex "$STILLUP" "$SID_MINE"
printf '[{"name":"Live","sid":"%s","cwd":"%s","agent":"codex"},{"name":"Gone","sid":"zzz","cwd":"%s","agent":"claude"}]\n' \
  "$SID_MINE" "$FIX/work" "$FIX/work" > "$STATE"
out=$(cl_iterm start 2>&1)
# "Gone" is kept as well, and that is the contract rather than a regression.
# This is the iTerm/no-tmux path: the launch is DELEGATED to a new tab running
# `cl <name>`, so this process never observes whether an agent actually
# started — "AppleScript accepted the text" is not "a session is running".
# Consuming the row here is the same loss this block exists to prevent, and it
# is worse once rotation is in play, because the handoff is claimed by the tab:
# a tab that never runs would leave the session with neither a row nor a
# rotation, recoverable only by knowing to run cl restore.
#
# Retention is only half of it. The row is cleared by the CHILD, which does know
# whether it launched — see ack_state_row and the acknowledgement lifecycle test
# below. Retention alone would never end, because a start that skips a live
# session keeps its row too.
check "the live row is kept for next time" "Live Gone" \
  "$(jq -r '.[].name' "$STATE" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
case "$out" in *"left in"*) pass=$((pass+1)); printf '  ok   %s\n' "…and start says so" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and start says so" "$out" ;; esac
kill "$STILLUP" 2>/dev/null
# …and a start with NOTHING live keeps its rows too, on this path. That is not
# an oversight: a row is consumed only when some process can SEE the launch
# succeed. This one cannot — the tab does the launching — so the row waits for
# the child's acknowledgement. The tmux path, where `tmux new-session -d`
# answers this shell directly, consumes immediately; that half of the rule is
# asserted in test-tmux-mode.sh.
printf '[{"name":"Gone2","sid":"yyy","cwd":"%s","agent":"claude"}]\n' "$FIX/work" > "$STATE"
cl_iterm start >/dev/null 2>&1
check "a delegated start keeps the row it could not confirm" "Gone2" \
  "$(jq -r '.[].name' "$STATE" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"

printf 'the delegated child acknowledges its own row, and it stays gone\n'
# The lifecycle Codex required (2026-09-29). Retention without acknowledgement
# never ends: a start that skips a live session keeps its row too, so state.json
# would become a permanent desired-state list and resurrect sessions the user
# had deliberately closed. The child is the only process that knows a launch
# happened, so it is the one that clears the row.
#
# Step 1: the tab's own `cl <name>` launches the agent and acknowledges.
rm -f "$PIDDIR"/* "$STATE"
printf '[{"name":"Mine","sid":"%s","cwd":"%s","agent":"codex"},{"name":"Other","sid":"%s","cwd":"%s","agent":"codex"}]\n' \
  "$SID_MINE" "$FIX/work" "$SID_THEIRS" "$FIX/work" > "$STATE"
cl --codex Mine >/dev/null 2>&1
check "the launched row is acknowledged and gone" "Other" \
  "$(jq -r '.[].name' "$STATE" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
check "…and the untouched row is still there" "1" \
  "$(jq '[.[] | select(.name=="Other")] | length' "$STATE" 2>/dev/null)"
# Step 2: the session is then closed deliberately. Nothing is live, and the
# acknowledged row must NOT come back — this is the resurrection Codex found.
pkill -f "codex resume $SID_MINE" 2>/dev/null; rm -f "$PIDDIR"/*
out=$(cl_iterm start 2>&1)
case "$out" in *Mine*) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "a deliberately closed session is not resurrected" "$out" ;;
  *) pass=$((pass+1)); printf '  ok   %s\n' "a deliberately closed session is not resurrected" ;; esac
check "…and it is still absent from the restart list" "0" \
  "$(jq '[.[] | select(.name=="Mine")] | length' "$STATE" 2>/dev/null || echo 0)"
# Step 3: an acknowledgement that CANNOT be written leaves the row rather than
# guessing. A stale row costs a duplicate tab; a wrongly deleted one costs a
# session, so the failure direction is fixed.
rm -f "$PIDDIR"/* "$STATE"
printf '[{"name":"Mine","sid":"%s","cwd":"%s","agent":"codex"}]\n' "$SID_MINE" "$FIX/work" > "$STATE"
ln -s "999999999:not-a-real-start-token" "$STATE.acklock" 2>/dev/null
out=$(cl --codex Mine 2>&1)
check "a blocked acknowledgement keeps the row" "1" \
  "$(jq '[.[] | select(.name=="Mine")] | length' "$STATE" 2>/dev/null)"
case "$out" in *"died holding"*|*"stays in the restart list"*) pass=$((pass+1)); printf '  ok   %s\n' "…and says the lock needs clearing" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and says the lock needs clearing" "$out" ;; esac
rm -f "$STATE.acklock"
pkill -f "codex resume $SID_MINE" 2>/dev/null
# Step 4: the acknowledgement is keyed by agent AND name, like every other
# registry question here. A name held by both agents is ordinary (the suite has
# "Shared"), and acknowledging one agent's launch must not consume the other's
# restart row — that would silently drop a session that was never started.
rm -f "$PIDDIR"/* "$STATE"
printf '[{"name":"Shared","sid":"%s","cwd":"%s","agent":"codex"},{"name":"Shared","sid":"csid","cwd":"%s","agent":"claude"}]\n' \
  "$SID_SHARED" "$FIX/work" "$FIX/work" > "$STATE"
cl --codex Shared >/dev/null 2>&1
check "acknowledging codex leaves the same-named claude row" "claude" \
  "$(jq -r '.[].agent' "$STATE" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
pkill -f "codex resume $SID_SHARED" 2>/dev/null
# Step 5: the acknowledgement is keyed by THREAD as well, and that is a race
# rather than a nicety. `cl start` writes a bare `cl --codex <name>` into a tab
# while the saved row names one thread; a newer same-named thread can win
# discovery before that tab runs, so the tab launches the NEW one. Deleting the
# old row then would destroy a restart row for a session nobody started — the
# unsafe direction this code exists to avoid. The row must survive.
rm -f "$PIDDIR"/* "$STATE"
printf '[{"name":"Mine","sid":"%s","cwd":"%s","agent":"codex"}]\n' \
  01dddddd-0000-7000-8000-0000000000dd "$FIX/work" > "$STATE"
cl --codex Mine >/dev/null 2>&1
check "a launch of a different generation leaves the old row" "1" \
  "$(jq '[.[] | select(.name=="Mine")] | length' "$STATE" 2>/dev/null)"
check "…and it is still the generation that was saved" "01dddddd-0000-7000-8000-0000000000dd" \
  "$(jq -r '.[] | select(.name=="Mine") | .sid' "$STATE" 2>/dev/null)"
pkill -f "codex resume $SID_MINE" 2>/dev/null

printf 'a start that fails keeps its row, and a filter failure keeps the file\n'
# Two ways a restart list was lost: a row whose create FAILED was consumed as
# though handled, and a failure while working out what to keep deleted the file
# outright — with archive_state explicitly best-effort, that was the only copy.
rm -f "$PIDDIR"/*
printf '[{"name":"WillFail","sid":"aaa","cwd":"%s","agent":"claude"}]\n' "$FIX/work" > "$STATE"
mkdir -p "$FIX/failbin"
cat > "$FIX/failbin/tmux" <<'TMUXF'
#!/bin/sh
case "$1" in has-session) exit 1 ;; new-session) exit 1 ;; esac
exit 0
TMUXF
chmod +x "$FIX/failbin/tmux"
( cd "$FIX" && env -i HOME="$HOME" CODEX_HOME="$CODEX_HOME" CL_START_CHECK="$CL_START_CHECK" PATH="$FIX/failbin:$BASEPATH" \
    CL_TMUX=1 bash "$CL" start >/dev/null 2>&1 )
check "a row whose create failed is kept" "WillFail" \
  "$(jq -r '.[].name' "$STATE" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"

# A failure while working out WHICH rows to keep must not take the list with
# it. Targeted: this jq works for everything except consume_state's own filter,
# so the rest of start behaves normally and only that step fails.
REALJQ="$(command -v jq)"
mkdir -p "$FIX/badjq"
cat > "$FIX/badjq/jq" <<JQF
#!/bin/sh
case "\$*" in *'as \$r'*) exit 1 ;; esac
exec "$REALJQ" "\$@"
JQF
chmod +x "$FIX/badjq/jq"
/bin/sh -c 'exec -a "codex resume '"$SID_MINE"'" sleep 600' & KEEPALIVE=$!
disown "$KEEPALIVE" 2>/dev/null || true
sleep 0.5
register Precious codex "$KEEPALIVE" "$SID_MINE"
printf '[{"name":"Precious","sid":"%s","cwd":"%s","agent":"codex"}]\n' "$SID_MINE" "$FIX/work" > "$STATE"
before="$(cat "$STATE")"
out=$( cd "$FIX" && env -i HOME="$HOME" CODEX_HOME="$CODEX_HOME" CL_START_CHECK="$CL_START_CHECK" PATH="$FIX/badjq:$BASEPATH" \
       bash "$CL" start 2>&1 )
check "the restart list survives a filter failure" "same" \
  "$([ -f "$STATE" ] && [ "$before" = "$(cat "$STATE")" ] && echo same || echo LOST)"
case "$out" in *"leaving $STATE as it was"*) pass=$((pass+1)); printf '  ok   %s\n' "…and says it left the file alone" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and says it left the file alone" "$out" ;; esac
kill "$KEEPALIVE" 2>/dev/null

printf 'a stored thread with nothing running is not reported at all\n'
# discover() lists every Codex thread ever named, not the running ones. Warning
# per row means dozens of alarms about history that has no process and no tab —
# the noise that makes a real warning unreadable.
mk_thread 01ffffff-0000-7000-8000-0000000000ff Historical
rm -f "$STATE"
out=$(cl stop --keep-tabs 2>&1)
case "$out" in *Historical*) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "a dormant thread produces no warning" "$out" ;;
  *) pass=$((pass+1)); printf '  ok   %s\n' "a dormant thread produces no warning" ;; esac
check "…and it is not saved either" "" \
  "$(jq -r '.[] | select(.name=="Historical") | .name' "$STATE" 2>/dev/null)"



echo "a refused tmux creation says so, instead of blaming a missing session"
# The helper fell through to `attach-session` after a failed create, so tmux
# reported "can't find session" — the consequence of the previous line, not the
# problem. Nothing was stamped or committed either way; the diagnostic was the
# defect.
FT="$FIX/failtmux"; mkdir -p "$FT/bin"
cat > "$FT/bin/tmux" <<'TM'
#!/bin/sh
case "$1" in
  has-session) exit 1 ;;
  new-session) exit 1 ;;
esac
exit 0
TM
chmod +x "$FT/bin/tmux"
fn="$FIX/fail-seam.sh"
awk '!inf && /^tmux_start_and_attach\(\)/ { print; inf=1; next } inf { print; if ($0 ~ /^}$/) inf=0 }' "$CL" > "$fn"
printf 'tmux_owned() { return 1; }\ntmux_claim() { :; }\ncommit_pending_model() { :; }\n' >> "$fn"
bash -n "$fn" || { fail=$((fail+1)); printf '  FAIL %s\n' "the helper seam parses"; }
out=$(env -i PATH="$FT/bin:/usr/bin:/bin" bash -c '. "$1"; tmux_start_and_attach T C "cmd" claude; echo "rc=$?"' _ "$fn" 2>&1)
case "$out" in *'could not create'*) pass=$((pass+1)); printf '  ok   %s\n' "a refused create is reported plainly" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "a refused create is reported plainly" "$out" ;; esac
case "$out" in *"can't find session"*|*"no server"*) fail=$((fail+1)); printf '  FAIL %s\n' "…without attaching to nothing afterwards" ;;
  *) pass=$((pass+1)); printf '  ok   %s\n' "…without attaching to nothing afterwards" ;; esac
case "$out" in *'rc=1'*) pass=$((pass+1)); printf '  ok   %s\n' "…and returns non-zero for the caller" ;;
  *) fail=$((fail+1)); printf '  FAIL %s\n       got: %s\n' "…and returns non-zero for the caller" "$out" ;; esac

# A suite that emits a shell error must not report clean. This file reported all
# assertions passing while the outer shell was failing to parse a heredoc comment
# — a false green of exactly the kind these suites exist to prevent. Re-running
# itself once, with a marker, keeps the check honest without recursing.
if [ -z "${CL_SELFCHECK:-}" ]; then
  _self=$(CL_SELFCHECK=1 bash "$0" 2>&1 >/dev/null | grep -ciE 'syntax error|unexpected token' || true)
  if [ "${_self:-0}" -gt 0 ]; then
    fail=$((fail+1))
    printf '  FAIL %s\n       the shell reported %s parse error(s) while every assertion passed\n' \
      "this suite emits no shell errors" "$_self"
  else
    pass=$((pass+1)); printf '  ok   %s\n' "this suite emits no shell errors"
  fi
fi

echo "cl start re-arms the coordination lanes, and never fails over it"
# ── WHY A START HAS TO DO THIS ──────────────────────────────────────────────
#
# A coordination watcher is elected by an agent's SessionStart hook, and
# SessionStart fires on a TURN, not on TUI resume. So `cl start` brought the
# session back and the watcher stayed dead until somebody typed into it. On
# 2026-10-07 that cost two days: eighteen review requests queued behind a lane
# reporting a current heartbeat and the right directory. The next instance would
# be a week away from the machine.
#
# Six behaviours, each driven separately, because the ones that must stay SILENT
# matter as much as the one that speaks.
RA="$FIX/rearm-stub.sh"
ra_fixture() { # <exit-code> <stdout...>
  printf '#!/bin/sh\n' > "$RA"
  shift_rc="$1"; shift
  printf 'cat <<EOF\n%s\nEOF\nexit %s\n' "$*" "$shift_rc" >> "$RA"
  chmod +x "$RA"
}
run_start() { seed_state; CL_COORD_REARM="$RA" CL_COORD_REARM_TIMEOUT="${2:-20}" \
  bash "$CL" start 2>&1; }

# A saved state with ONE row, so `cl start` reaches an exit path. An empty
# state makes it exit early with "saved state is empty" before the re-arm runs
# at all — which is how the first two assertions here passed vacuously on the
# first attempt. The row's session is not live and this shell is not iTerm, so
# start prints the command to run by hand and then re-arms, which is the path
# under test.
# SEEDED BEFORE EVERY USE, not once. A successful `cl start` calls
# consume_state, which removes the file — so a block that wrote it once and ran
# start several times worked only while some EARLIER start was failing. Giving
# the suite its own tmux server made that earlier start succeed, the state was
# consumed, and six assertions here began failing on "no saved state". An
# ordering dependency that was invisible until an unrelated fix removed it.
seed_state() {
  mkdir -p "$(dirname "$STATE")" 2>/dev/null || true
  printf '[{"name":"RearmProbe","sid":"%s","cwd":"%s","agent":"claude"}]\n' \
    "11111111-2222-3333-4444-555555555555" "$FIX" > "$STATE"
}
seed_state
# Guard: if start ever stops reaching the re-arm, every assertion below would
# pass by describing an early exit instead.
seed_state; _reach="$(CL_COORD_REARM="$FIX/nope.sh" bash "$CL" start 2>&1)"
case "$_reach" in
  *"saved state is empty"*) setup_failed "cl start exits before the re-arm — the fixture state is not usable" ;;
esac

printf '  …an absent helper is silent, because cl ships without the watcher\n'
rm -f "$RA"
seed_state; out="$(CL_COORD_REARM="$FIX/not-installed.sh" bash "$CL" start 2>&1 || true)"
not_contains "no mention of re-arming when the helper is not installed" "$out" "re-arm"

printf '  …a machine that declares no lanes is silent too\n'
# A warning that fires for everyone is a warning nobody reads.
ra_fixture 1 "coord-rearm: no lanes declared on this machine."
out="$(run_start || true)"
not_contains "no lanes declared says nothing"      "$out" "reported a problem"
not_contains "…and does not mention re-arming"     "$out" "re-armed"

printf '  …and no test here may open a real iTerm tab\n'
# The observable proof: not being iTerm-hosted, start PRINTS the commands
# instead of opening tabs. If this assertion ever fails, the suite has regained
# the ability to open windows on the operator's desktop.
# A NEGATIVE on the line printed only when tabs are actually opened. The first
# version asserted the "open a tab and run" fallback, which assumed the
# tab-printing branch — but this fixture's row reads as already live, so start
# takes the quiet path and never prints either. Asserting the absence of
# "opened N iTerm tab(s)" holds on every path and needs no AppleScript, so it
# works wherever the suite runs.
seed_state; _notabs="$(CL_COORD_REARM="$FIX/nope.sh" bash "$CL" start 2>&1 || true)"
not_contains "start never reports opening iTerm tabs" "$_notabs" "iTerm tab(s)"
check "…and the suite has cleared TERM_PROGRAM, which is what gates that" "" "$TERM_PROGRAM"

printf '  …a successful re-arm reports only the verified lines\n'
ra_fixture 0 "  /some/lane
    thread abc (codex_review)
    [coordination-watcher] plumbing identifiers that are NOT this session
    verified: watcher pid 4242 is live, acknowledged, and beating"
out="$(run_start || true)"
contains "it says the lanes were re-armed"   "$out" "coordination lanes re-armed"
contains "…and shows what was verified"      "$out" "pid 4242 is live"
not_contains "…without echoing the plumbing identifiers it warns about" \
  "$out" "plumbing identifiers"

printf '  …a failed re-arm is reported, and the start still succeeds\n'
# THE CONTRACT. `cl start` is how you get your work back; refusing because a
# background helper did not arm is worse than saying so and carrying on.
ra_fixture 1 "  /some/lane
    NOT ARMED — the recorded watcher pid 999 is not running"
rc=0; out="$(run_start)" || rc=$?
contains "the problem is surfaced"              "$out" "reported a problem"
contains "…naming the lane's actual complaint"  "$out" "NOT ARMED"
contains "…while saying the sessions are fine"  "$out" "sessions are fine"
check "…and the start still exits zero"         "0" "$rc"

printf '  …and a helper that hangs cannot hang a start\n'
printf '#!/bin/sh\nsleep 60\n' > "$RA"; chmod +x "$RA"
start=$(date +%s); rc=0; out="$(run_start x 2)" || rc=$?
elapsed=$(( $(date +%s) - start ))
check "it gives up rather than hanging"  "1" "$([ "$elapsed" -lt 25 ] && echo 1 || echo 0)"
contains "…and says so"                  "$out" "timed out"
check "…and the start still exits zero"  "0" "$rc"
rm -f "$RA"

echo "and this suite left nothing in the operator's real tmux server"
# THE ASSERTION THAT WOULD HAVE CAUGHT IT. A test that starts a session on the
# machine's own tmux server is invisible until somebody looks — the RearmProbe
# session ran for hours. A set comparison is the detector, and it is cheap.
_real_tmux_after="$(TMUX_TMPDIR= tmux list-sessions -F '#{session_name}' 2>/dev/null | sort | tr '\n' ',')"
check "the real tmux server has the same sessions it started with" \
  "$_real_tmux_before" "$_real_tmux_after"
# And the suite really did use a server of its own, or the line above passes by
# describing a suite that never touched tmux at all.
check "…while the suite did have its own server to use" "1" \
  "$([ -d "$TMUX_TMPDIR" ] && echo 1 || echo 0)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
