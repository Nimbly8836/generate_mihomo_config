# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/subscription_store'

class SubscriptionEncryptionTest < Minitest::Test
  CONFIG = "# encrypted snapshot marker\nsecret: snapshot-private-secret\nproxy-groups: []\nrules: []\n"
  SOURCE = "# encrypted source marker\nproxy_providers:\n  - name: airport\n    url: https://private.example/subscription-secret\n    age-secret-key: AGE-SECRET-KEY-TEST-ONLY\n"
  NAME = '私密名称-private-name'

  def setup
    @directory = Dir.mktmpdir
    @store = SubscriptionStore.new(@directory)
    @session, @recovery = @store.identity(nil)
    @row = @store.change(@session, :create, nil, CONFIG, source: SOURCE, name: NAME)
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def encrypted_row
    @store.transaction { |db| db.get_first_row('SELECT * FROM subscriptions WHERE id = ?', [@row['id']]) }
  end

  def mutate(table, column, value, where, id)
    @store.transaction(write: true) do |db|
      db.execute("UPDATE #{table} SET #{column} = ? WHERE #{where} = ?", [value, id])
    end
  end

  def corrupt(envelope)
    parts = JSON.parse(envelope)
    bytes = Base64.strict_decode64(parts[2])
    bytes.setbyte(0, bytes.getbyte(0) ^ 1)
    parts[2] = Base64.strict_encode64(bytes)
    JSON.generate(parts)
  end

  def test_database_dump_and_all_files_contain_no_plaintext_secrets_or_keys
    key = @store.transaction { |db| @store.send(:owner, db, @session).key }
    row = encrypted_row
    content_key = SubscriptionCrypto.unwrap(@row['token'], row['public_key'], "public:#{row['owner']}:#{row['id']}:#{row['token_hash']}")
    secrets = [@session, @recovery, @row['token'], CONFIG, SOURCE, NAME, 'snapshot-private-secret',
               'subscription-secret', 'AGE-SECRET-KEY-TEST-ONLY']
    [key, content_key].each { |secret| secrets.concat([secret, secret.unpack1('H*'), Base64.strict_encode64(secret)]) }
    @store.transaction do |db|
      dump = %w[owners sessions subscriptions].map { |table| JSON.generate(db.execute("SELECT * FROM #{table}")) }.join
      secrets.each { |secret| refute_includes dump.b, secret.b }
      assert_equal @store.digest(@row['token']), db.get_first_value('SELECT token_hash FROM subscriptions')
      refute db.table_info('subscriptions').any? { |column| %w[token name].include?(column['name']) }
    end
    Dir.glob(File.join(@directory, '*'), File::FNM_DOTMATCH).select { |path| File.file?(path) }.each do |path|
      bytes = File.binread(path)
      secrets.each { |secret| refute_includes bytes, secret.b }
    end
    assert_equal [SubscriptionStore::DATABASE, SubscriptionStore::LOCK].sort, Dir.children(@directory).sort
  end

  def test_restart_and_recovery_decrypt_exact_content_and_keep_independent_sessions
    restarted = SubscriptionStore.new(@directory)
    assert_equal CONFIG, restarted.read(@row['token'])
    assert_equal SOURCE, restarted.source(@session, @row['id'])['source']
    session, returned_code = restarted.recover(@recovery)
    assert_nil returned_code
    assert_equal [@row], restarted.list(session)
    assert_equal [@row], restarted.list(@session)
    assert_equal NAME, restarted.source(session, @row['id'])['name']
    assert_equal SOURCE, restarted.source(session, @row['id'])['source']
    rotated = restarted.recovery(session)
    assert_equal 404, assert_raises(WebError) { restarted.recover(@recovery) }.status
    assert_equal [@row], restarted.list(restarted.recover(rotated).first)
    assert_equal [@row], restarted.list(@session)
  end

  def test_lost_credentials_and_hashes_cannot_substitute_for_raw_credentials
    assert_equal 401, assert_raises(WebError) { @store.list(@store.digest(@session)) }.status
    assert_equal 404, assert_raises(WebError) { @store.recover(@store.digest(@recovery)) }.status
    assert_equal 404, assert_raises(WebError) { @store.read(@store.digest(@row['token'])) }.status
    @store.transaction do |db|
      owner = db.get_first_row('SELECT * FROM owners')
      context = "recovery:#{owner['id']}:#{owner['recovery_hash']}"
      assert_raises(SubscriptionCrypto::Error) do
        SubscriptionCrypto.unwrap(owner['recovery_hash'], owner['recovery_key'], context)
      end
    end
  end

  def test_public_token_only_unlocks_snapshot_not_source_or_account_metadata
    row = encrypted_row
    context = "public:#{row['owner']}:#{row['id']}:#{row['token_hash']}"
    key = SubscriptionCrypto.unwrap(@row['token'], row['public_key'], context)
    assert_equal CONFIG, SubscriptionCrypto.text(key, row['config'], "config:#{row['owner']}:#{row['id']}")
    assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.text(key, row['source'], "source:#{row['owner']}:#{row['id']}") }
    assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.text(key, row['private_data'], "private:#{row['owner']}:#{row['id']}") }
    assert_equal 401, assert_raises(WebError) { @store.source(@row['token'], @row['id']) }.status
    assert_equal 401, assert_raises(WebError) { @store.list(@row['token']) }.status
  end

  def test_update_rekeys_and_reset_revokes_old_url_and_old_content_key
    before = encrypted_row
    context = "public:#{before['owner']}:#{before['id']}:#{before['token_hash']}"
    key = SubscriptionCrypto.unwrap(@row['token'], before['public_key'], context)
    updated = @store.change(@session, :update, @row['id'], CONFIG + '# new', source: SOURCE)
    assert_equal @row['token'], updated['token']
    refute_equal before['config'], encrypted_row['config']
    assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.text(key, encrypted_row['config'], "config:#{before['owner']}:#{before['id']}") }
    reset = @store.change(@session, :reset, @row['id'])
    assert_equal 404, assert_raises(WebError) { @store.read(@row['token']) }.status
    assert_equal CONFIG + '# new', @store.read(reset['token'])
    assert_equal SOURCE, @store.source(@session, @row['id'])['source']
    refute_includes File.binread(File.join(@directory, SubscriptionStore::DATABASE)), reset['token']
  end

  def test_ciphertext_tampering_fails_closed_and_does_not_echo_secrets
    %w[config public_key public_meta private_data source].each do |column|
      before = encrypted_row
      mutate('subscriptions', column, corrupt(before[column]), 'id', @row['id'])
      error = assert_raises(WebError) do
        case column
        when 'public_key', 'public_meta', 'config' then @store.read(@row['token'])
        when 'source' then @store.source(@session, @row['id'])
        else @store.list(@session)
        end
      end
      assert_equal 503, error.status
      [SOURCE, CONFIG, NAME, @session, @row['token']].each { |secret| refute_includes error.message, secret }
      mutate('subscriptions', column, before[column], 'id', @row['id'])
    end
    assert_equal({ 'config' => CONFIG, 'name' => NAME }, @store.read_download(@row['token']))
  end

  def test_public_meta_tracks_rename_and_legacy_rows_without_public_meta_fall_back_safely
    assert_equal({ 'config' => CONFIG, 'name' => NAME }, @store.read_download(@row['token']))
    @store.change(@session, :rename, @row['id'], name: '新设备名')
    assert_equal({ 'config' => CONFIG, 'name' => '新设备名' }, @store.read_download(@row['token']))
    mutate('subscriptions', 'public_meta', nil, 'id', @row['id'])
    assert_equal({ 'config' => CONFIG, 'name' => nil }, @store.read_download(@row['token']))
  end

  def test_source_presence_is_authenticated_not_just_its_ciphertext
    mutate('subscriptions', 'source', nil, 'id', @row['id'])
    assert_equal 503, assert_raises(WebError) { @store.source(@session, @row['id']) }.status
    assert_equal 503, assert_raises(WebError) { @store.list(@session) }.status
    assert_equal 503, assert_raises(WebError) { @store.change(@session, :rename, @row['id'], name: 'rename') }.status
    assert_equal CONFIG, @store.read(@row['token'])
  end

  def test_wrapped_recovery_and_device_keys_are_authenticated
    @store.transaction(write: true) do |db|
      owner = db.get_first_row('SELECT * FROM owners')
      db.execute('UPDATE owners SET recovery_key = ?', [corrupt(owner['recovery_key'])])
    end
    assert_equal 503, assert_raises(WebError) { @store.recover(@recovery) }.status
    # A damaged recovery copy does not destroy the independently wrapped device copy.
    assert_equal [@row], @store.list(@session)
    @store.transaction(write: true) do |db|
      row = db.get_first_row('SELECT wrapped_key FROM sessions')
      db.execute('UPDATE sessions SET wrapped_key = ?', [corrupt(row['wrapped_key'])])
    end
    assert_equal 503, assert_raises(WebError) { @store.list(@session) }.status
    assert_equal CONFIG, @store.read(@row['token'])
  end

  def test_cross_subscription_and_cross_owner_ciphertext_swaps_are_rejected
    other = @store.change(@session, :create, nil, CONFIG + '# other', source: SOURCE)
    other_row = @store.transaction { |db| db.get_first_row('SELECT * FROM subscriptions WHERE id = ?', [other['id']]) }
    %w[config public_key private_data source].each do |column|
      original = encrypted_row[column]
      mutate('subscriptions', column, other_row[column], 'id', @row['id'])
      assert_equal 503, assert_raises(WebError) {
        case column
        when 'config', 'public_key' then @store.read(@row['token'])
        when 'source' then @store.source(@session, @row['id'])
        else @store.list(@session)
        end
      }.status
      mutate('subscriptions', column, original, 'id', @row['id'])
    end
    other_session, = @store.identity(nil)
    assert_equal 404, assert_raises(WebError) { @store.source(other_session, @row['id']) }.status
  end

  def test_maximum_valid_snapshot_and_source_still_fit_encrypted_schema
    config = CONFIG + '#' + ('x' * (SubscriptionStore::MAX_CONFIG - CONFIG.bytesize - 1))
    source = SOURCE + '#' + ('y' * (SubscriptionStore::MAX_SOURCE - SOURCE.bytesize - 1))
    @store.change(@session, :update, @row['id'], config, source: source)
    assert_equal config, @store.read(@row['token'])
    assert_equal source, @store.source(@session, @row['id'])['source']
  end
end

class SubscriptionCryptoTest < Minitest::Test
  def test_authenticated_envelopes_are_random_and_bound_to_key_and_context
    key = SubscriptionCrypto.key
    first = SubscriptionCrypto.seal(key, 'private content', 'context-one')
    refute_equal first, SubscriptionCrypto.seal(key, 'private content', 'context-one')
    assert_equal 'private content', SubscriptionCrypto.text(key, first, 'context-one')
    assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.open(key, first, 'context-two') }
    assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.open(SubscriptionCrypto.key, first, 'context-one') }
    assert_equal '', SubscriptionCrypto.open(key, SubscriptionCrypto.seal(key, '', 'empty'), 'empty')
    ['[]', '[1,"","",""]', '{}', 'garbage', '[2,"??","",""]'].each do |bad|
      assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.open(key, bad, 'context-one') }
    end
  end

  def test_hkdf_domain_separation_and_credential_validation
    credential = SecureRandom.hex(32)
    refute_equal SubscriptionCrypto.credential_key(credential, 'session'), SubscriptionCrypto.credential_key(credential, 'public')
    [nil, '', 'weak-password', 'a' * 63, 'g' * 64].each do |bad|
      assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.credential_key(bad, 'session') }
    end
    [nil, '', 'not base64', Base64.strict_encode64('short')].each do |bad|
      assert_raises(SubscriptionCrypto::Error) { SubscriptionCrypto.decode_key(bad) }
    end
  end
end
