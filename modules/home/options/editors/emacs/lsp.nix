{ config, lib, pkgs, inputs, ... }:

with lib;

let
  cfg = config.programs.emacs.decknix.lsp;

  # Kotlin LSP choice.  JetBrains' official kotlin-lsp is IntelliJ-powered and
  # resolves modern Gradle monorepos (centralised repos, Google Artifact
  # Registry, JDK 25, Kotlin 2.4).  Our own derivation (`pkgs/kotlin-lsp',
  # v271.3588.0) unpacks the standalone archive and wraps `bin/intellij-server';
  # verified over stdio and Eglot (50 capabilities, `documentSymbol' and
  # `hover' on Gradle + GAR services).
  kotlinLspPath =
    if builtins.pathExists ../../pkgs/kotlin-lsp
    then ../../pkgs/kotlin-lsp
    else ../../../../../pkgs/kotlin-lsp;
  jetbrainsKotlinLsp =
    let drv = pkgs.callPackage kotlinLspPath { };
    in if builtins.elem pkgs.stdenv.hostPlatform.system
                        [ "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux" ]
       then drv else null;
  useJetBrainsKotlin =
    cfg.kotlin.enable && cfg.kotlin.useJetBrainsLsp && jetbrainsKotlinLsp != null;
  kotlinPkg = if useJetBrainsKotlin then jetbrainsKotlinLsp else pkgs.kotlin-language-server;

  # JDK selection per PROJECT, not per wrapper.
  #
  # `kotlin-language-server' ships a Nix wrapper that pins JAVA_HOME to
  # zulu 21, and that JDK is inherited by every `gradlew' the server shells
  # out to.  Our services target 25 (`jvmToolchain(25)'), so the classpath
  # resolution ran on the wrong JDK and left idle 21 daemons behind that
  # then contended with the interactive 25 daemons -- visible as two
  # hour-old JDK-21 GradleDaemons at 0% CPU while an `widget' build held
  # the shared cache locks.
  kotlinJdks = {
    "17" = pkgs.zulu17;
    "21" = pkgs.zulu21;
    "25" = pkgs.zulu25;
  };
  kotlinDefaultJdk = pkgs.zulu21;

  # Shared shell snippet that detects the JDK major version (17/21/25) declared
  # by the current project root (`$root/.java-version` or Gradle toolchain) and
  # exports `JAVA_HOME` + `PATH`.
  jdkSelectSnippet = ''
    root="''${PWD}"

    detect_jdk_major() {
      if [ -r "$root/.java-version" ]; then
        # "25", "25.0.1", "zulu-25" all reduce to the major.
        sed -E 's/[^0-9]*([0-9]+).*/\1/' "$root/.java-version" | head -1
        return
      fi
      # Gradle toolchain.  Searched broadly on purpose: the declaration is
      # often NOT in the root build file.  `marketx-integration' keeps it in
      # a convention plugin under buildSrc/src/main/kotlin/, five levels
      # down, and a shallower search silently fell back to the default --
      # the exact failure this function exists to remove.
      #
      # Highest version wins when several are found.  Running the server on
      # a NEWER JDK than a subproject asks for generally works; running on
      # an older one fails outright, so the asymmetry breaks the tie.
      find "$root" -maxdepth 5 \
           \( -name '*.gradle.kts' -o -name '*.gradle' \) \
           -not -path '*/build/*' -not -path '*/.git/*' \
           -not -path '*/node_modules/*' 2>/dev/null \
        | head -60 \
        | tr '\n' '\0' | xargs -0 grep -hoE '(jvmToolchain\(|JavaLanguageVersion\.of\()[0-9]+' 2>/dev/null \
        | grep -oE '[0-9]+' | sort -rn | head -1
    }

    major="$(detect_jdk_major || true)"
    case "''${major:-}" in
      17) export JAVA_HOME="${kotlinJdks."17"}" ;;
      21) export JAVA_HOME="${kotlinJdks."21"}" ;;
      25) export JAVA_HOME="${kotlinJdks."25"}" ;;
      *)  export JAVA_HOME="${kotlinDefaultJdk}" ;;
    esac
    export PATH="$JAVA_HOME/bin:$PATH"
    proj_hash="$(printf '%s' "$root" | /usr/bin/shasum -a 256 2>/dev/null | cut -c1-16 || printf 'default')"
  '';

  # The launcher to exec when falling back to fwcd `kotlin-language-server',
  # bypassing nixpkgs' own wrapper (which unconditionally exports JAVA_HOME to
  # zulu-21).
  kotlinInnerLauncher =
    if useJetBrainsKotlin then "${jetbrainsKotlinLsp}/bin/kotlin-lsp"
    else
      let wrapped = "${pkgs.kotlin-language-server}/bin/.kotlin-language-server-wrapped";
      in if builtins.pathExists wrapped
         then wrapped
         else throw ("decknix-kotlin-lsp: ${wrapped} is missing. nixpkgs' "
                     + "wrapper exports its own JAVA_HOME, so going through "
                     + "it would silently disable per-project JDK selection. "
                     + "Point kotlinInnerLauncher at the new unwrapped path.");

  # Kotlin LSP wrapper: selects JAVA_HOME per project, isolates caches, and
  # passes a deterministic per-project `--system-path' to JetBrains kotlin-lsp
  # so multiple open projects never collide on `intellij-server's lock and
  # warm indexes persist across restarts.
  kotlinServerWrapper = pkgs.writeShellScriptBin "decknix-kotlin-lsp" (''
    set -eu
    ${jdkSelectSnippet}
  '' + (if useJetBrainsKotlin then ''
    sys_dir="''${XDG_CACHE_HOME:-$HOME/.cache}/decknix/kotlin-lsp-system/''${proj_hash}"
    mkdir -p "$sys_dir"
    exec "${jetbrainsKotlinLsp}/bin/kotlin-lsp" --stdio "--system-path=$sys_dir" "$@"
  '' else ''
    export GRADLE_USER_HOME="''${XDG_CACHE_HOME:-$HOME/.cache}/decknix/kotlin-lsp-gradle"
    mkdir -p "$GRADLE_USER_HOME"
    if [ -d "$HOME/.gradle/caches/modules-2" ]; then
      export GRADLE_RO_DEP_CACHE="$HOME/.gradle/caches"
    fi
    exec "${kotlinInnerLauncher}" "$@"
  ''));

  # Java LSP (`jdtls') wrapper: selects JAVA_HOME per project, isolates the
  # Gradle user home, and uses a full-path hash for `-data' (upstream `jdtls.py'
  # hashes only `basename(cwd)', which collides across worktrees).
  jdtlsServerWrapper = pkgs.writeShellScriptBin "decknix-jdtls" ''
    set -eu
    ${jdkSelectSnippet}
    data_dir="''${XDG_CACHE_HOME:-$HOME/.cache}/decknix/jdtls-data/''${proj_hash}"
    mkdir -p "$data_dir"
    export GRADLE_USER_HOME="''${XDG_CACHE_HOME:-$HOME/.cache}/decknix/jdtls-gradle"
    mkdir -p "$GRADLE_USER_HOME"
    if [ -d "$HOME/.gradle/caches/modules-2" ]; then
      export GRADLE_RO_DEP_CACHE="$HOME/.gradle/caches"
    fi
    exec "${pkgs.jdt-language-server}/bin/jdtls" -data "$data_dir" "$@"
  '';

  # The java-debug plugin jar.  jdtls loads it as an OSGi bundle and only
  # then advertises `vscode.java.resolveClasspath' /
  # `vscode.java.startDebugSession' -- the two commands dape's `jdtls'
  # config drives.  Without the bundle dape refuses with "Jdtls instance
  # does not bundle java-debug-server", which is why JVM debugging is a
  # jdtls CONFIGURATION problem rather than a dape one.
  javaDebugExt = pkgs.vscode-extensions.vscjava.vscode-java-debug;
  javaDebugBundle =
    "${javaDebugExt}/share/vscode/extensions/vscjava.vscode-java-debug/server/"
    + "com.microsoft.java.debug.plugin-0.53.1.jar";

  # jdtls is registered with `decknix-eglot-jdtls' so `eglot-initialization-options'
  # supplies the declared JavaSE-17 / JavaSE-21 / JavaSE-25 runtimes (and the
  # java-debug OSGi bundle when JVM debugging is enabled).
  jdtlsBundlesElisp =
    optionalString (cfg.dap.enable && cfg.dapAdapters.jvm)
      '':bundles (vector "${javaDebugBundle}")'';
  jdtlsServerElisp = ''
          (defclass decknix-eglot-jdtls (eglot-lsp-server) ()
            :documentation "jdtls with multi-JDK runtimes and optional java-debug bundle.")
          (cl-defmethod eglot-initialization-options
            ((server decknix-eglot-jdtls))
            (ignore server)
            (list ${jdtlsBundlesElisp}
                  :settings
                  (list :java
                        (list :configuration
                              (list :runtimes
                                    (vector (list :name "JavaSE-17" :path "${kotlinJdks."17"}")
                                            (list :name "JavaSE-21" :path "${kotlinJdks."21"}")
                                            (list :name "JavaSE-25" :path "${kotlinJdks."25"}")))))))
          (add-to-list 'eglot-server-programs
                       '((java-mode java-ts-mode) decknix-eglot-jdtls
                         "${jdtlsServerWrapper}/bin/decknix-jdtls"))
  '';

  # Tree-sitter grammars, packaged the way Emacs expects to find them:
  # `$out/lib/libtree-sitter-<lang>.dylib'.  Curated rather than
  # `with-all-grammars' (128 grammars) -- only languages that have BOTH a
  # working `-ts-mode' and a real presence in this workspace.
  treesitGrammars = pkgs.emacsPackages.treesit-grammars.with-grammars (g: with g; [
    tree-sitter-kotlin tree-sitter-java tree-sitter-rust tree-sitter-go
    tree-sitter-bash tree-sitter-json tree-sitter-yaml tree-sitter-toml
    tree-sitter-dockerfile
  ]);

  # Remap classic modes to their tree-sitter variants.  Installing grammars
  # changes nothing on its own -- files still open in the classic mode --
  # so this is the half that makes them take effect.  Guarded by
  # `treesit-ready-p' so a missing grammar degrades to the classic mode
  # instead of erroring on every file of that type.
  treesitRemapElisp = optionalString cfg.treesit.remapModes ''
        ;; The grammar language is named EXPLICITLY rather than derived from
        ;; the mode name.  Deriving it needed `string-remove-suffix' (subr-x,
        ;; not autoloaded) and would silently break for any mode whose name
        ;; does not match its grammar -- a rule that holds for these four and
        ;; nothing guarantees for the next one.
        (dolist (spec (list (list 'java-mode   'java-ts-mode   'java)
                            (list 'rust-mode   'rust-ts-mode   'rust)
                            (list 'go-mode     'go-ts-mode     'go)
                            ;; Kotlin is DELIBERATELY absent.  `kotlin-ts-mode'
                            ;; queries node types (`null_literal',
                            ;; `boolean_literal') that nixpkgs'
                            ;; tree-sitter-kotlin does not define, so font-lock
                            ;; throws `treesit-query-error' on every redisplay
                            ;; chunk and the buffer is unusable:
                            ;;
                            ;;   Error during redisplay: (jit-lock-function 1)
                            ;;   signaled (treesit-query-error "Node type error
                            ;;   at" 3 "[(null_literal) (boolean_literal)] ...")
                            ;;
                            ;; The mode and the grammar are versioned
                            ;; independently and disagree.  `kotlin-mode'
                            ;; (classic) has no such dependency and is the more
                            ;; exercised of the two on this monolith, so the
                            ;; remap is worth less than the breakage it causes.
                            ;; Re-add only once a grammar/mode pair is verified
                            ;; to agree -- on a real .kt file, not by version
                            ;; numbers matching.
                            ))
          (let ((classic (nth 0 spec))
                (ts (nth 1 spec))
                (lang (nth 2 spec)))
            (when (and (fboundp ts) (treesit-ready-p lang t))
              (add-to-list 'major-mode-remap-alist (cons classic ts)))))
  '';

  # Eglot server-programs command for Kotlin (elisp list literal).
  # Always invokes `decknix-kotlin-lsp', which selects the per-project JDK and
  # dispatches to JetBrains `kotlin-lsp --stdio --system-path=...' (or fwcd
  # `kotlin-language-server' when `kotlin.useJetBrainsLsp' is false).
  kotlinServerElisp = ''("${kotlinServerWrapper}/bin/decknix-kotlin-lsp")'';
in
{
  options.programs.emacs.decknix.lsp = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Enable LSP (Language Server Protocol) support via Eglot.
        This provides IDE features like completions, go-to-definition,
        refactoring, and diagnostics for supported languages.
      '';
    };

    # === Language Server Options ===
    kotlin.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable Kotlin LSP support.";
    };

    kotlin.useJetBrainsLsp = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Use JetBrains' official kotlin-lsp (`pkgs/kotlin-lsp', v271.3588.0)
        instead of fwcd/kotlin-language-server.

        Powered by the IntelliJ analysis engine and Gradle Tooling API, resolving
        modern Gradle monorepos, Google Artifact Registry dependencies, JDK 25,
        and Kotlin 2.4.  Wrapped by `decknix-kotlin-lsp' with per-project
        `JAVA_HOME' (17/21/25) and per-project `--system-path'.
      '';
    };

    dapAdapters = {
      jvm = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Load the java-debug bundle into jdtls so dape can drive it.

          dape ships a `jdtls' debug config, but it refuses unless the jdtls
          instance advertises `vscode.java.resolveClasspath' -- a command that
          only appears once the java-debug OSGi bundle is loaded.  So this is
          jdtls configuration, not dape configuration, which is why the
          `C-c d' keymap has existed for a while with nothing to attach to.

          Java only.  Kotlin is NOT covered: dape's jdtls config is bound to
          `java-mode'/`java-ts-mode', and jdtls does not resolve Kotlin main
          classes.  Debugging the monolith therefore still means attaching to
          a JDWP port rather than launching from the editor.
        '';
      };

      rust = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Install lldb, whose `lldb-dap' backs dape's `lldb-dap' config.

          `codelldb' is the richer adapter and dape supports it too, but it is
          a large Rust build from a VS Code extension; lldb-dap is already
          part of a toolchain we can install cheaply.  Swap if the extra
          formatting and expression support proves worth the build.
        '';
      };

      go = mkOption {
        type = types.bool;
        default = true;
        description = "Install delve, which backs dape's `dlv' config.";
      };
    };

    treesit = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Install tree-sitter grammars and put them on `treesit-extra-load-path'.

          Without this, every `*-ts-mode' referenced in `eglot-server-programs'
          is wired to a mode that cannot load: the grammar is missing, the mode
          errors on entry, and the server is attached to something that never
          activates.  Grammars come from nixpkgs rather than
          `treesit-install-language-grammar', which compiles at runtime and
          would not reproduce on a fresh machine.
        '';
      };

      remapModes = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Remap major modes to their tree-sitter variants where both the mode
          and its grammar are present (Kotlin, Java, Rust, Go).

          Installing grammars alone changes nothing: files still open in the
          classic mode.  This is the half that makes them take effect.

          Turn off if a `-ts-mode' proves less capable than its classic
          counterpart -- notably `kotlin-ts-mode', which is third-party and
          less exercised than `kotlin-mode' on the monolith.
        '';
      };
    };

    terraform.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Install terraform-ls and wire it as the Eglot server for `.tf' files.

        The largest unsupported surface in the workspace: 334 `.tf' files
        against 3 `Cargo.toml', concentrated in `terraform-platform' where a
        great deal of the real work happens.
      '';
    };

    rust.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Install rust-analyzer and wire it as the Eglot server for Rust.

        Distinct from `languages.rust.enable', which only provides the major
        mode.  That option's name implied LSP support it never delivered:
        highlighting without navigation.
      '';
    };

    go.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Install gopls (and go) and wire it as the Eglot server for Go.

        Distinct from `languages.go.enable', which only provides the major
        mode -- see `rust.enable' above for why the distinction is spelled out.
      '';
    };

    swift.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Wire `sourcekit-lsp' (`xcrun sourcekit-lsp' on macOS) as the Eglot
        server for Swift (`swift-mode' and `swift-ts-mode').
      '';
    };

    python.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Install pyright and wire it as the Eglot server for Python.

        `languages.python.enable' only provides the major mode, the same
        trap as `rust.enable' / `go.enable' -- highlighting without
        navigation.  pyright is the LSP half.  The workspace has ~9 Python
        files, small but until now entirely unsupported.

        pyright, NOT basedpyright: basedpyright is not on the binary cache
        (404) and builds LLVM/clang from source -- an hours-long build on
        every switch until it lands in cache, which for darwin it may never.
        pyright is fully cached (18 MB fetch, no build) and gives the same
        `pyright-langserver --stdio' entry point; the fork's extra strict
        checks are not worth a clang toolchain build for navigation.
      '';
    };

    java.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable Java LSP support via eglot-java (uses jdt-language-server).";
    };

    nix.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Install nixd and wire it as the Eglot server for Nix files, so
        flake/home-manager configs get completion, go-to-definition, and
        diagnostics.  nixd resolves flake attrs (unlike the lighter `nil').
      '';
    };

    # === Debug Adapter Protocol ===
    dap.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable DAP (Debug Adapter Protocol) support via dape.";
    };

    # === UI Enhancements ===
    eldocBox.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable eldoc-box for enhanced documentation popups.";
    };
  };

  config = mkIf cfg.enable {
    # Install language servers via Nix
    home.packages =
      (optionals cfg.kotlin.enable [ kotlinPkg kotlinServerWrapper ])
      ++ (optionals cfg.java.enable [ pkgs.jdt-language-server jdtlsServerWrapper ])
      ++ (optionals cfg.nix.enable [ pkgs.nixd ])
      ++ (optionals cfg.terraform.enable [ pkgs.terraform-ls ])
      ++ (optionals cfg.rust.enable [ pkgs.rust-analyzer pkgs.cargo pkgs.rustc ])
      ++ (optionals cfg.go.enable [ pkgs.gopls pkgs.go ])
      ++ (optionals cfg.python.enable [ pkgs.pyright ])
      ++ (optionals cfg.treesit.enable [ treesitGrammars ])
      ++ (optionals (cfg.dap.enable && cfg.dapAdapters.jvm) [ javaDebugExt ])
      ++ (optionals (cfg.dap.enable && cfg.dapAdapters.rust) [ pkgs.lldb ])
      ++ (optionals (cfg.dap.enable && cfg.dapAdapters.go) [ pkgs.delve ]);

    programs.emacs = {
      extraPackages = epkgs: with epkgs;
        # Eglot is built-in to Emacs 29+, but we ensure it's available.
        # (eglot-java dropped — Java is driven directly via jdtls, see below.)
        [ eglot ]
        ++ (optionals cfg.eldocBox.enable [ eldoc-box ])
        ++ (optionals cfg.dap.enable [ dape ]);

      extraConfig = ''
        ;;; LSP Configuration (Eglot)
        ;;; Generated by decknix - provides IDE features via Language Server Protocol

        ;; == Project root markers for Gradle, Nix, Rust, Go & Swift ==
        ;; Ensures `project.el' and Eglot anchor at the multi-module Gradle
        ;; root (`settings.gradle.kts' / `settings.gradle'), Nix flake root
        ;; (`flake.nix'), subdirectory Rust crate (`Cargo.toml'), Go workspace
        ;; or module (`go.work' / `go.mod'), or Swift package (`Package.swift').
        (with-eval-after-load 'project
          (dolist (marker '("settings.gradle.kts" "settings.gradle" "flake.nix"
                            "Cargo.toml" "go.work" "go.mod" "Package.swift"))
            (add-to-list 'project-vc-extra-root-markers marker)))

        ;; == Review-worktree guard for JVM language servers ==
        ;; Ephemeral PR review worktrees (`-worktrees/review-*' or `/review-pr-*')
        ;; skip automatic Gradle/JVM server startup on buffer open so reading a
        ;; diff never triggers a multi-minute cold Gradle import (`specs/language-tooling.md'
        ;; section 5.0.1).  Manual `M-x eglot' still connects on demand.
        (defun decknix--review-worktree-buffer-p (&optional buffer)
          "Non-nil when BUFFER visits a file inside an ephemeral PR review worktree."
          (let ((path (buffer-file-name (or buffer (current-buffer)))))
            (and (stringp path)
                 (string-match-p "\\(?:-worktrees/review-\\|/review-pr-\\)" path)
                 t)))

        (defun decknix--eglot-ensure-jvm ()
          "Start Eglot in a JVM buffer unless it is inside a PR review worktree."
          (unless (decknix--review-worktree-buffer-p (current-buffer))
            (eglot-ensure)))

        ;; == Eglot: Built-in LSP client ==
        (use-package eglot
          :commands (eglot eglot-ensure)
          :hook ((kotlin-mode . decknix--eglot-ensure-jvm)
                 (kotlin-ts-mode . decknix--eglot-ensure-jvm)
                 (java-mode . decknix--eglot-ensure-jvm)
                 (java-ts-mode . decknix--eglot-ensure-jvm)
                 (nix-mode . eglot-ensure)
                 (terraform-mode . eglot-ensure)
                 (rust-mode . eglot-ensure)
                 (rust-ts-mode . eglot-ensure)
                 (go-mode . eglot-ensure)
                 (go-ts-mode . eglot-ensure)
                 (swift-mode . eglot-ensure)
                 (swift-ts-mode . eglot-ensure)
                 (python-mode . eglot-ensure)
                 (python-ts-mode . eglot-ensure))
          :config
          ;; Performance tuning
          (setq eglot-events-buffer-size 0           ; Disable events buffer for performance
                eglot-autoshutdown t                 ; Shutdown server when last buffer closed
                eglot-sync-connect nil               ; Don't block on connection
                ;; `kotlin-language-server' spends its whole `initialize' in
                ;; Gradle, and it is far slower than it looks.  MEASURED on
                ;; marketx-integration, a SMALL service (377 source files),
                ;; by driving the server over stdio and reading its
                ;; `window/logMessage' channel:
                ;;
                ;;   cold (DB rebuild)                        191.5s
                ;;   warm                                      99.3s
                ;;   concurrent with an `widget' Gradle build  >360s, no answer
                ;;
                ;; It is not hung in that last case and it is not an Eglot
                ;; fault; the server shells out to `gradlew' once PER
                ;; SUBPROJECT PER TASK TYPE (`kotlinLSPProjectDeps' and
                ;; `kotlinLSPKotlinDSLDeps'), and its two async workers
                ;; duplicate several of those runs.  So the cost scales with
                ;; subproject count, not repository size -- which is why the
                ;; monolith-versus-service intuition was wrong here.
                ;;
                ;; 300s sat right in the middle of that spread: fine warm,
                ;; fine cold when idle, and a guaranteed failure whenever a
                ;; build was running.  That is the worst place for a timeout,
                ;; because it fails intermittently and looks like a hang.
                ;; 900s is past the slowest observed case.  Async connect
                ;; means waiting costs nothing but an unmanaged buffer.
                eglot-connect-timeout 900
                eglot-extend-to-xref t)              ; Use LSP for xref

          ;; Keybindings (using C-c l prefix for LSP commands)
          :bind (:map eglot-mode-map
                 ("C-c l r" . eglot-rename)
                 ("C-c l a" . eglot-code-actions)
                 ("C-c l f" . eglot-format)
                 ("C-c l F" . eglot-format-buffer)
                 ("C-c l d" . eldoc)
                 ("C-c l i" . eglot-find-implementation)
                 ("C-c l t" . eglot-find-typeDefinition)
                 ("C-c l h" . eglot-inlay-hints-mode)))

      '' + optionalString cfg.kotlin.enable ''
        ;; == Kotlin: keep the idle path OFF the language server ==
        ;;
        ;; fwcd 1.3.13 answers slowly on a large Gradle project -- measured
        ;; 1371s (22.9 min) just to complete `initialize' on an `widget'
        ;; worktree, and it stays slow afterwards.  The default Emacs idle
        ;; wiring asks it something every time point settles:
        ;;
        ;;   corfu-auto (0.2s)  -> `eglot-completion-at-point', which is a
        ;;                         SYNCHRONOUS `jsonrpc-request'
        ;;   eldoc (0.5s)       -> hover AND signatureHelp, and the
        ;;                         `compose' strategy waits for EVERY
        ;;                         documentation function to report
        ;;   inlay hints        -> re-requested on scroll
        ;;
        ;; The synchronous completion is the one that freezes Emacs: point
        ;; stops on a symbol, the request goes out, and nothing moves until
        ;; the server answers or the user presses C-g (reported: three
        ;; times, then `Quit').  Reproduced from a script -- a bounded
        ;; `jsonrpc-request' against a live Kotlin buffer hung rather than
        ;; honouring its own timeout.
        ;;
        ;; So: nothing on the idle path may talk to THIS server.  Completion
        ;; still works on demand (`C-M-i'), hover on demand (`C-c l d'), and
        ;; inlay hints toggle with `C-c l h'.  Scoped to Kotlin buffers
        ;; managed by eglot, so every other language keeps its defaults.
        (defun decknix--kotlin-eglot-calm-idle-path ()
          "Stop idle-triggered LSP requests in this JVM (Kotlin/Java) buffer.
Leaves the on-demand commands alone; only the automatic paths are cut so
background Gradle imports never freeze Emacs on a synchronous completion
request."
          (when (derived-mode-p 'kotlin-mode 'kotlin-ts-mode
                                'java-mode 'java-ts-mode)
            ;; The synchronous one.  This is the freeze.
            (setq-local corfu-auto nil)
            ;; `compose' waits for hover AND signatureHelp before showing
            ;; anything; `enthusiast' takes the first that answers, so a
            ;; slow server costs nothing once flymake has replied.
            (setq-local eldoc-documentation-strategy
                        #'eldoc-documentation-enthusiast)
            ;; Give the server a wider berth before it is asked at all.
            (setq-local eldoc-idle-delay 2.0)
            (when (bound-and-true-p eglot-inlay-hints-mode)
              (eglot-inlay-hints-mode -1))))

        (add-hook 'eglot-managed-mode-hook
                  #'decknix--kotlin-eglot-calm-idle-path)

        ;; == Kotlin Language Server ==
        ;; JetBrains kotlin-lsp (nix-casks) where available, else fwcd — the
        ;; command is chosen in lsp.nix (`kotlinServerElisp').
        (with-eval-after-load 'eglot
          (add-to-list 'eglot-server-programs
                       '((kotlin-mode kotlin-ts-mode) . ${kotlinServerElisp})))

      '' + optionalString cfg.nix.enable ''
        ;; == Nix Language Server (nixd) ==
        ;; nixd is installed via Nix; resolves flake attrs (unlike `nil').
        ;; `nix-mode' only: `nix-ts-mode' is a separate package that is NOT
        ;; installed, so listing it wired nixd to a mode that could never
        ;; load.  Harmless in effect, misleading in the config -- it read as
        ;; though tree-sitter Nix was supported.
        (with-eval-after-load 'eglot
          (add-to-list 'eglot-server-programs
                       '(nix-mode . ("nixd"))))

      '' + optionalString cfg.treesit.enable ''
        ;; == Tree-sitter grammars ==
        ;; Emacs looks for `libtree-sitter-<lang>.dylib' on
        ;; `treesit-extra-load-path'.  The nixpkgs helper lays the grammars
        ;; out under that exact naming, so this is a single path entry
        ;; rather than a pile of symlinks we would have to maintain.
        ;; `require' first: both `treesit-extra-load-path' and
        ;; `treesit-ready-p' are autoload-less members of `treesit', so
        ;; touching either before it loads is a void-variable/void-function
        ;; error at startup.  Verified the hard way in batch.
        (require 'treesit)
        (add-to-list 'treesit-extra-load-path "${treesitGrammars}/lib")
${treesitRemapElisp}
      '' + optionalString cfg.terraform.enable ''
        ;; == Terraform Language Server ==
        ;; The workspace's largest unsupported surface until now: 334 .tf
        ;; files, nearly all in `terraform-platform'.
        (with-eval-after-load 'eglot
          (add-to-list 'eglot-server-programs
                       '(terraform-mode . ("terraform-ls" "serve"))))

      '' + optionalString cfg.rust.enable ''
        ;; == Rust Language Server (rust-analyzer) ==
        ;; `languages.rust.enable' only ever added the major mode, so Rust
        ;; buffers had highlighting and no navigation while the option name
        ;; suggested otherwise.  This is the half that was missing.
        (with-eval-after-load 'eglot
          (add-to-list 'eglot-server-programs
                       '((rust-mode rust-ts-mode) . ("rust-analyzer"))))

      '' + optionalString cfg.go.enable ''
        ;; == Go Language Server (gopls) ==
        ;; Same gap as Rust: the mode was enabled, the server never was.
        (with-eval-after-load 'eglot
          (add-to-list 'eglot-server-programs
                       '((go-mode go-ts-mode) . ("gopls"))))

      '' + optionalString cfg.swift.enable ''
        ;; == Swift Language Server (sourcekit-lsp) ==
        ;; On macOS, Xcode / CommandLineTools provides `sourcekit-lsp' via
        ;; `/usr/bin/xcrun sourcekit-lsp'.
        (with-eval-after-load 'eglot
          (add-to-list 'eglot-server-programs
                       (cons '(swift-mode swift-ts-mode)
                             (if (eq system-type 'darwin)
                                 '("/usr/bin/xcrun" "sourcekit-lsp")
                               '("sourcekit-lsp")))))

      '' + optionalString cfg.python.enable ''
        ;; == Python Language Server (pyright) ==
        ;; Same gap as Rust and Go: `languages.python.enable' added the mode,
        ;; never a server.  pyright ships `pyright-langserver', which speaks
        ;; LSP over stdio.  (pyright not basedpyright: the fork builds
        ;; LLVM/clang from source and is not cached -- see the option doc.)
        (with-eval-after-load 'eglot
          (add-to-list 'eglot-server-programs
                       '((python-mode python-ts-mode)
                         . ("pyright-langserver" "--stdio"))))

      '' + optionalString cfg.java.enable ''
        ;; == Java Language Server (jdtls, driven directly) ==
        ;; The nix `jdtls' is a Python launcher for eclipse.jdt.ls that speaks
        ;; LSP over stdio and manages its own -data dir, so Eglot drives it
        ;; directly — mirroring the Kotlin setup.  We deliberately do NOT use
        ;; `eglot-java': it expects to locate/download its own jdt.ls bundle
        ;; and never wires the nix `jdtls' into `eglot-server-programs', so
        ;; Eglot silently failed to connect on java-mode buffers (verified on
        ;; the widget monolith).  jdtls imports the Gradle project itself; the
        ;; java-mode `eglot-ensure' hook above starts it.
        (with-eval-after-load 'eglot
${jdtlsServerElisp})

      '' + optionalString cfg.eldocBox.enable ''
        ;; == Eldoc-box: Enhanced documentation popups ==
        (use-package eldoc-box
          :hook (eglot-managed-mode . eldoc-box-hover-mode)
          :bind (:map eglot-mode-map
                 ("C-c l k" . eldoc-box-help-at-point))
          :config
          (setq eldoc-box-clear-with-C-g t
                eldoc-box-max-pixel-width 600
                eldoc-box-max-pixel-height 400))

      '' + optionalString cfg.dap.enable ''
        ;; == Dape: Debug Adapter Protocol ==
        (use-package dape
          :commands (dape dape-breakpoint-toggle)
          :bind (("C-c d d" . dape)
                 ("C-c d b" . dape-breakpoint-toggle)
                 ("C-c d B" . dape-breakpoint-remove-all)
                 ("C-c d n" . dape-next)
                 ("C-c d s" . dape-step-in)
                 ("C-c d o" . dape-step-out)
                 ("C-c d c" . dape-continue)
                 ("C-c d r" . dape-restart)
                 ("C-c d q" . dape-quit))
          :config
          ;; Save buffers on startup
          (add-hook 'dape-on-start-hooks (lambda () (save-some-buffers t t)))

          ;; Kotlin debug adapter (kotlin-debug-adapter)
          ;; Note: Requires kotlin-debug-adapter to be installed separately
          (add-to-list 'dape-configs
                       '(kotlin-debug
                         modes (kotlin-mode kotlin-ts-mode)
                         command "kotlin-debug-adapter"
                         :type "kotlin"
                         :request "launch"
                         :mainClass (lambda () (read-string "Main class: "))
                         :projectRoot (lambda () (project-root (project-current t))))))

      '' + ''
        ;; == Completion integration ==
        ;; Eglot integrates with completion-at-point, which Corfu uses
        ;; No additional configuration needed - just works with the completion stack
      '';
    };
  };
}

