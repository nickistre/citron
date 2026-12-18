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
end
