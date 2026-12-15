// Portable regression for the actual shipped hook; no browser data or server.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

let hook;
let next = 0;
const pending = new Map();
const listeners = new Map();
const events = [];
const document = {
  visibilityState: "visible",
  querySelector: () => ({content: "fixture"}),
  addEventListener: (name, fn) => listeners.set(name, fn),
  removeEventListener: name => listeners.delete(name),
};
const window = {
  addEventListener: (name, fn) => listeners.set(name, fn),
  removeEventListener: name => listeners.delete(name),
  location: {reload() { events.push({name: "reload"}); }},
};
function queue(fn) { pending.set(++next, fn); return next; }
function cancel(id) { pending.delete(id); }
function flush() {
  while (pending.size) {
    const [id, fn] = pending.entries().next().value;
    pending.delete(id);
    fn();
  }
}
vm.runInNewContext(fs.readFileSync(path.join(__dirname,
  "../examples/desktop/priv/static/dashboard.js"), "utf8"), {
  document, window, Phoenix: {Socket: {}},
  LiveView: {LiveSocket: class {
    constructor(_path, _socket, opts) { hook = opts.hooks.ActivityLabRevision; }
    connect() {}
  }},
  setTimeout: queue, clearTimeout: cancel,
  requestAnimationFrame: queue, cancelAnimationFrame: cancel,
});
let view = null;
const el = {
  dataset: {}, isConnected: true, hidden: false,
  querySelector: () => view,
  replaceChildren() { view = null; },
};
const client = Object.assign({el, pushEvent(name, data) {
  events.push({name, data: JSON.parse(JSON.stringify(data))});
}}, hook);
function frame(id, revision, publication) {
  el.dataset.frame = id;
  view = {hidden: false, dataset: {run: "run", revision: String(revision)},
    querySelector: () => publication ? {dataset: {publication}} : null};
  client.updated();
}
client.mounted();
flush();
assert.deepEqual(events, [{name: "lab_visibility", data: {visible: true}}]);
frame("f1", 10, null);
client.updated();
flush();
assert.deepEqual(events.at(-1), {name: "rendered", data: {
  run: "run", frame: "f1", revision: 10, publication: null,
}});
client.updated(); flush();
assert.equal(events.length, 2);
frame("f2", 20, "p1");
document.visibilityState = "hidden";
listeners.get("visibilitychange")();
flush();
assert.equal(view.hidden, true);
assert.deepEqual(events.at(-1), {name: "lab_visibility", data: {visible: false}});
assert.equal(events.length, 3);
document.visibilityState = "visible";
listeners.get("visibilitychange")();
flush();
assert.equal(events.length, 4); // never acknowledge the hidden old view
// A coalesced patch may reuse the old locally hidden DOM node.
el.dataset.frame = "f3";
view.dataset.revision = "23";
view.querySelector = () => ({dataset: {publication: "p2"}});
client.updated();
assert.equal(view.hidden, false);
flush();
assert.deepEqual(events.at(-1), {name: "rendered", data: {
  run: "run", frame: "f3", revision: 23, publication: "p2",
}});
frame("f4", 24, "p3");
client.disconnected(); flush();
assert.equal(el.hidden, true);
assert.equal(view, null);
assert.equal(events.length, 5);
client.reconnected();
assert.deepEqual(events.at(-1), {name: "reload"});
client.destroyed();
assert.equal(listeners.size, 0);
console.log("PASS: Activity Lab hook visibility, exact publication, coalescing and disconnect");
