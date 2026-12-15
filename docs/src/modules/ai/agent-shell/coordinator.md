# Coordinator Mode, Quiet Folding & Sidebar Pipeline

Any interactive `agent-shell` session can operate as a **Coordinator** managing a pool of worker lanes with its own engine mix, cylinder cap, quiet automated-turn folding, and live sidebar visibility.

## Enabling Coordinator & Engine-Pool Modes

| Key | Command | Action |
|---|---|---|
| `C-c s M` | `deckmacs-coordinator-mode` | Toggle Coordinator mode on the current session (persisted to `~/.local/state/decknix/coordinators.json`). |
| `C-c s E` | `deckmacs-coordinator-engine-configure` | Choose engine pool preset (`v8`, `v8+vtx`, `v12+v8`, `vtx`, `v8+vtx+loc`, `all`), max concurrent cylinders, and warm lane count. |
| `C-c s J` | `deckmacs-coordinator-jump-to-lane` | Pick and jump directly to one of this coordinator's live lanes. |
| `C-c s T` | `deckmacs-coordinator-tile-lanes` | Tile the coordinator and its live lanes side-by-side (press again to restore). |
| `C-c s ^` | `deckmacs-coordinator-up-to-coordinator` | From a lane buffer, jump back to its parent coordinator. |
| `C-c s m` | `deckmacs-coordinator-messages` | Open `*Coordinator Messages*` showing queued, in-flight, and recent lane/router receipts (`f` filters by lane, `RET` inspects reply tail, `j` jumps to lane). |
| `C-c s z` | `deckmacs-coordinator-toggle-quiet` | Toggle Quiet Coordinator folding of automated inter-agent turns in the buffer. |

When `deckmacs-coordinator-mode` is active:
- The sidebar replaces the literal `coordinator` tag segment with a crown glyph (`👑`), showing `👑 <scope>` with the engine pool summary (e.g. `8×v8 · ready`). When inactive, the literal `coordinator` tag is shown instead.
- The session header-line displays `👑 COORD [active/max cyl · engines]`; coordinated lane buffers show `⛓ LANE NN → <coordinator>`.
- Multiple distinct coordinators can run side-by-side in the same workspace: lane ownership is isolated strictly by observed last dispatch sender or unique highest scope-tag overlap, warm-lane pools are summed globally (with a minimum floor of 8), and lanes in `asking` or `waiting` state are never reaped as idle overflow.

## Quiet Coordinator Mode (In-Buffer Noise Folding)

Automated turns arriving via `[decknix message ...]` or `[decknix spawn ...]` are automatically classified and folded with clickable overlays (zero transcript data lost):
- **Routine turns** (concluding with `[auto-handled]` or no human question) collapse into a single dim chip:
  `▸ ⛓ 3 automated turns (lane-01, lane-07, router · 5 tools)  [TAB expand · C-c s m log]`
- **Escalated turns** (containing `CHOOSE ONE` or `NEEDS YOU`) fold only the incoming envelope and raw command blocks (`▸ ⛓ triggered by router ... [TAB details]`), leaving the human-facing summary and decision block fully expanded.
- **Unanswered decision preservation:** if the coordinator already had an unanswered `CHOOSE ONE` waiting on you, a routine background lane receipt preserves your pending `asking` state and `⚑` badge until you reply.
- Press `TAB` or click any `▸ ⛓` chip to expand or collapse it in place; press `C-c s z` to toggle folding across the whole buffer.

## Sidebar `Pipeline`, `Tokens`, and `Disk` Sections

- **`Pipeline` section** (cache-backed reader of `~/.config/decknix/hub/pipeline.json`, zero subprocesses on paint):
  - Tracks 8 ordered stages (`detected` `◌`, `queued` `⏳`, `claimed` `◈`, `processing` `◐`, `waiting-human` `⚑`, `shipping` `⇢`, `done` `✓`, `blocked` `✗`) with `prev→cur` transition trails, a 60s `✦` flash marker, stuck/risk sub-lines, `pr-open` / `build✗` / `prd⇢` tags, `#number`-preserving repo truncation, an 8-row active cap (`TAB` expands), and folded `▸ ✓ N shipped (24h)`.
  - Pressing **`RET`** on any `Pipeline` row opens `decknix-sidebar-pipeline-menu`: `j` jump to owning session/coordinator, `i` inspect stage history, `v` open `*PR Review*`, `n` nudge lane/role (confirmed), `a` acknowledge/snooze alert (`decknix router ack`, auto-detecting Kargo stage), `p` pause/resume router rule, and `o`/`b`/`c` open/browse/copy URL.
- **`Tokens` section & `*Token Usage*` workbench (`M-x deckmacs-token-usage`):**
  - Distinct provider Nerd Font icons (`✻` Claude, `` Codex, `` Antigravity, `` Vertex AI, `` local `decknix-llm`).
  - `TAB` on any account row expands per-harness/model/thinking 24h & 7d usage (or per-task shadow confidence for `decknix` local LLM).
- **`Disk`, `System` & `Inputs` footer:**
  - Zero-subprocess 1-line free-space indicator at the bottom of `*Agent Sidebar*` via Emacs's native `(file-system-info "~")`, colour-escalating at `>= 80%` (amber) and `>= 92%` (bold red).
  - Directly below `Disk`, a zero-subprocess mtime-cached **`System`** line displays the active `decknix` (`dnx`) and `deckmacs` (`dmc`) revisions and any pending changes to switch (`✓` when current, or `(+N)` / `(*)` in amber when local `[switch.overrides]` commits, dirty edits, or upstream updates are waiting for `decknix switch`).
  - Directly below `System`, the **`Inputs`** footer shows upstream flake drift (`✓ N current` or `N behind (X live)`). Click or press `RET` on either line (or run `M-x deckmacs-flake-inputs`) to open `*Flake Inputs*` (which opens with an `Active System (switch status)` table above the per-flake input tables; `g` refreshes upstream async, `u` updates input at point, `L` updates all `live` inputs in-place).
