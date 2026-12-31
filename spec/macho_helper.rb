# frozen_string_literal: true

require 'fileutils'
require 'json'

# Replaces MachO.open, so that the specs do not need real Mach-O files. The
# content of a fake file is JSON, so that copies of it work too.
module MachOHelper
  Command = Struct.new(:name, :compatibility_version)

  class FakeFile
    def initialize(path)
      @path = path
      @data = JSON.parse(File.read(path))
    rescue JSON::ParserError
      raise MachO::MagicError, 0
    end

    def executable?
      @data['type'] == 'execute'
    end

    def dylib_id
      @data['id']
    end

    def change_dylib_id(id)
      @data['id'] = id
    end

    def rpaths
      @data['rpaths'].dup
    end

    def add_rpath(rpath)
      raise MachO::RpathExistsError, rpath if rpaths.include?(rpath)

      @data['rpaths'] << rpath
    end

    def delete_rpath(rpath, uniq: false)
      raise MachO::RpathUnknownError, rpath unless rpaths.include?(rpath)
      return @data['rpaths'].delete(rpath) if uniq

      @data['rpaths'].delete_at(rpaths.index(rpath))
    end

    def dylib_load_commands
      @data['links'].map do |name, version|
        major, minor, patch = version.split('.').map(&:to_i)
        Command.new(name, (major << 16) + (minor << 8) + patch)
      end
    end

    def imports
      @data['imports'].transform_keys(&:to_i)
    end

    def linked_dylibs
      @data['links'].map(&:first)
    end

    def change_install_name(old, new)
      link = @data['links'].find { |name, _version| name == old }
      raise MachO::DylibUnknownError, old if link.nil?

      link[0] = new
    end

    def write!
      File.write(@path, JSON.generate(@data))
    end
  end

  def self.included(base)
    base.before do
      allow(MachO).to receive(:open) { |path| FakeFile.new(path) }
      allow(MachOImports).to receive(:read, &:imports)
    end
  end

  # Links are install names, or pairs with the required compatibility version.
  # Imports are lists of symbols, by the position of the library in links.
  def macho(id: nil, links: [], rpaths: [], imports: {},
            type: id ? 'dylib' : 'execute')
    links = links.map { |link| link.is_a?(Array) ? link : [link, '1.0.0'] }
    JSON.generate(
      'type' => type, 'id' => id, 'links' => links, 'rpaths' => rpaths,
      'imports' => imports
    )
  end

  def write_macho(path, mode: 0o755, **options)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, macho(**options))
    File.chmod(mode, path)
    path
  end
end
