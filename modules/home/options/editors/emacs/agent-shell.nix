{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.programs.emacs.decknix.agentShell;

  # `decknix.workspaces' as an Elisp alist for `decknix-workspaces':
  # (("name" :path "~/Code/acme" :orgs ("acme") :clone-args (...)) ...).
  # JSON string literals are valid Elisp strings for these values.
  elispStr = builtins.toJSON;
  elispList = xs: "(" + concatMapStringsSep " " elispStr xs + ")";
  workspacesElisp =
    let ws = config.decknix.workspaces or { }; in
    if ws == { } then "" else
    "(" + concatStringsSep " " (mapAttrsToList (name: w:
      "(${elispStr name} :path ${elispStr w.path} :orgs ${elispList w.githubOrgs}"
      + optionalString (w.cloneArgs != null) " :clone-args ${elispList w.cloneArgs}"
      + ")") ws) + ")";

  # == Tiered package sourcing ==
  # Priority: stable nixpkgs > unstable nixpkgs > custom derivations
  #
  # Pinned to upstream release tags (ahead of nixpkgs):
  #   shell-maker, acp, agent-shell
  # Custom derivations (not in any nixpkgs channel):
  #   agent-shell-manager, agent-shell-workspace, agent-shell-attention
  #
  # IMPORTANT: We take the source from upstream but rebuild using the
  # local emacsPackages (which uses the same Emacs as the daemon). This ensures
  # native-compiled .eln files match the running Emacs build hash, avoiding
  # JIT recompilation at startup.
  #
  # == Why these three are pinned to tags rather than tracked from unstable ==
  # These used to read `.version'/`.src' off `pkgs.unstable.emacsPackages'.
  # That channel carries a MELPA *snapshot*, which lags upstream by weeks: at
  # the time of this pin, nixpkgs-unstable's newest agent-shell snapshot
  # (20260807.941) was upstream v0.70.4, while the streaming-render fixes we
  # need landed in v0.72.1 and v0.74.2.  Bumping the flake input therefore
  # could not deliver them at any lock revision.
  #
  # The fix being chased: agent output showed raw `**bold**' markers, or a bold
  # run wearing `agent-shell-markdown-link'.  agent-shell renders markdown
  # incrementally, and a chunk boundary landing mid-span left the partial run
  # mis-faced with no later re-render.  Upstream reworked exactly this path --
  # v0.72.1 "Fix inline code rendered as links" (same root cause: deleting and
  # re-inserting each span collapsed the range markers) and v0.74.2 "Extend
  # link-recognising logic and ensure links survive streaming" (#782), which
  # adds `agent-shell-markdown--add-link-face' to stop a re-applied link face
  # composing a second copy over `(link bold)' text, plus
  # `agent-shell-markdown--outgrown-link-p' so a span still streaming in is
  # re-linkified as it grows.
  #
  # Do NOT "simplify" these back to `pkgs.unstable.emacsPackages.*' until that
  # channel's snapshot is >= the versions below -- doing so silently reverts
  # the render fix.  The three move together: agent-shell 0.74.2 declares
  # Package-Requires (shell-maker "0.97.2") (acp "0.13.1").
  shell-maker = pkgs.emacsPackages.trivialBuild {
    pname = "shell-maker";
    version = "0.97.2";
    src = pkgs.fetchFromGitHub {
      owner = "xenodium";
      repo = "shell-maker";
      rev = "a92260d92ef61274e3a7bc3b00b28588784ba6b9"; # v0.97.2
      hash = "sha256-+bqe2Ss879Dj5iypzL4jRH+UEGQ/9HVxU7qIUAG8NI8=";
    };
    packageRequires = with pkgs.emacsPackages; [ markdown-mode ];
  };

  acp = pkgs.emacsPackages.trivialBuild {
    pname = "acp";
    version = "0.14.1";
    src = pkgs.fetchFromGitHub {
      owner = "xenodium";
      repo = "acp.el";
      rev = "2c68f25dfe138ab5ec8f8decd23ea1426e349e7e"; # v0.14.1
      hash = "sha256-1R4aiGoB7AI46d/wfoQ8EeNph272sFH2hcazzYv46Ng=";
    };
  };

  agent-shell = pkgs.emacsPackages.trivialBuild {
    pname = "agent-shell";
    version = "0.74.2";
    src = pkgs.fetchFromGitHub {
      owner = "xenodium";
      repo = "agent-shell";
      rev = "26969ef21808218a439d6bb86face1333ae76169"; # v0.74.2
      hash = "sha256-K/+W2N7Q5IjhcM3Q2+2OVhgqaXwDjbQrCb1f8mF109A=";
    };
    packageRequires = [ shell-maker acp ] ++ (with pkgs.emacsPackages; [ markdown-mode ]);
  };

  agent-shell-manager-el = pkgs.emacsPackages.trivialBuild {
    pname = "agent-shell-manager";
    version = "0-unstable-2026-03-17";
    src = pkgs.fetchFromGitHub {
      owner = "jethrokuan";
      repo = "agent-shell-manager";
      rev = "53b73f13ed1ac9d2de128465a8504a7265490ea7";
      hash = "sha256-JPB/OnOhYbM0LMirSYQhpB6hW8SAg0Ri6buU8tMP7rA=";
    };
    packageRequires = [ agent-shell ];
  };

  agent-shell-workspace-el = pkgs.emacsPackages.trivialBuild {
    pname = "agent-shell-workspace";
    version = "0-unstable-2026-03-17";
    src = pkgs.fetchFromGitHub {
      owner = "gveres";
      repo = "agent-shell-workspace";
      rev = "5d791c658b0692867c03a598ff4457599b5e20a5";
      hash = "sha256-durGK2f+Ovv5scbz4hv1k8nHeylgLNfHAR5tvQAifKI=";
    };
    packageRequires = [ agent-shell ];
  };

  agent-shell-attention-el = pkgs.emacsPackages.trivialBuild {
    pname = "agent-shell-attention";
    version = "0-unstable-2026-03-17";
    src = pkgs.fetchFromGitHub {
      owner = "ultronozm";
      repo = "agent-shell-attention.el";
      rev = "db89dc71e6e2ca5f0a6859ea9e9b183391614cea";
      hash = "sha256-bc5DjvGJnFBlsLtyYlN1hJQrcvK9khGaywtT37ACn+s=";
    };
    packageRequires = [ agent-shell ];
  };

  # == In-tree decknix Elisp packages ==
  # First-party Elisp moved out of the heredoc'd `extraConfig' below into
  # standalone files under `agent-shell/'.  Each derivation packages a
  # subdirectory whose .el files share a feature prefix; the directory
  # ends up on the daemon's `load-path' so `(require 'decknix-foo)' works.
  # External symbols defined elsewhere in this file's heredoc are forward-
  # declared inside the .el files via `declare-function' so byte-compile
  # stays warning-clean despite the split.
  #
  # Test policy: every in-tree package wires its ERT characterisation
  # suite into the build via `mkEmacsTestedPackage'.  Tests live in
  # `agent-shell/tests/' and are loaded after the package's own .el
  # files; a red test exits the byte-compile build non-zero, which
  # fails the system derivation.  No commit without a green build.
  testsDir = ./agent-shell/tests;
  # Every tested package gets `decknix-state-io' on its load path.  Any
  # package that persists state prints and reads through it, and because
  # trivialBuild byte-compiles every sibling in a shared `src' directory,
  # one store writer in `agent-shell/agent/' would otherwise force the
  # dependency onto all 26 packages there by hand.
  mkEmacsTestedPackage = { pname, src, packageRequires ? [ ]
                         , testFiles, testInputs ? [ ]
                         , extraSiteFiles ? [ ] }:
    (pkgs.emacsPackages.trivialBuild {
      inherit pname src;
      packageRequires = packageRequires
        ++ lib.optional (pname != "decknix-state-io") decknix-state-io-el;
      version = "0.1";
    }).overrideAttrs (old: {
      # Tests sometimes shell out (jq, rg, ...) -- expose those
      # binaries on PATH only for the test phase via nativeBuildInputs.
      nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ testInputs;
      # Override `installPhase' to ship only the package's own files
      # (default: `${pname}.el' + `${pname}.elc'; multi-file packages
      # add to that via `extraSiteFiles').  Many packages share a
      # `src' directory (e.g. `agent-shell/agent/' has 23 packages
      # all pointing at the same 23 source files); without this
      # override, trivialBuild's default `install *.el *.elc $LISPDIR'
      # ships every sibling, and `postInstall' then native-compiles
      # all of them -- so the aggregated `emacs-packages-deps' output
      # ends up with 23x23 = 529 .eln files for what should be 23,
      # fattening `native-comp-eln-load-path' scans at every
      # `(require ...)' and slowing daemon startup.
      # buildPhase still byte-compiles every .el (so cross-file
      # `(require 'decknix-...)' resolution at compile time is
      # unaffected) and `postBuild' (the ERT test phase) runs before
      # this installPhase, so it still sees every sibling on `-L .'.
      # Cross-package runtime requires must be declared via
      # `packageRequires' so `package-activate-all' on the post-
      # install native-comp pass can resolve them.
      installPhase = ''
        runHook preInstall
        LISPDIR=$out/share/emacs/site-lisp
        install -d $LISPDIR
        install ${pname}.el ${pname}.elc $LISPDIR
        ${lib.concatMapStringsSep "\n        "
          (f: ''install ${f} ${lib.removeSuffix ".el" f}.elc $LISPDIR'')
          extraSiteFiles}
        runHook postInstall
      '';
      postBuild = (old.postBuild or "") + ''
        echo "==> Running ERT characterisation tests for ${pname}"
        # Stage the test sources in a sibling tmp dir (NOT alongside
        # the package's own .el files) so they don't get picked up by
        # trivialBuild's `installPhase' and shipped into the daemon's
        # load-path or native-compiled.  The package dir stays on
        # `-L .' so the modules-under-test resolve via `require'.
        decknix_tests_dir=$(mktemp -d)
        # Reference each test file as its OWN store path, never
        # `${"\${testsDir}"}/name.el'.  Interpolating `testsDir' copies the whole
        # tests directory to a single store path, and that path is then
        # baked into EVERY tested package's build script -- so editing
        # any one test file changed the hash for all of them and
        # rebuilt the lot (measured: 135 files behind one path,
        # referenced by 128 derivations).  `path + "/name.el"' yields a
        # per-file store path instead, so a package depends only on the
        # tests it actually runs.  The destination name must be spelled
        # out because the store basename is hash-prefixed.
        cp ${testsDir + "/decknix-test-helpers.el"} \
           "$decknix_tests_dir/decknix-test-helpers.el"
        ${lib.concatMapStringsSep "\n        "
          (f: ''cp ${testsDir + "/${f}"} "$decknix_tests_dir/${f}"'') testFiles}
        # Run with the same Emacs the build uses (already on $PATH via
        # nativeBuildInputs).  -Q skips user init; HOME is sandboxed by
        # the Nix builder so persistence tests can't escape.
        emacs -batch -Q \
          -L . \
          -L "$decknix_tests_dir" \
          -l ert \
          ${lib.concatMapStringsSep " \\\n          "
            (f: "-l ${lib.removeSuffix ".el" f}") testFiles} \
          -f ert-run-tests-batch-and-exit
        rm -rf "$decknix_tests_dir"
      '';
    });

  # Prints state files with every printer limit off and reads them back
  # dropping malformed entries.  A caller with `print-length' bound to 200
  # once left two stores ending in a literal `...', which then broke every
  # reader.  Implicitly required by every `mkEmacsTestedPackage'.
  decknix-state-io-el = mkEmacsTestedPackage {
    pname = "decknix-state-io";
    src = ./agent-shell/state-io;
    testFiles = [ "decknix-state-io-test.el" ];
  };

  # Multi-file package: ships three .el files under one Nix
  # derivation (data layer + UI + sidebar integration).  The UI
  # and sidebar modules `(require 'decknix-progress)' at top
  # level; declare them as additional install targets so the
  # narrowed installPhase keeps shipping all three.
  decknix-progress-el = mkEmacsTestedPackage {
    pname = "decknix-progress";
    src = ./agent-shell/progress;
    packageRequires = [ ];
    extraSiteFiles = [
      "decknix-progress-ui.el"
      "decknix-progress-sidebar.el"
    ];
    testFiles = [
      "decknix-progress-test.el"
      "decknix-progress-ui-test.el"
      "decknix-progress-sidebar-test.el"
    ];
  };

  decknix-hub-age-presets-el = mkEmacsTestedPackage {
    pname = "decknix-hub-age-presets";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-age-presets-test.el"
    ];
  };

  # Pure event-shape helper carved out of `decknix-agent-shell-hub'
  # (hub-bulk).  Normalises atomic-rename (`*.tmp' -> final) events
  # so the directory watcher matches the canonical JSON name
  # regardless of which kqueue backend surfaces the event first.
  # Required by `decknix-agent-shell-hub-el' at byte-compile time.
  decknix-hub-file-event-el = mkEmacsTestedPackage {
    pname = "decknix-hub-file-event";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-file-event-test.el"
    ];
  };

  # Render-path filesystem-fact cache.  Supplies the disk-free
  # `decknix--hub-path-equal-p' / `decknix--hub-path-mtime' accessors
  # that the 2 s workspace-sidebar render uses in place of synchronous
  # `file-equal-p' / `file-attributes' (which blocked input for seconds
  # on cold iCloud-backed / removed-worktree paths).  The cache is
  # warmed OFF the main thread by an idle worker that yields on pending
  # input.  Required by `decknix-agent-shell-hub-el' at byte-compile
  # time.
  decknix-hub-path-facts-el = mkEmacsTestedPackage {
    pname = "decknix-hub-path-facts";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-path-facts-test.el"
    ];
  };

  # Coalesced idle repaint for the workspace sidebar.  Defers + collapses
  # every `agent-shell-workspace-sidebar-refresh' request (upstream 2 s
  # tick, hub file-notify, user actions) onto ONE short-idle paint so a
  # full erase+rebuild never runs mid-keystroke -- the residual typing
  # hitch left after `decknix-hub-path-facts' made the render disk-free.
  # Required by the heredoc's sidebar-refresh debounce advice.
  decknix-hub-sidebar-paint-el = mkEmacsTestedPackage {
    pname = "decknix-hub-sidebar-paint";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-sidebar-paint-test.el"
    ];
  };

  # Stuck-heartbeat watchdog: reclaims a busy spinner whose prompt request
  # never got a response (dead/orphaned bridge), which otherwise animates
  # forever and pegs redisplay a few times a second.  Pure decision carved
  # + ERT-tested; the watchdog timer is armed in the heredoc (Rule 2).
  decknix-agent-heartbeat-watch-el = mkEmacsTestedPackage {
    pname = "decknix-agent-heartbeat-watch";
    src = ./agent-shell/heartbeat-watch;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-heartbeat-watch-test.el"
    ];
  };

  # Transient network-failure state + bulk retry (#162).  A turn killed by
  # a dropped link ("API Error: Unable to connect to API (ECONNRESET)")
  # SETTLES -- agent-shell renders the failure as ordinary agent output --
  # so the session reported a cheerful "ready" and sat in the sidebar
  # indistinguishable from one that had finished its work.  This package
  # senses that shape, reports the `netfail' status (-> the classifier's
  # `error' state) and provides the one-command reset/retry over every
  # session the drop stranded.  Detection is text-matching by necessity
  # (ACP carries no transport-failure bit) and is guarded three ways
  # against flagging an agent that merely DISCUSSES a network error --
  # see the file Commentary; the retry sends a prompt, so a false positive
  # would interrupt a healthy session.  Pure layer ERT-tested; the
  # advice/keybinding wiring is in the heredoc per Rule 2.
  # Worktree-backed PR review sessions (#165 step 1).  A review used to
  # run at the WORKSPACE ROOT with no PR checkout anywhere -- the agent
  # read the diff through the `gh' API.  (The `/tmp' the issue body
  # blames is agent scratch created by the prompt in decknix-config, not
  # by decknix; measured before implementing.)  This checks the PR head
  # out into `<primary>-worktrees/pr-<n>' so a review has a real tree,
  # which is what unblocks reviewing the diff inside Emacs (step 3).
  # Pure path/args/decision layer here; the async git chain and the
  # session launch live in workspace-bulk per Rule 2.
  # Startup reattach to live brokers (#151, the missing half).  The
  # broker survives an Emacs restart, but nothing looked for it
  # afterwards -- measured: four brokers running, "agent buffers after:
  # (no agent buffers)".  Pure discovery/decision here (which sockets are
  # live, which are already attached, which conversation each belongs to,
  # which are stale); the attach + buffer creation stay in the heredoc
  # per Rule 2.
  # Pure identity layer for "does this PR already have a review
  # session?".  Separate package because the answer must not depend on
  # the hub bulk file: the old name-matching check lived there, was
  # untested, and silently launched duplicate reviewers once reattach
  # started renaming review buffers.
  # Pure classifier for "is this review session still worth running?".
  # Reads only fields the hub adapter already writes, so it costs nothing
  # on the render path -- no `gh' call may happen during redisplay.
  # Ordering for "which review next?".  Separate from review-status: that
  # one classifies a single item, this one ranks a queue, and the weights
  # are a judgement call that deserves its own tests to argue with.
  # Pure lane/row model for the review board.  Split from the rendering
  # so every decision worth arguing with -- which lane a row belongs in,
  # when a group counts as finished -- is testable without a frame.
  decknix-review-board-model-el = mkEmacsTestedPackage {
    pname = "decknix-review-board-model";
    src = ./agent-shell/review-board;
    # Hard dependency: the group-unanimity rule lives in review-status,
    # and the obvious fallback reports a partly-merged group as finished.
    # `session-lifecycle' owns the bulk quit/detach this board shares with
    # the Session Board -- it is a `require' in decknix-review-board.el, so
    # it has to be on the load path at build time too.
    # turn-signals reads what a session's closing turn asks (the review
    # phase and the reply it expects); attention gives the needs-you look.
    packageRequires = [ decknix-hub-review-status-el
                        decknix-agent-session-lifecycle-el
                        decknix-agent-turn-signals-el
                        decknix-attention-el ];
    # `columns' and `prcache' are the board's own pure cells and its
    # per-PR disk cache (titles, authors, merged or closed); same dir.
    extraSiteFiles = [
      "decknix-review-board.el"
      "decknix-review-board-rereview.el"
      "decknix-review-board-columns.el"
      "decknix-review-board-prcache.el"
    ];
    testFiles = [
      "decknix-review-gate-fixtures.el"
      "decknix-review-board-model-test.el"
      "decknix-review-board-rereview-test.el"
      "decknix-review-board-columns-test.el"
      "decknix-review-board-prcache-test.el"
      "decknix-review-board-render-test.el"
    ];
  };

  # The URLs a session is handling (identity PRs first, then the
  # transcript's links, most recent first) and the commands that pick,
  # cycle and act on them, plus `decknix-review-session-mode'.  The
  # collector is pure; the UI file only reads live state through
  # `fboundp' / `bound-and-true-p', and installs nothing at load time
  # (keys, hooks and embark are wired in the heredoc per Rule 2).
  decknix-session-urls-el = mkEmacsTestedPackage {
    pname = "decknix-session-urls";
    src = ./agent-shell/session-urls;
    packageRequires = [ ];
    extraSiteFiles = [
      "decknix-session-urls-ui.el"
    ];
    testFiles = [
      "decknix-session-urls-test.el"
      "decknix-session-urls-ui-test.el"
    ];
  };

  decknix-hub-review-priority-el = mkEmacsTestedPackage {
    pname = "decknix-hub-review-priority";
    src = ./agent-shell/review-priority;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-review-priority-test.el"
    ];
  };

  decknix-hub-review-status-el = mkEmacsTestedPackage {
    pname = "decknix-hub-review-status";
    src = ./agent-shell/review-status;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-review-status-test.el"
    ];
  };

  decknix-hub-review-identity-el = mkEmacsTestedPackage {
    pname = "decknix-hub-review-identity";
    src = ./agent-shell/review-identity;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-review-identity-test.el"
    ];
  };

  decknix-agent-broker-reattach-el = mkEmacsTestedPackage {
    pname = "decknix-agent-broker-reattach";
    src = ./agent-shell/broker-reattach;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-broker-reattach-test.el"
    ];
  };

  decknix-agent-review-worktree-el = mkEmacsTestedPackage {
    pname = "decknix-agent-review-worktree";
    src = ./agent-shell/review-worktree;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-review-worktree-test.el"
    ];
  };

  # Where a review runs when its repository has no checkout: the GitHub
  # org -> workspace map (`decknix-workspaces', fed from the
  # `decknix.workspaces' option below) and the on-demand clone into that
  # workspace, in a child process, coalesced per repository and capped.
  decknix-review-clone-el = mkEmacsTestedPackage {
    pname = "decknix-review-clone";
    src = ./agent-shell/review-clone;
    packageRequires = [ ];
    extraSiteFiles = [ "decknix-workspace-orgs.el" ];
    testFiles = [
      "decknix-review-clone-test.el"
    ];
  };

  decknix-agent-net-error-el = mkEmacsTestedPackage {
    pname = "decknix-agent-net-error";
    src = ./agent-shell/net-error;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-net-error-test.el"
    ];
  };

  # Resume a session the network stopped, once the link is back: listens
  # on net-error's turn boundaries, watches `notifyutil' plus an async
  # probe only while a session waits, and re-prompts each idle, untouched
  # one at most `max-attempts' times per failure streak.
  decknix-agent-net-resume-el = mkEmacsTestedPackage {
    pname = "decknix-agent-net-resume";
    src = ./agent-shell/net-resume;
    packageRequires = [ decknix-agent-net-error-el ];
    testFiles = [
      "decknix-agent-net-resume-test.el"
    ];
  };

  # Default-OFF diagnostic (issue #150): record the ACP event stream + the
  # agent-shell turn boundaries (TURN-START/TURN-END) so a Claude session's
  # real turn-return timing can be compared to when the buffer status flips.
  # `:before' advices, cheap no-ops while disabled.  Pure summarize/detail/
  # format layer is ERT-tested; the ring + file + advices are the shell.
  decknix-agent-acp-trace-el = mkEmacsTestedPackage {
    pname = "decknix-agent-acp-trace";
    src = ./agent-shell/acp-trace;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-acp-trace-test.el"
    ];
  };

  # Always-on background hitch profiler: times every timer + command and
  # logs the slow tail (with the responsible function named) so a
  # performance-inhibiting function is surfaced rather than guessed at.
  # Default-on, runtime-toggleable.  Pure label/tally helpers ERT-tested.
  decknix-perf-hitch-el = mkEmacsTestedPackage {
    pname = "decknix-perf-hitch";
    src = ./agent-shell/perf-hitch;
    packageRequires = [ ];
    testFiles = [
      "decknix-perf-hitch-test.el"
    ];
  };

  # Auto-file recurring hitch outliers into taskwarrior (the "live task
  # list built from profiling").  Shares the perf-hitch src dir; requires
  # the profiler for its tally.  Pure predicate/desc builder ERT-tested.
  decknix-perf-hitch-autofile-el = mkEmacsTestedPackage {
    pname = "decknix-perf-hitch-autofile";
    src = ./agent-shell/perf-hitch;
    packageRequires = [ decknix-perf-hitch-el ];
    testFiles = [
      "decknix-perf-hitch-autofile-test.el"
    ];
  };

  # Session demo recording (#158): GUI screen-region capture via macOS
  # `screencapture' (target = window / frame / display) with optional
  # ffmpeg transcode to mp4/gif, plus a terminal `asciinema' → `agg' GIF
  # path.  Pure-Emacs commands; the CLIs (screencapture/asciinema/agg/
  # ffmpeg) come from home.packages.  Tests are pending (Planned), so we
  # keep the package source dir compile-clean with an empty `testFiles' list
  # for now.
  decknix-record-el = mkEmacsTestedPackage {
    pname = "decknix-record";
    src = ./agent-shell/record;
    packageRequires = [ ];
    testFiles = [ ];
  };

  # Named window-layout groups (#169): winner-mode-style switching between
  # saved tiled window arrangements (window-state, not tab-bar), with an
  # attention-sorted switcher.  Composes with the #168 tiling primitive.
  decknix-layout-groups-el = mkEmacsTestedPackage {
    pname = "decknix-layout-groups";
    src = ./agent-shell/layout-groups;
    packageRequires = [ ];
    # Was an empty list, which is how a crash in the window-state walker
    # reached a release: every entry point to saved layouts signalled
    # `(wrong-type-argument listp 1724)' and nothing caught it at build.
    testFiles = [
      "decknix-layout-groups-test.el"
    ];
  };

  # Frames, tab-bar tabs and windows saved on exit (and every few minutes)
  # and offered back on the first GUI frame after a daemon restart, with the
  # agent sessions they showed resumed through the sidebar's Previous path.
  decknix-layout-persist-el = mkEmacsTestedPackage {
    pname = "decknix-layout-persist";
    src = ./agent-shell/layout-persist;
    packageRequires = [ ];
    testFiles = [
      "decknix-layout-persist-fixture.el"
      "decknix-layout-persist-test.el"
      "decknix-layout-restart-test.el"
    ];
  };

  # Quick-capture: jot a feature/bug/investigation/discussion into a GitHub
  # issue/comment or taskwarrior without leaving Emacs or waiting on a busy
  # agent.  Tool-agnostic (gh + task CLIs), hexagonal (pluggable
  # destinations).  Pure arg builders + hub-repo extraction ERT-tested.
  decknix-capture-el = mkEmacsTestedPackage {
    pname = "decknix-capture";
    src = ./agent-shell/capture;
    packageRequires = [ ];
    testFiles = [
      "decknix-capture-test.el"
    ];
  };

  # Per-purpose coordination boards (a hackathon, a pilot): a plan from an
  # issue backend (GitHub sub-issues first) with the live sessions on each
  # item.  Definitions are data files under ~/.config/decknix/boards, so a
  # new board needs no Nix change.  Core, backend seam and GitHub backend
  # ship as one package; the tests stub every subprocess.
  decknix-board-el = mkEmacsTestedPackage {
    pname = "decknix-board";
    src = ./agent-shell/board;
    packageRequires = [ decknix-attention-el ];
    # Scope (repository patterns, where a session is) and the sidebar's
    # board focus ship here too: the focus must use the board's own
    # membership rule, not a copy of it.
    extraSiteFiles = [ "decknix-board-backend.el" "decknix-board-github.el"
                       "decknix-board-scope.el" "decknix-board-focus.el" ];
    testFiles = [ "decknix-board-fixture.el" "decknix-board-test.el"
                  "decknix-board-scope-test.el" "decknix-board-focus-test.el" ];
  };

  decknix-sidebar-toggles-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-toggles";
    src = ./agent-shell/sidebar;
    # Sidebar saved-Sessions age toggle reuses the shared preset list
    # from decknix-hub-age-presets so labels stay aligned with Requests.
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-toggles-test.el"
    ];
  };

  decknix-sidebar-row-actions-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-row-actions";
    src = ./agent-shell/sidebar;
    # Co-resident with decknix-sidebar-toggles.el in the sidebar/ dir,
    # so trivialBuild byte-compiles both during this package's build.
    # Toggles `(require 'decknix-hub-age-presets)' at load-time, so
    # the dep must be on the load-path here too — even though
    # row-actions itself does not reference the presets.
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-row-actions-test.el"
    ];
  };
  decknix-worktree-picker-el = mkEmacsTestedPackage {
    pname = "decknix-worktree-picker";
    src = ./agent-shell/workspace-bulk;
    # The picker reads the asynchronous worktree-audit cache directly.
    packageRequires = [ decknix-hub-wt-stale-el ];
    testFiles = [
      "decknix-worktree-picker-test.el"
    ];
  };


  # PR B.23: Previous-Sessions list + dedupe carved out of the
  # `cfg.workspace.enable' heredoc.  Pure list -> list helper plus
  # the in-memory list it operates on.  Co-resident in
  # `agent-shell/sidebar/' alongside the other sidebar primitives —
  # trivialBuild byte-compiles every sibling, so age-presets must
  # be on the load-path even though previous itself doesn't
  # reference it (sidebar-toggles requires it at load-time).
  # Pure sub-header grouping for the Live and Previous sections, in the
  # shape WIP already uses (a repository heading with its rows beneath).
  # Knows nothing about buffers or alists -- callers pass a key function --
  # so both sections share one implementation.
  decknix-sidebar-grouping-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-grouping";
    src = ./agent-shell/sidebar;
    # trivialBuild byte-compiles every sidebar sibling, including
    # sidebar-toggles, whose top-level require needs age-presets.
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-grouping-test.el"
    ];
  };

  # Session watches: register a condition (a PR's CI), the hub tick
  # evaluates it, and it notifies + clears when the condition fires.  Pure
  # core (registry, `checks-complete', fire/expire, `watching' status) with
  # file persistence; no deps.
  decknix-session-watch-el = mkEmacsTestedPackage {
    pname = "decknix-session-watch";
    src = ./agent-shell/session-watch;
    packageRequires = [ ];
    testFiles = [
      "decknix-session-watch-test.el"
    ];
  };

  decknix-sidebar-previous-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-previous";
    src = ./agent-shell/sidebar;
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-previous-test.el"
    ];
  };

  # Eager live-sessions persistence carved out of the
  # `cfg.workspace.enable' heredoc.  Owns
  # `~/.config/decknix/agent-live-sessions.el' (live set, updated
  # via lifecycle hooks) and `~/.config/decknix/agent-dismissed-
  # sessions.el' (sticky dismissals).  See the module commentary
  # for the snapshot-and-truncate startup contract that the bulk
  # wires into `emacs-startup-hook' below.  No external deps.
  decknix-agent-live-sessions-el = mkEmacsTestedPackage {
    pname = "decknix-agent-live-sessions";
    src = ./agent-shell/live-sessions;
    testFiles = [
      "decknix-agent-live-sessions-test.el"
    ];
  };

  decknix-sidebar-format-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-format";
    src = ./agent-shell/sidebar;
    # Co-resident with decknix-sidebar-toggles.el — trivialBuild
    # byte-compiles every sibling, so age-presets must be on the
    # load-path even though format itself doesn't reference it.
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-format-test.el"
    ];
  };

  # PR B.29: sidebar tile-cycle helpers carved out of
  # `decknix-agent-shell-workspace' (workspace-bulk).  Owns the
  # desired-count defvar, the current-count reader, the one-shot
  # apply helper, the interactive `decknix-sidebar-tile-cycle'
  # command, and `decknix--sidebar-maybe-apply-tile-pref' (the
  # sidebar-refresh hook that re-engages tiling once enough live
  # buffers exist).  All four upstream symbols
  # (`agent-shell-buffers', `agent-shell-workspace--tile' /
  # `--untile', `agent-shell-workspace-sidebar-buffer-name', and
  # the buffer-local `--tiled' / `--tiled-buffers' flags) are
  # forward-declared so the module byte-compiles standalone.
  # Co-resident with the other sidebar/ modules; needs the same
  # `decknix-hub-age-presets-el' on packageRequires for the
  # trivialBuild sibling pass.
  decknix-sidebar-tile-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-tile";
    src = ./agent-shell/sidebar;
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-tile-test.el"
    ];
  };

  # PR B.35: sidebar width cycling carved out of
  # `decknix-agent-shell-workspace' (workspace-bulk).  Owns the
  # cycle state defvar (`decknix--sidebar-width-state'), the
  # restore-on-open helper (`decknix--sidebar-apply-width', wired
  # into the heredoc as advice on the sidebar opener), and the
  # interactive cycler (`decknix-sidebar-cycle-width', bound to
  # `W' in the toggles transient).  No external deps -- the two
  # upstream package vars `agent-shell-workspace-sidebar-buffer-
  # name' and `agent-shell-workspace-sidebar-width' are
  # forward-declared and resolved at runtime via the heredoc's
  # load order.  The persisted `width-state' value still travels
  # through `decknix--sidebar-state-file' (read/write in
  # workspace-bulk).
  decknix-sidebar-width-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-width";
    src = ./agent-shell/sidebar;
    # Sibling `decknix-sidebar-toggles.el' in the same `src' dir
    # transitively requires `decknix-hub-age-presets', so the
    # trivialBuild byte-compile pass needs that package on the
    # load-path even though `decknix-sidebar-width' itself has
    # no deps.  Mirrors `decknix-sidebar-tile-el' above.
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-width-test.el"
    ];
  };

  # PR B.38: sidebar nav transient item-command factory carved
  # out of `decknix-agent-shell-workspace' (workspace-bulk).  A
  # one-defun module -- `decknix--nav-make-item-cmd' -- minted as
  # its own package because it is the cleanest pure cell in the
  # workspace transient suffix machinery and serves as the seed
  # for a future `agent-shell/sidebar/nav-*' family of carved
  # transient helpers.  No external deps -- it only uses
  # `make-symbol' / `fset' / `eval'.  The four call-sites in
  # workspace-bulk (the section transients for Requests / WIP /
  # Live / Previous) reach the symbol through the heredoc's
  # `(require ...)' chain.  The same `decknix-hub-age-presets'
  # workaround as the other sidebar/ packages applies: sibling
  # `decknix-sidebar-toggles.el' transitively pulls it in during
  # the trivialBuild byte-compile pass.
  decknix-sidebar-nav-cmd-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-nav-cmd";
    src = ./agent-shell/sidebar;
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-nav-cmd-test.el"
    ];
  };

  # PR B.41: sidebar footer Navigate / Quick key alists carved
  # out of `decknix-agent-shell-workspace' (workspace-bulk).  Two
  # pure builders (`decknix--sidebar-footer-nav-keys' /
  # `-quick-keys') feeding the footer renderer at the single call
  # site in workspace-bulk (~line 1006).  The third footer
  # section (`-toggle-keys') stays in workspace-bulk -- it pulls
  # in ~15 hub-bulk free vars and faces, so carving it
  # cleanly needs a follow-up slice that also moves the toggle
  # state vars.  This module forward-declares
  # `decknix--sidebar-previous-sessions' (defined in
  # workspace-bulk) so the byte-compile stays warning-clean.
  # Same `decknix-hub-age-presets' workaround as the sibling
  # sidebar/ packages -- trivialBuild byte-compiles every .el in
  # the dir so the transitive requires must resolve.
  decknix-sidebar-footer-keys-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-footer-keys";
    src = ./agent-shell/sidebar;
    packageRequires = [ decknix-hub-age-presets-el ];
    testFiles = [
      "decknix-sidebar-footer-keys-test.el"
    ];
  };

  # PR B.32: xwidget-webkit page-text + window.find JS-bridge
  # primitives carved out of `decknix-agent-shell-workspace'
  # (workspace-bulk).  Co-resident in a new `agent-shell/webkit/'
  # dir so future webkit helpers (history JSON parsing, link
  # extraction, copy-as-markdown) have a topical home rather than
  # accumulating in workspace-bulk.  Owns the search history
  # defvar shared with the consult-line interactive command (still
  # in workspace-bulk per Rule 2 -- consult UI + WebKit keymap
  # binding are heredoc-side concerns).
  decknix-webkit-page-el = mkEmacsTestedPackage {
    pname = "decknix-webkit-page";
    src = ./agent-shell/webkit;
    packageRequires = [ ];
    testFiles = [
      "decknix-webkit-page-test.el"
    ];
  };

  # Same-origin fetch() through an xwidget-webkit session, so a shell
  # tool can ride a page's SSO session (including in-memory session
  # cookies WKWebView never writes to disk).  Event-driven only: the
  # `emacsclient -e' entry point schedules the fetch and returns, and
  # the result is written to a file the caller waits on outside Emacs,
  # so a slow request can never block the daemon.  Org overlays supply
  # their own host lists and sign-in commands on top.
  decknix-webkit-fetch-el = mkEmacsTestedPackage {
    pname = "decknix-webkit-fetch";
    src = ./agent-shell/webkit;
    packageRequires = [ ];
    testFiles = [
      "decknix-webkit-fetch-test.el"
    ];
  };

  decknix-hub-teamcity-el = mkEmacsTestedPackage {
    pname = "decknix-hub-teamcity";
    src = ./agent-shell/hub;
    # Co-resident with decknix-hub-age-presets.el in the hub/ dir,
    # so trivialBuild byte-compiles both during this package's build.
    # The dep is symmetric: building age-presets above byte-compiles
    # this file as a sibling, so its packageRequires is empty too;
    # the cross-link is only needed if one ever `require's the other.
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-teamcity-test.el"
    ];
  };

  decknix-hub-org-filter-el = mkEmacsTestedPackage {
    pname = "decknix-hub-org-filter";
    src = ./agent-shell/hub;
    # Co-resident with the other hub/ modules; trivialBuild byte-compiles
    # all siblings so packageRequires can stay empty until one explicitly
    # `require's another.
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-org-filter-test.el"
    ];
  };

  decknix-hub-jira-tasks-el = mkEmacsTestedPackage {
    pname = "decknix-hub-jira-tasks";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-jira-tasks-test.el"
    ];
  };

  decknix-hub-ci-el = mkEmacsTestedPackage {
    pname = "decknix-hub-ci";
    src = ./agent-shell/hub;
    # Co-resident with the other hub/ modules; trivialBuild byte-compiles
    # all siblings so packageRequires can stay empty until one explicitly
    # `require's another.
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-ci-test.el"
    ];
  };

  # PR B.30: CI status filter state + helpers carved out of
  # `decknix-agent-shell-hub' (hub-bulk).  Owns the visible-status
  # list, the canonical render-order alist, the predicates
  # (`status-of', `visible-p'), the propertised footer summary,
  # the per-bucket toggle commands wired to the transient suffixes
  # in hub-bulk, the `show-all' / `show-none' bulk verbs, and the
  # transient row-description builder.  Depends on
  # `decknix-hub-ci' for the classification primitive
  # (`decknix--hub-ci-classify') used by `status-of'; the transient
  # suffix / prefix forms stay in hub-bulk because they wire into
  # the broader sidebar transient cluster there.
  decknix-hub-ci-filter-el = mkEmacsTestedPackage {
    pname = "decknix-hub-ci-filter";
    src = ./agent-shell/hub;
    # Top-level `(require 'decknix-hub-ci)' for the CI status reader.
    packageRequires = [ decknix-hub-ci-el ];
    testFiles = [
      "decknix-hub-ci-filter-test.el"
    ];
  };

  # PR B.33: Requests + WIP attention filter cluster carved out of
  # `decknix-agent-shell-hub' (hub-bulk).  Owns the seven toggle
  # state defvars (Requests/WIP needs-reply / bot-pending / only-
  # my-replies plus Requests sort-reverse), the engine
  # (`sort-requests', the shared `attention-visible-p' predicate
  # and its Requests/WIP wrappers), the shared `toggle-and-refresh'
  # helper, and the seven per-bucket toggle commands wired to the
  # sidebar Toggles transient (`T') and footer.  The transient
  # suffix / prefix forms in hub-bulk and workspace-bulk stay
  # there per AGENTS.md Rule 2 (transient UI is heredoc-side).
  decknix-hub-attention-filter-el = mkEmacsTestedPackage {
    pname = "decknix-hub-attention-filter";
    src = ./agent-shell/hub;
    # The Requests sort now DEFAULTS to priority order, so the scorer is a
    # real dependency rather than an optional enhancement.  Declared so the
    # test phase can exercise the priority path -- without it the suite
    # silently falls back to activity ordering and passes for the wrong
    # reason, proving only that the degradation works.
    packageRequires = [ decknix-hub-review-priority-el
                        decknix-hub-review-status-el ];
    testFiles = [
      "decknix-hub-attention-filter-test.el"
    ];
  };

  # PRs B.50 + B.51: "ready for review" reader carved out of
  # `decknix-agent-shell-workspace' (workspace-bulk).  Co-resident
  # with the rest of the hub/ filter cluster.  Owns three symbols:
  # `decknix--hub-request-ready-p' (B.50, the four-clause pure
  # predicate over a single review-request alist),
  # `decknix--hub-review-ready-requests' (B.51, the reader over
  # `decknix--hub-reviews' that composes the predicate with the six
  # carved visibility filters), and `decknix--hub-review-entries'
  # (B.51, the entry builder that turns the ready subset into the
  # `(LABEL . ITEM)' cons cells the `r' picker consumes).  Depends
  # on `decknix--hub-ci-classify' from `decknix-hub-ci' for the CI
  # status step; the visibility predicates are reached via
  # `declare-function' to avoid pulling the carved filter packages
  # into the package's compile graph (they're already required by
  # the heredoc next to this one).  No side effects, no UI.

  decknix-hub-ready-filter-el = mkEmacsTestedPackage {
    pname = "decknix-hub-ready-filter";
    src = ./agent-shell/hub;
    # Top-level `(require 'decknix-hub-ci)' for CI rollup helpers.
    packageRequires = [ decknix-hub-ci-el ];
    testFiles = [
      "decknix-hub-ready-filter-test.el"
    ];
  };

  # PR B.36: repo-name cap cluster carved out of
  # `decknix-agent-shell-hub' (hub-bulk).  Decides how aggressively
  # the repo segment of an ungrouped PR line is truncated when
  # rendered in the sidebar.  Owns the cap state defvar
  # (`decknix--hub-repo-name-cap'), the pure truncator
  # (`decknix--hub-repo-name-apply'), and the interactive cycler
  # (`decknix--hub-cycle-repo-name-cap').  No external deps -- the
  # sidebar refresh callback is gated by a `get-buffer' check.
  # The transient suffix surfacing the cycler in the sidebar
  # Toggles transient (`N') stays in hub-bulk per AGENTS.md
  # Rule 2.
  decknix-hub-repo-name-el = mkEmacsTestedPackage {
    pname = "decknix-hub-repo-name";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-repo-name-test.el"
    ];
  };

  # PR B.39: WIP "hide linked" toggle carved out of
  # `decknix-agent-shell-hub' (hub-bulk).  When non-nil (the
  # default), PRs that already have a live agent-shell session
  # are hidden from the WIP section so the row doesn't duplicate
  # noise the live row is already showing.  Owns the toggle
  # state defvar (`decknix--hub-wip-hide-linked', default `t')
  # and the interactive flipper (`decknix--hub-toggle-wip-hide-
  # linked').  No external deps -- the sidebar refresh callback
  # is gated by a `get-buffer' check so calling the toggle
  # before the sidebar exists is a no-op.  The transient suffix
  # surfacing the toggle in the WIP section of the sidebar
  # Toggles transient (`L') stays in hub-bulk per AGENTS.md
  # Rule 2.
  decknix-hub-wip-link-filter-el = mkEmacsTestedPackage {
    pname = "decknix-hub-wip-link-filter";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-wip-link-filter-test.el"
    ];
  };

  # Issue #137: WIP "hide terminal" toggle.  Carved out alongside
  # `decknix-hub-wip-link-filter' since both are single-purpose WIP
  # filters with the same hide/show + sidebar-refresh-guard contract.
  # Owns the toggle state defvar (`decknix--hub-wip-hide-terminal',
  # default `t' so MERGED / CLOSED rows are hidden by default), the
  # pure visibility predicate consumed by the WIP renderer, and the
  # interactive flipper bound to the `m' suffix in the WIP section
  # of the sidebar Toggles transient (the transient suffix itself
  # stays in hub-bulk per AGENTS.md Rule 2).
  decknix-hub-wip-terminal-filter-el = mkEmacsTestedPackage {
    pname = "decknix-hub-wip-terminal-filter";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-wip-terminal-filter-test.el"
    ];
  };

  decknix-hub-mention-bot-el = mkEmacsTestedPackage {
    pname = "decknix-hub-mention-bot";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-mention-bot-test.el"
    ];
  };

  # Auto-review: pure decision layer for auto-dispatching review
  # sessions for incoming PR review requests.  4-state cycle
  # (off -> bot -> human -> any), per-item action classifier
  # (state x bot x mentioned -> ship | review | nil), per-workspace
  # command resolver, and dedup keys.  The canonical hub predicates
  # (`decknix--hub-item-mentioned-p', team request, and standing request)
  # are a runtime dependency; the dispatch glue that spawns sessions lives
  # in the heredoc side-effect block.
  # Paces bursty session spawns (auto-review dispatching one per eligible PR
  # on a single hub refresh) so a burst doesn't cold-start N node+claude
  # processes at once — which thrashed the machine and froze Emacs's main
  # thread.  Pure queue logic, ERT-covered.  Tests live under
  # `agent-shell/tests/' so the package source dir stays compile-clean.
  decknix-agent-spawn-queue-el = mkEmacsTestedPackage {
    pname = "decknix-agent-spawn-queue";
    src = ./agent-shell/spawn-queue;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-spawn-queue-test.el"
    ];
  };

  decknix-auto-review-el = mkEmacsTestedPackage {
    pname = "decknix-auto-review";
    src = ./agent-shell/auto-review;
    # Top-level `(require 'decknix-agent-spawn-queue)`: dispatch enqueues
    # spawns through the throttle instead of firing them all at once.
    # `decknix-hub-review-identity' supplies the PR-coordinate key that
    # grouped dispatch records against the session -- a group's NAME
    # encodes no PR number, so there is nothing to derive from it later.
    packageRequires = [ decknix-agent-spawn-queue-el
                        decknix-hub-mention-bot-el
                        decknix-hub-review-identity-el
                        decknix-review-clone-el
                        decknix-agent-review-worktree-el ];
    testFiles = [
      "decknix-auto-review-test.el"
      "decknix-auto-review-group-test.el"
    ];
  };

  # The one definition of "a session needs you": the attention states and
  # their ranking, when each session entered one, and the tab-aware jump
  # (`C-c A j', sidebar `J').  Replaces upstream agent-shell-attention's
  # end_turn model, which disagreed with the sidebar about what needed you.
  decknix-attention-el = mkEmacsTestedPackage {
    pname = "decknix-attention";
    src = ./agent-shell/attention;
    packageRequires = [ ];
    testFiles = [
      "decknix-attention-test.el"
    ];
  };

  # Optional focus-stealing for backgrounded sessions.  Pure decision
  # layer (3-state cycle + attention-edge / new-session detectors); the
  # frame raise is the only side effect, invoked from the header status
  # hook and the new-session advice (both wired in the heredoc, Rule 2).
  decknix-focus-el = mkEmacsTestedPackage {
    pname = "decknix-focus";
    src = ./agent-shell/focus;
    # Steals focus on the attention states, so it reads their definition.
    packageRequires = [ decknix-attention-el ];
    testFiles = [
      "decknix-focus-test.el"
    ];
  };

  # Pure GFM-table formatting core: parse a collapsed pipe-table, then
  # re-render it aligned (columns padded so pipes line up) or, when the
  # aligned width would overflow the view, reflowed into a per-row bullet
  # block.  Side-effect free, so it is shared by the on-demand reformat
  # command, the copy-as-format converters, and the auto-overlay hook
  # (all wired in the heredoc per AGENTS.md Rule 2).
  decknix-agent-table-el = mkEmacsTestedPackage {
    pname = "decknix-agent-table";
    src = ./agent-shell/table;
    packageRequires = [ ];
    # Display-overlay layer ships alongside the pure core.  It re-renders
    # tables aligned/reflowed via a `display' property (text untouched),
    # driven by markdown-overlays advice (agent-shell) and a jit-lock
    # minor mode (review/markdown), both wired in the heredoc (Rule 2).
    extraSiteFiles = [
      "decknix-agent-table-overlay.el"
    ];
    testFiles = [
      "decknix-agent-table-test.el"
      "decknix-agent-table-overlay-test.el"
    ];
  };

  # Copy-as-format: convert a region from markdown into Slack mrkdwn /
  # plain / HTML (pandoc) / table-normalised markdown before `kill-new',
  # plus an on-demand table reformat-at-point command.  The pure
  # converters are ERT-tested; the interactive commands + transient live
  # in the package, only their key binding is wired in the heredoc.
  decknix-agent-copy-region-el = mkEmacsTestedPackage {
    pname = "decknix-agent-copy-region";
    src = ./agent-shell/copy-region;
    packageRequires = [ decknix-agent-table-el ];
    testFiles = [
      "decknix-agent-copy-region-test.el"
    ];
  };

  # Ranked lane-based Priority view (#142, phase 1).  Pure decision layer
  # (lane classification + ranking + collect) is fully ERT-tested; the
  # standalone *Agent Priority* renderer reads the live hub defvars via
  # `bound-and-true-p', so the package carries no hard hub dependency.
  decknix-priority-el = mkEmacsTestedPackage {
    pname = "decknix-priority";
    src = ./agent-shell/priority;
    packageRequires = [ ];
    testFiles = [
      "decknix-priority-test.el"
    ];
  };

  decknix-hub-worktree-parse-el = mkEmacsTestedPackage {
    pname = "decknix-hub-worktree-parse";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-worktree-parse-test.el"
    ];
  };

  decknix-hub-icons-el = mkEmacsTestedPackage {
    pname = "decknix-hub-icons";
    src = ./agent-shell/hub;
    # Top-level `(require 'decknix-hub-ci)' pulls in `decknix--hub-
    # icon'.  Top-level `(require 'decknix-hub-mention-bot)' pulls
    # in `decknix--hub-bot-author-p' used by the primary-status icon
    # to surface bot-authored PRs with the `π' glyph.  Both required
    # at the package level so native-comp's `package-activate-all'
    # on the post-install pass can resolve the load (same need as
    # the other hub-ci consumers above).
    packageRequires = [ decknix-hub-ci-el decknix-hub-mention-bot-el ];
    testFiles = [
      "decknix-hub-icons-test.el"
    ];
  };

  # PR B.24: PR status cache + persistence carved out of
  # `decknix-agent-shell-hub' (hub-bulk).  Owns the URL -> status
  # hash, its TTL constants, and the on-disk save/restore pair.
  # Co-resident in `agent-shell/hub/' alongside the other hub
  # primitives; trivialBuild byte-compiles every sibling here so
  # packageRequires stays empty (none of the other hub/ modules
  # `require' this one at load-time).
  # Change-only, rename-into-place cache file writer shared by the PR,
  # repo and worktree cache flushes.  Those ran every 120 s and rewrote
  # their whole file even when nothing had changed, which on a busy disk
  # froze the main thread for seconds at a time.
  decknix-hub-cache-write-el = mkEmacsTestedPackage {
    pname = "decknix-hub-cache-write";
    src = ./agent-shell/hub;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-cache-write-test.el"
    ];
  };

  decknix-hub-pr-cache-el = mkEmacsTestedPackage {
    pname = "decknix-hub-pr-cache";
    src = ./agent-shell/hub;
    packageRequires = [ decknix-hub-cache-write-el ];
    testFiles = [
      "decknix-hub-pr-cache-test.el"
    ];
  };

  # PR B.27: Repo HEAD status cache + persistence carved out of
  # hub-bulk, direct parallel to `decknix-hub-pr-cache' above.
  # Owns the "OWNER/REPO#BRANCH" -> status hash, its TTL constant,
  # and the on-disk save/restore pair.  The cache reader
  # (`decknix--hub-repo-cache-get') and orchestrator
  # (`decknix--hub-repo-status') stay in hub-bulk because they
  # call the async fetcher; this slice is the persistence layer
  # only.  Co-resident with the other hub/ modules; packageRequires
  # empty for the same reason as the PR-cache slice.
  decknix-hub-repo-cache-el = mkEmacsTestedPackage {
    pname = "decknix-hub-repo-cache";
    src = ./agent-shell/hub;
    packageRequires = [ decknix-hub-cache-write-el ];
    testFiles = [
      "decknix-hub-repo-cache-test.el"
    ];
  };

  decknix-hub-pr-lookup-el = mkEmacsTestedPackage {
    pname = "decknix-hub-pr-lookup";
    # Isolated in its own src dir (`hub-lookup/') rather than the
    # shared `hub/' tree because it cross-`require's the agent/
    # `decknix-agent-url-parse' package.  Trivial-build byte-compiles
    # every .el in src, so dropping pr-lookup into hub/ would force
    # *every* hub package to declare agent-url-parse in their
    # packageRequires (since the shared src dir means every hub build
    # would try to compile pr-lookup as a sibling).  Keeping it apart
    # confines the dep declaration to this entry alone.
    src = ./agent-shell/hub-lookup;
    packageRequires = [ decknix-agent-url-parse-el ];
    testFiles = [
      "decknix-hub-pr-lookup-test.el"
    ];
  };

  decknix-agent-provider-el = mkEmacsTestedPackage {
    pname = "decknix-agent-provider";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-provider-test.el"
    ];
  };

  # Per-purpose (provider, model) resolver + boot-time validator.
  # Consulted by the review quickaction path
  # (`decknix--agent-review-get-params') so PR-review and bot-PR-review
  # sessions can pin a specific (provider, model) pair via
  # `programs.emacs.decknix.agentShell.purposes.<name>.{provider,model}'.
  # Runtime is a thin `alist-get' over `decknix-agent-purpose-alist';
  # the validator (called in the heredoc after Nix populates the alist)
  # coerces unknown providers to `decknix-agent-default-provider' and
  # drops unknown models to nil so mis-configuration surfaces once at
  # daemon start.
  decknix-agent-purposes-el = mkEmacsTestedPackage {
    pname = "decknix-agent-purposes";
    src = ./agent-shell/purposes;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-purposes-test.el"
    ];
  };

  decknix-agent-url-parse-el = mkEmacsTestedPackage {
    pname = "decknix-agent-url-parse";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-url-parse-test.el"
    ];
  };

  decknix-agent-format-el = mkEmacsTestedPackage {
    pname = "decknix-agent-format";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-format-test.el"
    ];
  };

  decknix-agent-parse-el = mkEmacsTestedPackage {
    pname = "decknix-agent-parse";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-parse-test.el"
    ];
  };

  # PR B.22: session list cache + jq fetcher carved out of
  # `decknix-agent-shell-main' (main-bulk).  Co-resident in
  # `agent-shell/agent/' with `decknix-agent-parse' which it
  # depends on at load time.
  decknix-agent-session-cache-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-cache";
    src = ./agent-shell/agent;
    # Top-level `(require 'decknix-agent-provider)`: the cache is keyed
    # per-provider and iterates `decknix-agent-provider-registry' in
    # `decknix--agent-session-list-all'.
    packageRequires = [
      decknix-agent-provider-el
    ];
    testFiles = [
      "decknix-agent-session-cache-test.el"
    ];
    # The claude-code `:session-jq-filter' crash-safety tests shell out to
    # jq against session-shaped fixtures; without this the sandbox has no
    # jq on PATH and those cases skip themselves.
    testInputs = [ pkgs.jq ];
  };

  # Archived-session picker: a thin `completing-read' front end over the
  # `decknix session' archive store (list --archived / restore).  Pure helpers
  # (parse/label/sort) carry the logic and are ERT-covered; the interactive
  # `decknix-agent-archived-open' is glue that shells out to the CLI.  Tests
  # live under `agent-shell/tests/' so the package source dir stays compile-clean
  # (otherwise trivialBuild would byte-compile the `*-test.el' file too).
  # No deps beyond built-in json/subr-x, so it stands alone.
  decknix-agent-archived-el = mkEmacsTestedPackage {
    pname = "decknix-agent-archived";
    src = ./agent-shell/archived;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-archived-test.el"
    ];
  };

  # PR B.52: local session JSON path builder + pure history
  # extractor carved out of `decknix-agent-shell-main' (main-bulk).
  # Co-resident with the rest of the agent/ persistence cluster.
  # Owns the path helper (`decknix--agent-session-file') and the
  # turn-grouping reader (`decknix--agent-session-extract-history')
  # that drives `decknix--agent-session-prepopulate' (still in
  # main-bulk -- side-effecting buffer write per AGENTS.md Rule 2)
  # and the timeline / jump-to-match helpers.  Both functions are
  # pure: only filesystem reads + cons cells, no global state.
  decknix-agent-session-history-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-history";
    src = ./agent-shell/agent;
    # Top-level `(require 'decknix-agent-provider)`: the path builder
    # resolves the per-provider sessions dir + file extension.
    packageRequires = [
      decknix-agent-provider-el
    ];
    testFiles = [
      "decknix-agent-session-history-test.el"
    ];
  };

  # PR B.53: per-file prompt extractor + jq filter cache carved out
  # of `decknix-agent-shell-main' (main-bulk).  Co-resident with the
  # other agent/ jq helpers.  Two consumers in main-bulk drive this:
  # `decknix--agent-session-restore-input-ring' seeds the resumed
  # session's `comint-input-ring', and
  # `decknix--compose-history-load-next-batch' streams older
  # sessions' prompts on demand for M-P / M-N.  Plus the
  # workspace-side `decknix--prompt-search-jq-cmd' reuses the cached
  # filter file via `decknix--prompt-extract-ensure-jq-filter' for
  # its parallel xargs prompt-search build.  Both functions are
  # pure relative to the cached filter-path defvar: shell out to jq,
  # parse the result, return a list (nil on any failure).
  decknix-agent-prompt-extract-el = mkEmacsTestedPackage {
    pname = "decknix-agent-prompt-extract";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-prompt-extract-test.el"
    ];
    # Tests shell out to jq to exercise the real filter against
    # session-shaped fixtures; without this the build sandbox has
    # no jq on PATH and the cases skip themselves.
    testInputs = [ pkgs.jq ];
  };

  # PR B.54: pure session formatters carved out of
  # `decknix-agent-shell-main' (main-bulk).  Both functions take the
  # alist produced by `decknix--agent-session-parse' and return
  # user-visible strings -- no buffer writes, no global mutation.
  # Forward-declares the four sibling helpers it composes
  # (tags-for-session, tags-for-conv-key, conversation-key,
  # session-time-ago); tests stub all four via `cl-letf' so the suite
  # never touches the tag-store JSON or the wall clock.
  decknix-agent-session-format-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-format";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-session-format-test.el"
    ];
  };

  # PR B.55: pure jq command builder for the cross-session prompt
  # search.  Sibling of `decknix--agent-session-jq-cmd' (in
  # `decknix-agent-session-cache'): both shell out to `find | xargs
  # -P8' over `~/.augment/sessions/*.json', differing only in the jq
  # filter (this one extracts user-prompt arrays for the consult
  # picker; cache extracts session metadata).  Reuses the cached
  # filter path owned by `decknix-agent-prompt-extract' (B.53) and
  # the sessions-dir defvar owned by `decknix-agent-session-cache'.
  decknix-agent-prompt-search-el = mkEmacsTestedPackage {
    pname = "decknix-agent-prompt-search";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-prompt-search-test.el"
    ];
  };

  # PR B.56: conversation aggregation + live-buffer label carved out
  # of `decknix-agent-shell-main' (main-bulk).  Two display-prep
  # helpers that sit between the cached session list and the
  # consult picker / sidebar header:
  #   * `decknix--agent-session-group-by-conversation' -- pure
  #     aggregation of the flat session list into conversation
  #     triples, sorted by max(modified, lastAccessed).
  #   * `decknix--agent-session-live-label' -- short label for a
  #     live agent-shell buffer (read-only over the buffer; no
  #     mutation).
  # Forward-declares four sibling lookups (conversation-key,
  # conversation-hidden-p, conv-last-accessed, tags-for-session);
  # tests stub all four via `cl-letf' so the suite never reaches
  # the real tag-store JSON or conv-recency cache.
  decknix-agent-session-group-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-group";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-session-group-test.el"
    ];
  };

  # `C-c s R' restart command plus the pure name-recovery and orphan-
  # bridge classification helpers, carved out per AGENTS.md Rule 2.  The
  # interactive command's cross-package callees (resume, buffer-lookup,
  # tags-read) are forward-declared in the source and resolve at runtime.
  decknix-agent-session-restart-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-restart";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-session-restart-test.el"
    ];
  };

  # PR B.57: pure formatters for the session-grep picker carved out
  # of `decknix-agent-shell-main' (main-bulk).
  #   * `decknix--agent-session-grep-candidate' -- one row of the
  #     expanded grep results (sibling of `session-format'/`preview',
  #     wider preview cap so grep matches further into the message
  #     stay visible).
  #   * `decknix--agent-session-grep-build-entries' -- consult
  #     candidate list builder; EXPAND fans out one row per session,
  #     nil collapses by conversation via `group-by-conversation'
  #     (B.56) with a trailing `(N sessions)' count.
  # Forward-declares four sibling lookups (tags-for-session,
  # tags-for-conv-key, session-time-ago, group-by-conversation);
  # tests stub all four via `cl-letf' so the suite never reaches
  # the real tag-store JSON or wall clock.
  decknix-agent-grep-format-el = mkEmacsTestedPackage {
    pname = "decknix-agent-grep-format";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-grep-format-test.el"
    ];
  };

  # PR B.58: pure conversation-row formatter carved out of
  # `decknix-agent-shell-main' (main-bulk).  Sibling of
  # `session-format' (B.54) and `grep-format' (B.57): same column
  # shape with two extra suffixes -- ` (N sessions)' for collapsed
  # multi-snapshot rows and ` @<workspace>' for the project root
  # shortname.  Forward-declares three sibling lookups
  # (tags-for-conv-key, workspace-for-conv-key, session-time-ago);
  # tests stub all three via `cl-letf' so the suite never reaches
  # the real tag-store JSON, the workspace-cache file, or wall clock.
  decknix-agent-conv-format-el = mkEmacsTestedPackage {
    pname = "decknix-agent-conv-format";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-conv-format-test.el"
    ];
  };

  # Pure dispatch helper for the compose-submit busy-prompt.
  # Maps (busy-p, user-choice) to one of `submit',
  # `interrupt-submit', `queue', or `cancel'.  Carved out of
  # main-bulk so the dispatch table is independently testable --
  # a previous version `cl-return-from'-ed out of the busy-prompt
  # `pcase' from inside a plain `defun' (no implicit `cl-block'),
  # throwing `No catch for tag' when the user picked `?q'.  The
  # carved enum lets the caller `pcase' over a flat result with
  # no early-exit mechanics, removing that bug class entirely.
  decknix-agent-compose-busy-el = mkEmacsTestedPackage {
    pname = "decknix-agent-compose-busy";
    src = ./agent-shell/compose;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-compose-busy-test.el"
    ];
  };

  # Async wait-not-busy helper used by the three interrupt-then-
  # submit call sites (compose-submit interrupt branch, compose-
  # interrupt-and-submit, review-submit-to-agent interrupt branch).
  # Replaces the fixed `sit-for 0.3' / `run-at-time 0.3' delay that
  # lost the race when the agent's interrupt acknowledgement took
  # longer than the budget -- the new prompt landed in the agent-
  # shell buffer ahead of the "[interrupted]" marker.  Splits the
  # decision (pure: busy-p + elapsed + budget -> fire | continue)
  # from the side-effecting timer wiring so the policy can be
  # exercised by ERT without spinning up real timers.
  decknix-agent-compose-wait-el = mkEmacsTestedPackage {
    pname = "decknix-agent-compose-wait";
    src = ./agent-shell/compose-wait;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-compose-wait-test.el"
    ];
  };

  # PR B.28: tag-store JSON persistence + cache carved out of
  # `decknix-agent-shell-main' (main-bulk).  Owns the file path
  # defvar, the four cache state vars (hash + mtime + checked-at +
  # TTL), the `read'/`write'/`conversations' triple, and the
  # v1->v2 auto-migration walk inside `read'.  Co-resident with
  # the other agent/ modules; the migration walk forward-declares
  # `decknix--agent-session-list' (sibling
  # `decknix-agent-session-cache' package, required first by the
  # heredoc) and `decknix--agent-conversation-key' (still in
  # main-bulk because it threads mergedInto-redirect resolution
  # back through this very store).  Both resolve at call time.
  decknix-agent-tags-store-el = mkEmacsTestedPackage {
    pname = "decknix-agent-tags-store";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-tags-store-test.el"
    ];
  };

  decknix-agent-vcs-el = mkEmacsTestedPackage {
    pname = "decknix-agent-vcs";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-vcs-test.el"
    ];
  };

  # PR B.31: per-conversation link store carved out of
  # `decknix-agent-shell-main' (main-bulk).  Owns the seven
  # mutators over the `linked_prs' record set inside the
  # conversation entry of `agent-sessions.json' (PR + repo
  # records share the same key for backward compat).  Loads
  # `decknix-agent-tags-store' for the JSON I/O and
  # `decknix-agent-url-parse' for URL validation.  Hub-side
  # post-mutation callbacks (`decknix--hub-write-linked-prs',
  # `decknix--hub-pr-fetch-async', `decknix--hub-repo-fetch-async')
  # are gated through `fboundp' so this module loads cleanly even
  # when the hub feature is disabled.
  decknix-agent-link-store-el = mkEmacsTestedPackage {
    pname = "decknix-agent-link-store";
    src = ./agent-shell/agent;
    # Top-level requires: tags-store (shared persistence) + url-parse
    # (PR/repo URL parsing).
    packageRequires = [ decknix-agent-tags-store-el decknix-agent-url-parse-el ];
    testFiles = [
      "decknix-agent-link-store-test.el"
    ];
  };

  # PR B.34: conversation-key derivation + mergedInto resolution
  # carved out of `decknix-agent-shell-main' (main-bulk).  Owns the
  # canonical four-function cluster that bridges the raw SHA-256
  # hash from `decknix-agent-parse', the `mergedInto' redirect
  # walker that consults `decknix-agent-tags-store', and the two
  # session-aware lookups that read `decknix-agent-session-cache'.
  # Pure resolution layer -- the heredoc and the bulk modules call
  # these from ~30 sites every time a first-message is hashed to a
  # conv-key, so loading order in the heredoc places this module
  # immediately after `decknix-agent-tags-store' and
  # `decknix-agent-session-cache'.
  decknix-agent-conv-resolve-el = mkEmacsTestedPackage {
    pname = "decknix-agent-conv-resolve";
    src = ./agent-shell/agent;
    # Top-level requires: parse (json/exchange parsing), tags-store
    # (conv-key persistence), session-cache (jq-cmd builder).
    packageRequires = [
      decknix-agent-parse-el
      decknix-agent-tags-store-el
      decknix-agent-session-cache-el
    ];
    testFiles = [
      "decknix-agent-conv-resolve-test.el"
    ];
  };

  # PR B.37: per-conversation auggie model overrides carved out
  # of `decknix-agent-shell-main' (main-bulk).  Sits beside
  # `decknix-agent-tags-store' / `-link-store' / `-conv-resolve'
  # in `agent-shell/agent/' as a small persistence module
  # owning the two storage primitives that mediate the
  # `~/.config/decknix/agent-sessions.json' "model" field.  The
  # interactive command that wraps the upstream
  # `agent-shell-set-session-model' (`decknix-agent-set-session-
  # model') stays in main-bulk per AGENTS.md Rule 2 -- it is a
  # UI verb whose on-success callback simply calls into this
  # module's `save' primitive.  Loaded at the same point in the
  # heredoc as the other agent/ persistence helpers so the
  # resume-time read at main-bulk:815 resolves the symbol.
  decknix-agent-session-model-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-model";
    src = ./agent-shell/agent;
    # Top-level `(require 'decknix-agent-tags-store)' for shared
    # JSON persistence of per-conversation overrides.
    packageRequires = [ decknix-agent-tags-store-el ];
    testFiles = [
      "decknix-agent-session-model-test.el"
      "decknix-agent-session-model-live-test.el"
    ];
  };

  # Sibling of the model store: per-conversation session/permission
  # mode overrides.  Owns the read accessor
  # (`decknix--agent-session-mode-for-conv-key', called by the resume
  # and fork paths in main-bulk, which fall back to the `new-session'
  # purpose default when it returns nil) and the write primitive
  # (`decknix--agent-session-save-mode-for-conv-key', called from the
  # on-success callback of `decknix-agent-set-session-mode' which stays
  # in main-bulk per AGENTS.md Rule 2).  Mediates the
  # `~/.config/decknix/agent-sessions.json' "mode" field.
  decknix-agent-session-mode-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-mode";
    src = ./agent-shell/agent;
    # Top-level `(require 'decknix-agent-tags-store)' for shared
    # JSON persistence of per-conversation overrides.
    packageRequires = [ decknix-agent-tags-store-el ];
    testFiles = [
      "decknix-agent-session-mode-test.el"
    ];
  };

  # Brokered-session foundation (#151 M3b): the enable flag, pure argv-wrap +
  # key-gen helpers, and a per-conversation broker-key store (mirrors
  # session-mode) so a resumed session reattaches the same broker.  Inert until
  # `programs.emacs.decknix.agentShell.broker.enable'.
  decknix-agent-session-broker-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-broker";
    src = ./agent-shell/session-broker;
    packageRequires = [ decknix-agent-tags-store-el ];
    testFiles = [
      "decknix-agent-session-broker-test.el"
    ];
  };

  # #151 M6: reattach replay.  Parses the broker's raw ACP log for the
  # current in-flight turn and replays it through the live renderer so a
  # reattached buffer shows the output that streamed while detached.  Pure
  # parser is ERT-tested; the render helper calls agent-shell at runtime
  # (declare-function, no build dep).
  decknix-agent-broker-rehydrate-el = mkEmacsTestedPackage {
    pname = "decknix-agent-broker-rehydrate";
    src = ./agent-shell/broker-rehydrate;
    testFiles = [
      "decknix-agent-broker-rehydrate-test.el"
      "decknix-agent-broker-rehydrate-page-test.el"
    ];
  };

  # Restart continuity: a session reattached to a live broker comes back
  # showing its last turns as a conversation (agent side from the broker
  # log, prompts from the transcript tail anchored by closing text), with
  # its asking/waiting state, a pending permission prompt, the input ring
  # and the review-session mode restored.  Renders are queued and
  # staggered.  Pure parsing, pairing and the queue are ERT-tested.
  decknix-agent-continuity-el = mkEmacsTestedPackage {
    pname = "decknix-agent-continuity";
    src = ./agent-shell/continuity;
    packageRequires = [ decknix-agent-broker-rehydrate-el ];
    testFiles = [
      "decknix-agent-continuity-test.el"
    ];
  };

  # PR B.49: clipboard URL DWIM helper carved out of
  # `decknix-agent-shell-main' (main-bulk).  Co-resident with the
  # rest of the agent/ cluster.  Owns the tiny kill-ring +
  # pbpaste reader used as the `read-string' default in the
  # PR-quick-action and review prompts.  Pure I/O helper -- no
  # global state.  PR B.63 added the two stricter
  # `decknix--clipboard-github-pr-url' / `-repo-url' siblings used
  # by the link/unlink interactive flows.
  decknix-agent-clipboard-el = mkEmacsTestedPackage {
    pname = "decknix-agent-clipboard";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-clipboard-test.el"
    ];
  };

  # PR B.64: help renderers carved out of
  # `decknix-agent-shell-main' (main-bulk).  Owns the welcome
  # banner builder (`decknix--agent-welcome-message', wired into
  # `agent-shell--config' by `setcdr' in the heredoc) and the
  # three `C-c ? <k|t|f>' help-buffer commands.  All four are
  # pure presentation -- ~270 lines of `propertize'-built
  # reference text -- so factoring them out shrinks main-bulk
  # without affecting any side-effecting state.
  decknix-agent-help-el = mkEmacsTestedPackage {
    pname = "decknix-agent-help";
    src = ./agent-shell/help;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-help-test.el"
    ];
  };

  # PR B.65: header-line builder + 2-second refresh timer carved
  # out of `decknix-agent-shell-main' (main-bulk).  Owns:
  #   - status detection (rich via agent-shell-workspace, fall-
  #     back to shell-maker--busy and process state)
  #   - status -> icon and status -> face tables
  #   - tag lookup (conv-key fast path + session-id fallback)
  #   - upstream agent-shell header embed
  #   - composed `decknix--header-build' that joins icon + tags
  #     + context + upstream with `  │  ' separator
  #   - 2 buffer-local defvars (`-header-timer', `-header-prev-status')
  #   - `-update' / `-start-timer' / `-stop-timer' plumbing
  # Lexical-binding lets the start-timer use a plain lambda
  # closure instead of the `(eval `(lambda ...) t)' workaround
  # the dynamic-binding heredoc required.  The agent-shell
  # startup hook that calls `-update' / `-start-timer' and adds
  # `-stop-timer' to `kill-buffer-hook' stays in the heredoc per
  # AGENTS.md Rule 2.
  decknix-agent-header-el = mkEmacsTestedPackage {
    pname = "decknix-agent-header";
    src = ./agent-shell/header;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-header-test.el"
    ];
  };

  # Tint tab-bar tabs by the status of the single agent they hold.  Uses
  # `decknix--header-detect-status' at runtime (resolved in the daemon's
  # load-path); its only build-time dep is the shared needs-you tint.
  decknix-agent-tab-status-el = mkEmacsTestedPackage {
    pname = "decknix-agent-tab-status";
    src = ./agent-shell/tab-status;
    # The shared needs-you tint.
    packageRequires = [ decknix-attention-el ];
    testFiles = [
      "decknix-agent-tab-status-test.el"
    ];
  };

  # PR B.66: four small read-only buffer / conv-key lookups
  # carved out of `decknix-agent-shell-main' (main-bulk).  Owns:
  #   `-buffer-session-id'                auggie-id with ACP fallback
  #   `-find-new-shell-buffer'            snapshot diff
  #   `-find-live-buffer-for-conv-key'    dedupe lookup
  #   `-find-live-buffer-for-session-id'  dedupe backstop (scattered key)
  #   `-current-conv-key'                 reverse-resolve sid -> key
  # All four are pure with respect to their inputs (the tag store
  # accessor is stubbed in the test suite via cl-letf), so they
  # carve cleanly without dragging any side-effecting machinery
  # along.  Depends on `decknix-agent-tags-store' for the read
  # path; the rest are upstream agent-shell symbols
  # forward-declared at the top of the carved file.
  decknix-agent-buffer-lookup-el = mkEmacsTestedPackage {
    pname = "decknix-agent-buffer-lookup";
    src = ./agent-shell/buffer-lookup;
    packageRequires = [
      decknix-agent-tags-store-el
    ];
    testFiles = [
      "decknix-agent-buffer-lookup-test.el"
    ];
  };

  # PR B.67: predicate + setter for the per-conversation `hidden'
  # flag in `agent-sessions.json' carved out of
  # `decknix-agent-shell-main' (main-bulk).  Hidden conversations
  # are background / automated sessions (e.g. git-hook commit
  # reviews) that should not surface in user-facing pickers.
  # The interactive sidebar toggle that wraps the setter stays in
  # main-bulk per AGENTS.md Rule 2 -- it side-effects the sidebar
  # refresh.  Depends on `decknix-agent-tags-store' for the
  # read/write/conversations primitives.
  decknix-agent-conv-hidden-el = mkEmacsTestedPackage {
    pname = "decknix-agent-conv-hidden";
    src = ./agent-shell/conv-hidden;
    packageRequires = [
      decknix-agent-tags-store-el
    ];
    testFiles = [
      "decknix-agent-conv-hidden-test.el"
    ];
  };

  # PR B.68: Context-history paging primitives carved out of
  # `decknix-agent-shell-main' (main-bulk).  Owns:
  #   `-context-find-existing'    pure: locate the existing section
  #   `-context-render-window'    re-render at a new cursor
  #   `-session-prepopulate'      initial seed: extract + cache + render
  # plus the two buffer-local caches (`-history-cache',
  # `-history-cursor').  The interactive paging commands
  # (`decknix-agent-history-older' / `-newer') and the keymap on
  # the section header stay in main-bulk per AGENTS.md Rule 2 --
  # they bind keys / mouse buttons and read user prefix args.
  # Depends on `decknix-agent-session-history' for the
  # extract-all-turns / window-clamp / take-window primitives.
  decknix-agent-context-history-el = mkEmacsTestedPackage {
    pname = "decknix-agent-context-history";
    src = ./agent-shell/context-history;
    packageRequires = [
      decknix-agent-session-history-el
    ];
    testFiles = [
      "decknix-agent-context-history-test.el"
    ];
  };

  # Context-history viewer (follow-up to PR B.68): read-only
  # bottom-window buffer showing ALL turns from the session's
  # history cache, with n/p navigation, search (consult-line /
  # isearch), and a jump-to-source verb.  Bound to `C-c s c'
  # (no prefix = open viewer; C-u C-c s c = legacy inline toggle).
  decknix-agent-context-viewer-el = mkEmacsTestedPackage {
    pname = "decknix-agent-context-viewer";
    src = ./agent-shell/context-history;
    packageRequires = [
      decknix-agent-context-history-el
      # `decknix--agent-session-extract-all-turns' — the viewer re-extracts
      # the live transcript on open/refresh (not just the resume snapshot).
      decknix-agent-session-history-el
    ];
    testFiles = [
      "decknix-agent-context-viewer-test.el"
    ];
  };

  # PR B.69: Compose-buffer internal helpers carved out of
  # `decknix-agent-shell-main' (main-bulk).  Owns the four
  # completion-at-point pieces (`-command-completion-at-point',
  # `-file-completion-at-point', `-trigger-completion',
  # `-setup-completion'), the buffer resolver
  # (`decknix--compose-find-target') and the display-buffer spec
  # (`-display-action').  All non-interactive: the user-facing
  # `decknix-agent-compose' / `-submit' entry points, the minor
  # mode `decknix-agent-compose-mode', its keymap and the buffer-
  # local `decknix--compose-target-buffer' defvar stay in main-
  # bulk per AGENTS.md Rule 2.
  decknix-agent-compose-internals-el = mkEmacsTestedPackage {
    pname = "decknix-agent-compose-internals";
    src = ./agent-shell/compose-internals;
    packageRequires = [];
    testFiles = [
      "decknix-agent-compose-internals-test.el"
    ];
  };

  # PR B.70: Tag-store mutators carved out of main-bulk.  Owns
  # the three writers that persist conversation tags + workspace
  # + session-id chains under the v2 store:
  #   `decknix--agent-store-metadata-by-conv-key'
  #   `decknix--agent-register-session-id'
  #   `decknix--agent-flush-pending-metadata'
  # The last one is a `comint-input-filter-functions' hook target;
  # the `add-hook' that installs it (in
  # `decknix--agent-auto-persist-workspace') stays in main-bulk
  # per AGENTS.md Rule 2.  Buffer-local state read here is owned
  # by main-bulk and forward-declared in the carved module.
  decknix-agent-tags-mutate-el = mkEmacsTestedPackage {
    pname = "decknix-agent-tags-mutate";
    src = ./agent-shell/tags-mutate;
    packageRequires = [
      decknix-agent-tags-store-el
      decknix-agent-conv-resolve-el
    ];
    testFiles = [
      "decknix-agent-tags-mutate-test.el"
    ];
  };

  # PR B.71: Batch-editor parser carved out of main-bulk.  Owns
  # `decknix--batch-parse-buffer' -- a pure scan-current-buffer ->
  # alist-spec-list translator that the launcher consumes.  The
  # interactive launcher (`decknix--batch-launch'), the summary
  # buffer rendering and the `decknix-agent-batch-process' entry
  # point stay in main-bulk per AGENTS.md Rule 2.  The user-
  # tunable `decknix--batch-default-workspace' defvar also stays
  # in main-bulk (set interactively, used by other batch code);
  # the parser reads it via dynamic-variable lookup.
  decknix-agent-batch-parse-el = mkEmacsTestedPackage {
    pname = "decknix-agent-batch-parse";
    src = ./agent-shell/batch-parse;
    packageRequires = [
      decknix-agent-url-parse-el
      decknix-agent-workspace-detect-el
    ];
    testFiles = [
      "decknix-agent-batch-parse-test.el"
    ];
  };

  # PR B.72: Prompt-search cache layer carved out of main-bulk.
  # Owns the cache + TTL + async-refresh proc defvars and the
  # three cache helpers consumed by the consult-based search:
  #   `decknix--prompt-search-refresh-sync'
  #   `decknix--prompt-search-refresh-async'
  #   `decknix--prompt-search-get'   (current ring + cache, deduped)
  # The interactive `decknix-agent-compose-search-history' entry
  # point stays in main-bulk per AGENTS.md Rule 2 -- it consults
  # via `consult--read' and mutates the compose buffer.  Buffer-
  # local `decknix--compose-target-buffer' is owned by main-bulk
  # and forward-declared in the carved module.
  decknix-agent-prompt-search-cache-el = mkEmacsTestedPackage {
    pname = "decknix-agent-prompt-search-cache";
    src = ./agent-shell/prompt-search-cache;
    packageRequires = [
      decknix-agent-prompt-search-el
      decknix-agent-parse-el
    ];
    testFiles = [
      "decknix-agent-prompt-search-cache-test.el"
    ];
  };

  # PR B.73: Review-buffer exchange capture carved out of main-
  # bulk.  Owns the tiny pure delegator that resolves a session
  # id from SOURCE-BUFFER and forwards (sid, n) to the carved
  # history extractor:
  #   `decknix--agent-review-capture-exchange'
  # The interactive `decknix-agent-review' / `-cancel' /
  # `-flag-followup' / `-list-followups' / `-add-collaborator'
  # entry points stay in main-bulk per AGENTS.md Rule 2 -- they
  # own minor-mode setup, kill-buffer ops and the read-only
  # preamble insertion.
  decknix-agent-review-capture-el = mkEmacsTestedPackage {
    pname = "decknix-agent-review-capture";
    src = ./agent-shell/review-capture;
    packageRequires = [
      decknix-agent-buffer-lookup-el
      decknix-agent-session-history-el
    ];
    testFiles = [
      "decknix-agent-review-capture-test.el"
    ];
  };

  # PR B.74: Compose-buffer header-line builder carved out of
  # main-bulk.  Pure builder that returns a propertized list of
  # segments given the buffer-local STICKY boolean -- the
  # interactive `decknix--compose-update-header-line' wrapper
  # that calls `setq-local' on the result stays in main-bulk
  # per AGENTS.md Rule 2.  Intentionally separate from the
  # unified `decknix--header-build' (PR B.65) used by agent-
  # shell buffers -- this header advertises compose-mode-local
  # keys (M-p / M-n / M-r) instead of busy-state / tags / ws.
  decknix-agent-compose-header-el = mkEmacsTestedPackage {
    pname = "decknix-agent-compose-header";
    src = ./agent-shell/compose-header;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-compose-header-test.el"
    ];
  };

  # PR B.75: prompt-history navigation for the compose buffer.
  # Owns the seven `defvar-local' state vars (history-index,
  # saved-input, items, seen, file-queue, exhausted, local-only)
  # plus the `init' / `load-next-batch' / `navigate-{previous,next}'
  # / `reset' helpers.  The interactive M-p/M-n/M-P/M-N entry
  # points in main-bulk flip the local-only flag and dispatch to
  # the navigate-{previous,next} backends per AGENTS.md Rule 2.
  decknix-agent-compose-history-el = mkEmacsTestedPackage {
    pname = "decknix-agent-compose-history";
    src = ./agent-shell/compose-history;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-compose-history-test.el"
    ];
  };

  # PR B.76: ResumeCommand value-object for the SessionResume
  # bounded context.  Pure builder that composes the auggie ACP
  # command line for a session resume from BASE-CMD + WORKSPACE +
  # MODEL + SESSION-ID.  No I/O, no buffer state -- the bulk caller
  # `decknix--agent-session-resume--new' owns workspace validation,
  # model resolution, the `:client-maker' closure dance, and the
  # post-create timer per AGENTS.md Rule 2.
  decknix-agent-resume-command-el = mkEmacsTestedPackage {
    pname = "decknix-agent-resume-command";
    src = ./agent-shell/resume-command;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-resume-command-test.el"
    ];
  };

  # PR B.77: JumpTarget strategy resolver for the SessionSearch
  # bounded context (#136 cross-window jump-to-match).  Two pure
  # helpers: `anchor-for-window-bottom' encapsulates the domain
  # rule for "land matched turn at window bottom"; `resolve'
  # returns a Strategy plist (`in-buffer' / `render-window' /
  # `not-found') from already-computed buffer + cache search
  # results.  Bulk `decknix--agent-session-jump-to-match' owns
  # the actual searches, window mutation, and section
  # force-expand per Rule 2.
  decknix-agent-jump-target-el = mkEmacsTestedPackage {
    pname = "decknix-agent-jump-target";
    src = ./agent-shell/jump-target;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-jump-target-test.el"
    ];
  };

  # PR B.78: Input-ring sizing & insertion-ordering rules carved
  # from `decknix--agent-session-restore-input-ring'.  Two pure
  # helpers: `required-size' computes the ring-grow target,
  # `insertion-order' transforms newest-first prompt lists into
  # oldest-first insertion-ready lists with blanks / non-strings
  # filtered out.  `comint-input-ring' / `make-ring' / `ring-insert'
  # mutation stays in main-bulk per Rule 2.
  decknix-agent-input-ring-el = mkEmacsTestedPackage {
    pname = "decknix-agent-input-ring";
    src = ./agent-shell/input-ring;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-input-ring-test.el"
    ];
  };

  # PR B.79: ComposeQueue policy resolver carved from
  # `decknix--compose-queue-poll'.  Pure decision: given
  # (queued-prompt, buffer-live?, busy?, process-live?) returns
  # one of (:action cancel-timer | submit :input STR | wait).
  # Bulk pcase's on the action and applies the side-effect.
  # Surfaces repo-sync failures in the sidebar.  The sweep reported a flat
  # "3 errors" every run, so `widget' sat on an abandoned index.lock for 61
  # consecutive runs -- two weeks unsynced -- without the count moving.
  # `browse-url-firefox' was broken outright: its default program name
  # "firefox" is not on PATH, because the nixpkgs darwin build ships only an
  # `.app' bundle.  Resolves by search rather than a baked store path, which
  # would go stale on the next `nix flake update' and would force Firefox
  # into every user's closure -- it is installed downstream, not here.
  # Session-first sidebar model.  40 of 47 live sessions were reviews, so a
  # row per session was 40 lines before anything else -- which is why Live
  # became unreadable and the review board was the only usable view.  This
  # collapses them to one row per repo, expandable.
  # Session Board: every live session in one lane, with bulk kill.  The fleet
  # outgrew per-session browsing -- of 36 live sessions, 5 were reviewing PRs
  # that named other reviewers and 16 PRs that had left the hub queries, and
  # finding them meant cross-referencing three sources by hand.
  # One implementation of bulk quit/detach, shared by both boards.  The two
  # copies had already drifted: the Review Board suppressed
  # `kill-buffer-query-functions' and the Session Board did not, so the same
  # action prompted per buffer from one board and not the other.
  decknix-agent-session-lifecycle-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-lifecycle";
    src = ./agent-shell/session-lifecycle;
    packageRequires = [ ];
    testFiles = [ "decknix-agent-session-lifecycle-test.el" ];
  };

  decknix-session-board-model-el = mkEmacsTestedPackage {
    pname = "decknix-session-board-model";
    src = ./agent-shell/session-board;
    # trivialBuild compiles co-resident decknix-session-board.el too, so this
    # package needs EVERY dependency that file requires -- not only the
    # model's own.  The build guard caught exactly this: adding
    # `session-lifecycle' to the sibling alone failed the model's buildPhase
    # with "Cannot open load file: decknix-agent-session-lifecycle".
    packageRequires = [ decknix-sidebar-layout-el
                        decknix-agent-session-lifecycle-el ];
    testFiles = [ "decknix-session-board-model-test.el" ];
  };

  decknix-session-board-el = mkEmacsTestedPackage {
    pname = "decknix-session-board";
    src = ./agent-shell/session-board;
    # The item-table uses `decknix--layout-pr-key' from the sidebar model.
    # Tests and runtime both need it loaded, not merely forward-declared.
    packageRequires = [ decknix-session-board-model-el decknix-sidebar-layout-el
                        decknix-agent-session-lifecycle-el ];
    testFiles = [ "decknix-session-board-test.el" ];
  };

  # What a session is actually working on, observed from the file paths its
  # tool calls touch rather than inferred from its tags.
  decknix-session-assoc-el = mkEmacsTestedPackage {
    pname = "decknix-session-assoc";
    src = ./agent-shell/session-assoc;
    packageRequires = [ ];
    testFiles = [ "decknix-session-assoc-test.el" ];
  };

  # Bulk repo remedies, the repo counterpart to the Review and Session
  # Boards.  Split pure/side-effecting per AGENTS.md Rule 2.
  decknix-forge-board-model-el = mkEmacsTestedPackage {
    pname = "decknix-forge-board-model";
    src = ./agent-shell/forge-board;
    packageRequires = [ ];
    testFiles = [ "decknix-forge-board-model-test.el" ];
  };

  decknix-forge-board-el = mkEmacsTestedPackage {
    pname = "decknix-forge-board";
    src = ./agent-shell/forge-board;
    packageRequires = [ decknix-forge-board-model-el ];
    testFiles = [ "decknix-forge-board-test.el" ];
  };

  # Pure stage model for merged PRs: where each is on its way to
  # production (TeamCity, Kargo, CI-only or nothing to deploy), how long a
  # shipped one stays listed, and the compact label and next-step lines.
  decknix-ship-el = mkEmacsTestedPackage {
    pname = "decknix-ship";
    src = ./agent-shell/ship;
    testFiles = [ "decknix-ship-test.el" ];
  };

  # Watches the per-PR records /ship writes and feeds them to decknix-ship,
  # where they win over the deploy feeds.
  decknix-ship-progress-el = mkEmacsTestedPackage {
    pname = "decknix-ship-progress";
    src = ./agent-shell/ship;
    packageRequires = [ decknix-ship-el ];
    testFiles = [ "decknix-ship-progress-test.el" ];
  };

  decknix-sidebar-layout-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-layout";
    src = ./agent-shell/sidebar-layout;
    # `decknix-hub-icons' supplies the lifecycle shapes for worktree and
    # quota glyphs, and must be `require'd, not just listed: listing puts it
    # on the load path but loads nothing, and the quota tests failed in
    # isolation with void-function `decknix-lifecycle-shape' while passing
    # in a session that had already loaded it.
    #
    # `decknix-session-assoc' supplies the observed worktree association
    # the claim rule now prefers over tags.
    packageRequires = [ decknix-hub-icons-el decknix-session-assoc-el
                        # The attention states, so the sidebar and the
                        # jump share one definition.
                        decknix-attention-el
                        # Deploy stage of merged PRs: kept until shipped.
                        decknix-ship-el ];
    testFiles = [ "decknix-sidebar-layout-test.el" ];
  };

  # Render + expansion state for the above.  Split per AGENTS.md Rule 2.
  decknix-sidebar-layout-render-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-layout-render";
    src = ./agent-shell/sidebar-layout;
    # `decknix-hub-icons' for the per-attribute coloured glyphs on the
    # nested PR rows.  The nested rows had their own flat ASCII
    # indicators painted one severity colour, which lost the colour
    # vocabulary the old sidebar read at a glance.  Pure formatting, so
    # the dependency carries no side effects.
    packageRequires = [ decknix-sidebar-layout-el decknix-hub-icons-el
                        decknix-session-assoc-el decknix-attention-el
                        decknix-ship-el ];
    testFiles = [ "decknix-sidebar-layout-render-test.el" ];
  };

  # The Tasks section: Jira in progress and to pick up, chores and issues,
  # from the hub feeds, joined to the live session working each key.
  decknix-sidebar-tasks-el = mkEmacsTestedPackage {
    pname = "decknix-sidebar-tasks";
    src = ./agent-shell/sidebar-layout;
    packageRequires = [ decknix-sidebar-layout-el decknix-sidebar-layout-render-el
                        decknix-hub-icons-el decknix-session-assoc-el
                        decknix-attention-el decknix-ship-el ];
    testFiles = [ "decknix-sidebar-tasks-test.el" ];
  };

  decknix-browse-el = mkEmacsTestedPackage {
    pname = "decknix-browse";
    src = ./agent-shell/browse;
    packageRequires = [ ];
    testFiles = [ "decknix-browse-test.el" ];
  };

  decknix-repo-sync-el = mkEmacsTestedPackage {
    pname = "decknix-repo-sync";
    src = ./agent-shell/repo-sync;
    packageRequires = [ ];
    testFiles = [
      "decknix-repo-sync-test.el"
      "decknix-repo-sync-collapse-test.el"
    ];
  };

  # Cache + remedies (clear stale lock, retry one repo, visit, resweep) and the
  # sidebar section.  Split from the pure layer per AGENTS.md Rule 2.
  decknix-repo-sync-actions-el = mkEmacsTestedPackage {
    pname = "decknix-repo-sync-actions";
    src = ./agent-shell/repo-sync;
    packageRequires = [ decknix-repo-sync-el ];
    testFiles = [ "decknix-repo-sync-actions-test.el" ];
  };

  decknix-agent-compose-queue-el = mkEmacsTestedPackage {
    pname = "decknix-agent-compose-queue";
    src = ./agent-shell/compose-queue;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-compose-queue-test.el"
    ];
  };

  # PR B.80: QuickAction window-resolver carved from
  # `decknix--agent-quickaction-start'.  Two pure helpers:
  # `is-sidebar-p' classifies a window from already-evaluated
  # signals; `target-window' picks the window the new session
  # buffer should land in (sidebar -> main, plain -> cur).  Bulk
  # owns `selected-window' / `window-main-window' lookups and the
  # `agent-shell-start' invocation per Rule 2.
  decknix-agent-quickaction-window-el = mkEmacsTestedPackage {
    pname = "decknix-agent-quickaction-window";
    src = ./agent-shell/quickaction-window;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-quickaction-window-test.el"
    ];
  };

  # PR B.81: Workspace-persist policy carved from
  # `decknix--agent-auto-persist-workspace'.  Two pure helpers:
  # `persist-decision' resolves install-vs-no-op for the comint
  # input-filter hook; `ring-first-message' fetches the oldest
  # ring entry via a caller-supplied lookup fn (no `comint' /
  # `ring' dependency in the carved module).  Bulk owns the
  # `add-hook', `setq-local', and `agent-shell-subscribe-to'
  # side-effects per Rule 2.
  decknix-agent-workspace-persist-el = mkEmacsTestedPackage {
    pname = "decknix-agent-workspace-persist";
    src = ./agent-shell/workspace-persist;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-workspace-persist-test.el"
    ];
  };

  # PR B.82: Batch builders carved from `decknix--batch-launch'
  # and `decknix--batch-show-summary'.  Four pure transforms:
  # spec -> command, items -> tags, spec -> workspace, results
  # -> summary-rows.  Bulk owns the live `quickaction-start'
  # invocation, the `condition-case' result accumulation, and
  # the `*Batch Launch*' buffer rendering per Rule 2.
  decknix-agent-batch-build-el = mkEmacsTestedPackage {
    pname = "decknix-agent-batch-build";
    src = ./agent-shell/batch-build;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-batch-build-test.el"
    ];
  };

  # PR B.83: Session post-create policy carved from
  # `decknix--agent-session-new-post-create'.  Two pure helpers:
  # `flush-mode' resolves immediate-vs-deferred metadata strategy
  # given (conv-key, tags, workspace); `buffer-name' formats the
  # canonical "*Auggie: NAME*" name.  Bulk owns rename / setq-local
  # / `agent-shell-subscribe-to' side-effects per Rule 2.
  decknix-agent-post-create-el = mkEmacsTestedPackage {
    pname = "decknix-agent-post-create";
    src = ./agent-shell/post-create;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-post-create-test.el"
    ];
  };

  # Fork context hand-off (C-c s f / C-c A f).  Two pure helpers build
  # the first-message that primes a forked session with the source
  # session's provenance (provider label, session id, transcript path,
  # tags).  Bulk owns the provider lookups, `agent-shell-subscribe-to'
  # auto-send, and `shell-maker-submit' side-effects per AGENTS.md
  # Rule 2; this module only formats strings (no deps).
  decknix-agent-fork-el = mkEmacsTestedPackage {
    pname = "decknix-agent-fork";
    src = ./agent-shell/fork;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-fork-test.el"
    ];
  };

  # Resume continuation primer.  Separate-bridge providers (Claude,
  # Pi) do not reload prior context into the model on `--resume' --
  # only the buffer is repopulated -- so the model boots blank.  This
  # pure helper builds the lightweight primer auto-sent as the first
  # user message on resume; bulk owns the provider lookups,
  # `agent-shell-subscribe-to' one-shot, and `shell-maker-submit'
  # side-effects per AGENTS.md Rule 2 (this module only formats
  # strings -- no deps).
  decknix-agent-resume-primer-el = mkEmacsTestedPackage {
    pname = "decknix-agent-resume-primer";
    src = ./agent-shell/resume-primer;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-resume-primer-test.el"
    ];
  };

  # Native ACP `session/resume' on resume (#143 follow-up).  For
  # separate-bridge providers (Claude, Pi) whose CLI ignores `--resume'
  # in argv, resume the exact saved session over the wire via
  # `session/resume' -- the bridge reloads the transcript into the
  # model's context natively (same engine as `claude --resume'), so the
  # continuation primer becomes unnecessary.  Pure predicate carved +
  # ERT-tested; the `:around' advice on `agent-shell--initiate-session'
  # is registered in the heredoc per AGENTS.md Rule 2.
  decknix-agent-resume-native-el = mkEmacsTestedPackage {
    pname = "decknix-agent-resume-native";
    src = ./agent-shell/resume-native;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-resume-native-test.el"
    ];
  };

  # Worktree staleness for the sidebar.  `wt audit --json' computes merged
  # and orphan from git with no network, but the sidebar could not reach it:
  # placeholder rows come from the registry, which has no such flags, and the
  # placeholder render path is deliberately disk-free.  So the audit is cached
  # like every other hub fact and read from cache; nil means UNKNOWN, never
  # "not stale", so a row is shown until something proves it can be hidden.
  # Pure predicate + parser carved + ERT-tested, including against the real
  # audit output; the refresh hook lives in the heredoc per AGENTS.md Rule 2.
  decknix-hub-wt-stale-el = mkEmacsTestedPackage {
    pname = "decknix-hub-wt-stale";
    src = ./agent-shell/hub-wt-stale;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-wt-stale-test.el"
    ];
  };

  # Review threads as data: the per-thread detail an Emacs review surface
  # renders, as opposed to the counts the sidebar glyphs need.  The unit is a
  # THREAD (file, line, resolution, ordered conversation) because that is what
  # a reviewer acts on.  Paginated, unlike the glyph query, since a truncated
  # conversation is worse than a refused one.  Pure parse/group/summary layers
  # carved + ERT-tested, including against a real GitHub response; the `gh api'
  # call and the rendering live outside per AGENTS.md Rule 2.
  # `decknix-pr-review-view' is the reading surface over it (`v' on the
  # Review Board): one buffer per PR, every `gh' call in a child process.
  decknix-review-threads-el = mkEmacsTestedPackage {
    pname = "decknix-review-threads";
    src = ./agent-shell/review-threads;
    packageRequires = [ ];
    extraSiteFiles = [ "decknix-pr-review-view.el" ];
    testFiles = [
      "decknix-review-threads-test.el"
      "decknix-pr-review-view-test.el"
    ];
  };

  # Interactive plan-review surface (#157): `*Plan Review: <session>*'
  # workbench with pluggable diagram backends (mermaid/mmdc, plantuml,
  # d2, dot/graphviz), phase/step progress visualization, per-step inline
  # annotations, HTML canvas (`V'), and `C-c C-c' submit back to the
  # session.
  decknix-plan-review-el = mkEmacsTestedPackage {
    pname = "decknix-plan-review";
    src = ./agent-shell/plan-review;
    packageRequires = [ ];
    testFiles = [
      "decknix-plan-review-test.el"
    ];
  };

  # Unified task lineage (#154) and per-session subtask-journey timeline
  # (#155, bound to `C-c s j'): threads `task -> subtasks -> sessions ->
  # PRs -> deploy -> done' with roll-up phase and attention.
  decknix-task-lineage-el = mkEmacsTestedPackage {
    pname = "decknix-task-lineage";
    src = ./agent-shell/lineage;
    packageRequires = [ ];
    extraSiteFiles = [ "decknix-task-journey.el" ];
    testFiles = [
      "decknix-task-lineage-test.el"
    ];
  };

  # Remembers which PR a branch had, so a merged worktree stops rendering
  # as `wip' with its number thrown away.  `wip' is meant to mean "not yet
  # promoted to a PR"; it also meant "PR merged", because a placeholder row
  # selects worktrees lacking a matching OPEN PR and both cases satisfy
  # that.  Identity only: the feed carries open PRs and so can never report
  # a merge, only an absence, which is why state is resolved through the
  # existing URL-keyed cache instead of stored here.  Pure key/harvest/
  # label/visibility layers carved + ERT-tested; the harvest hook on
  # `decknix--hub-refresh-wip' lives in the heredoc per AGENTS.md Rule 2.
  decknix-hub-pr-memory-el = mkEmacsTestedPackage {
    pname = "decknix-hub-pr-memory";
    src = ./agent-shell/hub-pr-memory;
    packageRequires = [ ];
    testFiles = [
      "decknix-hub-pr-memory-test.el"
    ];
  };

  # Resume-time capture of prompt state, because "no ` Me ' label after
  # resuming" has now been diagnosed four times from state read minutes
  # after the sighting, and on 01a0b2e2 every known mechanism was ruled
  # out: marker present, `init-finished' t, `point-max' on screen.  The
  # fault is transient, so it is sampled ACROSS the resume rather than
  # once after it.  Records `pos-visible-in-window-p', never `window-end',
  # which is not evidence for an overlay-drawn prompt.  Pure format and
  # anomaly layers carved + ERT-tested; the hooks live in the heredoc per
  # AGENTS.md Rule 2.
  decknix-agent-prompt-probe-el = mkEmacsTestedPackage {
    pname = "decknix-agent-prompt-probe";
    src = ./agent-shell/prompt-probe;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-prompt-probe-test.el"
    ];
  };

  # Reclaims the top of every agent-shell buffer: the ~14-line ASCII-art
  # banner becomes a one-line greeting that names the provider, and the
  # five bootstrapping setup sections fold into one collapsed group.  On a
  # resumed session those two together were the whole first screenful.
  # Pure string/plist layers here; the `:override' on each provider
  # `--welcome-message' and the `:filter-args' on the bootstrapping
  # fragment writer live in the heredoc per Rule 2.
  decknix-agent-welcome-el = mkEmacsTestedPackage {
    pname = "decknix-agent-welcome";
    src = ./agent-shell/welcome;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-welcome-test.el"
    ];
  };

  # Turn-end signal sensing.  `decknix-session-state' classifies a
  # session from a signals plist, but two of the signals it documents
  # (`:attention' "asked a question", `:done' "work complete") had no
  # feeder from the agent side -- so a session blocked on your answer
  # reported plain "ready" and looked idle.  This package reads the
  # evidence agent-shell renders and then discards (plan entry statuses,
  # ACP stopReason, the closing message) and turns it into those signals
  # plus an `asking' status.  Pure judgement + buffer-local capture here;
  # the advice/subscription wiring stays in the heredoc per Rule 2.
  decknix-agent-turn-signals-el = mkEmacsTestedPackage {
    pname = "decknix-agent-turn-signals";
    src = ./agent-shell/turn-signals;
    # Test-time only: the status test composes this package's refinement
    # with the heartbeat backstop the way the heredoc installs them.
    packageRequires = [ decknix-agent-heartbeat-watch-el ];
    # What a closing question expects (verdict, reply kind), required by
    # turn-signals itself, so it ships in the same derivation.
    extraSiteFiles = [
      "decknix-agent-turn-ask.el"
    ];
    testFiles = [
      "decknix-review-gate-fixtures.el"
      "decknix-agent-turn-signals-test.el"
      "decknix-agent-turn-working-test.el"
      "decknix-agent-turn-ask-test.el"
    ];
  };

  # Sub-agent liveness state derivation (#144, agent resourcing
  # Feature 1).  Pure ladder over transcript mtime + parent liveness
  # (running / active / done) so the sidebar can colourise sub-agent
  # rows instead of the flat `shadow' face.  Render side-effects stay
  # in workspace-bulk per AGENTS.md Rule 2; this module only decides
  # (no deps beyond built-in time-date).
  # Winner undo that discards layouts it can no longer restore, rather than
  # erroring on "Attempt to delete main window" when the sidebar is open.
  decknix-winner-safe-el = mkEmacsTestedPackage {
    pname = "decknix-winner-safe";
    src = ./agent-shell/winner-safe;
    packageRequires = [ ];
    testFiles = [ "decknix-winner-safe-test.el" ];
  };

  # `C-x +' that balances only the main window area (the sidebar is a
  # side window) and evens rows and columns across nested splits.
  decknix-window-balance-el = mkEmacsTestedPackage {
    pname = "decknix-window-balance";
    src = ./agent-shell/window-balance;
    testFiles = [ "decknix-window-balance-test.el" ];
  };

  decknix-agent-subagent-state-el = mkEmacsTestedPackage {
    pname = "decknix-agent-subagent-state";
    src = ./agent-shell/subagent-state;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-subagent-state-test.el"
    ];
  };

  # Per-conversation resource aggregation (#145, agent resourcing
  # Feature 2).  Pure, category-pluggable layer that normalises a
  # conversation's sub-agents / linked PRs / linked repos (hub-enriched
  # by URL) into an attention-rolled-up tree for the `C-c s a' view.
  # Impure collection + the interactive display stay in main-bulk per
  # AGENTS.md Rule 2.
  decknix-agent-resourcing-el = mkEmacsTestedPackage {
    pname = "decknix-agent-resourcing";
    src = ./agent-shell/resourcing;
    # Multi-file: the pure aggregator + the `*Agent Resources*' view
    # (decknix-agent-resourcing-ui.el `require's the pure sibling and
    # only reads live state via bound-and-true-p / declare-function).
    extraSiteFiles = [
      "decknix-agent-resourcing-ui.el"
    ];
    packageRequires = [
      decknix-agent-subagent-state-el
      decknix-agent-url-parse-el
    ];
    testFiles = [
      "decknix-agent-resourcing-test.el"
    ];
  };

  # PR B.84: Pure rg/jq shell-command builders carved from
  # `decknix--agent-session-rg-search-fast' /
  # `decknix--agent-session-rg-search-thorough'.  The bulk callers
  # retain ownership of `make-process' + `accept-process-output'
  # per Rule 2; this module pins the exact pipeline shape and
  # quoting so future refactors can't silently break the rg/jq
  # invocation.
  decknix-agent-rg-search-command-el = mkEmacsTestedPackage {
    pname = "decknix-agent-rg-search-command";
    src = ./agent-shell/rg-search-command;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-rg-search-command-test.el"
    ];
  };

  # PR B.48: current/require session-id + conv-key accessors
  # carved out of `decknix-agent-shell-main' (main-bulk).  Co-
  # resident with the rest of the agent/ persistence + detection
  # cluster.  Owns the read-only `-current-session-id' plus the
  # two error-raising require helpers used as the first form in
  # almost every interactive command that operates on the current
  # session.  The buffer-local `decknix--agent-auggie-session-id'
  # defvar stays in main-bulk -- it is initialised inside the
  # agent-shell startup hook (a side-effect that belongs in the
  # heredoc by Rule 2).
  # Pure lifecycle-state classifier for the agent board (#150): turns
  # observable signals into a state + attention score.  No deps; sole
  # occupant of `agent-shell/state/'.  Soft-required by
  # `decknix-agent-session-id' to decorate + attention-sort the
  # live-sessions list/board.
  decknix-session-state-el = mkEmacsTestedPackage {
    pname = "decknix-session-state";
    src = ./agent-shell/state;
    packageRequires = [ ];
    testFiles = [
      "decknix-session-state-test.el"
    ];
  };

  # Arm a session to auto-close after a clean turn (verdict posted).  Owns the
  # per-buffer phase (armed/closing), the countdown lifecycle, and the "closing"
  # status injection consumed by `C-c b' + the sidebar.  Pure countdown/status
  # helpers ERT-tested; the advice onto shell-maker-finish-output / heartbeat is
  # wired in the heredoc.
  decknix-agent-auto-close-el = mkEmacsTestedPackage {
    pname = "decknix-agent-auto-close";
    src = ./agent-shell/auto-close;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-auto-close-test.el"
    ];
  };

  decknix-agent-session-id-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-id";
    src = ./agent-shell/agent;
    # Buffer-scoped conversation lookup is the authoritative first choice in
    # `decknix--agent-require-conv-key'; session-state decorates live sessions.
    packageRequires = [
      decknix-agent-buffer-lookup-el
      decknix-session-state-el
    ];
    testFiles = [
      "decknix-agent-session-id-test.el"
    ];
  };

  # Magit-style DB connect over jumpbox tunnels (sole occupant of `db/').
  # Pure deps only (transient / sql / seq / subr-x are built-in), so no
  # `packageRequires'.  Services come from `decknix-db-services', populated
  # by the ExampleCloud config; the package ships empty.
  decknix-db-el = mkEmacsTestedPackage {
    pname = "decknix-db";
    src = ./db;
    packageRequires = [ ];
    testFiles = [
      "decknix-db-test.el"
    ];
  };

  # PR B.46: custom auggie command discovery carved out of
  # `decknix-agent-shell-main' (main-bulk).  Co-resident with the
  # rest of the agent/ persistence + detection cluster.  Owns the
  # user-tunable `decknix--agent-command-dirs' defvar plus the two
  # pure scanners that back the `decknix-agent-command-{run,new,
  # edit}' commands and the inline command-files lookup in the
  # session-grep annotation path (~main-bulk:362).  Fully pure --
  # only filesystem reads via `directory-files' and `with-temp-
  # buffer' over the YAML frontmatter.
  decknix-agent-command-discover-el = mkEmacsTestedPackage {
    pname = "decknix-agent-command-discover";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-command-discover-test.el"
    ];
  };

  # PR B.45: workspace + branch detection helpers carved out
  # of `decknix-agent-shell-main' (main-bulk).  Co-resident with
  # the rest of the agent/ persistence + detection cluster.
  # Owns the three pure detectors that the session-creation /
  # PR-quick-action flows use to suggest a workspace directory
  # and the current git branch, plus the user-tunable
  # `decknix-agent-workspace-roots' defvar that seeds the third
  # tier of the PR lookup heuristic.  The two cross-bulk call
  # sites in workspace-bulk (~lines 1330 / 1579, both inside
  # `fboundp' guards in the PR review quick-action picker)
  # reach `decknix--agent-pr-detect-workspace' through the
  # heredoc's `(require ...)' chain.
  decknix-agent-workspace-detect-el = mkEmacsTestedPackage {
    pname = "decknix-agent-workspace-detect";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-workspace-detect-test.el"
    ];
  };

  # PR B.43: tags read accessors carved out of
  # `decknix-agent-shell-main' (main-bulk).  Co-resident in
  # `agent-shell/agent/' beside the existing
  # `decknix-agent-tags-store' (which owns load / save /
  # conversations) and the per-conversation persistence pairs.
  # Owns the two pure read accessors that resolve a session-id
  # or a conv-key to the conversation's tag list.  The many
  # call sites in main-bulk / workspace-bulk / progress / nix
  # heredoc reach the symbols through the heredoc's
  # `(require ...)' chain.
  decknix-agent-tags-read-el = mkEmacsTestedPackage {
    pname = "decknix-agent-tags-read";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-tags-read-test.el"
    ];
  };

  # PR B.42: per-conversation lastAccessed stamp carved out
  # of `decknix-agent-shell-main' (main-bulk).  Sister of B.37 /
  # B.40 in the `agent-shell/agent/' persistence cluster.  Owns
  # the touch / last-accessed pair that mediates the
  # `~/.config/decknix/agent-sessions.json' "lastAccessed"
  # field, used by user-facing operations (tag, rename, resume,
  # create) to bump a conversation's recency for the
  # conversation-grouped picker's sort.  Loaded at the same point
  # in the heredoc as the other agent/ persistence helpers so
  # the two call sites in main-bulk (~lines 895 / 991-992)
  # resolve cleanly.
  decknix-agent-conv-recency-el = mkEmacsTestedPackage {
    pname = "decknix-agent-conv-recency";
    src = ./agent-shell/agent;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-conv-recency-test.el"
    ];
  };

  # PR B.40: per-conversation workspace persistence carved out
  # of `decknix-agent-shell-main' (main-bulk).  Sits beside
  # `decknix-agent-session-model' in `agent-shell/agent/' as a
  # parallel persistence module owning the three storage
  # primitives that mediate the
  # `~/.config/decknix/agent-sessions.json' "workspace" field --
  # one reader, one direct writer (CONV-KEY known) and one
  # session-id-resolved writer that hops through
  # `decknix--agent-conversation-key-for-session'.  Loaded at
  # the same point in the heredoc as the other agent/
  # persistence helpers so the resume-time reads at main-bulk
  # (lines 1016 / 1123 / 1141 / 1550 / 2023 / 4663) and the
  # workspace-bulk picker (lines 1071 / 3545) resolve cleanly.
  decknix-agent-session-workspace-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-workspace";
    src = ./agent-shell/agent;
    # Top-level requires: tags-store (shared JSON persistence) +
    # conv-resolve (conv-key derivation for live buffers).
    packageRequires = [
      decknix-agent-tags-store-el
      decknix-agent-conv-resolve-el
    ];
    testFiles = [
      "decknix-agent-session-workspace-test.el"
    ];
  };

  decknix-agent-review-format-el = mkEmacsTestedPackage {
    pname = "decknix-agent-review-format";
    src = ./agent-shell/review;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-review-format-test.el"
    ];
  };

  # PR B.47: review @mention author + collaborators store carved
  # out of `decknix-agent-shell-main' (main-bulk).  Co-resident
  # with `decknix-agent-review-format' under `agent-shell/review'.
  # Owns the three user-tunable defvars (`-author', `-collaborators',
  # `-collaborators-file') plus the three accessors that back the
  # `decknix-agent-review-mode' @mention picker, the heredoc
  # yasnippet bodies (`,c' / `,a' / `,r' / `,o' / `,m' / `,f'),
  # and the `decknix-agent-review-add-collaborator' command.
  decknix-agent-review-collaborators-el = mkEmacsTestedPackage {
    pname = "decknix-agent-review-collaborators";
    src = ./agent-shell/review;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-review-collaborators-test.el"
    ];
  };

  # PR B.60: follow-up id generator + describe formatter carved out
  # of `decknix-agent-shell-main' (main-bulk).  Co-resident with
  # `decknix-agent-review-format' under `agent-shell/review'.  The
  # I/O counterparts (`-followups-read', `-followups-write',
  # `-followup-set-status', `-followup-delete') live in the sibling
  # `decknix-agent-review-followup-io' package (PR B.61).
  decknix-agent-review-followup-format-el = mkEmacsTestedPackage {
    pname = "decknix-agent-review-followup-format";
    src = ./agent-shell/review;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-review-followup-format-test.el"
    ];
  };

  # PR B.61: follow-up stash JSON persistence carved out of
  # `decknix-agent-shell-main' (main-bulk).  Owns the user-tunable
  # `decknix-agent-review-followups-file' defvar and the
  # read/write/set-status/delete quartet that compose around it.
  # The interactive review-mode commands (`-flag-followup',
  # `-list-followups') stay in main-bulk and call into this module
  # via `(require 'decknix-agent-review-followup-io)' from the
  # heredoc.
  decknix-agent-review-followup-io-el = mkEmacsTestedPackage {
    pname = "decknix-agent-review-followup-io";
    src = ./agent-shell/review;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-review-followup-io-test.el"
    ];
  };

  # PR B.62: review submit/route helpers carved out of
  # `decknix-agent-shell-main' (main-bulk).  Owns the
  # `decknix-agent-review-jira-drafts-dir' defvar and the five
  # route helpers (`-content-for-route' pure transform plus the
  # four `-submit-{to-agent,pr,jira,file}' destinations).  The
  # interactive entry point `decknix-agent-review-submit' (bound
  # to `C-c C-c' in review-mode) stays in main-bulk and dispatches
  # into this module by symbol.  Depends on
  # `decknix-agent-review-format' for `-strip-meta'.
  decknix-agent-review-submit-el = mkEmacsTestedPackage {
    pname = "decknix-agent-review-submit";
    src = ./agent-shell/review;
    packageRequires = [
      decknix-agent-review-format-el
      decknix-agent-compose-wait-el
    ];
    testFiles = [
      "decknix-agent-review-submit-test.el"
    ];
  };

  # Per-directory CWD cache.  `agent-shell-cwd' asks `project-current'
  # for a VC root once per tool-call label while a response streams.
  # Our agents mostly run at the workspace root (~/Code/examplecloud/),
  # which is not itself a repo -- nor are ~/Code or ~ -- so the lookup
  # walks to `/', finds nothing, and project.el does not cache that
  # negative answer: 2.61ms per call there versus 0.02ms inside a repo.
  # Held 12% of main-thread samples in the wedged-daemon profile.
  # Installed via the upstream `agent-shell-cwd-function' hook, so no
  # advice is needed.
  decknix-agent-cwd-cache-el = mkEmacsTestedPackage {
    pname = "decknix-agent-cwd-cache";
    src = ./agent-shell/cwd-cache;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-cwd-cache-test.el"
    ];
  };

  # Re-review routing: when the author presses GitHub's "re-request
  # review", the hub already resurfaces the row (`re_requested' ->
  # `decknix--hub-requests-reviewed-visible-p').  This decides where
  # opening it lands -- reusing the live review buffer, else resuming
  # the saved session, else a fresh review -- so the agent's prior
  # review is carried forward instead of re-derived.  The pure routing
  # is ERT-covered; the hub row's tint/glyph consume
  # `decknix-agent-re-review-item-p' via `fboundp' guards, so the
  # sidebar degrades gracefully if this package is absent.
  decknix-agent-re-review-el = mkEmacsTestedPackage {
    pname = "decknix-agent-re-review";
    src = ./agent-shell/review;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-re-review-test.el"
    ];
  };

  # PR B-Bulk.1: bulk extraction of the context-panel sub-heredoc.
  # Verbatim move of 35 declarations (576 lines of forms + commentary)
  # from the four `+ optionalString cfg.context.enable ''..''` sub-heredocs
  # into a single .el file packaged via plain trivialBuild.  Tests are
  # deferred (FIXME(arch-debt)) until follow-up B.22+ PRs slice the
  # module into individually-tested feature units.  The package's
  # `(require ...)' lives back in `cfg.context.enable' so the
  # cross-feature `fboundp' guards in main/workspace stay correct
  # (`fboundp' returns nil iff the module is not loaded).
  # PR: async context fetch.  The GitHub/CI/review fetches now have
  # pure parse/shape cores plus non-blocking `-gh-async' siblings so the
  # on-create refresh (fired per restored session buffer) and the 60s CI
  # poll never freeze the main thread on `gh' network latency.  Those
  # cores + the async runner contract are pinned by an ERT suite, so the
  # module graduates from plain `trivialBuild' to `mkEmacsTestedPackage'
  # (starting to pay down the arch-debt FIXME in the module header).
  decknix-agent-shell-context-el = mkEmacsTestedPackage {
    pname = "decknix-agent-shell-context";
    src = ./agent-shell/context;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-shell-context-test.el"
    ];
  };

  # PR B-Bulk.2: bulk extraction of the two cfg.hub.enable sub-heredocs.
  # Verbatim move of 167 declarations (162 from hub-A + 5 from hub-B,
  # roughly 2,800 lines of forms + commentary) into a single .el file
  # packaged via plain trivialBuild.  Lives in its own `hub-bulk/' src
  # dir (not `hub/') so trivialBuild does not byte-compile this 3000-line
  # file as a sibling of every individually-tested hub helper module —
  # those packages stay independently fast to rebuild.  Tests are
  # deferred (FIXME(arch-debt)); follow-up B.22+ PRs slice this into
  # tested sub-modules using `mkEmacsTestedPackage'.  The 7 helper
  # `(require 'decknix-hub-...)' calls and all top-level side-effects
  # (cache restores, watcher start, advice on
  # `agent-shell-workspace-sidebar-refresh', timers) stay in the
  # heredoc immediately after the
  # `(require 'decknix-agent-shell-hub)' line so load-order
  # semantics and the 22 cross-feature `fboundp' guards stay correct.
  decknix-agent-shell-hub-el = mkEmacsTestedPackage {
    pname = "decknix-agent-shell-hub";
    src = ./agent-shell/hub-bulk;
    # Bulk module `(require 'decknix-hub-file-event)' at top-level for
    # the atomic-rename-aware file-notify event helper, and
    # `(require 'decknix-hub-path-facts)' for the disk-free render-path
    # path accessors (row badge + WIP placeholder rows read the cache
    # instead of stat-ing per row every 2 s).
    packageRequires = [
      decknix-hub-file-event-el
      decknix-hub-path-facts-el
      decknix-agent-tags-read-el
      decknix-attention-el
      decknix-hub-cache-write-el
    ];
    testFiles = [
      "decknix-hub-worktree-persistence-test.el"
      "decknix-hub-worktree-cache-test.el"
      "decknix-hub-worktree-badge-test.el"
      "decknix-hub-worktree-workspace-roots-test.el"
      "decknix-hub-session-snapshot-test.el"
    ];
  };

  # Picker selection coerce: pure helper that unwraps
  # `embark-selected-candidates' (returns `(TYPE . CANDS)' where TYPE
  # is the multi-category symbol and CANDS is the list of bare
  # candidate strings) into a flat candidate list the session picker
  # can iterate without feeding the leading symbol to `gethash'.
  # Carved out of `decknix-agent-session-picker' (main-bulk) so the
  # contract is independently testable without a live minibuffer.
  decknix-picker-selections-el = mkEmacsTestedPackage {
    pname = "decknix-picker-selections";
    src = ./agent-shell/picker-selections;
    packageRequires = [ ];
    testFiles = [
      "decknix-picker-selections-test.el"
    ];
  };

  # Pure planner for multi-session bulk send.  Partitions a list of
  # live agent-shell buffers into idle (submit immediately) and busy
  # (enqueue) groups so concurrent large context uploads don't
  # saturate the uplink and trigger 408 Request Timeout responses.
  # The interactive orchestration (compose buffer, minor mode,
  # dispatch) stays in main-bulk per AGENTS.md Rule 2.
  decknix-agent-session-bulk-send-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-bulk-send";
    src = ./agent-shell/session-bulk-send;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-session-bulk-send-test.el"
    ];
  };

  # Explicit-approval dispatcher (receiver half).  The `decknix-agent-dispatch'
  # CLI drops a private request file naming ONE full session UUID; this module
  # delivers it at most once through `decknix--compose-submit-after-wait' and
  # writes a receipt.  Installing it is inert: no timer, watch or directory
  # exists until `decknix-agent-dispatch-mode' is on (at startup by default,
  # `dispatch.enableOnStart').  The submit,
  # session-id and buffer lookups are injectable seams, so the suite never
  # reaches a real session.  See the Emacs AGENTS.md "Agent dispatch" section.
  decknix-agent-dispatch-el = mkEmacsTestedPackage {
    pname = "decknix-agent-dispatch";
    src = ./agent-shell/dispatch;
    packageRequires = [ ];
    testFiles = [
      "decknix-agent-dispatch-test.el"
    ];
  };

  # Control watcher for the dispatcher: `decknix session dispatch on|off'
  # drops a request in agent-dispatch/control/ and this turns
  # `decknix-agent-dispatch-mode' on or off, recording who armed it.  It
  # never delivers anything itself; the arm call is a seam in the suite.
  decknix-agent-dispatch-control-el = mkEmacsTestedPackage {
    pname = "decknix-agent-dispatch-control";
    src = ./agent-shell/dispatch-control;
    packageRequires = [ decknix-agent-dispatch-el ];
    testFiles = [
      "decknix-agent-dispatch-control-test.el"
    ];
  };

  # Lane state export for `decknix session status/list --live/send'.  One
  # change-only JSON file per live session plus a heartbeat under
  # $XDG_STATE_HOME/decknix/sessions/, so a coordinator agent can see what a
  # lane is doing (working / background / asking / idle ...) without asking
  # Emacs.  Read-only: it never sends anything.  Spec:
  # docs/specs/session-messaging/spec.md.
  decknix-agent-session-export-el = mkEmacsTestedPackage {
    pname = "decknix-agent-session-export";
    src = ./agent-shell/session-export;
    packageRequires = [ decknix-hub-cache-write-el ];
    testFiles = [
      "decknix-agent-session-export-test.el"
    ];
  };

  # Sender half.  The shell test runs in the build against a throwaway state
  # dir, so a red CLI test fails the system build just like an ERT failure.
  decknix-agent-dispatch-cli =
    let
      cliInputs = with pkgs; [ coreutils jq findutils ];
      app = pkgs.writeShellApplication {
        name = "decknix-agent-dispatch";
        runtimeInputs = cliInputs;
        text = lib.concatStringsSep "\n"
          (lib.drop 1 (lib.splitString "\n"
            (builtins.readFile ./agent-shell/scripts/decknix-agent-dispatch.sh)));
      };
    in
    pkgs.runCommand "decknix-agent-dispatch-checked"
      { nativeBuildInputs = cliInputs ++ [ pkgs.diffutils pkgs.bash ]; }
      ''
        bash ${./agent-shell/scripts/decknix-agent-dispatch-test.sh} \
          ${app}/bin/decknix-agent-dispatch
        mkdir -p $out/bin
        ln -s ${app}/bin/decknix-agent-dispatch $out/bin/decknix-agent-dispatch
      '';

  # PR B-Bulk.3a: bulk extraction of the always-loaded core (always-1
  # + always-tail sub-heredocs).  Verbatim move of 254 declarations
  # (~4,800 lines), isolated in its own `main-bulk/' src dir to keep
  # co-resident byte-compilation off other in-tree modules.  Always
  # loaded — there is no feature gate for the agent-shell core.
  #
  # Wired through `mkEmacsTestedPackage' so the bot-aware review flow
  # in `decknix-agent-shell-main-link.el' gets ERT coverage at build
  # time (the rest of main-bulk remains test-deferred, FIXME(arch-debt)).
  # `extraSiteFiles' lists the seven non-pname siblings so the narrowed
  # installPhase still ships every main-bulk file into the daemon's
  # load-path (matching plain trivialBuild's default *.el install).
  # C-c b picker category (Requests/WIP/Other) + attention order: pure
  # classifier over a session's tags, needs-you-first ordering and the
  # sidebar's state prefix.  ERT-tested; the picker wiring lives in main-bulk.
  decknix-agent-picker-category-el = mkEmacsTestedPackage {
    pname = "decknix-agent-picker-category";
    src = ./agent-shell/picker-category;
    # The attention states and the sidebar's state glyphs and faces, so the
    # picker ranks and draws sessions exactly as the sidebar does.
    packageRequires = [ decknix-attention-el decknix-sidebar-layout-el ];
    testFiles = [ "decknix-agent-picker-category-test.el" ];
  };

  decknix-agent-shell-main-el = mkEmacsTestedPackage {
    pname = "decknix-agent-shell-main";
    src = ./agent-shell/main-bulk;
    # `decknix-picker-selections' is required at runtime by
    # `decknix-agent-shell-main-session.el' for the multi-select
    # post-processing in `decknix-agent-session-picker'; it is also
    # needed on `load-path' while byte-compiling the bulk siblings.
    # `decknix-agent-session-bulk-send' provides the pure partition
    # logic (`decknix--session-bulk-send-plan') consumed by
    # `decknix--session-bulk-dispatch' in main-session.
    # `decknix-agent-provider' is `(require)'d at top level by both
    # `-main-session.el' and `-main-link.el' (provider registry +
    # command/config builders), so it must be on the native-comp
    # load-path for the post-install pass over those extraSiteFiles.
    # `decknix-agent-purposes' is `(require)'d by `-main-link.el' for
    # the per-purpose (provider, model) resolver consulted by
    # `decknix--agent-review-get-params'.
    # `decknix-agent-spawn-queue' paces bulk saved-session restores so
    # a multi-select resume does not cold-start dozens of Claude/Pi
    # bridges at once.  `decknix-agent-conv-resolve' supplies the
    # conversation key read by the saved-session picker dispatch path.
    # `decknix-agent-session-restart' owns the pure orphan-bridge
    # predicate consumed by the startup reaper in main-session.
    # The four compose packages are what
    # `decknix-agent-compose-deliver-test' drives the real compose
    # commands through, so the interrupt-then-submit path is tested in
    # the module that owns it rather than only as a pure predicate.
    # `decknix-agent-session-lifecycle' decides where the windows of a
    # quit or detached session go, shared with both boards.
    packageRequires = [ decknix-picker-selections-el
                        decknix-agent-session-lifecycle-el
                        decknix-agent-session-bulk-send-el
                        decknix-agent-provider-el
                        decknix-agent-conv-resolve-el
                        decknix-agent-session-restart-el
                        decknix-agent-purposes-el
                        decknix-agent-picker-category-el
                        decknix-agent-spawn-queue-el
                        decknix-agent-compose-wait-el
                        decknix-agent-compose-queue-el
                        decknix-agent-compose-busy-el
                        decknix-agent-compose-history-el ];
    extraSiteFiles = [
      "decknix-agent-shell-main-batch.el"
      "decknix-agent-shell-main-compose.el"
      "decknix-agent-shell-main-link.el"
      "decknix-agent-shell-main-misc.el"
      "decknix-agent-shell-main-review.el"
      "decknix-agent-shell-main-session.el"
      "decknix-agent-shell-main-tags.el"
    ];
    testFiles = [
      "decknix-agent-review-bot-test.el"
      "decknix-agent-session-picker-test.el"
      "decknix-agent-session-resume-background-test.el"
      "decknix-agent-compose-deliver-test.el"
      "decknix-agent-session-quit-test.el"
      "decknix-agent-session-bulk-dispatch-test.el"
    ];
  };

  # PR B-Bulk.3b: bulk extraction of the cfg.workspace.enable
  # sub-heredoc.  Verbatim move of 197 declarations (~3,500 lines)
  # including the `decknix--sb-stub' macro and its 9 placeholder
  # transient suffix expansions (which travel together).  Packaged
  # via plain trivialBuild in its own `workspace-bulk/' src dir so
  # trivialBuild doesn't byte-compile this 4,000-line file as a
  # sibling of every individually-tested workspace helper module
  # (sidebar-format, sidebar-toggles, sidebar-row-actions).  Tests
  # deferred (FIXME(arch-debt)).  The 14 cross-feature `fboundp'
  # guards on hub symbols stay correct because the hub bulk module
  # is gated independently by cfg.hub.enable.
  # People behind the sidebar `p' row action: pure lookup of a PR's raw hub
  # item (across Reviews items + WIP repos) + a formatter for authors /
  # requested reviewers / approvers / blockers.  ERT-tested; the transient
  # suffix + display buffer live in workspace-bulk.
  decknix-hub-people-el = mkEmacsTestedPackage {
    pname = "decknix-hub-people";
    src = ./agent-shell/hub-people;
    testFiles = [ "decknix-hub-people-test.el" ];
  };

  decknix-agent-shell-workspace-el = mkEmacsTestedPackage {
    pname = "decknix-agent-shell-workspace";
    src = ./agent-shell/workspace-bulk;
    # Depends on hub and toggles to build the flat sidebar Toggles
    # transient; depends on progress and attention-filter to resolve
    # the corresponding suffixes.  Also depends on sidebar-previous +
    # live-sessions: this package owns the Previous-Sessions
    # snapshot/restore/save entry points, so the reload-persistence
    # regression test (which spans all three) lives here.  Neither
    # leaf package depends back on workspace, so the layering stays
    # acyclic.
    #
    # ci-filter + mention-bot are added explicitly (not transitively
    # reachable via hub-bulk, which only pulls hub-file-event) so the
    # state round-trip test can `(require ...)` the real special defvars
    # (`decknix--hub-ci-filter', `-mention-filter', `-show-bots') and the
    # `-normalize' helpers the restorer calls.  age-presets is already
    # transitive via decknix-sidebar-toggles-el.
    packageRequires = [
      decknix-agent-shell-hub-el
      decknix-sidebar-toggles-el
      decknix-progress-el
      decknix-hub-attention-filter-el
      decknix-sidebar-previous-el
      decknix-sidebar-grouping-el
      # Co-resident worktree-picker.el requires the async audit cache.
      decknix-hub-wt-stale-el
      decknix-session-watch-el
      decknix-agent-live-sessions-el
      decknix-hub-ci-filter-el
      decknix-hub-mention-bot-el
      # auto-review mode is persisted by the sidebar state save/restore
      # below; on the load-path so the state round-trip test can
      # `(require 'decknix-auto-review)` for the real special defvar.
      decknix-auto-review-el
      # focus-steal mode is persisted by the same save/restore and the
      # Global Toggles transient suffix lives in this module; on the
      # load-path so the round-trip test can `(require 'decknix-focus)`.
      decknix-focus-el
      # People row action (`p'): the pure lookup + formatter used by
      # `decknix--sb-act-people' / `decknix--sidebar-show-people'.
      decknix-hub-people-el
      # The board focus is persisted with the toggles; on the load-path so
      # the round-trip test can `(require 'decknix-board-focus)'.
      decknix-board-el
    ];
    extraSiteFiles = [ "decknix-worktree-picker.el" ];
    testFiles = [
      "decknix-sidebar-toggles-key-uniqueness-test.el"
      "decknix-sidebar-previous-reload-test.el"
      "decknix-sidebar-state-roundtrip-test.el"
    ];
  };

  # == Custom slash commands ==
  # Deployed to ~/.claude/commands/ via agent-sync.  This is the shared
  # slash-command location read natively by BOTH Claude Code and Auggie,
  # so a single deployment covers both agents (consolidated from the old
  # ~/.augment/commands/ location).  The same files also fan out to Pi's
  # prompt-template dir (~/.pi/agent/prompts/) so each slash command is
  # available as a /name prompt under Pi too -- keeping commands portable
  # across every supported agent.  User-created commands (regular files)
  # coexist in each directory and are not affected by Nix.  On
  # `decknix switch`, Nix-managed ones are refreshed; runtime-created ones
  # persist.
  commandDir = ".claude/commands";
  # Pi reads prompt templates from this home-global dir; commands fan out
  # here in addition to .claude/commands (Pi does not read .claude/commands).
  piPromptDir = ".pi/agent/prompts";

  # Get list of command files for deployment
  commandFiles = builtins.readDir ./agent-shell/commands;

  # == User-level augment guidelines ==
  # Provides default formatting/response rules for Augment agents.
  guidelinesFile = ".augment-guidelines";

  # == Yasnippet prompt templates ==
  # Deployed to ~/.emacs.d/snippets/<mode>/ via home.file
  # Note: ''${ escapes Nix interpolation to produce literal ${ for yasnippet fields
  snippetDir = ".emacs.d/snippets/agent-shell-mode";
  batchSnippetDir = ".emacs.d/snippets/decknix-batch-compose-mode";
  reviewSnippetDir = ".emacs.d/snippets/decknix-agent-review-mode";

  mkSnippet = name: key: body: ''
    # -*- mode: snippet -*-
    # name: ${name}
    # key: ${key}
    # --
    ${body}
  '';

  snippets = {
    review = mkSnippet "review" "/review" ''
      Review `''${1:`(buffer-file-name (agent-shell--source-buffer))`}` for ''${2:$$$(yas-choose-value '("bugs" "performance" "readability" "security"))}.

      Focus on:
      - ''${3:specific concerns}

      ''${4:Additional context.}'';

    refactor = mkSnippet "refactor" "/refactor" ''
      Refactor ''${1:description} in `''${2:`(buffer-file-name (agent-shell--source-buffer))`}`.

      Follow the ''${3:$$$(yas-choose-value '("extract method" "rename" "move" "inline" "simplify" "DRY up"))} pattern.

      Requirements:
      - ''${4:requirements}'';

    test = mkSnippet "test" "/test" ''
      Write tests for ''${1:function/module} in `''${2:`(buffer-file-name (agent-shell--source-buffer))`}`.

      Cover:
      - ''${3:happy path}
      - ''${4:edge cases}
      - ''${5:error cases}

      Use the ''${6:existing test framework} already in the project.'';

    explain = mkSnippet "explain" "/explain" ''
      Explain how ''${1:code/concept} works in `''${2:`(buffer-file-name (agent-shell--source-buffer))`}`.

      I want to understand:
      - ''${3:specific aspects}'';

    fix = mkSnippet "fix" "/fix" ''
      Fix the ''${1:error/issue} in `''${2:`(buffer-file-name (agent-shell--source-buffer))`}`.

      Stack trace / error:
      ```
      ''${3:paste error here}
      ```

      ''${4:Additional context.}'';

    implement = mkSnippet "implement" "/implement" ''
      Implement ''${1:feature description}.

      Follow the pattern in `''${2:`(buffer-file-name (agent-shell--source-buffer))`}`.

      Requirements:
      - ''${3:requirements}

      ''${4:Additional context.}'';

    debug = mkSnippet "debug" "/debug" ''
      Debug why ''${1:symptom} is happening in `''${2:`(buffer-file-name (agent-shell--source-buffer))`}`.

      Relevant logs:
      ```
      ''${3:paste logs here}
      ```

      What I've tried:
      - ''${4:steps taken}'';

    pr-review-request = mkSnippet "pr-review-request" "/pr-review" ''
      Run \`.git-hooks/pr-request-review ''${1:$$$(yas-choose-value '("" "<PR number>" "<PR URL>"))}\` from the repo directory to post a review request to #code-reviews with reviewer @-mentions.''${0}'';
  };

  # == Yasnippet templates for batch compose mode ==
  # Deployed to ~/.emacs.d/snippets/decknix-batch-compose-mode/ via home.file
  batchSnippets = {
    group = mkSnippet "group" "---" ''
      --- ''${1:group-name}''${2: : ''${3:~/Code/}}
      ''${0}'';

    pr = mkSnippet "PR URL" "pr" ''
      https://github.com/''${1:owner}/''${2:repo}/pull/''${3:number}''${0}'';
  };

  # == Yasnippet templates for the inline review buffer ==
  # Deployed to ~/.emacs.d/snippets/decknix-agent-review-mode/ via home.file.
  # Option-1 annotation patterns. Authoring identity resolves via
  # `decknix--agent-review-author', so `user-login-name' is the default
  # but can be overridden per-session with `decknix-agent-review-author'.
  reviewSnippets = {
    comment = mkSnippet "comment" ",c" ''
      > 💬 **''${1:`(decknix--agent-review-author)`}:** ''${0}'';

    approve = mkSnippet "approve" ",a" ''
      > ✅ **''${1:`(decknix--agent-review-author)`}:** approved''${0:.}'';

    reject = mkSnippet "reject" ",r" ''
      > ❌ **''${1:`(decknix--agent-review-author)`}:** reject — ''${2:reason}''${0}'';

    option = mkSnippet "option-pick" ",o" ''
      > 🔀 **''${1:`(decknix--agent-review-author)`}:** option ''${2:B}''${0: — reason}'';

    mention = mkSnippet "mention" ",m" ''
      > 💬 **''${1:$$(decknix--agent-review-read-collaborator)}:** ''${0}'';

    followup = mkSnippet "follow-up" ",f" ''
      > 🚩 **''${1:`(decknix--agent-review-author)`}:** follow-up — ''${2:title}''${0}'';

    agent = mkSnippet "agent-response" ",A" ''
      > 💬 **agent:** ''${0}'';
  };

  # == PDF engines for the C-c x P export ==
  # Maps the `agentShell.copyRegion.pdfEngine' enum to its nixpkgs
  # package.  Kept in sync with the elisp preference list in
  # `decknix-agent-copy-pdf-engines' (typst first: small, fast, no TeX).
  # Heavyweight TeX engines (xelatex/pdflatex) are intentionally not
  # offered here -- they pull in a full texlive; users who want them can
  # add texlive to home.packages themselves and the runtime auto-detect
  # will pick them up.
  pdfEnginePackages = {
    typst = pkgs.typst;
    tectonic = pkgs.tectonic;
    weasyprint = pkgs.weasyprint;
    wkhtmltopdf = pkgs.wkhtmltopdf;
  };

in
{
  options.programs.emacs.decknix.agentShell = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable agent-shell.el ecosystem for auggie AI integration.";
    };

    manager.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable agent-shell-manager (tabulated session dashboard).";
    };

    workspace.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable agent-shell-workspace (dedicated tab-bar workspace).";
    };

    attention.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable agent-shell-attention (mode-line attention tracker).";
    };

    templates.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable yasnippet prompt templates for agent-shell (review, refactor, test, etc.).";
    };

    commands.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable Nix-managed custom slash commands (deployed to ~/.claude/commands/ for Claude Code + Auggie, and ~/.pi/agent/prompts/ for Pi).";
    };

    context.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Enable the context panel for agent-shell sessions.
        Shows tracked issues, PRs, CI status, and review threads in the
        header-line. Provides C-c i sub-prefix for navigation and C-c I
        for a detailed transient panel. Requires gh CLI on PATH.
      '';
    };

    hub.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Enable hub integration in the workspace sidebar.
        Reads JSON files written by decknix-hub to show Requests
        (PR reviews needing attention) and WIP (my open PRs) sections
        above the Live sessions list.  Requires decknix-hub to be
        running (decknix.services.hub.enable = true).
      '';
    };

    hub.priority.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Surface the ranked lane-based Priority view (issue #142).

        When enabled, binds `C-c A p' to `decknix-priority', which opens
        a standalone read-only *Agent Priority* buffer aggregating the
        hub's existing data (reviews, WIP, Jira tasks) into ordered
        lanes: Discussions -> Reviews -> Tasks -> Queue.

        Off by default. The package and its tests are always built (when
        hub integration is enabled); this flag only controls whether the
        command is surfaced via a keybinding. Requires hub.enable.
      '';
    };

    broker.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Run Claude agent sessions through the agent service broker (#151):
        their ACP bridge is spawned by a daemonised broker outside Emacs'
        process tree and Emacs attaches over a unix socket, so the bridge —
        and its in-flight turn — survives Emacs dying, `decknix switch', and
        crashes.  Off by default; sessions launch the bridge directly (exactly
        as before) until you opt in.  Requires the broker tooling on PATH
        (installed with the agent-shell module).
      '';
    };

    dispatch.remoteControl.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Run the dispatch control watcher, so `decknix session dispatch on`
        and `off` can switch the agent dispatch receiver
        (`decknix-agent-dispatch-mode`) without the human typing the
        command. The receiver is armed at startup unless
        `dispatch.enableOnStart` is off, and otherwise by the human or by
        such a request; the watcher delivers nothing, refuses requests
        created before it started, and still honours `off` when the Emacs
        variable `decknix-agent-dispatch-remote-control` forbids `on`.
        Disable to make arming a manual `M-x decknix-agent-dispatch-mode`
        only.
      '';
    };

    dispatch.spawnMaxLive = mkOption {
      type = types.ints.positive;
      default = 32;
      example = 64;
      description = ''
        Counted lanes at or above which the agent dispatch receiver refuses
        a `decknix session spawn` (`too-many-sessions`); sets
        `decknix-agent-dispatch-spawn-max-live`. Lanes are sessions the
        receiver spawned or resumed and sessions tagged `lane-<digits>`;
        auto-review and human sessions never count. It is a runaway guard
        alongside the 10 s spawn interval, not a scheduler: raise it when
        coordinated fan-out needs more lanes.
      '';
    };

    dispatch.enableOnStart = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Turn the agent dispatch receiver (`decknix-agent-dispatch-mode`) on
        when Emacs starts, after the control watcher, so `decknix session
        send`, `spawn` and `retire` work without arming it first. The
        heartbeat records `armed_by: startup`. Requests created before that
        moment are still refused (`predates-arming`) and queued spawns are
        not released, so nothing written while Emacs was down is replayed.
        Disable to keep the receiver off until the human (`M-x
        decknix-agent-dispatch-mode`) or `decknix session dispatch on` arms
        it; `decknix session dispatch off` turns it off for the current run.
      '';
    };

    tableOverlay.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Auto-align GFM tables in agent-shell output (and review/markdown
        buffers) using display overlays, so collapsed tables the agent
        emits render with aligned columns.

        The underlying buffer text is left untouched (overlays only carry
        a `display' property), so `M-w' still copies the raw markdown and
        the `C-c x' copy-as-format converters reparse it correctly.  When
        an aligned table would be wider than the window it is reflowed
        into a per-row bullet list.

        On by default; set to false to fall back to the on-demand
        `C-c x t' reformat command only.
      '';
    };

    copyRegion = {
      pandoc.enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Install `pandoc' on PATH so the `C-c x' copy-as-format feature
          works out of the box: the HTML copy (`C-c x h') and the PDF
          export (`C-c x P') both shell out to pandoc to convert the
          region's GFM markdown.  On by default; disable if you provide
          pandoc by other means.
        '';
      };

      pdfEngine = mkOption {
        type = types.nullOr
          (types.enum [ "typst" "tectonic" "weasyprint" "wkhtmltopdf" ]);
        default = "typst";
        description = ''
          PDF engine installed for `C-c x P' (export region to PDF via
          pandoc).  `typst' is the default -- small, fast, and needs no
          TeX distribution.

          Set to null to install no engine (bring-your-own): the command
          then auto-detects any engine already on PATH (typst, tectonic,
          weasyprint, wkhtmltopdf, xelatex, pdflatex) and reports which to
          install if none is found.  Heavyweight TeX engines are not
          offered here to avoid pulling in a full texlive; add `texlive'
          to home.packages yourself if you prefer xelatex/pdflatex.
        '';
      };
    };

    # Per-purpose (provider, model) settings for launched agents.
    # Consulted by the review quickaction path so PR-review and
    # bot-PR-review sessions can pin a specific (provider, model)
    # pair.  Everything else (worktree `w s', interactive `C-c A n',
    # fork) keeps `decknix-agent-default-provider' with no model pin.
    #
    # Provider is `types.str' (validated at runtime by
    # `decknix-agent-purpose-validate') to keep the option
    # forward-compatible with new provider registrations.  Model
    # `null' means "defer to the provider default".
    purposes =
      let
        modeOption = default: mkOption {
          type = types.nullOr types.str;
          inherit default;
          example = "acceptEdits";
          description = ''
            Session/permission mode preset applied at session start.
            Only providers whose agent-config declares a session mode
            honour it -- today `claude-code', whose ids are `default'
            (prompt each time), `auto' (Claude auto-approves tool use,
            incl. shell commands, via its own classifier),
            `acceptEdits' (auto-accept file edits only; still prompts
            for commands), `bypassPermissions' (no prompts -- unsafe),
            and `plan' (read-only).  For providers without session
            modes (auggie, pi, gemini) it is dropped to nil at boot
            with a warning.  Set to null to leave the provider's own
            default in place.  NOTE: `auto'/`bypassPermissions' reduce
            permission prompts -- a deliberate autonomy/safety trade-off.
          '';
        };
      in {
      pr-review = {
        provider = mkOption {
          type = types.str;
          default = "claude-code";
          example = "auggie";
          description = ''
            Agent provider (registered id) used when launching a
            human-authored PR review via `C-c A c r' or the sidebar
            Requests picker.  Must match a provider registered via
            `decknix-agent-register-provider' (built-ins: `auggie',
            `claude-code', `pi', `gemini').  An unregistered value is
            coerced to `decknix-agent-default-provider' at boot with a
            warning.
          '';
        };
        model = mkOption {
          type = types.nullOr types.str;
          default = "opus[1m]";
          example = "opus";
          description = ''
            Model id pinned for the PR-review purpose.  It rides
            `--model <id>' for auggie and ANTHROPIC_MODEL for Claude,
            on launch and on resume; Pi gets it replayed over ACP.
            Must appear in `decknix-agent-known-models' (or match
            `decknix-agent-known-model-patterns') for the chosen
            provider, otherwise it is dropped to nil at boot with a
            warning and the provider default is used.  Set to null
            to always defer to the provider default.

            When changing it, add the old id to
            `decknix-agent-review-superseded-models' so existing review
            conversations move with it on resume; a model chosen with
            `C-c C-v' is kept either way.
          '';
        };
        mode = modeOption "auto";
      };
      bot-pr-review = {
        provider = mkOption {
          type = types.str;
          default = "claude-code";
          example = "auggie";
          description = ''
            Agent provider used when the PR author is a bot.  See
            `purposes.pr-review.provider' for validation semantics.
          '';
        };
        model = mkOption {
          type = types.nullOr types.str;
          default = "opus[1m]";
          example = "haiku";
          description = ''
            Model id pinned for bot-authored PR reviews.  Note: the
            unattended `auto' mode is only honoured by models that
            expose it (e.g. `sonnet'); the cheapest tier (`haiku') may
            reject `auto', which would stall an unattended review on a
            permission prompt -- so this defaults to `sonnet' rather
            than the cheapest model.  See `purposes.pr-review.model'
            for validation semantics.
          '';
        };
        mode = modeOption "auto";
      };
      ops-pr-review = {
        provider = mkOption {
          type = types.str;
          default = "claude-code";
          example = "pi";
          description = ''
            Agent provider used when auto-review dispatches a GitOps / K8s
            manifest repository PR (matched by `decknix-auto-review-ops-repo-regexp').
            See `purposes.pr-review.provider' for validation semantics.
          '';
        };
        model = mkOption {
          type = types.nullOr types.str;
          default = "claude-sonnet-5-5";
          example = "claude-sonnet-5-5";
          description = ''
            Model id pinned for GitOps / K8s manifest PR reviews (`k8s-*',
            `helix-foundations', `platform-helm-charts').  Defaults to Sonnet
            so routine manifest and image-tag bumps do not consume flagship
            Opus quota.
          '';
        };
        mode = modeOption "auto";
      };
      new-session = {
        provider = mkOption {
          type = types.str;
          default = "claude-code";
          example = "auggie";
          description = ''
            Default provider for user-created sessions.  Feeds
            `decknix-agent-default-provider', used by QUICK
            `C-u C-c A n' and as the resume/fork fallback.  Regular
            `C-c A n' still prompts when more than one provider is
            registered.
          '';
        };
        model = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "sonnet";
          description = ''
            Reserved: model pin for user-created sessions.  Currently
            informational -- new interactive sessions defer to the
            provider default; set the model mid-session with `C-c C-v'.
          '';
        };
        mode = modeOption "auto";
      };
    };
  };

  config = mkIf cfg.enable {
    # agent-shell writes session transcripts into `<cwd>/.agent-shell/' and
    # tries to hide them by appending to `info/exclude' under
    # `git rev-parse --git-dir'.  In a linked worktree that is the
    # worktree's private git dir, whose exclude file git never reads, so the
    # folder showed as untracked: 4 of 11 "dirty" worktrees were dirty only
    # for that, and every cleanup verb skipped them as unsafe to remove.
    # The global excludes file covers checkouts and worktrees alike.  Only
    # the line is ensured: Claude Code writes its own entries in that file,
    # so it is appended to rather than owned.
    home.activation.agentShellGitIgnore =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        excludes="$(${pkgs.git}/bin/git config --global --get core.excludesFile || true)"
        excludes="''${excludes:-''${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore}"
        excludes="''${excludes/#\~/$HOME}"
        if ! ${pkgs.gnugrep}/bin/grep -qxF '.agent-shell/' "$excludes" 2>/dev/null; then
          $DRY_RUN_CMD ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$excludes")"
          $DRY_RUN_CMD ${pkgs.bash}/bin/bash -c 'printf "%s\n" ".agent-shell/" >> "$1"' _ "$excludes"
        fi
      '';

    # Runtime CLI deps for the C-c x copy-as-format / export feature.
    # pandoc backs both the HTML copy and the PDF export; a PDF engine
    # (typst by default) backs `C-c x P'.  Shipping them here means the
    # feature just works after `decknix switch' with no manual install,
    # while staying user-overridable (set copyRegion.pandoc.enable = false
    # or copyRegion.pdfEngine = null to opt out).
    home.packages = with pkgs;
      [
        # Agent service broker (#151 M3): the broker binary, its socat-based
        # pipe-clean attach transport, and the spawn-or-attach wrapper that
        # acp.el points its `:command' at.  Shipping these is inert until a
        # session opts into brokering (the Claude provider variant), so it is
        # safe to install now — nothing routes through them yet.
        decknix-agent-broker
        socat
        decknix-agent-dispatch-cli
        (writeShellApplication {
          name = "decknix-agent-broker-attach";
          runtimeInputs = [ socat decknix-agent-broker coreutils ];
          # Drop the file's own shebang line; writeShellApplication supplies its
          # own shebang + `set -euo pipefail'.
          text = lib.concatStringsSep "\n"
            (lib.drop 1 (lib.splitString "\n"
              (builtins.readFile ./agent-shell/scripts/decknix-agent-broker-attach.sh)));
        })
      ]
      ++ (optional cfg.copyRegion.pandoc.enable pandoc)
      ++ (optional (cfg.copyRegion.pdfEngine != null)
            pdfEnginePackages.${cfg.copyRegion.pdfEngine})
      # Diagram CLIs for the `C-c s P' plan-review workbench (#157):
      # mermaid (`mmdc'), PlantUML (`plantuml'), D2 (`d2'), and Graphviz (`dot').
      ++ [ mermaid-cli plantuml d2 graphviz ];

    # Deploy yasnippet snippets via home.file (symlinks)
    home.file =
      # Yasnippet snippet files → ~/.emacs.d/snippets/agent-shell-mode/
      (optionalAttrs cfg.templates.enable
        (mapAttrs'
          (name: text: nameValuePair "${snippetDir}/${name}" { inherit text; })
          snippets))
      //
      # Batch compose snippets → ~/.emacs.d/snippets/decknix-batch-compose-mode/
      (optionalAttrs cfg.templates.enable
        (mapAttrs'
          (name: text: nameValuePair "${batchSnippetDir}/${name}" { inherit text; })
          batchSnippets))
      //
      # Review-mode snippets → ~/.emacs.d/snippets/decknix-agent-review-mode/
      (optionalAttrs cfg.templates.enable
        (mapAttrs'
          (name: text: nameValuePair "${reviewSnippetDir}/${name}" { inherit text; })
          reviewSnippets));

    # Reconcile and sync auggie commands + guidelines using agent-sync (copy-not-symlink).
    # agentSync auto-enables once any module registers files, so we only append here.
    decknix.cli.agentSync.files =
      # Custom slash commands → ~/.claude/commands/ (read by Claude + Auggie)
      (optionalAttrs cfg.commands.enable
        (mapAttrs'
          (name: _: nameValuePair "~/${commandDir}/${name}" {
            source = ./agent-shell/commands/${name};
            repo = "decknix";
            repoPath = "modules/home/options/editors/emacs/agent-shell/commands/${name}";
          })
          commandFiles))
      //
      # Same commands → ~/.pi/agent/prompts/ (read by Pi as /name templates)
      (optionalAttrs cfg.commands.enable
        (mapAttrs'
          (name: _: nameValuePair "~/${piPromptDir}/${name}" {
            source = ./agent-shell/commands/${name};
            repo = "decknix";
            repoPath = "modules/home/options/editors/emacs/agent-shell/commands/${name}";
          })
          commandFiles))
      //
      # User-level guidelines → ~/.augment-guidelines (Auggie's native
      # user-guidance path) AND ~/.claude/CLAUDE.md (Claude Code's global
      # user-memory file).  One source, fanned out to each agent's native
      # discovery path so the same durable defaults reach Claude and Auggie
      # and survive `decknix switch` / reimage.
      {
        "~/${guidelinesFile}" = {
          source = ./agent-shell/guidelines.md;
          repo = "decknix";
          repoPath = "modules/home/options/editors/emacs/agent-shell/guidelines.md";
        };
        "~/.claude/CLAUDE.md" = {
          source = ./agent-shell/guidelines.md;
          repo = "decknix";
          repoPath = "modules/home/options/editors/emacs/agent-shell/guidelines.md";
        };
      };

    programs.emacs = {
      extraPackages = _epkgs:
        # Core (from unstable): agent-shell + acp + shell-maker + markdown-mode
        [ agent-shell acp shell-maker ]
        ++ (with pkgs.emacsPackages; [ markdown-mode ])
        # Add-ons
        ++ (optional cfg.manager.enable agent-shell-manager-el)
        ++ (optional cfg.workspace.enable agent-shell-workspace-el)
        ++ (optional cfg.attention.enable agent-shell-attention-el)
        # In-tree decknix packages (gated by the same flags that gated the
        # original inline elisp).  Progress depends on hub data, so it ships
        # only when hub is enabled.  Sidebar toggles ride with workspace
        # since they exist to flip what the workspace sidebar renders.
        # URL parsing is foundational (linked PRs, quick actions, repo
        # linking, hub) so it ships whenever agent-shell is enabled at all.
        ++ [
          decknix-state-io-el
          decknix-agent-provider-el
          decknix-agent-purposes-el
          decknix-agent-url-parse-el
          decknix-agent-format-el
          decknix-agent-parse-el
          decknix-agent-session-cache-el
          decknix-agent-archived-el
          decknix-agent-session-history-el
          decknix-agent-prompt-extract-el
          decknix-agent-prompt-search-el
          decknix-agent-session-format-el
          decknix-agent-session-group-el
          decknix-agent-session-restart-el
          decknix-agent-grep-format-el
          decknix-agent-conv-format-el
          decknix-agent-compose-busy-el
          decknix-agent-compose-wait-el
          decknix-agent-tags-store-el
          decknix-agent-link-store-el
          decknix-agent-conv-resolve-el
          decknix-agent-session-model-el
          decknix-agent-session-mode-el
          decknix-agent-session-broker-el
          decknix-agent-broker-rehydrate-el
          decknix-agent-continuity-el
          decknix-agent-session-workspace-el
          decknix-agent-conv-recency-el
          decknix-agent-tags-read-el
          decknix-agent-workspace-detect-el
          decknix-agent-command-discover-el
          decknix-session-state-el
          decknix-agent-auto-close-el
          decknix-agent-session-id-el
          decknix-db-el
          decknix-agent-clipboard-el
          decknix-agent-help-el
          decknix-agent-header-el
          decknix-agent-tab-status-el
          decknix-attention-el
          decknix-focus-el
          decknix-agent-table-el
          decknix-agent-copy-region-el
          decknix-agent-buffer-lookup-el
          decknix-agent-conv-hidden-el
          decknix-agent-context-history-el
          decknix-agent-context-viewer-el
          decknix-agent-compose-internals-el
          decknix-agent-tags-mutate-el
          decknix-agent-batch-parse-el
          decknix-agent-prompt-search-cache-el
          decknix-agent-review-capture-el
          decknix-agent-compose-header-el
          decknix-agent-compose-history-el
          decknix-agent-resume-command-el
          decknix-agent-jump-target-el
          decknix-agent-input-ring-el
          decknix-agent-session-lifecycle-el
          decknix-session-board-model-el
          decknix-session-board-el
          decknix-forge-board-model-el
          decknix-forge-board-el
          decknix-session-assoc-el
          decknix-ship-el
          decknix-ship-progress-el
          decknix-sidebar-layout-el
          decknix-sidebar-layout-render-el
          decknix-sidebar-tasks-el
          decknix-browse-el
          decknix-repo-sync-el
          decknix-repo-sync-actions-el
          decknix-agent-compose-queue-el
          decknix-agent-quickaction-window-el
          decknix-agent-workspace-persist-el
          decknix-agent-batch-build-el
          decknix-agent-post-create-el
          decknix-agent-fork-el
          decknix-agent-resume-primer-el
          decknix-agent-resume-native-el
          decknix-agent-prompt-probe-el
          decknix-hub-pr-memory-el
          decknix-review-threads-el
          decknix-plan-review-el
          decknix-task-lineage-el
          decknix-hub-wt-stale-el
          decknix-agent-welcome-el
          decknix-agent-turn-signals-el
          decknix-agent-heartbeat-watch-el
          decknix-agent-net-error-el
          decknix-agent-net-resume-el
          decknix-agent-review-worktree-el
          decknix-review-clone-el
          decknix-agent-broker-reattach-el
          decknix-hub-review-identity-el
          decknix-hub-review-status-el
          decknix-hub-review-priority-el
          decknix-review-board-model-el
          decknix-session-urls-el
          decknix-agent-acp-trace-el
          decknix-record-el
          decknix-layout-groups-el
          decknix-layout-persist-el
          decknix-perf-hitch-el
          decknix-perf-hitch-autofile-el
          decknix-capture-el
          decknix-board-el
          decknix-winner-safe-el
          decknix-window-balance-el
          decknix-agent-subagent-state-el
          decknix-agent-resourcing-el
          decknix-agent-rg-search-command-el
          decknix-agent-vcs-el
          decknix-agent-review-format-el
          decknix-agent-review-collaborators-el
          decknix-agent-review-followup-format-el
          decknix-agent-review-followup-io-el
          decknix-agent-review-submit-el
          decknix-agent-re-review-el
          decknix-agent-cwd-cache-el
        ]
        ++ (optional cfg.hub.enable decknix-progress-el)
        ++ (optional cfg.hub.enable decknix-hub-age-presets-el)
        ++ (optional cfg.hub.enable decknix-hub-file-event-el)
        ++ (optional cfg.hub.enable decknix-hub-sidebar-paint-el)
        ++ (optional cfg.hub.enable decknix-hub-teamcity-el)
        ++ (optional cfg.hub.enable decknix-hub-org-filter-el)
        ++ (optional cfg.hub.enable decknix-hub-jira-tasks-el)
        ++ (optional cfg.hub.enable decknix-hub-ci-el)
        ++ (optional cfg.hub.enable decknix-hub-ci-filter-el)
        ++ (optional cfg.hub.enable decknix-hub-attention-filter-el)
        ++ (optional cfg.hub.enable decknix-hub-ready-filter-el)
        ++ (optional cfg.hub.enable decknix-hub-repo-name-el)
        ++ (optional cfg.hub.enable decknix-hub-wip-link-filter-el)
        ++ (optional cfg.hub.enable decknix-hub-wip-terminal-filter-el)
        ++ (optional cfg.hub.enable decknix-hub-mention-bot-el)
        ++ (optional cfg.hub.enable decknix-agent-spawn-queue-el)
        ++ (optional cfg.hub.enable decknix-auto-review-el)
        ++ (optional cfg.hub.enable decknix-priority-el)
        ++ (optional cfg.hub.enable decknix-hub-worktree-parse-el)
        ++ (optional cfg.hub.enable decknix-hub-icons-el)
        ++ (optional cfg.hub.enable decknix-hub-cache-write-el)
        ++ (optional cfg.hub.enable decknix-hub-pr-cache-el)
        ++ (optional cfg.hub.enable decknix-hub-repo-cache-el)
        ++ (optional cfg.hub.enable decknix-hub-pr-lookup-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-toggles-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-row-actions-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-format-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-previous-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-grouping-el)
        ++ (optional cfg.workspace.enable decknix-session-watch-el)
        ++ (optional cfg.workspace.enable decknix-agent-live-sessions-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-tile-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-width-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-nav-cmd-el)
        ++ (optional cfg.workspace.enable decknix-sidebar-footer-keys-el)
        ++ (optional cfg.workspace.enable decknix-webkit-page-el)
        ++ (optional cfg.workspace.enable decknix-webkit-fetch-el)
        ++ (optional cfg.context.enable decknix-agent-shell-context-el)
        ++ (optional cfg.hub.enable decknix-agent-shell-hub-el)
        ++ [ decknix-picker-selections-el ]
        ++ [ decknix-agent-dispatch-el ]
        ++ [ decknix-agent-dispatch-control-el ]
        ++ [ decknix-agent-session-export-el ]
        ++ [ decknix-agent-shell-main-el ]
        ++ (optional cfg.workspace.enable decknix-worktree-picker-el)
        ++ (optional cfg.workspace.enable decknix-agent-shell-workspace-el);

      extraConfig = ''

        ;;; Agent Shell Configuration (auggie AI integration)

        ;; == always-1: agent-shell core (always loaded) ==
        ;; The 241 declarations that build the agent-shell core
        ;; (sessions, conversation identity, compose, picker, custom
        ;; commands, link-PR/repo, review-mode, batch, history, MCP,
        ;; attention helpers, header-line, etc.) live in
        ;; `decknix-agent-shell-main-el' (PR B-Bulk.3a).  This
        ;; require also covers the `always-tail' tail block below
        ;; (header-line + agent-shell-mode-hook setup) — both
        ;; regions ship as one module since they're both always-
        ;; loaded with no feature gate.  Side-effects (define-keys,
        ;; with-eval-after-load wiring, transient setup) stay here.
        (require 'decknix-state-io)
        (require 'decknix-agent-shell-main)
        ;;; Agent Shell Configuration (auggie AI integration)

        ;; Suppress native-comp warnings from popping up as buffers;
        ;; they are harmless and still logged to *Warnings*
        (setq native-comp-async-report-warnings-errors 'silent)

        ;; Never let `gh' page: any gh subprocess spawned on a PTY detects a
        ;; terminal and forks `less', which blocks forever waiting for stdin
        ;; and leaks the gh + less pair (the 60 s CI poll accumulated 100+).
        ;; The async CI runner also uses a pipe; this is the daemon-global
        ;; backstop covering every gh spawn (PR actions, hub, future).
        (setenv "GH_PAGER" "cat")

        ;; == Core: agent-shell with auggie defaults ==
        (require 'agent-shell)
        (require 'agent-shell-auggie)
        (require 'agent-shell-anthropic)
        (require 'agent-shell-pi)
        (require 'agent-shell-google)
        (require 'agent-shell-openai)
        (require 'agent-shell-opencode)
        (require 'agent-shell-goose)
        (require 'agent-shell-qwen)

        ;; == Agent backend provider abstraction ==
        (require 'decknix-agent-provider)
        (declare-function decknix-agent-register-provider "decknix-agent-provider")
        (declare-function decknix-agent-get-provider "decknix-agent-provider")
        (declare-function decknix-agent-require-provider "decknix-agent-provider")
        (declare-function decknix-agent-provider-make-config-fn "decknix-agent-provider")
        (declare-function decknix-agent-provider-acp-command "decknix-agent-provider")
        (declare-function decknix-agent-provider-auth "decknix-agent-provider")
        (declare-function decknix-agent-provider-env "decknix-agent-provider")
        (declare-function decknix-agent-provider-sessions-dir "decknix-agent-provider")
        (declare-function decknix-agent-provider-glyph "decknix-agent-provider")
        (declare-function decknix-agent-provider-supports-workspace-root "decknix-agent-provider")

        (decknix-agent-register-provider 'auggie
          '(:make-config-fn agent-shell-auggie-make-agent-config
            :acp-command-var agent-shell-auggie-acp-command
            :auth-var agent-shell-auggie-authentication
            :env-var agent-shell-auggie-environment
            :sessions-dir "~/.augment/sessions"
            :session-file-extension ".json"
            :session-jq-filter "{sessionId, created, modified, exchangeCount: (try (.chatHistory | length) // 0), firstUserMessage: (try (first(.chatHistory[] | .exchange.request_message | select(. != null) | select(startswith(\"\\u26a0\") | not) | select(length > 0))[:200]) // \"\")}"
            :label "Auggie"
            :glyph "A"
            :supports-workspace-root t
            ;; Auggie pins the model at launch via `--model'; on resume
            ;; the saved per-conversation model rides the command line.
            ;; Providers WITHOUT this flag (Claude, Pi) replay the model
            ;; over ACP (session/set_model) once the session is ready.
            :model-launch-flag "--model"
            ;; Auggie's own CLI is the ACP server and accepts `--resume
            ;; <sid>' on the command line (natively reloads the
            ;; transcript into context).  Separate-bridge providers
            ;; (Claude, Pi) declare no `:resume-cli-flag' -- their bridge
            ;; ignores such a flag in argv, so they resume over ACP via
            ;; `session/resume' (`decknix-agent-resume-native.el').
            :resume-cli-flag "--resume"))

        (decknix-agent-register-provider 'claude-code
          '(:make-config-fn agent-shell-anthropic-make-claude-code-config
            :acp-command-var agent-shell-anthropic-claude-acp-command
            :auth-var agent-shell-anthropic-authentication
            :env-var agent-shell-anthropic-claude-environment
            ;; Pin the per-conversation model at launch via ANTHROPIC_MODEL
            ;; (the Claude SDK's highest-priority model signal) instead of a
            ;; post-load `session/set_model' replay, which can stall the buffer
            ;; read-only on resume (#163).  `decknix--agent-make-config' injects
            ;; ANTHROPIC_MODEL=<model> into the launch env, and
            ;; `decknix--agent-model-replay-needed-p' then skips the replay.
            :model-launch-env "ANTHROPIC_MODEL"
            ;; Extra working directories (a review's PR worktree beside a
            ;; workspace-root cwd) go to claude-agent-acp as
            ;; `_meta.additionalRoots', which it hands to the SDK as
            ;; `additionalDirectories'.  Claude Code loads skills and commands
            ;; from those directories by default, but their CLAUDE.md /
            ;; AGENTS.md only with this variable set.
            :additional-roots-meta-key additionalRoots
            :additional-roots-env ("CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1")
            :sessions-dir "~/.claude/projects"
            :session-file-extension ".jsonl"
            :session-jq-filter "(map(select(.type == \"user\" or .type == \"assistant\")) | {sessionId: (first | .sessionId), created: (first | .timestamp), modified: (last | .timestamp), exchangeCount: (map(select(.type == \"user\")) | length), firstUserMessage: ([ .[] | select(.type == \"user\") | .message.content | if type == \"array\" then (.[] | select(.type == \"text\") | .text) else . end | select(type == \"string\" and length > 0) ] | (first // \"\"))[:200]})"
            :history-file "~/.claude/history.jsonl"
            :label "Claude"
            :glyph "C"
            :supports-workspace-root nil
            ;; Claude Code is the one provider that uses Claude-style
            ;; session/permission modes (default/acceptEdits/auto/...).  This
            ;; flag is what makes `decknix--agent-make-config' bake the
            ;; requested mode (the `new-session' purpose default is "auto")
            ;; into the session, so a new/resumed Claude session opens in
            ;; "auto" instead of the ACP "default" (which prompts on every
            ;; tool call).  Mode-less providers (auggie/gemini/pi) omit it.
            :session-modes t
            ;; No `:resume-cli-flag': `claude-agent-acp' is a pure ACP
            ;; server and ignores `--resume' in argv.  Resume is driven
            ;; over the wire via ACP `session/resume' -- the bridge
            ;; advertises `sessionCapabilities.resume' and reloads the
            ;; prior transcript into the model's context natively (same
            ;; engine as `claude --resume').  See
            ;; `decknix-agent-resume-native.el'.  `:resume-needs-primer'
            ;; stays as the fallback: if a bridge ever fails to advertise
            ;; the resume capability we drop back to `session/new' + the
            ;; continuation primer rather than boot with empty context.
            :resume-needs-primer t))

        (decknix-agent-register-provider 'pi
          '(:make-config-fn agent-shell-pi-make-agent-config
            :acp-command-var agent-shell-pi-acp-command
            :auth-var nil
            :env-var agent-shell-pi-environment
            ;; Pi stores resumable transcripts under ~/.pi/agent/sessions
            ;; (per-cwd subdirs of <ts>_<uuid>.jsonl), NOT ~/.pi/sessions —
            ;; verified against pi-coding-agent 0.83.0.  Same on-disk shape
            ;; as Claude's ~/.claude/projects, incl. per-session
            ;; `model_change' records the resume model-replay reads.
            :sessions-dir "~/.pi/agent/sessions"
            :session-file-extension ".jsonl"
            ;; Pi's per-cwd store is a depth-2 layout like Claude's
            ;; ~/.claude/projects, but Pi keeps no global history log, so
            ;; flag multi-project explicitly rather than via `:history-file'.
            :multi-project t
            ;; Metadata for the sidebar/picker, extracted from Pi's JSONL
            ;; (slurped as an array via `jq -Mcs').  Pi's schema differs from
            ;; Claude's: the id/cwd/created live in a `{type:session}' header
            ;; record, and user turns are `{type:message, message:{role,content}}'
            ;; where content is a string or an array of `{type:text,text}' parts.
            :session-jq-filter "{sessionId: ([ .[] | select(.type == \"session\") | .id ] | first), created: ([ .[] | select(.type == \"session\") | .timestamp ] | first), modified: ([ .[] | .timestamp? // empty ] | last), exchangeCount: ([ .[] | select(.type == \"message\" and .message.role == \"user\") ] | length), firstUserMessage: ([ .[] | select(.type == \"message\" and .message.role == \"user\") | .message.content | if type == \"string\" then . elif type == \"array\" then (map(select(.type == \"text\") | .text) | join(\" \")) else \"\" end | select(type == \"string\" and length > 0) ] | (first // \"\"))[:200]}"
            :label "Pi"
            :glyph "P"
            :supports-workspace-root nil
            ;; Pi CAN restore prior context, via ACP `session/load'
            ;; (`decknix-agent-resume-native.el' picks the method from
            ;; the bridge's advertised capabilities).  This flag stays t
            ;; purely as the FALLBACK: if the load request fails, the
            ;; session comes up fresh and still needs priming.  When the
            ;; load succeeds it sets `decknix--agent-resume-native-done',
            ;; which suppresses the primer.
            ;;
            ;; It previously read "pi-acp does not restore prior context
            ;; into the model on resume" -- untrue, and the reason every
            ;; pi resume paid for a model turn of transcript re-reading.
            :resume-needs-primer t))

        ;; Gemini CLI via `gemini --acp' (upstream agent-shell-google.el
        ;; still defaults to `--experimental-acp', which gemini-cli 0.64
        ;; marks deprecated in favour of `--acp', so pin the new flag
        ;; here).  Requires the `gemini' binary on PATH
        ;; (enable `decknix.ai.gemini.enable' to install pkgs.gemini-cli)
        ;; and Google auth via `agent-shell-google-authentication'
        ;; (defaults to :login).  Like Claude/Pi it is flagless: no
        ;; `:model-launch-flag', so a per-conversation model is replayed
        ;; over ACP rather than pinned on the command line.  Gemini does
        ;; not expose a flat resumable sessions dir with the shared
        ;; schema, so the saved-session picker/resume is best-effort.
        (setq agent-shell-google-gemini-acp-command '("gemini" "--acp"))
        (decknix-agent-register-provider 'gemini
          '(:make-config-fn agent-shell-google-make-gemini-config
            :acp-command-var agent-shell-google-gemini-acp-command
            :auth-var agent-shell-google-authentication
            :env-var agent-shell-google-gemini-environment
            :sessions-dir "~/.gemini/sessions"
            :session-file-extension ".json"
            :label "Gemini"
            :glyph "G"
            :supports-workspace-root nil))

        ;; Antigravity CLI via `agy acp', Google's replacement for the
        ;; Gemini CLI (enable `decknix.ai.antigravity.enable').  Upstream
        ;; agent-shell has no Antigravity module yet, so the base config is
        ;; built here; the client itself comes from
        ;; `decknix--agent-make-config' like every other provider.
        ;;
        ;; `agy acp' (1.5.11) advertises the authMethods oauth-personal,
        ;; oauth-business, gemini-api-key and agent-platform.  The default
        ;; :none sends no authenticate request and relies on the credentials
        ;; cached by an interactive `agy' sign-in or `agy acp --login'.  It
        ;; also advertises session load/resume/list, so resume goes native
        ;; and the primer stays only as the fallback.  Conversations live
        ;; under ~/.gemini/antigravity-cli in Antigravity's own format, so
        ;; the saved-session picker is best-effort.
        (defvar decknix-agent-antigravity-acp-command '("agy" "acp")
          "Command and parameters that start the Antigravity ACP server.")

        (defvar decknix-agent-antigravity-authentication '((:none . t))
          "Antigravity auth: an alist holding one of `:none', `:login',
        `:business', `:api-key' or `:agent-platform'.  `:none' relies on
        credentials cached by `agy' itself.")

        (defvar decknix-agent-antigravity-environment nil
          "Extra \"VAR=value\" strings for the Antigravity ACP server.")

        (defconst decknix--agent-antigravity-auth-methods
          '((:login . "oauth-personal")
            (:business . "oauth-business")
            (:api-key . "gemini-api-key")
            (:agent-platform . "agent-platform"))
          "Antigravity auth keys mapped to the ACP authMethod ids `agy acp' offers.")

        (defun decknix--agent-antigravity-auth-method-id ()
          "The ACP authMethod id for `decknix-agent-antigravity-authentication'."
          (seq-some (lambda (pair)
                      (and (map-elt decknix-agent-antigravity-authentication
                                    (car pair))
                           (cdr pair)))
                    decknix--agent-antigravity-auth-methods))

        (defun decknix-agent-antigravity-make-config ()
          "Create an Antigravity CLI agent configuration."
          (agent-shell-make-agent-config
           :identifier 'antigravity
           :mode-line-name "Antigravity"
           :buffer-name "Antigravity"
           :shell-prompt "Antigravity> "
           :shell-prompt-regexp "Antigravity> "
           :welcome-function #'decknix--agent-welcome-message
           :needs-authentication
           (and (decknix--agent-antigravity-auth-method-id) t)
           :authenticate-request-maker
           (lambda ()
             (when-let* ((id (decknix--agent-antigravity-auth-method-id)))
               (acp-make-authenticate-request :method-id id)))
           :client-maker
           (lambda (buffer)
             (agent-shell--make-acp-client
              :command (car decknix-agent-antigravity-acp-command)
              :command-params (cdr decknix-agent-antigravity-acp-command)
              :environment-variables decknix-agent-antigravity-environment
              :context-buffer buffer))
           :install-instructions
           "Enable decknix.ai.antigravity, or see https://antigravity.google/docs/cli/acp/"))

        (decknix-agent-register-provider 'antigravity
          '(:make-config-fn decknix-agent-antigravity-make-config
            :acp-command-var decknix-agent-antigravity-acp-command
            :auth-var decknix-agent-antigravity-authentication
            :env-var decknix-agent-antigravity-environment
            :sessions-dir "~/.gemini/antigravity-cli/conversations"
            :session-file-extension ".pb"
            :label "Antigravity"
            :glyph "^"
            :supports-workspace-root nil
            :resume-needs-primer t))

        ;; OpenAI Codex via the separate `codex-acp' bridge (upstream
        ;; agent-shell-openai.el; enable `decknix.ai.codex.enable' to
        ;; install pkgs.unstable.codex + codex-acp).  Auth defaults to
        ;; ChatGPT login (`agent-shell-openai-authentication' :login);
        ;; run `codex login' once standalone.  Flagless like Gemini: no
        ;; `:model-launch-flag', and no `:session-modes' because Codex's
        ;; mode ids (read-only/agent/...) are not Claude's.  Codex keeps
        ;; rollouts under ~/.codex/sessions/YYYY/MM/DD with its own
        ;; schema, so the saved-session picker/resume is best-effort.
        (decknix-agent-register-provider 'codex
          '(:make-config-fn agent-shell-openai-make-codex-config
            :acp-command-var agent-shell-openai-codex-acp-command
            :auth-var agent-shell-openai-authentication
            :env-var agent-shell-openai-codex-environment
            :sessions-dir "~/.codex/sessions"
            :session-file-extension ".jsonl"
            :label "Codex"
            :glyph "X"
            :supports-workspace-root nil))

        ;; == Phase-1 ACP agents (built-in ACP; no separate bridge) ==
        ;; Each ships an upstream agent-shell module and a CLI already in
        ;; nixpkgs; enable the CLI with `decknix.ai.<name>.enable'.  Like
        ;; Claude/Pi/Gemini they are flagless (model replayed over ACP)
        ;; and set no `--workspace-root' (cwd comes from
        ;; `default-directory').  Saved-session picker/resume is
        ;; best-effort (no shared sessions schema); new sessions work.

        ;; OpenCode -- `opencode acp' (pkgs.opencode).
        (decknix-agent-register-provider 'opencode
          '(:make-config-fn agent-shell-opencode-make-agent-config
            :acp-command-var agent-shell-opencode-acp-command
            :auth-var agent-shell-opencode-authentication
            :env-var agent-shell-opencode-environment
            :sessions-dir "~/.local/share/opencode/sessions"
            :session-file-extension ".json"
            :label "OpenCode"
            :glyph "O"
            :supports-workspace-root nil))

        ;; Goose -- `goose acp' (pkgs.goose-cli).
        (decknix-agent-register-provider 'goose
          '(:make-config-fn agent-shell-goose-make-agent-config
            :acp-command-var agent-shell-goose-acp-command
            :auth-var agent-shell-goose-authentication
            :env-var agent-shell-goose-environment
            :sessions-dir "~/.local/share/goose/sessions"
            :session-file-extension ".json"
            :label "Goose"
            :glyph "🪿"
            :supports-workspace-root nil))

        ;; Qwen Code -- `qwen --experimental-acp' (pkgs.qwen-code).
        (decknix-agent-register-provider 'qwen-code
          '(:make-config-fn agent-shell-qwen-make-agent-config
            :acp-command-var agent-shell-qwen-acp-command
            :auth-var agent-shell-qwen-authentication
            :env-var agent-shell-qwen-environment
            :sessions-dir "~/.qwen/sessions"
            :session-file-extension ".json"
            :label "Qwen Code"
            :glyph "Q"
            :supports-workspace-root nil))

        ;; == Per-purpose (provider, model) settings ==
        ;; Populated from
        ;; `programs.emacs.decknix.agentShell.purposes.<name>.{provider,model}'
        ;; and validated once at daemon start so a mis-configured
        ;; provider/model pair surfaces immediately (unknown provider
        ;; coerces to `decknix-agent-default-provider'; unknown model
        ;; drops to nil per `decknix-agent-known-models').  Consulted
        ;; by the review quickaction path via
        ;; `decknix-agent-purpose-resolve'; every other launcher keeps
        ;; the provider default with no model pin.  Providers appear
        ;; unquoted so the reader interns them as symbols; model uses a
        ;; string literal or bare `nil'.
        (require 'decknix-agent-purposes)
        (declare-function decknix-agent-purpose-resolve "decknix-agent-purposes")
        (declare-function decknix-agent-purpose-validate "decknix-agent-purposes")
        (defvar decknix-agent-purpose-alist)
        (setq decknix-agent-purpose-alist
              '((pr-review     . (:provider ${cfg.purposes.pr-review.provider}
                                  :model    ${if cfg.purposes.pr-review.model == null
                                             then "nil"
                                             else ''"${cfg.purposes.pr-review.model}"''}
                                  :mode     ${if cfg.purposes.pr-review.mode == null
                                             then "nil"
                                             else ''"${cfg.purposes.pr-review.mode}"''}))
                (ops-pr-review . (:provider ${cfg.purposes.ops-pr-review.provider}
                                  :model    ${if cfg.purposes.ops-pr-review.model == null
                                             then "nil"
                                             else ''"${cfg.purposes.ops-pr-review.model}"''}
                                  :mode     ${if cfg.purposes.ops-pr-review.mode == null
                                             then "nil"
                                             else ''"${cfg.purposes.ops-pr-review.mode}"''}))
                (bot-pr-review . (:provider ${cfg.purposes.bot-pr-review.provider}
                                  :model    ${if cfg.purposes.bot-pr-review.model == null
                                             then "nil"
                                             else ''"${cfg.purposes.bot-pr-review.model}"''}
                                  :mode     ${if cfg.purposes.bot-pr-review.mode == null
                                             then "nil"
                                             else ''"${cfg.purposes.bot-pr-review.mode}"''}))
                (new-session   . (:provider ${cfg.purposes.new-session.provider}
                                  :model    ${if cfg.purposes.new-session.model == null
                                             then "nil"
                                             else ''"${cfg.purposes.new-session.model}"''}
                                  :mode     ${if cfg.purposes.new-session.mode == null
                                             then "nil"
                                             else ''"${cfg.purposes.new-session.mode}"''}))))
        (decknix-agent-purpose-validate)
        (defvar decknix-agent-purpose-quota-fallback-enable)
        (setq decknix-agent-purpose-quota-fallback-enable t)
        ;; The `new-session' purpose's (validated) provider becomes the
        ;; framework default provider: QUICK `C-u C-c A n' and the
        ;; resume/fork fallback consult `decknix-agent-default-provider'.
        (defvar decknix-agent-default-provider)
        (setq decknix-agent-default-provider
              (plist-get (alist-get 'new-session decknix-agent-purpose-alist)
                         :provider))

        ;; == Foundational URL parsers (extracted module) ==
        ;;
        ;; URL-parsing primitives moved out of this heredoc into
        ;; agent-shell/agent/decknix-agent-url-parse.el, packaged as
        ;; `decknix-agent-url-parse-el'.  Loaded early because every
        ;; later subsystem (linked PRs, hub, quick-actions, repo
        ;; linking) calls into them.  Forward declarations keep byte-
        ;; compile clean for the many call sites between here and the
        ;; main hygiene block at line ~6531 below.
        (require 'decknix-agent-url-parse)
        (declare-function decknix--agent-pr-parse-url "decknix-agent-url-parse")
        (declare-function decknix--agent-parse-pr-url "decknix-agent-url-parse")
        (declare-function decknix--agent-repo-parse-url "decknix-agent-url-parse")
        (declare-function decknix--agent-pr-url-accessor "decknix-agent-url-parse")
        (declare-function decknix--hub-repo-cache-key "decknix-agent-url-parse")

        ;; Picker selection coerce -- consumed by
        ;; `decknix-agent-session-picker' (main-bulk) to unwrap
        ;; embark's `(TYPE . CANDS)' return shape into a flat list
        ;; the multi-select dispatch can iterate.
        (require 'decknix-picker-selections)
        (declare-function decknix-picker-selections-coerce
                          "decknix-picker-selections")

        ;; Bulk-send planner -- consumed by `decknix--session-bulk-dispatch'
        ;; (main-bulk) to partition live buffers into idle/busy groups so
        ;; prompts are serialised instead of fired in a concurrent burst.
        (require 'decknix-agent-session-bulk-send)
        (declare-function decknix--session-bulk-send-plan
                          "decknix-agent-session-bulk-send")
        ;; Explicit-approval dispatcher: loading only defines functions and the
        ;; `decknix-agent-dispatch-mode' command.  It stays OFF until the user
        ;; runs `M-x decknix-agent-dispatch-mode'; nothing here arms it.
        (require 'decknix-agent-dispatch)
        ;; Lane state export: read-only, so unlike the dispatcher it is on
        ;; by default.  Advice is named and idempotent across hot-reloads.
        (require 'decknix-agent-session-export)
        (declare-function decknix-agent-session-export-observe-notification
                          "decknix-agent-session-export" (&rest args))
        (declare-function decknix-agent-session-export-observe-event
                          "decknix-agent-session-export" (&rest args))
        (advice-add 'agent-shell--on-notification :before
                    #'decknix-agent-session-export-observe-notification)
        (advice-add 'agent-shell--emit-event :before
                    #'decknix-agent-session-export-observe-event)
        (unless decknix-agent-session-export-mode
          (decknix-agent-session-export-mode 1))
        ;; A CLI that just armed or disarmed the receiver re-reads the
        ;; heartbeat; without this it would wait up to 30 s to see the change.
        (add-hook 'decknix-agent-dispatch-mode-hook
                  #'decknix-agent-session-export-heartbeat-now)
        ;; Control watcher (`decknix session dispatch on|off').  The receiver
        ;; itself stays inert until armed (by default at startup, below); this
        ;; watcher runs by default too, because it delivers nothing: it
        ;; only lets an agent turn the receiver on (after asking the human,
        ;; per the session-messaging skill) or off.  Requests created before
        ;; it started are refused, so nothing queued while Emacs was down can
        ;; arm the receiver.  Opt out with
        ;; `programs.emacs.decknix.agentShell.dispatch.remoteControl.enable'.
        (require 'decknix-agent-dispatch-control)
        (add-hook 'decknix-agent-dispatch-control-mode-hook
                  #'decknix-agent-session-export-heartbeat-now)
        ${optionalString cfg.dispatch.remoteControl.enable ''
        (unless decknix-agent-dispatch-control-mode
          (condition-case err
              (decknix-agent-dispatch-control-mode 1)
            (error (message "decknix-agent-dispatch-control: not started: %s"
                            (error-message-string err)))))
        ''}
        ;; Receiver on at startup (`dispatch.enableOnStart', default on),
        ;; after the watcher and the heartbeat hook so the heartbeat says
        ;; `armed_by: startup' at once.  Arming is the moment requests are
        ;; dated against: anything created earlier is refused
        ;; `predates-arming', so a restart never replays a stale request.
        ;; Lane cap (`dispatch.spawnMaxLive'), set before the receiver arms.
        (setq decknix-agent-dispatch-spawn-max-live ${toString cfg.dispatch.spawnMaxLive})
        ${optionalString cfg.dispatch.enableOnStart ''
        (declare-function decknix-agent-dispatch-enable-on-start "decknix-agent-dispatch")
        (decknix-agent-dispatch-enable-on-start)
        ''}
        (require 'decknix-agent-format)
        (declare-function decknix--agent-session-time-ago "decknix-agent-format")
        (declare-function decknix--agent-session-time-compact "decknix-agent-format")
        (declare-function decknix--prompt-truncate-for-display "decknix-agent-format")
        (require 'decknix-agent-parse)
        (declare-function decknix--agent-session-parse "decknix-agent-parse")
        (declare-function decknix--prompt-search-parse "decknix-agent-parse")
        (declare-function decknix--agent-conversation-key-raw "decknix-agent-parse")
        ;; Archived-session picker: `M-x decknix-agent-archived-open' browses the
        ;; `decknix session' archive store and restores a chosen session back to
        ;; its provider dir (from where the normal saved-session picker resumes
        ;; it).  Standalone (built-in json/subr-x only); bind to a key of choice.
        (require 'decknix-agent-archived)
        (declare-function decknix-agent-archived-open "decknix-agent-archived")
        ;; Session list cache (PR B.22) — depends on `decknix-agent-parse'
        ;; for the parser, so loaded immediately after it.
        (require 'decknix-agent-session-cache)
        (declare-function decknix--agent-session-list "decknix-agent-session-cache")
        (declare-function decknix--agent-session-refresh-sync "decknix-agent-session-cache")
        (declare-function decknix--agent-session-refresh-async "decknix-agent-session-cache")
        (declare-function decknix--agent-session-jq-cmd "decknix-agent-session-cache")
        (declare-function decknix--agent-session-ensure-jq-filter "decknix-agent-session-cache")
        (declare-function decknix--session-meta-cache-load "decknix-agent-session-cache")
        (declare-function decknix--session-meta-cache-save "decknix-agent-session-cache")
        (declare-function decknix--session-meta "decknix-agent-session-cache")
        (declare-function decknix--session-parse-file "decknix-agent-session-cache")
        (declare-function decknix--session-list-files "decknix-agent-session-cache")
        ;; Load persistent mtime-keyed metadata cache from disk.
        ;; This makes the first `s s' picker call instant (most files
        ;; already parsed on previous runs); no async prefetch is needed.
        (decknix--session-meta-cache-load)
        ;; Local session JSON path + history extractor (PR B.52).
        ;; Pure helpers carved from main-bulk: the path builder feeds
        ;; the resume / grep / restore-input-ring flows, and the
        ;; turn-grouping reader feeds `decknix--agent-session-
        ;; prepopulate' (still in main-bulk because the buffer write
        ;; is a side-effect per AGENTS.md Rule 2).
        (require 'decknix-agent-session-history)
        (declare-function decknix--agent-session-file
                          "decknix-agent-session-history" (session-id))
        (declare-function decknix--agent-session-extract-history
                          "decknix-agent-session-history" (session-id n))
        ;; Per-file prompt extractor + cached jq filter (PR B.53).
        ;; Pure shell-out: feeds `decknix--agent-session-restore-
        ;; input-ring' (M-p/M-n on resume), `decknix--compose-
        ;; history-load-next-batch' (cross-session M-P/M-N), and the
        ;; workspace-side `decknix--prompt-search-jq-cmd' which
        ;; reuses the cached filter file.
        (require 'decknix-agent-prompt-extract)
        (declare-function decknix--prompt-extract-ensure-jq-filter
                          "decknix-agent-prompt-extract")
        (declare-function decknix--prompt-extract-from-file
                          "decknix-agent-prompt-extract" (file))
        ;; Cross-session prompt-search jq command builder (PR B.55).
        ;; Sibling of `decknix--agent-session-jq-cmd' in the
        ;; session-cache module; same find/xargs/jq pipeline shape,
        ;; different filter (user prompts instead of session
        ;; metadata).  Reuses the cached filter path from
        ;; `decknix-agent-prompt-extract' above and the
        ;; sessions-dir defvar from `decknix-agent-session-cache'.
        (require 'decknix-agent-prompt-search)
        (declare-function decknix--prompt-search-jq-cmd
                          "decknix-agent-prompt-search")
        ;; Tag-store storage layer (PR B.28) — owns
        ;; ~/.config/decknix/agent-sessions.json: the file-path
        ;; defvar, the in-memory cache (hash + mtime + checked-at +
        ;; TTL), v1->v2 auto-migration in `read', and the
        ;; persistence pair.  Loaded after the session-cache module
        ;; because the migration walk inside `read' resolves
        ;; `decknix--agent-session-list' from there at call time.
        (require 'decknix-agent-tags-store)
        (declare-function decknix--agent-tags-read "decknix-agent-tags-store")
        (declare-function decknix--agent-tags-write "decknix-agent-tags-store" (store))
        (declare-function decknix--agent-tags-conversations "decknix-agent-tags-store" (store))

        ;; Per-conversation link records (PR B.31).  Owns the seven
        ;; mutators over the `linked_prs' record set: linked-items /
        ;; linked-prs / linked-repos accessors plus link-pr / unlink-pr
        ;; / link-repo / unlink-repo writers.  Depends on the tags-
        ;; store I/O above and `decknix-agent-url-parse' (loaded
        ;; earlier via the URL-parse require near the top of this
        ;; heredoc).  Hub callbacks fired after a successful link
        ;; (write-linked-prs to refresh the daemon's view, fetch-
        ;; async to short-circuit the cache TTL) are `fboundp'-gated
        ;; inside the module.
        (require 'decknix-agent-link-store)
        (declare-function decknix--agent-linked-items "decknix-agent-link-store" (conv-key))
        (declare-function decknix--agent-linked-prs   "decknix-agent-link-store" (conv-key))
        (declare-function decknix--agent-linked-repos "decknix-agent-link-store" (conv-key))
        (declare-function decknix--agent-link-pr      "decknix-agent-link-store"
                          (conv-key url &optional pr-type added))
        (declare-function decknix--agent-unlink-pr    "decknix-agent-link-store" (conv-key url))
        (declare-function decknix--agent-link-repo    "decknix-agent-link-store"
                          (conv-key url branch &optional added))
        (declare-function decknix--agent-unlink-repo  "decknix-agent-link-store"
                          (conv-key url branch))

        ;; Conversation-key resolution layer (PR B.34).  Bridges the
        ;; raw SHA-256 hash from `decknix-agent-parse' with the
        ;; persisted `mergedInto' redirects in
        ;; `decknix-agent-tags-store', and provides two session-aware
        ;; lookups built on `decknix-agent-session-cache'.  Loaded
        ;; here -- after all three of its dependencies -- so the
        ;; ~30 conversation-key call sites in the rest of this
        ;; heredoc and the bulk modules resolve cleanly.
        (require 'decknix-agent-conv-resolve)
        (declare-function decknix--agent-conversation-key
                          "decknix-agent-conv-resolve" (first-message))
        (declare-function decknix--agent-conv-resolve-key
                          "decknix-agent-conv-resolve" (conv-key))
        (declare-function decknix--agent-conversation-key-for-session
                          "decknix-agent-conv-resolve" (session-id &optional no-block))
        (declare-function decknix--agent-latest-session-id-for-conv-key
                          "decknix-agent-conv-resolve" (conv-key))

        ;; Per-conversation auggie model overrides (PR B.37) --
        ;; persistence layer for the model-id the user picks
        ;; mid-session via C-c C-v.  Owns the read accessor
        ;; (`decknix--agent-session-model-for-conv-key', called by
        ;; the resume path in main-bulk) and the write primitive
        ;; (`decknix--agent-session-save-model-for-conv-key',
        ;; called from the on-success callback of
        ;; `decknix-agent-set-session-model' which itself stays in
        ;; main-bulk per AGENTS.md Rule 2).  Loaded immediately
        ;; after `decknix-agent-conv-resolve' so the agent/
        ;; persistence cluster forms a contiguous block in load
        ;; order.
        (require 'decknix-agent-session-model)
        (declare-function decknix--agent-session-model-for-conv-key
                          "decknix-agent-session-model" (conv-key))
        (declare-function decknix--agent-session-save-model-for-conv-key
                          "decknix-agent-session-model" (conv-key model-id))

        ;; Per-conversation session/permission mode overrides --
        ;; sibling of the model store above.  Read accessor
        ;; (`decknix--agent-session-mode-for-conv-key') is consulted
        ;; by the resume/fork paths in main-bulk, which fall back to
        ;; the `new-session' purpose default when it returns nil; the
        ;; write primitive (`decknix--agent-session-save-mode-for-
        ;; conv-key') is called from the on-success callback of
        ;; `decknix-agent-set-session-mode' (main-bulk, per Rule 2).
        (require 'decknix-agent-session-mode)
        (declare-function decknix--agent-session-mode-for-conv-key
                          "decknix-agent-session-mode" (conv-key))

        ;; Brokered-session foundation (#151 M3b).  The enable flag is seeded
        ;; from the module option; command-build wrapping + the new/resume
        ;; lifecycle threading land in a follow-up.  Default off -> no change.
        (require 'decknix-agent-session-broker)
        ;; Review identity (pure): decides whether a PR already has a
        ;; live reviewer.  Consulted by the hub before launching one.
        (require 'decknix-hub-review-identity)
        ;; Review-session staleness (merged / answered / stale).
        (require 'decknix-hub-review-status)
        ;; Review queue ordering (incident > feature > EH, crossed with
        ;; engagement).  Replaces the recency feed as the default.
        (require 'decknix-hub-review-priority)
        ;; Review board: lanes, rows, ordering (read-only surface).
        (require 'decknix-review-board-model)
        (require 'decknix-review-board)
        ;; `v' on a board row: the PR's description, CI, threads and the
        ;; agent's saved plan, fetched by `gh' in child processes.
        (require 'decknix-pr-review-view)
        ;; `C-c s P': interactive plan-review workbench (#157) with
        ;; pluggable diagram backends (mermaid/PlantUML/D2/Graphviz) and
        ;; inline step annotations.
        (require 'decknix-plan-review)
        (declare-function decknix-plan-review "decknix-plan-review" (&optional buffer))
        ;; `C-c s j': unified task lineage (#154) and per-session subtask
        ;; journey timeline (#155).
        (require 'decknix-task-lineage)
        (require 'decknix-task-journey)
        (declare-function decknix-task-journey "decknix-task-journey" (&optional buffer))
        ;; The URLs a session is handling: `C-c s O' / `U' / `<' / `>' in
        ;; every agent-shell buffer (bound with the rest of the local
        ;; `C-c s' map below), and `decknix-review-session-mode' switched on
        ;; in review sessions.  The conv-key arrives after mode entry, so
        ;; the mode is re-checked on each turn boundary too.
        (require 'decknix-session-urls)
        (require 'decknix-session-urls-ui)
        (decknix-session-urls-embark-setup)
        (add-hook 'agent-shell-mode-hook #'decknix-review-session-on-mode-entry)
        (add-hook 'decknix-agent-turn-settled-hook #'decknix-review-session-maybe-enable)
        (require 'decknix-agent-broker-rehydrate)
        (require 'decknix-agent-broker-reattach)
        ;; Restart continuity: render a reattached session's recent turns
        ;; with their prompts.  The transcript resolver lives in main-bulk.
        (require 'decknix-agent-continuity)
        (setq decknix-agent-continuity-transcript-path-function
              #'decknix--agent-source-data-path)
        ;; #151: reattach to brokers that survived the restart.  Armed on a
        ;; timer LATER than the orphan reaper's 8s sweep so it sees the
        ;; settled set of survivors.  Off via
        ;; `decknix-agent-broker-reattach-on-startup'.
        (declare-function decknix-agent-broker-reattach-maybe-on-startup
                          "decknix-agent-broker-reattach")
        (decknix-agent-broker-reattach-maybe-on-startup)
        (defvar decknix-agent-broker-enable)
        (setq decknix-agent-broker-enable ${
          if cfg.broker.enable then "t" else "nil"})
        (declare-function decknix--agent-session-save-mode-for-conv-key
                          "decknix-agent-session-mode" (conv-key mode-id))

        ;; Per-conversation workspace persistence (PR B.40) --
        ;; reader + two writers that share the same agent-
        ;; sessions.json store as tags / linked PRs / per-session
        ;; model overrides.  Loaded immediately after
        ;; `decknix-agent-session-model' to keep the agent/
        ;; persistence cluster contiguous in load order.
        (require 'decknix-agent-session-workspace)
        (declare-function decknix--agent-workspace-for-conv-key
                          "decknix-agent-session-workspace" (conv-key))
        (declare-function decknix--agent-session-save-workspace
                          "decknix-agent-session-workspace" (session-id workspace))
        (declare-function decknix--agent-session-save-workspace-for-conv-key
                          "decknix-agent-session-workspace" (conv-key workspace))

        ;; Per-conversation lastAccessed stamp (PR B.42) -- the
        ;; touch / last-accessed pair that mediates the same
        ;; agent-sessions.json store as the rest of this cluster.
        ;; Used by tag / rename / resume / create flows to bump
        ;; conversation recency, and by the conversation-grouped
        ;; picker's sort comparator.
        (require 'decknix-agent-conv-recency)
        (declare-function decknix--agent-conv-touch
                          "decknix-agent-conv-recency" (conv-key))
        (declare-function decknix--agent-conv-last-accessed
                          "decknix-agent-conv-recency" (conv-key))

        ;; Tags read accessors (PR B.43) -- pure readers that
        ;; resolve session-id or conv-key to the conversation's
        ;; tag list.  Tag *writers* (interactive verbs) stay in
        ;; main-bulk per AGENTS.md Rule 2.
        (require 'decknix-agent-tags-read)
        (declare-function decknix--agent-tags-for-session
                          "decknix-agent-tags-read" (session-id))
        (declare-function decknix--agent-tags-for-conv-key
                          "decknix-agent-tags-read" (conv-key))
        (declare-function decknix--agent-tags-all
                          "decknix-agent-tags-read")

        ;; Pure session formatters (PR B.54) -- carved from main-bulk.
        ;; `preview' renders one row of the saved-sessions picker;
        ;; `derive-name' is the canonical naming helper shared by new
        ;; session creation and resume; `display-name' wraps it for
        ;; the resume path (extracts tags/first-msg from session alist).
        ;; Loaded after tags-read / conv-resolve / format because it
        ;; composes all three at call time.
        (require 'decknix-agent-session-format)
        (declare-function decknix--agent-session-preview
                          "decknix-agent-session-format" (session))
        (declare-function decknix--agent-session-display-name
                          "decknix-agent-session-format" (session))
        (declare-function decknix--agent-session-derive-name
                          "decknix-agent-session-format"
                          (tags &optional workspace branch first-message sid))

        ;; Conversation aggregation + live-buffer label (PR B.56) --
        ;; carved from main-bulk.  `group-by-conversation' buckets
        ;; the flat session list into conversation triples and
        ;; sorts by max(modified, lastAccessed); `live-label'
        ;; renders the short label for a live agent-shell buffer in
        ;; the picker / sidebar.  Loaded after conv-resolve /
        ;; conv-recency / tags-read because it composes one symbol
        ;; from each at call time; `decknix--agent-conversation-
        ;; hidden-p' is still in main-bulk (tag-store mutation
        ;; complement) so it resolves at runtime via the heredoc's
        ;; surrounding scope.
        (require 'decknix-agent-session-group)
        ;; C-c b picker category/attention classifier (forward-declared in
        ;; main-session.el; required here for runtime).
        (require 'decknix-agent-picker-category)
        (declare-function decknix--agent-session-group-by-conversation
                          "decknix-agent-session-group"
                          (sessions &optional include-hidden))
        (declare-function decknix--agent-session-live-label
                          "decknix-agent-session-group" (buf))

        ;; `C-c s R' — resilient in-place session restart.  Re-resumes
        ;; the current conversation (reviving even a `killed' buffer)
        ;; instead of starting a blank session like the upstream sidebar
        ;; restart.  Bound in the `C-c s' block below.
        (require 'decknix-agent-session-restart)
        (declare-function decknix-agent-session-restart
                          "decknix-agent-session-restart" ())

        ;; Pure formatters for the session-grep picker (PR B.57) --
        ;; carved from main-bulk.  `grep-candidate' renders one row
        ;; of the expanded results; `grep-build-entries' is the
        ;; consult candidate list builder that switches between
        ;; expanded and conversation-collapsed via
        ;; `group-by-conversation' (loaded immediately above).
        (require 'decknix-agent-grep-format)
        (declare-function decknix--agent-session-grep-candidate
                          "decknix-agent-grep-format" (session))
        (declare-function decknix--agent-session-grep-build-entries
                          "decknix-agent-grep-format" (sessions expand))

        ;; Pure formatter for conversation-collapsed picker rows
        ;; (PR B.58) -- carved from main-bulk.  Sibling of
        ;; `session-preview' (B.54) / `grep-candidate' (B.57) that
        ;; consumes a (CONV-KEY LATEST-SESSION ALL-SESSIONS) triple
        ;; from `group-by-conversation' (loaded above) and decorates
        ;; the row with `(N sessions)' + ` @workspace' suffixes.
        (require 'decknix-agent-conv-format)
        (declare-function decknix--agent-conversation-preview
                          "decknix-agent-conv-format" (conv-group))

        ;; Pure dispatch helper for the compose-submit busy-prompt.
        ;; Returns one of `submit', `interrupt-submit', `queue', or
        ;; `cancel' so the caller `pcase'-es over a flat enum
        ;; instead of `cl-return-from'-ing out of a nested branch.
        (require 'decknix-agent-compose-busy)
        (declare-function decknix--compose-busy-action
                          "decknix-agent-compose-busy" (busy-p))

        ;; Async wait-not-busy helper for the three interrupt-then-
        ;; submit call sites (compose-submit interrupt branch,
        ;; compose-interrupt-and-submit, review-submit-to-agent
        ;; interrupt branch).  Replaces the fixed `sit-for 0.3' /
        ;; `run-at-time 0.3' delay that lost the race when the agent
        ;; took longer than the budget to ack the interrupt, causing
        ;; the new prompt to land in the buffer ahead of the
        ;; "[interrupted]" marker.
        (require 'decknix-agent-compose-wait)
        (declare-function decknix--compose-wait-not-busy
                          "decknix-agent-compose-wait"
                          (target on-ready &optional timeout interval))

        ;; Help renderers (PR B.64) -- pure presentation layer for
        ;; the welcome banner + the three `C-c ? <k|t|f>' help
        ;; buffers.  Loaded before the welcome-message advice and
        ;; the help-prefix-map keybindings below; both reference
        ;; symbols owned by this module.
        (require 'decknix-agent-help)
        (declare-function decknix--agent-welcome-message
                          "decknix-agent-help" (config))
        (declare-function decknix-agent-help-keys "decknix-agent-help")
        (declare-function decknix-agent-help-tutorial "decknix-agent-help")
        (declare-function decknix-agent-help-functions "decknix-agent-help")

        ;; Header-line builder + 2-second refresh timer (PR B.65)
        ;; -- carved from main-bulk.  Owns the icon / face tables,
        ;; the status detection, the header build composition, and
        ;; the buffer-local timer plumbing called from the agent-
        ;; shell startup hook below (which lives in the heredoc per
        ;; AGENTS.md Rule 2: top-level side-effects belong in main).
        (require 'decknix-agent-header)

        ;; The one definition of "needs you" (netfail / waiting / asking) and
        ;; the tab-aware jump to the next such session (`C-c A j', bound with
        ;; the rest of the agent prefix map).
        (require 'decknix-attention)
        (declare-function decknix-attention-jump "decknix-attention" (&optional prompt))

        ;; Tint tab-bar tabs by the status of the single agent they hold.  The
        ;; tab-bar keymap is uncached (rebuilt each redisplay), so the header's
        ;; existing status poll (force-mode-line-update) repaints the tabs —
        ;; no extra timer.  Install idempotently across hot-reloads.
        (require 'decknix-agent-tab-status)
        (declare-function decknix-agent-tab-status-install "decknix-agent-tab-status")
        (defvar decknix-agent-tab-status-enable)
        (decknix-agent-tab-status-install)

        (declare-function decknix--header-update "decknix-agent-header")
        (declare-function decknix--header-build "decknix-agent-header")
        (declare-function decknix--header-start-timer
                          "decknix-agent-header")
        (declare-function decknix--header-stop-timer
                          "decknix-agent-header")
        (defvar decknix--header-timer)
        (defvar decknix--header-prev-status)

        ;; Header perf (#148), both from the hitch profiler rather than a
        ;; guess: `*decknix-hitches*' recorded 282 per-buffer header ticks
        ;; blocking for a combined 134s (several >7s), and CPU sampling put
        ;; ~6% of the daemon in `project-current' filesystem walks reached
        ;; through `agent-shell--project-name' on that same path.
        ;;
        ;; 1. Cache the project name per `default-directory'.  Upstream
        ;;    recomputes it on EVERY header render, and it cannot change
        ;;    unless the directory does.
        (declare-function decknix--header-project-name-advice
                          "decknix-agent-header" (orig &rest args))
        (with-eval-after-load 'agent-shell-project
          (advice-add 'agent-shell--project-name :around
                      #'decknix--header-project-name-advice))
        ;; 2. One shared refresh timer over VISIBLE buffers, replacing one
        ;;    timer per live buffer.  Cost now scales with what is on
        ;;    screen rather than with how many sessions have ever been
        ;;    opened.  Armed here (idempotent across hot-reloads); the
        ;;    per-buffer entry point still exists and now converges onto
        ;;    this timer, cancelling any legacy per-buffer one.
        (declare-function decknix--header-start-shared-timer
                          "decknix-agent-header")
        (decknix--header-start-shared-timer)

        ;; == Focus: optional focus-stealing (attention / new session) ==
        ;; Pure decision layer + per-buffer detector live in the carved
        ;; `decknix-focus-el'.  The attention raise is driven from the
        ;; header status hook (decknix--header-build -> note-status); the
        ;; new-session raise is :after advice on the quick-action launcher
        ;; (covers auto-review dispatch + manual quick actions, both of
        ;; which go through `decknix--agent-quickaction-start', defined by
        ;; the main aggregator required above).  Seed the runtime state
        ;; from the Nix option; the persisted sidebar state overrides it
        ;; on reload.  Default `off' (see ui.nix) so nothing steals focus
        ;; unless the user opts in.
        (require 'decknix-focus)
        (declare-function decknix-focus-note-status "decknix-focus")
        (declare-function decknix-focus-maybe-raise-on-new-session
                          "decknix-focus")
        (declare-function decknix-focus-cycle "decknix-focus")
        (declare-function decknix-focus-footer-label "decknix-focus")
        (declare-function decknix-focus-sidebar "decknix-focus")
        (defvar decknix-focus-steal)
        (setq decknix-focus-steal '${config.programs.emacs.decknix.ui.focus.steal})
        (advice-add 'decknix--agent-quickaction-start :after
                    (lambda (&rest args)
                      "Raise the Emacs frame on new session (focus steal).
A BACKGROUND spawn (8th arg — auto-review) is exempt: it exists
precisely so an unattended dispatch does not pull the user out of
what they are doing.  Its attention indicator still fires normally
once the session actually wants input."
                      (unless (nth 7 args)
                        (decknix-focus-maybe-raise-on-new-session))))

        ;; == Table formatting core (pure) ==
        ;; Parse + re-render GFM tables (aligned, or narrow bullet
        ;; reflow).  No top-level side effects; the on-demand command,
        ;; the copy-as-format converters and the auto-overlay hook all
        ;; build on these pure helpers (wired further below).
        (require 'decknix-agent-table)
        (declare-function decknix-agent-table-format "decknix-agent-table")
        (declare-function decknix-agent-table-parse "decknix-agent-table")
        (declare-function decknix-agent-table-render-aligned "decknix-agent-table")
        (declare-function decknix-agent-table-aligned-width "decknix-agent-table")
        (declare-function decknix-agent-table-transform-blocks "decknix-agent-table")

        ;; == Copy region as format (Slack / plain / HTML / markdown) ==
        ;; Pure converters + interactive commands + transient live in the
        ;; package; here we just load it and bind the `C-c x' prefix in
        ;; agent-shell and review/markdown buffers (D-C: both).  `C-c y'
        ;; is taken by yasnippet, hence `C-c x'.
        (require 'decknix-agent-copy-region)
        (declare-function decknix-agent-copy-transient "decknix-agent-copy-region")
        (declare-function decknix-agent-table-reformat "decknix-agent-copy-region")
        ;; review/markdown buffers (D-C: both) — decknix-agent-review-mode
        ;; derives from markdown-mode, so one binding covers both.  `C-c x'
        ;; is free in markdown-mode (its prefix is `C-c C-x').
        (with-eval-after-load 'markdown-mode
          (when (boundp 'markdown-mode-map)
            (define-key markdown-mode-map (kbd "C-c x")
                        'decknix-agent-copy-transient)))
        (with-eval-after-load 'which-key
          (which-key-add-key-based-replacements
            "C-c x" "copy-as / reformat"))

        ;; == Auto table overlay (display alignment) ==
        ;; Re-render GFM tables aligned (or reflowed when narrow) via a
        ;; `display' overlay so collapsed tables read well — without
        ;; touching buffer text, so `M-w' / copy-as-format stay raw.
        ;; Gated by `tableOverlay.enable'.
        (require 'decknix-agent-table-overlay)
        (declare-function decknix-agent-table-overlay-buffer
                          "decknix-agent-table-overlay")
        (declare-function decknix-agent-table-overlay-schedule
                          "decknix-agent-table-overlay")
        (declare-function decknix-agent-table-overlay-mode
                          "decknix-agent-table-overlay")
        (defvar decknix-agent-table-overlay-enable)
        (setq decknix-agent-table-overlay-enable ${
          if cfg.tableOverlay.enable then "t" else "nil"})
${optionalString cfg.tableOverlay.enable ''
        ;; agent-shell output: SCHEDULE a coalesced table repaint after each
        ;; markdown render pass -- never repaint synchronously here.  A whole
        ;; buffer table pass per render pass is O(buffer) each time and churns
        ;; `display' overlays under redisplay/jit timers, which wedged large
        ;; session buffers with `args-out-of-range' loops.  The debounced
        ;; scheduler runs one bounded, abortable pass off the redisplay path.
        (with-eval-after-load 'markdown-overlays
          (advice-add 'markdown-overlays-put :after
                      (lambda (&rest _)
                        "Schedule a debounced GFM table repaint of agent output."
                        (ignore-errors (decknix-agent-table-overlay-schedule)))))
        ;; review / markdown buffers (D-C: both): jit-lock minor mode.
        ;; decknix-agent-review-mode derives from markdown-mode.
        (add-hook 'decknix-agent-review-mode-hook
                  #'decknix-agent-table-overlay-mode)
''}

        ;; Buffer / conv-key lookups (PR B.66) -- four small
        ;; read-only helpers carved from main-bulk.  Used by the
        ;; quick-action launchers (find new buffer), the resume
        ;; dedupe path, the link verbs, the header builder, and
        ;; many sidebar handlers.  Loaded here so the heredoc and
        ;; every later carved package can `(require ...)' without
        ;; re-stating the dependency chain.
        (require 'decknix-agent-buffer-lookup)
        (declare-function decknix--agent-buffer-session-id
                          "decknix-agent-buffer-lookup" (&optional buf))
        (declare-function decknix--agent-find-new-shell-buffer
                          "decknix-agent-buffer-lookup" (before-buffers))
        (declare-function decknix--agent-find-live-buffer-for-conv-key
                          "decknix-agent-buffer-lookup" (conv-key))
        (declare-function decknix--agent-find-live-buffer-for-session-id
                          "decknix-agent-buffer-lookup" (session-id))
        (declare-function decknix--agent-current-conv-key
                          "decknix-agent-buffer-lookup")

        ;; Hidden-conversation flag (PR B.67) -- predicate + setter
        ;; for the per-conversation `hidden' boolean in
        ;; agent-sessions.json.  The interactive sidebar toggle that
        ;; wraps the setter stays in main-bulk per Rule 2.
        (require 'decknix-agent-conv-hidden)
        (declare-function decknix--agent-conversation-hidden-p
                          "decknix-agent-conv-hidden" (conv-key))
        (declare-function decknix--agent-conversation-set-hidden
                          "decknix-agent-conv-hidden" (conv-key hidden))

        ;; Context-history paging primitives (PR B.68) -- pure
        ;; `find-existing', the buffer-mutating `render-window'
        ;; and the initial `session-prepopulate' seed, plus the
        ;; two buffer-local caches (`-history-cache',
        ;; `-history-cursor').  The interactive paging commands
        ;; (`decknix-agent-history-older' / `-newer') and the
        ;; section-header keymap stay in main-bulk per Rule 2.
        (require 'decknix-agent-context-history)
        (declare-function decknix--agent-context-find-existing
                          "decknix-agent-context-history")
        (declare-function decknix--agent-context-render-window
                          "decknix-agent-context-history" (cursor))
        (declare-function decknix--agent-session-prepopulate
                          "decknix-agent-context-history"
                          (session-id n))
        (defvar decknix--agent-history-cache)
        (defvar decknix--agent-history-cursor)

        ;; Context-history viewer (bottom-window all-turns reader).
        ;; Entry point is `decknix-agent-context-viewer-open-or-toggle':
        ;; no prefix → open viewer; C-u → legacy inline toggle.
        (require 'decknix-agent-context-viewer)
        (declare-function decknix-agent-context-viewer-open-or-toggle
                          "decknix-agent-context-viewer")

        ;; Compose-buffer internal helpers (PR B.69) -- target
        ;; resolver, display-buffer spec, and the four completion-
        ;; at-point pieces (`-command-completion-at-point',
        ;; `-file-completion-at-point', `-trigger-completion',
        ;; `-setup-completion').  Non-interactive: the user-facing
        ;; entry points and the minor-mode/keymap stay in main-bulk
        ;; per Rule 2.  The buffer-local
        ;; `decknix--compose-target-buffer' defvar stays in main-
        ;; bulk for now because other compose code that has not
        ;; yet been carved still owns it.
        (require 'decknix-agent-compose-internals)
        (declare-function decknix--compose-find-target
                          "decknix-agent-compose-internals")
        (declare-function decknix--compose-display-action
                          "decknix-agent-compose-internals")
        (declare-function decknix--compose-command-completion-at-point
                          "decknix-agent-compose-internals")
        (declare-function decknix--compose-file-completion-at-point
                          "decknix-agent-compose-internals")
        (declare-function decknix--compose-trigger-completion
                          "decknix-agent-compose-internals")
        (declare-function decknix--compose-setup-completion
                          "decknix-agent-compose-internals")

        ;; Compose header-line builder (PR B.74) -- pure builder
        ;; that returns a propertized list of segments given the
        ;; STICKY boolean.  The interactive
        ;; `decknix--compose-update-header-line' wrapper that
        ;; calls `setq-local' on the result stays in main-bulk
        ;; per Rule 2.
        (require 'decknix-agent-compose-header)
        (declare-function decknix--compose-build-header-line
                          "decknix-agent-compose-header" (sticky))

        ;; Compose prompt-history navigation (PR B.75) -- owns the
        ;; seven `defvar-local' state vars + init/load-next-batch/
        ;; navigate-{previous,next}/reset helpers.  The interactive
        ;; M-p/M-n/M-P/M-N entry points stay in main-bulk per Rule 2.
        (require 'decknix-agent-compose-history)
        (declare-function decknix--compose-history-init
                          "decknix-agent-compose-history")
        (declare-function decknix--compose-history-load-next-batch
                          "decknix-agent-compose-history")
        (declare-function decknix--compose-history-navigate-previous
                          "decknix-agent-compose-history")
        (declare-function decknix--compose-history-navigate-next
                          "decknix-agent-compose-history")
        (declare-function decknix--compose-history-reset
                          "decknix-agent-compose-history")
        (defvar decknix--compose-history-index)
        (defvar decknix--compose-saved-input)
        (defvar decknix--compose-history-items)
        (defvar decknix--compose-history-seen)
        (defvar decknix--compose-history-file-queue)
        (defvar decknix--compose-history-exhausted)
        (defvar decknix--compose-history-local-only)

        ;; ResumeCommand value-object (PR B.76) -- pure builder that
        ;; composes the auggie ACP command line for a session resume
        ;; from BASE-CMD + WORKSPACE + MODEL + SESSION-ID.  The bulk
        ;; `decknix--agent-session-resume--new' validates the
        ;; workspace, resolves the per-conversation model override,
        ;; and wires the result into the `:client-maker' closure per
        ;; Rule 2.
        (require 'decknix-agent-resume-command)
        (declare-function decknix--resume-command-build
                          "decknix-agent-resume-command"
                          (base-cmd workspace model session-id))

        ;; JumpTarget strategy resolver (PR B.77) -- two pure helpers
        ;; for the cross-window jump-to-match (#136).  Bulk
        ;; `decknix--agent-session-jump-to-match' performs the buffer
        ;; + cache searches and window mutation; this module owns
        ;; the decision tree + the anchor formula per Rule 2.
        (require 'decknix-agent-jump-target)
        (declare-function decknix--jump-target-anchor-for-window-bottom
                          "decknix-agent-jump-target" (idx count))
        (declare-function decknix--jump-target-resolve
                          "decknix-agent-jump-target"
                          (buffer-hit cache-idx count))

        ;; Input-ring sizing & ordering (PR B.78) -- two pure rules
        ;; carved from `decknix--agent-session-restore-input-ring'.
        ;; Bulk owns the comint-side mutation per Rule 2.
        (require 'decknix-agent-input-ring)
        (declare-function decknix--input-ring-required-size
                          "decknix-agent-input-ring"
                          (current-size prompt-count))
        (declare-function decknix--input-ring-insertion-order
                          "decknix-agent-input-ring" (prompts))

        ;; Compose-queue policy (PR B.79) -- pure action resolver
        ;; for the auto-submit timer.  Bulk owns timer/submit
        ;; side-effects per Rule 2.
        ;; Explicit requires: `packageRequires' makes a package available on
        ;; the load-path, it does NOT load it.  A missing require here is how
        ;; `decknix-hub-wt-stale' shipped as a silent no-op.
        ;; Browsers: point `browse-url-firefox' at the bundled executable and
        ;; register `browse-url-safari'.
        (require 'browse-url)
        (require 'decknix-browse)
        (let ((firefox (decknix-browse-firefox-program)))
          ;; Left alone when Firefox is absent: setting the program to
          ;; something that cannot run turns a clear "no firefox" into a
          ;; confusing process-start failure.
          (when firefox
            (setq browse-url-firefox-program firefox)))

        ;; Declares Safari as an EXTERNAL browser, which is what makes
        ;; `browse-url-safari' a legal `browse-url-browser-function' rather
        ;; than merely a callable command: browse-url consults this property
        ;; to decide whether a URL leaves Emacs.  `browse-url-firefox'
        ;; already carries it upstream.
        (put 'browse-url-safari 'browse-url-browser-kind 'external)

        (require 'decknix-agent-session-lifecycle)
        (require 'decknix-session-board-model)
        (require 'decknix-session-board)
        ;; Being in `packageRequires' only puts these on the load-path; the
        ;; command does not exist until something requires them.
        (require 'decknix-forge-board-model)
        (require 'decknix-forge-board)
        (require 'decknix-session-assoc)
        ;; Load the store and begin backfilling associations on idle, so a
        ;; reattached session shows the worktrees it was working in rather
        ;; than nothing until its next tool call.  Deferred because a 16 MB
        ;; log tail parses in ~1.7s and 13 sessions would be ~22s -- paid on
        ;; a switch, that is the editor unusable exactly when work starts.
        (decknix-session-assoc-start-backfill)

        (require 'decknix-sidebar-layout)
        (require 'decknix-sidebar-layout-render)
        (require 'decknix-sidebar-tasks)
        (decknix--layout-load-state)
        (setq decknix-sidebar-wip-detail-mode 'actionable
              decknix-sidebar-strip-coordinator-tags t
              decknix-sidebar-show-engine-badge t
              decknix-sidebar-compact-team-lanes t
              decknix-sidebar-use-nerd-icons t)
        (unless (file-readable-p decknix--layout-state-file)
          (puthash "wip-collapsed:unattended" t decknix--layout-expanded)
          (puthash "wip-collapsed:tasks:pick-up" t decknix--layout-expanded))
        (decknix-sidebar-active-highlight-mode 1)
        ;; A new shipped-retention repaints at once and is persisted with
        ;; the other sidebar toggles.
        (defun decknix--ship-retention-changed ()
          (when (fboundp 'decknix--sidebar-state-write)
            (decknix--sidebar-state-write))
          (when (fboundp 'agent-shell-workspace-sidebar-refresh)
            (agent-shell-workspace-sidebar-refresh)))
        (add-hook 'decknix-ship-retention-changed-hook #'decknix--ship-retention-changed)
        ;; /ship progress records: read and watched once Emacs is idle, so
        ;; startup never waits on the directory.
        (require 'decknix-ship-progress)
        (run-with-idle-timer 3 nil #'decknix-ship-progress-start)

        (require 'decknix-repo-sync)
        (require 'decknix-repo-sync-actions)

        (require 'decknix-agent-compose-queue)
        (declare-function decknix--compose-queue-action
                          "decknix-agent-compose-queue"
                          (queued-prompt buffer-live-p
                                         busy-p process-live-p))

        ;; QuickAction window resolver (PR B.80) -- decides where
        ;; the new session buffer should land based on whether the
        ;; caller is the sidebar.  Bulk owns frame/window I/O.
        (require 'decknix-agent-quickaction-window)
        (declare-function decknix--quickaction-window-is-sidebar-p
                          "decknix-agent-quickaction-window"
                          (side-param dedicated-p
                                      buffer-name sidebar-name))
        (declare-function decknix--quickaction-target-window
                          "decknix-agent-quickaction-window"
                          (cur-is-sidebar cur main-win))
        (declare-function decknix--quit-pick-replacement
                          "decknix-agent-quickaction-window"
                          (mru-other-bufs visible-bufs))
        (declare-function decknix--quickaction-window-candidates
                          "decknix-agent-quickaction-window"
                          (descriptors))

        ;; Workspace-persist policy (PR B.81) -- pure decision +
        ;; ring-first-message accessor for the auto-persist safety
        ;; net.  Bulk owns hook installation, ring access, and
        ;; the prompt-ready subscription per Rule 2.
        (require 'decknix-agent-workspace-persist)
        (declare-function decknix--workspace-persist-decision
                          "decknix-agent-workspace-persist"
                          (ws persisted-p pending-set-p))
        (declare-function decknix--workspace-ring-first-message
                          "decknix-agent-workspace-persist"
                          (ring-length ring-ref-fn))

        ;; Batch builders (PR B.82) -- pure transforms from a
        ;; batch-spec to command/tags/workspace, and from launched
        ;; results to summary rows.  Bulk owns quickaction-start
        ;; invocation and *Batch Launch* buffer rendering.
        (require 'decknix-agent-batch-build)
        (declare-function decknix--batch-build-command
                          "decknix-agent-batch-build" (grouped items))
        (declare-function decknix--batch-build-tags
                          "decknix-agent-batch-build" (items parser-fn))
        (declare-function decknix--batch-resolve-workspace
                          "decknix-agent-batch-build"
                          (spec items default-ws parser-fn detector-fn))
        (declare-function decknix--batch-summary-rows
                          "decknix-agent-batch-build" (results))

        ;; Post-create policy (PR B.83) -- pure flush-mode resolver
        ;; + buffer-name formatter for `decknix--agent-session-new-post-create'.
        (require 'decknix-agent-post-create)
        (declare-function decknix--post-create-flush-mode
                          "decknix-agent-post-create"
                          (conv-key tags workspace))
        (declare-function decknix--post-create-buffer-name
                          "decknix-agent-post-create" (name))

        ;; Fork context hand-off -- pure message builders for
        ;; `decknix-agent-session-fork'.  Source-data-path locates the
        ;; source transcript; handoff-message primes the forked session's
        ;; first user message with the source provenance.
        (require 'decknix-agent-fork)
        (declare-function decknix--agent-fork-source-data-path
                          "decknix-agent-fork"
                          (sessions-dir extension session-id))
        (declare-function decknix--agent-fork-handoff-message
                          "decknix-agent-fork"
                          (provider-label session-id data-path tags))

        ;; Resume continuation primer -- pure builder for the first
        ;; user message auto-sent when resuming a provider whose ACP
        ;; bridge does not restore prior context into the model
        ;; (Claude, Pi).  Bulk owns the prompt-ready one-shot + submit.
        (require 'decknix-agent-resume-primer)
        (declare-function decknix--agent-resume-primer-message
                          "decknix-agent-resume-primer"
                          (provider-label session-id data-path tags
                                          last-user-message))

        ;; Native ACP `session/resume' (#143 follow-up).  When a resume
        ;; targets a provider whose CLI ignores `--resume' in argv
        ;; (Claude, Pi), restore the exact saved session over the wire so
        ;; the model boots with real context instead of the primer.  The
        ;; `:around' advice is a named function so re-`advice-add' across
        ;; `decknix switch' hot-reloads is idempotent (no stacking).
        (require 'decknix-agent-resume-native)
        (declare-function decknix--agent-resume-native-initiate-session
                          "decknix-agent-resume-native" (orig-fn &rest args))
        (defvar decknix--agent-resume-target-sid)
        (defvar decknix--agent-resume-native-done)
        (advice-add 'agent-shell--initiate-session :around
                    #'decknix--agent-resume-native-initiate-session)

        ;; Compact welcome + folded setup sections
        ;; (`decknix-agent-welcome.el').  Two trims to the top of every
        ;; agent-shell buffer, which together were the entire first
        ;; screenful of a resumed session.
        (require 'decknix-agent-welcome)
        (declare-function decknix--agent-welcome-name
                          "decknix-agent-welcome" (agent-config))
        (declare-function decknix--agent-welcome-format
                          "decknix-agent-welcome" (name key sponsor))
        (declare-function decknix--agent-setup-group-args
                          "decknix-agent-welcome" (args))

        ;; 1. Drop the ASCII art. Every provider's `:welcome-function'
        ;;    returns art ++ `shell-maker-welcome-message'; overriding
        ;;    each one with a single named function keeps the greeting
        ;;    (help hint + sponsor button, both upstream's to offer) and
        ;;    names the provider in the sentence instead.  Named, so
        ;;    re-running this across a `decknix switch' hot-reload is
        ;;    idempotent rather than stacking advice.
        (defun decknix--agent-welcome-message (config)
          "Compact replacement for a provider's ASCII-art welcome CONFIG."
          (decknix--agent-welcome-format
           (decknix--agent-welcome-name
            (and (boundp 'agent-shell--state)
                 agent-shell--state
                 (map-elt agent-shell--state :agent-config)))
           (shell-maker--propertize-key-binding "-shell-submit" config)
           (shell-maker-make-button-text
            "sponsoring"
            (lambda ()
              (browse-url "https://github.com/sponsors/xenodium")
              (message "Thank you!")))))
        ;; Applied to whichever provider welcome functions this build of
        ;; agent-shell actually ships -- `fboundp'-gated so a package set
        ;; without, say, `agent-shell-kimi' does not error on load.
        (dolist (fn '(agent-shell-anthropic--claude-code-welcome-message
                      agent-shell-pi--welcome-message
                      agent-shell-google--gemini-welcome-message
                      agent-shell-openai--codex-welcome-message
                      agent-shell-auggie--welcome-message
                      agent-shell-cline--welcome-message
                      agent-shell-codebuddy--welcome-message
                      agent-shell-cursor--welcome-message
                      agent-shell-droid--welcome-message
                      agent-shell-github--welcome-message
                      agent-shell-goose--welcome-message
                      agent-shell-hermes--welcome-message
                      agent-shell-kimi--welcome-message
                      agent-shell-kiro--welcome-message
                      agent-shell-mistral--welcome-message
                      agent-shell-omp--welcome-message
                      agent-shell-opencode--welcome-message
                      agent-shell-qwen--welcome-message
                      agent-shell-xai--welcome-message))
          (when (fboundp fn)
            (advice-add fn :override #'decknix--agent-welcome-message)))

        ;; 2. Fold the setup sections into one collapsed group.  Every
        ;;    bootstrapping fragment goes through this one writer, so a
        ;;    `:filter-args' here reaches all of them; the module decides
        ;;    which block-ids qualify and returns the plist untouched for
        ;;    the rest.
        (defun decknix--agent-bootstrapping-group-args (args)
          "Fold setup-section ARGS under the collapsed `Agent shell setup' group."
          (decknix--agent-setup-group-args args))
        (advice-add 'agent-shell--update-bootstrapping-fragment :filter-args
                    #'decknix--agent-bootstrapping-group-args)

        ;; 3. No input affordance until the agent can accept input.
        ;;    Upstream shows the prompt at shell creation so there is
        ;;    always somewhere to type; under chat-mode that renders as
        ;;    the ` Me ' badge and `❯' marker, which is exactly the
        ;;    signal read as "ready" -- while the session is still
        ;;    handshaking, resuming and setting its mode.  Blank the
        ;;    label after each relabel until `init-finished', then
        ;;    relabel once to bring it back.
        (declare-function decknix--agent-chat-blank-prompt-labels
                          "decknix-agent-welcome")
        ;; Agents-tab isolation: keep decknix per-session buffers on the
        ;; Agents tab.  `agent-shell-workspace--redirect-display' sits in
        ;; `display-buffer-alist', which is consulted BEFORE any action a
        ;; caller passes -- so this classification is the only lever.  See
        ;; `decknix-agent-tab-resident-regexps'.
        (declare-function decknix--agent-tab-resident-advice
                          "decknix-agent-welcome" (orig buffer))
        (with-eval-after-load 'agent-shell-workspace
          (advice-add 'agent-shell-workspace--agent-buffer-p :around
                      #'decknix--agent-tab-resident-advice))
        ;; Never let a relabel EMPTY a ` Me ' badge that is already there.
        ;; `agent-shell-chat--label-prompts' writes `before-string' "" for a
        ;; run it judges blank, and on a RESUMED session the replayed text
        ;; does not reproduce the structure its parser expects -- so restored
        ;; turns lost their badge.  Caught on `overlay-put' during a real
        ;; resume with init-finished=t, which rules out our own bootstrap
        ;; suppression.  One-directional: a label may be set or changed,
        ;; never emptied.
        (declare-function decknix--agent-chat-upsert-advice
                          "decknix-agent-welcome"
                          (orig category anchor-beg anchor-end beg end props))
        (with-eval-after-load 'agent-shell-chat-mode
          (advice-add 'agent-shell-chat--upsert-overlay :around
                      #'decknix--agent-chat-upsert-advice))
        ;; Space whole-buffer relabels by their own cost; see
        ;; `decknix--agent-chat-relabel-pace-advice'.
        (declare-function decknix--agent-chat-relabel-pace-advice
                          "decknix-agent-welcome" (orig buffer))
        (with-eval-after-load 'agent-shell-chat-mode
          (advice-add 'agent-shell-chat--relabel-buffer :around
                      #'decknix--agent-chat-relabel-pace-advice))
        (defvar decknix--agent-shell-init-finished)
        (defun decknix--agent-chat-suppress-early-prompt (&rest _)
          "Blank the prompt label while this shell is still initializing."
          (when (and (derived-mode-p 'agent-shell-mode)
                     (not decknix--agent-shell-init-finished))
            (decknix--agent-chat-blank-prompt-labels)))
        (with-eval-after-load 'agent-shell-chat-mode
          (advice-add 'agent-shell-chat--label-prompts :after
                      #'decknix--agent-chat-suppress-early-prompt))

        ;; Harvest the branch -> PR association on every WIP poll.
        ;;
        ;; This has to happen while the PR is still OPEN, because that is
        ;; the only time the feed mentions it: a merge is indistinguishable
        ;; from a disappearance.  Harvesting on each refresh is what lets a
        ;; merged worktree keep its number and its URL afterwards.
        (require 'decknix-hub-pr-memory)
        (require 'decknix-hub-wt-stale)
        (with-eval-after-load 'decknix-agent-shell-hub
          (decknix--hub-pr-memory-restore)
          (advice-add 'decknix--hub-refresh-wip :after
                      (lambda (&rest _)
                        (when (and (boundp 'decknix--hub-wip) decknix--hub-wip)
                          (decknix--hub-pr-memory-remember decknix--hub-wip)))))
        (add-hook 'kill-emacs-hook #'decknix--hub-pr-memory-save)

        ;; Sample prompt state ACROSS a resume, not once after it.
        ;;
        ;; On 01a0b2e2 a probe minutes after the sighting found the label
        ;; present, marked, `init-finished' t and `point-max' on screen at
        ;; (0 154).  So the fault is transient and a single snapshot cannot
        ;; name it: "the lazy relabel had not landed yet" and "the window
        ;; was scrolled wrong" produce identical after-the-fact state and
        ;; differ only in the sequence.
        ;;
        ;; The late samples matter most.  The relabel is deliberately lazy
        ;; (`agent-shell-chat--schedule-relabel'), so a resume can leave a
        ;; correct buffer with an unlabelled prompt for a while, and that
        ;; window is exactly when the user looks.
        (require 'decknix-agent-prompt-probe)
        (with-eval-after-load 'decknix-agent-resume-native
          (advice-add 'decknix--agent-resume-focus-prompt-on-init :after
                      #'decknix--agent-prompt-probe-resume)
          (advice-add 'decknix--agent-resume-ensure-live-prompt :after
                      #'decknix--agent-prompt-probe-resume))

        (defun decknix--agent-chat-note-init-finished (&rest args)
          "Flip this shell to ready on `init-finished' and restore its label."
          (when (and (derived-mode-p 'agent-shell-mode)
                     (eq (plist-get args :event) 'init-finished)
                     (not decknix--agent-shell-init-finished))
            (setq-local decknix--agent-shell-init-finished t)
            (when (and (bound-and-true-p agent-shell-chat-mode)
                       (fboundp 'agent-shell-chat--relabel))
              (agent-shell-chat--relabel))))
        (advice-add 'agent-shell--emit-event :after
                    #'decknix--agent-chat-note-init-finished)

        ;; Backfill for hot-reload.  A `decknix switch' evaluates this
        ;; heredoc into a RUNNING daemon whose shells finished
        ;; initializing long ago and will never emit `init-finished'
        ;; again.  Their flag would stay nil, so the suppression advice
        ;; would strip the label off every already-ready session at the
        ;; next relabel -- turning a fix for new sessions into a
        ;; regression for existing ones.  An established ACP session id
        ;; is the evidence that initialization already happened.
        (dolist (buf (buffer-list))
          (with-current-buffer buf
            (when (and (derived-mode-p 'agent-shell-mode)
                       (map-nested-elt agent-shell--state '(:session :id)))
              (setq-local decknix--agent-shell-init-finished t))))

        ;; Turn-end signal sensing.  agent-shell renders plan entries, the
        ;; ACP stopReason and the agent's closing message, then throws all
        ;; three away -- so a session that ENDED ON A QUESTION reported
        ;; plain `ready' and looked identical to one with nothing left to
        ;; say.  These three seams capture that evidence and feed the
        ;; long-unfed `:attention' / `:done' signals in
        ;; `decknix-session-state', plus the derived `asking' status.
        ;; Named functions
        ;; keep every `advice-add' idempotent across `decknix switch'
        ;; hot-reloads.
        (require 'decknix-agent-turn-signals)
        (declare-function decknix--agent-turn-observe-notification
                          "decknix-agent-turn-signals" (&rest args))
        (declare-function decknix--agent-turn-observe-event
                          "decknix-agent-turn-signals" (&rest args))
        (declare-function decknix--agent-turn-status-advice
                          "decknix-agent-turn-signals" (orig-fn buffer))
        ;; Streams: accumulate the closing message + latest plan.  Runs on
        ;; EVERY chunk, so the observer does nothing but a bounded string
        ;; append (see `decknix-agent-turn-signals-tail-chars').
        (advice-add 'agent-shell--on-notification :before
                    #'decknix--agent-turn-observe-notification)
        ;; Turn end: settle the stop reason and the question flag.
        (advice-add 'agent-shell--emit-event :before
                    #'decknix--agent-turn-observe-event)
        ;; Display: refine `ready'/`finished' to `asking'.  Composes with
        ;; the heartbeat-watch backstop below, which runs inside it (depth
        ;; 50) so a stale `working' is downgraded before this refines it.
        (with-eval-after-load 'agent-shell-workspace
          (advice-add 'agent-shell-workspace--buffer-status :around
                      #'decknix--agent-turn-status-advice))

        ;; Stuck-heartbeat watchdog: reclaim a busy spinner whose prompt
        ;; request never responded (dead/orphaned bridge) so it stops
        ;; animating the header a few times a second forever.  Arm the
        ;; slow watchdog timer here (idempotent across hot-reloads).
        (require 'decknix-agent-heartbeat-watch)
        (declare-function decknix--agent-hb-watch-start
                          "decknix-agent-heartbeat-watch")
        (declare-function decknix--agent-normalize-turn-end
                          "decknix-agent-heartbeat-watch" (&rest args))
        (decknix--agent-hb-watch-start)
        ;; Fix the stuck-`working' status after a failure-path Claude turn end
        ;; (agent-shell's on-FAILURE stops the heartbeat without clearing
        ;; :tool-calls / busy, unlike on-SUCCESS).  Normalise the terminal state
        ;; on every turn end so status reliably leaves `working'.  Named fn keeps
        ;; the advice idempotent across `decknix switch' hot-reloads.
        (with-eval-after-load 'agent-shell-heartbeat
          (advice-add 'agent-shell-heartbeat-stop :after
                      #'decknix--agent-normalize-turn-end))
        ;; Backstop for the same symptom.  Clearing residue at turn end (above)
        ;; is the primary fix, but `agent-shell-workspace--buffer-status'
        ;; decides "working" from a non-empty `:tool-calls' list BEFORE it
        ;; consults the busy flag -- so ANY residue arriving by another path
        ;; strands the session on "working" again.  This downgrades a "working"
        ;; report to "ready" only when the shell is neither busy nor running a
        ;; heartbeat, i.e. two independent signals agree the turn is over.
        ;; "waiting" (pending permission request) is never rewritten: that is a
        ;; real state the user has to act on.
        (declare-function decknix--agent-buffer-status-harden
                          "decknix-agent-heartbeat-watch" (orig buffer &rest args))
        ;; Depth 50: innermost, so it corrects agent-shell's own answer
        ;; and every refinement above reads the corrected one.  Added after
        ;; the turn-signal advice it used to wrap that advice instead, and
        ;; turned the `asking' and broker `working' it produced into
        ;; `ready'.  A review that reached its gate after a background
        ;; task woke it carries tool-call residue, so it sat `In progress'
        ;; on the Review Board until the next prompt.
        (with-eval-after-load 'agent-shell-workspace
          (advice-add 'agent-shell-workspace--buffer-status :around
                      #'decknix--agent-buffer-status-harden '((depth . 50))))

        ;; Transient network-failure sensing + bulk retry (#162).  A turn
        ;; killed by a dropped link ends having printed one line ("API
        ;; Error: Unable to connect to API (ECONNRESET)") and then SETTLES,
        ;; so the status chain above reports a cheerful `ready' and the
        ;; session sits in the sidebar looking exactly like one that
        ;; finished its work.  Observed cost: a dozen turns of typing
        ;; `continue' into a dead link, and several OTHER sessions that had
        ;; died the same way hours earlier and were simply sitting there.
        (require 'decknix-agent-net-error)
        (declare-function decknix--agent-net-error-observe-event
                          "decknix-agent-net-error" (&rest args))
        (declare-function decknix--agent-net-error-status-advice
                          "decknix-agent-net-error" (orig-fn buffer &rest args))
        ;; Sensing seam: only the events that BRACKET a turn
        ;; (`turn-complete', the failed prompt's `error', `input-submitted'),
        ;; so unlike a chunk accumulator this costs nothing while output
        ;; streams.
        (advice-add 'agent-shell--emit-event :before
                    #'decknix--agent-net-error-observe-event)
        ;; Display: added LAST on purpose.  `advice-add :around' wraps
        ;; outermost, so this sees the status already refined to `asking'
        ;; and already hardened out of a stale `working', and has the final
        ;; say -- a session dead on the link must not report as merely idle
        ;; or merely asking.  `waiting'/`killed' pass through untouched.
        (with-eval-after-load 'agent-shell-workspace
          (advice-add 'agent-shell-workspace--buffer-status :around
                      #'decknix--agent-net-error-status-advice))

        ;; Auto-resume after network loss: a `netfail' session is
        ;; re-prompted once the API host answers again, unless the user has
        ;; typed, it is asking, or it moved on by itself.  Nothing runs while
        ;; no session waits; the startup sweep picks up sessions the broker
        ;; reattached.  `decknix-agent-net-resume-enabled' (sidebar toggles
        ;; `Z') turns it off.
        (require 'decknix-agent-net-resume)
        (declare-function decknix-agent-net-resume-start
                          "decknix-agent-net-resume" ())
        (decknix-agent-net-resume-start)

        ;; Quick-capture: `C-c A C' -> jot a feature/bug/investigation into a
        ;; GitHub issue/comment or taskwarrior, async, even while an agent is
        ;; busy.  Tool-agnostic; the key binding is added below with the rest
        ;; of the agent prefix map.
        (require 'decknix-capture)
        (declare-function decknix-capture "decknix-capture" (&optional with-body))

        ;; Session demo recording (#158): M-x decknix-record-start /
        ;; -toggle / -stop.  GUI (screencapture) + terminal (asciinema)
        ;; backends; capture target = window / frame / display.
        (require 'decknix-record)

        ;; Named window-layout groups (#169).  Bindings are added in the
        ;; C-c s session-prefix block below (which owns that map); here we
        ;; just load the module and restore persisted groups on startup.
        (require 'decknix-layout-groups)
        (declare-function decknix-layout-groups-restore "decknix-layout-groups")
        (add-hook 'emacs-startup-hook #'decknix-layout-groups-restore)

        ;; Whole-layout persistence across daemon restarts: every GUI
        ;; frame, its tabs and their windows, saved from `kill-emacs-hook'
        ;; (SIGTERM from `launchctl kickstart -k' runs it), before the last
        ;; frame is closed, and every 5 minutes; offered back once on the
        ;; first GUI client frame.  C-c D w saves, C-c D W restores (bound
        ;; in deckmacs.nix, which owns that prefix).
        (require 'decknix-layout-persist)
        (declare-function decknix-layout-persist-enable "decknix-layout-persist")
        (decknix-layout-persist-enable)

        ;; `C-c l': one prefix for every layout command, the named groups
        ;; (also on `C-c s l'/`L'/`C-l' and `C-c A l'/`L') and the saved
        ;; whole layout (also on `C-c D w'/`W').  Global, so in an eglot
        ;; buffer it merges with eglot's own `C-c l' keys (r a f F d i t h
        ;; k in lsp.nix); keep these letters clear of those.
        (defvar decknix-layout-prefix-map
          (let ((map (make-sparse-keymap)))
            (define-key map (kbd "l") #'decknix-layout-group-switch)
            (define-key map (kbd "s") #'decknix-layout-group-save)
            (define-key map (kbd "x") #'decknix-layout-group-delete)
            (define-key map (kbd "w") #'decknix-layout-save)
            (define-key map (kbd "W") #'decknix-layout-restore)
            map)
          "Keymap for layout groups and the saved layout, on `C-c l'.")
        (global-set-key (kbd "C-c l") decknix-layout-prefix-map)
        (with-eval-after-load 'which-key
          (which-key-add-key-based-replacements
            "C-c l"   "layout"
            "C-c l l" "switch group"
            "C-c l s" "save group"
            "C-c l x" "delete group"
            "C-c l w" "save windows"
            "C-c l W" "restore windows"))

        ;; DB connect: `M-x decknix-db' -> magit-style transient to reach a
        ;; managed database over its jumpbox tunnel, least-privilege first.
        ;; Services come from `decknix-db-services' (set by the ExampleCloud
        ;; config); the package ships empty.
        (require 'decknix-db)
        (declare-function decknix-db "decknix-db")

        ;; Coordination boards (`C-c s H').  Nothing starts at load: a
        ;; board's tick is armed when one is opened and stops itself when
        ;; the last board buffer goes.
        (require 'decknix-board)
        ;; Sidebar `F': narrow the sidebar to one board.  Loading it only
        ;; registers the attention jump's focus filter; nothing runs.
        (require 'decknix-board-focus)

        ;; Always-on hitch profiler (default-on, `decknix-perf-hitch-toggle'
        ;; to disable at runtime).  Surfaces slow timers/commands so we can
        ;; keep optimising as the config grows.  `M-x decknix-perf-hitch-report'
        ;; tallies the worst offenders.
        (require 'decknix-perf-hitch)
        (declare-function decknix-perf-hitch-start "decknix-perf-hitch")
        (defvar decknix-perf-hitch-enable)
        (when decknix-perf-hitch-enable
          (decknix-perf-hitch-start))

        ;; Auto-file recurring hitch outliers into taskwarrior on a slow
        ;; timer -- the profiler feeds a live perf task list.
        (require 'decknix-perf-hitch-autofile)
        (declare-function decknix-perf-hitch-autofile-start
                          "decknix-perf-hitch-autofile")
        (defvar decknix-perf-hitch-autofile-enable)
        (when (and decknix-perf-hitch-enable decknix-perf-hitch-autofile-enable)
          (decknix-perf-hitch-autofile-start))

        ;; Sub-agent liveness state (#144) -- pure ladder consumed by
        ;; the sidebar sub-agent row renderer (workspace-bulk) to
        ;; colourise running / active / done sub-agents.
        (require 'decknix-agent-subagent-state)
        (require 'decknix-winner-safe)
        (decknix-winner-safe-enable)
        (require 'decknix-window-balance)
        (global-set-key (kbd "C-x +") #'decknix-balance-main-windows)
        (declare-function decknix--agent-subagent-state
                          "decknix-agent-subagent-state"
                          (subagent now &optional parent-live-p))
        (declare-function decknix--agent-subagent-attention
                          "decknix-agent-subagent-state" (state))

        ;; Per-conversation resource aggregation (#145) -- pure tree
        ;; builder consumed by the `C-c s a' resourcing view.
        (require 'decknix-agent-resourcing)
        (declare-function decknix--agent-resource-subagents
                          "decknix-agent-resourcing"
                          (subagents now &optional parent-live-p))
        (declare-function decknix--agent-resource-prs
                          "decknix-agent-resourcing" (linked-prs hub-items))
        (declare-function decknix--agent-resource-repos
                          "decknix-agent-resourcing" (linked-repos))
        (declare-function decknix--agent-resource-tree
                          "decknix-agent-resourcing" (categories))
        ;; Resourcing view (#145) -- the `C-c s a' command + `*Agent
        ;; Resources*' buffer.  Reads live buffer-locals / hub globals,
        ;; so it lives outside the pure aggregator.
        (require 'decknix-agent-resourcing-ui)
        (declare-function decknix-agent-resourcing
                          "decknix-agent-resourcing-ui")

        ;; rg search command builders (PR B.84) -- pure shell-command
        ;; builders for the fast / thorough session-grep pipelines,
        ;; plus a NUL-delimited paths -> hash-table helper.  Bulk
        ;; owns make-process + accept-process-output per Rule 2.
        (require 'decknix-agent-rg-search-command)
        (declare-function decknix--rg-fast-command
                          "decknix-agent-rg-search-command"
                          (rg term sessions-dir))
        (declare-function decknix--rg-thorough-command
                          "decknix-agent-rg-search-command"
                          (rg term sessions-dir jq-filter))
        (declare-function decknix--rg-paths-to-id-set
                          "decknix-agent-rg-search-command" (paths))

        ;; Tag-store mutators (PR B.70) -- the three writers that
        ;; persist conversation tags + workspace + session-id
        ;; chains under the v2 store.  The flush hook is wired to
        ;; `comint-input-filter-functions' from
        ;; `decknix--agent-auto-persist-workspace' (in main-bulk)
        ;; per Rule 2.
        (require 'decknix-agent-tags-mutate)
        (declare-function decknix--agent-store-metadata-by-conv-key
                          "decknix-agent-tags-mutate"
                          (conv-key tags workspace))
        (declare-function decknix--agent-register-session-id
                          "decknix-agent-tags-mutate"
                          (conv-key session-id))
        (declare-function decknix--agent-flush-pending-metadata
                          "decknix-agent-tags-mutate" (input))

        ;; Batch-editor parser (PR B.71) -- pure scan-current-buffer
        ;; -> alist-spec-list translator.  The interactive launcher
        ;; (`decknix--batch-launch'), summary buffer renderer and
        ;; `decknix-agent-batch-process' entry point stay in main-
        ;; bulk per Rule 2.
        (require 'decknix-agent-batch-parse)
        (declare-function decknix--batch-parse-buffer
                          "decknix-agent-batch-parse")

        ;; Prompt-search cache (PR B.72) -- TTL + sync/async
        ;; refresh + ring-merge for the consult-based prompt
        ;; history search.  Owns the cache, cache-time, ttl and
        ;; refresh-proc defvars; the interactive
        ;; `decknix-agent-compose-search-history' stays in main-
        ;; bulk per Rule 2.
        (require 'decknix-agent-prompt-search-cache)
        (declare-function decknix--prompt-search-refresh-sync
                          "decknix-agent-prompt-search-cache")
        (declare-function decknix--prompt-search-refresh-async
                          "decknix-agent-prompt-search-cache")
        (declare-function decknix--prompt-search-get
                          "decknix-agent-prompt-search-cache")
        (defvar decknix--prompt-search-cache)
        (defvar decknix--prompt-search-cache-time)
        (defvar decknix--prompt-search-cache-ttl)
        (defvar decknix--prompt-search-refresh-proc)

        ;; Workspace + branch detection (PR B.45) -- pure helpers
        ;; consumed by session-creation / PR-quick-action flows.
        ;; Owns the user-tunable `decknix-agent-workspace-roots'
        ;; defvar that seeds the third tier of the PR lookup
        ;; heuristic.
        (require 'decknix-agent-workspace-detect)
        (declare-function decknix--agent-detect-workspace
                          "decknix-agent-workspace-detect")
        (declare-function decknix--agent-pr-detect-workspace
                          "decknix-agent-workspace-detect" (owner repo))
        (declare-function decknix--agent-detect-branch
                          "decknix-agent-workspace-detect" (dir))
        (defvar decknix-agent-workspace-roots)

        ;; GitHub org -> workspace map and on-demand clone: a PR in a
        ;; repository never checked out is cloned into its org's workspace
        ;; instead of being skipped.  Value from `decknix.workspaces'.
        (require 'decknix-review-clone)
        ${optionalString (workspacesElisp != "") ''
        (setq decknix-workspaces '${workspacesElisp})
        ''}
        ;; Custom auggie command discovery (PR B.46) -- pure
        ;; filesystem scanners + a user-tunable dirs defvar.
        ;; Consumed by the `decknix-agent-command-{run,new,edit}'
        ;; commands and the inline annotation lookup in the
        ;; session-grep code path.
        (require 'decknix-agent-command-discover)
        (declare-function decknix--agent-command-files
                          "decknix-agent-command-discover")
        (declare-function decknix--agent-command-description
                          "decknix-agent-command-discover" (file))
        (defvar decknix--agent-command-dirs)

        ;; Session-id + conv-key accessors (PR B.48) -- the
        ;; current-session-id read plus the two require helpers
        ;; that gate every interactive command operating on the
        ;; current session.
        (require 'decknix-agent-session-id)
        (declare-function decknix--agent-current-session-id
                          "decknix-agent-session-id")
        (declare-function decknix--agent-require-session-id
                          "decknix-agent-session-id")
        (declare-function decknix--agent-require-conv-key
                          "decknix-agent-session-id")

        ;; Clipboard URL DWIM (PR B.49) -- kill-ring + pbpaste
        ;; reader used as the `read-string' default in the
        ;; PR-quick-action and review prompts.
        (require 'decknix-agent-clipboard)
        (declare-function decknix--agent-clipboard-url
                          "decknix-agent-clipboard")

        (require 'decknix-agent-vcs)
        (declare-function decknix--vcs-kind "decknix-agent-vcs")
        (declare-function decknix--git-remote-url "decknix-agent-vcs")
        (declare-function decknix--detect-default-branch "decknix-agent-vcs")
        (require 'decknix-agent-review-format)
        (declare-function decknix--agent-review-quote "decknix-agent-review-format")
        (declare-function decknix--agent-review-format-exchanges "decknix-agent-review-format")
        (declare-function decknix--agent-review-strip-meta "decknix-agent-review-format")
        ;; Pure preamble renderer (PR B.59) -- carved from main-bulk
        ;; with a refactored data-only signature so the call site
        ;; below extracts buffer-local workspace + collaborators
        ;; before invoking it.
        (declare-function decknix--agent-review-render-preamble
                          "decknix-agent-review-format"
                          (session-name workspace collaborators))

        ;; Review @mention author + collaborators store (PR B.47)
        ;; -- persistence + identity for the inline review buffer.
        ;; Owns the three user-tunable defvars consumed by the
        ;; heredoc yasnippet bodies and `-add-collaborator'.
        (require 'decknix-agent-review-collaborators)
        (declare-function decknix--agent-review-author
                          "decknix-agent-review-collaborators")
        (declare-function decknix--agent-review-load-collaborators
                          "decknix-agent-review-collaborators")
        (declare-function decknix--agent-review-save-collaborators
                          "decknix-agent-review-collaborators")
        (defvar decknix-agent-review-author)
        (defvar decknix-agent-review-collaborators)
        (defvar decknix-agent-review-collaborators-file)

        ;; Follow-up id generator + describe formatter (PR B.60) --
        ;; carved from main-bulk.  Co-resident with `-review-format'
        ;; / `-review-collaborators' under `agent-shell/review'.
        (require 'decknix-agent-review-followup-format)
        (declare-function decknix--agent-review-followup-id
                          "decknix-agent-review-followup-format")
        (declare-function decknix--agent-review-followup-describe
                          "decknix-agent-review-followup-format" (entry))

        ;; Review-buffer exchange capture (PR B.73) -- carved
        ;; from main-bulk.  Pure delegator that resolves a session
        ;; id from SOURCE-BUFFER and forwards (sid, n) to the
        ;; carved history extractor.  The interactive
        ;; `decknix-agent-review' entry point stays in main-bulk
        ;; per Rule 2.
        (require 'decknix-agent-review-capture)
        (declare-function decknix--agent-review-capture-exchange
                          "decknix-agent-review-capture"
                          (source-buffer n))

        ;; Follow-up stash JSON persistence (PR B.61) -- carved
        ;; from main-bulk.  Owns the user-tunable
        ;; `decknix-agent-review-followups-file' defvar and the
        ;; read / write / set-status / delete quartet.  The
        ;; interactive review-mode commands (`-flag-followup',
        ;; `-list-followups') stay in main-bulk and call into
        ;; this module by symbol.
        (require 'decknix-agent-review-followup-io)
        (declare-function decknix--agent-review-followups-read
                          "decknix-agent-review-followup-io")
        (declare-function decknix--agent-review-followups-write
                          "decknix-agent-review-followup-io" (items))
        (declare-function decknix--agent-review-followup-set-status
                          "decknix-agent-review-followup-io" (entry status))
        (declare-function decknix--agent-review-followup-delete
                          "decknix-agent-review-followup-io" (entry))
        (defvar decknix-agent-review-followups-file)

        ;; Review submit/route helpers (PR B.62) -- carved from
        ;; main-bulk.  Owns the `-jira-drafts-dir' defvar and the
        ;; five route helpers (content-for-route + four submit
        ;; destinations).  The interactive entry point
        ;; `decknix-agent-review-submit' (bound to `C-c C-c' in
        ;; review-mode) stays in main-bulk and dispatches into
        ;; this module by symbol.
        (require 'decknix-agent-review-submit)
        ;; Re-review routing (live > saved > fresh) + the prompt sent
        ;; into a reused session.  Required eagerly so the hub row
        ;; painter's `fboundp' guard on
        ;; `decknix-agent-re-review-item-p' resolves on the first
        ;; sidebar render rather than only after a lazy load.
        (require 'decknix-agent-re-review)
        (declare-function decknix--agent-review-content-for-route
                          "decknix-agent-review-submit" (route))
        (declare-function decknix--agent-review-submit-to-agent
                          "decknix-agent-review-submit" (content))
        (declare-function decknix--agent-review-submit-pr
                          "decknix-agent-review-submit" (content))
        (declare-function decknix--agent-review-submit-jira
                          "decknix-agent-review-submit" (content))
        (declare-function decknix--agent-review-submit-file
                          "decknix-agent-review-submit" (content))
        (defvar decknix-agent-review-jira-drafts-dir)

        ;; Use claude-code as the default agent (skip agent selection prompt
        ;; on C-u C-c A n QUICK path).  Regular C-c A n still prompts when
        ;; multiple providers are registered.  Auggie remains available and
        ;; is still shown in the provider picker.
        (setq agent-shell-preferred-agent-config 'claude-code)

        ;; Session strategy: always start new (no built-in session prompt).
        ;; All session management (new/resume/switch) goes through our
        ;; custom picker at C-c A s instead.
        (setq agent-shell-session-strategy 'new)

        ;; Show model and mode in the mode-line (bottom bar) instead of
        ;; the graphical header, so it's always visible
        (setq agent-shell-header-style 'text)

        ;; Show session ID in header and session selection prompt
        (setq agent-shell-show-session-id t)

        ;; Resolve each shell's CWD at most once per directory.
        ;;
        ;; `agent-shell-cwd-function' is consulted BEFORE upstream's own
        ;; projectile / project.el probes, so installing our cached
        ;; resolver removes the `project-current' walk that otherwise runs
        ;; once per tool-call label during streaming.  The resolver keeps
        ;; upstream's precedence, so only the timing changes, not the
        ;; answer.  Call `decknix-agent-cwd-cache-clear' after creating a
        ;; worktree or `git init' in a directory agents already resolved.
        (require 'decknix-agent-cwd-cache)
        (setq agent-shell-cwd-function #'decknix-agent-cwd-resolve)

        ;; Keep-awake probing off unless the library can actually exist.
        ;;
        ;; `agent-shell-inhibit-system-sleep' drives a probe for the
        ;; `system-sleep' library, which ships with Emacs 31.1+.  On an
        ;; older Emacs the feature can never load, and agent-shell before
        ;; v0.67.1 retried `(require 'system-sleep nil t)' on EVERY emitted
        ;; event -- and a failed `require' is not cached, so each attempt
        ;; re-walked the whole `load-path'.  Measured here at ~344ms per
        ;; call against our 322-entry load-path, run once per streamed ACP
        ;; notification: enough to wedge the main thread outright
        ;; ("Server not responding" from emacsclient).
        ;;
        ;; The pinned agent-shell (0.74.2) fixes the retry -- it attempts
        ;; the load once and gates it behind this very defcustom -- so this
        ;; is belt-and-braces: on an Emacs that cannot supply the library,
        ;; skip even the single attempt, and make the reason explicit so a
        ;; future version bump cannot quietly reintroduce the probe.
        ;; Re-enable by simply removing this form once on Emacs 31.1+.
        (when (version< emacs-version "31.1")
          (setq agent-shell-inhibit-system-sleep nil))

        ;; Swap the :welcome-function in the agent config to use our
        ;; enhanced version.  We advise make-agent-config because the
        ;; welcome function is stored as a direct function reference
        ;; in the config alist (not called by symbol), so symbol-level
        ;; advice on agent-shell-auggie--welcome-message has no effect.
        (advice-add 'agent-shell-auggie-make-agent-config
                    :filter-return
                    (lambda (config)
                      (let ((cell (assq :welcome-function config)))
                        (when cell
                          (setcdr cell #'decknix--agent-welcome-message)))
                      config))

        ;; == Help prefix map: C-c ? → sub-keys ==
        (define-prefix-command 'decknix-agent-help-map)

        ;; == Named prefix map: C-c A → "Agent" ==
        ;; Gives which-key / minibuffer a descriptive label instead of "+prefix"
        (define-prefix-command 'decknix-agent-prefix-map)
        (global-set-key (kbd "C-c A") 'decknix-agent-prefix-map)
        ;; Register all C-c A sub-key descriptions with which-key.
        ;; Single consolidated block so which-key can display the full menu.
        (with-eval-after-load 'which-key
          (which-key-add-key-based-replacements
            "C-c A"   "Agent"
            "C-c A ?" "Help"
            "C-c A a" "start/switch"
            "C-c A b" "buffer switch"
            "C-c A n" "new session"
            "C-c A f" "fork session (same ws+tags)"
            "C-c A s" "session picker (C-s=bulk-send)"
            "C-c A g" "grep sessions"
            "C-c A h" "history"
            "C-c A e" "compose"
            "C-c A T" "Tags (global)"
            "C-c A c" "Commands"
            "C-c A c r" "review PR"
            "C-c A c B" "batch process"
            "C-c A c l" "link PR"
            "C-c A c L" "link repo+branch"
            "C-c A c u" "unlink PR / repo"
            "C-c A c c" "run command"
            "C-c A c n" "new command"
            "C-c A c e" "edit command"
            "C-c A t" "Templates"
            "C-c A i" "Context"
            "C-c A S" "MCP servers"
            "C-c A m" "manager"
            "C-c A w" "workspace"
            "C-c A j" "next session needing you"
            "C-c A o" "sidebar focus"
            "C-c A O" "sidebar toggle (this tab)"
            "C-c A q" "quit session"
            "C-c A x" "arm auto-close"
            "C-c A R" "rename session"
            "C-c A r" "recent sessions"
            "C-c A P" "Progress (conv-key)"
            "C-c A p" "priority view"
            "C-c A v" "review last exchange"
            "C-c A l" "layout: switch group"
            "C-c A L" "layout: save group"))

        ;; Global keybindings under C-c A prefix
        ;; Only actions that make sense from OUTSIDE an agent-shell buffer.
        ;; Buffer-local bindings (C-c ...) handle in-buffer actions — no duplicates.

        ;; Toggle the agent sidebar's visibility on the CURRENT tab without
        ;; reflowing the tab's main window layout (the sidebar is a side
        ;; window).  Unlike `window-toggle-side-windows' (C-x w s), which only
        ;; toggles side windows that already exist on the current tab (and
        ;; errors "no side window state" on a plain single-window tab), this
        ;; opens the sidebar on the current tab when absent and hides it when
        ;; present — so it works from any tab.
        (defun decknix-sidebar-visibility-toggle ()
          "Toggle the agent sidebar's visibility on the current tab."
          (interactive)
          (let ((win (get-buffer-window agent-shell-workspace-sidebar-buffer-name)))
            (if (and win (window-live-p win))
                (delete-window win)
              (agent-shell-workspace-sidebar-open))))

        (define-key decknix-agent-prefix-map (kbd "a") 'agent-shell)                      ; Start/switch to agent
        (define-key decknix-agent-prefix-map (kbd "n") 'decknix-agent-session-new)          ; New session (guided)
        (define-key decknix-agent-prefix-map (kbd "f") 'decknix-agent-session-fork)         ; Fork session (inherit ws+tags)
        (define-key decknix-agent-prefix-map (kbd "o") 'decknix-focus-sidebar)               ; Jump to the sidebar window
        ;; Not with the optional upstream tracker further down, so it works
        ;; whether or not that is enabled.
        (define-key decknix-agent-prefix-map (kbd "j") #'decknix-attention-jump)            ; Next session needing you
        (define-key decknix-agent-prefix-map (kbd "O") 'decknix-sidebar-visibility-toggle)   ; Toggle sidebar visibility (this tab)
        (define-key decknix-agent-prefix-map (kbd "q") 'decknix-agent-session-quit)         ; Quit/close session
        (define-key decknix-agent-prefix-map (kbd "?") 'decknix-agent-help-map)           ; Help sub-prefix
        (define-key decknix-agent-help-map (kbd "k") 'decknix-agent-help-keys)            ; Keybindings
        (define-key decknix-agent-help-map (kbd "t") 'decknix-agent-help-tutorial)        ; Tutorial
        (define-key decknix-agent-help-map (kbd "f") 'decknix-agent-help-functions)

        ;; Wire C-c A r globally
        (define-key decknix-agent-prefix-map (kbd "r") 'decknix-agent-session-recent)

        (define-key decknix-agent-prefix-map (kbd "s") 'decknix-agent-session-picker)        ; Session picker
        (define-key decknix-agent-prefix-map (kbd "b") 'decknix-agent-switch-buffer)         ; Buffer switch (live only)
        (define-key decknix-agent-prefix-map (kbd "g") 'decknix-agent-session-grep)          ; Grep all session content
        (define-key decknix-agent-prefix-map (kbd "h") 'decknix-agent-session-history)

        ;; Wire C-c A R globally
        (define-key decknix-agent-prefix-map (kbd "R") 'decknix-agent-session-rename)

        ;; == Session prefix map: C-c s → "Session" (#4) ==
        ;; C-c A is for GLOBAL agent/sidebar/dashboard actions; session-
        ;; scoped commands live under C-c s.  Added ADDITIVELY: each session
        ;; command is still reachable under its historical C-c A key during
        ;; the transition, so no muscle memory breaks.  (The review menu is
        ;; new this session, so it moves outright to `C-c s V' with no C-c A
        ;; duplicate.)  Once C-c s is habitual, the C-c A duplicates can be
        ;; unbound for the clean move.
        (define-prefix-command 'decknix-session-prefix-map)
        (global-set-key (kbd "C-c s") 'decknix-session-prefix-map)
        (dolist (b '(("n" . decknix-agent-session-new)
                     ("f" . decknix-agent-session-fork)
                     ("q" . decknix-agent-session-quit)
                     ("D" . decknix-agent-session-detach)
                     ;; `k' ends it for good: `C-x k' and `D' leave the
                     ;; broker running, and the next start reattaches it.
                     ("k" . decknix-agent-session-discard)
                     ("R" . decknix-agent-session-rename)
                     ("r" . decknix-agent-session-recent)
                     ("s" . decknix-agent-session-picker)
                     ("b" . decknix-agent-switch-buffer)
                     ("g" . decknix-agent-session-grep)
                     ("P" . decknix-plan-review)
                     ("j" . decknix-task-journey)
                     ("h" . decknix-agent-session-history)
                     ("x" . decknix-agent-arm-auto-close)
                     ("e" . decknix-agent-compose)
                     ("v" . decknix-agent-review)
                     ("V" . decknix-agent-review-menu)
                     ("B" . decknix-review-board)
                     ("S" . decknix-session-board)
                     ("F" . decknix-forge-board)
                     ;; `H' for hackathon, the first use; any purpose board.
                     ("H" . decknix-board-open)
                     ;; `K' ends every session whose work is over.  A review
                     ;; fleet leaves these behind: 11 of 24 measured on a
                     ;; live workspace were on PRs that had merged or closed.
                     ("K" . decknix-session-purge-obsolete)
                     ("u" . decknix-agent-session-pr-url)
                     ("w" . decknix-agent-watch-checks)
                     ("W" . decknix-agent-unwatch)))
          (define-key decknix-session-prefix-map (kbd (car b)) (cdr b)))
        ;; Named window-layout groups (#169) on the session prefix.
        (when (fboundp 'decknix-layout-group-switch)
          (define-key decknix-session-prefix-map (kbd "l") 'decknix-layout-group-switch)
          (define-key decknix-session-prefix-map (kbd "L") 'decknix-layout-group-save)
          (define-key decknix-session-prefix-map (kbd "C-l") 'decknix-layout-group-delete)
          (define-key decknix-agent-prefix-map (kbd "l") 'decknix-layout-group-switch)
          (define-key decknix-agent-prefix-map (kbd "L") 'decknix-layout-group-save))
        ;; Network-failure recovery (#162) on the session prefix.  `N' is the
        ;; one you want after the link comes back: it resets every stranded
        ;; session AND re-prompts it.  `C-n' resets without prompting, for
        ;; when you would rather steer them yourself, and `M-n' just reports
        ;; which sessions died and on what.
        (when (fboundp 'decknix-agent-net-error-retry-all)
          (define-key decknix-session-prefix-map (kbd "N") 'decknix-agent-net-error-retry-all)
          (define-key decknix-session-prefix-map (kbd "C-n") 'decknix-agent-net-error-reset-all)
          (define-key decknix-session-prefix-map (kbd "M-n") 'decknix-agent-net-error-list))
        ;; `M-N': stop (or allow again) auto-resume for one session.
        (when (fboundp 'decknix-agent-net-resume-suppress)
          (define-key decknix-session-prefix-map (kbd "M-N") 'decknix-agent-net-resume-suppress))
        ;; Requests ordering: priority (default) vs the historical
        ;; recency feed.  `o' for order.
        ;;
        ;; NOT guarded on `fboundp'.  It was, and the binding silently never
        ;; happened: this runs before `decknix-hub-attention-filter' is
        ;; required, so the command was not yet defined and the guard skipped
        ;; it.  Verified after a switch -- the function existed, `C-c s o' was
        ;; nil.  `define-key' on a symbol is fine before that symbol has a
        ;; function; the guard bought nothing and cost the binding.
        (define-key decknix-session-prefix-map
                    (kbd "o") 'decknix-hub-toggle-requests-sort-mode)
        (with-eval-after-load 'which-key
          (which-key-add-key-based-replacements
            "C-c s"   "Session"
            "C-c s n" "new session"
            "C-c s f" "fork session"
            "C-c s q" "quit session (ends the agent)"
            "C-c s D" "detach session (agent keeps running)"
            "C-c s k" "discard sessions (stop agent, no reattach)"
            "C-c s R" "rename session"
            "C-c s r" "recent sessions"
            "C-c s S" "session board"
            "C-c s s" "session picker"
            "C-c s b" "buffer switch"
            "C-c s g" "grep sessions"
            "C-c s h" "history"
            "C-c s x" "arm auto-close"
            "C-c s e" "compose"
            "C-c s P" "plan review (steps + diagrams)"
            "C-c s j" "task journey (task->PR->deploy)"
            "C-c s v" "review last exchange"
            "C-c s V" "review menu"
            "C-c s B" "review board"
            "C-c s H" "coordination board (M-x decknix-board-new)"
            "C-c s u" "copy this session's PR url (C-u: open)"
            "C-c s l" "layout switch"
            "C-c s L" "layout save"
            "C-c s C-l" "layout delete"
            "C-c s N" "net-fail: reset + retry all"
            "C-c s C-n" "net-fail: reset all"
            "C-c s M-n" "net-fail: list stuck"
            "C-c s o" "requests: priority <-> activity order"))

        ;; Compat: the bumped `agent-shell-workspace--buffer-config' calls
        ;; (map-elt config :buffer-name) over each element of
        ;; `agent-shell-agent-configs', but the core package populates that list
        ;; with config MAKER symbols (nullary fns), not called config values.
        ;; `map-elt' on a symbol throws "No applicable method: map-elt,
        ;; <maker>, :buffer-name", so the sidebar agent-icon lookup errors on
        ;; every live buffer and ALL Live-session rows vanish (the header still
        ;; shows the count).  Normalize makers -> called configs for the
        ;; duration of the lookup only.  Named advice -> idempotent on re-eval.
        (advice-add 'agent-shell-workspace--buffer-config :around
          (lambda (orig buffer)
            (let ((agent-shell-agent-configs
                   (mapcar (lambda (c)
                             (if (functionp c) (ignore-errors (funcall c)) c))
                           agent-shell-agent-configs)))
              (funcall orig buffer)))
          '((name . decknix--buffer-config-normalize-makers)))

        ;; Advise sidebar R to handle saved (non-live) sessions:
        ;; For saved sessions, resume first then rename.
        (advice-add 'agent-shell-workspace-sidebar-rename :around
          (lambda (orig-fn)
            "Handle rename for both live and saved sessions in sidebar."
            (let ((saved (get-text-property
                           (line-beginning-position)
                           'decknix-sidebar-saved-session)))
              (if saved
                  ;; Saved session: prompt for new name, update tags directly
                  (let* ((conv-key (get-text-property
                                     (line-beginning-position)
                                     'decknix-sidebar-saved-conv-key))
                         (current-tags (when conv-key
                                         (decknix--agent-tags-for-conv-key conv-key)))
                         (default (string-join (or current-tags '()) "/"))
                         (new-name (read-string
                                    (format "Rename '%s' to: " default)
                                    default)))
                    (when (string-empty-p (string-trim new-name))
                      (user-error "Name cannot be empty"))
                    (let* ((store (decknix--agent-tags-read))
                           (convs (decknix--agent-tags-conversations store))
                           (entry (gethash conv-key convs))
                           (new-tags (seq-remove
                                      #'string-empty-p
                                      (mapcar #'string-trim
                                              (split-string new-name "[/,]" t)))))
                      (when entry
                        (puthash "tags" new-tags entry)
                        (decknix--agent-tags-write store)
                        (agent-shell-workspace-sidebar-refresh)
                        (message "Renamed saved conversation → %s"
                                 (string-join new-tags "/")))))
                ;; Live session: use upstream rename, then persist to tags
                (funcall orig-fn)
                ;; After upstream rename, sync the new name to tags
                (when-let* ((buf (agent-shell-workspace-sidebar--buffer-at-point))
                            ((buffer-live-p buf)))
                  (with-current-buffer buf
                    (when (derived-mode-p 'agent-shell-mode)
                      (ignore-errors
                        (let* ((conv-key (decknix--agent-require-conv-key))
                               (short (agent-shell-workspace--short-name buf))
                               (new-tags (seq-remove
                                           #'string-empty-p
                                           (mapcar #'string-trim
                                                   (split-string short "[/,]" t))))
                               (store (decknix--agent-tags-read))
                               (convs (decknix--agent-tags-conversations store))
                               (entry (or (gethash conv-key convs)
                                          (let ((h (make-hash-table :test 'equal)))
                                            (puthash "tags" nil h)
                                            (puthash "sessions" nil h)
                                            h))))
                          (puthash "tags" new-tags entry)
                          (puthash conv-key entry convs)
                          (decknix--agent-tags-write store))))))))))

        ;; C-c A T — global tags sub-prefix ("Tags (global)")
        ;; Operations that affect tags across all sessions.
        (define-prefix-command 'decknix-agent-tags-global-map)
        (define-key decknix-agent-prefix-map (kbd "T") 'decknix-agent-tags-global-map)
        (define-key decknix-agent-tags-global-map (kbd "l") 'decknix-agent-tag-list)      ; List/filter sessions by tag
        (define-key decknix-agent-tags-global-map (kbd "e") 'decknix-agent-tag-rename)    ; Rename tag globally
        (define-key decknix-agent-tags-global-map (kbd "d") 'decknix-agent-tag-delete)    ; Delete tag globally
        (define-key decknix-agent-tags-global-map (kbd "c") 'decknix-agent-tag-cleanup)

        (advice-add 'agent-shell--session-id-indicator
                    :filter-return
                    (lambda (result)
                      "Truncate the session ID to 8 chars unless full display is toggled on."
                      (if (and result (stringp result)
                               (not decknix--agent-show-full-session-id)
                               (> (length result) 8))
                          (propertize (substring (substring-no-properties result) 0 8)
                                     'font-lock-face 'font-lock-constant-face)
                        result)))

        ;; Default-OFF ACP turn/status trace (issue #150): record the ACP event
        ;; stream + agent-shell turn boundaries so Claude's real turn-return
        ;; timing can be compared to when the buffer status flips.  All advices
        ;; are `:before' (value ignored) and cheap no-ops while disabled, so
        ;; loading it costs nothing until `M-x decknix-agent-acp-trace-toggle'.
        ;; Named functions keep every advice idempotent across `decknix switch'.
        (require 'decknix-agent-acp-trace)
        (declare-function decknix--agent-acp-trace-on-notification
                          "decknix-agent-acp-trace" (&rest args))
        (declare-function decknix--agent-acp-trace-on-request
                          "decknix-agent-acp-trace" (&rest args))
        (declare-function decknix--agent-acp-trace-on-heartbeat-start
                          "decknix-agent-acp-trace" (&rest args))
        (declare-function decknix--agent-acp-trace-on-heartbeat-stop
                          "decknix-agent-acp-trace" (&rest args))
        (advice-add 'agent-shell--on-notification :before
                    #'decknix--agent-acp-trace-on-notification)
        ;; Incoming ACP requests (session/request_permission = "waiting for
        ;; input") arrive as requests, not notifications — capture them too.
        (advice-add 'agent-shell--on-request :before
                    #'decknix--agent-acp-trace-on-request)
        (with-eval-after-load 'agent-shell-heartbeat
          (advice-add 'agent-shell-heartbeat-start :before
                      #'decknix--agent-acp-trace-on-heartbeat-start)
          (advice-add 'agent-shell-heartbeat-stop :before
                      #'decknix--agent-acp-trace-on-heartbeat-stop))

        ;; Session auto-close (C-c A x): arm a review session to close itself
        ;; after it finishes a turn cleanly.  Advise the successful turn-end
        ;; (`shell-maker-finish-output' with :success) to begin the countdown,
        ;; and a new turn (`agent-shell-heartbeat-start') to cancel a pending
        ;; close (you re-engaged).  Named fns keep the advice idempotent across
        ;; `decknix switch' hot-reloads.  The "closing" status it surfaces is
        ;; consumed by C-c b + the sidebar via `decknix-agent-buffer-status'.
        (require 'decknix-agent-auto-close)
        (declare-function decknix--agent-auto-close-on-finish
                          "decknix-agent-auto-close" (&rest args))
        (declare-function decknix--agent-auto-close-on-new-turn
                          "decknix-agent-auto-close" (&rest args))
        (declare-function decknix-agent-arm-auto-close "decknix-agent-auto-close")
        (with-eval-after-load 'shell-maker
          (advice-add 'shell-maker-finish-output :after
                      #'decknix--agent-auto-close-on-finish))
        (with-eval-after-load 'agent-shell-heartbeat
          (advice-add 'agent-shell-heartbeat-start :before
                      #'decknix--agent-auto-close-on-new-turn))
        (define-key decknix-agent-prefix-map (kbd "x") 'decknix-agent-arm-auto-close)

        ;; Pre-fetch prompt search cache on daemon start
        (run-at-time 5 nil #'decknix--prompt-search-refresh-async)

        ;; == Layer 1: record ACP process deaths for forensic diagnosis ==
        ;; Upstream `acp--start-client' installs a sentinel that immediately
        ;; deletes the stderr pipe-process and kills its buffer when the
        ;; underlying CLI exits.  That destroys the post-mortem info we need
        ;; (exit code, signal, last stderr) — especially for the sleep/wake
        ;; deaths where auggie's HTTPS socket gets torn down and the Node
        ;; process exits cleanly without surfacing the cause anywhere.
        ;;
        ;; We attach a :before advice to the sentinel that records the death
        ;; into an in-memory ring and an append-only log, then defers to the
        ;; upstream cleanup unchanged.  Inspect captures with
        ;; `M-x decknix-agent-show-deaths'.
        (defvar decknix--agent-death-log-file
          (expand-file-name "decknix/agent-deaths.log"
                            (or (getenv "XDG_CONFIG_HOME")
                                (expand-file-name "~/.config")))
          "Append-only log of agent process deaths (printed s-expressions).")

        (defvar decknix--agent-death-records nil
          "In-memory ring of recent agent process deaths (newest first).")

        (defconst decknix--agent-death-records-max 50
          "Maximum number of in-memory death records to retain.")

        (defconst decknix--agent-death-stderr-tail 4096
          "Maximum bytes of stderr to capture per death record.")

        (defun decknix--agent-stderr-buffer-for (proc)
          "Return the `acp-client-stderr' buffer paired with PROC, or nil.
The upstream naming convention is `acp-client(CMD)-N' for the main
process and `acp-client-stderr(CMD)-N' for its stderr pipe."
          (let ((name (process-name proc)))
            (when (and name (string-prefix-p "acp-client(" name))
              (get-buffer
               (concat "acp-client-stderr"
                       (substring name (length "acp-client")))))))

        (defun decknix--agent-append-death-log (record)
          "Append RECORD as a printed s-expression to the death log."
          (let ((dir (file-name-directory decknix--agent-death-log-file)))
            (unless (file-directory-p dir)
              (make-directory dir t)))
          (let ((coding-system-for-write 'utf-8)
                (print-escape-newlines t))
            (write-region
             (concat (decknix-state-io-to-string record) "\n")
             nil decknix--agent-death-log-file 'append 'silent)))

        (defun decknix--agent-record-death (proc event)
          "Record diagnostic info about PROC dying with EVENT.
Runs as :before advice on the upstream sentinel so the stderr
buffer is still alive when we read its tail."
          (condition-case err
              (let* ((stderr-buf (decknix--agent-stderr-buffer-for proc))
                     (stderr-tail
                      (and (buffer-live-p stderr-buf)
                           (with-current-buffer stderr-buf
                             (let ((max-pt (point-max)))
                               (buffer-substring-no-properties
                                (max (point-min)
                                     (- max-pt decknix--agent-death-stderr-tail))
                                max-pt)))))
                     (record
                      (list :timestamp (format-time-string "%FT%T%z")
                            :process-name (process-name proc)
                            :command (process-command proc)
                            :status (symbol-name (process-status proc))
                            :exit-code (process-exit-status proc)
                            :event (string-trim (or event ""))
                            :stderr-tail (or stderr-tail ""))))
                (push record decknix--agent-death-records)
                (when (> (length decknix--agent-death-records)
                         decknix--agent-death-records-max)
                  (setq decknix--agent-death-records
                        (seq-take decknix--agent-death-records
                                  decknix--agent-death-records-max)))
                (decknix--agent-append-death-log record))
            (error
             (message "decknix--agent-record-death failed: %S" err))))

        (defun decknix--agent-install-death-recorder (&rest args)
          "After `acp--start-client', wrap the process sentinel to record deaths.
We replace the sentinel with a thin wrapper that records first then
delegates to the original.  `eval ... t' is used so the original
sentinel value is embedded as a quoted constant in the wrapper —
needed because `default.el' is dynamically bound and a plain lambda
cannot close over the surrounding `let' binding."
          (let* ((client (plist-get args :client))
                 (proc (and client (map-elt client :process))))
            (when (processp proc)
              (let ((orig (process-sentinel proc)))
                (set-process-sentinel
                 proc
                 (eval `(lambda (p ev)
                          (decknix--agent-record-death p ev)
                          (when ',orig (funcall ',orig p ev)))
                       t))))))

        (with-eval-after-load 'acp
          (advice-add 'acp--start-client :after
                      #'decknix--agent-install-death-recorder)

          ;; == Model switching: use spec-standard `session/set_config_option' ==
          ;; Upstream `acp.el' emits `session/set_model', a legacy
          ;; `claude-code-acp' extension that the current
          ;; `@agentclientprotocol/claude-agent-acp' adapter (and the ACP
          ;; spec itself) no longer implement -- the agent replies -32601
          ;; "Method not found", breaking both interactive model switching
          ;; (`C-c C-v' / `agent-shell-set-session-model') and decknix's
          ;; resume-time model restore (the id:3 request on session resume).
          ;; The spec-standard way to change the model is
          ;; `session/set_config_option' with `configId' "model" (see
          ;; `MODEL_CONFIG_ID' in the adapter).  Redefining the request
          ;; builder fixes every caller at once; the `on-success' handlers
          ;; ignore the response body, so the differing `{configOptions ...}'
          ;; reply is harmless.  Verified against claude-agent-acp
          ;; 0.54.1..0.59.0 (none register `session/set_model').
          (cl-defun acp-make-session-set-model-request (&key session-id model-id)
            "Instantiate a `session/set_config_option' request to set the model.
SESSION-ID is the session to change; MODEL-ID is the model value
\(e.g. \"default\", \"opus\", \"claude-opus-4-8\").  Replaces
upstream acp.el's stale `session/set_model' builder -- see the comment above."
            (unless session-id (error ":session-id is required"))
            (unless model-id (error ":model-id is required"))
            `((:method . "session/set_config_option")
              (:params . ((sessionId . ,session-id)
                          (configId . "model")
                          (value . ,model-id))))))

        (defun decknix--agent-insert-death-record (rec)
          "Insert REC into the current buffer."
          (insert (format "── %s ──\n" (plist-get rec :timestamp)))
          (insert (format "  process : %s\n" (plist-get rec :process-name)))
          (insert (format "  status  : %s   exit-code: %s\n"
                          (plist-get rec :status)
                          (plist-get rec :exit-code)))
          (insert (format "  event   : %s\n" (plist-get rec :event)))
          (when-let ((cmd (plist-get rec :command)))
            (insert (format "  command : %s\n"
                            (mapconcat #'identity cmd " "))))
          (let ((tail (plist-get rec :stderr-tail)))
            (when (and tail (not (string-empty-p tail)))
              (insert "  stderr-tail:\n")
              (insert (replace-regexp-in-string
                       "^" "    " (string-trim-right tail)))
              (insert "\n")))
          (insert "\n"))

        (defun decknix-agent-show-deaths ()
          "Show recent ACP process death records in a buffer."
          (interactive)
          (with-current-buffer (get-buffer-create "*decknix-agent-deaths*")
            (let ((inhibit-read-only t))
              (erase-buffer)
              (special-mode)
              (if (null decknix--agent-death-records)
                  (insert (format "No agent deaths recorded this Emacs session.\n\nLog file: %s\n"
                                  decknix--agent-death-log-file))
                (dolist (rec decknix--agent-death-records)
                  (decknix--agent-insert-death-record rec))))
            (goto-char (point-min)))
          (pop-to-buffer "*decknix-agent-deaths*"))

        ;; which-key labels for compose mode keybindings
        (with-eval-after-load 'which-key
          (which-key-add-keymap-based-replacements decknix-agent-compose-mode-map
            "C-c C-c" "submit"
            "C-c C-k" "clear/cancel"
            "C-c C-q" "close"
            "C-c C-s" "toggle sticky"
            "C-c k"   "interrupt…"
            "C-c q"   "queue…"
            "C-c j"   "jump pending"
            "C-c w"   "workspace"
            "C-c W"   "sidebar"
            "C-c s"   "sessions"
            "C-c i"   "context")
          (which-key-add-keymap-based-replacements decknix-agent-compose-interrupt-map
            "k"   "interrupt agent"
            "C-c" "interrupt+submit")
          (which-key-add-keymap-based-replacements decknix-agent-queue-map
            "s" "show queue"
            "d" "drop one"
            "k" "clear queue"
            "j" "join into one turn"
            "e" "edit in compose"
            "f" "flush / release hold"))

        ;; Queue commands also reachable from the agent-shell buffer itself:
        ;; a held queue is noticed there (the header badge), not in a compose
        ;; buffer that may well have been closed.
        (define-key decknix-agent-prefix-map (kbd "Q") decknix-agent-queue-map)

        (define-key decknix-agent-prefix-map (kbd "e") 'decknix-agent-compose)               ; Compose prompt
        (define-key decknix-agent-prefix-map (kbd "E") 'decknix-agent-compose-interrupt)

        (define-key decknix-agent-prefix-map (kbd "v") 'decknix-agent-review)
        ;; Review-session menu (#166) now lives on `C-c s V' (session prefix, #4).

        ;; C-c A c — commands sub-prefix ("Commands")
        (define-prefix-command 'decknix-agent-command-map)
        (define-key decknix-agent-prefix-map (kbd "c") 'decknix-agent-command-map)
        (define-key decknix-agent-prefix-map (kbd "C") 'decknix-capture)             ; Quick-capture issue/task
        (define-key decknix-agent-command-map (kbd "c") 'decknix-agent-command-run)    ; Pick & insert
        (define-key decknix-agent-command-map (kbd "n") 'decknix-agent-command-new)    ; New
        (define-key decknix-agent-command-map (kbd "e") 'decknix-agent-command-edit)   ; Edit
        (define-key decknix-agent-command-map (kbd "r") 'decknix-agent-review-pr)      ; PR review
        (define-key decknix-agent-command-map (kbd "B") 'decknix-agent-batch-process)  ; Batch
        (define-key decknix-agent-command-map (kbd "l") 'decknix-agent-link-pr)        ; Link PR
        (define-key decknix-agent-command-map (kbd "L") 'decknix-agent-link-repo)      ; Link Repo
        (define-key decknix-agent-command-map (kbd "u") 'decknix-agent-unlink-pr)

        (define-key decknix-agent-prefix-map (kbd "S") 'decknix-agent-mcp-list)           ; MCP servers
      ''
      + optionalString cfg.manager.enable ''

        ;; == Manager: tabulated session dashboard ==
        (require 'agent-shell-manager)
        (define-key decknix-agent-prefix-map (kbd "m") 'agent-shell-manager-toggle)
        ;; Show manager at the bottom of the frame
        (setq agent-shell-manager-side 'bottom)
      ''
      + optionalString cfg.workspace.enable ''

        ;; == Workspace: dedicated tab-bar tab with sidebar ==
        ;; The 197 declarations that build the workspace tab,
        ;; sidebar render, row-action menus, worktree submenu,
        ;; transient toggles, and the `decknix--sb-stub' macro live
        ;; in `decknix-agent-shell-workspace-el' (PR B-Bulk.3b).
        ;; Side-effects that depend on heredoc-resident runtime
        ;; state (define-key on agent-shell-workspace-sidebar-mode-
        ;; map, with-eval-after-load wiring, hook + advice) stay
        ;; here, immediately after the require.
        (require 'decknix-worktree-picker)
        ;; #165: pure path/args/decision layer for worktree-backed review
        ;; sessions.  Required BEFORE workspace-bulk, which consumes it in
        ;; `decknix--review-worktree-ensure-then'.
        (require 'decknix-agent-review-worktree)
        (require 'decknix-agent-shell-workspace)
        ;; Runtime dep of the sidebar `p' People row action (forward-declared
        ;; in workspace.el so sibling packages compile without it).
        (require 'decknix-hub-people)

        ;; == Workspace: dedicated tab-bar tab with sidebar ==
        (require 'agent-shell-workspace)
        (define-key decknix-agent-prefix-map (kbd "w") 'agent-shell-workspace-toggle)
        ;; `w' switches the Agents TAB; `M-w' shows/hides the sidebar within
        ;; it and `M-W' re-pins it.  Plain `W' is left to org packages
        ;; (an on-support workflow, for one).
        (define-key decknix-agent-prefix-map (kbd "M-w") 'decknix-sidebar-toggle-visible)
        (define-key decknix-agent-prefix-map (kbd "M-W") 'decknix-sidebar-pin)
        (define-key decknix-agent-prefix-map (kbd "M-r") 'decknix-repo-sync-resweep)

        ;; `H' loads another page of a brokered session's history above
        ;; what is shown.  A resumed session restores only its last turns,
        ;; because the longest live broker log measured 95872 lines and
        ;; replaying one whole blocks the open.
        (define-key decknix-agent-prefix-map (kbd "H") 'decknix-agent-broker-replay-more)

        ;; xwidget-webkit JS-bridge primitives (PR B.32) -- the
        ;; `page-text' and `find-in-page' helpers feed both the
        ;; `decknix-webkit-consult-line' command in workspace-bulk
        ;; and any future webkit-side find-in-page entry points.
        ;; Loaded before the keymap setup below so the consult-line
        ;; binding resolves cleanly at file-notify-watch start.
        (require 'decknix-webkit-page)
        (declare-function decknix--webkit-page-text    "decknix-webkit-page")
        (declare-function decknix--webkit-find-in-page "decknix-webkit-page" (needle))
        (declare-function decknix--webkit-paste-text   "decknix-webkit-page" (text))

        ;; Same-origin fetch through a signed-in xwidget-webkit page.
        ;; Autoloaded rather than required: nothing loads until a tool
        ;; calls `decknix-webkit-fetch-request-file' (`fboundp' is true
        ;; for an autoload, which is what such tools test first) or the
        ;; user opens a session.
        (autoload 'decknix-webkit-fetch-request-file "decknix-webkit-fetch")
        (autoload 'decknix-webkit-session-open "decknix-webkit-fetch" nil t)

        ;; -- xwidget-webkit: enhanced keybindings --
        ;; Two principles:
        ;;   1. Motion is universal Emacs (C-n / C-p / C-v / M-v / M-< / M->
        ;;      / SPC / DEL) so users don't relearn keys for the WebKit view.
        ;;   2. Mode-local commands live on `C-c C-<letter>` (Emacs major-mode
        ;;      convention), matching agent-shell-mode and review-mode.
        ;; Single-letter EWW-aligned shortcuts (g/l/r/&/w) are kept as a
        ;; secondary tier for users with EWW muscle memory.
        (with-eval-after-load 'xwidget
          ;; --- Search (in-page) -------------------------------------------------
          ;; Two layers:
          ;;   * `C-c C-s' / `s' → consult-line over the page innerText
          ;;     (vertical candidate list, live preview, narrowing).
          ;;   * `C-s' / `C-r'  → JS-bridged isearch shim, kept for users
          ;;     who prefer incremental search.
          (define-key xwidget-webkit-mode-map (kbd "C-s") #'xwidget-webkit-isearch-mode)
          (define-key xwidget-webkit-mode-map (kbd "C-r") #'xwidget-webkit-isearch-mode)
          (define-key xwidget-webkit-mode-map (kbd "s")   #'decknix-webkit-consult-line)

          ;; --- Motion (Emacs-standard) -----------------------------------------
          (define-key xwidget-webkit-mode-map (kbd "C-n") #'xwidget-webkit-scroll-up-line)
          (define-key xwidget-webkit-mode-map (kbd "C-p") #'xwidget-webkit-scroll-down-line)
          (define-key xwidget-webkit-mode-map (kbd "C-v") #'xwidget-webkit-scroll-up)
          (define-key xwidget-webkit-mode-map (kbd "M-v") #'xwidget-webkit-scroll-down)
          (define-key xwidget-webkit-mode-map (kbd "M->") #'xwidget-webkit-scroll-bottom)
          (define-key xwidget-webkit-mode-map (kbd "M-<")
            (lambda () (interactive)
              (xwidget-webkit-scroll-top (xwidget-webkit-current-session))))
          ;; SPC/DEL — view-mode/EWW/Info convention for page forward/back.
          (define-key xwidget-webkit-mode-map (kbd "SPC") #'xwidget-webkit-scroll-up)
          (define-key xwidget-webkit-mode-map (kbd "DEL") #'xwidget-webkit-scroll-down)
          (define-key xwidget-webkit-mode-map (kbd "S-SPC") #'xwidget-webkit-scroll-down)

          ;; --- EWW-aligned single-letter secondary tier ------------------------
          (define-key xwidget-webkit-mode-map (kbd "q") #'quit-window)
          (define-key xwidget-webkit-mode-map (kbd "g") #'xwidget-webkit-reload)
          (define-key xwidget-webkit-mode-map (kbd "l") #'xwidget-webkit-back)
          (define-key xwidget-webkit-mode-map (kbd "r") #'xwidget-webkit-forward)
          (define-key xwidget-webkit-mode-map (kbd "&") #'decknix--webkit-open-external)
          (define-key xwidget-webkit-mode-map (kbd "w") #'decknix--webkit-copy-url)
          (define-key xwidget-webkit-mode-map (kbd "+") #'xwidget-webkit-zoom-in)
          (define-key xwidget-webkit-mode-map (kbd "-") #'xwidget-webkit-zoom-out)
          (define-key xwidget-webkit-mode-map (kbd "TAB") #'decknix--webkit-next-focusable)
          (define-key xwidget-webkit-mode-map (kbd "<backtab>") #'decknix--webkit-prev-focusable)

          ;; --- Major-mode commands (C-c C-<letter>, primary tier) --------------
          (define-key xwidget-webkit-mode-map (kbd "C-c C-r") #'xwidget-webkit-reload)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-b") #'xwidget-webkit-back)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-f") #'xwidget-webkit-forward)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-o") #'decknix--webkit-open-external)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-u") #'xwidget-webkit-browse-url)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-y") #'decknix--webkit-copy-url)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-w") #'decknix--webkit-copy-as-markdown)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-e") #'decknix--webkit-switch-to-eww)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-i") #'decknix--webkit-focus-input)
          (define-key xwidget-webkit-mode-map (kbd "C-c C-s") #'decknix-webkit-consult-line)

          ;; --- Paste-into-focused-input (PR B.83) ------------------------------
          ;; xwidget-webkit on macOS intercepts the standard paste
          ;; keystrokes (`C-y', `s-v' / Cmd+V) at the Emacs side and
          ;; runs `yank' against the read-only WebKit buffer, so password
          ;; fields and other web inputs never see the clipboard.  Bridge
          ;; the gap by rebinding both keys to read the system clipboard
          ;; and JS-inject into whatever element the page currently has
          ;; focused (input / textarea / contenteditable).  Both keys
          ;; matter: `C-y' is the universal Emacs paste, `s-v' is the
          ;; macOS GUI paste; mapping them to the same command preserves
          ;; the "C-y and Cmd+V both paste" parity that holds in every
          ;; normal Emacs buffer.  Today's `yank' in xwidget-webkit is
          ;; effectively a no-op (the buffer is read-only and the
          ;; xwidget swallows the event before yank can reach the DOM)
          ;; so nothing useful is being displaced.
          ;; macOS Passwords autofill stays Safari-only -- that's a
          ;; system restriction we can't unlock from xwidget -- but the
          ;; manual "Copy from Passwords -> paste" workflow now works.
          (defun decknix--webkit-paste ()
            "Paste the system clipboard into the focused field of the WebKit page.
Reads from the X CLIPBOARD selection when available, falling back to
`current-kill' so the kill-ring serves as the secondary source.
Echoes the number of characters inserted on success, or a hint when
no editable element is focused / the clipboard is empty."
            (interactive)
            (let* ((clip (or (and (fboundp 'gui-get-selection)
                                  (ignore-errors
                                    (gui-get-selection 'CLIPBOARD)))
                             (ignore-errors (current-kill 0 t))))
                   (text (and clip (substring-no-properties clip))))
              (cond
               ((or (null text) (string-empty-p text))
                (message "Clipboard is empty"))
               ((null (ignore-errors (xwidget-webkit-current-session)))
                (message "No xwidget-webkit session"))
               (t
                (decknix--webkit-paste-text text)
                (message "Pasted %d char%s into focused field"
                         (length text)
                         (if (= 1 (length text)) "" "s"))))))
          (define-key xwidget-webkit-mode-map (kbd "C-y") #'decknix--webkit-paste)
          (define-key xwidget-webkit-mode-map (kbd "s-v") #'decknix--webkit-paste)

          ;; --- which-key labels for the C-c C- prefix --------------------------
          (when (fboundp 'which-key-add-keymap-based-replacements)
            (which-key-add-keymap-based-replacements xwidget-webkit-mode-map
              "C-c C-r" "reload"
              "C-c C-b" "back"
              "C-c C-f" "forward"
              "C-c C-o" "open-external"
              "C-c C-s" "consult-line"
              "C-c C-u" "open-url…"
              "C-c C-y" "copy-url"
              "C-c C-w" "copy-as-markdown"
              "C-c C-e" "switch-to-eww"
              "C-c C-i" "focus-input"))

          ;; --- Display rule: keep WebKit buffers in the main area --------------
          ;; Hub items opened from the sidebar should land in the main window,
          ;; never inside the side window.  display-buffer-alist matches both
          ;; the upstream `*xwidget-webkit*' and our legacy `*WebKit:` names.
          (add-to-list 'display-buffer-alist
            '("\\`\\*\\(xwidget-webkit\\|WebKit\\)"
              (display-buffer-reuse-window
               display-buffer-use-some-window)
              (inhibit-same-window . nil)
              (reusable-frames . visible)
              (some-window . mru)
              (body-function . select-window)))

          ;; --- Header-line with navigation hints -------------------------------
          (add-hook 'xwidget-webkit-mode-hook
            (lambda ()
              (setq header-line-format
                    '(:eval
                      (let ((url (condition-case nil
                                     (xwidget-webkit-uri
                                      (xwidget-webkit-current-session))
                                   (error ""))))
                        (concat
                         (propertize " WebKit " 'face '(:background "#3d5a80" :foreground "white"))
                         " "
                         (propertize
                          (if (> (length url) 60)
                              (concat (substring url 0 57) "…")
                            url)
                          'face 'font-lock-comment-face)
                         "  "
                         (propertize "C-n/C-p" 'face 'font-lock-keyword-face) " line  "
                         (propertize "SPC/DEL" 'face 'font-lock-keyword-face) " page  "
                         (propertize "s" 'face 'font-lock-keyword-face) " find  "
                         (propertize "g" 'face 'font-lock-keyword-face) " reload  "
                         (propertize "l/r" 'face 'font-lock-keyword-face) " back/fwd  "
                         (propertize "&" 'face 'font-lock-keyword-face) " browser  "
                         (propertize "w" 'face 'font-lock-keyword-face) " copy-url  "
                         (propertize "q" 'face 'font-lock-keyword-face) " quit")))))))

        ;; Don't auto-create a session when opening the Agents tab for the
        ;; first time.  The upstream --setup-layout calls (agent-shell) when
        ;; no live sessions exist; override to just show the current buffer
        ;; (welcome screen, *scratch*, etc.) so the user can decide via
        ;; sidebar commands (c, s, p, etc.).
        (advice-add 'agent-shell-workspace--setup-layout :override
          (lambda ()
            "Set up Agents tab without auto-creating a session."
            (delete-other-windows)
            (let ((agent-buffers (seq-filter #'buffer-live-p (agent-shell-buffers))))
              (when agent-buffers
                (switch-to-buffer (car agent-buffers))))
            ;; If no agent buffers, just keep whatever buffer is current
            (agent-shell-workspace-sidebar-open)))

        ;; Focus the sidebar when entering the Agents tab via C-c w.
        ;; The upstream toggle opens/shows the sidebar but leaves focus
        ;; in the main area; we want the sidebar to receive focus so
        ;; the user can immediately navigate with single keys.
        (advice-add 'agent-shell-workspace-toggle :after
          (lambda (&rest _)
            (when (agent-shell-workspace--in-agents-tab-p)
              (let ((sidebar-win (get-buffer-window
                                   agent-shell-workspace-sidebar-buffer-name)))
                (when (and sidebar-win (window-live-p sidebar-win))
                  (select-window sidebar-win))))))

        ;; -- C-c A w timing trace --
        ;; Toggle with M-x decknix-toggle-trace.  When on, each C-c A w press
        ;; emits millisecond-resolution phase logs to *Messages* (C-h e or
        ;; M-x view-echo-area-messages to read them after the toggle returns).
        (defvar decknix--trace-toggle nil
          "When non-nil log C-c A w phase timings to *Messages*.")
        (defvar decknix--trace-t0 nil
          "Absolute start time set at the beginning of a traced toggle.
Let-bound by the outermost :around advice on `agent-shell-workspace-toggle'
so all callees see it dynamically via the defvar's special binding.")
        (defvar decknix--first-toggle-logged nil
          "Non-nil once the very first toggle of this daemon has self-reported.
Drives the always-on `[toggle-firstrun]' line so the cold-start path is
captured without `M-x decknix-toggle-trace' warming the daemon first.
Survives `deckmacs-reload' (defvar no-ops when already bound), so the
measurement reflects the first toggle since the Emacs *process* started
— which is exactly the kickstart workflow being diagnosed.")
        ;; -- C-c A w ELP profiler --
        ;; Wraps the toggle in Emacs's built-in Lisp Profiler (elp.el),
        ;; which instruments matching functions with wall-clock entry/exit
        ;; timing.  This captures time spent in `accept-process-output',
        ;; child-process waits, and file I/O -- exactly the I/O-wait that
        ;; the signal-driven CPU sampler (`profiler-cpu-start') was blind
        ;; to (and which yielded "No profiler run recorded" on the very
        ;; first cold-start capture because no Lisp-execution samples
        ;; landed during the wait).  Two arms:
        ;;   * `decknix--profile-first-toggle' (default t) fires on the
        ;;     first toggle of the daemon, cleared after firing.
        ;;   * `decknix--profile-next-toggle' is a one-shot arm via
        ;;     `M-x decknix-profile-next-toggle'.
        ;; The report is rendered into `*decknix-toggle-profile*' sorted
        ;; by total elapsed time, descending, and displayed without focus
        ;; steal so the sidebar the toggle just arranged keeps focus.
        (defvar decknix--profile-first-toggle nil
          "When non-nil, ELP-profile the very first toggle of this daemon.
Default nil: ELP instrumenting the ~545 matching functions wraps each
with wall-clock entry/exit advice, which both perturbs the very
cold-start path it is meant to measure (observer effect) and adds
per-call overhead to the first `C-c A w' the user actually feels.
That instrumentation was a temporary diagnostic; the lightweight
always-on `[toggle-firstrun]' line (gated by
`decknix--first-toggle-logged') still reports the true, un-instrumented
cold-start duration.  Opt back in per-toggle with
`M-x decknix-profile-next-toggle', or set this to t for the daemon.
Cleared after the profile fires so subsequent toggles run unwrapped.
Survives `deckmacs-reload' (defvar no-ops when already bound), and is
gated by `decknix--first-toggle-logged' so a reload mid-session does
not re-arm an already-warmed daemon.")
        (defvar decknix--profile-next-toggle nil
          "When non-nil, ELP-profile the next `agent-shell-workspace-toggle'.
One-shot -- cleared the moment the wrapped toggle returns.  Set via
`M-x decknix-profile-next-toggle'.")
        (defvar decknix--profile-elp-packages
          '("agent-shell-workspace-"
            "agent-shell-sidebar-"
            "decknix--hub-"
            "decknix-hub-"
            "decknix--sidebar-"
            "decknix-sidebar-"
            "decknix-progress-"
            "decknix--header-"
            "file-notify-")
          "Prefixes ELP instruments on a profiled toggle.
ELP wraps each matching function with wall-clock entry/exit timing,
so any time spent inside (including in uninstrumented callees and C
primitives like `accept-process-output') is attributed to the nearest
instrumented caller.  Add or remove prefixes here to widen or narrow
the lens; un-instrumentation runs in the toggle's cleanup so per-call
overhead never persists beyond the one-shot capture.")
        (defun decknix--trace-log (label)
          "Log LABEL with elapsed ms since `decknix--trace-t0' to *Messages*.
No-op when `decknix--trace-toggle' is nil."
          (when decknix--trace-toggle
            (message "[toggle-trace] %5dms  %s"
                     (if decknix--trace-t0
                         (round (* 1000 (float-time (time-since decknix--trace-t0))))
                       0)
                     label)))
        (defun decknix-toggle-trace ()
          "Toggle C-c A w timing tracing on/off.
When on, each invocation of `agent-shell-workspace-toggle' (bound to
C-c A w) emits timestamped phase logs to *Messages*.  Read them with
C-h e or M-x view-echo-area-messages after the toggle completes."
          (interactive)
          (setq decknix--trace-toggle (not decknix--trace-toggle))
          (message "decknix toggle-trace %s"
                   (if decknix--trace-toggle "ON" "OFF")))
        (defun decknix-profile-next-toggle ()
          "Arm Emacs's ELP profiler to wrap the next C-c A w toggle.
After the toggle returns, an elapsed-time-per-function report is
rendered into `*decknix-toggle-profile*' (sorted by total elapsed
time, descending) and displayed without focus steal.  The arm is
one-shot."
          (interactive)
          (setq decknix--profile-next-toggle t)
          (message "decknix: ELP profiler ARMED for next C-c A w"))
        (defun decknix--profile-elp-instrument (prefixes)
          "Instrument every function whose name starts with one of PREFIXES.
Pre-requires likely packages so their symbols exist when ELP scans
them.  Returns the count of functions instrumented across all
prefixes.  Uses the return value of `elp-instrument-package' (which
is the list of attempted instrumentations from `elp-instrument-list')
because Emacs 30 ELP does not maintain a public central list of
instrumented symbols -- each instrumented function carries the advice
named by `elp--advice-name' instead."
          (require 'elp)
          (require 'agent-shell-workspace nil t)
          (require 'agent-shell-workspace-sidebar nil t)
          (require 'file-notify nil t)
          (let ((count 0))
            (dolist (prefix prefixes)
              (condition-case _err
                  (let ((result (elp-instrument-package prefix)))
                    (when (listp result)
                      (setq count (+ count (length result)))))
                (error nil)))
            count))
        (defun decknix--profile-elp-show-report ()
          "Render the ELP results into `*decknix-toggle-profile*' non-disruptively.
`elp-results' pops its own buffer (`elp-results-buffer', defaults to
`*ELP Profiling Results*'); capture it under a no-window display
action, then mirror its contents into our buffer and display without
focus steal."
          (require 'elp)
          (let ((display-buffer-overriding-action
                 '(display-buffer-no-window (allow-no-window . t))))
            (save-window-excursion (elp-results)))
          (let ((src (get-buffer (or (bound-and-true-p elp-results-buffer)
                                     "*ELP Profiling Results*")))
                (dst (get-buffer-create "*decknix-toggle-profile*")))
            (when src
              (with-current-buffer dst
                (let ((inhibit-read-only t))
                  (erase-buffer)
                  (insert (format ";; ELP results -- %s\n"
                                  (format-time-string "%Y-%m-%d %H:%M:%S")))
                  (insert ";; Sorted by total elapsed time (descending).\n")
                  (insert ";; Columns: Function | Call Count | Elapsed Time | Avg Time\n\n")
                  (insert-buffer-substring src)
                  (goto-char (point-min))
                  (special-mode)))
              (display-buffer
               dst
               '((display-buffer-pop-up-window
                  display-buffer-use-some-window)
                 (inhibit-same-window . t))))))
        ;; Outermost timing wrapper for agent-shell-workspace-toggle.
        ;; Added AFTER the :after focus-sidebar advice above so this :around
        ;; ends up outermost in the advice chain and measures the full
        ;; wall-clock span including the focus-sidebar step.
        (advice-add 'agent-shell-workspace-toggle :around
          (lambda (orig-fn &rest args)
            "Wrap toggle with ms-resolution timing trace and optional ELP profile.
Always emits ONE `[toggle-firstrun]' line on the very first toggle of
the daemon, reporting daemon uptime (since `before-init-time') at START
plus the toggle's own duration.  This captures the cold-start path with
no manual `M-x decknix-toggle-trace' (which would warm the daemon).  The
uptime number disambiguates a pre-toggle stall (high uptime, small
duration = input queued during startup / first-frame creation) from an
in-toggle stall (low uptime, large duration = slow cold-cache render).
Subsequent toggles only log when verbose tracing is on.

When `decknix--profile-next-toggle' is set (one-shot, via
`M-x decknix-profile-next-toggle') or when this is the first toggle
and `decknix--profile-first-toggle' is non-nil, every function whose
name matches a prefix in `decknix--profile-elp-packages' is wrapped
in ELP wall-clock instrumentation and the report is rendered into
`*decknix-toggle-profile*'.  The firstrun message fires BEFORE the
report stage so a rendering error can never swallow the cold-start
duration -- the most important number on this branch."
            (require 'elp)
            (let* ((firstp (not decknix--first-toggle-logged))
                   (up0 (float-time (time-since before-init-time)))
                   (t0 (current-time))
                   (profile-p (or decknix--profile-next-toggle
                                  (and firstp decknix--profile-first-toggle)))
                   (instrumented 0))
              (if (and (not decknix--trace-toggle) (not firstp) (not profile-p))
                  (apply orig-fn args)
                (let ((decknix--trace-t0 t0))
                  (when decknix--trace-toggle
                    (message "[toggle-trace]     0ms  toggle START"))
                  (when profile-p
                    (setq instrumented
                          (decknix--profile-elp-instrument
                           decknix--profile-elp-packages))
                    (message
                     "[toggle-profile] ELP ON -- instrumented %d function(s) across %d prefix(es)"
                     instrumented
                     (length decknix--profile-elp-packages)))
                  (unwind-protect
                      (apply orig-fn args)
                    (when decknix--trace-toggle
                      (decknix--trace-log "toggle RETURN"))
                    ;; Firstrun line FIRST so a report-render error can
                    ;; never swallow the cold-start duration -- the
                    ;; single most important number on this branch.
                    (when firstp
                      (setq decknix--first-toggle-logged t)
                      (message
                       (concat "[toggle-firstrun] daemon-uptime=%.1fs at START; "
                               "toggle took %dms")
                       up0
                       (round (* 1000 (float-time (time-since t0))))))
                    (when profile-p
                      (setq decknix--profile-next-toggle nil)
                      (when firstp
                        (setq decknix--profile-first-toggle nil))
                      (condition-case err
                          (progn
                            (decknix--profile-elp-show-report)
                            (message
                             "[toggle-profile] ELP report ready in *decknix-toggle-profile*"))
                        (error
                         (message "[toggle-profile] report ERROR: %S" err)))
                      ;; Always un-instrument so the daemon does not
                      ;; carry per-call overhead after the one-shot.
                      (ignore-errors (elp-restore-all))
                      (ignore-errors (elp-reset-all)))))))))
        ;; Trace our own decknix-sidebar-refresh wrapper, which fires an
        ;; optimistic sidebar-refresh immediately then spawns the async
        ;; `decknix wt refresh' CLI call.
        (advice-add 'decknix-sidebar-refresh :around
          (lambda (orig-fn &rest args)
            (decknix--trace-log "decknix-sidebar-refresh START")
            (apply orig-fn args)
            (decknix--trace-log "decknix-sidebar-refresh RETURN (wt async spawned)")))

        ;; -- Buffer isolation: teach workspace that compose/batch buffers
        ;; belong in the Agents tab.  Without this, opening compose
        ;; triggers the redirect rule which switches away from the Agents
        ;; tab and collapses the sidebar.
        (advice-add 'agent-shell-workspace--agent-buffer-p :around
          (lambda (orig-fn buffer)
            (or (funcall orig-fn buffer)
                (when (and buffer (buffer-live-p buffer))
                  (with-current-buffer buffer
                    (or (bound-and-true-p decknix-agent-compose-mode)
                        (bound-and-true-p decknix-batch-compose-mode)
                        (string-match-p "\\*Compose:.*\\*\\|\\*Batch" (buffer-name buffer))))))))

        ;; -- Agent kind & config: the upstream functions parse buffer names
        ;; expecting "<Kind> Agent @ <workspace>" but ours are "*Auggie: <name>*".
        ;; Advise to extract agent kind from agent-shell--state instead.
        (advice-add 'agent-shell-workspace--agent-kind :around
          (lambda (orig-fn buffer)
            (let ((result (funcall orig-fn buffer)))
              (if (not (string= result "-"))
                  result
                ;; Fallback: get from agent-shell state
                (or (when (buffer-live-p buffer)
                      (with-current-buffer buffer
                        (when (boundp 'agent-shell--state)
                          (map-nested-elt agent-shell--state
                                          '(:agent-config :buffer-name)))))
                    "-")))))

        (advice-add 'agent-shell-workspace--buffer-config :around
          (lambda (orig-fn buffer)
            (or (funcall orig-fn buffer)
                ;; Fallback: get config from agent-shell state
                (when (buffer-live-p buffer)
                  (with-current-buffer buffer
                    (when (and (derived-mode-p 'agent-shell-mode)
                               (boundp 'agent-shell--state))
                      (map-elt agent-shell--state :agent-config)))))))

        ;; -- Short-name: handle *Auggie: <name>* naming convention.
        ;; The default looks for " @ " which our buffers don't use.
        ;; Extract the part after "*Auggie: " and show tags when available.
        (advice-add 'agent-shell-workspace--short-name :around
          (lambda (orig-fn buffer)
            (let* ((name (buffer-name buffer))
                   ;; Match *Auggie: <name>* or *<Type>: <name>*
                   (short (if (string-match "\\*[^:]+: \\(.+\\)\\*" name)
                              (match-string 1 name)
                            (funcall orig-fn buffer)))
                   ;; Append tags if we have them
                   (tags (when (and (boundp 'decknix--sessions-data)
                                    decknix--sessions-data
                                    (fboundp 'decknix--session-conv-id))
                           (with-current-buffer buffer
                             (when-let ((cid (ignore-errors (decknix--session-conv-id)))
                                        (entry (assoc cid decknix--sessions-data)))
                               (cdr (assoc 'tags (cdr entry))))))))
              (if (and tags (> (length tags) 0))
                  (format "%s %s" short
                          (mapconcat (lambda (tag) (concat "#" tag)) tags " "))
                short))))

        ;; Sidebar width cycling state + commands (PR B.35) -- owns
        ;; the cycle state defvar (`decknix--sidebar-width-state'),
        ;; the restore-on-open helper (`decknix--sidebar-apply-width',
        ;; wired below as advice on the sidebar opener), and the
        ;; interactive cycler (`decknix-sidebar-cycle-width', bound
        ;; in workspace-bulk's toggles transient).  Loaded here so
        ;; the immediately-following advice-add resolves cleanly.
        (require 'decknix-sidebar-width)
        (defvar decknix--sidebar-width-state)
        (declare-function decknix--sidebar-apply-width "decknix-sidebar-width")
        (declare-function decknix-sidebar-cycle-width "decknix-sidebar-width")

        ;; Sidebar nav transient item-command factory (PR B.38) --
        ;; one-defun module providing `decknix--nav-make-item-cmd'
        ;; for the Requests / WIP / Live / Previous section
        ;; transients in workspace-bulk.  No state, no side-effects;
        ;; the four call-sites in workspace-bulk reach the symbol
        ;; through this require.
        (require 'decknix-sidebar-nav-cmd)
        (declare-function decknix--nav-make-item-cmd
                          "decknix-sidebar-nav-cmd" (item-data action-fn))

        ;; Sidebar footer Navigate / Quick key alists (PR B.41) --
        ;; pure builders consumed by the footer renderer in
        ;; workspace-bulk.  The third footer section (Toggles) is
        ;; still in workspace-bulk because it pulls in many hub-
        ;; bulk free vars and faces.
        (require 'decknix-sidebar-footer-keys)
        (declare-function decknix--sidebar-footer-nav-keys
                          "decknix-sidebar-footer-keys")
        (declare-function decknix--sidebar-footer-quick-keys
                          "decknix-sidebar-footer-keys")

        ;; Apply saved width after the sidebar opens
        (advice-add 'agent-shell-workspace-sidebar-open :after
          (lambda (&rest _) (decknix--sidebar-apply-width)))
        (declare-function decknix--hub-age-filter-label "decknix-hub-age-presets")
        (declare-function decknix--hub-cycle-age-filter "decknix-hub-age-presets")
        (declare-function decknix--hub-age-visible-p "decknix-hub-age-presets")
        (declare-function decknix--hub-tc-build-for-branch "decknix-hub-teamcity")
        (declare-function decknix--hub-tc-icon "decknix-hub-teamcity")
        (declare-function decknix--hub-deploy-indicator "decknix-hub-teamcity")
        (declare-function decknix--hub-deployed-to-prod-p "decknix-hub-teamcity")
        (declare-function decknix--hub-discover-orgs "decknix-hub-org-filter")
        (declare-function decknix--hub-org-visible-p "decknix-hub-org-filter")
        (declare-function decknix--hub-org-filter-summary "decknix-hub-org-filter")
        (declare-function decknix--hub-task-status-icon "decknix-hub-jira-tasks")
        (declare-function decknix--hub-icon "decknix-hub-ci")
        (declare-function decknix--hub-ci-icon "decknix-hub-ci")
        (declare-function decknix--hub-ci-classify "decknix-hub-ci")
        (declare-function decknix--hub-mention-filter-normalize "decknix-hub-mention-bot")
        (declare-function decknix--hub-mention-filter-label "decknix-hub-mention-bot")
        (declare-function decknix--hub-item-author-p "decknix-hub-mention-bot")
        (declare-function decknix--hub-item-mentioned-p "decknix-hub-mention-bot")
        (declare-function decknix--hub-item-team-requested-p "decknix-hub-mention-bot")
        (declare-function decknix--hub-mention-visible-p "decknix-hub-mention-bot")
        (declare-function decknix--hub-bot-author-p "decknix-hub-mention-bot")
        (declare-function decknix--hub-bot-visible-p "decknix-hub-mention-bot")
        (declare-function decknix--hub-worktree-canonical-repo "decknix-hub-worktree-parse")
        (declare-function decknix--hub-worktree-repo-from-url "decknix-hub-worktree-parse")
        (declare-function decknix--hub-worktree-normalize-path "decknix-hub-worktree-parse")
        (declare-function decknix--hub-worktree-parse-porcelain "decknix-hub-worktree-parse")
        (declare-function decknix--hub-format-age "decknix-hub-icons")
        (declare-function decknix--hub-review-icon "decknix-hub-icons")
        (declare-function decknix--hub-wip-review-icon "decknix-hub-icons")
        (declare-function decknix--hub-activity-icons "decknix-hub-icons")
        (declare-function decknix--hub-wip-reply-icon "decknix-hub-icons")
        (declare-function decknix--hub-pr-status-from-hub "decknix-hub-pr-lookup")
        (declare-function decknix--hub-pr-cache-get "decknix-hub-pr-lookup")

        ;; -- Sidebar transient menu (magit-style ? popup) --
        (require 'transient)

        ;; Single-key exit contract (AGENTS.md): `q'/`C-g' must drop the
        ;; WHOLE transient stack in one press, never one level per press.
        ;; Every prefix binds `q' to `transient-quit-all'; `C-g' defaults
        ;; to `transient-quit-one' in `transient-base-map', so a nested
        ;; submenu would need a `C-g' per level.  Rebind it once here so
        ;; `C-g' fully exits any transient (ours or built-in) in one hit,
        ;; instead of threading a per-prefix `C-g' suffix through all ~11
        ;; prefixes.  Idempotent across `decknix switch' hot-reloads.
        (when (boundp 'transient-base-map)
          (keymap-set transient-base-map "C-g" #'transient-quit-all))

        ;; == Sidebar visibility/filter toggles ==
        ;;
        ;; Source moved out of this heredoc into
        ;; agent-shell/sidebar/decknix-sidebar-toggles.el, packaged as
        ;; `decknix-sidebar-toggles-el' (see the `let' block at the top
        ;; of this module).  The `(require ...)' stays HERE so that
        ;; downstream call sites further down the workspace block
        ;; (sidebar render, transient menus, key bindings) see the
        ;; defvars and toggle commands as soon as they're needed.
        (require 'decknix-sidebar-toggles)

        ;; The toggles transient's DESCRIPTIONS call into this package, and a
        ;; transient evaluates its layout when invoked, so `T' signalled
        ;; (void-function decknix-sidebar-group-mode-label) with the package
        ;; merely on the load-path.  Being a `packageRequires' dependency
        ;; propagates it for byte-compilation; it does not load it.
        (require 'decknix-sidebar-grouping)

        ;; == Sidebar row-level actions (`-at-point' commands) ==
        ;;
        ;; Source moved out of this heredoc into
        ;; agent-shell/sidebar/decknix-sidebar-row-actions.el, packaged
        ;; as `decknix-sidebar-row-actions-el' (see the `let' block at
        ;; the top of this module).  The `(require ...)' stays HERE
        ;; alongside the toggles require so downstream key bindings
        ;; (`a h' / `a u' in the row-action transient) see the commands
        ;; as soon as they're needed.
        (require 'decknix-sidebar-row-actions)

        ;; Pure display helpers extracted from the heredoc:
        ;;   decknix--sidebar-abbreviate-workspace
        ;;   decknix--sidebar-session-age-visible-p
        ;; The age-visible predicate references the heredoc-resident
        ;; `decknix--sidebar-sessions-age-filter' via dynamic resolution.
        ;; PR B.26 also folded the four sidebar render primitives
        ;; (section header + three key-group renderers) into this
        ;; package — they are pure `insert' formatters used by both
        ;; the heredoc and `hub-bulk' to compose the sidebar buffer.
        (require 'decknix-sidebar-format)
        (declare-function decknix--sidebar-abbreviate-workspace "decknix-sidebar-format")
        (declare-function decknix--sidebar-session-age-visible-p "decknix-sidebar-format")
        (declare-function decknix--sidebar-render-section-header "decknix-sidebar-format")
        (declare-function decknix--sidebar-render-top-sections "decknix-sidebar-format")
        (declare-function decknix--sidebar-render-key-group "decknix-sidebar-format")
        (declare-function decknix--sidebar-render-key-group-inline "decknix-sidebar-format")
        (declare-function decknix--sidebar-render-key-groups-side-by-side "decknix-sidebar-format")

        ;; Previous-Sessions list + dedupe (PR B.23) — carries the
        ;; in-memory list mutated by sidebar-state restore and the
        ;; pure dedupe used everywhere a Previous-Sessions list is
        ;; rendered or restored.
        (require 'decknix-sidebar-previous)
        (declare-function decknix--sidebar-previous-dedupe "decknix-sidebar-previous")
        (declare-function decknix--sidebar-previous-history-save    "decknix-sidebar-previous" ())
        (declare-function decknix--sidebar-previous-history-restore "decknix-sidebar-previous" ())
        (defvar decknix--sidebar-previous-history)

        ;; Eager live-sessions persistence — splits "what is alive
        ;; right now" out of `decknix--sidebar-state-file' so the
        ;; idle-timer save no longer clobbers Previous Sessions when
        ;; the live set is empty (e.g. fresh daemon, no buffers
        ;; opened yet).  See the module commentary for the snapshot-
        ;; and-truncate startup contract; the lifecycle hooks below
        ;; (agent-shell-mode-hook for record, kill-buffer-hook for
        ;; forget, kill-emacs-hook for shutdown suppression) are the
        ;; eager update path.
        (require 'decknix-agent-live-sessions)
        (declare-function decknix--live-sessions-record
                          "decknix-agent-live-sessions" (entry))
        (declare-function decknix--live-sessions-forget
                          "decknix-agent-live-sessions" (conv-key sid))
        (declare-function decknix--live-sessions-snapshot-and-truncate
                          "decknix-agent-live-sessions" ())
        (declare-function decknix--live-sessions-dismiss
                          "decknix-agent-live-sessions" (key))
        (declare-function decknix--live-sessions-dismissed-read
                          "decknix-agent-live-sessions" ())
        (declare-function decknix--live-sessions-filter-dismissed
                          "decknix-agent-live-sessions" (entries dismissed))
        (declare-function decknix--live-sessions-entry-key
                          "decknix-agent-live-sessions" (entry))
        (defvar decknix--live-sessions-suppress-write)

        ;; Sidebar tile-cycle helpers (PR B.29) -- moved out of
        ;; the workspace heredoc.  Owns the desired-count defvar,
        ;; the current-count reader, the one-shot apply, the
        ;; interactive cycle command, and the sidebar-refresh
        ;; auto-engage hook.  Persistence (read/write tile-count
        ;; into `decknix--sidebar-state-file') stays in workspace-
        ;; bulk's broader sidebar-state save/restore cluster.
        (require 'decknix-sidebar-tile)
        (declare-function decknix--sidebar-tile-current-count "decknix-sidebar-tile")
        (declare-function decknix--sidebar-tile-apply "decknix-sidebar-tile" (n))
        (declare-function decknix-sidebar-tile-cycle "decknix-sidebar-tile")
        (declare-function decknix--sidebar-maybe-apply-tile-pref "decknix-sidebar-tile")

        ;; Between sections the render may be abandoned for pending input
        ;; (see `decknix--sidebar-paint-checkpoint').  Guarded because the
        ;; paint scheduler is only loaded with the hub.
        (defun decknix--sidebar-render-checkpoint ()
          (when (fboundp 'decknix--sidebar-paint-checkpoint)
            (decknix--sidebar-paint-checkpoint)))
        (declare-function decknix--sidebar-paint-checkpoint "decknix-hub-sidebar-paint" ())

        (advice-add 'agent-shell-workspace-sidebar--render :override
          (lambda ()
            "Render sidebar with hub data, live sessions, saved sessions, and key footer."
            (let* ((buffers (sort (copy-sequence
                                   (seq-filter #'buffer-live-p (agent-shell-buffers)))
                                  (lambda (a b)
                                    (string< (agent-shell-workspace--short-name a)
                                             (agent-shell-workspace--short-name b)))))
                   (selected agent-shell-workspace-sidebar--selected-buffer)
                   (tiled agent-shell-workspace--tiled-buffers)
                   (inhibit-read-only t)
                   (target-line nil)
                   (max-name-width (when buffers
                                     (apply #'max
                                            (mapcar (lambda (buf)
                                                      (length
                                                       (agent-shell-workspace--short-name buf)))
                                                    buffers))))
                   ;; Skip the (potentially expensive) saved-sessions
                   ;; aggregation entirely when the user has hidden the
                   ;; section via the `h' toggle.
                   (saved (when decknix--hub-show-saved-sessions
                            (decknix--sidebar-saved-sessions)))
                   (line-num 0))
              ;; The sidebar is a rendered, read-only VIEW, erased and
              ;; rebuilt every 2s by `decknix--sidebar-idle-tick'.  Undo was
              ;; left enabled on it, so every one of those rebuilds pushed
              ;; insert+delete records that nothing can ever undo.  Measured
              ;; via `memory-report': 1805 characters of text carrying 2356
              ;; undo records, and 8 MiB of buffer memory -- the largest
              ;; non-agent buffer in the image.
              ;;
              ;; Guarded rather than set from a mode hook so it also heals a
              ;; sidebar buffer that already exists, which a hook added after
              ;; the buffer was created would not.
              (unless (eq buffer-undo-list t)
                (buffer-disable-undo))
              ;; Same reasoning: a sidebar opened before the mode hook
              ;; existed still has its line-number gutter.
              (when (and display-line-numbers
                         (fboundp 'decknix-sidebar-layout-setup-buffer))
                (decknix-sidebar-layout-setup-buffer))
              (erase-buffer)

              ;; ── Sections other packages put above everything ──
              ;; Width from the buffer's own window for the reason given at
              ;; `decknix--layout-sidebar-width', which may not be loaded.
              (setq line-num
                    (decknix--sidebar-render-top-sections
                     line-num
                     (max 24 (1- (if (fboundp 'decknix--layout-sidebar-width)
                                     (decknix--layout-sidebar-width)
                                   (let ((win (get-buffer-window (current-buffer) t)))
                                     (if (window-live-p win)
                                         (window-max-chars-per-line win)
                                       48)))))
                     #'decknix--sidebar-render-checkpoint))

              ;; ── Reviews (collapsed by repo) then WIP (my sessions) ──
              ;; Requests folds into Reviews: a PR with no session is a row
              ;; in its repo's group, so "what is asked of me" becomes
              ;; "which of these has nothing on it".
              (if (and (bound-and-true-p decknix-sidebar-layout-enable)
                       (fboundp 'decknix--layout-render-reviews))
                  ;; The SIDEBAR window's width, not the selected one's.
                  ;; `window-width' with no argument answers for whichever
                  ;; window happens to be selected when the render runs --
                  ;; measured 95 against the sidebar's 48 -- so every padded
                  ;; row was 47 columns too wide and its right-hand value sat
                  ;; off-screen.  That is the "numbers pushed out of view".
                  (let ((w (max 24 (1- (decknix--layout-sidebar-width)))))
                    ;; Which board the sidebar is narrowed to, if any, above
                    ;; everything it narrows.
                    (when (fboundp 'decknix--layout-render-focus)
                      (setq line-num (decknix--layout-render-focus line-num w)))
                    ;; No Needs-you section: a session blocked on you is a
                    ;; row in Reviews or WIP, with its question beneath.
                    (decknix--sidebar-render-checkpoint)
                    (setq line-num (decknix--layout-render-reviews line-num w))
                    (decknix--sidebar-render-checkpoint)
                    ;; WIP nests my PRs and worktrees under the session
                    ;; working on them, and puts the rest in Dormant.  The
                    ;; PR-centric `decknix--hub-render-wip' is NOT called:
                    ;; it emits a second heading also called "WIP", so the
                    ;; sidebar showed the name twice with nothing saying
                    ;; which session owned which row.
                    (setq line-num (decknix--layout-render-wip line-num w)))
                ;; ── Previous layout, kept behind the switch ──
                (when (fboundp 'decknix--hub-render-requests)
                  (setq line-num (decknix--hub-render-requests line-num)))
                (when (fboundp 'decknix--hub-render-wip)
                  (setq line-num (decknix--hub-render-wip line-num))))

              (decknix--sidebar-render-checkpoint)

              ;; ── Repos: sync failures needing attention ──
              (when (fboundp 'decknix--repo-sync-render)
                (setq line-num (decknix--repo-sync-render line-num)))

              ;; ── Hub: status hint when no data ──
              (when (fboundp 'decknix--hub-render-status-hint)
                (setq line-num (decknix--hub-render-status-hint line-num)))

              (decknix--sidebar-render-checkpoint)

              ;; ── Tasks: Jira in progress / to pick up, chores, issues ──
              ;; The session-first layout's grouped section; the previous
              ;; layout keeps its flat Jira list.
              (if (and (bound-and-true-p decknix-sidebar-layout-enable)
                       (fboundp 'decknix--layout-render-tasks))
                  (setq line-num (decknix--layout-render-tasks
                                  line-num (max 24 (1- (decknix--layout-sidebar-width)))))
                (when (fboundp 'decknix--hub-render-tasks)
                  (setq line-num (decknix--hub-render-tasks line-num))))

              (decknix--sidebar-render-checkpoint)

              ;; ── Tokens: remaining quota per model account ──
              (when (and (bound-and-true-p decknix-sidebar-layout-enable)
                         (fboundp 'decknix--layout-render-tokens))
                (setq line-num (decknix--layout-render-tokens
                                line-num (max 24 (1- (decknix--layout-sidebar-width))))))

              ;; Pre-warm: kick off async fetches for all linked PRs
              ;; before rendering so they run concurrently rather than
              ;; being triggered sequentially as render encounters each PR.
              (when (and (boundp 'decknix--hub-expand-prs)
                         decknix--hub-expand-prs
                         (fboundp 'decknix--hub-pr-fetch-async))
                (dolist (buf buffers)
                  (when (buffer-live-p buf)
                    (let ((ck (with-current-buffer buf
                                (decknix--agent-current-conv-key))))
                      (when ck
                        (dolist (pr (decknix--agent-linked-prs ck))
                          (let ((url (decknix--agent-pr-url-accessor pr "url")))
                            (when url
                              ;; Only fetch if not already in hub data or cache
                              (unless (or (decknix--hub-pr-status-from-hub url)
                                          (decknix--hub-pr-cache-get url))
                                (decknix--hub-pr-fetch-async url))))))))))

              ;; Write linked-prs.json so the hub daemon can poll
              ;; deploy status for linked PR branches (not just WIP).
              (when (fboundp 'decknix--hub-write-linked-prs)
                (decknix--hub-write-linked-prs))

              ;; ── Live Sessions ──
              ;; Skipped under the session-first layout: every live session is
              ;; already accounted for above -- my own in WIP, review sessions
              ;; by the Reviews row of the PR they cover (listed individually
              ;; only where two share one PR).  Rendering Live as well listed
              ;; 32 sessions a third time.
              (if (bound-and-true-p decknix-sidebar-layout-enable)
                  line-num
              (if (fboundp 'decknix--sidebar-render-live-sessions)
                  (setq line-num
                        (decknix--sidebar-render-live-sessions
                         line-num buffers selected tiled max-name-width))
                (decknix--sidebar-render-section-header
                 (format "Live (%d)" (length buffers))
                 'live)
                (setq line-num (1+ line-num))
                (if (null buffers)
                    (progn
                      (insert (propertize "  (none)" 'face 'font-lock-comment-face) "\n")
                      (setq line-num (1+ line-num)))
                  (dolist (buf buffers)
                    (let* ((agent-icon (agent-shell-workspace--agent-icon buf))
                           (status (agent-shell-workspace--track-status
                                    buf (agent-shell-workspace--buffer-status buf)))
                           (status-face (agent-shell-workspace--status-face status))
                           (short-name (agent-shell-workspace--short-name buf))
                           (tile-indicator (if (memq buf tiled) " ▫" ""))
                           (display-face (if (string= status "finished") "cyan" status-face))
                           (logo-box (agent-shell-workspace--make-logo-box
                                      agent-icon display-face))
                           (name-box (agent-shell-workspace--make-name-box
                                      short-name display-face max-name-width))
                           (name-box-styled
                            (if (string= status "waiting")
                                (propertize name-box 'face '(:background "#3a1515"))
                              name-box))
                           (selection-indicator (if (eq buf selected) ">" " "))
                           ;; PR badge (collapsed) — get conv-key for this buffer
                           (buf-conv-key
                            (with-current-buffer buf
                              (decknix--agent-current-conv-key)))
                           (pr-badge (if buf-conv-key
                                         (decknix--hub-pr-badge buf-conv-key)
                                       ""))
                           (attention-icons
                            (if buf-conv-key
                                (decknix--hub-session-attention-icons buf-conv-key)
                              ""))
                           (progress-badge
                            (if (and decknix--sidebar-show-progress
                                     buf-conv-key
                                     (fboundp 'decknix-progress--sidebar-badge))
                                (decknix-progress--sidebar-badge buf-conv-key)
                              ""))
                           (line (concat selection-indicator " "
                                        logo-box name-box-styled tile-indicator
                                        pr-badge attention-icons progress-badge)))
                      (setq line-num (1+ line-num))
                      (when (eq buf selected)
                        (setq target-line line-num))
                      (setq line (propertize line
                                            'agent-shell-workspace-buffer buf))
                      (insert line "\n")
                      ;; Expanded PR lines when toggle is on — grouped by repo
                      (when (and decknix--hub-expand-prs buf-conv-key)
                        (setq line-num
                              (+ line-num
                                 (decknix--hub-render-session-prs
                                  buf-conv-key decknix--hub-expand-prs)))))))))

              ;; ── Previous sessions (greyed-out, from last exit) ──
              (when (fboundp 'decknix--sidebar-render-previous-sessions)
                (setq line-num
                      (decknix--sidebar-render-previous-sessions line-num)))

              ;; ── Saved Sessions (grouped by workspace, merged by display name) ──
              (when saved
                (insert "\n")
                (setq line-num (1+ line-num)) ;; blank line
                (let* ((age-label (decknix--sidebar-sessions-age-label))
                       (age-active (and decknix--sidebar-sessions-age-filter
                                        (not (string= age-label "all"))))
                       (title (concat
                               (format "Sessions (%d)" (length saved))
                               (when age-active
                                 (propertize (format "  [age: %s]" age-label)
                                             'face 'font-lock-constant-face)))))
                  (decknix--sidebar-render-section-header title 'sessions))
                (setq line-num (1+ line-num)) ;; section header
                ;; Group by ABBREVIATED workspace name so differently-stored
                ;; paths (~/Code/foo vs /Users/x/Code/foo) merge under one heading
                (let ((by-ws (make-hash-table :test 'equal))
                      (ws-order nil))
                  (dolist (entry saved)
                    (let* ((raw-ws (nth 1 entry))
                           (ws-label (if raw-ws
                                         (decknix--sidebar-abbreviate-workspace raw-ws)
                                       "unknown"))
                           (existing (gethash ws-label by-ws)))
                      (unless existing
                        (push ws-label ws-order))
                      (puthash ws-label (append existing (list entry)) by-ws)))
                  ;; Render each workspace group (order preserved from data, newest first)
                  (dolist (ws-label (nreverse ws-order))
                    ;; Workspace sub-header — propertized with the workspace
                    ;; name so the unified dispatcher (specs/sidebar-ret.md
                    ;; §3.2.4) can offer the workspace transient on RET.
                    (insert (propertize (format "  %s" ws-label)
                                       'face 'font-lock-type-face
                                       'decknix-sidebar-workspace ws-label)
                            "\n")
                    (setq line-num (1+ line-num))
                    ;; Sessions under this workspace
                    (dolist (entry (gethash ws-label by-ws))
                      (let* ((name (nth 0 entry))
                             (conv-key (nth 2 entry))
                             (session (nth 3 entry))
                             (modified (nth 4 entry))
                             (live-p (nth 5 entry))
                             (hidden-p (and conv-key
                                            (decknix--agent-conversation-hidden-p
                                             conv-key)))
                             (tags (when conv-key
                                     (decknix--agent-tags-for-conv-key conv-key)))
                             (time-str (if modified
                                           (decknix--agent-session-time-compact modified)
                                         ""))
                             ;; Build display string based on mode
                             (label (pcase decknix--sidebar-display-mode
                                      ('tags
                                       (if tags
                                           (string-join tags "/")
                                         (or name "?")))
                                      ('both
                                       (if tags
                                           (format "%s %s"
                                                   (string-join tags "/")
                                                   (propertize
                                                    (format "(%s)" (or name ""))
                                                    'face 'font-lock-comment-face))
                                         (or name "?")))
                                      (_ (or name "?"))))  ;; 'name mode
                             ;; Dim hidden sessions with 👻 prefix
                             (label (if hidden-p
                                        (propertize (format "👻 %s" label)
                                                    'face 'shadow)
                                      label))
                             (progress-badge
                              (if (and decknix--sidebar-show-progress
                                       conv-key
                                       (fboundp 'decknix-progress--sidebar-badge))
                                  (decknix-progress--sidebar-badge conv-key)
                                ""))
                             (display (format "  %4s %s%s"
                                              (propertize time-str
                                                          'face 'font-lock-comment-face)
                                              label
                                              progress-badge))
                             (with-props
                              (propertize display
                                          'decknix-sidebar-saved-session session
                                          'decknix-sidebar-saved-conv-key conv-key
                                          'decknix-sidebar-saved-workspace (nth 1 entry)
                                          'decknix-sidebar-saved-live live-p)))
                        ;; Dim the whole row when the conversation is already
                        ;; live elsewhere — the Live section above owns the
                        ;; actionable signal; this row is just recent-context.
                        (insert (if live-p
                                    (propertize with-props 'face 'shadow)
                                  with-props)
                                "\n")
                        (setq line-num (1+ line-num)))))))

              ;; ── Key help footer ──
              (decknix--sidebar-render-footer)

              ;; Restore cursor
              (goto-char (point-min))
              (when target-line
                (forward-line (1- target-line))))))

        ;; -- Sidebar goto: handle hub items, live, and saved sessions --
        (advice-add 'agent-shell-workspace-sidebar-goto :around
          (lambda (orig-fn)
            "Open hub URL, live buffer, or resume saved session at point."
            (let ((hub-url (get-text-property
                            (line-beginning-position)
                            'decknix-hub-url))
                  (hub-type (get-text-property
                              (line-beginning-position)
                              'decknix-hub-type))
                  (hub-repo (get-text-property
                              (line-beginning-position)
                              'decknix-hub-repo))
                  (hub-number (get-text-property
                                (line-beginning-position)
                                'decknix-hub-number))
                  (prev (get-text-property
                          (line-beginning-position)
                          'decknix-previous-session))
                  (saved (get-text-property
                          (line-beginning-position)
                          'decknix-sidebar-saved-session)))
              (cond
               ;; Any hub item: open URL in xwidget-webkit or browser
               ;; (primary action).  The action menu now lives behind RET
               ;; via `decknix-sidebar-ret' (#123); this advice path runs
               ;; for M-RET / mouse-click / picker primary-action callers
               ;; and is intentionally menu-free so the primary action is
               ;; always a single open.  hub-type/-repo/-number are kept
               ;; in the binding above so future advice consumers retain
               ;; the row context without re-fetching properties.
               (hub-url
                (ignore hub-type hub-repo hub-number)
                (decknix--open-url hub-url))
               ;; Previous session: restore it and focus
               (prev
                (decknix--sidebar-restore-previous-session prev t))
               ;; Saved session
               (saved
                  ;; Resume saved session
                  (let* ((conv-key (get-text-property
                                    (line-beginning-position)
                                    'decknix-sidebar-saved-conv-key))
                         (workspace (get-text-property
                                     (line-beginning-position)
                                     'decknix-sidebar-saved-workspace))
                         (session-id (alist-get 'sessionId saved))
                         (name (decknix--agent-session-display-name saved)))
                    (when session-id
                      ;; If no workspace, prompt
                      (unless workspace
                        (setq workspace
                              (read-directory-name "Workspace: " nil nil t)))
                      ;; Select main window so resume captures it as target
                      (let ((main (window-main-window (selected-frame))))
                        (when (and main (window-live-p main))
                          (select-window main)))
                      (let ((conv-key (decknix--agent-session-conv-key saved)))
                        (decknix--agent-session-resume
                         session-id
                         decknix-agent-session-history-count
                         name workspace conv-key)))))
               ;; Default: live buffer
               (t (funcall orig-fn))))))

        (add-hook 'agent-shell-workspace-sidebar-mode-hook
          (lambda ()
            (setq header-line-format
                  '(:eval
                    (let* ((live (length (seq-filter #'buffer-live-p
                                                     (agent-shell-buffers))))
                           (saved-count (decknix--sidebar-saved-count))
                           ;; Read from the observation table, which the
                           ;; render and idle tick keep current: computing
                           ;; states here would run on every redisplay.
                           (need (if (fboundp 'decknix-attention-count)
                                     (car (decknix-attention-count))
                                   0)))
                        (decknix--sidebar-header-line
                         (concat
                          (if (> need 0)
                              (propertize (format " %s%d need you ·"
                                                  decknix-attention-glyph need)
                                          'face (if (facep 'decknix-attention-face)
                                                    'decknix-attention-face
                                                  'warning))
                            "")
                          (propertize
                           (format " %d live · ◦%d saved" live saved-count)
                           'face 'font-lock-keyword-face))
                         decknix-sidebar-header-hints
                         (let ((win (get-buffer-window (current-buffer))))
                           (if (window-live-p win) (window-width win) 48))))))))

        ;; -- Robust sidebar buffer-at-point lookup ---------------------------
        ;; Upstream `--buffer-at-point' reads the text property at
        ;; `line-beginning-position' in `(current-buffer)'.  That assumes the
        ;; sidebar window is selected when the function runs.  Our action
        ;; transients (a, T, RET menus) are launched via
        ;; `decknix--sidebar-call-transient', which deliberately switches to
        ;; the main window first so transient menus and any windows their
        ;; suffixes spawn render in the main area instead of trying to split
        ;; the dedicated sidebar window.  After that switch, every suffix
        ;; that calls `--buffer-at-point' would look up the property in the
        ;; main window's buffer (scratch / agent buffer) and find none —
        ;; surfacing as "No live agent buffer at point" on `a a', `a k',
        ;; `a r', etc.  Override to always read from the sidebar buffer
        ;; itself; buffer-local point is preserved per-buffer regardless of
        ;; which window is currently selected, so the lookup still hits the
        ;; row the user navigated to before invoking the transient.
        (advice-add 'agent-shell-workspace-sidebar--buffer-at-point :override
          (lambda ()
            "Return the agent buffer for the sidebar row at point.
        Robust to being called from outside the sidebar window."
            (let ((sidebar-buf
                   (get-buffer agent-shell-workspace-sidebar-buffer-name)))
              (when (buffer-live-p sidebar-buf)
                (with-current-buffer sidebar-buf
                  ;; The session-first layout names its session by
                  ;; buffer NAME too; without the fallback `a k', `v' and
                  ;; RET all refused a WIP row.
                  (if (fboundp 'decknix-layout-buffer-at)
                      (or (decknix-layout-buffer-at (point))
                          (decknix-layout-buffer-at (line-beginning-position)))
                    (or (get-text-property (point) 'agent-shell-workspace-buffer)
                        (get-text-property (line-beginning-position)
                                           'agent-shell-workspace-buffer))))))))

        ;; -- Fix sidebar kill: upstream uses comint-send-eof which calls
        ;; comint-send-input, searching for the prompt regexp.  If the prompt
        ;; isn't at point (process dead, mid-output, duplicate buffer), the
        ;; search fails with "Search failed: Auggie> ".
        ;; Use process-send-eof directly (bypasses comint's prompt search)
        ;; and fall back to kill-process if that also fails.
        (advice-add 'agent-shell-workspace-sidebar-kill :override
          (lambda ()
            "Kill the agent-shell process at point (robust, no prompt search)."
            (interactive)
            (let ((buffer (agent-shell-workspace-sidebar--buffer-at-point)))
              (unless (and buffer (buffer-live-p buffer))
                (user-error "No live agent buffer at point"))
              (when (yes-or-no-p
                     (format "Kill agent-shell process in %s? "
                             (buffer-name buffer)))
                (let ((proc (get-buffer-process buffer)))
                  (when (and proc (process-live-p proc))
                    (condition-case nil
                        (process-send-eof proc)
                      (error
                       ;; process-send-eof can fail if pipe is broken
                       (ignore-errors (kill-process proc)))))
                  (message "Killed agent-shell process in %s"
                           (buffer-name buffer)))
                (run-with-timer 0.1 nil
                                #'agent-shell-workspace-sidebar-refresh)))))

        ;; -- Buffer isolation fix: allow transient buffers in the Agents tab --
        ;; The upstream agent-shell-workspace has buffer isolation that
        ;; redirects non-agent buffers out of the Agents tab (switches to
        ;; the previous tab).  Transient's ` *transient*' buffer fails the
        ;; agent-buffer-p check, causing the tab to switch away — which
        ;; looks like the sidebar "collapsing".  Fix: extend the predicate
        ;; to recognize transient and completion buffers as legitimate.
        (advice-add 'agent-shell-workspace--agent-buffer-p :around
          (lambda (orig-fn buffer)
            "Also recognize transient/completion buffers as agent-tab-safe."
            (or (funcall orig-fn buffer)
                (when (and buffer (buffer-live-p buffer))
                  (let ((name (buffer-name buffer)))
                    (or (string-match-p "\\` \\*transient\\*" name)
                        (string-match-p "\\` \\*Transient" name)
                        (string-match-p "\\*Completions\\*" name)))))))



        ;; -- Bind keys in sidebar mode --
        ;; Override upstream keys: r, w, a now serve section navigation
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "r") #'decknix-sidebar-goto-requests)
        ;; `N' starts a session for the row at point -- a repo, worktree or
        ;; PR -- with its workspace seeded and tags suggested.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "N") #'decknix-sidebar-launch-session)
        ;; Upstream `k' sends EOF to the buffer's process, which under
        ;; brokering is only the socat client: the agent survives and the
        ;; next start reattaches it.  Discard stops the broker instead; the
        ;; process-only kill stays on `a K'.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "k") #'decknix-sidebar-discard-at-point)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "w") #'decknix-sidebar-goto-wip)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "l") #'decknix-sidebar-goto-live)
        ;; `o' (older sessions) restores a previous session: `p' now pairs
        ;; with `n' to move between rows, as on the Review Board.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "o") #'decknix-sidebar-goto-previous)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "n") #'decknix-layout-next-row)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "p") #'decknix-layout-prev-row)
        ;; `j' moves to the next session needing you, `J' goes to it.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "j") #'decknix-layout-goto-next-attention)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "J") #'decknix-layout-jump-next-attention)
        ;; `i' shows what the session at point is asking, as on the Review Board.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "i") #'decknix-layout-inspect)
        ;; `y' / `1'-`9' answer it, as on the Review Board: always after a
        ;; confirmation naming the session and the exact text sent.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "y") #'decknix-layout-reply)
        (dotimes (i 9)
          (define-key agent-shell-workspace-sidebar-mode-map
            (kbd (number-to-string (1+ i))) #'decknix-layout-reply))
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "a") (lambda () (interactive)
                      (decknix--sidebar-call-transient #'decknix-sidebar-actions)))

        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "?") (lambda () (interactive)
                      (decknix--sidebar-call-transient #'decknix-sidebar-transient)))
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "h") (lambda () (interactive)
                      (decknix--sidebar-call-transient #'decknix-sidebar-transient)))
        ;; L = what every glyph and colour means
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "L") #'decknix-sidebar-legend)
        ;; D = cycle hub display layout (A full → B scoped → C label → D minimal)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "D") #'decknix-sidebar-toggle-hub-display-mode)

        ;; T = toggles transient (sectioned: Global, Requests, Live, WIP)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "T") (lambda () (interactive)
                      (decknix--sidebar-call-transient
                       #'decknix-sidebar-toggles-transient)))
        ;; These three once sat INSIDE the `T' lambda above, so they were
        ;; only bound after `T' had been pressed once in the session.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "G") 'decknix-repo-sync-row-action)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "TAB") 'decknix-layout-toggle-expand)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "A") 'decknix-layout-toggle-attention-only)
        ;; Same key as the sub-agents entry in the `T' toggles menu.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "K") 'decknix-sidebar-toggle-finished-subagents)
        ;; `F' focuses the sidebar on one board (a pilot, a hackathon); `F'
        ;; again clears it, `C-u F' switches.  Free here: upstream binds no
        ;; `F', and the `T' menu's `F' is local to that transient.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "F") 'decknix-board-focus)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "s") (lambda () (interactive)
                      (decknix--sidebar-call-transient #'decknix-sidebar-sessions)))

        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "v") #'decknix-sidebar-review-at-point)

        ;; H = cross-repo worktree hygiene (prune / clean)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "H") #'decknix-worktree-hygiene)

        ;; RET = action menu transient for the row at point (#123).
        ;; M-RET (and C-u RET) = primary action — opens the row's URL in
        ;; xwidget/EWW for hub rows, or defers to the existing handler for
        ;; sessions and headers.  Both <return> and RET are bound because
        ;; tty-style RET and GUI-style <return> are distinct events.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "RET") #'decknix-sidebar-ret)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "<return>") #'decknix-sidebar-ret)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "M-RET") #'decknix-sidebar-primary-action)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "M-<return>") #'decknix-sidebar-primary-action)

        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "R") #'decknix-sidebar-open-review-menu)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "W") #'decknix-sidebar-open-worktree-menu)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "S") #'decknix-sidebar-open-session-menu)

        ;; Save on exit, restore after all modules are loaded.
        ;; The restore must run AFTER all defvars — hub variables like
        ;; decknix--hub-age-filter and upstream agent-shell-workspace vars
        ;; are defined later in the config.  Using emacs-startup-hook
        ;; ensures everything is bound before we try to set values.
        (add-hook 'kill-emacs-hook #'decknix--sidebar-state-save)
        (add-hook 'kill-emacs-hook #'decknix--sidebar-previous-sessions-save)
        (add-hook 'kill-emacs-hook #'decknix--sidebar-previous-history-save)
        (add-hook 'kill-emacs-hook #'decknix--hub-worktree-clone-map-save)
        (add-hook 'emacs-startup-hook #'decknix--sidebar-state-restore)
        ;; Restore history before the snapshot (priority 80) so the
        ;; snapshot at priority 100 can prepend to the existing ring.
        (add-hook 'emacs-startup-hook
                  #'decknix--sidebar-previous-history-restore
                  80)
        ;; Restore the persisted Previous Sessions list (priority 90)
        ;; BEFORE the snapshot at 100.  A daemon kickstart (or any cold
        ;; start where the previous run left no live sessions) yields an
        ;; empty live file; `decknix--sidebar-snapshot-previous-from-live'
        ;; deliberately keeps "whatever the priority-90 restore set" in
        ;; that case (see its docstring).  Without this hook the restore
        ;; never ran on a fresh daemon start — only on hot-reload — so the
        ;; Previous section went blank after `launchctl kickstart' even
        ;; though the cached list was on disk.
        (add-hook 'emacs-startup-hook
                  #'decknix--sidebar-previous-sessions-restore
                  90)
        ;; Reap orphaned ACP bridge processes left by prior daemons (#3):
        ;; a `decknix switch' kills the old daemon, but its node bridges
        ;; re-parent to init (ppid 1) and pile up across switches, burning
        ;; CPU/RAM.  Run once, a few seconds after this fresh daemon is up
        ;; (idle-deferred so it never blocks startup); it only ever sees
        ;; TRULY orphaned (ppid=1) bridges, never a live daemon's children.
        (declare-function decknix-agent-reap-orphaned-bridges
                          "decknix-agent-shell-main-session" (&optional verbose))
        (add-hook 'emacs-startup-hook
                  (lambda ()
                    (run-with-idle-timer
                     8 nil #'decknix-agent-reap-orphaned-bridges)))
        ;; Restore the worktree clone map early (priority 70) to avoid
        ;; blocking the first sidebar render with git process calls.
        (add-hook 'emacs-startup-hook
                  #'decknix--hub-worktree-clone-map-restore
                  70)
        ;; Also save+restore around a hot-reload (`decknix switch').
        ;; `deckmacs-reload' force-unloads then reloads every decknix-*
        ;; feature; unload-feature unbinds defvar'd variables, so the
        ;; defvar forms on reload reset them to defaults (tile-count → 0,
        ;; display modes → nil, Requests CI/bot/mention/age filters → their
        ;; defaults, etc.).  emacs-startup-hook does not re-fire on a
        ;; hot-reload so we use the deckmacs reload hooks instead.
        ;; CRITICAL: the *pre*-reload save must run before the unload so the
        ;; user's current toggle values are on disk for the post-reload
        ;; restore to recover — without it the restore can only reload
        ;; whatever the 30 s idle-timer / kill-emacs last wrote, silently
        ;; reverting any toggle changed since.  Symbol-forms dedupe the
        ;; hooks across repeated reloads.
        (when (boundp 'deckmacs-pre-reload-hook)
          (add-hook 'deckmacs-pre-reload-hook #'decknix--sidebar-state-save)
          (add-hook 'deckmacs-pre-reload-hook #'decknix--sidebar-previous-sessions-save)
          (add-hook 'deckmacs-pre-reload-hook #'decknix--sidebar-previous-history-save)
          (add-hook 'deckmacs-pre-reload-hook #'decknix--hub-worktree-clone-map-save))
        (when (boundp 'deckmacs-post-reload-hook)
          (add-hook 'deckmacs-post-reload-hook #'decknix--sidebar-state-restore)
          (add-hook 'deckmacs-post-reload-hook #'decknix--sidebar-previous-sessions-restore)
          (add-hook 'deckmacs-post-reload-hook #'decknix--sidebar-previous-history-restore)
          (add-hook 'deckmacs-post-reload-hook #'decknix--hub-worktree-clone-map-restore))
        ;; Freeze the prior run's live set as this run's Previous
        ;; Sessions list and reset the live file to empty so eager
        ;; lifecycle hooks rebuild it from zero.  Runs after restore
        ;; so the legacy migration path (lifting `previous-sessions'
        ;; out of `sidebar-state.el' on first start after deploy)
        ;; can read the legacy field before it stops being written.
        (add-hook 'emacs-startup-hook
                  #'decknix--sidebar-snapshot-previous-from-live
                  100)
        ;; Suppress live-sessions writes during shutdown.  Without
        ;; this, the buffer-kill cascade triggered by `kill-emacs'
        ;; would call `decknix--sidebar-forget-buffer-as-live' for
        ;; every live buffer and erase the file the next start needs
        ;; to read as Previous.  Depth 90 ensures this runs AFTER the
        ;; depth-0 saves (`sidebar-state-save', `previous-sessions-save')
        ;; so those saves complete before the flag is set — otherwise
        ;; suppress-write (added without depth=prepend) would block the
        ;; saves themselves, leaving the files stale.  Buffer killing
        ;; happens after ALL kill-emacs-hook entries complete, so the
        ;; flag is still set before the cascade begins.
        (add-hook 'kill-emacs-hook
                  (lambda ()
                    (setq decknix--live-sessions-suppress-write t))
                  90)

        ;; Periodic idle-timer save so toggle state survives
        ;; force-quit / daemon crashes.  `kill-emacs-hook' alone
        ;; loses everything when the daemon locks up and is force-killed,
        ;; which means user-set toggles like `decknix--hub-expand-prs'
        ;; silently revert on next start.  The 30 s idle threshold keeps
        ;; this out of the hot path during active use; repeat=t fires once
        ;; per idle period, not every 30 s of idleness.
        ;; Idempotent across hot-reloads.  `decknix switch' runs
        ;; `deckmacs-reload', which re-evaluates this heredoc's
        ;; top-level forms (see AGENTS.md).  Without cancelling the
        ;; prior timer first, every switch leaks another idle-save
        ;; timer; they all fire together on the next idle period and
        ;; peg CPU with N redundant file writes.
        (defvar decknix--sidebar-state-save-timer nil
          "Idle timer that periodically persists sidebar + previous-session state.")
        (defun decknix--sidebar-idle-persist-state ()
          "Persist sidebar, previous-session and history state when changed."
          (decknix--sidebar-state-write--flush)
          (decknix--sidebar-previous-sessions-save)
          (decknix--sidebar-previous-history-save))
        (when (timerp decknix--sidebar-state-save-timer)
          (cancel-timer decknix--sidebar-state-save-timer))
        (setq decknix--sidebar-state-save-timer
              (run-with-idle-timer 30 t #'decknix--sidebar-idle-persist-state))

        ;; Bind 'P' to restore all previous sessions, 'z' to cycle WIP detail
        ;; mode (active -> actionable -> all), and 'e' to toggle engine badges.
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "P") #'decknix--sidebar-restore-all-previous)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "z") #'decknix-layout-cycle-wip-detail)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "e") #'decknix-layout-toggle-engine-badge)
        (define-key agent-shell-workspace-sidebar-mode-map
          (kbd "L") #'decknix-layout-toggle-compact-team-lanes)
      ''
      + optionalString cfg.hub.enable ''

        ;; == Hub: surface decknix-hub data in the sidebar ==
        ;; Reads per-adapter JSON files from ~/.config/decknix/hub/ and
        ;; renders Requests (PR reviews) and WIP (my PRs) sections above
        ;; Live sessions.  A file-notify watcher triggers sidebar refresh
        ;; automatically when any hub file changes — zero polling from Emacs.
        ;;
        ;; The 167 declarations that build this surface (data layer, JSON
        ;; readers, refresh + watcher, transients, render functions for
        ;; Requests / WIP / Linked PRs / Linked Repos / Tasks / Sessions,
        ;; row-action menu transients, etc.) live in the in-tree package
        ;; `decknix-agent-shell-hub-el' (PR B-Bulk.2).  Side-effects that
        ;; depend on heredoc-resident runtime state (cache restores, the
        ;; file-notify watcher start, advice on
        ;; `agent-shell-workspace-sidebar-refresh', and the seven
        ;; `(require 'decknix-hub-...)' calls for already-extracted helper
        ;; modules whose load-order matters) stay HERE, immediately after
        ;; the bulk require so symbols resolve at byte-compile time and
        ;; the original load-order semantics are preserved.
        (require 'decknix-agent-shell-hub)
        (declare-function decknix--hub-worktree-clone-map-save "decknix-agent-shell-hub")
        (declare-function decknix--hub-worktree-clone-map-restore "decknix-agent-shell-hub")



        ;; Load initial data and start watching.  Wrapped in
        ;; `condition-case' so an error here NEVER aborts `default.el'
        ;; mid-load: on `deckmacs-reload' a surviving stale `:after'
        ;; advice on `decknix--hub-refresh-reviews' (registered from
        ;; the previous daemon lifetime, pointing at a now-void
        ;; `decknix-*' advice fn) would raise `void-function' here and
        ;; skip every `(require ...)' below, leaving the daemon with
        ;; a half-loaded feature set.  The strip helper in deckmacs.nix
        ;; (`deckmacs--strip-stale-decknix-advice') is the primary
        ;; guard; this is belt-and-braces for any advice pattern the
        ;; helper's `decknix-' prefix / `fboundp' filter can't catch.
        (condition-case err
            (progn
              (decknix--hub-refresh-all)
              (decknix--hub-start-watcher))
          (error
           (message "decknix: initial hub-refresh failed on load (continuing): %s"
                    (error-message-string err))))

        ;; == Auto-review: optionally auto-dispatch review sessions ==
        ;; The whole feature (4-state cycle, action classifier,
        ;; per-workspace command resolver, dedup, dispatch glue, cycle
        ;; command + footer label) lives in the carved
        ;; `decknix-auto-review-el'; its orchestration defuns
        ;; forward-declare the hub / main-link helpers they call.  Only
        ;; the advice wiring stays here (a side-effect, per AGENTS.md
        ;; Rule 2): scan hub reviews on every reviews refresh so newly
        ;; arrived mentioned PRs auto-dispatch.  Default state is `off',
        ;; so nothing fires until the user opts in via the `T' toggles
        ;; transient (Requests -> auto-review, key `A').
        (require 'decknix-auto-review)
        (advice-add 'decknix--hub-refresh-reviews :after
                    #'decknix-auto-review--maybe-dispatch)
        ;; A clone starting, finishing or failing changes a row's text.
        (add-hook 'decknix-review-clone-state-change-hook
                  #'decknix-review-board-schedule-refresh)

        ;; == Session watches (session-watch spec, step 2: notify only) ==
        ;; A session that says "I'll report when the build lands" cannot --
        ;; an agent does nothing between turns.  So you register a watch on
        ;; a PR's CI, the hub tick evaluates it, and it NOTIFIES + clears
        ;; when checks finish.  The session shows `watching' meanwhile.
        (require 'decknix-session-watch)
        (declare-function decknix-session-watch-load "decknix-session-watch")
        (declare-function decknix-session-watch-add "decknix-session-watch" (conv-key pr-key condition baseline-ci))
        (declare-function decknix-session-watch-remove "decknix-session-watch" (conv-key))
        (declare-function decknix-session-watch-for-conv-key "decknix-session-watch" (conv-key))
        (declare-function decknix-session-watch-evaluate "decknix-session-watch" (ci-fn live-conv-keys notify-fn))
        (declare-function decknix-session-watch-status "decknix-session-watch" (raw-status has-watch))
        (defvar decknix-session-watches)
        (decknix-session-watch-load)

        (defun decknix--session-watch-ci-for-pr-key (pr-key)
          "Return the current CI status string for PR-KEY (`repo#number'), or nil.
Reads the live reviews feed, the same source the board and auto-review use."
          (when (and (stringp pr-key) (string-match "\\`\\(.*\\)#\\([0-9]+\\)\\'" pr-key))
            (let* ((repo (match-string 1 pr-key))
                   (num (string-to-number (match-string 2 pr-key)))
                   (items (and (boundp 'decknix--hub-reviews)
                               (alist-get 'items decknix--hub-reviews)))
                   (item (seq-find
                          (lambda (i)
                            (and (equal num (alist-get 'number i))
                                 (let ((r (alist-get 'repo i)))
                                   (or (equal r repo)
                                       (equal (car (last (split-string (or r "") "/"))) repo)))))
                          items)))
              (and item (or (alist-get 'ci-status item)
                            (and (fboundp 'decknix--hub-ci-status-of)
                                 (decknix--hub-ci-status-of item)))))))

        (defun decknix--session-watch-live-conv-keys ()
          "Conv-keys of every live agent-shell session."
          (delq nil
                (mapcar (lambda (b)
                          (and (buffer-live-p b)
                               (buffer-local-value 'decknix--agent-conv-key b)))
                        (and (fboundp 'agent-shell-buffers) (agent-shell-buffers)))))

        (defun decknix--session-watch-notify (watch)
          "Tell the user WATCH fired, and refresh the surfaces that show it."
          (let* ((pr (alist-get 'pr-key watch))
                 (ci (decknix--session-watch-ci-for-pr-key pr)))
            (message "[watch] %s checks finished: %s" pr (or ci "?")))
          (when (fboundp 'agent-shell-workspace-sidebar-refresh)
            (ignore-errors (agent-shell-workspace-sidebar-refresh)))
          (when (fboundp 'decknix-review-board-refresh)
            (ignore-errors (decknix-review-board-refresh))))

        (defun decknix--session-watch-tick (&rest _)
          "Hub-tick entry: evaluate every watch against the fresh feed."
          (when decknix-session-watches
            (ignore-errors
              (decknix-session-watch-evaluate
               #'decknix--session-watch-ci-for-pr-key
               (decknix--session-watch-live-conv-keys)
               #'decknix--session-watch-notify))))
        (advice-add 'decknix--hub-refresh-reviews :after
                    #'decknix--session-watch-tick)

        ;; `watching' status: added after net-error so it is outermost, but
        ;; safe there because `decknix-session-watch-status' refines ONLY a
        ;; settled `ready'/`finished' -- it never masks `working', `asking',
        ;; `waiting', `killed' or a dead-link status.
        (defun decknix--session-watch-status-advice (orig buffer &rest args)
          (let ((raw (apply orig buffer args)))
            (if (and (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (let ((ck (bound-and-true-p decknix--agent-conv-key)))
                         (and ck (decknix-session-watch-for-conv-key ck)))))
                (decknix-session-watch-status raw t)
              raw)))
        (with-eval-after-load 'agent-shell-workspace
          (advice-add 'agent-shell-workspace--buffer-status :around
                      #'decknix--session-watch-status-advice))

        (defun decknix-agent-watch-checks ()
          "Watch THIS session's PR: notify when its CI finishes, show `watching'."
          (interactive)
          (let* ((ck (and (fboundp 'decknix--agent-current-conv-key)
                          (decknix--agent-current-conv-key)))
                 (prs (and ck (fboundp 'decknix--agent-review-prs-for-conv-key)
                           (ignore-errors (decknix--agent-review-prs-for-conv-key ck))))
                 (pr (cond ((null prs) nil)
                           ((= 1 (length prs)) (car prs))
                           (t (completing-read "Watch which PR: " prs nil t)))))
            (cond
             ((not ck) (user-error "No conversation for this buffer"))
             ((not pr) (user-error "This session has no PR to watch"))
             (t (decknix-session-watch-add
                 ck pr 'checks-complete (decknix--session-watch-ci-for-pr-key pr))
                (message "Watching %s -- will notify when checks finish" pr)
                (when (fboundp 'agent-shell-workspace-sidebar-refresh)
                  (ignore-errors (agent-shell-workspace-sidebar-refresh)))))))

        (defun decknix-agent-unwatch ()
          "Drop this session's watch."
          (interactive)
          (let ((ck (and (fboundp 'decknix--agent-current-conv-key)
                         (decknix--agent-current-conv-key))))
            (when ck (decknix-session-watch-remove ck)
                  (message "Unwatched")
                  (when (fboundp 'agent-shell-workspace-sidebar-refresh)
                    (ignore-errors (agent-shell-workspace-sidebar-refresh))))))
        ;; Review board: rebuild when the hub data changes, rather than on a
        ;; timer.  The board is a VIEW of `github-reviews.json' plus the live
        ;; sessions, so the moment that file is re-read is exactly when the
        ;; view is stale -- polling would either lag it or burn work on ticks
        ;; where nothing moved.  No-op unless the board buffer exists.
        (advice-add 'decknix--hub-refresh-reviews :after
                    (lambda (&rest _)
                      (when (fboundp 'decknix-review-board-refresh)
                        (ignore-errors (decknix-review-board-refresh)))))
        ;; PRs the author updated after a review with feedback: flag their
        ;; sessions as needing you, say so once per head, and in `auto'
        ;; start the re-review.  On the hub refresh, so it runs with the
        ;; board closed; builds nothing when no PR moved.
        (advice-add 'decknix--hub-refresh-reviews :after
                    #'decknix-review-board-rereview-tick)
        ;; And when a session's turn ends or starts, which is when a row's
        ;; state moves.  A review reaching its gate changes no GitHub data,
        ;; so a board fed only by the reviews file kept saying `working'.
        (add-hook 'decknix-agent-turn-settled-hook
                  #'decknix-review-board-schedule-refresh)
        ;; That repaint is skipped while the board's tab is not selected,
        ;; so catch up when it is.
        (add-hook 'tab-bar-tab-post-select-functions
                  #'decknix-review-board-refresh-if-stale)
        ;; == Priority lane-based view (#142, phase 1) ==
        ;; Always load the pure package (small, no load-time side effects)
        ;; so the `decknix-priority' command is M-x-available and gets full
        ;; byte/native-compile coverage in the default build.  Only the
        ;; keybinding that *surfaces* it (C-c A p) is gated by the
        ;; default-off `hub.priority.enable' toggle.  The standalone
        ;; *Agent Priority* buffer aggregates the hub's existing data into
        ;; ranked lanes — additive, no change to the sidebar render path.
        (require 'decknix-priority)
        (declare-function decknix-priority "decknix-priority")
${optionalString cfg.hub.priority.enable ''
        (define-key decknix-agent-prefix-map (kbd "p") 'decknix-priority)
''}

        ;; Load the coalesced idle-paint scheduler before the sidebar
        ;; advice below references its named debounce function (so the
        ;; byte-compiler resolves it at build time).  Pure timer plumbing
        ;; with no load-time side effects; the advice wiring itself stays
        ;; in the `with-eval-after-load' block below (AGENTS.md Rule 2).
        (require 'decknix-hub-sidebar-paint)
        (declare-function decknix--sidebar-refresh-debounce-advice
                          "decknix-hub-sidebar-paint")
        (declare-function decknix--sidebar-install-idle-tick
                          "decknix-hub-sidebar-paint")
        (declare-function decknix--sidebar-diff-render
                          "decknix-hub-sidebar-paint" (orig-fn &rest args))
        (declare-function decknix--agent-status-memo-advice
                          "decknix-hub-sidebar-paint" (orig buffer &rest args))

        ;; One status per session per paint: the memo is only live inside a
        ;; paint (see `decknix--sidebar-with-status-memo'), so outside one
        ;; every caller still gets a fresh answer.  Depth -100 so it is the
        ;; OUTERMOST status advice whatever order the watch, net-error,
        ;; heartbeat and turn-signal advices were added in: it must memoise
        ;; their combined answer, not short-circuit some of them.
        (with-eval-after-load 'agent-shell-workspace
          (advice-add 'agent-shell-workspace--buffer-status :around
                      #'decknix--agent-status-memo-advice '((depth . -100))))

        ;; Incremental diff paint: wrap the sidebar `--render' (our
        ;; `:override' above) so it renders into a scratch buffer and only
        ;; the changed lines are applied to the visible sidebar -- redisplay
        ;; then reprocesses just those rows, not the whole buffer.  Added as
        ;; a named `:around' so it wraps the override and stays idempotent
        ;; across hot-reloads.
        (advice-add 'agent-shell-workspace-sidebar--render :around
                    #'decknix--sidebar-diff-render)

        ;; Live-section render cache: `decknix--sidebar-render-live-sessions'
        ;; costs ~350ms/paint (box-building + colourising dozens of sub-agent
        ;; rows) even when nothing changed -- the dominant residual paint
        ;; cost.  Reuse the rendered text when a cheap fingerprint is
        ;; unchanged.  Named `:around' -> hot-reload-idempotent.
        (declare-function decknix--sidebar-render-live-cached
                          "decknix-hub-sidebar-paint"
                          (orig line-num buffers selected tiled max-name-width))
        (advice-add 'decknix--sidebar-render-live-sessions :around
                    #'decknix--sidebar-render-live-cached)

        ;; Listen for status changes: when the async session-cache scan
        ;; lands (a cold cache warmed, or a session file changed on disk),
        ;; request a debounced sidebar repaint so the tags / conversation
        ;; grouping that the non-blocking accessors returned empty on a cold
        ;; `C-c b' / first paint self-heal a moment later.  The paint is
        ;; coalesced by the outermost sidebar-refresh advice, so this never
        ;; paints synchronously and a burst of session writes collapses to
        ;; one idle paint.  `add-hook' is idempotent by symbol -> survives
        ;; `decknix switch' hot-reloads without stacking.
        (defun decknix--sidebar-repaint-on-session-refresh ()
          "Request a debounced sidebar repaint after new session data lands."
          (when (fboundp 'agent-shell-workspace-sidebar-refresh)
            (ignore-errors (agent-shell-workspace-sidebar-refresh))))
        (add-hook 'decknix-agent-session-cache-refresh-functions
                  #'decknix--sidebar-repaint-on-session-refresh)

        (with-eval-after-load 'agent-shell-workspace
          (advice-add 'agent-shell-workspace-sidebar-refresh :around
            (lambda (orig-fn &rest args)
              "Skip refresh when a picker has suspended sidebar updates."
              (unless decknix--sidebar-refresh-suspended
                (apply orig-fn args))))
          ;; Auto-apply the tile-count preference whenever the sidebar
          ;; refreshes.  Idempotent — only re-tiles when the current
          ;; layout doesn't match the desired count, so resuming a
          ;; Previous session naturally engages the saved preference
          ;; without churning windows on every 2 s timer tick.
          (advice-add 'agent-shell-workspace-sidebar-refresh :after
            (lambda (&rest _)
              "Engage `decknix--sidebar-tile-count' once enough buffers exist."
              (unless decknix--sidebar-refresh-suspended
                (ignore-errors (decknix--sidebar-maybe-apply-tile-pref)))))
          ;; Time each upstream sidebar-refresh call when tracing is on.
          ;; Reports absolute elapsed ms from toggle start and per-call duration.
          ;; Added last so this :around is outermost among the sidebar-refresh
          ;; advices, i.e. it measures the total cost including the suspend-check
          ;; :around and the tile-pref :after.
          (advice-add 'agent-shell-workspace-sidebar-refresh :around
            (lambda (orig-fn &rest args)
              (if (not decknix--trace-toggle)
                  (apply orig-fn args)
                (let ((t1 (current-time)))
                  (decknix--trace-log "sidebar-refresh ENTER")
                  (apply orig-fn args)
                  (let ((abs-ms (if decknix--trace-t0
                                    (round (* 1000 (float-time
                                                    (time-since decknix--trace-t0))))
                                  0))
                        (call-ms (round (* 1000 (float-time (time-since t1))))))
                    (message "[toggle-trace] %5dms  sidebar-refresh DONE (+%dms)"
                             abs-ms call-ms))))))

          ;; Coalesce + idle-defer every repaint request so a full
          ;; erase+rebuild NEVER runs mid-keystroke (the residual typing
          ;; hitch after the render was made disk-free).  Added LAST so
          ;; this :around is the OUTERMOST sidebar-refresh advice: the
          ;; 2 s tick / hub file-notify / user actions all just (re)arm
          ;; one short-idle paint here and return immediately; the real
          ;; render -- wrapped by the suspend/tile/trace advices above --
          ;; runs only once the user pauses, driven by
          ;; `decknix--sidebar-paint-tick' with the paint-through guard
          ;; set so it passes through instead of re-deferring.  A named
          ;; function keeps this idempotent across hot-reloads.
          (advice-add 'agent-shell-workspace-sidebar-refresh :around
                      #'decknix--sidebar-refresh-debounce-advice)

          ;; Replace the mode's blind `(run-with-timer 2 2 refresh)' with a
          ;; dirty-checked idle tick: same 2 s cadence, but it only repaints
          ;; when the hub data / a live-session status changed (or once per
          ;; force interval for relative-time drift).  This is what stops the
          ;; idle sidebar from pegging a core in `redisplay_internal'.
          (advice-add 'agent-shell-workspace-sidebar-mode :after
                      #'decknix--sidebar-install-idle-tick))

        ;; Throttle the busy-session heartbeat.  Upstream animates the
        ;; header + mode-line spinner at 10 beats/sec (`agent-shell-
        ;; heartbeat-make' default), forcing a `redisplay_internal' pass
        ;; per beat for as long as ANY agent is busy.  This was clamped to
        ;; 3; measurement says 3 is still too many.
        ;;
        ;; The cost is per BUSY SESSION, not per Emacs: each busy session
        ;; arms its own timer.  Measured 2026-09-22 with the hitch
        ;; profiler, on a day running 3-4 agents at once:
        ;;
        ;;   one forced redisplay            53 ms
        ;;   heartbeat header updates       279 hits, 81.3 s, max 11.8 s
        ;;
        ;; At 3 bps x 3 busy sessions that is ~9 redisplays/second, near
        ;; 500 ms of every second spent in redisplay -- which is what the
        ;; macOS beachballs were.  The header COMPUTATION is not the
        ;; problem and needs no caching: the whole tick measured 6 ms
        ;; across five visible buffers, and a single header rebuild 0.9 ms.
        ;; Only the redisplay it forces is expensive.
        ;;
        ;; 1 bps reads as a slow pulse rather than a spin.  That is the
        ;; trade taken deliberately: the spinner is decoration, and status
        ;; changes arrive on the EVENT path anyway (throttled separately by
        ;; `decknix-header-event-throttle'), so nothing informational is
        ;; lost -- only animation smoothness.
        ;;
        ;; `:filter-args' rewrites the `:beats-per-second' keyword before
        ;; the heartbeat timer is armed.  Named function → hot-reload-safe.
        (defcustom decknix-heartbeat-max-bps 1
          "Maximum heartbeat beats per second for a busy agent session.

Each beat forces a redisplay (measured 53 ms), and each busy session runs
its own heartbeat, so the real rate is this times the number of agents
working.  Raise it for a smoother spinner at the cost of responsiveness
while several agents run."
          :type 'integer :group 'decknix)

        (defun decknix--heartbeat-clamp-bps (args)
          "Clamp `agent-shell-heartbeat-make' :beats-per-second.
Clamped to `decknix-heartbeat-max-bps'.  ARGS is the `&key' plist;
returns a fresh plist so the caller's is not mutated."
          (plist-put (copy-sequence args) :beats-per-second
                     (min decknix-heartbeat-max-bps
                          (or (plist-get args :beats-per-second) 10))))
        (with-eval-after-load 'agent-shell-heartbeat
          (advice-add 'agent-shell-heartbeat-make :filter-args
                      #'decknix--heartbeat-clamp-bps))

        ;; Add Hub group to the sidebar transient
        ;; -- Hub: org filter (multi-select transient) --
        ;; Tracks which GitHub orgs are visible using a hash-table.
        ;; nil = show all (default). When the table has entries,
        ;; only orgs with t value are shown. O opens a transient
        ;; with per-org toggles, show all / show none.
        ;;
        ;; The pure helpers (defvar `decknix--hub-org-visibility',
        ;; `decknix--hub-discover-orgs', `decknix--hub-org-visible-p',
        ;; and `decknix--hub-org-filter-summary' further down) moved
        ;; out of this heredoc into agent-shell/hub/decknix-hub-org-filter.el,
        ;; packaged as `decknix-hub-org-filter-el' (see the `let'
        ;; block at the top of this module).  The mutating commands
        ;; (`-toggle-org', `-show-all', `-show-none', the `-make-org-toggle-cmd'
        ;; factory, the transient prefix / suffix wrappers) stay
        ;; here — they refresh the sidebar and bind transient slots,
        ;; which are heredoc-side concerns.
        (require 'decknix-hub-org-filter)

        ;; -- Hub: age filter --
        ;; Cycles through preset age thresholds.  Items older than the
        ;; threshold are hidden from both Requests and WIP sections.
        ;; nil = show all (no age filter).
        ;;
        ;; Source moved out of this heredoc into
        ;; agent-shell/hub/decknix-hub-age-presets.el, packaged as
        ;; `decknix-hub-age-presets-el' (see the `let' block at the top
        ;; of this module).  The `(require ...)' stays HERE so that the
        ;; downstream `decknix--hub-age-visible-p' call sites further
        ;; down the workspace block (Requests / WIP / sessions render)
        ;; and the Toggles transient see the defvars + helpers as soon
        ;; as they're needed.  Sidebar-toggles also `(require ...)' it
        ;; so the saved-Sessions age toggle shares the same preset list.
        (require 'decknix-hub-age-presets)

        ;; -- Hub: direct-mention filter + bot filter (visibility predicates) --
        ;;
        ;; Pure source moved out of this heredoc into
        ;; agent-shell/hub/decknix-hub-mention-bot.el, packaged as
        ;; `decknix-hub-mention-bot-el' (see the `let' block at the
        ;; top of this module).  Two co-resident clusters in one file:
        ;;
        ;;   mention-filter:
        ;;     `decknix--hub-mention-filter'         (defvar, state)
        ;;     `decknix--hub-mention-filter-cycle'   (defvar, cycle order)
        ;;     `decknix--hub-mention-filter-normalize'  (legacy migration)
        ;;     `decknix--hub-mention-filter-label'   (state -> label)
        ;;     `decknix--hub-item-author-p'          (viewer match)
        ;;     `decknix--hub-item-mentioned-p'       (alist gate)
        ;;     `decknix--hub-item-team-requested-p'  (alist gate)
        ;;     `decknix--hub-mention-visible-p'      (combined predicate)
        ;;
        ;;   bot:
        ;;     `decknix--hub-show-bots'              (defvar, tri-state symbol)
        ;;     `decknix--hub-show-bots-cycle'        (defvar, cycle order)
        ;;     `decknix--hub-show-bots-normalize'    (legacy boolean migration)
        ;;     `decknix--hub-show-bots-label'        (state -> label)
        ;;     `decknix--hub-bot-patterns'           (defvar, regexps)
        ;;     `decknix--hub-bot-author-p'           (regexp predicate)
        ;;     `decknix--hub-item-others-requested-p' (alist gate)
        ;;     `decknix--hub-item-bot-mentioned-p'   (me OR team-without-others)
        ;;     `decknix--hub-bot-visible-p'          (item visibility, tri-state)
        ;;
        ;; The two interactive sidebar mutators below stay in the
        ;; heredoc — they refresh the sidebar buffer (a heredoc-side
        ;; concern) and the `M-' transient suffixes still target them
        ;; by symbol.
        (require 'decknix-hub-mention-bot)

        ;; PR status cache + persistence (PR B.24) — owns the URL ->
        ;; status hash, its TTL constants, and save/restore to disk.
        ;; Required before `decknix-hub-pr-lookup' which reads the
        ;; cache via forward `defvar' declarations.
        (require 'decknix-hub-pr-cache)
        (declare-function decknix--hub-pr-cache-save "decknix-hub-pr-cache")
        (declare-function decknix--hub-pr-cache-restore "decknix-hub-pr-cache")

        ;; Save cache periodically (every 2 min) and on kill.
        ;; Guarded so hot-reloads cancel the prior timer rather than
        ;; accumulating a duplicate on every `decknix switch'.
        (defvar decknix--hub-pr-cache-save-timer nil
          "Repeating timer that flushes the PR-status cache to disk.")
        (when (timerp decknix--hub-pr-cache-save-timer)
          (cancel-timer decknix--hub-pr-cache-save-timer))
        (setq decknix--hub-pr-cache-save-timer
              (run-with-timer 120 120 #'decknix--hub-pr-cache-save))
        (add-hook 'kill-emacs-hook #'decknix--hub-pr-cache-save)
        ;; Restore on startup
        (decknix--hub-pr-cache-restore)

        ;; -- Hub: PR status lookup from cached WIP + Reviews data --
        ;;
        ;; Sources moved out of this heredoc into
        ;; agent-shell/hub-lookup/decknix-hub-pr-lookup.el, packaged
        ;; as `decknix-hub-pr-lookup-el':
        ;;
        ;;   decknix--hub-pr-status-from-hub  — walks `decknix--hub-wip'
        ;;     and `decknix--hub-reviews' (heredoc-resident globals,
        ;;     dynamically resolved by the module's forward defvars).
        ;;   decknix--hub-pr-cache-get        — TTL-gated read of the
        ;;     `decknix--hub-pr-cache' hash table; appends
        ;;     `(stale . t)' on TTL miss instead of returning nil so
        ;;     callers can show old data with a refresh indicator.
        (require 'decknix-hub-pr-lookup)

        ;; Repo HEAD status cache + persistence (PR B.27) — owns the
        ;; "OWNER/REPO#BRANCH" -> status hash, its TTL constant, and
        ;; save/restore to disk.  Direct parallel to
        ;; `decknix-hub-pr-cache' above; the cache reader and status
        ;; orchestrator stay in hub-bulk because they call the async
        ;; fetcher.
        (require 'decknix-hub-repo-cache)
        (declare-function decknix--hub-repo-cache-save "decknix-hub-repo-cache")
        (declare-function decknix--hub-repo-cache-restore "decknix-hub-repo-cache")

        ;; Guarded against hot-reload duplication (see PR-cache timer above).
        (defvar decknix--hub-repo-cache-save-timer nil
          "Repeating timer that flushes the repo-HEAD status cache to disk.")
        (when (timerp decknix--hub-repo-cache-save-timer)
          (cancel-timer decknix--hub-repo-cache-save-timer))
        (setq decknix--hub-repo-cache-save-timer
              (run-with-timer 120 120 #'decknix--hub-repo-cache-save))
        (add-hook 'kill-emacs-hook #'decknix--hub-repo-cache-save)
        (decknix--hub-repo-cache-restore)

        ;; -- Hub: worktree parser + canonical helpers --
        ;;
        ;; Pure source moved out of this heredoc into
        ;; agent-shell/hub/decknix-hub-worktree-parse.el, packaged as
        ;; `decknix-hub-worktree-parse-el' (see the `let' block at the
        ;; top of this module).  Four leaf primitives consumed by the
        ;; surrounding registry layer (which still lives in this
        ;; heredoc, pending its own follow-up extraction):
        ;;
        ;;   `decknix--hub-worktree-canonical-repo'   (string normalize)
        ;;   `decknix--hub-worktree-repo-from-url'    (URL -> "owner/repo")
        ;;   `decknix--hub-worktree-normalize-path'   (~-expansion)
        ;;   `decknix--hub-worktree-parse-porcelain'  (porcelain parser)
        (require 'decknix-hub-worktree-parse)

        ;; Guarded against hot-reload duplication (see PR-cache timer above).
        (defvar decknix--hub-worktree-cache-save-timer nil
          "Repeating timer that flushes the worktree registry cache to disk.")
        (when (timerp decknix--hub-worktree-cache-save-timer)
          (cancel-timer decknix--hub-worktree-cache-save-timer))
        (setq decknix--hub-worktree-cache-save-timer
              (run-with-timer 120 120 #'decknix--hub-worktree-cache-save))
        (add-hook 'kill-emacs-hook #'decknix--hub-worktree-cache-save)
        (decknix--hub-worktree-cache-restore)

        (when decknix-hub-eager-clone-probe
          (run-with-idle-timer 5 nil #'decknix--hub-worktree-eager-pass))

        ;; Keep the render-path filesystem-fact cache warm OFF the main
        ;; thread.  A repeating idle timer probes worktree + live-session
        ;; paths into `decknix--hub-path-facts' so the 2 s sidebar render
        ;; reads canonical/mtime facts without any synchronous stat --
        ;; the fix for multi-second typing freezes when a worktree path
        ;; is on a cold iCloud-backed volume.  The refresh is cooperative
        ;; (yields on pending input), and idle-scheduled, so it never
        ;; delays typing.  Idempotent across hot-reloads: cancel the
        ;; prior timer first (see the PR-cache save timer above).
        (defvar decknix--hub-path-facts-refresh-timer nil
          "Idle timer warming `decknix--hub-path-facts' off the render tick.")
        (when (timerp decknix--hub-path-facts-refresh-timer)
          (cancel-timer decknix--hub-path-facts-refresh-timer))
        (setq decknix--hub-path-facts-refresh-timer
              (run-with-idle-timer 2 t #'decknix--hub-path-facts-refresh-all))

        ;; -- Hub: age formatter + sidebar icon helpers --
        ;;
        ;; Source moved out of this heredoc into
        ;; agent-shell/hub/decknix-hub-icons.el, packaged as
        ;; `decknix-hub-icons-el' (see the `let' block at the top of
        ;; this module).  Provides:
        ;;
        ;;   `decknix--hub-format-age'         (ISO -> "Nd"/"Nh"/etc.)
        ;;   `decknix--hub-review-icon'        (review state glyph)
        ;;   `decknix--hub-wip-review-icon'    (review-decision glyph)
        ;;   `decknix--hub-activity-icons'     (🤖/💬/↩ stack)
        ;;   `decknix--hub-wip-reply-icon'     (legacy alias)
        ;;
        ;; -- Hub: CI classification + sidebar icon helpers --
        ;;
        ;; Source moved out of this heredoc into
        ;; agent-shell/hub/decknix-hub-ci.el, packaged as
        ;; `decknix-hub-ci-el'.  Provides:
        ;;
        ;;   `decknix--hub-ci-soft-patterns'  (defvar)
        ;;   `decknix--hub-ci-check-soft-p'   (single-check predicate)
        ;;   `decknix--hub-ci-classify'       (alist -> refined status)
        ;;   `decknix--hub-icon'              (emoji-vs-text propertize)
        ;;   `decknix--hub-ci-icon'           (status -> glyph + face,
        ;;                                     plus optional CONFLICTING)
        ;;
        ;; decknix-hub-icons.el internally `(require 'decknix-hub-ci)`
        ;; for `decknix--hub-icon' so the require below covers both.
        (require 'decknix-hub-ci)
        (require 'decknix-hub-icons)

        ;; CI status filter (PR B.30) -- owns the visible-status
        ;; list, the render-order alist, the visibility predicate
        ;; consumed by sidebar Requests/WIP, the propertised footer
        ;; summary, and the per-bucket toggle commands wired to the
        ;; transient suffixes in hub-bulk.  Depends on
        ;; `decknix-hub-ci' for `decknix--hub-ci-classify'.
        (require 'decknix-hub-ci-filter)
        (declare-function decknix--hub-ci-status-of "decknix-hub-ci-filter" (item))
        (declare-function decknix--hub-ci-visible-p "decknix-hub-ci-filter" (item))
        (declare-function decknix--hub-ci-filter-summary "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-toggle-status "decknix-hub-ci-filter" (status))
        (declare-function decknix--hub-ci-filter-refresh "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-toggle-pass "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-toggle-soft "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-toggle-running "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-toggle-unknown "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-toggle-fail "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-show-all "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-show-none "decknix-hub-ci-filter")
        (declare-function decknix--hub-ci-filter-status-desc
                          "decknix-hub-ci-filter" (status icon label))

        ;; Attention filter cluster (PR B.33) -- owns the seven
        ;; toggle state defvars (Requests/WIP needs-reply / bot-
        ;; pending / only-my-replies plus the Requests sort-reverse
        ;; flag), the engine (`sort-requests', the shared
        ;; `attention-visible-p' predicate, and the Requests/WIP
        ;; flavoured wrappers), the shared `toggle-and-refresh'
        ;; helper, and the seven per-bucket toggle commands wired
        ;; to the sidebar Toggles transient (`T') in workspace-
        ;; bulk and the transient suffixes still living in
        ;; hub-bulk.  No external deps -- the sidebar refresh
        ;; side-effect is `fboundp'-gated inside
        ;; `toggle-and-refresh'.
        (require 'decknix-hub-attention-filter)
        (declare-function decknix--hub-sort-requests "decknix-hub-attention-filter" (items))
        (declare-function decknix--hub-attention-visible-p
                          "decknix-hub-attention-filter"
                          (item hide-reply hide-bot only-my))
        (declare-function decknix--hub-requests-attention-visible-p
                          "decknix-hub-attention-filter" (item))
        (declare-function decknix--hub-wip-attention-visible-p
                          "decknix-hub-attention-filter" (pr))
        (declare-function decknix--hub-toggle-and-refresh
                          "decknix-hub-attention-filter" (sym message-fmt))
        (declare-function decknix--hub-toggle-requests-hide-needs-reply
                          "decknix-hub-attention-filter")
        (declare-function decknix--hub-toggle-requests-hide-bot-pending
                          "decknix-hub-attention-filter")
        (declare-function decknix--hub-toggle-requests-only-my-replies
                          "decknix-hub-attention-filter")
        (declare-function decknix--hub-toggle-requests-sort-reverse
                          "decknix-hub-attention-filter")
        (declare-function decknix--hub-toggle-wip-hide-needs-reply
                          "decknix-hub-attention-filter")
        (declare-function decknix--hub-toggle-wip-hide-bot-pending
                          "decknix-hub-attention-filter")
        (declare-function decknix--hub-toggle-wip-only-my-replies
                          "decknix-hub-attention-filter")

        ;; "Ready for review" reader (PRs B.50 + B.51) -- carved
        ;; out of `decknix-agent-shell-workspace' (workspace-bulk).
        ;; Owns the four-clause pure predicate
        ;; (`decknix--hub-request-ready-p') plus the two readers
        ;; that compose it with the visibility / sort / icon
        ;; helpers: `decknix--hub-review-ready-requests' returns
        ;; the ready subset of `decknix--hub-reviews'; and
        ;; `decknix--hub-review-entries' turns that subset into
        ;; the `(LABEL . ITEM)' cons cells the `r' picker
        ;; consumes.  Depends on `decknix--hub-ci-classify' from
        ;; `decknix-hub-ci', the visibility predicates already
        ;; carved into `decknix-hub-{age-presets,ci-filter,
        ;; mention-bot,attention-filter}', the icons in
        ;; `decknix-hub-{icons,ci}', and two helpers still in
        ;; hub-bulk (`request-has-live-session-p',
        ;; `request-tint-active') reached via `declare-function'.
        ;; No side effects, no UI.
        (require 'decknix-hub-ready-filter)
        (declare-function decknix--hub-request-ready-p
                          "decknix-hub-ready-filter" (item))
        (declare-function decknix--hub-review-ready-requests
                          "decknix-hub-ready-filter")
        (declare-function decknix--hub-review-entries
                          "decknix-hub-ready-filter"
                          (&optional mention-only))

        ;; Repo-name cap cluster (PR B.36) -- decides how
        ;; aggressively the repo segment of an ungrouped PR line is
        ;; truncated.  Owns the cap state defvar
        ;; (`decknix--hub-repo-name-cap'), the pure truncator
        ;; (`decknix--hub-repo-name-apply') called from the
        ;; columnar PR row renderers in hub-bulk and the footer
        ;; toggle label in workspace-bulk, and the interactive
        ;; cycler (`decknix--hub-cycle-repo-name-cap') wired to
        ;; the `N' suffix in the sidebar Toggles transient.  No
        ;; external deps -- the sidebar refresh callback is
        ;; gated by a `get-buffer' check.
        (require 'decknix-hub-repo-name)
        (defvar decknix--hub-repo-name-cap)
        (declare-function decknix--hub-repo-name-apply
                          "decknix-hub-repo-name" (repo))
        (declare-function decknix--hub-cycle-repo-name-cap
                          "decknix-hub-repo-name")

        ;; WIP "hide linked" toggle (PR B.39) -- when non-nil
        ;; (the default), PRs that are already live as agent-
        ;; shell sessions are dropped from the WIP section so
        ;; the row doesn't duplicate noise the live row already
        ;; carries.  Owns the toggle state defvar and the
        ;; interactive flipper bound to the `L' suffix in the
        ;; WIP section of the sidebar Toggles transient (the
        ;; transient suffix itself stays in hub-bulk per Rule
        ;; 2).  No external deps -- the sidebar refresh callback
        ;; is gated by a `get-buffer' check.
        (require 'decknix-hub-wip-link-filter)
        (defvar decknix--hub-wip-hide-linked)
        (declare-function decknix--hub-toggle-wip-hide-linked
                          "decknix-hub-wip-link-filter")

        ;; -- WIP "hide terminal" toggle (#137) --
        ;;
        ;; Sidebar-clutter relief: hide WIP rows whose PR is
        ;; MERGED / CLOSED by default so the section only carries
        ;; rows the user can act on.  Mirrors the hide-linked
        ;; cluster above -- defvar + pure predicate + interactive
        ;; flipper bound to the `m' suffix in the WIP section of
        ;; the sidebar Toggles transient (the transient suffix
        ;; itself stays in hub-bulk per Rule 2).
        (require 'decknix-hub-wip-terminal-filter)
        (defvar decknix--hub-wip-hide-terminal)
        (declare-function decknix--hub-wip-terminal-visible-p
                          "decknix-hub-wip-terminal-filter"
                          (pr &optional deployed-to-prod-p))
        (declare-function decknix--hub-wip-pr-terminal-p
                          "decknix-hub-wip-terminal-filter" (pr))
        (declare-function decknix--hub-wip-pr-cleanup-ready-p
                          "decknix-hub-wip-terminal-filter"
                          (pr deployed-to-prod-p))
        (declare-function decknix--hub-toggle-wip-hide-terminal
                          "decknix-hub-wip-terminal-filter")



        ;; -- TeamCity build status + deploy pipeline indicator --
        ;;
        ;; Source moved out of this heredoc into
        ;; agent-shell/hub/decknix-hub-teamcity.el, packaged as
        ;; `decknix-hub-teamcity-el' (see the `let' block at the top
        ;; of this module).  By this point in the heredoc the hub
        ;; data defvars (`decknix--hub-teamcity-builds',
        ;; `decknix--hub-deploys', `decknix--hub-show-deploys') have
        ;; already been declared above (~line 10595), so the module's
        ;; forward-decl + load-time `(require ...)' resolves cleanly.
        ;; The `decknix--hub-toggle-deploy-indicator' command stays
        ;; here for now — it mutates the UI flag and triggers a
        ;; sidebar refresh, both of which are heredoc-side concerns.
        (require 'decknix-hub-teamcity)

        ;; -- Jira task status icon --
        ;;
        ;; Source moved out of this heredoc into
        ;; agent-shell/hub/decknix-hub-jira-tasks.el, packaged as
        ;; `decknix-hub-jira-tasks-el' (see the `let' block at the top
        ;; of this module).  The renderer immediately below
        ;; (`decknix--hub-render-tasks') stays here — it inserts text
        ;; into the sidebar buffer, which is a heredoc-side concern.
        (require 'decknix-hub-jira-tasks)

        ;; == Progress (data layer + UI buffer + sidebar badges) ==
        ;;
        ;; Source moved out of this heredoc into standalone .el files under
        ;; agent-shell/progress/, packaged as `decknix-progress-el' (see the
        ;; `let' block at the top of this module).  The `(require ...)' calls
        ;; stay HERE — load order matters: by this point in the heredoc the
        ;; surrounding `default.el' has already established
        ;; `decknix-agent-prefix-map' (the UI binds `P' on it) and the hub
        ;; data variables (`decknix--hub-wip', `decknix--hub-jira-tasks').
        ;;
        ;; The trailing key-binding and watch-start are *here*, not in the
        ;; .el files: when `default.el' is byte-compiled at Nix-build time,
        ;; `(require ...)' triggers loading of those files; if they touched
        ;; `decknix-agent-prefix-map' or fired file-notify hooks at top
        ;; level, the byte-compiler step would crash because the prefix-map
        ;; defun above has not yet been *evaluated* (only seen).  Keeping
        ;; the side-effects here makes them runtime-only.
        (require 'decknix-progress)
        (require 'decknix-progress-ui)
        (require 'decknix-progress-sidebar)
        (define-key decknix-agent-prefix-map (kbd "P") 'decknix-progress)
        (decknix-progress--sidebar-start-watch)
      ''
      + optionalString cfg.context.enable ''

        ;; == Context Panel: issues, PRs, CI status, reviews ==
        ;; Surfaces work context in the header-line with C-c i navigation.
        ;; The 35 declarations that build the panel (data model, GitHub
        ;; fetchers, header rendering, full-refresh + commands) live in
        ;; the in-tree package `decknix-agent-shell-context-el' (PR
        ;; B-Bulk.1).  Only side-effects that depend on heredoc-resident
        ;; runtime state (the kill-buffer hook for autosave; the keymap
        ;; mounted on `decknix-agent-prefix-map') stay here, immediately
        ;; after the require so symbols resolve at byte-compile time.
        (require 'decknix-agent-shell-context)

        ;; Auto-save context when killing agent-shell buffers
        (add-hook 'kill-buffer-hook
                  (lambda ()
                    (when (derived-mode-p 'agent-shell-mode)
                      (decknix--context-save))))

        ;; -- Global keybindings: C-c A i prefix --
        (define-prefix-command 'decknix-agent-context-map)
        (define-key decknix-agent-prefix-map (kbd "i") 'decknix-agent-context-map)
        (define-key decknix-agent-context-map (kbd "i") 'decknix-context-list-issues)
        (define-key decknix-agent-context-map (kbd "p") 'decknix-context-list-prs)
        (define-key decknix-agent-context-map (kbd "c") 'decknix-context-show-ci)
        (define-key decknix-agent-context-map (kbd "r") 'decknix-context-show-reviews)
        (define-key decknix-agent-context-map (kbd "a") 'decknix-context-pin)
        (define-key decknix-agent-context-map (kbd "d") 'decknix-context-unpin)
        (define-key decknix-agent-context-map (kbd "g") 'decknix-context-browse)
        (define-key decknix-agent-context-map (kbd "f") 'decknix-context-forge-visit)
      ''
      + optionalString cfg.attention.enable ''

        ;; == Attention: mode-line indicator + jump-to-pending ==
        (require 'agent-shell-attention)
        (agent-shell-attention-mode 1)

        ;; AS:n/m counts by decknix's attention states (n need you, m those
        ;; plus working), not upstream's end_turn pending list, so the mode
        ;; line and the sidebar cannot disagree.  Upstream still supplies
        ;; the indicator's placement and its notifications.
        (setq agent-shell-attention-render-function
              #'decknix-attention-render-lighter)

        ;; `C-c A j' is NOT bound here: it jumps by decknix's attention
        ;; states (`decknix-attention-jump', bound with the prefix map above).
        ;; Upstream's own jump follows its end_turn pending list, which
        ;; disagreed with the sidebar about what needed you.
      ''
      + optionalString cfg.templates.enable ''

        ;; == Yasnippet prompt templates ==
        ;; Register snippet directories for agent-shell and batch-compose modes
        (with-eval-after-load 'yasnippet
          (dolist (dir (list (expand-file-name "~/${snippetDir}")
                             (expand-file-name "~/${batchSnippetDir}")))
            (unless (member dir yas-snippet-dirs)
              (push dir yas-snippet-dirs))
            (when (file-directory-p dir)
              (yas-load-directory dir))))

        ;; C-c A t — template sub-prefix ("Templates")
        (define-prefix-command 'decknix-agent-template-map)
        (define-key decknix-agent-prefix-map (kbd "t") 'decknix-agent-template-map)
        (define-key decknix-agent-template-map (kbd "t") 'yas-insert-snippet)       ; Insert
        (define-key decknix-agent-template-map (kbd "n") 'yas-new-snippet)          ; New
        (define-key decknix-agent-template-map (kbd "e") 'yas-visit-snippet-file)   ; Edit

        ;; #5: complete the C-c A → C-c s move.  Now that C-c s hosts the
        ;; session commands, unbind their C-c A duplicates so C-c A is
        ;; purely global.  Placed after ALL C-c A define-keys so nothing
        ;; re-binds them.  Reversible: delete this dolist to restore the
        ;; dual bindings.
        (dolist (k '("n" "f" "q" "R" "r" "s" "b" "g" "h" "x" "e" "v"))
          (define-key decknix-agent-prefix-map (kbd k) nil))
      ''
      + ''

        ;; == always-tail: header-line + per-buffer setup ==
        ;; The 13 helpers that build the unified header-line and
        ;; the buffer-local setup hook live in
        ;; `decknix-agent-shell-main-el' (PR B-Bulk.3a).  Side-
        ;; effects (advice on agent-shell internals, agent-shell-
        ;; mode-hook with its giant per-buffer keymap setup) stay
        ;; here because they bind heredoc-resident symbols.


        ;; Prevent agent-shell's built-in header from overwriting ours.
        ;; agent-shell--update-header-and-mode-line is called from many
        ;; places (mode changes, session updates, busy indicator, etc.)
        ;; and sets header-line-format to its own value.  We override it
        ;; to use our unified header instead, which already incorporates
        ;; status, tags, workspace, and context panel data.
        ;;
        ;; Throttled, and it must NOT force a repaint itself.  CPU sampling
        ;; (150s, 11811 samples) put 47.9% in `redisplay_internal' and 20.7%
        ;; in GC, with this path the top decknix entry at 246 samples -- ~9x
        ;; the shared timer's 27.  Two causes, both fixed here:
        ;;   - upstream calls this per streamed notification, so the header
        ;;     was rebuilt once per chunk;
        ;;   - the unconditional `force-mode-line-update' defeated the
        ;;     "only force when the header actually CHANGED" check inside
        ;;     `decknix--header-update', so every chunk forced a redisplay
        ;;     and -- the tab-bar keymap being uncached -- a tab-bar rebuild
        ;;     (`tab-bar-auto-width' / `string-pixel-width') with it.
        ;; `decknix--header-update' still forces when the content differs,
        ;; which is the only case that needs a repaint.
        (declare-function decknix--header-update-throttled
                          "decknix-agent-header")
        (advice-add 'agent-shell--update-header-and-mode-line :override
          (lambda (&rest _args)
            "Use the unified decknix header instead of agent-shell's default."
            (when (derived-mode-p 'agent-shell-mode)
              (decknix--header-update-throttled))))

        ;; Guard all submit paths against a dead/missing process or config.
        ;; shell-maker-submit is the single entry point for sending input
        ;; (used by RET in the shell buffer, compose C-c C-c, and programmatic calls).
        ;; Without this, submitting before the process has started or after it
        ;; has exited produces: "Wrong type argument: processp, nil" or
        ;; "Wrong type argument: shell-maker-config, nil".
        ;; Uses :around advice so we can block the call entirely.
        (advice-add 'shell-maker-submit :around
                    (lambda (orig-fn &rest args)
                      (if (or (not (boundp 'shell-maker--config))
                              (null shell-maker--config)
                              (not (get-buffer-process (current-buffer)))
                              (not (process-live-p (get-buffer-process (current-buffer)))))
                          (user-error "Agent process not ready — wait for it to start or restart with C-c A a")
                        (apply orig-fn args))))

        ;; -- Auto-scroll: keep windows showing agent output at the bottom --
        ;; shell-maker's output filter uses `with-current-buffer' + `goto-char
        ;; (point-max)' which only sets the buffer's point, not the window's
        ;; point when the buffer is displayed in a non-selected window.
        ;; This advice scrolls all windows showing the buffer to the bottom,
        ;; but ONLY if their point was already at or near the end (i.e., the
        ;; user hadn't scrolled up to read earlier output).
        ;;
        ;; The :before half records which windows were at the bottom BEFORE
        ;; the insert so the :after half can restore them to the new bottom.
        ;; This handles multi-chunk output (e.g., the > Notices ACP
        ;; notification that arrives shortly after session start) reliably,
        ;; because the displacement-based check can misfire when `_string'
        ;; is shorter than the actual content inserted by other code paths.
        (defvar decknix--agent-scroll-windows-at-bottom nil
          "Windows that were at point-max immediately before the last output.")
        (advice-add 'shell-maker--output-filter :before
                    (lambda (_process _string)
                      (when (derived-mode-p 'agent-shell-shell-mode)
                        (let ((buf (current-buffer))
                              (pm (point-max)))
                          (setq-local decknix--agent-scroll-windows-at-bottom
                                (cl-remove-if-not
                                 (lambda (win)
                                   ;; "At bottom" = window-point within
                                   ;; 500 chars of the current end.
                                   (>= (window-point win) (- pm 500)))
                                 (get-buffer-window-list buf nil t)))))))
        (advice-add 'shell-maker--output-filter :after
                    (lambda (_process _string)
                      (when (derived-mode-p 'agent-shell-shell-mode)
                        (let ((pm (point-max)))
                          (dolist (win decknix--agent-scroll-windows-at-bottom)
                            (when (window-live-p win)
                              (set-window-point win pm)))
                          (setq-local decknix--agent-scroll-windows-at-bottom
                                      nil)))))


        ;; Disable line numbers in agent-shell buffers
        ;; TAB dispatches between snippet field navigation and expansion
        ;; In-buffer shortcuts: C-c x (no A prefix needed inside agent-shell)
        (add-hook 'agent-shell-mode-hook
                  (lambda ()
                    (display-line-numbers-mode 0)
                    ;; Redisplay perf: agent output is LTR and often carries
                    ;; very long, heavily-propertized lines (tool-result JSON,
                    ;; logs).  Forcing LTR paragraph direction and skipping
                    ;; bidi bracket-pair resolution removes the dominant cost
                    ;; from window relayout — CPU sampling of a wedged daemon
                    ;; showed bidi_find_bracket_pairs / bidi_resolve_brackets /
                    ;; bidi_move_to_visually_next saturating redisplay_window.
                    (setq-local bidi-paragraph-direction 'left-to-right)
                    (setq-local bidi-inhibit-bpa t)
                    ;; The two settings above force LTR + skip bracket-pair
                    ;; resolution, but Emacs STILL runs the bidi reordering
                    ;; machinery per line on every redisplay (scroll, type,
                    ;; stream) while `bidi-display-reordering' is t — which it
                    ;; is by default.  These transcripts are LTR English/code,
                    ;; so disable reordering outright: this is the piece that
                    ;; actually removes the per-line bidi cost that made
                    ;; scrolling and typing laggy.
                    (setq-local bidi-display-reordering nil)
                    ;; Disable automatic corfu popup in agent-shell buffers:
                    ;; `corfu--auto-complete-deferred' scans the whole buffer on
                    ;; a 0.2s timer and stalls typing (`self-insert-command') up
                    ;; to 2.7s in long transcripts.  Manual TAB / M-TAB
                    ;; completion still works on demand.
                    (setq-local corfu-auto nil)
                    ;; Auto-persist workspace on first exchange — safety net
                    ;; for sessions created via any path (upstream c, resume,
                    ;; quickaction, etc.) so they never show as "unknown".
                    (decknix--agent-auto-persist-workspace)
                    ;; Eagerly record this buffer in the live-sessions
                    ;; file so the next Emacs run will see it in
                    ;; Previous Sessions.  The conv-key / sid /
                    ;; workspace are populated asynchronously after
                    ;; mode entry, so do an initial best-effort
                    ;; record now and a delayed re-record once the
                    ;; metadata has settled.  Both writes are
                    ;; idempotent on conv-key (or sid as fallback)
                    ;; so the second one collapses onto the first.
                    (decknix--sidebar-record-buffer-as-live)
                    (let ((buf (current-buffer)))
                      (run-at-time
                       3.0 nil
                       (eval `(lambda ()
                                (when (buffer-live-p ,buf)
                                  (with-current-buffer ,buf
                                    (decknix--sidebar-record-buffer-as-live))))
                             t)))
                    ;; And forget on kill so closing a session does not
                    ;; leave a stale row in next run's Previous list.
                    ;; Buffer-local hook so we only act on this buffer.
                    (add-hook 'kill-buffer-hook
                              #'decknix--sidebar-forget-buffer-as-live nil t)
                    ;; Disable cape-file AND cape-dabbrev in agent-shell
                    ;; buffers.  cape-file does synchronous filesystem scans
                    ;; that freeze the cursor while typing; cape-dabbrev
                    ;; scans the (huge) transcript buffer on every
                    ;; corfu-auto tick and, in these buffers, errors in
                    ;; `cape--dabbrev-bounds' ("setting-constant nil"),
                    ;; which corfu re-fires on a timer and spams *Messages*.
                    ;; Neither adds value in the transcript; the compose
                    ;; buffer keeps its own @-file / slash-command capfs.
                    (setq-local completion-at-point-functions
                                (seq-remove
                                 (lambda (f) (memq f '(cape-file cape-dabbrev)))
                                 completion-at-point-functions))
                    ;; Don't auto-pop completion while chatting.  `corfu-auto'
                    ;; fires the remaining file/comint capfs on EVERY keystroke;
                    ;; `agent-shell--file-completion-at-point' in a large
                    ;; workspace (e.g. the examplecloud monorepo root) returns
                    ;; huge candidate sets that stall typing for seconds --
                    ;; `corfu--auto-complete-deferred' was a top hitch offender
                    ;; (2.7s worst, 64 fires).  A conversational buffer doesn't
                    ;; need auto-popup completion; TAB (`decknix--agent-tab-dwim')
                    ;; still completes on demand.
                    (setq-local corfu-auto nil)
                    ;; Keep prompt pinned to the bottom of the window
                    (setq-local comint-scroll-to-bottom-on-input t)
                    (setq-local comint-scroll-to-bottom-on-output t)
                    (setq-local comint-scroll-show-maximum-output t)
                    (local-set-key (kbd "TAB") 'decknix--agent-tab-dwim)
                    (local-set-key (kbd "<tab>") 'decknix--agent-tab-dwim)
                    ;; Buffer-local bindings — no C-c A prefix needed inside agent-shell.
                    ;; Native bindings: C-c C-c (interrupt), C-c C-v (model), C-c C-m (mode)
                    ;; Override C-c C-v / C-c C-m so model + permission-mode
                    ;; changes are persisted to agent-sessions.json and
                    ;; survive session resume/fork.
                    ;; Comint binds C-M-l to `comint-show-output', which
                    ;; would shadow the global "line to bottom" key in the
                    ;; buffers it is most used in.  `comint-show-output'
                    ;; stays on its standard C-c C-r.
                    (local-set-key (kbd "C-M-l") 'decknix-recenter-bottom)
                    (local-set-key (kbd "C-S-l") 'decknix-recenter-top)
                    (local-set-key (kbd "C-c C-v") 'decknix-agent-set-session-model)
                    (local-set-key (kbd "C-c C-m") 'decknix-agent-set-session-mode)
                    (local-set-key (kbd "C-c b") 'decknix-agent-switch-buffer)
                    (local-set-key (kbd "C-c e") 'decknix-agent-compose)
                    (local-set-key (kbd "C-c E") 'decknix-agent-compose-interrupt)
                    (local-set-key (kbd "C-c ?") decknix-agent-help-map)
                    (local-set-key (kbd "C-c r") 'agent-shell-rename-buffer)
                    ;; C-c x — copy region as format / reformat table.
                    ;; (C-c y is yasnippet's; C-c x is free here.)
                    (when (fboundp 'decknix-agent-copy-transient)
                      (local-set-key (kbd "C-c x") 'decknix-agent-copy-transient))
                    ;; C-c s — session sub-prefix (includes C-c s t — session-scoped tags)
                    (let ((map (make-sparse-keymap))
                          (tag-map (make-sparse-keymap)))
                      (define-key map (kbd "s") 'decknix-agent-session-picker)
                      (define-key map (kbd "n") 'decknix-agent-session-new)
                      (define-key map (kbd "f") 'decknix-agent-session-fork)
                      (define-key map (kbd "q") 'decknix-agent-session-quit)
                      (define-key map (kbd "g") 'decknix-agent-session-grep)
                      (define-key map (kbd "h") 'decknix-agent-session-history)
                      ;; C-c s c: open context viewer (bottom window,
                      ;; all turns, most-recent first).  C-u C-c s c
                      ;; falls back to the legacy inline ▶/▼ toggle.
                      (define-key map (kbd "c") 'decknix-agent-context-viewer-open-or-toggle)
                      ;; Timeline navigation (#136) — page the
                      ;; restored Context window without reloading
                      ;; the session JSON.  Buffer-local twins of
                      ;; `[' / `]' on the Context header keymap so
                      ;; the user does not need to land point on
                      ;; the header to advance the timeline.
                      (define-key map (kbd "[") 'decknix-agent-history-older)
                      (define-key map (kbd "]") 'decknix-agent-history-newer)
                      (define-key map (kbd "y") 'decknix-agent-session-copy-id)
                      (define-key map (kbd "d") 'decknix-agent-session-toggle-id-display)
                      (define-key map (kbd "l") 'decknix-agent-link-pr)
                      (define-key map (kbd "L") 'decknix-agent-link-repo)
                      (define-key map (kbd "u") 'decknix-agent-unlink-pr)
                      (define-key map (kbd "i") 'decknix-agent-session-info)
                      (define-key map (kbd "R") 'decknix-agent-session-restart)
                      ;; C-c s a — resourcing view (#145): sub-agents +
                      ;; linked PRs/repos for this conversation.
                      (define-key map (kbd "a") 'decknix-agent-resourcing)
                      ;; C-c s v — review the last exchange (twin of C-c A v),
                      ;; so the review verb lives under the session prefix too.
                      (define-key map (kbd "v") 'decknix-agent-review)
                      ;; C-c s P: interactive plan-review workbench (#157).
                      (define-key map (kbd "P") 'decknix-plan-review)
                      ;; C-c s j: per-session subtask-journey timeline (#155).
                      (define-key map (kbd "j") 'decknix-task-journey)
                      ;; C-c s t — session-scoped tags sub-prefix
                      (define-key tag-map (kbd "l") 'decknix-agent-tag-show)
                      (define-key tag-map (kbd "a") 'decknix-agent-tag-add)
                      (define-key tag-map (kbd "r") 'decknix-agent-tag-remove)
                      ;; C-c s t s — REPLACE the whole tag list.  add/remove
                      ;; are one-at-a-time, which is the wrong shape when a
                      ;; session has inherited a foreign tag set.
                      (define-key tag-map (kbd "s") 'decknix-agent-tag-set)
                      ;; C-c s t R / D — the global rename / delete, here
                      ;; too because a typo is noticed on the session that
                      ;; carries it, next to add/remove.
                      (define-key tag-map (kbd "R") 'decknix-agent-tag-rename)
                      (define-key tag-map (kbd "D") 'decknix-agent-tag-delete)
                      (define-key map (kbd "t") tag-map)
                      ;; C-c s O / U / < / > — URLs this session is handling.
                      (when (fboundp 'decknix-session-urls-bind-session-keys)
                        (decknix-session-urls-bind-session-keys map))
                      (local-set-key (kbd "C-c s") map))
                    ;; which-key labels for C-c s session sub-prefix
                    (when (fboundp 'which-key-add-key-based-replacements)
                      (which-key-add-key-based-replacements
                        "C-c s"   "session…"
                        "C-c s s" "picker (live+saved)"
                        "C-c s n" "new session"
                        "C-c s q" "quit session"
                        "C-c s g" "grep all sessions"
                        "C-c s h" "history"
                        "C-c s c" "view context history"
                        "C-c s [" "context: older turns"
                        "C-c s ]" "context: newer turns"
                        "C-c s y" "copy session ID"
                        "C-c s d" "toggle ID display"
                        "C-c s l" "link PR"
                        "C-c s L" "link repo+branch"
                        "C-c s u" "unlink PR / repo"
                        "C-c s i" "session info"
                        "C-c s R" "restart session"
                        "C-c s O" "open a URL from this session"
                        "C-c s U" "act on a URL (at point / pick)"
                        "C-c s <" "previous URL in buffer"
                        "C-c s >" "next URL in buffer"
                        "C-c s a" "resources (sub-agents/PRs)"
                        "C-c s P" "plan review (steps + diagrams)"
                        "C-c s j" "task journey (task->PR->deploy)"
                        "C-c s v" "review last exchange"
                        "C-c s t"   "tags…"
                        "C-c s t l" "list / filter by tag"
                        "C-c s t a" "add tag"
                        "C-c s t r" "remove tag"
                        "C-c s t s" "set tags"
                        "C-c s t R" "rename tag everywhere"
                        "C-c s t D" "delete tag everywhere"))
                    ;; Conditional bindings (may not be loaded)
                    (when (fboundp 'agent-shell-manager-toggle)
                      (local-set-key (kbd "C-c m") 'agent-shell-manager-toggle))
                    (when (fboundp 'agent-shell-workspace-toggle)
                      (local-set-key (kbd "C-c w") 'agent-shell-workspace-toggle))
                    ;; C-c W — open the sidebar action transient without
                    ;; leaving the agent-shell buffer.  The parent transient
                    ;; exposes Navigate / Quick / Actions and `T' for the
                    ;; toggles sub-transient, so a single binding covers
                    ;; every sidebar action from any agent-shell buffer.
                    (when (fboundp 'decknix-sidebar-transient)
                      (local-set-key (kbd "C-c W") 'decknix-sidebar-transient))
                    (when (fboundp 'decknix-attention-jump)
                      (local-set-key (kbd "C-c j") 'decknix-attention-jump))
                    ;; C-c i — context sub-prefix in-buffer
                    (when (fboundp 'decknix-context-panel)
                      (let ((map (make-sparse-keymap)))
                        (define-key map (kbd "i") 'decknix-context-list-issues)
                        (define-key map (kbd "p") 'decknix-context-list-prs)
                        (define-key map (kbd "c") 'decknix-context-show-ci)
                        (define-key map (kbd "r") 'decknix-context-show-reviews)
                        (define-key map (kbd "a") 'decknix-context-pin)
                        (define-key map (kbd "d") 'decknix-context-unpin)
                        (define-key map (kbd "g") 'decknix-context-browse)
                        (define-key map (kbd "f") 'decknix-context-forge-visit)
                        (local-set-key (kbd "C-c i") map))
                      (local-set-key (kbd "C-c I") 'decknix-context-toggle-or-panel)
                      ;; Restore pinned items from previous session, then
                      ;; refresh.  The refresh is idle-deferred AND fully
                      ;; asynchronous (`gh' runs via a subprocess) so
                      ;; restoring sessions -- each of which creates an
                      ;; agent-shell buffer and runs this hook -- never
                      ;; blocks user input on `gh' network latency.  The
                      ;; buffer is passed as a timer arg (not captured) so
                      ;; this works under the heredoc's dynamic binding.
                      (decknix--context-restore)
                      (run-with-idle-timer
                       0.5 nil
                       #'decknix--context-refresh-async-in-buffer
                       (current-buffer))
                      (decknix--context-start-ci-polling))
                    ;; In-buffer template prefix retired — `C-c Y' (doom
                    ;; snippet prefix) already covers `yas-insert-snippet',
                    ;; `yas-new-snippet', and `yas-visit-snippet-file'
                    ;; globally.  The global `C-c A t' agent template map
                    ;; is preserved for namespaced access.
                    ;; C-c c — commands sub-prefix in-buffer
                    (let ((map (make-sparse-keymap)))
                      (define-key map (kbd "c") 'decknix-agent-command-run)
                      (define-key map (kbd "n") 'decknix-agent-command-new)
                      (define-key map (kbd "e") 'decknix-agent-command-edit)
                      (local-set-key (kbd "C-c c") map))
                    ;; Session-scoped tags now live under `C-c s t' (a/l/r);
                    ;; see the C-c s sub-prefix block above.
                    ;; Unified header-line: status + tags + workspace + context
                    (decknix--header-update)
                    (decknix--header-start-timer)
                    (add-hook 'kill-buffer-hook #'decknix--header-stop-timer nil t)
                    ;; Scroll to fresh prompt after ACP init notifications settle.
                    ;; Upstream agent-shell-auggie emits a > Notices collapsible
                    ;; section shortly (~1-2 s) after a new session starts.  This
                    ;; notification goes through a path that does not always trigger
                    ;; the shell-maker--output-filter scroll advice (above), leaving
                    ;; the window stranded at the old prompt position and forcing the
                    ;; user to press RET once to reach the fresh prompt.  A 3-second
                    ;; one-shot timer fires after the notification has settled and
                    ;; scrolls all windows showing the buffer to point-max — safe
                    ;; because no reply is expected in the first 3 s and the window
                    ;; is only moved if no text has been typed (input region empty).
                    (let ((buf (current-buffer)))
                      (run-at-time
                       3.0 nil
                       (eval `(lambda ()
                                (when (buffer-live-p ,buf)
                                  (with-current-buffer ,buf
                                    (let* ((proc (get-buffer-process ,buf))
                                           (pm   (and proc
                                                      (process-live-p proc)
                                                      (process-mark proc))))
                                      (dolist (win (get-buffer-window-list ,buf nil t))
                                        ;; Only scroll if no user input has been
                                        ;; typed (process mark == point-max).
                                        (when (or (null pm) (>= pm (- (point-max) 1)))
                                          (set-window-point win (point-max))))))))
                             t)))))
      '';
    };
  };
}
