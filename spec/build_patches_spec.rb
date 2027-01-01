# frozen_string_literal: true

require 'time'
require 'tmpdir'

require_relative 'spec_helper'

unless defined?(Build)
  load File.expand_path('../build-emacs-for-macos', __dir__)
end

RSpec.describe 'Emacs patch selection' do
  describe 'effective version detection' do
    it 'detects the version from the extracted source during builds' do
      Dir.mktmpdir('emacs-source') do |source_dir|
        File.write(
          File.join(source_dir, 'configure.ac'),
          "AC_INIT([GNU Emacs], [29.4], [bug-gnu-emacs@gnu.org], [],\n"
        )
        build = build_for(
          'emacs-32',
          version: nil,
          use_nix: true,
          source_dir: source_dir,
          alpha_background: true
        )
        allow(build).to receive(:github_api_get) do
          raise 'GitHub API should not be used when source is available'
        end

        expect(build.send(:effective_version)).to eq(29)
        expect(build.send(:tree_sitter_series)).to eq('0.25')
        patches = patch_basenames(build)
        expect(patches).not_to include('fix-macos-tahoe-scrolling.patch')
        expect(patches).not_to include('fix-ns-scroll-crash.patch')
        expect(patches).to include('ns-alpha-background.patch')
        expect(patch_sources(build)).to include(
          File.expand_path(
            '../patches/emacs-29/ns-alpha-background.patch', __dir__
          )
        )
      end
    end

    {
      'a known release ref' => ['emacs-30.2', {}],
      'a positional raw SHA' => ['deadbeef', {}],
      'a --git-sha override on master' => ['master', { git_sha: 'deadbeef' }]
    }.each do |description, (ref, options)|
      it "fetches the source version for #{description} without local source" do
        build = build_for(ref, version: nil, use_nix: true, **options)
        configure_ac = [
          "AC_INIT([GNU Emacs], [31.0.50], [bug-gnu-emacs@gnu.org], [],\n"
        ].pack('m0')
        allow(build).to receive(:github_api_get)
          .with(
            '/repos/emacs-mirror/emacs/contents/configure.ac?ref=test-sha'
          )
          .and_return({ content: configure_ac }.to_json)

        expect(build.send(:effective_version)).to eq(31)
        expect(build.send(:tree_sitter_series)).to eq('0.27')
        patches = patch_basenames(build)
        expect(patches).not_to include('fix-macos-tahoe-scrolling.patch')
        expect(patches).to include('fix-ns-scroll-crash.patch')
      end
    end

    it 'detects the version from the unquoted AC_INIT of Emacs 28 and older' do
      Dir.mktmpdir('emacs-source') do |source_dir|
        File.write(
          File.join(source_dir, 'configure.ac'),
          'AC_INIT(GNU Emacs, 28.2, bug-gnu-emacs@gnu.org, , ' \
          "https://www.gnu.org/software/emacs/)\n"
        )
        build = build_for('deadbeef', version: nil, source_dir: source_dir)

        expect(build.send(:effective_version)).to eq(28)
      end
    end

    [
      'AC_INIT([Not Emacs], [1.0])',
      'AC_INIT([GNU Emacs, 28th Edition], [1.0])',
      'AC_INIT(emacs, 24.5)'
    ].each do |line|
      it "does not detect a version from #{line}" do
        build = build_for('deadbeef', version: nil)
        allow(build).to receive(:github_api_get).and_return(
          { content: [line].pack('m0') }.to_json
        )

        expect { build.send(:effective_version) }.to raise_error(
          Error,
          'Failed to detect Emacs version from: test-sha'
        )
      end
    end
  end

  describe 'default emacs-plus patches' do
    {
      'emacs-29.4' => %w[
        fix-window-role.patch
        system-appearance.patch
        round-undecorated-frame.patch
      ],
      'emacs-30.2' => %w[
        fix-window-role.patch
        system-appearance.patch
        round-undecorated-frame.patch
        fix-ns-x-colors.patch
        fix-macos-tahoe-scrolling.patch
      ],
      'emacs-31' => %w[
        system-appearance.patch
        round-undecorated-frame.patch
        fix-ns-x-colors.patch
        fix-ns-scroll-crash.patch
      ],
      'emacs-32' => %w[
        system-appearance.patch
        round-undecorated-frame.patch
        fix-ns-x-colors.patch
        fix-ns-scroll-crash.patch
      ]
    }.each do |ref, expected|
      it "selects the exact default patch set for #{ref}" do
        expect(patch_basenames(build_for(ref))).to eq(expected)
      end
    end

    it 'limits the macOS Tahoe scrolling patch to Emacs 30' do
      versions = (29..32).select do |version|
        patch_basenames(build_for("emacs-#{version}"))
          .include?('fix-macos-tahoe-scrolling.patch')
      end

      expect(versions).to eq([30])
    end

    it 'does not apply Tree-sitter compatibility source patches' do
      sources = (29..32).flat_map do |version|
        patch_sources(build_for("emacs-#{version}"))
      end

      expect(sources).not_to include(a_string_matching(/treesit/i))
    end
  end

  describe 'version-bounded optional patches' do
    it 'limits no-frame-refocus to Emacs 27 through 29' do
      selected_versions = (27..32).select do |version|
        patches = patch_basenames(
          build_for("emacs-#{version}", no_frame_refocus: true)
        )
        patches.include?('no-frame-refocus-cocoa.patch')
      end

      expect(selected_versions).to eq([27, 28, 29])
    end

    it 'retains fix-window-role for Emacs 31 commits before 2025-07-31' do
      build = build_for('emacs-31', date: Time.parse('2025-07-30 23:59:59Z'))

      expect(patch_basenames(build)).to include('fix-window-role.patch')
    end

    it 'omits fix-window-role from Emacs 31 on and after 2025-07-31' do
      build = build_for('emacs-31', date: Time.parse('2025-07-31 00:00:00Z'))

      expect(patch_basenames(build)).not_to include('fix-window-role.patch')
    end

    it 'retains a pinned fix-ns-scroll-crash for Emacs 32 before its merge' do
      build = build_for('master', date: Time.parse('2026-09-19 09:16:14Z'))

      expect(patch_sources(build)).to include(
        'https://github.com/d12frosted/homebrew-emacs-plus/raw/' \
        'cbd898a93367c7d0be28af99457fb9a0dde51833/' \
        'patches/emacs-32/fix-ns-scroll-crash.patch'
      )
    end

    it 'omits fix-ns-scroll-crash from Emacs 32 after its merge' do
      build = build_for('master', date: Time.parse('2026-09-19 09:16:15Z'))

      expect(patch_basenames(build)).not_to include('fix-ns-scroll-crash.patch')
    end

    it 'uses a pinned round-undecorated-frame for Emacs 32 before the ' \
       'frame parameter enum' do
      build = build_for('master', date: Time.parse('2026-10-10 08:11:22Z'))
      sources = patch_sources(build).grep(/round-undecorated-frame/)

      expect(sources).to eq(
        [
          'https://github.com/d12frosted/homebrew-emacs-plus/raw/' \
          'bc36c16fcf0def0dcc2d7a344283ade79e6dfffb/' \
          'patches/emacs-32/round-undecorated-frame.patch'
        ]
      )
    end

    it 'uses the current round-undecorated-frame for Emacs 32 with the ' \
       'frame parameter enum' do
      build = build_for('master', date: Time.parse('2026-10-10 08:11:23Z'))
      sources = patch_sources(build).grep(/round-undecorated-frame/)

      expect(sources).to eq(
        [
          'https://github.com/d12frosted/homebrew-emacs-plus/raw/master/' \
          'patches/emacs-32/round-undecorated-frame.patch'
        ]
      )
    end

    it 'keeps alpha-background disabled by default' do
      expect(patch_sources(build_for('master')))
        .not_to include(a_string_matching(/alpha/))
    end

    it 'limits alpha-background support to Emacs 29 through 32' do
      selected_versions = (28..33).select do |version|
        patch_sources(build_for("emacs-#{version}", alpha_background: true))
          .any? { |url| url.include?('alpha') }
      end

      expect(selected_versions).to eq([29, 30, 31, 32])
    end

    it 'uses a version-specific vendored alpha-background patch' do
      {
        'emacs-29.4' => 29,
        'emacs-30' => 30,
        'emacs-31' => 31,
        'master' => 32
      }.each do |ref, version|
        sources = patch_sources(
          build_for(ref, alpha_background: true)
        )
        expected_path = File.expand_path(
          "../patches/emacs-#{version}/ns-alpha-background.patch", __dir__
        )

        expect(File).to exist(expected_path)
        expect(sources).to include(expected_path)
      end
    end
  end

  def build_for(
    ref,
    date: Time.parse('2025-08-01'),
    source_dir: nil,
    version: ref[/emacs-(\d+)/, 1]&.to_i || (32 if ref == 'master'),
    **options
  )
    Build.allocate.tap do |build|
      build.instance_variable_set(:@ref, ref)
      build.instance_variable_set(:@source_dir, source_dir) if source_dir
      build.instance_variable_set(:@effective_version, version) if version
      build.instance_variable_set(
        :@options,
        {
          alpha_background: false,
          no_frame_refocus: false,
          no_titlebar: false,
          patches: [],
          xwidgets: false
        }.merge(options)
      )
      build.instance_variable_set(:@meta, { sha: 'test-sha', date: date })
    end
  end

  def patch_basenames(build)
    patch_sources(build).map { |source| File.basename(URI.parse(source).path) }
  end

  def patch_sources(build)
    build.send(:build_patches).map do |patch|
      patch[:url] || patch[:file]
    end.compact
  end
end
