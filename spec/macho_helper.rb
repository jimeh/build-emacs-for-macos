# frozen_string_literal: true

require 'fileutils'
require 'json'

# Replaces MachO.open, so that the specs do not need real Mach-O files. The
# content of a fake file is JSON, so that copies of it work too.
module MachOHelper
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

    def linked_dylibs
      @data['links'].dup
    end

    def change_install_name(old, new)
      index = @data['links'].index(old)
      raise MachO::DylibUnknownError, old if index.nil?

      @data['links'][index] = new
    end

    def write!
      File.write(@path, JSON.generate(@data))
    end
  end

  def self.included(base)
    base.before do
      allow(MachO).to receive(:open) { |path| FakeFile.new(path) }
    end
  end

  # Links are install names.
  def macho(id: nil, links: [], rpaths: [], type: id ? 'dylib' : 'execute')
    JSON.generate(
      'type' => type, 'id' => id, 'links' => links, 'rpaths' => rpaths
    )
  end

  def write_macho(path, mode: 0o755, **options)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, macho(**options))
    File.chmod(mode, path)
    path
  end
end
