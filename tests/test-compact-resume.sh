#!/usr/bin/env bash
# compact-resume restart mode — run: tests/test-compact-resume.sh
#
# The mode compacts a session before stopping it and resumes it afterwards, so
# it comes back small with its own memory (docs/restart-modes.md). Every step
# of that is confirmed from the TRANSCRIPT, because cl cannot read a Claude
# pane, and every one of those confirmations has a cheap version that is wrong:
#
#   * "the turn finished" — the request file holds the token, so reading it
#     puts the token in a tool_result; a plain search confirms a turn that has
#     only just begun.
#   * "it compacted" — a turn at ~1M tokens can trigger an AUTO compaction;
#     counted, it passes instantly, or leads to compacting a summary again.
#   * "it is at rest" — the busy signal lingers for minutes, so the kill prompt
#     would fire on every compacted session.
#
# So the simulated agent below writes the transcript the way Claude does, and
# each case drives one of those wrong answers to show cl does not take it.
set -u
# Run from inside tmux, $TMUX outranks TMUX_TMPDIR: every tmux call here,
# kill-server included, would reach the server the suite was started in.
unset TMUX
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CL="$HERE/../bin/claude-session"
FIX="$(mktemp -d "${TMPDIR:-/tmp}/cl-compact.XXXXXX")"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "$2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "wanted [$3] in: $2" ;; esac; }
not_contains() { case "$2" in *"$3"*) bad "$1" "did NOT want [$3] in: $2" ;; *) ok "$1" ;; esac; }
setup_failed() { printf 'FIXTURE SETUP FAILED: %s\n' "$1" >&2; exit 2; }
command -v jq   >/dev/null 2>&1 || setup_failed "jq is required by the code under test"
command -v tmux >/dev/null 2>&1 || setup_failed "tmux is needed to drive a simulated agent"
command -v python3 >/dev/null 2>&1 || setup_failed "python3 runs the simulated agent"

export HOME="$FIX/home"
BASEPATH="/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
PROJ="$HOME/.claude/projects/p1"
STATEDIR="$HOME/.config/claude-session"
mkdir -p "$PROJ" "$STATEDIR" "$FIX/work" || setup_failed "fixture HOME"
TMUX_TMPDIR="$FIX/tmux-tmp"; mkdir -p "$TMUX_TMPDIR"
rtmux() { TMUX_TMPDIR="$TMUX_TMPDIR" tmux "$@"; }
trap 'rtmux kill-server >/dev/null 2>&1; rm -rf "$FIX"' EXIT

# ── A SIMULATED CLAUDE ──────────────────────────────────────────────────────
#
# It reads typed lines off its own terminal, the way the real agent does, and
# appends to its transcript the records Claude writes:
#
#   every arrival          a user record carrying the typed line
#   a pointer it follows   assistant tool_use, then a user tool_result holding
#                          the FILE's text (so the token really does sit in a
#                          tool_result), then the assistant's reply
#   a finished turn        the metadata Claude writes after one
#                          (stop_hook_summary, turn_duration, last-prompt, …)
#   /compact               a queue-operation, a compact_boundary, the
#                          Compacted stdout record exactly as Claude Code
#                          writes it (string content, ANSI SGR around the
#                          word), the SessionStart attachment records, then a
#                          metadata batch — so "the last record" is never the
#                          conversation record a check is looking for
#
# AGENT_BUSY=1 gives the agent a child process named caffeinate, which is what
# claude_busy reads as "mid-task": the case where only the transcript can say
# the session is really at rest.
#
# Nothing is passed to it out of band: the token and the handoff path are read
# from the request files the typed pointers name. AGENT_MODE picks the
# behaviour each case needs.
AGENT="$FIX/agent.py"
cat > "$AGENT" <<'PYEOF'
import json, os, re, sys, termios, threading, time, uuid
fd = sys.stdin.fileno()
# AGENT_DROP: the first typed line arrives with its START missing, the fault
# the delivery check exists for.
drop = int(os.environ.get("AGENT_DROP", "0"))
arrivals = 0
trailer = None
mode = os.environ.get("AGENT_MODE", "ok")
tr = os.environ["AGENT_TRANSCRIPT"]
recv = os.environ["AGENT_RECV"]
delay = float(os.environ.get("AGENT_DELAY", "0.5"))
def rec(obj):
    obj.setdefault("uuid", str(uuid.uuid4()))
    with open(tr, "a") as fh:
        fh.write(json.dumps(obj) + "\n")
def note(s):
    with open(recv, "a") as fh:
        fh.write(s + "\n")
def assistant(blocks):
    rec({"type": "assistant", "message": {"role": "assistant", "content": blocks}})
# Exactly the bytes Claude Code records: ESC[2m … ESC[22m around the word.
COMPACTED = "<local-command-stdout>\x1b[2mCompacted (ctrl+o to see full summary)\x1b[22m</local-command-stdout>"
def compacted_output():
    rec({"type": "user", "message": {"role": "user", "content": COMPACTED}})
def after_turn():
    for r in ({"type": "system", "subtype": "stop_hook_summary"},
              {"type": "system", "subtype": "turn_duration", "durationMs": 1200},
              {"type": "last-prompt"}, {"type": "file-history-snapshot", "snapshot": {}}):
        rec(r)
def after_compact():
    rec({"type": "attachment", "attachment": {"type": "hook_success", "hookName": "SessionStart:compact"}})
    rec({"type": "attachment", "attachment": {"type": "hook_additional_context", "hookName": "SessionStart"}})
    for r in ({"type": "file-history-snapshot", "snapshot": {}}, {"type": "last-prompt"},
              {"type": "custom-title"}, {"type": "agent-name"}, {"type": "mode"}, {"type": "permission-mode"}):
        rec(r)
if os.environ.get("AGENT_BUSY") == "1":
    import subprocess
    # argv[0] "caffeinate": what claude_busy looks for among the pane's children.
    subprocess.Popen(["caffeinate", os.environ.get("AGENT_BUSY_TAG", "6061")], executable="/bin/sleep",
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def boundary(trigger, pre, post):
    rec({"type": "system", "subtype": "compact_boundary",
         "compactMetadata": {"trigger": trigger, "preTokens": pre, "postTokens": post}})
def read_line():
    data = b""
    while True:
        c = sys.stdin.buffer.read(1)
        if not c:
            return None
        if c in (b"\r", b"\n"):
            return data.decode("utf-8", "replace")
        data += c
def follow(path):
    # Reading the request: the token lands in a tool_result — a USER record.
    assistant([{"type": "tool_use", "id": "t1", "name": "Read", "input": {"file_path": path}}])
    with open(path) as fh:
        text = fh.read()
    rec({"type": "user", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "t1", "content": text}]}})
    return text
old = termios.tcgetattr(fd)
new = termios.tcgetattr(fd)
new[3] = new[3] & ~termios.ECHO & ~termios.ICANON
termios.tcsetattr(fd, termios.TCSADRAIN, new)
try:
    while True:
        line = read_line()
        if line is None:
            sys.exit(0)
        if line == "":
            continue
        arrivals += 1
        if arrivals == 1 and drop:
            line = line[drop:]
        note(line)
        rec({"type": "user", "message": {"role": "user", "content": line}})
        pre = re.search(r'pre-compact request in "([^"]+)"$', line)
        ho = re.search(r'handoff request in "([^"]+)"$', line)
        if pre:
            if mode == "silent":
                continue
            text = follow(pre.group(1))
            tok = re.search(r'(cl-done:[A-Za-z0-9-]+)', text).group(1)
            time.sleep(delay)
            if mode in ("auto-before", "auto-silent", "auto-text-tool"):
                # A ~1M-token turn tipping over into an AUTO compaction mid-turn.
                boundary("auto", 990000, 21000)
                rec({"type": "user", "isCompactSummary": True,
                     "message": {"role": "user", "content": "summary of the conversation so far"}})
            if mode == "auto-silent":
                # Compacted on its own, and the turn never ends with the token.
                continue
            if mode == "token-midline":
                # The token, but not as the last line: the turn is still talking.
                assistant([{"type": "text", "text": "I will end with " + tok + "\nStill working, not finished."}])
            elif mode == "tool-then-text":
                # A tool call with no result yet, then the token, in ONE record.
                assistant([{"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "sleep 60"}},
                           {"type": "text", "text": tok}])
            elif mode == "auto-text-tool":
                # The token in text, then a tool call, in ONE record, after an
                # AUTO compaction: neither finished nor at rest.
                assistant([{"type": "text", "text": tok},
                           {"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "sleep 60"}}])
            elif mode == "toolresult-only":
                assistant([{"type": "text", "text": "Read it; doing the workflow now."}])
            elif mode == "text-then-tool":
                # The token in text, but the turn goes on with a tool call.
                assistant([{"type": "text", "text": tok},
                           {"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "true"}}])
            else:
                assistant([{"type": "text", "text": "Workflow done.\n" + tok}])
            after_turn()
            if mode == "trailing":
                # The token is written, but the file keeps growing for a while
                # (metadata after the turn). /compact must wait until it is still.
                def trail():
                    for _ in range(10):
                        time.sleep(0.3)
                        rec({"type": "system", "subtype": "trailing-note"})
                trailer = threading.Thread(target=trail)
                trailer.start()
        elif ho:
            if mode == "silent":
                continue
            text = follow(ho.group(1))
            path = re.search(r'handoff to "([^"]+)"', text).group(1)
            nonce = re.search(r'(clho:[0-9]+:[0-9]+:[0-9]+:[0-9]+)', text).group(1)
            time.sleep(delay)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path + ".tmp", "w") as fh:
                fh.write("simulated handoff\n\n<!-- cl:%s -->\n" % nonce)
            os.rename(path + ".tmp", path)
            assistant([{"type": "text", "text": "Handoff written."}])
        elif line == "/compact":
            if trailer is not None and trailer.is_alive():
                note("COMPACT-WHILE-WRITING")
            rec({"type": "queue-operation", "operation": "enqueue", "content": "/compact"})
            time.sleep(delay)
            if mode == "auto-after":
                # An auto compaction landing after /compact is typed is NOT the
                # manual one cl asked for, and there is no "Compacted" output.
                boundary("auto", 980000, 20000)
                continue
            if mode == "no-boundary":
                continue
            if mode == "output-only":
                # A version whose boundary this check would not recognise, but
                # which still reports the command's output.
                compacted_output()
                after_compact()
                continue
            boundary("manual", 968000, 22000)
            compacted_output()
            if mode == "busy-reader":
                # Compacted, and straight on to new work: reading a file whose
                # text mentions SessionStart and compact. The last conversation
                # record is that tool_result — the session is NOT at rest.
                assistant([{"type": "tool_use", "id": "t3", "name": "Read", "input": {"file_path": "settings.json"}}])
                rec({"type": "user", "message": {"role": "user", "content": [
                    {"type": "tool_result", "tool_use_id": "t3",
                     "content": '{"hooks":{"SessionStart":[{"matcher":"compact","command":"x"}]}}'}]}})
                after_compact()
                continue
            after_compact()
            if mode in ("wakes", "wakes-user"):
                # At rest after compacting, then a queued lane note is delivered
                # and starts a new turn: the stop must see it before the kill.
                time.sleep(float(os.environ.get("AGENT_WAKE", "2.5")))
                if mode == "wakes":
                    rec({"type": "queue-operation", "operation": "enqueue", "content": "lane note"})
                rec({"type": "user", "message": {"role": "user", "content": "lane note"}})
            if mode == "queued":
                # A note queued the moment the compaction ended, inside the idle
                # proof's size mark and never yet a conversation record.
                rec({"type": "queue-operation", "operation": "enqueue", "content": "lane note"})
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, old)
PYEOF

mk_agent() { # <name> <sid> <mode> [delay] [chars lost from the first arrival]
  # `exec`, so the pane's root process IS the agent: claude_busy looks at that
  # process's children for caffeinate. AGENT_BUSY comes from the caller's env.
  printf '{"cwd":"%s"}\n{"customTitle":"%s"}\n' "$FIX/work" "$1" > "$PROJ/$2.jsonl"
  rtmux new-session -d -s "$1" -c "$FIX" \
    "AGENT_BUSY='${AGENT_BUSY:-0}' AGENT_BUSY_TAG='$BUSY_TAG' AGENT_MODE='$3' AGENT_DELAY='${4:-0.5}' AGENT_DROP='${5:-0}' AGENT_TRANSCRIPT='$PROJ/$2.jsonl' AGENT_RECV='$FIX/recv-$1.txt' exec python3 '$AGENT'" 2>/dev/null \
    || setup_failed "could not start the agent for $1"
  # Stamped the way cl stamps the sessions it creates, since only that (or the
  # session's process found in its panes) lets the stop kill it. MK_STAMP=none
  # leaves it unstamped; any other value stamps it as that agent.
  case "${MK_STAMP:-claude}" in
    none) ;;
    *) rtmux set-option -t "=$1:" @cl_agent "${MK_STAMP:-claude}" >/dev/null 2>&1
       rtmux set-option -t "=$1:" @cl_sid "$2" >/dev/null 2>&1 ;;
  esac
  # A stamp alone never lets the stop kill: the session's process must be found
  # in a pane. A python stand-in is not a claude executable, so it is tied the
  # way Claude Code ties itself, through its own registry. MK_TIE=0 skips it.
  [ "${MK_TIE:-1}" = "1" ] && register_pane "$1" "$2"
  return 0
}
register_pane() { # <tmux-session> <sid>: Claude's registry entry for its pane process
  local pp lst
  pp=$(rtmux list-panes -t "=$1" -F '#{pane_pid}' 2>/dev/null | head -1)
  [ -n "$pp" ] || return 0
  lst=$(TZ=UTC ps -p "$pp" -o lstart= 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//')
  mkdir -p "$HOME/.claude/sessions"
  jq -n --arg s "$2" --argjson p "$pp" --arg ps "$lst" '{pid: $p, sessionId: $s, procStart: $ps}' \
    > "$HOME/.claude/sessions/$pp.json"
}
# Per run, so a suite running beside this one cannot kill its busy stand-ins
# (or have them killed): every reset pkills the tag.
BUSY_TAG=$((7000 + $$ % 2000))
reset() { rtmux kill-server >/dev/null 2>&1; pkill -f "^caffeinate $BUSY_TAG\$" 2>/dev/null; rm -rf "$HOME/.claude/sessions"; rm -f "$PROJ"/*.jsonl "$FIX"/recv-*.txt "$STATEDIR/state.json" "$STATEDIR/rotation-log.tsv"; }
stamp() { rtmux set-option -t "=$1:" @cl_agent "$2" >/dev/null && rtmux set-option -t "=$1:" @cl_sid "$3" >/dev/null \
  || setup_failed "could not stamp $1"; }
. "$HERE/lib-fake-claude.sh"
stop_run() { # <out-file> [extra env...] -- [stop flags...]
  local out="$1"; shift
  local -a envs=() flags=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  flags=("$@")
  # In a new session with NO controlling terminal: the kill prompt reads
  # /dev/tty, so here it cannot be answered and is declined — the unattended
  # outcome, and never a suite that hangs waiting for a keypress.
  python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
    env -i HOME="$HOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" CL_HANDOFF_DIR="$FIX/store" \
    CL_HANDOFF_TIMEOUT=10 CL_HANDOFF_ATTEMPTS=1 CL_HANDOFF_VERIFY=2 CL_COMPACT_TIMEOUT=20 CL_COMPACT_IDLE_POLL=1 \
    ${envs[@]+"${envs[@]}"} bash "$CL" stop --keep-tabs ${flags[@]+"${flags[@]}"} > "$out" 2>&1 < /dev/null
  echo $? > "$out.rc"
}
log_field() { awk -F'\t' -v c="$1" 'NR==1{for(i=1;i<=NF;i++) if($i==c) k=i; next} NR==2{print $k}' "$STATEDIR/rotation-log.tsv"; }
row_field() { jq -r --arg n "$1" --arg f "$2" '.[] | select(.name == $n) | .[$f] // empty' "$STATEDIR/state.json" 2>/dev/null; }
typed_compact() { grep -c '^/compact$' "$FIX/recv-$1.txt" 2>/dev/null | tr -d ' '; }
nlines() { if [ -f "$1" ]; then grep -c . "$1" | tr -d ' '; else echo 0; fi; }
boundaries() { grep -c '"compact_boundary"' "$PROJ/$1.jsonl" 2>/dev/null | tr -d ' '; }

# ── the happy path, several sessions in one window ──────────────────────────
echo "several sessions compact in parallel, in ONE window"
reset
mk_agent CompA sid-ca ok 2
mk_agent CompB sid-cb ok 2
mk_agent CompC sid-cc ok 2
start=$(date +%s)
stop_run "$FIX/happy.out"
happy_elapsed=$(( $(date +%s) - start ))
happy="$(cat "$FIX/happy.out")"
check "all three were asked to finish up" "3" "$(grep -c 'asked ".*" to finish up before /compact' "$FIX/happy.out")"
last_ask=$(grep -n 'to finish up before /compact' "$FIX/happy.out" | tail -1 | cut -d: -f1)
first_compact=$(grep -n 'typed /compact' "$FIX/happy.out" | head -1 | cut -d: -f1)
check "…every ask goes out before any /compact is typed" "1" \
  "$([ -n "$last_ask" ] && [ -n "$first_compact" ] && [ "$last_ask" -lt "$first_compact" ] && echo 1 || echo 0)"
check "each was typed /compact exactly once" "1 1 1" "$(typed_compact CompA) $(typed_compact CompB) $(typed_compact CompC)"
check "…and each compaction was confirmed" "3" "$(grep -c 'compacted (968000 → 22000 tokens)' "$FIX/happy.out")"
# Each agent takes ~2s for its turn and ~2s to compact: one at a time
# that alone adds 8s to the ~13s this takes, more on a loaded machine.
check "three sessions cost about one window, not three (${happy_elapsed}s)" "1" \
  "$([ "$happy_elapsed" -lt 18 ] && echo 1 || echo 0)"
contains "the pointer names the .precompact file" "$(cat "$FIX/recv-CompA.txt")" "pre-compact request in \"$FIX/store/CompA.precompact\""
# The request file is removed once answered, so its text is read back from the
# tool_result the agent recorded when it followed the pointer.
contains "…whose request asks for the exact token as the last line" \
  "$(cat "$PROJ/sid-ca.jsonl")" "last line is exactly cl-done:"
check "…and the request file is cleared once answered" "0" "$([ -e "$FIX/store/CompA.precompact" ] && echo 1 || echo 0)"
not_contains "no handoff was asked for" "$happy" "handoff request"
check "the sessions are stopped" "0" "$(rtmux list-sessions 2>/dev/null | grep -c '^Comp')"
check "the saved row carries the mode, by name and agent" "compact-resume" "$(row_field CompA mode)"
check "…and the uuid of the boundary that confirmed it" \
  "$(grep '"compact_boundary"' "$PROJ/sid-ca.jsonl" | tail -1 | jq -r .uuid)" "$(row_field CompA compact_boundary)"
check "…and it is resume-only, so no stale handoff can rotate it" "true" "$(row_field CompA resume_only)"
check "the log takes the current header" "sids" "$(head -1 "$STATEDIR/rotation-log.tsv" | awk -F'\t' '{print $NF}')"
check "…records the mode asked" "compact-resume" "$(log_field mode)"
check "…the path each session took" "compact-resume,compact-resume,compact-resume" "$(log_field paths)"
check "…why" "ok,ok,ok" "$(log_field reasons)"
check "…and the preTokens/postTokens from the boundary record" "968000,968000,968000 22000,22000,22000" \
  "$(log_field pre_tokens) $(log_field post_tokens)"

echo "a busy-looking session at rest after its compaction is stopped with no prompt"
# End to end, on the transcript tail Claude Code really writes: the Compacted
# stdout with its escape codes, then attachments and metadata. The agent also
# LOOKS busy (a caffeinate child), so only the transcript can clear it — and
# unattended a prompt is declined, which would leave it running.
reset
AGENT_BUSY=1 mk_agent Rest sid-rs ok
sleep 0.5
# The premise: a caffeinate child of the pane's own process, which is what
# claude_busy reads as mid-task (the Reader case below shows the prompt fire).
rest_pane=$(rtmux list-panes -t =Rest -F '#{pane_pid}' 2>/dev/null | head -1)
check "the premise: the pane's process has a caffeinate child" "1" \
  "$(pgrep -P "$rest_pane" -f "^caffeinate $BUSY_TAG\$" >/dev/null 2>&1 && echo 1 || echo 0)"
stop_run "$FIX/rest.out"
rest="$(cat "$FIX/rest.out")"
contains "the ESC-styled Compacted output confirms the compaction" "$rest" '✓ "Rest" compacted'
not_contains "no mid-task prompt is shown" "$rest" "looks mid-task"
check "the session is stopped" "0" "$(rtmux list-sessions 2>/dev/null | grep -c '^Rest')"
check "…and the stop succeeds" "0" "$(cat "$FIX/rest.out.rc")"
check "the premise: metadata records follow the Compacted output" "permission-mode" \
  "$(tail -1 "$PROJ/sid-rs.jsonl" | jq -r .type)"

echo "…but one that went on to read a file mentioning SessionStart and compact is not at rest"
reset
AGENT_BUSY=1 mk_agent Reader sid-rd busy-reader
sleep 0.5
stop_run "$FIX/reader.out"
reader="$(cat "$FIX/reader.out")"
contains "the compaction is still confirmed" "$reader" '✓ "Reader" compacted'
check "the premise: a tool_result names SessionStart and compact" "1" \
  "$(grep -c '"tool_result".*SessionStart.*compact' "$PROJ/sid-rd.jsonl" | awk '{print ($1>0)}')"
contains "it is asked about, because it was never seen at rest" "$reader" '"Reader": it was not seen at rest after it compacted'
check "…declined unattended, so the session is left running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^Reader')"
check "…and the stop says so by exiting non-zero" "1" "$(cat "$FIX/reader.out.rc")"
reset

echo "…and a QUIET one doing that work is asked about too, not handed to the busy check"
# Nothing about it looks busy, so only the missing idle proof can save it.
mk_agent QuietReader sid-qr busy-reader
sleep 0.5
stop_run "$FIX/qreader.out"
qreader="$(cat "$FIX/qreader.out")"
contains "the compaction is confirmed" "$qreader" '✓ "QuietReader" compacted'
check "the premise: tool work follows the compaction" "1" \
  "$(grep -c '"tool_result"' "$PROJ/sid-qr.jsonl" | awk '{print ($1>0)}')"
contains "it is asked about, with the reason" "$qreader" '"QuietReader": it was not seen at rest after it compacted'
check "…declined unattended, so it is left running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^QuietReader')"
check "…and the stop exits non-zero" "1" "$(cat "$FIX/qreader.out.rc")"
reset

echo "the stop kills a tmux session only when it is bound to this session"
# A session stamped for another agent is someone else's: left, unasked.
MK_STAMP=codex mk_agent Foreign sid-fg ok
sleep 0.5
stop_run "$FIX/foreign.out"
contains "a session stamped for another agent is left alone" "$(cat "$FIX/foreign.out")" \
  'leaving Foreign — the tmux session at Foreign is stamped as a codex session'
check "…and it is still running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^Foreign')"
reset
# Unstamped, with nothing tying its process to the session: asked, not killed.
MK_TIE=0 MK_STAMP=none mk_agent Loose sid-ls ok
sleep 0.5
stop_run "$FIX/loose.out"
contains "an unstamped, untied session is asked about" "$(cat "$FIX/loose.out")" \
  '"Loose": cl cannot tie the tmux session at Loose to this session'
check "…declined unattended, so it is left running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^Loose')"
check "…and the stop exits non-zero" "1" "$(cat "$FIX/loose.out.rc")"
reset
# Stamped with this exact SID, but nothing of the session is running in it
# (Claude exited, its window stayed): a stamp alone does not bind.
MK_TIE=0 mk_agent Stale sid-st ok
sleep 0.5
stop_run "$FIX/stale.out"
contains "an exact stamp with no live process is asked about" "$(cat "$FIX/stale.out")" \
  '"Stale": cl cannot tie the tmux session at Stale to this session'
check "…declined unattended, so it is left running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^Stale')"
reset
# Unstamped (every session from before stamps were readable), but Claude's own
# registry places this session's process in the pane: that is the binding.
TIED_SID=0f6b1c2e-4d5a-4b7c-9e8f-1a2b3c4d5e6f
MK_STAMP=none mk_agent Tied "$TIED_SID" ok
sleep 0.5
tied_pane=$(rtmux list-panes -t =Tied -F '#{pane_pid}' 2>/dev/null | head -1)
mkdir -p "$HOME/.claude/sessions"
jq -n --arg s "$TIED_SID" --argjson p "$tied_pane" --arg ps "$(TZ=UTC ps -p "$tied_pane" -o lstart= | tr -s ' ' | sed 's/^ //; s/ $//')" \
  '{pid: $p, sessionId: $s, procStart: $ps}' > "$HOME/.claude/sessions/$tied_pane.json"
stop_run "$FIX/tied.out"
not_contains "an unstamped session tied by Claude's registry is not asked about" "$(cat "$FIX/tied.out")" 'cannot tie'
check "…and it is stopped" "0" "$(rtmux list-sessions 2>/dev/null | grep -c '^Tied')"
rm -rf "$HOME/.claude/sessions"
reset

echo "…and one written to after its idle proof is asked about, busy-looking or not"
# The proof is taken in the compact phase; the kill comes later. A lane note
# delivered in between starts a turn the skipped prompt would kill unasked —
# and a quiet turn has no wake-lock or CPU, so the busy check must not decide.
for case_ in "Woken:1:wakes" "QuietWoken:0:wakes" "UserOnly:0:wakes-user" "Queued:0:queued"; do
  cname=${case_%%:*}; rest=${case_#*:}; cbusy=${rest%%:*}; cmode=${rest#*:}
  reset
  AGENT_BUSY=$cbusy AGENT_WAKE=2.5 mk_agent "$cname" "sid-$cname" "$cmode"
  sleep 0.5
  stop_run "$FIX/$cname.out" CL_COMPACT_IDLE_POLL=0.3 CL_COMPACT_SETTLE=5
  cout="$(cat "$FIX/$cname.out")"
  contains "$cname: the compaction is confirmed" "$cout" "✓ \"$cname\" compacted"
  contains "$cname: it is asked about, with the reason" "$cout" "\"$cname\": it was written to after it compacted"
  check "$cname: …declined unattended, so it is left running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c "^$cname")"
  check "$cname: …and the stop exits non-zero" "1" "$(cat "$FIX/$cname.out.rc")"
  check "$cname: …and the log counts it as kept" "1" "$(log_field kept)"
done
check "the premise: Queued's enqueue is inside its proof, not after it" "queue-operation" \
  "$(jq -r 'select(.type == "user" or .type == "assistant" or .type == "queue-operation") | .type' "$PROJ/sid-Queued.jsonl" | tail -1)"
reset

echo "retire_session skips its prompt only on the idle-proven argument"
# The plumbing, on retire_session itself: the busy check is stubbed to say
# "mid-task". Only the argument may skip the prompt.
# The prompt reads /dev/tty. Without a terminal that open fails before `read`
# runs at all, so a stubbed answer would never be given and every case would be
# an unanswered prompt. The extracted copy reads $RS_TTY instead: a file with
# the answer in it, or a path that does not exist, for no terminal.
LIB="$FIX/retire.sh"
awk '/^retire_session\(\) \{/{f=1} f{print} f && /^}$/{exit}' "$CL" > "$LIB.orig"
grep -q '^retire_session()' "$LIB.orig" || setup_failed "could not extract retire_session"
sed 's|<[[:space:]]*/dev/tty|<"$RS_TTY"|' "$LIB.orig" > "$LIB"
[ "$(grep -c '<"$RS_TTY"' "$LIB")" -gt 0 ] && ! grep -v '^[[:space:]]*#' "$LIB" | grep -q '/dev/tty' \
  || setup_failed "could not point retire_session's prompts at an answer file"
printf 'n\n' > "$FIX/answer-n"; printf 'y\n' > "$FIX/answer-y"; printf 'Y\n' > "$FIX/answer-Y1"; printf '\n' > "$FIX/answer-enter"
rs_run() { # <idle-proven> -> retire_session, its killed tmux targets in rs.killed
  : > "$FIX/rs.killed"
  ( . "$LIB"
    RS_TTY="$FIX/answer-${RS_ANS:-n}"
    agent_hint() { printf claude; }
    tmux() { case "$1" in has-session) return "${RS_BARE:-0}" ;; kill-session) printf '%s\n' "$3" >> "$FIX/rs.killed"; return 0 ;; esac; return 1; }
    session_busy() { return "${RS_QUIET:-0}"; }
    # RS_BARE=1: no tmux session, so the process itself is the target. Every
    # lookup and the signal are stubbed; no pid here is ever really looked at.
    session_pid() { echo 4343; }
    start_token() { echo tok; }
    pgrep() { return 1; }
    ps() { echo 1; }
    claude_busy() { return "${RS_QUIET:-0}"; }
    retire_process() { printf 'pid %s\n' "$1" >> "$FIX/rs.killed"; return 0; }
    surviving_children() { :; }
    clear_launch() { :; }
    kill() { :; }   # 4343 could be somebody's real process
    close_iterm_tab() { :; }
    tmux_claude_binding() { printf '%s\n' "${RS_BIND:-bound}"; }
    _rs_recheck() { :; }
    retire_session N sid N 0 claude "$1" )
}
rs() { rs_run "$1" >/dev/null 2>&1; echo $?; }       # -> the status
rs_err() { rs_run "$1" 2>&1 >/dev/null; }             # -> what it says, prompt included
rs_killed() { rs_run "$1" >/dev/null 2>&1; cat "$FIX/rs.killed"; }   # -> what it killed
check "without proof of rest, a busy-looking session is asked about (and kept)" "1" "$(rs 0)"
check "…answered no, nothing is killed" "" "$(rs_killed 0)"
check "…just Enter is a no" "1" "$(RS_ANS=enter rs 0)"
check "…with no terminal to answer from, it is a no" "1" "$(RS_ANS=missing rs 0)"
contains "…and says it was left running" "$(RS_ANS=missing rs_err 0)" "left N running"
check "…and answered yes, it is stopped" "0 =N" "$(RS_ANS=y rs 0) $(RS_ANS=y rs_killed 0)"
check "…a capital Y is a yes too" "0" "$(RS_ANS=Y1 rs 0)"
check "…and one at rest is stopped without asking" "0" "$(RS_QUIET=1 rs 0)"
check "with it, the prompt is skipped and the session stopped" "0" "$(rs 1)"
check "an unbound session is asked about even with the proof (and kept)" "1" "$(RS_BIND=unbound rs 1)"
check "…and stopped once answered yes" "0" "$(RS_BIND=unbound RS_ANS=y rs 1)"
# Quiet as well, or the ordinary mid-task prompt would stand in for this one.
check "…quiet or not" "1 " "$(RS_QUIET=1 RS_BIND=unbound rs 1) $(RS_QUIET=1 RS_BIND=unbound rs_killed 1)"
contains "…saying why" "$(RS_QUIET=1 RS_BIND=unbound rs_err 1)" "cl cannot tie the tmux session at N to this session"
check "a foreign-stamped one is not cl's to stop, whatever the proof" "4" "$(RS_BIND=foreign:codex rs 1)"
check "…nor whatever the answer" "4 " "$(RS_BIND=foreign:codex RS_ANS=y rs 1) $(RS_BIND=foreign:codex RS_ANS=y rs_killed 1)"
check "one another Claude shares is asked about even with the proof (and kept)" "1" "$(RS_BIND=shared:4242 rs 1)"
contains "…naming the other session's pid" "$(RS_BIND=shared:4242 rs_err 1)" "also runs another Claude session (pid 4242)"
check "…quiet or not" "1 " "$(RS_QUIET=1 RS_BIND=shared:4242 rs 1) $(RS_QUIET=1 RS_BIND=shared:4242 rs_killed 1)"
check "a bare process that looks busy is asked about (and kept)" "1 " "$(RS_BARE=1 rs 0) $(RS_BARE=1 rs_killed 0)"
check "…just Enter is a no" "1" "$(RS_BARE=1 RS_ANS=enter rs 0)"
check "…with no terminal to answer from, it is a no" "1" "$(RS_BARE=1 RS_ANS=missing rs 0)"
contains "…and says it was left running" "$(RS_BARE=1 RS_ANS=missing rs_err 0)" "left N running"
check "…and answered yes, it is stopped" "0 pid 4343" "$(RS_BARE=1 RS_ANS=y rs 0) $(RS_BARE=1 RS_ANS=y rs_killed 0)"
check "…a capital Y is a yes too" "0" "$(RS_BARE=1 RS_ANS=Y1 rs 0)"
check "…and with the proof, stopped without asking" "0" "$(RS_BARE=1 rs 1)"
check "…but written to since, it is asked about, quiet or not" "1 0" "$(RS_BARE=1 RS_QUIET=1 rs ask) $(RS_BARE=1 RS_QUIET=1 RS_ANS=y rs ask)"

echo "the token counts only once the transcript has stopped growing"
reset
mk_agent Trail sid-tl trailing
stop_run "$FIX/trail.out"
check "the premise: the agent did keep writing after its token" "1" \
  "$(grep -c trailing-note "$PROJ/sid-tl.jsonl" | awk '{print ($1>3)}')"
check "/compact was typed once" "1" "$(typed_compact Trail)"
not_contains "…and not while the file was still growing" "$(cat "$FIX/recv-Trail.txt")" "COMPACT-WHILE-WRITING"
contains "…and the compaction is confirmed" "$(cat "$FIX/trail.out")" '"Trail" compacted'

echo "the 'Compacted' output alone also confirms /compact"
reset
mk_agent OutOnly sid-oo output-only
stop_run "$FIX/outonly.out" CL_COMPACT_TIMEOUT=8
check "the premise: no boundary was written" "0" "$(boundaries sid-oo)"
contains "the compaction is confirmed from its output" "$(cat "$FIX/outonly.out")" '✓ "OutOnly" compacted'
check "…and the row says compact-resume" "compact-resume" "$(row_field OutOnly mode)"

echo "a pre-compact ask that arrives with its start missing is typed again"
reset
mk_agent CutPre sid-cp ok 0.5 30
stop_run "$FIX/cutpre.out"
contains "cl sees it did not arrive whole" "$(cat "$FIX/cutpre.out")" 'the pre-compact ask to "CutPre" did not arrive whole — typing it again'
contains "…and the session still compacts" "$(cat "$FIX/cutpre.out")" '✓ "CutPre" compacted'

echo "the mode is written by agent AND name"
# A Claude session and a Codex thread can share a name; the Claude session's
# mode must not land on the Codex row. Driven on mark_row_modes itself, since
# a stop over a same-named pair needs a live Codex thread to plan for.
MRM="$FIX/mrm.sh"
awk '/^mark_row_modes\(\) \{/{f=1} f{print} f && /^}$/{exit}' "$CL" > "$MRM"
grep -q '^mark_row_modes()' "$MRM" || setup_failed "could not extract mark_row_modes"
printf '[{"name":"Twin","sid":"s1","agent":"claude"},{"name":"Twin","sid":"s2","agent":"codex"},{"name":"Other","sid":"s3"}]\n' > "$FIX/mrm.json"
( . "$MRM"; STATE="$FIX/mrm.json"; mark_row_modes "claude"$'\t'"Twin"$'\t'"compact-resume"$'\t'"b-7"$'\n'"claude"$'\t'"Other"$'\t'"fresh"$'\t'"-"$'\n' )
check "the Claude row gets the mode and its boundary" "compact-resume b-7" \
  "$(jq -r '.[] | select(.agent=="claude" and .name=="Twin") | "\(.mode) \(.compact_boundary)"' "$FIX/mrm.json")"
check "…the Codex row of the same name gets nothing" "" \
  "$(jq -r '.[] | select(.agent=="codex") | .mode // empty' "$FIX/mrm.json")"
check "…and a row with no agent field counts as Claude" "fresh" \
  "$(jq -r '.[] | select(.name=="Other") | .mode' "$FIX/mrm.json")"

# ── a boundary BEFORE /compact ──────────────────────────────────────────────
echo "an AUTO compaction during the pre-compact turn skips /compact"
reset
mk_agent AutoPre sid-ap auto-before
stop_run "$FIX/autopre.out"
autopre="$(cat "$FIX/autopre.out")"
contains "cl notices the session compacted on its own" "$autopre" '"AutoPre" compacted on its own before /compact'
check "/compact is never typed" "0" "$(typed_compact AutoPre)"
check "…so it compacted exactly once" "1" "$(boundaries sid-ap)"
check "it is treated as compacted" "compact-resume" "$(row_field AutoPre mode)"
check "…with the reason logged" "boundary-before-compact" "$(log_field reasons)"
check "…and the figures from that boundary" "990000 21000" "$(log_field pre_tokens) $(log_field post_tokens)"

# ── an auto boundary AFTER /compact ─────────────────────────────────────────
echo "an auto boundary after /compact is typed does not confirm it"
reset
mk_agent AutoPost sid-apo auto-after
stop_run "$FIX/autopost.out" CL_COMPACT_TIMEOUT=6
autopost="$(cat "$FIX/autopost.out")"
check "/compact was typed once" "1" "$(typed_compact AutoPost)"
check "the premise: an auto boundary really did land after it" "1" "$(boundaries sid-apo)"
not_contains "…and it is NOT reported as this compaction" "$autopost" '✓ "AutoPost" compacted'
contains "the session resumes as-is when no manual boundary comes" "$autopost" '"AutoPost" did not confirm a compaction'
check "…recorded as resume, not compact-resume" "resume" "$(row_field AutoPost mode)"
check "…with the reason, and that it was left running" "no-boundary+left-running" "$(log_field reasons)"
not_contains "…and no handoff is asked for (it would queue behind the compaction)" "$autopost" "handoff request"
# /compact was typed and never confirmed, so it may be compacting quietly —
# no wake-lock, no CPU. The busy check cannot see that; the stop must ask.
contains "it is asked about, though nothing about it looks busy" "$autopost" '"AutoPost": it may still be compacting'
check "…declined unattended, so it is left running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^AutoPost')"
check "…and the stop exits non-zero" "1" "$(cat "$FIX/autopost.out.rc")"
check "…and the log counts it as kept" "1" "$(log_field kept)"
not_contains "…and it is not said to be running for want of a handoff" "$autopost" "for want of a handoff"

# ── the token in the wrong place ────────────────────────────────────────────
echo "the token inside a tool_result is not the end of the turn"
reset
mk_agent ToolRes sid-tr toolresult-only
stop_run "$FIX/toolres.out" CL_COMPACT_TIMEOUT=5
toolres="$(cat "$FIX/toolres.out")"
check "the premise: the token IS in the transcript, in a tool_result" "1" \
  "$(grep -c 'cl-done:' "$PROJ/sid-tr.jsonl" | awk '{print ($1>0)}')"
check "/compact is never typed" "0" "$(typed_compact ToolRes)"
contains "no reply in time is reported" "$toolres" 'no cl-done reply from "ToolRes"'
contains "…and it falls back to a handoff" "$toolres" 'asking it for a handoff instead'
contains "…which the session then writes" "$toolres" 'handoff written for "ToolRes"'
check "the stop records the handoff path, with why" "handoff no-token+ok" "$(log_field paths) $(log_field reasons)"
check "…and the mode it was asked for, which the fallback did not change" "compact-resume" "$(log_field modes)"

echo "…nor is a token followed by a tool call"
reset
mk_agent TextTool sid-tt text-then-tool
stop_run "$FIX/texttool.out" CL_COMPACT_TIMEOUT=5
check "/compact is never typed" "0" "$(typed_compact TextTool)"
contains "…it falls back to a handoff" "$(cat "$FIX/texttool.out")" 'no cl-done reply from "TextTool"'

echo "no reply at all falls back to a handoff"
reset
mk_agent Silent sid-si silent
mkdir -p "$FIX/store"
stop_run "$FIX/silent.out" CL_COMPACT_TIMEOUT=4 CL_HANDOFF_TIMEOUT=3
silent="$(cat "$FIX/silent.out")"
contains "the fallback is announced" "$silent" 'no cl-done reply from "Silent" within 4s'
contains "…a handoff is asked for" "$silent" 'asked "Silent" for'
contains "…and with none arriving either, it stops and resumes as-is" "$silent" 'no handoff from "Silent"'
check "the row says resume" "resume" "$(row_field Silent mode)"

echo "a token that is not the last line is not the end of the turn (stop)"
reset
mk_agent MidLine sid-ml token-midline
stop_run "$FIX/midline.out" CL_COMPACT_TIMEOUT=4 CL_HANDOFF_TIMEOUT=3
check "the premise: the token IS in an assistant text block" "1" \
  "$(grep '"assistant"' "$PROJ/sid-ml.jsonl" | grep -c 'I will end with cl-done:' | awk '{print ($1>0)}')"
check "/compact is never typed" "0" "$(typed_compact MidLine)"
contains "…it falls back to a handoff" "$(cat "$FIX/midline.out")" 'no cl-done reply from "MidLine"'

echo "…nor is a token after a tool call in the same record (stop)"
reset
mk_agent ToolText sid-tx tool-then-text
stop_run "$FIX/tooltext.out" CL_COMPACT_TIMEOUT=4 CL_HANDOFF_TIMEOUT=3
check "/compact is never typed" "0" "$(typed_compact ToolText)"
contains "…it falls back to a handoff" "$(cat "$FIX/tooltext.out")" 'no cl-done reply from "ToolText"'

echo "after an auto compaction, a token beside a tool call is not 'at rest'"
# The idle check's token arm uses the token rule itself: text then tool_use in
# ONE record is a turn still running, so a busy-looking session is asked about
# (declined unattended, left running) rather than retired unprompted.
reset
AGENT_BUSY=1 mk_agent AutoTool sid-at auto-text-tool
sleep 0.5
stop_run "$FIX/autotool.out" CL_COMPACT_TIMEOUT=4
autotool="$(cat "$FIX/autotool.out")"
contains "the auto compaction is noticed" "$autotool" '"AutoTool" compacted on its own before /compact'
check "/compact is never typed" "0" "$(typed_compact AutoTool)"
contains "it is asked about, never seen at rest since" "$autotool" '"AutoTool": it was not seen at rest after it compacted'
check "…declined unattended, so the session is left running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^AutoTool')"
reset

echo "a pane stamped as another agent's gets nothing typed (stop)"
reset
mk_agent Foreign sid-fo ok
stamp Foreign codex "0a1b2c3d-1111-2222-3333-444455556666"
stop_run "$FIX/foreign.out"
foreign="$(cat "$FIX/foreign.out")"
check "nothing is typed into it" "0" "$(nlines "$FIX/recv-Foreign.txt")"
contains "…and it says why" "$foreign" '"Foreign": the tmux session at Foreign is stamped as a codex session — not typing into it; it will resume as-is'
not_contains "no handoff is asked of it either" "$foreign" 'asked "Foreign" for'
check "the row says resume" "resume" "$(row_field Foreign mode)"
check "…with the reason logged" "foreign-pane" "$(log_field reasons)"

# ── --no-handoff is the fast stop ───────────────────────────────────────────
echo "--no-handoff skips compaction as well"
reset
mk_agent Fast sid-fa ok
stop_run "$FIX/fast.out" -- --no-handoff
fast="$(cat "$FIX/fast.out")"
not_contains "nothing is compacted" "$fast" "/compact"
check "nothing is typed into the session" "0" "$(nlines "$FIX/recv-Fast.txt")"
check "…it is stopped" "0" "$(rtmux list-sessions 2>/dev/null | grep -c '^Fast')"
check "…and recorded as resume, by flag" "resume flag" "$(row_field Fast mode) $(log_field source)"

echo "--require-handoff forces a handoff"
reset
mk_agent Req sid-rq ok
stop_run "$FIX/req.out" -- --require-handoff
req="$(cat "$FIX/req.out")"
not_contains "nothing is compacted" "$req" "/compact"
contains "a handoff lands" "$req" 'handoff written for "Req"'
check "…and the row says handoff" "handoff" "$(row_field Req mode)"

# ── the window runs out with somebody at the terminal ───────────────────────
# A real terminal, as the operator has: the stop runs on its own pty, in the
# foreground. Each "<text>=><answer>" is typed once its text has appeared. The
# answer @Name is the number the list gives that session; ^D is end of input.
PTY="$FIX/at-terminal.py"
cat > "$PTY" <<'PYEOF'
import os, pty, re, select, sys, time
out, args, steps = sys.argv[1], sys.argv[2:], []
while args[0] != "--":
    steps.append(args.pop(0).split("=>", 1))
args.pop(0)
pid, fd = pty.fork()
if pid == 0:
    os.execvp(args[0], args)
seen, at, end, hung = "", 0, time.time() + 60, True
while time.time() < end:
    if select.select([fd], [], [], 0.2)[0]:
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            chunk = b""
        if not chunk:
            hung = False
            break
        seen += chunk.decode("utf-8", "replace")
    while steps:
        hit = seen.find(steps[0][0], at)
        if hit < 0:
            break
        at = hit + len(steps[0][0])
        answer = steps.pop(0)[1]
        answer = re.sub(r"@(\w+)", lambda m: re.search(r'(\d+)\) "%s"' % m.group(1), seen).group(1), answer)
        # A trailing \\ leaves the line unfinished: no Enter.
        raw = b"\x04" if answer == "^D" else answer.encode() + b"\n"
        os.write(fd, raw[:-2] if answer.endswith("\\") else raw)
if hung:
    os.kill(pid, 9)
status = os.waitpid(pid, 0)[1]
with open(out, "w") as fh:
    fh.write(seen.replace("\r\n", "\n"))
with open(out + ".rc", "w") as fh:
    fh.write("hung\n" if hung else "%d\n" % os.WEXITSTATUS(status))
PYEOF
stop_tty() { # <out-file> <window> [step...] -> a stop at a terminal
  local out="$1" win="$2" verb="${TTY_VERB:-stop --keep-tabs}"; shift 2
  python3 "$PTY" "$out" "$@" -- \
    env -i HOME="$HOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" CL_HANDOFF_DIR="$FIX/store" TERM=xterm \
    CL_HANDOFF_TIMEOUT=10 CL_HANDOFF_ATTEMPTS=1 CL_HANDOFF_VERIFY=2 CL_COMPACT_TIMEOUT="$win" CL_COMPACT_IDLE_POLL=1 \
    bash "$CL" $verb
}
alive() { rtmux list-sessions 2>/dev/null | grep -c "^$1"; }

echo "at a terminal, a slow session is waited for past the window"
reset
mk_agent Slow sid-sl ok 5
stop_tty "$FIX/slow.out" 3
slow="$(cat "$FIX/slow.out")"
check "the operator is told who is still going" "1" "$(printf '%s\n' "$slow" | grep -cE 'still going after [3-6]s:$' | awk '{print ($1>0)}')"
check "…a real wait being said in minutes" "10m 45s" "$( eval "$(awk '/^_human_secs\(\) \{/{f=1} f{print} f && /^}$/{exit}' "$CL")"; _human_secs 603; printf ' '; _human_secs 45)"
contains "…by number and name" "$slow" '1) "Slow" — has not finished its turn'
contains "…and how to cut it off" "$slow" "To cut it off, type 1 and press Enter"
contains "…again after another window, now compacting" "$slow" '1) "Slow" — compacting'
contains "left alone, it finishes and compacts" "$slow" '✓ "Slow" compacted'
not_contains "…with no handoff asked for" "$slow" "for a handoff"
check "…and is stopped, exit 0" "0 0" "$(alive Slow) $(cat "$FIX/slow.out.rc")"
check "…logged as an ordinary compaction" "compact-resume ok" "$(log_field paths) $(log_field reasons)"

echo "a session cut off is stopped as it is, without a second question"
# It looks mid-task (AGENT_BUSY), so without the cut its kill is asked about.
reset
AGENT_BUSY=1 mk_agent Stuck sid-st silent
sleep 0.5
stop_tty "$FIX/cut.out" 3 'press Enter=>9' 'no number 9=>what' 'or "all" — still waiting=>1'
cut="$(cat "$FIX/cut.out")"
contains "a number not in the list cuts nothing" "$cut" "no number 9 in the list — still waiting"
contains "…nor does anything else typed" "$cut" 'type a number from the list, or "all" — still waiting'
contains "its number cuts it off" "$cut" '"Stuck" cut off'
not_contains "…with no second question" "$cut" "Kill it anyway"
not_contains "…and no handoff asked for" "$cut" "for a handoff"
check "…it is stopped, exit 0" "0 0" "$(alive Stuck) $(cat "$FIX/cut.out.rc")"
check "…and /compact was never typed" "0" "$(typed_compact Stuck)"
check "the row resumes it as-is" "resume" "$(row_field Stuck mode)"
check "…and the log says why" "resume cut-off compact-resume" "$(log_field paths) $(log_field reasons) $(log_field modes)"
check "…and its request file is gone" "0" "$(ls "$FIX/store" 2>/dev/null | grep -c 'Stuck.precompact')"

echo "the others are still waited for after one is cut off"
reset
mk_agent AStuck sid-as silent
mk_agent BSteady sid-bs ok 6
stop_tty "$FIX/one.out" 3 'press Enter=>@AStuck'
one="$(cat "$FIX/one.out")"
contains "AStuck is cut off" "$one" '"AStuck" cut off'
not_contains "…and only it" "$one" '"BSteady" cut off'
contains "…while BSteady finishes and compacts" "$one" '✓ "BSteady" compacted'
check "…both are stopped, exit 0" "0 0 0" "$(alive AStuck) $(alive BSteady) $(cat "$FIX/one.out.rc")"

echo "\"all\" cuts off every one still going, compacting or not"
reset
mk_agent AllA sid-aa silent
AGENT_BUSY=1 mk_agent AllB sid-ab no-boundary
sleep 0.5
stop_tty "$FIX/all.out" 6 'press Enter=>all'
check "both are cut off" "2" "$(grep -c 'cut off — not waiting' "$FIX/all.out")"
contains "…one of them mid-compaction" "$(cat "$FIX/all.out")" '"AllB" — compacting'
not_contains "…and neither is asked about again" "$(cat "$FIX/all.out")" "Kill it anyway"
check "…both are stopped, exit 0" "0 0 0" "$(alive AllA) $(alive AllB) $(cat "$FIX/all.out.rc")"

echo "one that compacted on its own keeps that when it is cut off"
reset
AGENT_BUSY=1 mk_agent AutoCut sid-ac auto-silent
sleep 0.5
stop_tty "$FIX/autocut.out" 3 'press Enter=>1'
contains "it is said to be compacted already" "$(cat "$FIX/autocut.out")" "already compacted, has not finished its turn"
check "…and is logged and saved as compact-resume" "compact-resume cut-off compact-resume" "$(log_field paths) $(log_field reasons) $(row_field AutoCut mode)"
check "…and stopped, exit 0" "0 0" "$(alive AutoCut) $(cat "$FIX/autocut.out.rc")"

echo "what was typed before the question is not an answer to it"
reset
mk_agent Early sid-ea ok 5
stop_tty "$FIX/early.out" 3 'to finish up before /compact=>all'
not_contains "nothing is cut off" "$(cat "$FIX/early.out")" "cut off —"
contains "…and it compacts" "$(cat "$FIX/early.out")" '✓ "Early" compacted'

echo "…not even half a line, finished by an Enter after it"
reset
mk_agent Half sid-hf ok 5
stop_tty "$FIX/half.out" 3 'to finish up before /compact=>all\' 'press Enter=>'
not_contains "nothing is cut off" "$(cat "$FIX/half.out")" "cut off —"
contains "…and it compacts" "$(cat "$FIX/half.out")" '✓ "Half" compacted'

echo "a number stays with its session, and two numbers are two"
reset
mk_agent NumA sid-n1 ok 2
mk_agent NumB sid-n2 silent
mk_agent NumC sid-n3 silent
stop_tty "$FIX/num.out" 3 'press Enter=>' '"NumA" compacted=>' 'press Enter=>@NumB @NumC'
check "the premise: NumA is in the first list and not in the last" "3 2" \
  "$(awk '/still going after/{n++} /^   [0-9]\) "/{c[n]++} END{print c[1]" "c[n]}' "$FIX/num.out")"
check "…each with the number it had" "1 1" \
  "$(grep -o '[0-9]) "NumB"' "$FIX/num.out" | sort -u | grep -c .) $(grep -o '[0-9]) "NumC"' "$FIX/num.out" | sort -u | grep -c .)"
check "both are cut off" "2" "$(grep -c 'cut off — not waiting' "$FIX/num.out")"
check "…and the stop ends, exit 0" "0" "$(cat "$FIX/num.out.rc")"

echo "end of input at the question is not an answer either"
reset
mk_agent Eof sid-eo ok 5
stop_tty "$FIX/eof.out" 3 'press Enter=>^D'
contains "it is still waited for, and compacts" "$(cat "$FIX/eof.out")" '✓ "Eof" compacted'

echo "a session that exits ends its own wait"
# GoneToo starts with Gone's name, which tmux alone would take for it.
reset
mk_agent Gone sid-gn silent
mk_agent GoneToo sid-gt ok 6
( sleep 9; rtmux kill-session -t "=Gone" ) >/dev/null 2>&1 &
stop_tty "$FIX/gone.out" 3
wait $!
contains "the premise: it was being waited for" "$(cat "$FIX/gone.out")" '"Gone" — has not finished its turn'
contains "it is said to have exited" "$(cat "$FIX/gone.out")" '"Gone" exited while cl was waiting'
contains "…and the other still compacts" "$(cat "$FIX/gone.out")" '✓ "GoneToo" compacted'
check "…and the stop ends, exit 0" "0" "$(cat "$FIX/gone.out.rc")"
contains "…logged as exited" ",$(log_field reasons)," ",exited,"

echo "…and one that exited before the question is not in the list"
reset
mk_agent Before sid-bf silent
( sleep 4; rtmux kill-session -t "=Before" ) >/dev/null 2>&1 &
stop_tty "$FIX/before.out" 8
wait $!
contains "it is said to have exited" "$(cat "$FIX/before.out")" '"Before" exited while cl was waiting'
not_contains "…with nothing asked" "$(cat "$FIX/before.out")" "still going after"
check "…and the stop ends, exit 0" "0" "$(cat "$FIX/before.out.rc")"

echo "a tmux pane nobody is attached to is not somebody at a terminal"
reset
mk_agent Detached sid-dt silent
rtmux new-session -d -s runner -x 200 -y 50 \
  "env HOME='$HOME' PATH='$BASEPATH' CL_HANDOFF_DIR='$FIX/store' CL_HANDOFF_TIMEOUT=2 CL_HANDOFF_ATTEMPTS=1 CL_HANDOFF_VERIFY=2 CL_COMPACT_TIMEOUT=3 bash '$CL' stop --keep-tabs; echo \$? > '$FIX/detached.rc'; sleep 60"
for _ in $(seq 1 40); do [ -s "$FIX/detached.rc" ] && break; sleep 1; done
detached="$(rtmux capture-pane -p -J -t runner: -S - 2>/dev/null)"
check "the stop ends by itself, exit 0" "0" "$(cat "$FIX/detached.rc" 2>/dev/null)"
not_contains "…with no question put" "$detached" "still going after"
contains "…falling back to a handoff" "$detached" 'no cl-done reply from "Detached"'

echo "nor is a terminal that has been closed"
# With hangups ignored the stop outlives its terminal, which still opens.
{ echo "trap '' HUP"; awk '/^_stop_can_ask\(\) \{/{f=1} f{print} f && /^}$/{exit}' "$CL"
  echo "_stop_can_ask; a=\$?; sleep 3; _stop_can_ask; echo \"\$a \$?\" > '$FIX/closed.rc'"; } > "$FIX/closed.sh"
python3 -c 'import os, pty, sys, time
pid, fd = pty.fork()
if pid == 0: os.execv("/bin/bash", ["bash", sys.argv[1]])
time.sleep(1.5); os.close(fd); time.sleep(3)' "$FIX/closed.sh"
check "it can be asked while open, and not once closed" "0 1" "$(cat "$FIX/closed.rc" 2>/dev/null)"

echo "cl compact at a terminal ends with the window too"
reset
mk_agent OnlyC sid-oc silent
TTY_VERB="compact OnlyC" stop_tty "$FIX/onlyc.out" 3
not_contains "no question is put" "$(cat "$FIX/onlyc.out")" "still going after"
check "…it is reported, and left running" "1 1" "$(cat "$FIX/onlyc.out.rc") $(alive OnlyC)"

echo "with nobody to answer, the window still ends the wait"
reset
mk_agent NoAsk sid-na silent
stop_run "$FIX/noask.out" CL_COMPACT_TIMEOUT=3 CL_HANDOFF_TIMEOUT=2
not_contains "no question is put" "$(cat "$FIX/noask.out")" "still going after"
contains "…and it falls back to a handoff" "$(cat "$FIX/noask.out")" 'no cl-done reply from "NoAsk"'

# ── cl start ────────────────────────────────────────────────────────────────
# A stand-in claude that records its argv. FAIL_ON_PROMPT makes it refuse a
# first prompt — the failure the post-launch has-session poll exists for. It
# registers itself as Claude Code does, on its --resume id (or a new one), so
# cl start sees it up; exec keeps the pid and start time it registered with.
FAKE="$FIX/fakebin"; mkdir -p "$FAKE"
cat > "$FAKE/claude" <<'SHEOF'
#!/bin/sh
for a in "$@"; do printf '%s\n' "$a"; done >> "${CL_AGENT_REC:-/dev/null}"
printf -- '--\n' >> "${CL_AGENT_REC:-/dev/null}"
if [ -n "${FAIL_ON_PROMPT:-}" ]; then
  for a in "$@"; do case "$a" in *"Carry on"*) exit 1 ;; esac; done
fi
sid="fresh-$$"; prev=""
for a in "$@"; do [ "$prev" = "--resume" ] && sid="$a"; prev="$a"; done
reg="$HOME/.claude/sessions"; mkdir -p "$reg"
st=$(TZ=UTC ps -p $$ -o lstart= | tr -s ' ' | sed 's/^ //; s/ $//')
printf '{"pid":%s,"sessionId":"%s","procStart":"%s"}\n' "$$" "$sid" "$st" > "$reg/$$.json"
exec sleep 60
SHEOF
chmod +x "$FAKE/claude"
ln -sf "$(command -v jq)" "$FAKE/jq"
ln -sf "$(command -v tmux)" "$FAKE/tmux"
mk_transcript() { # <name> <sid> <last-boundary-uuid>
  { printf '{"cwd":"%s"}\n{"customTitle":"%s"}\n' "$FIX/work" "$1"
    printf '{"type":"system","subtype":"compact_boundary","uuid":"old-b","compactMetadata":{"trigger":"auto"}}\n'
    [ -n "$3" ] && printf '{"type":"system","subtype":"compact_boundary","uuid":"%s","compactMetadata":{"trigger":"manual"}}\n' "$3"
  } > "$PROJ/$2.jsonl"
}
write_row() { # <name> <sid> <mode> <boundary>
  printf '[{"name":"%s","sid":"%s","cwd":"%s","agent":"claude","resume_only":true,"mode":"%s","compact_boundary":"%s"}]\n' \
    "$1" "$2" "$FIX/work" "$3" "$4" > "$STATEDIR/state.json"
}
start_run() { # [env...]
  env -i HOME="$HOME" PATH="$FAKE:/usr/bin:/bin" TMUX_TMPDIR="$TMUX_TMPDIR" CL_HANDOFF_DIR="$FIX/store" \
    CL_AGENT_REC="$FIX/argv.txt" CL_RESUME_CHECK=1 "$@" bash "$CL" start 2>&1
}

echo "cl start resumes a compacted session with its first prompt"
reset; rm -f "$FIX/argv.txt"
mk_transcript Back sid-bk b-1
write_row Back sid-bk compact-resume b-1
mkdir -p "$FIX/store"; printf 'old\n<!-- cl:clho:1:1:1:1 -->\n' > "$FIX/store/Back.md"
out=$(start_run)
sleep 0.5
argv="$(cat "$FIX/argv.txt" 2>/dev/null)"
contains "it is resumed by id" "$argv" "--resume"
contains "…with the built-in first prompt as an argument" "$argv" "Carry on where you left off."
contains "…announced as a resume from compaction" "$out" "prepared Back from its compaction"
check "the session is up" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^Back')"
check "a handoff in the store is neither rotated from nor consumed" "1" "$([ -f "$FIX/store/Back.md" ] && echo 1 || echo 0)"
not_contains "…and never mentioned as a rotation" "$out" "fresh from its handoff"
rtmux kill-server >/dev/null 2>&1

echo "…the first prompt comes from the file when there is one"
reset; rm -f "$FIX/argv.txt"
mk_transcript Back sid-bk b-1
write_row Back sid-bk compact-resume b-1
printf 'Restarted after compaction. Check your board.\n' > "$STATEDIR/resume-after-compact-prompt.txt"
start_run >/dev/null; sleep 0.5
contains "the configured prompt is passed" "$(cat "$FIX/argv.txt" 2>/dev/null)" "Restarted after compaction. Check your board."
rm -f "$STATEDIR/resume-after-compact-prompt.txt"
rtmux kill-server >/dev/null 2>&1

echo "a failed preflight resumes plainly and never consumes a handoff"
for why in "compacted again since" "transcript gone"; do
  reset; rm -f "$FIX/argv.txt" "$FIX/store/Back.md"; rm -rf "$FIX/store/consumed"
  if [ "$why" = "transcript gone" ]; then
    # discover needs the transcript to find the row's session at all on the
    # bare path, but the tmux path works from the row: the row is enough here.
    write_row Back sid-gone compact-resume b-1
  else
    mk_transcript Back sid-bk b-2
    write_row Back sid-bk compact-resume b-1
  fi
  mkdir -p "$FIX/store"; printf 'stale\n<!-- cl:clho:2:2:2:2 -->\n' > "$FIX/store/Back.md"
  out=$(start_run); sleep 0.5
  argv="$(cat "$FIX/argv.txt" 2>/dev/null)"
  contains "$why: it says it is resuming plainly" "$out" "resuming it plainly"
  contains "…it is still resumed by id" "$argv" "--resume"
  not_contains "…without the first prompt" "$argv" "Carry on"
  check "…the handoff is left exactly where it was" "1" "$([ -f "$FIX/store/Back.md" ] && echo 1 || echo 0)"
  check "…and nothing is consumed" "0" "$(ls "$FIX/store/consumed" 2>/dev/null | grep -c .)"
  not_contains "…and no rotation is started" "$argv" "--name"
  rtmux kill-server >/dev/null 2>&1
done

echo "a resume that does not stay up is relaunched plainly"
reset; rm -f "$FIX/argv.txt"
mk_transcript Flaky sid-fl b-9
write_row Flaky sid-fl compact-resume b-9
mkdir -p "$FIX/store"; printf 'stale\n<!-- cl:clho:3:3:3:3 -->\n' > "$FIX/store/Flaky.md"
out=$(start_run FAIL_ON_PROMPT=1); sleep 0.5
contains "the dead launch is noticed" "$out" '"Flaky" did not stay up when resumed with its first prompt'
check "the agent was launched twice: with the prompt, then without" "2" "$(grep -c '^--resume$' "$FIX/argv.txt" 2>/dev/null)"
check "…and the plain one is running" "1" "$(rtmux list-sessions 2>/dev/null | grep -c '^Flaky')"
check "…with the handoff still untouched" "1" "$([ -f "$FIX/store/Flaky.md" ] && echo 1 || echo 0)"
rtmux kill-server >/dev/null 2>&1

echo "the bare-tab path carries the mode in the tab command"
reset; rm -f "$FIX/argv.txt"
NOTMUX="$FIX/notmux"; mkdir -p "$NOTMUX"; cp "$FAKE/claude" "$NOTMUX/claude"; ln -sf "$(command -v jq)" "$NOTMUX/jq"
mk_transcript Tab sid-tb b-5
write_row Tab sid-tb compact-resume b-5
out=$(env -i HOME="$HOME" PATH="$NOTMUX:/usr/bin:/bin" CL_HANDOFF_DIR="$FIX/store" bash "$CL" start 2>&1)
contains "the tab command names the mode and the boundary" "$out" 'cl "Tab" --restart-mode compact-resume b-5'
# The tab itself: it preflights, then execs the agent with the first prompt.
env -i HOME="$HOME" PATH="$NOTMUX:/usr/bin:/bin" CL_HANDOFF_DIR="$FIX/store" CL_AGENT_REC="$FIX/argv.txt" \
  bash "$CL" Tab --restart-mode compact-resume b-5 >/dev/null 2>&1 &
tabpid=$!; sleep 1; kill "$tabpid" 2>/dev/null; wait "$tabpid" 2>/dev/null
contains "the tab resumes with the first prompt" "$(cat "$FIX/argv.txt" 2>/dev/null)" "Carry on where you left off."
rm -f "$FIX/argv.txt"
env -i HOME="$HOME" PATH="$NOTMUX:/usr/bin:/bin" CL_HANDOFF_DIR="$FIX/store" CL_AGENT_REC="$FIX/argv.txt" \
  bash "$CL" Tab --restart-mode compact-resume b-OTHER >/dev/null 2>&1 &
tabpid=$!; sleep 1; kill "$tabpid" 2>/dev/null; wait "$tabpid" 2>/dev/null
not_contains "…and a mismatched boundary resumes it without one" "$(cat "$FIX/argv.txt" 2>/dev/null)" "Carry on"
contains "…still by id" "$(cat "$FIX/argv.txt" 2>/dev/null)" "--resume"

echo "fresh: stopped with no handoff, started as a new session"
reset; rm -f "$FIX/argv.txt" "$STATEDIR/fresh-history.json"
mk_agent Novo sid-nv ok
jq -n '{sessions:{claude:{Novo:"fresh"}}}' > "$STATEDIR/rotate.json"
stop_run "$FIX/fresh.out"
check "nothing is typed into a fresh session at stop" "0" "$(nlines "$FIX/recv-Novo.txt")"
check "the row says fresh" "fresh" "$(row_field Novo mode)"
rtmux kill-server >/dev/null 2>&1
out=$(start_run); sleep 0.5
argv="$(cat "$FIX/argv.txt" 2>/dev/null)"
contains "start launches a NEW session under the name" "$argv" "--name"
not_contains "…not a resume" "$argv" "--resume"
check "…with no first message at all" "--name Novo --dangerously-skip-permissions --" "$(tr '\n' ' ' < "$FIX/argv.txt" | sed 's/ $//')"
check "…and the old id is kept for recovery" "1" "$(grep -c 'sid-nv' "$STATEDIR/fresh-history.json" 2>/dev/null)"
rm -f "$STATEDIR/rotate.json"
rtmux kill-server >/dev/null 2>&1

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
