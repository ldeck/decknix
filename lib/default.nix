{
  # Build a complete darwinConfigurations set from minimal user input.
  #
  # Usage in user's flake.nix:
  #   outputs = inputs@{ decknix, ... }:
  #     decknix.lib.mkSystem {
  #       inherit inputs;
  #       settings = import ./settings.nix;
  #       darwinModules = [ inputs.my-org-config.darwinModules.default ];
  #       homeModules   = [ inputs.my-org-config.homeModules.default ];
  #     };
  mkSystem = {
    # The user's flake inputs (must include decknix, nixpkgs, nix-darwin)
    inputs,
    # Settings attrset: { username, hostname, system, role }
    settings ? {},
    # Extra darwin modules from org configs or user
    darwinModules ? [],
    # Extra home-manager modules from org configs or user
    homeModules ? [],
    # Extra specialArgs passed to darwinSystem
    extraSpecialArgs ? {},
    # home.stateVersion
    stateVersion ? "24.05",
    # Where personal overrides, identities and adoption state are read from.
    # null means the user's real ~/.config/decknix (needs --impure). Docs
    # generation and eval tests pass a directory inside the flake source so
    # they evaluate purely and never see the evaluating machine's config.
    configDir ? null,
    # Optional external Emacs distribution flake (`inputs.deckmacs` or
    # `inputs.emacs-flake`). Auto-imports its darwinModules, homeModules /
    # homeManagerModules, overlays.default, and packages.<system>.default.
    emacsFlake ? (inputs.emacs-flake or inputs.deckmacs or ((inputs.decknix.inputs or {}).deckmacs or null)),
    # Additive external flakes (editors, IDEs, platforms, org overlays, tools).
    # Each flake's `darwinModules.default` (or `daemon`), `homeModules.default`
    # (or `homeManagerModules.default`), and `overlays.default` are composed
    # automatically without decknix needing a hardcoded list of flakes.
    # Can also be specified by input name in `settings.flakes = [ "deckmacs" ... ]`.
    flakes ? [],
  }:
  let
    decknix = inputs.decknix or (throw "mkSystem: inputs must include 'decknix'");
    nixpkgs = inputs.nixpkgs or (throw "mkSystem: inputs must include 'nixpkgs'");
    nix-darwin = inputs.nix-darwin or (throw "mkSystem: inputs must include 'nix-darwin'");

    lib = nixpkgs.lib;

    defaults = {
      username = "setup-required";
      hostname = "setup-required";
      system   = "aarch64-darwin";
      role     = "developer";
      flakes   = [];
    };

    merged = defaults // settings;
    inherit (merged) username hostname system role;

    loader = decknix.lib.configLoader ({
      inherit lib username hostname system role;
    } // lib.optionalAttrs (configDir != null) { inherit configDir; });

    adoption = import ./adoption.nix { inherit lib; };
    adoptionState = adoption.read (if configDir != null then configDir else loader.configDir);
    adoptionModule = adoption.module adoptionState;

    hasInTreeDarwinEmacs = builtins.pathExists ../modules/darwin/emacs.nix;

    settingsFlakes =
      lib.concatMap (name:
        if builtins.isString name then
          lib.optional (inputs ? ${name}) inputs.${name}
        else
          [ name ]
      ) (merged.flakes or []);

    additiveFlakes =
      (lib.optional (emacsFlake != null) emacsFlake)
      ++ flakes
      ++ settingsFlakes;

    flakeDarwinModules = lib.concatMap (f:
      let
        dm = f.darwinModules or {};
        isInTreeDeckmacs = (inputs ? deckmacs) && (f.outPath or null) == (inputs.deckmacs.outPath or null) && hasInTreeDarwinEmacs;
      in
      lib.optionals (!isInTreeDeckmacs) (
        lib.optional (dm ? default) dm.default
        ++ lib.optional (!(dm ? default) && dm ? daemon) dm.daemon
      )
    ) additiveFlakes;

    flakeHomeModules = lib.concatMap (f:
      let
        hm = f.homeModules or {};
        hmm = f.homeManagerModules or {};
      in
      lib.optional (hm ? default) hm.default
      ++ lib.optional (!(hm ? default) && hmm ? default) hmm.default
    ) additiveFlakes;

    flakeOverlays = lib.concatMap (f:
      let ov = f.overlays or {};
      in lib.optional (ov ? default) ov.default
    ) additiveFlakes;
  in {
    darwinConfigurations."default" = nix-darwin.lib.darwinSystem {
      specialArgs = { inherit inputs emacsFlake additiveFlakes; } // extraSpecialArgs;

      modules = [
        {
          nixpkgs.hostPlatform = system;
          nixpkgs.overlays = flakeOverlays;
        }

        # Framework
        decknix.darwinModules.default
        adoptionModule
        { warnings = loader.secretWarnings; }
      ]
      ++ flakeDarwinModules
      # Org/user darwin modules
      ++ darwinModules
      # Filesystem-discovered identity modules (config.<org>.user.*)
      ++ loader.modules.identity
      # Filesystem-discovered local system modules
      ++ loader.modules.system
      ++ [
        # User wiring
        ({ pkgs, ... }: {
          networking.hostName = hostname;
          system.primaryUser = username;
          users.users.${username}.home =
            if builtins.elem system [ "aarch64-linux" "x86_64-linux" ]
            then "/home/${username}"
            else "/Users/${username}";

          home-manager.extraSpecialArgs = { inherit inputs emacsFlake additiveFlakes; } // extraSpecialArgs;
          home-manager.users.${username} = { pkgs, ... }: {
            imports = [
              decknix.homeModules.default
              adoptionModule
            ]
            ++ flakeHomeModules
            ++ homeModules
            # Identity modules — same options available in home-manager context
            ++ loader.modules.identity
            ++ loader.modules.home;

            decknix.username = username;
            decknix.hostname = hostname;
            decknix.role = role;

            home.stateVersion = stateVersion;
          };
        })
      ];
    };
  };

  # Loads personal overrides from ~/.config/decknix/
  #
  # Org/team configs come via flake inputs. This loader handles personal
  # overrides, organised into directories:
  #
  #   local/              — generic personal overrides (always loaded)
  #   <org-name>/         — per-org personal overrides (name matches flake input)
  #
  # Each directory supports:
  #   identity.nix                        — org user identity (auto-wired to config.<org>.user.*)
  #   home.nix, system.nix, secrets.nix   — direct files (secrets loaded into both layers)
  #   home/<anything>.nix                 — recursive subdirectory loading
  #
  # Do NOT keep raw secrets anywhere in this directory, not even 0600 files:
  # `decknix switch` passes it to Nix as a `path:` flake, so every evaluation
  # copies all of it into the world-readable /nix/store. Use `decknix secrets`
  # (OS keychain) and read the value at runtime. `secretWarnings` below flags
  # leftovers (an `<org>/secrets/` dir, secret-named files, literals in a
  # secrets.nix) as evaluation warnings; paths only, never contents.
  #
  # NOTE: the authoritative config root is `~/.config/decknix/`. `~/.local/decknix/`
  # is a SEPARATE, older git repo that the live loader does NOT read — do not edit
  # it expecting effect.
  #
  # Identity files:
  #   When <org>/identity.nix exists, the loader generates NixOS module
  #   options under config.<org>.user.* (email, name, githubUser, gpgKey)
  #   and sets them from the identity file data. These options are available
  #   in both darwin and home-manager modules, so org configs can reference
  #   config.<org>.user.email without importing anything.
  #
  # Example layout:
  #   ~/.config/decknix/
  #   ├── local/
  #   │   ├── home.nix           — personal packages, git identity
  #   │   ├── system.nix         — machine-specific tweaks
  #   │   └── secrets.nix        — personal secret wiring (no values: Nix strings land in /nix/store)
  #   ├── my-org/
  #   │   ├── identity.nix       — { email = "you@example.com"; name = "..."; }
  #   │   ├── home.nix           — org-specific home overrides
  #   │   ├── system.nix         — org-specific system overrides
  #   │   └── secrets.nix        — org-specific secrets (e.g., TeamCity token)
  #   └── secrets.nix            — root-level secrets (loaded into both home & system layers)
  #
  # Secrets files are loaded into BOTH home-manager AND darwin/system contexts.
  # Use `lib.optionalAttrs (options ? <namespace>)` guards for context-specific
  # options (e.g., home.file only exists in home-manager, decknix.services only
  # exists in darwin).
  configLoader = {
    lib,
    username,
    hostname ? "unknown",
    system ? "unknown",
    role ? "developer",
    homeDir ? (if builtins.elem system [ "aarch64-linux" "x86_64-linux" ] then "/home/${username}" else "/Users/${username}"),
    configDir ? "${homeDir}/.config/decknix",
    ...
  }:
  let
    # --- HELPERS ---

    # Recursively find all .nix files in a directory
    findNixFiles = dir:
      if lib.pathIsDirectory dir then
        lib.filter (path: lib.hasSuffix ".nix" (toString path))
          (lib.filesystem.listFilesRecursive dir)
      else [];

    importWithTrace = type: paths:
      map (path:
        builtins.trace "  [Loader] ${type} + ${toString path}" (import path)
      ) paths;

    # --- Directory Discovery ---
    # Find all subdirectories in ~/.config/decknix/
    # Each corresponds to either "local" (personal) or an org name
    allDirs =
      if lib.pathIsDirectory configDir then
        let
          contents = builtins.readDir configDir;
        in
          builtins.attrNames (lib.filterAttrs (n: v: v == "directory") contents)
      else [];

    # --- Identity Module Generation ---
    # For each <org>/identity.nix, generate a module that defines
    # options.<org>.user.* and sets them from the identity data.
    # This makes config.<org>.user.email etc. available everywhere.
    mkIdentityModule = orgName: identityPath:
      let
        identity = builtins.trace "  [Loader] identity + ${toString identityPath}" (import identityPath);
      in
      { lib, ... }: {
        options.${orgName}.user = {
          email = lib.mkOption {
            type = lib.types.str;
            default = identity.email or "";
            description = "User email for the ${orgName} organisation.";
          };
          name = lib.mkOption {
            type = lib.types.str;
            default = identity.name or "";
            description = "User full name for the ${orgName} organisation.";
          };
          githubUser = lib.mkOption {
            type = lib.types.str;
            default = identity.githubUser or "";
            description = "GitHub username for the ${orgName} organisation.";
          };
          gpgKey = lib.mkOption {
            type = lib.types.str;
            default = identity.gpgKey or "";
            description = "GPG signing key ID for the ${orgName} organisation.";
          };
        };
      };

    # Discover all identity files and generate modules
    identityModules =
      builtins.concatMap (dir:
        let
          identityFile = "${configDir}/${dir}/identity.nix";
        in
          if dir != "local" && lib.pathIsRegularFile identityFile
          then [ (mkIdentityModule dir identityFile) ]
          else []
      ) allDirs;

    # --- Secrets audit ---
    # Mirrors `decknix secrets` flake_dir_findings in cli/src/secrets.rs.
    # Lowercases before matching because ERE has no case-insensitive flag.
    nonSecretSuffixes = [ ".nix" ".el" ".eld" ".json" ".log" ".lock" ".md" ".toml" ];
    looksLikeSecretFile = name:
      let n = lib.toLower name; in
      !(lib.any (s: lib.hasSuffix s n) nonSecretSuffixes)
      && (lib.any (k: lib.hasInfix k n) [ "token" "secret" "api-key" "apikey" "password" "credential" ]
          || lib.hasSuffix ".env" n || lib.hasInfix ".env." n);
    hasSecretLiteral = line:
      let l = lib.toLower line; in
      builtins.match "[[:space:]]*#.*" l == null
      && (builtins.match ".*(ghp_|gho_|github_pat_|xox[abcdpr]-|sk-ant-|aiza|atatt|glpat-)[a-z0-9_-]{8,}.*" l != null
          || builtins.match ".*(token|passw(or)?d|secret|api_?key)[a-z0-9_]*\"? *= *\"[^\"$/]{16,}\".*" l != null);
    auditDir = dir:
      let
        entries = if lib.pathIsDirectory dir then builtins.readDir dir else {};
        files = lib.attrNames (lib.filterAttrs (_: t: t == "regular") entries);
        secretsDir = "${dir}/secrets";
        rawSecrets = lib.optional
          (lib.pathIsDirectory secretsDir && builtins.readDir secretsDir != {})
          "${secretsDir}/ holds raw secret files";
        secretsNix = "${dir}/secrets.nix";
        literalLines = lib.optionals (lib.pathIsRegularFile secretsNix)
          (lib.filter (x: x != null) (lib.imap1 (i: l: if hasSecretLiteral l then toString i else null)
            (lib.splitString "\n" (builtins.readFile secretsNix))));
        literals = lib.optional (literalLines != [])
          "${secretsNix} has what look like secret literals (lines ${lib.concatStringsSep ", " literalLines})";
        named = lib.optionals (dir != configDir)
          (map (f: "${dir}/${f} looks like a raw secret file") (lib.filter looksLikeSecretFile files));
      in rawSecrets ++ literals ++ named;
    secretFindings = lib.concatMap auditDir
      ([ configDir ] ++ map (d: "${configDir}/${d}")
        (lib.filter (d: d != "result" && !lib.hasPrefix "." d) allDirs));
    secretWarnings = map (f:
      "decknix: ${f}. ${configDir} is copied into the world-readable /nix/store on every switch; "
      + "move it with `decknix secrets migrate --org <org>` and rotate it.") secretFindings;

    # --- Load Logic ---
    # For a given type (home, system, secrets), gather files from:
    #   1. Root-level: ~/.config/decknix/<type>.nix
    #   2. Each subdirectory:
    #      - Direct file:  <dir>/<type>.nix
    #      - Nested files:  <dir>/<type>/**/*.nix (recursive)
    load = type:
      let
        # 1. Root-level file
        rootFile = "${configDir}/${type}.nix";
        rootFiles = if lib.pathIsRegularFile rootFile then [ rootFile ] else [];

        # 2. Per-directory files (local + org override dirs)
        dirFiles = builtins.concatMap (dir:
          let
            dirPath = "${configDir}/${dir}";

            # Direct file: <dir>/<type>.nix
            directFile = "${dirPath}/${type}.nix";
            direct = if lib.pathIsRegularFile directFile then [ directFile ] else [];

            # Nested files: <dir>/<type>/**/*.nix
            nestedDir = "${dirPath}/${type}";
            nested = findNixFiles nestedDir;
          in
            direct ++ nested
        ) allDirs;

        allFiles = dirFiles ++ rootFiles;
      in
        if allFiles == [] then
          builtins.trace "  [Loader] No ${type} modules found." []
        else
          importWithTrace type allFiles;
  in {
    modules = {
      home = (load "home") ++ (load "secrets");
      system = (load "system") ++ (load "secrets");
      # Identity modules — injected into both darwin and home-manager
      # so config.<org>.user.* is available in both contexts.
      identity = identityModules;
    };
    inherit allDirs configDir secretWarnings;
  };

  contract = builtins.fromJSON (builtins.readFile ../cli/decknix-contract.json);
}

