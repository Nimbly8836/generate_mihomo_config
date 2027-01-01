# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'timeout'
require 'tmpdir'
require 'yaml'

class GenerateMihomoConfigTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  GENERATOR = File.join(ROOT, 'generate_mihomo_config.rb')
  TEMPLATE = File.join(ROOT, 'config-template.yaml.erb')
  REGION_GROUP_NAMES = %w[
    hk
    jp
    tw
    us
    sg
    kr
    eu
    others
  ].freeze
  PROVIDER_GROUP_NAMES = (REGION_GROUP_NAMES.flat_map { |name| [name, "#{name}_auto"] } + %w[all_nodes]).freeze
  ROUTING_GROUP_NAMES = %w[
    default
    ai
    game
    media
    chat
    dev
    cloud
    download
    adult
    china
    other
    bahamut
    apple
    apple_download
    final
  ].freeze
  MIHOMO_VALIDATION_TIMEOUT = 120
  MIHOMO_TERMINATION_TIMEOUT = 5
  MIHOMO_READER_TIMEOUT = 5
  SUITE_HOME = Dir.mktmpdir('mihomo-test-home')

  Minitest.after_run do
    FileUtils.remove_entry_secure(SUITE_HOME) if File.exist?(SUITE_HOME)
  end

  def with_generated_config(values)
    Dir.mktmpdir('mihomo-generator-test') do |directory|
      values_path = File.join(directory, 'values.yaml')
      output_path = File.join(directory, 'config.yaml')
      File.write(values_path, YAML.dump(values))

      stdout, stderr, status = Open3.capture3(
        RbConfig.ruby,
        GENERATOR,
        '--values', values_path,
        '--template', TEMPLATE,
        '--output', output_path
      )

      assert status.success?, "generator failed:\n#{stdout}\n#{stderr}"
      config = YAML.safe_load_file(output_path, permitted_classes: [], aliases: true)
      yield config, output_path
    end
  end

  def proxy_group(config, name)
    config.fetch('proxy-groups').find { |group| group.fetch('name') == name } ||
      flunk("missing proxy group #{name}")
  end

  def handwritten_proxy(name: 'handwritten', extra: {})
    {
      'name' => name,
      'type' => 'ss',
      'server' => '127.0.0.1',
      'port' => 8388,
      'cipher' => 'aes-128-gcm',
      'password' => 'test-password'
    }.merge(extra)
  end

  def provider_present_values
    {
      'proxy_providers' => [
        {
          'name' => 'remote_provider',
          'url' => 'https://example.com/subscription.yaml'
        }
      ],
      'local_proxies' => [handwritten_proxy],
      'local_rules' => []
    }
  end

  def test_failover_is_opt_in_and_empty_settings_preserve_output
    values = provider_present_values.merge('web_secret' => 'test-only')
    original = nil
    with_generated_config(values) { |_config, path| original = File.read(path) }
    with_generated_config(values.merge('failover' => {})) do |config, path|
      assert_equal original, File.read(path)
      refute config['proxy-groups'].any? { |group| group['name'] == 'failover' }
    end
  end

  def test_failover_prioritizes_all_airport_sources_then_only_explicit_local_nodes
    %w[simple detailed].each do |mode|
      values = provider_present_values.merge('group_mode' => mode, 'wireguard' => [wireguard_entry],
        'failover' => { 'primary' => ['remote_provider'], 'backup_nodes' => ['handwritten'] })
      values['proxy_providers'] += [
        { 'name' => 'remote_provider', 'url' => 'https://example.com/second.yaml' },
        { 'name' => 'unselected', 'url' => 'https://example.com/third.yaml' }
      ]
      with_generated_config(values) do |config, path|
        group = proxy_group(config, 'failover')
        assert_equal 'fallback', group['type']
        assert_equal %w[failover_primary failover_backup], group['proxies']
        assert_equal %w[remote_provider remote_provider__2], proxy_group(config, 'failover_primary')['use']
        assert_equal ['handwritten'], proxy_group(config, 'failover_backup')['proxies']
        %w[failover failover_primary failover_backup].each do |name|
          pool = proxy_group(config, name)
          assert_equal 'REJECT', pool['empty-fallback']
          assert_equal '204', pool['expected-status']
          assert_equal 30, pool['interval']
          assert_equal 5000, pool['timeout']
          assert_equal false, pool['lazy']
          assert_equal 2, pool['max-failed-times']
          refute_includes Array(pool['proxies']), 'DIRECT'
          refute_includes Array(pool['proxies']), 'wg_office_node'
        end
        assert_equal true, proxy_group(config, 'failover_primary')['hidden']
        assert_equal true, proxy_group(config, 'failover_backup')['hidden']
        %w[remote_provider remote_provider__2].each do |name|
          health = config['proxy-providers'][name]['health-check']
          assert_equal 30, health['interval']
          assert_equal false, health['lazy']
          assert_equal '204', health['expected-status']
          assert_equal 'https://www.google.com/generate_204', health['url']
        end
        assert_equal 300, config['proxy-providers']['unselected']['health-check']['interval']
        assert_equal 300, config['provider_defaults']['health-check']['interval']
        %w[default proxy final].each { |name| assert_includes proxy_group(config, name)['proxies'], 'failover' }
        assert_equal 'all_nodes', proxy_group(config, 'proxy')['proxies'].first
        assert_equal 'DIRECT', proxy_group(config, 'final')['proxies'].first
        %w[my_proxy hk hk_auto all_nodes].each { |name| refute_includes Array(proxy_group(config, name)['proxies']), 'failover' }
        assert_mihomo_valid(path) if mihomo_available?
      end
    end
  end

  def test_failover_backup_subscriptions_and_custom_checks_override_provider_health
    values = provider_present_values.merge('failover' => {
      'primary' => ['remote_provider'], 'backup' => ['self_hosted'],
      'url' => 'https://example.com/check', 'expected_status' => 200, 'interval' => 45, 'timeout' => 3000
    })
    values['proxy_providers'] << { 'name' => 'self_hosted', 'url' => 'https://example.com/self.yaml',
                                  'health-check' => { 'enable' => false, 'interval' => 900, 'lazy' => true } }
    with_generated_config(values) do |config, path|
      assert_equal ['self_hosted'], proxy_group(config, 'failover_backup')['use']
      refute proxy_group(config, 'failover_backup').key?('proxies')
      health = config['proxy-providers']['self_hosted']['health-check']
      assert_equal true, health['enable']
      assert_equal '200', health['expected-status']
      assert_equal 45, health['interval']
      assert_equal 3000, health['timeout']
      assert_equal false, health['lazy']
      assert_mihomo_valid(path) if mihomo_available?
    end
  end

  def test_failover_rejects_invalid_settings_and_reserved_names_without_overwriting_output
    valid = { 'primary' => ['remote_provider'], 'backup_nodes' => ['handwritten'] }
    invalid = [false, [], 'invalid', { 'primary' => ['remote_provider'] },
               valid.merge('primary' => []), valid.merge('primary' => 'remote_provider'),
               valid.merge('primary' => ['missing']), valid.merge('backup' => ['remote_provider']),
               valid.merge('backup_nodes' => ['my_proxy']), valid.merge('backup_nodes' => ['DIRECT']),
               valid.merge('backup_nodes' => ['wg_office_node']), valid.merge('interval' => 0),
               valid.merge('interval' => '30'), valid.merge('timeout' => 0),
               valid.merge('expected_status' => 600), valid.merge('expected_status' => '204'),
               valid.merge('url' => 'file:///tmp/secret'), valid.merge('url' => 'https://user:secret@example.com'),
               valid.merge('url' => 'https://example.com/#fragment'), valid.merge('url' => 1),
               valid.merge('unknown' => true)]
    cases = invalid.map { |setting| provider_present_values.merge('failover' => setting) }
    %w[failover failover_primary failover_backup].each do |name|
      cases << provider_present_values.merge('failover' => valid, 'local_proxy_groups' => [{ 'name' => name, 'type' => 'select', 'proxies' => ['DIRECT'] }])
      cases << provider_present_values.merge('failover' => valid, 'group_providers' => { name => ['remote_provider'] })
    end
    cases << provider_present_values.merge('failover' => valid, 'local_proxies' => [handwritten_proxy(extra: { 'dialer-proxy' => 'proxy' })])
    cases << provider_present_values.merge('failover' => valid, 'local_proxies' => [handwritten_proxy(extra: { 'type' => 'direct' })])
    cases.each do |values|
      Dir.mktmpdir('mihomo-invalid-failover') do |directory|
        input, output = File.join(directory, 'values.yaml'), File.join(directory, 'config.yaml')
        File.write(input, YAML.dump(values))
        File.write(output, 'existing-config')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'failover'
        refute_includes stderr, 'user:secret'
        assert_equal 'existing-config', File.read(output)
      end
    end
  end

  def test_failover_and_group_mapping_keep_appended_fake_ip_filters_valid
    [{}, { 'my_proxy' => ['remote_provider'] }].each do |mapping|
      values = provider_present_values.merge('failover' => { 'primary' => ['remote_provider'], 'backup_nodes' => ['handwritten'] },
        'group_providers' => mapping, 'fake_ip_filter' => ['review.example'])
      with_generated_config(values) do |config, path|
        assert_includes config['dns']['fake-ip-filter'], 'review.example'
        assert_includes config['dns']['fake-ip-filter'], '*.lan'
        %w[failover failover_primary failover_backup].each { |name| assert_includes proxy_group(config, 'final')['proxies'], name }
        assert_mihomo_valid(path) if mihomo_available?
      end
      values['config_overrides'] = { 'dns' => { 'fake-ip-filter' => [] } }
      with_generated_config(values) { |config, _path| assert_empty config['dns']['fake-ip-filter'] }
    end
  end

  def test_final_overrides_still_take_precedence_over_failover
    overrides = { 'proxy-groups' => [{ 'name' => 'custom', 'type' => 'select', 'proxies' => ['DIRECT'] }], 'rules' => ['MATCH,custom'] }
    values = provider_present_values.merge('failover' => { 'primary' => ['remote_provider'], 'backup_nodes' => ['handwritten'] }, 'config_overrides' => overrides)
    with_generated_config(values) do |config, path|
      assert_equal overrides['proxy-groups'], config['proxy-groups']
      assert_equal overrides['rules'], config['rules']
      assert_mihomo_valid(path) if mihomo_available?
    end
  end

  def empty_provider_values(local_proxies)
    {
      'proxy_providers' => [],
      'local_proxies' => local_proxies,
      'local_rules' => []
    }
  end

  def directly_referencing_groups(config, proxy_name)
    config.fetch('proxy-groups').filter_map do |group|
      group.fetch('name') if Array(group['proxies']).include?(proxy_name)
    end
  end

  def mihomo_available?
    system('command -v mihomo >/dev/null 2>&1')
  end

  def assert_mihomo_valid(output_path)
    stdout = +''
    stderr = +''
    status = nil
    timed_out = false
    cleanup_failure = nil
    readers = []
    reader_errors = []

    stdin, stdout_pipe, stderr_pipe, wait_thr = Open3.popen3(
      'mihomo', '-d', SUITE_HOME, '-t', '-f', output_path,
      pgroup: true
    )
    pipes = [stdin, stdout_pipe, stderr_pipe]
    signal_group = lambda do |signal|
      Process.kill(signal, -wait_thr.pid)
    rescue Errno::ESRCH
      nil
    end
    group_alive = lambda do
      Process.kill(0, -wait_thr.pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    begin
      stdin.close
      readers = [[stdout_pipe, stdout], [stderr_pipe, stderr]].map.with_index do |(pipe, output), index|
        Thread.new do
          loop { output << pipe.readpartial(16 * 1024) }
        rescue EOFError
          nil
        rescue IOError => e
          reader_errors[index] = e unless pipe.closed?
        end
      end

      status = Timeout.timeout(MIHOMO_VALIDATION_TIMEOUT) { wait_thr.value }
    rescue Timeout::Error
      timed_out = true
      signal_group.call('TERM')

      begin
        status = Timeout.timeout(MIHOMO_TERMINATION_TIMEOUT) { wait_thr.value }
      rescue Timeout::Error
        nil
      end

      signal_group.call('KILL') if group_alive.call

      if wait_thr.alive?
        begin
          status = Timeout.timeout(MIHOMO_TERMINATION_TIMEOUT) { wait_thr.value }
        rescue Timeout::Error
          cleanup_failure = 'Mihomo did not exit after KILL'
        end
      end
    ensure
      if wait_thr&.alive?
        signal_group.call('KILL')
        begin
          status = Timeout.timeout(MIHOMO_TERMINATION_TIMEOUT) { wait_thr.value }
        rescue Timeout::Error
          cleanup_failure ||= 'Mihomo did not exit during cleanup'
        end
      end

      readers.zip([stdout_pipe, stderr_pipe]).each do |reader, pipe|
        next if reader.join(MIHOMO_READER_TIMEOUT)

        pipe.close unless pipe.closed?
        reader.kill
        cleanup_failure ||= 'Mihomo output reader did not exit'
      end
      readers.each do |reader|
        cleanup_failure ||= 'Mihomo output reader did not exit' unless reader.join(MIHOMO_READER_TIMEOUT)
      end
      pipes.each { |pipe| pipe.close unless pipe.closed? }
    end

    cleanup_failure ||= "Mihomo output reader failed: #{reader_errors.compact.first}" if reader_errors.compact.any?
    diagnostics = "stdout:\n#{stdout}\nstderr:\n#{stderr}"
    if timed_out
      flunk "Mihomo validation timed out after #{MIHOMO_VALIDATION_TIMEOUT} seconds" \
            "#{cleanup_failure ? " (#{cleanup_failure})" : ''}\n#{diagnostics}"
    end
    flunk "Mihomo validation cleanup failed: #{cleanup_failure}\n#{diagnostics}" if cleanup_failure

    assert status.success?, "mihomo validation failed (#{status.inspect}):\n#{diagnostics}"
  end

  def assert_region_selector(config, name)
    group = proxy_group(config, name)
    automatic = proxy_group(config, "#{name}_auto")
    assert_equal 'select', group.fetch('type'), name
    assert_equal ["#{name}_auto"], group.fetch('proxies'), name
    assert_equal "#{name}_auto", group.fetch('default-selected'), name
    assert_equal 'REJECT', group.fetch('empty-fallback'), name
    refute group.fetch('hidden', false), name
    assert_equal 'url-test', automatic.fetch('type'), name
    assert_equal true, automatic.fetch('hidden'), name
    assert_equal 'REJECT', automatic.fetch('empty-fallback'), name
    assert_equal group.slice('filter', 'exclude-filter'), automatic.slice('filter', 'exclude-filter'), name
    if group.key?('exclude-filter')
      refute_match Regexp.new(group.fetch('exclude-filter')), "#{name}_auto", name
    end
    [group, automatic].each do |entry|
      refute entry.fetch('include-all', false), name
      refute entry.fetch('include-all-proxies', false), name
    end
    automatic
  end

  def test_provider_regions_default_to_hidden_auto_without_local_fallback_or_cycles
    %w[simple detailed].each do |mode|
      [[], [handwritten_proxy]].each do |local_proxies|
        values = provider_present_values.merge('group_mode' => mode, 'local_proxies' => local_proxies)
        with_generated_config(values) do |config, _output_path|
          visible_names = config.fetch('proxy-groups').reject { |g| g['hidden'] == true }.map { |g| g.fetch('name') }
          assert_equal %w[hk jp tw sg us kr eu others], visible_names.last(REGION_GROUP_NAMES.length)
          assert_equal %w[all_nodes_auto my_proxy], proxy_group(config, 'all_nodes').fetch('proxies')

          REGION_GROUP_NAMES.each do |name|
            automatic = assert_region_selector(config, name)
            assert_equal ['remote_provider'], proxy_group(config, name).fetch('use'), name
            assert_equal ['remote_provider'], automatic.fetch('use'), name
            # Only provider nodes: no parent group, my_proxy or DIRECT can enter the auto group.
            refute automatic.key?('proxies'), name
            assert_equal false, automatic.fetch('lazy'), name
          end
          health_check = config.fetch('proxy-providers').fetch('remote_provider').fetch('health-check')
          assert_equal false, health_check.fetch('lazy')
        end
      end
    end
  end

  def test_handwritten_only_structure_keeps_nodes_out_of_regions
    values = empty_provider_values([handwritten_proxy])

    with_generated_config(values) do |config, _output_path|
      assert_equal ['handwritten'], proxy_group(config, 'my_proxy').fetch('proxies')

      REGION_GROUP_NAMES.each do |name|
        automatic = assert_region_selector(config, name)
        assert_equal ['REJECT'], automatic.fetch('proxies'), name
        refute proxy_group(config, name).key?('use'), name
        refute automatic.key?('use'), name
      end

      assert_equal ['my_proxy'], proxy_group(config, 'all_nodes').fetch('proxies')
      assert_equal ['my_proxy'], directly_referencing_groups(config, 'handwritten')
    end
  end

  def test_direct_only_structure_does_not_allow_regions_to_fall_back_to_direct
    values = empty_provider_values([])

    with_generated_config(values) do |config, _output_path|
      assert_equal ['DIRECT'], proxy_group(config, 'my_proxy').fetch('proxies')

      REGION_GROUP_NAMES.each do |name|
        automatic = assert_region_selector(config, name)
        assert_equal ['REJECT'], automatic.fetch('proxies'), name
        assert_equal 'https://www.gstatic.com/generate_204', automatic.fetch('url'), name
        assert_equal 300, automatic.fetch('interval'), name
        assert_equal 50, automatic.fetch('tolerance'), name
        assert_equal false, automatic.fetch('lazy'), name
        refute proxy_group(config, name).key?('use'), name
        refute automatic.key?('use'), name
      end

      assert_equal ['my_proxy'], proxy_group(config, 'all_nodes').fetch('proxies')
    end
  end

  def test_proxy_is_available_in_all_category_groups
    with_generated_config(provider_present_values) do |config, _output_path|
      ROUTING_GROUP_NAMES.each do |name|
        assert_includes proxy_group(config, name).fetch('proxies'), 'proxy', name
      end
    end
  end

  def test_each_region_and_provider_use_configured_health_checks
    url_test = {
      'url' => 'https://example.com/generate_204',
      'interval' => 120,
      'tolerance' => 15,
      'lazy' => true
    }
    values = provider_present_values.merge('url_test' => url_test)

    with_generated_config(values) do |config, _output_path|
      REGION_GROUP_NAMES.each do |name|
        automatic = assert_region_selector(config, name)
        assert_equal url_test, automatic.slice(*url_test.keys), name
        assert_equal ['remote_provider'], automatic.fetch('use'), name
        refute automatic.key?('proxies'), name
      end
      health_check = config.fetch('proxy-providers').fetch('remote_provider').fetch('health-check')
      assert_equal true, health_check.fetch('enable')
      assert_equal url_test.slice('url', 'interval', 'lazy'), health_check.slice('url', 'interval', 'lazy')
    end
  end

  def test_local_groups_are_prioritized_and_region_groups_are_last
    values = provider_present_values.merge(
      'local_proxy_groups' => [
        { 'name' => 'custom_primary', 'type' => 'select', 'proxies' => ['DIRECT'] }
      ]
    )
    expected_region_tail = %w[hk jp tw sg us kr eu others].flat_map { |name| [name, "#{name}_auto"] }

    with_generated_config(values) do |config, _output_path|
      visible_names = config.fetch('proxy-groups').reject { |g| g['hidden'] == true }.map { |g| g.fetch('name') }

      assert_operator visible_names.index('custom_primary'), :<, visible_names.index('ai')
      assert_equal %w[hk jp tw sg us kr eu others], visible_names.last(REGION_GROUP_NAMES.length)
    end
  end

  def test_custom_group_is_not_injected_into_a_group_it_references
    values = empty_provider_values([]).merge(
      'local_proxy_groups' => [
        {
          'name' => 'mx_emby',
          'type' => 'select',
          'proxies' => ['default']
        }
      ]
    )

    with_generated_config(values) do |config, output_path|
      refute_includes proxy_group(config, 'default').fetch('proxies'), 'mx_emby'
      assert_includes proxy_group(config, 'mx_emby').fetch('proxies'), 'default'
      assert_mihomo_valid(output_path) if mihomo_available?
    end
  end

  def test_custom_groups_are_added_to_routing_groups_but_not_node_aggregation_groups
    custom_group_names = %w[custom_primary custom_secondary]
    custom_groups = custom_group_names.map do |name|
      { 'name' => name, 'type' => 'select', 'proxies' => ['DIRECT'] }
    end
    values = provider_present_values.merge('local_proxy_groups' => custom_groups)

    with_generated_config(values) do |config, _output_path|
      ROUTING_GROUP_NAMES.each do |name|
        assert_equal custom_group_names, proxy_group(config, name).fetch('proxies') & custom_group_names, name
      end

      PROVIDER_GROUP_NAMES.each do |name|
        assert_empty proxy_group(config, name).fetch('proxies', []) & custom_group_names, name
      end

      custom_group_names.each do |name|
        assert_equal (%w[default proxy] + ROUTING_GROUP_NAMES.drop(1)).sort,
                     directly_referencing_groups(config, name).sort, name
      end
    end
  end

  def test_quick_rule_sections_accept_rules_and_providers_with_inferred_policies
    values = empty_provider_values([]).merge(
      'proxy_rules' => { 'rules' => ['DOMAIN-SUFFIX,proxy.test'], 'providers' => [
        { 'name' => 'quick_proxy', 'url' => 'https://example.com/proxy.mrs', 'behavior' => 'domain', 'format' => 'mrs' }
      ] },
      'direct_rules' => { 'providers' => [
        { 'name' => 'quick_direct', 'url' => 'https://example.com/direct.yaml', 'behavior' => 'classical', 'format' => 'yaml' }
      ] },
      'group_rules' => { 'sports' => { 'rules' => ['DOMAIN-SUFFIX,sports.test'], 'providers' => [
        { 'name' => 'sports_ip', 'url' => 'https://example.com/sports.mrs', 'behavior' => 'ipcidr', 'format' => 'mrs', 'rule_options' => ['no-resolve'] }
      ] }, 'media' => { 'rules' => ['DOMAIN-SUFFIX,media.test'], 'providers' => [
        { 'name' => 'extra_media', 'url' => 'https://example.com/media.mrs', 'behavior' => 'domain', 'format' => 'mrs' }
      ] } })
    %w[simple detailed].each do |mode|
      with_generated_config(values.merge('group_mode' => mode)) do |config, _path|
        rules = config.fetch('rules')
        %w[DOMAIN-SUFFIX,proxy.test,proxy DOMAIN-SUFFIX,sports.test,sports DOMAIN-SUFFIX,media.test,media
           RULE-SET,quick_proxy,proxy RULE-SET,quick_direct,DIRECT RULE-SET,sports_ip,sports,no-resolve RULE-SET,extra_media,media].each do |rule|
          assert_includes rules, rule
        end
        provider = config.fetch('rule-providers').fetch('sports_ip')
        assert_equal 'DIRECT', provider.fetch('proxy')
        assert_equal 86_400, provider.fetch('interval')
        refute provider.key?('policy')
        refute provider.key?('rule_options')
        assert_equal %w[proxy hk jp tw sg us kr eu others DIRECT], proxy_group(config, 'sports').fetch('proxies')
        assert_equal 'select', proxy_group(config, 'sports').fetch('type')
        assert_equal 1, config.fetch('proxy-groups').count { |g| g['name'] == 'media' }
        assert_equal 'proxy', proxy_group(config, 'media').fetch('proxies').first
        assert_includes proxy_group(config, 'final').fetch('proxies'), 'sports'
        %w[proxy all_nodes hk media].each { |name| refute_includes proxy_group(config, name).fetch('proxies'), 'sports' }
        assert_operator rules.index('RULE-SET,quick_proxy,proxy'), :<, rules.index('RULE-SET,ads,ad_block')
        assert_operator rules.index('DST-PORT,22,DIRECT'), :<, rules.index('RULE-SET,quick_proxy,proxy')
      end
    end
  end

  def test_quick_groups_reuse_existing_custom_wg_and_subscription_groups
    values = provider_present_values.merge(
      'wireguard' => [wireguard_entry],
      'local_proxy_groups' => [{ 'name' => 'mine', 'type' => 'select', 'proxies' => ['DIRECT'] }],
      'group_providers' => { 'sports' => ['remote_provider'] },
      'group_rules' => { 'mine' => [], 'sports' => [], 'wg_office' => [], 'china' => [], 'DIRECT' => [] })
    with_generated_config(values) do |config, path|
      names = config.fetch('proxy-groups').map { |g| g['name'] }
      assert_equal names.uniq, names
      refute_includes names, 'DIRECT'
      assert_equal ['DIRECT'], proxy_group(config, 'mine').fetch('proxies')
      assert_equal %w[wg_office_node REJECT], proxy_group(config, 'wg_office').fetch('proxies')
      assert_equal 'DIRECT', proxy_group(config, 'china').fetch('proxies').first
      assert_equal 'proxy', proxy_group(config, 'sports').fetch('proxies').first
      assert_equal ['remote_provider'], proxy_group(config, 'sports').fetch('use')
      assert_mihomo_valid(path) if mihomo_available?
    end
  end

  def test_quick_rule_group_names_are_serialized_as_yaml_scalars
    name = '媒体 # sports'
    values = empty_provider_values([]).merge('group_rules' => { name => {
      'rules' => ['DOMAIN-SUFFIX,example.test'],
      'providers' => [{ 'name' => 'local_sports', 'path' => './sports.list', 'behavior' => 'domain', 'format' => 'text' }]
    } })
    with_generated_config(values) do |config, _path|
      assert_equal 'proxy', proxy_group(config, name).fetch('proxies').first
      assert_includes config.fetch('rules'), "DOMAIN-SUFFIX,example.test,#{name}"
      assert_includes config.fetch('rules'), "RULE-SET,local_sports,#{name}"
      assert_equal 'file', config.fetch('rule-providers').fetch('local_sports').fetch('type')
    end
  end

  def test_invalid_quick_rules_fail_without_overwriting_output
    provider = { 'name' => 'extra', 'url' => 'https://example.com/rules.mrs', 'behavior' => 'domain', 'format' => 'mrs' }
    cases = [
      { 'proxy_rules' => { 'provider' => [] } },
      { 'proxy_rules' => { 'rules' => 'not-an-array' } },
      { 'direct_rules' => { 'providers' => ['not-a-mapping'] } },
      { 'direct_rules' => { 'providers' => [provider.merge('policy' => 'proxy')] } },
      { 'proxy_rules' => { 'providers' => [provider.merge('behavior' => 'classical')] } },
      { 'proxy_rules' => { 'providers' => [provider.merge('name' => 'cn')] } },
      { 'proxy_rules' => { 'providers' => [provider.merge('name' => "x,REJECT")] } },
      { 'proxy_rules' => { 'providers' => [provider] }, 'direct_rules' => { 'providers' => [provider] } },
      { 'proxy_rules' => { 'providers' => [provider] }, 'custom_rule_providers' => [provider.merge('policy' => 'proxy')] },
      *['', 'bad,name', "bad\nname", 'GLOBAL', 'failover', 'handwritten', 'wg_office_node'].map { |name| { 'group_rules' => { name => [] } } }
    ]
    cases.each do |extra|
      Dir.mktmpdir('quick-rules-invalid') do |dir|
        input, output = File.join(dir, 'values.yaml'), File.join(dir, 'config.yaml')
        File.write(input, YAML.dump(provider_present_values.merge('wireguard' => [wireguard_entry]).merge(extra)))
        File.write(output, 'existing')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?, "accepted invalid quick rules: #{extra.inspect}"
        refute_empty stderr
        assert_equal 'existing', File.read(output)
      end
    end
  end

  def test_custom_rule_providers_render_provider_entries_and_rules
    values = provider_present_values.merge(
      'local_proxy_groups' => [
        { 'name' => 'custom_policy', 'type' => 'select', 'proxies' => ['DIRECT'] }
      ],
      'custom_rule_providers' => [
        {
          'name' => 'local_ruleset',
          'behavior' => 'classical',
          'format' => 'text',
          'path' => './rules/local.list',
          'policy' => 'custom_policy'
        },
        {
          'name' => 'remote_ruleset',
          'behavior' => 'domain',
          'format' => 'yaml',
          'url' => 'https://example.com/rules.yaml',
          'policy' => 'google',
          'rule_options' => ['no-resolve']
        }
      ]
    )

    with_generated_config(values) do |config, _output_path|
      providers = config.fetch('rule-providers')
      assert_equal 'file', providers.fetch('local_ruleset').fetch('type')
      assert_equal './rules/local.list', providers.fetch('local_ruleset').fetch('path')

      remote_provider = providers.fetch('remote_ruleset')
      assert_equal 'http', remote_provider.fetch('type')
      assert_equal 86_400, remote_provider.fetch('interval')
      assert_equal './rule_providers/remote_ruleset.yaml', remote_provider.fetch('path')

      rules = config.fetch('rules')
      assert_includes rules, 'RULE-SET,local_ruleset,custom_policy'
      assert_includes rules, 'RULE-SET,remote_ruleset,google,no-resolve'
      assert_equal 'DIRECT', remote_provider.fetch('proxy')
      assert_operator rules.index('RULE-SET,local_ruleset,custom_policy'), :<,
                      rules.index('RULE-SET,ads,ad_block')
    end
  end

  def test_simple_rule_lists_insert_into_proxy_direct_and_named_groups
    values = empty_provider_values([]).merge(
      'proxy_rules' => ['DOMAIN-SUFFIX,example-proxy.test'],
      'direct_rules' => ['DOMAIN-SUFFIX,example-direct.test'],
      'group_rules' => {
        'chat' => ['DOMAIN-SUFFIX,example-telegram.test'],
        'media' => ['DOMAIN-SUFFIX,example-media.test']
      }
    )

    with_generated_config(values) do |config, _output_path|
      rules = config.fetch('rules')
      assert_includes rules, 'DOMAIN-SUFFIX,example-proxy.test,proxy'
      assert_includes rules, 'DOMAIN-SUFFIX,example-direct.test,DIRECT'
      assert_includes rules, 'DOMAIN-SUFFIX,example-telegram.test,chat'
      assert_includes rules, 'DOMAIN-SUFFIX,example-media.test,media'
    end
  end

  def test_defaults_include_yacd_and_direct_rule_downloads
    with_generated_config(empty_provider_values([])) do |config, _output_path|
      assert_equal './Yacd-meta-gh-pages/', config.fetch('external-ui')
      assert_equal 'https://github.com/MetaCubeX/yacd/archive/gh-pages.zip',
                   config.fetch('external-ui-url')
      %w[ads private cn non_cn tracker].each do |name|
        provider = config.fetch('rule-providers').fetch(name)
        assert_equal 'DIRECT', provider.fetch('proxy'), name
      end
    end
  end

  def test_ui_and_group_mode_can_be_overridden
    values = empty_provider_values([]).merge(
      'external_ui' => './custom-ui',
      'external_ui_url' => 'https://example.com/custom-ui.zip',
      'group_mode' => 'detailed'
    )

    with_generated_config(values) do |config, _output_path|
      assert_equal './custom-ui', config.fetch('external-ui')
      assert_equal 'https://example.com/custom-ui.zip', config.fetch('external-ui-url')
      assert_equal %w[ai my_proxy proxy hk jp tw sg us kr eu others DIRECT],
                   proxy_group(config, 'openai').fetch('proxies')
    end
  end

  def test_subscription_prefix_is_applied_and_provider_download_is_direct
    values = provider_present_values.merge(
      'proxy_providers' => [
        {
          'name' => 'primary',
          'prefix' => 'Main',
          'url' => 'https://example.com/subscription.yaml'
        }
      ]
    )

    with_generated_config(values) do |config, _output_path|
      provider = config.fetch('proxy-providers').fetch('primary')
      assert_equal 'DIRECT', provider.fetch('proxy')
      assert_equal 'Main | ', provider.fetch('override').fetch('additional-prefix')
    end
  end

  def test_same_name_subscriptions_merge_sources_without_overwriting_or_repeating_entries
    first = { 'name' => 'main', 'url' => 'https://example.com/one.yaml' }
    second = { 'name' => 'main', 'url' => 'https://example.com/two.yaml', 'interval' => 7200,
               'prefix' => 'Second', 'override' => { 'udp' => true }, 'header' => { 'User-Agent' => ['test'] } }
    %w[simple detailed].each do |mode|
      values = empty_provider_values([]).merge('group_mode' => mode, 'proxy_providers' => [first, second, first.dup])
      with_generated_config(values) do |config, _output_path|
        providers = config.fetch('proxy-providers')
        assert_equal %w[main main__2], providers.keys
        assert_equal [first['url'], second['url']], providers.values.map { |provider| provider['url'] }
        assert_equal ['./proxy_providers/main.yaml', './proxy_providers/main__2.yaml'],
                     providers.values.map { |provider| provider['path'] }
        assert_equal 'main | ', providers['main']['override']['additional-prefix']
        assert_equal 'Second | ', providers['main__2']['override']['additional-prefix']
        assert_equal true, providers['main__2']['override']['udp']
        assert_equal 7200, providers['main__2']['interval']
        assert_equal second['header'], providers['main__2']['header']
        PROVIDER_GROUP_NAMES.each { |name| assert_equal providers.keys, proxy_group(config, name).fetch('use') }
      end
    end
  end

  def test_merged_provider_names_reserve_all_user_names_and_keep_original_default_prefix
    providers = %w[main main main__2 main].each_with_index.map do |name, index|
      { 'name' => name, 'url' => "https://example.com/#{index}.yaml" }
    end
    with_generated_config(empty_provider_values([]).merge('proxy_providers' => providers)) do |config, _output_path|
      merged = config.fetch('proxy-providers')
      assert_equal %w[main main__3 main__2 main__4], merged.keys
      assert_equal providers.map { |provider| provider['url'] }, merged.values.map { |provider| provider['url'] }
      assert_equal ['main | ', 'main | ', 'main__2 | ', 'main | '],
                   merged.values.map { |provider| provider['override']['additional-prefix'] }
    end
  end

  def test_same_url_with_different_options_is_not_discarded_and_names_are_yaml_quoted
    first = { 'name' => 'true', 'url' => 'https://example.com/sub.yaml', 'prefix' => 'A' }
    second = first.merge('prefix' => 'B', 'override' => { 'additional-prefix' => 'Explicit | ' })
    with_generated_config(empty_provider_values([]).merge('proxy_providers' => [first, second, first])) do |config, _output_path|
      providers = config.fetch('proxy-providers')
      assert_equal %w[true true__2], providers.keys
      assert_equal ['A | ', 'Explicit | '], providers.values.map { |provider| provider['override']['additional-prefix'] }
    end
  end

  def test_same_name_provider_references_expand_in_custom_groups_and_final_overrides
    providers = [1, 2].map { |index| { 'name' => 'main', 'url' => "https://example.com/#{index}.yaml" } }
    group = { 'name' => 'combined', 'type' => 'select', 'use' => %w[main main__2 main] }
    base = empty_provider_values([]).merge('proxy_providers' => providers, 'local_proxy_groups' => [group])
    with_generated_config(base) do |config, _output_path|
      assert_equal %w[main main__2], proxy_group(config, 'combined')['use']
    end
    with_generated_config(base.merge('config_overrides' => { 'proxy-groups' => [group] })) do |config, _output_path|
      assert_equal %w[main main__2], proxy_group(config, 'combined')['use']
    end
  end

  def test_same_name_http_sources_receive_distinct_cache_paths_without_taking_reserved_paths
    providers = [
      { 'name' => 'main', 'url' => 'https://example.com/1.yaml', 'path' => './cache/sub.yaml' },
      { 'name' => 'main', 'url' => 'https://example.com/2.yaml', 'path' => './cache/../cache/sub.yaml' },
      { 'name' => 'other', 'url' => 'https://example.com/3.yaml', 'path' => './cache/sub__2.yaml' }
    ]
    with_generated_config(empty_provider_values([]).merge('proxy_providers' => providers)) do |config, _output_path|
      merged = config.fetch('proxy-providers')
      assert_equal './cache/sub.yaml', merged['main']['path']
      assert_equal './cache/../cache/sub__3.yaml', merged['main__2']['path']
      assert_equal './cache/sub__2.yaml', merged['other']['path']
    end
  end

  def test_subscription_nodes_can_join_my_proxy_and_a_new_shared_group
    sources = [
      { 'name' => 'main', 'url' => 'https://example.com/one.yaml' },
      { 'name' => 'main', 'url' => 'https://example.com/two.yaml' },
      { 'name' => 'backup', 'url' => 'https://example.com/backup.yaml' }
    ]
    values = empty_provider_values([]).merge('proxy_providers' => sources,
      'group_providers' => { 'my_proxy' => ['main'], 'combined' => %w[main backup main] })
    with_generated_config(values) do |config, _path|
      mine = proxy_group(config, 'my_proxy')
      assert_equal %w[main main__2], mine.fetch('use')
      assert_empty mine.fetch('proxies')
      assert_equal 'DIRECT', mine.fetch('empty-fallback')
      combined = proxy_group(config, 'combined')
      assert_equal 'select', combined.fetch('type')
      assert_equal %w[main main__2 backup], combined.fetch('use')
      assert_equal ['combined_auto'], combined.fetch('proxies')
      assert_equal combined['use'], proxy_group(config, 'combined_auto').fetch('use')
      assert_equal 'REJECT', combined.fetch('empty-fallback')
      assert_includes proxy_group(config, 'final').fetch('proxies'), 'combined'
      assert_equal %w[main main__2 backup], proxy_group(config, 'all_nodes').fetch('use')
    end
  end

  def test_group_subscriptions_preserve_manual_nodes_and_existing_group_options
    values = provider_present_values.merge(
      'local_proxy_groups' => [{ 'name' => 'custom', 'type' => 'url-test', 'proxies' => ['DIRECT'],
                                'url' => 'https://example.com/health', 'interval' => 600 }],
      'group_providers' => { 'my_proxy' => ['remote_provider'], 'custom' => ['remote_provider'], 'china' => ['remote_provider'] })
    with_generated_config(values) do |config, _path|
      assert_equal ['handwritten'], proxy_group(config, 'my_proxy').fetch('proxies')
      assert_equal ['remote_provider'], proxy_group(config, 'my_proxy').fetch('use')
      custom = proxy_group(config, 'custom')
      assert_equal ['DIRECT'], custom.fetch('proxies')
      assert_equal 'url-test', custom.fetch('type')
      assert_equal 600, custom.fetch('interval')
      assert_equal ['remote_provider'], custom.fetch('use')
      assert_equal 'DIRECT', proxy_group(config, 'china').fetch('proxies').first
    end
  end

  def test_new_subscription_groups_are_options_in_all_routing_groups_only
    names = %w[vps_1 vps_2 vps_wg]
    detailed_names = %w[openai claude gemini google youtube netflix tiktok bahamut
                        telegram github steam apple apple_download]
    values = provider_present_values.merge(
      'proxy_providers' => names.map { |name| { 'name' => name, 'url' => "https://example.com/#{name}.yaml" } },
      'local_proxy_groups' => [{ 'name' => 'custom_parent', 'type' => 'select', 'proxies' => ['proxy'] }],
      'wireguard' => [wireguard_entry],
      'failover' => { 'primary' => ['vps_1'], 'backup' => ['vps_2'] })

    %w[simple detailed].each do |mode|
      baseline_values = values.merge('group_mode' => mode)
      with_generated_config(baseline_values) do |baseline, _baseline_path|
        with_generated_config(baseline_values.merge('group_providers' => names.to_h { |name| [name, [name]] })) do |config, output_path|
          targets = (ROUTING_GROUP_NAMES + ['proxy'] + (mode == 'detailed' ? detailed_names : [])).uniq
          baseline.fetch('proxy-groups').each do |original|
            name = original.fetch('name')
            actual = proxy_group(config, name)
            if targets.include?(name)
              assert_equal names, actual.fetch('proxies').select { |choice| names.include?(choice) }
              assert_equal original.fetch('proxies').first, actual.fetch('proxies').first
              actual = actual.merge('proxies' => actual.fetch('proxies') - names)
            end
            if original['use']
              expected_sources = original['use'].map { |n| names.include?(n) ? "#{n}__source" : n }
              original = original.merge('use' => expected_sources)
            end
            assert_equal original, actual, "#{mode}: #{name}"
          end
          names.each do |name|
            parent = proxy_group(config, name)
            assert_equal 'select', parent.fetch('type')
            assert_equal ["#{name}_auto"], parent.fetch('proxies')
            assert_equal "#{name}_auto", parent.fetch('default-selected')
            assert_equal ["#{name}__source"], parent.fetch('use')
            auto = proxy_group(config, "#{name}_auto")
            assert_equal [name], directly_referencing_groups(config, auto.fetch('name'))
            assert_equal 'url-test', auto.fetch('type')
            assert_equal true, auto.fetch('hidden')
            assert_equal 'REJECT', auto.fetch('empty-fallback')
            assert_equal parent.fetch('use'), auto.fetch('use')
            refute auto.key?('proxies')
            assert_equal baseline['proxy-providers'][name], config['proxy-providers']["#{name}__source"]
            assert_equal targets.sort, directly_referencing_groups(config, name).sort
          end
          assert_mihomo_valid(output_path) if mihomo_available?
        end
      end
    end
  end

  def test_group_auto_reserves_user_names_and_preserves_overrides_and_duplicate_sources
    names = %w[vps_cc vps_cc vps_cc__source vps_bv]
    values = { 'proxy_providers' => names.map.with_index { |n, i| { 'name' => n, 'url' => "https://example.com/#{i}" } },
      'group_providers' => { 'vps_cc' => ['vps_cc'], 'vps_cc_auto' => ['vps_cc__source'], 'vps_bv' => ['vps_bv'] },
      'config_overrides' => { 'proxy-providers' => { 'vps_cc' => { 'interval' => 600 } } },
      'url_test' => { 'interval' => 120, 'tolerance' => 30 } }
    with_generated_config(values) do |config, path|
      cc = proxy_group(config, 'vps_cc')
      assert_equal ['vps_cc_auto__2'], cc['proxies']
      auto = proxy_group(config, cc['default-selected'])
      assert_equal %w[vps_cc__source__2 vps_cc__2], auto['use']
      assert_equal cc['use'], auto['use']
      assert_equal 120, auto['interval']
      assert_equal 30, auto['tolerance']
      assert_equal ['vps_bv__source'], proxy_group(config, 'vps_bv_auto')['use']
      assert_equal 600, config['proxy-providers']['vps_cc__source__2']['interval']
      assert_mihomo_valid(path) if mihomo_available?
    end
  end

  def test_group_mapping_existing_targets_does_not_inject_them_into_other_groups
    %w[simple detailed].each do |mode|
      values = provider_present_values.merge('group_mode' => mode,
        'local_proxy_groups' => [{ 'name' => 'custom_back_reference', 'type' => 'select', 'proxies' => ['proxy'] }])
      selections = %w[proxy ai my_proxy hk ad_block custom_back_reference].to_h { |name| [name, ['remote_provider']] }
      with_generated_config(values) do |baseline, _baseline_path|
        with_generated_config(values.merge('group_providers' => selections)) do |config, _path|
          baseline.fetch('proxy-groups').each do |original|
            expected = original.dup
            if selections.key?(original.fetch('name'))
              expected['use'] = (Array(expected['use']) + ['remote_provider']).uniq
            end
            assert_equal expected, proxy_group(config, original.fetch('name'))
          end
        end
      end
    end
  end

  def test_invalid_group_subscriptions_fail_without_overwriting_output
    invalid = ['main', [], { 'my_proxy' => 'main' }, { 'my_proxy' => [] }, { 'my_proxy' => [nil] },
               { 'my_proxy' => ['missing'] }, { 'DIRECT' => ['remote_provider'] },
               { 'handwritten' => ['remote_provider'] }, { '' => ['remote_provider'] }]
    Dir.mktmpdir('mihomo-invalid-group-providers') do |directory|
      input, output = File.join(directory, 'values.yaml'), File.join(directory, 'config.yaml')
      invalid.each do |selection|
        File.write(input, YAML.dump(provider_present_values.merge('group_providers' => selection)))
        File.write(output, 'keep-existing')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?, selection.inspect
        assert_includes stderr, 'group_providers'
        assert_equal 'keep-existing', File.read(output)
      end
    end
  end

  def test_china_has_only_one_direct_choice_in_both_modes
    %w[simple detailed].each do |mode|
      with_generated_config(empty_provider_values([]).merge('group_mode' => mode)) do |config, _path|
        choices = proxy_group(config, 'china').fetch('proxies')
        assert_equal 'DIRECT', choices.first
        assert_equal 1, choices.count('DIRECT')
        assert_equal choices.uniq, choices
      end
    end
  end

  def test_detailed_groups_default_to_simple_parent
    values = empty_provider_values([]).merge('group_mode' => 'detailed')

    with_generated_config(values) do |config, _output_path|
      assert_equal 'ai', proxy_group(config, 'openai').fetch('proxies').first
      assert_equal 'game', proxy_group(config, 'steam').fetch('proxies').first
      assert_equal 'proxy', proxy_group(config, 'ai').fetch('proxies').first
    end
  end

  def test_final_can_select_all_other_groups_independently_of_proxy
    %w[simple detailed].each do |mode|
      with_generated_config(empty_provider_values([]).merge('group_mode' => mode)) do |config, path|
        groups = config.fetch('proxy-groups').to_h { |group| [group.fetch('name'), group] }
        choices = groups.fetch('final').fetch('proxies')
        assert_equal 'DIRECT', choices.first
        assert_equal 'proxy', choices[1]
        %w[DIRECT proxy default all_nodes my_proxy domestic ai game media chat dev cloud download adult china other apple
           hk jp tw sg us kr eu others].each { |name| assert_includes choices, name, mode }
        if mode == 'detailed'
          %w[openai claude gemini google youtube netflix tiktok telegram github steam].each { |name| assert_includes choices, name }
          %w[copilot epic blizzard ps xbox nintendo disney prime hbo twitch spotify discord whatsapp x gitlab docker microsoft onedrive].each do |merged|
            refute groups.key?(merged), "merged group #{merged} should not be generated"
          end
        else
          %w[openai steam netflix google].each { |name| refute_includes choices, name }
        end
        assert_equal choices.uniq, choices
        refute_includes choices, 'final'
        internal = (REGION_GROUP_NAMES + ['all_nodes']).map { |name| "#{name}_auto" }
        assert_equal (groups.keys - ['final'] - internal).sort, (choices - ['DIRECT']).sort
        REGION_GROUP_NAMES.each do |name|
          assert_equal [name], directly_referencing_groups(config, "#{name}_auto")
        end
        assert_equal 'all_nodes', groups.fetch('proxy').fetch('proxies').first
        refute_includes groups.fetch('proxy').fetch('proxies'), 'ai'
        assert_equal 'MATCH,final', config.fetch('rules').last

        # Every route reachable from final must exist and must not return to it.
        pending = choices.dup
        visited = []
        until pending.empty?
          name = pending.pop
          next if %w[DIRECT REJECT REJECT-DROP PASS].include?(name) || visited.include?(name)

          refute_equal 'final', name
          assert groups.key?(name), "unknown final target #{name}"
          visited << name
          pending.concat(groups.fetch(name).fetch('proxies', []))
        end
        assert_mihomo_valid(path) if mihomo_available?
      end
    end
  end

  def test_final_includes_safe_custom_groups_but_excludes_direct_and_indirect_back_references
    custom = [
      { 'name' => 'via_default', 'type' => 'select', 'proxies' => ['default'] },
      { 'name' => 'via_ai', 'type' => 'select', 'proxies' => ['ai'] },
      { 'name' => 'back_final', 'type' => 'select', 'proxies' => ['final'] },
      { 'name' => 'back_indirect', 'type' => 'select', 'proxies' => ['back_final'] }
    ]
    %w[simple detailed].each do |mode|
      values = empty_provider_values([]).merge('group_mode' => mode, 'local_proxy_groups' => custom)
      with_generated_config(values) do |config, path|
        choices = proxy_group(config, 'final').fetch('proxies')
        %w[via_default via_ai].each { |name| assert_includes choices, name }
        %w[back_final back_indirect].each { |name| refute_includes choices, name }
        assert_mihomo_valid(path) if mihomo_available?
      end
    end
  end

  def test_apple_group_and_rules_are_available_in_both_modes
    %w[simple detailed].each do |mode|
      [empty_provider_values([]), provider_present_values].each do |values|
        with_generated_config(values.merge('group_mode' => mode)) do |config, _output_path|
          groups = config.fetch('proxy-groups')
          assert_equal 1, groups.count { |group| group.fetch('name') == 'apple' }, mode
          apple = proxy_group(config, 'apple')
          assert_equal 'select', apple.fetch('type'), mode
          assert_equal %w[cloud proxy hk jp tw sg us kr eu others DIRECT], apple.fetch('proxies'), mode
          rules = config.fetch('rules')
          { 'apple_domain' => 'apple', 'apple_cn_domain' => 'apple_download' }.each do |provider, target|
            rule = "RULE-SET,#{provider},#{target}"
            assert_includes rules, rule, mode
            refute_includes rules, "RULE-SET,#{provider},cloud", mode
            assert_operator rules.index(rule), :<, rules.index('RULE-SET,cn,china'), mode
          end
          if mode == 'simple'
            refute groups.any? { |group| group.fetch('name') == 'google' }
          end
        end
      end
    end
  end

  def test_telegram_rules_cover_domain_and_ip_fallback
    with_generated_config(empty_provider_values([])) do |config, _output_path|
      rules = config.fetch('rules')
      assert_includes rules, 'RULE-SET,telegram_domain,chat'
      assert_includes rules, 'RULE-SET,telegram_ip,chat,no-resolve'
      assert_includes rules, 'DOMAIN-SUFFIX,t.me,chat'
      assert_includes rules, 'DOMAIN-SUFFIX,telegram.org,chat'
    end

    with_generated_config(empty_provider_values([]).merge('group_mode' => 'detailed')) do |config, _output_path|
      assert_includes config.fetch('rules'), 'RULE-SET,telegram_domain,telegram'
    end
  end

  def test_domestic_media_uses_china_while_international_media_uses_media
    with_generated_config(empty_provider_values([])) do |config, _output_path|
      rules = config.fetch('rules')
      assert_includes rules, 'RULE-SET,bilibili_domain,china'
      refute_includes rules, 'RULE-SET,bilibili_domain,media'
      assert_includes rules, 'RULE-SET,biliintl_domain,media'
      assert_includes rules, 'RULE-SET,bahamut_domain,bahamut'
      assert_operator rules.index('RULE-SET,bilibili_domain,china'), :<, rules.index('RULE-SET,cn,china')
    end
  end

  def test_subscription_default_exit_does_not_select_the_direct_capable_local_group
    %w[simple detailed].each do |mode|
      [[], [handwritten_proxy]].each do |locals|
        with_generated_config(provider_present_values.merge('group_mode' => mode, 'local_proxies' => locals)) do |config, _path|
          assert_equal 'all_nodes', proxy_group(config, 'proxy').fetch('proxies').first
          all = proxy_group(config, 'all_nodes')
          assert_equal 'all_nodes_auto', all.fetch('default-selected')
          assert_equal 'all_nodes_auto', all.fetch('proxies').first
          auto = proxy_group(config, 'all_nodes_auto')
          assert_equal 'url-test', auto.fetch('type')
          assert_equal ['remote_provider'], auto.fetch('use')
          assert_equal 'REJECT', auto.fetch('empty-fallback')
          assert_equal true, auto.fetch('hidden')
          refute auto.key?('proxies')
          %w[direct reject reject-drop pass compatible].each { |type| assert_includes auto.fetch('exclude-type').split('|'), type }
          assert_equal ['all_nodes'], directly_referencing_groups(config, 'all_nodes_auto')
        end
      end
      with_generated_config(empty_provider_values([]).merge('group_mode' => mode)) do |config, _path|
        assert_equal ['my_proxy'], proxy_group(config, 'all_nodes').fetch('proxies')
        assert_equal ['REJECT'], proxy_group(config, 'all_nodes_auto').fetch('proxies')
      end
    end
  end

  def test_domestic_download_exceptions_and_taiwan_media_precede_broad_rules_in_both_modes
    %w[simple detailed].each do |mode|
      with_generated_config(provider_present_values.merge('group_mode' => mode)) do |config, path|
        rules = config.fetch('rules')
        providers = config.fetch('rule-providers')
        steam = "RULE-SET,steam_domain,#{mode == 'simple' ? 'game' : 'steam'}"
        assert_operator rules.index('RULE-SET,steam_cn_domain,china'), :<, rules.index(steam)
        assert_operator rules.index('RULE-SET,ads,ad_block'), :<, rules.index('RULE-SET,steam_cn_domain,china')
        assert providers.fetch('steam_cn_domain').fetch('url').end_with?('/steam@cn.mrs')
        assert providers.fetch('apple_update_domain').fetch('url').end_with?('/apple-update.mrs')
        apple_domain_idx = rules.index('RULE-SET,apple_domain,apple')
        %w[
          DOMAIN,iosapps.itunes.apple.com,apple_download
          DOMAIN,osxapps.itunes.apple.com,apple_download
          RULE-SET,apple_update_domain,apple_download
          RULE-SET,apple_cn_domain,apple_download
        ].each do |download_rule|
          assert_operator rules.index(download_rule), :<, apple_domain_idx, "#{download_rule} should precede apple_domain"
        end
        assert_equal 'DIRECT', proxy_group(config, 'apple_download').fetch('proxies').first
        refute_equal true, proxy_group(config, 'apple_download')['hidden']
        assert_equal 'cloud', proxy_group(config, 'apple').fetch('proxies').first
        assert_equal 'DIRECT', proxy_group(config, 'china').fetch('proxies').first
        assert_includes rules, 'RULE-SET,bahamut_domain,bahamut'
        assert_equal 'tw', proxy_group(config, 'bahamut').fetch('proxies').first
        assert_equal 1, proxy_group(config, 'bahamut').fetch('proxies').count('tw')
        assert_equal 'tw_auto', proxy_group(config, 'tw').fetch('default-selected')
        %w[apple_download bahamut].each { |name| assert_includes proxy_group(config, 'final').fetch('proxies'), name }
        assert_mihomo_valid(path) if mihomo_available?
      end
    end
  end

  def test_builtin_rule_providers_restore_legacy_coverage
    with_generated_config(empty_provider_values([])) do |config, _output_path|
      providers = config.fetch('rule-providers')
      rules = config.fetch('rules')
      assert_equal 'https://testingcf.jsdelivr.net/gh/217heidai/adblockfilters@main/rules/adblockmihomo.mrs',
                   providers.fetch('adblock_mihomo').fetch('url')
      assert_equal 'https://testingcf.jsdelivr.net/gh/TG-Twilight/AWAvenue-Ads-Rule@main/Filters/AWAvenue-Ads-Rule-Clash.mrs',
                   providers.fetch('awavenue_ads').fetch('url')
      assert_includes rules, 'RULE-SET,adblock_mihomo,ad_block'
      assert_includes rules, 'RULE-SET,awavenue_ads,ad_block'
      %w[openai claude gemini copilot xai perplexity groq cursor windsurf poe huggingface meta_ai ai games youtube tiktok github googlefcm apple onedrive].each do |service|
        provider = providers.fetch("#{service}_domain")
        assert_equal 'domain', provider.fetch('behavior'), service
        assert_equal 'mrs', provider.fetch('format'), service
        assert_equal 'DIRECT', provider.fetch('proxy'), service
        assert provider.fetch('url').start_with?('https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/'), service
      end
      { 'google' => 'ai', 'netflix' => 'media', 'telegram' => 'chat', 'twitter' => 'chat', 'facebook' => 'chat' }.each do |service, policy|
        provider = providers.fetch("#{service}_ip")
        assert_equal 'ipcidr', provider.fetch('behavior'), service
        assert provider.fetch('url').start_with?('https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geoip/'), service
        assert_includes rules, "RULE-SET,#{service}_ip,#{policy},no-resolve"
      end
      assert_includes rules, 'RULE-SET,private_ip,DIRECT,no-resolve'
      assert_includes rules, 'DOMAIN-SUFFIX,3gppnetwork.org,DIRECT'
      assert_includes rules, 'RULE-SET,cn_ip,china,no-resolve'
    end
  end

  def test_provider_rules_have_valid_targets_and_specific_rules_win_in_both_modes
    %w[simple detailed].each do |mode|
      with_generated_config(empty_provider_values([]).merge('group_mode' => mode)) do |config, output_path|
        providers = config.fetch('rule-providers')
        rules = config.fetch('rules')
        targets = config.fetch('proxy-groups').map { |group| group.fetch('name') } + %w[DIRECT REJECT]
        references = rules.grep(/^RULE-SET,/).map { |rule| rule.split(',')[1] }
        assert_equal providers.keys.sort, references.uniq.sort, mode
        providers.each_value do |provider|
          assert_equal 'DIRECT', provider.fetch('proxy')
          assert_equal 'mrs', provider.fetch('format')
        end
        rules.each do |rule|
          fields = rule.split(',')
          target = case fields[0]
                   when 'MATCH' then fields[1]
                   when 'AND', 'OR', 'NOT' then fields.last
                   else fields[2]
                   end
          assert_includes targets, target, rule
        end
        assert_operator rules.index('RULE-SET,copilot_domain,ai'), :<, rules.index('RULE-SET,ai_domain,ai')
        assert_operator rules.index('RULE-SET,onedrive_domain,cloud'), :<,
                        rules.index('RULE-SET,microsoft_domain,cloud')
        { 'google' => 'ai', 'netflix' => 'media', 'telegram' => 'chat',
          'twitter' => 'chat' }.each do |service, parent|
          policy = if mode == 'simple' || service == 'twitter'
                     parent
                   else
                     service
                   end
          ip_rule = "RULE-SET,#{service}_ip,#{policy},no-resolve"
          assert_operator rules.index("RULE-SET,#{service}_domain,#{policy}"), :<, rules.index(ip_rule)
          assert_operator rules.index(ip_rule), :<, rules.index('RULE-SET,cn_ip,china,no-resolve')
        end
        assert_mihomo_valid(output_path) if mihomo_available?
      end
    end
  end

  def test_new_builtin_provider_names_cannot_be_overwritten
    Dir.mktmpdir('mihomo-reserved-provider') do |directory|
      values = empty_provider_values([]).merge('custom_rule_providers' => [
                                                 { 'name' => 'telegram_ip', 'behavior' => 'ipcidr', 'format' => 'mrs',
                                                   'url' => 'https://example.com/list.mrs', 'policy' => 'chat' }
                                               ])
      path = File.join(directory, 'values.yaml')
      File.write(path, YAML.dump(values))
      _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', path,
                                               '-t', TEMPLATE, '-o', File.join(directory, 'config.yaml'))
      refute status.success?
      assert_includes stderr, 'reserved names: telegram_ip'
    end
  end

  def test_default_tun_uses_mips_stack
    with_generated_config(empty_provider_values([])) do |config, _output_path|
      assert_equal 'mips', config.fetch('tun').fetch('stack')
      assert_equal false, config.fetch('ipv6')
      assert_equal false, config.fetch('dns').fetch('ipv6')
      refute config.fetch('tun').key?('inet6')
      assert_equal ['fdfe:dcba:9876::1/126'], config.fetch('tun').fetch('inet6-address')
    end
  end

  def test_dns_split_defaults_to_explicit_policy_and_separate_bootstrap
    with_generated_config(provider_present_values) do |config, path|
      dns = config.fetch('dns')
      assert_equal %w[223.5.5.5 119.29.29.29], dns.fetch('default-nameserver')
      assert_equal false, dns.fetch('respect-rules')
      assert_equal ['https://1.1.1.1/dns-query#proxy', 'https://dns.google/dns-query#proxy'], dns.fetch('nameserver')
      expected_direct = ['https://doh.pub/dns-query#DIRECT', 'https://dns.alidns.com/dns-query#DIRECT']
      assert_equal expected_direct, dns.fetch('proxy-server-nameserver')
      assert_equal expected_direct, dns.fetch('direct-nameserver')
      assert_equal expected_direct, dns.fetch('nameserver-policy').fetch('rule-set:cn')
      assert_equal ['rcode://success'], dns.fetch('nameserver-policy').fetch('rule-set:private')
      assert_equal true, dns.fetch('direct-nameserver-follow-policy')
      refute dns.key?('fallback')
      refute dns.key?('fallback-filter')
      refute dns.fetch('nameserver-policy').keys.any? { |key| key.start_with?('geosite:') }
      assert_mihomo_valid(path) if mihomo_available?
    end
    with_generated_config(provider_present_values.merge('dns_split_cn_foreign' => false)) do |config, _path|
      dns = config.fetch('dns')
      assert_equal dns.fetch('direct-nameserver'), dns.fetch('nameserver')
      refute dns.fetch('nameserver-policy').key?('rule-set:cn')
      refute dns.key?('fallback')
    end
  end

  def test_dns_local_policy_overrides_private_default_and_retains_other_policies
    values = empty_provider_values([]).merge('ai_ipv4_only' => true, 'config_overrides' => {
      'dns' => { 'nameserver-policy' => { '+.office.lan' => ['192.0.2.53#DIRECT'] } },
      'tun' => { 'inet6-address' => ['fd00:1234::1/126'] }
    })
    with_generated_config(values) do |config, _path|
      policy = config.fetch('dns').fetch('nameserver-policy')
      assert_equal '+.office.lan', policy.keys.first
      assert_equal ['192.0.2.53#DIRECT'], policy.fetch('+.office.lan')
      assert policy.key?('rule-set:private')
      assert policy.key?('rule-set:cn')
      assert policy.keys.any? { |key| key.start_with?('rule-set:openai_domain') }
      assert_equal ['fd00:1234::1/126'], config.fetch('tun').fetch('inet6-address')
    end
  end

  def test_dns_split_rejects_non_boolean_values_without_overwriting_output
    ['false', 'true', [], {}, 1].each do |value|
      Dir.mktmpdir('invalid-dns-split') do |dir|
        input, output = File.join(dir, 'values.yaml'), File.join(dir, 'config.yaml')
        File.write(input, YAML.dump('dns_split_cn_foreign' => value))
        File.write(output, 'keep-existing')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'dns_split_cn_foreign must be true or false'
        assert_equal 'keep-existing', File.read(output)
      end
    end
  end

  def test_dns_mode_doh_ip_and_system_across_split_and_ai_modes
    ai_key = 'rule-set:openai_domain,claude_domain,gemini_domain,copilot_domain,ai_domain'

    with_generated_config(provider_present_values.merge('dns_mode' => 'default')) do |config, _path|
      dns = config.fetch('dns')
      assert_equal %w[223.5.5.5 119.29.29.29], dns.fetch('default-nameserver')
      assert_equal ['https://doh.pub/dns-query#DIRECT', 'https://dns.alidns.com/dns-query#DIRECT'],
                   dns.fetch('proxy-server-nameserver')
      assert_equal ['https://1.1.1.1/dns-query#proxy', 'https://dns.google/dns-query#proxy'],
                   dns.fetch('nameserver')
    end

    [true, false].each do |split|
      [true, false].each do |ai|
        with_generated_config(provider_present_values.merge(
          'dns_mode' => 'doh_ip', 'dns_split_cn_foreign' => split, 'ai_ipv4_only' => ai
        )) do |config, path|
          dns = config.fetch('dns')
          policy = dns.fetch('nameserver-policy')
          expected_default = [
            'https://1.12.12.12/dns-query',
            'https://120.53.53.53/dns-query',
            'https://223.5.5.5/dns-query',
            'https://223.6.6.6/dns-query'
          ]
          expected_domestic = [
            'https://1.12.12.12/dns-query#DIRECT',
            'https://120.53.53.53/dns-query#DIRECT',
            'https://223.5.5.5/dns-query#DIRECT',
            'https://223.6.6.6/dns-query#DIRECT'
          ]
          expected_foreign = [
            'https://1.1.1.1/dns-query#proxy',
            'https://1.0.0.1/dns-query#proxy',
            'https://8.8.8.8/dns-query#proxy',
            'https://8.8.4.4/dns-query#proxy'
          ]
          assert_equal expected_default, dns.fetch('default-nameserver')
          assert_equal expected_domestic, dns.fetch('proxy-server-nameserver')
          assert_equal expected_domestic, dns.fetch('direct-nameserver')
          assert_equal(split ? expected_foreign : expected_domestic, dns.fetch('nameserver'))
          assert_equal ['rcode://success'], policy.fetch('rule-set:private')
          if split
            assert_equal expected_domestic, policy.fetch('rule-set:cn')
          else
            refute policy.key?('rule-set:cn')
          end
          if ai
            expected_ai = [
              'https://1.1.1.1/dns-query#ai&disable-ipv6=true&disable-qtype-65=true',
              'https://1.0.0.1/dns-query#ai&disable-ipv6=true&disable-qtype-65=true',
              'https://8.8.8.8/dns-query#ai&disable-ipv6=true&disable-qtype-65=true',
              'https://8.8.4.4/dns-query#ai&disable-ipv6=true&disable-qtype-65=true'
            ]
            assert_equal expected_ai, policy.fetch(ai_key)
          else
            refute policy.key?(ai_key)
          end
          assert_mihomo_valid(path) if mihomo_available?
        end

        with_generated_config(provider_present_values.merge(
          'dns_mode' => 'system', 'dns_split_cn_foreign' => split, 'ai_ipv4_only' => ai
        )) do |config, path|
          dns = config.fetch('dns')
          policy = dns.fetch('nameserver-policy')
          expected_foreign = [
            'https://1.1.1.1/dns-query#proxy',
            'https://1.0.0.1/dns-query#proxy',
            'https://8.8.8.8/dns-query#proxy',
            'https://8.8.4.4/dns-query#proxy'
          ]
          assert_equal ['system'], dns.fetch('default-nameserver')
          assert_equal ['system'], dns.fetch('proxy-server-nameserver')
          assert_equal ['system'], dns.fetch('direct-nameserver')
          assert_equal(split ? expected_foreign : ['system'], dns.fetch('nameserver'))
          assert_equal ['rcode://success'], policy.fetch('rule-set:private')
          if split
            assert_equal ['system'], policy.fetch('rule-set:cn')
          else
            refute policy.key?('rule-set:cn')
          end
          if ai
            expected_ai = [
              'https://1.1.1.1/dns-query#ai&disable-ipv6=true&disable-qtype-65=true',
              'https://1.0.0.1/dns-query#ai&disable-ipv6=true&disable-qtype-65=true',
              'https://8.8.8.8/dns-query#ai&disable-ipv6=true&disable-qtype-65=true',
              'https://8.8.4.4/dns-query#ai&disable-ipv6=true&disable-qtype-65=true'
            ]
            assert_equal expected_ai, policy.fetch(ai_key)
          else
            refute policy.key?(ai_key)
          end
          assert_mihomo_valid(path) if mihomo_available?
        end
      end
    end
  end

  def test_info_node_exclusion_ad_block_webrtc_tiktok_and_googlefcm
    %w[simple detailed].each do |mode|
      with_generated_config(provider_present_values.merge('group_mode' => mode)) do |config, path|
        rules = config.fetch('rules')
        assert_equal %w[REJECT REJECT-DROP PASS DIRECT], proxy_group(config, 'ad_block').fetch('proxies')
        assert_equal %w[PASS REJECT-DROP REJECT DIRECT], proxy_group(config, 'webrtc').fetch('proxies')
        assert_includes proxy_group(config, 'final').fetch('proxies'), 'webrtc'
        assert_includes rules, 'DOMAIN,stun.l.google.com,webrtc'
        assert_includes rules, 'AND,((NETWORK,UDP),(DST-PORT,3478/5349/5350/19302)),webrtc'

        tiktok_target = mode == 'simple' ? 'media' : 'tiktok'
        google_target = mode == 'simple' ? 'ai' : 'google'
        assert_includes rules, "RULE-SET,tiktok_domain,#{tiktok_target}"
        assert_includes rules, "RULE-SET,googlefcm_domain,#{google_target}"
        assert_operator rules.index("RULE-SET,googlefcm_domain,#{google_target}"), :<,
                        rules.index("RULE-SET,google_domain,#{google_target}")
        assert_operator rules.index("RULE-SET,youtube_domain,#{mode == 'simple' ? 'media' : 'youtube'}"), :<,
                        rules.index("RULE-SET,google_domain,#{google_target}")
        assert_includes config.fetch('dns').fetch('fake-ip-filter'), 'rule-set:googlefcm_domain'

        # AI group and its detailed child groups (including google) include my_proxy.
        ai_proxies = proxy_group(config, 'ai').fetch('proxies')
        assert_includes ai_proxies, 'my_proxy'
        assert_equal 'proxy', ai_proxies.first
        if mode == 'detailed'
          %w[openai claude gemini google].each do |child|
            child_proxies = proxy_group(config, child).fetch('proxies')
            assert_equal 'ai', child_proxies.first, child
            assert_includes child_proxies, 'my_proxy', child
          end
        end

        # Comprehensive AI rulesets & fallback domains route to ai.
        %w[xai_domain perplexity_domain groq_domain cursor_domain windsurf_domain poe_domain huggingface_domain meta_ai_domain].each do |rs|
          assert_includes rules, "RULE-SET,#{rs},ai"
        end
        %w[x.ai grok.com cursor.com windsurf.com openrouter.ai mistral.ai elevenlabs.io midjourney.com suno.com].each do |domain|
          assert_includes rules, "DOMAIN-SUFFIX,#{domain},ai"
        end

        info_samples = ['剩余流量：100GB', '套餐到期：2026-12-31', '🇺🇸 官网失联通知', '重置流量倒计时', '客服TG群']
        real_samples = ['🇭🇰 香港 01', '🇯🇵 日本 东京 01', '🇺🇸 美国 洛杉矶 01', '🇸🇬 新加坡 01', '🇩🇪 德国 01']
        (%w[all_nodes_auto] + REGION_GROUP_NAMES.flat_map { |name| [name, "#{name}_auto"] }).each do |group_name|
          pattern = Regexp.new(proxy_group(config, group_name).fetch('exclude-filter'))
          info_samples.each { |sample| assert_match pattern, sample, "#{group_name} should exclude #{sample}" }
        end
        all_auto_pattern = Regexp.new(proxy_group(config, 'all_nodes_auto').fetch('exclude-filter'))
        real_samples.each { |sample| refute_match all_auto_pattern, sample }
        assert_mihomo_valid(path) if mihomo_available?
      end
    end
  end

  def test_dns_mode_rejects_invalid_values_without_overwriting_output
    ['doh-ip', 'unknown', 123, true, [], {}].each do |value|
      Dir.mktmpdir('invalid-dns-mode') do |dir|
        input, output = File.join(dir, 'values.yaml'), File.join(dir, 'config.yaml')
        File.write(input, YAML.dump('dns_mode' => value))
        File.write(output, 'keep-existing')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'Invalid dns_mode: must be one of default, doh_ip, system'
        assert_equal 'keep-existing', File.read(output)
      end
    end
  end

  def test_sniffer_enables_quic_and_pure_ip_sniffing_and_ai_rules_cover_gemini_gaps
    %w[simple detailed].each do |mode|
      with_generated_config(empty_provider_values([]).merge('group_mode' => mode)) do |config, output_path|
        sniffer = config.fetch('sniffer')
        assert_equal true, sniffer.fetch('enable')
        assert_equal true, sniffer.fetch('force-dns-mapping')
        assert_equal true, sniffer.fetch('parse-pure-ip')
        assert_equal [443, 8443], sniffer.fetch('sniff').fetch('QUIC').fetch('ports')
        assert_equal [443, 5228, 8443], sniffer.fetch('sniff').fetch('TLS').fetch('ports')
        assert_includes sniffer.fetch('skip-domain'), '+.io.mi.com'

        rules = config.fetch('rules')
        openai_policy = mode == 'simple' ? 'ai' : 'openai'
        gemini_policy = mode == 'simple' ? 'ai' : 'gemini'
        claude_policy = mode == 'simple' ? 'ai' : 'claude'
        google_domain_idx = rules.index("RULE-SET,google_domain,#{mode == 'simple' ? 'ai' : 'google'}")
        webrtc_udp_idx = rules.index('AND,((NETWORK,UDP),(DST-PORT,3478/5349/5350/19302)),webrtc')

        %w[chatgpt.livekit.cloud turn.livekit.cloud host.livekit.cloud].each do |domain|
          voice_rule = "DOMAIN-SUFFIX,#{domain},#{openai_policy}"
          voice_idx = rules.index(voice_rule)
          refute_nil voice_idx, "missing #{voice_rule}"
          assert_operator voice_idx, :<, webrtc_udp_idx, "#{voice_rule} must precede global webrtc UDP port rule"
        end

        [
          "DOMAIN,openai-api.arkoselabs.com,#{openai_policy}",
          "DOMAIN,client-api.arkoselabs.com,#{openai_policy}",
          "DOMAIN,tcr9i.chat.openai.com,#{openai_policy}",
          "DOMAIN,waa-pa.clients6.google.com,#{gemini_policy}",
          "DOMAIN,ogads-pa.clients6.google.com,#{gemini_policy}",
          "DOMAIN,daily-cloudcode-pa.sandbox.googleapis.com,#{gemini_policy}",
          "DOMAIN,aitestkitchen.withgoogle.com,#{gemini_policy}",
          "DOMAIN-SUFFIX,ogs.google.com,#{gemini_policy}",
          "DOMAIN-SUFFIX,optimizationguide-pa.googleapis.com,#{gemini_policy}",
          "DOMAIN-SUFFIX,developerprofiles-pa.googleapis.com,#{gemini_policy}",
          "DOMAIN-KEYWORD,aiplatform.googleapis.com,#{gemini_policy}",
          "DOMAIN-SUFFIX,colab.google,#{gemini_policy}",
          "DOMAIN-SUFFIX,colab.research.google.com,#{gemini_policy}",
          "DOMAIN-SUFFIX,projectmariner.google,#{gemini_policy}",
          "DOMAIN-SUFFIX,veo.google,#{gemini_policy}",
          "DOMAIN-SUFFIX,aistudio.google.com,#{gemini_policy}",
          "DOMAIN-SUFFIX,proactivebackend-pa.googleapis.com,#{gemini_policy}",
          "DOMAIN-SUFFIX,claude.com,#{claude_policy}",
          "DOMAIN-SUFFIX,clau.de,#{claude_policy}",
          'DOMAIN-SUFFIX,copilot.com,ai',
          'DOMAIN-SUFFIX,copilot.cloud.microsoft,ai',
          'RULE-SET,jetbrains_ai_domain,ai',
          'RULE-SET,elevenlabs_domain,ai',
          'DOMAIN-REGEX,^bedrock(-runtime|-agent|-agent-runtime)?\.[a-z0-9-]+\.amazonaws\.com$,ai',
          'DOMAIN-SUFFIX,openai.azure.com,ai',
          'DOMAIN-SUFFIX,build.nvidia.com,ai',
          'DOMAIN-SUFFIX,lmarena.ai,ai',
          'DOMAIN-SUFFIX,zed.dev,ai',
          'DOMAIN-SUFFIX,novita.ai,ai',
          'DOMAIN-SUFFIX,cartesia.ai,ai'
        ].each do |rule|
          idx = rules.index(rule)
          refute_nil idx, "missing #{rule}"
          assert_operator idx, :<, google_domain_idx, "#{rule} must precede google_domain"
          assert_operator idx, :<, rules.index('RULE-SET,ai_domain,ai'), "#{rule} must precede ai_domain"
        end

        ms_cn_idx = rules.index('RULE-SET,microsoft_cn_domain,china')
        bing_cn_idx = rules.index('RULE-SET,bing_cn_domain,china')
        onedrive_idx = rules.index('RULE-SET,onedrive_domain,cloud')
        ms_idx = rules.index('RULE-SET,microsoft_domain,cloud')
        dev_idx = rules.index('RULE-SET,dev_domain,dev')
        ehentai_idx = rules.index('RULE-SET,ehentai_domain,adult')
        porn_idx = rules.index('RULE-SET,porn_domain,adult')
        [ms_cn_idx, bing_cn_idx, onedrive_idx, ms_idx, dev_idx, ehentai_idx, porn_idx].each { |i| refute_nil i }
        assert_operator ms_cn_idx, :<, onedrive_idx
        assert_operator bing_cn_idx, :<, ms_idx
        assert_operator google_domain_idx, :<, dev_idx
        assert_operator ms_idx, :<, dev_idx
        assert_operator dev_idx, :<, ehentai_idx
        assert_operator ehentai_idx, :<, porn_idx

        assert_mihomo_valid(output_path) if mihomo_available?
      end
    end
  end

  def test_group_display_order_default_hidden_groups_and_custom_hidden_groups
    expected_visible_simple = %w[
      proxy my_proxy
      ai media bahamut chat dev game cloud apple apple_download download adult
      china ad_block final
      all_nodes hk jp tw sg us kr eu others
    ]
    expected_visible_detailed = %w[
      proxy my_proxy
      ai openai claude gemini google
      media youtube netflix tiktok bahamut
      chat telegram
      dev github
      game steam
      cloud apple apple_download
      download adult
      china ad_block final
      all_nodes hk jp tw sg us kr eu others
    ]
    default_hidden = %w[webrtc default domestic other]

    { 'simple' => expected_visible_simple, 'detailed' => expected_visible_detailed }.each do |mode, expected_visible|
      with_generated_config(empty_provider_values([]).merge('group_mode' => mode)) do |config, path|
        groups = config.fetch('proxy-groups')
        visible_names = groups.reject { |g| g['hidden'] == true }.map { |g| g.fetch('name') }
        assert_equal expected_visible, visible_names, mode
        default_hidden.each do |name|
          assert_equal true, proxy_group(config, name)['hidden'], "#{name} should be hidden by default"
        end
        assert_mihomo_valid(path) if mihomo_available?
      end
    end

    # Custom group_providers & failover appear in the top core exit section before ai,
    # and hidden_groups hides arbitrary built-in or custom groups cleanly.
    values = provider_present_values.merge(
      'group_mode' => 'detailed',
      'proxy_providers' => [
        { 'name' => 'vps_bv', 'url' => 'https://example.com/bv.yaml' },
        { 'name' => 'vps_cc', 'url' => 'https://example.com/cc.yaml' }
      ],
      'group_providers' => { 'vps_bv' => ['vps_bv'], 'vps_cc' => ['vps_cc'] },
      'failover' => { 'primary' => ['vps_bv'], 'backup' => ['vps_cc'] },
      'hidden_groups' => %w[download adult bahamut kr eu vps_cc nonexistent_mode_group]
    )
    with_generated_config(values) do |config, path|
      visible_names = config.fetch('proxy-groups').reject { |g| g['hidden'] == true }.map { |g| g.fetch('name') }
      assert_equal %w[proxy my_proxy vps_bv failover ai], visible_names.first(5)
      %w[download adult bahamut kr eu vps_cc].each do |name|
        assert_equal true, proxy_group(config, name)['hidden'], "#{name} should be hidden by hidden_groups"
      end
      assert_mihomo_valid(path) if mihomo_available?
    end

    # Invalid hidden_groups fails cleanly without overwriting output.
    ['adult', [123], ['  ']].each do |invalid|
      Dir.mktmpdir('invalid-hidden-groups') do |dir|
        input, output = File.join(dir, 'values.yaml'), File.join(dir, 'config.yaml')
        File.write(input, YAML.dump('hidden_groups' => invalid))
        File.write(output, 'keep-existing')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'hidden_groups'
        assert_equal 'keep-existing', File.read(output)
      end
    end
  end

  def test_ai_ipv4_dns_is_opt_in_and_does_not_disable_global_ipv6
    key = 'rule-set:openai_domain,claude_domain,gemini_domain,copilot_domain,ai_domain'
    extra_rs_key = 'rule-set:xai_domain,perplexity_domain,groq_domain,cursor_domain,windsurf_domain,poe_domain,huggingface_domain,meta_ai_domain,jetbrains_ai_domain,elevenlabs_domain'
    youtube_rs_key = 'rule-set:youtube_domain'
    google_rs_key = 'rule-set:googlefcm_domain,google_domain,google_cn_domain'
    google_fakeip_key = 'rule-set:google_domain,google_cn_domain'
    extra_matchers = %w[
      waa-pa.clients6.google.com
      ogads-pa.clients6.google.com
      daily-cloudcode-pa.sandbox.googleapis.com
      autopush-cloudcode-pa.sandbox.googleapis.com
      aitestkitchen.withgoogle.com
      mariner.google.com
      +.ogs.google.com
      +.optimizationguide-pa.googleapis.com
      +.developerprofiles-pa.googleapis.com
      +.aiplatform.googleapis.com
      +.colab.google
      +.colab.research.google.com
      +.jules.google
      +.jules.google.com
      +.idx.google.com
      +.firebase.studio
      +.opal.withgoogle.com
      +.projectmariner.google
      +.veo.google
      +.imagen.google
      +.whisk.google
    ]
    extra_key = extra_matchers.join(',')
    ai_domain_matchers_sample = %w[
      openai-api.arkoselabs.com
      bedrock-runtime.*.amazonaws.com
      +.openai.azure.com
      +.build.nvidia.com
      +.sora.com
      +.claude.gg
      +.models.github.ai
      +.openrouter.ai
      +.lmarena.ai
      +.zed.dev
      +.midjourney.com
      +.mistral.ai
      +.suno.com
    ]
    [false, true].each do |split|
      %w[basic compat].each do |filter_mode|
        values = empty_provider_values([]).merge('web_secret' => 'test-only', 'dns_split_cn_foreign' => split,
          'fake_ip_filter_mode' => filter_mode, 'config_overrides' => { 'ipv6' => true, 'dns' => { 'ipv6' => true } })
        baseline = nil
        with_generated_config(values) do |config, _path|
          baseline = config
          refute config.fetch('dns').fetch('nameserver-policy', {}).key?(key)
          refute config.fetch('dns').fetch('nameserver-policy', {}).key?(extra_rs_key)
          refute config.fetch('dns').fetch('nameserver-policy', {}).key?(youtube_rs_key)
          refute config.fetch('dns').fetch('nameserver-policy', {}).key?(google_rs_key)
          refute config.fetch('dns').fetch('nameserver-policy', {}).key?(extra_key)
          refute_includes config.fetch('dns').fetch('fake-ip-filter'), key
          refute_includes config.fetch('dns').fetch('fake-ip-filter'), extra_rs_key
          refute_includes config.fetch('dns').fetch('fake-ip-filter'), google_fakeip_key
          extra_matchers.each { |matcher| refute_includes config.fetch('dns').fetch('fake-ip-filter'), matcher }
          ai_domain_matchers_sample.each { |matcher| refute_includes config.fetch('dns').fetch('fake-ip-filter'), matcher }
        end
        with_generated_config(values.merge('ai_ipv4_only' => false)) { |config, _path| assert_equal baseline, config }
        with_generated_config(values.merge('ai_ipv4_only' => true)) do |config, path|
          dns = config.fetch('dns')
          policy = dns.fetch('nameserver-policy')
          assert_equal true, config.fetch('ipv6')
          assert_equal true, dns.fetch('ipv6')
          assert_equal 'fc00::/18', dns.fetch('fake-ip-range6')
          assert_equal baseline.fetch('dns').fetch('nameserver'), dns.fetch('nameserver')
          assert_equal true, dns.fetch('direct-nameserver-follow-policy')
          assert_includes dns.fetch('fake-ip-filter'), key
          assert_includes dns.fetch('fake-ip-filter'), extra_rs_key
          assert_includes dns.fetch('fake-ip-filter'), google_fakeip_key
          extra_matchers.each { |matcher| assert_includes dns.fetch('fake-ip-filter'), matcher }
          ai_domain_matchers_sample.each { |matcher| assert_includes dns.fetch('fake-ip-filter'), matcher }
          assert_operator policy.keys.index(youtube_rs_key), :<, policy.keys.index(google_rs_key)
          assert_equal dns.fetch('nameserver'), policy.fetch(youtube_rs_key)
          policy.fetch(youtube_rs_key).each { |url| refute_includes url, 'disable-ipv6=true' }
          ai_domain_policy_keys = policy.keys.select do |k|
            ai_domain_matchers_sample.any? { |matcher| k.split(',').include?(matcher) }
          end
          refute_empty ai_domain_policy_keys
          ai_domain_policy_keys.each { |k| assert_operator k.bytesize, :<, 1024 }
          ai_domain_matchers = policy.keys
                                  .reject { |k| ['rule-set:private', 'rule-set:cn', key, extra_rs_key, youtube_rs_key, google_rs_key, extra_key].include?(k) }
                                  .flat_map { |k| k.split(',') }
          ai_domain_matchers_sample.each { |matcher| assert_includes ai_domain_matchers, matcher }
          assert_equal baseline.fetch('dns').fetch('fake-ip-filter'),
                       dns.fetch('fake-ip-filter') - [key, extra_rs_key, google_fakeip_key, *extra_matchers, *ai_domain_matchers]
          [key, extra_rs_key, google_rs_key, extra_key, *ai_domain_policy_keys].each do |policy_key|
            policy.fetch(policy_key).each do |url|
              assert_includes url, '#ai&disable-ipv6=true&disable-qtype-65=true'
            end
          end
          key.delete_prefix('rule-set:').split(',').each do |name|
            assert_equal 'domain', config.fetch('rule-providers').fetch(name).fetch('behavior')
          end
          assert policy.key?('rule-set:cn') if split
          assert_equal ['rcode://success'], policy.fetch('rule-set:private')
          refute dns.key?('fallback')
          refute dns.key?('fallback-filter')
          rules = config.fetch('rules')
          ruleset_reject = 'AND,((IP-CIDR6,::/0,no-resolve),(OR,((RULE-SET,openai_domain),(RULE-SET,claude_domain),(RULE-SET,gemini_domain),(RULE-SET,copilot_domain),(RULE-SET,ai_domain)))),REJECT'
          extra_reject = rules.find { |rule| rule.start_with?('AND,((IP-CIDR6,::/0,no-resolve),(OR,((DOMAIN,waa-pa.clients6.google.com)') && rule.end_with?('))),REJECT') }
          google_reject = 'AND,((IP-CIDR6,::/0,no-resolve),(OR,((RULE-SET,googlefcm_domain),(RULE-SET,google_domain),(RULE-SET,google_cn_domain)))),REJECT'
          assert_includes rules, ruleset_reject
          refute_nil extra_reject
          assert_includes rules, google_reject
          assert_includes extra_reject, '(DOMAIN,openai-api.arkoselabs.com)'
          assert_includes extra_reject, '(DOMAIN-SUFFIX,chatgpt.com)'
          assert_includes extra_reject, '(DOMAIN-SUFFIX,claude.ai)'
          assert_includes extra_reject, '(DOMAIN-SUFFIX,openrouter.ai)'
          assert_includes extra_reject, '(DOMAIN-SUFFIX,openai.azure.com)'
          assert_includes extra_reject, '(DOMAIN-REGEX,^bedrock(-runtime|-agent|-agent-runtime)?\.[a-z0-9-]+\.amazonaws\.com$)'
          assert_includes extra_reject, '(DOMAIN-KEYWORD,aiplatform.googleapis.com)'
          openai_idx = rules.index('RULE-SET,openai_domain,ai')
          youtube_idx = rules.index('RULE-SET,youtube_domain,media')
          google_fcm_idx = rules.index('RULE-SET,googlefcm_domain,ai')
          assert_operator rules.index(ruleset_reject), :<, openai_idx
          assert_operator rules.index(extra_reject), :<, openai_idx
          assert_operator youtube_idx, :<, rules.index(google_reject)
          assert_operator rules.index(google_reject), :<, google_fcm_idx
          assert_equal baseline.fetch('rules'), rules - [ruleset_reject, extra_reject, google_reject]
          assert_equal baseline.fetch('proxy-groups'), config.fetch('proxy-groups')
          assert_mihomo_valid(path) if mihomo_available?
        end
      end
    end
  end

  def test_top_level_ipv6_option_enables_all_layers_and_tun_route_excludes
    with_generated_config(empty_provider_values([])) do |config, _path|
      assert_equal false, config.fetch('ipv6')
      assert_equal false, config.fetch('dns').fetch('ipv6')
      refute config.fetch('tun').key?('route-exclude-address')
    end

    with_generated_config(empty_provider_values([]).merge('ipv6' => true)) do |config, path|
      assert_equal true, config.fetch('ipv6')
      assert_equal true, config.fetch('dns').fetch('ipv6')
      assert_equal ['fdfe:dcba:9876::1/126'], config.fetch('tun').fetch('inet6-address')
      assert_equal %w[fe80::/10 ff00::/8], config.fetch('tun').fetch('route-exclude-address')
      refute_includes config.fetch('tun').fetch('route-exclude-address'), 'fc00::/7'
      refute_includes config.fetch('tun').fetch('route-exclude-address'), 'fc00::/18'
      assert_mihomo_valid(path) if mihomo_available?
    end

    # config_overrides still wins over top-level ipv6.
    with_generated_config(empty_provider_values([]).merge(
      'ipv6' => true,
      'config_overrides' => { 'dns' => { 'ipv6' => false } }
    )) do |config, _path|
      assert_equal true, config.fetch('ipv6')
      assert_equal false, config.fetch('dns').fetch('ipv6')
      assert_equal %w[fe80::/10 ff00::/8], config.fetch('tun').fetch('route-exclude-address')
    end

    # Legacy config_overrides.ipv6: true also gets TUN link-local/multicast exclusions,
    # while explicit config_overrides.ipv6: false turns them off.
    with_generated_config(empty_provider_values([]).merge(
      'config_overrides' => { 'ipv6' => true }
    )) do |config, _path|
      assert_equal %w[fe80::/10 ff00::/8], config.fetch('tun').fetch('route-exclude-address')
    end
    with_generated_config(empty_provider_values([]).merge(
      'ipv6' => true,
      'config_overrides' => { 'ipv6' => false }
    )) do |config, _path|
      assert_equal false, config.fetch('ipv6')
      refute config.fetch('tun').key?('route-exclude-address')
    end
  end

  def test_ipv6_flag_rejects_non_booleans_without_overwriting_output
    ['false', 'true', 1, [], {}, nil].each do |value|
      Dir.mktmpdir('invalid-ipv6') do |dir|
        input, output = File.join(dir, 'values.yaml'), File.join(dir, 'config.yaml')
        File.write(input, YAML.dump('ipv6' => value))
        File.write(output, 'keep-existing')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'ipv6 must be true or false'
        assert_equal 'keep-existing', File.read(output)
      end
    end
  end

  def test_ai_ipv4_flag_rejects_non_booleans_without_overwriting_output
    ['false', 'true', 0, [], {}, nil].each do |value|
      Dir.mktmpdir('invalid-ai-ipv4') do |dir|
        input, output = File.join(dir, 'values.yaml'), File.join(dir, 'config.yaml')
        File.write(input, YAML.dump('ai_ipv4_only' => value))
        File.write(output, 'keep-existing')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'ai_ipv4_only must be true or false'
        assert_equal 'keep-existing', File.read(output)
      end
    end
  end

  def test_ai_ipv4_config_overrides_still_have_final_priority
    key = 'rule-set:openai_domain,claude_domain,gemini_domain,copilot_domain,ai_domain'
    values = empty_provider_values([]).merge('ai_ipv4_only' => true,
      'config_overrides' => { 'dns' => { 'nameserver-policy' => { key => ['1.1.1.1'] }, 'fake-ip-filter' => [] } })
    with_generated_config(values) do |config, _path|
      assert_equal ['1.1.1.1'], config.fetch('dns').fetch('nameserver-policy').fetch(key)
      assert_empty config.fetch('dns').fetch('fake-ip-filter')
    end
  end

  def test_final_config_overrides_merge_ipv6_and_experimental_settings
    values = provider_present_values.merge('config_overrides' => {
                                             'ipv6' => true,
                                             'dns' => { 'ipv6' => true },
                                             'experimental' => { 'dialer-ip4p-convert' => true }
                                           })
    with_generated_config(values) do |config, _output_path|
      assert_equal true, config.fetch('ipv6')
      assert_equal true, config.fetch('dns').fetch('ipv6')
      assert_equal true, config.fetch('experimental').fetch('dialer-ip4p-convert')
      assert_equal 'fake-ip', config.fetch('dns').fetch('enhanced-mode')
      assert_includes config.fetch('dns').fetch('nameserver'), 'https://1.1.1.1/dns-query#proxy'
      assert_includes config.fetch('dns').fetch('fake-ip-filter'), '*.lan'
      assert_equal values.fetch('local_proxies'), config.fetch('proxies')
      assert_equal 'https://example.com/subscription.yaml',
                   config.fetch('proxy-providers').fetch('remote_provider').fetch('url')
      refute config.key?('config_overrides')
    end
  end

  def test_final_overrides_replace_lists_and_preserve_false_and_null
    values = empty_provider_values([]).merge(
      'port' => 7897,
      'fake_ip_filter' => ['+.append.example'],
      'config_overrides' => {
        'mixed-port' => 8888,
        'allow-lan' => false,
        'dns' => { 'enable' => false, 'nameserver' => ['1.1.1.1'], 'fake-ip-filter' => [] },
        'rules' => ['MATCH,DIRECT'],
        'experimental' => { 'custom-plugin-option' => nil }
      }
    )
    with_generated_config(values) do |config, _output_path|
      assert_equal 8888, config.fetch('mixed-port')
      assert_equal false, config.fetch('allow-lan')
      assert_equal false, config.fetch('dns').fetch('enable')
      assert_equal ['1.1.1.1'], config.fetch('dns').fetch('nameserver')
      assert_empty config.fetch('dns').fetch('fake-ip-filter')
      assert_equal ['MATCH,DIRECT'], config.fetch('rules')
      assert_nil config.fetch('experimental').fetch('custom-plugin-option')
    end
  end

  def test_empty_overrides_leave_output_unchanged
    values = empty_provider_values([]).merge('web_secret' => 'test-secret')
    original = nil
    with_generated_config(values) { |_config, path| original = File.read(path) }
    with_generated_config(values.merge('config_overrides' => {})) do |_config, path|
      assert_equal original, File.read(path)
    end
  end

  def test_override_does_not_mutate_other_yaml_alias_users
    values = provider_present_values.merge('config_overrides' => {
                                             'provider_defaults' => { 'health-check' => { 'interval' => 999 } }
                                           })
    with_generated_config(values) do |config, _output_path|
      assert_equal 999, config.fetch('provider_defaults').fetch('health-check').fetch('interval')
      assert_equal 300, config.fetch('proxy-providers').fetch('remote_provider').fetch('health-check').fetch('interval')
    end
  end

  def test_invalid_config_overrides_do_not_overwrite_output
    [[], false, 123, 'not-a-mapping'].each do |overrides|
      Dir.mktmpdir('mihomo-invalid-overrides') do |directory|
        input = File.join(directory, 'values.yaml')
        output = File.join(directory, 'config.yaml')
        File.write(input, YAML.dump(empty_provider_values([]).merge('config_overrides' => overrides)))
        File.write(output, 'existing-config')
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'config_overrides must be a mapping'
        assert_equal 'existing-config', File.read(output)
      end
    end
  end

  def test_ipv6_overridden_config_validates_with_mihomo
    skip 'mihomo executable is unavailable' unless mihomo_available?

    values = empty_provider_values([]).merge('config_overrides' => {
                                               'ipv6' => true, 'dns' => { 'ipv6' => true }
                                             })
    with_generated_config(values) do |_config, output_path|
      assert_mihomo_valid(output_path)
    end
  end

  def test_user_override_keys_appear_first_at_each_mapping_level
    overrides = {
      'experimental' => { 'dialer-ip4p-convert' => true },
      'ipv6' => true,
      'dns' => { 'ipv6' => true, 'nameserver' => ['1.1.1.1'] }
    }
    with_generated_config(empty_provider_values([]).merge('config_overrides' => overrides)) do |config, path|
      assert_equal %w[experimental ipv6 dns], config.keys.first(3)
      assert_equal %w[ipv6 nameserver], config.fetch('dns').keys.first(2)
      assert_equal true, config.fetch('dns').fetch('ipv6')
      assert_equal ['1.1.1.1'], config.fetch('dns').fetch('nameserver')
      assert_equal 'fake-ip', config.fetch('dns').fetch('enhanced-mode')
      assert_equal 1, File.read(path).scan(/^dns:/).length
    end
  end

  def test_basic_fake_ip_filter_keeps_common_exceptions_and_appends_user_entries
    values = empty_provider_values([]).merge('fake_ip_filter' => ['+.my-device.test', '*.lan'])
    with_generated_config(values) do |config, path|
      filters = config.fetch('dns').fetch('fake-ip-filter')
      assert_equal 21, filters.length
      assert_includes filters, 'rule-set:private'
      assert_includes filters, 'rule-set:googlefcm_domain'
      %w[localhost *.lan *.local +.pool.ntp.org stun.*.* +.msftconnecttest.com +.my-device.test].each do |entry|
        assert_includes filters, entry
      end
      assert_equal 1, filters.count('*.lan')
      refute_includes filters, 'music.163.com'
      assert_mihomo_valid(path) if mihomo_available?
    end
  end

  def test_compat_fake_ip_filter_preserves_legacy_service_exceptions
    values = empty_provider_values([]).merge('fake_ip_filter_mode' => 'compat')
    with_generated_config(values) do |config, path|
      filters = config.fetch('dns').fetch('fake-ip-filter')
      assert_equal 91, filters.length
      assert_includes filters, 'rule-set:private'
      assert_includes filters, 'rule-set:googlefcm_domain'
      %w[music.163.com time7.*.com +.srv.nintendo.net +.nflxvideo.net *.ffxiv.com].each do |entry|
        assert_includes filters, entry
      end
      assert_mihomo_valid(path) if mihomo_available?
    end
  end

  def test_invalid_fake_ip_filter_mode_fails_without_writing_output
    Dir.mktmpdir('mihomo-invalid-filter-mode') do |directory|
      input = File.join(directory, 'values.yaml')
      output = File.join(directory, 'config.yaml')
      File.write(input, YAML.dump(empty_provider_values([]).merge('fake_ip_filter_mode' => 'typo')))
      _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
      refute status.success?
      assert_includes stderr, 'fake_ip_filter_mode must be basic or compat'
      refute File.exist?(output)
    end
  end

  def wireguard_entry(extra = {})
    {
      'name' => 'office', 'server' => '192.0.2.10', 'port' => 51_820, 'ip' => '10.7.0.2',
      'private-key' => ['01' * 32].pack('H*').then { |bytes| [bytes].pack('m0') },
      'public-key' => ['02' * 32].pack('H*').then { |bytes| [bytes].pack('m0') },
      'allowed-ips' => ['10.7.0.0/24', '192.168.50.0/24']
    }.merge(extra)
  end

  def test_wireguard_quick_config_adds_isolated_group_and_priority_routes
    %w[simple detailed].each do |mode|
      values = empty_provider_values([]).merge('group_mode' => mode, 'wireguard' => [wireguard_entry],
                                               'local_rules' => ['IP-CIDR,10.7.0.1/32,DIRECT,no-resolve'])
      with_generated_config(values) do |config, path|
        node = config.fetch('proxies').find { |proxy| proxy['name'] == 'wg_office_node' }
        refute_nil node
        assert_equal 'wireguard', node.fetch('type')
        assert_equal wireguard_entry.fetch('allowed-ips'), node.fetch('allowed-ips')
        assert_equal true, node.fetch('udp')
        assert_equal %w[wg_office_node REJECT], proxy_group(config, 'wg_office').fetch('proxies')
        assert_equal ['DIRECT'], proxy_group(config, 'my_proxy').fetch('proxies')
        assert_includes proxy_group(config, 'final').fetch('proxies'), 'wg_office'
        refute_includes proxy_group(config, 'final').fetch('proxies'), 'wg_office_node'
        %w[proxy default all_nodes hk].each do |name|
          refute_includes proxy_group(config, name).fetch('proxies', []), 'wg_office'
          refute_includes proxy_group(config, name).fetch('proxies', []), 'wg_office_node'
        end
        rules = config.fetch('rules')
        assert_equal 'IP-CIDR,10.7.0.1/32,DIRECT,no-resolve', rules.first
        %w[10.7.0.0/24 192.168.50.0/24].each do |cidr|
          rule = "IP-CIDR,#{cidr},wg_office,no-resolve"
          assert_includes rules, rule
          assert_operator rules.index(rule), :<, rules.index('DST-PORT,22,DIRECT')
          assert_operator rules.index(rule), :<, rules.index('RULE-SET,private_ip,DIRECT,no-resolve')
        end
        assert_mihomo_valid(path) if mihomo_available?
      end
    end
  end

  def test_wireguard_explicit_ipv6_routes_domains_and_node_options
    entry = wireguard_entry(
      'allowed-ips' => ['0.0.0.0/0', '::/0'],
      'routes' => ['192.168.50.0/24', 'fd00:50::/64'],
      'domains' => ['NAS.OFFICE.test', 'nas.office.test'],
      'ipv6' => 'fd00:50::2', 'ip-version' => 'ipv6-prefer', 'mtu' => 1420,
      'persistent-keepalive' => 25, 'refresh-server-ip-interval' => 60,
      'pre-shared-key' => ['03' * 32].pack('H*').then { |bytes| [bytes].pack('m0') }
    )
    with_generated_config(empty_provider_values([]).merge('wireguard' => [entry])) do |config, path|
      rules = config.fetch('rules')
      assert_includes rules, 'IP-CIDR,192.168.50.0/24,wg_office,no-resolve'
      assert_includes rules, 'IP-CIDR6,fd00:50::/64,wg_office,no-resolve'
      assert_equal 1, rules.count('DOMAIN-SUFFIX,nas.office.test,wg_office')
      refute(rules.any? { |rule| rule.include?('/0,wg_office') })
      node = config.fetch('proxies').find { |proxy| proxy['name'] == 'wg_office_node' }
      %w[private-key public-key pre-shared-key allowed-ips ipv6 ip-version mtu persistent-keepalive
         refresh-server-ip-interval].each do |key|
        assert_equal entry.fetch(key), node.fetch(key), key
      end
      refute node.key?('routes')
      refute node.key?('domains')
      assert_mihomo_valid(path) if mihomo_available?
    end
  end

  def test_wireguard_domain_only_and_multiple_tunnels
    entries = [
      wireguard_entry('allowed-ips' => ['0.0.0.0/0'], 'routes' => [], 'domains' => ['office.test']),
      wireguard_entry('name' => 'home', 'allowed-ips' => ['192.168.60.0/24'])
    ]
    with_generated_config(empty_provider_values([]).merge('wireguard' => entries)) do |config, _path|
      assert_equal(%w[wg_office_node wg_home_node], config.fetch('proxies').map { |node| node.fetch('name') })
      rules = config.fetch('rules')
      assert_includes rules, 'DOMAIN-SUFFIX,office.test,wg_office'
      refute(rules.any? { |rule| rule.start_with?('IP-CIDR') && rule.include?(',wg_office,') })
      assert_includes rules, 'IP-CIDR,192.168.60.0/24,wg_home,no-resolve'
      assert_equal %w[wg_home_node REJECT], proxy_group(config, 'wg_home').fetch('proxies')
    end
  end

  def test_invalid_wireguard_quick_configs_fail_without_exposing_keys_or_writing_output
    invalid_entries = [
      false, {}, ['not-a-mapping'], [wireguard_entry, wireguard_entry],
      [wireguard_entry('name' => 'office_node'), wireguard_entry],
      [wireguard_entry('name' => 'unsafe,REJECT')],
      [wireguard_entry('port' => 0)], [wireguard_entry('port' => '51820')],
      [wireguard_entry('server' => '')], [wireguard_entry('ip' => 'invalid')],
      [wireguard_entry('ipv6' => '10.7.0.2')],
      [wireguard_entry('private-key' => 'SECRET-MUST-NOT-APPEAR')],
      [wireguard_entry('public-key' => nil)],
      [wireguard_entry('pre-shared-key' => 'SECRET-MUST-NOT-APPEAR')],
      [wireguard_entry('allowed-ips' => [])],
      [wireguard_entry('allowed-ips' => ['10.7.0.0/99'])],
      [wireguard_entry('allowed-ips' => ['0.0.0.0/0'])],
      [wireguard_entry('allowed-ips' => ['::/0'])],
      [wireguard_entry('routes' => [])],
      [wireguard_entry('routes' => ['172.16.0.0/24'])],
      [wireguard_entry('domains' => ['office.test,DIRECT'])],
      [wireguard_entry('peers' => [])], [wireguard_entry('type' => 'ss')]
    ]
    invalid_entries.each do |entries|
      Dir.mktmpdir('mihomo-invalid-wireguard') do |directory|
        input = File.join(directory, 'values.yaml')
        output = File.join(directory, 'config.yaml')
        File.write(input, YAML.dump(empty_provider_values([]).merge('wireguard' => entries)))
        File.write(output, 'existing-config')
        stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'wireguard'
        refute_includes stdout + stderr, 'SECRET-MUST-NOT-APPEAR'
        assert_equal 'existing-config', File.read(output)
      end
    end
  end

  def test_wireguard_names_cannot_collide_with_manual_nodes_or_groups
    collisions = [
      { 'local_proxies' => [handwritten_proxy(name: 'wg_office_node')] },
      { 'local_proxy_groups' => [{ 'name' => 'wg_office', 'type' => 'select', 'proxies' => ['DIRECT'] }] }
    ]
    collisions.each do |collision|
      Dir.mktmpdir('mihomo-wireguard-collision') do |directory|
        input = File.join(directory, 'values.yaml')
        output = File.join(directory, 'config.yaml')
        File.write(input, YAML.dump(empty_provider_values([]).merge(collision).merge('wireguard' => [wireguard_entry])))
        _stdout, stderr, status = Open3.capture3(RbConfig.ruby, GENERATOR, '-v', input, '-t', TEMPLATE, '-o', output)
        refute status.success?
        assert_includes stderr, 'conflicts with an existing node or group'
        refute File.exist?(output)
      end
    end
  end

  def test_generated_config_omits_global_client_fingerprint
    values = empty_provider_values([])

    with_generated_config(values) do |config, _output_path|
      refute config.key?('global-client-fingerprint')
    end
  end

  def test_node_level_client_fingerprint_passes_through
    proxy = handwritten_proxy(extra: { 'client-fingerprint' => 'chrome' })
    values = empty_provider_values([proxy])

    with_generated_config(values) do |config, _output_path|
      generated_proxy = config.fetch('proxies').find { |item| item.fetch('name') == proxy.fetch('name') }

      assert_equal proxy, generated_proxy
    end
  end

  def test_handwritten_only_config_validates_with_mihomo
    skip 'mihomo executable is unavailable' unless mihomo_available?

    values = empty_provider_values([handwritten_proxy])

    with_generated_config(values) do |_config, output_path|
      assert_mihomo_valid(output_path)
    end
  end

  def test_direct_only_config_validates_with_mihomo
    skip 'mihomo executable is unavailable' unless mihomo_available?

    values = empty_provider_values([])

    with_generated_config(values) do |_config, output_path|
      assert_mihomo_valid(output_path)
    end
  end
end
