# frozen_string_literal: true

require_relative 'spec_helper'
require_relative 'build_deps_helper'
require_relative 'macho_helper'

unless defined?(Build)
  load File.expand_path('../build-emacs-for-macos', __dir__)
end

RSpec.describe LibEmbedder do
  include BuildDepsHelper
  include MachOHelper

  let(:app) { File.join(tmp_dir, 'Emacs.app') }
  let(:emacs) { File.join(app, 'Contents/MacOS/Emacs') }
  let(:frameworks) { File.join(app, 'Contents/Frameworks') }
  let(:resources) { File.join(app, 'Contents/Resources') }
  let(:store) { File.join(tmp_dir, 'nix/store') }
  let(:build_rpath) { File.join(deps.prefix, 'lib') }

  let(:deps) do
    lock(
      publish_library('zlib', 'libz.1.dylib'),
      publish_library('gmp', 'libgmp.10.dylib'),
      publish_library(
        'libgccjit', 'libgccjit.0.dylib',
        links: ['@rpath/libz.1.dylib', '@rpath/libgmp.10.dylib'],
        support: %w[lib/gccjit/libgcc.a lib/gccjit/libemutls_w.a]
      )
    )
    build_deps.tap(&:install)
  end

  before { Output.log_level = :error }
  after { Output.log_level = :info }

  def publish_library(name, file, links: [], support: [])
    content = macho(
      id: "@rpath/#{file}", links: links, rpaths: ['@loader_path']
    )
    publish(
      name, '1.0',
      libraries: [{ file: file }],
      support: support, files: { "lib/#{file}" => content }
    )
  end

  # Nix installs files without write permission.
  def nix_library(path, **options)
    file = File.join(store, path)
    write_macho(file, mode: 0o444, id: file, **options)
  end

  def embed(links, rpaths: [build_rpath, build_rpath], jansson_dir: nil,
            **options)
    write_macho(emacs, links: links, rpaths: rpaths)
    described_class.new(app, deps, jansson_dir, **options).embed
  end

  def write_helper(name, **options)
    write_macho(
      File.join(app, 'Contents/MacOS', name), mode: 0o555, **options
    )
  end

  def embedded
    Dir.children(frameworks).sort
  end

  def links_of(file)
    MachO.open(File.join(frameworks, file)).linked_dylibs
  end

  it 'embeds our libraries and gives the app its own rpath' do
    embed(['@rpath/libgccjit.0.dylib', '/usr/lib/libSystem.B.dylib',
           '/System/Library/Frameworks/AppKit.framework/AppKit'])

    expect(embedded).to eq(
      %w[gccjit libgccjit.0.dylib libgmp.10.dylib libz.1.dylib]
    )
    expect(MachO.open(emacs).rpaths).to eq(['@executable_path/../Frameworks'])
    expect(MachO.open(emacs).linked_dylibs).to eq(
      ['@rpath/libgccjit.0.dylib', '/usr/lib/libSystem.B.dylib',
       '/System/Library/Frameworks/AppKit.framework/AppKit']
    )
    expect(MachO.open(File.join(frameworks, 'libz.1.dylib')).rpaths)
      .to eq(['@loader_path'])
  end

  it 'embeds Jansson from Nix or Homebrew if the source uses it' do
    jansson = nix_library(
      'jansson/lib/libjansson.4.14.0.dylib',
      links: ['/usr/lib/libSystem.B.dylib']
    )
    # The install name can be a link to the file.
    link = File.join(store, 'jansson/lib/libjansson.4.dylib')
    File.symlink(File.basename(jansson), link)

    embed([link, '@rpath/libz.1.dylib'], jansson_dir: store)

    expect(embedded).to eq(%w[libjansson.4.14.0.dylib libz.1.dylib])
    expect(MachO.open(emacs).linked_dylibs)
      .to eq(['@rpath/libjansson.4.14.0.dylib', '@rpath/libz.1.dylib'])
  end

  it 'stops for Jansson if the source does not use it' do
    jansson = nix_library('jansson/lib/libjansson.4.dylib')

    expect { embed([jansson]) }.to raise_error(
      Error, "#{emacs} is linked to #{jansson}, which is not from " \
             "#{deps.prefix}"
    )
  end

  it 'stops for any other library, also if Jansson is allowed' do
    libraries = [
      nix_library('glib/lib/libglib-2.0.0.dylib'),
      # Another copy of a library of ours.
      nix_library('zlib/lib/libz.1.dylib'),
      write_macho(File.join(tmp_dir, 'local/lib/libjansson.4.dylib'))
    ]

    libraries.each do |library|
      expect { embed([library], jansson_dir: store) }.to raise_error(
        Error, "#{emacs} is linked to #{library}, which is not from " \
               "#{deps.prefix} or Jansson from #{store}"
      )
    end
  end

  it 'stops for a library that Jansson needs' do
    iconv = nix_library('iconv/lib/libiconv.2.dylib')
    jansson = nix_library('jansson/lib/libjansson.4.dylib', links: [iconv])

    expect { embed([jansson], jansson_dir: store) }.to raise_error(
      Error, /\A#{jansson} is linked to #{iconv}, which is not from /
    )
  end

  it 'stops for two libraries with one file name' do
    first, second = %w[a b].map do |dir|
      nix_library("#{dir}/lib/libjansson.4.dylib")
    end

    expect { embed([first, second], jansson_dir: store) }.to raise_error(
      Error, "#{first} and #{second} have the same file name"
    )
  end

  it 'stops for a library that does not exist' do
    missing = File.join(build_rpath, 'libfoo.dylib')

    expect { embed([missing]) }.to raise_error(
      Error, "#{emacs} is linked to #{missing}, which does not exist"
    )
  end

  it 'removes other rpaths from Emacs' do
    own = '@executable_path/../Frameworks'
    rpaths = [build_rpath, '/other', own, '/other']
    embed(['@rpath/libz.1.dylib'], rpaths: rpaths)

    expect(MachO.open(emacs).rpaths).to eq([own])
  end

  it 'embeds the libraries of every program' do
    client = write_helper(
      'bin/emacsclient', links: ['@rpath/libgmp.10.dylib'],
                         rpaths: [build_rpath, '/other', build_rpath]
    )
    hexl = write_helper(
      'libexec/emacs/hexl', links: [File.join(build_rpath, 'libz.1.dylib'),
                                    '/usr/lib/libSystem.B.dylib']
    )
    # This rpath is relative to the directory of the program.
    relative_rpath = build_rpath.delete_prefix("#{tmp_dir}/")
    etags = write_helper(
      'bin/etags',
      links: ['@rpath/libz.1.dylib'],
      rpaths: ["@executable_path/#{'../' * 4}#{relative_rpath}"]
    )
    script = File.join(app, 'Contents/MacOS/bin/emacs')
    File.write(script, '#!/bin/sh')

    embed([])

    expect(embedded).to eq(%w[libgmp.10.dylib libz.1.dylib])
    {
      client => ['@executable_path/../../Frameworks', '@rpath/libgmp.10.dylib'],
      hexl => ['@executable_path/../../../Frameworks',
               '@rpath/libz.1.dylib', '/usr/lib/libSystem.B.dylib'],
      etags => ['@executable_path/../../Frameworks', '@rpath/libz.1.dylib']
    }.each do |program, (rpath, *links)|
      expect(MachO.open(program).rpaths).to eq([rpath])
      expect(MachO.open(program).linked_dylibs).to eq(links)
      expect(File.stat(program).mode & 0o777).to eq(0o555)
    end
    expect(File.read(script)).to eq('#!/bin/sh')
  end

  it 'relinks *.eln files only on request, and keeps their rpaths' do
    eln = write_macho(
      File.join(app, 'Contents/MacOS/lib/emacs/a.eln'),
      mode: 0o644, type: 'dylib', links: ['@rpath/libgmp.10.dylib'],
      rpaths: [build_rpath]
    )

    embed([], relink_eln_files: false)
    expect(embedded).to be_empty

    embed([], relink_eln_files: true)
    expect(embedded).to eq(['libgmp.10.dylib'])
    expect(MachO.open(eln).rpaths).to eq([build_rpath])
  end

  it 'adds the other files of the packages that are used' do
    embed(['@rpath/libgccjit.0.dylib'])

    link = File.join(frameworks, 'gccjit')
    expect(File.readlink(link)).to eq('../Resources/gccjit')
    expect(File.read(File.join(link, 'libgcc.a')))
      .to eq('lib/gccjit/libgcc.a')
    expect(Dir.children(link)).to contain_exactly(
      'libgcc.a', 'libemutls_w.a'
    )
    expect(File.read(File.join(resources, 'licenses/libgccjit/sub/COPYING')))
      .to eq('libgccjit')
  end

  it 'adds no files of packages that are not used' do
    embed(['@rpath/libz.1.dylib'])

    expect(embedded).to eq(['libz.1.dylib'])
    expect(Dir.children(resources)).to eq(['licenses'])
    expect(Dir.children(File.join(resources, 'licenses'))).to eq(['zlib'])
  end
end
