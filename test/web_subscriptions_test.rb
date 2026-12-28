# frozen_string_literal: true

require 'minitest/autorun'
require 'net/http'
require 'json'
require 'socket'
require 'tmpdir'
require 'fileutils'
require 'rbconfig'
require_relative '../lib/subscription_store'

class WebSubscriptionsTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  CONFIG = "mixed-port: 7890\nsecret: test-only\nproxy-groups: []\nrules: []\n"

  def setup
    @directory = Dir.mktmpdir
    port_socket = TCPServer.new('127.0.0.1', 0)
    @port = port_socket.addr[1]
    port_socket.close
    @origin = "http://127.0.0.1:#{@port}"
    start_server
  end

  def start_server
    @pid = Process.spawn({ 'HOST' => '127.0.0.1', 'PORT' => @port.to_s, 'DATA_DIR' => File.join(@directory, 'data'), 'PUBLIC_BASE_URL' => @origin },
                         RbConfig.ruby, File.join(ROOT, 'web_server.rb'), out: File.join(@directory, 'log'), err: [:child, :out])
    100.times do
      begin
        return if request('GET', '/api/v1/health').code == '200'
      rescue Errno::ECONNREFUSED
        sleep 0.05
      end
    end
    flunk 'server did not start'
  end

  def stop_server
    Process.kill('TERM', @pid)
    Process.wait(@pid)
    @pid = nil
  end

  def teardown
    stop_server if @pid
    FileUtils.remove_entry(@directory)
  end

  def request(method, path, payload = nil, cookie: nil, headers: {})
    http = Net::HTTP.new('127.0.0.1', @port, nil)
    http.read_timeout = 10
    message = Net::HTTPGenericRequest.new(method, method != 'GET', true, path)
    if method != 'GET'
      message['Origin'] = @origin
      message['X-Mihomo-Request'] = '1'
      message['Content-Type'] = 'application/json'
      message.body = JSON.generate(payload || {})
    end
    message['Cookie'] = cookie if cookie
    headers.each { |key, value| message[key] = value }
    http.request(message)
  end

  def json(response)
    JSON.parse(response.body)
  end

  def identity
    response = request('POST', '/api/identity')
    assert_equal '200', response.code
    [response['set-cookie'].split(';').first, json(response)['recovery_code']]
  end

  def create(cookie, config = CONFIG)
    response = request('POST', '/api/subscriptions', { config: config }, cookie: cookie)
    assert_equal '201', response.code, response.body
    json(response)
  end

  def read_url(url)
    request('GET', URI(url).request_uri)
  end

  def test_exact_generated_snapshot_survives_restart_update_reset_delete
    browser, = identity
    generated = request('POST', '/api/generate', { values: { proxy_providers: [], local_proxies: [] } })
    assert_equal '200', generated.code
    snapshot = json(generated)['config']
    row = create(browser, snapshot)
    assert_equal @origin, row['url'].split('/s/').first
    2.times { assert_equal snapshot.b, read_url(row['url']).body.b }
    stop_server
    start_server
    assert_equal snapshot.b, read_url(row['url']).body.b
    assert_equal row, json(request('GET', '/api/subscriptions', cookie: browser))['subscriptions'].first
    id = row['id']
    updated = request('PUT', "/api/subscriptions/#{id}", { config: CONFIG }, cookie: browser)
    assert_equal '200', updated.code
    assert_equal row['url'], json(updated)['url']
    assert_equal CONFIG, read_url(row['url']).body
    reset = json(request('POST', "/api/subscriptions/#{id}/reset", cookie: browser))
    refute_equal row['url'], reset['url']
    assert_equal '404', read_url(row['url']).code
    assert_equal CONFIG, read_url(reset['url']).body
    assert_equal '200', request('DELETE', "/api/subscriptions/#{id}", cookie: browser).code
    assert_equal '404', read_url(reset['url']).code
  end

  def test_saved_source_editing_requires_owner_and_explicit_update
    browser, = identity
    source = "# original source comments\nproxy_providers: []\nunused: private-source-only\n"
    before = File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    generated = json(request('POST', '/api/generate', { values: source }))
    assert_equal source, generated['source']
    assert_equal before, File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3')), 'generation must not save source'
    created = request('POST', '/api/subscriptions', { name: '电脑配置', config: generated['config'], source: source }, cookie: browser)
    assert_equal '201', created.code
    row = json(created)
    id = row.fetch('id')
    assert_equal '电脑配置', row['name']
    assert_equal true, row['has_source']
    assert_equal source, json(request('GET', "/api/subscriptions/#{id}/source", cookie: browser))['source']
    assert_equal generated['config'].b, read_url(row['url']).body.b
    refute_includes read_url(row['url']).body, 'private-source-only'
    assert_equal '401', request('GET', "/api/subscriptions/#{id}/source").code
    second, = identity
    forbidden = request('GET', "/api/subscriptions/#{id}/source", cookie: second)
    assert_equal '404', forbidden.code
    assert_equal forbidden.body, request('GET', "/api/subscriptions/#{'0' * 64}/source", cookie: second).body
    assert_equal '404', request('PATCH', "/api/subscriptions/#{id}", { name: 'other' }, cookie: second).code
    assert_equal '401', request('GET', "/api/subscriptions/#{id}/source", cookie: "mihomo_session=#{row['url'].split('/').last}").code
    saved = File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    assert_equal '403', request('PATCH', "/api/subscriptions/#{id}", { name: 'wrong-origin' }, cookie: browser, headers: { 'Origin' => 'https://evil.example' }).code
    assert_equal saved, File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    next_source = "proxy_providers: []\nport: 7888\n"
    next_generation = json(request('POST', '/api/generate', { values: next_source }))
    assert_equal saved, File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    updated = json(request('PUT', "/api/subscriptions/#{id}", { name: '新名称', source: next_source, config: next_generation['config'] }, cookie: browser))
    assert_equal row['url'], updated['url']
    assert_equal next_generation['config'].b, read_url(row['url']).body.b
    renamed = json(request('PATCH', "/api/subscriptions/#{id}", { name: '<img src=x>' }, cookie: browser))
    assert_equal '<img src=x>', renamed['name']
    assert_equal row['url'], renamed['url']
    saved = File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    invalid = request('PUT', "/api/subscriptions/#{id}", { name: 'not saved', source: 'invalid-secret: [', config: CONFIG }, cookie: browser)
    assert_equal '422', invalid.code
    refute_includes invalid.body, 'invalid-secret'
    assert_equal saved, File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    stop_server
    start_server
    response = request('GET', "/api/subscriptions/#{id}/source", cookie: browser)
    assert_equal next_source, json(response)['source']
    assert_equal 'private, no-store', response['cache-control']
    refute_includes File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3')), 'private-source-only'
    refute_includes File.read(File.join(@directory, 'log')), source
  end

  def test_legacy_transient_downloads_never_expose_input_source
    source = "proxy_providers: []\nunused: legacy-source-only\n"
    created = request('POST', '/api/v1/configs', { values: source })
    assert_equal '201', created.code
    row = json(created)
    refute row.key?('source')
    fetched = request('GET', "/api/v1/configs/#{row['id']}")
    refute json(fetched).key?('source')
    refute_includes fetched.body, 'legacy-source-only'
    refute_includes request('GET', row['download_url']).body, 'legacy-source-only'
  end

  def test_owner_isolation_and_read_token_is_not_management_authentication
    first, = identity
    second, = identity
    row = create(first)
    assert_equal [], json(request('GET', '/api/subscriptions', cookie: second))['subscriptions']
    [['PUT', '', { config: CONFIG }], ['POST', '/reset', {}], ['DELETE', '', {}]].each do |method, suffix, payload|
      response = request(method, "/api/subscriptions/#{row['id']}#{suffix}", payload, cookie: second)
      assert_equal '404', response.code
      unknown = request(method, "/api/subscriptions/#{'0' * 64}#{suffix}", payload, cookie: second)
      assert_equal unknown.body, response.body
    end
    token = row['url'].split('/').last
    assert_equal '401', request('GET', '/api/subscriptions', cookie: "mihomo_session=#{token}").code
    assert_equal '401', request('DELETE', "/api/subscriptions/#{row['id']}", cookie: "mihomo_session=#{token}").code
    assert_equal '404', request('POST', '/api/identity/recover', { recovery_code: token }).code
    assert_equal CONFIG, read_url(row['url']).body
  end

  def test_recovery_is_reusable_across_devices_until_explicit_reset
    first, code = identity
    row = create(first)
    # Malformed input is a 400 with a format hint; a well-formed but unknown code is a 404.
    ['../subscriptions.json', nil, {}, '<script>', code[0, 63], "#{code}0"].each do |invalid|
      assert_equal '400', request('POST', '/api/identity/recover', { recovery_code: invalid }).code
    end
    assert_equal '404', request('POST', '/api/identity/recover', { recovery_code: 'a' * 64 }).code
    # Copies from chats/notes/IMEs still identify the same reusable code.
    pasted = "恢复码：#{code[0, 32].upcase}\u200B \n#{code[32..].tr('0-9', '０-９')}\u00A0"
    assert_equal '200', request('POST', '/api/identity/recover', { recovery_code: pasted }).code
    response = request('POST', '/api/identity/recover', { recovery_code: code })
    assert_equal '200', response.code
    recovered = response['set-cookie'].split(';').first
    assert_nil json(response)['recovery_code']
    refute_equal first, recovered
    reused = request('POST', '/api/identity/recover', { recovery_code: code }, cookie: first)
    assert_equal '200', reused.code
    assert_nil reused['set-cookie']
    assert_nil json(reused)['recovery_code']
    third_response = request('POST', '/api/identity/recover', { recovery_code: code })
    assert_equal '200', third_response.code
    third = third_response['set-cookie'].split(';').first
    rotated = json(request('POST', '/api/identity/recovery', cookie: recovered))['recovery_code']
    assert_equal '404', request('POST', '/api/identity/recover', { recovery_code: code }, cookie: first).code
    assert_equal '200', request('POST', '/api/identity/recover', { recovery_code: rotated }).code
    stop_server
    start_server
    [first, recovered, third].each do |browser|
      assert_equal row, json(request('GET', '/api/subscriptions', cookie: browser))['subscriptions'].first
    end
    bytes = File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    [code, rotated, first.split('=').last, recovered.split('=').last, third.split('=').last].each { |secret| refute_includes bytes, secret }
    log = File.read(File.join(@directory, 'log'))
    [code, CONFIG, row['url']].each { |secret| refute_includes log, secret }
  end

  def test_csrf_cookie_headers_host_and_no_get_mutations
    response = request('POST', '/api/identity')
    assert_includes response['set-cookie'], 'HttpOnly'
    assert_includes response['set-cookie'], 'SameSite=Strict'
    refute_includes response['set-cookie'], '; Secure'
    browser = response['set-cookie'].split(';').first
    row = create(browser)
    original = File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    bad_headers = [{ 'Origin' => nil }, { 'Origin' => 'https://evil.example' }, { 'X-Mihomo-Request' => nil },
                   { 'Content-Type' => 'text/plain' }, { 'Host' => 'evil.example' }, { 'Sec-Fetch-Site' => 'cross-site' }]
    bad_headers.each do |headers|
      ['/api/identity', '/api/identity/recover', '/api/identity/recovery', '/api/subscriptions', "/api/subscriptions/#{row['id']}/reset"].each do |path|
        assert_equal '403', request('POST', path, {}, cookie: browser, headers: headers).code
        assert_equal original, File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
      end
    end
    ['/api/identity', '/api/identity/recovery', '/api/identity/recover', "/api/subscriptions/#{row['id']}/reset"].each do |path|
      refute_equal '200', request('GET', path, cookie: browser).code
      assert_equal original, File.binread(File.join(@directory, 'data/subscriptions.v2.sqlite3'))
    end
    assert_equal '404', request('GET', '/s/../../data/subscriptions.json').code
    assert_equal '404', request('GET', '/s/../../data/subscriptions.v2.sqlite3').code
    [read_url(row['url']), request('GET', '/api/subscriptions', cookie: browser)].each do |result|
      assert_equal 'private, no-store', result['cache-control']
      assert_equal 'no-referrer', result['referrer-policy']
      assert_equal 'nosniff', result['x-content-type-options']
      refute result['access-control-allow-origin']
    end
    forwarded = request('POST', '/api/subscriptions', { config: CONFIG }, cookie: browser,
                        headers: { 'X-Forwarded-Host' => 'evil.example', 'X-Forwarded-Proto' => 'https' })
    assert json(forwarded)['url'].start_with?(@origin)
  end

  def test_invalid_updates_and_oversize_body_do_not_change_snapshot
    browser, = identity
    row = create(browser)
    ['proxies: []', "rules: [", 'x' * (SubscriptionStore::MAX_CONFIG + 1), nil].each do |config|
      assert_equal '422', request('PUT', "/api/subscriptions/#{row['id']}", { config: config }, cookie: browser).code
      assert_equal CONFIG, read_url(row['url']).body
    end
    socket = TCPSocket.new('127.0.0.1', @port)
    socket.write("PUT /api/subscriptions/#{row['id']} HTTP/1.1\r\nHost: 127.0.0.1:#{@port}\r\nContent-Length: 999999999\r\n\r\n")
    # No body sent: size rejection must happen before a blocking read/allocation.
    assert IO.select([socket], nil, nil, 2)
    assert_match(/HTTP\/1.1 413/, socket.read)
    socket.close
    assert_equal CONFIG, read_url(row['url']).body
    socket = TCPSocket.new('127.0.0.1', @port)
    socket.write("GET / HTTP/1.1\r\nX-Large: #{'x' * 17_000}")
    assert_match(/HTTP\/1.1 431/, socket.gets)
    socket.close
  end

  def test_alias_mapping_key_is_rejected_without_blocking_reads_or_later_updates
    browser, = identity
    row = create(browser)
    payload = "#{CONFIG}a: &a [1]\n"
    12.times do |index|
      previous = index.zero? ? 'a' : "a#{index - 1}"
      payload << "a#{index}: &a#{index} [*#{previous}, *#{previous}]\n"
    end
    payload << "? *a11\n: value\n"
    response = request('PUT', "/api/subscriptions/#{row['id']}", { config: payload }, cookie: browser)
    assert_equal '422', response.code
    assert_equal CONFIG, read_url(row['url']).body
    assert_equal '200', request('GET', '/api/v1/health').code
    response = request('PUT', "/api/subscriptions/#{row['id']}", { config: CONFIG + "# valid update\n" }, cookie: browser)
    assert_equal '200', response.code
    assert_equal CONFIG + "# valid update\n", read_url(row['url']).body
  end

  def test_request_rate_ignores_forwarded_ip
    125.times do |index|
      result = request('GET', '/api/v1/health', headers: { 'X-Forwarded-For' => "192.0.2.#{index}" })
      if result.code == '429'
        assert_operator index, :<=, 120
        return
      end
    end
    flunk 'rate limit missing'
  end

  def test_partial_headers_time_out_and_server_remains_available
    socket = TCPSocket.new('127.0.0.1', @port)
    socket.write('GET / HTTP/1.1')
    assert IO.select([socket], nil, nil, 7)
    assert_match(/HTTP\/1.1 408/, socket.read)
    socket.close
    assert_equal '200', request('GET', '/api/v1/health').code
  end

  def test_https_canonical_origin_sets_secure_cookie_without_trusting_forwarded_headers
    stop_server
    @origin = 'https://subscriptions.example.test'
    start_server
    response = request('POST', '/api/identity', headers: { 'Host' => 'subscriptions.example.test', 'X-Forwarded-Proto' => 'http' })
    assert_equal '200', response.code
    assert_includes response['set-cookie'], '; Secure'
    browser = response['set-cookie'].split(';').first
    response = request('POST', '/api/subscriptions', { config: CONFIG }, cookie: browser,
                       headers: { 'Host' => 'subscriptions.example.test', 'X-Forwarded-Host' => 'evil.example' })
    assert_equal '201', response.code
    assert json(response)['url'].start_with?('https://subscriptions.example.test/s/')
  end

  def test_legacy_credentials_are_rejected_and_plaintext_backup_is_not_imported
    stop_server
    directory = File.join(@directory, 'data')
    FileUtils.remove_entry(directory)
    FileUtils.mkdir_p(directory)
    session, code, owner, id, token = Array.new(5) { SecureRandom.hex(32) }
    legacy = JSON.generate('version' => 1,
      'owners' => { owner => { 'session_hash' => Digest::SHA256.hexdigest(session), 'recovery_hash' => Digest::SHA256.hexdigest(code) } },
      'subscriptions' => { id => { 'owner' => owner, 'token' => token, 'config' => CONFIG, 'name' => '旧配置', 'updated_at' => '2024-01-01T00:00:00Z' } })
    File.write(File.join(directory, 'subscriptions.json'), legacy)
    File.write(File.join(directory, 'subscriptions.lock'), '')
    start_server
    browser = "mihomo_session=#{session}"
    assert_equal '404', read_url("#{@origin}/s/#{token}").code
    assert_equal '401', request('GET', '/api/subscriptions', cookie: browser).code
    assert_equal '404', request('POST', '/api/identity/recover', { recovery_code: code }).code
    response = request('POST', '/api/identity', {}, cookie: browser)
    assert_equal '200', response.code
    refute_equal code, json(response)['recovery_code']
    fresh = response['set-cookie'].split(';').first
    assert_empty json(request('GET', '/api/subscriptions', cookie: fresh))['subscriptions']
    row = create(fresh)
    stop_server
    start_server
    assert_equal CONFIG, read_url(row['url']).body
    assert_equal '401', request('GET', '/api/subscriptions', cookie: browser).code
    assert_equal legacy, File.read(File.join(directory, 'subscriptions.json'))
    refute_includes File.binread(File.join(directory, SubscriptionStore::DATABASE)), token
  end

  def test_corrupt_store_fails_closed_without_error_echo_or_replacement
    browser, = identity
    row = create(browser)
    path = File.join(@directory, 'data/subscriptions.v2.sqlite3')
    File.write(path, 'corrupt-secret-test-only')
    response = read_url(row['url'])
    assert_equal '503', response.code
    refute_includes response.body, 'corrupt-secret-test-only'
    assert_equal '503', request('POST', '/api/identity').code
    assert_equal 'corrupt-secret-test-only', File.read(path)
  end

  def test_unwritable_store_rejects_update_without_altering_existing_snapshot
    browser, = identity
    row = create(browser)
    directory = File.join(@directory, 'data')
    skip 'root bypasses filesystem write permissions' if Process.uid.zero?
    File.chmod(0o500, directory)
    begin
      assert_equal '503', request('PUT', "/api/subscriptions/#{row['id']}", { config: CONFIG + "# new\n" }, cookie: browser).code
      assert_equal CONFIG, read_url(row['url']).body
    ensure
      File.chmod(0o700, directory)
    end
  end

  def test_subscription_download_uses_configured_name_and_updates_on_rename
    browser, = identity
    created = request('POST', '/api/subscriptions', { name: '家里电脑', config: CONFIG }, cookie: browser)
    assert_equal '201', created.code
    row = json(created)
    response = read_url(row['url'])
    assert_equal '200', response.code
    assert_equal CONFIG, response.body
    assert_equal %(attachment; filename="config.yaml"; filename*=UTF-8''%E5%AE%B6%E9%87%8C%E7%94%B5%E8%84%91.yaml),
                 response['content-disposition']

    renamed = request('PATCH', "/api/subscriptions/#{row['id']}", { name: 'home-pc' }, cookie: browser)
    assert_equal '200', renamed.code
    assert_equal %(attachment; filename="home-pc.yaml"; filename*=UTF-8''home-pc.yaml),
                 read_url(row['url'])['content-disposition']

    request('PATCH', "/api/subscriptions/#{row['id']}", { name: 'office.yml' }, cookie: browser)
    assert_equal %(attachment; filename="office.yml"; filename*=UTF-8''office.yml),
                 read_url(row['url'])['content-disposition']

    request('PATCH', "/api/subscriptions/#{row['id']}", { name: 'a/b:"c"*?' }, cookie: browser)
    disposition = read_url(row['url'])['content-disposition']
    assert_equal %(attachment; filename="a-b-c.yaml"; filename*=UTF-8''a-b-c.yaml), disposition
  end

  def test_sync_all_templates_rerenders_sources_preserves_urls_and_secrets_and_isolates_failures
    browser, = identity
    other_browser, = identity

    # 1) Requires authenticated session & CSRF header.
    assert_equal '401', request('POST', '/api/subscriptions/sync-template', {}).code
    assert_equal '403', request('POST', '/api/subscriptions/sync-template', {}, cookie: browser, headers: { 'Origin' => 'https://evil.example' }).code

    # 2) Create:
    # - sub_with_secret: source omits web_secret, old snapshot has custom secret & stale config
    # - sub_explicit_secret: source specifies web_secret
    # - sub_legacy: no saved source
    # - sub_broken: invalid source (must not overwrite its working snapshot or block others)
    # - other_owner_sub: belongs to another owner (must not be touched)
    stale_config = "mixed-port: 1111\nsecret: keep-this-secret\nproxy-groups: []\nrules: []\n"
    sub1 = json(request('POST', '/api/subscriptions', { name: '家宽', config: stale_config, source: "port: 7895\n" }, cookie: browser))
    sub2 = json(request('POST', '/api/subscriptions', { name: '公司', config: CONFIG, source: "port: 7896\nweb_secret: explicit-secret\n" }, cookie: browser))
    sub_legacy = json(request('POST', '/api/subscriptions', { name: '旧快照', config: CONFIG }, cookie: browser))
    sub_broken = json(request('POST', '/api/subscriptions', { name: '损坏源', config: CONFIG, source: "group_mode: invalid_mode\n" }, cookie: browser))
    other_sub = json(request('POST', '/api/subscriptions', { name: '他人配置', config: stale_config, source: "port: 7899\n" }, cookie: other_browser))

    response = request('POST', '/api/subscriptions/sync-template', {}, cookie: browser)
    assert_equal '200', response.code, response.body
    result = json(response)
    assert_equal %w[家宽 公司], result.fetch('updated').map { |item| item['name'] }
    assert_equal %w[旧快照], result.fetch('skipped').map { |item| item['name'] }
    assert_equal %w[损坏源], result.fetch('failed').map { |item| item['name'] }
    assert_equal 4, result.fetch('subscriptions').size

    # URLs and original source text stay intact; rendered configs now match latest template!
    refreshed1 = Psych.safe_load(read_url(sub1['url']).body, aliases: true)
    assert_equal 7895, refreshed1['mixed-port']
    assert_equal 'keep-this-secret', refreshed1['secret']
    assert_includes refreshed1['proxy-groups'].map { |g| g['name'] }, 'ai'
    assert_equal "port: 7895\n", json(request('GET', "/api/subscriptions/#{sub1['id']}/source", cookie: browser))['source']

    refreshed2 = Psych.safe_load(read_url(sub2['url']).body, aliases: true)
    assert_equal 7896, refreshed2['mixed-port']
    assert_equal 'explicit-secret', refreshed2['secret']

    # Legacy and broken subscriptions keep their previous working snapshots untouched.
    assert_equal CONFIG, read_url(sub_legacy['url']).body
    assert_equal CONFIG, read_url(sub_broken['url']).body

    # Other owner's subscription is completely untouched.
    assert_equal stale_config, read_url(other_sub['url']).body
  end

  def test_legacy_transient_cache_is_bounded_and_apis_still_work
    ids = 33.times.map do
      response = request('POST', '/api/v1/configs', { values: { proxy_providers: [], local_proxies: [] } })
      assert_equal '201', response.code
      json(response)['id']
    end
    refute_equal '200', request('GET', "/api/v1/configs/#{ids.first}").code
    assert_equal '200', request('GET', "/api/v1/configs/#{ids.last}/download").code
  end
end
