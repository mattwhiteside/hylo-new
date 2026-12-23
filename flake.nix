{
  description = "A stable Nix Flake development environment for Clang and LLVM";

  inputs = {
    # Pinned to the current 26.05 stable channel
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, utils }:
  utils.lib.eachDefaultSystem (system:
    let
      pkgs = import nixpkgs {
        inherit system;
      };


      # We explicitly want LLVM 23 rather than the default LLVM
      # version selected by this nixpkgs release.
      llvmPackages = pkgs.llvmPackages_23;

      # Build LLVM with debug information while retaining the normal
      # Nixpkgs LLVM/CMake packaging configuration.
      #
      # IMPORTANT:
      # We intentionally do NOT change CMAKE_BUILD_TYPE to Debug here.
      # The LLVM package's Nix post-install machinery expects the normal
      # Release CMake package metadata (LLVMExports-release.cmake).
      #
      # Instead, -g and -O0 are injected through NIX_CFLAGS_COMPILE.
      llvmDebug = llvmPackages.llvm.overrideAttrs (oldAttrs: {
        # Prevent Nix's fixup phase from stripping the debug information.
        dontStrip = true;

        # LLVM's test suites aren't needed for this development environment.
        doCheck = false;
        doInstallCheck = false;

        # LLVM 23 enables libc++'s extensive hardening itself; disable Nix's
        # default fast libc++ hardening to avoid conflicting _LIBCPP_HARDENING_MODE
        # definitions during the LLVM build.
        hardeningDisable =
          (oldAttrs.hardeningDisable or [])
          ++ [ "libcxxhardeningfast" ];

        # Preserve the normal LLVM/Nixpkgs CMake configuration, but compile
        # the actual LLVM sources with full DWARF debug information and
        # without optimization.
        NIX_CFLAGS_COMPILE =
          (oldAttrs.NIX_CFLAGS_COMPILE or "")
          + " -g -O0";

        cmakeFlags = (oldAttrs.cmakeFlags or []) ++ [
          "-DLLVM_ENABLE_ASSERTIONS=ON"
          "-DLLVM_INCLUDE_TESTS=OFF"
          "-DLLVM_BUILD_TESTS=OFF"
        ];
      }
    );

    shellPackages = [
      pkgs.git
      llvmDebug
      pkgs.cmake
      pkgs.pkg-config
      pkgs.zstd
      pkgs.zstd.dev
    ];
  in
  {
    devShells.default = pkgs.mkShellNoCC {
      packages = shellPackages;

      shellHook = ''
        ##################################################################
        # Apple/Xcode vs. Nix toolchain
        #
        # Nix's Darwin environment can populate DEVELOPER_DIR with a
        # Nix-store SDK path. Apple's /usr/bin/xcrun expects
        # DEVELOPER_DIR to identify an actual Xcode developer directory.
        #
        # This is an interactive development shell intended to be used
        # alongside Xcode, so allow Apple's command-line tools to locate
        # the actual Xcode installation.
        ##################################################################

        # Let Apple's Xcode command-line tools control the interactive
        # Swift/Xcode environment rather than Nix's xcbuild xcrun.
        # Use Xcode-beta for Apple's interactive toolchain.
        export DEVELOPER_DIR="$(xcode-select -p)"
        export LLDB_PYTHON_LIBRARY="$(find "$DEVELOPER_DIR/Library/Frameworks/Python3.framework/Versions/Current/lib" -maxdepth 1 -name 'libpython*.dylib' -print -quit)"
        unset SDKROOT

        # Use Apple's xcrun, while leaving Nix's clang/LLVM tools ahead
        # of /usr/bin in PATH.
        APPLE_TOOLS_DIR="$HOME/.cache/nix-apple-tools"
        mkdir -p "$APPLE_TOOLS_DIR"
        ln -sf /usr/bin/xcrun "$APPLE_TOOLS_DIR/xcrun"
        export PATH="$APPLE_TOOLS_DIR:$PATH"

        ##################################################################
        # Locate the real source directory of this flake.
        #
        # ${./.} refers to the immutable Nix-store copy of the flake.
        # When running from a Git checkout, translate that back into the
        # actual working-tree path.
        ##################################################################

        flake_store_path="${./.}"
        relative_path=""

        if [ -d ".git" ] || git rev-parse --git-dir > /dev/null 2>&1; then
          relative_path=''${flake_store_path#/nix/store/*-source}
        fi

        if repo_root=$(git rev-parse --show-toplevel 2>/dev/null); then
          export FLAKE_REAL_DIR="$repo_root$relative_path"
        else
          export FLAKE_REAL_DIR="$flake_store_path"
        fi


        ##################################################################
        # Make TMPDIR usable by both Nix and Apple's tooling.
        ##################################################################

        export TMPDIR=$(echo "$TMPDIR" \
          | cut -d ':' -f 1 \
          | sed 's|/tmp/nix-shell\.[^/]*||g')


        ##################################################################
        # Display the active development environment.
        ##################################################################

        echo "--- Stable 26.05 Clang & LLVM Dev Shell ---"
        echo "Compiler: $(clang --version | head -n 1)"
        echo "LLVM:     $(${llvmDebug.dev}/bin/llvm-config --version)"
        echo "Swift:    $(swift --version | head -n 1)"
        echo "Xcode:    $(xcode-select -p 2>/dev/null || echo 'not found')"


        ##################################################################
        # Make the LLVM pkg-config file in Swifty-LLVM visible.
        ##################################################################

        export PKG_CONFIG_PATH="$PKG_CONFIG_PATH:$FLAKE_REAL_DIR/Swifty-LLVM"


        ##################################################################
        # Generate project.lldbinit.
        #
        # LLVM's DWARF information records paths from its Nix build
        # environment. We discover that path from the resulting dylib
        # and tell LLDB to map it to the actual LLVM source directory.
        #
        # This retains your existing mechanism for now. Once we have
        # everything building reliably, we can make this source mapping
        # deterministic rather than relying on the embedded build path.
        ##################################################################

        echo "Writing project.lldbinit..."

        TARGET_DYLIB=$(realpath "${llvmDebug.lib}/lib/libLLVM.dylib")

        REAL_BUILD_PATH=$(
          strings "$TARGET_DYLIB" 2>/dev/null \
            | grep -m 1 -oE \
              "/nix/var/nix/builds/[^/]+/llvm-src-${llvmDebug.version}"
        )

        if [ -z "$REAL_BUILD_PATH" ]; then
          echo "⚠️  Could not locate the original Nix LLVM build path."
          echo "    LLDB source mapping will not be regenerated."
          echo "    This does not prevent LLVM from being used."
        else
          echo "✅ Detected Nix LLVM build path:"
          echo "   $REAL_BUILD_PATH"

          printf '%s\n' \
            'settings set target.inline-breakpoint-strategy always' \
            'settings set target.process.thread.step-avoid-regexp ""' \
            "settings set target.source-map $REAL_BUILD_PATH ${llvmDebug.src}" \
            > "$FLAKE_REAL_DIR/Swifty-LLVM/project.lldbinit"
        fi


        ##################################################################
        # Generate llvm.pc for Swifty-LLVM.
        #
        # This lets the Swift package find the Nix-built LLVM headers,
        # libraries, and compiler/linker flags through pkg-config.
        ##################################################################

        echo "Writing llvm.pc..."

        LLVM_VERSION=$(
          "${llvmDebug.dev}/bin/llvm-config" --version
        )

        LLVM_CFLAGS=$(
          "${llvmDebug.dev}/bin/llvm-config" --cflags
        )

        LLVM_LDFLAGS=$(
          "${llvmDebug.dev}/bin/llvm-config" --ldflags --libs all |
            tr '\n' ' '
        )

        printf '%s\n' \
          "Name: llvm" \
          "Description: Low-level Virtual Machine compiler framework" \
          "Version: $LLVM_VERSION" \
          "Cflags: $LLVM_CFLAGS" \
          "Libs: $LLVM_LDFLAGS" \
          > "$FLAKE_REAL_DIR/Swifty-LLVM/llvm.pc"

        export SWIFT_TOOLCHAIN_ID="$(
          defaults read com.apple.dt.Xcode DVTDefaultToolchainOverrideIdentifier 2>/dev/null \
            || printf '%s' "com.apple.dt.toolchain.XcodeDefault"
        )"
        export TOOLCHAINS="$SWIFT_TOOLCHAIN_ID"

        export SWIFT_TOOLCHAIN_ROOT="$(
          if [ "$SWIFT_TOOLCHAIN_ID" = "com.apple.dt.toolchain.XcodeDefault" ]; then
            printf '%s' "$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain"
          else
            find "$HOME/Library/Developer/Toolchains" \
              -maxdepth 2 -name Info.plist \
              -exec sh -c '
                for f do
                  if [ "$(plutil -extract CFBundleIdentifier raw "$f" 2>/dev/null)" = "$1" ]; then
                    dirname "$f"
                    exit 0
                  fi
                done
                exit 1
              ' _ "$SWIFT_TOOLCHAIN_ID" {} +
          fi
        )"

        export PATH="$SWIFT_TOOLCHAIN_ROOT/usr/bin:$PATH"
        export SWIFT_SYNTAX_REVISION="''${SWIFT_TOOLCHAIN_ROOT##*/}"
        #export SWIFT_SYNTAX_REVISION="''${SWIFT_SYNTAX_REVISION%.xctoolchain}"
        export SWIFT_SYNTAX_REVISION="604.0.0"
        echo "SWIFT_SYNTAX_REVISION = $SWIFT_SYNTAX_REVISION"

        ##################################################################
        # Final status.
        ##################################################################

        echo "PKG_CONFIG_PATH = $PKG_CONFIG_PATH"
        echo "LLVM dylib     = $TARGET_DYLIB"
        echo
        echo "✅ Setup complete."
        echo "   - LLVM 23 built with -g -O0"
        echo "   - LLVM assertions enabled"
        echo "   - LLVM stripping disabled"
        echo "   - llvm.pc regenerated"
        echo "   - project.lldbinit regenerated when source mapping is available"
        echo "   - Apple's Xcode/Swift toolchain can discover Xcode normally"
        echo " **Note**: be sure to do a 'Product --> Clean Build Folder...' before running another build, as there maybe stale remmants from the previous flake environment."
      '';
    };
  }
);

}
