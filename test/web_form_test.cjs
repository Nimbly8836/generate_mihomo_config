// Built-in Node test runner only; no Node dependency in the Web container.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const os = require("node:os");
const { spawnSync } = require("node:child_process");

const html = fs.readFileSync(path.join(__dirname, "../web/index.html"), "utf8");
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];

test("reference dialog loads the public example without replacing edited YAML", async () => {
  const { context, element } = page(false);
  element("#file-values").value = "web_secret: user-owned\n";
  context.localStorage.setItem = () => {
    throw new Error("unexpected persistence");
  };
  context.fetch = async (url) => {
    assert.equal(url, "/examples/values.yaml");
    return { ok: true, text: async () => "# reference\nwireguard: []\n" };
  };
  await element("#open-reference").onclick();
  assert.equal(element("#reference-dialog").open, true);
  assert.equal(
    element("#reference-values").value,
    "# reference\nwireguard: []\n",
  );
  assert.equal(element("#file-values").value, "web_secret: user-owned\n");
  assert.equal(element("#copy-reference").disabled, false);
  assert.equal(element("#reference-message").hidden, true);
});

test("reference copy uses its own text and closing restores focus", async () => {
  const { context, element } = page(false);
  let copied;
  context.fetch = async () => ({ ok: true, text: async () => "port: 7890\n" });
  context.navigator.clipboard = {
    writeText: async (text) => {
      copied = text;
    },
  };
  await element("#open-reference").onclick();
  await element("#copy-reference").onclick();
  assert.equal(copied, "port: 7890\n");
  assert.equal(element("#reference-message").textContent, "已复制到剪贴板。");
  element("#close-reference").onclick();
  assert.equal(element("#reference-dialog").open, false);
  assert.equal(element("#open-reference").focused, true);
});

test("reference dialog opens non-modally from permanent toolbar button and can be dragged", async () => {
  const toolbarHtml = html.slice(html.indexOf('<div class="editor-toolbar"'), html.indexOf('<div id="monaco-editor"'));
  const moreMenuStart = toolbarHtml.indexOf('<details id="editor-more-menu"');
  const openRefIdx = toolbarHtml.indexOf('id="open-reference"');
  assert.ok(openRefIdx > -1 && openRefIdx < moreMenuStart, "#open-reference should be a permanent toolbar button outside more-menu");

  const { context, element } = page(false, {}, { window: { innerWidth: 1280, innerHeight: 800 } });
  let showCalls = 0, modalCalls = 0;
  const dialog = element("#reference-dialog");
  dialog.show = () => { showCalls++; dialog.open = true; };
  dialog.showModal = () => { modalCalls++; dialog.open = true; };
  dialog.getBoundingClientRect = () => ({ left: 700, top: 84, width: 520, height: 500 });
  context.fetch = async () => ({ ok: true, text: async () => "port: 7890\n" });

  await element("#open-reference").onclick();
  assert.equal(dialog.open, true);
  assert.equal(showCalls, 1);
  assert.equal(modalCalls, 0);

  const handle = element("#reference-drag-handle");
  handle.listeners.pointerdown({ button: 0, pointerId: 1, clientX: 800, clientY: 100, preventDefault() {} });
  handle.listeners.pointermove({ pointerId: 1, clientX: 650, clientY: 160 });
  handle.listeners.pointerup({ pointerId: 1 });
  assert.equal(dialog.style.left, "550px");
  assert.equal(dialog.style.top, "144px");
  assert.equal(dialog.style.right, "auto");
});

test("reference loading failure is visible and retry does not leave stale content", async () => {
  const { context, element } = page(false);
  context.fetch = async () => ({ ok: false });
  await element("#open-reference").onclick();
  assert.equal(element("#copy-reference").disabled, true);
  assert.equal(element("#reference-message").hidden, false);
  assert.match(element("#reference-message").textContent, /失败/);
  element("#reference-dialog").close();
  context.fetch = async () => ({
    ok: true,
    text: async () => "proxy_providers: []\n",
  });
  await element("#open-reference").onclick();
  assert.equal(element("#reference-values").value, "proxy_providers: []\n");
  assert.equal(element("#reference-message").hidden, true);
});

test("YAML editor is initialized once, preserves text and syncs edits to generation", async () => {
  const { context, element, requests } = page(false);
  let options,
    change,
    content,
    created = 0,
    refreshed = 0;
  context.CodeMirror = {
    fromTextArea(textarea, config) {
      created++;
      options = config;
      content = textarea.value;
      return {
        on(event, callback) {
          assert.equal(event, "change");
          change = callback;
        },
        refresh() {
          refreshed++;
        },
        save() {
          textarea.value = content;
        },
      };
    },
  };
  element("#file-values").value = "port: 8000\n";
  element("#file-mode").onclick();
  assert.equal(content, "port: 8000\n");
  assert.equal(options.mode, "yaml");
  assert.equal(options.indentUnit, 2);
  assert.equal(options.tabSize, 2);
  assert.equal(options.indentWithTabs, false);
  assert.equal(options.lineNumbers, true);
  assert.equal(options.lineWrapping, false);
  assert.equal(options.extraKeys.Tab, "indentMore");
  assert.equal(options.extraKeys["Shift-Tab"], "indentLess");
  options.extraKeys.Esc();
  assert.equal(element("#generate").focused, true);
  content = "port: 8001\n";
  change();
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values, content);
  element("#form-mode").onclick();
  element("#file-mode").onclick();
  assert.equal(created, 1);
  assert.equal(refreshed, 2);
});

test("Monaco editor is created once, syncs edits, handles Esc and follows the page theme", async () => {
  const { context, element, requests } = page(false);
  let created = 0, layouts = 0, onChange, onEscape, host, initial, themes = [];
  context.MihomoMonacoEditor = {
    create(target, value, change, escape) {
      created++;
      host = target; initial = value; onChange = change; onEscape = escape;
      return this;
    },
    getValue() { return element("#file-values").value; },
    layout() { layouts++; },
    setTheme(light) { themes.push(light); },
  };
  element("#file-values").value = "port: 8000\n";
  element("#file-mode").onclick();
  assert.equal(host, element("#monaco-editor"));
  assert.equal(initial, "port: 8000\n");
  onChange("port: 8001\n");
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values, "port: 8001\n");
  onEscape();
  assert.equal(element("#generate").focused, true);
  element("#form-mode").onclick();
  element("#file-mode").onclick();
  assert.equal(created, 1);
  assert.ok(layouts >= 1);
  element("#theme-toggle").onclick();
  assert.deepEqual(themes, [true]);
});

test("editor toolbar folds/unfolds/formats and problems list renders safe text and jumps to the line", () => {
  const { context, element } = page(false);
  const calls = [];
  let onProblems;
  context.MihomoMonacoEditor = {
    create(_host, _value, _change, _escape, problems) { onProblems = problems; return this; },
    layout() {},
    setTheme() {},
    foldAll() { calls.push("foldAll"); },
    unfoldAll() { calls.push("unfoldAll"); },
    foldToTopLevel() { calls.push("top"); },
    format() { calls.push("format"); },
    revealProblem(line, column) { calls.push(`reveal:${line}:${column}`); },
  };
  element("#file-mode").onclick();
  for (const id of ["#fold-all", "#unfold-all", "#fold-top", "#format-yaml"]) element(id).onclick();
  assert.deepEqual(calls, ["foldAll", "unfoldAll", "top", "format"]);

  onProblems([
    { line: 6, column: 6, severity: "error", message: "<img src=x onerror=alert(1)> bad indentation" },
    { line: 2, column: 1, severity: "warning", message: "Property local_rulez is not allowed." },
  ]);
  assert.equal(element("#yaml-problems").hidden, false);
  assert.match(element("#yaml-problem-count").textContent, /1 个错误.*1 个警告/);
  const rows = element("#yaml-problems").children;
  assert.equal(rows.length, 2);
  // Worker messages are untrusted text: appended as text nodes, never innerHTML.
  assert.equal(rows[0].children[2].textContent, "<img src=x onerror=alert(1)> bad indentation");
  assert.equal(rows[0].innerHTML, undefined);
  rows[0].onclick();
  assert.equal(calls.at(-1), "reveal:6:6");

  onProblems([]);
  assert.equal(element("#yaml-problems").hidden, true);
  assert.match(element("#yaml-problem-count").textContent, /未发现问题/);
});

test("editor toolbar supports find, wrap toggle, touchpad copy helpers, expand/Esc and cursor status", async () => {
  const { context, element } = page(false);
  const calls = [];
  let onEscape, onCursor, wrapped = true, selection = { text: "port: 7890", isSelection: false, lineNumber: 1 };
  let copied = null;
  context.navigator.clipboard = { writeText: async (text) => { copied = text; } };
  context.MihomoMonacoEditor = {
    create(_host, _value, _change, escape, _problems, cursor) {
      onEscape = escape; onCursor = cursor; return this;
    },
    getValue() { return "port: 7890\ngroup_mode: simple\n"; },
    getSelectionOrLine() { return selection; },
    layout() { calls.push("layout"); },
    focus() { calls.push("focus"); },
    setTheme() {},
    find() { calls.push("find"); },
    toggleWordWrap() { wrapped = !wrapped; calls.push(`wrap:${wrapped}`); return wrapped; },
    nextProblem() { calls.push("nextProblem"); },
  };
  element("#file-mode").onclick();

  element("#find-yaml").onclick();
  assert.equal(calls.at(-1), "find");

  element("#toggle-wrap").onclick();
  assert.equal(calls.at(-1), "wrap:false");

  await element("#copy-selection-yaml").onclick();
  assert.equal(copied, "port: 7890");
  assert.match(element("#yaml-copy-status").textContent, /已复制第 1 行/);

  selection = { text: "group_mode", isSelection: true, lineNumber: 2 };
  await element("#copy-selection-yaml").onclick();
  assert.equal(copied, "group_mode");
  assert.match(element("#yaml-copy-status").textContent, /已复制选中内容/);

  await element("#copy-all-yaml").onclick();
  assert.equal(copied, "port: 7890\ngroup_mode: simple\n");
  assert.match(element("#yaml-copy-status").textContent, /已复制全部配置/);

  onCursor({ line: 3, column: 7, selectedChars: 12, selectedLines: 2 });
  assert.match(element("#yaml-cursor-status").textContent, /第 3 行，第 7 列.*已选中 2 行 \(12 字符\)/);

  element("#yaml-problem-count").onclick();
  assert.equal(calls.at(-1), "nextProblem");

  // Expanding editor captures Esc to exit expanded mode first; second Esc focuses #generate.
  element("#toggle-expand").onclick();
  assert.equal(element("#toggle-expand").dataset.tooltip, "退出放大");
  onEscape();
  assert.equal(element("#toggle-expand").dataset.tooltip, "放大编辑");
  assert.notEqual(element("#generate").focused, true);
  onEscape();
  assert.equal(element("#generate").focused, true);
});

test("mobile touch devices default to native plain-text editor with multi-select, HTTP copy fallback, validation and Monaco toggle", async () => {
  const { context, element, requests } = page(false, {}, {
    window: {
      innerWidth: 390,
      matchMedia: (q) => ({ matches: q === "(pointer: coarse)" }),
    },
    navigator: { maxTouchPoints: 5 },
  });
  let monacoCreated = 0;
  let monacoValue = "";
  let execCopiedText = null;
  const appended = [];
  context.document.body = {
    appendChild(node) {
      appended.push(node);
    },
  };
  context.document.execCommand = (cmd) => {
    if (cmd === "copy" && appended.length) {
      execCopiedText = appended.at(-1).value;
      return true;
    }
    return false;
  };
  context.MihomoMonacoEditor = {
    create(_host, value) {
      monacoCreated++;
      monacoValue = value;
      return this;
    },
    getValue() { return monacoValue; },
    setValue(v) { monacoValue = v; },
    focus() {},
    layout() {},
    setTheme() {},
    validateText(text) {
      return text.includes("prot:") ? [{ line: 2, column: 1, severity: "error", message: '未知配置项 "prot"，是否想写 "port"？' }] : [];
    },
  };

  const fileValues = element("#file-values");
  let selectionRange = null;
  fileValues.setSelectionRange = (s, e) => {
    selectionRange = [s, e];
    fileValues.selectionStart = s;
    fileValues.selectionEnd = e;
  };
  fileValues.value = "port: 7890\nprot: 7891\ngroup_mode: simple\n";
  element("#file-mode").onclick();

  // Mobile defaults to native textarea without creating Monaco, while still running validator.
  assert.equal(monacoCreated, 0);
  assert.equal(element("#toggle-plain-editor").dataset.tooltip, "切换到代码高亮模式");
  assert.equal(element("#yaml-problems").hidden, false);
  assert.match(element("#yaml-problem-count").textContent, /1 个错误/);

  // Clicking a problem selects the exact line in the native textarea.
  element("#yaml-problems").children[0].onclick();
  assert.deepEqual(selectionRange, [11, 21]);
  assert.match(element("#yaml-cursor-status").textContent, /第 2 行，第 1 列.*已选中 10 字符/);

  // Multi-line selection copy falls back cleanly to off-screen textarea + execCommand on LAN HTTP.
  fileValues.setSelectionRange(0, 21);
  await element("#copy-selection-yaml").onclick();
  assert.equal(execCopiedText, "port: 7890\nprot: 7891");
  assert.match(element("#yaml-copy-status").textContent, /已复制选中内容/);

  // Select-all highlights entire textarea and copy-all copies full text.
  element("#select-all-yaml").onclick();
  assert.deepEqual(selectionRange, [0, fileValues.value.length]);
  await element("#copy-all-yaml").onclick();
  assert.equal(execCopiedText, fileValues.value);

  // Submitting sends plain-text edits directly.
  fileValues.value = "port: 7890\ngroup_mode: detailed\n";
  fileValues.oninput();
  assert.equal(element("#yaml-problems").hidden, true);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values, "port: 7890\ngroup_mode: detailed\n");

  // One-tap toggle switches to Monaco with synced content, and back again.
  element("#toggle-plain-editor").onclick();
  assert.equal(monacoCreated, 1);
  assert.equal(monacoValue, "port: 7890\ngroup_mode: detailed\n");
  assert.equal(element("#toggle-plain-editor").dataset.tooltip, "切换到原生文本模式");

  monacoValue = "port: 9999\n";
  element("#toggle-plain-editor").onclick();
  assert.equal(fileValues.value, "port: 9999\n");
  assert.equal(element("#toggle-plain-editor").dataset.tooltip, "切换到代码高亮模式");
});

test("every /assets path referenced by the page exists in the vendored build", () => {
  const refs = [...html.matchAll(/(?:src|href)="(\/assets\/[^"]+)"/g)].map((m) => m[1]);
  assert.ok(refs.length >= 2, "expected editor script and stylesheet references");
  for (const ref of refs) {
    const file = path.join(__dirname, "../web/vendor", ref.replace(/^\/assets\//, ""));
    assert.ok(fs.existsSync(file), `${ref} is referenced but ${file} does not exist`);
  }
});

test("page form-control styles do not leak into Monaco's internal input", () => {
  const css = html.match(/<style>([\s\S]*?)<\/style>/)[1];
  assert.doesNotMatch(css, /^\s*input, textarea, select \{/m);
  assert.doesNotMatch(css, /^\s*textarea \{/m);
  assert.match(css, /:not\(:where\(\.monaco-editor \*\)\)/);
});

test("Monaco YAML editor assets are served locally without a CDN", () => {
  assert.match(html, /src="\/assets\/monaco\/editor.js"/);
  assert.match(html, /href="\/assets\/monaco\/editor.css"/);
  assert.match(html, /id="monaco-editor"/);
  assert.doesNotMatch(html, /<(?:script|link)[^>]*(?:src|href)="https?:/);
});

test("primary form guidance is beginner-friendly and concise", () => {
  for (const text of [
    "直接填写参数，或编辑完整",
    "配置入口端口、分组模式与 Web 密钥。",
    "添加节点来源，支持多个订阅。",
  ])
    assert.equal(html.includes(text), false, text);
  const providersHint = html.match(/<p id="providers-hint"[^>]*>(.*?)<\/p>/)[1];
  assert.match(providersHint, /Clash \/ Mihomo 订阅链接/);
  assert.doesNotMatch(providersHint, /不是分流规则集/);
  assert.match(
    html,
    /id="group-mode-hint"[^>]*>简洁模式按大类分流；精细模式会额外拆出常见服务分组。/,
  );
});

test("subscriptions are the only expanded primary section and client settings stay clearly labeled inside more settings", () => {
  assert.doesNotMatch(html, /<nav class="section-nav"/);
  assert.ok(html.indexOf('<section id="subscriptions"') < html.indexOf('<section id="general"'));
  const settings = html.match(/<section id="general"[\s\S]*?<\/section>/)[0];
  assert.match(settings, /<h2>客户端端口与控制面板<\/h2>/);
  assert.match(settings, /不影响当前网页/);
  for (const label of ['代理端口', '控制面板端口', '分流分组方式', '控制面板密码'])
    assert.ok(settings.includes(`<label>${label}`), label);
  assert.ok(settings.includes('不是本网站的登录密码'));
  for (const [field, hint] of [['port', 'proxy-port-hint'], ['web_port', 'panel-port-hint'], ['web_secret', 'panel-secret-hint']]) {
    assert.match(settings, new RegExp(`name="${field}"[^>]*aria-describedby="${hint}"`));
    assert.ok(settings.includes(`id="${hint}"`));
  }
});

test("IP4P lives only in the collapsed advanced settings", () => {
  const basic = html.match(/<section id="general"[\s\S]*?<\/section>/)[0];
  const advanced = html.slice(
    html.indexOf('<details id="advanced-settings"'),
    html.indexOf('<div id="file-editor"'),
  );
  assert.doesNotMatch(basic, /name="ip4p"|实验功能/);
  assert.match(advanced, /<section id="experimental">/);
  assert.match(advanced, /name="ip4p"/);
  assert.doesNotMatch(advanced.match(/<details[^>]*>/)[0], /\bopen(?:\s|=|>)/);
  assert.equal((html.match(/name="ip4p"/g) || []).length, 1);
});

test("download uses the configured subscription name and sanitizes unsafe characters", async () => {
  const { context, element } = page(false);
  const createdLinks = [];
  const origCreate = context.document.createElement;
  context.document.createElement = (tag) => {
    const node = origCreate(tag);
    if (tag === "a") {
      node.click = () => { node.clicked = true; };
      createdLinks.push(node);
    }
    return node;
  };
  context.Blob = class Blob { constructor(parts) { this.parts = parts; } };
  context.URL = Object.assign(URL, { createObjectURL: () => "blob:test", revokeObjectURL: () => {} });
  await element("#form").onsubmit({ preventDefault() {} });

  element("#publish-name").value = "家里电脑";
  element("#download").onclick();
  assert.equal(createdLinks.at(-1).download, "家里电脑.yaml");
  assert.equal(createdLinks.at(-1).clicked, true);

  element("#publish-name").value = "office.yml";
  element("#download").onclick();
  assert.equal(createdLinks.at(-1).download, "office.yml");

  element("#publish-name").value = 'a/b:"c"*?';
  element("#download").onclick();
  assert.equal(createdLinks.at(-1).download, "a-b-c.yaml");

  element("#publish-name").value = "   ";
  element("#download").onclick();
  assert.equal(createdLinks.at(-1).download, "config.yaml");
});

test("download is only offered in the result dialog with a concise label", () => {
  const form = html.match(/<form id="form"[\s\S]*?<\/form>/)[0];
  const dialog = html.match(/<dialog id="result-dialog"[\s\S]*?<\/dialog>/)[0];
  assert.equal(/id="download"/.test(form), false);
  assert.match(dialog, /<button id="download"[^>]*>下载配置<\/button>/);
  assert.equal((html.match(/id="download"/g) || []).length, 1);
});

test("only subscriptions stay expanded by default while all other settings start collapsed", () => {
  const opening = html.match(/<details id="advanced-settings"[^>]*>/);
  assert.ok(opening, "advanced settings disclosure is missing");
  assert.doesNotMatch(opening[0], /\bopen(?:\s|=|>)/);
  const advanced = html.indexOf(opening[0]);
  assert.ok(html.indexOf('id="subscriptions"') < advanced);
  for (const id of [
    "general",
    "subscription-extras",
    "subscription-group-settings",
    "failover-settings",
    "experimental",
    "wireguard",
    "custom-rules",
    "external-rules",
  ])
    assert.ok(html.indexOf(`id="${id}"`) > advanced, `${id} should be inside #advanced-settings`);
});

test("invalid advanced controls are revealed without expanding for basic errors", () => {
  const { element } = page(false);
  const invalidField = {};
  element("#advanced-settings").contains = (target) => target === invalidField;
  assert.equal(element("#form").capture, true);
  element("#form").listeners.invalid({ target: {} });
  assert.equal(element("#advanced-settings").open, false);
  element("#form").listeners.invalid({ target: invalidField });
  assert.equal(element("#advanced-settings").open, true);
});

test("collapsing advanced settings preserves submitted values", async () => {
  const { element, requests } = page(false, {
    ...wgFields(),
    proxy_rules: "DOMAIN-SUFFIX,example.com",
    rule_name: ["extra"],
    rule_url: ["https://example.com/rules.mrs"],
    rule_behavior: ["domain"],
    rule_format: ["mrs"],
    rule_policy: ["proxy"],
  });
  element("#advanced-settings").open = false;
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values.wireguard[0].name, "office");
  assert.deepEqual(requests[0].values.proxy_rules, [
    "DOMAIN-SUFFIX,example.com",
  ]);
  assert.equal(requests[0].values.custom_rule_providers[0].name, "extra");
});

test("static GitHub Pages mode runs browser-local generator and hides server-only subscription UI", async () => {
  let fetched = 0;
  const generatedInputs = [];
  const { context, element } = page(
    false,
    {},
    {
      window: {
        __MIHOMO_STATIC__: true,
        location: { href: "https://example.github.io/generate_mihomo_config/" },
        MihomoStaticGenerator: {
          warmup() {},
          async generate(values, onProgress) {
            generatedInputs.push(values);
            onProgress?.("生成中…");
            return { config: "mixed-port: 7890\n", source: "port: 7890\n" };
          },
        },
      },
      fetch: async () => {
        fetched++;
        throw new Error("static mode must not call server APIs");
      },
    },
  );
  assert.equal(fetched, 0);
  assert.equal(element("#static-mode-badge").hidden, false);
  assert.equal(element("#recover-entry").hidden, true);
  assert.equal(element("#subscriptions-mode").hidden, true);
  assert.equal(element("#publish").hidden, true);
  assert.equal(element("#publish-name-field").hidden, true);

  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(fetched, 0);
  assert.equal(generatedInputs.length, 1);
  assert.equal(element("#result-dialog").open, true);
  assert.equal(element("#result-config").value, "mixed-port: 7890\n");
  assert.equal(element("#download").disabled, false);
  assert.equal(context.document.querySelector("#status").hidden, true);
});

test("successful generation opens a read-only result dialog", async () => {
  const { context, element } = page(false);
  const config = "# 中文配置\n<script>not markup</script>\n";
  context.fetch = async () => ({ ok: true, json: async () => ({ config }) });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#result-dialog").open, true);
  assert.equal(element("#result-config").value, config);
  assert.match(html, /<textarea id="result-config"[^>]*\breadonly\b/);
  assert.match(
    html,
    /<dialog id="result-dialog"[^>]*aria-labelledby="result-title"/,
  );
  assert.equal(element("#status").hidden, true);
  assert.equal(typeof element("#download").onclick, "function");
});

test("result dialog renders read-only Monaco YAML preview with find and wrap controls", async () => {
  const { context, element } = page(false);
  const previewValues = [];
  let created = 0, finds = 0, wrapped = false, layouts = 0, hasMonacoClass = false, wrapPressed = null;
  element("#result-preview-wrap").classList = {
    toggle(name, force) { if (name === "has-monaco") hasMonacoClass = Boolean(force); },
  };
  element("#result-wrap").setAttribute = (name, value) => {
    if (name === "aria-pressed") wrapPressed = value;
  };
  context.MihomoMonacoEditor = {
    create() { return this; },
    setTheme() {},
    createPreview(_host, value) { created++; previewValues.push(value); return this; },
    setPreviewValue(value) { previewValues.push(value); },
    layoutPreview() { layouts++; },
    findPreview() { finds++; },
    togglePreviewWrap() { wrapped = !wrapped; return wrapped; },
    isPreviewWrap() { return wrapped; },
  };
  context.fetch = async () => ({ ok: true, json: async () => ({ config: "mixed-port: 7890\n" }) });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(created, 1);
  assert.deepEqual(previewValues, ["mixed-port: 7890\n"]);
  assert.equal(element("#result-monaco").hidden, false);
  assert.equal(element("#result-preview-tools").hidden, false);
  assert.equal(hasMonacoClass, true);
  assert.ok(layouts >= 1);

  element("#result-find").onclick();
  assert.equal(finds, 1);
  element("#result-wrap").onclick();
  assert.equal(wrapped, true);
  assert.equal(wrapPressed, "true");

  element("#result-dialog").close();
  context.fetch = async () => ({ ok: true, json: async () => ({ config: "mixed-port: 7891\n" }) });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(created, 1);
  assert.deepEqual(previewValues, ["mixed-port: 7890\n", "mixed-port: 7891\n"]);
});

test("closing the preview returns focus to the generate button", async () => {
  const { element } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  element("#close-result").onclick();
  assert.equal(element("#result-dialog").open, false);
  assert.equal(element("#generate").focused, true);
});

test("copy uses Clipboard API and gives explicit confirmation", async () => {
  const { context, element } = page(false);
  let copied;
  context.navigator.clipboard = {
    writeText: async (text) => {
      copied = text;
    },
  };
  await element("#form").onsubmit({ preventDefault() {} });
  await element("#copy-config").onclick();
  assert.equal(copied, "test-config");
  assert.equal(element("#copy-message").textContent, "已复制到剪贴板。");
  assert.equal(element("#copy-message").hidden, false);
  assert.equal(element("#copy-config").disabled, false);
});

test("denied clipboard permission falls back to selected-text copy", async () => {
  const { context, element } = page(false);
  context.navigator.clipboard = {
    writeText: async () => {
      throw new Error("denied");
    },
  };
  context.document.execCommand = (command) => {
    assert.equal(command, "copy");
    return true;
  };
  await element("#form").onsubmit({ preventDefault() {} });
  await element("#copy-config").onclick();
  assert.equal(element("#result-config").selected, true);
  assert.equal(element("#copy-message").textContent, "已复制到剪贴板。");
});

test("unavailable clipboard offers manual copying without false success", async () => {
  const { context, element } = page(false);
  context.document.execCommand = () => false;
  await element("#form").onsubmit({ preventDefault() {} });
  await element("#copy-config").onclick();
  assert.equal(element("#result-config").selected, true);
  assert.match(element("#copy-message").textContent, /手动复制/);
  assert.equal(element("#copy-config").disabled, false);
});

test("regeneration refreshes preview and clears prior copy feedback", async () => {
  const { context, element } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  element("#copy-message").textContent = "old feedback";
  element("#copy-message").hidden = false;
  element("#result-dialog").close();
  context.fetch = async () => ({
    ok: true,
    json: async () => ({ config: "new-config" }),
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#result-dialog").open, true);
  assert.equal(element("#result-config").value, "new-config");
  assert.equal(element("#copy-message").hidden, true);
  assert.equal(element("#copy-message").textContent, "");
});

test("failed generation does not open a success dialog", async () => {
  const { context, element } = page(false);
  context.fetch = async () => ({
    ok: false,
    json: async () => ({ error: "生成失败" }),
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#result-dialog").open, false);
  assert.equal(element("#status").hidden, false);
});

test("decorative numbering and idle status are absent", () => {
  assert.doesNotMatch(html, /section-index|result-label|生成状态|>就绪</);
  assert.doesNotMatch(html, /<nav class="section-nav"/);
  assert.match(html, /<pre id="status"[^>]*\bhidden\b/);
});

test("generation progress stays on the button without a success status panel", async () => {
  const { context, element } = page(false);
  let finish;
  context.fetch = () =>
    new Promise((resolve) => {
      finish = resolve;
    });
  const submitting = element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#generate").disabled, true);
  assert.equal(element("#generate").textContent, "生成中…");
  assert.equal(element("#status").hidden, true);
  finish({ ok: true, json: async () => ({ config: "test-config" }) });
  await submitting;
  assert.equal(element("#generate").disabled, false);
  assert.equal(element("#generate").textContent, "生成配置");
  assert.equal(element("#download").disabled, false);
  assert.equal(element("#status").hidden, true);
  assert.equal(element("#status").textContent, "");
});

test("validation errors remain visible and disappear after a successful retry", async () => {
  const { fields, element } = page(false, {
    proxy_rules: "https://example.com/rules.txt",
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#status").hidden, false);
  assert.match(element("#status").textContent, /外部规则集/);
  assert.equal(element("#generate").textContent, "生成配置");
  fields.proxy_rules = "";
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#status").hidden, true);
  assert.equal(element("#status").textContent, "");
});

test("server and network errors are visible and restore the generate button", async () => {
  const failures = [
    async () => ({ ok: false, json: async () => ({ error: "服务错误" }) }),
    async () => {
      throw new Error("网络错误");
    },
  ];
  for (const fail of failures) {
    const { context, element } = page(false);
    context.fetch = fail;
    await element("#form").onsubmit({ preventDefault() {} });
    assert.equal(element("#status").hidden, false);
    assert.match(element("#status").textContent, /错误/);
    assert.equal(element("#generate").disabled, false);
    assert.equal(element("#generate").textContent, "生成配置");
    assert.equal(element("#download").disabled, true);
  }
});

test("repository link and documentation hint appear above the form", () => {
  const header = html.slice(html.indexOf("<body>"), html.indexOf("<form"));
  assert.match(
    header,
    /href="https:\/\/github\.com\/Nimbly8836\/generate_mihomo_config"/,
  );
  assert.match(header, /rel="noopener noreferrer"/);
  assert.match(header, /更多说明请参考仓库/);
});

function page(ip4p, extraFields = {}, envOverrides = {}) {
  const elements = new Map();
  const element = (key) => {
    if (!elements.has(key)) {
      elements.set(key, {
        value: "",
        open: false,
        dataset: {},
        style: {},
        show() {
          this.open = true;
        },
        showModal() {
          this.open = true;
        },
        close() {
          this.open = false;
          this.onclose?.();
        },
        focus() {
          this.focused = true;
        },
        select() {
          this.selected = true;
        },
        classList: {
          add() {},
          remove() {},
          toggle() {},
          contains() {
            return false;
          },
        },
        setAttribute() {},
        contains() {
          return false;
        },
        querySelectorAll() {
          return [];
        },
        addEventListener(type, handler, capture) {
          (this.listeners ||= {})[type] = handler;
          this.capture = capture;
        },
        replaceChildren(...children) {
          this.children = children;
        },
        append() {},
        content: {
          cloneNode() {
            return {};
          },
        },
      });
    }
    return elements.get(key);
  };
  const fields = {
    port: "7890",
    web_port: "9090",
    group_mode: "simple",
    web_secret: "",
    provider_id: [],
    provider_url: [],
    provider_name: [],
    provider_prefix: [],
    proxy_rules: "",
    direct_rules: "",
    group_rules: "",
    ip4p: ip4p ? "on" : null,
    enable_ipv6: null,
    dns_split_cn_foreign: 'on',
    ...Object.fromEntries(Object.entries(extraFields).filter(([key]) => !key.startsWith('provider_'))),
  };
  // Model the repeatable template's actual controls, including stable hidden IDs.
  const providerKeys = ['provider_id', 'provider_url', 'provider_name', 'provider_prefix'];
  const providerCards = [];
  element('#provider-entries').children = providerCards;
  element('#provider-template').content.firstElementChild = {
    cloneNode() {
      const inputs = Object.fromEntries(providerKeys.map(key => [key, {
        value: '',
        focus() { this.focused = true; },
      }]));
      const details = { open: false };
      const card = {
        querySelector(selector) {
          return selector === 'details' ? details : inputs[selector.match(/name="([^"]+)"/)[1]];
        },
        remove() {
          const index = providerCards.indexOf(card);
          providerCards.splice(index, 1);
          providerKeys.forEach(key => fields[key].splice(index, 1));
        },
      };
      return card;
    },
  };
  element('#provider-entries').append = card => {
    providerCards.push(card);
    for (const key of providerKeys) {
      const input = card.querySelector(`[name="${key}"]`);
      fields[key].push(input.value);
      Object.defineProperty(input, 'value', {
        get() { return fields[key][providerCards.indexOf(card)]; },
        set(value) { fields[key][providerCards.indexOf(card)] = value; },
      });
    }
  };
  const requests = [];
  const docListeners = {};
  const context = {
    URL,
    window: envOverrides.window || {},
    navigator: envOverrides.navigator || {},
    document: {
      querySelector: element,
      documentElement: element("root"),
      listeners: docListeners,
      addEventListener(type, handler) {
        (docListeners[type] ||= []).push(handler);
      },
      createElement(tag) {
        return {
          tagName: String(tag || "").toUpperCase(),
          dataset: {},
          style: {},
          setAttribute() {},
          append(...children) {
            this.children = [...(this.children || []), ...children];
          },
          replaceChildren(...children) {
            this.children = children;
          },
          focus() {
            this.focused = true;
          },
          select() {
            this.selected = true;
          },
          setSelectionRange() {},
          remove() {},
        };
      },
    },
    localStorage: {
      getItem() {
        return null;
      },
      setItem() {},
    },
    FormData: class {
      get(key) {
        return fields[key] ?? "";
      }
      getAll(key) {
        const value = fields[key];
        return Array.isArray(value) ? value : value == null ? [] : [value];
      }
    },
    fetch: async (_url, options) => {
      requests.push(JSON.parse(options.body));
      return { ok: true, json: async () => ({ config: "test-config" }) };
    },
  };
  vm.runInNewContext(script, context);
  const urls = extraFields.provider_url || [''];
  while (providerCards.length < urls.length) element('#add-provider').onclick();
  for (const key of providerKeys) {
    if (extraFields[key]) fields[key] = [...extraFields[key]];
    while (fields[key].length < providerCards.length) fields[key].push('');
  }
  element('#form-editor').oninput();
  return { context, element, requests, fields };
}

test("publishing is explicit and sends the exact last preview with CSRF headers", async () => {
  const { context, element, requests } = page(false);
  assert.equal(element("#publish").disabled, true);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 1);
  assert.equal(element("#publish").disabled, false);
  const calls = [];
  context.localStorage.setItem = () => {
    throw new Error("unexpected persistence");
  };
  context.fetch = async (url, options) => {
    calls.push(url);
    assert.equal(options.headers["X-Mihomo-Request"], "1");
    assert.equal(options.headers["Content-Type"], "application/json");
    assert.equal(options.credentials, "same-origin");
    if (url === "/api/identity")
      return {
        ok: true,
        json: async () => ({ recovery_code: "test-recovery" }),
      };
    assert.equal(url, "/api/subscriptions");
    assert.deepEqual(JSON.parse(options.body), {
      config: "test-config",
      source: JSON.stringify(requests[0].values, null, 2),
      name: "我的配置",
    });
    return {
      ok: true,
      json: async () => ({ url: "https://example.com/s/test-token" }),
    };
  };
  element("#result-config").value = "not the generated snapshot";
  await element("#publish").onclick();
  assert.deepEqual(calls, ["/api/identity", "/api/subscriptions"]);
  assert.equal(
    element("#published-url").value,
    "https://example.com/s/test-token",
  );
  assert.equal(element("#recovery-code").value, "test-recovery");
  assert.equal(element("#published").hidden, false);
  let copied;
  context.navigator.clipboard = {
    writeText: async (text) => {
      copied = text;
    },
  };
  await element("#copy-published").onclick();
  assert.equal(copied, "https://example.com/s/test-token");
});

function collectText(node) {
  if (!node) return "";
  const own = typeof node.textContent === "string" ? node.textContent : "";
  const kids = (node.children || []).map(collectText).join(" ");
  return [own, kids].filter(Boolean).join(" ");
}
function findNode(node, predicate) {
  if (!node) return null;
  if (predicate(node)) return node;
  for (const child of node.children || []) {
    const found = findNode(child, predicate);
    if (found) return found;
  }
  return null;
}
function cardAction(card, action) {
  return findNode(card, (node) => node.dataset?.action === action);
}

test("regeneration and errors clear stale publication and disable snapshot actions", async () => {
  const { context, element } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  element("#published-url").value = "old-link";
  context.fetch = async () => {
    throw new Error("offline");
  };
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#published-url").value, "");
  assert.equal(element("#published").hidden, true);
  assert.equal(element("#publish").disabled, true);
  assert.equal(element("#result-config").value, "");
  context.fetch = async () => ({
    ok: true,
    json: async () => ({ config: "new-config" }),
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#publish").disabled, false);
  context.fetch = async () => ({
    ok: false,
    json: async () => ({ error: "<img src=x onerror=bad>" }),
  });
  await element("#publish").onclick();
  assert.match(element("#publish-message").textContent, /<img/);
  assert.equal(element("#publish-message").innerHTML, undefined);
  assert.equal(element("#published-url").value, "");
  assert.equal(element("#publish").disabled, false);
});

test("late publish and generation responses cannot restore stale preview links", async () => {
  const { context, element } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  let finishPublish;
  context.fetch = async (url) =>
    url === "/api/identity"
      ? { ok: true, json: async () => ({}) }
      : new Promise((resolve) => {
          finishPublish = resolve;
        });
  const pending = element("#publish").onclick();
  while (!finishPublish) await Promise.resolve();
  context.fetch = async () => ({
    ok: true,
    json: async () => ({ config: "new-snapshot" }),
  });
  await element("#form").onsubmit({ preventDefault() {} });
  finishPublish({ ok: true, json: async () => ({ url: "old-snapshot-link" }) });
  await pending;
  assert.equal(element("#published-url").value, "");
  assert.equal(element("#result-config").value, "new-snapshot");
  let finishGenerate;
  context.fetch = () =>
    new Promise((resolve) => {
      finishGenerate = resolve;
    });
  const older = element("#form").onsubmit({ preventDefault() {} });
  context.fetch = async () => ({
    ok: true,
    json: async () => ({ config: "newest" }),
  });
  await element("#form").onsubmit({ preventDefault() {} });
  finishGenerate({ ok: true, json: async () => ({ config: "out-of-order" }) });
  await older;
  assert.equal(element("#result-config").value, "newest");
});

test("subscriptions tab renders safe list items and confirms reset and delete", async () => {
  const { context, element } = page(false);
  const row = {
    id: "id",
    name: "家里电脑",
    url: "https://example.com/s/token",
    updated_at: "<script>bad</script>",
    has_source: true,
  };
  const mutations = [];
  let rows = [row];
  context.fetch = async (url, options = {}) => {
    if (url === "/api/identity") return { ok: true, json: async () => ({}) };
    if (url.endsWith("/source"))
      return { ok: true, json: async () => ({ id: row.id, name: row.name, source: "port: 7890\n" }) };
    if (options.method === "GET")
      return { ok: true, json: async () => ({ subscriptions: rows }) };
    mutations.push([url, options.method, JSON.parse(options.body)]);
    if (options.method === "DELETE") rows = [];
    return { ok: true, json: async () => ({ ...row }) };
  };
  await element("#subscriptions-mode").onclick();
  assert.equal(element("#subscriptions-mode").hidden, false);
  assert.equal(element("#recover-entry").hidden, true);
  assert.equal(element("#subscriptions-tab-count").textContent, "1");
  assert.equal(element("#form-actions").hidden, true);
  const navItem = element("#subscription-list").children[0];
  assert.match(collectText(navItem), /<script>/);
  assert.equal(findNode(navItem, (node) => node.innerHTML !== undefined), null);
  assert.equal(element("#sub-active-name").textContent, "家里电脑");
  assert.equal(element("#file-values").value, "port: 7890\n");

  context.confirm = () => false;
  await element("#sub-delete-btn").onclick();
  assert.equal(mutations.length, 0);

  context.confirm = () => true;
  await element("#sub-reset-url").onclick();
  await element("#sub-delete-btn").onclick();
  assert.deepEqual(mutations, [
    ["/api/subscriptions/id/reset", "POST", {}],
    ["/api/subscriptions/id", "DELETE", {}],
  ]);
  assert.equal(element("#sub-empty-pane").hidden, false);

  context.fetch = async () => {
    throw new Error("offline");
  };
  await element("#subscriptions-mode").onclick();
  assert.match(element("#sub-empty-message").textContent, /offline/);
});

test("reusable recovery import and explicit reset clear inputs and support manual export", async () => {
  const { context, element } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(element("#publish").disabled, false);
  const calls = [];
  context.confirm = () => true;
  context.localStorage.setItem = () => {
    throw new Error("unexpected persistence");
  };
  context.fetch = async (url, options) => {
    calls.push([url, options.body && JSON.parse(options.body)]);
    if (url === "/api/subscriptions")
      return { ok: true, json: async () => ({ subscriptions: [] }) };
    return {
      ok: true,
      json: async () => ({
        recovery_code: url.endsWith("/recover") ? null : "new-recovery",
      }),
    };
  };
  await element("#recover-entry").onclick();
  assert.equal(element("#sub-empty-pane").hidden, false);
  assert.equal(element("#recovery-settings").open, true);
  assert.equal(element("#import-code").focused, true);
  const reusable = "0123456789abcdef".repeat(4);
  // Pasted from a chat: label, wrapped line, zero-width space, upper case, full-width digit.
  element("#import-code").value =
    `恢复码：${reusable.slice(0, 32).toUpperCase()}\u200B\n${reusable.slice(32).replace("9", "９")} `;
  await element("#import-recovery").onclick();
  assert.equal(element("#import-code").value, "");
  assert.equal(element("#recovery-code").value, reusable);
  assert.match(element("#sub-empty-message").textContent, /原恢复码仍有效/);
  assert.equal(element("#publish").disabled, true);
  assert.equal(element("#file-values").value, "");
  assert.deepEqual(calls.find(([url]) => url.endsWith("/recover"))[1], {
    recovery_code: reusable,
  });
  await element("#rotate-recovery").onclick();
  assert.equal(element("#recovery-code").value, "new-recovery");
  context.document.execCommand = () => false;
  await element("#copy-recovery").onclick();
  assert.equal(element("#recovery-code").selected, true);
  assert.match(element("#sub-empty-message").textContent, /手动复制/);
  // Malformed input never reaches the server and stays in the box so it can be fixed.
  let sent = 0;
  context.fetch = async () => {
    sent++;
    return { ok: false, json: async () => ({ error: "未找到该恢复码" }) };
  };
  element("#import-code").value = reusable.slice(0, 63);
  await element("#import-recovery").onclick();
  assert.equal(sent, 0);
  assert.equal(element("#import-code").value, reusable.slice(0, 63));
  assert.match(element("#sub-empty-message").textContent, /64 位/);
  // A well-formed but unknown code shows the server's explanation.
  element("#import-code").value = "c".repeat(64);
  await element("#import-recovery").onclick();
  assert.equal(sent, 1);
  assert.equal(element("#import-code").value, "");
  assert.equal(element("#recovery-code").value, "new-recovery");
  assert.match(element("#sub-empty-message").textContent, /未找到该恢复码/);
});

test("recovery import box is a visible text field that password managers skip", () => {
  const input = html.match(/<input id="import-code"[^>]*>/)[0];
  assert.match(input, /type="text"/);
  assert.doesNotMatch(input, /type="password"/);
  assert.match(input, /autocomplete="off"/);
  assert.match(input, /autocapitalize="off"/);
});

test("editing a published source in subscriptions tab saves updates, supports save-as-new and preserves file draft", async () => {
  const { context, element } = page(false);
  const original = "# exact source\nport: 7890\nproxy_providers: []\n";
  const row = {
    id: "existing",
    name: "家里电脑",
    url: "/s/original",
    updated_at: "now",
    has_source: true,
  };
  const calls = [],
    writes = [];
  let savedSource = original;
  context.confirm = () => true;
  context.localStorage.setItem = (key, value) => writes.push([key, value]);
  context.fetch = async (url, options = {}) => {
    const body = options.body && JSON.parse(options.body);
    calls.push([url, options.method || "GET", body]);
    let result;
    if (url === "/api/identity") result = {};
    else if (url.endsWith("/source"))
      result = { id: row.id, name: row.name, source: savedSource };
    else if (url === "/api/subscriptions" && (options.method || "GET") === "GET")
      result = { subscriptions: [row] };
    else if (url === "/api/generate")
      result = { config: "last-generated-config", source: body.values };
    else if (options.method === "PUT") {
      savedSource = body.source;
      row.name = body.name;
      result = { ...row };
    } else if (options.method === "POST")
      result = { ...row, id: "new", name: body.name, url: "/s/new" };
    return { ok: true, json: async () => result };
  };

  // Draft in the new-file tab stays isolated from the subscriptions tab.
  element("#file-mode").onclick();
  element("#file-values").value = "port: 1234\n";
  element("#file-values").oninput();

  await element("#subscriptions-mode").onclick();
  assert.equal(element("#file-values").value, original);
  assert.equal(element("#sub-active-name").textContent, row.name);
  assert.equal(element("#sub-mode-header").hidden, false);
  assert.equal(element("#sub-dirty-badge").hidden, true);
  assert.equal(element("#form-editor").disabled, true);

  const updated = original + "# next published source\n";
  element("#file-values").value = updated;
  element("#file-values").oninput();
  assert.equal(element("#sub-dirty-badge").hidden, false);

  // Preview generates without overwriting saved subscription.
  await element("#sub-preview-btn").onclick();
  assert.equal(savedSource, original, "preview is not publication");
  assert.equal(element("#result-dialog").open, true);
  element("#close-result").onclick();

  // Explicit save updates existing subscription in place.
  await element("#save-subscription").onclick();
  assert.equal(savedSource, updated);
  assert.equal(element("#sub-dirty-badge").hidden, true);
  assert.deepEqual(
    calls.find(([, method]) => method === "PUT"),
    [
      "/api/subscriptions/existing",
      "PUT",
      { config: "last-generated-config", source: updated, name: "家里电脑" },
    ],
  );

  // Save-as-new creates a copy without modifying original.
  await element("#sub-save-as-new").onclick();
  assert.equal(element("#sub-active-name").textContent, "家里电脑（副本）");
  assert.equal(savedSource, updated);
  assert.ok(
    writes.every(([key]) => ["mihomo-mode", "mihomo-theme"].includes(key)),
  );
  assert.doesNotMatch(
    script,
    /localStorage\.(getItem|setItem)\(['"]mihomo-values/,
  );

  // Switching back to the file tab restores the untouched new-file draft.
  element("#file-mode").onclick();
  assert.equal(element("#file-values").value, "port: 1234\n");
  assert.equal(element("#form-actions").hidden, false);
});

test("legacy subscriptions without source enter explicit source-entry mode, never reverse-convert config", async () => {
  const { context, element } = page(false);
  const row = {
    id: "legacy",
    name: "旧配置",
    url: "/s/legacy",
    has_source: false,
    updated_at: "old",
  };
  context.fetch = async (url) => ({
    ok: true,
    json: async () =>
      url.endsWith("/source")
        ? { id: row.id, name: row.name, source: null }
        : url === "/api/subscriptions"
          ? { subscriptions: [row] }
          : {},
  });
  await element("#subscriptions-mode").onclick();
  assert.match(
    collectText(element("#subscription-list").children[0]),
    /未保存源文件/,
  );
  assert.equal(element("#file-values").value, "");
  assert.equal(element("#sub-active-name").textContent, "旧配置");
  assert.equal(element("#sub-legacy-badge").hidden, false);
  assert.match(element("#sub-legacy-notice").textContent, /不能由成品配置反推/);
});

test("late source loads cannot overwrite a newer tab or generation", async () => {
  const { context, element } = page(false);
  const row = { id: "old", name: "old", url: "/s/old", updated_at: "now" };
  let finish;
  context.fetch = async (url) =>
    url.endsWith("/source")
      ? new Promise((resolve) => {
          finish = resolve;
        })
      : {
          ok: true,
          json: async () =>
            url === "/api/subscriptions" ? { subscriptions: [row] } : {},
        };
  const loading = element("#subscriptions-mode").onclick();
  await Promise.resolve();
  await Promise.resolve();
  element("#form-mode").onclick();
  context.fetch = async () => ({
    ok: true,
    json: async () => ({ config: "new preview", source: "port: 7888" }),
  });
  await element("#form").onsubmit({ preventDefault() {} });
  if (finish) {
    finish({
      ok: true,
      json: async () => ({ id: row.id, name: row.name, source: "stale source" }),
    });
  }
  await loading;
  assert.equal(element("#result-config").value, "new preview");
  assert.notEqual(element("#file-values").value, "stale source");
});

test("subscriptions tab supports search, inline rename, direct copy and one-step save with Ctrl+S", async () => {
  const { context, element } = page(false);
  const rows = [
    { id: "sub1", name: "家里电脑", url: "https://example.com/s/1", updated_at: "2025-12-10T07:45:00Z", has_source: true },
    { id: "sub2", name: "手机日常", url: "https://example.com/s/2", updated_at: "2025-12-11T08:00:00Z", has_source: true },
  ];
  const calls = [];
  let copiedText = "";
  context.navigator.clipboard = { writeText: async (text) => { copiedText = text; } };
  context.fetch = async (url, options = {}) => {
    const body = options.body && JSON.parse(options.body);
    calls.push([url, options.method || "GET", body]);
    if (url === "/api/identity") return { ok: true, json: async () => ({}) };
    if (url === "/api/subscriptions" && (options.method || "GET") === "GET")
      return { ok: true, json: async () => ({ subscriptions: rows.map((r) => ({ ...r })) }) };
    if (url === "/api/subscriptions/sub1" && options.method === "PATCH") {
      rows[0].name = body.name;
      return { ok: true, json: async () => ({ ...rows[0] }) };
    }
    if (url === "/api/subscriptions/sub1/source")
      return { ok: true, json: async () => ({ id: "sub1", name: rows[0].name, source: "port: 7890\n" }) };
    if (url === "/api/subscriptions/sub2/source")
      return { ok: true, json: async () => ({ id: "sub2", name: rows[1].name, source: "port: 7892\n" }) };
    if (url === "/api/generate")
      return { ok: true, json: async () => ({ config: "generated-yaml", source: body.values }) };
    if (url === "/api/subscriptions/sub1" && options.method === "PUT")
      return { ok: true, json: async () => ({ ...rows[0], name: body.name }) };
    return { ok: true, json: async () => ({}) };
  };

  // Opening subscriptions tab auto-loads first subscription and shows sidebar search.
  await element("#subscriptions-mode").onclick();
  assert.equal(element("#subscription-search-bar").hidden, false);
  assert.equal(element("#subscription-list").children.length, 2);
  assert.equal(
    element("#subscription-list").children.every((btn) => btn.disabled === false),
    true,
    "sidebar subscription items must not remain disabled after tab load",
  );
  assert.equal(element("#sub-active-name").textContent, "家里电脑");
  assert.equal(element("#file-values").value, "port: 7890\n");

  // Search filters list live.
  element("#subscription-search").value = "手机";
  element("#subscription-search").oninput();
  assert.equal(element("#subscription-list").children.length, 1);
  assert.match(collectText(element("#subscription-list").children[0]), /手机日常/);

  // Clear search and copy active link directly from header.
  element("#subscription-search").value = "";
  element("#subscription-search").oninput();
  await element("#sub-copy-url").onclick();
  assert.equal(copiedText, "https://example.com/s/1");

  // Inline rename in header updates name without browser prompt().
  element("#sub-rename-trigger").onclick();
  assert.equal(element("#sub-rename-row").hidden, false);
  element("#sub-rename-input").value = "家里台式机";
  await element("#sub-rename-save").onclick();
  assert.equal(rows[0].name, "家里台式机");
  assert.equal(element("#sub-active-name").textContent, "家里台式机");

  // Edit YAML and trigger one-step Ctrl+S save & update.
  element("#file-values").value = "port: 7891\n";
  element("#file-values").oninput();
  assert.equal(element("#sub-dirty-badge").hidden, false);
  let prevented = false;
  await context.document.listeners.keydown[0]({ ctrlKey: true, key: "s", preventDefault() { prevented = true; } });
  assert.equal(prevented, true);
  assert.equal(element("#sub-dirty-badge").hidden, true);
  assert.equal(
    element("#subscription-list").children.every((btn) => btn.disabled === false),
    true,
    "sidebar subscription items must be re-enabled after saving",
  );
  assert.match(element("#subscription-message").textContent, /家里台式机/);
  assert.deepEqual(
    calls.find(([url, method]) => url === "/api/subscriptions/sub1" && method === "PUT"),
    ["/api/subscriptions/sub1", "PUT", { config: "generated-yaml", source: "port: 7891\n", name: "家里台式机" }],
  );

  // Switching to second subscription in the sidebar loads its source cleanly.
  await element("#subscription-list").children[1].onclick();
  assert.equal(element("#sub-active-name").textContent, "手机日常");
  assert.equal(element("#file-values").value, "port: 7892\n");
});

test("sync-all-templates button calls POST /api/subscriptions/sync-template and reports summary", async () => {
  const { context, element } = page(false);
  const rows = [
    { id: "sub1", name: "家里电脑", url: "https://example.com/s/1", updated_at: "2025-12-10T07:45:00Z", has_source: true },
    { id: "sub2", name: "旧快照", url: "https://example.com/s/2", updated_at: "2025-12-11T08:00:00Z", has_source: false },
  ];
  const calls = [];
  context.fetch = async (url, options = {}) => {
    calls.push([url, options.method || "GET", options.headers || {}]);
    if (url === "/api/identity") return { ok: true, json: async () => ({}) };
    if (url === "/api/subscriptions" && (options.method || "GET") === "GET")
      return { ok: true, json: async () => ({ subscriptions: rows.map((r) => ({ ...r })) }) };
    if (url === "/api/subscriptions/sub1/source")
      return { ok: true, json: async () => ({ id: "sub1", name: "家里电脑", source: "port: 7890\n" }) };
    if (url === "/api/subscriptions/sync-template" && options.method === "POST")
      return {
        ok: true,
        json: async () => ({
          updated: [{ id: "sub1", name: "家里电脑" }],
          skipped: [{ id: "sub2", name: "旧快照", reason: "未保存源文件" }],
          failed: [],
          subscriptions: [
            { ...rows[0], updated_at: "2026-12-28T14:30:00Z" },
            rows[1],
          ],
        }),
      };
    return { ok: true, json: async () => ({}) };
  };

  await element("#subscriptions-mode").onclick();
  const syncBtn = element("#sync-all-templates");
  assert.equal(syncBtn.hidden, false);
  assert.equal(syncBtn.disabled, false);

  await syncBtn.onclick();
  const syncCall = calls.find(([url, method]) => url === "/api/subscriptions/sync-template" && method === "POST");
  assert.ok(syncCall, "should POST /api/subscriptions/sync-template");
  assert.equal(syncCall[2]["X-Mihomo-Request"], "1");
  assert.match(element("#subscription-message").textContent, /已按最新模板同步 1 个订阅/);
  assert.match(element("#subscription-message").textContent, /跳过 1 个未保存源文件的旧订阅/);
});

test("IP4P is an opt-in checkbox with a core compatibility notice", () => {
  assert.match(
    html,
    /name="ip4p" type="checkbox" aria-describedby="ip4p-hint"/,
  );
  assert.doesNotMatch(html.match(/<input name="ip4p"[^>]*>/)[0], /\bchecked\b/);
  assert.match(html, /需要支持 dialer-ip4p-convert/);
});

test("DNS splitting defaults on in the advanced form and can be explicitly disabled", async () => {
  assert.match(html, /name="dns_split_cn_foreign" type="checkbox" checked/);
  const advanced = html.slice(html.indexOf('<details id="advanced-settings"'), html.indexOf('<div id="file-editor"'));
  assert.match(advanced, /name="dns_split_cn_foreign"/);
  for (const enabled of [true, false]) {
    const { element, requests } = page(false, { dns_split_cn_foreign: enabled ? 'on' : '' });
    await element('#form').onsubmit({ preventDefault() {} });
    assert.equal(requests[0].values.dns_split_cn_foreign, enabled);
    const config = renderConfig(requests[0].values);
    assert.equal(config.dns.nameserver.some(url => url.endsWith('#proxy')), enabled);
    assert.equal(config.dns.fallback, undefined);
    assert.ok(config.dns['proxy-server-nameserver'].every(url => url.endsWith('#DIRECT')));
  }
});

test("DNS mode selector lives in advanced settings, defaults to default, and supports doh_ip and system", async () => {
  const advanced = html.slice(html.indexOf('<details id="advanced-settings"'), html.indexOf('<div id="file-editor"'));
  assert.match(advanced, /<select name="dns_mode"/);
  assert.match(advanced, /<option value="default">/);
  assert.match(advanced, /<option value="doh_ip">/);
  assert.match(advanced, /<option value="system">/);

  const def = page(false);
  await def.element('#form').onsubmit({ preventDefault() {} });
  assert.equal(def.requests[0].values.dns_mode, undefined);

  const dohIp = page(false, { dns_mode: 'doh_ip', ai_ipv4_only: 'on' });
  await dohIp.element('#form').onsubmit({ preventDefault() {} });
  assert.equal(dohIp.requests[0].values.dns_mode, 'doh_ip');
  const dohIpConfig = renderConfig(dohIp.requests[0].values);
  assert.deepEqual(dohIpConfig.dns['default-nameserver'], [
    'https://1.12.12.12/dns-query',
    'https://120.53.53.53/dns-query',
    'https://223.5.5.5/dns-query',
    'https://223.6.6.6/dns-query',
  ]);
  assert.deepEqual(dohIpConfig.dns['proxy-server-nameserver'], [
    'https://1.12.12.12/dns-query#DIRECT',
    'https://120.53.53.53/dns-query#DIRECT',
    'https://223.5.5.5/dns-query#DIRECT',
    'https://223.6.6.6/dns-query#DIRECT',
  ]);
  assert.deepEqual(dohIpConfig.dns.nameserver, [
    'https://1.1.1.1/dns-query#proxy',
    'https://1.0.0.1/dns-query#proxy',
    'https://8.8.8.8/dns-query#proxy',
    'https://8.8.4.4/dns-query#proxy',
  ]);

  const sys = page(false, { dns_mode: 'system' });
  await sys.element('#form').onsubmit({ preventDefault() {} });
  assert.equal(sys.requests[0].values.dns_mode, 'system');
  const sysConfig = renderConfig(sys.requests[0].values);
  assert.deepEqual(sysConfig.dns['default-nameserver'], ['system']);
  assert.deepEqual(sysConfig.dns['proxy-server-nameserver'], ['system']);
  assert.deepEqual(sysConfig.dns['direct-nameserver'], ['system']);
  assert.deepEqual(sysConfig.dns['nameserver-policy']['rule-set:cn'], ['system']);
  assert.deepEqual(sysConfig.dns.nameserver, [
    'https://1.1.1.1/dns-query#proxy',
    'https://1.0.0.1/dns-query#proxy',
    'https://8.8.8.8/dns-query#proxy',
    'https://8.8.4.4/dns-query#proxy',
  ]);

  const yamlMode = page(false, { dns_mode: 'system' });
  const yaml = 'dns_mode: doh_ip\n';
  yamlMode.element('#file-values').value = yaml;
  yamlMode.element('#file-mode').onclick();
  await yamlMode.element('#form').onsubmit({ preventDefault() {} });
  assert.equal(yamlMode.requests[0].values, yaml);
});

test("IPv6 is an opt-in advanced setting and enables all relevant Mihomo layers", async () => {
  const { element, requests } = page(false, { enable_ipv6: "on" });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values.ipv6, true);
  assert.equal(requests[0].values.config_overrides, undefined);
  const config = renderConfig(requests[0].values);
  assert.equal(config.ipv6, true);
  assert.equal(config.dns.ipv6, true);
  assert.deepEqual(config.tun['inet6-address'], ['fdfe:dcba:9876::1/126']);
  assert.deepEqual(config.tun['route-exclude-address'], ['fe80::/10', 'ff00::/8']);
});

test("unchecked IPv6 leaves the template defaults untouched", async () => {
  const { element, requests } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values.ipv6, undefined);
  assert.equal(requests[0].values.config_overrides, undefined);
});

test("AI IPv4 DNS is opt-in, advanced, and independent of global IPv6 and IP4P", async () => {
  const advanced = html.slice(html.indexOf('<details id="advanced-settings"'), html.indexOf('<div id="file-editor"'));
  assert.match(advanced, /name="ai_ipv4_only" type="checkbox"/);
  assert.doesNotMatch(html.match(/<input name="ai_ipv4_only"[^>]*>/)[0], /\bchecked\b/);
  const off = page(false);
  await off.element('#form').onsubmit({ preventDefault() {} });
  assert.equal(off.requests[0].values.ai_ipv4_only, undefined);
  for (const ipv6 of [false, true]) {
    const { element, requests } = page(true, { ai_ipv4_only: 'on', enable_ipv6: ipv6 ? 'on' : '' });
    await element('#form').onsubmit({ preventDefault() {} });
    assert.equal(requests[0].values.ai_ipv4_only, true);
    const config = renderConfig(requests[0].values);
    assert.equal(config.ipv6, ipv6);
    assert.equal(config.dns.ipv6, ipv6);
    assert.equal(config.experimental['dialer-ip4p-convert'], true);
    assert.ok(config.dns['fake-ip-filter'].some(value => value.startsWith('rule-set:openai_domain')));
    assert.ok(config.rules.some(rule => rule.startsWith('AND,((IP-CIDR6,::/0,no-resolve),(OR,((RULE-SET,openai_domain)') && rule.endsWith('))),REJECT')));
  }
});

test("AI DNS checkbox never replaces YAML mode settings", async () => {
  const { element, requests } = page(false, { ai_ipv4_only: 'on' });
  const yaml = 'ai_ipv4_only: false\n';
  element('#file-values').value = yaml;
  element('#file-mode').onclick();
  await element('#form').onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values, yaml);
});

test("checked IP4P is submitted as a final configuration override", async () => {
  const { element, requests } = page(true);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.config_overrides, {
    experimental: { "dialer-ip4p-convert": true },
  });
  assert.equal(requests[0].values.ipv6, undefined);
  assert.deepEqual(requests[0].values.local_proxies, []);
});

test("IP4P and IPv6 options combine cleanly in the form", async () => {
  const { element, requests } = page(true, { enable_ipv6: "on" });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values.ipv6, true);
  assert.deepEqual(requests[0].values.config_overrides, {
    experimental: { "dialer-ip4p-convert": true },
  });
});

test("unchecked IP4P leaves template defaults untouched", async () => {
  const { element, requests } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values.config_overrides, undefined);
});

test("YAML input is not overwritten by the form IP4P checkbox", async () => {
  const { element, requests } = page(true);
  const yaml =
    "config_overrides:\n  experimental:\n    dialer-ip4p-convert: false\n";
  element("#file-values").value = yaml;
  element("#file-mode").onclick();
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values, yaml);
});

function wgFields(extra = {}) {
  return {
    wg_name: ["office"],
    wg_server: ["192.0.2.10"],
    wg_port: ["51820"],
    wg_ip: ["10.7.0.2"],
    wg_ipv6: [""],
    wg_private_key: [Buffer.alloc(32, 1).toString("base64")],
    wg_public_key: [Buffer.alloc(32, 2).toString("base64")],
    wg_preshared_key: [""],
    wg_allowed_ips: ["10.7.0.0/24\n192.168.50.0/24"],
    wg_routes_mode: ["auto"],
    wg_routes: [""],
    wg_domains: ["office.internal"],
    wg_ip_version: ["ipv6-prefer"],
    wg_mtu: ["1420"],
    wg_keepalive: ["25"],
    ...extra,
  };
}

test("WG form emits quick configuration, not a generic local proxy", async () => {
  const { element, requests } = page(true, wgFields());
  await element("#form").onsubmit({ preventDefault() {} });
  const values = requests[0].values;
  assert.equal(values.wireguard.length, 1);
  assert.equal(values.wireguard[0].name, "office");
  assert.equal(values.wireguard[0].port, 51820);
  assert.deepEqual(values.wireguard[0]["allowed-ips"], [
    "10.7.0.0/24",
    "192.168.50.0/24",
  ]);
  assert.deepEqual(values.wireguard[0].domains, ["office.internal"]);
  assert.equal(values.wireguard[0]["ip-version"], "ipv6-prefer");
  assert.equal(values.wireguard[0].mtu, 1420);
  assert.equal(values.wireguard[0]["persistent-keepalive"], 25);
  assert.equal(values.wireguard[0].routes, undefined);
  assert.equal(values.wireguard[0]["pre-shared-key"], undefined);
  assert.deepEqual(values.local_proxies, []);
  assert.equal(
    values.config_overrides.experimental["dialer-ip4p-convert"],
    true,
  );
});

test("domain-only WG explicitly sends an empty routes list", async () => {
  const { element, requests } = page(
    false,
    wgFields({
      wg_routes_mode: ["domains"],
      wg_allowed_ips: ["0.0.0.0/0"],
    }),
  );
  await element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.wireguard[0].routes, []);
});

test("external rule provider URLs use a separate values field", async () => {
  const { element, requests } = page(false, {
    rule_name: ["custom_media"],
    rule_url: ["https://example.com/media.mrs"],
    rule_behavior: ["domain"],
    rule_format: ["mrs"],
    rule_policy: ["media"],
    rule_no_resolve: [""],
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.custom_rule_providers, [
    {
      name: "custom_media",
      type: "http",
      url: "https://example.com/media.mrs",
      behavior: "domain",
      format: "mrs",
      policy: "media",
    },
  ]);
  assert.deepEqual(requests[0].values.proxy_rules, []);
});

test("a URL pasted into proxy_rules is rejected and the form recovers", async () => {
  const { element, requests } = page(false, {
    proxy_rules: "https://example.com/list.yaml",
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 0);
  assert.match(element("#status").textContent, /外部规则集/);
  assert.equal(element("#generate").disabled, false);
  assert.equal(element("#download").disabled, true);
});

test("group hints follow the mode while explicit new targets create groups", async () => {
  const simple = page(false, { group_rules: "telegram: DOMAIN-SUFFIX,t.me" });
  assert.match(simple.element("#group-help").textContent, /chat/);
  await simple.element("#form").onsubmit({ preventDefault() {} });
  assert.equal(simple.requests.length, 1);
  const simpleConfig = renderConfig(simple.requests[0].values);
  assert.equal(simpleConfig['proxy-groups'].find(g => g.name === 'telegram').proxies[0], 'proxy');
  assert.ok(simpleConfig.rules.includes('RULE-SET,telegram_domain,chat'));
  const detailed = page(false, {
    group_mode: "detailed",
    group_rules: "telegram: DOMAIN-SUFFIX,t.me",
  });
  assert.match(detailed.element("#group-help").textContent, /telegram/);
  await detailed.element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(detailed.requests[0].values.group_rules, {
    telegram: ["DOMAIN-SUFFIX,t.me"],
  });
});

test("external provider cards can create a new regional selector", async () => {
  const { element, requests } = page(false, {
    rule_name: ['sports_rules'], rule_url: ['https://example.com/sports.mrs'],
    rule_behavior: ['domain'], rule_format: ['mrs'], rule_policy: ['sports'],
  });
  await element('#form').onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 1);
  assert.deepEqual(requests[0].values.group_rules.sports, []);
  const config = renderConfig(requests[0].values);
  assert.deepEqual(config['proxy-groups'].find(g => g.name === 'sports').proxies,
    ['proxy', 'hk', 'jp', 'tw', 'sg', 'us', 'kr', 'eu', 'others', 'DIRECT']);
  assert.ok(config.rules.includes('RULE-SET,sports_rules,sports'));
});

test("new shortcut groups reject reserved and malformed targets", async () => {
  for (const name of ['GLOBAL', 'COMPATIBLE', 'failover', 'failover_backup', 'bad,name']) {
    const { element, requests } = page(false, { group_rules: `${name}: DOMAIN-SUFFIX,example.test` });
    await element('#form').onsubmit({ preventDefault() {} });
    assert.equal(requests.length, 0, name);
  }
});

test("Apple is offered and accepted as a rule target in both modes", async () => {
  for (const group_mode of ["simple", "detailed"]) {
    const { element, requests } = page(false, {
      group_mode,
      group_rules: "apple: DOMAIN-SUFFIX,example.com",
      rule_name: ["custom_apple"],
      rule_url: ["https://example.com/apple.mrs"],
      rule_behavior: ["domain"],
      rule_format: ["mrs"],
      rule_policy: ["apple"],
    });
    assert.match(element("#group-help").textContent, /apple/);
    const targets = element("#policy-targets").children.map(
      (option) => option.value,
    );
    assert.equal(targets.filter((name) => name === "apple").length, 1);
    await element("#form").onsubmit({ preventDefault() {} });
    assert.equal(requests.length, 1);
    assert.deepEqual(requests[0].values.group_rules, {
      apple: ["DOMAIN-SUFFIX,example.com"],
    });
    assert.equal(requests[0].values.custom_rule_providers[0].policy, "apple");
  }
});

test("download, Taiwan media and global automatic targets work in both modes", async () => {
  for (const group_mode of ["simple", "detailed"]) {
    const { element, requests } = page(false, {
      group_mode,
      group_rules: "apple_download: DOMAIN-SUFFIX,updates.example\nbahamut: DOMAIN-SUFFIX,media.example\nall_nodes_auto: DOMAIN-SUFFIX,proxy.example",
    });
    const targets = element("#policy-targets").children.map(option => option.value);
    for (const name of ["apple_download", "bahamut", "all_nodes_auto"]) {
      assert.equal(targets.filter(target => target === name).length, 1);
    }
    await element("#form").onsubmit({ preventDefault() {} });
    assert.equal(requests.length, 1);
    const config = renderConfig(requests[0].values);
    assert.ok(config.rules.includes("DOMAIN-SUFFIX,updates.example,apple_download"));
    assert.ok(config.rules.includes("DOMAIN-SUFFIX,media.example,bahamut"));
    assert.ok(config.rules.includes("DOMAIN-SUFFIX,proxy.example,all_nodes_auto"));
  }
});

test("hidden auto groups have separate help and are valid rule targets", async () => {
  const { element, requests } = page(false, {
    group_rules: "hk_auto: DOMAIN-SUFFIX,example.com",
  });
  const targets = element("#policy-targets").children.map(
    (option) => option.value,
  );
  for (const region of ["hk", "jp", "tw", "sg", "us", "kr", "eu", "others"]) {
    assert.ok(targets.includes(region));
    assert.ok(targets.includes(`${region}_auto`));
    assert.ok(
      element("#auto-group-help").textContent.includes(`${region}_auto`),
    );
  }
  assert.doesNotMatch(element("#group-help").textContent, /_auto/);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 1);
  assert.deepEqual(requests[0].values.group_rules, {
    hk_auto: ["DOMAIN-SUFFIX,example.com"],
  });
});

test("HTML name patterns compile with the browser Unicode-sets flag", () => {
  for (const name of ["wg_name", "rule_name"]) {
    const input = html.match(new RegExp(`name="${name}"[^>]*`))[0];
    const pattern = new RegExp(
      `^(?:${input.match(/pattern="([^"]+)"/)[1]})$`,
      "v",
    );
    assert.ok(pattern.test("office-lan_1"));
    assert.ok(!pattern.test("../invalid"));
  }
});

test("without cards no WG nodes or external providers are submitted", async () => {
  const { element, requests } = page(false);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.wireguard, []);
  assert.deepEqual(requests[0].values.custom_rule_providers, []);
});

test("multiple WG cards retain independent optional fields and route modes", async () => {
  const fields = Object.fromEntries(
    Object.entries(wgFields()).map(([key, values]) => [
      key,
      [...values, ...values],
    ]),
  );
  fields.wg_name = ["office", "home"];
  fields.wg_ip = ["10.7.0.2", ""];
  fields.wg_ipv6 = ["", "fd00:8::2"];
  fields.wg_allowed_ips = ["10.7.0.0/24", "fd00:8::/64"];
  fields.wg_routes_mode = ["auto", "custom"];
  fields.wg_routes = ["", "fd00:8::1/128"];
  fields.wg_preshared_key = ["", Buffer.alloc(32, 3).toString("base64")];
  fields.wg_keepalive = ["25", "0"];
  const { element, requests } = page(false, fields);
  await element("#form").onsubmit({ preventDefault() {} });
  const [office, home] = requests[0].values.wireguard;
  assert.equal(office.routes, undefined);
  assert.deepEqual(home.routes, ["fd00:8::1/128"]);
  assert.equal(home.ip, undefined);
  assert.equal(home.ipv6, "fd00:8::2");
  assert.equal(home["persistent-keepalive"], 0);
  assert.equal(office["pre-shared-key"], undefined);
  assert.equal(home["pre-shared-key"], fields.wg_preshared_key[1]);
});

test("YAML mode disables hidden required controls and bypasses form validation", async () => {
  const { element, requests } = page(
    false,
    wgFields({ wg_name: [""], wg_server: [""] }),
  );
  element("#file-values").value = "wireguard: []\n";
  element("#file-mode").onclick();
  assert.equal(element("#form-editor").disabled, true);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values, "wireguard: []\n");
  element("#form-mode").onclick();
  assert.equal(element("#form-editor").disabled, false);
});

test("changing group mode updates both hints and policy suggestions", () => {
  const { fields, element } = page(false);
  assert.doesNotMatch(element("#group-help").textContent, /telegram/);
  fields.group_mode = "detailed";
  element("#form-editor").onchange();
  assert.match(element("#group-help").textContent, /telegram/);
  assert.ok(
    element("#policy-targets").children.some(
      (option) => option.value === "telegram",
    ),
  );
  fields.group_mode = "simple";
  element("#form-editor").oninput();
  assert.ok(
    !element("#policy-targets").children.some(
      (option) => option.value === "telegram",
    ),
  );
});

test("invalid MRS/classical combination is rejected before a request", async () => {
  const { element, requests } = page(false, {
    rule_name: ["custom_rules"],
    rule_url: ["https://example.com/rules.mrs"],
    rule_behavior: ["classical"],
    rule_format: ["mrs"],
    rule_policy: ["proxy"],
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 0);
  assert.match(element("#status").textContent, /不支持 classical/);
});

test("invalid failover probe controls reveal both collapsed settings panels", () => {
  const { element } = page(false);
  const target = {};
  for (const id of ["#failover-settings", "#failover-probe-settings"])
    element(id).contains = (item) => item === target;
  element("#form").listeners.invalid({ target });
  assert.equal(element("#failover-settings").open, true);
  assert.equal(element("#failover-probe-settings").open, true);
  assert.equal(element("#advanced-settings").open, false);
});

test("subscription rows start with only a URL and collapsed optional fields", async () => {
  const template = html.match(/<template id="provider-template">([\s\S]*?)<\/template>/)[1];
  const visible = template.slice(0, template.indexOf('<details>'));
  assert.match(visible, /name="provider_url" type="url"/);
  assert.doesNotMatch(visible, /name="provider_(?:name|prefix)"/);
  assert.doesNotMatch(template.match(/<details[^>]*>/)[0], /\bopen\b/);
  assert.doesNotMatch(template, /required|secret|localStorage|<select|<textarea/);
  assert.doesNotMatch(html, /name="providers"/);
  const { element, requests } = page(false);
  const cards = element('#provider-entries').children;
  assert.equal(cards.length, 1);
  assert.equal(cards[0].querySelector('details').open, false);
  assert.equal(cards[0].querySelector('[name="provider_name"]').placeholder, 'provider1');
  await element('#form').onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.proxy_providers, []);
});

test("URL-only subscriptions use deterministic names in both group modes", async () => {
  for (const group_mode of ['simple', 'detailed']) {
    const { element, requests } = page(false, {
      group_mode,
      provider_url: [' https://example.com/sub.yaml?token=private ', ''],
    });
    const labels = element('#failover-primary-sources').children;
    assert.deepEqual(labels.map(label => label.children[1].textContent), ['provider1']);
    await element('#form').onsubmit({ preventDefault() {} });
    assert.deepEqual(requests[0].values.proxy_providers, [{
      name: 'provider1', url: 'https://example.com/sub.yaml?token=private',
    }]);
    const config = renderConfig(requests[0].values);
    assert.equal(config['proxy-providers'].provider1.url, 'https://example.com/sub.yaml?token=private');
    assert.equal(config['proxy-providers'].provider1.override['additional-prefix'], 'provider1 | ');
  }
});

test("expanded optional subscription name and prefix normalize without losing URL characters", async () => {
  const { element, requests } = page(false);
  const card = element('#provider-entries').children[0];
  card.querySelector('details').open = true;
  card.querySelector('[name="provider_url"]').value = ' https://example.com/sub?token=a|b ';
  card.querySelector('[name="provider_name"]').value = ' custom ';
  card.querySelector('[name="provider_prefix"]').value = ' Home ';
  element('#form-editor').oninput();
  assert.equal(element('#failover-primary-sources').children[0].children[1].textContent, 'custom');
  card.querySelector('details').open = false;
  await element('#form').onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.proxy_providers, [{
    name: 'custom', url: 'https://example.com/sub?token=a|b', prefix: 'Home',
  }]);
});

test("partial subscription rows and invalid URLs fail clearly before generation and allow retry", async () => {
  for (const invalid of [
    { provider_name: ['custom'] },
    { provider_prefix: ['Home'] },
    { provider_url: ['   '], provider_prefix: ['Home'] },
    ...['file:///bad', 'ftp://example.com/sub', 'not-a-url', 'https://'].map(url => ({ provider_url: [url] })),
  ]) {
    const { element, requests, fields } = page(false, invalid);
    await element('#form').onsubmit({ preventDefault() {} });
    assert.equal(requests.length, 0);
    assert.match(element('#status').textContent, /订阅第 1 项 URL/);
    assert.equal(element('#status').hidden, false);
    fields.provider_url[0] = 'https://example.com/fixed';
    await element('#form').onsubmit({ preventDefault() {} });
    assert.equal(requests.length, 1);
    assert.equal(element('#status').hidden, true);
  }
});

test("adding and removing URL rows preserves names and selected group/failover sources", async () => {
  const { context, element, requests, fields } = page(false, { failover_enabled: 'on' });
  const container = element('#provider-entries'), add = element('#add-provider');
  const remove = card => container.onclick({ target: {
    matches: selector => selector === '[data-remove]', closest: () => card,
  } });
  for (let i = 0; i < 2; i++) add.onclick();
  assert.equal(container.children.length, 3);
  assert.equal(container.children[2].querySelector('[name="provider_url"]').focused, true);
  fields.provider_url = ['https://example.com/unused', 'https://example.com/airport', 'https://example.com/own'];
  element('#form-editor').oninput();
  const primary = element('#failover-primary-sources'), backup = element('#failover-backup-sources');
  primary.children[1].children[0].checked = true;
  backup.children[2].children[0].checked = true;
  for (const list of [primary, backup]) list.querySelectorAll = () => list.children.map(label => label.children[0]).filter(input => input.checked);
  // Render the real group choices and preserve their selection across removal.
  const sources = { children: [], replaceChildren(...children) { this.children = children; } };
  const group = {
    dataset: {},
    querySelector: selector => selector.includes('subscription_group_id') ? { value: '1' } : sources,
    querySelectorAll: () => sources.children.flatMap(label => label.children || []).filter(input => input.checked),
  };
  element('#subscription-group-entries').querySelectorAll = () => [group];
  context.updateSubscriptionSources(new context.FormData());
  sources.children[1].children[0].checked = true;
  remove(container.children[0]);
  assert.deepEqual(fields.provider_id, ['2', '3']);
  assert.equal(primary.children[0].children[0].checked, true);
  assert.equal(backup.children[1].children[0].checked, true);
  assert.equal(sources.children[0].children[0].checked, true);
  assert.deepEqual(sources.children.map(label => label.children[1].textContent), ['provider2', 'provider3']);
  add.onclick();
  assert.deepEqual(fields.provider_id, ['2', '3', '4']);
  fields.failover_primary = ['provider2']; fields.failover_backup = ['provider3'];
  fields.subscription_group_id = ['1']; fields.subscription_group_name = ['my_proxy'];
  fields.subscription_group_sources_1 = ['provider2'];
  await element('#form').onsubmit({ preventDefault() {} });
  const values = requests[0].values;
  assert.deepEqual(values.proxy_providers.map(provider => provider.name), ['provider2', 'provider3']);
  const groups = renderConfig(values)['proxy-groups'];
  assert.deepEqual(groups.find(group => group.name === 'my_proxy').use, ['provider2']);
  assert.deepEqual(groups.find(group => group.name === 'failover_primary').use, ['provider2']);
  assert.deepEqual(groups.find(group => group.name === 'failover_backup').use, ['provider3']);
  fields.failover_enabled = ''; fields.subscription_group_name = [];
  while (container.children.length) remove(container.children[0]);
  await element('#form').onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[1].values.proxy_providers, []);
  add.onclick();
  assert.deepEqual(fields.provider_id, ['5']);
});

test("failover is opt-in and only an enabled group appears in rule targets", async () => {
  const { element, requests } = page(false, { failover_interval: "invalid" });
  assert.equal(element("#failover-options").disabled, true);
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests[0].values.failover, undefined);
  assert.ok(
    !element("#policy-targets").children.some(
      (option) => option.value === "failover",
    ),
  );
});

test("failover form renders separate airport and self-hosted pools end to end", async () => {
  const { element, requests } = page(false, {
    provider_name: ['airport', 'airport', 'own'],
    provider_url: ['https://example.com/a.yaml', 'https://example.com/b.yaml', 'https://example.com/own.yaml'],
    failover_enabled: "on",
    failover_primary: ["airport"],
    failover_backup: ["own"],
    group_rules: "failover: DOMAIN-SUFFIX,example.net",
  });
  assert.equal(element("#failover-options").disabled, false);
  assert.equal(element("#failover-primary-sources").children.length, 2);
  assert.ok(
    element("#policy-targets").children.some(
      (option) => option.value === "failover",
    ),
  );
  assert.ok(
    !element("#subscription-group-targets").children.some(
      (option) => option.value === "failover",
    ),
  );
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 1);
  const values = requests[0].values;
  assert.deepEqual(values.failover.primary, ["airport"]);
  assert.deepEqual(values.failover.backup, ["own"]);
  assert.equal(values.failover.interval, 30);
  assert.equal(values.failover.expected_status, 204);
  const config = renderConfig(values);
  const groups = Object.fromEntries(
    config["proxy-groups"].map((group) => [group.name, group]),
  );
  assert.deepEqual(groups.failover.proxies, [
    "failover_primary",
    "failover_backup",
  ]);
  assert.deepEqual(groups.failover_primary.use, ["airport", "airport__2"]);
  assert.deepEqual(groups.failover_backup.use, ["own"]);
  assert.ok(config.rules.includes("DOMAIN-SUFFIX,example.net,failover"));
});

test("invalid failover choices fail before sending a generation request", async () => {
  const base = {
    provider_name: ['airport', 'own'],
    provider_url: ['https://example.com/a', 'https://example.com/b'],
    failover_enabled: "on",
    failover_primary: ["airport"],
    failover_backup: ["own"],
  };
  for (const invalid of [
    { failover_primary: [] },
    { failover_backup: [] },
    { failover_backup: ["airport"] },
    { failover_backup: ["missing"] },
    { failover_interval: "0" },
    { failover_status: "600" },
    { failover_url: "file:///bad" },
    {
      subscription_group_name: ["failover"],
      subscription_group_id: ["1"],
      subscription_group_sources_1: ["airport"],
    },
  ]) {
    const { element, requests } = page(false, { ...base, ...invalid });
    await element("#form").onsubmit({ preventDefault() {} });
    assert.equal(requests.length, 0);
    assert.equal(element("#status").hidden, false);
  }
});

test("failover source labels are safe and refresh preserves independent selections", () => {
  const { element, fields } = page(false, {
    provider_name: ['airport', '<img src=x>'],
    provider_url: ['https://example.com/a', 'https://example.com/b'],
  });
  const primary = element("#failover-primary-sources"),
    backup = element("#failover-backup-sources");
  assert.equal(backup.children[1].children[1].textContent, "<img src=x>");
  assert.equal(backup.children[1].innerHTML, undefined);
  primary.children[0].children[0].checked = true;
  backup.children[1].children[0].checked = true;
  primary.querySelectorAll = () =>
    primary.children
      .map((label) => label.children[0])
      .filter((input) => input.checked);
  backup.querySelectorAll = () =>
    backup.children
      .map((label) => label.children[0])
      .filter((input) => input.checked);
  const previous = primary.children;
  element("#form-editor").oninput();
  assert.equal(primary.children, previous);
  fields.provider_name.push('new');
  fields.provider_url.push('https://example.com/c');
  element("#form-editor").oninput();
  assert.equal(primary.children[0].children[0].checked, true);
  assert.equal(backup.children[1].children[0].checked, true);
  assert.equal(primary.children[1].children[0].checked, false);
});

function renderConfig(values) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "mihomo-form-test-"));
  try {
    const input = path.join(directory, "values.json");
    const output = path.join(directory, "config.yaml");
    fs.writeFileSync(
      input,
      JSON.stringify({ ...values, web_secret: "form-test-only" }),
    );
    const rendered = spawnSync(
      "ruby",
      ["generate_mihomo_config.rb", "--values", input, "--output", output],
      {
        cwd: path.join(__dirname, ".."),
        encoding: "utf8",
        timeout: 15000,
      },
    );
    assert.equal(rendered.status, 0, rendered.stderr);
    const parsed = spawnSync(
      "ruby",
      [
        "-rpsych",
        "-rjson",
        "-e",
        "puts JSON.generate(Psych.safe_load(File.read(ARGV[0]), aliases: true))",
        output,
      ],
      { encoding: "utf8", timeout: 15000 },
    );
    assert.equal(parsed.status, 0, parsed.stderr);
    return JSON.parse(parsed.stdout);
  } finally {
    fs.rmSync(directory, { recursive: true, force: true });
  }
}

test("suggested built-in groups exactly match generated groups in both modes", async () => {
  for (const group_mode of ["simple", "detailed"]) {
    const { element, requests } = page(false, { group_mode });
    await element("#form").onsubmit({ preventDefault() {} });
    const config = renderConfig(requests[0].values);
    const suggested = element("#policy-targets")
      .children.map((option) => option.value)
      .filter((name) => !["DIRECT", "REJECT"].includes(name));
    assert.deepEqual(
      suggested.sort(),
      config["proxy-groups"].map((group) => group.name).sort(),
    );
  }
});

test("hidden_groups input parses comma and whitespace lists and hides matching groups", async () => {
  const { element, requests } = page(false, {
    hidden_groups: "download, adult，bahamut kr\neu download",
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.hidden_groups, [
    "download",
    "adult",
    "bahamut",
    "kr",
    "eu",
  ]);
  const config = renderConfig(requests[0].values);
  for (const name of ["download", "adult", "bahamut", "kr", "eu"]) {
    const group = config["proxy-groups"].find((item) => item.name === name);
    assert.equal(group.hidden, true, `${name} should be hidden`);
  }
});

test("subscription checkbox choices deduplicate names, render safe text and preserve selections", () => {
  const { context, element, fields } = page(false, {
    provider_name: ['main', 'main', '<img src=x>'],
    provider_url: ['https://example.com/one', 'https://example.com/two', 'https://example.com/safe'],
  });
  const sources = {
    children: [],
    replaceChildren(...children) {
      this.children = children;
    },
  };
  const card = {
    dataset: {},
    querySelector(selector) {
      return selector === '[name="subscription_group_id"]'
        ? { value: "7" }
        : sources;
    },
    querySelectorAll() {
      return sources.children
        .map((label) => label.children[0])
        .filter((input) => input.checked);
    },
  };
  element("#subscription-group-entries").querySelectorAll = () => [card];
  context.document.createElement = (tag) => ({
    tag,
    children: [],
    append(...children) {
      this.children.push(...children);
    },
  });
  const refresh = () =>
    context.updateSubscriptionSources(new context.FormData());
  refresh();
  assert.deepEqual(
    sources.children.map((label) => label.children[0].value),
    ["main", "<img src=x>"],
  );
  assert.equal(sources.children[1].children[1].textContent, "<img src=x>");
  assert.equal(
    sources.children[0].children[0].name,
    "subscription_group_sources_7",
  );
  assert.ok(
    sources.children.every((label) => !Object.hasOwn(label, "innerHTML")),
  );
  const original = sources.children[0];
  original.children[0].checked = true;
  refresh();
  assert.equal(
    sources.children[0],
    original,
    "unchanged sources must not replace focused checkbox DOM",
  );
  fields.provider_name.push('backup');
  fields.provider_url.push('https://example.com/backup');
  refresh();
  assert.equal(sources.children[0].children[0].checked, true);
  assert.equal(sources.children[2].children[0].checked, false);
  fields.provider_name = ['backup'];
  fields.provider_url = ['https://example.com/backup'];
  refresh();
  assert.deepEqual(
    sources.children.map((label) => label.children[0].value),
    ["backup"],
  );
});

test("checked subscription sources join my_proxy or a new group without editing YAML", async () => {
  const { element, requests } = page(false, {
    provider_name: ['main', 'main', 'backup'],
    provider_url: ['https://example.com/one.yaml', 'https://example.com/two.yaml', 'https://example.com/backup.yaml'],
    subscription_group_id: ["1", "2"],
    subscription_group_name: ["my_proxy", "combined"],
    subscription_group_sources_1: ["main"],
    subscription_group_sources_2: ["main", "backup"],
    group_rules: "combined: DOMAIN-SUFFIX,group.example",
  });
  assert.match(html, /把订阅节点加入指定分组/);
  assert.match(html, /data-select-all/);
  assert.ok(
    element("#subscription-group-targets").children.some(
      (option) => option.value === "my_proxy",
    ),
  );
  assert.ok(
    element("#policy-targets").children.some(
      (option) => option.value === "combined",
    ),
  );
  await element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.group_providers, {
    my_proxy: ["main"],
    combined: ["main", "backup"],
  });
  const config = renderConfig(requests[0].values);
  const mine = config["proxy-groups"].find(
    (group) => group.name === "my_proxy",
  );
  assert.deepEqual(mine.use, ["main", "main__2"]);
  assert.deepEqual(mine.proxies, []);
  assert.deepEqual(
    config["proxy-groups"].find((group) => group.name === "combined").use,
    ["main", "main__2", "backup"],
  );
  assert.ok(
    config["proxy-groups"]
      .find((group) => group.name === "final")
      .proxies.includes("combined"),
  );
  assert.ok(config.rules.includes("DOMAIN-SUFFIX,group.example,combined"));
});

test("subscription cards targeting the same group combine their checkbox selections", async () => {
  const { element, requests } = page(false, {
    provider_name: ['a', 'b'],
    provider_url: ['https://example.com/a', 'https://example.com/b'],
    subscription_group_id: ["1", "3"],
    subscription_group_name: ["my_proxy", "my_proxy"],
    subscription_group_sources_1: ["a"],
    subscription_group_sources_3: ["a", "b"],
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.deepEqual(requests[0].values.group_providers, {
    my_proxy: ["a", "b"],
  });
});

test("empty or stale subscription selections fail before sending a request", async () => {
  for (const selected of [[], ["removed"]]) {
    const { element, requests } = page(false, {
      provider_name: ['main'],
      provider_url: ['https://example.com/a'],
      subscription_group_id: ["1"],
      subscription_group_name: ["my_proxy"],
      subscription_group_sources_1: selected,
    });
    await element("#form").onsubmit({ preventDefault() {} });
    assert.equal(requests.length, 0);
    assert.match(element("#status").textContent, /勾选至少一个当前订阅/);
  }
});

test("custom group names are dictionary keys rather than JavaScript prototypes", async () => {
  const { element, requests } = page(false, {
    provider_name: ['main'],
    provider_url: ['https://example.com/a'],
    subscription_group_id: ["1"],
    subscription_group_name: ["__proto__"],
    subscription_group_sources_1: ["main"],
    group_rules: "__proto__: DOMAIN-SUFFIX,safe.example",
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 1);
  assert.equal(
    Object.hasOwn(requests[0].values.group_providers, "__proto__"),
    true,
  );
  assert.deepEqual(requests[0].values.group_rules.__proto__, [
    "DOMAIN-SUFFIX,safe.example",
  ]);
});

test("same-name subscription rows merge every source and deduplicate exact repeats end to end", async () => {
  const { element, requests } = page(false, {
    provider_name: ['main', 'main', 'main'],
    provider_url: ['https://example.com/one.yaml', 'https://example.com/two.yaml', 'https://example.com/one.yaml'],
    provider_prefix: ['', 'Second', ''],
  });
  await element("#form").onsubmit({ preventDefault() {} });
  assert.equal(requests.length, 1);
  // Keep form and YAML/API semantics in the shared generator, not in the UI.
  assert.equal(requests[0].values.proxy_providers.length, 3);
  const config = renderConfig(requests[0].values);
  assert.deepEqual(Object.keys(config["proxy-providers"]), ["main", "main__2"]);
  assert.deepEqual(
    Object.values(config["proxy-providers"]).map((provider) => provider.url),
    ["https://example.com/one.yaml", "https://example.com/two.yaml"],
  );
  for (const name of ["all_nodes", "hk", "hk_auto", "others", "others_auto"]) {
    assert.deepEqual(
      config["proxy-groups"].find((group) => group.name === name).use,
      ["main", "main__2"],
    );
  }
  assert.equal(
    config["proxy-providers"].main.override["additional-prefix"],
    "main | ",
  );
  assert.equal(
    config["proxy-providers"].main__2.override["additional-prefix"],
    "Second | ",
  );
});

test("combined form values render WG, external provider and selected rules end to end", async () => {
  const { element, requests } = page(true, {
    ...wgFields(),
    group_rules: "wg_office: DOMAIN-SUFFIX,files.office.internal",
    proxy_rules: "DOMAIN-SUFFIX,proxy.example",
    direct_rules: "DOMAIN-SUFFIX,direct.example",
    rule_name: ["custom_lan"],
    rule_url: ["https://example.com/lan.txt"],
    rule_behavior: ["ipcidr"],
    rule_format: ["text"],
    rule_policy: ["wg_office"],
    rule_no_resolve: ["no-resolve"],
  });
  await element("#form").onsubmit({ preventDefault() {} });
  const config = renderConfig(requests[0].values);
  const node = config.proxies.find((proxy) => proxy.name === "wg_office_node");
  assert.equal(node["ip-version"], "ipv6-prefer");
  assert.equal(node["persistent-keepalive"], 25);
  assert.equal(config.experimental["dialer-ip4p-convert"], true);
  assert.deepEqual(
    config["proxy-groups"].find((group) => group.name === "wg_office").proxies,
    ["wg_office_node", "REJECT"],
  );
  assert.ok(
    !config["proxy-groups"]
      .find((group) => group.name === "my_proxy")
      .proxies.includes("wg_office_node"),
  );
  assert.equal(
    config["rule-providers"].custom_lan.url,
    "https://example.com/lan.txt",
  );
  assert.equal(config["rule-providers"].custom_lan.proxy, "DIRECT");
  assert.equal(config["rule-providers"].custom_lan.interval, 86400);
  for (const rule of [
    "DOMAIN-SUFFIX,proxy.example,proxy",
    "DOMAIN-SUFFIX,direct.example,DIRECT",
    "DOMAIN-SUFFIX,files.office.internal,wg_office",
    "IP-CIDR,10.7.0.0/24,wg_office,no-resolve",
    "RULE-SET,custom_lan,wg_office,no-resolve",
  ])
    assert.ok(config.rules.includes(rule), rule);
});
