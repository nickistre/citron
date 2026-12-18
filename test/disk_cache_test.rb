require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require_relative '../lib/citron/disk_cache'

class DiskCacheTest < Minitest::Test
  LAYOUT = Digest::SHA256.digest('layout')
  # [[target ranges, embedding history], [draft first, next position, draft ranges]]
  STATE = [[['abcd'.b, 'efghij'.b], [1,2,3]], [5, 9, ['kl'.b]]]
  BIG = 'K' * (400*1024)

  def setup = @dir = Dir.mktmpdir('citron-disk')
  def teardown = FileUtils.remove_entry(@dir)

  def disk(key: 'model=a', limit_mib: -1, shared: false)
    Citron::DiskCache.new(@dir, stem: 'M', file_key: key, limit_mib: limit_mib, shared: shared)
  end

  def put(d, key, tokens, kv: 'K'*16, states: {tokens.size => STATE}, used_at: Time.now)
    d.write(key: key, tokens: tokens, kv_bytes: kv.bytesize, layout: LAYOUT, used_at: used_at,
            estimate: kv.bytesize, states: states.transform_values { |s| -> { s } }) { |io,_| io.write(kv) }
  end

  def test_entry_round_trips_through_a_new_index
    d = disk
    assert put(d, 'chat', [7,8,9], states: {2 => STATE, 3 => STATE})
    e = disk.entries.fetch(0)
    assert_equal ['chat', [7,8,9], [2,3]], [e.key, e.tokens, e.states.keys.sort]
    assert_equal 0, e.kv_offset % Citron::DiskCache::ALIGN
    File.open(e.path, 'rb') do |io|
      assert_equal 'K'*16, io.pread(16, e.kv_offset)
      assert_equal STATE, d.read_state(io, e, 2)
    end
  end

  def test_nil_key_and_nil_draft_fields
    d = disk
    plain = [[['x'.b], []], nil]
    reset = [[[], [4]], [nil, nil, []]]
    put(d, nil, [1], states: {1 => plain})
    put(d, 'k', [2], states: {1 => reset})
    a, b = disk.entries
    assert_equal [nil, 'k'], [a.key, b.key]
    File.open(a.path, 'rb') { |io| assert_equal plain, d.read_state(io, a, 1) }
    File.open(b.path, 'rb') { |io| assert_equal reset, d.read_state(io, b, 1) }
  end

  def test_index_cleans_up_unusable_files
    put(disk(key: 'old'), 'k', [1])                       # other settings
    foreign = File.join(@dir, 'M.pcache-0123456789abcdef-0') # a llama-server entry
    File.write(foreign, 'llama')
    d = disk(key: 'new')
    File.write(File.join(@dir, "#{d.prefix}7.tmp"), 'partial')
    File.write(File.join(@dir, "#{d.prefix}8"), 'garbage')
    assert_empty disk(key: 'new').entries
    assert_equal ['M.pcache-0123456789abcdef-0'], Dir.children(@dir)
  end

  def test_shared_index_keeps_entries_of_other_settings
    put(disk(key: 'old'), 'k', [1])
    assert_empty disk(key: 'new', shared: true).entries
    assert_equal 1, disk(key: 'old').entries.size
  end

  def test_limit_removes_the_least_recently_used_first
    d = disk(limit_mib: 1)
    t = Time.now
    put(d, 'a', [1], kv: BIG, used_at: t-30)
    put(d, 'b', [2], kv: BIG, used_at: t-10)
    put(d, 'c', [3], kv: BIG, used_at: t-20) # written last, used before b
    assert_equal %w[c b], d.entries.map(&:key)
  end

  def test_entry_over_the_limit_is_not_written
    refute put(disk(limit_mib: 1), 'a', [1], kv: 'K'*(1100*1024))
    assert_empty Dir.children(@dir)
  end

  def test_shared_limit_counts_and_removes_llama_server_files
    foreign = File.join(@dir, 'Other.pcache-0123456789abcdef-0')
    File.write(foreign, BIG)
    File.utime(Time.now-60, Time.now-60, foreign)
    File.write("#{foreign}1.tmp", BIG) # another server's write in progress: not counted, not removed
    d = disk(limit_mib: 1, shared: true)
    put(d, 'a', [1], kv: BIG)
    put(d, 'b', [2], kv: BIG)
    refute File.exist?(foreign)
    assert File.exist?("#{foreign}1.tmp")
    assert_equal %w[a b], d.entries.map(&:key)
  end

  def test_new_entry_replaces_same_key_and_unkeyed_prefixes
    d = disk
    put(d, 'k', [1,2]); put(d, nil, [5,6])
    put(d, 'k', [1,2,3]); put(d, nil, [5,6,7]); put(d, nil, [9])
    assert_equal [['k',[1,2,3]], [nil,[5,6,7]], [nil,[9]]], d.entries.map { |e| [e.key, e.tokens] }
    assert_equal 3, Dir.children(@dir).size
  end

  def test_prepare_drops_missing_and_mismatched_entries
    d = disk
    put(d, 'a', [1]); put(d, 'b', [2])
    a, b = d.entries
    File.unlink(a.path)
    assert_nil d.prepare(a, 1, LAYOUT)
    assert_nil d.prepare(b, 1, Digest::SHA256.digest('other build'))
    assert_empty d.entries
    refute File.exist?(b.path)
  end

  def test_prepared_file_stays_readable_after_removal
    d = disk
    put(d, 'a', [1,2], states: {2 => STATE})
    e = d.entries[0]
    io, state = d.prepare(e, 2, LAYOUT)
    assert_equal STATE, state
    d.remove(e)
    assert_equal 'K'*16, io.pread(16, e.kv_offset)
  ensure
    io&.close
  end
end
