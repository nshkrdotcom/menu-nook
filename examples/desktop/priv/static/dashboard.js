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
    LocalTime: {
      mounted() { renderLocalTime(this.el); },
      updated() { renderLocalTime(this.el); },
    },
  },
});

liveSocket.connect();
