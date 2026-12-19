# Which pull request belongs to an agent task?

**Renux can look up a branch’s PR. It cannot reliably identify a task’s PR across
stock Pi, Claude Code and Codex CLI from pane metadata alone.** A pane can stay in
checkout A (PR #132) while the agent works in linked checkout B (PR #224). A correct
lookup for A still gives the wrong answer for the task. Whether #132 has merged is
beside the point.

The distinction matters when the goal is to support any program without per-agent
integrations, custom builds, helpers, screen scraping, process tracking or upstream
changes. The [checks below](#checks) show two different Git operations that produce
identical pane metadata. The conclusion does not depend on ruling out undocumented
features in any one agent.

## What the pane tells us

- [Rex program status (OSC 7501)](https://www.superlogical.com/rex/docs/build/program-status)
  identifies a record within a terminal. `id` is optional, `app` names a program,
  `title` is a label and terminals must not interpret `msg` as structured data.
  Revision 0.4 defines no repository, worktree or PR key. Receivers must ignore
  unknown keys. Each report replaces its record; an omitted field does not carry over.
- [OSC 7](https://ghostty.org/docs/vt/osc/7) reports a directory for the terminal,
  not the target of a particular task. Renux reads `pwd` separately from status and
  selects the most urgent record for the pane ([reading block details](../src/rex/server.zig#L831-L882),
  [setting status](../src/rex/server.zig#L692-L704)). A task ID alone does not connect
  those two facts.
- [Git worktrees](https://git-scm.com/docs/git-worktree) can have different branches
  checked out at the same time. [Git `-C`](https://git-scm.com/docs/git) directs one
  invocation to a directory without moving the parent shell. Listing worktrees gives
  candidates, not the caller. Without an argument, [`gh pr view`](https://cli.github.com/manual/gh_pr_view)
  looks up the current branch. Providing a number, URL or branch changes the target;
  it does not establish which target the agent meant.

## What individual agents know

- **Pi 1.10.0:** The [interactive reporter](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/modes/interactive/program-status-reporter.ts#L100-L115)
  uses the session name as the message for normal working and done reports. The
  [OSC 7501 formatter](https://github.com/earendil-works/pi/blob/v1.10.0/packages/tui/src/program-status.ts#L47-L54)
  sends `state`, `app`, `kind` and `msg` as applicable. The [local shell backend](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/src/core/tools/bash.ts#L130-L146)
  pipes child output, so printing an escape sequence in a tool is not equivalent to
  writing it to the pane. [Extensions](https://github.com/earendil-works/pi/blob/v1.10.0/packages/coding-agent/docs/extensions.md#tool_call)
  can observe tool calls inside Pi.
- **Claude Code:** [Agent view](https://code.claude.com/docs/en/agent-view#pull-request-status)
  can link a session to several PRs. For some `gh` operations it uses the command’s
  captured output. After `gh pr checkout` or a push it looks up the branch with
  `gh pr view`. This is information from inside the session. The documented
  [`claude agents --json` fields](https://code.claude.com/docs/en/agent-view#list-sessions-as-json)
  include `cwd` and an optional `sessionId`, but do not list PRs. A configured
  [status line](https://code.claude.com/docs/en/statusline#available-data) can
  distinguish the launch directory, current directory and linked worktree.
- **Codex CLI:** [Hooks](https://developers.openai.com/codex/hooks/) expose `cwd`
  and `session_id`; `PreToolUse` adds `turn_id`, `tool_use_id` and tool input.
  The session directory and the target of a command such as `git -C B` can differ.

These are agent-specific interfaces, not a shared association between a Rex status
record and a PR. A private OSC 7501 extension can carry context **if the program
supplies it**. Extending the receiver alone cannot create that context.

## Checks

- **Two worktrees, one pane.** In a disposable Rex 1.0.0-snapshot.2912 session
  (server API 31, Git 2.56.1), a stand-in in A reported A via OSC 7 and a working
  task via OSC 7501. Child commands `git -C A branch --show-current` and
  `git -C B branch --show-current` returned `contractor` and `feed` respectively.
  Before and after each child exited, the full `program_status` array was identical
  and both `pwd` and `process.foreground.cwd` still pointed to A. These snapshots
  cannot distinguish the two cases. No GitHub lookup was involved.
- **Live versus late attachment.** In the same Rex build, extra OSC 7501 keys such
  as `url` and `dir` did not appear in `program_status` or status events. Formatting
  the terminal as VT did not recover the report. Unknown fields did reach the live
  [output stream](../src/rex/stream.zig#L346-L348) at [Term.write](../src/terminal/term.zig#L264-L266).
  A `done` report sent before attachment retained its title in status but its extra
  marker was not replayed to the client. The installed schema can be checked with
  `rex api describe com.superlogical.terminal.program_status --json`.
- **Ghostty.** The [Zig parser](https://github.com/ghostty-org/ghostty/blob/e95bed63330cc921f3cf2fe3d14e024396b09d43/src/terminal/osc/parsers/program_status.zig#L330-L343)
  retains the accepted body temporarily, but the [C callback](https://github.com/ghostty-org/ghostty/blob/e95bed63330cc921f3cf2fe3d14e024396b09d43/src/terminal/c/terminal.zig#L751-L783)
  exposes only known fields. An isolated test combined that callback with
  [`ghostty_terminal_vt_write_until`](https://github.com/ghostty-org/ghostty/blob/e95bed63330cc921f3cf2fe3d14e024396b09d43/include/ghostty/vt/terminal.h#L3407-L3539)
  to recover the original accepted bytes across 145 input chunk sizes. Cancelled
  and invalid-state examples did not trigger a report. This tests live parsing,
  not recovery after reconnecting.

The probes used synthetic programs. Pi source was checked at 1.10.0. Local CLI help
for Claude Code 2.1.351 and Codex CLI 0.167.1 confirmed worktree launch options;
their session and hook interfaces were checked against first-party documentation,
not live agent sessions.

## Recommendation

Label a branch lookup **Checkout PR** and show the branch it came from. Keep merged
and closed PRs. Reserve a task-level link for an explicit association, such as a PR
the user selects on that card or one the program declares for that task. A link an
agent merely displays could be a PR it is comparing or reviewing. Verifying that the
PR exists in the repository does not resolve that ambiguity.
