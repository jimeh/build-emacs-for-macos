# frozen_string_literal: true

# Reads from the symbol table of a Mach-O file what it needs from each library.
# The macho gem does not parse symbol tables.
module MachOImports
  ENTRY = 'L<CCS<Q<' # struct nlist_64: n_strx, n_type, n_sect, n_desc, n_value
  ENTRY_SIZE = 16

  # Bits of n_type.
  STAB = 0xe0
  TYPE = 0x0e
  EXTERNAL = 0x01

  # Returns the names of the undefined symbols, by library ordinal. This is the
  # position, from 1, of the library in the dylib load commands of the file.
  # Weak imports are included. Takes a 64-bit MachO::MachOFile.
  def self.read(file)
    data = file.serialize
    table = file.command(:LC_SYMTAB).first
    imports = Hash.new { |hash, ordinal| hash[ordinal] = [] }

    table.nsyms.times do |index|
      name, type, _section, description, = data.unpack(
        "@#{table.symoff + (index * ENTRY_SIZE)}#{ENTRY}"
      )
      next unless (type & (STAB | TYPE | EXTERNAL)) == EXTERNAL

      imports[description >> 8] << data.unpack1("@#{table.stroff + name}Z*")
    end
    imports
  end
end
