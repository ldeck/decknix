# AI Agent Guidelines — decknix

> Universal guidelines for AI agents working in this repository.
> Applies to Augment, Cursor, Copilot, Claude Code, and any other AI tooling.

## Project Overview

**decknix** is a Nix-based macOS configuration framework combining nix-darwin,
home-manager, and Nix Flakes. It provides opinionated defaults for editors,
shell, git, AI tooling, and system configuration with a 3-layer override model
(framework → org → personal).

### Key Paths

| Path | Purpose |
|------|---------|
| `lib/default.nix` | `mkSystem` + `configLoader` (identity discovery, module wiring) |
| `lib/adoption.nix` | `adoption.toml` parsing; tiers and the components they gate |
| `tests/` | Eval tests (`adoption.nix`, run as flake checks), `closure-unchanged.sh`, fixtures |
| `modules/darwin/` | macOS system-level config (launchd, system packages) |
| `modules/darwin/hub.nix` | decknix-hub launchd service + Nix options |
| `modules/home/options/` | home-manager modules (editors, shell, git, AI) |
| `modules/home/options/editors/emacs/` | Emacs configuration (13+ modules) |
| `pkgs/decknix-hub/` | Background work-item aggregator (GitHub, Jira, TeamCity) |
| `pkgs/nix-open/` | Nix-aware macOS app launcher/restarter |
| `cli/` | Rust CLI (`decknix switch`, `decknix update`, `decknix session`, etc.) |
| `docs/` | mdBook documentation |
| `templates/` | Flake templates for `nix flake init` |

### Build & Test

```bash
# Build the full system (from a decknix-config repo)
cd ~/.config/decknix
decknix switch              # Apply configuration
decknix switch --dry-run    # Build without activating

# Override any flake input with a local path (repeatable, for pre-PR testing)
decknix switch --override decknix=~/tools/decknix
decknix switch --override decknix=~/tools/decknix --override my-org-config=~/Code/my-org/my-org-config

# Build just the system derivation (for CI or validation)
nix build .#darwinConfigurations.default.system --impure \
  --override-input decknix path:$HOME/tools/decknix
```

## Rules for AI Agents

### 1. Documentation Must Stay Current

**Every code change must include corresponding documentation updates.** This is
non-negotiable. Specifically:

- **Site docs (`docs/src/` & `docs/src/SUMMARY.md`)**: Update or add mdBook
  pages under `docs/src/` whenever adding, changing, or removing CLI commands,
  Darwin services, Home modules, or Agent Shell workflows, and link every new
  page in `docs/src/SUMMARY.md` under a clear category (zero orphaned `.md`
  files). Keep `docs/src/cli/overview.md` and `docs/src/modules/services.md`
  summary lists current.
- **README.md files**: Update module READMEs when adding, changing, or removing
  features, keybindings, options, or behaviour.
- **AGENTS.md files**: Update when architecture, conventions, or workflows change.
- **Inline comments**: Nix modules and Elisp code should have clear comments
  explaining *why*, not just *what*.
- **Issue references**: Link to GitHub issues when implementing tracked features.
- **Planned features**: Mark unimplemented but tracked features as **(Planned)**
  in documentation rather than omitting them.
- **Generated references**: the options reference is generated from the real
  module tree (`nix build .#docs-options`; `checks.<system>.docs-options-coverage`
  fails when a module declares options the reference cannot see;
  `checks.<system>.docs-options-regex-free` keeps regex builtins such as
  `lib.hasInfix` out of the generator, because on Linux they overflow the
  evaluator stack on large modules, which macOS never reproduces) and the CLI
  reference (`cli/reference.md`) is checked by `cargo test`; regenerate it with
  `DECKNIX_UPDATE_CLI_REFERENCE=1 cargo test cli_reference` after changing any
  clap definition. CI also runs `mdbook build` and a lychee link check on PRs.
- **Public docs name no private org projects**: option descriptions, examples
  and help text are published, so use neutral placeholders (`my-org`,
  `example.com`) rather than real org repositories, hosts or channels.

### 2. Nix Conventions

- All framework defaults use `lib.mkDefault` so user overrides always win.
- Module options follow the pattern: `programs.<tool>.decknix.<module>.<option>`.
- Use `mkEnableOption` for feature flags with `default = true` for batteries-included.
- Package sourcing priority: stable nixpkgs → unstable nixpkgs → custom derivations.
- Always use `with lib;` at the top of modules.

### 3. Commit Conventions

- Use conventional commits: `feat(scope):`, `fix(scope):`, `perf(scope):`,
  `docs(scope):`, `refactor(scope):`.
- Scope is the module or area: `emacs`, `cli`, `shell`, `darwin`, `agent-shell`.
- Reference issues: `(#73)`, `(#74)`.
- Do NOT add co-author footers (e.g. `Co-authored-by:`) to commits or messages.
- **Commit incrementally** on the main branch — after each logically complete unit of work
  (e.g. after tests and the full system build pass), commit immediately without waiting
  for explicit user instruction. This keeps the history clean and progress visible.
  - **One logical change per commit.** If the working tree contains multiple
    unrelated in-flight changes (e.g. a new feature, a bugfix, and a doc tweak),
    split them into separate commits using `git add -p` (per-hunk) or per-file
    `git add`. Never sweep unrelated hunks into a bugfix commit just because
    they happen to touch the same file — the fix message becomes misleading and
    a future bisect points at the wrong line.
  - **Never bury the user's fix inside pre-existing unstaged edits from a
    prior session.** When you start work on a dirty tree, inspect
    `git diff --stat` first, classify each hunk, and commit the unrelated
    edits under their own truthful messages before landing your own change on
    top. Ask the user only if a hunk's intent is unclear.
- Do NOT **push** (to remote) without explicit user permission.

### 4. Testing Changes — Follow TDD

The build runs all ERT test suites as part of the Nix derivation. A red test
breaks the build for everyone. The test suite is the authoritative specification
of intended behaviour — not a trailing record of what the code happens to do.

**The TDD cycle for every code change:**

1. **Red** — Before touching implementation, write or update the test(s) to
   describe the *intended* new behaviour. The test must fail at this point.
2. **Green** — Change the implementation until the tests pass.
3. **Refactor** — Clean up while keeping the tests green.

This applies to all change types:

- **New behaviour**: write the failing test first, then implement.
- **Changing an existing contract** (glyphs, faces, data shapes, function
  signatures): update the tests to the new contract first (red), then update the
  implementation (green). Never ship a contract change where implementation and
  tests diverge — the Nix build will catch it, but it creates wasted cycles.
- **Bug fixes**: write a reproducing test first, then fix.

**Quick local test run** (faster feedback than a full Nix build):

```bash
# Elisp — run one test file in isolation
emacs -Q -batch \
  -L modules/home/options/editors/emacs/agent-shell/hub/ \
  -L modules/home/options/editors/emacs/agent-shell/tests/ \
  -l decknix-hub-teamcity -l decknix-test-helpers \
  -l decknix-hub-teamcity-test \
  --eval "(ert-run-tests-batch-and-exit t)"

# Rust (cli / decknix-hub)
cargo test --manifest-path cli/Cargo.toml
cargo test --manifest-path pkgs/decknix-hub/Cargo.toml
```

**Incremental & Full Build Verification** (required before declaring a change complete):

Before committing, always run incremental checks based on what changed:

- **Nix Packages**: If you changed `Cargo.toml`, `Cargo.lock`, or source code for a package in `pkgs/`, verify the `cargoHash`/`vendorHash` by running a build of that specific derivation.
- **Elisp changes** — zero-warning byte-compile, forward-declaration hygiene
  (`declare-function` / `defvar`), heredoc `\"` vs standalone plain `"`, and a
  **mandatory local ERT run before commit** for any function with a test file
  under `agent-shell/tests/`. The full detail (and the reasons a clean
  byte-compile isn't sufficient) lives in the **Emacs AGENTS.md**
  (`modules/home/options/editors/emacs/AGENTS.md`) — follow it. In short:
  ```bash
  # must be silent:
  emacs -Q -batch -f batch-byte-compile <file>.el
  # any touched tested function must show `0 unexpected` before you commit
  ```
- **Nix Modules**: Verify the full system derivation builds (this catches Nix syntax errors and cross-module Elisp failures):

```bash
cd ~/.config/decknix && nix build .#darwinConfigurations.default.system \
  --impure --override-input decknix path:$HOME/tools/decknix
```

- For Elisp changes, verify parenthesis balance early — the byte compiler
  catches this during the Nix build, but catching it locally saves a full cycle.
- **Heredoc Escaping Warning**: When moving code between `agent-shell.nix` (which
  requires `\"` escaping for quotes) and standalone `.el` files (which require
  plain `"`), ensure you unescape/escape accordingly. A standalone `.el` file
  with `\"` causes "Too many arguments" parse errors — not "Interactive form
  missing" as one might expect. Run `emacs -Q -batch -f batch-byte-compile` on
  the file immediately after any such move.
- Test activation with `decknix switch --override decknix=~/tools/decknix` only
  when the user requests it.

#### Commit and switch readiness gate

**Do not commit code or config until the full system builds from the exact
staged index tree.** The Nix-managed `pre-commit` hook in the org overlay
(`modules/build-guard/pre-commit.sh`) enforces this for both the decknix
checkout and the org overlay checkout. It archives each
repo's Git index, excluding unstaged edits and ignored Cargo outputs, then
builds the complete system with both snapshots as flake overrides. It blocks
the commit on any failure, including a newly exposed downstream ERT failure.
Never use `--no-verify` or change `core.hooksPath` to evade this gate. When
setting up a new machine, install the Nix-managed hook before committing in
either repository. Do not claim that a passing working-tree build proves a
staged commit: unstaged changes can mask failures.

A successful full system build is also a hard gate before telling the user that a
change is ready for `decknix switch`. This applies to every change that can
affect Nix evaluation, a package derivation, generated configuration, or Emacs.
Targeted tests and parse checks are preliminary feedback, not substitutes for
this gate.

Run the build against the **final working-tree contents**, not merely the
revision pinned in the consumer flake. From the decknix repository root:

```bash
repo="$PWD"
cd ~/.config/decknix
set -o pipefail
darwin-rebuild build --flake .#default --impure \
  --override-input decknix "git+file://$repo" \
  2>&1 | tee /tmp/decknix-build-verify.txt
```

Add equivalent `git+file://` overrides for any other locally modified flake
inputs involved in the change. Prefer `git+file://` over `path:` for large Git
repositories because `path:` copies ignored build outputs into the Nix source.

The switch-readiness gate is satisfied only when all of the following are true:

1. The complete command exits zero. With `tee`, `set -o pipefail` is mandatory.
2. The build ran after the last source edit. Any subsequent source change
   invalidates the result and requires another full build.
3. Every failure uncovered by the build has been fixed and the full command has
   been rerun. A later failure that was previously masked is part of the same
   verification cycle.
4. The agent inspected the command's final result. A successful targeted
   derivation, truncated output prefix, parse check, or old build does not count.
5. The readiness report names the successful command and log path. If the full
   build has not passed, say that plainly and do not use "ready to switch",
   "fixed", or equivalent completion language.

This gate builds only; it does not activate the generation. Continue to reserve
an actual `decknix switch` for explicit user request.

### 5. Command Execution — Prefer Nix-managed Tools

This is a Nix-managed system. **Never hardcode paths** to system binaries like
`/usr/bin/python3`, `/usr/bin/env python3`, or `/usr/local/bin/node`. Instead:

- **Use bare command names** (`python3`, `node`, `ruby`, `java`) and rely on the
  Nix-first PATH to resolve them.
- The PATH has Nix paths **before** system paths:
  ```
  ~/.nix-profile/bin → /run/current-system/sw/bin → /nix/var/nix/profiles/default/bin → /usr/local/bin → /usr/bin → /bin
  ```
- If you need to verify which version will be used: `which python3` or
  `command -v node`.
- In generated Nix code (scripts, launchd services), use `${pkgs.python3}/bin/python3`
  to pin to a specific Nix-managed version.
- **Exception**: `#!/usr/bin/env bash` shebangs are acceptable — this is the
  standard portable idiom.

This rule is also enforced globally via `~/.augment-guidelines` (generated by
`agent-shell.nix`) so Augment sessions in any workspace inherit it.

### 6. Emacs-Specific Rules

See `modules/home/options/editors/emacs/AGENTS.md` for detailed Emacs conventions
including the dynamic binding pattern, package sourcing, and agent-shell architecture.

Note in particular the **Performance — never block user-facing input** section:
the daemon is shared, so no interactive path (keybinding, hook, timer, sentinel)
may do synchronous subprocess/network/parse work — defer to genuine idle (and
re-defer while `input-pending-p`), guard every repaint tick, and fix from the
always-on hitch profiler (`M-x decknix-perf-hitch-report`), not a guess.

