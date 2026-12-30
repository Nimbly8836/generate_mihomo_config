# frozen_string_literal: true

# Integration checks against an already running Web service (no real subscriptions).
require 'json'
require 'minitest/autorun'
require 'net/http'
require 'psych'

class WebSmokeTest < Minitest::Test
  BASE = URI(ENV.fetch('WEB_BASE_URL', 'http://127.0.0.1:4567'))

  def request(path, payload = nil)
    http = Net::HTTP.new(BASE.host, BASE.port, nil)
    http.use_ssl = BASE.scheme == 'https'
    http.open_timeout = 5
    http.read_timeout = 15
    message = payload ? Net::HTTP::Post.new(path) : Net::HTTP::Get.new(path)
    if payload
      message['Content-Type'] = 'application/json'
      message.body = JSON.generate(payload)
    end
    http.request(message)
  end

  def test_health_and_homepage
    health = request('/api/v1/health')
    assert_equal '200', health.code
    assert_equal 'ok', JSON.parse(health.body).fetch('status')
    homepage = request('/')
    assert_equal '200', homepage.code
    assert_includes homepage.body, 'name="ip4p"'
  end

  def test_browser_tab_favicon_is_linked_and_served
    homepage = request('/')
    assert_includes homepage.body, '<link rel="icon" type="image/svg+xml" href="/favicon.svg">'
    assert_includes homepage.body, '<script src="/theme.js"></script>'
    icon = request('/favicon.svg')
    assert_equal '200', icon.code
    assert_equal 'image/svg+xml; charset=utf-8', icon.fetch('content-type')
    assert_equal 'nosniff', icon.fetch('x-content-type-options')
    expected = File.binread(File.expand_path('../web/favicon.svg', __dir__))
    assert_equal expected, icon.body.b
    theme_js = request('/theme.js')
    assert_equal '200', theme_js.code
    assert_equal 'text/javascript; charset=utf-8', theme_js.fetch('content-type')
    assert_includes theme_js.body, 'ThemeController'
  end

  def test_public_reference_matches_repository_example_and_generates
    response = request('/examples/values.yaml')
    assert_equal '200', response.code
    expected = File.binread(File.expand_path('../config-values.example.yaml', __dir__))
    assert_equal expected, response.body.b
    values = response.body.dup.force_encoding(Encoding::UTF_8)
    assert values.valid_encoding?
    %w[proxy_providers config_overrides wireguard custom_rule_providers local_rules].each do |key|
      assert values.include?("#{key}:"), "missing reference section #{key}"
    end
    generated = request('/api/generate', 'values' => values)
    assert_equal '200', generated.code
    config = Psych.safe_load(JSON.parse(generated.body).fetch('config'), aliases: true)
    assert_equal 7890, config.fetch('mixed-port')
  end

  def test_yaml_editor_assets_are_available_locally
    assets = {
      'codemirror.js' => 'text/javascript', 'yaml.js' => 'text/javascript',
      'codemirror.css' => 'text/css', 'LICENSE' => 'text/plain'
    }
    assets.each do |name, content_type|
      response = request("/assets/codemirror/#{name}")
      assert_equal '200', response.code, name
      assert response.fetch('content-type').start_with?(content_type), name
      assert_equal 'nosniff', response.fetch('x-content-type-options')
      expected = File.binread(File.expand_path("../web/vendor/codemirror/#{name}", __dir__))
      assert_equal expected, response.body.b, name
    end
  end

  def test_monaco_editor_assets_are_available_locally
    assets = {
      '/assets/monaco/editor.js' => ['text/javascript', 'web/vendor/monaco/editor.js'],
      '/assets/monaco/editor.css' => ['text/css', 'web/vendor/monaco/editor.css'],
      '/assets/monaco/assets/editor.worker.js' => ['text/javascript', 'web/vendor/monaco/assets/editor.worker.js'],
      '/assets/monaco/assets/yaml.worker.js' => ['text/javascript', 'web/vendor/monaco/assets/yaml.worker.js'],
      '/assets/monaco/meta-json-schema.json' => ['application/json', 'web/meta-json-schema.json']
    }
    assets.each do |path, (content_type, relative_file)|
      response = request(path)
      assert_equal '200', response.code, path
      assert response.fetch('content-type').start_with?(content_type), path
      assert_equal 'nosniff', response.fetch('x-content-type-options'), path
      assert_includes response.fetch('cache-control'), 'public', path
      assert response['etag'], path
      expected = File.binread(File.expand_path("../#{relative_file}", __dir__))
      assert_equal expected, response.body.b, path
    end

    # Conditional request with ETag returns 304 Not Modified without resending payload.
    first = request('/assets/monaco/editor.js')
    etag = first.fetch('etag')
    http = Net::HTTP.new(BASE.host, BASE.port, nil)
    http.use_ssl = BASE.scheme == 'https'
    req = Net::HTTP::Get.new('/assets/monaco/editor.js')
    req['If-None-Match'] = etag
    cached = http.request(req)
    assert_equal '304', cached.code
    assert_equal '', cached.body.to_s
    # Verify local IBM Plex font assets are served without external CDN dependencies.
    %w[
      /assets/fonts/ibm-plex-sans-400.woff2
      /assets/fonts/ibm-plex-sans-sc-400.woff2
      /assets/fonts/ibm-plex-mono-400.woff2
    ].each do |font_path|
      font_res = request(font_path)
      assert_equal '200', font_res.code, font_path
      assert_equal 'font/woff2', font_res.fetch('content-type'), font_path
      assert_equal 'nosniff', font_res.fetch('x-content-type-options'), font_path
      assert font_res.body.b.start_with?('wOF2'.b), font_path
    end
  end

  # Worker URLs are compiled into editor.js; a path mismatch silently disables YAML diagnostics.
  def test_worker_urls_compiled_into_editor_bundle_are_served
    bundle = File.read(File.expand_path('../web/vendor/monaco/editor.js', __dir__))
    workers = bundle.scan(/new Worker\("([^"]+)"/).flatten.uniq
    assert_equal 2, workers.length, workers.inspect
    workers.each do |path|
      response = request(path)
      assert_equal '200', response.code, path
      assert response.fetch('content-type').start_with?('text/javascript'), path
    end
  end

  def test_unlisted_file_paths_are_not_served
    ['/config-values.yaml', '/examples/config-values-phone-wg.yaml',
     '/assets/codemirror/../../config-values.yaml', '/assets/monaco/../meta-json-schema.json', '/examples/../config-values.yaml'].each do |path|
      assert_equal '404', request(path).code, path
    end
  end

  def test_failover_generation_includes_ordered_pools_and_extra_fake_ip_filters
    response = request('/api/generate', 'values' => {
      'web_secret' => 'smoke-test-only',
      'proxy_providers' => [{ 'name' => 'airport', 'url' => 'https://example.com/nodes.yaml' }],
      'local_proxies' => [{ 'name' => 'own', 'type' => 'http', 'server' => '127.0.0.1', 'port' => 12345 }],
      'failover' => { 'primary' => ['airport'], 'backup_nodes' => ['own'] },
      'fake_ip_filter' => ['smoke.example']
    })
    assert_equal '200', response.code
    result = JSON.parse(response.body)
    config = Psych.safe_load(result.fetch('config'), aliases: true)
    groups = config.fetch('proxy-groups').to_h { |group| [group['name'], group] }
    assert_equal %w[failover_primary failover_backup], groups['failover']['proxies']
    assert_equal ['own'], groups['failover_backup']['proxies']
    assert_equal 'REJECT', groups['failover']['empty-fallback']
    assert_equal '204', config['proxy-providers']['airport']['health-check']['expected-status']
    assert_equal 30, config['proxy-providers']['airport']['health-check']['interval']
    assert_includes config['dns']['fake-ip-filter'], 'smoke.example'
    assert_equal ['own'], Psych.safe_load(result.fetch('source'))['failover']['backup_nodes']
  end

  def test_form_api_applies_ip4p_override
    response = request('/api/generate', 'values' => {
                         'proxy_providers' => [], 'local_proxies' => [], 'web_secret' => 'smoke-test-only',
                         'config_overrides' => { 'experimental' => { 'dialer-ip4p-convert' => true } }
                       })
    assert_equal '200', response.code
    config = Psych.safe_load(JSON.parse(response.body).fetch('config'), aliases: true)
    assert_equal true, config.fetch('experimental').fetch('dialer-ip4p-convert')
  end

  def test_versioned_api_generates_wireguard_and_downloads_result
    values = {
      'proxy_providers' => [], 'local_proxies' => [], 'web_secret' => 'smoke-test-only',
      'wireguard' => [{
        'name' => 'office', 'server' => '192.0.2.10', 'port' => 51_820, 'ip' => '10.7.0.2',
        'private-key' => ["\x01" * 32].pack('m0'), 'public-key' => ["\x02" * 32].pack('m0'),
        'allowed-ips' => ['10.7.0.0/24']
      }]
    }
    response = request('/api/v1/configs', 'values' => values)
    assert_equal '201', response.code
    created = JSON.parse(response.body)
    config = Psych.safe_load(created.fetch('config'), aliases: true)
    assert_includes config.fetch('rules'), 'IP-CIDR,10.7.0.0/24,wg_office,no-resolve'
    resource = request(response.fetch('location'))
    assert_equal '200', resource.code
    assert_equal created.fetch('config'), JSON.parse(resource.body).fetch('config')
    download = request(created.fetch('download_url'))
    assert_equal '200', download.code
    assert_includes download.fetch('content-disposition'), 'config.yaml'
    # Net::HTTP exposes attachment bytes as binary, while JSON decodes UTF-8.
    assert_equal created.fetch('config').b, download.body.b
  end

  def test_yaml_quick_provider_creates_a_group_and_preserves_source
    yaml = Psych.dump('web_secret' => 'smoke-test-only', 'group_rules' => {
      'sports' => { 'providers' => [{ 'name' => 'sports_rules', 'url' => 'https://example.com/sports.mrs',
                                    'behavior' => 'domain', 'format' => 'mrs' }] }
    })
    response = request('/api/generate', 'values' => yaml)
    assert_equal '200', response.code
    result = JSON.parse(response.body)
    assert_equal yaml, result.fetch('source')
    config = Psych.safe_load(result.fetch('config'), aliases: true)
    assert_includes config.fetch('rules'), 'RULE-SET,sports_rules,sports'
    group = config.fetch('proxy-groups').find { |g| g['name'] == 'sports' }
    assert_equal %w[proxy hk jp tw sg us kr eu others DIRECT], group.fetch('proxies')
    assert_equal 'DIRECT', config.fetch('rule-providers').fetch('sports_rules').fetch('proxy')
  end

  def test_encrypted_subscription_identity_publish_recover_and_source_in_runtime_image
    http = Net::HTTP.new(BASE.host, BASE.port, nil)
    http.open_timeout = 5
    http.read_timeout = 15
    post = lambda do |path, payload, cookie = nil|
      message = Net::HTTP::Post.new(path)
      message['Content-Type'] = 'application/json'
      message['Origin'] = BASE.to_s.delete_suffix('/')
      message['X-Mihomo-Request'] = '1'
      message['Cookie'] = cookie if cookie
      message.body = JSON.generate(payload)
      http.request(message)
    end
    identity = post.call('/api/identity', {})
    assert_equal '200', identity.code
    code = JSON.parse(identity.body).fetch('recovery_code')
    cookie = identity.fetch('set-cookie').split(';').first
    config = "secret: smoke-private\nproxy-groups: []\nrules: []\n"
    source = "proxy_providers: []\n# smoke-source-private\n"
    published = post.call('/api/subscriptions', { 'config' => config, 'source' => source, 'name' => 'smoke-private-name' }, cookie)
    assert_equal '201', published.code
    row = JSON.parse(published.body)
    assert_equal config, request(URI(row.fetch('url')).path).body
    recovery = post.call('/api/identity/recover', { 'recovery_code' => code })
    assert_equal '200', recovery.code
    second = recovery.fetch('set-cookie').split(';').first
    source_path = "/api/subscriptions/#{row.fetch('id')}/source"
    unauthenticated = request(source_path)
    assert_equal '401', unauthenticated.code
    message = Net::HTTP::Get.new(source_path)
    message['Cookie'] = second
    loaded = http.request(message)
    assert_equal '200', loaded.code
    assert_equal source, JSON.parse(loaded.body).fetch('source')
  end

  def test_dns_split_default_and_disabled_settings_via_generate_api
    [nil, false].each do |split|
      values = { 'web_secret' => 'test-only' }
      values['dns_split_cn_foreign'] = split unless split.nil?
      response = request('/api/generate', 'values' => values)
      assert_equal '200', response.code
      config = Psych.safe_load(JSON.parse(response.body).fetch('config'), aliases: true)
      dns = config.fetch('dns')
      assert_equal split != false, dns.fetch('nameserver').all? { |url| url.end_with?('#proxy') }
      assert_equal split != false, dns.fetch('nameserver-policy').key?('rule-set:cn')
      assert_equal ['rcode://success'], dns.fetch('nameserver-policy').fetch('rule-set:private')
      assert dns.fetch('proxy-server-nameserver').all? { |url| url.end_with?('#DIRECT') }
      refute dns.key?('fallback')
      refute dns.key?('fallback-filter')
      refute config.fetch('tun').key?('inet6')
      assert_equal ['fdfe:dcba:9876::1/126'], config.fetch('tun').fetch('inet6-address')
    end
  end

  def test_dns_mode_doh_ip_and_system_via_generate_api
    {
      'doh_ip' => {
        default_ns: [
          'https://1.12.12.12/dns-query',
          'https://120.53.53.53/dns-query',
          'https://223.5.5.5/dns-query',
          'https://223.6.6.6/dns-query'
        ],
        domestic: [
          'https://1.12.12.12/dns-query#DIRECT',
          'https://120.53.53.53/dns-query#DIRECT',
          'https://223.5.5.5/dns-query#DIRECT',
          'https://223.6.6.6/dns-query#DIRECT'
        ]
      },
      'system' => {
        default_ns: ['system'],
        domestic: ['system']
      }
    }.each do |mode, expected|
      response = request('/api/generate', 'values' => { 'dns_mode' => mode, 'web_secret' => 'test-only' })
      assert_equal '200', response.code
      dns = Psych.safe_load(JSON.parse(response.body).fetch('config'), aliases: true).fetch('dns')
      assert_equal expected[:default_ns], dns.fetch('default-nameserver')
      assert_equal expected[:domestic], dns.fetch('proxy-server-nameserver')
      assert_equal expected[:domestic], dns.fetch('direct-nameserver')
      assert_equal expected[:domestic], dns.fetch('nameserver-policy').fetch('rule-set:cn')
      assert_equal [
        'https://1.1.1.1/dns-query#proxy',
        'https://1.0.0.1/dns-query#proxy',
        'https://8.8.8.8/dns-query#proxy',
        'https://8.8.4.4/dns-query#proxy'
      ], dns.fetch('nameserver')
    end

    invalid = request('/api/generate', 'values' => { 'dns_mode' => 'bad', 'web_secret' => 'test-only' })
    assert_equal '422', invalid.code
  end

  def test_ai_ipv4_dns_preserves_ipv6_via_generate_api
    values = { 'ai_ipv4_only' => true, 'web_secret' => 'test-only',
               'config_overrides' => { 'ipv6' => true, 'dns' => { 'ipv6' => true } } }
    response = request('/api/generate', 'values' => values)
    assert_equal '200', response.code
    config = Psych.safe_load(JSON.parse(response.body).fetch('config'), aliases: true)
    key = 'rule-set:openai_domain,claude_domain,gemini_domain,copilot_domain,ai_domain'
    assert_equal true, config.fetch('ipv6')
    assert_equal true, config.fetch('dns').fetch('ipv6')
    assert_includes config.fetch('dns').fetch('fake-ip-filter'), key
    assert_includes config.fetch('dns').fetch('nameserver-policy').fetch(key).first, 'disable-ipv6=true'
    assert_includes config.fetch('rules'),
                    'AND,((IP-CIDR6,::/0,no-resolve),(OR,((RULE-SET,openai_domain),(RULE-SET,claude_domain),(RULE-SET,gemini_domain),(RULE-SET,copilot_domain),(RULE-SET,ai_domain)))),REJECT'
  end

  def test_yaml_input_retains_explicit_false
    yaml = Psych.dump('proxy_providers' => [], 'local_proxies' => [], 'web_secret' => 'smoke-test-only',
                      'config_overrides' => { 'experimental' => { 'dialer-ip4p-convert' => false } })
    response = request('/api/generate', 'values' => yaml)
    assert_equal '200', response.code
    config = Psych.safe_load(JSON.parse(response.body).fetch('config'), aliases: true)
    assert_equal false, config.fetch('experimental').fetch('dialer-ip4p-convert')
  end
end
