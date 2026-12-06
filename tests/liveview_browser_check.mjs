import assert from "node:assert/strict";
import { setTimeout as sleep } from "node:timers/promises";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const debugPort = Number(process.argv[2]);
const dashboardUrl = process.argv[3];
const tabs = await (await fetch("http://127.0.0.1:" + debugPort + "/json/list")).json();
const tab = tabs.find(({url}) => url === "about:blank");
assert(tab, "No isolated Edge test tab");
const socket = new WebSocket(tab.webSocketDebuggerUrl);
await new Promise(resolve => socket.addEventListener("open", resolve, {once: true}));
let id = 0;
const requests = new Map();
const errors = [];
socket.addEventListener("message", ({data}) => {
  const message = JSON.parse(data);
  if (message.id) requests.get(message.id)?.(message.result ?? message.error);
  if (message.method === "Runtime.exceptionThrown") errors.push(message.params.exceptionDetails.text);
  if (message.method === "Log.entryAdded" && message.params.entry.level === "error") errors.push(message.params.entry.text);
});
const call = (method, params = {}) => new Promise(resolve => {
  requests.set(++id, resolve);
  socket.send(JSON.stringify({id, method, params}));
});
const evaluate = async expression => {
  const response = await call("Runtime.evaluate", {expression, returnByValue: true});
  assert(!response.exceptionDetails, response.exceptionDetails?.exception?.description);
  return response.result.value;
};
const until = async (expression, label, attempts = 100) => {
  for (let i = 0; i < attempts; i++) {
    if (await evaluate(expression)) return;
    await sleep(100);
  }
  throw new Error(label + " timed out. Browser errors: " + errors.join(" | "));
};
const sendInput = () => promisify(execFile)("powershell.exe", [
  "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-File",
  fileURLToPath(new URL("./liveview_native_input.ps1", import.meta.url)),
]);

try {
  await call("Runtime.enable");
  await call("Page.enable");
  await call("Log.enable");
  await call("Page.navigate", {url: dashboardUrl});
  await until("document.querySelector('[data-phx-main]')?.classList.contains('phx-connected')", "LiveView connection");
  await until("document.querySelector('#pipe-status')?.dataset.connected === 'true'", "Named pipe connection");
  await sendInput();
  await until("document.querySelectorAll('#events tr').length > 0", "Native capture rows");
  await until(String.raw`/^\d+s ago$/.test(document.querySelector("#last-input")?.textContent.trim())`, "Input-only activity clock");
  assert(await evaluate(`!!document.querySelector('[phx-value-type="CLIP"]')`), "Clipboard filter is missing");
  await until(String.raw`/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}$/.test(document.querySelector("#events tr td")?.textContent.trim())`, "Local capture timestamp");
  await until(`document.querySelector("#events tr td").title.endsWith(" local time")`, "Browser-local time");
  assert.equal(await evaluate(`document.querySelector("#hide-move").getAttribute("aria-pressed")`), "true");
  assert(await evaluate(`!document.querySelector('#events tr[data-type="MOVE"]')`), "MOVE should be hidden by default");
  await evaluate(`document.querySelector('[phx-value-type="MOVE"]').click()`);
  await until(`document.querySelector('#events tr[data-type="MOVE"]') && [...document.querySelectorAll("#events tr")].every(row => row.dataset.type === "MOVE")`, "Explicit MOVE filter");
  await evaluate(`document.querySelector('[phx-value-type="ALL"]').click()`);
  await until(`document.querySelector('[phx-value-type="ALL"]').getAttribute("aria-pressed") === "true"`, "All categories");
  await evaluate(`document.querySelector("#hide-move").click()`);
  await until(`document.querySelector("#hide-move").getAttribute("aria-pressed") === "false" && document.querySelector('#events tr[data-type="MOVE"]')`, "Show MOVE");
  await evaluate(`document.querySelector("#hide-move").click()`);
  await until(`document.querySelector("#hide-move").getAttribute("aria-pressed") === "true" && !document.querySelector('#events tr[data-type="MOVE"]')`, "Hide MOVE again");
  await evaluate("window.smokePageIdentity = true");
  console.log("LiveView WebSocket connected with native rows");

  await evaluate(`document.querySelector('[phx-value-type="KEY"]').click()`);
  await until(`document.querySelector('[phx-value-type="KEY"]').getAttribute("aria-pressed") === "true" && [...document.querySelectorAll("#events tr")].every(row => row.dataset.type === "KEY")`, "Category filter");
  await until(`[...document.querySelectorAll("#events td:last-child")].some(cell => cell.textContent.includes("Ctrl+Shift+P down"))`, "Captured modifier chord");
  await evaluate(`document.querySelector('[phx-value-type="ALL"]').click()`);
  await until(`document.querySelector('[phx-value-type="ALL"]').getAttribute("aria-pressed") === "true"`, "All categories");

  const appChoice = await evaluate(`document.querySelector("#events tr")?.cells[3].textContent.trim()`);
  assert(appChoice, "no captured app to filter by");
  await evaluate(`document.querySelector("#capture-app").value = ${JSON.stringify(appChoice)}; document.querySelector("#capture-app").dispatchEvent(new Event("change", {bubbles: true})); true`);
  await until(`document.querySelectorAll("#events tr").length > 0 && [...document.querySelectorAll("#events tr")].every(row => row.cells[3].textContent.trim() === ${JSON.stringify(appChoice)})`, "App filter");
  await evaluate(`document.querySelector("#capture-app").value = ""; document.querySelector("#capture-app").dispatchEvent(new Event("change", {bubbles: true})); true`);
  await until(`document.querySelector("#capture-app").value === ""`, "App filter reset");
  console.log("Category and app filters passed");

  await evaluate(`document.querySelector("#pause").click()`);
  await until(`document.querySelector("#pause").textContent.trim() === "Resume"`, "Pause");
  const frozen = await evaluate(`[...document.querySelectorAll("#events tr")].map(row => row.id)`);
  const initial = await evaluate(`Number(document.querySelector("#event-total").textContent)`);
  await sendInput();
  await until(`Number(document.querySelector("#event-total").textContent) >= ${initial + 220}`, "Continuous backend ingestion while paused", 450);
  assert.deepEqual(await evaluate(`[...document.querySelectorAll("#events tr")].map(row => row.id)`), frozen);
  await evaluate(`document.querySelector("#pause").click()`);
  await until(`document.querySelector("#pause").textContent.trim() === "Pause" && document.querySelectorAll("#events tr").length === 200`, "Resume and 200-row limit");
  await until(`["KEY", "CLICK", "FOCUS"].every(type => document.querySelector('#events [data-type="' + type + '"]'))`, "Native key, mouse and focus event rendering");
  await evaluate(`document.querySelector('[phx-value-type="TITLE"]').click()`);
  await until(`[...document.querySelectorAll('#events [data-type="TITLE"]').values()].some(row => row.cells[4].textContent.trim() !== "Window title changed")`, "Captured window title");
  await evaluate(`document.querySelector('[phx-value-type="ALL"]').click()`);
  await until(`document.querySelectorAll("#events tr").length === 200 && document.querySelector('[phx-value-type="ALL"]').getAttribute("aria-pressed") === "true"`, "All event rows restored");

  const latest = await evaluate(`document.querySelector("#events tr").id`);
  const total = await evaluate(`Number(document.querySelector("#event-total").textContent)`);
  await sendInput();
  await until(`Number(document.querySelector("#event-total").textContent) > ${total} && document.querySelector("#events tr")?.id !== "${latest}" && document.querySelectorAll("#events tr").length === 200`, "Incremental stream update and DOM limit", 450);
  assert(await evaluate("window.smokePageIdentity"), "dashboard reloaded during streaming");

  await evaluate(`document.querySelector("#pause").click()`);
  await until(`document.querySelector("#pause").textContent.trim() === "Resume"`, "Pause for clear");
  await evaluate(`document.querySelector("#clear").click()`);
  await until(`document.querySelectorAll("#events tr").length === 0 && document.querySelector(".empty-events").checkVisibility()`, "Clear buffer");
  assert(await evaluate(`Number(document.querySelector("#event-total").textContent) >= ${total}`), "clear reset cumulative counters");
  console.log("Pause, resume, native key/click/focus, incremental streaming, DOM cap, and clear passed");
} finally {
  socket.send(JSON.stringify({id: ++id, method: "Browser.close"}));
  socket.close();
}
