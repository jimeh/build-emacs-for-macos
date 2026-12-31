{
  description = "Development environment flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.05";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        # List of supported macOS SDK versions.
        sdk_versions = [
          "12"
          "13"
          "14"
          "15"
          "26"
        ];
        default_sdk_version = "12";

        mkDevShell =
          {
            macos_version ? default_sdk_version,
          }:
          let
            apple_sdk = pkgs.${"apple-sdk_${macos_version}"};
          in
          pkgs.mkShell {
            # Package list specifically excludes ncurses, so that we link
            # against the system version of ncurses. This ensures emacs' TUI
            # works out of the box without the user having to manually set
            # TERMINFO in the shell before launching emacs.
            packages = with pkgs; [
              apple_sdk
              autoconf
              bash
              cairo
              clang
              coreutils
              curl
              darwin.DarwinTools # sw_vers
              dbus
              expat
              findutils
              gettext
              git
              gnumake
              gnupatch
              gnused
              gnutar
              gnutls
              harfbuzz
              jansson
              jq
              libffi
              libiconv
              librsvg
              libtasn1
              libunistring
              mailutils
              nettle
              pkg-config
              python313Packages.dmgbuild
              rsync
              ruby
              texinfo
              time
              which
              xcbuild
            ];

            shellHook = ''
              export CC=clang
              export MACOSX_DEPLOYMENT_TARGET="${macos_version}.0"
              export DEVELOPER_DIR="${apple_sdk}"
              export SDKROOT="${apple_sdk.sdkroot}"
              export BUNDLE_WITHOUT=development
            '';
          };

        # Generate an attrset of shells for each macOS SDK version.
        versionShells = builtins.listToAttrs (
          map (version: {
            name = "macos${version}";
            value = mkDevShell { macos_version = version; };
          }) sdk_versions
        );
      in
      {
        devShells = versionShells // {
          default = mkDevShell { };
        };
      }
    );
}
