/* eslint-env worker */
// Runs the exact Ruby generator (generate_mihomo_config.rb + config-template.yaml.erb)
// completely locally inside a WASI WebAssembly sandbox on GitHub Pages.
// Zero user data ever leaves the browser.

importScripts('./ruby-browser.umd.js');

let vmPromise = null;

async function compileWasm(url) {
  const response = await fetch(url);
  if (!response.ok) {
    throw new Error(`无法加载本地渲染引擎 (${response.status})`);
  }
  if (typeof WebAssembly.compileStreaming === 'function') {
    try {
      return await WebAssembly.compileStreaming(response.clone());
    } catch {
      // Fallback when static host does not send application/wasm Content-Type.
    }
  }
  const bytes = await response.arrayBuffer();
  return WebAssembly.compile(bytes);
}

function utf8ToBase64(str) {
  const bytes = new TextEncoder().encode(String(str || ''));
  let bin = '';
  for (let i = 0; i < bytes.length; i += 0x8000) {
    bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  }
  return btoa(bin);
}

async function initVm() {
  self.postMessage({ type: 'status', phase: 'loading' });
  const [wasmModule, sources] = await Promise.all([
    compileWasm('./ruby+stdlib.wasm'),
    fetch('./ruby-sources.json').then(r => {
      if (!r.ok) throw new Error(`无法加载配置模板 (${r.status})`);
      return r.json();
    })
  ]);

  const runtime = self['ruby-wasm-wasi'];
  if (!runtime || typeof runtime.DefaultRubyVM !== 'function') {
    throw new Error('Ruby WASM 运行时加载失败');
  }
  const { vm } = await runtime.DefaultRubyVM(wasmModule);

  // Strip local require_relative lines because all Ruby sources are evaluated in-memory.
  const generatorSource = String(sources.generator || '')
    .replace(/^require_relative\s+['"]lib\/(?:wireguard_config|failover_config)['"].*$/gm, '# loaded in memory');

  vm.eval(`
# WASI sandbox has no network socket extension, but stdlib ipaddr.rb only needs
# Socket::AF_* integer constants for IPv4/IPv6 CIDR parsing.
unless defined?(Socket)
  module Socket
    AF_UNSPEC = 0
    AF_INET = 2
    AF_INET6 = 10
  end
  $LOADED_FEATURES << 'socket' << 'socket.rb' << 'socket.so'
end
require 'json'
require 'stringio'
`);
  vm.eval(sources.wireguard);
  vm.eval(sources.failover);
  vm.eval(generatorSource);

  const templateB64 = utf8ToBase64(sources.template || '');
  vm.eval(`
require 'base64'
MIHOMO_TEMPLATE_TEXT = Base64.decode64('${templateB64}').force_encoding(Encoding::UTF_8)

def mihomo_static_generate(input_b64)
  payload = JSON.parse(Base64.decode64(input_b64).force_encoding(Encoding::UTF_8))
  raw = payload['values']
  values_yaml =
    if raw.is_a?(Hash)
      Psych.dump(raw)
    elsif raw.is_a?(String)
      raw
    else
      return JSON.generate('error' => '请求参数无效：values 必须是对象或 YAML 文本')
    end
  return JSON.generate('error' => '配置内容不能为空') if values_yaml.strip.empty?
  return JSON.generate('error' => '配置内容过大（上限 1 MB）') if values_yaml.bytesize > 1_048_576

  captured = StringIO.new
  original_stderr = $stderr
  $stderr = captured
  begin
    parsed = load_yaml_string(values_yaml, 'values.yaml')
    output, = render_mihomo_config(parsed, MIHOMO_TEMPLATE_TEXT)
    return JSON.generate('error' => '生成的配置过大') if output.bytesize > 2_097_152

    JSON.generate('config' => output, 'source' => values_yaml, 'message' => '生成成功')
  rescue SystemExit
    detail = captured.string.lines.map(&:strip).reject(&:empty?).join("\\n")
    JSON.generate('error' => (detail.empty? ? '生成失败，请检查配置参数' : "生成失败：\\n#{detail}"))
  rescue StandardError => e
    detail = captured.string.lines.map(&:strip).reject(&:empty?).join("\\n")
    msg = detail.empty? ? e.message : detail
    JSON.generate('error' => "生成失败：\\n#{msg}")
  ensure
    $stderr = original_stderr
  end
end
`);

  self.postMessage({ type: 'status', phase: 'ready' });
  return vm;
}

function getVm() {
  if (!vmPromise) {
    vmPromise = initVm().catch(err => {
      vmPromise = null;
      throw err;
    });
  }
  return vmPromise;
}

self.onmessage = async event => {
  const { id, type, values } = event.data || {};
  try {
    if (type === 'warmup') {
      await getVm();
      self.postMessage({ id, ok: true });
      return;
    }
    if (type === 'generate') {
      const vm = await getVm();
      const inputB64 = utf8ToBase64(JSON.stringify({ values }));
      const rawResult = vm.eval(`mihomo_static_generate('${inputB64}')`).toString();
      const parsed = JSON.parse(rawResult);
      if (parsed.error) {
        self.postMessage({ id, ok: false, error: parsed.error });
      } else {
        self.postMessage({ id, ok: true, result: parsed });
      }
    }
  } catch (error) {
    self.postMessage({ id, ok: false, error: error?.message || String(error) });
  }
};
