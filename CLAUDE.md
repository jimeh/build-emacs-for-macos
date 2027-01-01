# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with
code in this repository.

## Project Overview

macOS Emacs building system with Ruby and Go components:

- **Ruby script** (`build-emacs-for-macos`): Main build script for creating
  self-contained Emacs.app bundles
- **Go CLI tool** (`emacs-builder`): Packaging, signing, notarization, and
  release management
- **Dual dependency management**: Nix (preferred) or Homebrew
- **Own packages**: all libraries of Emacs come from `jimeh/emacs-build-deps`,
  pinned in `build-deps.lock.json`. Nix and Homebrew only supply the build
  tools, and Jansson for Emacs 29 and older.

## Common Commands

```bash
# Environment setup (Nix preferred)
nix develop                       # Default macOS 12 SDK
nix develop .#macos{12-15,26}     # Target specific SDK version

# Go development
make build                        # Build emacs-builder CLI
make test                         # Run tests with race detection
make lint                         # Run golangci-lint
make format                       # Format with gofumpt

# Ruby development
bundle exec rubocop               # Lint (with development group)

# Update build-deps.lock.json, or lock and add specific releases
make update-build-deps
make update-build-deps TAGS="zlib-1.4-r1"

# Build Emacs
./build-emacs-for-macos           # Build from master
./build-emacs-for-macos emacs-29.4
```

## Architecture

### Ruby Build Script (`build-emacs-for-macos`)

Ruby build script (~2200 lines), with small supporting classes in `lib/`, that:

- Downloads source tarballs from emacs-mirror/emacs on GitHub
- Configures and compiles Emacs with native-comp, tree-sitter support
- Creates self-contained .app bundles by embedding/relinking dependencies
- Uses `ruby-macho` gem for Mach-O binary manipulation (RPATH handling)
- Adds the privacy descriptions defined in `lib/privacy_usage_descriptions.rb`
  before self-signing. Keep this step before all signing, and keep
  legacy/current key pairs together so the default macOS 12+ deployment range
  remains covered.
- Resolve the Emacs major version from the extracted source tree's
  `configure.ac` for all builds. When no source tree is available, such as for
  `--info` and `--preview`, fetch `configure.ac` through the GitHub API. Do not
  infer the source version from the ref name. Patch and Tree-sitter selection
  must follow the resolved source version, so a build needs the extracted source
  before it can select its packages.

### Build Dependencies (`lib/build_deps.rb`, `build-deps.lock.json`)

`BuildDeps` downloads, verifies, and unpacks the locked packages into one prefix
in `<work dir>/build-deps`. `BuildDepsUpdater` writes the lockfile. A build
never looks up releases.

- To add a package, lock it with `make update-build-deps TAGS="<tag>"`, and
  remove it from `flake.nix` and `Brewfile`. Then run `make flake.pkgs`. If
  Emacs itself uses it, add it to `REQUIRED_LIBRARIES` in the build script.
- `SVG_LIBRARIES` has librsvg, gdk-pixbuf, and GLib. Every build needs them
  unless `--no-rsvg` is given, also if `image.c` does not include their headers
  itself.
- `BuildDeps::SERIES` has the packages that are locked in several versions.
  Their keys in the lockfile are like `tree-sitter@0.25`. A build uses exactly
  one series, 0.25 below Emacs 31 and 0.27 from 31. The other one does not
  affect its prefix. The updater never leaves a series.
- Our include directory must be first in `CPPFLAGS`. Emacs puts the pkg-config
  flags of all libraries before `CFLAGS`.
- Nix and Homebrew still have their own copies of some packages, which their
  build tools need. `verify_headers` and `verify_links` stop the build if Emacs
  uses those, also with another ABI number. They also stop it if a feature in
  `REQUIRED_LIBRARIES` or `SVG_LIBRARIES` is missing, because configure drops
  most features silently.
- Jansson is the only library that can come from Nix or Homebrew. `jansson_dir`
  allows it if `src/json.c` includes `jansson.h`, as in Emacs 29 and older.
  `LibEmbedder` stops the build for any other library that is not ours or a part
  of macOS.
- `verify_headers` accepts only our headers and those of Jansson. The dependency
  files omit system headers, such as those of packages in the Nix shell, so it
  also needs each header in `REQUIRED_LIBRARIES` and `SVG_LIBRARIES` from our
  prefix.
- The path of the prefix contains a digest of the locked files. A source tree
  has a stamp with this path, and cannot be reused for another set.
- `BuildDeps.check_set` is a port of `src/set.ts` in `jimeh/emacs-build-deps`.
  Its rules are in `docs/design.md` there.

### Go CLI (`cmd/emacs-builder/`)

Uses `urfave/cli/v2` framework. Key packages in `pkg/`:

- `cli/`: Commands (plan, sign, sign-files, notarize, package, release, cask)
- `retry/`: Retries with growing delays for steps that depend on Apple services
  - Only errors wrapped with `retry.Temporary` are retried. `--retry-timeout` on
    `sign`, `sign-files`, `notarize`, and `package` limits the retries of each
    step, and constants in `sign/` and `notarize/` limit the whole operation.
- `sign/`: macOS code signing via `codesign`, one run per file
  - codesign exits with 1 for all errors, so only the messages of the timestamp
    service are temporary. Every attempt must use the same arguments.
  - Keep Hardened Runtime resource entitlements aligned with the corresponding
    privacy usage descriptions. Developer ID-signed builds need both to request
    access to audio input, camera, contacts, calendars, location, and Photos.
- `notarize/`: Apple notarization workflow via `xcrun notarytool` and `stapler`
  - Never upload again after a successful submit. Later steps use its ID.
  - Pass all tool output through `redact` before it becomes an error or a log
    line, as it may contain the password.
- `release/`: GitHub release management
- `dmgbuild/`: DMG creation using Python dmgbuild
- `plan/`: Build plan JSON parsing and management

### Nix Environment (`flake.nix`)

- Multi-SDK support: macOS 12-15, 26 via `.#macos{12,13,14,15,26}`
- Excludes ncurses intentionally (links against system version for TUI)
- Excludes the packages in `build-deps.lock.json`
- Sets `MACOSX_DEPLOYMENT_TARGET`, `DEVELOPER_DIR`, and `SDKROOT`, which
  libgccjit reads
- Keep Nixpkgs at 25.05: Nixpkgs 25.11 and later default to a macOS 14
  deployment target, which would break the bundle's macOS 12 compatibility.
- Keep the full host Command Line Tools SDK out of the Nix build-time
  `LIBRARY_PATH`; expose only the sanitized system ncurses stub. Nix supplies
  the remaining libraries matched to its linker, while newer host SDK stubs
  may be incompatible with that toolchain.

## Testing

```bash
make test                         # All Go and Ruby tests
make test-go                      # Go tests
make test-ruby                    # Ruby tests
go test ./pkg/release/...         # Single package
go test -run TestName ./pkg/...   # Single test
```

Go tests use `_test.go` suffix alongside source files. Ruby specs live in
`spec/` and run with RSpec.

Keep GitHub Actions dependencies pinned to full commit SHAs with version
comments. Update and verify them with `pinact run -update`.

## Working Directories

- `sources/`: Downloaded/extracted Emacs source (gitignored)
- `builds/`: Build outputs and .app bundles (gitignored)
- `build-deps/`: Unpacked packages of emacs-build-deps (gitignored)
- `patches/`: Emacs patches applied during build
- `bin/`: Built Go binaries (gitignored)
