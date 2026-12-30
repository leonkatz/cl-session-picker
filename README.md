# cl-session-picker

`claude-session` — an interactive picker for resuming named [Claude Code](https://claude.com/claude-code)
and [Codex CLI](https://github.com/openai/codex)
sessions, bound to the `cl` alias.

Auto-discovers every session you've `/renamed` (no registry to maintain — name a
session and it shows up), marks which are live, and on select resumes it where it
left off. A "new claude here" entry starts a fresh session in the current
directory. `cl stop` / `cl start` tear down and rebuild your whole working set,
with a rotating state history so a failed restart never loses the list.

In iTerm2 the agent runs as the tab's own process so iTerm's Claude Code
integration can see it; elsewhere it runs inside tmux. See
[Where the agent runs](#where-the-agent-runs--tmux-iterm2).

## Install

Standalone, idempotent, re-runnable:

```
git clone https://github.com/leonkatz/cl-session-picker.git
cd cl-session-picker
./install.sh
```

Re-run `./install.sh` after `git pull` to reinstall the new version (the
installer copies the script into your bin dir — it is not symlinked, so the
installed command keeps working even if this repo isn't present).

### What the installer does

1. **Dependencies** — `brew install tmux fzf` if missing. Both are optional; the
   script degrades gracefully (no tmux → launches `claude` directly; no fzf →
   numbered menu instead of the fuzzy picker).
2. **Install** — copies `bin/claude-session` to `~/.local/bin/claude-session`.
3. **tmux settings** — adds to `~/.tmux.conf`: `set -g set-titles on` /
   `set -g set-titles-string "#S"` (terminal title tracks the session name),
   `set -g mouse on` (trackpad/wheel scrolls into scrollback), and
   `set -g history-limit 50000` (larger scrollback buffer).
4. **Shell** — writes the PATH + `cl` alias into a snippet the installer owns
   (`~/.local/share/claude-session/shellrc`) and appends a one-line source
   guard to `~/.zshrc`. If `~/.zshrc` is a **symlink** (a dotfiles manager owns
   it), nothing is appended — add the printed source line to your managed file
   instead. An older inline block is migrated to the guard on rerun.

All edits are sentinel-guarded and back up the prior file, so reruns are no-ops.

### Flags

- `--dry-run` — print actions without executing them
- `--no-deps` — skip the Homebrew dependency install
- `--no-shellrc` — skip `~/.zshrc` edits (PATH + `cl` alias)
- `--no-tmux-conf` — skip `~/.tmux.conf` edits
- `--no-framework` — skip installing `framework/*.md` to `~/.claude/framework`
- `--bin-dir P` — install to `P` instead of `~/.local/bin`

## Uninstall

Reverses the install — removes the binary and the sentinel-guarded blocks it
added to `~/.zshrc` and `~/.tmux.conf` (backing each file up first):

```
./uninstall.sh
```

By default it **leaves your session state** (`~/.config/claude-session/`, i.e.
saved lists + history) and the Homebrew deps (`tmux`/`fzf`/`jq`) in place — those
are your data and general-purpose tools. Pass `--purge-state` to also delete the
session state. Open a new terminal afterward so the `cl` alias stops resolving.

### Uninstall flags

- `--dry-run` — print actions without executing them
- `--no-shellrc` — leave `~/.zshrc` untouched
- `--no-tmux-conf` — leave `~/.tmux.conf` untouched
- `--purge-state` — also delete `~/.config/claude-session` (state + history)
- `--bin-dir P` — look for the binary in `P` instead of `~/.local/bin`

## Usage

- `cl` — open the picker
- `cl <name>` — launch that named session directly (attaches it if already live).
  **This is the primary path** — exact, no picker, immune to fuzzy-match misses
  and to long lists scrolling a session out of view.
- `cl new "Name" [dir|-d]` — create a **fully-named** session in one step (no `/rename`)
- `cl new --codex "Name" [dir|-d]` — start a fresh Codex CLI session (see [Codex CLI sessions](#codex-cli-sessions))
- `cl --list` — print discovered sessions (`--codex` / `--claude` first to filter)
- `cl --codex "Name"` — resume a Codex session when the same name exists for both agents
- `cl stop` — prepare each Claude session by its **restart mode** (by default: compact it), then snapshot live sessions, kill them, and close their iTerm tabs. A session whose compaction or handoff does not land is stopped anyway and comes back by resuming (`--require-handoff` to ask everyone for a handoff and fail closed, `--keep-tabs` to leave tabs open, `--no-handoff` for the fast stop — no compaction, no handoff, clears any pending handoff — `--dry-run` to preview)
- `cl start` — relaunch every session from the last `stop`, the way its stop recorded: resumed after its compaction with a first prompt, started **fresh** from a **complete** handoff, started as a new session, or resumed as-is (see [Restart modes](#restart-modes) and [Handoff and rotation](docs/handoff.md))
- `cl compact "Name" ["Name"...]` / `cl compact --all` — compact running Claude sessions **without stopping them**: the same pre-compact request, single `/compact` and confirmed compaction as a compact-resume stop, in one shared `CL_COMPACT_TIMEOUT` window. The session keeps running; nothing is saved, stopped or re-moded. Codex sessions are skipped; `--dry-run` to preview. Exits non-zero if any target was not confirmed compacted
- `cl mode "Name" <compact-resume|handoff|fresh|resume>` — choose how that session is stopped and started again (`cl mode "Name"` shows it; `cl mode --codex "Name" fresh|resume` for a Codex session)
- `cl handoff` — run inside a session to write its handoff by hand (stamped with that session's id, so a late write is never adopted by its replacement)
- `cl start --fresh "Name" [--dry-run]` — rotate one **live** session now, without stopping anything else
- The handoff instruction is replaceable: put your own in `~/.config/claude-session/handoff-prompt.txt`
- `cl restore` — restore `state.json` from the newest history snapshot (then `cl start`)

## Creating a new session — `cl new`

`cl new "Session Name"` launches a session that's **named from the first
keystroke** — no `cl` → "new claude here" → `/rename` → exit → re-pick dance. It
passes `claude --name`, which sets the session's title so it shows up correctly in
the terminal, in Claude's own `/resume` picker, and (after its first message) in
`cl`/`cl --list`/`cl start`.

Where it launches:

| Command | Directory |
|---|---|
| `cl new "Name"` | current dir (`$PWD`) — launch where you're standing |
| `cl new "Name" -d` | `$CL_DEFAULT_DIR` (your main repo) |
| `cl new "Name" ~/some/repo` | that explicit dir |

If you run most sessions from one repo, set it once so `-d` lands there from
anywhere:

```
export CL_DEFAULT_DIR="$HOME/path/to/your-repo"   # in ~/.zshrc
```

Run interactively, `cl new` creates **and attaches** the session. Run without a
TTY (from a script, or a Claude Bash call — "spin me up a session called X") it
creates the session **detached** and prints `attach with: cl "X"` — but that
needs tmux, so in iTerm it reports that it can't instead of starting an agent
with no terminal to talk to. Set `CL_TMUX=1` for the detached-create path.

> Note: `claude --name` writes the session's title into its transcript on its
> **first message**, so a brand-new, untouched session isn't in `cl --list` yet.
> Under tmux, `cl "X"` still attaches it immediately by tmux session name; in
> iTerm (no tmux) there is nothing to attach to until that first message. The
> title is already correct everywhere else — send one message and it appears in
> the picker too.

## Codex CLI sessions

If [Codex CLI](https://github.com/openai/codex) is installed, `cl` discovers its
named sessions too — the ones you've `/rename`d inside `codex`, same
no-registry rule as Claude. They appear in the picker and `cl --list` with a
`codex` tag, and `cl <name>` resumes one via `codex resume <id>`.

| Command | What it does |
|---|---|
| `cl --codex --list` / `cl --claude --list` | show only that agent's sessions |
| `cl --codex "Name"` / `cl --claude "Name"` | pick the agent when one name exists for both (`cl "Name"` refuses to guess) |
| `cl new --codex "Name" [dir\|-d]` | start a fresh `codex` in that dir |

**Launch policy.** `cl` adds *no* approval or sandbox flag to Codex — it runs
with whatever `codex` itself is configured to do. To add flags, set
`CL_CODEX_ARGS`; it is added to every Codex launch **before the subcommand**
(`codex <args> resume <id>` — some Codex builds reject top-level options placed
after `resume`) and is treated as shell syntax, so quote it as you would on the
command line:

```
export CL_CODEX_ARGS='--approve-for-me'      # e.g. auto-review approvals
export CL_CODEX_ARGS='-m gpt-5 -s workspace-write'
```

`--remote` isn't supported through `cl`: discovery reads Codex's local session
storage, so the ids it finds only mean something to a local `codex`.

**Naming.** Codex has no launch-time name flag, so `cl new --codex "Name"`
names the tmux session only; the Codex thread itself is unnamed —
and invisible to `cl --list` — until you run `/rename Name` inside it. `cl`
prints that reminder when it launches.

**Live marker.** For Codex, ● means a local `codex resume <id>` process exists —
a reason to refuse launching a second one, not proof the thread is idle or
alive (Codex threads can also run under its app-server daemon or the desktop
app, which `cl` can't see). `cl stop` / `cl start` are Claude-only for now.

Discovery reads `~/.codex/session_index.jsonl` and the rollout transcripts
under `~/.codex/sessions/` (`CODEX_HOME` overrides the base dir). Those are
Codex's private files, not an API: if a Codex release moves them, `cl` prints
`unsupported Codex storage layout` rather than silently showing no sessions.
Archived sessions (`codex archive`) are excluded. `tests/test-discover.sh`
exercises all of this against fixtures.

## Where the agent runs — tmux, iTerm2

`cl` picks the host for you:

| Terminal | Agent runs | Why |
|---|---|---|
| **iTerm2** | as the tab's own process (no tmux) | iTerm2's Claude Code integration keys on the tab's foreground job name and finds the tab from the agent's tty. Wrapped in tmux the job is `tmux` and the tty is a tmux pty, so the integration silently does nothing. |
| anything else | inside tmux when available | there, detach/reattach is the only persistence there is. |

**In iTerm this trades detach for the integration.** Closing the tab ends the
session and `Ctrl-Z` suspends the agent (in tmux, `cl` binds that away).
Recovery is `cl <name>` — it resumes by session id from the transcript, so
nothing is lost. `cl stop` / `cl start` still tear down and rebuild the whole
working set, closing and reopening real iTerm tabs.

Prefer the old behaviour? `export CL_TMUX=1` puts iTerm launches back inside
tmux — detachable, but the iTerm integration will not see them. Outside iTerm
nothing changed.

> One caveat while in iTerm mode: a session created by `cl new "X"` that has
> not sent its first message yet is not in any transcript, and without tmux
> there is no session to re-attach by name — so `cl X` can't find it until it
> has spoken once. Send a message and it is resumable forever after.

## Framework procedures

`framework/` holds generic operating procedures for an AI coding session — how
to delegate, propose a change, present a decision, disagree, and route what it
writes — as one `when-<activity>.md` file each, shape only, no tool names. The
installer copies them to `~/.claude/framework/` and stops; import the ones you
want from your own `CLAUDE.md`:

```markdown
@~/.claude/framework/when-presenting-a-decision.md
@~/.claude/framework/when-routing-a-communication.md
```

and bind the `{slot}` placeholders (`{issue-tracker}`, `{chat}`, `{notes}`, …)
to your own tools beneath the import. See [`framework/README.md`](framework/README.md).
`--no-framework` skips this step.

## Per-session model — `cl model`

A session can remember which model it should start with. The choice is keyed by
**agent and name** — the same identity the rest of the tool uses — so it
survives the session being stopped, restarted, or resumed under a new
transcript id, and a Claude session never picks up a Codex session's model
because they happen to share a name.

```bash
cl model                          # what is remembered, per agent and session
cl model "API Work" opus          # this session starts with that model
cl model --codex "API Work" gpt-5 # the Codex session of the same name
cl model "API Work" -             # forget it — back to the agent's default
cl new --model opus "Scratch"     # remember it and use it from the first launch
```

The agent is inferred when the name belongs to exactly one session, and a name
held by both is refused — `cl model <name> <id>` fails the same way
`cl <name>` does, rather than guessing.

The remembered model is applied at every launch path — `cl <name>`, `cl start`,
the picker, and the tmux/iTerm variants of each. A session with no
remembered model launches exactly as it did before: no flag is added.

It becomes `--model <id>` for Claude and `-m <id>` for Codex. If
`CL_CODEX_ARGS` already names a model — in any form Codex accepts: `-m V`,
`-mV`, `--model V` or `--model=V` — that explicit choice wins and the
remembered one is skipped rather than passed as a second flag.

`cl new --model` stores the choice only once the session is actually created:
a run that refuses (no such directory, no `CL_DEFAULT_DIR`, no TTY and no tmux)
leaves nothing behind.

Values are stored in `~/.config/claude-session/models.json` and are restricted
to letters, digits and `. _ - : /` — enough for a plain id or a fully qualified
cloud resource name, and not enough to act as shell syntax when the value is
spliced into a launch command. A value that fails the check is refused when set,
and ignored (with a warning) if one is hand-edited into the file.

Updates take a lock, so two shells setting different sessions cannot lose each
other's change — an atomic rename keeps the file whole but does not prevent a
lost update. The lock names its holder and is reclaimed only on proof that
holder is gone.

This file is yours and is never read from or written to the repository.

## start / stop

`cl stop` / `cl start` tear down and rebuild your whole working set — for a
reboot, or to pick up a new Claude version (a running session keeps the version
it launched with; only a fresh launch upgrades).

- **`cl stop`** first prepares each live Claude session by its
  [restart mode](#restart-modes): by default it compacts it; in `handoff` mode
  it asks it, in its own pane, to write a handoff (`<handoff dir>/<Name>.md`) —
  see [Handoff and rotation](docs/handoff.md) for the mechanism, how to replace
  the instruction with your own, and the fallback path. `--no-handoff` skips
  both, for the fast stop;
  `--dry-run` previews everything without sending, killing, or writing
  anything. **A session whose handoff never lands is still stopped** — it comes
  back by resuming rather than rotating, and says so loudly. Pass
  `--require-handoff` (alias `--rotate`) to fail closed instead; that exits
  non-zero if any session is left running. `--no-handoff` also clears any
  pending handoff, so the session really does come back as-is. **Every session
  is asked at once**, then one shared window waits for all of them
  (`CL_HANDOFF_TIMEOUT`, default 180s). `CL_HANDOFF_BUDGET` (default 300s)
  bounds the **waiting** across every round — not the asking, which is never cut
  short because asking everyone is the point; each individual send is bounded
  separately by `CL_HANDOFF_SEND_TIMEOUT` (default 20s) so one wedged terminal
  cannot hang a stop. Only a short pointer is typed into each session; the
  instruction itself is in a request file, and `cl` checks the transcript and
  re-types the pointer once if it did not arrive whole (see `docs/handoff.md`).
  The cost of a stop is one window rather than one per
  session, and nineteen sessions each get the full 180s instead of a nineteenth
  of the budget. It then writes the live sessions to
  `~/.config/claude-session/state.json` (one record per session: name, session
  id, cwd, agent), and kills them. Before killing a session that still looks
  **mid-task** after the handoff wait, it asks `Kill it anyway? [y/N]`; answer
  no and that session is left running while the rest are killed. Re-run
  `cl stop` once it's idle to catch it. Needs `jq`.
  - **Closes the iTerm tab too.** Each tab `cl` opens is tagged with an iTerm
    user variable (`user.clSession`, via an OSC 1337 escape), so `stop` can find
    and close the exact tab of every session it kills — leaving no empty
    "[Process completed]" tabs behind. It never closes the tab you ran `cl stop`
    from, and never touches a session it left running. iTerm-only (other
    terminals can't be scripted this way) and best-effort; pass `--keep-tabs`
    to leave all tabs open.
- **`cl start`** reads the state file and, for each session, reattaches if it's
  already live, as the agent it was saved under. Rotation is a Claude
  mechanism, so a Codex row resumes as itself — unless its mode is `fresh`, in
  which case it comes back as a new thread under its name (see
  [Restart modes](#restart-modes)). For a Claude session the
  **mode its stop recorded** comes first: a compacted session is resumed by id
  with a first prompt (after checking it is still the session that was
  compacted — if not, it resumes plainly and says so, and never rotates from a
  handoff nobody asked for), and a `fresh` one starts as a new session under
  the name. Otherwise **the handoff decides how it comes back**: if a
  *complete* one is waiting, that session starts *fresh* under the same name and
  directory, told to read the handoff and continue; otherwise it resumes the
  pinned conversation by id, exactly as before. A handoff counts as complete
  only when its last line is the marker `cl` asked for — a file cut off
  mid-write has none, so it is filed under `incomplete/` and the session
  resumes rather than continuing from a truncation. So a skipped, failed or
  half-written handoff costs you the rotation, never the session.
  - **A row is let go only once its agent is seen up.** A tmux session that
    exists says only that tmux ran a command. So after launching, `cl start`
    waits (`CL_START_CHECK` seconds of real time, default 90, for all sessions
    together, and no longer than it takes to see them all; a soft limit, since
    every session gets one look and a look under way is not cut short)
    for each agent to be up on its own session: for Claude, Claude Code's
    session registry naming that session id for a process inside the new tmux
    session (for a new session, any registered Claude there); for Codex, its
    `resume <id>` process there. One that is never seen keeps its row and is
    reported; nothing is killed, and the next `cl start` leaves it alone while
    it runs and relaunches it once it is gone. On the bare-iTerm path the tab
    does the launch, so every row is kept, as before.
  - Rotating renames the handoff **once**, straight to its permanent home under
    `consumed/`, and hands that path to the replacement — a path given to
    another process is never renamed again. A refused launch puts it
    back (unless something newer has appeared meanwhile) and keeps the session's row
    in the restart list, so `cl start` just retries it and the command exits
    non-zero. Once tmux has accepted a launch, it stays filed even if the
    tmux session then closes: that does not prove the replacement is not
    running and reading it. The kept row resumes the previous session whole. The rename is atomic, so two starts racing for one handoff give
    exactly one rotation and one ordinary resume.
  - Which way a session comes back is **recorded on its saved row**, not guessed
    from whichever file survived: `cl stop` marks it resume-only when no handoff
    arrived or `--no-handoff` was used, and `cl start` obeys that.
  - A row is **consumed only once some process has confirmed the launch**. Where
    `cl start` creates the session itself (tmux) it confirms it directly.
    Where it opens an iTerm tab instead, the tab does the launching, so the row
    is cleared by that child once it has been granted ownership of the name —
    the same proof, and the same moment, that lets it claim the handoff. A row
    whose launch was refused, or that looked live and was skipped, stays in
    `state.json` until then, so the next `cl start` picks it up and you do not
    have to know to run `cl restore`. The acknowledgement is keyed by agent,
    name **and thread id** — a name is not unique over time, so matching without
    the thread could clear the row of a *different* session that happens to share
    the name, one nobody started. With no thread id it acknowledges nothing at
    all. It fails closed throughout: if it cannot be written the row simply
    stays, because a duplicate tab is cheap and a dropped session is not.
  Then attach with `tmux attach` (or `tmux -CC attach` in iTerm for native tabs).
- **`cl handoff`** — run *inside* a session to write its handoff by hand; the
  way out when a pane can't be reached. Pipe the text in (`cl handoff < notes.md`)
  or run it bare to be told where to write.
- **`cl start --fresh "Name"`** rotates just that one *live* session now,
  without stopping anything else (see [Rotation hint](#rotation-hint) below).
  The old session id is never lost — see
  [Handoff and rotation](docs/handoff.md#2-rotation-on-cl-start).

### Codex sessions: what stop/start covers, and what it doesn't

Both cover **Codex sessions that `cl` launched**, and deliberately nothing else.

For Claude, an argv match (`--resume <id>`) identifies the process well enough
to signal it. For Codex it does not: threads also run through a shared
app-server daemon, the Desktop app and `--remote` clients — none of which carry
`resume <id>` in their argv — and the npm launcher is a node wrapper plus a
native child that *both* match. Signalling on that basis can hit an unrelated
process.

So `cl stop` uses only the launch registry: a pid `cl` itself recorded, with a
process start token, under that exact agent, name **and thread id** — names are
not unique over time, and a newer thread with the same name wins discovery, so
a name-only record could have stopped one session while saving another.

Before signalling, it re-checks that the pid is still running that agent: a
start token is second-resolution and a launcher can `exec` something else
without changing pid or start time. Afterwards it checks that no child of the
process survived — the npm launcher is a wrapper plus a native child, and
killing the wrapper alone would leave a client on the transcript. If one
survives, the stop is reported incomplete and ownership is kept so a retry can
finish it.

A tmux-hosted Codex session is only killed if it carries `cl`'s own ownership
stamp (`@cl_agent` / `@cl_sid`, set when `cl` creates the session). A matching
tmux *name* is not proof: the name is derived from the display name and the
derivation collides.

A tmux-hosted Claude session follows the same rule, with these differences:
- A session stamped for another agent is left alone.
- A Claude stamp with this session's id is killed as before.
- Anything weaker is killed only if the session's own process is found running in one of that tmux session's panes. Weaker means:
  - no stamp at all, which covers every session from before stamps were readable;
  - a `-` id;
  - a different id. A fresh rotation keeps the id it rotated from.
- Otherwise the stop asks first, and an unattended stop leaves the session running.

A Codex session it has no record for is reported and left running, with its own
tab to close — but only when something suggests it is actually being served.
Stored threads with no process produce no warning at all:

```
⚠ leaving Review — something looks like it is running this Codex thread, but cl
  has no launch record for it and cannot identify the process safely. Close it
  in its own tab.
```

Such a session is also **not** written to the state file, because `cl start`
would later resume a thread that is still open somewhere `cl` cannot see — two
clients on one transcript.

`cl start` is the reverse case and uses the looser test on purpose: any sign of
life means skip. A false positive costs a tab you reopen by hand; a false
negative starts a second client on a live transcript.

### Restart modes

A long-lived session carrying most of a million tokens makes every turn
expensive, and `cl stop` / `cl start` is the moment to do something about it.
Each Claude session has a **mode** that says what:

| mode | on `cl stop` | on `cl start` |
|---|---|---|
| `compact-resume` (default) | a short pre-compact request, then `/compact`, then stop | resume by id, with a first prompt |
| `handoff` | ask for a handoff, then stop | a fresh session that reads the handoff |
| `fresh` | stop; no handoff | a new session under the same name |
| `resume` | stop | resume as-is |

```sh
cl mode                       # the default, overrides, and what is pending
cl mode "Review"              # that session's mode, and which layer decided it
cl mode "Review" handoff      # set it (compact-resume, handoff, fresh, resume)
cl mode "Review" clear        # back to the default
cl mode --default resume      # change the default
cl rotate stats               # what the log says, by week
```

`cl rotate on|off` still works: `on` means `handoff` and `off` means `resume`,
and a `rotate.json` written before modes existed means exactly what it meant.
Only the built-in default — used when nothing is stored — is `compact-resume`.

**compact-resume, step by step.** Every compacting session at once: a short
pointer to `<handoff dir>/<Name>.precompact` is typed (checked for arrival like
the handoff ask), asking the session to finish and reply with an exact
`cl-done:` token. Only that token in the session's final reply counts — not the
token sitting in the file it read. Then `/compact` is typed once, and the stop
waits for the transcript to record a *manual* compaction. An optional workflow
for that last turn goes in `~/.config/claude-session/precompact-prompt.txt`; the
first message on resume comes from
`~/.config/claude-session/resume-after-compact-prompt.txt` or a one-line
default. `CL_COMPACT_TIMEOUT` (default 600s) bounds the **waiting**, for all
sessions at once; like the handoff budget it starts once every session has been
asked, and the asking is never cut short (each send is bounded by
`CL_HANDOFF_SEND_TIMEOUT`, and an ask that did not arrive whole is re-typed
once, though never into a session still working, whose input is queued). When it
runs out, a stop at a terminal lists who is still going and keeps waiting; type
a number (or `all`) to cut a session off, which stops it as it is, to resume
from there (`cl` still asks first if it cannot tell that the tmux session is that
Claude's alone). With no terminal to answer from (cron, a hook, a detached tmux
session) it does not wait on: if no
token has arrived the session is asked for a
handoff instead; if a session compacts on its own before `/compact`, it is not
compacted twice; if no compaction is confirmed after `/compact`, it resumes
as-is. A handoff written by hand with `cl handoff` is not used by a
compact-resume session — set it to `handoff` first if you want it to rotate.

**`cl compact`** runs the same steps on running sessions without stopping them
(`cl compact "Name"`, or `--all` for every running Claude session). Its
fallbacks lead nowhere: no token in time means `/compact` is never typed ("did
not finish its turn; not compacted"), and no confirmed compaction after it is
reported ("compaction not confirmed") without typing `/compact` again. Each
session is reported with the path it took and the boundary's `preTokens` →
`postTokens`. It writes nothing to the rotation log, which counts stops.
Like a stop, it types only where it can prove the session runs: the exact
tmux pane holding the session's own process (by pane id, whatever has focus),
or a tagged iTerm window on that process's tty. It refuses anything else. An
interrupted run removes its own pending requests, though a request already
typed cannot be recalled.

**Codex sessions** can be `resume` (their default, whatever the Claude default
is) or `fresh`; the other two need a Claude session acting on itself, and are
refused for Codex.

```sh
cl mode --codex "Review" fresh    # or resume, or clear
```

A fresh Codex session is stopped like any other. On `cl start`, before
anything is launched, `cl` makes the new thread through `codex app-server`
(`thread/start`, then `thread/name/set` to the session's name, and the name
read back), archives the old thread with `codex archive` — on the tmux path
before the coordination lane is re-armed, so nothing can elect the old one —
and moves the saved row onto the new id. Only then does the ordinary path run
`codex resume <new-id> "<first prompt>"`, so the new thread is owned, stopped
and listed like any other, and its first turn fires the repo's SessionStart
hook. The first prompt comes from
`~/.config/claude-session/codex-fresh-prompt.txt` or a one-line default.

The swap is a **transaction**, written down before each step in
`~/.config/claude-session/codex-fresh/` and run under a per-session claim, so a
second `cl start` waits for it (up to `CL_FRESH_CLAIM_WAIT`, default 10s) or
leaves it alone — it never runs a swap of its own. A failure **before** the old
thread is archived is rolled back: the new thread is archived, and the old one
resumed plainly with the reason printed. **From the archive on, it only rolls
forward**: the new thread was named and checked first, so if anything later
fails — or `cl` itself is killed — the next `cl start` finds the pending
transaction and carries on with that same new thread. It never makes another,
and never resumes the archived old one. The row is settled (mode `resume`) only
once the launch is verified as codex running on the new id: a `cl`-stamped
tmux session with that process inside its pane, or `cl`'s launch record in the
iTerm shape (checked by the next `cl start`, since the tab's own process has
become the agent). "Codex" is checked against the process's real executable
and argv as the kernel records them (which needs `python3`; without it nothing
is accepted), and the journal is kept until the row's settling is written. An
archive is judged by where the old rollout ended up, not by the command's exit
status; when that cannot be told, the run stops without discarding anything. A
crash in the moment between a thread being made and its id being saved is not
recovered automatically: if a thread carrying the replacement's creation
marker turns up, the retry stops and names it for you to settle — so this is
not exactly-once, but it never adopts a thread it cannot prove it made. A
claim left by a killed `cl start` is never taken over: the next start refuses
and prints how to check nothing is still working on it, and the exact,
conditional command to clear it.
A verified launch does not prove a coordination lane has moved to the new
thread; with a re-arm helper installed, `cl` says so rather than reporting it
done. The old id is kept in `fresh-history.json` the moment it is
archived, with the command to bring it back (`codex unarchive <id> && codex
resume <id>`); unarchiving is never automatic. `CL_CODEX_RPC_TIMEOUT` (default
20s) bounds each app-server request.

Without tmux (the iTerm shape) the new thread is made by the session's tab,
which runs after `cl start` has already re-armed the lanes. So for that short
window the election can still pick the old thread; it moves to the new one on
the new thread's first turn, whose SessionStart hook elects it.

`CL_ROTATE=fresh` and `CL_ROTATE=resume` (or `0`/`off`) apply to Codex
sessions for that stop too; a Claude-only mode in `CL_ROTATE` leaves a Codex
session on its stored mode, and `--no-handoff` makes it `resume`.

### Measuring whether it pays

Every mode is a **trade**, not a free win: a handoff or a compaction is a real
call per session at every `cl stop`, and in exchange every later call carries a
short context instead of a long transcript. Which side wins depends on how you
actually work, so `cl` can run every way and record which way it ran.

Precedence, highest first: a flag on the command (`--no-handoff` forces
`resume`, `--require-handoff` forces `handoff`), then `CL_ROTATE` for a one-off
(`0|1` as before, or a mode name), then the stored setting, then
`compact-resume`. `resume` skips the handoff **request**, not just its use —
otherwise you would pay its cost while measuring its absence.

Every `cl stop` appends one line to
`~/.config/claude-session/rotation-log.tsv`: the mode asked, which layer
decided, how many sessions, how many handoffs landed, the **path each session
actually took and why** (a fallback shows up there, not as a different mode),
the **mode each session was asked for** beside its session id (so a `mixed` stop
still says which was which),
the compaction's `preTokens` / `postTokens`, and **every session's
context size at stop time** — the per-call cost rotation removes. Keeping each
size, rather than just a per-stop summary, is what lets the weekly figure be a
real median across sessions instead of an average of per-stop averages (which
would also weight a one-session stop like a ten-session one).

`cl rotate stats` groups by the Monday each week starts on:

```
WEEK FROM      MODE              CYCLES  SESSIONS  CTX MEDIAN  OVERRIDES
2026-09-28     handoff                5        30         62k          -
2026-10-05     resume                 5        30        181k          -
2026-10-12     resume->compact        5        30         24k          -
```

Rows written as `on` / `off` count as `handoff` / `resume`. A week whose mode
changed **once** (an upgrade, or `cl mode --default` mid-week) shows as `A->B` —
a clean before/after — and only a week whose modes interleave is `mixed`.

`CTX MEDIAN` is the median across every session stopped that week. A `~` prefix
means some rows predate the per-session figures, so only their own medians were
available and the number is approximate.

This reports the **mechanism, not money** — `cl` cannot see a bill. It tells you
how much context you were carrying each way, and how much work was in each week,
so a difference in spend can be attributed instead of guessed at. Alternate over
several weeks rather than one each: a single week's volume varies enough to swamp
the effect.

A week counts as clean **only when the stored policy decided every stop in it**.
Anything else sets `OVERRIDES=yes` — a per-session override, a `--no-handoff` or
`--require-handoff` on the command line, or a `CL_ROTATE` in the environment —
even when every session still rotated the same way, because the *decision* was no
longer uniform. So set an arm for a week with `cl mode --default`, and keep flags
and `CL_ROTATE` for one-offs you do not mind excluding.

The `HANDOFF` column in `cl` and `cl --list` shows each session's mode in short
form (`compact`, `handoff`, `fresh`, `resume`), with `↻` when a complete handoff
is already waiting — so `resume↻` means someone wrote one by hand for a session
that will not be asked for one, and the next stop will clear it. Codex rows show
`resume` or `fresh`, the only modes a Codex session can have, and never `↻`.

### Rotation hint

`cl --list` shows an approximate current context size per Claude session (last
known `input + cache_read + cache_creation` tokens from its transcript) and
flags a session `rotate` when that's over ~250k tokens or the transcript is
over ~7 days old — both the point past which `cl start` (full resume) costs
noticeably more per call than `cl start --fresh` (see
[docs/handoff.md](docs/handoff.md#3-rotation-hint-on-cl---list)). Codex rows
are left blank — their rollout format has no comparable usage figure.

### State history (recovery)

`cl start` deletes `state.json` once consumed, so a failed relaunch used to lose
the whole list. Now every `cl stop` (and every `cl start`, just before it clears
the file) banks a timestamped copy into `~/.config/claude-session/history/`,
keeping the newest 10. Only valid JSON is archived, so corruption never pollutes
the history. To recover after a bad start or a corrupted file:

```
cl restore        # copy the newest snapshot back to state.json
cl start          # bring the sessions back
```

`cl restore --list` shows every snapshot (newest first) with session count and
age; `cl restore <file>` restores a specific one (a bare filename resolves
against the history dir) in case the newest is bad. Restore archives the current
`state.json` first, so it can never lose the live list, and refuses a snapshot
that isn't valid JSON.

Even without the history, the list is fully reconstructable from your transcripts
(it is just name/id/cwd per named session) — the history simply makes recovery a
one-liner.

### Mid-task detection

Claude's TUI runs on the alternate screen buffer, so `tmux capture-pane` can't
see its output. `stop` instead inspects the pane's process tree: a `caffeinate`
wake-lock child (which `claude` spawns while working) or claude CPU over ~15%
marks the session busy. The signal is intentionally conservative — caffeinate's
timeout lingers a few minutes after work ends — so `stop` errs toward asking
rather than silently killing.

## How discovery works

Each session you `/rename` writes a `custom-title` record into its transcript at
`~/.claude/projects/*/*.jsonl`. `discover()` greps those records for the latest
title per session, skips any whose recorded working directory no longer exists,
and dedupes by name. (An older `agent-name` record exists only for a subset of
sessions, so it is deliberately **not** used — it would hide most named sessions.)

## cmux is not supported

Earlier versions ran agents natively inside [cmux](https://cmux.com) and
shipped a custom cmux sidebar. Both were **removed on 2026-10-20**: cmux added a
second launch host to nearly every path that starts or stops a session, and that
duplication had just produced a real bug — `cl start` exited from its cmux branch
before re-arming the coordination lanes. Run `cl` from iTerm2 or any terminal
with tmux. The full reasoning is in [DECISIONS.md](DECISIONS.md); the last
version with cmux support is recoverable from git history.

`install.sh --no-sidebars` is still accepted and ignored, so existing callers do
not break.

## Requirements

- macOS — the script uses BSD `stat -f %m` for transcript mtimes, and the
  installer uses Homebrew for dependencies.
- [Claude Code](https://claude.com/claude-code) — this resumes its sessions.
- Optional: `tmux` (persistent sessions), `fzf` (fuzzy picker), `jq` (`stop`/`start`/`restore`).

## License

[Apache-2.0](LICENSE) © Leon Katz
