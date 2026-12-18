require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require_relative '../lib/citron/prompt_cache'

class PromptDiskTest < Minitest::Test
  # Rows stand in for KV (packed like a file); the snapshot encodes the
  # position and contents, so a wrong KV or a wrong checkpoint raises.
  class Target
    attr_reader :tokens, :state_bytes
    def initialize(state_bytes: 16)
      @tokens, @rows, @state_bytes = [], [], state_bytes
    end
    def position = @tokens.size
    def kv_bytes(n) = n*8
    def layout_signature = 'stub'
    def snapshot = [[[position, @tokens.sum].pack('Q<q<')], [@tokens.last || 0]]

    def prefill(ids)
      pos = position
      @rows[pos,ids.size] = ids
      @tokens.concat(ids)
      yield pos, ids.size
    end

    def rewind(n, saved)
      @tokens.slice!(n..)
      raise 'wrong KV' unless @tokens == @rows.first(n)
      raise 'wrong checkpoint' unless n.zero? || saved == snapshot
    end

    def transfer_kv(n, kv, stored = nil, offset: 0)
      if kv.is_a?(File)
        stored ? @rows = kv.pread(kv_bytes(n), offset).unpack('q<*') : kv.pwrite(@rows.first(n).pack('q<*'), offset)
      else
        stored ? @rows = kv.first.unpack('q<*').first(n) : kv << @rows.first(n).pack('q<*')
      end
    end
  end

  STORAGES = %i[ram file]

  def fresh_dir
    @dir = Dir.mktmpdir('citron-prompt-disk')
    yield
  ensure
    FileUtils.remove_entry(@dir)
  end

  def disk(**options) = Citron::DiskCache.new(@dir, stem: 'M', file_key: 'stub', limit_mib: -1, **options)

  def cache(storage, sessions: 4, ram_mib: 8192, min_checkpoints: 1, disk: self.disk, target: Target.new)
    c = Citron::PromptCache.new(nil, nil, 1 << 20, sessions:, ram_mib:, storage:, disk:, min_checkpoints:)
    c.instance_variable_set(:@target, target)
    c.define_singleton_method(:bind) { |*| } # keep the stub target
    c
  end

  def warm(c, key, ids)
    c.generate(ids, 0, sampling: Citron::Sampling.new, seed: 1, reuse: true, key: key)
    c.cached_tokens
  end

  def disk_keys(c) = c.instance_variable_get(:@disk).entries.map(&:key)

  def test_evicted_session_is_written_to_disk
    STORAGES.each do |storage|
      fresh_dir do
        c = cache(storage, sessions: 2)
        warm(c, 'a', [1,2,3,4])
        warm(c, 'b', [5,6,7,8])   # a parked
        _, err = capture_io { warm(c, 'c', [9,10,11,12]) } # b parked, a evicted
        assert_equal ['a'], disk_keys(c), storage
        assert_match(/moved 3 tokens/, err)
      ensure
        c&.close
      end
    end
  end

  def test_evicted_session_is_restored_from_disk
    STORAGES.each do |storage|
      fresh_dir do
        c = cache(storage, sessions: 2)
        warm(c, 'a', [1,2,3,4]); warm(c, 'b', [5,6,7,8]); warm(c, 'c', [9,10,11,12])
        _, err = capture_io { assert_equal 3, warm(c, 'a', [1,2,3,4,13]), storage }
        assert_match(/restored 3 tokens from disk/, err)
        assert_equal ['b'], disk_keys(c) # a left the disk tier; parking c evicted b
      ensure
        c&.close
      end
    end
  end
end
