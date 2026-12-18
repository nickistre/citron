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

  def test_unreadable_disk_entry_falls_back_to_prefill
    fresh_dir do
      c = cache(:ram, sessions: 1)
      warm(c, 'a', [1,2,3,4])
      warm(c, 'b', [5,6,7])                      # sessions: 1 writes a straight to disk (Task 8)
      path = c.instance_variable_get(:@disk).entries.first.path
      File.truncate(path, File.size(path) - 1)
      assert_equal 0, warm(c, 'a', [1,2,3,4,5])
      refute File.exist?(path)
    ensure
      c&.close
    end
  end

  def test_session_over_the_budget_goes_straight_to_disk
    ids = Array.new(200_000) { |i| i } # 1.6 MB of stub KV against a 1 MiB budget
    STORAGES.each do |storage|
      fresh_dir do
        c = cache(storage, ram_mib: 1)
        warm(c, 'a', ids); warm(c, 'b', [1,2,3])
        assert_empty c.instance_variable_get(:@parked)
        assert_equal ['a'], disk_keys(c)
        assert_equal ids.size-1, warm(c, 'a', ids + [7])
      ensure
        c&.close
      end
      fresh_dir do # without a disk tier: dropped, as before
        c = cache(storage, ram_mib: 1, disk: nil)
        warm(c, 'a', ids); warm(c, 'b', [1,2,3])
        assert_equal 0, warm(c, 'a', ids + [7])
      ensure
        c&.close
      end
    end
  end

  # 20000 tokens checkpoint at 8192, 16384 and 19999 (the tip). With 300 kB
  # states and a 1 MiB budget, parking keeps only the checkpoint at 16384.
  def test_min_checkpoints_writes_instead_of_trimming
    ids = Array.new(20_000) { |i| i }
    edit = ids.dup
    edit[10_000] = 10**9
    [[1, 0], [2, 8192], [-1, 8192], [0, 0]].each do |min, expected|
      STORAGES.each do |storage|
        fresh_dir do
          c = cache(storage, ram_mib: 1, min_checkpoints: min, target: Target.new(state_bytes: 300_000))
          warm(c, 'a', ids); warm(c, 'b', [1,2,3])
          assert_equal expected, warm(c, 'a', edit), "min #{min} #{storage}"
        ensure
          c&.close
        end
      end
    end
  end

  def test_sessions_survive_a_restart
    STORAGES.each do |storage|
      fresh_dir do
        c = cache(storage)
        warm(c, 'a', [1,2,3,4]); warm(c, 'b', [5,6,7,8])
        c.close
        assert_equal %w[a b], disk.entries.map(&:key) # least recently used first
        c = cache(storage)
        assert_equal 3, warm(c, 'b', [5,6,7,8,9])
        assert_equal 3, warm(c, 'a', [1,2,3,4,9])
      ensure
        c&.close
      end
    end
  end

  def test_image_sessions_stay_off_disk
    fresh_dir do
      c = cache(:file, sessions: 2)
      warm(c, 'img', [1,-3,-4,2]); warm(c, 'b', [5,6,7]); warm(c, 'c', [8,9,10])
      assert_empty disk_keys(c)
      c.close
      assert_equal %w[b c], disk.entries.map(&:key)
    ensure
      c&.close
    end
  end
end
