# frozen_string_literal: true

require 'macho'

require_relative 'spec_helper'
require_relative '../lib/macho_imports'

RSpec.describe MachOImports do
  # A dylib load command with the number of its type.
  def dylib(type, name)
    name = name.ljust((name.size / 8 * 8) + 8, "\0")
    [type, 24 + name.size, 24, 0, 0, 0].pack('L<6') + name
  end

  # Symbols have a name, the type and the description of their entries.
  def macho(commands, symbols)
    strings = "\0".b
    offset = 32 + commands.sum(&:size) + 24
    table = symbols.map do |name, type, description|
      strings << name << "\0"
      [strings.size - name.size - 1, type, 0, description, 0].pack('L<CCS<Q<')
    end.join
    symtab = [0x2, 24, offset, symbols.size, offset + table.size, strings.size]
    commands += [symtab.pack('L<6')]
    # The header of an arm64 library with two-level namespace.
    header = [0xfeedfacf, 0x0100000c, 0, 6, commands.size,
              commands.sum(&:size), 0x80, 0].pack('L<8')
    MachO::MachOFile.new_from_bin(header + commands.join + table + strings)
  end

  it 'reads the undefined symbols of each library' do
    file = macho(
      [
        dylib(0xd, '/libself.dylib'),
        dylib(0xc, '/usr/lib/libSystem.B.dylib'),
        dylib(0x80000018, '/libweak.dylib'),
        dylib(0x8000001f, '/libreexported.dylib'),
        dylib(0xc, '/libz.dylib')
      ],
      [
        ['_debug', 0x64, 0x0400], ['_local', 0x0e, 0], ['_exported', 0x0f, 0],
        ['_malloc', 0x01, 0x0100], ['_weak', 0x01, 0x0240],
        ['_inflate', 0x01, 0x0400], ['_deflate', 0x01, 0x0401]
      ]
    )

    expect(file.dylib_load_commands.map { |command| command.name.to_s }).to eq(
      %w[/usr/lib/libSystem.B.dylib /libweak.dylib /libreexported.dylib
         /libz.dylib]
    )
    expect(described_class.read(file)).to eq(
      1 => %w[_malloc], 2 => %w[_weak], 4 => %w[_inflate _deflate]
    )
  end
end
