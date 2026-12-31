# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'tmpdir'

require_relative '../lib/build_deps'

# Publishes fake releases of emacs-build-deps in a temporary directory, and
# downloads from there instead of the network.
module BuildDepsHelper # rubocop:disable Metrics/ModuleLength
  PLATFORMS = %w[macos-arm64 macos-x86_64].freeze

  def self.included(base)
    base.around do |example|
      Dir.mktmpdir('build-deps-test') do |dir|
        @tmp_dir = File.realpath(dir)
        example.run
      end
    end
  end

  attr_reader :tmp_dir

  def downloads
    @downloads ||= []
  end

  def releases_dir
    File.join(tmp_dir, 'releases')
  end

  def lockfile
    File.join(tmp_dir, 'build-deps.lock.json')
  end

  def runner
    lambda do |*args|
      if args.first == 'curl'
        next fake_download(args.last, args[args.index('-o') + 1])
      end

      system(*args) || raise("#{args.first} failed")
    end
  end

  def fake_download(url, target)
    downloads << url
    file = url.sub("#{BuildDeps::REPOSITORY}/releases/download", releases_dir)
    raise 'Exit code: 22' unless File.exist?(file)

    FileUtils.cp(file, target)
  end

  # A library has the keys file, compatibility, and symbols.
  # rubocop:disable Metrics/ParameterLists
  def publish(name, version, revision: 1, target: '12.0', libraries: [],
              dependencies: [], support: [], files: {})
    tag = "#{name}-#{version}-r#{revision}"
    license = "share/licenses/#{name}/sub/COPYING"
    files = { license => name }.merge(files)
    support.each { |file| files[file] = file }

    platforms = PLATFORMS.map do |platform|
      file = "#{tag}-#{platform}.tar.xz"
      sha256 = archive(tag, file, files.merge("share/#{name}" => platform))
      [platform, {
        'archive' => { 'file' => file, 'sha256' => sha256 },
        'deploymentTarget' => target,
        'libraries' => libraries.map { |library| library_entry(library) },
        'supportArchives' => support,
        'dependencies' => dependencies.map { |d| d.merge(d[platform] || {}) }
      }]
    end

    manifest = {
      'schemaVersion' => 1, 'name' => name, 'version' => version,
      'revision' => revision, 'tag' => tag, 'licenses' => [license],
      'platforms' => platforms.to_h
    }
    write_manifest(manifest)
    manifest
  end
  # rubocop:enable Metrics/ParameterLists

  def library_entry(library)
    {
      'file' => library[:file],
      'installName' => "@rpath/#{library[:file]}",
      'compatibilityVersion' => library.fetch(:compatibility, '1.0.0'),
      'symbols' => library.fetch(:symbols, [])
    }
  end

  # An entry for the dependencies of a package that uses this release.
  def dependency(manifest, kind = 'runtime')
    entry = manifest.slice('name', 'version', 'revision', 'tag')
                    .merge('kind' => kind)
    PLATFORMS.each do |platform|
      build = manifest['platforms'][platform]
      entry[platform] = {
        'archiveSha256' => build['archive']['sha256'],
        'libraries' => build['libraries']
      }
    end
    entry
  end

  def archive(tag, file, files)
    content = File.join(tmp_dir, 'content', file)
    files.each do |path, text|
      target = File.join(content, path)
      FileUtils.mkdir_p(File.dirname(target))
      File.write(target, text)
    end
    target = File.join(releases_dir, tag, file)
    FileUtils.mkdir_p(File.dirname(target))
    system('tar', '-cf', target, '-C', content, '.') || raise('tar failed')
    Digest::SHA256.file(target).hexdigest
  end

  def manifest_file(tag)
    File.join(releases_dir, tag, 'manifest.json')
  end

  def write_manifest(manifest)
    File.write(manifest_file(manifest['tag']), JSON.generate(manifest))
  end

  def lock(*manifests)
    packages = manifests.map do |manifest|
      archives = manifest['platforms'].transform_values do |build|
        build['archive']['sha256']
      end
      file = manifest_file(manifest['tag'])
      [BuildDeps.lock_key(manifest['tag']), {
        'tag' => manifest['tag'],
        'manifest' => Digest::SHA256.file(file).hexdigest,
        'archives' => archives
      }]
    end
    File.write(lockfile, JSON.generate('packages' => packages.to_h))
  end

  def build_deps(platform: 'macos-arm64', target: '12.0', series: {},
                 run: runner)
    BuildDeps.new(
      File.join(tmp_dir, 'work'),
      platform: platform, deployment_target: target, series: series,
      lockfile: lockfile, &run
    )
  end
end
