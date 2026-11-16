# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'timeout'
require_relative '../lib/subscription_store'

# V2 is deliberately NOT a migration: legacy plaintext/credentials stay offline.
class SubscriptionStoreMigrationTest < Minitest::Test
  CONFIG = "proxy-groups: []\nrules: []\n"

  def setup
    @directory = Dir.mktmpdir
    @db_path = File.join(@directory, SubscriptionStore::DATABASE)
    @lock_path = File.join(@directory, SubscriptionStore::LOCK)
    @old_session, @old_recovery, @old_token = Array.new(3) { SecureRandom.hex(32) }
    @legacy_path = File.join(@directory, 'subscriptions.json')
    @legacy = JSON.generate('version' => 1, 'owners' => { 'old' => {
      'session_hash' => Digest::SHA256.hexdigest(@old_session),
      'recovery_hash' => Digest::SHA256.hexdigest(@old_recovery) } },
      'subscriptions' => { 'old' => { 'token' => @old_token, 'config' => CONFIG } })
    File.binwrite(@legacy_path, @legacy)
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_old_json_keys_sessions_and_links_are_not_imported_or_modified
    old_lock = File.join(@directory, 'subscriptions.lock')
    File.write(old_lock, 'sqlite3-v1\n')
    store = nil
    _out, warning = capture_io { store = SubscriptionStore.new(@directory) }
    assert_includes warning, '不兼容旧 Key'
    assert_includes warning, '可能含明文'
    assert_equal 401, assert_raises(WebError) { store.list(@old_session) }.status
    assert_equal 404, assert_raises(WebError) { store.recover(@old_recovery) }.status
    assert_equal 404, assert_raises(WebError) { store.read(@old_token) }.status
    session, code = store.identity(@old_session)
    refute_equal @old_session, session
    refute_equal @old_recovery, code
    assert_empty store.list(session)
    assert_equal @legacy, File.binread(@legacy_path)
    assert_equal 'sqlite3-v1\n', File.read(old_lock)
    assert_equal SubscriptionStore::MARKER, File.read(@lock_path)
  end

  def test_old_sqlite_file_is_left_byte_for_byte_unchanged
    old_path = File.join(@directory, 'subscriptions.sqlite3')
    db = SQLite3::Database.new(old_path)
    db.execute_batch("CREATE TABLE old_data (plaintext TEXT); INSERT INTO old_data VALUES ('old-private-secret'); PRAGMA user_version = 1;")
    db.close
    original = File.binread(old_path)
    store = SubscriptionStore.new(@directory)
    session, = store.identity(nil)
    row = store.change(session, :create, nil, CONFIG)
    assert_equal CONFIG, store.read(row['token'])
    assert_equal original, File.binread(old_path)
    refute_includes File.binread(@db_path), 'old-private-secret'
    assert_equal 2, store.transaction { |connection| connection.get_first_value('PRAGMA user_version') }
  end

  def test_invalid_old_data_is_not_read_or_used_as_fallback
    File.binwrite(@legacy_path, 'invalid plaintext old backup')
    store = SubscriptionStore.new(@directory)
    session, = store.identity(nil)
    assert_empty store.list(session)
    File.unlink(@db_path)
    assert_equal 503, assert_raises(WebError) { SubscriptionStore.new(@directory) }.status
    assert_equal 503, assert_raises(WebError) { store.identity(nil) }.status
    refute File.exist?(@db_path)
    assert_equal 'invalid plaintext old backup', File.read(@legacy_path)
  end

  def test_corrupt_v2_or_marker_does_not_fall_back_to_old_data
    SubscriptionStore.new(@directory)
    File.binwrite(@db_path, 'corrupt-sensitive-v2')
    assert_equal 503, assert_raises(WebError) { SubscriptionStore.new(@directory) }.status
    assert_equal 'corrupt-sensitive-v2', File.binread(@db_path)
    File.unlink(@db_path)
    File.write(@lock_path, 'partial-marker')
    assert_equal 503, assert_raises(WebError) { SubscriptionStore.new(@directory) }.status
    refute File.exist?(@db_path)
    assert_equal @legacy, File.binread(@legacy_path)
  end

  def test_crash_before_marker_can_retry_without_a_partial_public_database
    crashing_store = Class.new(SubscriptionStore) do
      private

      def create_schema(db)
        super
        exit! 77
      end
    end
    pid = fork { crashing_store.new(@directory) }
    assert_equal 77, Process.wait2(pid).last.exitstatus
    refute File.exist?(@db_path)
    assert_equal '', File.read(@lock_path)
    session, = SubscriptionStore.new(@directory).identity(nil)
    assert_empty SubscriptionStore.new(@directory).list(session)
    assert_equal @legacy, File.binread(@legacy_path)
  end

  def test_crash_after_durable_marker_fails_closed_and_temporary_database_is_recoverable
    crashing_store = Class.new(SubscriptionStore) do
      private

      def mark_initialized(lock)
        super
        exit! 78
      end
    end
    pid = fork { crashing_store.new(@directory) }
    assert_equal 78, Process.wait2(pid).last.exitstatus
    assert_equal SubscriptionStore::MARKER, File.read(@lock_path)
    refute File.exist?(@db_path)
    assert_equal 503, assert_raises(WebError) { SubscriptionStore.new(@directory) }.status
    temporary = Dir.glob(File.join(@directory, '.subscriptions-v2-*.sqlite3')).fetch(0)
    assert_equal 0o600, File.stat(temporary).mode & 0o777
    File.rename(temporary, @db_path) # Operator recovery with the service stopped.
    store = SubscriptionStore.new(@directory)
    session, = store.identity(nil)
    assert_empty store.list(session)
  end

  def test_concurrent_first_start_initializes_only_once
    children = 4.times.map do
      fork do
        store = SubscriptionStore.new(@directory)
        session, = store.identity(nil)
        store.change(session, :create, nil, CONFIG)
        exit! 0
      end
    end
    children.each { |pid| assert Process.wait2(pid).last.success? }
    store = SubscriptionStore.new(@directory)
    store.transaction { |db| assert_equal 4, db.get_first_value('SELECT COUNT(*) FROM subscriptions') }
    assert_equal @legacy, File.binread(@legacy_path)
  end
end

class SubscriptionStoreSqliteTest < Minitest::Test
  CONFIG = "proxy-groups: []\nrules: []\n"

  def setup
    @directory = Dir.mktmpdir
    @store = SubscriptionStore.new(@directory)
    @session, @recovery = @store.identity(nil)
    @row = @store.change(@session, :create, nil, CONFIG, source: 'source: original', name: 'original')
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_lookup_plans_use_indexes_and_lists_do_not_fetch_payloads
    @store.transaction do |db|
      ["SELECT owner FROM sessions WHERE session_hash = 'x' AND expires_at > 0", "SELECT id FROM owners WHERE recovery_hash = 'x'",
       'SELECT session_hash FROM sessions WHERE expires_at <= 1',
       "SELECT config FROM subscriptions WHERE token_hash = 'x'", "SELECT id FROM subscriptions WHERE owner = 'x'",
       "SELECT source FROM subscriptions WHERE id = 'x' AND owner = 'x'"].each do |sql|
        details = db.execute("EXPLAIN QUERY PLAN #{sql}").map { |row| row['detail'] }.join(' ')
        assert_match(/SEARCH .*USING (COVERING )?INDEX/, details)
        refute_match(/SCAN /, details)
      end
      assert_equal 1, db.get_first_value('PRAGMA foreign_keys')
      assert_equal 1, db.get_first_value('PRAGMA secure_delete')
      assert_equal 2, db.get_first_value('PRAGMA synchronous')
      assert_equal 'delete', db.get_first_value('PRAGMA journal_mode')
    end
    assert_equal %w[has_source id name token updated_at], @store.list(@session).first.keys.sort
    assert_equal CONFIG, @store.read(@row['token'].b)
    assert_equal 'source: original', @store.source(@session, @row['id'].b)['source']
    assert_equal @row['token'], @store.change(@session, :rename, @row['id'].b, name: "quote ' -- 数据")['token']
    assert_equal 404, assert_raises(WebError) { @store.source(@session, "' OR 1=1 --") }.status
  end

  def test_all_public_writes_roll_back_after_injected_storage_failure
    operations = [
      -> { @store.identity(nil) }, -> { @store.recover(@recovery) }, -> { @store.recovery(@session) },
      -> { @store.change(@session, :create, nil, CONFIG) },
      -> { @store.change(@session, :update, @row['id'], CONFIG + '# changed', source: 'source: changed', name: 'changed') },
      -> { @store.change(@session, :rename, @row['id'], name: 'changed') },
      -> { @store.change(@session, :reset, @row['id']) }, -> { @store.change(@session, :delete, @row['id']) }
    ]
    before = File.binread(File.join(@directory, 'subscriptions.v2.sqlite3'))
    operations.each do |operation|
      @store.define_singleton_method(:check_capacity) { |_db| raise SQLite3::IOException, 'sensitive internal error' }
      error = assert_raises(WebError, &operation)
      assert_equal 503, error.status
      refute_includes error.message, 'sensitive'
      @store.singleton_class.remove_method(:check_capacity)
      assert_equal before, File.binread(File.join(@directory, 'subscriptions.v2.sqlite3'))
      assert_equal [@row], @store.list(@session)
      assert_equal 'source: original', @store.source(@session, @row['id'])['source']
      assert_equal CONFIG, @store.read(@row['token'])
    end
    assert @store.recover(@recovery)
  end

  def test_capacity_rejection_rolls_back_update_and_releases_capacity_after_delete
    # Reduce only the test budget; exercise the real per-row accounting path.
    limit = SubscriptionStore::MAX_BYTES
    SubscriptionStore.send(:remove_const, :MAX_BYTES)
    SubscriptionStore.const_set(:MAX_BYTES, 5000)
    before = @store.list(@session)
    assert_equal 409, assert_raises(WebError) { @store.change(@session, :update, @row['id'], CONFIG + '# ' + ('x' * 3000)) }.status
    assert_equal before, @store.list(@session)
    assert_equal CONFIG, @store.read(@row['token'])
    @store.change(@session, :delete, @row['id'])
    created = @store.change(@session, :create, nil, CONFIG + '# ' + ('x' * 2000))
    assert_equal 1, @store.list(@session).size
    assert_equal CONFIG + '# ' + ('x' * 2000), @store.read(created['token'])
  ensure
    SubscriptionStore.send(:remove_const, :MAX_BYTES)
    SubscriptionStore.const_set(:MAX_BYTES, limit)
  end

  def test_recovery_reuses_only_the_matching_live_session_and_supports_many_devices
    assert_equal [nil, nil], @store.recover(@recovery, @session)
    other, other_code = @store.identity(nil)
    recovered, returned_code = @store.recover(@recovery, other)
    assert_nil returned_code
    refute_equal other, recovered
    assert_equal [], @store.list(other)
    assert_equal [@row], @store.list(recovered)
    assert_equal [nil, nil], @store.recover(other_code, other)
    # No small arbitrary device cap or oldest-device eviction.
    sessions = 22.times.map { @store.recover(@recovery).first }
    sessions.each { |session| assert_equal [@row], @store.list(session) }
    assert_equal [@row], @store.list(@session)
    @store.transaction { |db| assert_equal 25, db.get_first_value('SELECT COUNT(*) FROM sessions') }
  end

  def test_session_expiry_prunes_on_creation_but_never_expires_recovery_code
    @store.transaction(write: true) do |db|
      db.execute('UPDATE sessions SET expires_at = ? WHERE session_hash = ?', [Time.now.to_i - 1, @store.digest(@session)])
    end
    assert_equal 401, assert_raises(WebError) { @store.list(@session) }.status
    session, code = @store.recover(@recovery, @session)
    assert_nil code
    refute_equal @session, session
    assert_equal [@row], @store.list(session)
    @store.transaction do |db|
      assert_equal 1, db.get_first_value('SELECT COUNT(*) FROM sessions')
      assert_in_delta Time.now.to_i + SubscriptionStore::SESSION_TTL, db.get_first_value('SELECT expires_at FROM sessions'), 5
    end
    reset = @store.recovery(session)
    assert_equal [@row], @store.list(session)
    assert_equal 404, assert_raises(WebError) { @store.recover(@recovery, session) }.status
    assert @store.recover(reset)
  end

  def test_new_sessions_are_capacity_bounded_but_reuse_succeeds_and_failure_does_not_revoke
    limit = SubscriptionStore::MAX_BYTES
    used = @store.transaction do |db|
      SubscriptionStore::EMPTY_BYTES + %w[owners sessions subscriptions].sum do |table|
        db.get_first_value("SELECT COALESCE(SUM(storage_bytes), 0) FROM #{table}")
      end
    end
    SubscriptionStore.send(:remove_const, :MAX_BYTES)
    SubscriptionStore.const_set(:MAX_BYTES, used)
    before = File.binread(File.join(@directory, 'subscriptions.v2.sqlite3'))
    assert_equal 409, assert_raises(WebError) { @store.recover(@recovery) }.status
    assert_equal 409, assert_raises(WebError) { @store.identity(nil) }.status
    assert_equal [nil, nil], @store.recover(@recovery, @session)
    assert_equal [nil, nil], @store.identity(@session)
    assert_equal [@row], @store.list(@session)
    assert_equal before, File.binread(File.join(@directory, 'subscriptions.v2.sqlite3'))
    # Resetting the recovery hash does not consume space or revoke devices.
    reset = @store.recovery(@session)
    assert_equal [nil, nil], @store.recover(reset, @session)
  ensure
    SubscriptionStore.send(:remove_const, :MAX_BYTES)
    SubscriptionStore.const_set(:MAX_BYTES, limit)
  end

  def test_crashed_writer_rolls_back_on_next_open
    pid = fork do
      store = SubscriptionStore.new(@directory)
      store.transaction(write: true) do |db|
        db.execute('UPDATE subscriptions SET config = ?', [CONFIG + '# uncommitted secret'])
        exit! 79
      end
    end
    assert_equal 79, Process.wait2(pid).last.exitstatus
    assert_equal CONFIG, SubscriptionStore.new(@directory).read(@row['token'])
    assert_equal [@row], @store.list(@session)
  end

  def test_concurrent_recovery_keeps_both_devices_and_cannot_overfill_owner
    pids = 2.times.map do
      fork do
        begin
          SubscriptionStore.new(@directory).recover(@recovery)
          exit! 0
        rescue WebError => error
          exit!(error.status == 404 ? 4 : 9)
        end
      end
    end
    assert_equal [0, 0], pids.map { |pid| Process.wait2(pid).last.exitstatus }.sort
    @store.transaction { |db| assert_equal 3, db.get_first_value('SELECT COUNT(*) FROM sessions') }
    assert_equal [@row], @store.list(@session)
    session, = @store.identity(nil)
    (SubscriptionStore::MAX_PER_OWNER - 1).times { @store.change(session, :create, nil, CONFIG) }
    pids = 2.times.map do
      fork do
        begin
          SubscriptionStore.new(@directory).change(session, :create, nil, CONFIG)
          exit! 0
        rescue WebError => error
          exit!(error.status == 409 ? 4 : 9)
        end
      end
    end
    assert_equal [0, 4], pids.map { |pid| Process.wait2(pid).last.exitstatus }.sort
    assert_equal SubscriptionStore::MAX_PER_OWNER, @store.list(session).size
  end
end
