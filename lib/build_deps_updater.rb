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
  TAG =
    /\A(?<name>\w[\w.+-]*)-(?<version>\d+(?:\.\d+)*)-r(?<revision>\d+)\z/.freeze

  # The block runs a command, and raises an error if the command fails.
  def initialize(lockfile = BuildDeps::LOCKFILE, &runner)
    raise ArgumentError, 'command runner is required' unless runner

    @lockfile = lockfile
    @runner = runner
  end

  # Locks the given releases and keeps the other packages. Without tags, locks
  # the newest release of every package. Returns a line for each change.
  def update(tags = [])
    locked = File.exist?(@lockfile) ? BuildDeps.read_lock(@lockfile) : {}
    tags = newest_tags(locked.keys) if tags.empty?

    wanted = locked.transform_values { |entry| entry['tag'] }
    tags.each { |tag| wanted[parse_tag(tag)[:name]] = tag }

    packages = lock(wanted.sort, locked)
    return [] if packages == locked

    write(packages)
    wanted.sort.reject { |name, _tag| packages[name] == locked[name] }
          .map do |name, tag|
      "#{name}: #{locked.dig(name, 'tag') || 'not locked'} -> #{tag}"
    end
  end

  private

  def newest_tags(names)
    stdout, stderr, status = Open3.capture3(
      'git', 'ls-remote', '--tags', BuildDeps::REPOSITORY
    )
    unless status.success?
      raise BuildDeps::Error,
            "Failed to list the tags of #{BuildDeps::REPOSITORY}: #{stderr}"
    end

    releases = stdout.scan(%r{\trefs/tags/(.+)$}).flatten
                     .map { |tag| TAG.match(tag) }.compact
    names.map do |name|
      newest =
        releases
        .select { |release| release[:name] == name }
        .max_by { |r| [Gem::Version.new(r[:version]), r[:revision].to_i] }
      raise BuildDeps::Error, "Found no release of #{name}" unless newest

      newest.to_s
    end
  end

  def parse_tag(tag)
    TAG.match(tag) || raise(BuildDeps::Error, "Not a release tag: #{tag}")
  end

  def lock(wanted, locked)
    digests = {}
    manifests = wanted.map do |name, tag|
      manifest, digests[name] = fetch_manifest(name, tag)
      if locked.dig(name, 'tag') == tag &&
         locked[name]['manifest'] != digests[name]
        raise BuildDeps::Error, "The manifest of #{tag} is not the locked one"
      end

      manifest
    end
    check_set(manifests)

    manifests.map do |manifest|
      name, tag = manifest.values_at('name', 'tag')
      archives = PLATFORMS.map do |platform|
        [platform, manifest['platforms'][platform]['archive']['sha256']]
      end
      [name, { 'tag' => tag, 'manifest' => digests[name],
               'archives' => archives.to_h }]
    end.to_h
  end

  def fetch_manifest(name, tag)
    Dir.mktmpdir('build-deps') do |dir|
      file = File.join(dir, 'manifest.json')
      url = BuildDeps.release_url(tag, 'manifest.json')
      BuildDeps.download(url, file, @runner)
      [BuildDeps.read_manifest(file, name, tag),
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
