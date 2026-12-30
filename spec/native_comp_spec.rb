# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'

require_relative 'spec_helper'

unless defined?(Build)
  load File.expand_path('../build-emacs-for-macos', __dir__)
end

RSpec.describe 'Native compilation support' do
  around do |example|
    original_level = Output.log_level
    Output.log_level = 'error'
    begin
      Dir.mktmpdir('native-comp-test') do |dir|
        @tmpdir = dir
        example.run
      end
    ensure
      Output.log_level = original_level
    end
  end

  describe 'native-comp-driver-options default' do
    let(:build) { Build.allocate }

    {
      'Emacs 28 and 29' => [
        <<~ELISP,
          (defcustom native-comp-driver-options (when (eq system-type 'darwin)
                                                  '("-Wl,-w"))
        ELISP
        <<~ELISP
          (defcustom native-comp-driver-options (when (eq system-type 'darwin)
                                                  '("-Wl,-w" "-mmacosx-version-min=11.0"))
        ELISP
      ],
      'Emacs 30 and later' => [
        <<~ELISP,
          (defcustom native-comp-driver-options
            (cond ((eq system-type 'darwin) '("-Wl,-w"))
                  ((eq system-type 'cygwin) '("-Wl,-dynamicbase")))
        ELISP
        <<~ELISP
          (defcustom native-comp-driver-options
            (cond ((eq system-type 'darwin) '("-Wl,-w" "-mmacosx-version-min=11.0"))
                  ((eq system-type 'cygwin) '("-Wl,-dynamicbase")))
        ELISP
      ]
    }.each do |versions, (before, after)|
      it "passes the deployment target for #{versions}" do
        stub_sdk_version('11.0')
        write_comp_el(before)

        apply_patch

        expect(File.read(comp_el)).to eq(after)
      end
    end

    {
      '26.0' => '26.0',
      '14' => '14.0',
      '11.3' => '11.3',
      '26.2.1' => '26.2'
    }.each do |sdk_version, expected|
      it "passes #{expected} when targeting macOS #{sdk_version}" do
        stub_sdk_version(sdk_version)
        write_comp_el(%q{'("-Wl,-w")})

        apply_patch

        expect(File.read(comp_el)).to eq(
          %{'("-Wl,-w" "-mmacosx-version-min=#{expected}")}
        )
      end
    end

    it 'fails when the upstream default is not recognized' do
      stub_sdk_version('11.0')
      write_comp_el('(defcustom native-comp-driver-options nil')

      expect { apply_patch }.to raise_error(
        Error, 'Replacement failed in lisp/emacs-lisp/comp.el'
      )
    end

    it 'skips source trees without comp.el' do
      expect { apply_patch }.not_to raise_error
    end

    def comp_el
      File.join(@tmpdir, 'lisp', 'emacs-lisp', 'comp.el')
    end

    def write_comp_el(content)
      FileUtils.mkdir_p(File.dirname(comp_el))
      File.write(comp_el, content)
    end

    def apply_patch
      build.send(:apply_native_comp_driver_options_patch, @tmpdir)
    end

    def stub_sdk_version(version)
      sdk_version = SDKVersion.allocate
      allow(sdk_version).to receive(:load_version).and_return(version)
      sdk_version.send(:initialize)
      allow(OS).to receive(:sdk_version).and_return(sdk_version)
    end
  end

  describe GccLibEmbedder do
    it 'leaves Mach-O backup files out of the application bundle' do
      lib_dir = File.join(@tmpdir, 'libgccjit', 'lib')
      darwin_lib_dir = File.join(lib_dir, 'gcc', 'arm64-apple-darwin', '14.3.0')
      app = File.join(@tmpdir, 'Emacs.app')
      FileUtils.mkdir_p([darwin_lib_dir, app])
      %w[libgccjit.0.dylib libgccjit.0.dylib.bak].each do |name|
        File.write(File.join(lib_dir, name), 'not a Mach-O file')
      end
      File.write(File.join(darwin_lib_dir, 'libgcc.a'), '')

      gcc_info = GccInfo.new(use_nix: true)
      allow(gcc_info).to receive(:root_dir).and_return(File.dirname(lib_dir))

      described_class.new(app, gcc_info).embed

      embedded = Dir.glob('**/*', base: File.join(app, 'Contents/Frameworks'))
      expect(embedded).to include(
        'gcc/lib/libgccjit.0.dylib', 'gcc/lib/apple-darwin/libgcc.a'
      )
      expect(embedded.grep(/\.bak$/)).to be_empty
    end
  end
end
