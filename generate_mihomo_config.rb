#!/usr/bin/env ruby
# frozen_string_literal: true

require 'erb'
require 'optparse'
require 'pathname'
require 'psych'
require 'securerandom'
require_relative 'lib/wireguard_config'
require_relative 'lib/failover_config'

DEFAULT_TEMPLATE = 'config-template.yaml.erb'
DEFAULT_OUTPUT = 'config.yaml'
DEFAULT_SCALARS = {
  'port' => 7890,
  'web_port' => 9090,
  'tun_device' => 'utun-mihomo',
  'dns_mode' => 'default',
  'dns_split_cn_foreign' => true,
  'group_mode' => 'simple'
}.freeze

def usage(parser)
  warn parser
  exit 1
end

def load_yaml_string(yaml_text, source_name = 'values.yaml')
  Psych.safe_load(yaml_text, permitted_classes: [], aliases: true) || {}
rescue Psych::SyntaxError => e
  detail = [e.problem, e.context].compact.join(' ').strip
  if e.line && (e.line > 1 || e.column > 1)
    location = "#{source_name}:#{e.line}:#{e.column}"
  else
    location = "#{source_name}（行号不可靠，通常是同级键的缩进不一致）"
  end
  warn "YAML parse error in #{location}: #{detail}"
  exit 1
end

def load_yaml_file(path)
  load_yaml_string(File.read(path), path)
rescue Errno::ENOENT
  warn "File not found: #{path}"
  exit 1
end

def blank_value?(value)
  value.nil? || (value.is_a?(String) && value.strip.empty?)
end

def apply_defaults(values)
  normalized = values.transform_keys(&:to_s)
  applied = {}

  DEFAULT_SCALARS.each do |key, default_value|
    next if key == 'group_mode' && normalized.key?('group-mode')
    next unless blank_value?(normalized[key])

    normalized[key] = default_value
    applied[key] = default_value
  end

  if blank_value?(normalized['web_secret'])
    normalized['web_secret'] = SecureRandom.uuid
    applied['web_secret'] = normalized['web_secret']
  end

  [normalized, applied]
end

def yaml_scalar(value)
  dumped = Psych.dump(value)
  dumped.sub(/\A---\s*\n?/, '').sub(/\n\.\.\.\s*\z/, '').strip
end

def append_fake_ip_filter(output, extra_filters)
  return output if extra_filters.empty?

  parsed_output = Psych.safe_load(output, permitted_classes: [], aliases: true) || {}
  existing_filters = Array(parsed_output.dig('dns', 'fake-ip-filter')).map(&:to_s)
  filters_to_insert = extra_filters.map(&:to_s).uniq - existing_filters
  return output if filters_to_insert.empty?

  lines = output.lines
  key_index = lines.index { |line| line.match?(/^\s*fake-ip-filter:\s*$/) }

  unless key_index
    warn 'Could not find dns.fake-ip-filter in rendered output'
    exit 1
  end

  key_indent = lines[key_index][/^\s*/].size
  insert_at = key_index + 1

  while insert_at < lines.length
    line = lines[insert_at]
    stripped = line.strip
    indent = line[/^\s*/].size

    break if stripped.empty? && indent <= key_indent
    break if stripped.start_with?('#') && indent <= key_indent
    break if !stripped.empty? && indent <= key_indent

    insert_at += 1
  end

  new_lines = filters_to_insert.map do |filter|
    "#{' ' * (key_indent + 2)}- #{yaml_scalar(filter)}\n"
  end

  lines.insert(insert_at, *new_lines)
  lines.join
end

# Mappings merge recursively; arrays and scalars (including false/nil) replace.
# Non-mutating merge prevents a YAML anchor shared by other groups from changing.
def deep_merge_config(base, overrides)
  merged = base.merge(overrides) do |_key, original, replacement|
    if original.is_a?(Hash) && replacement.is_a?(Hash)
      deep_merge_config(original, replacement)
    else
      replacement
    end
  end
  # Keep explicit settings first, in the user's order, without duplicate keys.
  (overrides.keys + base.keys).uniq.to_h { |key| [key, merged.fetch(key)] }
end

def apply_config_overrides(output, overrides)
  return output if overrides.nil?

  unless overrides.is_a?(Hash)
    warn 'config_overrides must be a mapping'
    exit 1
  end
  return output if overrides.empty?

  config = Psych.safe_load(output, permitted_classes: [], aliases: true)
  Psych.dump(deep_merge_config(config, overrides))
end

class TemplateContext
  PROVIDER_REQUIRED_KEYS = %w[name url].freeze
  LOCAL_PROXY_REQUIRED_KEYS = %w[name type server port].freeze
  LOCAL_PROXY_GROUP_REQUIRED_KEYS = %w[name type].freeze
  CUSTOM_RULE_PROVIDER_REQUIRED_KEYS = %w[name behavior format policy].freeze
  CUSTOM_RULE_PROVIDER_TYPES = %w[http file].freeze
  CUSTOM_RULE_PROVIDER_BEHAVIORS = %w[domain ipcidr classical].freeze
  CUSTOM_RULE_PROVIDER_FORMATS = %w[yaml text mrs].freeze
  VALID_GROUP_MODES = %w[simple detailed].freeze
  VALID_DNS_MODES = %w[default doh_ip system].freeze
  SIMPLE_GROUP_NAMES = %w[ai media chat dev game cloud download adult china other].freeze
  ALWAYS_SERVICE_GROUP_NAMES = %w[bahamut apple apple_download].freeze
  DETAILED_GROUP_PARENTS = {
    'openai' => 'ai', 'claude' => 'ai', 'gemini' => 'ai', 'google' => 'ai',
    'youtube' => 'media', 'netflix' => 'media', 'tiktok' => 'media', 'bahamut' => 'tw',
    'telegram' => 'chat',
    'github' => 'dev',
    'steam' => 'game',
    'apple' => 'cloud', 'apple_download' => 'DIRECT'
  }.freeze
  DEFAULT_HIDDEN_GROUP_NAMES = %w[webrtc default domestic other].freeze
  # Ordered business sections: each parent is immediately followed by its high-frequency child groups.
  BUSINESS_GROUP_SECTIONS = [
    ['ai', %w[openai claude gemini google]],
    ['media', %w[youtube netflix tiktok bahamut]],
    ['chat', %w[telegram]],
    ['dev', %w[github]],
    ['game', %w[steam]],
    ['cloud', %w[apple apple_download]],
    ['download', []],
    ['adult', []]
  ].freeze
  INFO_NODE_EXCLUDE_PATTERN = '套餐|重置|剩余|到期|过期|有效期|流量|余额|官网|网址|失联|防失|订阅|账[户号]|公告|客服|售后|群组|电报群|TG群|交流群'
  WEBRTC_STUN_DOMAINS = %w[
    stun.l.google.com
    stun1.l.google.com
    stun2.l.google.com
    stun3.l.google.com
    stun4.l.google.com
    stun.services.mozilla.com
    stun.stunprotocol.org
    global.stun.twilio.com
    stun.nextcloud.com
    turn.anyfirewall.com
    turn.metrix.com
    relay.metered.ca
  ].freeze
  DEFAULT_EXTERNAL_UI = './Yacd-meta-gh-pages/'
  DEFAULT_EXTERNAL_UI_URL = 'https://github.com/MetaCubeX/yacd/archive/gh-pages.zip'
  # Single catalog for provider rendering and custom-name collision validation.
  BUILTIN_DOMAIN_RULE_SOURCES = {
    'ads' => 'category-ads-all', 'private' => 'private', 'cn' => 'cn',
    'non_cn' => 'geolocation-!cn', 'tracker' => 'tracker',
    'openai_domain' => 'openai', 'claude_domain' => 'anthropic',
    'gemini_domain' => 'google-gemini', 'copilot_domain' => 'github-copilot',
    'xai_domain' => 'xai', 'perplexity_domain' => 'perplexity',
    'groq_domain' => 'groq', 'cursor_domain' => 'cursor',
    'windsurf_domain' => 'windsurf', 'poe_domain' => 'poe',
    'huggingface_domain' => 'huggingface', 'meta_ai_domain' => 'meta-ai',
    'jetbrains_ai_domain' => 'jetbrains-ai', 'elevenlabs_domain' => 'elevenlabs',
    'ai_domain' => 'category-ai-!cn',
    'steam_cn_domain' => 'steam@cn', 'steam_domain' => 'steam', 'epic_domain' => 'epicgames',
    'blizzard_domain' => 'blizzard', 'ps_domain' => 'playstation',
    'xbox_domain' => 'xbox', 'nintendo_domain' => 'nintendo', 'games_domain' => 'category-games',
    'youtube_domain' => 'youtube', 'netflix_domain' => 'netflix', 'disney_domain' => 'disney',
    'prime_domain' => 'primevideo', 'hbo_domain' => 'hbo', 'twitch_domain' => 'twitch',
    'spotify_domain' => 'spotify', 'tiktok_domain' => 'tiktok', 'bilibili_domain' => 'bilibili',
    'biliintl_domain' => 'biliintl', 'bahamut_domain' => 'bahamut',
    'telegram_domain' => 'telegram', 'discord_domain' => 'discord',
    'whatsapp_domain' => 'whatsapp', 'twitter_domain' => 'twitter',
    'facebook_domain' => 'facebook', 'instagram_domain' => 'instagram', 'reddit_domain' => 'reddit',
    'github_domain' => 'github', 'gitlab_domain' => 'gitlab', 'docker_domain' => 'docker',
    'dev_domain' => 'category-dev',
    'googlefcm_domain' => 'googlefcm', 'google_domain' => 'google', 'google_cn_domain' => 'google-cn',
    'apple_update_domain' => 'apple-update', 'apple_domain' => 'apple', 'apple_cn_domain' => 'apple-cn',
    'microsoft_cn_domain' => 'microsoft@cn', 'bing_cn_domain' => 'bing@cn',
    'microsoft_domain' => 'microsoft', 'onedrive_domain' => 'onedrive',
    'ehentai_domain' => 'ehentai', 'porn_domain' => 'category-porn'
  }.freeze
  BUILTIN_IP_RULE_SOURCES = {
    'private_ip' => 'private', 'google_ip' => 'google', 'netflix_ip' => 'netflix',
    'telegram_ip' => 'telegram', 'twitter_ip' => 'twitter', 'facebook_ip' => 'facebook', 'cn_ip' => 'cn'
  }.freeze
  BUILTIN_RULE_PROVIDER_NAMES = (BUILTIN_DOMAIN_RULE_SOURCES.keys + BUILTIN_IP_RULE_SOURCES.keys +
                                 %w[adblock_mihomo awavenue_ads]).freeze
  # OpenAI LiveKit real-time voice TURN domains placed ahead of the global WebRTC UDP port rule.
  OPENAI_VOICE_SUFFIX_DOMAINS = %w[
    chatgpt.livekit.cloud
    turn.livekit.cloud
    host.livekit.cloud
  ].freeze
  # OpenAI Arkose captcha domains not covered by openai.mrs; must share the same exit IP as ChatGPT.
  OPENAI_CAPTCHA_EXACT_DOMAINS = %w[
    openai-api.arkoselabs.com
    client-api.arkoselabs.com
    tcr9i.chat.openai.com
  ].freeze
  # Supplemental Gemini / Google AI domains not yet covered by MetaCubeX google-gemini.mrs.
  GEMINI_EXTRA_EXACT_DOMAINS = %w[
    waa-pa.clients6.google.com
    ogads-pa.clients6.google.com
    daily-cloudcode-pa.sandbox.googleapis.com
    autopush-cloudcode-pa.sandbox.googleapis.com
    aitestkitchen.withgoogle.com
    mariner.google.com
  ].freeze
  GEMINI_EXTRA_SUFFIX_DOMAINS = %w[
    ogs.google.com
    optimizationguide-pa.googleapis.com
    developerprofiles-pa.googleapis.com
    aiplatform.googleapis.com
    colab.google
    colab.research.google.com
    jules.google
    jules.google.com
    idx.google.com
    firebase.studio
    opal.withgoogle.com
    projectmariner.google
    veo.google
    imagen.google
    whisk.google
  ].freeze
  # AWS Bedrock regional endpoints (matched via regex in rules and wildcards in DNS).
  AWS_BEDROCK_DOMAIN_REGEX = '^bedrock(-runtime|-agent|-agent-runtime)?\.[a-z0-9-]+\.amazonaws\.com$'
  AWS_BEDROCK_DNS_MATCHERS = %w[
    bedrock.*.amazonaws.com
    bedrock-runtime.*.amazonaws.com
    bedrock-agent.*.amazonaws.com
    bedrock-agent-runtime.*.amazonaws.com
  ].freeze
  # Comprehensive overseas AI platforms, coding agents, cloud AI APIs, API aggregators, and multimodal services.
  AI_EXTRA_SUFFIX_DOMAINS = %w[
    openai.azure.com
    services.ai.azure.com
    cognitiveservices.azure.com
    build.nvidia.com
    integrate.api.nvidia.com
    x.ai
    grok.com
    perplexity.ai
    pplx.ai
    perplexity.com
    cursor.com
    cursor.sh
    cursor-cdn.com
    cursorapi.com
    windsurf.com
    codeium.com
    codeiumdata.com
    exafunction.com
    augmentcode.com
    cognition.ai
    devin.ai
    manus.im
    manus.ai
    factory.ai
    ampcode.com
    zed.dev
    tabnine.com
    sourcegraph.com
    cody.dev
    supermaven.com
    warp.dev
    kilocode.ai
    roocode.com
    v0.dev
    v0.app
    vusercontent.net
    lovable.dev
    bolt.new
    bolt.host
    webcontainer.io
    replit.com
    replit.app
    smithery.ai
    glama.ai
    composio.dev
    openrouter.ai
    together.ai
    together.xyz
    fireworks.ai
    replicate.com
    replicate.delivery
    fal.ai
    fal.media
    groq.com
    cerebras.ai
    sambanova.ai
    deepinfra.com
    chutes.ai
    novita.ai
    nebius.com
    nebius.ai
    hyperbolic.xyz
    baseten.co
    modal.com
    runpod.io
    vast.ai
    lambda.ai
    lambdalabs.com
    lepton.ai
    friendli.ai
    featherless.ai
    mistral.ai
    cohere.com
    cohere.ai
    ai21.com
    voyageai.com
    jina.ai
    huggingface.co
    hf.co
    hf.space
    poe.com
    meta.ai
    llama.com
    lmarena.ai
    chatbotarena.ai
    you.com
    phind.com
    kagi.com
    devv.ai
    consensus.app
    elicit.com
    midjourney.com
    stability.ai
    dreamstudio.ai
    ideogram.ai
    leonardo.ai
    blackforestlabs.ai
    bfl.ai
    civitai.com
    krea.ai
    recraft.ai
    tensor.art
    seaart.ai
    playground.com
    runwayml.com
    lumalabs.ai
    pika.art
    klingai.com
    hailuoai.video
    vidu.com
    pixverse.ai
    hedra.com
    higgsfield.ai
    suno.com
    suno.ai
    udio.com
    elevenlabs.io
    elevenlabs.com
    elevenlabsusercontent.com
    cartesia.ai
    deepgram.com
    assemblyai.com
    fish.audio
    play.ht
    heygen.com
    synthesia.io
    character.ai
    c.ai
    genspark.ai
    felo.ai
    exa.ai
    tavily.com
    firecrawl.dev
    gamma.app
    langchain.com
    langfuse.com
    llamaindex.ai
    llamacloud.ai
    pydantic.ai
    dify.ai
  ].freeze
  GEMINI_EXTRA_DNS_MATCHERS = (
    GEMINI_EXTRA_EXACT_DOMAINS +
    GEMINI_EXTRA_SUFFIX_DOMAINS.map { |domain| "+.#{domain}" }
  ).freeze
  AI_CORE_EXTRA_SUFFIX_DOMAINS = %w[
    sora.com
    ai.com
    chat.com
    openai.org
    anthropic.org
    claude.gg
    servd-anthropic-website.b-cdn.net
    copilot.github.com
    models.github.ai
    models.inference.ai.azure.com
  ].freeze
  AI_EXTRA_DOMAIN_DNS_MATCHERS = (
    OPENAI_CAPTCHA_EXACT_DOMAINS +
    AWS_BEDROCK_DNS_MATCHERS +
    (AI_CORE_EXTRA_SUFFIX_DOMAINS + AI_EXTRA_SUFFIX_DOMAINS).uniq.map { |domain| "+.#{domain}" } -
    GEMINI_EXTRA_DNS_MATCHERS
  ).uniq.freeze
  # YAML 1.2 implicit mapping keys must stay well under 1024 characters; chunk into readable groups.
  AI_EXTRA_DOMAIN_DNS_POLICY_KEYS = AI_EXTRA_DOMAIN_DNS_MATCHERS.each_slice(20).map { |group| group.join(',') }.freeze
  AI_EXTRA_RULESET_NAMES = %w[
    xai_domain perplexity_domain groq_domain cursor_domain
    windsurf_domain poe_domain huggingface_domain meta_ai_domain
    jetbrains_ai_domain elevenlabs_domain
  ].freeze
  AI_GOOGLE_RULESET_NAMES = %w[googlefcm_domain google_domain google_cn_domain].freeze
  AI_GOOGLE_FAKEIP_RULESET_NAMES = %w[google_domain google_cn_domain].freeze
  TUN_IPV6_ROUTE_EXCLUDE_ADDRESSES = %w[fe80::/10 ff00::/8].freeze
  AI_IPV6_REJECT_RULESET_CONDITIONS = %w[
    openai_domain claude_domain gemini_domain copilot_domain ai_domain
  ].map { |name| "(RULE-SET,#{name})" }.freeze
  AI_IPV6_REJECT_EXTRA_CONDITIONS = (
    GEMINI_EXTRA_EXACT_DOMAINS.map { |domain| "(DOMAIN,#{domain})" } +
    OPENAI_CAPTCHA_EXACT_DOMAINS.map { |domain| "(DOMAIN,#{domain})" } +
    GEMINI_EXTRA_SUFFIX_DOMAINS.reject { |domain| domain == 'aiplatform.googleapis.com' }
                               .map { |domain| "(DOMAIN-SUFFIX,#{domain})" } +
    [
      '(DOMAIN-KEYWORD,aiplatform.googleapis.com)',
      "(DOMAIN-REGEX,#{AWS_BEDROCK_DOMAIN_REGEX})",
      '(DOMAIN-SUFFIX,chatgpt.com)',
      '(DOMAIN-SUFFIX,openai.com)',
      '(DOMAIN-SUFFIX,oaistatic.com)',
      '(DOMAIN-SUFFIX,oaiusercontent.com)',
      '(DOMAIN-SUFFIX,anthropic.com)',
      '(DOMAIN-SUFFIX,claude.ai)',
      '(DOMAIN-SUFFIX,claude.com)',
      '(DOMAIN-SUFFIX,clau.de)',
      '(DOMAIN-SUFFIX,claudeusercontent.com)',
      '(DOMAIN-SUFFIX,gemini.google.com)',
      '(DOMAIN-SUFFIX,gemini.google)',
      '(DOMAIN-SUFFIX,generativelanguage.googleapis.com)',
      '(DOMAIN-SUFFIX,ai.google.dev)',
      '(DOMAIN-SUFFIX,aistudio.google.com)',
      '(DOMAIN-SUFFIX,notebooklm.google)',
      '(DOMAIN-SUFFIX,notebooklm.google.com)',
      '(DOMAIN-SUFFIX,copilot.microsoft.com)',
      '(DOMAIN-SUFFIX,copilot.com)',
      '(DOMAIN-SUFFIX,copilot.cloud.microsoft)',
      '(DOMAIN-SUFFIX,githubcopilot.com)'
    ] +
    AI_CORE_EXTRA_SUFFIX_DOMAINS.map { |domain| "(DOMAIN-SUFFIX,#{domain})" } +
    AI_EXTRA_RULESET_NAMES.map { |name| "(RULE-SET,#{name})" } +
    AI_EXTRA_SUFFIX_DOMAINS.map { |domain| "(DOMAIN-SUFFIX,#{domain})" }
  ).uniq.freeze
  DEFAULT_URL_TEST = {
    'url' => 'https://www.gstatic.com/generate_204',
    'interval' => 300,
    'tolerance' => 50,
    'lazy' => false
  }.freeze

  attr_reader :proxy_providers, :local_proxies, :local_proxy_groups, :local_rules, :proxy_rules,
              :direct_rules, :group_rules, :fake_ip_filter, :hidden_groups, :custom_rule_providers, :url_test

  def initialize(values)
    @values = values.transform_keys(&:to_s)
    @proxy_providers = normalize_hash_array(@values['proxy_providers'], 'proxy_providers')
    @local_proxies = normalize_hash_array(@values['local_proxies'], 'local_proxies')
    @local_proxy_groups = normalize_hash_array(@values['local_proxy_groups'], 'local_proxy_groups')
    @local_rules = normalize_string_array(@values['local_rules'], 'local_rules')
    @quick_rule_providers = []
    @proxy_rules = normalize_quick_rules(@values['proxy_rules'], 'proxy_rules', 'proxy')
    @direct_rules = normalize_quick_rules(@values['direct_rules'], 'direct_rules', 'DIRECT')
    @group_rules = normalize_rule_groups(@values['group_rules'])
    @fake_ip_filter = normalize_string_array(optional_value('fake_ip_filter', 'fake-ip-filter'), 'fake_ip_filter')
    @hidden_groups = normalize_hidden_groups(optional_value('hidden_groups', 'hidden-groups'))
    @custom_rule_providers = normalize_hash_array(@values['custom_rule_providers'], 'custom_rule_providers') + @quick_rule_providers
    configured_url_test = @values['url_test']
    unless configured_url_test.nil? || configured_url_test.is_a?(Hash)
      warn 'url_test must be a mapping'
      exit 1
    end
    @url_test = DEFAULT_URL_TEST.merge((configured_url_test || {}).transform_keys(&:to_s))
    validate_group_mode!
    validate_dns_mode!
    validate!
    merge_proxy_providers!
    ensure_rule_groups!
  end

  def get_binding
    binding
  end

  def group_mode
    (@values['group_mode'] || @values['group-mode'] || 'simple').to_s
  end

  def dns_mode
    value = @values.fetch('dns_mode', 'default')
    return 'default' if blank_value?(value)

    unless value.is_a?(String) && VALID_DNS_MODES.include?(value)
      warn "Invalid dns_mode: must be one of #{VALID_DNS_MODES.join(', ')}"
      exit 1
    end
    value
  end

  def dns_default_nameservers
    case dns_mode
    when 'doh_ip'
      [
        'https://1.12.12.12/dns-query',
        'https://120.53.53.53/dns-query',
        'https://223.5.5.5/dns-query',
        'https://223.6.6.6/dns-query'
      ]
    when 'system'
      ['system']
    else
      %w[223.5.5.5 119.29.29.29]
    end
  end

  def dns_domestic_nameservers
    case dns_mode
    when 'doh_ip'
      [
        'https://1.12.12.12/dns-query#DIRECT',
        'https://120.53.53.53/dns-query#DIRECT',
        'https://223.5.5.5/dns-query#DIRECT',
        'https://223.6.6.6/dns-query#DIRECT'
      ]
    when 'system'
      ['system']
    else
      ['https://doh.pub/dns-query#DIRECT', 'https://dns.alidns.com/dns-query#DIRECT']
    end
  end

  def dns_foreign_nameservers(suffix = 'proxy')
    case dns_mode
    when 'doh_ip', 'system'
      [
        "https://1.1.1.1/dns-query##{suffix}",
        "https://1.0.0.1/dns-query##{suffix}",
        "https://8.8.8.8/dns-query##{suffix}",
        "https://8.8.4.4/dns-query##{suffix}"
      ]
    else
      ["https://1.1.1.1/dns-query##{suffix}", "https://dns.google/dns-query##{suffix}"]
    end
  end

  def dns_split_cn_foreign
    value = @values.fetch('dns_split_cn_foreign', true)
    unless value == true || value == false
      warn 'dns_split_cn_foreign must be true or false'
      exit 1
    end
    value
  end

  def ipv6_enabled
    value = @values.fetch('ipv6', false)
    unless value == true || value == false
      warn 'ipv6 must be true or false'
      exit 1
    end
    value
  end

  def effective_ipv6_enabled?
    overrides = @values['config_overrides']
    if overrides.is_a?(Hash) && overrides.key?('ipv6')
      overrides['ipv6'] == true
    else
      ipv6_enabled
    end
  end

  def ai_ipv4_only
    value = @values.fetch('ai_ipv4_only', false)
    unless value == true || value == false
      warn 'ai_ipv4_only must be true or false'
      exit 1
    end
    value
  end

  def ai_ipv6_reject_rules
    return [] unless ai_ipv4_only

    [
      "AND,((IP-CIDR6,::/0,no-resolve),(OR,(#{AI_IPV6_REJECT_RULESET_CONDITIONS.join(',')}))),REJECT",
      "AND,((IP-CIDR6,::/0,no-resolve),(OR,(#{AI_IPV6_REJECT_EXTRA_CONDITIONS.join(',')}))),REJECT"
    ]
  end

  def google_ipv6_reject_rule
    return nil unless ai_ipv4_only

    conditions = AI_GOOGLE_RULESET_NAMES.map { |name| "(RULE-SET,#{name})" }.join(',')
    "AND,((IP-CIDR6,::/0,no-resolve),(OR,(#{conditions}))),REJECT"
  end

  def fake_ip_filter_mode
    mode = @values.fetch('fake_ip_filter_mode', 'basic')
    unless %w[basic compat].include?(mode)
      warn 'fake_ip_filter_mode must be basic or compat'
      exit 1
    end
    mode
  end

  def external_ui
    optional_value('external_ui', 'external-ui') || DEFAULT_EXTERNAL_UI
  end

  def external_ui_url
    optional_value('external_ui_url', 'external-ui-url') || DEFAULT_EXTERNAL_UI_URL
  end

  def wireguard
    @wireguard ||= WireGuardConfig.new(@values['wireguard'],
                                       reserved_names: local_proxy_names + local_proxy_group_names)
  rescue ArgumentError => e
    warn e.message
    exit 1
  end

  def provider_names
    @provider_names ||= proxy_providers.map { |provider| provider.fetch('name') }
  end

  # Attach all nodes from selected subscriptions via Mihomo's native `use`.
  # Existing groups retain their policy; new groups are ordinary node selectors.
  def configure_group_providers(output)
    selections = @values['group_providers']
    return output if selections.nil? || selections == {}

    unless selections.is_a?(Hash)
      warn 'group_providers must be a mapping of group names to subscription name arrays'
      exit 1
    end
    config = Psych.safe_load(output, permitted_classes: [], aliases: true)
    groups = config.fetch('proxy-groups')
    service_names = group_mode == 'detailed' ? DETAILED_GROUP_PARENTS.keys : ALWAYS_SERVICE_GROUP_NAMES
    routing_names = %w[default proxy final] + SIMPLE_GROUP_NAMES + service_names
    # Capture existing business selectors before adding leaf subscription groups.
    # Never inject into other custom groups, regional pools or node aggregators.
    routing_groups = groups.select { |group| routing_names.include?(group['name']) && group['type'] == 'select' }
    reserved = %w[DIRECT REJECT REJECT-DROP PASS COMPATIBLE GLOBAL] + config.fetch('proxies', []).map { |node| node.fetch('name') }
    occupied = (reserved + groups.map { |g| g['name'] } + provider_names + selections.keys).to_h { |n| [n, true] }
    @subscription_selectors = []
    selections.each do |name, subscriptions|
      unless name.is_a?(String) && !name.strip.empty? && !name.match?(/[\r\n\0]/) && !reserved.include?(name)
        warn 'group_providers contains an invalid or reserved group name'
        exit 1
      end
      names = normalize_string_array(subscriptions, 'group_providers')
      if names.empty? || names.any? { |source| !@provider_aliases.key?(source) }
        warn 'group_providers requires non-empty lists of existing subscription names'
        exit 1
      end
      sources = names.flat_map { |source| @provider_aliases.fetch(source) }.uniq
      group = groups.find { |entry| entry['name'] == name }
      unless group
        auto = available_name("#{name}_auto", occupied)
        occupied[auto] = true
        @subscription_selectors << name
        auto_group = url_test.slice('url', 'interval', 'tolerance', 'lazy').merge(
          'name' => auto, 'type' => 'url-test', 'hidden' => true, 'use' => sources, 'empty-fallback' => 'REJECT'
        )
        group = { 'name' => name, 'type' => 'select', 'proxies' => [auto], 'default-selected' => auto, 'empty-fallback' => 'REJECT' }
        insert_at = groups.index { |entry| entry['name'] == 'ai' }
        if insert_at
          groups.insert(insert_at, group)
          groups << auto_group
        else
          groups << auto_group
          groups << group
        end
        routing_groups.each do |target|
          target['proxies'] = (Array(target['proxies']) + [name]).uniq
        end
      end
      group['use'] = (Array(group['use']) + sources).uniq
      if name == 'my_proxy' && local_proxy_names.empty? && group['proxies'] == ['DIRECT']
        group['proxies'] = [] # Prefer the selected subscription nodes, not DIRECT.
        group['empty-fallback'] = 'DIRECT'
      end
    end
    Psych.dump(config)
  end

  def configure_failover(output)
    FailoverConfig.new(@values['failover'], provider_aliases: @provider_aliases, local_proxies: local_proxies).apply(output)
  rescue ArgumentError => e
    warn e.message
    exit 1
  end

  def configure_hidden_groups(output)
    return output if hidden_groups.empty?

    config = Psych.safe_load(output, permitted_classes: [], aliases: true)
    groups = config['proxy-groups']
    return output unless groups.is_a?(Array)

    hidden_set = hidden_groups.to_h { |name| [name, true] }
    changed = false
    groups.each do |group|
      next unless group.is_a?(Hash) && hidden_set[group['name']]
      next if group['hidden'] == true

      group['hidden'] = true
      changed = true
    end
    changed ? Psych.dump(config) : output
  end

  # A logical subscription can have multiple physical providers. Expand explicit
  # use references after final overrides too; leave unrelated names untouched.
  def expand_provider_uses(output)
    collisions = Array(@subscription_selectors) & provider_names
    return output if collisions.empty? && @provider_aliases.values.none? { |names| names.length > 1 }

    config = Psych.safe_load(output, permitted_classes: [], aliases: true)
    return output unless config.is_a?(Hash) && config['proxy-groups'].is_a?(Array)

    # A selector with explicit proxies creates a Mihomo compatible-provider under
    # its own name. Move only colliding real providers, after user overrides, so
    # values can keep using vps_cc: [vps_cc], including its original cache path.
    providers = config['proxy-providers']
    renames = {}
    if providers.is_a?(Hash) && !collisions.empty?
      occupied = (providers.keys + config['proxy-groups'].filter_map { |g| g['name'] if g.is_a?(Hash) }).to_h { |n| [n, true] }
      config['proxy-groups'].each do |g|
        next unless g.is_a?(Hash) && Array(g['proxies']).any?
        name = g['name']
        next unless collisions.include?(name) && providers.key?(name)

        replacement = available_name("#{name}__source", occupied)
        occupied[replacement] = true
        renames[name] = replacement
      end
      config['proxy-providers'] = providers.transform_keys { |key| renames.fetch(key, key) }
    end
    changed = !renames.empty?
    config['proxy-groups'].each do |group|
      next unless group.is_a?(Hash) && group['use'].is_a?(Array)

      expanded = group['use'].flat_map { |name| @provider_aliases.fetch(name, [name]) }.map { |name| renames.fetch(name, name) }.uniq
      next if expanded == group['use']

      group['use'] = expanded
      changed = true
    end
    changed ? Psych.dump(config) : output
  end

  def local_proxy_names
    @local_proxy_names ||= local_proxies.map { |proxy| proxy.fetch('name') }
  end

  def local_proxy_group_names
    @local_proxy_group_names ||= local_proxy_groups.map { |group| group.fetch('name') }
  end

  def local_proxy_group_names_for(*built_in_group_names)
    blocked_names = built_in_group_names.map(&:to_s)

    local_proxy_groups.filter_map do |group|
      group.fetch('name') unless local_proxy_group_references_any?(group, blocked_names)
    end
  end

  def provider_uses_defaults?(provider)
    !provider['skip_defaults']
  end

  def provider_body(provider)
    body = provider.reject { |key, _| %w[name skip_defaults prefix].include?(key) }
    body['path'] ||= "./proxy_providers/#{provider.fetch('name')}.yaml"
    body['proxy'] ||= 'DIRECT'

    explicit_override = body['override']
    body['override'] = if explicit_override.is_a?(Hash)
                         explicit_override.dup
                       else
                         {}
                       end
    prefix = provider['prefix']
    prefix = provider.fetch('name') if blank_value?(prefix)
    body['override']['additional-prefix'] ||= "#{prefix} | "
    body
  end

  def yaml_scalar(value)
    dumped = Psych.dump(value)
    dumped.sub(/\A---\s*\n?/, '').sub(/\n\.\.\.\s*\z/, '').strip
  end

  def yaml_dns_entry(server)
    server.include?('://') || server.include?('#') ? %("#{server}") : yaml_scalar(server)
  end

  def rules_for_group(name)
    Array(group_rules[name.to_s])
  end

  def rule_for_policy(rule, policy)
    fields = rule.to_s.split(',')
    fields.length >= 3 ? (fields[0..-2] + [policy.to_s] + fields[3..]).compact.join(',') : "#{rule},#{policy}"
  end

  def custom_rule_provider_body(provider)
    body = provider.reject { |key, _| %w[name policy rule_options].include?(key) }
    body['type'] ||= custom_rule_provider_type(provider)

    return body unless body['type'] == 'http'

    body['interval'] ||= 86_400
    body['path'] ||= "./rule_providers/#{provider.fetch('name')}.#{rule_provider_extension(provider)}"
    body['proxy'] ||= 'DIRECT'
    body
  end

  def custom_rule_provider_rule(provider)
    rule = ['RULE-SET', provider.fetch('name'), provider.fetch('policy')]
    rule.concat(Array(provider['rule_options']).map(&:to_s))
    rule.join(',')
  end

  def render_hash(hash, indent:)
    return "#{' ' * indent}{}\n" if hash.empty?

    lines = []
    hash.each do |key, value|
      append_mapping(lines, key, value, indent)
    end
    "#{lines.join("\n")}\n"
  end

  def render_list(items, indent:)
    return "#{' ' * indent}[]\n" if items.empty?

    lines = []
    items.each_with_index do |item, index|
      append_list_item(lines, item, indent)
      lines << '' unless index == items.length - 1
    end
    "#{lines.join("\n")}\n"
  end

  def method_missing(name, *args)
    return super unless args.empty?

    key = name.to_s
    return @values[key] if @values.key?(key)

    super
  end

  def respond_to_missing?(name, include_private = false)
    @values.key?(name.to_s) || super
  end

  private

  def available_name(base, occupied)
    return base unless occupied.key?(base)

    suffix = 2
    suffix += 1 while occupied.key?("#{base}__#{suffix}")
    "#{base}__#{suffix}"
  end

  def merge_proxy_providers!
    names = proxy_providers.map { |provider| provider.fetch('name') }
    unless names.all? { |name| name.is_a?(String) && !name.strip.empty? && !name.match?(/[\r\n\0]/) }
      warn 'proxy_providers names must be non-empty single-line strings'
      exit 1
    end
    # Reserve even later input names, so main + main cannot steal a user's main__2.
    reserved = names.to_h { |name| [name, true] }
    @provider_aliases = names.uniq.to_h { |name| [name, []] }
    suffixes = Hash.new(2)
    @proxy_providers = proxy_providers.uniq.map do |original|
      provider = original.dup
      name = original.fetch('name')
      aliases = @provider_aliases.fetch(name)
      unless aliases.empty?
        loop do
          candidate = "#{name}__#{suffixes[name]}"
          suffixes[name] += 1
          next if reserved[candidate]

          reserved[candidate] = true
          provider['name'] = candidate
          break
        end
        # Internal suffixes are identifiers, not changes to the displayed prefix.
        provider['prefix'] = name if blank_value?(provider['prefix'])
      end
      aliases << provider.fetch('name')
      provider
    end
    separate_provider_cache_paths!
  end

  def separate_provider_cache_paths!
    paths = proxy_providers.map { |provider| provider['path'] || "./proxy_providers/#{provider.fetch('name')}.yaml" }
    unless paths.all? { |path| path.is_a?(String) && !path.empty? && !path.include?("\0") }
      warn 'proxy_providers paths must be non-empty strings'
      exit 1
    end
    reserved = paths.to_h { |path| [Pathname.new(path).cleanpath.to_s, true] }
    used = {}
    suffixes = Hash.new(2)
    proxy_providers.zip(paths).each do |provider, path|
      key = Pathname.new(path).cleanpath.to_s
      if used[key] && provider.fetch('type', 'http') == 'http'
        extension = File.extname(path)
        loop do
          candidate = "#{path.delete_suffix(extension)}__#{suffixes[key]}#{extension}"
          suffixes[key] += 1
          candidate_key = Pathname.new(candidate).cleanpath.to_s
          next if reserved[candidate_key]

          path = candidate
          key = candidate_key
          reserved[key] = true
          break
        end
      end
      used[key] = true
      provider['path'] = path
    end
  end

  def local_proxy_group_references_any?(group, target_names, visited_names = [])
    referenced_names = Array(group['proxies']).map(&:to_s)
    return true unless (referenced_names & target_names).empty?

    nested_group_names = referenced_names & local_proxy_group_names
    nested_group_names.any? do |name|
      next false if visited_names.include?(name)

      nested_group = local_proxy_groups.find { |candidate| candidate.fetch('name') == name }
      local_proxy_group_references_any?(nested_group, target_names, visited_names + [name])
    end
  end

  def optional_value(*keys)
    found_keys = keys.select { |key| @values.key?(key) }

    if found_keys.length > 1
      warn "Only one of #{keys.join(' / ')} can be provided"
      exit 1
    end

    return nil if found_keys.empty?

    @values[found_keys.first]
  end

  def normalize_hash_array(value, key)
    case value
    when nil
      []
    when Array
      value.map do |item|
        unless item.is_a?(Hash)
          warn "#{key} must be an array of mappings"
          exit 1
        end

        item.transform_keys(&:to_s)
      end
    else
      warn "#{key} must be an array"
      exit 1
    end
  end

  # Quick sections reuse the existing rule-provider rendering/validation pipeline.
  # Handwritten rules keep their old priority; providers join custom_rule_providers.
  def normalize_quick_rules(value, key, policy)
    return normalize_string_array(value, key) unless value.is_a?(Hash)

    unless (value.keys - %w[rules providers]).empty?
      warn "#{key} only accepts rules and providers"
      exit 1
    end
    rules = normalize_string_array(value['rules'], "#{key}.rules")
    normalize_hash_array(value['providers'], "#{key}.providers").each do |provider|
      unless provider['name'].is_a?(String) && provider['name'].match?(/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/)
        warn "#{key}.providers requires valid provider names (letters, digits, _ or -)"
        exit 1
      end
      if provider.key?('policy') && provider['policy'] != policy
        warn "#{key}.providers policy must match the section target #{policy}"
        exit 1
      end
      @quick_rule_providers << provider.merge('policy' => policy)
    end
    rules
  end

  def ensure_rule_groups!
    regions = %w[hk jp tw sg us kr eu others]
    services = group_mode == 'detailed' ? DETAILED_GROUP_PARENTS.keys : ALWAYS_SERVICE_GROUP_NAMES
    known = %w[default proxy my_proxy ad_block webrtc all_nodes all_nodes_auto final domestic other] +
            SIMPLE_GROUP_NAMES + services + regions.flat_map { |name| [name, "#{name}_auto"] } +
            local_proxy_group_names + wireguard.groups.map { |group| group.fetch('name') }
    occupied_nodes = local_proxy_names + wireguard.proxies.map { |node| node.fetch('name') }
    failover_enabled = !@values['failover'].nil? && @values['failover'] != {}
    known += FailoverConfig::NAMES if failover_enabled
    group_rules.each_key do |name|
      next if known.include?(name) || %w[DIRECT REJECT REJECT-DROP PASS].include?(name)

      if occupied_nodes.include?(name) || %w[GLOBAL COMPATIBLE].include?(name) || FailoverConfig::NAMES.include?(name)
        warn "group_rules target #{name} conflicts with a node or reserved group name"
        exit 1
      end
      @local_proxy_groups << { 'name' => name, 'type' => 'select', 'proxies' => ['proxy', *regions, 'DIRECT'] }
    end
    # wireguard validation above may have cached the original custom group names.
    @local_proxy_group_names = nil
  end

  def normalize_rule_groups(value)
    unless value.nil? || value.is_a?(Hash)
      warn 'group_rules must be a mapping'
      exit 1
    end

    (value || {}).each_with_object({}) do |(group, rules), normalized|
      unless group.is_a?(String) && !group.strip.empty? && group == group.strip && !group.match?(/[,\r\n\0]/)
        warn 'group_rules keys must be nonempty group names without commas or newlines'
        exit 1
      end
      normalized[group] = normalize_quick_rules(rules, "group_rules.#{group}", group)
    end
  end

  def normalize_hidden_groups(value)
    names = normalize_string_array(value, 'hidden_groups')
    names.each do |name|
      if name.strip.empty? || name.match?(/[\r\n\0]/)
        warn 'hidden_groups contains an invalid group name'
        exit 1
      end
    end
    names.uniq
  end

  def normalize_string_array(value, key)
    case value
    when nil
      []
    when Array
      value.map do |item|
        unless item.is_a?(String)
          warn "#{key} must be an array of strings"
          exit 1
        end

        item
      end
    else
      warn "#{key} must be an array"
      exit 1
    end
  end

  def validate_group_mode!
    return if VALID_GROUP_MODES.include?(group_mode)

    warn "Invalid group_mode: must be one of #{VALID_GROUP_MODES.join(', ')}"
    exit 1
  end

  def validate_dns_mode!
    dns_mode
  end

  def validate!
    validate_hashes!(proxy_providers, PROVIDER_REQUIRED_KEYS, 'proxy_providers')
    validate_hashes!(local_proxies, LOCAL_PROXY_REQUIRED_KEYS, 'local_proxies')
    validate_hashes!(local_proxy_groups, LOCAL_PROXY_GROUP_REQUIRED_KEYS, 'local_proxy_groups')
    validate_custom_rule_providers!
  end

  def validate_hashes!(items, required_keys, label)
    invalid_items = items.filter_map do |item|
      missing = required_keys.reject { |key| item.key?(key) }
      next if missing.empty?

      "#{item['name'] || '(unnamed)'} -> #{missing.join(', ')}"
    end

    return if invalid_items.empty?

    warn "Invalid #{label} entries:"
    invalid_items.each { |entry| warn "  #{entry}" }
    exit 1
  end

  def validate_custom_rule_providers!
    validate_hashes!(custom_rule_providers, CUSTOM_RULE_PROVIDER_REQUIRED_KEYS, 'custom_rule_providers')
    validate_unique_names!(
      custom_rule_providers.map { |provider| provider['name'] },
      'custom_rule_providers'
    )

    reserved_names = custom_rule_providers.map { |provider| provider['name'] } & BUILTIN_RULE_PROVIDER_NAMES
    unless reserved_names.empty?
      warn "custom_rule_providers contains reserved names: #{reserved_names.join(', ')}"
      exit 1
    end

    custom_rule_providers.each do |provider|
      name = provider.fetch('name')
      type = custom_rule_provider_type(provider)

      unless CUSTOM_RULE_PROVIDER_TYPES.include?(type)
        warn "Invalid custom_rule_providers entry #{name}: type must be http or file, or inferred from url/path"
        exit 1
      end

      unless CUSTOM_RULE_PROVIDER_BEHAVIORS.include?(provider['behavior'])
        warn "Invalid custom_rule_providers entry #{name}: behavior must be one of #{CUSTOM_RULE_PROVIDER_BEHAVIORS.join(', ')}"
        exit 1
      end

      unless CUSTOM_RULE_PROVIDER_FORMATS.include?(provider['format'])
        warn "Invalid custom_rule_providers entry #{name}: format must be one of #{CUSTOM_RULE_PROVIDER_FORMATS.join(', ')}"
        exit 1
      end

      if blank_value?(provider['policy'])
        warn "Invalid custom_rule_providers entry #{name}: policy is required"
        exit 1
      end

      case type
      when 'http'
        if blank_value?(provider['url'])
          warn "Invalid custom_rule_providers entry #{name}: http provider requires url"
          exit 1
        end
      when 'file'
        if blank_value?(provider['path'])
          warn "Invalid custom_rule_providers entry #{name}: file provider requires path"
          exit 1
        end

        unless blank_value?(provider['url'])
          warn "Invalid custom_rule_providers entry #{name}: file provider cannot set url"
          exit 1
        end
      end

      if provider['format'] == 'mrs' && provider['behavior'] == 'classical'
        warn "Invalid custom_rule_providers entry #{name}: mrs format only supports domain or ipcidr behavior"
        exit 1
      end

      next unless provider.key?('rule_options')

      unless provider['rule_options'].is_a?(Array) && provider['rule_options'].all? { |item| item.is_a?(String) }
        warn "Invalid custom_rule_providers entry #{name}: rule_options must be an array of strings"
        exit 1
      end
    end
  end

  def validate_unique_names!(names, label)
    duplicates = names.tally.select { |_, count| count > 1 }.keys
    return if duplicates.empty?

    warn "#{label} contains duplicate names: #{duplicates.join(', ')}"
    exit 1
  end

  def custom_rule_provider_type(provider)
    return provider['type'] if provider.key?('type')
    return 'http' unless blank_value?(provider['url'])
    return 'file' unless blank_value?(provider['path'])

    nil
  end

  def rule_provider_extension(provider)
    provider.fetch('format')
  end

  def append_mapping(lines, key, value, indent)
    prefix = ' ' * indent

    case value
    when Hash
      if value.empty?
        lines << "#{prefix}#{key}: {}"
      else
        lines << "#{prefix}#{key}:"
        value.each do |child_key, child_value|
          append_mapping(lines, child_key, child_value, indent + 2)
        end
      end
    when Array
      if value.empty?
        lines << "#{prefix}#{key}: []"
      else
        lines << "#{prefix}#{key}:"
        value.each do |item|
          append_list_item(lines, item, indent + 2)
        end
      end
    else
      lines << "#{prefix}#{key}: #{yaml_scalar(value)}"
    end
  end

  def append_list_item(lines, value, indent)
    prefix = ' ' * indent

    case value
    when Hash
      if value.empty?
        lines << "#{prefix}- {}"
        return
      end

      pairs = value.to_a
      first_key, first_value = pairs.shift

      if first_value.is_a?(Hash) || first_value.is_a?(Array)
        lines << "#{prefix}-"
        append_mapping(lines, first_key, first_value, indent + 2)
      else
        lines << "#{prefix}- #{first_key}: #{yaml_scalar(first_value)}"
      end

      pairs.each do |child_key, child_value|
        append_mapping(lines, child_key, child_value, indent + 2)
      end
    when Array
      lines << "#{prefix}-"
      value.each do |item|
        append_list_item(lines, item, indent + 2)
      end
    else
      lines << "#{prefix}- #{yaml_scalar(value)}"
    end
  end
end

def render_mihomo_config(raw_values, template_text)
  values, applied_defaults = apply_defaults(raw_values)
  context = TemplateContext.new(values)
  output = ERB.new(template_text, trim_mode: '-').result(context.get_binding)
  # Text insertion must precede Psych.dump transformations (which use indentless lists).
  output = append_fake_ip_filter(output, context.fake_ip_filter)
  output = context.configure_group_providers(output)
  output = context.configure_failover(output)
  output = context.configure_hidden_groups(output)
  output = apply_config_overrides(output, values['config_overrides'])
  output = context.expand_provider_uses(output)
  [output, applied_defaults]
end

if __FILE__ == $PROGRAM_NAME
  options = {
    template: DEFAULT_TEMPLATE,
    output: DEFAULT_OUTPUT
  }

  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: ruby generate_mihomo_config.rb --values values.yaml [options]'

    opts.on('-v', '--values PATH', 'Input values YAML file') do |path|
      options[:values] = path
    end

    opts.on('-t', '--template PATH', "ERB template file (default: #{DEFAULT_TEMPLATE})") do |path|
      options[:template] = path
    end

    opts.on('-o', '--output PATH', "Output file (default: #{DEFAULT_OUTPUT})") do |path|
      options[:output] = path
    end

    opts.on('-h', '--help', 'Show this help') do
      puts opts
      exit 0
    end
  end

  parser.parse!(ARGV)
  usage(parser) unless options[:values]

  output, applied_defaults = render_mihomo_config(load_yaml_file(options[:values]), File.read(options[:template]))
  File.write(options[:output], output)
  warn "Using default port=#{applied_defaults['port']}" if applied_defaults.key?('port')
  warn "Using default web_port=#{applied_defaults['web_port']}" if applied_defaults.key?('web_port')
  warn "Using default tun_device=#{applied_defaults['tun_device']}" if applied_defaults.key?('tun_device')
  warn "Generated web_secret UUID: #{applied_defaults['web_secret']}" if applied_defaults.key?('web_secret')
  puts "Generated #{options[:output]} from #{options[:template]}"
end
