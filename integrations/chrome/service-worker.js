// Deliberately no automatic activation or session restore. The local native
// host must approve the exact enrollment; disconnect clears the visible arm.
let selected = null;
const host = 'com.menunook.jarvis_workstation';
function safeUrl(raw) {
  try {
    const u = new URL(raw);
    if (!['https:', 'http:'].includes(u.protocol) || u.username || u.password) return null;
    u.search = ''; u.hash = '';
    return u.href.length <= 2048 ? u.href : null;
  } catch { return null; }
}
function stop() {
  const old = selected; selected = null;
  if (!old) return;
  chrome.action.setBadgeText({tabId: old.tab, text: ''}).catch(() => {});
  try { old.port.disconnect(); } catch {}
  chrome.tabs.sendMessage(old.tab, {type: 'jarvis-stop'}).catch(() => {});
}
function propose(operation, tab, document, rawUrl) {
  const url = safeUrl(rawUrl), s = selected;
  if (!s || !s.approved || tab !== s.tab || !url || new URL(url).origin !== s.origin) return;
  // Not canonical evidence: host binds and validates before any retention.
  try { s.port.postMessage({version: 1, type: 'navigation', operation,
    id: crypto.randomUUID().replaceAll('-', ''), occurred_us: Date.now() * 1000,
    document: document || s.document, tab: String(tab), url}); }
  catch { stop(); }
}
chrome.action.onClicked.addListener(async tab => {
  if (selected) { stop(); return; }
  if (tab.incognito || !Number.isInteger(tab.id)) return;
  const url = safeUrl(tab.url);
  if (!url) return;
  let port;
  try { port = chrome.runtime.connectNative(host); } catch { return; }
  const s = {tab: tab.id, origin: new URL(url).origin, document: crypto.randomUUID(), port, approved: false};
  selected = s;
  port.onDisconnect.addListener(() => { if (selected === s) stop(); });
  port.onMessage.addListener(async msg => {
    if (selected !== s) return;
    if (msg?.type === 'revoked') { stop(); return; }
    if (msg?.type !== 'approved' || msg.origin !== s.origin || s.approved) return;
    s.approved = true;
    s.interaction = msg.interaction === true;
    s.documents = msg.document === true;
    await chrome.action.setBadgeText({tabId: s.tab, text: 'REC'});
    propose('activate', s.tab, s.document, url);
    await inject(s);
  });
  try { port.postMessage({version: 1, type: 'request-enrollment', origin: s.origin, tab: String(s.tab)}); }
  catch { stop(); }
});
chrome.webNavigation.onCommitted.addListener(d => {
  if (d.frameId !== 0 || !selected || d.tabId !== selected.tab) return;
  const url = safeUrl(d.url);
  if (!url || new URL(url).origin !== selected.origin) { stop(); return; }
  selected.document = d.documentId || crypto.randomUUID();
  propose('commit', d.tabId, selected.document, url);
  // activeTab grant may have been lost: never silently extend permissions.
  if (selected.approved) inject(selected);
});
chrome.webNavigation.onHistoryStateUpdated.addListener(d => {
  if (d.frameId === 0) propose('history_state', d.tabId, d.documentId, d.url);
});
chrome.tabs.onRemoved.addListener(tab => { if (selected?.tab === tab) stop(); });
async function inject(s) {
  if (!s.documents && !s.interaction) return;
  try {
    await chrome.scripting.executeScript({target: {tabId: s.tab}, files: ['content.js']});
    if (selected === s) await chrome.tabs.sendMessage(s.tab, {
      type:'jarvis-start', origin:s.origin, documents:s.documents, interaction:s.interaction
    }, {frameId:0});
  } catch { if (selected === s) stop(); }
}
chrome.runtime.onMessage.addListener((msg, sender) => {
  const s = selected;
  if (!s?.approved || sender.tab?.incognito || sender.tab?.id !== s.tab || sender.frameId !== 0) return;
  const url = safeUrl(sender.url);
  if (!url || new URL(url).origin !== s.origin) return;
  const document = s.document;
  try {
    if (msg?.type === 'document' && s.documents && typeof msg.text === 'string' &&
        new TextEncoder().encode(msg.text).length <= 16384) {
      s.port.postMessage({type:'document',document,text:msg.text});
    } else if (msg?.type === 'interaction' && s.interaction && ['invoke','scroll'].includes(msg.operation) &&
        typeof msg.target === 'string' && /^[0-9a-f-]{36}$/.test(msg.target)) {
      s.port.postMessage({type:'interaction',operation:msg.operation,document,target:msg.target});
    }
  } catch { stop(); }
});
