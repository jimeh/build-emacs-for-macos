# frozen_string_literal: true

require_relative 'spec_helper'
require_relative 'build_deps_helper'
require_relative '../lib/build_deps_updater'

RSpec.describe BuildDepsUpdater do
  include BuildDepsHelper

  let(:updater) { described_class.new(lockfile, &runner) }

  def stub_tags(*tags)
    output = tags.map { |tag| "#{'a' * 40}\trefs/tags/#{tag}\n" }.join
    status = instance_double(Process::Status, success?: true)
    allow(Open3).to receive(:capture3).and_return([output, '', status])
  end

  def locked_tags
    BuildDeps.read_lock(lockfile).transform_values { |entry| entry['tag'] }
  end

  it 'locks the newest release of every package, compared by number' do
    lock(publish('gmp', '1.9'), publish('zlib', '1.4', revision: 9))
    publish('gmp', '1.10')
    publish('zlib', '1.4', revision: 10)
    stub_tags(
      'gmp-1.10-r1', 'gmp-1.10-r1^{}', 'gmp-1.9-r1', 'gmp-1.9-r3',
      'gmp-extra-2.0-r1', 'gmp-2.0', 'v3', 'libpng-1.6.59-r1',
      'zlib-1.4-r10', 'zlib-1.4-r9'
    )

    expect(updater.update).to eq(
      ['gmp: gmp-1.9-r1 -> gmp-1.10-r1', 'zlib: zlib-1.4-r9 -> zlib-1.4-r10']
    )
    expect(locked_tags).to eq('gmp' => 'gmp-1.10-r1', 'zlib' => 'zlib-1.4-r10')
    expect(updater.update).to eq([])
  end

  it 'replaces and adds the given releases and keeps the others' do
    lock(publish('gmp', '1.9'), publish('zlib', '1.4'))
    kept = BuildDeps.read_lock(lockfile)['gmp']
    publish('zlib', '1.3')
    mpfr = publish('mpfr', '4.2')

    updater.update(%w[zlib-1.3-r1 mpfr-4.2-r1])

    packages = BuildDeps.read_lock(lockfile)
    expect(packages.keys).to eq(%w[gmp mpfr zlib])
    expect(packages['gmp']).to eq(kept)
    expect(packages['zlib']['tag']).to eq('zlib-1.3-r1')
    expect(packages['mpfr']).to eq(
      'tag' => 'mpfr-4.2-r1',
      'manifest' =>
        Digest::SHA256.file(manifest_file('mpfr-4.2-r1')).hexdigest,
      'archives' => mpfr['platforms'].transform_values do |build|
        build['archive']['sha256']
      end
    )
  end

  it 'locks the newest release within each series' do
    lock(publish('tree-sitter', '0.25.9'), publish('tree-sitter', '0.27.3'))
    publish('tree-sitter', '0.25.10')
    stub_tags(
      'tree-sitter-0.25.10-r1', 'tree-sitter-0.25.9-r1',
      'tree-sitter-0.27.3-r1', 'tree-sitter-0.28.0-r1', 'tree-sitter-0.250-r1'
    )

    expect(updater.update).to eq(
      ['tree-sitter@0.25: tree-sitter-0.25.9-r1 -> tree-sitter-0.25.10-r1']
    )
    expect(locked_tags).to eq(
      'tree-sitter@0.25' => 'tree-sitter-0.25.10-r1',
      'tree-sitter@0.27' => 'tree-sitter-0.27.3-r1'
    )
  end

  it 'adds a release of each series, and replaces only its own series' do
    lock(publish('zlib', '1.4'))
    %w[0.25.10 0.27.3 0.27.4].each { |v| publish('tree-sitter', v) }

    updater.update(%w[tree-sitter-0.27.3-r1 tree-sitter-0.25.10-r1])
    updater.update(%w[tree-sitter-0.27.4-r1])

    expect(locked_tags).to eq(
      'tree-sitter@0.25' => 'tree-sitter-0.25.10-r1',
      'tree-sitter@0.27' => 'tree-sitter-0.27.4-r1',
      'zlib' => 'zlib-1.4-r1'
    )
  end

  {
    %w[tree-sitter-0.28.0-r1] =>
      'tree-sitter-0.28.0-r1 is not in a supported series of tree-sitter: ' \
      '0.25, 0.27',
    %w[tree-sitter-0.27.3-r1 tree-sitter-0.27.4-r1] =>
      'Only one release of tree-sitter@0.27 can be locked, not ' \
      'tree-sitter-0.27.3-r1 and tree-sitter-0.27.4-r1',
    %w[zlib-1.4-r1 zlib-1.4-r2] =>
      'Only one release of zlib can be locked, not zlib-1.4-r1 and zlib-1.4-r2'
  }.each do |tags, message|
    it "rejects the tags #{tags.join(' and ')}" do
      expect { updater.update(tags) }
        .to raise_error(BuildDeps::Error, message)
      expect(File.exist?(lockfile)).to be(false)
    end
  end

  it 'writes nothing if the packages do not fit on one platform' do
    lock(publish('zlib', '1.4'))
    before = File.read(lockfile)
    user = publish('user', '1.0')
    user['platforms'].delete('macos-x86_64')
    write_manifest(user)

    expect { updater.update(['user-1.0-r1']) }.to raise_error(
      BuildDeps::Error, /macos-x86_64: user-1.0-r1: has no archive/
    )
    expect(File.read(lockfile)).to eq(before)
  end

  it 'rejects another manifest for a release that is locked' do
    zlib = publish('zlib', '1.4')
    lock(zlib)
    write_manifest(zlib.merge('licenses' => []))

    expect { updater.update(['zlib-1.4-r1']) }.to raise_error(
      BuildDeps::Error, 'The manifest of zlib-1.4-r1 is not the locked one'
    )
  end

  it 'rejects a tag that is not a release' do
    expect { updater.update(['zlib']) }.to raise_error(
      BuildDeps::Error, 'Not a release tag: zlib'
    )
  end
end
