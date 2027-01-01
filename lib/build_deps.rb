# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'

# Downloads the packages of jimeh/emacs-build-deps that the lockfile pins, and
# unpacks them into one prefix. Every file is compared with its locked digest
# before it is used.
class BuildDeps
  class Error < StandardError
  end

  REPOSITORY = 'https://github.com/jimeh/emacs-build-deps'
  LOCKFILE = File.expand_path('../build-deps.lock.json', __dir__)
  TAG =
    /\A(?<name>\w[\w.+-]*)-(?<version>\d+(?:\.\d+)*)-r(?<revision>\d+)\z/.freeze

  # Packages that the lockfile has in several versions, and the series of each
  # that it can have. Their keys in the lockfile are like tree-sitter@0.25. The
  # keys of all other packages are their names.
  SERIES = { 'tree-sitter' => %w[0.25 0.27] }.freeze

  class << self
    # Returns the key of a release in the lockfile. It is nil if the tag is not
    # one of a release, or if SERIES does not have its series.
    def lock_key(tag)
      release = TAG.match(tag)
      return if release.nil?

      name = release[:name]
      return name unless SERIES.key?(name)

      series = SERIES[name].find do |number|
        "#{release[:version]}.".start_with?("#{number}.")
      end
      "#{name}@#{series}" if series
    end

    def read_lock(lockfile)
      JSON.parse(File.read(lockfile)).fetch('packages')
    end

    # Yields the path of the finished download, so that it can be checked before
    # it gets its final name.
    def download(url, target, runner)
      partial = "#{target}.#{Process.pid}.tmp"
      FileUtils.mkdir_p(File.dirname(target))
      begin
        runner.call(
          'curl', '-fL#', '--connect-timeout', '20', '--retry', '3',
          '-o', partial, url
        )
      rescue StandardError => e
        raise Error, "Failed to download #{url}: #{e.message}"
      end
      yield partial if block_given?
      File.rename(partial, target)
    ensure
      FileUtils.rm_f(partial)
    end

    def release_url(tag, file)
      "#{REPOSITORY}/releases/download/#{tag}/#{file}"
    end

    def read_manifest(file, tag)
      manifest = JSON.parse(File.read(file))
      expected = {
        'schemaVersion' => 1, 'name' => TAG.match(tag)[:name], 'tag' => tag
      }
      return manifest if manifest >= expected

      found = expected.keys.map { |key| "#{key} #{manifest[key].inspect}" }
      raise Error, "The manifest of #{tag} does not match: #{found.join(', ')}"
    end

    # Checks that the packages work together, and returns what is wrong. The
    # rules are in docs/design.md of emacs-build-deps, under "Check a set of
    # releases".
    def check_set(manifests, platform, deployment_target)
      set = manifests.group_by { |manifest| manifest['name'] }

      manifests.flat_map do |manifest|
        check_package(manifest, set, platform, deployment_target)
          .map { |problem| "#{manifest['tag']}: #{problem}" }
      end
    end

    private

    def check_package(manifest, set, platform, deployment_target)
      build = manifest['platforms'][platform]
      return ["has no archive for #{platform}"] unless build

      problems = []
      target = build['deploymentTarget']
      if version(target) > version(deployment_target)
        problems << "has the deployment target #{target}, which is above " \
                    "#{deployment_target}"
      end

      build['dependencies'].each do |wanted|
        found, *others = set[wanted['name']]
        if others.any?
          tags = [found, *others].map { |other| other['tag'] }.join(' and ')
          problems << "needs only one #{wanted['name']}, but the set has " \
                      "#{tags}"
          next
        end

        found_build = found && found['platforms'][platform]
        problems.concat(
          if found_build
            check_dependency(wanted, target, found, found_build)
          else
            ["#{wanted['name']} is not in the set"]
          end
        )
      end
      problems
    end

    def check_dependency(wanted, target, found, found_build)
      problems = []
      if found['tag'] == wanted['tag'] &&
         found_build['archive']['sha256'] != wanted['archiveSha256']
        problems << "was built against another archive of #{wanted['tag']}"
      end

      found_target = found_build['deploymentTarget']
      if version(found_target) > version(target)
        problems << "has the deployment target #{target}, but " \
                    "#{found['tag']} has #{found_target}"
      end

      if wanted['kind'] == 'build'
        if found['tag'] != wanted['tag']
          problems << "contains #{wanted['tag']}, but the set has " \
                      "#{found['tag']}"
        end
        return problems
      end

      if (release(found) <=> release(wanted)).negative?
        problems << "needs #{wanted['tag']} or newer, but the set has " \
                    "#{found['tag']}"
      end
      wanted['libraries'].each do |library|
        problems.concat(check_library(library, found, found_build))
      end
      problems
    end

    def check_library(wanted, found, found_build)
      name = wanted['installName']
      shipped = found_build['libraries'].find { |l| l['installName'] == name }
      return ["#{found['tag']} has no library #{name}"] unless shipped

      problems = []
      wanted_version = wanted['compatibilityVersion']
      shipped_version = shipped['compatibilityVersion']
      if version(shipped_version) < version(wanted_version)
        problems << "needs the compatibility version #{wanted_version} of " \
                    "#{name}, but #{found['tag']} has #{shipped_version}"
      end

      missing = wanted['symbols'] - shipped['symbols']
      if missing.any?
        problems << "#{name} of #{found['tag']} lacks #{missing.join(', ')}"
      end
      problems
    end

    def release(package)
      [version(package['version']), package['revision']]
    end

    def version(string)
      Gem::Version.new(string)
    end
  end

  attr_reader :work_dir, :platform, :deployment_target

  # Series has the wanted series of each package in SERIES, by name. The other
  # locked series are ignored. The block runs a command, and raises an error if
  # the command fails.
  def initialize(
    work_dir, platform:, deployment_target:, series:, lockfile: LOCKFILE,
    &runner
  )
    raise ArgumentError, 'command runner is required' unless runner

    @work_dir = File.expand_path(work_dir)
    @platform = platform
    @deployment_target = deployment_target
    @packages = select_packages(self.class.read_lock(lockfile), series)
    @runner = runner
  end

  def tags
    @packages.values.map { |entry| entry['tag'] }
  end

  # Another set of locked files gives another path, so nothing can be built with
  # a mix of two sets.
  def prefix
    @prefix ||= begin
      entries = @packages.values.map do |entry|
        [entry['tag'], entry['manifest'], entry['archives'][platform]]
      end
      digest = Digest::SHA256.hexdigest(JSON.generate(entries))[0, 12]
      real_path(File.join(work_dir, 'build-deps', "#{platform}-#{digest}"))
    end
  end

  def install
    @manifests = @packages.values.map do |entry|
      tag = entry['tag']
      file = fetch(tag, 'manifest.json', entry['manifest'])
      self.class.read_manifest(file, tag)
    end

    problems = self.class.check_set(@manifests, platform, deployment_target)
    if problems.any?
      raise Error, "The locked packages do not fit:\n#{problems.join("\n")}"
    end

    archives = @manifests.map { |manifest| fetch_archive(manifest) }
    extract(archives) unless File.exist?(prefix)
  end

  # The methods below need the manifests, so they only work after #install.

  def libraries
    @libraries ||= @manifests.flat_map do |manifest|
      manifest['platforms'][platform]['libraries'].map do |library|
        {
          package: manifest['name'],
          path: File.join(prefix, 'lib', library['file']),
          install_name: library['installName'],
          compatibility_version: library['compatibilityVersion'],
          symbols: library['symbols']
        }
      end
    end
  end

  # Paths in the prefix of static libraries that a package reads at run time.
  def support_archives(package)
    manifest(package)['platforms'][platform].fetch('supportArchives', [])
  end

  # Paths in the prefix.
  def licenses(package)
    manifest(package)['licenses']
  end

  # Returns our library for the install name of any copy of it. The names for
  # the linker, such as libz.dylib, count too, because the libraries of Nix can
  # have such an install name.
  def library_path(install_name)
    file = File.join(prefix, 'lib', File.basename(install_name))
    File.realpath(file) if File.exist?(file)
  end

  private

  def select_packages(packages, series)
    wanted = series.map { |name, number| "#{name}@#{number}" }
    missing = wanted - packages.keys
    if missing.any?
      raise Error, "The lockfile does not have #{missing.join(', ')}"
    end

    packages.select { |key, _entry| !key.include?('@') || wanted.include?(key) }
  end

  def manifest(package)
    @manifests.find { |manifest| manifest['name'] == package }
  end

  def fetch_archive(manifest)
    tag = manifest['tag']
    archive = manifest['platforms'][platform]['archive']
    locked = @packages[self.class.lock_key(tag)]['archives'][platform]
    if archive['sha256'] != locked
      raise Error, "The manifest of #{tag} has the archive digest " \
                   "#{archive['sha256']}, but #{locked.inspect} is locked"
    end

    fetch(tag, archive['file'], locked)
  end

  def fetch(tag, file, sha256)
    target = File.join(work_dir, 'tarballs', 'build-deps', tag, file)
    if File.exist?(target)
      verify(target, target, sha256, '. Delete the file and try again.')
    else
      url = self.class.release_url(tag, file)
      self.class.download(url, target, @runner) do |partial|
        verify(partial, url, sha256)
      end
    end
    target
  end

  def verify(file, name, sha256, hint = '')
    actual = Digest::SHA256.file(file).hexdigest
    return if actual == sha256

    raise Error, "Wrong SHA-256 digest of #{name}: expected #{sha256}, " \
                 "got #{actual}#{hint}"
  end

  def extract(archives)
    partial = "#{prefix}.#{Process.pid}.tmp"
    FileUtils.rm_rf(partial)
    FileUtils.mkdir_p(partial)
    archives.each do |archive|
      @runner.call('tar', '-xf', archive, '-C', partial)
    end
    File.rename(partial, prefix)
  rescue Errno::ENOTEMPTY, Errno::EEXIST
    # Another build with the same work directory was faster.
  ensure
    FileUtils.rm_rf(partial)
  end

  # Like File.realpath, but the last parts of the path do not need to exist.
  def real_path(path)
    File.realpath(path)
  rescue Errno::ENOENT
    File.join(real_path(File.dirname(path)), File.basename(path))
  end
end
