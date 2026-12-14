const csrfToken = document.querySelector("meta[name='csrf-token']").content;

function renderLocalTime(element) {
  if (element.dataset.utcMs === undefined) return;
  const time = new Date(Number(element.dataset.utcMs));
  if (Number.isNaN(time.getTime())) return;

  const pad = (value, width = 2) => String(value).padStart(width, "0");
  const date = [pad(time.getFullYear(), 4), pad(time.getMonth() + 1), pad(time.getDate())].join("-");
  const clock = [time.getHours(), time.getMinutes(), time.getSeconds()].map(value => pad(value)).join(":");
  const preciseClock = clock + "." + pad(time.getMilliseconds(), 3);
  const full = date + " " + preciseClock;
  element.textContent = element.hasAttribute("data-compact") ? preciseClock : full;
  element.title = full + " local time";
}

const liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
  params: { _csrf_token: csrfToken },
  hooks: {
    ActivityLabRevision: {
      mounted() {
        document.title = "Activity Lab · Menu Nook";
        this.lastAck = -1;
        this.visible = () => this.schedule();
        this.erase = () => { this.el.hidden = true; this.el.replaceChildren(); };
        this.restore = event => { if (event.persisted) window.location.reload(); };
        window.addEventListener("pagehide", this.erase);
        window.addEventListener("pageshow", this.restore);
        document.addEventListener("visibilitychange", this.visible);
        this.schedule();
      },
      updated() { this.schedule(); },
      disconnected() { clearTimeout(this.timer); this.timer = null; this.erase(); },
      reconnected() { window.location.reload(); },
      destroyed() {
        clearTimeout(this.timer);
        document.removeEventListener("visibilitychange", this.visible);
        window.removeEventListener("pagehide", this.erase);
        window.removeEventListener("pageshow", this.restore);
      },
      schedule() {
        if (document.visibilityState !== "visible" || this.timer) return;
        this.timer = setTimeout(() => {
          this.timer = null;
          requestAnimationFrame(() => requestAnimationFrame(() => {
            if (!this.el.isConnected || document.visibilityState !== "visible") return;
            const revision = Number(this.el.dataset.revision);
            if (Number.isSafeInteger(revision) && revision > this.lastAck) {
              this.lastAck = revision;
              this.pushEvent("rendered", {revision});
            }
          }));
        }, 500);
      },
    },
    LocalTime: {
      mounted() { renderLocalTime(this.el); },
      updated() { renderLocalTime(this.el); },
    },
  },
});

liveSocket.connect();
