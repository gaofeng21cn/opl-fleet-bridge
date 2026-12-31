export interface BspRect {
  id: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

/**
 * Pure aspect-aware Binary Space Partitioning (BSP) layout engine.
 * Returns percentage coordinates [0..100] for each pane ID so the DOM
 * can position panes in a flat keyed layer without ever unmounting nodes.
 */
export function computeBspRects(paneIds: string[], viewportAspect = 16 / 9): BspRect[] {
  if (paneIds.length === 0) return [];
  const safeAspect = Number.isFinite(viewportAspect) && viewportAspect > 0.1 ? viewportAspect : 16 / 9;
  const out: BspRect[] = [];

  function partition(ids: string[], x: number, y: number, w: number, h: number): void {
    if (ids.length === 0) return;
    if (ids.length === 1) {
      out.push({
        id: ids[0],
        x: Math.round(x * 1000) / 1000,
        y: Math.round(y * 1000) / 1000,
        w: Math.round(w * 1000) / 1000,
        h: Math.round(h * 1000) / 1000,
      });
      return;
    }

    const firstCount = Math.ceil(ids.length / 2);
    const firstIds = ids.slice(0, firstCount);
    const secondIds = ids.slice(firstCount);
    const splitRatio = ids.length === 3 ? 0.52 : firstCount / ids.length;
    const effectiveWidth = w * safeAspect;
    const splitColumns = effectiveWidth >= h * 1.05;

    if (splitColumns) {
      const w1 = w * splitRatio;
      partition(firstIds, x, y, w1, h);
      partition(secondIds, x + w1, y, w - w1, h);
    } else {
      const h1 = h * splitRatio;
      partition(firstIds, x, y, w, h1);
      partition(secondIds, x, y + h1, w, h - h1);
    }
  }

  partition(paneIds, 0, 0, 100, 100);
  return out;
}

export function renderMatrixAuthHtml(opts: { version?: string } = {}): string {
  const version = String(opts.version || '0.3.7').replace(/[<>"'&]/g, '');
  return `<!DOCTYPE html>
<html lang="zh-CN" data-theme="phosphor">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>OPL Fleet Matrix · Access Gate</title>
<style>
  :root {
    --opl-bg-canvas: #040806;
    --opl-bg-surface: rgba(8, 15, 12, 0.92);
    --opl-border: rgba(0, 255, 156, 0.32);
    --opl-accent: #00ff9c;
    --opl-ink-primary: #dafae8;
    --opl-ink-muted: #6ea48b;
    --bg: var(--opl-bg-canvas);
    --panel: var(--opl-bg-surface);
    --border: var(--opl-border);
    --accent: var(--opl-accent);
    --accent-dim: rgba(0, 255, 156, 0.12);
    --text: var(--opl-ink-primary);
    --muted: var(--opl-ink-muted);
    --err: #ff4769;
    --font-mono: "JetBrains Mono", "SF Mono", "Menlo", "Monaco", monospace;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 100%; height: 100%;
    background:
      radial-gradient(circle at 50% 35%, rgba(0, 255, 156, 0.08), transparent 55%),
      linear-gradient(rgba(0, 255, 156, 0.03) 1px, transparent 1px),
      linear-gradient(90deg, rgba(0, 255, 156, 0.03) 1px, transparent 1px),
      var(--bg);
    background-size: 100% 100%, 28px 28px, 28px 28px, 100% 100%;
    color: var(--text);
    font-family: var(--font-mono);
    display: grid;
    place-items: center;
    padding: 20px;
  }
  .gate-card {
    width: min(100%, 500px);
    background: var(--panel);
    border: 1px solid var(--border);
    box-shadow: 0 24px 64px rgba(0, 0, 0, 0.7), 0 0 32px rgba(0, 255, 156, 0.08);
    padding: 26px 28px;
    position: relative;
  }
  .gate-card::before {
    content: "";
    position: absolute;
    inset: 0;
    pointer-events: none;
    border: 1px solid transparent;
    background: linear-gradient(135deg, rgba(0, 255, 156, 0.4), transparent 22%, transparent 78%, rgba(0, 255, 156, 0.4)) border-box;
    -webkit-mask: linear-gradient(#fff 0 0) padding-box, linear-gradient(#fff 0 0);
    -webkit-mask-composite: xor;
    mask-composite: exclude;
  }
  .gate-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    font-size: 11px;
    color: var(--err);
    letter-spacing: 0.14em;
    margin-bottom: 14px;
  }
  h1 {
    font-size: 18px;
    letter-spacing: 0.08em;
    color: var(--accent);
    margin-bottom: 8px;
  }
  p {
    font-size: 12px;
    line-height: 1.6;
    color: var(--muted);
    margin-bottom: 18px;
  }
  form { display: flex; gap: 8px; margin-bottom: 16px; }
  input {
    flex: 1;
    background: rgba(0, 0, 0, 0.45);
    border: 1px solid var(--border);
    color: var(--text);
    padding: 9px 11px;
    font-family: var(--font-mono);
    font-size: 12px;
    outline: none;
  }
  input:focus { border-color: var(--accent); box-shadow: 0 0 0 2px var(--accent-dim); }
  button {
    background: var(--accent-dim);
    border: 1px solid var(--accent);
    color: var(--accent);
    padding: 9px 14px;
    font-family: var(--font-mono);
    font-size: 11px;
    font-weight: 700;
    letter-spacing: 0.08em;
    cursor: pointer;
    transition: background-color 140ms ease, color 140ms ease;
  }
  button:hover { background: var(--accent); color: #02120a; }
  .hint-box {
    border-top: 1px solid rgba(0, 255, 156, 0.16);
    padding-top: 14px;
    display: flex;
    flex-direction: column;
    gap: 8px;
    font-size: 11px;
    color: var(--muted);
  }
  .cmd-row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    background: rgba(0, 0, 0, 0.4);
    border: 1px solid rgba(0, 255, 156, 0.18);
    padding: 6px 10px;
    color: var(--text);
  }
  .cmd-row button {
    padding: 3px 8px;
    font-size: 10px;
  }
</style>
</head>
<body>
  <section class="gate-card" aria-label="Matrix Access Gate">
    <div class="gate-head">
      <span>HTTP 401 // TOKEN REQUIRED</span>
      <span>MATRIX v${version}</span>
    </div>
    <h1>OPL FLEET MATRIX // GATE LOCKED</h1>
    <p>本视窗由独立只读令牌保护，防止局域网越权探测。请粘贴本机 <code style="color:var(--text)">matrix-view.token</code> 解锁（一次鉴权后将写入 HttpOnly 会话 Cookie 支持刷新），或使用下方快捷入口打开。</p>
    <form method="GET" action="/matrix">
      <input type="password" name="token" placeholder="粘贴 matrix-view.token…" autocomplete="off" required />
      <button type="submit">UNLOCK ↵</button>
    </form>
    <div class="hint-box">
      <div>快捷方式：右键右上角菜单栏 <b style="color:var(--text)">OPL Fleet Bridge</b> 图标 → 打开算力矩阵视窗（<b style="color:var(--text)">⌘M</b>）</div>
      <div class="cmd-row">
        <code>opl-fleet matrix</code>
        <button type="button" id="copy-cli">COPY CMD</button>
      </div>
    </div>
  </section>
  <script>
    const copyBtn = document.getElementById('copy-cli');
    if (copyBtn) {
      copyBtn.onclick = async () => {
        try {
          await navigator.clipboard.writeText('opl-fleet matrix');
          copyBtn.textContent = 'COPIED ✓';
          setTimeout(() => { copyBtn.textContent = 'COPY CMD'; }, 1400);
        } catch {}
      };
    }
  </script>
</body>
</html>`;
}

export function renderMatrixHtml(opts: { version?: string } = {}): string {
  const version = String(opts.version || '0.3.7').replace(/[<>"'&]/g, '');
  return `<!DOCTYPE html>
<html lang="zh-CN" data-theme="phosphor" data-crt="on">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>OPL Fleet Matrix · Live Dispatch Wall</title>
<style>
  :root {
    --native-safe-top: 0px;
    --opl-bg-canvas: #040807;
    --opl-bg-surface: rgba(8, 15, 13, 0.90);
    --opl-border: rgba(0, 255, 156, 0.24);
    --opl-accent: #00ff9c;
    --opl-ink-primary: #dafae8;
    --opl-ink-muted: #6ba189;
    --bg: var(--opl-bg-canvas);
    --bg-elev: var(--opl-bg-surface);
    --pane-bg: rgba(5, 11, 9, 0.94);
    --hud-bg: rgba(6, 13, 10, 0.78);
    --border: var(--opl-border);
    --border-active: rgba(0, 255, 156, 0.74);
    --accent: var(--opl-accent);
    --accent-2: #38e8ff;
    --accent-dim: rgba(0, 255, 156, 0.13);
    --text: var(--opl-ink-primary);
    --muted: var(--opl-ink-muted);
    --ok: #00ff9c;
    --err: #ff3b5c;
    --warn: #ffb000;
    --font-mono: "JetBrains Mono", "SF Mono", "Menlo", "Monaco", "Consolas", monospace;
  }
  button:focus-visible, input:focus-visible, select:focus-visible {
    outline: 1.5px solid var(--accent);
    outline-offset: 2px;
  }
  html[data-theme="amber"] {
    --bg: #080502;
    --bg-elev: rgba(18, 12, 5, 0.91);
    --pane-bg: rgba(12, 8, 3, 0.95);
    --hud-bg: rgba(16, 10, 4, 0.78);
    --border: rgba(255, 176, 0, 0.28);
    --border-active: rgba(255, 176, 0, 0.80);
    --accent: #ffb000;
    --accent-2: #ffe082;
    --accent-dim: rgba(255, 176, 0, 0.14);
    --text: #ffe9b8;
    --muted: #ad843a;
    --ok: #ffd166;
  }
  html[data-theme="obsidian"] {
    --bg: #05080f;
    --bg-elev: rgba(10, 16, 28, 0.91);
    --pane-bg: rgba(7, 11, 20, 0.95);
    --hud-bg: rgba(8, 14, 24, 0.78);
    --border: rgba(88, 166, 255, 0.26);
    --border-active: rgba(88, 166, 255, 0.78);
    --accent: #58a6ff;
    --accent-2: #38d891;
    --accent-dim: rgba(88, 166, 255, 0.14);
    --text: #e6edf3;
    --muted: #7c8b9e;
    --ok: #3fb950;
  }

  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 100%; height: 100%; overflow: hidden;
    background: var(--bg); color: var(--text);
    font-family: var(--font-mono);
    font-size: 12px;
    -webkit-font-smoothing: antialiased;
  }

  html[data-crt="on"] body::after {
    content: "";
    position: fixed; inset: 0;
    pointer-events: none; z-index: 900;
    background:
      linear-gradient(rgba(18, 16, 16, 0) 50%, rgba(0, 0, 0, 0.22) 50%),
      radial-gradient(circle at center, transparent 60%, rgba(0, 0, 0, 0.44) 100%);
    background-size: 100% 3px, 100% 100%;
    opacity: 0.52;
  }

  #app {
    display: flex; flex-direction: column;
    width: 100%; height: 100%;
  }

  /* Top Command Bar */
  #topbar {
    height: 38px; flex-shrink: 0;
    display: flex; align-items: center; justify-content: space-between;
    padding: 0 12px;
    background: var(--bg-elev);
    border-bottom: 1px solid var(--border);
    z-index: 20;
    gap: 10px;
  }
  html[data-native-fs="1"] #topbar {
    height: calc(38px + var(--native-safe-top));
    padding-top: var(--native-safe-top);
  }
  .brand {
    display: flex; align-items: center; gap: 10px;
    font-weight: 700; letter-spacing: 0.08em; color: var(--accent);
    white-space: nowrap;
  }
  .pulse-dot {
    width: 8px; height: 8px; border-radius: 50%;
    background: var(--accent);
    box-shadow: 0 0 10px var(--accent);
  }
  @media (prefers-reduced-motion: no-preference) {
    .pulse-dot { animation: pulse 2.2s infinite ease-in-out; }
  }
  .pulse-dot.disconnected {
    background: var(--err);
    box-shadow: 0 0 10px var(--err);
  }
  @keyframes pulse {
    0%, 100% { opacity: 1; transform: scale(1); }
    50% { opacity: 0.45; transform: scale(0.85); }
  }

  .hud-stats {
    display: flex; align-items: center; gap: 14px;
    color: var(--muted); font-size: 11px;
    font-variant-numeric: tabular-nums;
  }
  .hud-stats b { color: var(--text); font-weight: 600; }

  .toolbar {
    display: flex; align-items: center; gap: 6px;
  }
  .btn {
    background: rgba(255, 255, 255, 0.03);
    color: var(--text);
    border: 1px solid var(--border);
    border-radius: 3px;
    padding: 4px 9px;
    font-family: var(--font-mono);
    font-size: 11px;
    cursor: pointer;
    transition: background-color 140ms ease, border-color 140ms ease, color 140ms ease;
    white-space: nowrap;
  }
  .btn:hover {
    background: var(--accent-dim);
    border-color: var(--border-active);
    color: var(--accent);
  }
  .btn.primary {
    background: var(--accent-dim);
    border-color: var(--border-active);
    color: var(--accent);
    font-weight: 600;
  }

  /* Main BSP Viewport Stage */
  #stage-wrap {
    position: relative;
    flex: 1;
    overflow: hidden;
    padding: 4px;
  }
  #bsp-stage {
    position: relative;
    width: 100%; height: 100%;
    z-index: 4;
    pointer-events: none;
  }

  /* Cyberdeck Tactical Radar Standby (0 active panes) */
  #standby {
    position: absolute; inset: 0;
    overflow: hidden;
    transition: opacity 240ms ease;
    z-index: 2;
    content-visibility: auto;
    contain-intrinsic-size: auto none auto 640px;
  }
  #standby.hidden {
    opacity: 0;
    pointer-events: none;
  }
  #standby-canvas {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    display: block;
  }

  .hud-overlay {
    position: relative;
    z-index: 3;
    width: 100%;
    height: 100%;
    display: grid;
    grid-template-columns: 274px minmax(0, 1fr) 288px;
    gap: 12px;
    padding: 12px;
    pointer-events: none;
  }
  .hud-col {
    display: flex;
    flex-direction: column;
    min-height: 0;
    background: var(--hud-bg);
    border: 1px solid var(--border);
    backdrop-filter: blur(8px);
    -webkit-backdrop-filter: blur(8px);
    pointer-events: auto;
    position: relative;
    clip-path: polygon(0 0, calc(100% - 10px) 0, 100% 10px, 100% 100%, 10px 100%, 0 calc(100% - 10px));
  }
  .hud-col-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 8px 11px;
    border-bottom: 1px solid var(--border);
    font-size: 10.5px;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--accent);
    background: rgba(255, 255, 255, 0.02);
    flex-shrink: 0;
  }
  .hud-col-head span.sub {
    color: var(--muted);
    font-weight: 500;
    letter-spacing: 0.06em;
  }

  /* Left: Tactical Node Topology Matrix */
  #node-roster {
    flex: 1;
    overflow-y: auto;
    padding: 8px;
    display: flex;
    flex-direction: column;
    gap: 6px;
    scrollbar-width: thin;
    scrollbar-color: var(--border) transparent;
  }
  .node-row {
    width: 100%;
    text-align: left;
    background: rgba(255, 255, 255, 0.02);
    border: 1px solid rgba(255, 255, 255, 0.07);
    padding: 7px 9px;
    color: var(--text);
    font-family: var(--font-mono);
    cursor: pointer;
    transition: border-color 140ms ease, background-color 140ms ease, transform 140ms ease;
    clip-path: polygon(0 0, calc(100% - 7px) 0, 100% 7px, 100% 100%, 0 100%);
  }
  .node-row:hover,
  .node-row.locked {
    border-color: var(--border-active);
    background: var(--accent-dim);
  }
  .node-row-top {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 6px;
    margin-bottom: 4px;
  }
  .node-title {
    display: flex;
    align-items: center;
    gap: 7px;
    min-width: 0;
    font-size: 11.5px;
    font-weight: 600;
  }
  .node-title span.label {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .node-dot {
    width: 7px; height: 7px; border-radius: 50%; flex-shrink: 0;
    background: var(--muted);
  }
  .node-dot.ready_lan { background: var(--ok); box-shadow: 0 0 8px var(--ok); }
  .node-dot.ready_tailscale { background: var(--accent-2); box-shadow: 0 0 8px var(--accent-2); }
  .node-dot.leased { background: var(--warn); box-shadow: 0 0 8px var(--warn); }
  .node-dot.sleeping_wakeable { background: #6aa9ff; box-shadow: 0 0 6px rgba(106, 169, 255, 0.6); }

  .sig-bars {
    display: inline-flex;
    align-items: flex-end;
    gap: 2px;
    height: 11px;
    flex-shrink: 0;
  }
  .sig-bars i {
    display: block;
    width: 3px;
    background: rgba(255, 255, 255, 0.14);
  }
  .sig-bars i:nth-child(1) { height: 3px; }
  .sig-bars i:nth-child(2) { height: 6px; }
  .sig-bars i:nth-child(3) { height: 8px; }
  .sig-bars i:nth-child(4) { height: 11px; }
  .sig-bars.s4 i { background: var(--ok); }
  .sig-bars.s3 i:nth-child(-n+3) { background: var(--accent-2); }
  .sig-bars.s2 i:nth-child(-n+2) { background: var(--warn); }
  .sig-bars.s1 i:nth-child(1) { background: #6aa9ff; }

  .node-row-meta {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 6px;
    font-size: 10px;
    color: var(--muted);
    letter-spacing: 0.03em;
  }
  .node-row-meta .id-code {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .node-tag {
    color: var(--accent);
    font-weight: 600;
    white-space: nowrap;
  }
  .node-tag.leased { color: var(--warn); }
  .node-tag.partial { color: var(--accent-2); }

  .queue-panel {
    border-bottom: 1px solid var(--border);
    background: rgba(255, 176, 0, 0.05);
    max-height: 210px;
    display: flex;
    flex-direction: column;
    flex-shrink: 0;
  }
  .queue-panel.hidden { display: none; }
  .queue-panel-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 6px 10px;
    border-bottom: 1px solid rgba(255, 176, 0, 0.2);
    font-size: 10px;
    font-weight: 700;
    letter-spacing: 0.09em;
    color: var(--warn);
  }
  .queue-drain-btn {
    padding: 2px 7px;
    font-size: 9.5px;
    border-color: rgba(255, 176, 0, 0.5);
    color: var(--warn);
  }
  .queue-list {
    overflow-y: auto;
    padding: 6px 8px;
    display: flex;
    flex-direction: column;
    gap: 5px;
    scrollbar-width: thin;
    scrollbar-color: var(--border) transparent;
  }
  .queue-item {
    background: rgba(0, 0, 0, 0.36);
    border: 1px solid rgba(255, 176, 0, 0.22);
    padding: 5px 7px;
    display: flex;
    flex-direction: column;
    gap: 3px;
  }
  .queue-item-top {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 6px;
    font-size: 10px;
    color: var(--warn);
    font-weight: 600;
  }
  .queue-item-cmd {
    font-size: 10px;
    color: var(--text);
    opacity: 0.86;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .queue-cancel-btn {
    background: transparent;
    border: 1px solid rgba(255, 255, 255, 0.14);
    color: var(--muted);
    font-family: var(--font-mono);
    font-size: 9.5px;
    padding: 0 5px;
    cursor: pointer;
  }
  .queue-cancel-btn:hover {
    border-color: var(--err);
    color: var(--err);
  }

  /* Center: Open Radar HUD Corners & Bottom Deck */
  .hud-center {
    display: flex;
    flex-direction: column;
    justify-content: space-between;
    min-width: 0;
    pointer-events: none;
  }
  .center-reticle-bar {
    display: flex;
    align-items: flex-start;
    justify-content: space-between;
    padding: 4px 6px;
    font-size: 10px;
    letter-spacing: 0.12em;
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }
  .corner-box {
    background: var(--hud-bg);
    border: 1px solid var(--border);
    padding: 5px 10px;
    display: flex;
    flex-direction: column;
    gap: 2px;
  }
  .corner-box b { color: var(--accent); font-weight: 700; }
  .center-deck {
    pointer-events: auto;
    align-self: center;
    background: var(--hud-bg);
    border: 1px solid var(--border-active);
    backdrop-filter: blur(8px);
    -webkit-backdrop-filter: blur(8px);
    padding: 9px 14px;
    display: flex;
    align-items: center;
    gap: 14px;
    box-shadow: 0 12px 32px rgba(0, 0, 0, 0.55), 0 0 22px var(--accent-dim);
    clip-path: polygon(10px 0, 100% 0, 100% calc(100% - 10px), calc(100% - 10px) 100%, 0 100%, 0 10px);
    margin-bottom: 4px;
  }
  .deck-clock {
    font-size: 14px;
    font-weight: 700;
    color: var(--accent);
    letter-spacing: 0.08em;
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .deck-counts {
    display: flex;
    align-items: center;
    gap: 8px;
    font-size: 10.5px;
    color: var(--muted);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .deck-counts b { color: var(--text); }
  .deck-keys {
    font-size: 10px;
    color: var(--muted);
    letter-spacing: 0.06em;
    white-space: nowrap;
  }

  /* Right: Kernel Bus Live Stream */
  .spark-wrap {
    height: 44px;
    border-bottom: 1px solid var(--border);
    padding: 6px 10px;
    display: flex;
    flex-direction: column;
    justify-content: space-between;
    flex-shrink: 0;
    background: rgba(0, 0, 0, 0.25);
  }
  .spark-head {
    display: flex;
    justify-content: space-between;
    font-size: 9.5px;
    color: var(--muted);
    letter-spacing: 0.09em;
  }
  #kernel-spark {
    width: 100%;
    height: 20px;
    display: block;
  }
  #kernel-log {
    flex: 1;
    overflow-y: auto;
    padding: 8px 10px;
    font-size: 10.5px;
    line-height: 1.5;
    display: flex;
    flex-direction: column;
    gap: 4px;
    scrollbar-width: thin;
    scrollbar-color: var(--border) transparent;
  }
  .klog-row {
    display: flex;
    gap: 6px;
    align-items: baseline;
    word-break: break-all;
  }
  .klog-ts { color: var(--muted); flex-shrink: 0; font-variant-numeric: tabular-nums; }
  .klog-tag { color: var(--accent); font-weight: 700; flex-shrink: 0; }
  .klog-tag.warn { color: var(--warn); }
  .klog-tag.err { color: var(--err); }
  .klog-msg { color: var(--text); opacity: 0.88; }

  @media (max-width: 1020px) {
    .hud-overlay {
      grid-template-columns: minmax(0, 1fr);
      grid-template-rows: 1fr auto;
    }
    .hud-col { display: none; }
    .center-deck { flex-wrap: wrap; justify-content: center; gap: 8px; }
    .deck-keys { display: none; }
  }

  /* Flat Keyed BSP Terminal Pane */
  .pane {
    position: absolute;
    padding: 3px;
    pointer-events: auto;
    transition:
      left 340ms cubic-bezier(0.22, 1, 0.36, 1),
      top 340ms cubic-bezier(0.22, 1, 0.36, 1),
      width 340ms cubic-bezier(0.22, 1, 0.36, 1),
      height 340ms cubic-bezier(0.22, 1, 0.36, 1),
      opacity 260ms ease,
      transform 260ms ease;
    z-index: 5;
  }
  .pane.spawning {
    animation: paneSpawn 240ms cubic-bezier(0.22, 1, 0.36, 1);
  }
  @media (prefers-reduced-motion: reduce) {
    .pane {
      transition: opacity 150ms ease;
    }
    .pane.spawning {
      animation: none;
    }
  }
  @keyframes paneSpawn {
    from { opacity: 0; transform: scale(0.975); }
    to { opacity: 1; transform: scale(1); }
  }
  .pane.collapsing {
    opacity: 0;
    transform: scale(0.96);
    pointer-events: none;
  }

  .pane-card {
    position: relative;
    display: flex; flex-direction: column;
    width: 100%; height: 100%;
    background: var(--pane-bg);
    border: 1px solid var(--border);
    border-radius: 5px;
    overflow: hidden;
    box-shadow: 0 8px 24px rgba(0, 0, 0, 0.45);
  }
  .pane[data-state="running"] .pane-card {
    border-color: var(--border-active);
  }
  .pane[data-status="completed"] .pane-card {
    border-color: var(--ok);
    box-shadow: 0 0 16px rgba(0, 255, 156, 0.14);
  }
  .pane[data-status="failed"] .pane-card,
  .pane[data-status="timed_out"] .pane-card {
    border-color: var(--err);
    box-shadow: 0 0 18px rgba(255, 59, 92, 0.22);
  }

  .linger-track {
    height: 2px; width: 100%;
    background: rgba(255, 255, 255, 0.05);
    overflow: hidden; flex-shrink: 0;
  }
  .linger-fill {
    height: 100%; width: 100%;
    background: var(--accent);
    transform-origin: left center;
    transition: transform 180ms linear, background-color 180ms ease;
  }
  .pane[data-status="completed"] .linger-fill { background: var(--ok); }
  .pane[data-status="failed"] .linger-fill,
  .pane[data-status="timed_out"] .linger-fill { background: var(--err); }

  .pane-head {
    display: flex; align-items: center; justify-content: space-between;
    padding: 5px 8px;
    background: rgba(255, 255, 255, 0.025);
    border-bottom: 1px solid rgba(255, 255, 255, 0.06);
    gap: 8px; flex-shrink: 0;
  }
  .pane-meta {
    display: flex; align-items: center; gap: 6px;
    min-width: 0; overflow: hidden;
  }
  .badge {
    padding: 1px 6px; border-radius: 3px;
    font-size: 10px; font-weight: 600;
    background: var(--accent-dim); color: var(--accent);
    border: 1px solid var(--border);
    white-space: nowrap;
  }
  .badge.chan { color: var(--text); background: rgba(255,255,255,0.06); border-color: transparent; }
  .badge.exit-ok { background: rgba(0, 255, 156, 0.16); color: var(--ok); border-color: var(--ok); }
  .badge.exit-err { background: rgba(255, 59, 92, 0.2); color: var(--err); border-color: var(--err); }
  .badge.paused { background: rgba(255, 176, 0, 0.18); color: var(--warn); border-color: var(--warn); }

  .pane-cmd {
    color: var(--text); font-size: 11px;
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
    opacity: 0.92;
  }

  .pane-right {
    display: flex; align-items: center; gap: 6px; flex-shrink: 0;
  }
  .pane-timer {
    font-size: 10.5px; color: var(--muted); white-space: nowrap;
    font-variant-numeric: tabular-nums;
  }
  .icon-btn {
    background: transparent; border: 1px solid transparent;
    color: var(--muted); cursor: pointer;
    padding: 1px 5px; border-radius: 3px;
    font-family: var(--font-mono); font-size: 11px;
  }
  .icon-btn:hover, .icon-btn.active {
    color: var(--accent); border-color: var(--border); background: var(--accent-dim);
  }

  .pane-body {
    flex: 1;
    overflow-y: auto; overflow-x: hidden;
    padding: 8px 10px;
    font-size: 11.5px; line-height: 1.46;
    white-space: pre-wrap; word-break: break-all;
    scrollbar-width: thin;
    scrollbar-color: var(--border) transparent;
  }
  .term-line { min-height: 1.46em; }
  .jump-live {
    position: absolute; right: 12px; bottom: 10px;
    background: var(--bg-elev); color: var(--accent);
    border: 1px solid var(--border-active);
    border-radius: 4px; padding: 2px 8px;
    font-size: 10px; cursor: pointer; display: none;
  }
  .jump-live.visible { display: block; }

  #dock {
    display: none; align-items: center; gap: 6px;
    padding: 4px 10px;
    background: var(--bg-elev);
    border-top: 1px solid var(--border);
    overflow-x: auto; flex-shrink: 0;
  }
  #dock.visible { display: flex; }
  .dock-chip {
    display: flex; align-items: center; gap: 6px;
    padding: 3px 9px; border-radius: 4px;
    border: 1px solid var(--border);
    background: var(--pane-bg);
    color: var(--text); font-size: 11px; cursor: pointer;
    white-space: nowrap;
  }
  .dock-chip:hover { border-color: var(--border-active); color: var(--accent); }
</style>
</head>
<body>
<div id="app">
  <header id="topbar">
    <div class="brand">
      <span id="conn-dot" class="pulse-dot"></span>
      <span>OPL FLEET MATRIX</span>
      <span style="color:var(--muted);font-weight:400;font-size:10px;">v${version} · CYBERDECK</span>
    </div>
    <div class="hud-stats">
      <span>PANES <b id="stat-panes">0</b></span>
      <span>QUEUED <b id="stat-queued">0</b></span>
      <span>DOCKED <b id="stat-docked">0</b></span>
      <span>STREAM <b id="stat-rate">0</b> lines/s</span>
      <span id="stat-conn">CONNECTING…</span>
    </div>
    <div class="toolbar">
      <button class="btn" id="btn-top-drain" style="display:none;border-color:var(--warn);color:var(--warn);" title="立即触发等待队列补位投递">⚡ DRAIN QUEUE</button>
      <button class="btn primary" id="btn-demo" title="演示 5 节点并发动态分屏与回收 (S)">▶ SIMULATE SWARM</button>
      <button class="btn" id="btn-radar" title="暂停或恢复战术雷达动效 (P)">⏸ RADAR</button>
      <button class="btn" id="btn-link" title="复制可直接在任意浏览器打开的 Matrix 链接">🔗 LINK</button>
      <button class="btn" id="btn-theme" title="切换视觉配色 (T)">THEME: PHOSPHOR</button>
      <button class="btn" id="btn-crt" title="开关微扫描线质感 (C)">CRT: ON</button>
      <button class="btn" id="btn-clear" title="立即回收所有已结束窗格">CLEAR DONE</button>
      <button class="btn" id="btn-fs" title="全屏模式 (F)">⛶ FULL</button>
    </div>
  </header>

  <main id="stage-wrap">
    <div id="standby">
      <canvas id="standby-canvas" aria-hidden="true"></canvas>
      <div class="hud-overlay">
        <aside class="hud-col" aria-label="Node Topology">
          <div class="hud-col-head">
            <span>NODE TOPOLOGY</span>
            <span class="sub" id="hud-node-count">0/0 READY</span>
          </div>
          <div id="node-roster"></div>
        </aside>

        <section class="hud-center" aria-label="Tactical Radar Deck">
          <div class="center-reticle-bar">
            <div class="corner-box">
              <span>SECTOR // <b>OPL-FLEET-CORE</b></span>
              <span id="hud-target">TARGET // AUTO-ROUTING</span>
            </div>
            <div class="corner-box" style="text-align:right">
              <span>PORT // <b>LOOPBACK:${'38475'}</b></span>
              <span id="hud-mesh-tier">MESH // 3-RING ORBITAL</span>
            </div>
          </div>
          <div class="center-deck">
            <span class="deck-clock" id="deck-clock">00:00:00.000</span>
            <div class="deck-counts" id="deck-counts">
              <span>NODES <b>0</b></span>
              <span>ONLINE <b>0</b></span>
              <span>WOL <b>0</b></span>
            </div>
            <button class="btn primary" id="btn-deck-demo" type="button">▶ SIMULATE SWARM</button>
            <span class="deck-keys">[S] SWARM · [T] THEME · [C] CRT · [P] RADAR · [F] FULL</span>
          </div>
        </section>

        <aside class="hud-col" aria-label="Dispatch Kernel Bus">
          <div class="hud-col-head">
            <span>DISPATCH KERNEL</span>
            <span class="sub">LIVE BUS</span>
          </div>
          <div class="spark-wrap">
            <div class="spark-head">
              <span>HEARTBEAT PULSE</span>
              <span id="spark-status">IDLE // LISTENING</span>
            </div>
            <canvas id="kernel-spark"></canvas>
          </div>
          <div id="pending-queue-panel" class="queue-panel hidden" aria-label="Pending Queue">
            <div class="queue-panel-head">
              <span>PENDING QUEUE (<b id="queue-panel-count">0</b>)</span>
              <button class="btn queue-drain-btn" id="btn-queue-drain" type="button" title="立即触发空闲槽位补位">⚡ DRAIN</button>
            </div>
            <div id="pending-queue-list" class="queue-list"></div>
          </div>
          <div id="kernel-log"></div>
        </aside>
      </div>
    </div>
    <div id="bsp-stage"></div>
  </main>

  <footer id="dock"></footer>
</div>

<script>
(() => {
  const params = new URLSearchParams(location.search);
  const urlToken = params.get('token') || '';
  if (urlToken) {
    sessionStorage.setItem('opl_matrix_token', urlToken);
    history.replaceState(null, '', location.pathname);
  }
  const authToken = sessionStorage.getItem('opl_matrix_token') || '';

  const stageEl = document.getElementById('bsp-stage');
  const standbyEl = document.getElementById('standby');
  const standbyCanvas = document.getElementById('standby-canvas');
  const sparkCanvas = document.getElementById('kernel-spark');
  const rosterEl = document.getElementById('node-roster');
  const kernelLogEl = document.getElementById('kernel-log');
  const hudNodeCountEl = document.getElementById('hud-node-count');
  const hudTargetEl = document.getElementById('hud-target');
  const deckClockEl = document.getElementById('deck-clock');
  const deckCountsEl = document.getElementById('deck-counts');
  const sparkStatusEl = document.getElementById('spark-status');
  const dockEl = document.getElementById('dock');
  const connDot = document.getElementById('conn-dot');
  const statPanes = document.getElementById('stat-panes');
  const statQueued = document.getElementById('stat-queued');
  const statDocked = document.getElementById('stat-docked');
  const statRate = document.getElementById('stat-rate');
  const statConn = document.getElementById('stat-conn');
  const queuePanelEl = document.getElementById('pending-queue-panel');
  const queueCountEl = document.getElementById('queue-panel-count');
  const queueListEl = document.getElementById('pending-queue-list');
  const topDrainBtn = document.getElementById('btn-top-drain');

  const MAX_DOM_LINES = 500;
  const MAX_KERNEL_LOGS = 42;
  const panes = new Map();
  let bridgeNodes = [];
  let pendingQueue = [];
  let queuedTotal = 0;
  let prevNodeStates = new Map();
  let lockedNodeId = null;
  let hoveredNodeId = null;
  let linesThisSec = 0;
  let displayRate = 0;
  let radarPaused = false;
  let standbySkipped = false;
  let pageHidden = document.hidden;
  let reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  let radarRaf = 0;
  let radarStartMs = performance.now();
  const sparkSamples = new Array(36).fill(0.12);
  let lastRenderedStandby = false;

  // Rain columns for faint edge-only matrix depth
  const EDGE_CHARS = '0123456789ABCDEF#/+:';
  const rainCols = Array.from({ length: 18 }, (_, idx) => ({
    side: idx < 9 ? 'left' : 'right',
    slot: idx % 9,
    y: Math.random() * 600,
    speed: 18 + Math.random() * 24,
    seed: Math.floor(Math.random() * 999),
  }));

  function pushKernelLog(tag, message, tone = '') {
    const row = document.createElement('div');
    row.className = 'klog-row';
    const d = new Date();
    const ts = [d.getHours(), d.getMinutes(), d.getSeconds()]
      .map((v) => String(v).padStart(2, '0')).join(':');
    const tsEl = document.createElement('span');
    tsEl.className = 'klog-ts';
    tsEl.textContent = ts;
    const tagEl = document.createElement('span');
    tagEl.className = 'klog-tag' + (tone ? ' ' + tone : '');
    tagEl.textContent = '[' + tag + ']';
    const msgEl = document.createElement('span');
    msgEl.className = 'klog-msg';
    msgEl.textContent = message;
    row.append(tsEl, tagEl, msgEl);
    kernelLogEl.appendChild(row);
    while (kernelLogEl.childElementCount > MAX_KERNEL_LOGS) {
      kernelLogEl.removeChild(kernelLogEl.firstElementChild);
    }
    kernelLogEl.scrollTop = kernelLogEl.scrollHeight;
  }

  pushKernelLog('BOOT', 'CYBERDECK MATRIX BUS INITIALIZED');

  function readThemeColors() {
    const cs = getComputedStyle(document.documentElement);
    return {
      accent: cs.getPropertyValue('--accent').trim() || '#00ff9c',
      accent2: cs.getPropertyValue('--accent-2').trim() || '#38e8ff',
      text: cs.getPropertyValue('--text').trim() || '#dafae8',
      muted: cs.getPropertyValue('--muted').trim() || '#6ba189',
      warn: cs.getPropertyValue('--warn').trim() || '#ffb000',
      err: cs.getPropertyValue('--err').trim() || '#ff3b5c',
    };
  }

  function resizeCanvasHiDpi(canvas) {
    const rect = canvas.getBoundingClientRect();
    const dpr = Math.min(2, window.devicePixelRatio || 1);
    const w = Math.max(1, Math.floor(rect.width * dpr));
    const h = Math.max(1, Math.floor(rect.height * dpr));
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
    }
    return { width: rect.width, height: rect.height, dpr };
  }

  function tierForNode(n) {
    if (n.is_local || n.live_state === 'ready_lan' || n.live_state === 'leased') return 1;
    if (n.live_state === 'ready_tailscale' || n.network_tier === 'wan') return 2;
    return 3;
  }

  function signalRank(n) {
    if (n.is_local || n.live_state === 'ready_lan' || n.live_state === 'leased') return 4;
    if (n.live_state === 'ready_tailscale') return 3;
    if (n.live_state === 'sleeping_wakeable') return 1;
    return 0;
  }

  function drawRadarFrame(nowMs) {
    if (!standbyCanvas) return;
    const { width: w, height: h, dpr } = resizeCanvasHiDpi(standbyCanvas);
    const ctx = standbyCanvas.getContext('2d');
    if (!ctx || w < 10 || h < 10) return;

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);

    const colors = readThemeColors();
    const elapsed = (nowMs - radarStartMs) / 1000;
    const cx = w * 0.5;
    const cy = h * 0.48;
    const baseR = Math.max(90, Math.min(w * 0.28, h * 0.36));

    // 1. Subtle tactical perspective grid
    ctx.save();
    ctx.strokeStyle = colors.accent;
    ctx.globalAlpha = 0.055;
    ctx.lineWidth = 1;
    const step = 44;
    for (let gx = cx % step; gx < w; gx += step) {
      ctx.beginPath();
      ctx.moveTo(gx, 0);
      ctx.lineTo(gx, h);
      ctx.stroke();
    }
    for (let gy = cy % step; gy < h; gy += step) {
      ctx.beginPath();
      ctx.moveTo(0, gy);
      ctx.lineTo(w, gy);
      ctx.stroke();
    }
    ctx.restore();

    // 2. Faint edge-only hex waterfall
    if (!reduceMotion && !radarPaused) {
      ctx.save();
      ctx.font = '10px "JetBrains Mono", monospace';
      ctx.fillStyle = colors.accent;
      for (const col of rainCols) {
        col.y = (col.y + col.speed * 0.016) % (h + 120);
        const x = col.side === 'left' ? 10 + col.slot * 11 : w - 18 - col.slot * 11;
        for (let k = 0; k < 7; k++) {
          const yy = (col.y - k * 14 + h + 120) % (h + 120) - 40;
          if (yy < 0 || yy > h) continue;
          ctx.globalAlpha = k === 0 ? 0.14 : Math.max(0.02, 0.09 - k * 0.012);
          const ch = EDGE_CHARS[(col.seed + k + Math.floor(elapsed * 2)) % EDGE_CHARS.length];
          ctx.fillText(ch, x, yy);
        }
      }
      ctx.restore();
    }

    // 3. Concentric orbital rings & degree ticks
    const ringRatios = [0.28, 0.54, 0.80, 1.04];
    ctx.save();
    ctx.strokeStyle = colors.accent;
    for (let i = 0; i < ringRatios.length; i++) {
      const r = baseR * ringRatios[i];
      ctx.globalAlpha = i === 0 ? 0.42 : 0.17;
      ctx.setLineDash(i === 2 ? [5, 6] : i === 3 ? [2, 8] : []);
      ctx.beginPath();
      ctx.arc(cx, cy, r, 0, Math.PI * 2);
      ctx.stroke();
    }
    ctx.setLineDash([]);

    // Degree markers
    ctx.globalAlpha = 0.25;
    ctx.fillStyle = colors.muted;
    ctx.font = '9.5px "JetBrains Mono", monospace';
    const outerR = baseR * 1.04;
    for (let deg = 0; deg < 360; deg += 30) {
      const rad = (deg * Math.PI) / 180;
      const x1 = cx + Math.cos(rad) * (outerR - 5);
      const y1 = cy + Math.sin(rad) * (outerR - 5);
      const x2 = cx + Math.cos(rad) * (outerR + 4);
      const y2 = cy + Math.sin(rad) * (outerR + 4);
      ctx.beginPath();
      ctx.moveTo(x1, y1);
      ctx.lineTo(x2, y2);
      ctx.stroke();
      if (deg % 90 === 0) {
        const tx = cx + Math.cos(rad) * (outerR + 14) - 10;
        const ty = cy + Math.sin(rad) * (outerR + 14) + 3;
        ctx.fillText(String(deg).padStart(3, '0'), tx, ty);
      }
    }

    // 4. Radar sweep beam
    if (!reduceMotion) {
      const sweepAngle = radarPaused ? -Math.PI / 4 : (elapsed * 0.85) % (Math.PI * 2);
      const sweepGrad = ctx.createConicGradient(sweepAngle - 0.55, cx, cy);
      sweepGrad.addColorStop(0, 'transparent');
      sweepGrad.addColorStop(0.14, colors.accent + '22');
      sweepGrad.addColorStop(0.16, colors.accent + '77');
      sweepGrad.addColorStop(0.17, 'transparent');
      ctx.globalAlpha = 0.72;
      ctx.fillStyle = sweepGrad;
      ctx.beginPath();
      ctx.arc(cx, cy, outerR, 0, Math.PI * 2);
      ctx.fill();
    }

    // 5. Rotating segmented core reticle
    const coreAngle = reduceMotion || radarPaused ? 0 : elapsed * 0.45;
    ctx.globalAlpha = 0.75;
    ctx.strokeStyle = colors.accent;
    ctx.lineWidth = 1.6;
    for (let s = 0; s < 3; s++) {
      const a0 = coreAngle + (s * Math.PI * 2) / 3;
      ctx.beginPath();
      ctx.arc(cx, cy, baseR * 0.21, a0, a0 + 1.1);
      ctx.stroke();
    }
    ctx.globalAlpha = 0.9;
    ctx.fillStyle = colors.accent;
    ctx.beginPath();
    ctx.arc(cx, cy, 4, 0, Math.PI * 2);
    ctx.fill();
    ctx.font = '700 10px "JetBrains Mono", monospace';
    ctx.textAlign = 'center';
    ctx.fillText('OPL CORE', cx, cy + 19);
    ctx.restore();

    // 6. Plot orbital Fleet nodes + Bezier links + telemetry pulses
    const focusId = hoveredNodeId || lockedNodeId;
    const total = Math.max(1, bridgeNodes.length);
    const tierBuckets = { 1: [], 2: [], 3: [] };
    for (const node of bridgeNodes) {
      tierBuckets[tierForNode(node)].push(node);
    }

    const positioned = [];
    for (const tier of [1, 2, 3]) {
      const list = tierBuckets[tier];
      const radius = baseR * (tier === 1 ? 0.54 : tier === 2 ? 0.80 : 1.04);
      const offset = tier === 1 ? -0.45 : tier === 2 ? 0.35 : -0.9;
      list.forEach((node, idx) => {
        const angle = offset + (idx / Math.max(1, list.length)) * Math.PI * 2;
        positioned.push({
          node,
          tier,
          nx: cx + Math.cos(angle) * radius,
          ny: cy + Math.sin(angle) * radius,
          angle,
        });
      });
    }

    for (const item of positioned) {
      const { node, nx, ny } = item;
      const isFocused = focusId === node.node_id;
      const dimmed = focusId && !isFocused;
      const online = node.live_state === 'ready_lan' || node.live_state === 'ready_tailscale' || node.live_state === 'leased' || node.is_local;
      const lineColor = node.live_state === 'leased'
        ? colors.warn
        : node.live_state === 'ready_tailscale'
          ? colors.accent2
          : node.live_state === 'sleeping_wakeable'
            ? '#6aa9ff'
            : online
              ? colors.accent
              : colors.muted;

      ctx.save();
      ctx.strokeStyle = lineColor;
      ctx.lineWidth = isFocused ? 1.8 : 1;
      ctx.globalAlpha = dimmed ? 0.14 : isFocused ? 0.92 : online ? 0.42 : 0.2;
      if (!online) ctx.setLineDash([4, 5]);
      const ctrlX = (cx + nx) * 0.5 + (ny - cy) * 0.12;
      const ctrlY = (cy + ny) * 0.5 - (nx - cx) * 0.12;
      ctx.beginPath();
      ctx.moveTo(cx, cy);
      ctx.quadraticCurveTo(ctrlX, ctrlY, nx, ny);
      ctx.stroke();
      ctx.setLineDash([]);

      // Moving telemetry packet along active arc
      if (online && !reduceMotion && !radarPaused) {
        const t = (elapsed * (node.live_state === 'ready_lan' ? 0.65 : 0.38) + item.angle) % 1;
        const px = (1 - t) * (1 - t) * cx + 2 * (1 - t) * t * ctrlX + t * t * nx;
        const py = (1 - t) * (1 - t) * cy + 2 * (1 - t) * t * ctrlY + t * t * ny;
        ctx.globalAlpha = dimmed ? 0.2 : 0.95;
        ctx.fillStyle = lineColor;
        ctx.beginPath();
        ctx.arc(px, py, isFocused ? 2.8 : 2, 0, Math.PI * 2);
        ctx.fill();
      }

      // Node dot + target lock reticle
      ctx.globalAlpha = dimmed ? 0.3 : 1;
      ctx.fillStyle = lineColor;
      ctx.beginPath();
      ctx.arc(nx, ny, isFocused ? 5.5 : 4, 0, Math.PI * 2);
      ctx.fill();

      if (isFocused) {
        ctx.strokeStyle = lineColor;
        ctx.lineWidth = 1.3;
        ctx.beginPath();
        ctx.arc(nx, ny, 11, 0, Math.PI * 2);
        ctx.stroke();
        ctx.beginPath();
        ctx.moveTo(nx - 16, ny);
        ctx.lineTo(nx - 8, ny);
        ctx.moveTo(nx + 8, ny);
        ctx.lineTo(nx + 16, ny);
        ctx.moveTo(nx, ny - 16);
        ctx.lineTo(nx, ny - 8);
        ctx.moveTo(nx, ny + 8);
        ctx.lineTo(nx, ny + 16);
        ctx.stroke();
      }

      const nMaxSlots = typeof node.max_slots === 'number' && node.max_slots >= 1 ? node.max_slots : 1;
      const nUsedSlots = typeof node.used_slots === 'number' && node.used_slots >= 0 ? node.used_slots : (node.active_lease_owner ? 1 : 0);
      const nHeldTags = Array.isArray(node.held_exclusive_tags) ? node.held_exclusive_tags : [];
      const slotHud = (nMaxSlots > 1 || nUsedSlots > 0)
        ? (' [' + nUsedSlots + '/' + nMaxSlots + (nHeldTags.length ? ' 🔒' + nHeldTags.join(',') : '') + ']')
        : '';
      ctx.font = (isFocused ? '700 ' : '600 ') + '10.5px "JetBrains Mono", monospace';
      ctx.textAlign = nx >= cx ? 'left' : 'right';
      const labelX = nx >= cx ? nx + 11 : nx - 11;
      ctx.fillStyle = colors.text;
      ctx.fillText(node.node_id, labelX, ny - 2);
      ctx.font = '9.5px "JetBrains Mono", monospace';
      ctx.fillStyle = lineColor;
      ctx.fillText(String(node.live_state || 'offline').toUpperCase() + slotHud, labelX, ny + 10);
      ctx.restore();
    }

    if (total === 0) {
      ctx.save();
      ctx.fillStyle = colors.muted;
      ctx.font = '11px "JetBrains Mono", monospace';
      ctx.textAlign = 'center';
      ctx.fillText('AWAITING FLEET PROBE SNAPSHOT…', cx, cy + baseR * 0.42);
      ctx.restore();
    }
  }

  function drawSparkline() {
    if (!sparkCanvas) return;
    const { width: w, height: h, dpr } = resizeCanvasHiDpi(sparkCanvas);
    const ctx = sparkCanvas.getContext('2d');
    if (!ctx || w < 10) return;
    const colors = readThemeColors();
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    ctx.strokeStyle = colors.accent;
    ctx.lineWidth = 1.4;
    ctx.beginPath();
    sparkSamples.forEach((v, i) => {
      const x = (i / (sparkSamples.length - 1)) * w;
      const y = h - 2 - Math.min(1, Math.max(0.05, v)) * (h - 4);
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    });
    ctx.stroke();
  }

  function shouldAnimateRadar() {
    const hasVisiblePanes = Array.from(panes.values()).some((p) => !p.data.docked);
    return !hasVisiblePanes && !radarPaused && !standbySkipped && !pageHidden && !reduceMotion;
  }

  function syncRadarLoop() {
    if (shouldAnimateRadar()) {
      if (!radarRaf) {
        const tick = (now) => {
          if (!shouldAnimateRadar()) {
            radarRaf = 0;
            return;
          }
          drawRadarFrame(now);
          radarRaf = requestAnimationFrame(tick);
        };
        radarRaf = requestAnimationFrame(tick);
      }
    } else {
      if (radarRaf) {
        cancelAnimationFrame(radarRaf);
        radarRaf = 0;
      }
      const hasVisiblePanes = Array.from(panes.values()).some((p) => !p.data.docked);
      if (!hasVisiblePanes && !standbySkipped && !pageHidden) {
        drawRadarFrame(performance.now());
      }
    }
  }

  // --- Pure Aspect-Aware BSP Layout ---
  function computeBspRects(ids, aspect) {
    if (!ids.length) return [];
    const out = [];
    function part(list, x, y, w, h) {
      if (!list.length) return;
      if (list.length === 1) {
        out.push({ id: list[0], x, y, w, h });
        return;
      }
      const n1 = Math.ceil(list.length / 2);
      const ratio = list.length === 3 ? 0.52 : n1 / list.length;
      if (w * aspect >= h * 1.05) {
        const w1 = w * ratio;
        part(list.slice(0, n1), x, y, w1, h);
        part(list.slice(n1), x + w1, y, w - w1, h);
      } else {
        const h1 = h * ratio;
        part(list.slice(0, n1), x, y, w, h1);
        part(list.slice(n1), x, y + h1, w, h - h1);
      }
    }
    part(ids, 0, 0, 100, 100);
    return out;
  }

  // --- Lightweight Safe ANSI SGR Parser ---
  const ANSI_16 = [
    '#2e3436','#ff5555','#50fa7b','#f1fa8c','#58a6ff','#ff79c6','#8be9fd','#e6edf3',
    '#6e7681','#ff6e6e','#69ff94','#ffffa5','#79c0ff','#ff92df','#a4ffff','#ffffff'
  ];
  function color256(n) {
    if (n < 16) return ANSI_16[n];
    if (n >= 232) {
      const g = 8 + (n - 232) * 10;
      return 'rgb(' + g + ',' + g + ',' + g + ')';
    }
    const idx = n - 16;
    const r = Math.floor(idx / 36), g = Math.floor((idx % 36) / 6), b = idx % 6;
    const map = [0, 95, 135, 175, 215, 255];
    return 'rgb(' + map[r] + ',' + map[g] + ',' + map[b] + ')';
  }
  function escHtml(s) {
    return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  }
  function ansiToHtml(text) {
    if (!text) return '';
    const clean = text.replace(/\\x1b\\[[0-9;?]*[A-HJKSTfmin]/g, (m) => m.endsWith('m') ? m : '');
    let fg = null, bg = null, bold = false, dim = false, under = false;
    let out = '', lastIdx = 0;
    const re = /\\x1b\\[([0-9;]*)m/g;
    let match;
    function wrap(seg) {
      if (!seg) return '';
      const escaped = escHtml(seg);
      const styles = [];
      if (fg) styles.push('color:' + fg);
      if (bg) styles.push('background:' + bg);
      if (bold) styles.push('font-weight:700');
      if (dim) styles.push('opacity:0.65');
      if (under) styles.push('text-decoration:underline');
      return styles.length ? '<span style="' + styles.join(';') + '">' + escaped + '</span>' : escaped;
    }
    while ((match = re.exec(clean)) !== null) {
      out += wrap(clean.slice(lastIdx, match.index));
      lastIdx = re.lastIndex;
      const codes = match[1] === '' ? [0] : match[1].split(';').map(Number);
      for (let i = 0; i < codes.length; i++) {
        const c = codes[i];
        if (c === 0) { fg = bg = null; bold = dim = under = false; }
        else if (c === 1) bold = true;
        else if (c === 2) dim = true;
        else if (c === 4) under = true;
        else if (c === 22) { bold = false; dim = false; }
        else if (c === 24) under = false;
        else if (c === 39) fg = null;
        else if (c === 49) bg = null;
        else if (c >= 30 && c <= 37) fg = ANSI_16[c - 30];
        else if (c >= 90 && c <= 97) fg = ANSI_16[c - 90 + 8];
        else if (c >= 40 && c <= 47) bg = ANSI_16[c - 40];
        else if (c === 38 && codes[i + 1] === 5 && codes[i + 2] !== undefined) {
          fg = color256(codes[i + 2]); i += 2;
        } else if (c === 48 && codes[i + 1] === 5 && codes[i + 2] !== undefined) {
          bg = color256(codes[i + 2]); i += 2;
        } else if (c === 38 && codes[i + 1] === 2 && codes[i + 4] !== undefined) {
          fg = 'rgb(' + codes[i+2] + ',' + codes[i+3] + ',' + codes[i+4] + ')'; i += 4;
        }
      }
    }
    out += wrap(clean.slice(lastIdx));
    return out;
  }

  async function postAction(action, paneId, extra = {}) {
    try {
      await fetch('/matrix/action', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          ...(authToken ? { Authorization: 'Bearer ' + authToken } : {}),
        },
        body: JSON.stringify({ action, paneId, ...extra }),
      });
    } catch {}
  }

  function formatQueueWaitReason(reason) {
    if (!reason) return 'QUEUED';
    if (reason === 'slot_capacity_exceeded') return 'SLOTS FULL';
    if (String(reason).startsWith('exclusive_tag_conflict')) {
      const tagPart = String(reason).split(':')[1];
      return tagPart ? ('TAG LOCK:' + tagPart.toUpperCase()) : 'TAG LOCK';
    }
    if (reason === 'all_candidates_busy') return 'ALL BUSY';
    if (reason === 'active_lease') return 'LEASE HELD';
    if (reason === 'host_busy') return 'HOST BUSY';
    if (reason === 'host_interactive_busy') return 'INTERACTIVE BUSY';
    return String(reason).toUpperCase().slice(0, 22);
  }

  function renderPendingQueue(emitLog = false) {
    const count = Math.max(pendingQueue.length, Number(queuedTotal) || 0);
    if (statQueued) {
      statQueued.textContent = String(count);
      statQueued.style.color = count > 0 ? 'var(--warn)' : '';
    }
    if (topDrainBtn) {
      topDrainBtn.style.display = count > 0 ? 'inline-block' : 'none';
    }
    if (!queuePanelEl || !queueListEl || !queueCountEl) return;
    queueCountEl.textContent = String(count);
    queuePanelEl.classList.toggle('hidden', count === 0);
    queueListEl.innerHTML = '';

    pendingQueue.forEach((item, idx) => {
      const card = document.createElement('div');
      card.className = 'queue-item';
      const top = document.createElement('div');
      top.className = 'queue-item-top';
      const left = document.createElement('span');
      const pos = typeof item.position === 'number' ? item.position : (idx + 1);
      const tagsTxt = Array.isArray(item.exclusive_tags) && item.exclusive_tags.length
        ? (' · 🔒' + item.exclusive_tags.join(','))
        : '';
      left.textContent =
        '#' + pos + ' ' + (item.target_host || 'auto').toUpperCase() +
        ' · ' + (item.slots || 1) + 'S' + tagsTxt +
        ' · ' + formatQueueWaitReason(item.wait_reason);

      const cancelBtn = document.createElement('button');
      cancelBtn.type = 'button';
      cancelBtn.className = 'queue-cancel-btn';
      cancelBtn.textContent = '✕';
      cancelBtn.title = '取消排队任务 ' + item.queue_id;
      cancelBtn.onclick = () => {
        pushKernelLog('QUEUE', 'CANCEL ' + item.queue_id, 'warn');
        postAction('cancel_queued', undefined, { queueId: item.queue_id });
      };
      top.append(left, cancelBtn);

      const cmd = document.createElement('div');
      cmd.className = 'queue-item-cmd';
      cmd.textContent = item.summary || item.kind || item.queue_id;
      cmd.title = item.summary || '';
      card.append(top, cmd);
      queueListEl.appendChild(card);
    });

    if (emitLog && count > 0) {
      pushKernelLog('QUEUE', count + ' PENDING WORKLOAD(S) WAITING FOR SLOTS', 'warn');
    }
  }

  function renderBridgeStandby(emitDiffLog = false) {
    rosterEl.innerHTML = '';
    let onlineCount = 0;
    let lanCount = 0;
    let wolCount = 0;
    let totalOnlineMaxSlots = 0;
    let totalUsedSlots = 0;

    for (const n of bridgeNodes) {
      const st = n.live_state || 'offline';
      const prevSt = prevNodeStates.get(n.node_id);
      if (emitDiffLog && prevSt && prevSt !== st) {
        pushKernelLog('NODE', n.node_id + ' ' + prevSt.toUpperCase() + ' -> ' + st.toUpperCase(), st === 'offline' ? 'warn' : '');
      }
      prevNodeStates.set(n.node_id, st);

      const isOnline = st === 'ready_lan' || st === 'ready_tailscale' || st === 'leased' || n.is_local;
      const maxSlots = typeof n.max_slots === 'number' && n.max_slots >= 1 ? n.max_slots : 1;
      const usedSlots = typeof n.used_slots === 'number' && n.used_slots >= 0
        ? n.used_slots
        : (n.active_lease_owner ? 1 : 0);
      const heldTags = Array.isArray(n.held_exclusive_tags) ? n.held_exclusive_tags : [];

      if (isOnline) {
        onlineCount++;
        totalOnlineMaxSlots += maxSlots;
      }
      totalUsedSlots += usedSlots;
      if (st === 'ready_lan' || n.is_local) lanCount++;
      if (st === 'sleeping_wakeable') wolCount++;

      const row = document.createElement('button');
      row.type = 'button';
      row.className = 'node-row' + (lockedNodeId === n.node_id ? ' locked' : '');
      row.onmouseenter = () => {
        hoveredNodeId = n.node_id;
        hudTargetEl.textContent = 'LOCK // ' + n.node_id.toUpperCase();
        if (radarPaused || reduceMotion) drawRadarFrame(performance.now());
      };
      row.onmouseleave = () => {
        hoveredNodeId = null;
        hudTargetEl.textContent = lockedNodeId ? ('LOCK // ' + lockedNodeId.toUpperCase()) : 'TARGET // AUTO-ROUTING';
        if (radarPaused || reduceMotion) drawRadarFrame(performance.now());
      };
      row.onclick = () => {
        lockedNodeId = lockedNodeId === n.node_id ? null : n.node_id;
        hudTargetEl.textContent = lockedNodeId ? ('LOCK // ' + lockedNodeId.toUpperCase()) : 'TARGET // AUTO-ROUTING';
        renderBridgeStandby(false);
        drawRadarFrame(performance.now());
      };

      const top = document.createElement('div');
      top.className = 'node-row-top';
      const title = document.createElement('div');
      title.className = 'node-title';
      const dot = document.createElement('span');
      dot.className = 'node-dot ' + st;
      const nameSpan = document.createElement('span');
      nameSpan.className = 'label';
      nameSpan.textContent = n.display_name || n.node_id;
      title.append(dot, nameSpan);

      const rank = signalRank(n);
      const bars = document.createElement('span');
      bars.className = 'sig-bars s' + rank;
      bars.setAttribute('aria-hidden', 'true');
      bars.innerHTML = '<i></i><i></i><i></i><i></i>';
      top.append(title, bars);

      const meta = document.createElement('div');
      meta.className = 'node-row-meta';
      const idSpan = document.createElement('span');
      idSpan.className = 'id-code';
      const siteStr = n.site ? String(n.site).toUpperCase() : 'POOL';
      const tagLockStr = heldTags.length ? (' · 🔒' + heldTags.join(',')) : '';
      idSpan.textContent = n.node_id + ' · ' + siteStr + tagLockStr;

      const isFullyOccupied = st === 'leased' || Boolean(n.exclusive_node_held) || usedSlots >= maxSlots;
      const tagSpan = document.createElement('span');
      tagSpan.className = 'node-tag' + (isFullyOccupied ? ' leased' : usedSlots > 0 ? ' partial' : '');
      if (isFullyOccupied && isOnline) {
        tagSpan.textContent = 'LEASED ' + usedSlots + '/' + maxSlots;
      } else if (usedSlots > 0) {
        tagSpan.textContent = usedSlots + '/' + maxSlots + ' BUSY';
      } else if (isOnline && maxSlots > 1) {
        tagSpan.textContent = (st === 'ready_tailscale' ? 'TAIL ' : 'LAN ') + '0/' + maxSlots;
      } else {
        tagSpan.textContent = st === 'ready_lan'
          ? 'LAN'
          : st === 'ready_tailscale'
            ? 'TAILNET'
            : st === 'sleeping_wakeable'
              ? 'WOL'
              : 'OFF';
      }
      meta.append(idSpan, tagSpan);

      row.append(top, meta);
      rosterEl.appendChild(row);
    }

    hudNodeCountEl.textContent = onlineCount + '/' + bridgeNodes.length + ' READY';
    const qCount = Math.max(pendingQueue.length, Number(queuedTotal) || 0);
    deckCountsEl.innerHTML =
      '<span>NODES <b>' + bridgeNodes.length + '</b></span>' +
      '<span>ONLINE <b>' + onlineCount + '</b></span>' +
      '<span>SLOTS <b>' + totalUsedSlots + '/' + totalOnlineMaxSlots + '</b></span>' +
      (qCount > 0 ? ('<span>QUEUED <b style="color:var(--warn)">' + qCount + '</b></span>') : ('<span>WOL <b>' + wolCount + '</b></span>'));
    if (!radarRaf) drawRadarFrame(performance.now());
  }

  function createPaneDom(paneData) {
    const el = document.createElement('section');
    el.className = 'pane spawning';
    el.dataset.paneId = paneData.paneId;

    const card = document.createElement('div');
    card.className = 'pane-card';

    const track = document.createElement('div');
    track.className = 'linger-track';
    const lingerEl = document.createElement('div');
    lingerEl.className = 'linger-fill';
    track.appendChild(lingerEl);

    const head = document.createElement('div');
    head.className = 'pane-head';
    const meta = document.createElement('div');
    meta.className = 'pane-meta';
    const right = document.createElement('div');
    right.className = 'pane-right';
    const timerEl = document.createElement('span');
    timerEl.className = 'pane-timer';

    const pinBtn = document.createElement('button');
    pinBtn.className = 'icon-btn';
    pinBtn.textContent = '📌';
    pinBtn.title = '固定窗格（阻止自动回收）';
    pinBtn.onclick = (e) => {
      e.stopPropagation();
      const entry = panes.get(paneData.paneId);
      if (!entry) return;
      postAction(entry.data.pinned ? 'unpin' : 'pin', paneData.paneId);
    };

    const dockBtn = document.createElement('button');
    dockBtn.className = 'icon-btn';
    dockBtn.textContent = '▁';
    dockBtn.title = '最小化至底栏 Dock';
    dockBtn.onclick = (e) => {
      e.stopPropagation();
      postAction('dock', paneData.paneId);
    };

    const closeBtn = document.createElement('button');
    closeBtn.className = 'icon-btn';
    closeBtn.textContent = '✕';
    closeBtn.title = '立即关闭窗格';
    closeBtn.onclick = (e) => {
      e.stopPropagation();
      postAction('dismiss', paneData.paneId);
    };

    right.append(timerEl, pinBtn, dockBtn, closeBtn);
    head.append(meta, right);

    const bodyEl = document.createElement('div');
    bodyEl.className = 'pane-body';
    const jumpBtn = document.createElement('button');
    jumpBtn.className = 'jump-live';
    jumpBtn.textContent = '↓ LIVE';

    const entry = {
      data: paneData,
      el,
      bodyEl,
      headMetaEl: meta,
      timerEl,
      lingerEl,
      pinBtn,
      jumpBtn,
      stickBottom: true,
      partial: '',
      pendingChunks: [],
    };

    bodyEl.addEventListener('scroll', () => {
      const dist = bodyEl.scrollHeight - bodyEl.scrollTop - bodyEl.clientHeight;
      entry.stickBottom = dist < 28;
      jumpBtn.classList.toggle('visible', !entry.stickBottom);
    });
    jumpBtn.onclick = () => {
      entry.stickBottom = true;
      bodyEl.scrollTop = bodyEl.scrollHeight;
      jumpBtn.classList.remove('visible');
    };

    card.addEventListener('mouseenter', () => {
      if (entry.data.lifecycle === 'lingering' && !entry.data.pinned) {
        postAction('freeze', paneData.paneId);
      }
    });
    card.addEventListener('mouseleave', () => {
      if (entry.data.lingerFrozen) {
        postAction('unfreeze', paneData.paneId);
      }
    });

    card.append(track, head, bodyEl, jumpBtn);
    el.appendChild(card);
    stageEl.appendChild(el);
    setTimeout(() => el.classList.remove('spawning'), 260);
    return entry;
  }

  function appendLineDom(entry, lineText, replaceLast) {
    if (replaceLast && entry.bodyEl.lastElementChild) {
      entry.bodyEl.lastElementChild.innerHTML = ansiToHtml(lineText);
      return;
    }
    const div = document.createElement('div');
    div.className = 'term-line';
    div.innerHTML = ansiToHtml(lineText);
    entry.bodyEl.appendChild(div);
    while (entry.bodyEl.childElementCount > MAX_DOM_LINES) {
      entry.bodyEl.removeChild(entry.bodyEl.firstElementChild);
    }
  }

  function flushEntryChunks(entry) {
    if (!entry.pendingChunks.length) return;
    const joined = entry.partial + entry.pendingChunks.join('').replace(/\\r\\n/g, '\\n');
    entry.pendingChunks.length = 0;
    const parts = joined.split('\\n');
    entry.partial = parts.pop() || '';
    for (const seg of parts) {
      const cr = seg.split('\\r');
      const eff = cr[cr.length - 1];
      if (cr.length > 1 && seg.startsWith('\\r')) {
        appendLineDom(entry, eff, true);
      } else {
        appendLineDom(entry, eff, false);
        linesThisSec++;
      }
    }
    if (entry.partial.includes('\\r')) {
      const cr = entry.partial.split('\\r');
      appendLineDom(entry, cr[cr.length - 1], entry.partial.startsWith('\\r'));
      entry.partial = '';
    }
    if (entry.stickBottom) {
      entry.bodyEl.scrollTop = entry.bodyEl.scrollHeight;
    }
  }

  function updatePaneHeader(entry) {
    const d = entry.data;
    entry.el.dataset.state = d.lifecycle;
    entry.el.dataset.status = d.status;
    entry.el.classList.toggle('collapsing', d.lifecycle === 'collapsing');
    entry.pinBtn.classList.toggle('active', Boolean(d.pinned));

    entry.headMetaEl.innerHTML = '';
    const nodeBadge = document.createElement('span');
    nodeBadge.className = 'badge';
    nodeBadge.textContent = (d.woken ? '⚡ ' : '') + d.executedOn;

    const chanBadge = document.createElement('span');
    chanBadge.className = 'badge chan';
    chanBadge.textContent = (d.routeChannel || 'local').toUpperCase() + ' · ' + d.taskCategory;

    entry.headMetaEl.append(nodeBadge, chanBadge);

    if (d.lifecycle === 'lingering' || d.lifecycle === 'collapsing') {
      const stBadge = document.createElement('span');
      const ok = d.status === 'completed';
      stBadge.className = 'badge ' + (ok ? 'exit-ok' : 'exit-err');
      stBadge.textContent = ok ? ('EXIT ' + (d.exitCode ?? 0) + ' ✓') : (d.status === 'timed_out' ? 'TIMEOUT ✗' : 'EXIT ' + (d.exitCode ?? 1) + ' ✗');
      entry.headMetaEl.appendChild(stBadge);
      if (d.lingerFrozen && !d.pinned) {
        const pBadge = document.createElement('span');
        pBadge.className = 'badge paused';
        pBadge.textContent = '⏸ PAUSED';
        entry.headMetaEl.appendChild(pBadge);
      }
    }

    const cmdSpan = document.createElement('span');
    cmdSpan.className = 'pane-cmd';
    cmdSpan.textContent = d.commandSummary;
    cmdSpan.title = d.commandSummary;
    entry.headMetaEl.appendChild(cmdSpan);
  }

  function relayout() {
    const visibleIds = [];
    const dockedItems = [];
    for (const [id, entry] of panes.entries()) {
      if (entry.data.docked) {
        entry.el.style.display = 'none';
        dockedItems.push(entry.data);
      } else {
        entry.el.style.display = 'block';
        visibleIds.push(id);
      }
    }

    const nowStandby = visibleIds.length === 0;
    standbyEl.classList.toggle('hidden', !nowStandby);
    if (nowStandby !== lastRenderedStandby) {
      lastRenderedStandby = nowStandby;
      if (nowStandby) pushKernelLog('STAGE', 'ALL PANES RECLAIMED -> STANDBY RADAR');
    }
    syncRadarLoop();

    statPanes.textContent = String(visibleIds.length);
    statDocked.textContent = String(dockedItems.length);

    dockEl.classList.toggle('visible', dockedItems.length > 0);
    dockEl.innerHTML = '';
    for (const d of dockedItems) {
      const chip = document.createElement('div');
      chip.className = 'dock-chip';
      chip.textContent = '▣ ' + d.executedOn + ' · ' + d.commandSummary.slice(0, 38);
      chip.onclick = () => postAction('undock', d.paneId);
      dockEl.appendChild(chip);
    }

    if (!visibleIds.length) return;
    const rect = stageEl.getBoundingClientRect();
    const aspect = rect.height > 0 ? rect.width / rect.height : 16 / 9;
    const bsp = computeBspRects(visibleIds, aspect);
    for (const cell of bsp) {
      const entry = panes.get(cell.id);
      if (!entry) continue;
      entry.el.style.left = cell.x + '%';
      entry.el.style.top = cell.y + '%';
      entry.el.style.width = cell.w + '%';
      entry.el.style.height = cell.h + '%';
    }
  }

  function upsertPane(paneData, replaceLines) {
    let entry = panes.get(paneData.paneId);
    const isNew = !entry;
    const prevDocked = entry?.data?.docked;
    if (!entry) {
      entry = createPaneDom(paneData);
      panes.set(paneData.paneId, entry);
      replaceLines = true;
      pushKernelLog('SPAWN', paneData.executedOn + ' :: ' + paneData.commandSummary.slice(0, 42));
    }
    entry.data = paneData;
    if (replaceLines && Array.isArray(paneData.lines)) {
      entry.bodyEl.innerHTML = '';
      for (const ln of paneData.lines) {
        appendLineDom(entry, ln, false);
      }
      if (entry.stickBottom) entry.bodyEl.scrollTop = entry.bodyEl.scrollHeight;
    }
    updatePaneHeader(entry);
    if (isNew || prevDocked !== paneData.docked) {
      relayout();
    }
  }

  let rafScheduled = false;
  function scheduleFlush() {
    if (rafScheduled) return;
    rafScheduled = true;
    requestAnimationFrame(() => {
      rafScheduled = false;
      for (const entry of panes.values()) {
        flushEntryChunks(entry);
      }
    });
  }

  setInterval(() => {
    const now = Date.now();
    displayRate = linesThisSec;
    linesThisSec = 0;
    statRate.textContent = String(displayRate);

    const d = new Date(now);
    const hh = String(d.getHours()).padStart(2, '0');
    const mm = String(d.getMinutes()).padStart(2, '0');
    const ss = String(d.getSeconds()).padStart(2, '0');
    const ms = String(d.getMilliseconds()).padStart(3, '0');
    deckClockEl.textContent = hh + ':' + mm + ':' + ss + '.' + ms;

    const level = Math.min(1, 0.1 + displayRate / 40 + panes.size * 0.12);
    sparkSamples.push(level);
    sparkSamples.shift();
    if (!standbySkipped && !pageHidden && panes.size === 0) {
      drawSparkline();
      sparkStatusEl.textContent = radarPaused ? 'RADAR PAUSED' : 'ONLINE // WATCHING BUS';
    }

    for (const entry of panes.values()) {
      const pd = entry.data;
      if (pd.lifecycle === 'running' || pd.lifecycle === 'spawning') {
        const sec = Math.max(0, (now - Date.parse(pd.startedAt)) / 1000);
        entry.timerEl.textContent = sec.toFixed(1) + 's';
        entry.lingerEl.style.transform = 'scaleX(1)';
      } else if (pd.lifecycle === 'lingering') {
        const durSec = ((pd.durationMs || 0) / 1000).toFixed(1) + 's';
        const rssTxt = pd.peakRssMb ? (' · ' + Math.round(pd.peakRssMb) + 'MB') : '';
        entry.timerEl.textContent = durSec + rssTxt;
        if (pd.pinned) {
          entry.lingerEl.style.transform = 'scaleX(1)';
        } else if (!pd.lingerFrozen && pd.lingerTotalMs > 0) {
          pd.lingerRemainingMs = Math.max(0, pd.lingerRemainingMs - 250);
          entry.lingerEl.style.transform = 'scaleX(' + (pd.lingerRemainingMs / pd.lingerTotalMs).toFixed(3) + ')';
        }
      }
    }
  }, 250);

  // Content visibility + page visibility conservation
  standbyEl.addEventListener('contentvisibilityautostatechange', (event) => {
    standbySkipped = Boolean(event.skipped);
    syncRadarLoop();
  });
  document.addEventListener('visibilitychange', () => {
    pageHidden = document.hidden;
    syncRadarLoop();
  });
  window.addEventListener('resize', () => {
    relayout();
    if (lastRenderedStandby) {
      drawRadarFrame(performance.now());
      drawSparkline();
    }
  });

  // --- Toolbar Controls ---
  const triggerDemo = () => {
    pushKernelLog('SWARM', 'TRIGGERED 5-NODE DEMO CHOREOGRAPHY');
    postAction('demo_swarm');
  };
  const triggerQueueDrain = () => {
    pushKernelLog('QUEUE', 'MANUAL DRAIN REQUESTED');
    postAction('drain_queue');
  };
  document.getElementById('btn-demo').onclick = triggerDemo;
  document.getElementById('btn-deck-demo').onclick = triggerDemo;
  document.getElementById('btn-clear').onclick = () => postAction('clear_finished');
  const queueDrainBtn = document.getElementById('btn-queue-drain');
  if (queueDrainBtn) queueDrainBtn.onclick = triggerQueueDrain;
  if (topDrainBtn) topDrainBtn.onclick = triggerQueueDrain;

  const radarBtn = document.getElementById('btn-radar');
  function toggleRadarPause() {
    radarPaused = !radarPaused;
    radarBtn.textContent = radarPaused ? '▶ RADAR' : '⏸ RADAR';
    pushKernelLog('RADAR', radarPaused ? 'SWEEP PAUSED BY OPERATOR' : 'SWEEP RESUMED');
    syncRadarLoop();
  }
  radarBtn.onclick = toggleRadarPause;

  const nativeHost = window.webkit?.messageHandlers?.matrixHost || null;
  let nativeFullscreen = false;
  const fsBtn = document.getElementById('btn-fs');

  function syncFsButton(isFull) {
    if (!fsBtn) return;
    fsBtn.textContent = isFull ? '⤢ EXIT' : '⛶ FULL';
    fsBtn.classList.toggle('primary', Boolean(isFull));
    fsBtn.title = isFull ? '退出全屏 (F / Esc)' : '全屏模式 (F)';
  }

  window.__oplMatrixSetFullscreenState = (isFull, safeTopPx = 0) => {
    nativeFullscreen = Boolean(isFull);
    const safeTop = nativeFullscreen && Number(safeTopPx) > 0 ? Math.round(Number(safeTopPx)) : 0;
    document.documentElement.dataset.nativeFs = nativeFullscreen ? '1' : '0';
    document.documentElement.style.setProperty('--native-safe-top', safeTop + 'px');
    syncFsButton(nativeFullscreen);
    requestAnimationFrame(() => {
      relayout();
      if (lastRenderedStandby) {
        drawRadarFrame(performance.now());
        drawSparkline();
      }
    });
  };

  const linkBtn = document.getElementById('btn-link');
  linkBtn.onclick = async () => {
    const targetUrl = authToken
      ? (location.origin + location.pathname + '?token=' + encodeURIComponent(authToken))
      : (location.origin + location.pathname);
    try {
      if (nativeHost) {
        nativeHost.postMessage({ action: 'copyText', text: targetUrl });
      } else {
        await navigator.clipboard.writeText(targetUrl);
      }
      linkBtn.textContent = 'COPIED ✓';
      pushKernelLog('AUTH', authToken ? 'COPIED TOKENIZED URL TO CLIPBOARD' : 'COPIED COOKIE-AUTH URL');
      setTimeout(() => { linkBtn.textContent = '🔗 LINK'; }, 1500);
    } catch {}
  };

  const themes = ['phosphor', 'amber', 'obsidian'];
  const themeBtn = document.getElementById('btn-theme');
  function cycleTheme() {
    const cur = document.documentElement.dataset.theme || 'phosphor';
    const next = themes[(themes.indexOf(cur) + 1) % themes.length];
    document.documentElement.dataset.theme = next;
    themeBtn.textContent = 'THEME: ' + next.toUpperCase();
    drawRadarFrame(performance.now());
    drawSparkline();
  }
  themeBtn.onclick = cycleTheme;

  const crtBtn = document.getElementById('btn-crt');
  function toggleCrt() {
    const next = document.documentElement.dataset.crt === 'on' ? 'off' : 'on';
    document.documentElement.dataset.crt = next;
    crtBtn.textContent = 'CRT: ' + next.toUpperCase();
  }
  crtBtn.onclick = toggleCrt;

  function toggleFs() {
    if (nativeHost) {
      nativeHost.postMessage({ action: 'toggleFullscreen' });
      return;
    }
    if (!document.fullscreenElement) document.documentElement.requestFullscreen?.();
    else document.exitFullscreen?.();
  }
  if (fsBtn) fsBtn.onclick = toggleFs;
  document.addEventListener('fullscreenchange', () => {
    if (!nativeHost) syncFsButton(Boolean(document.fullscreenElement));
  });

  window.addEventListener('keydown', (e) => {
    if (e.target && e.target.closest && e.target.closest('input, textarea, select')) return;
    if (e.key === 'Escape' && nativeHost && nativeFullscreen) {
      e.preventDefault();
      nativeHost.postMessage({ action: 'exitFullscreen' });
      return;
    }
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const k = e.key.toLowerCase();
    if (k === 'f') toggleFs();
    else if (k === 's') triggerDemo();
    else if (k === 't') cycleTheme();
    else if (k === 'c') toggleCrt();
    else if (k === 'p') toggleRadarPause();
  });

  // --- SSE Live Stream Connection ---
  function connectSse() {
    const qs = authToken ? ('?token=' + encodeURIComponent(authToken)) : '';
    const es = new EventSource('/matrix/events' + qs);
    es.onopen = () => {
      connDot.classList.remove('disconnected');
      statConn.textContent = 'LIVE SSE';
      pushKernelLog('SSE', 'EVENT STREAM LOCKED :: READY');
    };
    es.onerror = () => {
      connDot.classList.add('disconnected');
      statConn.textContent = 'RECONNECTING…';
      pushKernelLog('SSE', 'LINK INTERRUPTED -> RETRYING', 'warn');
    };
    es.onmessage = (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === 'snapshot') {
          const incoming = new Set((msg.panes || []).map((p) => p.paneId));
          for (const [id, entry] of panes.entries()) {
            if (!incoming.has(id)) {
              entry.el.remove();
              panes.delete(id);
            }
          }
          for (const p of msg.panes || []) upsertPane(p, true);
          bridgeNodes = msg.bridgeNodes || [];
          pendingQueue = msg.pendingQueue || [];
          queuedTotal = typeof msg.queuedTotal === 'number' ? msg.queuedTotal : pendingQueue.length;
          renderPendingQueue(false);
          renderBridgeStandby(false);
          pushKernelLog('MESH', 'SYNCED ' + bridgeNodes.length + ' FLEET NODES');
          relayout();
        } else if (msg.type === 'pane_upsert') {
          upsertPane(msg.pane, false);
        } else if (msg.type === 'pane_chunk') {
          const entry = panes.get(msg.paneId);
          if (entry) {
            if (entry.data.lifecycle === 'spawning') {
              entry.data.lifecycle = 'running';
              updatePaneHeader(entry);
            }
            entry.pendingChunks.push(msg.chunk);
            scheduleFlush();
          }
        } else if (msg.type === 'pane_remove') {
          const entry = panes.get(msg.paneId);
          if (entry) {
            pushKernelLog('RECLAIM', entry.data.executedOn + ' (' + entry.data.status.toUpperCase() + ')');
            entry.el.remove();
            panes.delete(msg.paneId);
            relayout();
          }
        } else if (msg.type === 'bridge_nodes') {
          bridgeNodes = msg.bridgeNodes || [];
          renderBridgeStandby(true);
        } else if (msg.type === 'pending_queue') {
          pendingQueue = msg.pendingQueue || [];
          queuedTotal = typeof msg.queuedTotal === 'number' ? msg.queuedTotal : pendingQueue.length;
          renderPendingQueue(true);
          renderBridgeStandby(false);
        }
      } catch {}
    };
  }

  drawSparkline();
  syncRadarLoop();
  connectSse();
})();
</script>
</body>
</html>`;
}
