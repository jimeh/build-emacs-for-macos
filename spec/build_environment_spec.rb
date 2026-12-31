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

  it 'uses Tree-sitter 0.25 pkg-config metadata for Nix Emacs 30 builds' do
    ENV['PKG_CONFIG_PATH'] = '/existing/pkgconfig'
    ENV['NIX_TREE_SITTER_025_ROOT'] = '/nix/tree-sitter-0.25'
    ENV['NIX_TREE_SITTER_027_ROOT'] = '/nix/tree-sitter-0.27'

    with_build_environment(use_nix: true, ref: 'emacs-30.2') do |build, *, **|
      expected = [
        File.join(deps.prefix, 'lib/pkgconfig'),
        '/nix/tree-sitter-0.25/lib/pkgconfig',
        '/existing/pkgconfig'
      ]
      expect(build.send(:env_PKG_CONFIG_PATH)).to eq(expected)
    end
  end

  it 'uses Tree-sitter 0.27 pkg-config metadata for Nix Emacs 31+ builds' do
    ENV['PKG_CONFIG_PATH'] = '/existing/pkgconfig'
    ENV['NIX_TREE_SITTER_025_ROOT'] = '/nix/tree-sitter-0.25'
    ENV['NIX_TREE_SITTER_027_ROOT'] = '/nix/tree-sitter-0.27'

    with_build_environment(use_nix: true, ref: 'emacs-32') do |build, *, **|
      expected = [
        File.join(deps.prefix, 'lib/pkgconfig'),
        '/nix/tree-sitter-0.27/lib/pkgconfig',
        '/existing/pkgconfig'
      ]
      expect(build.send(:env_PKG_CONFIG_PATH)).to eq(expected)
    end
  end

  it 'reports a missing selected Nix Tree-sitter root' do
    ENV.delete('NIX_TREE_SITTER_025_ROOT')
    ENV['NIX_TREE_SITTER_027_ROOT'] = '/nix/tree-sitter-0.27'

    with_build_environment(use_nix: true, ref: 'emacs-30.2') do |build, *, **|
      expect { build.send(:env_PKG_CONFIG_PATH) }.to raise_error(
        Error,
        'NIX_TREE_SITTER_025_ROOT is required for Emacs 30 Tree-sitter builds'
      )
    end
  end

  it 'selects versioned Homebrew Tree-sitter pkg-config metadata ' \
     'by Emacs major' do
    status = instance_double(Process::Status, success?: true)
    allow(Open3).to receive(:capture3) do |*args|
      formula = args.last
      ["/homebrew/opt/#{formula}\n", '', status]
    end
    allow(OS).to receive(:version).and_return(
      instance_double(OSVersion, to_s: '14')
    )

    with_build_environment(use_nix: false, ref: 'emacs-30.2') do |build, *, **|
      expect(build.send(:env_PKG_CONFIG_PATH)[1]).to eq(
        '/homebrew/opt/tree-sitter@0.25/lib/pkgconfig'
      )
    end

    with_build_environment(use_nix: false, ref: 'emacs-31') do |build, *, **|
      expect(build.send(:env_PKG_CONFIG_PATH)[1]).to eq(
        '/homebrew/opt/tree-sitter/lib/pkgconfig'
      )
    end

    expect(Open3).to have_received(:capture3).with(
      'brew', '--prefix', '--installed', 'tree-sitter@0.25'
    )
    expect(Open3).to have_received(:capture3).with(
      'brew', '--prefix', '--installed', 'tree-sitter'
    )
  end

  it 'reports a missing selected Homebrew Tree-sitter formula' do
    status = instance_double(Process::Status, success?: false)
    allow(Open3).to receive(:capture3).and_return(
      ['', 'Error: formula is not installed', status]
    )

    with_build_environment(use_nix: false, ref: 'emacs-30.2') do |build, *, **|
      expect { build.send(:tree_sitter_pkg_config_path) }.to raise_error(
        Error,
        'Homebrew formula is not installed: tree-sitter@0.25'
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

  describe 'header check' do
    let(:own) do
      { 'decompress.d' => 'zlib.h', 'bignum.d' => 'gmp.h',
        'comp.d' => 'libgccjit.h' }
        .transform_values { |header| "#{deps.prefix}/include/#{header}" }
    end

    def verify(files, native_comp: true)
      with_build_environment(use_nix: true) do |build, root_dir, *|
        FileUtils.mkdir_p(File.join(root_dir, 'src', 'deps'))
        files.each do |name, headers|
          File.write(File.join(root_dir, 'src', 'deps', name),
                     "x.o: x.c lisp.h \\\n #{headers}\n")
        end
        build.options[:native_comp] = native_comp
        build.send(:verify_headers, root_dir)
      end
    end

    it 'accepts our headers and other headers' do
      # pkg-config gives paths like the second one.
      relative = "#{deps.prefix}/lib/pkgconfig/../../include/sub/other.h"
      expect do
        verify(
          own.merge(
            'comp.d' => "#{own['comp.d']} /nix/include/foo.h",
            'image.d' => "#{relative} /nix/include/notlibgccjit.h"
          )
        )
      end.not_to raise_error
    end

    it 'rejects a header of ours from another directory' do
      expect do
        verify(own.merge('a.d' => '/opt/include/sub/other.h:'))
      end.to raise_error(Error, %r{/a\.d has /opt/include/sub/other\.h, which})
    end

    [
      ['decompress.d', true], ['decompress.d', false],
      ['bignum.d', true], ['bignum.d', false], ['comp.d', true]
    ].each do |name, native_comp|
      it "rejects #{name} without our header with " \
         "native_comp: #{native_comp}" do
        others = own.reject { |file, _header| file == name }

        # Without the entry, with it in another file, and without the file.
        [{ name => '' }, { 'emacs.d' => own[name] }, {}].each do |files|
          expect { verify(others.merge(files), native_comp: native_comp) }
            .to raise_error(Error, /#{name} does not have #{own[name]}, so/)
        end
      end
    end

    it 'does not need libgccjit.h without native-comp' do
      files = own.merge('comp.d' => '')
      expect { verify(files, native_comp: false) }.not_to raise_error
    end
  end

  describe 'link check' do
    def verify(*links)
      with_build_environment(use_nix: true) do |build, root_dir, *|
        write_macho(File.join(root_dir, 'Contents/MacOS/Emacs'), links: links)
        build.send(:verify_links, root_dir)
      end
    end

    it 'accepts our libraries and other libraries' do
      other = write_macho(File.join(tmp_dir, 'libxml2.dylib'), id: '/libxml2')

      expect do
        verify('@rpath/libgccjit.0.dylib', other, '/usr/lib/libz.1.dylib')
      end.not_to raise_error
    end

    it 'rejects another copy of our library' do
      nix = write_macho(File.join(tmp_dir, 'libgccjit.0.1.dylib'),
                        id: '/nix/store/gcc/lib/libgccjit.0.dylib')

      [nix, '/usr/lib/libgccjit.0.dylib'].each do |link|
        expect { verify(link) }.to raise_error(
          Error, %r{/Emacs is linked to #{link} instead of #{deps.prefix}/lib}
        )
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
