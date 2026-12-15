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
        this.lastFrame = null;
        this.hiddenFrame = null;
        this.visible = () => {
          this.cancel();
          const visible = document.visibilityState === "visible";
          if (!visible) {
            this.hiddenFrame = this.el.dataset.frame;
            const view = this.el.querySelector("#lab-view");
            if (view) view.hidden = true;
          }
          this.pushEvent("lab_visibility", {visible});
          if (visible) this.schedule();
        };
        this.erase = () => { this.cancel(); this.el.hidden = true; this.el.replaceChildren(); };
        this.restore = event => { if (event.persisted) window.location.reload(); };
        window.addEventListener("pagehide", this.erase);
        window.addEventListener("pageshow", this.restore);
        document.addEventListener("visibilitychange", this.visible);
        this.visible();
      },
      updated() {
        const view = this.el.querySelector("#lab-view");
        if (view && document.visibilityState === "visible" &&
            this.el.dataset.frame && this.el.dataset.frame !== this.hiddenFrame) {
          view.hidden = false;
        }
        this.schedule();
      },
      disconnected() { this.erase(); },
      reconnected() { window.location.reload(); },
      destroyed() {
        this.cancel();
        document.removeEventListener("visibilitychange", this.visible);
        window.removeEventListener("pagehide", this.erase);
        window.removeEventListener("pageshow", this.restore);
      },
      cancel() {
        clearTimeout(this.timer);
        cancelAnimationFrame(this.raf);
        this.timer = null;
        this.raf = null;
      },
      schedule() {
        if (document.visibilityState !== "visible" || this.timer || this.raf) return;
        this.timer = setTimeout(() => {
          this.timer = null;
          this.raf = requestAnimationFrame(() => {
            this.raf = requestAnimationFrame(() => {
              this.raf = null;
              if (!this.el.isConnected || this.el.hidden || document.visibilityState !== "visible") return;
              const view = this.el.querySelector("#lab-view");
              const frame = this.el.dataset.frame;
              if (!view || view.hidden || !frame || frame === this.lastFrame) return;
              const revision = Number(view.dataset.revision);
              const run = view.dataset.run;
              if (!run || !Number.isSafeInteger(revision)) return;
              const result = view.querySelector("[data-publication]");
              const publication = result ? result.dataset.publication : null;
              this.lastFrame = frame;
              this.pushEvent("rendered", {run, frame, revision, publication});
            });
          });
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
