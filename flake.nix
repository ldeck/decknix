{
  description = "decknix: Shared Team Nix Configuration";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-25.11";

    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    nix-darwin = {
      url = "github:LnL7/nix-darwin/nix-darwin-25.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/release-25.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-casks = {
      url = "github:atahanyorganci/nix-casks/archive";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    deckmacs = {
      url = "github:ldeck/deckmacs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    flake-parts.url = "github:hercules-ci/flake-parts";
  };

  outputs = inputs@{ self, nixpkgs, flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux" ];

      # make 'pkgs.decknix' available to any module that uses this overlay.
      flake.overlays.default = final: prev:
        let
          rustPkgs = import inputs.nixpkgs-unstable {
            inherit (final.stdenv.hostPlatform) system;
            inherit (final) config;
          };
          rustArgs = { inherit (rustPkgs) rustPlatform; };
        in
        {
          decknix-cli = final.callPackage ./pkgs/decknix-cli/default.nix rustArgs;
          decknix-hub = final.callPackage ./pkgs/decknix-hub/default.nix rustArgs;
          decknix-agent-broker = final.callPackage ./pkgs/decknix-agent-broker/default.nix rustArgs;
          nix-open = final.callPackage ./pkgs/nix-open/default.nix rustArgs;
          # ACP bridges for agent-shell providers (not yet in nixpkgs)
          claude-agent-acp = final.callPackage ./pkgs/claude-agent-acp/default.nix { };
          pi-acp = final.callPackage ./pkgs/pi-acp/default.nix { };
          # Code-intelligence graph served to agents over MCP (not in nixpkgs)
          gortex = final.callPackage ./pkgs/gortex/default.nix { };
        };

      perSystem = { config, self', inputs', pkgs, system, ... }:
        let
          rustPkgs = import inputs.nixpkgs-unstable {
            inherit system;
            inherit (pkgs) config;
          };
          rustArgs = { inherit (rustPkgs) rustPlatform; };
          docsOptions = import ./docs/generate-options.nix {
            inherit pkgs inputs;
            inherit (inputs) self;
          };
        in
        {
        # --- Expose the Decknix CLI Package ---
        # This allows you to run 'nix run .#decknix' or 'nix build'
        packages.decknix-cli = pkgs.callPackage ./pkgs/decknix-cli/default.nix rustArgs;
        packages.decknix-hub = pkgs.callPackage ./pkgs/decknix-hub/default.nix rustArgs;
        packages.decknix-agent-broker = pkgs.callPackage ./pkgs/decknix-agent-broker/default.nix rustArgs;
        packages.nix-open = pkgs.callPackage ./pkgs/nix-open/default.nix rustArgs;
        packages.claude-agent-acp = pkgs.callPackage ./pkgs/claude-agent-acp/default.nix { };
        packages.pi-acp = pkgs.callPackage ./pkgs/pi-acp/default.nix { };
        packages.gortex = pkgs.callPackage ./pkgs/gortex/default.nix { };

        # Set it as the default so 'nix run' works without arguments
        packages.default = config.packages.decknix-cli;

        # Generated options reference for the docs site, and the check that
        # keeps it complete (docs/generate-options.nix).
        packages.docs-options = docsOptions.json;
        checks.docs-options-coverage = docsOptions.coverage;
        # macOS cannot reproduce the Linux-only regex stack overflow that
        # docs CI hits, so keep regex out of the generator by inspection.
        checks.docs-options-regex-free =
          import ./tests/docs-options-regex-free.nix { inherit pkgs; };

        # Adoption tiers evaluate and gate the right components
        # (tests/adoption.nix).
        checks.adoption-tiers = import ./tests/adoption.nix {
          inherit pkgs inputs;
          inherit (inputs) self;
        };

        # Secrets left in the flake dir are warned about, by path only
        # (tests/secret-warnings.nix).
        checks.secret-warnings = import ./tests/secret-warnings.nix {
          inherit pkgs;
          inherit (inputs) self;
        };

        # The iap-proxy package never builds a proxy that binds all
        # interfaces (tests/iap-proxy.nix).
        checks.iap-proxy-bind = import ./tests/iap-proxy.nix { inherit pkgs; };

        # Devshell for working on decknix itself
        devShells.default = pkgs.mkShell {
          packages = [
            # nix
            pkgs.nixpkgs-fmt

            # rust
            pkgs.cargo
            pkgs.rustc
            pkgs.rustfmt
          ];
        };
      };

      flake = {
        # 1. EXPOSE DECKNIX LIBS HERE
        # This allows downstream flakes to use e.g., inputs.decknix.lib.configLoader
        lib = import ./lib;

        # 2. EXPOSED MODULES
        # These are what the user's local flake will import.
        darwinModules = {
          default = { config, ... }: let
            find = import ./lib/find.nix { lib = nixpkgs.lib; };
            unstableOverlay = final: prev: let
              system = prev.stdenv.hostPlatform.system;
            in {
              unstable = import inputs.nixpkgs-unstable {
                inherit system;
                config = prev.config;
                overlays = [ (_: uprev: {
                  gemini-cli = uprev.callPackage ./pkgs/gemini-cli/default.nix { };
                  antigravity-cli = uprev.callPackage ./pkgs/antigravity-cli/default.nix {
                    inherit (uprev) antigravity-cli;
                  };
                }) ];
              };
            };
          # LLVM 20.x getMacOSHostVersion test fails on macOS Sequoia (Darwin 25.x).
          # Skip tests until upstream fixes: https://github.com/llvm/llvm-project/issues/
          # Use overrideScope so clang and other dependents pick up the patched llvm.
            llvmTestFixOverlay = final: prev: {
              llvmPackages_20 = prev.llvmPackages_20.overrideScope (llvmFinal: llvmPrev: {
                llvm = llvmPrev.llvm.overrideAttrs { doCheck = false; };
              });
            };
          # setproctitle 1.3.7's fork tests segfault (SIGSEGV / exitcode -11)
          # in the macOS build sandbox on Python 3.13, breaking any dependent
          # (e.g. pgcli).  Skip its checkPhase across every python package set
          # via pythonPackagesExtensions so all consumers pick up the fix.
          # Mirrors the existing pkgs/iap-proxy override, but global.
            setproctitleTestFixOverlay = final: prev: {
              pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
                (pyFinal: pyPrev: {
                  setproctitle = pyPrev.setproctitle.overridePythonAttrs (_: {
                    doCheck = false;
                  });
                })
              ];
            };
          in
          {
            imports =
              (find.nixFiles ./modules/darwin) ++ [
              inputs.home-manager.darwinModules.home-manager
            ];

            # expose 'lib.find' globally
            config.lib.find = find;

            # Tiered package sourcing: make pkgs.unstable available to all modules
            # Priority: stable nixpkgs > unstable nixpkgs > nix-casks > custom derivations
            # self.overlays.default provides the decknix custom packages
            # (decknix-cli/hub, nix-open, claude-agent-acp, pi-acp) built with a
            # pinned rustPlatform; it must be applied here (not in
            # modules/darwin) because only this flake closes over the private
            # nixpkgs-rust input.
            # llvmTestFixOverlay disables LLVM 20 tests that fail on macOS Sequoia.
            config.nixpkgs.overlays = [ llvmTestFixOverlay setproctitleTestFixOverlay unstableOverlay self.overlays.default ];

            # Propagate pkgs.unstable AND the decknix custom-package overlay
            # (decknix-cli/hub, nix-open, claude-agent-acp, pi-acp) into
            # home-manager's own pkgs.  home-manager does not use useGlobalPkgs,
            # so it does not inherit the system's nixpkgs.overlays — modules
            # that reference e.g. pkgs.pi-acp need the overlay applied here too.
            config.home-manager.sharedModules = [{
              nixpkgs.overlays = [ llvmTestFixOverlay setproctitleTestFixOverlay unstableOverlay self.overlays.default ];
            }];

            # When a path home-manager now manages already exists as a real
            # file it did not create (a pre-adoption copy, e.g. the hand-written
            # ~/.config/decknix/logins.json that predated decknix.cli.logins),
            # activation's checkLinkTargets aborts the whole switch rather than
            # clobber it. Move the colliding file aside to <name>.hmbak instead,
            # so a first-adoption collision is a warning and a backup, not a
            # failed switch. Preferred over per-file `force = true`, which would
            # silently overwrite on every switch and hide genuine drift.
            config.home-manager.backupFileExtension = "hmbak";
          };
        };

        homeModules = {
          default = ./modules/home/default.nix;
        };

        # 3. TEMPLATES
        # (This is where you'd define flake template for each "role")
        templates = {
          default = {
            path = ./templates/default;
            description = "Standard Decknix User Configuration";
            welcomeText = ''
              # Welcome to Decknix!

              To finish setup:
              1. Edit 'settings.nix' and set 'username' (whoami) and 'hostname' (hostname -s).
              2. Optionally write 'adoption.toml' to choose a tier (see the docs).
              3. Run 'sudo nix run nix-darwin -- switch --flake .#default --impure'

              Enjoy!
            '';
          };
        };
      };
    };
}
