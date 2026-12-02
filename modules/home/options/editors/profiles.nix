{ config, lib, pkgs, inputs ? { }, emacsFlake ? (inputs.emacs-flake or inputs.deckmacs or ((inputs.decknix.inputs or {}).deckmacs or null)), ... }:

with lib;

let
  hasDeckmacs = (emacsFlake != null) && !(inputs ? emacs-flake);
  # Vim profile tiers
  vimProfile = config.decknix.editors.vim.profile;

  # Emacs flavour & profile tiers
  emacsCfg = config.decknix.editors.emacs;
  emacsFlavour = emacsCfg.flavour;
  emacsProfile = emacsCfg.profile;

  hostSys = pkgs.stdenv.hostPlatform.system;
  flakePkgs = if emacsFlake != null then (emacsFlake.packages or { }).${hostSys} or { } else { };
  flakeEmacsPkg = flakePkgs.default or flakePkgs.emacs or null;

  # Emacs tier membership
  # Each module lists the minimum tier that includes it
  emacsTiers = {
    # minimal tier — core essentials
    completion = [ "minimal" "standard" "full" ];
    editing    = [ "minimal" "standard" "full" ];
    ui         = [ "minimal" "standard" "full" ];
    undo       = [ "minimal" "standard" "full" ];
    project    = [ "minimal" "standard" "full" ];

    # standard tier — daily development
    development = [ "standard" "full" ];
    magit       = [ "standard" "full" ];
    treemacs    = [ "standard" "full" ];
    languages   = [ "standard" "full" ];
    welcome     = [ "standard" "full" ];

    # full tier — power-user features
    lsp        = [ "full" ];
    org        = [ "full" ];
    http       = [ "full" ];
    agentShell = [ "full" ];
  };

  emacsEnabled = module:
    emacsProfile != "custom" && builtins.elem emacsProfile (emacsTiers.${module} or []);

in {
  options.decknix.editors = {
    vim.profile = mkOption {
      type = types.enum [ "minimal" "standard" "custom" ];
      default = "standard";
      description = ''
        Vim editor profile tier.

        - minimal:  Base config only (set exrc, number, secure)
        - standard: Base + whitespace + skim (fuzzy finder) plugins (default)
        - custom:   User-provided configuration (disables framework vim config)
      '';
    };

    emacs.flavour = mkOption {
      type = types.enum [ "none" "basic" "deckmacs" "custom" ];
      default =
        if config.decknix.editors.emacs.profile == "custom" || (inputs ? emacs-flake) then "custom"
        else if config.decknix.adoption.components.emacs.enable then "deckmacs"
        else "basic";
      defaultText = literalExpression ''if inputs ? emacs-flake then "custom" else if config.decknix.adoption.components.emacs.enable then "deckmacs" else "basic"'';
      description = ''
        Which Emacs distribution flavour to configure:

        - none:     Do not install or manage Emacs.
        - basic:    Lightweight starter Emacs (`programs.emacs` with sensible defaults,
                    modus-themes, vertico/orderless/consult, magit, and which-key;
                    no background daemon or agent-shell workspace). Default for
                    adoption tiers 1 to 3.
        - deckmacs: Full opinionated deckmacs distribution (`inputs.deckmacs`),
                    launchd daemon, and agent-shell workspace/boards/hub. Default
                    for adoption tier 4+.
        - custom:   Bring your own Emacs flake (`inputs.emacs-flake` passed to
                    `mkSystem`, auto-importing its `darwinModules`, `homeModules` /
                    `homeManagerModules`, `overlays.default`, and
                    `packages.<system>.default`) or point `decknix.editors.emacs`
                    at a nixpkgs Emacs + `extraPackages` / `configSource`.
      '';
    };

    emacs.package = mkOption {
      type = types.package;
      default = if flakeEmacsPkg != null then flakeEmacsPkg else pkgs.emacs;
      defaultText = literalExpression "emacsFlake.packages.\${system}.default or pkgs.emacs";
      description = ''
        The Emacs package or custom flake derivation to install when `flavour`
        is `"basic"` or `"custom"` (for example `pkgs.emacs30`,
        `pkgs.emacs-pgtk`, or `inputs.my-emacs.packages.''${system}.default`).
      '';
    };

    emacs.extraPackages = mkOption {
      type = hm.types.selectorFunction;
      default = _epkgs: [ ];
      defaultText = literalExpression "_epkgs: [ ]";
      example = literalExpression "epkgs: with epkgs; [ magit vertico vterm ]";
      description = ''
        Extra Emacs packages bundled into `programs.emacs` when `flavour` is
        `"custom"` (or added alongside the starter set when `flavour` is `"basic"`).
      '';
    };

    emacs.extraConfig = mkOption {
      type = types.lines;
      default = "";
      description = ''
        Extra Elisp configuration appended to `programs.emacs.extraConfig` when
        `flavour` is `"custom"` or `"basic"`.
      '';
    };

    emacs.configSource = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = literalExpression "inputs.my-emacs-config";
      description = ''
        Optional path or flake input containing your Emacs configuration
        directory (for example a Doom Emacs, Spacemacs, or custom `init.el`
        tree) to link at `decknix.editors.emacs.configTarget` when `flavour`
        is `"custom"`. When `null`, `~/.config/emacs` and `~/.emacs.d` are left
        unmanaged.
      '';
    };

    emacs.configTarget = mkOption {
      type = types.str;
      default = ".config/emacs";
      example = ".emacs.d";
      description = ''
        Home-relative target directory where `decknix.editors.emacs.configSource`
        is linked when `flavour = "custom"` and `configSource` is non-null.
      '';
    };

    emacs.profile = mkOption {
      type = types.enum [ "minimal" "standard" "full" "custom" ];
      default = "full";
      description = ''
        Emacs editor profile tier.

        - minimal:  Core + completion + editing + ui + undo + project
        - standard: Minimal + development + magit + treemacs + languages + welcome
        - full:     Standard + lsp + org + http + agent-shell (default)
        - custom:   User-provided configuration (disables framework emacs config)
      '';
    };
  };

  config = mkMerge [
    # --- Vim tiering ---
    (mkIf (vimProfile == "minimal") {
      programs.vim.decknix.whitespace.enable = mkDefault false;
      programs.vim.decknix.skim.enable = mkDefault false;
    })
    (mkIf (vimProfile == "standard") {
      programs.vim.decknix.whitespace.enable = mkDefault true;
      programs.vim.decknix.skim.enable = mkDefault true;
    })
    (mkIf (vimProfile == "custom") {
      programs.vim.enable = mkDefault false;
      programs.vim.decknix.whitespace.enable = mkDefault false;
      programs.vim.decknix.skim.enable = mkDefault false;
    })

    # --- Emacs flavour & tiering ---
    (mkIf (emacsFlavour == "none") ({
      programs.emacs.enable = mkDefault false;
    } // optionalAttrs hasDeckmacs {
      programs.emacs.decknix.enable = mkDefault false;
    }))
    (mkIf (emacsFlavour == "basic") {
      programs.emacs = {
        enable = mkDefault true;
        package = mkDefault emacsCfg.package;
        extraPackages = epkgs: (with epkgs; [
          modus-themes
          exec-path-from-shell
          vertico
          orderless
          marginalia
          consult
          which-key
          magit
        ]) ++ (emacsCfg.extraPackages epkgs);
        extraConfig = ''
          ;;; Decknix Basic Emacs Starter Configuration
          (setq inhibit-startup-message t
                initial-scratch-message nil
                ring-bell-function 'ignore
                make-backup-files nil
                auto-save-default nil
                create-lockfiles nil)
          (when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
          (when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
          (column-number-mode 1)
          (global-auto-revert-mode 1)
          (recentf-mode 1)
          (savehist-mode 1)
          (electric-pair-mode 1)
          (show-paren-mode 1)
          (set-language-environment "UTF-8")
          (when (or (daemonp) (memq window-system '(mac ns x)))
            (when (require 'exec-path-from-shell nil t)
              (exec-path-from-shell-initialize)))
          (when (require 'modus-themes nil t)
            (load-theme 'modus-vivendi t))
          (when (require 'vertico nil t) (vertico-mode 1))
          (when (require 'marginalia nil t) (marginalia-mode 1))
          (when (require 'orderless nil t)
            (setq completion-styles '(orderless basic)))
          (when (require 'which-key nil t) (which-key-mode 1))
          ${emacsCfg.extraConfig}
        '';
      } // optionalAttrs hasDeckmacs {
        decknix.enable = mkDefault false;
      };
    })
    (mkIf (emacsFlavour == "custom" || emacsProfile == "custom") {
      programs.emacs = {
        enable = mkDefault true;
        package = mkDefault emacsCfg.package;
        extraPackages = emacsCfg.extraPackages;
        extraConfig = mkIf (emacsCfg.extraConfig != "") emacsCfg.extraConfig;
      } // optionalAttrs hasDeckmacs {
        decknix.enable = mkDefault false;
      };
      home.file = mkIf (emacsCfg.configSource != null) {
        "${emacsCfg.configTarget}" = {
          source = emacsCfg.configSource;
          recursive = true;
        };
      };
    })
    (mkIf (emacsFlavour == "deckmacs" && emacsProfile != "custom") (optionalAttrs hasDeckmacs {
      programs.emacs.decknix.enable             = mkDefault true;
      programs.emacs.decknix.completion.enable  = mkDefault (emacsEnabled "completion");
      programs.emacs.decknix.editing.enable     = mkDefault (emacsEnabled "editing");
      programs.emacs.decknix.ui.enable          = mkDefault (emacsEnabled "ui");
      programs.emacs.decknix.undo.enable        = mkDefault (emacsEnabled "undo");
      programs.emacs.decknix.project.enable     = mkDefault (emacsEnabled "project");
      programs.emacs.decknix.development.enable = mkDefault (emacsEnabled "development");
      programs.emacs.decknix.magit.enable       = mkDefault (emacsEnabled "magit");
      programs.emacs.decknix.treemacs.enable    = mkDefault (emacsEnabled "treemacs");
      programs.emacs.decknix.languages.enable   = mkDefault (emacsEnabled "languages");
      programs.emacs.decknix.welcome.enable     = mkDefault (emacsEnabled "welcome");
      programs.emacs.decknix.lsp.enable         = mkDefault (emacsEnabled "lsp");
      programs.emacs.decknix.org.enable         = mkDefault (emacsEnabled "org");
      programs.emacs.decknix.http.enable        = mkDefault (emacsEnabled "http");
      programs.emacs.decknix.agentShell.enable  = mkDefault (emacsEnabled "agentShell");
    }))
  ];
}

