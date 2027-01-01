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
      publish_library('zlib', 'libz.1.dylib', symbols: %w[_inflate]),
      publish_library('gmp', 'libgmp.10.dylib', compatibility: '16.0.0'),
      publish_library(
        'libgccjit', 'libgccjit.0.dylib',
        links: ['@rpath/libz.1.dylib', ['@rpath/libgmp.10.dylib', '16.0.0']],
        support: %w[lib/gccjit/libgcc.a lib/gccjit/libemutls_w.a]
      )
    )
    build_deps.tap do |deps|
      deps.install
      File.symlink('libz.1.dylib', File.join(deps.prefix, 'lib/libz.dylib'))
    end
  end

  before { Output.log_level = :error }
  after { Output.log_level = :info }

  def publish_library(name, file, links: [], support: [], **library)
    content = macho(
      id: "@rpath/#{file}", links: links, rpaths: ['@loader_path']
    )
    publish(
      name, '1.0',
      libraries: [{ file: file, **library }],
      support: support, files: { "lib/#{file}" => content }
    )
  end

  # Nix installs files without write permission.
  def nix_library(path, id: path, **options)
    file = File.join(store, path)
    write_macho(file, mode: 0o444, id: File.join(store, id), **options)
  end

  def embed(links, extra_libs: [], rpaths: [build_rpath, build_rpath],
            **options)
    write_macho(emacs, links: links, rpaths: rpaths)
    described_class.new(app, deps, store, extra_libs, **options).embed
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

  it 'uses our library for consumers of a copy from Nix' do
    nix_library('zlib/lib/libz.1.3.1.dylib', id: 'zlib/lib/libz.dylib')
    zlib = File.join(store, 'zlib/lib/libz.dylib')
    File.symlink('libz.1.3.1.dylib', zlib)
    png = nix_library('png/lib/libpng16.dylib', links: [zlib])

    embed([png, '@rpath/libz.1.dylib'])

    expect(embedded).to eq(%w[libpng16.dylib libz.1.dylib])
    expect(links_of('libpng16.dylib')).to eq(['@rpath/libz.1.dylib'])
    expect(MachO.open(File.join(frameworks, 'libz.1.dylib')).dylib_id)
      .to eq('@rpath/libz.1.dylib')
    expect(File.read(File.join(frameworks, 'libz.1.dylib')))
      .to eq(File.read(File.join(deps.prefix, 'lib/libz.1.dylib')))
  end

  it 'embeds two libraries with one file name for their own consumers' do
    old = nix_library('iconv-1.17/lib/libiconv.2.dylib')
    new = nix_library('iconv-109/lib/libiconv.2.dylib')
    idn = nix_library('idn/lib/libidn2.dylib', links: [old])
    xml = nix_library('xml/lib/libxml2.dylib', links: [new])
    # One file through two links is one library.
    link = File.join(store, 'linked')
    File.symlink(File.dirname(new), link)
    glib = nix_library(
      'glib/lib/libglib.dylib', links: [File.join(link, 'libiconv.2.dylib')]
    )

    embed([idn, xml, glib])

    expect(embedded).to eq(
      %w[libglib.dylib libiconv.2-2.dylib libiconv.2.dylib libidn2.dylib
         libxml2.dylib]
    )
    expect(links_of('libidn2.dylib')).to eq(['@rpath/libiconv.2.dylib'])
    expect(links_of('libxml2.dylib')).to eq(['@rpath/libiconv.2-2.dylib'])
    expect(links_of('libglib.dylib')).to eq(['@rpath/libiconv.2-2.dylib'])
    expect(MachO.open(File.join(frameworks, 'libiconv.2-2.dylib')).dylib_id)
      .to eq('@rpath/libiconv.2-2.dylib')
  end

  it 'embeds extra libraries once, also if something links them' do
    expat = nix_library('expat/lib/libexpat.1.11.dylib')
    link = File.join(store, 'expat/lib/libexpat.1.dylib')
    File.symlink(expat, link)

    embed([expat], extra_libs: [link])

    expect(embedded).to eq(['libexpat.1.11.dylib'])
  end

  it 'stops if another library has the file name of ours' do
    other = nix_library('ng/lib/libz.1.dylib', id: 'ng/lib/libz-ng.dylib')
    own = File.join(build_rpath, 'libz.1.dylib')

    expect { embed(['@rpath/libz.1.dylib', other]) }.to raise_error(
      Error, "#{own} and #{other} have the same file name"
    )
    expect { embed([other, '@rpath/libz.1.dylib']) }.to raise_error(
      Error, "#{other} and #{own} have the same file name"
    )
  end

  it 'stops for a library from elsewhere' do
    foreign = write_macho(File.join(tmp_dir, 'local/lib/libfoo.dylib'))

    expect { embed([foreign]) }.to raise_error(
      Error, /\A#{emacs} is linked to #{foreign}, which is not from /
    )
  end

  it 'stops for a library that does not exist' do
    missing = File.join(store, 'foo/lib/libfoo.dylib')

    expect { embed([missing]) }.to raise_error(
      Error, "#{emacs} is linked to #{missing}, which does not exist"
    )
  end

  it 'stops if our library is too old for a consumer' do
    gmp = nix_library('gmp/lib/libgmp.10.dylib')
    tls = nix_library('tls/lib/libgnutls.dylib', links: [[gmp, '17.1.2']])

    expect { embed([tls]) }.to raise_error(
      Error,
      "#{tls} needs the compatibility version 17.1.2 of #{gmp}, but " \
      "#{build_rpath}/libgmp.10.dylib has 16.0.0"
    )
  end

  it 'stops if our library lacks symbols that a consumer needs' do
    zlib = nix_library('zlib/lib/libz.1.dylib')
    system = '/usr/lib/libSystem.B.dylib'
    png = nix_library(
      'png/lib/libpng16.dylib',
      links: [system, zlib],
      imports: { 1 => %w[_malloc], 2 => %w[_inflate _new_a _new_b] }
    )

    expect { embed([png]) }.to raise_error(
      Error,
      "#{png} needs symbols of #{zlib} that #{build_rpath}/libz.1.dylib " \
      'does not have: _new_a, _new_b'
    )
  end

  it 'checks only the symbols of libraries that it replaces' do
    other = nix_library('other/lib/libother.dylib')
    zlib = nix_library('zlib/lib/libz.1.dylib')
    png = nix_library(
      'png/lib/libpng16.dylib',
      links: [other, zlib], imports: { 1 => %w[_other], 2 => %w[_inflate] }
    )

    embed([png])

    expect(embedded).to eq(%w[libother.dylib libpng16.dylib libz.1.dylib])
  end

  it 'embeds another ABI version of our library beside ours' do
    old = nix_library('zlib/lib/libz.0.dylib')
    rsvg = nix_library('rsvg/lib/librsvg.dylib', links: [old])

    embed([rsvg, '@rpath/libz.1.dylib'])

    expect(embedded).to eq(%w[librsvg.dylib libz.0.dylib libz.1.dylib])
    expect(links_of('librsvg.dylib')).to eq(['@rpath/libz.0.dylib'])
  end

  it 'removes other rpaths from Emacs' do
    own = '@executable_path/../Frameworks'
    rpaths = [build_rpath, '/other', own, '/other']
    embed(['@rpath/libz.1.dylib'], rpaths: rpaths)

    expect(MachO.open(emacs).rpaths).to eq([own])
  end

  it 'embeds the libraries of every program' do
    png = nix_library('png/lib/libpng16.dylib')
    client = write_helper(
      'bin/emacsclient', links: ['@rpath/libgmp.10.dylib'],
                         rpaths: [build_rpath, '/other', build_rpath]
    )
    hexl = write_helper(
      'libexec/emacs/hexl', links: [png, '/usr/lib/libSystem.B.dylib']
    )
    # This rpath is relative to the directory of the program.
    etags = write_helper(
      'bin/etags',
      links: ['@rpath/libpng16.dylib'],
      rpaths: ["@executable_path/#{'../' * 4}nix/store/png/lib"]
    )
    script = File.join(app, 'Contents/MacOS/bin/emacs')
    File.write(script, '#!/bin/sh')

    embed([])

    expect(embedded).to eq(%w[libgmp.10.dylib libpng16.dylib])
    {
      client => ['@executable_path/../../Frameworks', '@rpath/libgmp.10.dylib'],
      hexl => ['@executable_path/../../../Frameworks',
               '@rpath/libpng16.dylib', '/usr/lib/libSystem.B.dylib'],
      etags => ['@executable_path/../../Frameworks', '@rpath/libpng16.dylib']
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
