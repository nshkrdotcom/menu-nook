defmodule NookDesktop.DashboardLayout do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>Desktop Capture · Menu Nook</title>
        <script defer src="/assets/phoenix.js"></script>
        <script defer src="/assets/phoenix_live_view.js"></script>
        <script defer src="/assets/dashboard.js"></script>
        <style>
          :root {
            color-scheme: dark;
            font: 15px/1.5 system-ui, sans-serif;
            color: #ecf2fb;
            background: #0d1119;
            --muted: #9baabd;
            --line: #2b3647;
            --panel: #151c28;
            --accent: #74e4cf;
            --mono: ui-monospace, "Cascadia Mono", Consolas, monospace;
          }
          *, *::before, *::after { box-sizing: border-box; }
          body { margin: 0; }
          main { max-width: 1520px; margin: auto; padding: clamp(16px, 4vw, 52px); }
          h1, h2, p { margin: 0; }
          h1 { font-size: clamp(29px, 5vw, 46px); letter-spacing: -.045em; }
          h2 { font-size: 16px; }
          .heading, .panel-heading, .controls, .filters, .actions {
            display: flex; align-items: center; flex-wrap: wrap; gap: 12px;
          }
          .heading, .panel-heading { justify-content: space-between; }
          .runtime { color: var(--muted); font: 13px/1.5 var(--mono); margin-top: 5px; }
          .connection { color: #ffce82; font: 13px/1.5 var(--mono); }
          .connection[data-connected=true] { color: var(--accent); }
          .metrics {
            display: grid; grid-template-columns: repeat(4, minmax(0, 1fr));
            gap: 1px; margin: 27px 0 18px; border: 1px solid var(--line);
            border-radius: 12px; overflow: hidden; background: var(--line);
          }
          .metrics div { padding: 14px 19px; background: var(--panel); min-width: 0; }
          .metrics dt { color: var(--muted); font-size: 12px; }
          .metrics dd {
            overflow-wrap: anywhere; margin: 3px 0 0; font: 600 clamp(16px, 2.4vw, 25px)/1.25 var(--mono);
          }
          .capture-warning { color: #ffce82; }
          #missed-events:not([data-missed="0"]) { color: #ffce82; }
          .controls { justify-content: space-between; margin-block: 17px; }
          .filters, .actions { gap: 6px; }
          button, select {
            color: inherit; background: var(--panel); border: 1px solid var(--line);
            border-radius: 7px; min-height: 35px; padding: 6px 10px; font: inherit;
          }
          button { cursor: pointer; }
          button:hover, select:hover { border-color: #8394aa; }
          button:focus-visible, select:focus-visible, [tabindex]:focus-visible {
            outline: 2px solid var(--accent); outline-offset: 2px;
          }
          .filters button { font: 12px var(--mono); }
          button[aria-pressed=true] { color: var(--accent); border-color: var(--accent); background: #15312e; }
          label { font-size: 13px; color: var(--muted); }
          select { max-width: 220px; margin-left: 5px; }
          .panels { display: grid; grid-template-columns: minmax(0, 1fr) minmax(300px, 365px); gap: 16px; }
          .panel { min-width: 0; border: 1px solid var(--line); border-radius: 12px; background: var(--panel); }
          .panel-heading { padding: 13px 16px; border-bottom: 1px solid var(--line); }
          .hint, .empty { color: var(--muted); font-size: 12px; }
          .table-wrap { overflow: auto; max-height: 62vh; min-height: 125px; border-radius: 0 0 12px 12px; }
          table { width: 100%; border-collapse: collapse; white-space: nowrap; font: 12px/1.5 var(--mono); }
          th, td { text-align: left; padding: 8px 12px; }
          thead { position: sticky; top: 0; background: #1b2534; color: var(--muted); }
          td { border-top: 1px solid #202c3c; }
          .category { color: #c0cce1; font-weight: 700; }
          [data-type=KEY] .category { color: #c8adff; }
          [data-type=CLICK] .category, [data-type=WHEEL] .category { color: #ffce82; }
          [data-type=MOVE] .category { color: #a2c4ee; }
          [data-type=FOCUS] .category, [data-type=TITLE] .category { color: var(--accent); }
          [data-type=SESS] .category, [data-type=POWER] .category, [data-type=DISP] .category { color: #ff9eac; }
          #events:has(> tr) + .empty-events { display: none; }
          @media (max-width: 1040px) { .panels { grid-template-columns: minmax(0, 1fr); } }
          @media (max-width: 550px) {
            .metrics { grid-template-columns: repeat(2, minmax(0, 1fr)); }
            .metrics div { padding: 10px; }
          }
        </style>
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end
end
