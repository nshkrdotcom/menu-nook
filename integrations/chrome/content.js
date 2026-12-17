// Only injected into the owner's explicitly approved top-frame tab.
// Document grants cover only one visible, explicitly marked plain-text element.
(() => {
  if (globalThis.__jarvisStop) return;
  const abort = new AbortController(), ids = new WeakMap();
  const options = {capture: true, passive: true, signal: abort.signal};
  let lastScroll = 0, interaction = false, observer, timer;
  function send(operation, target) {
    if (!interaction || !(target instanceof Element)) return;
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
  function stop() { observer?.disconnect(); clearTimeout(timer); abort.abort(); chrome.runtime.onMessage.removeListener(listener); delete globalThis.__jarvisStop; }
  function listener(msg) {
    if (msg?.type === 'jarvis-stop') return stop();
    if (msg?.type !== 'jarvis-start' || msg.origin !== location.origin || window !== top) return;
    interaction = msg.interaction === true;
    if (!msg.documents || observer) return;
    const matches = document.querySelectorAll('pre[data-jarvis-document]');
    if (matches.length !== 1) return;
    const element = matches[0];
    let previous;
    function snapshot() {
      if (!element.isConnected || !element.matches('pre[data-jarvis-document]') ||
          element.childElementCount || element.closest('[data-private],form,[contenteditable],[role="dialog"],[hidden]') ||
          !element.checkVisibility({visibilityProperty:true,opacityProperty:true})) return;
      const text = element.textContent;
      if (previous === text || new TextEncoder().encode(text).length > 16384) return;
      previous = text;
      chrome.runtime.sendMessage({type:'document',text}).catch(stop);
    }
    observer = new MutationObserver(() => { clearTimeout(timer); timer = setTimeout(snapshot, 500); });
    observer.observe(element,{childList:true,characterData:true,subtree:true});
    snapshot();
  }
  globalThis.__jarvisStop = stop;
  chrome.runtime.onMessage.addListener(listener);
})();
