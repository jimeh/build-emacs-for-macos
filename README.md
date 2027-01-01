# build-emacs-for-macos

My personal hacked together script for building a completely self-contained
Emacs.app application on macOS, from any git branch, tag, or ref. With support
for native-compilation.

Use this script at your own risk.

## Why?

- To use new features available from master or branches, which have not made it
  into a official stable release yet.
- Homebrew builds of Emacs are not self-contained applications, making it very
  difficult when doing HEAD builds and you need to rollback to a earlier
  version.
- Both Homebrew HEAD builds, and nightly builds from emacsformacosx.com are
  built from the `master` branch. This script allows you to choose any branch,
  tag, or git ref you want.

## Binary Builds

Nightly and stable binary builds produced with this build script are available
from [jimeh/emacs-builds](https://github.com/jimeh/emacs-builds).

## Privacy Permissions

Every Emacs.app produced by this project includes macOS privacy usage
descriptions for protected resources commonly accessed by Emacs Lisp and child
processes. The descriptions cover both legacy and current macOS keys across the
supported deployment range and are embedded before the application is signed.

These descriptions allow macOS to explain a permission request and display its
normal consent prompt. They do not grant access or bypass the user's privacy
settings.

## Limitations

The build produced does have some limitations:

- It is not a universal application. The CPU architecture of the built
  application will be that of the machine it was built on.
- The minimum required macOS version is 12. With Homebrew, it is usually the
  version of the machine that the application was built on, because the compiler
  builds Emacs for that version unless `MACOSX_DEPLOYMENT_TARGET` is set. The
  Jansson of Homebrew, which only Emacs 29 and older use, can also require a
  newer version.
- The application is not signed automatically, but the CLI tool used to sign the
  nightly builds is available. Run `go run ./cmd/emacs-builder package --help`
  for details. More detailed instructions will come soon.

## Requirements

Required with both Nix and Homebrew approaches:

- [Xcode](https://apps.apple.com/gb/app/xcode/id497799835?mt=12)

With both approaches, the build script downloads the libraries of Emacs itself,
such as libgccjit, Tree-sitter, GnuTLS, and librsvg. See
[Build dependencies](#build-dependencies). Nix or Homebrew supply the build
tools, and Jansson, which only Emacs 29 and older use.

### Nix

The [Nix](https://nixos.org/) package manager is the preferred and most reliable
way to install all dependencies required to build Emacs, by way of a Nix flake
included in the project root.

To install all required dependencies within the nix shell, run:

```
nix develop --command make bootstrap
```

### Homebrew

If you do not have Nix installed, then the alternative way to manage and install
build-time dependencies is via [Homebrew](https://brew.sh/).

Ruby 3.3.x or later is also needed to execute the build script. Earlier versions
may work, but are untested. Simplest way to install a recent Ruby version is via
Homebrew:

```
brew install ruby
```

And finally, to install all built-time dependencies, run:

```
make bootstrap
```

## Status

As of writing (2024-11-30) it works for me on my machine and for the nightly
builds in [jimeh/emacs-builds](https://github.com/jimeh/emacs-builds). Your luck
may vary.

I have successfully built:

- `emacs-29.4` release tag.
- `emacs-30.0.92` pretest tag.
- `master` branch (Emacs 31.x).

For reference, my machine is:

- 14-inch MacBook Pro (2023), Apple M3 Max (16-cores)
- macOS Sonoma 15.1.1 (24B91)
- Xcode 16.1 (16B40)

The [nightly builds](https://github.com/jimeh/emacs-builds) are built with
GitHub Actions on GitHub-hosted runners, using `macos-13` for Intel builds, and
`macos-14` for Apple Silicon builds. The build environment is managed with Nix,
and targets the default macOS SDK of that environment.

## Usage

### Nix

Ensure [Flakes](https://nixos.wiki/wiki/Flakes) are enabled, and enter the flake
development environment with `nix develop`. Within this environment, you can
execute the `./build-emacs-for-macos --help` to get started.

Or you can run the build script via `nix develop`:

```
nix develop --command ./build-emacs-for-macos --help
```

The Nix environment defaults to targeting the macOS 12 SDK, which makes Emacs
builds compatible with macOS 12 or later. You can easily target later macOS
SDKs. Versions 12 to 15 and 26 are available. For example, to target the macOS
14 SDK, run `nix develop .#macos14`

### Homebrew

Run `make bootstrap` to ensure all Ruby and Homebrew dependencies are installed.

Formulas of the packages in [Build dependencies](#build-dependencies), such as
`libgccjit`, `librsvg`, or `tree-sitter`, are not needed. If they are installed,
Emacs does not use them. The build also hides `brew` and MacPorts from the
configure script of Emacs, which would otherwise use the libgccjit of Homebrew.

### Build Script

```
Usage: ./build-emacs-for-macos [options] <branch/tag/sha>

Branch, tag, and SHA are from the emacs-mirror/emacs/emacs Github repo,
available here: https://github.com/emacs-mirror/emacs

Options:
        --info                       Print environment info and detected library paths, then exit
        --preview                    Print preview details about build and exit.
    -j, --parallel COUNT             Compile using COUNT parallel processes (detected: 16)
        --git-sha SHA                Override detected git SHA of specified branch allowing builds of old commits
        --[no-]use-nix               Use Nix instead of Homebrew to find dependencies (default: enabled if IN_NIX_SHELL is set)
        --[no-]tree-sitter           Enable/disable tree-sitter if supported (default: enabled)
        --[no-]native-comp           Enable/disable native-comp (default: enabled if supported)
        --optimize                   Shorthand for --native-march --native-mtune --fomit-frame-pointer (default: disabled)
        --[no-]native-march          Enable/disable -march=native CFLAG (default: disabled)
        --[no-]native-mtune          Enable/disable -mtune=native CFLAG (default: disabled)
        --[no-]fomit-frame-pointer   Enable/disable -fomit-frame-pointer CFLAG (default: disabled)
        --[no-]native-full-aot       Enable/disable NATIVE_FULL_AOT / Ahead of Time compilation (default: disabled)
        --[no-]relink-eln-files      Enable/disable re-linking shared libraries in bundled *.eln files (default: enabled)
        --[no-]rsvg                  Enable/disable SVG image support via librsvg (default: enabled)
        --[no-]dbus                  Enable/disable dbus support (default: enabled)
        --alpha-background           Apply experimental alpha-background patch when building Emacs 29.x - 32.x (default: disabled)
        --no-frame-refocus           Apply no-frame-refocus patch when building Emacs 27.x - 29.x (default: disabled)
        --no-titlebar                Apply no-titlebar patch when building Emacs 27.x - 28.x (default: disabled)
        --[no-]xwidgets              Enable/disable XWidgets when building Emacs 27.x (default: disabled)
        --[no-]poll                  Apply poll patch (deprecated)
        --posix-spawn                Apply posix-spawn patch (deprecated)
    -p, --patch=URL                  Specify a custom patch file or URL to apply to the Emacs source (can be used multiple times)
        --[no-]fd-setsize SIZE       Set an file descriptor (max open files) limit (default: 10000)
        --github-src-repo REPO       Specify a GitHub repo to download source tarballs from (default: emacs-mirror/emacs)
        --[no-]github-auth           Make authenticated GitHub API requests if GITHUB_TOKEN environment variable is set.(default: enabled)
        --work-dir DIR               Specify a working directory where tarballs, sources, and builds will be stored and worked with
    -o, --output DIR                 Output directory for finished builds (default: <work-dir>/builds)
        --build-name NAME            Override generated build name
        --dist-include x,y,z         List of extra files to copy from Emacs source into build folder/archive (default: COPYING)
        --icon-uri URI               Local path or URL to a .icns file to replace the default app icon
        --tahoe-icon-uri URI         Local path or URL to an Assets.car file for macOS 26 icons. Requires --tahoe-icon-name.
        --tahoe-icon-name NAME       Name of the icon in Assets.car to set as CFBundleIconName
        --[no-]self-sign             Enable/disable self-signing of Emacs.app (default: enabled)
        --[no-]archive               Enable/disable creating *.tbz archive (default: enabled)
        --[no-]archive-keep-build-dir
                                     Enable/disable keeping source folder for archive (default: disabled)
        --log-level LEVEL            Build script log level (default: info)
        --plan FILE                  Follow given plan file, instead of using given git ref/sha
```

Resulting applications are saved to the `builds` directory in a bzip2 compressed
tarball.

If you don't want the build process to eat all your CPU cores, pass in a `-j`
value of how many CPU cores you want it to use.

Re-building the same Git SHA again can yield weird results unless you first
trash the corresponding directory from the `sources` directory. If the build
dependencies changed since the directory was created, the build stops and asks
you to delete it.

### Examples

To download a tarball of the `master` branch (Emacs 28.x with native-compilation
as of writing) and build Emacs.app from it:

```
./build-emacs-for-macos
```

To build the stable `emacs-29.4` release git tag run:

```
./build-emacs-for-macos emacs-29.4
```

All sources as downloaded as tarballs from the
[emacs-mirror](https://github.com/emacs-mirror/emacs) GitHub repository. Hence
to get a list of tags/branches available to install, simply check said
repository.

## Build Dependencies

Every build uses these packages from
[jimeh/emacs-build-deps](https://github.com/jimeh/emacs-build-deps):

- giflib, libjpeg-turbo, libpng, libtiff, and libwebp for images, and Little CMS
  (lcms2) for colors
- librsvg for SVG images, with GLib and gdk-pixbuf, which Emacs also uses
  directly
- libxml2, SQLite, Tree-sitter, and zlib
- GnuTLS for HTTPS and other encrypted connections
- libdbus for D-Bus
- libgccjit for native-compilation
- the libraries that these need: GMP, MPFR, MPC, LERC, libdeflate, xz, zstd,
  Nettle, libtasn1, libunistring, libidn2, p11-kit, cairo, pixman, Pango,
  HarfBuzz, Graphite2, FriBidi, libthai, libdatrie, PCRE2, and dav1d

The build installs all of them, also with options such as `--no-native-comp` or
`--no-tree-sitter`. The application contains no other libraries, except for the
Jansson of Nix or Homebrew in Emacs 29 and older.

`build-deps.lock.json` has the exact release of each package, and the SHA-256
digests of its manifest and of its archive for each architecture. The build
script downloads these files to `tarballs/build-deps`, compares them with the
digests in every build, and unpacks them into a directory in `build-deps`. It
stops if a digest is wrong or if the packages do not fit together.

The file has two series of Tree-sitter, `tree-sitter@0.25` and
`tree-sitter@0.27`. A build uses only one of them: 0.25 for Emacs 30 and older,
and 0.27 for Emacs 31 and later.

To update all packages to their newest releases, run:

```
make update-build-deps
```

This also updates both series of Tree-sitter, but never replaces one with a
newer series. To support another series, add it to `SERIES` in
`lib/build_deps.rb`, and select it in `tree_sitter_series` in
`build-emacs-for-macos`.

To lock specific releases, or to add a package, pass their tags:

```
make update-build-deps TAGS="zlib-1.4-r1 gmp-6.3.0-r1"
```

After you add a package, remove it from `flake.nix` and from the `Brewfile`, and
run `make flake.pkgs`. If Emacs itself uses the package, add it to
`REQUIRED_LIBRARIES` in `build-emacs-for-macos`.

The build stops in these cases:

- Emacs uses the headers or the library of another copy.
- Emacs was built without a feature that needs one of these packages, and no
  option turned the feature off.
- Emacs is linked to any other library that is not a part of macOS. Only the
  Jansson of Nix or Homebrew is allowed, and only if the source of Emacs uses
  it.

## Certificates

Emacs always trusts the certificate authorities in `/etc/ssl/cert.pem`, which is
a part of macOS. It does not read the keychain, `NIX_SSL_CERT_FILE`, or the
certificates of Homebrew. If you need another authority, such as that of your
company, export its certificate as a `.pem` file, and add this to your Emacs
configuration:

```elisp
(with-eval-after-load 'gnutls
  (add-to-list 'gnutls-trustfiles "/path/to/company-ca.pem"))
```

`gnutls-trustfiles` cannot limit trust to your own authorities. Emacs trusts
those in `/etc/ssl/cert.pem` even if you remove that file from the list.

## D-Bus

macOS has no D-Bus service, and Emacs.app does not bring one. The one of Homebrew
works: `brew install dbus`, then `brew services start dbus`. Emacs only connects
to the session bus if `DBUS_SESSION_BUS_ADDRESS` is set. You can set it at the
top of your Emacs configuration, before any package loads `dbus`:

```elisp
(unless (getenv "DBUS_SESSION_BUS_ADDRESS")
  (setenv "DBUS_SESSION_BUS_ADDRESS"
          "launchd:env=DBUS_LAUNCHD_SESSION_BUS_SOCKET"))
```

Emacs 28 and older ignore this. For them, set the variable before Emacs starts.

Emacs looks for a system bus in `/var/run/dbus/system_bus_socket`. If you run
the one of Homebrew, set `DBUS_SYSTEM_BUS_ADDRESS` before Emacs starts, because
its socket is in the directory of Homebrew:

```bash
launchctl setenv DBUS_SYSTEM_BUS_ADDRESS \
  "unix:path=$(brew --prefix)/var/run/dbus/system_bus_socket"
```

`launchctl setenv` sets a variable for all applications that you open after it,
until you log out. Applications that you open from Finder or the Dock do not see
the variables of your shell.

## SVG Images

Emacs.app draws SVG images with its own librsvg. Emacs 28 is an exception: it has
librsvg too, but lets macOS draw them. With librsvg:

- Text can use all fonts that are installed in macOS, such as those in
  `~/Library/Fonts`. Emacs does not use fontconfig, so its configuration files
  have no effect.
- Emoji show only as shapes in a single color.
- An SVG can contain PNG, JPEG, GIF, WebP, and AVIF pictures. It can also link
  to picture files, but only to those in its own directory or below it.

## Use Emacs.app as `emacs` CLI Tool

Builds come with a custom `emacs` shell script launcher for use from the command
line, located next to `emacsclient` in `Emacs.app/Contents/MacOS/bin`.

The custom `emacs` script makes sure to use the main
`Emacs.app/Contents/MacOS/Emacs` executable from the correct path, ensuring it
finds all the relevant dependencies within the Emacs.app bundle, regardless of
it it's exposed via `PATH` or symlinked to from elsewhere.

To use it, simply add `Emacs.app/Contents/MacOS/bin` to your `PATH`. For
example, if you place Emacs.app in `/Applications`:

```bash
if [ -d "/Applications/Emacs.app/Contents/MacOS/bin" ]; then
  export PATH="/Applications/Emacs.app/Contents/MacOS/bin:$PATH"
  alias emacs="emacs -nw" # Always launch "emacs" in terminal mode.
fi
```

If you want `emacs` in your terminal to launch a GUI instance of Emacs, don't
use the alias from the above example.

## Native-Comp

The build script will automatically detect if the source tree being built
supports native-compilation, and enable it if available. You can override the
auto-detection logic to force enable or force disable native-compilation by
passing `--native-comp` or `--no-native-comp` respectively.

By default `NATIVE_FULL_AOT` is disabled which ensures a fast build by native
compiling as few elisp source files as possible to build Emacs itself. Any
remaining elisp files will be dynamically compiled in the background the first
time they are used.

To enable native full Ahead-of-Time compilation, pass in the `--native-full-aot`
option, which will native-compile all of Emacs' elisp at built-time. On my
machine it takes around 10 minutes to build Emacs.app with `NATIVE_FULL_AOT`
disabled, and around 20-25 minutes with it enabled.

### Configuration

#### Native-Lisp Cache Directory

By default natively compiled `*.eln` files will be cached in
`~/.emacs.d/eln-cache/`. If you want to customize that, simply set a new path as
the first element of the `native-comp-eln-load-path` variable. The path string
must end with a `/`.

Below is an example which stores all compiled `*.eln` files in `cache/eln-cache`
within your Emacs configuration directory:

```elisp
(when (boundp 'native-comp-eln-load-path)
  (setcar native-comp-eln-load-path
          (expand-file-name "cache/eln-cache/" user-emacs-directory)))
```

#### Compilation Warnings

By default any warnings encountered during async native compilation will pop up
a warnings buffer. As this tends to happen rather frequently with a lot of
packages, it can get annoying. You can disable showing these warnings by setting
`native-comp-async-report-warnings-errors` to `nil`:

```elisp
(setq native-comp-async-report-warnings-errors nil)
```

### Issues

Please see all issues with the
[`native-comp`](https://github.com/jimeh/build-emacs-for-macos/issues?q=is%3Aissue+is%3Aopen+label%3Anative-comp)
label. It's a good idea if you read through them so you're familiar with the
types of issues and or behavior you can expect.

### Known Good Commits/Builds

A list of known "good" commits which produce working builds is tracked in:
[#6 Known good commits for native-comp](https://github.com/jimeh/build-emacs-for-macos/issues/6)

## Credits

- I've borrowed some ideas from [David Caldwell](https://github.com/caldwell)'s
  excellent [build-emacs](https://github.com/caldwell/build-emacs) project,
  which produces all builds for
  [emacsformacosx.com](https://emacsformacosx.com).
- Patches applied are pulled from
  [emacs-plus](https://github.com/d12frosted/homebrew-emacs-plus), which is an
  excellent Homebrew formula with lots of options not available elsewhere.
- The following sources were extremely useful in figuring out how get get the
  `feature/native-comp` branch building on macOS:
  - https://gist.github.com/mikroskeem/0a5c909c1880408adf732ceba6d3f9ab#1-gcc-with-libgccjit-enabled
  - https://github.com/shshkn/emacs.d/blob/master/docs/nativecomp.md
  - https://gist.github.com/AllenDang/f019593e65572a8e0aefc96058a2d23e

## Internals

The script downloads the source code as a gzipped tar archive from the
[GitHub mirror](https://github.com/emacs-mirror/emacs) repository, as it makes
it very easy to get a tarball of any given git reference.

It also downloads the packages in `build-deps.lock.json`, and builds Emacs with
them.

It then runs `./configure` with a various options, including copying various
dynamic libraries into the application itself. So the built application should
in theory run on a macOS install that does not have Homebrew, or does not have
the relevant Homebrew formulas installed.

Code quality of the script itself, is well, non-existent. The build script
started life a super-quick hack back in 2013, and now it's even more of a dirty
hack. I might clean it up and add unit tests if I end up relying on this script
for a prolonged period of time. For now I plan to use it at least until
native-comp lands in a stable Emacs release for macOS.

## License

[CC0 1.0 Universal](http://creativecommons.org/publicdomain/zero/1.0/)
