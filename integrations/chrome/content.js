// Only injected into the owner's explicitly approved top-frame tab.
// No key events, form values, DOM text, clipboard, passwords or selectors.
(() => {
  if (globalThis.__jarvisStop) return;
  const abort = new AbortController(), ids = new WeakMap();
  const options = {capture: true, passive: true, signal: abort.signal};
  let lastScroll = 0;
  function send(operation, target) {
    if (!(target instanceof Element)) return;
    if (target.closest('input, textarea, select, [contenteditable], [role="textbox"], [role="dialog"], [data-private]')) return;
    if (!ids.has(target)) ids.set(target, crypto.randomUUID());
    chrome.runtime.sendMessage({type: 'interaction', operation, target: ids.get(target)}).catch(() => {});
  }
  document.addEventListener('click', e => { if (e.isTrusted) send('invoke', e.target); }, options);
  document.addEventListener('scroll', e => {
    if (e.isTrusted && Date.now() - lastScroll > 250) {
      lastScroll = Date.now(); send('scroll', e.target instanceof Element ? e.target : document.documentElement);
    }
  }, options);
  function stop() { abort.abort(); chrome.runtime.onMessage.removeListener(listener); delete globalThis.__jarvisStop; }
  function listener(msg) { if (msg?.type === 'jarvis-stop') stop(); }
  globalThis.__jarvisStop = stop;
  chrome.runtime.onMessage.addListener(listener);
})();
