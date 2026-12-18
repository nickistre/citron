require 'digest'

module Citron
  # Persistent prompt cache tier (--cache-dir, --cache-disk). Sessions evicted
  # from the --cache-size budget, sessions too large for it, and all sessions
  # at exit are written here and restored on demand, also after a restart.
  # Names follow llama-server's "*.pcache-*" pattern, so --cache-disk-shared
  # can share one size limit with llama-server in the same directory.
  class DiskCache
    MAGIC = 'CTPC'
    VERSION = 1
    HEADER = 'a4L<L<L<Q<Q<Q<L<L<a32x16'
    HEADER_BYTES = 96
    NO_KEY = 0xffff_ffff
    NIL64 = 0xffff_ffff_ffff_ffff
    ALIGN = 4096
    # states: {position => [offset, bytes]}; position == tokens.size is the tip.
    Entry = Struct.new(:path, :key, :tokens, :states, :kv_offset, :kv_bytes, :layout, :size, :mtime)

    attr_reader :entries, :prefix

    # One line per file, then the settings the KV depends on.
    def self.file_key(files, settings)
      lines = files.compact.map do |name, path|
        st = File.stat(path)
        "#{name}=#{File.expand_path(path)}|size=#{st.size}|mtime=#{st.mtime.to_i}"
      end
      (lines << "#{settings}|format=#{VERSION}").join("\n")
    end

    def initialize(dir, stem:, file_key:, limit_mib:, shared: false)
      raise ArgumentError, "cache-dir #{dir} is not a writable directory" unless File.directory?(dir) && File.writable?(dir)
      @dir, @file_key, @shared = dir, file_key, shared
      @limit = limit_mib.negative? ? 0 : limit_mib*1024**2 # 0 = no limit
      @stem = "#{stem}.citron.pcache-"
      @prefix = "#{@stem}#{Digest::SHA256.hexdigest(file_key)[0,16]}-"
      @entries, @seq = [], 0
      index
      make_room(0)
      warn format('citron: prompt cache: disk tier at %s*, %d prompts, %.1f MiB (limit %s%s)', File.join(@dir,@prefix),
                  @entries.size, bytes/1048576.0, @limit.zero? ? 'none' : format('%.1f MiB', @limit/1048576.0),
                  @shared ? ', shared' : '')
    end

    def bytes = @entries.sum(&:size)

    # Write one session. `states` maps positions to procs returning
    # [[ranges, history], draft]; the block writes kv_bytes of KV at the io's position.
    def write(key:, tokens:, kv_bytes:, states:, layout:, estimate:, used_at: Time.now)
      supersede(key, tokens)
      return false if @limit.positive? && estimate > @limit
      make_room(estimate)
      path = File.join(@dir, "#{@prefix}#{@seq}")
      @seq += 1
      tmp = "#{path}.tmp"
      started = clock
      head_bytes = HEADER_BYTES + @file_key.bytesize + key.to_s.bytesize + tokens.size*4 + states.size*24
      kv_offset = (head_bytes + ALIGN - 1) / ALIGN * ALIGN
      table = nil
      File.open(tmp, File::WRONLY|File::CREAT|File::EXCL, 0o600) do |io|
        io.pos = kv_offset
        yield io, kv_offset
        io.flush
        raise IOError, 'short KV write' if io.size < kv_offset + kv_bytes
        pos = kv_offset + kv_bytes
        table = states.sort_by(&:first).map do |position, load|
          len = write_state(io, pos, *load.call)
          [position, pos, len].tap { pos += len }
        end
        io.pwrite(head(key, tokens, table, kv_offset, kv_bytes, layout), 0)
        io.fdatasync
      end
      File.utime(used_at, used_at, tmp)
      File.rename(tmp, path)
      entry = Entry.new(path, key, tokens.dup, table.to_h { |p,o,l| [p,[o,l]] }, kv_offset, kv_bytes, layout,
                        File.size(path), used_at)
      @entries << entry
      @entries.sort_by!(&:mtime)
      warn format('citron: prompt cache: moved %d tokens (%.1f MiB) to disk in %.2f s: %s',
                  tokens.size, entry.size/1048576.0, clock-started, path)
      true
    rescue StandardError
      File.unlink(tmp) if tmp && File.exist?(tmp)
      raise
    end

    def read_state(io, entry, position)
      off, len = entry.states.fetch(position)
      data = io.pread(len, off)
      raise IOError, 'short state read' unless data.bytesize == len
      at = 0
      take = lambda do |n|
        s = data.byteslice(at, n)
        raise IOError, 'truncated state' unless s&.bytesize == n
        at += n
        s
      end
      u32 = -> { take.(4).unpack1('L<') }
      u64 = -> { take.(8).unpack1('Q<') }
      parts = Array.new(u32.()) { take.(u64.()) }
      history = take.(u32.()*4).unpack('L<*')
      draft = if take.(1).unpack1('C') == 1
        first, next_pos = u64.(), u64.()
        [first == NIL64 ? nil : first, next_pos == NIL64 ? nil : next_pos, Array.new(u32.()) { take.(u64.()) }]
      end
      [[parts, history], draft]
    end

    # A keyed session replaces its older copies; an unkeyed one replaces the
    # unkeyed entries it extends.
    def supersede(key, tokens)
      @entries.select { |e| key ? e.key == key : (e.key.nil? && tokens.first(e.tokens.size) == e.tokens) }
              .each { |e| remove(e) }
    end

    # Open an entry and read the state at `position`, before the device changes.
    def prepare(entry, position, layout)
      io = File.open(entry.path, 'rb')
      head = read_head(io, entry.path)
      raise IOError, 'saved by another build or changed on disk' unless head && head.tokens == entry.tokens && head.layout == layout
      [io, read_state(io, head, position)]
    rescue SystemCallError, IOError => e
      io&.close
      remove(entry, e.message)
      nil
    end

    private

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def head(key, tokens, table, kv_offset, kv_bytes, layout)
      [MAGIC, VERSION, 0, table.size, tokens.size, kv_offset, kv_bytes, @file_key.bytesize,
       key ? key.bytesize : NO_KEY, layout].pack(HEADER) +
        @file_key.b + key.to_s.b + tokens.pack('l<*') + table.flatten.pack('Q<*')
    end

    def write_state(io, pos, target, draft)
      start = pos
      put = lambda do |data|
        raise IOError, 'short state write' unless io.pwrite(data, pos) == data.bytesize
        pos += data.bytesize
      end
      ranges = lambda do |list|
        put.([list.size].pack('L<'))
        list.each { |s| put.([s.bytesize].pack('Q<')); put.(s) }
      end
      parts, history = target
      ranges.(parts)
      put.([history.size].pack('L<') + history.pack('L<*'))
      if draft
        first, next_pos, data = draft
        put.([1, first || NIL64, next_pos || NIL64].pack('CQ<Q<'))
        ranges.(data)
      else
        put.([0].pack('C'))
      end
      pos - start
    end

    # Header, keys, tokens and state table; nil for anything unusable.
    def read_head(io, path)
      raw = io.read(HEADER_BYTES)
      return unless raw&.bytesize == HEADER_BYTES
      magic, version, _, n_states, n_tokens, kv_offset, kv_bytes, file_key_len, key_len, layout = raw.unpack(HEADER)
      return unless magic == MAGIC && version == VERSION && file_key_len <= 1<<20 && n_tokens < 1<<32 && n_states <= 4096
      return unless io.read(file_key_len) == @file_key
      key = key_len == NO_KEY ? nil : io.read(key_len)&.force_encoding('UTF-8')
      tokens = io.read(n_tokens*4)&.unpack('l<*')
      table = io.read(n_states*24)&.unpack('Q<*')
      return unless tokens&.size == n_tokens && table&.size == n_states*3 && !tokens.empty?
      states = table.each_slice(3).to_h { |pos,off,len| [pos,[off,len]] }
      Entry.new(path, key, tokens, states, kv_offset, kv_bytes, layout, io.size, io.mtime)
    end

    def read_file_head(path)
      File.open(path, 'rb') { |io| read_head(io, path) }
    rescue SystemCallError
      nil
    end

    def index
      Dir.children(@dir).sort.each do |name|
        next unless name.start_with?(@stem)
        path = File.join(@dir, name)
        next unless File.file?(path)
        own = name.start_with?(@prefix)
        if name.end_with?('.tmp')
          remove_path(path, 'interrupted write') if own
        elsif !own
          remove_path(path, 'other settings') unless @shared
        elsif (entry = read_file_head(path))
          @seq = [@seq, name.delete_prefix(@prefix).to_i + 1].max
          @entries << entry
        else
          remove_path(path, 'unreadable')
        end
      end
      @entries.sort_by!(&:mtime)
    end

    def remove_path(path, why)
      warn "citron: prompt cache: removing disk entry #{path} (#{why})" if why
      File.unlink(path)
    rescue Errno::ENOENT
    end

    public def remove(entry, why = nil)
      @entries.delete(entry)
      remove_path(entry.path, why)
    end

    def make_room(new_bytes)
      return if @limit.zero?
      unless @shared
        remove(@entries.first, 'making room') while !@entries.empty? && bytes + new_bytes > @limit
        return
      end
      files = Dir.children(@dir).filter_map do |name|
        next unless name.include?('.pcache-') && !name.end_with?('.tmp')
        path = File.join(@dir, name)
        st = File.stat(path)
        [st.mtime, path, st.size] if st.file?
      rescue Errno::ENOENT # removed by another server meanwhile
        nil
      end.sort
      total = files.sum { |_,_,size| size }
      files.each do |_, path, size|
        break if total + new_bytes <= @limit
        remove_path(path, 'making room on shared disk')
        @entries.reject! { |e| e.path == path }
        total -= size
      end
    end
  end
end
