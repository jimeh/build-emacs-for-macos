# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'

require_relative 'spec_helper'
require_relative 'build_deps_helper'
require_relative 'macho_helper'

unless defined?(Build)
  load File.expand_path('../build-emacs-for-macos', __dir__)
end

RSpec.describe 'Build environment' do
  include BuildDepsHelper
  include MachOHelper

  # The packages for all examples, with a linker name like the real ones.
  let(:deps) do
    lock(
      publish(
        'libgccjit', '1.0',
        libraries: [{ file: 'libgccjit.0.dylib' }],
        files: {
          'include/libgccjit.h' => '', 'include/sub/other.h' => '',
          'lib/libgccjit.0.dylib' => macho(id: '@rpath/libgccjit.0.dylib')
        }
      )
    )
    build_deps.tap(&:install)
  end

  around do |example|
    original_env = ENV.to_h
    %w[CPPFLAGS CFLAGS LDFLAGS LIBRARY_PATH NIX_CFLAGS_COMPILE NIX_LDFLAGS]
      .each { |name| ENV.delete(name) }
    begin
      example.run
    ensure
      ENV.replace(original_env)
    end
  end

  it 'uses a compatible system ncurses stub for Nix native builds' do
    with_build_environment(use_nix: true) do |build, root_dir, sdk_lib_dir|
      File.write(
        File.join(sdk_lib_dir, 'libncurses.tbd'),
        "targets: [ arm64e-macos, x86_64-macos ]\n"
      )

      library_path = build.send(:env_LIBRARY_PATH)
      stub_dir = File.join(root_dir, 'sdk-stubs')

      expect(library_path).to eq([stub_dir])
      expect(File.read(File.join(stub_dir, 'libncurses.tbd'))).to eq(
        "targets: [ arm64-macos, x86_64-macos ]\n"
      )
    end
  end

  it 'has only the inherited library path in Homebrew builds' do
    with_build_environment(use_nix: false) do |build, *|
      expect(build.send(:env_LIBRARY_PATH)).to be_empty
    end

    ENV['LIBRARY_PATH'] = '/inherited'
    with_build_environment(use_nix: false) do |build, *|
      expect(build.send(:env_LIBRARY_PATH)).to eq(['/inherited'])
    end
  end

  [true, false].each do |use_nix|
    it "puts our packages first with use_nix: #{use_nix}, also without " \
       'native-comp' do
      ENV['CPPFLAGS'] = '-I/inherited/include'
      ENV['CFLAGS'] = '-I/inherited/cflags'
      ENV['LDFLAGS'] = '-L/inherited/lib'
      ENV['LIBRARY_PATH'] = '/inherited'
      ENV['PKG_CONFIG_PATH'] = '/inherited/pkgconfig'
      ENV['NIX_CFLAGS_COMPILE'] = '-isystem /nix/include'
      ENV['NIX_LDFLAGS'] = '-L/nix/lib'
      allow(OS).to receive(:version).and_return('14')

      with_build_environment(use_nix: use_nix) do |build, _dir, sdk_lib_dir|
        File.write(File.join(sdk_lib_dir, 'libncurses.tbd'), '')
        build.options.merge!(native_comp: false, tree_sitter: false)
        env = build.send(:compile_env)

        expect(env['CPPFLAGS'])
          .to eq("-I#{deps.prefix}/include -I/inherited/include")
        expect(env['CFLAGS'])
          .to start_with("-I#{deps.prefix}/include -I/inherited/cflags -O2")
        expect(env['LDFLAGS']).to start_with(
          "-L#{deps.prefix}/lib -Wl,-rpath,#{deps.prefix}/lib -L/inherited/lib"
        )
        expect(env['LIBRARY_PATH']).to start_with('/inherited')
        expect(env['PKG_CONFIG_PATH']).to start_with(
          "#{deps.prefix}/lib/pkgconfig:"
        )
        expect(env['LDFLAGS'].end_with?('-L/nix/lib')).to be(use_nix)
      end
    end
  end

  [true, false].product([true, false]).each do |use_nix, native_comp|
    it 'keeps repeated words of inherited flags with ' \
       "use_nix: #{use_nix} and native_comp: #{native_comp}" do
      ENV['CPPFLAGS'] = '-isystem /a -isystem /b'
      ENV['CFLAGS'] = '-include a.h -include b.h -O2'
      ENV['LDFLAGS'] = '-framework A -framework B'
      ENV['NIX_CFLAGS_COMPILE'] = '-isystem /c -isystem /d -isystem /c -Wx -Wx'
      ENV['NIX_LDFLAGS'] = '-L/c -L/d -L/c'

      with_build_environment(use_nix: use_nix) do |build, *|
        build.options[:native_comp] = native_comp
        include_flag = "-I#{deps.prefix}/include"
        lib_dir = "#{deps.prefix}/lib"
        nix_cflags = ' -isystem /c -isystem /d -Wx' if use_nix
        nix_ldflags = ' -L/c -L/d' if use_nix

        expect(build.send(:env_CPPFLAGS).join(' '))
          .to eq("#{include_flag} -isystem /a -isystem /b")
        expect(build.send(:env_CFLAGS).join(' ')).to eq(
          "#{include_flag} -include a.h -include b.h -O2 -O2#{nix_cflags}"
        )
        expect(build.send(:env_LDFLAGS).join(' ')).to eq(
          "-L#{lib_dir} -Wl,-rpath,#{lib_dir} -framework A -framework B " \
          "-Wl,-headerpad_max_install_names#{nix_ldflags}"
        )
      end
    end
  end

  it 'reports a missing system ncurses stub for Nix builds' do
    with_build_environment(use_nix: true) do |build, _root_dir, sdk_lib_dir|
      expect { build.send(:env_LIBRARY_PATH) }.to raise_error(
        Error,
        "macOS system ncurses stub not found: #{sdk_lib_dir}/libncurses.tbd"
      )
    end
  end

  describe 'configure flags' do
    let(:help) do
      "  --with-native-compilation[=TYPE]\n  --with-tree-sitter   text\n"
    end

    def configure_flags(help, **options)
      with_build_environment(use_nix: true) do |build, *|
        build.instance_variable_set(:@configure_help, help)
        build.options.merge!(options)
        return build.send(:configure_flags)
      end
    end

    it 'hides Homebrew and MacPorts from configure' do
      expect(configure_flags(help)).to include(
        'ac_cv_prog_BREW=', 'ac_cv_path_HAVE_MACPORTS=',
        '--with-native-compilation=yes', '--with-tree-sitter'
      )
    end

    it 'turns Tree-sitter off explicitly if the source supports it' do
      flags = configure_flags(help, tree_sitter: false)
      expect(flags).to include('--without-tree-sitter')
      expect(flags).not_to include('--with-tree-sitter')
      expect(configure_flags('').join(' ')).not_to include('tree-sitter')
    end

    it 'turns SVG support off' do
      expect(configure_flags(help, rsvg: false)).to include('--without-rsvg')
      expect(configure_flags(help)).not_to include('--without-rsvg')
    end

    it 'turns native-comp off explicitly if the source supports it' do
      expect(configure_flags(help, native_comp: false))
        .to include('--without-native-compilation')
      expect(configure_flags('', native_comp: false).join(' '))
        .not_to include('native-comp')
    end
  end

  describe 'source tree stamp' do
    before { Output.log_level = :error }
    after { Output.log_level = :info }

    around do |example|
      with_build_environment(use_nix: true) do |build, root_dir, *|
        @build = build
        @source = File.join(root_dir, 'sources', 'emacs')
        FileUtils.mkdir_p(File.join(@source, 'src'))
        FileUtils.mkdir_p(File.join(@source, 'lisp'))
        File.write(File.join(@source, 'lisp', 'loadup.el'), '(load "startup")')
        example.run
      end
    end

    def verify
      @build.send(:verify_source_stamp, @source)
    end

    it 'accepts a tree that was prepared for the same packages' do
      @build.send(:prepare_source, @source, [])
      expect { verify }.not_to raise_error
    end

    it 'rejects a tree without a stamp' do
      expect { verify }.to raise_error(Error, /tree #{@source} does not fit/)
    end

    it 'rejects a tree that was prepared for other packages' do
      @build.send(:prepare_source, @source, [])
      lock(publish('libgccjit', '1.1'))
      @build.instance_variable_set(:@build_deps, build_deps)

      expect { verify }.to raise_error(Error, /Delete it and try again/)
    end

    it 'rejects a tree with another macos-startup.el' do
      @build.send(:prepare_source, @source, [])
      stub_const('Build::MACOS_STARTUP_EL_CONTENT', 'other')

      expect { verify }.to raise_error(Error, /Delete it and try again/)
    end
  end

  describe 'build order' do
    let(:name) { 'emacs-mirror-emacs-0123456' }

    before do
      Output.log_level = :error
      stub_const('BuildDeps::LOCKFILE', lockfile)
      allow(OS).to receive(:sdk_version).and_return(
        instance_double(SDKVersion, major: 12, minor: 0)
      )
    end
    after { Output.log_level = :info }

    def lock_series(*versions)
      lock(*versions.map { |version| publish('tree-sitter', version) })
    end

    # Puts a tarball of the source where a finished download would be.
    def write_tarball(root_dir, version, files = {})
      content = File.join(tmp_dir, 'source')
      { 'src/emacs.c' => '', 'lisp/loadup.el' => '(load "startup")',
        'configure.ac' => "AC_INIT([GNU Emacs], [#{version}], [], [])\n" }
        .merge(files).each do |file, text|
          target = File.join(content, name, file)
          FileUtils.mkdir_p(File.dirname(target))
          File.write(target, text)
        end
      FileUtils.mkdir_p(File.join(root_dir, 'tarballs'))
      system('tar', '-czf', File.join(root_dir, 'tarballs', "#{name}.tgz"),
             '-C', content, name)
    end

    def new_build(root_dir)
      build = Build.new(root_dir, 'master', patches: [])
      build.instance_variable_set(
        :@meta, { sha: '0123456789', date: Time.utc(2026, 12, 1) }
      )
      allow(build).to receive_messages(host_arch: 'arm64', build_patches: [])
      allow(build).to receive(:run_cmd) { |*args| runner.call(*args) }
      allow(build).to receive(:github_api_get).and_raise('API request')
      allow(build).to receive(:autogen).and_raise('autogen')
      build
    end

    { '30.2' => '0.25.10', '31.0.50' => '0.27.3' }.each do |version, series|
      it "keeps a usable source tree of Emacs #{version} if the packages " \
         'cannot be installed' do
        lock_series('0.25.10', '0.27.3')
        manifest = manifest_file("tree-sitter-#{series}-r1")
        content = File.read(manifest)
        File.delete(manifest)

        Dir.mktmpdir('build-order-test') do |root_dir|
          write_tarball(root_dir, version)
          expect { new_build(root_dir).build }.to raise_error(
            Error, %r{\AFailed to download .*/tree-sitter-#{series}-r1/}
          )

          File.write(manifest, content)
          build = new_build(root_dir)
          expect { build.build }.to raise_error('autogen')
          expect(build).not_to have_received(:build_patches)
        end
      end
    end

    [true, false].product([true, false]).each do |use_nix, jansson|
      it 'checks Emacs, and embeds Jansson only if the source uses it, with ' \
         "use_nix: #{use_nix} and jansson: #{jansson}" do
        lock_series('0.25.10')
        json = jansson ? '#include <jansson.h>' : ''

        Dir.mktmpdir('build-order-test') do |root_dir|
          brew_dir = File.join(root_dir, 'brew')
          FileUtils.mkdir(brew_dir)
          write_tarball(root_dir, '29.4', 'src/json.c' => json)
          build = new_build(root_dir)
          build.options.merge!(use_nix: use_nix, native_comp: false)
          allow(build).to receive_messages(
            autogen: nil, compile_source: 'Emacs.app', brew_dir: brew_dir,
            create_build_dir: %w[out out/Emacs.app], handle_native_lisp: nil,
            verify_headers: nil, verify_links: nil
          )
          [CLIHelperEmbedder, CSourcesEmbedder].each do |embedder|
            allow(embedder).to receive(:new)
              .and_return(instance_double(embedder, embed: nil))
          end
          allow(LibEmbedder).to receive(:new).and_raise('embed')

          expect { build.build }.to raise_error('embed')
          dir = use_nix ? '/nix/store' : File.realpath(brew_dir)
          expect(LibEmbedder).to have_received(:new).with(
            'out/Emacs.app', an_instance_of(BuildDeps), (dir if jansson),
            anything
          )
          expect(build).to have_received(:verify_headers)
            .with(build.source_dir)
          expect(build).to have_received(:verify_links)
            .with('Emacs.app', build.source_dir)
        end
      end
    end

    it 'does not change the source if the Tree-sitter series is missing' do
      lock_series('0.25.10')

      Dir.mktmpdir('build-order-test') do |root_dir|
        write_tarball(root_dir, '31.1')
        build = new_build(root_dir)

        expect { build.build }.to raise_error(
          Error, 'The lockfile does not have tree-sitter@0.27'
        )
        expect(build).not_to have_received(:build_patches)
        expect(
          File.read(File.join(root_dir, 'sources', name, 'lisp/loadup.el'))
        ).to eq('(load "startup")')
      end
    end
  end

  describe 'checks of what Emacs uses' do
    # The includes in the source of Emacs 31.
    let(:includes) do
      {
        'bignum.h' => ['<gmp.h>'], 'comp.c' => ['<libgccjit.h>'],
        'dbusbind.c' => ['<dbus/dbus.h>'], 'decompress.c' => ['<zlib.h>'],
        'gnutls.h' => ['<gnutls/gnutls.h>'],
        'image.c' => ['<gif_lib.h>', '<jpeglib.h>', '<png.h>', '<tiffio.h>',
                      '"webp/decode.h"', '"webp/demux.h"'],
        'lcms.c' => ['<lcms2.h>'], 'sqlite.c' => ['<sqlite3.h>'],
        'treesit.h' => ['<tree_sitter/api.h>'], 'xml.c' => ['<libxml/tree.h>']
      }
    end

    let(:own_headers) do
      {
        'bignum' => %w[gmp.h], 'comp' => %w[libgccjit.h],
        'dbusbind' => %w[dbus-1.0/dbus/dbus.h], 'decompress' => %w[zlib.h],
        'gnutls' => %w[gnutls/gnutls.h],
        'image' => %w[gif_lib.h jpeglib.h libpng16/png.h tiffio.h
                      webp/decode.h webp/demux.h librsvg-2.0/librsvg/rsvg.h
                      gdk-pixbuf-2.0/gdk-pixbuf/gdk-pixbuf.h glib-2.0/glib.h
                      glib-2.0/glibconfig.h],
        'lcms' => %w[lcms2.h], 'sqlite' => %w[sqlite3.h],
        'treesit' => %w[tree_sitter/api.h],
        'xml' => %w[libxml2/libxml/tree.h]
      }.transform_values do |headers|
        headers.map { |header| "#{deps.prefix}/include/#{header}" }
      end
    end

    let(:own_links) do
      %w[libgmp.10 libgccjit.0 libz.1 libgif.7 libjpeg.62 libpng16.16 libtiff.6
         libwebp.7 libwebpdemux.2 liblcms2.2 libsqlite3.0 libtree-sitter.0.27
         libxml2.16 libdbus-1.3 libgnutls.30 librsvg-2.2 libgdk_pixbuf-2.0.0
         libglib-2.0.0]
        .map { |name| "@rpath/#{name}.dylib" }
    end

    # The headers and links for SVG images.
    let(:svg) { %r{rsvg|gdk|/glib|libglib} }
    let(:emacs_version) { 32 }

    # One package with all libraries and headers.
    let(:deps) do
      headers = %w[
        gmp.h libgccjit.h zlib.h gif_lib.h jpeglib.h png.h libpng16/png.h
        tiffio.h webp/decode.h webp/demux.h lcms2.h sqlite3.h
        tree_sitter/api.h libxml2/libxml/tree.h dbus-1.0/dbus/dbus.h
        gnutls/gnutls.h librsvg-2.0/librsvg/rsvg.h
        gdk-pixbuf-2.0/gdk-pixbuf/gdk-pixbuf.h glib-2.0/glib.h
        glib-2.0/glibconfig.h
      ]
      lock(
        publish(
          'all', '1.0',
          libraries: own_links.map { |link| { file: File.basename(link) } },
          files: headers.map { |header| ["include/#{header}", ''] }.to_h
        )
      )
      build_deps.tap(&:install)
    end

    def with_source(options)
      with_build_environment(use_nix: true) do |build, root_dir, *|
        build.options.merge!(options)
        build.instance_variable_set(
          :@configure_help, "  --with-tree-sitter   text\n"
        )
        build.instance_variable_set(:@effective_version, emacs_version)
        FileUtils.mkdir_p(File.join(root_dir, 'src/deps'))
        includes.each do |file, headers|
          lines = headers.map { |header| "# include #{header}\n" }
          File.write(File.join(root_dir, 'src', file), lines.join)
        end
        yield build, root_dir
      end
    end

    def verify_headers(files = own_headers, **options)
      with_source(options) do |build, root_dir|
        files.each do |unit, headers|
          File.write(File.join(root_dir, 'src/deps', "#{unit}.d"),
                     "x.o: x.c lisp.h \\\n #{headers.join(" \\\n ")}\n")
        end
        build.send(:verify_headers, root_dir)
      end
    end

    def verify_links(links = own_links, **options)
      with_source(options) do |build, root_dir|
        write_macho(File.join(root_dir, 'Contents/MacOS/Emacs'), links: links)
        build.send(:verify_links, root_dir, root_dir)
      end
    end

    it 'accepts our headers and libraries, and other files and libraries' do
      # pkg-config gives paths like this one.
      own_headers['image'].push(
        "#{deps.prefix}/lib/pkgconfig/../../include/png.h",
        # Newer compilers list this file of the SDK.
        '/nix/store/sdk/MacOSX.sdk/SDKSettings.json'
      )
      other = write_macho(File.join(tmp_dir, 'libz-ng.dylib'), id: '/libz-ng.1')

      expect { verify_headers }.not_to raise_error
      expect { verify_links([*own_links, other]) }.not_to raise_error
    end

    it 'finds png.h in both directories, also through a relative path' do
      %w[include lib/pkgconfig/../../include/libpng16].each do |dir|
        own_headers['image'][2] = "#{deps.prefix}/#{dir}/png.h"
        expect { verify_headers }.not_to raise_error
      end
    end

    it 'rejects any header from another directory' do
      # Nix and Homebrew have glibconfig.h in another directory than we do.
      %w[/opt/webp/decode.h /opt/include/other.h
         /nix/store/glib/lib/glib-2.0/include/glibconfig.h
         /opt/homebrew/opt/glib/lib/glib-2.0/include/glibconfig.h
         /usr/local/opt/glib/lib/glib-2.0/include/glibconfig.h].each do |header|
        expect { verify_headers(own_headers.merge('a' => ["#{header}:"])) }
          .to raise_error(
            Error, %r{/a\.d has #{header}, which is not from \S*/include\z}
          )
      end
    end

    it 'rejects each header that is not ours' do
      own_headers.each do |unit, headers|
        headers.each do |missing|
          files = own_headers.merge(unit => headers - [missing])
          name = File.basename(missing)

          expect { verify_headers(files) }.to raise_error(
            Error, %r{/#{unit}\.d does not have \S*#{name} from #{deps.prefix}/}
          )
        end
      end
    end

    it 'rejects our header in another file, and a missing file' do
      zlib = own_headers.delete('decompress')

      [{ 'decompress' => [], 'emacs' => zlib }, {}].each do |files|
        expect { verify_headers(own_headers.merge(files)) }
          .to raise_error(Error, %r{/decompress\.d does not have zlib\.h from})
      end
    end

    it 'rejects each library that is not linked' do
      own_links.each do |missing|
        expect { verify_links(own_links - [missing]) }.to raise_error(
          Error, %r{/Emacs is not linked to .*/#{File.basename(missing)}, but}
        )
      end
    end

    it 'rejects another copy, also with another ABI number or file name' do
      renamed = File.join(tmp_dir, 'libfoo.dylib')
      write_macho(renamed, id: '/libpng16.dylib')
      copies = {
        '/usr/lib/libz.1.dylib' => 'libz.1',
        '/usr/lib/libxml2.2.dylib' => 'libxml2.16',
        '/opt/jpeg/lib/libjpeg.8.dylib' => 'libjpeg.62',
        '/nix/glib/lib/libglib-2.0.0.dylib' => 'libglib-2.0.0',
        '/nix/gif/lib/libgif.7.2.0.dylib' => 'libgif.7',
        '@rpath/libtree-sitter.0.25.dylib' => 'libtree-sitter.0.27',
        renamed => 'libpng16.16'
      }

      copies.each do |copy, own|
        expect { verify_links([*own_links, copy]) }.to raise_error(
          Error,
          %r{/Emacs is linked to #{copy} instead of .*/lib/#{own}\.dylib\z}
        )
      end
    end

    it 'accepts only the headers of Jansson if the source uses it' do
      jansson = %w[jansson.h jansson_config.h]
                .map { |file| "/opt/homebrew/opt/jansson/include/#{file}" }
      own_headers['json'] = jansson

      expect { verify_headers }
        .to raise_error(Error, %r{/json\.d has #{jansson[0]}, which is not})

      includes['json.c'] = ['<jansson.h>']
      expect { verify_headers }.not_to raise_error

      own_headers['json'] = ['/opt/homebrew/include/other.h']
      expect { verify_headers }
        .to raise_error(Error, %r{/other\.h, which .*/include or Jansson\z})
    end

    it 'needs nothing for SVG images if they are turned off' do
      own_headers['image'].reject! { |header| header.match?(svg) }
      own_links.reject! { |link| link.match?(svg) }

      expect { verify_headers }.to raise_error(Error, /image\.d does not have/)
      expect { verify_links }.to raise_error(Error, /image\.c needs it/)
      expect { verify_headers(rsvg: false) }.not_to raise_error
      expect { verify_links(rsvg: false) }.not_to raise_error
    end

    it 'does not need what the source does not have' do
      includes['image.c'].reject! { |header| header.include?('webp') }
      includes.delete('sqlite.c')
      own_headers['image'].reject! { |header| header.include?('webp') }
      own_headers.delete('sqlite')
      own_links.reject! { |link| link.match?(/webp|sqlite/) }

      expect { verify_headers }.not_to raise_error
      expect { verify_links }.not_to raise_error
    end

    context 'without our image libraries' do
      before do
        own_headers['image'].select! { |header| header.match?(svg) }
        own_links.reject! { |link| link.match?(/gif|jpeg|png|tiff|webp/) }
      end

      context 'with Emacs 27, which reads images with Cocoa' do
        let(:emacs_version) { 27 }

        it 'accepts the build' do
          expect { verify_headers }.not_to raise_error
          expect { verify_links }.not_to raise_error
        end

        it 'still needs the other libraries, and those for SVG images' do
          own_headers.delete('decompress')
          libz = own_links.grep(/libz/)
          rsvg = own_links.grep(/rsvg/)

          expect { verify_headers }.to raise_error(Error, /decompress\.d does/)
          expect { verify_links(own_links - libz) }
            .to raise_error(Error, /decompress\.c needs it/)
          expect { verify_links(own_links - rsvg) }
            .to raise_error(Error, /not linked to .*librsvg/)
        end
      end

      context 'with Emacs 28' do
        let(:emacs_version) { 28 }

        it 'rejects the build' do
          expect { verify_headers }.to raise_error(Error, /image\.d does not/)
          expect { verify_links }.to raise_error(Error, /image\.c needs it/)
        end
      end
    end

    { dbus: %w[dbusbind dbus], native_comp: %w[comp gccjit],
      tree_sitter: %w[treesit tree-sitter] }
      .each do |option, (unit, library)|
        it "does not need what #{option}: false turns off" do
          # The compiler gets the file, but the header is not included.
          own_headers[unit] = []
          own_links.reject! { |link| link.include?(library) }

          expect { verify_headers }.to raise_error(Error)
          expect { verify_links }.to raise_error(Error)
          expect { verify_headers(option => false) }.not_to raise_error
          expect { verify_links(option => false) }.not_to raise_error
        end
      end
  end

  def with_build_environment(use_nix:, ref: 'emacs-30')
    Dir.mktmpdir('build-environment-test') do |root_dir|
      sdk_lib_dir = File.join(root_dir, 'host-sdk', 'usr', 'lib')
      FileUtils.mkdir_p(sdk_lib_dir)
      build = build_with_environment(
        use_nix: use_nix,
        ref: ref,
        root_dir: root_dir,
        sdk_lib_dir: sdk_lib_dir
      )

      yield build, root_dir, sdk_lib_dir
    end
  end

  def build_with_environment(use_nix:, ref:, root_dir:, sdk_lib_dir:)
    Build.allocate.tap do |build|
      build.instance_variable_set(:@root_dir, root_dir)
      build.instance_variable_set(:@ref, ref)
      build.instance_variable_set(
        :@effective_version,
        ref.match(/emacs-(\d+)/)[1].to_i
      )
      build.instance_variable_set(
        :@options,
        { native_comp: true, tree_sitter: true, use_nix: use_nix }
      )
      build.instance_variable_set(:@build_deps, deps)
      build.define_singleton_method(:command_line_tools_library_path) do
        sdk_lib_dir
      end
      build.define_singleton_method(:host_arch) { 'arm64' }
      build.define_singleton_method(:brew_dir) { '/homebrew' }
    end
  end
end
