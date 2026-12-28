// Pure Node.js tests for web/editor/validator.mjs (zero external dependencies).
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');

const ROOT = path.join(__dirname, '..');
const mihomoSchema = JSON.parse(fs.readFileSync(path.join(ROOT, 'web/meta-json-schema.json'), 'utf8'));
const loadValidator = () => import('../web/editor/validator.mjs');

test('public example YAML files pass validator with zero false positives', async () => {
  const { validateValuesYaml } = await loadValidator();
  for (const name of ['config-values.example.yaml', 'config-values-wireguard.example.yaml']) {
    const content = fs.readFileSync(path.join(ROOT, name), 'utf8');
    const diags = validateValuesYaml(content, mihomoSchema);
    assert.deepEqual(diags, [], `${name} should have no diagnostics`);
  }
});

test('top-level values.yaml typos, misplaced Mihomo keys, and duplicate keys are caught', async () => {
  const { validateValuesYaml } = await loadValidator();
  const yaml = [
    'prot: 7890',
    'port: 7890',
    'port: 7891',
    'dns:',
    '  enable: true',
    'group_mode: detaled',
    'fake_ip_filter_mode: basc',
    'dns_mode: doh-ip'
  ].join('\n');
  const diags = validateValuesYaml(yaml, mihomoSchema);
  assert.ok(diags.some(d => d.line === 1 && d.severity === 'error' && /是否想写 "port"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 3 && d.severity === 'error' && /重复的配置项 "port"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 4 && d.severity === 'error' && /放到 config_overrides 下/.test(d.message)));
  assert.ok(diags.some(d => d.line === 6 && d.severity === 'error' && /是否想写 "detailed"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 7 && d.severity === 'error' && /是否想写 "basic"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 8 && d.severity === 'error' && /是否想写 "doh_ip"/.test(d.message)));

  for (const mode of ['default', 'doh_ip', 'system']) {
    assert.deepEqual(validateValuesYaml(`dns_mode: ${mode}\n`, mihomoSchema), []);
  }
  assert.deepEqual(validateValuesYaml('ipv6: true\n', mihomoSchema), []);
  assert.deepEqual(validateValuesYaml('ipv6: false\n', mihomoSchema), []);
  assert.deepEqual(validateValuesYaml('hidden_groups:\n  - download\n  - adult\n', mihomoSchema), []);
  const badIpv6 = validateValuesYaml('ipv6: yes\n', mihomoSchema);
  assert.ok(badIpv6.some(d => d.line === 1 && d.severity === 'error' && /true 或 false/.test(d.message)));
});

test('config_overrides catches Mihomo key typos and invalid enums across sections', async () => {
  const { validateValuesYaml } = await loadValidator();
  const yaml = [
    'config_overrides:',
    '  ipv66: true',
    '  mode: rules',
    '  log-level: warn',
    '  dns:',
    '    enbale: true',
    '    enhanced-mode: fakeip',
    '  tun:',
    '    stcak: mips',
    '    stack: gvisorr',
    '  sniffer:',
    '    parse-pure-ip: true',
    '    sniff:',
    '      QUICC:',
    '        ports: [443]',
    '  rules:',
    '    - DOMIAN-SUFFIX,example.com,proxy',
    '    - DOMAIN-SUFFIX,no-target.com'
  ].join('\n');
  const diags = validateValuesYaml(yaml, mihomoSchema);
  assert.ok(diags.some(d => d.line === 2 && /是否想写 "ipv6"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 3 && /是否想写 "rule"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 4 && /是否想写 "warning"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 6 && /是否想写 "enable"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 7 && /是否想写 "fake-ip"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 9 && /是否想写 "stack"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 10 && /是否想写 "gvisor"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 14 && /是否想写 "QUIC"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 17 && /是否想写 "DOMAIN-SUFFIX"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 18 && /缺少目标策略/.test(d.message)));
});

test('values sections validate keys, cross-references, WireGuard constraints, and rule providers', async () => {
  const { validateValuesYaml } = await loadValidator();
  const yaml = [
    'proxy_providers:',
    '  - name: main',
    '    urll: https://example.com/sub.yaml',
    '    prfix: Main',
    'local_proxies:',
    '  - name: local_ss',
    '    type: ss',
    '    server: 127.0.0.1',
    '    port: 8388',
    '    ciphre: aes-128-gcm',
    'group_providers:',
    '  my_proxy: [mian]',
    'failover:',
    '  primary: [main]',
    '  backup: [main]',
    '  backup_nodes: [local_s]',
    '  intervl: 30',
    'wireguard:',
    '  - name: office',
    '    server: wg.example.com',
    '    port: 51820',
    '    ip: 10.7.0.2/24',
    '    routes: [0.0.0.0/0]',
    'custom_rule_providers:',
    '  - name: gemini_domain',
    '    behavior: classical',
    '    format: mrs',
    '    url: https://example.com/list.mrs',
    'url_test:',
    '  tolerence: 50'
  ].join('\n');
  const diags = validateValuesYaml(yaml, mihomoSchema);
  assert.ok(diags.some(d => d.line === 3 && /是否想写 "url"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 4 && /是否想写 "prefix"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 10 && /是否想写 "cipher"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 12 && /是否想写 "main"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 15 && /不能与 primary 重叠/.test(d.message)));
  assert.ok(diags.some(d => d.line === 16 && /是否想写 "local_ss"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 17 && /是否想写 "interval"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 22 && /不能包含 CIDR 前缀/.test(d.message)));
  assert.ok(diags.some(d => d.line === 23 && /不允许 \/0 路由/.test(d.message)));
  assert.ok(diags.some(d => d.line === 25 && /与内置规则集重名/.test(d.message)));
  assert.ok(diags.some(d => d.line === 27 && /不支持 format: mrs 与 behavior: classical/.test(d.message)));
  assert.ok(diags.some(d => d.line === 30 && /是否想写 "tolerance"/.test(d.message)));
});

test('quick rules and local_rules validate Mihomo rule types and policy expectations', async () => {
  const { validateValuesYaml } = await loadValidator();
  const yaml = [
    'proxy_rules:',
    '  - DOMIAN-SUFFIX,google.com',
    '  - DOMAIN-SUFFIX,example.com,DIRECT',
    '  - MATCH,proxy',
    '  - IP-CIDR,1.1.1.0/24,no-resolve',
    'local_rules:',
    '  - RULE_SET,ads,ad_block',
    '  - DOMAIN-SUFFIX,missing-policy.com',
    '  - MATCH,final'
  ].join('\n');
  const diags = validateValuesYaml(yaml, mihomoSchema);
  assert.ok(diags.some(d => d.line === 2 && /是否想写 "DOMAIN-SUFFIX"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 3 && /自动追加目标策略/.test(d.message)));
  assert.ok(diags.some(d => d.line === 4 && /不能写 MATCH/.test(d.message)));
  assert.ok(!diags.some(d => d.line === 5), 'no-resolve option in quick rules must be allowed');
  assert.ok(diags.some(d => d.line === 7 && /是否想写 "RULE-SET"/.test(d.message)));
  assert.ok(diags.some(d => d.line === 8 && /缺少目标策略/.test(d.message)));
  assert.ok(!diags.some(d => d.line === 9), 'valid MATCH rule must pass');
});
