# frozen_string_literal: true

require_relative 'spec_helper'
require_relative 'build_deps_helper'

RSpec.describe BuildDeps do
  include BuildDepsHelper

  let!(:zlib) do
    publish('zlib', '1.4',
            libraries: [{ file: 'libz.1.dylib', symbols: ['_inflate'] }],
            files: { 'lib/libz.1.dylib' => 'zlib' })
  end
  let!(:gmp) { publish('gmp', '6.3.0') }

  let(:zlib_archive) do
    File.join(
      tmp_dir, 'work/tarballs/build-deps/zlib-1.4-r1',
      'zlib-1.4-r1-macos-arm64.tar.xz'
    )
  end

  before { lock(gmp, zlib) }

  describe '#install' do
    it 'unpacks all packages for the platform into one prefix' do
      deps = build_deps
      deps.install

      expect(File.read(File.join(deps.prefix, 'lib/libz.1.dylib')))
        .to eq('zlib')
      expect(File.read(File.join(deps.prefix, 'share/gmp')))
        .to eq('macos-arm64')
      expect(Dir.children(File.dirname(deps.prefix)))
        .to eq([File.basename(deps.prefix)])
      expect(deps.libraries).to eq(
        [{
          package: 'zlib',
          path: File.join(deps.prefix, 'lib/libz.1.dylib'),
          install_name: '@rpath/libz.1.dylib',
          compatibility_version: '1.0.0',
          symbols: ['_inflate']
        }]
      )
    end

    it 'does not download files again' do
      build_deps.install
      expect(downloads.size).to eq(4)

      deps = build_deps
      deps.install
      expect(downloads.size).to eq(4)
      expect(deps.libraries.size).to eq(1)
    end

    it 'rejects a corrupted download and does not keep it' do
      File.write(File.join(releases_dir, 'zlib-1.4-r1',
                           'zlib-1.4-r1-macos-arm64.tar.xz'), 'corrupted')
      deps = build_deps

      expect { deps.install }.to raise_error(
        BuildDeps::Error,
        %r{digest\ of\ https://.*/zlib-1\.4-r1-macos-arm64\.tar\.xz:\ expected
           \ #{zlib['platforms']['macos-arm64']['archive']['sha256']},\ got
           \ #{Digest::SHA256.hexdigest('corrupted')}\z}x
      )
      expect(Dir.children(File.dirname(zlib_archive))).to eq(['manifest.json'])
      expect(File.exist?(deps.prefix)).to be(false)
    end

    it 'rejects a corrupted archive in the cache, even with a prefix' do
      build_deps.install
      File.write(zlib_archive, 'corrupted')

      expect { build_deps.install }.to raise_error(
        BuildDeps::Error, /digest of #{zlib_archive}: .*Delete the file/
      )
      expect(File.read(zlib_archive)).to eq('corrupted')
    end

    it 'rejects a manifest that is not the locked one' do
      write_manifest(zlib.merge('licenses' => []))

      expect { build_deps.install }.to raise_error(
        BuildDeps::Error, %r{digest of https://.*/zlib-1.4-r1/manifest.json}
      )
    end

    it 'rejects a manifest of another package' do
      write_manifest(zlib.merge('name' => 'other'))
      lock(zlib)

      expect { build_deps.install }.to raise_error(
        BuildDeps::Error, /manifest of zlib-1.4-r1 does not match.*"other"/
      )
    end

    it 'rejects an archive digest that differs between manifest and lock' do
      zlib['platforms']['macos-arm64']['archive']['sha256'] = 'f' * 64
      lock(zlib)
      zlib['platforms']['macos-arm64']['archive']['sha256'] = 'e' * 64
      write_manifest(zlib)
      content = JSON.parse(File.read(lockfile))
      content['packages']['zlib']['manifest'] =
        Digest::SHA256.file(manifest_file('zlib-1.4-r1')).hexdigest
      File.write(lockfile, JSON.generate(content))

      expect { build_deps.install }.to raise_error(
        BuildDeps::Error, /digest e{64}, but "f{64}" is locked/
      )
    end

    it 'names the URL of a failed download' do
      FileUtils.rm(manifest_file('gmp-6.3.0-r1'))

      expect { build_deps.install }.to raise_error(
        BuildDeps::Error,
        'Failed to download https://github.com/jimeh/emacs-build-deps/' \
        'releases/download/gmp-6.3.0-r1/manifest.json: Exit code: 22'
      )
    end

    it 'leaves no prefix behind if the extraction fails' do
      extracted = 0
      interrupted = lambda do |*args|
        raise 'interrupted' if args.first == 'tar' && (extracted += 1) == 2

        runner.call(*args)
      end
      deps = build_deps(run: interrupted)

      expect { deps.install }.to raise_error('interrupted')
      expect(Dir.children(File.dirname(deps.prefix))).to be_empty
    end

    it 'uses the prefix of a build that finished first' do
      deps = build_deps
      other = lambda do |*args|
        runner.call(*args)
        next unless args.first == 'tar'

        FileUtils.mkdir_p(deps.prefix)
        File.write(File.join(deps.prefix, 'other'), '')
      end

      build_deps(run: other).install
      expect(Dir.children(deps.prefix)).to eq(['other'])
      expect(Dir.children(File.dirname(deps.prefix)))
        .to eq([File.basename(deps.prefix)])
    end

    it 'stops if the packages do not fit' do
      expect { build_deps(target: '11.3').install }.to raise_error(
        BuildDeps::Error, /zlib-1.4-r1: has the deployment target 12.0/
      )
    end
  end

  describe 'a package with several series' do
    let(:old) { publish('tree-sitter', '0.25.10') }
    let(:new) { publish('tree-sitter', '0.27.3') }

    before { lock(old, new, zlib) }

    { '0.25' => '0.25.10', '0.27' => '0.27.3' }.each do |series, version|
      it "uses only the release of series #{series}" do
        deps = build_deps(series: { 'tree-sitter' => series })
        deps.install

        expect(deps.tags)
          .to eq(["tree-sitter-#{version}-r1", 'zlib-1.4-r1'])
        expect(downloads.grep(/tree-sitter/))
          .to all(include("/tree-sitter-#{version}-r1/"))
        expect(File.read(File.join(deps.prefix, 'share/tree-sitter')))
          .to eq('macos-arm64')
      end
    end

    it 'has a prefix that the other series does not change' do
      first, other = %w[0.25 0.27].map do |series|
        build_deps(series: { 'tree-sitter' => series }).prefix
      end
      expect(first).not_to eq(other)

      lock(old, publish('tree-sitter', '0.27.4'), zlib)
      expect(build_deps(series: { 'tree-sitter' => '0.25' }).prefix)
        .to eq(first)
      expect(build_deps(series: { 'tree-sitter' => '0.27' }).prefix)
        .not_to eq(other)
    end

    it 'stops if the series is not locked' do
      lock(old, zlib)

      expect { build_deps(series: { 'tree-sitter' => '0.27' }) }.to raise_error(
        BuildDeps::Error, 'The lockfile does not have tree-sitter@0.27'
      )
    end
  end

  describe '#prefix' do
    it 'depends on the platform and the locked files' do
      first = build_deps.prefix
      expect(build_deps.prefix).to eq(first)
      expect(build_deps(platform: 'macos-x86_64').prefix).not_to eq(first)

      lock(zlib)
      expect(build_deps.prefix).not_to eq(first)
    end

    it 'is a real path before and after the directory exists' do
      real_dir = File.join(tmp_dir, 'real')
      Dir.mkdir(real_dir)
      File.symlink(real_dir, File.join(tmp_dir, 'work'))

      prefix = build_deps.prefix
      expect(prefix).to start_with("#{real_dir}/build-deps/macos-arm64-")

      build_deps.install
      expect(build_deps.prefix).to eq(prefix)
    end
  end

  describe '#library_path' do
    it 'finds a library by any of its names' do
      deps = build_deps
      deps.install
      library = File.join(deps.prefix, 'lib/libz.1.dylib')
      File.symlink('libz.1.dylib', File.join(deps.prefix, 'lib/libz.dylib'))

      expect(deps.library_path('/nix/store/zlib/lib/libz.dylib'))
        .to eq(library)
      expect(deps.library_path('/usr/lib/libz.1.dylib')).to eq(library)
      expect(deps.library_path('/usr/lib/libxml2.2.dylib')).to be_nil
    end
  end

  describe '.check_set' do
    let(:png_library) { { file: 'libpng.dylib', compatibility: '1.9.0' } }

    # Checks a user of libpng 1.9 with another release of libpng.
    def check(version: '1.9', revision: 2, library: {}, kind: 'runtime',
              **options)
      wanted = publish(
        'libpng', '1.9', revision: 2,
                         libraries: [png_library.merge(symbols: %w[_a _b])]
      )
      user = publish('user', '1.0', dependencies: [dependency(wanted, kind)])
      found = publish(
        'libpng', version,
        revision: revision,
        libraries: [
          png_library.merge(symbols: %w[_a _b _c]).merge(library)
        ],
        **options
      )
      described_class.check_set([user, found], 'macos-arm64', '12.0')
    end

    it 'accepts a newer compatible release of a runtime dependency' do
      expect(
        check(version: '1.10', revision: 1,
              library: { compatibility: '1.10.0' })
      ).to be_empty
    end

    it 'rejects an older version or revision' do
      problem = 'user-1.0-r1: needs libpng-1.9-r2 or newer, but the set has '
      expect(check(version: '1.8', revision: 3))
        .to eq(["#{problem}libpng-1.8-r3"])
      expect(check(revision: 1)).to eq(["#{problem}libpng-1.9-r1"])
    end

    it 'rejects another archive of the same release' do
      expect(check(files: { 'other' => '' })).to eq(
        ['user-1.0-r1: was built against another archive of libpng-1.9-r2']
      )
    end

    it 'rejects a missing package and a missing platform' do
      user = publish('user', '1.0', dependencies: [dependency(zlib)])
      expect(described_class.check_set([user], 'macos-arm64', '12.0'))
        .to eq(['user-1.0-r1: zlib is not in the set'])
      expect(described_class.check_set([zlib], 'macos-ppc', '12.0'))
        .to eq(['zlib-1.4-r1: has no archive for macos-ppc'])
    end

    it 'rejects several releases of a package only if another one needs it' do
      other = publish('zlib', '1.5')
      user = publish('user', '1.0', dependencies: [dependency(zlib)])

      expect(described_class.check_set([zlib, other], 'macos-arm64', '12.0'))
        .to be_empty
      expect(
        described_class.check_set([zlib, user, other], 'macos-arm64', '12.0')
      ).to eq(
        ['user-1.0-r1: needs only one zlib, but the set has zlib-1.4-r1 and ' \
         'zlib-1.5-r1']
      )
    end

    it 'rejects a missing library' do
      expect(check(version: '2.0', library: { file: 'libpng2.dylib' })).to eq(
        ['user-1.0-r1: libpng-2.0-r2 has no library @rpath/libpng.dylib']
      )
    end

    it 'reports a lower compatibility version and missing symbols together' do
      library = { compatibility: '1.8.0', symbols: ['_a'] }
      expect(check(version: '2.0', library: library)).to eq(
        ['user-1.0-r1: needs the compatibility version 1.9.0 of ' \
         '@rpath/libpng.dylib, but libpng-2.0-r2 has 1.8.0',
         'user-1.0-r1: @rpath/libpng.dylib of libpng-2.0-r2 lacks _b']
      )
    end

    it 'rejects any other release of a build dependency' do
      expect(check(version: '1.10', kind: 'build')).to eq(
        ['user-1.0-r1: contains libpng-1.9-r2, but the set has libpng-1.10-r2']
      )
    end

    it 'rejects a deployment target above that of the user or the build' do
      expect(check(version: '1.10', target: '12.1')).to eq(
        ['user-1.0-r1: has the deployment target 12.0, but libpng-1.10-r2 ' \
         'has 12.1',
         'libpng-1.10-r2: has the deployment target 12.1, which is above 12.0']
      )
    end
  end

  it 'has a lockfile with digests for both platforms' do
    packages = described_class.read_lock(described_class::LOCKFILE)

    expect(packages.keys).to eq(packages.keys.sort)
    expect(packages)
      .to include('libgccjit', 'tree-sitter@0.25', 'tree-sitter@0.27')
    packages.each do |key, entry|
      expect(described_class.lock_key(entry['tag'])).to eq(key)
      expect(entry['archives'].keys).to eq(BuildDepsHelper::PLATFORMS)
      expect([entry['manifest'], *entry['archives'].values])
        .to all(match(/\A\h{64}\z/))
    end
  end
end
