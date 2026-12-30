// Browser-local generator bridge for GitHub Pages static deployments.
// Runs Ruby WASM inside a dedicated Web Worker so UI stays responsive and zero user data is uploaded.
(function (root) {
  let worker = null;
  let ready = false;
  let seq = 0;
  const pending = new Map();

  function ensureWorker() {
    if (worker) return worker;
    worker = new Worker('./assets/pages/ruby-worker.js');
    worker.onmessage = event => {
      const msg = event.data || {};
      if (msg.type === 'status') {
        if (msg.phase === 'ready') ready = true;
        return;
      }
      const task = pending.get(msg.id);
      if (!task) return;
      pending.delete(msg.id);
      if (msg.ok) task.resolve(msg.result);
      else task.reject(new Error(msg.error || '生成失败'));
    };
    worker.onerror = event => {
      const err = new Error(event?.message || '本地渲染引擎异常，请刷新页面重试');
      for (const task of pending.values()) task.reject(err);
      pending.clear();
      worker?.terminate();
      worker = null;
      ready = false;
    };
    return worker;
  }

  function callWorker(payload) {
    const w = ensureWorker();
    const id = ++seq;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      w.postMessage({ id, ...payload });
    });
  }

  root.MihomoStaticGenerator = {
    isReady() {
      return ready;
    },
    warmup() {
      return callWorker({ type: 'warmup' }).catch(() => {});
    },
    async generate(values, onProgress) {
      if (!ready) {
        onProgress?.('正在加载本地引擎…');
        await callWorker({ type: 'warmup' });
      }
      onProgress?.('生成中…');
      return callWorker({ type: 'generate', values });
    }
  };
})(typeof globalThis !== 'undefined' ? globalThis : this);
