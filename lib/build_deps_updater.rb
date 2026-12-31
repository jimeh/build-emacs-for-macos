# frozen_string_literal: true

require 'digest'
require 'json'
require 'open3'
require 'tmpdir'

require_relative 'build_deps'

# Writes the lockfile of BuildDeps.
class BuildDepsUpdater
  PLATFORMS = %w[macos-arm64 macos-x86_64].freeze
  DEPLOYMENT_TARGET = '12.0'

  # The block runs a command, and raises an error if the command fails.
  def initialize(lockfile = BuildDeps::LOCKFILE, &runner)
    raise ArgumentError, 'command runner is required' unless runner

    @lockfile = lockfile
    @runner = runner
  end

  # Locks the given releases and keeps the other packages. Without tags, locks
  # the newest release of every package, or of every series that is locked.
  # Returns a line for each change.
  def update(tags = [])
    locked = File.exist?(@lockfile) ? BuildDeps.read_lock(@lockfile) : {}
    tags = newest_tags(locked.keys) if tags.empty?

    wanted = locked.transform_values { |entry| entry['tag'] }
    wanted.merge!(tags_by_key(tags))

    packages = lock(wanted.sort, locked)
    return [] if packages == locked

    write(packages)
    wanted.sort.reject { |key, _tag| packages[key] == locked[key] }
          .map do |key, tag|
      "#{key}: #{locked.dig(key, 'tag') || 'not locked'} -> #{tag}"
    end
  end

  private

  def newest_tags(keys)
    stdout, stderr, status = Open3.capture3(
      'git', 'ls-remote', '--tags', BuildDeps::REPOSITORY
    )
    unless status.success?
      raise BuildDeps::Error,
            "Failed to list the tags of #{BuildDeps::REPOSITORY}: #{stderr}"
    end

    releases = stdout.scan(%r{\trefs/tags/(.+)$}).flatten
                     .map { |tag| BuildDeps::TAG.match(tag) }.compact
                     .group_by { |release| BuildDeps.lock_key(release.to_s) }
    keys.map do |key|
      newest = releases.fetch(key, []).max_by do |release|
        [Gem::Version.new(release[:version]), release[:revision].to_i]
      end
      raise BuildDeps::Error, "Found no release of #{key}" unless newest

      newest.to_s
    end
  end

  def tags_by_key(tags)
    tags.uniq.group_by { |tag| parse_key(tag) }.map do |key, (tag, *others)|
      next [key, tag] if others.empty?

      raise BuildDeps::Error,
            "Only one release of #{key} can be locked, not " \
            "#{[tag, *others].join(' and ')}"
    end.to_h
  end

  def parse_key(tag)
    release = BuildDeps::TAG.match(tag)
    raise BuildDeps::Error, "Not a release tag: #{tag}" unless release

    BuildDeps.lock_key(tag) || raise(
      BuildDeps::Error,
      "#{tag} is not in a supported series of #{release[:name]}: " \
      "#{BuildDeps::SERIES[release[:name]].join(', ')}"
    )
  end

  def lock(wanted, locked)
    digests = {}
    manifests = wanted.map do |key, tag|
      manifest, digests[key] = fetch_manifest(tag)
      if locked.dig(key, 'tag') == tag &&
         locked[key]['manifest'] != digests[key]
        raise BuildDeps::Error, "The manifest of #{tag} is not the locked one"
      end

      manifest
    end
    check_set(manifests)

    manifests.map do |manifest|
      tag = manifest['tag']
      key = BuildDeps.lock_key(tag)
      archives = PLATFORMS.map do |platform|
        [platform, manifest['platforms'][platform]['archive']['sha256']]
      end
      [key, { 'tag' => tag, 'manifest' => digests[key],
              'archives' => archives.to_h }]
    end.to_h
  end

  def fetch_manifest(tag)
    Dir.mktmpdir('build-deps') do |dir|
      file = File.join(dir, 'manifest.json')
      url = BuildDeps.release_url(tag, 'manifest.json')
      BuildDeps.download(url, file, @runner)
      [BuildDeps.read_manifest(file, tag),
       Digest::SHA256.file(file).hexdigest]
    end
  end

  def check_set(manifests)
    problems = PLATFORMS.flat_map do |platform|
      BuildDeps.check_set(manifests, platform, DEPLOYMENT_TARGET)
               .map { |problem| "#{platform}: #{problem}" }
    end
    return if problems.empty?

    raise BuildDeps::Error, "The packages do not fit:\n#{problems.join("\n")}"
  end

  def write(packages)
    partial = "#{@lockfile}.tmp"
    File.write(partial, "#{JSON.pretty_generate('packages' => packages)}\n")
    File.rename(partial, @lockfile)
  end
end
