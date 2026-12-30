// edcore.main = editor API + all editor contributions (hover, folding, suggest, find, format...).
// editor.api alone has none of them, so hints/folding silently do nothing.
import * as monaco from 'monaco-editor/esm/vs/editor/edcore.main';
// Monarch tokenizer for YAML; without it keys, values and comments share one color.
import 'monaco-editor/esm/vs/basic-languages/yaml/yaml.contribution';
import { configureMonacoYaml } from 'monaco-yaml';
import EditorWorker from 'monaco-editor/esm/vs/editor/editor.worker?worker';
import YamlWorker from 'monaco-yaml/yaml.worker?worker';
import mihomoSchema from '../meta-json-schema.json';
import { validateValuesYaml } from './validator.mjs';

const VALUES_URI = 'inmemory://mihomo/values.yaml';
const MIHOMO_SCHEMA_URI = 'inmemory://mihomo/schema.json';
const LINT_OWNER = 'mihomo-lint';

const valuesSchema = {
  $schema: 'http://json-schema.org/draft-07/schema#',
  type: 'object',
  additionalProperties: false,
  definitions: {
    quickRuleProvider: {
      type: 'object',
      required: ['name', 'behavior', 'format'],
      description: '规则源的策略由所在分区推断，无需填写 policy；兼容旧 policy，但与分区冲突时后端会拒绝。允许 Mihomo 原生规则源字段。',
      properties: {
        name: { type: 'string', minLength: 1, pattern: '^[A-Za-z0-9][A-Za-z0-9_-]*$' },
        behavior: { enum: ['domain', 'ipcidr', 'classical'] },
        format: { enum: ['mrs', 'yaml', 'text'] },
        type: { enum: ['http', 'file'], description: '省略时，有 url 推断为 http，否则由 path 推断为 file。' },
        url: { type: 'string', minLength: 1 },
        path: { type: 'string', minLength: 1 },
        interval: { type: 'integer', minimum: 0 },
        proxy: { type: 'string' },
        policy: { type: 'string', description: '可省略；若填写，必须与所在分区的策略一致（后端校验）。' },
        rule_options: { type: 'array', items: { type: 'string' } }
      },
      additionalProperties: true,
      anyOf: [
        { required: ['url'], properties: { type: { const: 'http' } } },
        {
          required: ['path'],
          properties: { type: { const: 'file' } },
          not: { required: ['url'] }
        }
      ],
      not: { properties: { format: { const: 'mrs' }, behavior: { const: 'classical' } }, required: ['format', 'behavior'] }
    },
    quickRules: {
      description: '兼容旧版规则字符串数组，或使用包含 rules 与 providers 的对象；两项均可省略。规则源策略由所在分区决定。',
      anyOf: [
        { type: 'array', items: { type: 'string' } },
        {
          type: 'object',
          additionalProperties: false,
          properties: {
            rules: { type: 'array', items: { type: 'string' } },
            providers: { type: 'array', items: { $ref: '#/definitions/quickRuleProvider' } }
          }
        }
      ]
    }
  },
  properties: {
    port: { type: 'integer', minimum: 1, maximum: 65535, description: '混合端口（HTTP / SOCKS5 共用）' },
    web_port: { type: 'integer', minimum: 1, maximum: 65535, description: 'Web 控制面板端口' },
    tun_device: { type: 'string', description: 'TUN 虚拟网卡名称' },
    dns_mode: { enum: ['default', 'doh_ip', 'system'], default: 'default', description: 'DNS 上游模式：default（默认，223.5.5.5/119.29.29.29 引导 + 国内/国外 DoH）；doh_ip（绕过 53 端口封锁，全程使用纯 IP DoH 走 443 端口）；system（绕过全部公网 DNS 封锁，启动解析/节点域名/国内直连改用系统 DHCP DNS，国外与 AI 经代理走纯 IP DoH）。' },
    dns_split_cn_foreign: { type: 'boolean', default: true, description: '默认开启。国内域名直连国内 DNS，其余域名经 proxy 查询国外 DNS，无 fallback 混合筛选。私有域名默认空答案，内网 DNS 用 config_overrides.dns.nameserver-policy 指定。' },
    ipv6: { type: 'boolean', default: false, description: '默认关闭。设为 true 时一次联动开启 ipv6、dns.ipv6，并在 tun.route-exclude-address 中自动排除链路本地（fe80::/10）与多播（ff00::/8）网段（不排除 fc00::/18 的 fake-ip-range6）；仍可由 config_overrides 按需覆写。' },
    ai_ipv4_only: { type: 'boolean', default: false, description: 'AI 与 Google 经 ai 策略组查询国外 DNS，过滤 AAAA/HTTPS 回应、排除 fake-IP 并在规则层拦截漏网 IPv6，普通域名与 YouTube IPv6 不变。不能控制代理服务器出站或阻止绕过 Mihomo。' },
    group_mode: { enum: ['simple', 'detailed'], description: '策略组粒度：simple（简洁）或 detailed（按高频服务细分，冷门同类归入父组）' },
    'group-mode': { enum: ['simple', 'detailed'], description: '同 group_mode' },
    hidden_groups: { type: 'array', items: { type: 'string', minLength: 1 }, description: '在客户端面板中隐藏的策略组名称列表（仅追加 hidden: true，不影响规则匹配与代理引用）。' },
    'hidden-groups': { type: 'array', items: { type: 'string', minLength: 1 }, description: '同 hidden_groups' },
    web_secret: { type: 'string', description: '面板 / API 鉴权密码' },
    external_ui: { type: 'string', description: 'Web 面板目录' },
    'external-ui': { type: 'string' },
    external_ui_url: { type: 'string', description: 'Web 面板下载地址' },
    'external-ui-url': { type: 'string' },
    proxy_providers: {
      type: 'array',
      description: '远程订阅列表',
      items: {
        type: 'object',
        required: ['name', 'url'],
        properties: {
          name: { type: 'string', minLength: 1, description: '订阅名称（同名来源会自动汇总）' },
          url: { type: 'string', minLength: 1, description: '订阅链接' },
          prefix: { type: 'string', description: '附加到节点名前的前缀' },
          path: { type: 'string', description: '本地缓存路径' },
          interval: { type: 'integer', minimum: 0, description: '更新间隔（秒）' },
          proxy: { type: 'string', description: '拉取订阅使用的出口，默认 DIRECT' },
          skip_defaults: { type: 'boolean', description: '设为 true 时不继承默认健康检查与间隔参数' },
          filter: { type: 'string', description: '保留匹配正则的节点' },
          'exclude-filter': { type: 'string', description: '排除匹配正则的节点' },
          'exclude-type': { type: 'string', description: '按协议类型排除节点（| 分隔）' },
          'age-secret-key': { type: 'string', description: 'age 订阅解密私钥' },
          'health-check': { type: 'object', description: '自定义健康检查参数' },
          override: { type: 'object', description: '节点覆写参数（如 additional-prefix）' },
          header: { type: 'object', description: '自定义 HTTP 请求头' }
        },
        additionalProperties: true
      }
    },
    group_providers: {
      type: 'object',
      description: '将所选订阅的节点加入已有组或汇总到新组（组名 -> 订阅名列表）',
      additionalProperties: { type: 'array', items: { type: 'string' } }
    },
    local_proxies: {
      type: 'array',
      description: '手写静态节点，默认加入 my_proxy',
      items: {
        type: 'object',
        required: ['name', 'type', 'server', 'port'],
        properties: {
          name: { type: 'string', minLength: 1, description: '节点名称' },
          type: { type: 'string', minLength: 1, description: '协议类型（ss / vmess / vless / trojan / hysteria2 / tuic / wireguard / anytls 等）' },
          server: { type: 'string', minLength: 1, description: '服务器地址' },
          port: { type: 'integer', minimum: 1, maximum: 65535, description: '服务器端口' },
          udp: { type: 'boolean', description: '是否启用 UDP 转发' },
          'dialer-proxy': { type: 'string', description: '前置跳板节点或策略组' }
        },
        additionalProperties: true
      }
    },
    local_proxy_groups: {
      type: 'array',
      description: '自定义策略组',
      items: {
        type: 'object',
        required: ['name', 'type'],
        properties: {
          name: { type: 'string', minLength: 1, description: '策略组名称' },
          type: { enum: ['select', 'url-test', 'fallback', 'load-balance', 'relay', 'smart'], description: '策略组类型' },
          proxies: { type: 'array', items: { type: 'string' }, description: '成员节点或子策略组列表' },
          use: { type: 'array', items: { type: 'string' }, description: '引用的 proxy-providers 名称列表' },
          filter: { type: 'string', description: '节点名称筛选正则' },
          'exclude-filter': { type: 'string', description: '节点名称排除正则' },
          url: { type: 'string', description: '测速地址' },
          interval: { type: 'integer', minimum: 1, description: '测速间隔（秒）' },
          tolerance: { type: 'integer', minimum: 0, description: '延迟容差（毫秒）' },
          lazy: { type: 'boolean' }
        },
        additionalProperties: true
      }
    },
    failover: {
      type: ['object', 'null'],
      description: '可选自动故障转移（机场优先、自建节点保底）',
      additionalProperties: false,
      properties: {
        primary: { type: 'array', items: { type: 'string' }, description: '优先使用的订阅名称列表' },
        backup: { type: 'array', items: { type: 'string' }, description: '备用订阅名称列表（不可与 primary 重叠）' },
        backup_nodes: { type: 'array', items: { type: 'string' }, description: '备用自建节点名称（来自 local_proxies）' },
        url: { type: 'string', description: '健康探测 HTTP(S) URL' },
        expected_status: { type: 'integer', minimum: 100, maximum: 599, description: '期望 HTTP 状态码（默认 204）' },
        interval: { type: 'integer', minimum: 1, maximum: 3600, description: '探测间隔（秒）' },
        timeout: { type: 'integer', minimum: 100, maximum: 60000, description: '探测超时（毫秒）' }
      }
    },
    wireguard: {
      type: 'array',
      description: 'WireGuard 内网隧道快捷配置',
      items: {
        type: 'object',
        required: ['name', 'server', 'port', 'private-key', 'public-key', 'allowed-ips'],
        properties: {
          name: { type: 'string', pattern: '^[a-z][a-z0-9_-]*$', description: '标识名，会生成 wg_<name> 分组' },
          server: { type: 'string', minLength: 1 },
          port: { type: 'integer', minimum: 1, maximum: 65535 },
          ip: { type: 'string', description: '客户端 IPv4 地址（不带 /掩码）' },
          ipv6: { type: 'string', description: '客户端 IPv6 地址（不带 /掩码）' },
          'private-key': { type: 'string', description: 'Base64 编码的 32 字节私钥' },
          'public-key': { type: 'string', description: 'Base64 编码的 32 字节服务端公钥' },
          'pre-shared-key': { type: 'string', description: '可选预共享密钥' },
          'allowed-ips': { type: 'array', items: { type: 'string' }, description: '允许网段列表（CIDR 格式）' },
          routes: { type: 'array', items: { type: 'string' }, description: '可选：仅分流 allowed-ips 中的子网段；填 [] 时配合 domains 仅按域名分流' },
          domains: { type: 'array', items: { type: 'string' }, description: '可选：经该 WG 分流的内网域名后缀' },
          mtu: { type: 'integer', minimum: 576, maximum: 65535 },
          'persistent-keepalive': { type: 'integer', minimum: 0 },
          'ip-version': { enum: ['dual', 'ipv4', 'ipv6', 'ipv4-prefer', 'ipv6-prefer'] },
          udp: { type: 'boolean' }
        },
        additionalProperties: true
      }
    },
    proxy_rules: { $ref: '#/definitions/quickRules' },
    direct_rules: { $ref: '#/definitions/quickRules' },
    group_rules: {
      type: 'object',
      description: '按策略组名称配置快捷规则。已有组直接复用；未知组自动创建 select 组，默认选择代理，并提供地区组和 DIRECT 选项。组名不能为空或包含逗号、换行。',
      propertyNames: { type: 'string', minLength: 1, pattern: '^(?![\\s\\S]*[,\\r\\n\\u0000])\\S(?:[\\s\\S]*\\S)?$' },
      additionalProperties: { $ref: '#/definitions/quickRules' }
    },
    local_rules: { type: 'array', items: { type: 'string' }, description: '按顺序插入到最终 rules 最前面的完整 Mihomo 规则（含目标策略）' },
    custom_rule_providers: {
      type: 'array',
      description: '自定义规则集列表',
      items: {
        type: 'object',
        required: ['name', 'behavior', 'format', 'policy'],
        properties: {
          name: { type: 'string', minLength: 1, pattern: '^[A-Za-z0-9][A-Za-z0-9_-]*$' },
          behavior: { enum: ['domain', 'ipcidr', 'classical'] },
          format: { enum: ['mrs', 'yaml', 'text'] },
          policy: { type: 'string', minLength: 1, description: '命中后的目标策略组' },
          type: { enum: ['http', 'file'] },
          url: { type: 'string', minLength: 1 },
          path: { type: 'string', minLength: 1 },
          interval: { type: 'integer', minimum: 0 },
          proxy: { type: 'string' },
          rule_options: { type: 'array', items: { type: 'string' } }
        },
        additionalProperties: true
      }
    },
    url_test: {
      type: 'object',
      description: '地区自动测速与订阅健康检查共用参数',
      additionalProperties: false,
      properties: {
        url: { type: 'string', description: '测速探测地址' },
        interval: { type: 'integer', minimum: 1, description: '测速间隔（秒）' },
        tolerance: { type: 'integer', minimum: 0, description: '延迟容差（毫秒）' },
        lazy: { type: 'boolean', description: '是否延迟到组被使用时才测速' }
      }
    },
    fake_ip_filter_mode: { enum: ['basic', 'compat'], description: 'fake-ip-filter 预设规模：basic（精简）或 compat（兼容历史列表）' },
    fake_ip_filter: { type: 'array', items: { type: 'string' }, description: '向 fake-ip-filter 追加的域名匹配模式' },
    'fake-ip-filter': { type: 'array', items: { type: 'string' } },
    config_overrides: { $ref: MIHOMO_SCHEMA_URI }
  }
};

window.MonacoEnvironment = {
  getWorker(_moduleId, label) {
    return label === 'yaml' ? new YamlWorker() : new EditorWorker();
  }
};

configureMonacoYaml(monaco, {
  completion: true,
  enableSchemaRequest: false,
  format: true,
  hover: true,
  validate: true,
  schemas: [
    { uri: VALUES_URI, fileMatch: [VALUES_URI], schema: valuesSchema },
    { uri: MIHOMO_SCHEMA_URI, schema: mihomoSchema }
  ]
});

// Colors follow the page's --editor-* palette so the editor matches both page themes.
const yamlRules = palette => [
  { token: 'type', foreground: palette.key },            // mapping keys
  { token: 'string', foreground: palette.string },
  { token: 'number', foreground: palette.number },
  { token: 'keyword', foreground: palette.keyword },     // true / false / null
  { token: 'comment', foreground: palette.comment },
  { token: 'namespace', foreground: palette.keyword },   // &anchor / *alias
  { token: 'tag', foreground: palette.keyword },
  { token: 'operators', foreground: palette.muted },
  { token: 'delimiter', foreground: palette.muted }
];
monaco.editor.defineTheme('mihomo-dark', {
  base: 'vs-dark',
  inherit: true,
  rules: yamlRules({ key: '93c5fd', string: '86efac', number: 'fdba74', keyword: 'd8b4fe', comment: '71717a', muted: 'a1a1aa' }),
  colors: {
    'editor.background': '#18181b',
    'editorGutter.background': '#18181b',
    'editorLineNumber.foreground': '#52525b',
    'editorLineNumber.activeForeground': '#d4d4d8',
    'editor.lineHighlightBackground': '#ffffff08',
    'editor.lineHighlightBorder': '#00000000',
    'editor.selectionBackground': '#3b82f644',
    'editor.inactiveSelectionBackground': '#3b82f626',
    'editorIndentGuide.background1': '#27272a',
    'editorIndentGuide.activeBackground1': '#3f3f46',
    'scrollbarSlider.background': '#ffffff1f',
    'scrollbarSlider.hoverBackground': '#ffffff33',
    'scrollbarSlider.activeBackground': '#ffffff47',
    'editorOverviewRuler.border': '#00000000'
  }
});
monaco.editor.defineTheme('mihomo-light', {
  base: 'vs',
  inherit: true,
  rules: yamlRules({ key: '1d4ed8', string: '15803d', number: '9a3412', keyword: '7e22ce', comment: '71717a', muted: '52525b' }),
  colors: {
    'editor.background': '#ffffff',
    'editorGutter.background': '#ffffff',
    'editorLineNumber.foreground': '#a1a1aa',
    'editorLineNumber.activeForeground': '#18181b',
    'editor.lineHighlightBackground': '#18181b08',
    'editor.lineHighlightBorder': '#00000000',
    'editor.selectionBackground': '#3b82f633',
    'editor.inactiveSelectionBackground': '#3b82f61c',
    'editorIndentGuide.background1': '#ececf0',
    'editorIndentGuide.activeBackground1': '#d4d4d8',
    'scrollbarSlider.background': '#18181b1f',
    'scrollbarSlider.hoverBackground': '#18181b33',
    'scrollbarSlider.activeBackground': '#18181b47',
    'editorOverviewRuler.border': '#00000000'
  }
});

let editor = null;
let model = null;
let previewHost = null;
let previewText = '';
let previewWrapEnabled = false;
let previewSearchBar = null;
let previewSearchInput = null;
let previewSearchCount = null;
let previewBody = null;
let previewMatches = [];
let previewMatchIdx = -1;
let previewRenderSeq = 0;
let yamlTokenizerReady = null;
let wordWrapEnabled = true;
let lintTimer = null;
let problemIndex = -1;
let theme = document.documentElement.classList.contains('light') ? 'mihomo-light' : 'mihomo-dark';

function runCustomValidation() {
  if (!model) return;
  const diags = validateValuesYaml(model.getValue(), mihomoSchema);
  const lineCount = model.getLineCount();
  const markers = diags.map(d => {
    const line = Math.min(Math.max(1, d.line), lineCount);
    const maxCol = model.getLineMaxColumn(line);
    const startCol = Math.min(Math.max(1, d.column), maxCol);
    const endCol = Math.min(Math.max(startCol + 1, d.endColumn || startCol + 1), maxCol);
    return {
      severity: d.severity === 'error' ? monaco.MarkerSeverity.Error : monaco.MarkerSeverity.Warning,
      startLineNumber: line,
      startColumn: startCol,
      endLineNumber: line,
      endColumn: endCol,
      message: d.message,
      source: LINT_OWNER
    };
  });
  monaco.editor.setModelMarkers(model, LINT_OWNER, markers);
}

function scheduleCustomValidation() {
  clearTimeout(lintTimer);
  lintTimer = setTimeout(runCustomValidation, 180);
}

// Diagnostics for the values model, sorted by position; deduplicates generic English
// schema messages when mihomo-lint already reports a richer Chinese message on that line.
const problems = () => {
  if (!model) return [];
  const raw = monaco.editor.getModelMarkers({ resource: model.uri })
    .filter(marker => marker.severity >= monaco.MarkerSeverity.Warning);

  const customLines = new Set(raw.filter(m => m.owner === LINT_OWNER).map(m => `${m.startLineNumber}:${m.startColumn}`));
  const customLineNumbers = new Set(raw.filter(m => m.owner === LINT_OWNER).map(m => m.startLineNumber));

  return raw
    .filter(marker => {
      if (marker.owner === LINT_OWNER) return true;
      if (customLines.has(`${marker.startLineNumber}:${marker.startColumn}`)) {
        if (/^Property .* is not allowed\.?$/i.test(marker.message)) return false;
        if (/^Duplicate key/i.test(marker.message)) return false;
      }
      if (customLineNumbers.has(marker.startLineNumber) && /^Value is not accepted/i.test(marker.message)) {
        return false;
      }
      return true;
    })
    .sort((a, b) => a.startLineNumber - b.startLineNumber || a.startColumn - b.startColumn)
    .map(marker => ({
      line: marker.startLineNumber,
      column: marker.startColumn,
      severity: marker.severity === monaco.MarkerSeverity.Error ? 'error' : 'warning',
      message: marker.message
    }));
};

function cursorInfo() {
  if (!editor || !model) return { line: 1, column: 1, selectedChars: 0, selectedLines: 0 };
  const pos = editor.getPosition() || { lineNumber: 1, column: 1 };
  const sel = editor.getSelection();
  let selectedChars = 0;
  let selectedLines = 0;
  if (sel && !sel.isEmpty()) {
    selectedChars = model.getValueInRange(sel).length;
    selectedLines = sel.endLineNumber - sel.startLineNumber + 1;
  }
  return { line: pos.lineNumber, column: pos.column, selectedChars, selectedLines };
}

function escapeHtml(text) {
  return text.replace(/[&<>"]/g, ch => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[ch]));
}

function tokenClass(type) {
  if (!type) return '';
  const dot = type.indexOf('.');
  const base = dot === -1 ? type : type.slice(0, dot);
  switch (base) {
    case 'type': return 'tok-key';
    case 'string': return 'tok-str';
    case 'number': return 'tok-num';
    case 'keyword':
    case 'namespace':
    case 'tag': return 'tok-kw';
    case 'comment': return 'tok-cmt';
    case 'operators':
    case 'delimiter': return 'tok-op';
    default: return '';
  }
}

function ensureYamlTokenizer() {
  if (!yamlTokenizerReady) {
    yamlTokenizerReady = Promise.resolve(monaco.editor.colorize('a: 1', 'yaml')).catch(() => {});
  }
  return yamlTokenizerReady;
}

function buildHighlightedLinesHtml(text) {
  const normalized = String(text || '').replace(/\r\n?/g, '\n');
  const rawLines = normalized.split('\n');
  let tokenized = null;
  try {
    tokenized = monaco.editor.tokenize(normalized, 'yaml');
  } catch {
    tokenized = null;
  }
  const parts = new Array(rawLines.length);
  for (let i = 0; i < rawLines.length; i++) {
    const line = rawLines[i];
    const tokens = tokenized && tokenized[i];
    let codeHtml = '';
    if (tokens && tokens.length && line.length) {
      for (let t = 0; t < tokens.length; t++) {
        const start = tokens[t].offset;
        const end = t + 1 < tokens.length ? tokens[t + 1].offset : line.length;
        if (end <= start) continue;
        const chunk = escapeHtml(line.slice(start, end));
        const cls = tokenClass(tokens[t].type);
        codeHtml += cls ? `<span class="${cls}">${chunk}</span>` : chunk;
      }
    } else {
      codeHtml = line ? escapeHtml(line) : ' ';
    }
    parts[i] = `<div class="pv-line"><span class="pv-ln">${i + 1}</span><span class="pv-code">${codeHtml}</span></div>`;
  }
  return parts.join('');
}

function clearPreviewSearchHighlights() {
  if (!previewBody) return;
  for (const el of previewBody.querySelectorAll('.pv-line.is-match, .pv-line.is-current')) {
    el.classList.remove('is-match', 'is-current');
  }
  previewMatches = [];
  previewMatchIdx = -1;
  if (previewSearchCount) previewSearchCount.textContent = '';
}

function jumpPreviewMatch(step) {
  if (!previewMatches.length) return;
  if (previewMatchIdx >= 0 && previewMatches[previewMatchIdx]) {
    previewMatches[previewMatchIdx].classList.remove('is-current');
  }
  previewMatchIdx = (previewMatchIdx + step + previewMatches.length) % previewMatches.length;
  const target = previewMatches[previewMatchIdx];
  target.classList.add('is-current');
  target.scrollIntoView({ block: 'center' });
  if (previewSearchCount) previewSearchCount.textContent = `${previewMatchIdx + 1} / ${previewMatches.length}`;
}

function runPreviewSearch() {
  clearPreviewSearchHighlights();
  if (!previewBody || !previewSearchInput) return;
  const query = previewSearchInput.value.trim().toLowerCase();
  if (!query) return;
  const lines = previewBody.children;
  for (let i = 0; i < lines.length; i++) {
    const code = lines[i].lastElementChild;
    if (code && code.textContent.toLowerCase().includes(query)) {
      lines[i].classList.add('is-match');
      previewMatches.push(lines[i]);
    }
  }
  if (previewMatches.length) {
    jumpPreviewMatch(1);
  } else if (previewSearchCount) {
    previewSearchCount.textContent = '0 / 0';
  }
}

function renderPreviewContent(value) {
  previewText = String(value || '');
  if (!previewBody) return;
  const seq = ++previewRenderSeq;
  previewBody.scrollTop = 0;
  previewBody.scrollLeft = 0;
  clearPreviewSearchHighlights();
  // Render immediately if tokenizer is ready, otherwise await grammar load (~1ms) once.
  ensureYamlTokenizer().then(() => {
    if (seq !== previewRenderSeq || !previewBody) return;
    previewBody.innerHTML = buildHighlightedLinesHtml(previewText);
    if (previewSearchBar && !previewSearchBar.hidden && previewSearchInput?.value.trim()) {
      runPreviewSearch();
    }
  });
}

function initPreviewDom(host) {
  previewHost = host;
  host.innerHTML = '';
  host.classList.add('pv-root');

  previewSearchBar = document.createElement('div');
  previewSearchBar.className = 'pv-find';
  previewSearchBar.hidden = true;

  previewSearchInput = document.createElement('input');
  previewSearchInput.type = 'search';
  previewSearchInput.placeholder = '在预览中查找…';
  previewSearchInput.setAttribute('aria-label', '在预览中查找');

  previewSearchCount = document.createElement('span');
  previewSearchCount.className = 'pv-find-count';

  const prevBtn = document.createElement('button');
  prevBtn.type = 'button';
  prevBtn.className = 'icon-btn icon-btn-sm';
  prevBtn.title = '上一个';
  prevBtn.setAttribute('aria-label', '上一个匹配');
  prevBtn.textContent = '↑';

  const nextBtn = document.createElement('button');
  nextBtn.type = 'button';
  nextBtn.className = 'icon-btn icon-btn-sm';
  nextBtn.title = '下一个';
  nextBtn.setAttribute('aria-label', '下一个匹配');
  nextBtn.textContent = '↓';

  const closeBtn = document.createElement('button');
  closeBtn.type = 'button';
  closeBtn.className = 'icon-btn icon-btn-sm';
  closeBtn.title = '关闭查找';
  closeBtn.setAttribute('aria-label', '关闭查找');
  closeBtn.textContent = '×';

  previewSearchBar.append(previewSearchInput, previewSearchCount, prevBtn, nextBtn, closeBtn);

  previewBody = document.createElement('div');
  previewBody.className = 'pv-view';
  previewBody.tabIndex = 0;
  previewBody.classList.toggle('is-wrap', previewWrapEnabled);

  host.append(previewSearchBar, previewBody);

  let searchTimer = null;
  previewSearchInput.addEventListener('input', () => {
    clearTimeout(searchTimer);
    searchTimer = setTimeout(runPreviewSearch, 120);
  });
  previewSearchInput.addEventListener('keydown', event => {
    if (event.key === 'Enter') {
      event.preventDefault();
      jumpPreviewMatch(event.shiftKey ? -1 : 1);
    } else if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      previewSearchBar.hidden = true;
      clearPreviewSearchHighlights();
    }
  });
  prevBtn.onclick = () => jumpPreviewMatch(-1);
  nextBtn.onclick = () => jumpPreviewMatch(1);
  closeBtn.onclick = () => {
    previewSearchBar.hidden = true;
    clearPreviewSearchHighlights();
  };
  host.addEventListener('keydown', event => {
    if ((event.metaKey || event.ctrlKey) && String(event.key).toLowerCase() === 'f') {
      event.preventDefault();
      previewSearchBar.hidden = false;
      previewSearchInput.focus();
      previewSearchInput.select();
    }
  });
}

window.MihomoMonacoEditor = {
  create(host, value, onChange, onEscape, onProblems, onCursor) {
    if (!model) {
      model = monaco.editor.createModel(value || '', 'yaml', monaco.Uri.parse(VALUES_URI));
      model.onDidChangeContent(() => {
        onChange?.(model.getValue());
        scheduleCustomValidation();
      });
    } else if (model.getValue() !== value) {
      model.setValue(value || '');
    }
    if (!editor) {
      editor = monaco.editor.create(host, {
        model,
        automaticLayout: true,
        minimap: { enabled: false },
        lineNumbers: 'on',
        lineNumbersMinChars: 3,
        lineDecorationsWidth: 10,
        glyphMargin: false,
        // Touchpad-friendly defaults: wrap long lines so drag-selection won't fly off horizontally,
        // disable drag-and-drop and line-number whole-line hijacking, copy plain text cleanly.
        wordWrap: wordWrapEnabled ? 'on' : 'off',
        wrappingIndent: 'same',
        dragAndDrop: false,
        selectOnLineNumbers: false,
        columnSelection: false,
        copyWithSyntaxHighlighting: false,
        emptySelectionClipboard: true,
        tabSize: 2,
        insertSpaces: true,
        detectIndentation: false,
        folding: true,
        foldingStrategy: 'indentation',
        showFoldingControls: 'mouseover',
        renderWhitespace: 'selection',
        renderLineHighlight: 'all',
        scrollBeyondLastLine: false,
        smoothScrolling: true,
        mouseWheelScrollSensitivity: 0.8,
        fontSize: 13.5,
        lineHeight: 22,
        fontFamily: '"IBM Plex Mono", "IBM Plex Sans SC", ui-monospace, SFMono-Regular, Menlo, Consolas, monospace',
        padding: { top: 10, bottom: 12 },
        // Hover / suggest widgets would be clipped by the host's overflow:hidden otherwise.
        fixedOverflowWidgets: true,
        hover: { enabled: true, delay: 300 },
        quickSuggestions: { other: true, comments: false, strings: true },
        suggestOnTriggerCharacters: true,
        // Slim, overlay-style scrollbars instead of the default 14px tracks.
        scrollbar: {
          verticalScrollbarSize: 8,
          horizontalScrollbarSize: 8,
          useShadows: false,
          alwaysConsumeMouseWheel: false
        },
        overviewRulerBorder: false,
        hideCursorInOverviewRuler: true,
        overviewRulerLanes: 2,
        theme
      });
      monaco.editor.onDidChangeMarkers(uris => {
        if (uris.some(uri => uri.toString() === model.uri.toString())) onProblems?.(problems());
      });
      editor.onDidChangeCursorSelection(() => onCursor?.(cursorInfo()));
      // Esc leaves the editor unless a Monaco widget (suggest/find/hints) should consume it.
      editor.addCommand(monaco.KeyCode.Escape, () => onEscape?.(),
        '!suggestWidgetVisible && !findWidgetVisible && !parameterHintsVisible && !renameInputVisible');
    }
    runCustomValidation();
    onCursor?.(cursorInfo());
    editor.layout();
    if (typeof document !== 'undefined' && document.fonts && document.fonts.ready) {
      document.fonts.ready.then(() => {
        monaco.editor.remeasureFonts();
        editor?.layout();
      });
    }
    return this;
  },
  getValue() {
    return model ? model.getValue() : '';
  },
  setValue(value) {
    if (model && model.getValue() !== value) {
      model.setValue(value || '');
      runCustomValidation();
    }
  },
  getSelectionOrLine() {
    if (!editor || !model) return { text: '', isSelection: false, lineNumber: 1 };
    const sel = editor.getSelection();
    if (sel && !sel.isEmpty()) {
      return { text: model.getValueInRange(sel), isSelection: true, lineNumber: sel.startLineNumber };
    }
    const lineNumber = (editor.getPosition() || { lineNumber: 1 }).lineNumber;
    return { text: model.getLineContent(lineNumber), isSelection: false, lineNumber };
  },
  focus() {
    editor?.focus();
  },
  layout() {
    editor?.layout();
  },
  setTheme(light) {
    theme = light ? 'mihomo-light' : 'mihomo-dark';
    monaco.editor.setTheme(theme);
  },
  find() {
    editor?.focus();
    editor?.getAction('actions.find')?.run();
  },
  selectAll() {
    if (!editor || !model) return;
    editor.focus();
    editor.setSelection(model.getFullModelRange());
  },
  validateText(text) {
    return validateValuesYaml(text, mihomoSchema);
  },
  toggleWordWrap() {
    wordWrapEnabled = !wordWrapEnabled;
    editor?.updateOptions({ wordWrap: wordWrapEnabled ? 'on' : 'off' });
    return wordWrapEnabled;
  },
  isWordWrap() {
    return wordWrapEnabled;
  },
  foldAll() {
    editor?.getAction('editor.foldAll')?.run();
  },
  unfoldAll() {
    editor?.getAction('editor.unfoldAll')?.run();
  },
  // Fold everything below the top-level keys, leaving the section list visible.
  foldToTopLevel() {
    editor?.getAction('editor.unfoldAll')?.run().then(() => editor.getAction('editor.foldLevel1')?.run());
  },
  format() {
    editor?.getAction('editor.action.formatDocument')?.run();
  },
  revealProblem(line, column) {
    if (!editor) return;
    editor.revealLineInCenter(line);
    editor.setPosition({ lineNumber: line, column });
    editor.focus();
  },
  nextProblem() {
    const list = problems();
    if (!list.length) return null;
    problemIndex = (problemIndex + 1) % list.length;
    const item = list[problemIndex];
    this.revealProblem(item.line, item.column);
    return item;
  },
  problems,
  createPreview(host, value) {
    if (!previewHost || previewHost !== host) {
      initPreviewDom(host);
    }
    renderPreviewContent(value);
    return this;
  },
  setPreviewValue(value) {
    renderPreviewContent(value);
  },
  layoutPreview() {
    // Native CSS scrolling needs no JS layout pass.
  },
  findPreview() {
    if (!previewSearchBar || !previewSearchInput) return;
    previewSearchBar.hidden = false;
    previewSearchInput.focus();
    previewSearchInput.select();
  },
  selectAllPreview() {
    if (!previewBody || typeof window.getSelection !== 'function') return;
    const range = document.createRange();
    range.selectNodeContents(previewBody);
    const sel = window.getSelection();
    sel?.removeAllRanges();
    sel?.addRange(range);
  },
  togglePreviewWrap() {
    previewWrapEnabled = !previewWrapEnabled;
    previewBody?.classList.toggle('is-wrap', previewWrapEnabled);
    return previewWrapEnabled;
  },
  isPreviewWrap() {
    return previewWrapEnabled;
  }
};
