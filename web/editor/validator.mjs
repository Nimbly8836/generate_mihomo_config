// Pure-JS YAML structure & Mihomo/values.yaml semantic validator.
// Zero external dependencies so it runs in both the Monaco bundle and Node tests.

const BUILTIN_RULE_PROVIDER_NAMES = new Set([
  'ads', 'private', 'cn', 'non_cn', 'tracker',
  'openai_domain', 'claude_domain', 'gemini_domain', 'copilot_domain',
  'xai_domain', 'perplexity_domain', 'groq_domain', 'cursor_domain',
  'windsurf_domain', 'poe_domain', 'huggingface_domain', 'meta_ai_domain',
  'jetbrains_ai_domain', 'elevenlabs_domain', 'ai_domain',
  'steam_cn_domain', 'steam_domain', 'epic_domain', 'blizzard_domain', 'ps_domain',
  'xbox_domain', 'nintendo_domain', 'games_domain',
  'youtube_domain', 'netflix_domain', 'disney_domain', 'prime_domain', 'hbo_domain',
  'twitch_domain', 'spotify_domain', 'tiktok_domain', 'bilibili_domain', 'biliintl_domain', 'bahamut_domain',
  'telegram_domain', 'discord_domain', 'whatsapp_domain', 'twitter_domain',
  'facebook_domain', 'instagram_domain', 'reddit_domain',
  'github_domain', 'gitlab_domain', 'docker_domain', 'dev_domain',
  'googlefcm_domain', 'google_domain', 'google_cn_domain',
  'apple_update_domain', 'apple_domain', 'apple_cn_domain',
  'microsoft_cn_domain', 'bing_cn_domain', 'microsoft_domain', 'onedrive_domain',
  'ehentai_domain', 'porn_domain',
  'private_ip', 'google_ip', 'netflix_ip', 'telegram_ip', 'twitter_ip', 'facebook_ip', 'cn_ip',
  'adblock_mihomo', 'awavenue_ads'
]);

const VALUES_TOP_KEYS = new Set([
  'port', 'web_port', 'tun_device', 'dns_mode', 'dns_split_cn_foreign', 'ipv6', 'ai_ipv4_only',
  'group_mode', 'group-mode', 'hidden_groups', 'hidden-groups', 'web_secret', 'external_ui', 'external-ui',
  'external_ui_url', 'external-ui-url', 'proxy_providers', 'group_providers',
  'local_proxies', 'local_proxy_groups', 'failover', 'wireguard',
  'proxy_rules', 'direct_rules', 'group_rules', 'local_rules',
  'custom_rule_providers', 'url_test', 'fake_ip_filter_mode',
  'fake_ip_filter', 'fake-ip-filter', 'config_overrides'
]);

const FAILOVER_KEYS = new Set([
  'primary', 'backup', 'backup_nodes', 'url', 'expected_status', 'interval', 'timeout'
]);

const WIREGUARD_KEYS = new Set([
  'name', 'server', 'port', 'ip', 'ipv6', 'private-key', 'public-key', 'pre-shared-key',
  'allowed-ips', 'routes', 'domains', 'mtu', 'persistent-keepalive', 'ip-version',
  'udp', 'remote-dns-resolve', 'dns', 'reserved', 'type', 'dialer-proxy',
  'interface-name', 'routing-mark', 'tfo', 'mptcp', 'amnezia-wg-option', 'peers'
]);

const URL_TEST_KEYS = new Set([
  'url', 'interval', 'tolerance', 'lazy', 'timeout', 'expected-status'
]);

const PROXY_GROUP_TYPES = new Set([
  'select', 'url-test', 'fallback', 'load-balance', 'relay', 'smart'
]);

const MIHOMO_RULE_TYPES = new Set([
  'DOMAIN', 'DOMAIN-SUFFIX', 'DOMAIN-KEYWORD', 'DOMAIN-REGEX', 'DOMAIN-WILDCARD',
  'GEOSITE', 'GEOIP',
  'IP-CIDR', 'IP-CIDR6', 'IP-SUFFIX', 'IP-ASN',
  'SRC-IP-CIDR', 'SRC-IP-SUFFIX', 'SRC-IP-ASN', 'SRC-GEOIP',
  'SRC-PORT', 'DST-PORT', 'IN-PORT', 'IN-TYPE', 'IN-USER', 'IN-NAME',
  'PROCESS-NAME', 'PROCESS-NAME-REGEX', 'PROCESS-PATH', 'PROCESS-PATH-REGEX', 'UID',
  'NETWORK', 'DSCP', 'RULE-SET', 'SUB-RULE', 'AND', 'OR', 'NOT', 'MATCH'
]);

const RULE_OPTIONS = new Set(['no-resolve', 'src']);

const MIHOMO_ENUMS = {
  mode: ['rule', 'global', 'direct'],
  'log-level': ['silent', 'error', 'warning', 'info', 'debug'],
  'find-process-mode': ['always', 'strict', 'off'],
  'tun.stack': ['system', 'gvisor', 'mixed', 'mips'],
  'dns.enhanced-mode': ['fake-ip', 'redir-host', 'normal'],
  'dns.fake-ip-filter-mode': ['blacklist', 'whitelist', 'rule']
};

const GEOX_URL_KEYS = new Set(['geoip', 'geosite', 'mmdb', 'asn']);
const SNIFF_PROTOCOLS = new Set(['TLS', 'HTTP', 'QUIC']);
const SNIFF_PROTOCOL_KEYS = new Set(['ports', 'override-destination']);

export function levenshtein(a, b) {
  if (a === b) return 0;
  const al = a.length;
  const bl = b.length;
  if (!al) return bl;
  if (!bl) return al;
  const d = Array.from({ length: al + 1 }, () => new Array(bl + 1).fill(0));
  for (let i = 0; i <= al; i++) d[i][0] = i;
  for (let j = 0; j <= bl; j++) d[0][j] = j;
  for (let i = 1; i <= al; i++) {
    for (let j = 1; j <= bl; j++) {
      const cost = a[i - 1] === b[j - 1] ? 0 : 1;
      let val = Math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost);
      // Adjacent transposition counts as 1 edit (e.g. prot -> port, mian -> main).
      if (i > 1 && j > 1 && a[i - 1] === b[j - 2] && a[i - 2] === b[j - 1]) {
        val = Math.min(val, d[i - 2][j - 2] + 1);
      }
      d[i][j] = val;
    }
  }
  return d[al][bl];
}

export function suggestKey(input, candidates) {
  const raw = String(input || '');
  const lower = raw.toLowerCase();
  const normalized = lower.replace(/[_-]/g, '');
  let best = null;
  let bestScore = Infinity;

  for (const candidate of candidates) {
    const candLower = candidate.toLowerCase();
    if (candLower === lower) return candidate;
    // Direct underscore/hyphen swap (e.g. mixed_port -> mixed-port)
    if (candLower.replace(/[_-]/g, '') === normalized) return candidate;
    // Common abbreviation prefix (e.g. warn -> warning)
    if (lower.length >= 3 && candLower.startsWith(lower) && candLower.length <= lower.length + 4 && 0.5 < bestScore) {
      best = candidate;
      bestScore = 0.5;
      continue;
    }

    const dist = levenshtein(lower, candLower);
    const maxDist = lower.length <= 4 ? 1 : lower.length <= 8 ? 2 : 3;
    if (dist <= maxDist && dist < bestScore) {
      best = candidate;
      bestScore = dist;
    }
  }
  return best;
}

function collectSchemaProps(schema, node, seen = new Set()) {
  const out = new Set();
  if (!node || typeof node !== 'object' || seen.has(node)) return out;
  seen.add(node);
  if (node.properties) {
    for (const key of Object.keys(node.properties)) out.add(key);
  }
  for (const branch of ['allOf', 'anyOf', 'oneOf']) {
    if (Array.isArray(node[branch])) {
      for (const sub of node[branch]) {
        for (const key of collectSchemaProps(schema, sub, seen)) out.add(key);
      }
    }
  }
  if (node.then) for (const key of collectSchemaProps(schema, node.then, seen)) out.add(key);
  if (node.else) for (const key of collectSchemaProps(schema, node.else, seen)) out.add(key);
  if (typeof node.$ref === 'string' && node.$ref.startsWith('#/')) {
    let cur = schema;
    for (const part of node.$ref.slice(2).split('/')) cur = cur && cur[part];
    for (const key of collectSchemaProps(schema, cur, seen)) out.add(key);
  }
  return out;
}

export function buildMihomoKeyCatalog(mihomoSchema) {
  const defs = (mihomoSchema && mihomoSchema.definitions) || {};
  const sectionKeys = {};
  for (const section of [
    'dns', 'tun', 'sniffer', 'profile', 'experimental', 'tls',
    'ntp', 'iptables', 'tuic-server', 'clash-for-android'
  ]) {
    sectionKeys[section] = collectSchemaProps(mihomoSchema, defs[section]);
  }
  sectionKeys['geox-url'] = GEOX_URL_KEYS;
  sectionKeys['dns.fallback-filter'] = collectSchemaProps(
    mihomoSchema,
    defs.dns && defs.dns.properties && defs.dns.properties['fallback-filter']
  );
  sectionKeys['sniffer.sniff'] = SNIFF_PROTOCOLS;
  sectionKeys['proxy-providers.*'] = collectSchemaProps(
    mihomoSchema,
    defs['proxy-providers'] && defs['proxy-providers'].additionalProperties
  );
  sectionKeys['proxy-providers.*.health-check'] = collectSchemaProps(
    mihomoSchema,
    defs['proxy-providers'] && defs['proxy-providers'].definitions && defs['proxy-providers'].definitions['health-check']
  );
  sectionKeys['rule-providers.*'] = collectSchemaProps(
    mihomoSchema,
    defs['rule-providers'] && defs['rule-providers'].additionalProperties
  );
  sectionKeys['proxy-groups[*]'] = collectSchemaProps(
    mihomoSchema,
    defs['proxy-groups'] && defs['proxy-groups'].items
  );
  sectionKeys['proxies[*]'] = collectSchemaProps(
    mihomoSchema,
    defs.proxies && defs.proxies.items
  );

  const topKeys = collectSchemaProps(mihomoSchema, mihomoSchema);
  return { topKeys, sectionKeys };
}

// Strip trailing inline YAML comment outside single/double quotes.
function stripComment(text) {
  let inSingle = false;
  let inDouble = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (ch === "'" && !inDouble) {
      inSingle = !inSingle;
    } else if (ch === '"' && !inSingle && text[i - 1] !== '\\') {
      inDouble = !inDouble;
    } else if (ch === '#' && !inSingle && !inDouble && (i === 0 || /\s/.test(text[i - 1]))) {
      return text.slice(0, i);
    }
  }
  return text;
}

function unquote(value) {
  const s = value.trim();
  if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
    return s.slice(1, -1).replace(/\\(["\\])/g, '$1');
  }
  if (s.length >= 2 && s.startsWith("'") && s.endsWith("'")) {
    return s.slice(1, -1).replace(/''/g, "'");
  }
  return s;
}

function parseInlineFlowArray(raw, line, baseCol) {
  const trimmed = raw.trim();
  if (!trimmed.startsWith('[') || !trimmed.endsWith(']')) return null;
  const inner = trimmed.slice(1, -1).trim();
  if (!inner) return [];
  const items = [];
  let start = 0;
  let inSingle = false;
  let inDouble = false;
  let depth = 0;
  const pushPart = end => {
    const part = inner.slice(start, end).trim();
    if (!part) return;
    if (part.startsWith('{') || part.startsWith('[')) return;
    items.push({
      kind: 'scalar',
      value: unquote(part),
      line,
      column: baseCol + start + 1,
      endColumn: baseCol + end + 1
    });
  };
  for (let i = 0; i < inner.length; i++) {
    const ch = inner[i];
    if (ch === "'" && !inDouble) inSingle = !inSingle;
    else if (ch === '"' && !inSingle && inner[i - 1] !== '\\') inDouble = !inDouble;
    else if (!inSingle && !inDouble) {
      if (ch === '[' || ch === '{') depth++;
      else if (ch === ']' || ch === '}') depth--;
      else if (ch === ',' && depth === 0) {
        pushPart(i);
        start = i + 1;
      }
    }
  }
  pushPart(inner.length);
  return items;
}

function splitKeyValue(segment) {
  let inSingle = false;
  let inDouble = false;
  for (let i = 0; i < segment.length; i++) {
    const ch = segment[i];
    if (ch === "'" && !inDouble) inSingle = !inSingle;
    else if (ch === '"' && !inSingle && segment[i - 1] !== '\\') inDouble = !inDouble;
    else if (ch === ':' && !inSingle && !inDouble) {
      const next = segment[i + 1];
      if (next === undefined || next === ' ' || next === '\t') {
        const keyRaw = segment.slice(0, i);
        const valRaw = segment.slice(i + 1);
        return { keyRaw, key: unquote(keyRaw), valRaw };
      }
    }
  }
  return null;
}

// Lightweight indentation-based YAML tree builder that tracks exact line/column
// for every mapping key and scalar item without breaking on partial edits.
export function parseYamlOutline(text) {
  const lines = String(text || '').split(/\r?\n/);
  const root = { kind: 'map', indent: -1, entries: [] };
  const stack = [root];
  let blockScalarIndent = null;

  const ensureContainerForKey = (parent, indent) => {
    if (parent.kind === 'map') return parent;
    return null;
  };

  for (let idx = 0; idx < lines.length; idx++) {
    const rawLine = lines[idx];
    const lineNo = idx + 1;

    if (blockScalarIndent !== null) {
      const nonSpace = rawLine.search(/\S/);
      if (nonSpace === -1 || nonSpace > blockScalarIndent) continue;
      blockScalarIndent = null;
    }

    const stripped = stripComment(rawLine);
    if (!stripped.trim()) continue;
    // Ignore YAML document markers
    if (/^(---|\.\.\.)\s*$/.test(stripped.trim())) continue;

    const indent = stripped.search(/\S/);
    const content = stripped.slice(indent);

    // Pop stack back to parent whose indent < current indent (or seq at same indent for `- `)
    while (stack.length > 1) {
      const top = stack[stack.length - 1];
      if (content.startsWith('- ') || content === '-') {
        if (top.kind === 'seq' && top.indent === indent) break;
        if (top.indent < indent) break;
      } else if (top.indent < indent) {
        break;
      }
      stack.pop();
    }

    const parent = stack[stack.length - 1];

    // Sequence item: `- ...`
    if (content === '-' || content.startsWith('- ')) {
      let seq = parent;
      if (parent.kind !== 'seq') {
        if (parent.kind === 'map' && parent.pendingEntry && !parent.pendingEntry.value) {
          seq = { kind: 'seq', indent, items: [] };
          parent.pendingEntry.value = seq;
          stack.pop();
          stack.push(seq);
        } else if (parent.kind === 'map' && parent.entries.length > 0) {
          const lastEntry = parent.entries[parent.entries.length - 1];
          if (!lastEntry.value) {
            seq = { kind: 'seq', indent, items: [] };
            lastEntry.value = seq;
            stack.push(seq);
          } else if (lastEntry.value.kind === 'seq' && lastEntry.value.indent === indent) {
            seq = lastEntry.value;
            stack.push(seq);
          } else {
            continue;
          }
        } else {
          continue;
        }
      }

      const afterDash = content.length > 1 ? content.slice(2) : '';
      const itemStartOffset = indent + 2 + afterDash.search(/\S|$/);
      const trimmedAfter = afterDash.trim();

      if (!trimmedAfter) {
        const mapItem = { kind: 'map', indent: indent + 1, entries: [], line: lineNo };
        seq.items.push(mapItem);
        stack.push(mapItem);
        continue;
      }

      const kv = splitKeyValue(trimmedAfter);
      if (kv && !trimmedAfter.startsWith('{') && !trimmedAfter.startsWith('[')) {
        const itemIndent = indent + 2;
        const mapItem = { kind: 'map', indent: itemIndent - 1, entries: [], line: lineNo };
        const entry = {
          key: kv.key,
          line: lineNo,
          column: itemStartOffset + 1,
          endColumn: itemStartOffset + 1 + kv.keyRaw.trim().length,
          value: null
        };
        const valTrim = kv.valRaw.trim();
        if (valTrim === '|' || valTrim === '>' || /^[|>][+-]?\d*$/.test(valTrim)) {
          entry.value = { kind: 'scalar', value: '', line: lineNo, column: itemStartOffset + 1, endColumn: rawLine.length + 1 };
          blockScalarIndent = itemIndent;
        } else if (valTrim === '{}') {
          entry.value = { kind: 'map', indent: itemIndent, entries: [], inlineEmpty: true };
        } else if (valTrim === '[]') {
          entry.value = { kind: 'seq', indent: itemIndent, items: [], inlineEmpty: true };
        } else if (valTrim.startsWith('[') && valTrim.endsWith(']')) {
          const flowItems = parseInlineFlowArray(valTrim, lineNo, rawLine.indexOf('[') + 1);
          entry.value = { kind: 'seq', indent: itemIndent, items: flowItems || [] };
        } else if (valTrim && !valTrim.startsWith('&') && !valTrim.startsWith('*')) {
          const valCol = rawLine.indexOf(valTrim, entry.endColumn - 1) + 1;
          entry.value = {
            kind: 'scalar',
            value: unquote(valTrim),
            raw: valTrim,
            line: lineNo,
            column: valCol > 0 ? valCol : entry.endColumn + 1,
            endColumn: (valCol > 0 ? valCol : entry.endColumn + 1) + valTrim.length
          };
        }
        mapItem.entries.push(entry);
        seq.items.push(mapItem);
        stack.push(mapItem);
        if (!entry.value) {
          // Wait for nested children under this entry
          const childMap = { kind: 'map', indent: itemIndent, entries: [], pendingEntry: entry };
          stack.push(childMap);
        }
        continue;
      }

      if (trimmedAfter === '|' || trimmedAfter === '>' || /^[|>][+-]?\d*$/.test(trimmedAfter)) {
        blockScalarIndent = indent;
        continue;
      }

      seq.items.push({
        kind: 'scalar',
        value: unquote(trimmedAfter),
        raw: trimmedAfter,
        line: lineNo,
        column: itemStartOffset + 1,
        endColumn: itemStartOffset + 1 + trimmedAfter.length
      });
      continue;
    }

    // Mapping entry: `key: value`
    const kv = splitKeyValue(content);
    if (!kv) continue;

    // Resolve target map: if parent is a pending childMap created after a key with empty value
    let targetMap = ensureContainerForKey(parent, indent);
    if (!targetMap) continue;

    if (targetMap.pendingEntry && !targetMap.pendingEntry.value) {
      targetMap.pendingEntry.value = targetMap;
    }

    // Skip YAML merge key `<<`
    if (kv.key === '<<') continue;

    const keyCol = indent + 1;
    const entry = {
      key: kv.key,
      line: lineNo,
      column: keyCol,
      endColumn: keyCol + kv.keyRaw.trim().length,
      value: null
    };
    const valTrim = kv.valRaw.trim();
    if (valTrim === '|' || valTrim === '>' || /^[|>][+-]?\d*$/.test(valTrim)) {
      entry.value = { kind: 'scalar', value: '', line: lineNo, column: keyCol, endColumn: rawLine.length + 1 };
      blockScalarIndent = indent;
    } else if (valTrim === '{}') {
      entry.value = { kind: 'map', indent, entries: [], inlineEmpty: true };
    } else if (valTrim === '[]') {
      entry.value = { kind: 'seq', indent, items: [], inlineEmpty: true };
    } else if (valTrim.startsWith('[') && valTrim.endsWith(']')) {
      const flowItems = parseInlineFlowArray(valTrim, lineNo, rawLine.indexOf('[') + 1);
      entry.value = { kind: 'seq', indent, items: flowItems || [] };
    } else if (valTrim.startsWith('{') && valTrim.endsWith('}')) {
      entry.value = { kind: 'map', indent, entries: [], inlineFlow: true };
    } else if (valTrim && !valTrim.startsWith('&') && !valTrim.startsWith('*')) {
      const valCol = rawLine.indexOf(valTrim, entry.endColumn - 1) + 1;
      entry.value = {
        kind: 'scalar',
        value: unquote(valTrim),
        raw: valTrim,
        line: lineNo,
        column: valCol > 0 ? valCol : entry.endColumn + 1,
        endColumn: (valCol > 0 ? valCol : entry.endColumn + 1) + valTrim.length
      };
    }

    targetMap.entries.push(entry);
    if (!entry.value) {
      const childMap = { kind: 'map', indent, entries: [], pendingEntry: entry };
      stack.push(childMap);
    }
  }

  return root;
}

function mapGet(mapNode, key) {
  if (!mapNode || mapNode.kind !== 'map') return null;
  return mapNode.entries.find(e => e.key === key) || null;
}

function scalarText(entry) {
  if (!entry || !entry.value || entry.value.kind !== 'scalar') return null;
  return entry.value.value;
}

function checkDuplicateKeys(mapNode, diagnostics) {
  if (!mapNode || mapNode.kind !== 'map') return;
  const seen = new Map();
  for (const entry of mapNode.entries) {
    if (seen.has(entry.key)) {
      diagnostics.push({
        line: entry.line,
        column: entry.column,
        endColumn: entry.endColumn,
        severity: 'error',
        key: entry.key,
        message: `重复的配置项 "${entry.key}"（第 ${seen.get(entry.key)} 行已定义，后者会覆盖前者）`
      });
    } else {
      seen.set(entry.key, entry.line);
    }
  }
}

function checkAllowedKeys(mapNode, allowedSet, diagnostics, { severity = 'warning', label = '', prefix = '' } = {}) {
  if (!mapNode || mapNode.kind !== 'map') return;
  checkDuplicateKeys(mapNode, diagnostics);
  for (const entry of mapNode.entries) {
    if (allowedSet.has(entry.key)) continue;
    const suggestion = suggestKey(entry.key, allowedSet);
    const fullName = prefix ? `${prefix}.${entry.key}` : entry.key;
    const scope = label ? `${label} ` : '';
    const message = suggestion
      ? `${scope}未知配置项 "${fullName}"，是否想写 "${suggestion}"？`
      : `${scope}未知配置项 "${fullName}"`;
    diagnostics.push({
      line: entry.line,
      column: entry.column,
      endColumn: entry.endColumn,
      severity,
      key: entry.key,
      message
    });
  }
}

function validateRuleString(item, diagnostics, { quick = false, section = '' } = {}) {
  if (!item || item.kind !== 'scalar') return;
  const text = String(item.value || '').trim();
  if (!text) return;
  const parts = text.split(',').map(p => p.trim());
  const ruleType = parts[0];
  if (!ruleType) return;

  if (!MIHOMO_RULE_TYPES.has(ruleType)) {
    const upper = ruleType.toUpperCase();
    const suggestion = MIHOMO_RULE_TYPES.has(upper) ? upper : suggestKey(upper, MIHOMO_RULE_TYPES);
    diagnostics.push({
      line: item.line,
      column: item.column,
      endColumn: item.column + ruleType.length,
      severity: 'error',
      message: suggestion
        ? `未知 Mihomo 规则类型 "${ruleType}"，是否想写 "${suggestion}"？`
        : `未知 Mihomo 规则类型 "${ruleType}"`
    });
    return;
  }

  if (quick) {
    if (ruleType === 'MATCH') {
      diagnostics.push({
        line: item.line,
        column: item.column,
        endColumn: item.endColumn,
        severity: 'error',
        message: `${section} 是快捷分流规则，不能写 MATCH`
      });
      return;
    }
    if (!['AND', 'OR', 'NOT'].includes(ruleType) && parts.length < 2) {
      diagnostics.push({
        line: item.line,
        column: item.column,
        endColumn: item.endColumn,
        severity: 'error',
        message: `规则 "${text}" 缺少匹配内容（例如 ${ruleType},example.com）`
      });
      return;
    }
    if (!['AND', 'OR', 'NOT'].includes(ruleType) && parts.length >= 3 && !RULE_OPTIONS.has(parts[2])) {
      diagnostics.push({
        line: item.line,
        column: item.column,
        endColumn: item.endColumn,
        severity: 'warning',
        message: `${section} 会自动追加目标策略，通常只需写匹配项（例如 ${parts[0]},${parts[1]}），无需手动写 "${parts[2]}"`
      });
    }
  } else {
    if (ruleType === 'MATCH') {
      if (parts.length < 2 || !parts[1]) {
        diagnostics.push({
          line: item.line,
          column: item.column,
          endColumn: item.endColumn,
          severity: 'error',
          message: 'MATCH 规则缺少目标策略（例如 MATCH,final）'
        });
      }
      return;
    }
    if (!['AND', 'OR', 'NOT'].includes(ruleType) && (parts.length < 3 || !parts[2])) {
      diagnostics.push({
        line: item.line,
        column: item.column,
        endColumn: item.endColumn,
        severity: 'error',
        message: `${section} 中的规则缺少目标策略（例如 ${ruleType},${parts[1] || 'example.com'},proxy）`
      });
    }
  }
}

function validateRuleProviderItem(mapItem, diagnostics, catalog, { quick = false, section = '' } = {}) {
  if (!mapItem || mapItem.kind !== 'map') return;
  const baseKeys = catalog.sectionKeys['rule-providers.*'] || new Set();
  const allowed = new Set([...baseKeys, 'name', 'policy', 'rule_options']);
  checkAllowedKeys(mapItem, allowed, diagnostics, { severity: 'warning', label: section });

  const nameEntry = mapGet(mapItem, 'name');
  const behaviorEntry = mapGet(mapItem, 'behavior');
  const formatEntry = mapGet(mapItem, 'format');
  const policyEntry = mapGet(mapItem, 'policy');

  const name = scalarText(nameEntry);
  if (name && BUILTIN_RULE_PROVIDER_NAMES.has(name)) {
    diagnostics.push({
      line: nameEntry.line,
      column: nameEntry.column,
      endColumn: nameEntry.endColumn,
      severity: 'error',
      message: `规则集名称 "${name}" 与内置规则集重名，请更换名称`
    });
  }

  const behavior = scalarText(behaviorEntry);
  const format = scalarText(formatEntry);
  if (behavior && !['domain', 'ipcidr', 'classical'].includes(behavior)) {
    const suggestion = suggestKey(behavior, ['domain', 'ipcidr', 'classical']);
    diagnostics.push({
      line: behaviorEntry.value.line,
      column: behaviorEntry.value.column,
      endColumn: behaviorEntry.value.endColumn,
      severity: 'error',
      message: suggestion
        ? `behavior "${behavior}" 无效，是否想写 "${suggestion}"？`
        : `behavior 必须是 domain / ipcidr / classical`
    });
  }
  if (format && !['mrs', 'yaml', 'text'].includes(format)) {
    const suggestion = suggestKey(format, ['mrs', 'yaml', 'text']);
    diagnostics.push({
      line: formatEntry.value.line,
      column: formatEntry.value.column,
      endColumn: formatEntry.value.endColumn,
      severity: 'error',
      message: suggestion
        ? `format "${format}" 无效，是否想写 "${suggestion}"？`
        : `format 必须是 mrs / yaml / text`
    });
  }
  if (format === 'mrs' && behavior === 'classical') {
    diagnostics.push({
      line: formatEntry.line,
      column: formatEntry.column,
      endColumn: formatEntry.endColumn,
      severity: 'error',
      message: 'Mihomo 不支持 format: mrs 与 behavior: classical 组合'
    });
  }
  if (!quick && !policyEntry) {
    diagnostics.push({
      line: mapItem.line || (nameEntry && nameEntry.line) || 1,
      column: (nameEntry && nameEntry.column) || 1,
      endColumn: (nameEntry && nameEntry.endColumn) || 1,
      severity: 'error',
      message: 'custom_rule_providers 条目缺少必填项 "policy"'
    });
  }
}

function validateQuickRulesBlock(node, diagnostics, catalog, section) {
  if (!node) return;
  if (node.kind === 'seq') {
    for (const item of node.items) validateRuleString(item, diagnostics, { quick: true, section });
    return;
  }
  if (node.kind === 'map') {
    checkAllowedKeys(node, new Set(['rules', 'providers']), diagnostics, { severity: 'error', label: section });
    const rulesEntry = mapGet(node, 'rules');
    if (rulesEntry && rulesEntry.value && rulesEntry.value.kind === 'seq') {
      for (const item of rulesEntry.value.items) {
        validateRuleString(item, diagnostics, { quick: true, section: `${section}.rules` });
      }
    }
    const provEntry = mapGet(node, 'providers');
    if (provEntry && provEntry.value && provEntry.value.kind === 'seq') {
      for (const item of provEntry.value.items) {
        validateRuleProviderItem(item, diagnostics, catalog, { quick: true, section: `${section}.providers` });
      }
    }
  }
}

function validateMihomoEnum(entry, enumKey, diagnostics) {
  const val = scalarText(entry);
  if (!val) return;
  const allowed = MIHOMO_ENUMS[enumKey];
  if (!allowed || allowed.includes(val)) return;
  const suggestion = suggestKey(val, allowed);
  diagnostics.push({
    line: entry.value.line,
    column: entry.value.column,
    endColumn: entry.value.endColumn,
    severity: 'warning',
    message: suggestion
      ? `Mihomo 配置项 "${enumKey}" 的值 "${val}" 无效，是否想写 "${suggestion}"？（可选：${allowed.join(' / ')}）`
      : `Mihomo 配置项 "${enumKey}" 的值 "${val}" 无效（可选：${allowed.join(' / ')}）`
  });
}

function validateMihomoConfig(mapNode, diagnostics, catalog, prefix = 'config_overrides') {
  if (!mapNode || mapNode.kind !== 'map') return;
  checkAllowedKeys(mapNode, catalog.topKeys, diagnostics, {
    severity: 'warning',
    label: 'Mihomo',
    prefix
  });

  for (const entry of mapNode.entries) {
    if (MIHOMO_ENUMS[entry.key]) validateMihomoEnum(entry, entry.key, diagnostics);

    const child = entry.value;
    if (!child) continue;

    if (entry.key === 'rules' && child.kind === 'seq') {
      for (const item of child.items) {
        validateRuleString(item, diagnostics, { quick: false, section: `${prefix}.rules` });
      }
      continue;
    }

    if (entry.key === 'proxies' && child.kind === 'seq') {
      for (const item of child.items) {
        if (item.kind === 'map') {
          checkAllowedKeys(item, catalog.sectionKeys['proxies[*]'], diagnostics, {
            severity: 'warning',
            label: 'Mihomo',
            prefix: `${prefix}.proxies`
          });
        }
      }
      continue;
    }

    if (entry.key === 'proxy-groups' && child.kind === 'seq') {
      for (const item of child.items) {
        if (item.kind === 'map') {
          checkAllowedKeys(item, catalog.sectionKeys['proxy-groups[*]'], diagnostics, {
            severity: 'warning',
            label: 'Mihomo',
            prefix: `${prefix}.proxy-groups`
          });
          const typeEntry = mapGet(item, 'type');
          const typeVal = scalarText(typeEntry);
          if (typeVal && !PROXY_GROUP_TYPES.has(typeVal)) {
            const suggestion = suggestKey(typeVal, PROXY_GROUP_TYPES);
            diagnostics.push({
              line: typeEntry.value.line,
              column: typeEntry.value.column,
              endColumn: typeEntry.value.endColumn,
              severity: 'warning',
              message: suggestion
                ? `策略组 type "${typeVal}" 可能有误，是否想写 "${suggestion}"？`
                : `策略组 type "${typeVal}" 无效（可选：${[...PROXY_GROUP_TYPES].join(' / ')}）`
            });
          }
        }
      }
      continue;
    }

    if (entry.key === 'proxy-providers' && child.kind === 'map') {
      checkDuplicateKeys(child, diagnostics);
      for (const prov of child.entries) {
        if (prov.value && prov.value.kind === 'map') {
          checkAllowedKeys(prov.value, catalog.sectionKeys['proxy-providers.*'], diagnostics, {
            severity: 'warning',
            label: 'Mihomo',
            prefix: `${prefix}.proxy-providers.${prov.key}`
          });
          const hc = mapGet(prov.value, 'health-check');
          if (hc && hc.value && hc.value.kind === 'map') {
            checkAllowedKeys(hc.value, catalog.sectionKeys['proxy-providers.*.health-check'], diagnostics, {
              severity: 'warning',
              label: 'Mihomo',
              prefix: `${prefix}.proxy-providers.${prov.key}.health-check`
            });
          }
        }
      }
      continue;
    }

    if (entry.key === 'rule-providers' && child.kind === 'map') {
      checkDuplicateKeys(child, diagnostics);
      for (const prov of child.entries) {
        if (prov.value && prov.value.kind === 'map') {
          checkAllowedKeys(prov.value, catalog.sectionKeys['rule-providers.*'], diagnostics, {
            severity: 'warning',
            label: 'Mihomo',
            prefix: `${prefix}.rule-providers.${prov.key}`
          });
        }
      }
      continue;
    }

    if (child.kind === 'map' && catalog.sectionKeys[entry.key]) {
      checkAllowedKeys(child, catalog.sectionKeys[entry.key], diagnostics, {
        severity: 'warning',
        label: 'Mihomo',
        prefix: `${prefix}.${entry.key}`
      });

      if (entry.key === 'dns') {
        const enh = mapGet(child, 'enhanced-mode');
        if (enh) validateMihomoEnum(enh, 'dns.enhanced-mode', diagnostics);
        const fmode = mapGet(child, 'fake-ip-filter-mode');
        if (fmode) validateMihomoEnum(fmode, 'dns.fake-ip-filter-mode', diagnostics);
        const fb = mapGet(child, 'fallback-filter');
        if (fb && fb.value && fb.value.kind === 'map') {
          checkAllowedKeys(fb.value, catalog.sectionKeys['dns.fallback-filter'], diagnostics, {
            severity: 'warning',
            label: 'Mihomo',
            prefix: `${prefix}.dns.fallback-filter`
          });
        }
      } else if (entry.key === 'tun') {
        const stack = mapGet(child, 'stack');
        if (stack) validateMihomoEnum(stack, 'tun.stack', diagnostics);
      } else if (entry.key === 'sniffer') {
        const sniff = mapGet(child, 'sniff');
        if (sniff && sniff.value && sniff.value.kind === 'map') {
          checkAllowedKeys(sniff.value, SNIFF_PROTOCOLS, diagnostics, {
            severity: 'warning',
            label: 'Mihomo',
            prefix: `${prefix}.sniffer.sniff`
          });
          for (const proto of sniff.value.entries) {
            if (proto.value && proto.value.kind === 'map') {
              checkAllowedKeys(proto.value, SNIFF_PROTOCOL_KEYS, diagnostics, {
                severity: 'warning',
                label: 'Mihomo',
                prefix: `${prefix}.sniffer.sniff.${proto.key}`
              });
            }
          }
        }
      }
    }
  }
}

export function validateValuesYaml(text, mihomoSchema) {
  const diagnostics = [];
  const catalog = buildMihomoKeyCatalog(mihomoSchema);
  const root = parseYamlOutline(text);

  checkDuplicateKeys(root, diagnostics);
  for (const entry of root.entries) {
    if (VALUES_TOP_KEYS.has(entry.key)) continue;
    let message;
    if (catalog.topKeys.has(entry.key)) {
      message = `顶层不支持 Mihomo 原生配置项 "${entry.key}"，请放到 config_overrides 下`;
    } else {
      const suggestion = suggestKey(entry.key, VALUES_TOP_KEYS);
      message = suggestion
        ? `未知配置项 "${entry.key}"，是否想写 "${suggestion}"？`
        : `未知配置项 "${entry.key}"`;
    }
    diagnostics.push({
      line: entry.line,
      column: entry.column,
      endColumn: entry.endColumn,
      severity: 'error',
      key: entry.key,
      message
    });
  }

  for (const gmKey of ['group_mode', 'group-mode']) {
    const gm = mapGet(root, gmKey);
    const val = scalarText(gm);
    if (val && !['simple', 'detailed'].includes(val)) {
      const suggestion = suggestKey(val, ['simple', 'detailed']);
      diagnostics.push({
        line: gm.value.line,
        column: gm.value.column,
        endColumn: gm.value.endColumn,
        severity: 'error',
        message: suggestion
          ? `${gmKey} 的值 "${val}" 无效，是否想写 "${suggestion}"？（可选：simple / detailed）`
          : `${gmKey} 必须是 simple 或 detailed`
      });
    }
  }
  const dm = mapGet(root, 'dns_mode');
  const dmVal = scalarText(dm);
  if (dmVal && !['default', 'doh_ip', 'system'].includes(dmVal)) {
    const suggestion = suggestKey(dmVal, ['default', 'doh_ip', 'system']);
    diagnostics.push({
      line: dm.value.line,
      column: dm.value.column,
      endColumn: dm.value.endColumn,
      severity: 'error',
      message: suggestion
        ? `dns_mode 的值 "${dmVal}" 无效，是否想写 "${suggestion}"？（可选：default / doh_ip / system）`
        : 'dns_mode 必须是 default、doh_ip 或 system'
    });
  }

  const ipv6Entry = mapGet(root, 'ipv6');
  const ipv6Val = scalarText(ipv6Entry);
  if (ipv6Val && !['true', 'false'].includes(ipv6Val)) {
    diagnostics.push({
      line: ipv6Entry.value.line,
      column: ipv6Entry.value.column,
      endColumn: ipv6Entry.value.endColumn,
      severity: 'error',
      message: `ipv6 必须是布尔值 true 或 false，当前为 "${ipv6Val}"`
    });
  }

  const ffm = mapGet(root, 'fake_ip_filter_mode');
  const ffmVal = scalarText(ffm);
  if (ffmVal && !['basic', 'compat'].includes(ffmVal)) {
    const suggestion = suggestKey(ffmVal, ['basic', 'compat']);
    diagnostics.push({
      line: ffm.value.line,
      column: ffm.value.column,
      endColumn: ffm.value.endColumn,
      severity: 'error',
      message: suggestion
        ? `fake_ip_filter_mode 的值 "${ffmVal}" 无效，是否想写 "${suggestion}"？（可选：basic / compat）`
        : 'fake_ip_filter_mode 必须是 basic 或 compat'
    });
  }

  // Collect defined subscription names & local proxy names for cross-references.
  const subscriptionNames = new Set();
  const localProxyNames = new Set();

  const proxyProvidersEntry = mapGet(root, 'proxy_providers');
  if (proxyProvidersEntry && proxyProvidersEntry.value && proxyProvidersEntry.value.kind === 'seq') {
    const allowed = new Set([
      ...(catalog.sectionKeys['proxy-providers.*'] || []),
      'name', 'prefix', 'skip_defaults'
    ]);
    for (const item of proxyProvidersEntry.value.items) {
      if (item.kind !== 'map') continue;
      checkAllowedKeys(item, allowed, diagnostics, { severity: 'warning', label: 'proxy_providers' });
      const nameEntry = mapGet(item, 'name');
      const urlEntry = mapGet(item, 'url');
      const name = scalarText(nameEntry);
      if (name) subscriptionNames.add(name);
      if (!nameEntry) {
        diagnostics.push({
          line: item.line || proxyProvidersEntry.line,
          column: 1,
          endColumn: 1,
          severity: 'error',
          message: 'proxy_providers 条目缺少必填项 "name"'
        });
      }
      if (!urlEntry) {
        diagnostics.push({
          line: (nameEntry && nameEntry.line) || item.line || proxyProvidersEntry.line,
          column: (nameEntry && nameEntry.column) || 1,
          endColumn: (nameEntry && nameEntry.endColumn) || 1,
          severity: 'error',
          message: `proxy_providers${name ? ` "${name}"` : ''} 缺少必填项 "url"`
        });
      }
      const hc = mapGet(item, 'health-check');
      if (hc && hc.value && hc.value.kind === 'map') {
        checkAllowedKeys(hc.value, catalog.sectionKeys['proxy-providers.*.health-check'], diagnostics, {
          severity: 'warning',
          label: 'proxy_providers.health-check'
        });
      }
    }
  }

  const localProxiesEntry = mapGet(root, 'local_proxies');
  if (localProxiesEntry && localProxiesEntry.value && localProxiesEntry.value.kind === 'seq') {
    for (const item of localProxiesEntry.value.items) {
      if (item.kind !== 'map') continue;
      checkAllowedKeys(item, catalog.sectionKeys['proxies[*]'], diagnostics, {
        severity: 'warning',
        label: 'local_proxies'
      });
      const nameEntry = mapGet(item, 'name');
      const name = scalarText(nameEntry);
      if (name) localProxyNames.add(name);
      for (const req of ['name', 'type', 'server', 'port']) {
        if (!mapGet(item, req)) {
          diagnostics.push({
            line: (nameEntry && nameEntry.line) || item.line || localProxiesEntry.line,
            column: (nameEntry && nameEntry.column) || 1,
            endColumn: (nameEntry && nameEntry.endColumn) || 1,
            severity: 'error',
            message: `local_proxies${name ? ` "${name}"` : ''} 缺少必填项 "${req}"`
          });
        }
      }
    }
  }

  const localGroupsEntry = mapGet(root, 'local_proxy_groups');
  if (localGroupsEntry && localGroupsEntry.value && localGroupsEntry.value.kind === 'seq') {
    for (const item of localGroupsEntry.value.items) {
      if (item.kind !== 'map') continue;
      checkAllowedKeys(item, catalog.sectionKeys['proxy-groups[*]'], diagnostics, {
        severity: 'warning',
        label: 'local_proxy_groups'
      });
      const nameEntry = mapGet(item, 'name');
      const typeEntry = mapGet(item, 'type');
      const name = scalarText(nameEntry);
      const typeVal = scalarText(typeEntry);
      if (!nameEntry) {
        diagnostics.push({
          line: item.line || localGroupsEntry.line,
          column: 1,
          endColumn: 1,
          severity: 'error',
          message: 'local_proxy_groups 条目缺少必填项 "name"'
        });
      }
      if (!typeEntry) {
        diagnostics.push({
          line: (nameEntry && nameEntry.line) || item.line || localGroupsEntry.line,
          column: (nameEntry && nameEntry.column) || 1,
          endColumn: (nameEntry && nameEntry.endColumn) || 1,
          severity: 'error',
          message: `local_proxy_groups${name ? ` "${name}"` : ''} 缺少必填项 "type"`
        });
      } else if (typeVal && !PROXY_GROUP_TYPES.has(typeVal)) {
        const suggestion = suggestKey(typeVal, PROXY_GROUP_TYPES);
        diagnostics.push({
          line: typeEntry.value.line,
          column: typeEntry.value.column,
          endColumn: typeEntry.value.endColumn,
          severity: 'error',
          message: suggestion
            ? `local_proxy_groups type "${typeVal}" 无效，是否想写 "${suggestion}"？`
            : `local_proxy_groups type "${typeVal}" 无效（可选：${[...PROXY_GROUP_TYPES].join(' / ')}）`
        });
      }
    }
  }

  // group_providers cross-reference check
  const groupProvidersEntry = mapGet(root, 'group_providers');
  if (groupProvidersEntry && groupProvidersEntry.value && groupProvidersEntry.value.kind === 'map') {
    checkDuplicateKeys(groupProvidersEntry.value, diagnostics);
    for (const groupEntry of groupProvidersEntry.value.entries) {
      if (groupEntry.value && groupEntry.value.kind === 'seq') {
        for (const item of groupEntry.value.items) {
          if (item.kind !== 'scalar' || !item.value) continue;
          if (!subscriptionNames.has(item.value)) {
            const suggestion = suggestKey(item.value, subscriptionNames);
            diagnostics.push({
              line: item.line,
              column: item.column,
              endColumn: item.endColumn,
              severity: 'warning',
              message: suggestion
                ? `group_providers.${groupEntry.key} 引用的订阅 "${item.value}" 未在 proxy_providers 中定义，是否想写 "${suggestion}"？`
                : `group_providers.${groupEntry.key} 引用的订阅 "${item.value}" 未在 proxy_providers 中定义`
            });
          }
        }
      }
    }
  }

  // failover validation
  const failoverEntry = mapGet(root, 'failover');
  if (failoverEntry && failoverEntry.value && failoverEntry.value.kind === 'map' && failoverEntry.value.entries.length > 0) {
    checkAllowedKeys(failoverEntry.value, FAILOVER_KEYS, diagnostics, { severity: 'error', label: 'failover' });
    const primaryEntry = mapGet(failoverEntry.value, 'primary');
    const backupEntry = mapGet(failoverEntry.value, 'backup');
    const backupNodesEntry = mapGet(failoverEntry.value, 'backup_nodes');
    const primarySet = new Set();
    if (primaryEntry && primaryEntry.value && primaryEntry.value.kind === 'seq') {
      for (const item of primaryEntry.value.items) {
        if (item.kind !== 'scalar' || !item.value) continue;
        primarySet.add(item.value);
        if (!subscriptionNames.has(item.value)) {
          const suggestion = suggestKey(item.value, subscriptionNames);
          diagnostics.push({
            line: item.line,
            column: item.column,
            endColumn: item.endColumn,
            severity: 'warning',
            message: suggestion
              ? `failover.primary 引用的订阅 "${item.value}" 未在 proxy_providers 中定义，是否想写 "${suggestion}"？`
              : `failover.primary 引用的订阅 "${item.value}" 未在 proxy_providers 中定义`
          });
        }
      }
    } else if (!primaryEntry) {
      diagnostics.push({
        line: failoverEntry.line,
        column: failoverEntry.column,
        endColumn: failoverEntry.endColumn,
        severity: 'error',
        message: '启用 failover 时必须配置 primary（至少一个订阅）'
      });
    }
    if (backupEntry && backupEntry.value && backupEntry.value.kind === 'seq') {
      for (const item of backupEntry.value.items) {
        if (item.kind !== 'scalar' || !item.value) continue;
        if (primarySet.has(item.value)) {
          diagnostics.push({
            line: item.line,
            column: item.column,
            endColumn: item.endColumn,
            severity: 'error',
            message: `failover.backup 中的 "${item.value}" 不能与 primary 重叠`
          });
        } else if (!subscriptionNames.has(item.value)) {
          const suggestion = suggestKey(item.value, subscriptionNames);
          diagnostics.push({
            line: item.line,
            column: item.column,
            endColumn: item.endColumn,
            severity: 'warning',
            message: suggestion
              ? `failover.backup 引用的订阅 "${item.value}" 未在 proxy_providers 中定义，是否想写 "${suggestion}"？`
              : `failover.backup 引用的订阅 "${item.value}" 未在 proxy_providers 中定义`
          });
        }
      }
    }
    if (backupNodesEntry && backupNodesEntry.value && backupNodesEntry.value.kind === 'seq') {
      for (const item of backupNodesEntry.value.items) {
        if (item.kind !== 'scalar' || !item.value) continue;
        if (!localProxyNames.has(item.value)) {
          const suggestion = suggestKey(item.value, localProxyNames);
          diagnostics.push({
            line: item.line,
            column: item.column,
            endColumn: item.endColumn,
            severity: 'warning',
            message: suggestion
              ? `failover.backup_nodes 引用的节点 "${item.value}" 未在 local_proxies 中定义，是否想写 "${suggestion}"？`
              : `failover.backup_nodes 引用的节点 "${item.value}" 未在 local_proxies 中定义`
          });
        }
      }
    }
  }

  // wireguard validation
  const wgEntry = mapGet(root, 'wireguard');
  if (wgEntry && wgEntry.value && wgEntry.value.kind === 'seq') {
    for (const item of wgEntry.value.items) {
      if (item.kind !== 'map') continue;
      checkAllowedKeys(item, WIREGUARD_KEYS, diagnostics, { severity: 'warning', label: 'wireguard' });
      const peersEntry = mapGet(item, 'peers');
      if (peersEntry) {
        diagnostics.push({
          line: peersEntry.line,
          column: peersEntry.column,
          endColumn: peersEntry.endColumn,
          severity: 'error',
          message: '快捷 wireguard 不支持 peers，多 peer 请改写到 local_proxies'
        });
      }
      for (const addrKey of ['ip', 'ipv6']) {
        const addrEntry = mapGet(item, addrKey);
        const addr = scalarText(addrEntry);
        if (addr && addr.includes('/')) {
          diagnostics.push({
            line: addrEntry.value.line,
            column: addrEntry.value.column,
            endColumn: addrEntry.value.endColumn,
            severity: 'error',
            message: `wireguard.${addrKey} 不能包含 CIDR 前缀 "/"，请只填写客户端地址`
          });
        }
      }
      const routesEntry = mapGet(item, 'routes');
      if (routesEntry && routesEntry.value && routesEntry.value.kind === 'seq') {
        for (const r of routesEntry.value.items) {
          if (r.kind === 'scalar' && /\/0$/.test(r.value.trim())) {
            diagnostics.push({
              line: r.line,
              column: r.column,
              endColumn: r.endColumn,
              severity: 'error',
              message: 'wireguard 内网模式不允许 /0 路由，请指定更窄的网段或使用 routes: [] 配合 domains'
            });
          }
        }
      }
    }
  }

  // url_test validation
  const urlTestEntry = mapGet(root, 'url_test');
  if (urlTestEntry && urlTestEntry.value && urlTestEntry.value.kind === 'map') {
    checkAllowedKeys(urlTestEntry.value, URL_TEST_KEYS, diagnostics, { severity: 'warning', label: 'url_test' });
  }

  // custom_rule_providers validation
  const customRuleProvidersEntry = mapGet(root, 'custom_rule_providers');
  if (customRuleProvidersEntry && customRuleProvidersEntry.value && customRuleProvidersEntry.value.kind === 'seq') {
    for (const item of customRuleProvidersEntry.value.items) {
      validateRuleProviderItem(item, diagnostics, catalog, { quick: false, section: 'custom_rule_providers' });
    }
  }

  // Rules validation
  const localRulesEntry = mapGet(root, 'local_rules');
  if (localRulesEntry && localRulesEntry.value && localRulesEntry.value.kind === 'seq') {
    for (const item of localRulesEntry.value.items) {
      validateRuleString(item, diagnostics, { quick: false, section: 'local_rules' });
    }
  }
  const proxyRulesEntry = mapGet(root, 'proxy_rules');
  if (proxyRulesEntry) validateQuickRulesBlock(proxyRulesEntry.value, diagnostics, catalog, 'proxy_rules');
  const directRulesEntry = mapGet(root, 'direct_rules');
  if (directRulesEntry) validateQuickRulesBlock(directRulesEntry.value, diagnostics, catalog, 'direct_rules');

  const groupRulesEntry = mapGet(root, 'group_rules');
  if (groupRulesEntry && groupRulesEntry.value && groupRulesEntry.value.kind === 'map') {
    checkDuplicateKeys(groupRulesEntry.value, diagnostics);
    for (const grp of groupRulesEntry.value.entries) {
      validateQuickRulesBlock(grp.value, diagnostics, catalog, `group_rules.${grp.key}`);
    }
  }

  // config_overrides (Mihomo native config) validation
  const overridesEntry = mapGet(root, 'config_overrides');
  if (overridesEntry && overridesEntry.value && overridesEntry.value.kind === 'map') {
    validateMihomoConfig(overridesEntry.value, diagnostics, catalog, 'config_overrides');
  }

  return diagnostics.sort((a, b) => a.line - b.line || a.column - b.column);
}
