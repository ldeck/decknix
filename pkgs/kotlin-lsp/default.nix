# JetBrains' standalone Kotlin Language Server.
#
# Why this exists at all: `kotlin-language-server' (fwcd) is 1.3.13 and cannot
# resolve private repos or Google Artifact Registry, while the monolith is on
# Kotlin 2.4.10 / JDK 25.  So Kotlin LSP is degraded on the largest codebase we
# work in.  See modules/home/options/editors/emacs/specs/language-tooling.md §3.
#
# Why a local derivation rather than an input: the nix-casks route produced a
# derivation that RESOLVED -- attribute evaluated, build succeeded -- and left a
# 0 MB stub whose bin/kotlin-lsp was a dangling symlink into a `.sit' payload it
# never extracted.  Eglot then reported "Searching for program: No such file or
# directory, kotlin-lsp" and NO Kotlin server ran, not even fwcd's.  The lesson
# is in the spec and it governs this file: building is not evidence.  Acceptance
# is running the thing.
#
# Two traps, both already paid for:
#
#   * The `.sit' extension is a lie.  It is a plain ZIP (`PK\x03\x04'), so
#     `unzip' handles it and no StuffIt tooling is needed.
#   * The `.vsix' build is NOT a substitute.  It launches
#     `intellij-server --socket 0' -- TCP on an ephemeral port.  The binary
#     itself does support `--stdio' (verified: `intellij-server --help' lists
#     both), so the objection is to how the extension INVOKES it, not to the
#     server's transport support.
#
# Entry point: `bin/intellij-server', not `kotlin-lsp.sh'.  The shell launcher
# still works but prints "kotlin-lsp.sh is deprecated and will be removed in a
# future release. Use bin/intellij-server instead" on every start -- which would
# land on the stderr of every LSP session and pin us to something already
# scheduled for removal.
#
# Upgrading: the archive is linked from the release notes rather than uploaded
# as a release asset, so `gh api repos/Kotlin/kotlin-lsp/releases --jq
# '.[0].body'' is how you find the next URL.  JetBrains publish a `.sha256'
# beside each archive; use it rather than a hash you computed yourself.
#
# ==========================================================================
# VERIFIED ON v271.3588.0
# ==========================================================================
#
# v271.3588.0 (published 2026-11-28) unpacks cleanly, wraps `bin/intellij-server`
# (which runs on its bundled JetBrains Runtime 25 while honoring `JAVA_HOME`
# for Gradle/Maven imports), and completes the LSP `initialize` handshake over
# `--stdio` with 50 capabilities, answering `textDocument/documentSymbol` and
# `textDocument/hover` on Gradle + Google Artifact Registry Kotlin services.
#
# Note: JetBrains EAP builds of `intellij-server` are time-limited; when an
# older pinned version expires, bump `version` and `sources` below from the
# latest `gh api repos/Kotlin/kotlin-lsp/releases` entry and its published
# `.sha256` files.
{ lib
, stdenvNoCC
, fetchurl
, unzip
, makeWrapper
, jdk
}:

let
  version = "271.3588.0";
  baseUrl = "https://download.jetbrains.com/language-server/kotlin-server/${version}";

  # Per-platform standalone archives with JetBrains' published SHA-256 hashes.
  # Use `builtins.fetchurl' so the Nix daemon follows the signed 302 redirect
  # from `download.jetbrains.com' using the system certificate store.
  sources = {
    aarch64-darwin = builtins.fetchurl {
      url = "${baseUrl}/kotlin-server-${version}-aarch64.sit";
      sha256 = "sha256-23LwK0pwk2Ez1m/751QLvtHaN0CrSCLcZoTt0E5RspY=";
    };
    x86_64-darwin = builtins.fetchurl {
      url = "${baseUrl}/kotlin-server-${version}.sit";
      sha256 = "sha256-dWhecnt7sK3MnRfZqVXRCOS/bmwZpuyDjZcxXaUMuFo=";
    };
    aarch64-linux = builtins.fetchurl {
      url = "${baseUrl}/kotlin-server-${version}-aarch64.tar.gz";
      sha256 = "sha256-oxg1dUkE+2KGqXS7QV7b3pcaGfuBZG/UMWAfV88z/1I=";
    };
    x86_64-linux = builtins.fetchurl {
      url = "${baseUrl}/kotlin-server-${version}.tar.gz";
      sha256 = "sha256-AjLPlZ/1nhOMfOLoZlAYykYiytEIjWOqcn5bT2znNxc=";
    };
  };
in
stdenvNoCC.mkDerivation {
  pname = "kotlin-lsp";
  inherit version;

  src = sources.${stdenvNoCC.hostPlatform.system} or (throw
    "kotlin-lsp: no standalone archive wired for ${stdenvNoCC.hostPlatform.system}");

  nativeBuildInputs = [ unzip makeWrapper ];

  # `unzip' on macOS (`.sit' is a ZIP archive); `tar' on Linux (`.tar.gz').
  unpackPhase = ''
    runHook preUnpack
    case "$src" in
      *.sit|*.zip) unzip -q "$src" -d . ;;
      *.tar.gz)    tar -xzf "$src" ;;
      *)           echo "kotlin-lsp: unsupported archive $src" >&2; exit 1 ;;
    esac
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p $out/share/kotlin-lsp $out/bin
    cp -r ./* $out/share/kotlin-lsp/

    # Prefer `bin/intellij-server'.  `kotlin-lsp.sh' still works but warns
    # on every start that it "is deprecated and will be removed in a future
    # release"; wrapping it would put that warning on stderr of every LSP
    # session and leave us pinned to something scheduled for removal.
    # Fall back to it only if a future archive drops the binary.
    launcher=$(find $out/share/kotlin-lsp -name intellij-server -type f -maxdepth 3 | head -1)
    if [ -z "$launcher" ]; then
      launcher=$(find $out/share/kotlin-lsp -name kotlin-lsp.sh -maxdepth 3 | head -1)
    fi
    if [ -z "$launcher" ]; then
      echo "kotlin-lsp: neither bin/intellij-server nor kotlin-lsp.sh found." >&2
      echo "Without a launcher this package would install a stub, which is" >&2
      echo "the exact failure this derivation was written to avoid." >&2
      find $out/share/kotlin-lsp -maxdepth 2 | head -30 >&2
      exit 1
    fi
    chmod +x "$launcher"

    # `--stdio' is supplied by the caller (eglot), not baked in: the launcher
    # also serves a socket mode, and hard-coding one would quietly remove the
    # other.  Use `--set-default JAVA_HOME' and `--suffix PATH' so a caller
    # wrapper (`decknix-kotlin-lsp') can supply the per-project JDK (17/21/25).
    makeWrapper "$launcher" $out/bin/kotlin-lsp \
      --set-default JAVA_HOME "${jdk}" \
      --suffix PATH : "${lib.makeBinPath [ jdk ]}"

    runHook postInstall
  '';

  # The archive ships a JVM application; there is nothing to strip and the
  # bundled jars must not be rewritten.
  dontStrip = true;
  dontPatchELF = true;

  meta = with lib; {
    description = "JetBrains standalone Kotlin Language Server";
    homepage = "https://github.com/Kotlin/kotlin-lsp";
    license = licenses.asl20;
    platforms = [ "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux" ];
    mainProgram = "kotlin-lsp";
  };
}
