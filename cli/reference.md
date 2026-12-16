# CLI reference

<!-- Generated from the clap definitions in cli/src by the `cli_reference` test. Do not edit by hand. -->

Every built-in `decknix` command and its flags. Extensions registered through
`extensions.json` are listed by `decknix help` on each machine and are not shown here.

## `decknix`

```text
The Decknix Framework CLI

Usage: decknix [COMMAND]

Commands:
  update              Update flake inputs
  switch              Switch system configuration
  wt                  Manage git worktrees
  session             Find, create, and resume Claude sessions (workspace + tag aware)
  repos               Keep local clones fresh: fetch + fast-forward each repo's default branch
  hub                 Settings the decknix-hub daemon reads at runtime (no rebuild needed)
  secrets             Store credentials in the OS keychain (never inside ~/.config/decknix)
  login               Check status of and perform logins across core and org tools
  install             Install decknix with a tiered adoption plan
  adopt               Adopt or remove a tier or component in ~/.config/decknix/adoption.toml
  uninstall           Uninstall a tier, component, or the full decknix system
  doctor              Verify decknix health or scan for leftover artifacts (--leftovers)
  brew                Read-only Homebrew audit helper (classifies leaves and casks as duplicate, migratable, or keep)
  router              Model-free event router for role-specialised agent lanes (shipper, shepherd, builder, verifier, coordinator)
  llm                 Continuous local LLM distillation, corpus harvesting, and shadow confidence tracking
  inputs              Inspect flake input drift vs upstream and run policy-driven lockfile updates (`live`, `scheduled`, `notify`, `pinned`)
  bus                 Agent Conductor local EventBus (Kafka-shaped SQLite WAL topics, threads, channels & DecisionCards)
  pipeline            Declarative Phased Pipeline DAG Engine (fan-out, barrier joins, bounded loops, human gates, Mermaid overview)
  conductor           Agent Conductor Topic Composer & 3-Tier Hybrid Worker Pool (CLI, local MLX, ephemeral/warm agents)
  pull-local-changes  Pull local changes to agent skills/commands back into repositories
  help

Options:
  -h, --help
          Print help
```

## `decknix update`

```text
Update flake inputs

Usage: decknix update [INPUT]

Arguments:
  [INPUT]
          Specific input to update

Options:
  -h, --help
          Print help
```

## `decknix switch`

```text
Switch system configuration

Usage: decknix switch [OPTIONS]

Options:
      --dry-run
          Build only — don't activate (uses darwin-rebuild build instead of switch)

      --force
          Bypass the preflight equality check and always run darwin-rebuild switch. Useful when you want to re-run activation scripts even though the built system derivation is already the currently-active one

      --override <INPUT=PATH>
          Override flake input(s) with local paths (repeatable, INPUT=PATH). Example: --override decknix=~/Code/me/decknix --override my-org=~/Code/my-org/my-org-config

      --no-overrides
          Ignore the [switch.overrides] table in ~/.config/decknix/settings.toml. Only overrides supplied on the CLI (if any) will be applied, so the switch resolves against the published flake inputs

      --restart-emacs
          Also restart the Emacs daemon and bring every window and agent session back: saves the layout first, switches, restarts the daemon (only if the switch succeeded and Emacs is behind the profile), opens a frame, restores without prompting and prints what came back

      --warm
          Pre-build the system derivation unprivileged and cache its store path (~/.local/state/decknix/switch-warm.json) so the next `decknix switch` prompts for sudo immediately and activates without re-evaluating Nix

  -h, --help
          Print help
```

## `decknix wt`

```text
Manage git worktrees

Usage: decknix wt <COMMAND>

Commands:
  list                List all worktrees from the registry
  refresh             Re-probe worktrees and update the cache
  prune-metadata      Prune git worktree metadata (only)
  prune               Expunge stale worktrees (full sweep: directory + branch + metadata + fork-remotes)
  clean-fork-remotes  Sweep orphan fork remotes
  registry            Dump the registry
  audit               Dry-run report: stale / dirty / orphan-fork / branch-deleted-upstream
  orphans             List worktrees whose upstream branch has been deleted
  finished            Remove worktrees whose PR is merged or closed (by GitHub's PR state)
  clean               Clean up old merged worktrees

Options:
  -h, --help
          Print help
```

## `decknix wt list`

```text
List all worktrees from the registry

Usage: decknix wt list [OPTIONS]

Options:
      --repo <REPO>
          Filter by owner/repo

  -h, --help
          Print help
```

## `decknix wt refresh`

```text
Re-probe worktrees and update the cache

Usage: decknix wt refresh [OPTIONS]

Options:
      --repo <REPO>
          Specific repo to refresh

  -h, --help
          Print help
```

## `decknix wt prune-metadata`

```text
Prune git worktree metadata (only)

Usage: decknix wt prune-metadata [OPTIONS]

Options:
      --repo <REPO>
          Specific repo to prune metadata

  -h, --help
          Print help
```

## `decknix wt prune`

```text
Expunge stale worktrees (full sweep: directory + branch + metadata + fork-remotes)

Usage: decknix wt prune [OPTIONS]

Options:
      --apply
          Actually perform the deletion

      --paths-file <PATHS_FILE>
          Only include these worktree paths (file with one path per line)

      --safe-delete-branch
          Use 'git branch -d' instead of '-D'

      --force
          Pass --force to 'git worktree remove' (removes a dirty or locked worktree)

  -r, --regex <REGEX>
          Regex matched against repo identifier or worktree path

      --older-than <OLDER_THAN>
          Only include worktrees whose mtime is older than this (e.g. 7d, 12h, 30m)

  -h, --help
          Print help
```

## `decknix wt clean-fork-remotes`

```text
Sweep orphan fork remotes

Usage: decknix wt clean-fork-remotes [OPTIONS]

Options:
      --dry-run
          Don't actually delete

  -h, --help
          Print help
```

## `decknix wt registry`

```text
Dump the registry

Usage: decknix wt registry [OPTIONS]

Options:
      --json
          Output in JSON format

  -h, --help
          Print help
```

## `decknix wt audit`

```text
Dry-run report: stale / dirty / orphan-fork / branch-deleted-upstream

Usage: decknix wt audit [OPTIONS]

Options:
      --json
          Output in JSON format

  -r, --regex <REGEX>
          Regex matched against repo identifier or worktree path

      --older-than <OLDER_THAN>
          Only include worktrees whose mtime is older than this (e.g. 7d, 12h, 30m)

      --clean
          Remove matching worktrees (use --apply to actually delete; otherwise dry-run)

      --apply
          Actually perform the deletion (only meaningful with --clean)

  -h, --help
          Print help
```

## `decknix wt orphans`

```text
List worktrees whose upstream branch has been deleted

Usage: decknix wt orphans [OPTIONS]

Options:
      --json
          Output in JSON format

  -r, --regex <REGEX>
          Regex matched against repo identifier or worktree path

      --older-than <OLDER_THAN>
          Only include worktrees whose mtime is older than this (e.g. 7d, 12h, 30m)

      --clean
          Remove matching orphan worktrees (use --apply to actually delete)

      --apply
          Actually perform the deletion (only meaningful with --clean)

  -h, --help
          Print help
```

## `decknix wt finished`

```text
Remove worktrees whose PR is merged or closed (by GitHub's PR state)

Covers review worktrees (`pr-N`, detached) and squash- or rebase-merged or closed PRs of your own, which the git-based verbs cannot see.  Keeps anything with uncommitted changes, commits not in the PR, or an open session.  Previews unless --apply is given.

Usage: decknix wt finished [OPTIONS]

Options:
      --json
          Output the plan as JSON

  -r, --regex <REGEX>
          Regex matched against repo identifier or worktree path

      --older-than <OLDER_THAN>
          Only include worktrees whose mtime is older than this (e.g. 7d, 12h, 30m)

      --apply
          Actually remove the worktrees marked for removal

  -h, --help
          Print help (see a summary with '-h')
```

## `decknix wt clean`

```text
Clean up old merged worktrees

Usage: decknix wt clean [OPTIONS]

Options:
  -r, --regex <REGEX>
          Regex matched against repo identifier or worktree path

      --older-than <OLDER_THAN>
          Only include worktrees whose mtime is older than this (e.g. 7d, 12h, 30m)

      --orphans
          Restrict to orphan worktrees (upstream branch deleted), ignoring --older-than default

      --apply
          Actually perform the deletion

  -h, --help
          Print help
```

## `decknix session`

```text
Find, create, and resume Claude sessions (workspace + tag aware)

Usage: decknix session <COMMAND>

Commands:
  list      List sessions in a workspace (default: current directory)
  find      Find sessions by tag(s), buffer name, id or id prefix, or workspace; live first. Lists every match; on a miss, the closest sessions
  status    Show what a live session is doing: state, busy time, last activity, current tool, closing text, queue
  send      Send a message to a live session (delivered by the Emacs dispatch receiver)
  spawn     Start a lane in Emacs in the background, or report the live session already carrying these tags, or resume the saved one (idempotent)
  retire    Quit one live lane once it is idle; its saved record stays, so a later spawn with the same tags resumes it
  dispatch  Inspect or switch the Emacs dispatch receiver
  message   Show a sent message's receipt chain (queued, delivered, answered, or why not)
  watch     Block until messages are delivered or answered (run it in the background)
  inbox     Notices about messages this session sent with --notify
  archive   Archive matching sessions: compress + index, then remove the original
  restore   Restore an archived session (decompress back to its original location)
  gc        Apply the retention policy: archive stale sessions, trash very old archives
  resume    Resume a session (exec into the agent by default)
  new       Start a new session (exec into the agent by default)
  tag       Add or remove tags on a session's conversation
  link-pr   Link a GitHub PR to a session's conversation, as the sidebar's "linked PRs" (idempotent: an existing link of that PR is kept)
  tags      List every tag with its session count, live count and sessions; spellings that differ only in case or separators are grouped
  engines   List available engine rooms (capability/cost tiers) and live quota status

Options:
  -h, --help
          Print help
```

## `decknix session list`

```text
List sessions in a workspace (default: current directory)

Usage: decknix session list [OPTIONS]

Options:
      --agent <AGENT>
          Which agent(s): claude, auggie, pi, or all

          [default: all]

      --workspace <WORKSPACE>
          Workspace to list (default: current directory, or every workspace when --tag or --grep is given)

      --all
          List across every workspace instead of just one

      --tag <TAGS>
          Only sessions carrying this tag (repeatable or comma-separated; all must match; case, `#`, separators and leading zeros are ignored)

      --grep <GREP>
          Only sessions whose transcript matches this regex

      --since <SINCE>
          Only sessions touched within this window (e.g. 7d, 12h, 30m)

      --limit <LIMIT>
          Cap the number of rows

      --archived
          Show only archived sessions (from the compressed archive index)

      --include-archived
          Include archived sessions alongside active ones

      --json
          Emit JSON instead of aligned columns

      --live
          List the sessions live in Emacs right now, with their state (working, background, asking, idle, ...), from the exported state files

  -h, --help
          Print help
```

## `decknix session find`

```text
Find sessions by tag(s), buffer name, id or id prefix, or workspace; live first. Lists every match; on a miss, the closest sessions

Usage: decknix session find [OPTIONS] <QUERY>...

Arguments:
  <QUERY>...
          Tags (`lane-04,PLAT-1342`, `lane-04/PLAT-1342`, or several words, all must match), a buffer name, an id or 6+ char id prefix, or a path

Options:
      --live
          Live sessions only (exit 22 when only saved sessions match)

      --all
          Live and saved sessions together (default: saved only when no live one matches)

      --id
          Print only the full id of the single match (exit 21 when ambiguous)

      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session status`

```text
Show what a live session is doing: state, busy time, last activity, current tool, closing text, queue

Usage: decknix session status [OPTIONS] <TARGET>

Arguments:
  <TARGET>
          Session id, id prefix, buffer name, or tag(s) only one live session carries

Options:
      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session send`

```text
Send a message to a live session (delivered by the Emacs dispatch receiver)

Usage: decknix session send [OPTIONS] <TARGET>

Arguments:
  <TARGET>
          Session id, id prefix, buffer name, or tag(s) only one live session carries

Options:
  -m, --message <MESSAGE>
          The message text

      --message-file <MESSAGE_FILE>
          Read the message from a file

      --stdin
          Read the message from stdin

      --when <WHEN>
          idle: deliver when the session's turn ends (default); now: only if idle, else print its state and exit 13; interrupt: cancel its turn first (needs --reason, subject to the interrupt policy)

          [default: idle]

      --ttl <TTL>
          Expiry (e.g. 30m, 24h, 7d). Defaults: idle 24h, interrupt 1h, now 60s

      --from <FROM>
          Sender session id (default: $DECKNIX_SESSION_ID or $CLAUDE_CODE_SESSION_ID)

      --reason <REASON>
          Why; shown in the receiving session's transcript (required for interrupt)

      --engine <ENGINE>
          Engine room tier to switch the target lane to before sending (e.g. flagship/v12, workhorse/v8, fast/v6, vertex, codex, utility/v4, local)

      --model <MODEL>
          Model to switch the target lane to before sending (overrides --engine)

      --notify
          Leave notices in the sender's inbox on delivered, answered and failure

      --wait-receipt <SECS>
          Wait up to this many seconds for delivery (or a refusal)

      --force
          Queue even when the receiver looks off (it refuses requests older than its arming) or the full id names no live session

      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session spawn`

```text
Start a lane in Emacs in the background, or report the live session already carrying these tags, or resume the saved one (idempotent)

Usage: decknix session spawn [OPTIONS] --workspace <WORKSPACE> --tag <TAGS> [-- <BRIEF>...]

Arguments:
  [BRIEF]...
          The brief (everything after `--`)

Options:
      --workspace <WORKSPACE>
          Workspace directory the session starts in (must exist)

      --tag <TAGS>
          Tags the lane carries (comma-separated or repeated); all must match for an existing session to count as this lane

      --engine <ENGINE>
          Engine room tier (flagship/v12, workhorse/v8, fast/v6, vertex, vertex-fast, utility/v4, codex, codex-fast, local)

      --agent <AGENT>
          Which agent: claude, auggie or pi (defaults to --engine's agent, else claude)

      --name <NAME>
          Buffer name (default: the tags joined with `/`)

      --model <MODEL>
          Model the session starts on (defaults to --engine's model)

      --mode <MODE>
          Permission/session mode (e.g. Claude `auto` or `bypassPermissions`)

      --thinking <THINKING>
          Thinking level for Pi sessions (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`)

      --brief-file <BRIEF_FILE>
          Read the brief (the first message) from a file

      --stdin
          Read the brief from stdin

      --queue
          Write the request even while the receiver is off; it runs after `decknix session dispatch on --release-queued`

      --no-resume
          Start a fresh session even when a saved one carries the tags

      --wait <SECS>
          Seconds to wait for the session id (0: print the request id and return)

          [default: 180]

      --ttl <TTL>
          Request expiry (e.g. 30m, 1h, max 24h)

          [default: 1h]

      --from <FROM>
          Sender session id (default: $DECKNIX_SESSION_ID or $CLAUDE_CODE_SESSION_ID)

      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session retire`

```text
Quit one live lane once it is idle; its saved record stays, so a later spawn with the same tags resumes it

Usage: decknix session retire [OPTIONS] <TARGET>

Arguments:
  <TARGET>
          Full session id, buffer name, or the exact tags only it carries

Options:
      --reason <REASON>
          Why; recorded with the request

      --force
          Do not wait for the turn to end (unsent typed input still refuses)

      --wait <SECS>
          Seconds to wait for the outcome

          [default: 60]

      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session dispatch`

```text
Inspect or switch the Emacs dispatch receiver

Usage: decknix session dispatch <COMMAND>

Commands:
  status  Is the Emacs dispatch receiver on? Heartbeat age, who armed it, whether the control watcher runs, lanes against the spawn cap, request counts (exit 0 on, 14 off, 15 no fresh heartbeat)
  on      Turn the receiver on through the control watcher (ask the human first)
  off     Turn the receiver off; waiting messages are settled `not-sent`

Options:
  -h, --help
          Print help
```

## `decknix session dispatch status`

```text
Is the Emacs dispatch receiver on? Heartbeat age, who armed it, whether the control watcher runs, lanes against the spawn cap, request counts (exit 0 on, 14 off, 15 no fresh heartbeat)

Usage: decknix session dispatch status [OPTIONS]

Options:
      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session dispatch on`

```text
Turn the receiver on through the control watcher (ask the human first)

Usage: decknix session dispatch on [OPTIONS]

Options:
      --release-queued
          Also release spawns queued with `spawn --queue` before arming

      --wait <SECS>
          Seconds to wait for the watcher to apply it

          [default: 15]

  -h, --help
          Print help
```

## `decknix session dispatch off`

```text
Turn the receiver off; waiting messages are settled `not-sent`

Usage: decknix session dispatch off [OPTIONS]

Options:
      --wait <SECS>
          Seconds to wait for the watcher to apply it

          [default: 15]

  -h, --help
          Print help
```

## `decknix session message`

```text
Show a sent message's receipt chain (queued, delivered, answered, or why not)

Usage: decknix session message [OPTIONS] <ID>

Arguments:
  <ID>
          Message id printed by `send`

Options:
      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session watch`

```text
Block until messages are delivered or answered (run it in the background)

Usage: decknix session watch [OPTIONS] [IDS]...

Arguments:
  [IDS]...
          Message ids printed by `send`

Options:
      --until <UNTIL>
          delivered or answered

          [default: answered]

      --timeout <TIMEOUT>
          Give up after this long (e.g. 30m, 2h)

          [default: 2h]

      --json
          Emit JSON lines

  -h, --help
          Print help
```

## `decknix session inbox`

```text
Notices about messages this session sent with --notify

Usage: decknix session inbox [OPTIONS]

Options:
      --session <SESSION>
          Whose inbox (default: $DECKNIX_SESSION_ID or $CLAUDE_CODE_SESSION_ID)

      --json
          Emit JSON

      --clear
          Remove the notices shown

  -h, --help
          Print help
```

## `decknix session archive`

```text
Archive matching sessions: compress + index, then remove the original

Usage: decknix session archive [OPTIONS]

Options:
      --agent <AGENT>
          Which agent(s): claude, auggie, pi, or all

          [default: all]

      --older-than <OLDER_THAN>
          Only sessions older than this (e.g. 4w, 3mo, 30d). Default: [session].archive_after

      --larger-than <LARGER_THAN>
          Only sessions larger than this (e.g. 50M, 500k)

      --tag <TAGS>
          Only sessions carrying this tag (repeatable; all must match)

      --workspace <WORKSPACE>
          Only sessions in this workspace

      --from <FROM>
          Ingest session files from this directory instead of the agent's live dir

      --dry-run
          Show what would be archived without doing it

      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session restore`

```text
Restore an archived session (decompress back to its original location)

Usage: decknix session restore [OPTIONS] <ID>

Arguments:
  <ID>
          Session id or unique prefix

Options:
      --agent <AGENT>
          Which agent(s) to search: claude, auggie, pi, or all

          [default: all]

      --json
          Emit the restored session as JSON (id, provider, restoredPath, workspace, tags) so callers (e.g. the Emacs picker) can act on it

  -h, --help
          Print help
```

## `decknix session gc`

```text
Apply the retention policy: archive stale sessions, trash very old archives

Usage: decknix session gc [OPTIONS]

Options:
      --dry-run
          Show the plan without changing anything

      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix session resume`

```text
Resume a session (exec into the agent by default)

Usage: decknix session resume [OPTIONS] [ID]

Arguments:
  [ID]
          Session id or unique prefix; else tag(s) or a buffer name only one session carries

Options:
      --agent <AGENT>
          Which agent(s) to resolve within: claude, auggie, pi, or all

          [default: all]

      --tag <TAGS>
          Resume the latest session carrying this tag (repeatable; all must match)

      --last
          Resume the most recently touched session in scope

      --workspace <WORKSPACE>
          Workspace to resolve within (default: current directory)

      --all
          Resolve across every workspace

  -n, --print
          Print the resolved command instead of exec-ing it

  -h, --help
          Print help
```

## `decknix session new`

```text
Start a new session (exec into the agent by default)

Usage: decknix session new [OPTIONS] [-- <PROMPT>...]

Arguments:
  [PROMPT]...
          Initial prompt (everything after `--`)

Options:
      --agent <AGENT>
          Which agent: claude, auggie or pi

          [default: claude]

      --tag <TAGS>
          Pre-tag the conversation (requires an initial prompt to key it)

      --workspace <WORKSPACE>
          Workspace to start in (default: current directory)

      --model <MODEL>
          Per-conversation model override

      --thinking <THINKING>
          Thinking level for Pi sessions (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`)

  -n, --print
          Print the resolved command instead of exec-ing it

  -h, --help
          Print help
```

## `decknix session tag`

```text
Add or remove tags on a session's conversation

Usage: decknix session tag [OPTIONS] <ID>

Arguments:
  <ID>
          Session id or unique prefix; else tag(s) or a buffer name only one session carries

Options:
      --agent <AGENT>
          Which agent(s) to resolve within: claude, auggie, pi, or all

          [default: all]

      --add <ADD>
          Tag to add (repeatable)

      --remove <REMOVE>
          Tag to remove (repeatable)

  -h, --help
          Print help
```

## `decknix session link-pr`

```text
Link a GitHub PR to a session's conversation, as the sidebar's "linked PRs" (idempotent: an existing link of that PR is kept)

Usage: decknix session link-pr [OPTIONS] <SESSION> <URL>

Arguments:
  <SESSION>
          Session id or unique prefix; else tag(s) or a buffer name only one session carries

  <URL>
          The PR URL (https://github.com/OWNER/REPO/pull/N)

Options:
      --agent <AGENT>
          Which agent(s) to resolve within: claude, auggie, pi, or all

          [default: all]

      --added <ADDED>
          Provenance recorded on the link: auto, hook or manual

          [default: auto]

  -h, --help
          Print help
```

## `decknix session tags`

```text
List every tag with its session count, live count and sessions; spellings that differ only in case or separators are grouped

Usage: decknix session tags [OPTIONS]

Options:
      --live
          Only tags carried by live sessions

      --json
          Emit JSON instead of aligned columns

  -h, --help
          Print help
```

## `decknix session engines`

```text
List available engine rooms (capability/cost tiers) and live quota status

Usage: decknix session engines [OPTIONS]

Options:
      --json
          Emit JSON

  -h, --help
          Print help
```

## `decknix repos`

```text
Keep local clones fresh: fetch + fast-forward each repo's default branch

Usage: decknix repos <COMMAND>

Commands:
  sync      Fetch + fast-forward the default branch of every clone in the configured workspaces (never touches dirty trees or the checked-out feature branch)
  fix-lock  Remove an abandoned `.git/index.lock', but only when it is provably abandoned: older than the staleness threshold AND with no git process live in the repo. Refuses otherwise, because deleting a live lock corrupts the index of whatever holds it
  list      List the clones that `sync` would consider, with current branch + status. Local only — does not touch the network

Options:
  -h, --help
          Print help
```

## `decknix repos sync`

```text
Fetch + fast-forward the default branch of every clone in the configured workspaces (never touches dirty trees or the checked-out feature branch)

Usage: decknix repos sync [OPTIONS]

Options:
      --workspace <[ORG=]PATH>
          Workspace root(s) to scan (repeatable). Accepts `PATH` or `org=PATH`. Defaults to the `[repos].workspaces` setting

      --org <ORG>
          Only sync clones under the workspace labelled with this org

      --dry-run
          Report what would happen without fetching or updating anything

      --json
          Emit machine-readable JSON instead of a human summary

      --jobs <JOBS>
          Max concurrent repos (default: min(8, CPUs))

      --depth <DEPTH>
          Directory depth to scan under each root for `.git` clones (default 2)

      --only <NAME>
          Only sync clones whose directory name or path contains this string. Lets the sidebar retry one repo after clearing a lock, instead of waiting up to the 3h launchd interval for the whole sweep

  -h, --help
          Print help
```

## `decknix repos fix-lock`

```text
Remove an abandoned `.git/index.lock', but only when it is provably abandoned: older than the staleness threshold AND with no git process live in the repo. Refuses otherwise, because deleting a live lock corrupts the index of whatever holds it

Usage: decknix repos fix-lock [OPTIONS] <PATH>

Arguments:
  <PATH>
          Repository path (the working tree, not the `.git' dir)

Options:
      --older-than <OLDER_THAN>
          Seconds after which a lock counts as abandoned

          [default: 3600]

      --dry-run
          Report the decision without removing anything

      --json
          Emit machine-readable JSON

  -h, --help
          Print help
```

## `decknix repos list`

```text
List the clones that `sync` would consider, with current branch + status. Local only — does not touch the network

Usage: decknix repos list [OPTIONS]

Options:
      --workspace <[ORG=]PATH>


      --org <ORG>


      --depth <DEPTH>


      --json


  -h, --help
          Print help
```

## `decknix hub`

```text
Settings the decknix-hub daemon reads at runtime (no rebuild needed)

Usage: decknix hub <COMMAND>

Commands:
  jira-projects  Show or set the Jira project keys the Tasks section lists

Options:
  -h, --help
          Print help
```

## `decknix hub jira-projects`

```text
Show or set the Jira project keys the Tasks section lists

Usage: decknix hub jira-projects [OPTIONS] [KEYS]...

Arguments:
  [KEYS]...
          Project keys (space- or comma-separated); omit to show the current value

Options:
      --clear
          Remove the override and go back to the Nix-configured default

      --pick-up
          Act on the projects offered to pick up (`pick_up_projects`) instead

  -h, --help
          Print help
```

## `decknix secrets`

```text
Store credentials in the OS keychain (never inside ~/.config/decknix)

Usage: decknix secrets <COMMAND>

Commands:
  set      Store a secret, reading the value from stdin (or a hidden prompt on a terminal)
  get      Print a secret to stdout (no trailing newline unless stdout is a terminal)
  list     List the secrets known for an org and whether each is set (never values)
  rm       Remove a secret from the backend
  exec     Run a command with the named secrets in ITS environment only
  backend  Show the backend and keychain service an org uses
  migrate  Move raw secret files out of ~/.config/decknix into the backend

Options:
  -h, --help
          Print help
```

## `decknix secrets set`

```text
Store a secret, reading the value from stdin (or a hidden prompt on a terminal)

Usage: decknix secrets set [OPTIONS] <NAME>

Arguments:
  <NAME>


Options:
      --org <ORG>
          Org the secret belongs to (default $DECKNIX_SECRETS_ORG, else `local`)

  -h, --help
          Print help
```

## `decknix secrets get`

```text
Print a secret to stdout (no trailing newline unless stdout is a terminal)

Usage: decknix secrets get [OPTIONS] <NAME>

Arguments:
  <NAME>


Options:
      --org <ORG>


      --no-legacy
          Do not fall back to the deprecated file inside ~/.config/decknix

  -h, --help
          Print help
```

## `decknix secrets list`

```text
List the secrets known for an org and whether each is set (never values)

Usage: decknix secrets list [OPTIONS]

Options:
      --org <ORG>


  -h, --help
          Print help
```

## `decknix secrets rm`

```text
Remove a secret from the backend

Usage: decknix secrets rm [OPTIONS] <NAME>

Arguments:
  <NAME>


Options:
      --org <ORG>


  -h, --help
          Print help
```

## `decknix secrets exec`

```text
Run a command with the named secrets in ITS environment only

Usage: decknix secrets exec [OPTIONS] --secret <[VAR=]NAME> -- <COMMAND>...

Arguments:
  <COMMAND>...
          The command and its arguments, after `--`

Options:
      --org <ORG>


      --secret <[VAR=]NAME>
          Secret to inject, as NAME (variable NAME upper-snake-cased) or VAR=NAME; repeatable

  -h, --help
          Print help
```

## `decknix secrets backend`

```text
Show the backend and keychain service an org uses

Usage: decknix secrets backend [OPTIONS]

Options:
      --org <ORG>


  -h, --help
          Print help
```

## `decknix secrets migrate`

```text
Move raw secret files out of ~/.config/decknix into the backend

Usage: decknix secrets migrate [OPTIONS] --org <ORG>

Options:
      --org <ORG>
          Org to migrate; reads ~/.config/decknix/<org>/secrets/ by default

      --file <[NAME=]PATH>
          Also migrate one file, as PATH (name = file name) or NAME=PATH; repeatable

      --env-file <PATH>
          Also migrate a KEY=value env file; each KEY becomes a kebab-case name

      --keep
          Keep the old files after a verified copy

      --overwrite
          Replace a value already in the backend that differs from the file

      --dry-run
          Report what would move without writing or deleting anything

  -h, --help
          Print help
```

## `decknix login`

```text
Check status of and perform logins across core and org tools

Usage: decknix login [OPTIONS] [TARGETS]...

Arguments:
  [TARGETS]...
          Specific login target(s) to check or authenticate (e.g. `gcloud`, `kargo-au`). When omitted (and neither --expired nor --all is given), shows status for all targets

Options:
  -s, --status
          Check login status only without running interactive login commands

  -e, --expired
          Run interactive login for all currently expired / signed-out targets

  -a, --all
          Run interactive login for all matching targets

      --org <ORG>
          Filter targets by organisation name (e.g. `core` or `example-org`)

      --json
          Output status in JSON format

  -h, --help
          Print help
```

## `decknix install`

```text
Install decknix with a tiered adoption plan

Usage: decknix install [OPTIONS]

Options:
      --tier <TIER>
          Target adoption tier (1..5)

      --with <COMPONENT>
          Enable specific component(s) (framework `<name>` or `org.<name>`)

      --without <COMPONENT>
          Disable specific component(s) (framework `<name>` or `org.<name>`)

      --org <ORG>
          Optional org overlay flake reference (e.g. `git+ssh://git@github.com/org/config`)

      --dry-run
          Show the execution plan without making any changes

  -y, --yes
          Accept the plan without prompting

      --no-verify
          Skip running `decknix doctor` after switching

      --user <USER>
          Override primary username

      --host <HOST>
          Override system hostname

      --json
          Output the plan as JSON

  -h, --help
          Print help
```

## `decknix adopt`

```text
Adopt or remove a tier or component in ~/.config/decknix/adoption.toml

Usage: decknix adopt [OPTIONS] [TARGET]

Arguments:
  [TARGET]
          Tier number (`1`..`5`) or component name (`linux-builder`, `org.services`, etc.)

Options:
      --tier <TIER>
          Set adoption tier (`1`..`5`)

      --with <COMPONENT>
          Enable component(s)

      --without <COMPONENT>
          Disable component(s)

      --remove
          Remove/disable the positional `target` component

      --dry-run
          Show the change plan without modifying `adoption.toml` or switching

  -y, --yes
          Skip interactive confirmation

      --no-switch
          Write `adoption.toml` without running `decknix switch`

      --json
          Output plan in JSON format

  -h, --help
          Print help
```

## `decknix uninstall`

```text
Uninstall a tier, component, or the full decknix system

Usage: decknix uninstall [OPTIONS]

Options:
      --tier <TIER>
          Lower adoption to `<tier - 1>` (e.g. `--tier 4` removes tier 4+ layers, keeping tier 3)

      --component <COMPONENT>
          Remove a single component (and any components that depend on it)

      --all
          Full uninstall of decknix and nix-darwin

      --nix
          With `--all`, also run `/nix/nix-installer uninstall`

      --dry-run
          Preview the ordered uninstall plan without modifying the system

  -y, --yes
          Confirm execution without interactive prompt

      --purge-state
          Also remove runtime session/board state (`~/.config/decknix/agent-sessions.json`, etc.)

      --purge-secrets
          Also remove stored secrets in `decknix secrets`

      --json
          Output the plan as JSON

  -h, --help
          Print help
```

## `decknix doctor`

```text
Verify decknix health or scan for leftover artifacts (--leftovers)

Usage: decknix doctor [OPTIONS]

Options:
      --leftovers
          Scan for leftover artifacts across `/etc`, LaunchAgents/Daemons, `~/Applications/Nix Apps`, and `agentSync`

      --json
          Output results in JSON format

  -h, --help
          Print help
```

## `decknix brew`

```text
Read-only Homebrew audit helper (classifies leaves and casks as duplicate, migratable, or keep)

Usage: decknix brew <COMMAND>

Commands:
  audit  Read-only audit of Homebrew leaves and casks (classifies duplicate, migratable, keep)

Options:
  -h, --help
          Print help
```

## `decknix brew audit`

```text
Read-only audit of Homebrew leaves and casks (classifies duplicate, migratable, keep)

Usage: decknix brew audit [OPTIONS]

Options:
      --json
          Output the audit report in JSON format

  -h, --help
          Print help
```

## `decknix router`

```text
Model-free event router for role-specialised agent lanes (shipper, shepherd, builder, verifier, coordinator)

Usage: decknix router <COMMAND>

Commands:
  tick     Run a single event-router poll cycle over hub feeds and live session state
  summary  Show daily summary of routed/shadowed events by rule and target role
  status   Show router configuration, mode, kill switches, and persisted state count
  daemon   Run the event router continuously at a fixed poll interval
  ack      Acknowledge or snooze a PR/stage alert so it stops re-firing until state changes or expiry
  acks     List or prune active acknowledgements

Options:
  -h, --help
          Print help
```

## `decknix router tick`

```text
Run a single event-router poll cycle over hub feeds and live session state

Usage: decknix router tick [OPTIONS]

Options:
      --mode <MODE>
          Override operating mode (`shadow`, `assist`, `active`)

          [possible values: shadow, assist, active]

      --dry-run
          Evaluate and print transitions without sending messages or updating state

      --json
          Output results in JSON format

  -h, --help
          Print help
```

## `decknix router summary`

```text
Show daily summary of routed/shadowed events by rule and target role

Usage: decknix router summary [OPTIONS]

Options:
      --json
          Output summary in JSON format

  -h, --help
          Print help
```

## `decknix router status`

```text
Show router configuration, mode, kill switches, and persisted state count

Usage: decknix router status [OPTIONS]

Options:
      --json
          Output status in JSON format

  -h, --help
          Print help
```

## `decknix router daemon`

```text
Run the event router continuously at a fixed poll interval

Usage: decknix router daemon [OPTIONS]

Options:
      --interval <INTERVAL>
          Poll interval in seconds (default from router.json, or 60s)

  -h, --help
          Print help
```

## `decknix router ack`

```text
Acknowledge or snooze a PR/stage alert so it stops re-firing until state changes or expiry

Usage: decknix router ack [OPTIONS] <SUBJECT>

Arguments:
  <SUBJECT>
          Subject (`owner/repo#N` or `owner/repo:stage`)

Options:
      --rule <RULE>
          Optional rule ID to scope the acknowledgement (e.g. `pr.approved_with_comments`, `kargo.prd_ready`)

      --sha <SHA>
          Optional head SHA / commit to scope the acknowledgement

      --stage <STAGE>
          Optional Kargo stage name (e.g. `au-prd`, `uk-prd`) to mark not-applicable / snoozed

      --reason <REASON>
          Short reason for the acknowledgement (e.g. "rendered chart identical", "non-blocking nit replied")

          [default: acknowledged]

      --until <UNTIL>
          Snooze duration (`24h`, `7d`, `forever`; default: `forever` until SHA/state changes)

          [default: forever]

  -h, --help
          Print help
```

## `decknix router acks`

```text
List or prune active acknowledgements

Usage: decknix router acks [OPTIONS]

Options:
      --clear <CLEAR>
          Remove an acknowledgement matching this subject (or `all` to clear all)

      --json
          Output JSON format

  -h, --help
          Print help
```

## `decknix llm`

```text
Continuous local LLM distillation, corpus harvesting, and shadow confidence tracking

Usage: decknix llm <COMMAND>

Commands:
  harvest      Harvest secret-scrubbed training pairs from PR reviews, dispatch receipts, and transcripts
  train        Train a local MLX LoRA adapter on Apple Silicon from harvested datasets
  serve        Serve the base model (and active LoRA adapter if trained) via OpenAI-compatible mlx_lm.server
  shadow-eval  Run a shadow evaluation batch against the live local server over valid.jsonl
  status       Show local LLM server health, corpus counts, and per-task shadow confidence
  eval-record  Record a shadow evaluation or local offload result and refresh llm-confidence.json

Options:
  -h, --help
          Print help
```

## `decknix llm harvest`

```text
Harvest secret-scrubbed training pairs from PR reviews, dispatch receipts, and transcripts

Usage: decknix llm harvest [OPTIONS]

Options:
      --since-days <SINCE_DAYS>
          Only scan transcripts modified within the last N days (default: 30)

          [default: 30]

      --max-transcripts <MAX_TRANSCRIPTS>
          Maximum number of recent transcript files per provider to scan

          [default: 80]

      --json
          Output JSON summary

  -h, --help
          Print help
```

## `decknix llm train`

```text
Train a local MLX LoRA adapter on Apple Silicon from harvested datasets

Usage: decknix llm train [OPTIONS]

Options:
      --model <MODEL>
          Hugging Face MLX base model to fine-tune

          [default: mlx-community/Qwen3-8B-4bit]

      --iters <ITERS>
          Number of LoRA training iterations

          [default: 400]

      --batch-size <BATCH_SIZE>
          Training batch size

          [default: 2]

      --num-layers <NUM_LAYERS>
          Number of transformer layers to apply LoRA adapters to

          [default: 8]

      --no-harvest
          Skip running `harvest` before training

      --dry-run
          Print the training command without executing it

  -h, --help
          Print help
```

## `decknix llm serve`

```text
Serve the base model (and active LoRA adapter if trained) via OpenAI-compatible mlx_lm.server

Usage: decknix llm serve [OPTIONS]

Options:
      --model <MODEL>
          Hugging Face MLX base model to serve

          [default: mlx-community/Qwen3-8B-4bit]

      --host <HOST>
          Bind host (default: 127.0.0.1)

          [default: 127.0.0.1]

      --port <PORT>
          Bind port (default: 11480)

          [default: 11480]

      --dry-run
          Print the server command without executing it

  -h, --help
          Print help
```

## `decknix llm shadow-eval`

```text
Run a shadow evaluation batch against the live local server over valid.jsonl

Usage: decknix llm shadow-eval [OPTIONS]

Options:
      --limit <LIMIT>
          Maximum number of validation examples to evaluate

          [default: 20]

      --task <TASK>
          Filter to a single task (e.g. turn-classifier)

      --json
          Output JSON summary

  -h, --help
          Print help
```

## `decknix llm status`

```text
Show local LLM server health, corpus counts, and per-task shadow confidence

Usage: decknix llm status [OPTIONS]

Options:
      --json
          Output JSON summary

  -h, --help
          Print help
```

## `decknix llm eval-record`

```text
Record a shadow evaluation or local offload result and refresh llm-confidence.json

Usage: decknix llm eval-record [OPTIONS] --task <TASK>

Options:
      --task <TASK>
          Task name (e.g. turn-classifier, pr-review, shepherd-triage, shipper-gate)

      --agree
          Whether the local LLM decision agreed with the frontier teacher / human

      --tokens <TOKENS>
          Estimated cloud tokens saved / offloaded on this evaluation

          [default: 0]

      --teacher <TEACHER>
          Frontier teacher model compared against (e.g. claude-opus-5-5, gemini-4-neon)

          [default: frontier]

      --adapter <ADAPTER>
          Active local adapter version (e.g. decknix-llm-v20261204)

      --json
          Output JSON summary

  -h, --help
          Print help
```

## `decknix inputs`

```text
Inspect flake input drift vs upstream and run policy-driven lockfile updates (`live`, `scheduled`, `notify`, `pinned`)

Usage: decknix inputs <COMMAND>

Commands:
  status  Check pinned dates/revs vs upstream latest across all configured flake locks
  update  Safely update flake input(s) matching a name or policy, with rollback on eval failure

Options:
  -h, --help
          Print help
```

## `decknix inputs status`

```text
Check pinned dates/revs vs upstream latest across all configured flake locks

Usage: decknix inputs status [OPTIONS]

Options:
      --flake <FLAKE>
          Only check a single named flake (e.g. `decknix`, `deckmacs`, `system`)

      --offline
          Read local flake.lock files only without querying upstream GitHub/git

      --quiet
          Suppress table output (still writes ~/.config/decknix/hub/flake-inputs.json)

      --json
          Output JSON format

  -h, --help
          Print help
```

## `decknix inputs update`

```text
Safely update flake input(s) matching a name or policy, with rollback on eval failure

Usage: decknix inputs update [OPTIONS] [INPUT]

Arguments:
  [INPUT]
          Specific input name to update (omit when using --policy)

Options:
      --flake <FLAKE>
          Restrict update to a single named flake

      --policy <POLICY>
          Update all inputs assigned this policy (`live`, `scheduled`, `notify`, `all`)

          [possible values: live, scheduled, notify, all]

      --apply-live
          Run each updated `live`-policy input's in-place sync hook immediately

      --warm
          Run `decknix switch --warm` after any lockfile changes

      --dry-run
          Show which inputs would be updated without modifying any flake.lock

      --json
          Output JSON summary

  -h, --help
          Print help
```

## `decknix bus`

```text
Agent Conductor local EventBus (Kafka-shaped SQLite WAL topics, threads, channels & DecisionCards)

Usage: decknix bus <COMMAND>

Commands:
  publish         Publish a typed packet onto a topic (idempotent when --correlation-id is set)
  poll            Poll packets for a consumer group across one or more topics
  history         Show ordered packet history for a mission / thread partition key
  channels        Manage Discord-style channels / topics
  decisions       List open DecisionCards sorted by priority (P0 -> P3)
  answer          Answer a single DecisionCard immediately (emits a DecisionAnswer packet)
  defer           Defer / snooze a single DecisionCard without blocking other cards
  pin             Pin or unpin a DecisionCard to the top of the priority queue
  compact         Archive closed packets older than N days to .jsonl.zst and VACUUM bus.db
  export-summary  Export atomic ~/.config/decknix/hub/conductor-summary.json projection

Options:
  -h, --help
          Print help
```

## `decknix bus publish`

```text
Publish a typed packet onto a topic (idempotent when --correlation-id is set)

Usage: decknix bus publish [OPTIONS] --topic <TOPIC> --key <KEY>

Options:
      --topic <TOPIC>
          Topic name (e.g. decisions, directives, progress, artifacts)

      --key <KEY>
          Partition key identifying the mission / thread (e.g. ORG-123, acme/widgets#42)

      --kind <KIND>
          Packet kind: directive | progress | decision | answer | artifact

          [default: directive]

      --parent <PARENT>
          Optional parent packet ID (for threading corrections, updates, or answers)

      --correlation-id <CORRELATION_ID>
          Optional idempotency correlation key (unique per topic)

      --priority <PRIORITY>
          Priority tier: 0 (P0 Urgent) .. 3 (P3 Maintenance)

          [default: 2]

      --channel <CHANNEL>
          Optional channel name for DecisionCard / UI grouping

      --tag <TAGS>
          Tags for cross-cutting classification (repeatable)

      --payload <PAYLOAD>
          JSON payload object (default: {})

          [default: {}]

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus poll`

```text
Poll packets for a consumer group across one or more topics

Usage: decknix bus poll [OPTIONS] --group <GROUP> --topic <TOPICS>

Options:
      --group <GROUP>
          Consumer group name (tracks committed offsets per topic)

      --topic <TOPICS>
          Topic(s) to poll (repeatable)

      --limit <LIMIT>
          Maximum number of packets to return

          [default: 50]

      --commit
          Commit the highest returned offset per topic immediately

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus history`

```text
Show ordered packet history for a mission / thread partition key

Usage: decknix bus history [OPTIONS] <PARTITION_KEY>

Arguments:
  <PARTITION_KEY>
          Mission / thread partition key

Options:
      --limit <LIMIT>
          Maximum packets to return

          [default: 100]

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus channels`

```text
Manage Discord-style channels / topics

Usage: decknix bus channels [COMMAND]

Commands:
  list    List configured channels
  create  Create or update a channel
  delete  Delete a channel

Options:
  -h, --help
          Print help
```

## `decknix bus channels list`

```text
List configured channels

Usage: decknix bus channels list [OPTIONS]

Options:
      --json


  -h, --help
          Print help
```

## `decknix bus channels create`

```text
Create or update a channel

Usage: decknix bus channels create [OPTIONS] <NAME>

Arguments:
  <NAME>
          Channel name (e.g. incidents, pr-reviews, ships, pilot)

Options:
      --description <DESCRIPTION>
          Human-readable description

          [default: ""]

      --tag <TAGS>
          Tag filter attached to this channel (repeatable)

      --pinned
          Pin channel near the top of the rail

  -h, --help
          Print help
```

## `decknix bus channels delete`

```text
Delete a channel

Usage: decknix bus channels delete <NAME>

Arguments:
  <NAME>


Options:
  -h, --help
          Print help
```

## `decknix bus decisions`

```text
List open DecisionCards sorted by priority (P0 -> P3)

Usage: decknix bus decisions [OPTIONS]

Options:
      --channel <CHANNEL>
          Filter to a single channel

      --include-deferred
          Include snoozed / deferred cards

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus answer`

```text
Answer a single DecisionCard immediately (emits a DecisionAnswer packet)

Usage: decknix bus answer [OPTIONS] --choice <CHOICE> <CARD_ID>

Arguments:
  <CARD_ID>
          DecisionCard ID to answer

Options:
      --choice <CHOICE>
          Chosen option key (e.g. promote, approve, hold, 1)

      --edit <EDIT>
          Optional edited draft text (for Slack/PR/Jira replies)

      --note <NOTE>
          Optional operator note

      --no-dispatch
          Record the answer packet without executing the card's `on_answer` dispatch

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus defer`

```text
Defer / snooze a single DecisionCard without blocking other cards

Usage: decknix bus defer [OPTIONS] <CARD_ID>

Arguments:
  <CARD_ID>
          DecisionCard ID to snooze

Options:
      --until <UNTIL>
          Duration (e.g. 30m, 2h, 1d)

          [default: 2h]

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus pin`

```text
Pin or unpin a DecisionCard to the top of the priority queue

Usage: decknix bus pin [OPTIONS] <CARD_ID>

Arguments:
  <CARD_ID>
          DecisionCard ID to pin or unpin

Options:
      --unpin
          Remove pin instead of setting it

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus compact`

```text
Archive closed packets older than N days to .jsonl.zst and VACUUM bus.db

Usage: decknix bus compact [OPTIONS]

Options:
      --older-than-days <OLDER_THAN_DAYS>
          Archive closed packets older than this many days (default: 30)

          [default: 30]

      --dry-run
          Preview how many packets would be archived without modifying bus.db

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix bus export-summary`

```text
Export atomic ~/.config/decknix/hub/conductor-summary.json projection

Usage: decknix bus export-summary [OPTIONS]

Options:
      --json
          Output JSON to stdout as well

  -h, --help
          Print help
```

## `decknix pipeline`

```text
Declarative Phased Pipeline DAG Engine (fan-out, barrier joins, bounded loops, human gates, Mermaid overview)

Usage: decknix pipeline <COMMAND>

Commands:
  templates  List available pipeline templates (built-in + ~/.config/decknix/pipelines/*.toml)
  start      Start a new mission pipeline instance from a template
  list       List active (and optionally completed/aborted) pipeline missions
  status     Show detailed status, phase bar, and artifacts for a mission
  advance    Mark a phase completed (optionally attaching JSON artifacts) and advance the DAG
  fail       Record a phase failure (triggers bounded retry/fix loop or escalates a DecisionCard)
  amend      Amend an active mission mid-flight, rewinding from a specific phase onward
  abort      Abort an active mission cleanly
  mermaid    Emit Mermaid flowchart source for one mission or the full in-flight portfolio

Options:
  -h, --help
          Print help
```

## `decknix pipeline templates`

```text
List available pipeline templates (built-in + ~/.config/decknix/pipelines/*.toml)

Usage: decknix pipeline templates [OPTIONS]

Options:
      --json


  -h, --help
          Print help
```

## `decknix pipeline start`

```text
Start a new mission pipeline instance from a template

Usage: decknix pipeline start [OPTIONS] <MISSION_ID>

Arguments:
  <MISSION_ID>
          Unique mission ID (e.g. ORG-123, acme/widgets#42)

Options:
      --template <TEMPLATE>
          Pipeline template name (e.g. pr-delivery, bot-pr-ship, multi-model-review, multi-repo-rollout)

          [default: pr-delivery]

      --title <TITLE>
          Optional human-readable mission title

          [default: ""]

      --channel <CHANNEL>
          Optional channel for human_gate DecisionCards (default: ships)

          [default: ships]

      --parent <PARENT>
          Optional parent mission ID (for hierarchical sub-conductors)

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix pipeline list`

```text
List active (and optionally completed/aborted) pipeline missions

Usage: decknix pipeline list [OPTIONS]

Options:
      --all
          Include completed and aborted pipelines

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix pipeline status`

```text
Show detailed status, phase bar, and artifacts for a mission

Usage: decknix pipeline status [OPTIONS] <MISSION_ID>

Arguments:
  <MISSION_ID>
          Mission ID

Options:
      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix pipeline advance`

```text
Mark a phase completed (optionally attaching JSON artifacts) and advance the DAG

Usage: decknix pipeline advance [OPTIONS] --phase <PHASE> <MISSION_ID>

Arguments:
  <MISSION_ID>
          Mission ID

Options:
      --phase <PHASE>
          Phase ID to mark completed

      --artifacts <ARTIFACTS>
          Optional JSON artifact object produced by this phase

          [default: {}]

      --choice <CHOICE>
          Optional choice label when resolving a `human_gate` phase

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix pipeline fail`

```text
Record a phase failure (triggers bounded retry/fix loop or escalates a DecisionCard)

Usage: decknix pipeline fail [OPTIONS] --phase <PHASE> --reason <REASON> <MISSION_ID>

Arguments:
  <MISSION_ID>
          Mission ID

Options:
      --phase <PHASE>
          Phase ID that failed

      --reason <REASON>
          Failure summary / reason

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix pipeline amend`

```text
Amend an active mission mid-flight, rewinding from a specific phase onward

Usage: decknix pipeline amend [OPTIONS] --phase <PHASE> --note <NOTE> <MISSION_ID>

Arguments:
  <MISSION_ID>
          Mission ID

Options:
      --phase <PHASE>
          Phase ID to rewind and re-enter (downstream phases reset to pending)

      --note <NOTE>
          Amendment instructions attached to the mission thread

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix pipeline abort`

```text
Abort an active mission cleanly

Usage: decknix pipeline abort [OPTIONS] <MISSION_ID>

Arguments:
  <MISSION_ID>
          Mission ID

Options:
      --reason <REASON>
          Reason for aborting

          [default: "aborted by operator"]

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix pipeline mermaid`

```text
Emit Mermaid flowchart source for one mission or the full in-flight portfolio

Usage: decknix pipeline mermaid [MISSION_ID]

Arguments:
  [MISSION_ID]
          Optional mission ID (omit for full in-flight portfolio overview)

Options:
  -h, --help
          Print help
```

## `decknix conductor`

```text
Agent Conductor Topic Composer & 3-Tier Hybrid Worker Pool (CLI, local MLX, ephemeral/warm agents)

Usage: decknix conductor <COMMAND>

Commands:
  compose  Publish a Directive packet into a channel immediately (optional pipeline start)
  tick     Run one worker-routing pass over new directives and ready pipeline phases
  status   Show Conductor worker pool readiness (local LLM tiers, active builders, queues)
  context  Inspect or update the shared Topic/Tag Context bundle used by throwaway workers
  daemon   Run the Conductor worker daemon continuously

Options:
  -h, --help
          Print help
```

## `decknix conductor compose`

```text
Publish a Directive packet into a channel immediately (optional pipeline start)

Usage: decknix conductor compose [OPTIONS] --key <KEY> --text <TEXT>

Options:
      --channel <CHANNEL>
          Target channel name (e.g. pilot, ships, decknix, ideas)

          [default: decisions]

      --key <KEY>
          Mission / thread partition key (e.g. ORG-123, acme/widgets#42)

      --text <TEXT>
          Directive text / instructions

      --template <TEMPLATE>
          Optional pipeline template to start alongside this directive

      --repo <REPO>
          Optional target repository slug (for warm-repo builder routing)

      --priority <PRIORITY>
          Priority tier: 0 (P0) .. 3 (P3)

          [default: 2]

      --tag <TAGS>
          Tags (repeatable)

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix conductor tick`

```text
Run one worker-routing pass over new directives and ready pipeline phases

Usage: decknix conductor tick [OPTIONS]

Options:
      --dry-run
          Preview tier routing without executing workers or committing offsets

      --limit <LIMIT>
          Maximum work items to dispatch per tick

          [default: 8]

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix conductor status`

```text
Show Conductor worker pool readiness (local LLM tiers, active builders, queues)

Usage: decknix conductor status [OPTIONS]

Options:
      --json


  -h, --help
          Print help
```

## `decknix conductor context`

```text
Inspect or update the shared Topic/Tag Context bundle used by throwaway workers

Usage: decknix conductor context [OPTIONS] <CHANNEL>

Arguments:
  <CHANNEL>
          Channel / topic name (e.g. us-squad, pr-reviews, ships)

Options:
      --mission <MISSION>
          Optional mission ID to scope artifacts and history

      --set-note <SET_NOTE>
          Replace the pinned durable notes for this topic (~/.local/state/decknix/conductor/topics/<ch>/notes.md)

      --add-note <ADD_NOTE>
          Append a durable note line to this topic's shared context

      --json
          Output JSON

  -h, --help
          Print help
```

## `decknix conductor daemon`

```text
Run the Conductor worker daemon continuously

Usage: decknix conductor daemon [OPTIONS]

Options:
      --interval <INTERVAL>
          Polling interval in seconds (minimum 5)

          [default: 15]

  -h, --help
          Print help
```

## `decknix pull-local-changes`

```text
Pull local changes to agent skills/commands back into repositories

Usage: decknix pull-local-changes [OPTIONS]

Options:
      --apply
          Actually perform the copies and commits

      --message <MESSAGE>
          Commit message (generated if not provided)

      --to <TO>
          Destination for new files (defaults to the org overlay for files in its workspace, else decknix)

      --force
          Pull files even when their content looks STALE (matches an older committed revision of the source, i.e. pulling would regress it)

  -h, --help
          Print help
```

## `decknix help`

```text
Usage: decknix help [SUBCOMMAND]

Arguments:
  [SUBCOMMAND]
          The command to look up

Options:
  -h, --help
          Print help
```
