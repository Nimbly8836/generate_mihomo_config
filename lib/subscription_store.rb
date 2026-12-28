# frozen_string_literal: true

require 'json'
require 'digest'
require 'securerandom'
require 'fileutils'
require 'psych'
require 'time'
require 'sqlite3'
require_relative 'subscription_crypto'

class WebError < StandardError
  attr_reader :status

  def initialize(status, message)
    @status = status
    super(message)
  end
end

# SQLite owns locking. The stable marker prevents silently replacing a lost DB.
# V2 deliberately never imports V1 plaintext stores or their credentials.
class SubscriptionStore
  TOKEN = /\A[0-9a-f]{64}\z/
  MAX_CONFIG = 524_288
  MAX_SOURCE = 524_288
  MAX_NAME = 80
  MAX_BYTES = 32 * 1024 * 1024
  MAX_OWNERS = 1000
  MAX_SUBSCRIPTIONS = 1000
  MAX_PER_OWNER = 20
  SESSION_TTL = 365 * 24 * 60 * 60
  APPLICATION_ID = 0x4d484d53
  DATABASE = 'subscriptions.v2.sqlite3'
  LOCK = 'subscriptions.v2.lock'
  MARKER = "sqlite3-encrypted-v2\n"
  EMPTY_BYTES = 128
  # Base64 expansion and the authenticated JSON envelope are included in limits.
  MAX_ENVELOPE = ((MAX_CONFIG + 2) / 3) * 4 + 128
  Access = Struct.new(:id, :key)

  def initialize(directory)
    @directory = File.expand_path(directory)
    FileUtils.mkdir_p(@directory, mode: 0o700)
    File.chmod(0o700, @directory)
    @path = File.join(@directory, DATABASE)
    lock_path = File.join(@directory, LOCK)
    lock = File.open(lock_path, File::RDWR | File::CREAT, 0o600)
    begin
      lock.flock(File::LOCK_EX)
      File.chmod(0o600, lock_path)
      marker = lock.read
      raise 'invalid initialization marker' unless marker.empty? || marker == MARKER

      if File.exist?(@path)
        File.chmod(0o600, @path)
        open_database(@path) do |db|
          verify_database(db)
          ensure_public_meta_column(db)
        end
        mark_initialized(lock) if marker.empty?
      else
        raise 'missing initialized database' unless marker.empty?

        install_database(lock)
      end
      stat = File.stat(@path)
      @file_identity = [stat.dev, stat.ino]
    ensure
      lock.close
    end
    if %w[subscriptions.sqlite3 subscriptions.json].any? { |name| File.exist?(File.join(@directory, name)) }
      warn '检测到旧版订阅数据：v2 不兼容旧 Key / 会话 / 链接，旧文件未修改且可能含明文；请离线备份并单独处理。'
    end
  rescue SQLite3::Exception, SystemCallError, IOError, RuntimeError, WebError
    raise unavailable
  end

  def digest(token)
    Digest::SHA256.hexdigest(token.to_s)
  end

  def token
    SecureRandom.hex(32)
  end

  def transaction(write: false)
    stat = File.stat(@path)
    raise 'database replaced' unless [stat.dev, stat.ino] == @file_identity && stat.size.positive?

    open_database(@path) do |db|
      db.transaction(write ? :immediate : :deferred) do
        verify_version(db)
        changes = db.total_changes
        result = yield db
        check_capacity(db) if write && db.total_changes > changes
        result
      end
    end
  rescue SQLite3::Exception, SystemCallError, IOError, RuntimeError, SubscriptionCrypto::Error
    raise unavailable
  end

  def owner(db, session)
    access = session_owner(db, session)
    raise WebError.new(401, '浏览器身份已失效，请恢复身份或重新打开我的订阅') unless access

    access
  end

  def identity(session)
    transaction(write: true) do |db|
      next [nil, nil] if session_owner(db, session)
      raise WebError.new(409, '身份容量已满') if db.get_first_value('SELECT COUNT(*) FROM owners') >= MAX_OWNERS

      access = Access.new(token, SubscriptionCrypto.key)
      recovery = token
      insert_owner(db, access, recovery)
      [create_session(db, access), recovery]
    end
  end

  INVISIBLE = /[\s\u200B-\u200D\u2060\uFEFF]/

  # Copy-artifact normalization is not password normalization: tokens are random
  # 256-bit hex strings. Ambiguous/truncated inputs must never select a credential.
  def self.normalize_recovery(code)
    return unless code.is_a?(String) && code.bytesize <= 4096

    text = code.unicode_normalize(:nfkc).downcase.gsub(INVISIBLE, '')
    runs = text.scan(/[0-9a-f]+/)
    exact = runs.select { |run| run.length == 64 }
    exact.first if exact.length == 1 && runs.none? { |run| run.length > 64 }
  rescue ArgumentError, Encoding::CompatibilityError
    nil
  end

  def recover(code, session = nil)
    code = self.class.normalize_recovery(code)
    raise WebError.new(400, '恢复码格式不正确：应为 64 位 0–9 / a–f 字符。请重新完整复制，不要包含其他内容。') unless code

    transaction(write: true) do |db|
      row = db.get_first_row('SELECT id, recovery_key FROM owners WHERE recovery_hash = ?', [digest(code)])
      unless row
        raise WebError.new(404, '未找到该恢复码：可能属于不兼容的旧版，已被“重置恢复码”作废，或当前服务 / 数据目录不同。')
      end
      key = SubscriptionCrypto.unwrap(code, row['recovery_key'], "recovery:#{row['id']}:#{digest(code)}")
      next [nil, nil] if session_owner(db, session)&.id == row['id']

      [create_session(db, Access.new(row['id'], key)), nil]
    end
  end

  def recovery(session)
    transaction(write: true) do |db|
      access = owner(db, session)
      code = token
      row = recovery_row(access, code)
      db.execute('UPDATE owners SET recovery_hash = ?, recovery_key = ?, storage_bytes = ? WHERE id = ?',
                 [row['recovery_hash'], row['recovery_key'], row_bytes(access.id, row), access.id])
      code
    end
  end

  def list(session)
    transaction do |db|
      access = owner(db, session)
      db.execute('SELECT id, owner, token_hash, private_data, updated_at, source IS NOT NULL AS has_source FROM subscriptions WHERE owner = ? ORDER BY rowid', [access.id]).map do |row|
        data = private_data(access, row)
        summary(row['id'], data.merge('updated_at' => row['updated_at'], 'has_source' => row['has_source'] == 1))
      end
    end
  end

  def summary(id, row)
    { 'id' => id, 'token' => row['token'], 'updated_at' => row['updated_at'],
      'name' => row['name'], 'has_source' => row.fetch('has_source') { !row['source'].nil? } }
  end

  def validate_config(config)
    raise WebError.new(422, '需要有效的完整配置快照') unless config.is_a?(String) && config.bytesize.between?(1, MAX_CONFIG)

    parsed = parse_yaml(config)
    unless parsed.is_a?(Hash) && parsed['proxy-groups'].is_a?(Array) && parsed['rules'].is_a?(Array)
      raise WebError.new(422, '需要完整 Mihomo 配置，而非节点订阅')
    end
  end

  def source(session, id)
    id = id.encode(Encoding::UTF_8) if id.is_a?(String)
    transaction do |db|
      access = owner(db, session)
      row = db.get_first_row('SELECT id, owner, token_hash, private_data, source FROM subscriptions WHERE id = ? AND owner = ?', [id, access.id])
      raise WebError.new(404, '订阅不存在') unless row

      data = private_data(access, row)
      text = SubscriptionCrypto.text(access.key, row['source'], "source:#{access.id}:#{id}") if row['source']
      { 'id' => id, 'name' => data['name'], 'source' => text }
    end
  end

  def change(session, action, id = nil, config = nil, name: nil, source: nil)
    id = id.encode(Encoding::UTF_8) if id.is_a?(String)
    transaction(write: true) do |db|
      access = owner(db, session)
      if action == :create
        if db.get_first_value('SELECT COUNT(*) FROM subscriptions') >= MAX_SUBSCRIPTIONS || db.get_first_value('SELECT COUNT(*) FROM subscriptions WHERE owner = ?', [access.id]) >= MAX_PER_OWNER
          raise WebError.new(409, '订阅容量已满')
        end
        id = token
        row = { 'owner' => access.id, 'token' => token, 'name' => '未命名配置' }
      else
        encrypted = db.get_first_row('SELECT * FROM subscriptions WHERE id = ? AND owner = ?', [id, access.id])
        raise WebError.new(404, '订阅不存在') unless encrypted

        if action == :delete
          db.execute('DELETE FROM subscriptions WHERE id = ? AND owner = ?', [id, access.id])
          next({ 'deleted' => true })
        end
        row = private_data(access, encrypted).merge('owner' => access.id)
        content_key = SubscriptionCrypto.decode_key(row.delete('key'))
        row['config'] = SubscriptionCrypto.text(content_key, encrypted['config'], "config:#{access.id}:#{id}")
        row['source'] = SubscriptionCrypto.text(access.key, encrypted['source'], "source:#{access.id}:#{id}") if encrypted['source']
      end
      case action
      when :create, :update
        validate_config(config)
        validate_source(source) unless source.nil?
        row['name'] = validate_name(name) unless name.nil?
        row['config'], row['source'] = config, source
      when :rename
        row['name'] = validate_name(name)
      when :reset
        row['token'] = token
      else
        raise ArgumentError, 'unknown subscription action'
      end
      row['updated_at'] = Time.now.utc.iso8601
      row['has_source'] = !row['source'].nil?
      persist_subscription(db, access, id, row, create: action == :create)
      summary(id, row)
    end
  end

  def read(token)
    read_download(token).fetch('config')
  end

  # Re-render every subscription with a saved source under the authenticated owner's session.
  # Keeps the exact public token/URL, name, and source; isolates per-item failures without
  # relaxing /s/<token> snapshot-only encryption boundaries.
  def sync_all(session)
    items = transaction do |db|
      access = owner(db, session)
      rows = db.execute('SELECT id, owner, token_hash, private_data, config, source FROM subscriptions WHERE owner = ? ORDER BY rowid', [access.id])
      rows.map do |row|
        data = private_data(access, row)
        content_key = SubscriptionCrypto.decode_key(data.fetch('key'))
        existing_config = SubscriptionCrypto.text(content_key, row['config'], "config:#{access.id}:#{row['id']}")
        existing_secret = extract_config_secret(existing_config)
        source_text = row['source'] ? SubscriptionCrypto.text(access.key, row['source'], "source:#{access.id}:#{row['id']}") : nil
        { 'id' => row['id'], 'name' => data['name'], 'source' => source_text, 'secret' => existing_secret }
      end
    end

    updated = []
    skipped = []
    failed = []

    items.each do |item|
      if item['source'].nil?
        skipped << { 'id' => item['id'], 'name' => item['name'], 'reason' => '未保存源文件' }
        next
      end

      begin
        new_config = yield(item['source'], item['secret'])
        validate_config(new_config)
        saved_name = transaction(write: true) do |db|
          access = owner(db, session)
          encrypted = db.get_first_row('SELECT * FROM subscriptions WHERE id = ? AND owner = ?', [item['id'], access.id])
          next nil unless encrypted

          row = private_data(access, encrypted).merge('owner' => access.id)
          row.delete('key')
          row['source'] = SubscriptionCrypto.text(access.key, encrypted['source'], "source:#{access.id}:#{item['id']}") if encrypted['source']
          next nil if row['source'].nil?

          row['config'] = new_config
          row['updated_at'] = Time.now.utc.iso8601
          row['has_source'] = true
          persist_subscription(db, access, item['id'], row, create: false)
          row['name']
        end
        updated << { 'id' => item['id'], 'name' => saved_name } if saved_name
      rescue WebError, ArgumentError => e
        failed << { 'id' => item['id'], 'name' => item['name'], 'error' => e.message }
      rescue StandardError
        failed << { 'id' => item['id'], 'name' => item['name'], 'error' => '生成失败，已保留原快照' }
      end
    end

    { 'updated' => updated, 'skipped' => skipped, 'failed' => failed, 'subscriptions' => list(session) }
  end

  def read_download(token)
    raise WebError.new(404, '订阅不存在') unless token.is_a?(String) && token.match?(TOKEN)

    transaction do |db|
      row = db.get_first_row('SELECT id, owner, public_key, public_meta, config FROM subscriptions WHERE token_hash = ?', [digest(token)])
      raise WebError.new(404, '订阅不存在') unless row

      key = SubscriptionCrypto.unwrap(token, row['public_key'], "public:#{row['owner']}:#{row['id']}:#{digest(token)}")
      config = SubscriptionCrypto.text(key, row['config'], "config:#{row['owner']}:#{row['id']}")
      name = public_meta_name(key, row)
      { 'config' => config, 'name' => name }
    end
  end

  private

  def unavailable
    WebError.new(503, '订阅存储不可用，请检查权限、密文完整性或从备份恢复；服务端无法找回丢失的密钥')
  end

  def open_database(path)
    db = SQLite3::Database.new(path, flags: SQLite3::Constants::Open::READWRITE)
    db.results_as_hash = true
    db.busy_timeout = 5000
    db.execute('PRAGMA foreign_keys = ON')
    db.execute('PRAGMA secure_delete = ON')
    db.execute('PRAGMA synchronous = FULL')
    yield db
  ensure
    db&.close
  end

  def verify_version(db)
    unless db.get_first_value('PRAGMA application_id') == APPLICATION_ID && db.get_first_value('PRAGMA user_version') == 2
      raise 'invalid database version'
    end
  end

  def verify_database(db)
    verify_version(db)
    raise 'invalid database journal mode' unless db.get_first_value('PRAGMA journal_mode') == 'delete'
    raise 'invalid database' unless db.get_first_value('PRAGMA quick_check') == 'ok' && db.execute('PRAGMA foreign_key_check').empty?

    db.execute('SELECT id, recovery_hash, recovery_key, storage_bytes FROM owners LIMIT 0')
    db.execute('SELECT session_hash, owner, expires_at, wrapped_key, storage_bytes FROM sessions LIMIT 0')
    db.execute('SELECT id, owner, token_hash, private_data, public_key, config, source, updated_at, storage_bytes FROM subscriptions LIMIT 0')
    check_capacity(db)
  end

  def check_capacity(db)
    bytes = EMPTY_BYTES + db.get_first_value('SELECT COALESCE(SUM(storage_bytes), 0) FROM owners') +
            db.get_first_value('SELECT COALESCE(SUM(storage_bytes), 0) FROM sessions') +
            db.get_first_value('SELECT COALESCE(SUM(storage_bytes), 0) FROM subscriptions')
    raise WebError.new(409, '存储容量已满') if bytes > MAX_BYTES
  end

  def row_bytes(id, row)
    JSON.generate(id => row).bytesize - 1
  end

  def session_owner(db, session)
    return unless session.is_a?(String) && session.match?(TOKEN)

    row = db.get_first_row('SELECT owner, expires_at, wrapped_key FROM sessions WHERE session_hash = ? AND expires_at > ?', [digest(session), Time.now.to_i])
    return unless row

    context = "session:#{row['owner']}:#{digest(session)}:#{row['expires_at']}"
    Access.new(row['owner'], SubscriptionCrypto.unwrap(session, row['wrapped_key'], context))
  end

  def create_session(db, access)
    now = Time.now.to_i
    db.execute('DELETE FROM sessions WHERE expires_at <= ?', [now])
    session = token
    expires = now + SESSION_TTL
    row = { 'owner' => access.id, 'expires_at' => expires,
            'wrapped_key' => SubscriptionCrypto.wrap(session, access.key, "session:#{access.id}:#{digest(session)}:#{expires}") }
    db.execute('INSERT INTO sessions (session_hash, owner, expires_at, wrapped_key, storage_bytes) VALUES (?, ?, ?, ?, ?)',
               [digest(session), access.id, expires, row['wrapped_key'], row_bytes(digest(session), row)])
    session
  end

  def recovery_row(access, recovery)
    { 'recovery_hash' => digest(recovery),
      'recovery_key' => SubscriptionCrypto.wrap(recovery, access.key, "recovery:#{access.id}:#{digest(recovery)}") }
  end

  def insert_owner(db, access, recovery)
    row = recovery_row(access, recovery)
    db.execute('INSERT INTO owners (id, recovery_hash, recovery_key, storage_bytes) VALUES (?, ?, ?, ?)',
               [access.id, row['recovery_hash'], row['recovery_key'], row_bytes(access.id, row)])
  end

  def ensure_public_meta_column(db)
    return if db.table_info('subscriptions').any? { |column| column['name'] == 'public_meta' }

    db.transaction(:immediate) do
      verify_version(db)
      db.execute('ALTER TABLE subscriptions ADD COLUMN public_meta TEXT CHECK (public_meta IS NULL OR length(public_meta) BETWEEN 1 AND 1024)')
    end
  end

  def public_meta_name(key, row)
    return nil unless row['public_meta']

    meta = JSON.parse(SubscriptionCrypto.text(key, row['public_meta'], "public_meta:#{row['owner']}:#{row['id']}"))
    raise SubscriptionCrypto::Error, 'invalid public metadata' unless meta.is_a?(Hash) && meta['name'].is_a?(String)

    meta['name']
  rescue JSON::ParserError
    raise SubscriptionCrypto::Error, 'invalid public metadata'
  end

  def private_data(access, row)
    data = JSON.parse(SubscriptionCrypto.text(access.key, row['private_data'], "private:#{access.id}:#{row['id']}"))
    present = row.key?('has_source') ? row['has_source'] == 1 : !row['source'].nil?
    unless data.is_a?(Hash) && data['name'].is_a?(String) && data['token'].is_a?(String) && data['token'].match?(TOKEN) && digest(data['token']) == row['token_hash'] && data['has_source'] == present
      raise SubscriptionCrypto::Error, 'invalid encrypted metadata'
    end
    data
  rescue JSON::ParserError
    raise SubscriptionCrypto::Error, 'invalid encrypted metadata'
  end

  def persist_subscription(db, access, id, row, create:)
    # Separate per-write content keys: public URL holders can NEVER unwrap the
    # account key or source. Reset also rekeys content, not just its URL index.
    key = SubscriptionCrypto.key
    data = { 'name' => row['name'], 'token' => row['token'], 'key' => SubscriptionCrypto.encode_key(key),
             'has_source' => !row['source'].nil? }
    encrypted = {
      'owner' => access.id, 'token_hash' => digest(row['token']), 'updated_at' => row['updated_at'],
      'private_data' => SubscriptionCrypto.seal(access.key, JSON.generate(data), "private:#{access.id}:#{id}"),
      'public_key' => SubscriptionCrypto.wrap(row['token'], key, "public:#{access.id}:#{id}:#{digest(row['token'])}"),
      'public_meta' => SubscriptionCrypto.seal(key, JSON.generate('name' => row['name']), "public_meta:#{access.id}:#{id}"),
      'config' => SubscriptionCrypto.seal(key, row['config'], "config:#{access.id}:#{id}"),
      'source' => row['source'] && SubscriptionCrypto.seal(access.key, row['source'], "source:#{access.id}:#{id}")
    }
    columns = %w[owner token_hash updated_at private_data public_key public_meta config source]
    values = columns.map { |column| encrypted[column] } + [row_bytes(id, encrypted)]
    if create
      db.execute("INSERT INTO subscriptions (#{columns.join(', ')}, storage_bytes, id) VALUES (#{(['?'] * (columns.size + 2)).join(', ')})", values + [id])
    else
      db.execute("UPDATE subscriptions SET #{columns.map { |column| "#{column} = ?" }.join(', ')}, storage_bytes = ? WHERE id = ? AND owner = ?", values + [id, access.id])
    end
  end

  def mark_initialized(lock)
    lock.rewind
    lock.write(MARKER)
    lock.truncate(MARKER.bytesize)
    lock.flush
    lock.fsync
    File.open(@directory) { |directory| directory.fsync }
  end

  def install_database(lock)
    temporary = File.join(@directory, ".subscriptions-v2-#{token}.sqlite3")
    File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600).close
    open_database(temporary) do |db|
      db.execute('PRAGMA journal_mode = DELETE')
      db.transaction(:immediate) { create_schema(db) }
      verify_database(db)
    end
    File.open(temporary) { |file| file.fsync }
    # Durable marker BEFORE publication: a crash cannot silently recreate a DB.
    mark_initialized(lock)
    File.rename(temporary, @path)
    File.open(@directory) { |directory| directory.fsync }
  ensure
    File.unlink(temporary) if temporary && File.exist?(temporary)
  end

  def create_schema(db)
    hex = "length(%s) = 64 AND %s NOT GLOB '*[^0-9a-f]*'"
    db.execute_batch(<<~SQL)
      CREATE TABLE owners (
        id TEXT PRIMARY KEY NOT NULL CHECK (#{hex % %w[id id]}),
        recovery_hash TEXT NOT NULL UNIQUE CHECK (#{hex % %w[recovery_hash recovery_hash]}),
        recovery_key TEXT NOT NULL CHECK (length(recovery_key) BETWEEN 1 AND 256),
        storage_bytes INTEGER NOT NULL CHECK (storage_bytes > 0)
      ) STRICT;
      CREATE TABLE sessions (
        session_hash TEXT PRIMARY KEY NOT NULL CHECK (#{hex % %w[session_hash session_hash]}),
        owner TEXT NOT NULL REFERENCES owners(id),
        expires_at INTEGER NOT NULL CHECK (expires_at > 0),
        wrapped_key TEXT NOT NULL CHECK (length(wrapped_key) BETWEEN 1 AND 256),
        storage_bytes INTEGER NOT NULL CHECK (storage_bytes > 0)
      ) STRICT;
      CREATE INDEX sessions_owner ON sessions(owner);
      CREATE INDEX sessions_expiry ON sessions(expires_at);
      CREATE TABLE subscriptions (
        id TEXT PRIMARY KEY NOT NULL CHECK (#{hex % %w[id id]}),
        owner TEXT NOT NULL REFERENCES owners(id),
        token_hash TEXT NOT NULL UNIQUE CHECK (#{hex % %w[token_hash token_hash]}),
        private_data TEXT NOT NULL CHECK (length(private_data) BETWEEN 1 AND 2048),
        public_key TEXT NOT NULL CHECK (length(public_key) BETWEEN 1 AND 256),
        public_meta TEXT CHECK (public_meta IS NULL OR length(public_meta) BETWEEN 1 AND 1024),
        config TEXT NOT NULL CHECK (length(CAST(config AS BLOB)) BETWEEN 1 AND #{MAX_ENVELOPE}),
        source TEXT CHECK (source IS NULL OR length(CAST(source AS BLOB)) BETWEEN 1 AND #{MAX_ENVELOPE}),
        updated_at TEXT NOT NULL,
        storage_bytes INTEGER NOT NULL CHECK (storage_bytes > 0)
      ) STRICT;
      CREATE INDEX subscriptions_owner ON subscriptions(owner);
      PRAGMA application_id = #{APPLICATION_ID};
      PRAGMA user_version = 2;
    SQL
  end

  def validate_name(name)
    unless name.is_a?(String) && name.strip.length.between?(1, MAX_NAME) && !name.match?(/[[:cntrl:]]/)
      raise WebError.new(422, '名称需为 1–80 个字符，不能包含控制字符')
    end
    name.strip
  end

  def validate_source(source)
    unless source.is_a?(String) && source.bytesize.between?(1, MAX_SOURCE) && parse_yaml(source).is_a?(Hash)
      raise WebError.new(422, '源配置必须是有效的 values.yaml 映射，且不超过 512 KiB')
    end
  end

  def extract_config_secret(config_text)
    parsed = parse_yaml(config_text)
    secret = parsed['secret'] if parsed.is_a?(Hash)
    secret.is_a?(String) && !secret.strip.empty? ? secret : nil
  rescue WebError
    nil
  end

  def parse_yaml(text)
    tree = Psych.parse_stream(text)
    raise WebError.new(422, 'YAML 配置无效') unless tree.children.size == 1

    yaml_work(tree, {})
    Psych.safe_load(text, aliases: true)
  rescue Psych::Exception, ArgumentError
    raise WebError.new(422, 'YAML 配置无效')
  end

  # Count cached subtree costs before expanding aliases or YAML merge keys.
  def yaml_work(node, anchors, depth = 0)
    raise WebError.new(422, '配置结构过于复杂') if depth > 64

    if node.is_a?(Psych::Nodes::Alias)
      cost = anchors[node.anchor]
      raise WebError.new(422, '配置包含循环或无效别名') unless cost

      return cost
    end
    if node.is_a?(Psych::Nodes::Mapping)
      unless node.children.each_slice(2).all? { |key, _value| key.is_a?(Psych::Nodes::Scalar) }
        raise WebError.new(422, '配置映射键必须为标量')
      end
    end
    anchor = node.respond_to?(:anchor) && node.anchor
    anchors[anchor] = nil if anchor
    cost = 1
    (node.children || []).each do |child|
      cost += yaml_work(child, anchors, depth + 1)
      raise WebError.new(422, '配置展开后过于复杂') if cost > 100_000
    end
    anchors[anchor] = cost if anchor
    cost
  end
end
