export interface BspRect {
  id: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

/**
 * Pure aspect-aware Binary Space Partitioning (BSP) layout engine.
 * Returns percentage coordinates [0..100] so the DOM can position panes without unmounting.
 */
export function computeBspRects(paneIds: string[], viewportAspect = 16 / 9): BspRect[] {
  if (paneIds.length === 0) return [];
  const safeAspect = Number.isFinite(viewportAspect) && viewportAspect > 0.1 ? viewportAspect : 16 / 9;
  const out: BspRect[] = [];
  const r3 = (n: number) => Math.round(n * 1000) / 1000;

  function partition(ids: string[], x: number, y: number, w: number, h: number): void {
    if (!ids.length) return;
    if (ids.length === 1) {
      out.push({ id: ids[0], x: r3(x), y: r3(y), w: r3(w), h: r3(h) });
      return;
    }
    const n1 = Math.ceil(ids.length / 2);
    const ratio = ids.length === 3 ? 0.52 : n1 / ids.length;
    if (w * safeAspect >= h * 1.05) {
      const w1 = w * ratio;
      partition(ids.slice(0, n1), x, y, w1, h);
      partition(ids.slice(n1), x + w1, y, w - w1, h);
    } else {
      const h1 = h * ratio;
      partition(ids.slice(0, n1), x, y, w, h1);
      partition(ids.slice(n1), x, y + h1, w, h - h1);
    }
  }

  partition(paneIds, 0, 0, 100, 100);
  return out;
}

const cleanVersion = (v?: string) => String(v || '0.3.7').replace(/[<>"'&]/g, '');

export function renderMatrixAuthHtml(opts: { version?: string } = {}): string {
  const version = cleanVersion(opts.version);
  return `<!DOCTYPE html>
<html lang="zh-CN" data-theme="phosphor">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>OPL Fleet Matrix · Access Gate</title>
<style>
  :root {
    --opl-bg-canvas: #040806; --opl-bg-surface: rgba(8,15,12,0.92); --opl-border: rgba(0,255,156,0.32);
    --opl-accent: #00ff9c; --opl-ink-primary: #dafae8; --opl-ink-muted: #6ea48b;
    --bg: var(--opl-bg-canvas); --panel: var(--opl-bg-surface); --border: var(--opl-border);
    --accent: var(--opl-accent); --accent-dim: rgba(0,255,156,0.12);
    --text: var(--opl-ink-primary); --muted: var(--opl-ink-muted); --err: #ff4769;
    --font-mono: "JetBrains Mono", "SF Mono", "Menlo", "Monaco", monospace;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 100%; height: 100%; color: var(--text); font-family: var(--font-mono);
    display: grid; place-items: center; padding: 20px;
    background: radial-gradient(circle at 50% 35%, rgba(0,255,156,0.08), transparent 55%),
      linear-gradient(rgba(0,255,156,0.03) 1px, transparent 1px),
      linear-gradient(90deg, rgba(0,255,156,0.03) 1px, transparent 1px), var(--bg);
    background-size: 100% 100%, 28px 28px, 28px 28px, 100% 100%;
  }
  .gate-card {
    width: min(100%, 500px); background: var(--panel); border: 1px solid var(--border);
    box-shadow: 0 24px 64px rgba(0,0,0,0.7), 0 0 32px rgba(0,255,156,0.08);
    padding: 26px 28px; position: relative;
  }
  .gate-card::before {
    content: ""; position: absolute; inset: 0; pointer-events: none; border: 1px solid transparent;
    background: linear-gradient(135deg, rgba(0,255,156,0.4), transparent 22%, transparent 78%, rgba(0,255,156,0.4)) border-box;
    -webkit-mask: linear-gradient(#fff 0 0) padding-box, linear-gradient(#fff 0 0);
    -webkit-mask-composite: xor; mask-composite: exclude;
  }
  .gate-head {
    display: flex; align-items: center; justify-content: space-between; font-size: 11px; color: var(--err);
    letter-spacing: 0.14em; margin-bottom: 14px;
  }
  h1 { font-size: 18px; letter-spacing: 0.08em; color: var(--accent); margin-bottom: 8px; }
  p { font-size: 12px; line-height: 1.6; color: var(--muted); margin-bottom: 18px; }
  form { display: flex; gap: 8px; margin-bottom: 16px; }
  input {
    flex: 1; background: rgba(0,0,0,0.45); border: 1px solid var(--border); color: var(--text); padding: 9px 11px;
    font: 12px var(--font-mono); outline: none;
  }
  input:focus { border-color: var(--accent); box-shadow: 0 0 0 2px var(--accent-dim); }
  button {
    background: var(--accent-dim); border: 1px solid var(--accent); color: var(--accent); padding: 9px 14px;
    font: 700 11px var(--font-mono); letter-spacing: 0.08em; cursor: pointer;
    transition: background-color 140ms ease, color 140ms ease;
  }
  button:hover { background: var(--accent); color: #02120a; }
  .hint-box {
    border-top: 1px solid rgba(0,255,156,0.16); padding-top: 14px; display: flex; flex-direction: column; gap: 8px;
    font-size: 11px; color: var(--muted);
  }
  .cmd-row {
    display: flex; align-items: center; justify-content: space-between; background: rgba(0,0,0,0.4);
    border: 1px solid rgba(0,255,156,0.18); padding: 6px 10px; color: var(--text);
  }
  .cmd-row button { padding: 3px 8px; font-size: 10px; }</style>
</head>
<body>
  <section class="gate-card" aria-label="Matrix Access Gate">
    <div class="gate-head"><span>HTTP 401 // TOKEN REQUIRED</span><span>MATRIX v${version}</span></div>
    <h1>OPL FLEET MATRIX // GATE LOCKED</h1>
    <p>本视窗由独立只读令牌保护，防止局域网越权探测。请粘贴本机 <code style="color:var(--text)">matrix-view.token</code> 解锁（一次鉴权后将写入 HttpOnly 会话 Cookie 支持刷新），或使用下方快捷入口打开。</p>
    <form method="GET" action="/matrix">
      <input type="password" name="token" placeholder="粘贴 matrix-view.token…" autocomplete="off" required />
      <button type="submit">UNLOCK ↵</button>
    </form>
    <div class="hint-box">
      <div>快捷方式：右键右上角菜单栏 <b style="color:var(--text)">OPL Fleet Bridge</b> 图标 → 打开算力矩阵视窗（<b style="color:var(--text)">⌘M</b>）</div>
      <div class="cmd-row"><code>opl-fleet matrix</code><button type="button" id="copy-cli">COPY CMD</button></div>
    </div>
  </section>
  <script>
    const copyBtn = document.getElementById('copy-cli');
    if (copyBtn) copyBtn.onclick = async () => {
      try {
        await navigator.clipboard.writeText('opl-fleet matrix');
        copyBtn.textContent = 'COPIED ✓';
        setTimeout(() => { copyBtn.textContent = 'COPY CMD'; }, 1400);
      } catch {}
    };
  </script>
</body>
</html>`;
}

export function renderMatrixHtml(opts: { version?: string } = {}): string {
  const version = cleanVersion(opts.version);
  return `<!DOCTYPE html>
<html lang="zh-CN" data-theme="phosphor" data-crt="on">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>OPL Fleet Matrix · Live Dispatch Wall</title>
<style>
  :root {
    --native-safe-top: 0px; --opl-bg-canvas: #040807; --opl-bg-surface: rgba(8,15,13,0.90);
    --opl-border: rgba(0,255,156,0.24); --opl-accent: #00ff9c; --opl-ink-primary: #dafae8; --opl-ink-muted: #6ba189;
    --bg: var(--opl-bg-canvas); --bg-elev: var(--opl-bg-surface); --pane-bg: rgba(5,11,9,0.94); --hud-bg: rgba(6,13,10,0.78);
    --border: var(--opl-border); --border-active: rgba(0,255,156,0.74); --accent: var(--opl-accent); --accent-2: #38e8ff;
    --accent-dim: rgba(0,255,156,0.13); --text: var(--opl-ink-primary); --muted: var(--opl-ink-muted);
    --ok: #00ff9c; --err: #ff3b5c; --warn: #ffb000;
    --font-mono: "JetBrains Mono", "SF Mono", "Menlo", "Monaco", "Consolas", monospace;
  }
  button:focus-visible, input:focus-visible, select:focus-visible { outline: 1.5px solid var(--accent); outline-offset: 2px; }
  html[data-theme="amber"] {
    --bg: #080502; --bg-elev: rgba(18,12,5,0.91); --pane-bg: rgba(12,8,3,0.95); --hud-bg: rgba(16,10,4,0.78);
    --border: rgba(255,176,0,0.28); --border-active: rgba(255,176,0,0.80); --accent: #ffb000; --accent-2: #ffe082;
    --accent-dim: rgba(255,176,0,0.14); --text: #ffe9b8; --muted: #ad843a; --ok: #ffd166;
  }
  html[data-theme="obsidian"] {
    --bg: #05080f; --bg-elev: rgba(10,16,28,0.91); --pane-bg: rgba(7,11,20,0.95); --hud-bg: rgba(8,14,24,0.78);
    --border: rgba(88,166,255,0.26); --border-active: rgba(88,166,255,0.78); --accent: #58a6ff; --accent-2: #38d891;
    --accent-dim: rgba(88,166,255,0.14); --text: #e6edf3; --muted: #7c8b9e; --ok: #3fb950;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  html, body {
    width: 100%; height: 100%; overflow: hidden; background: var(--bg); color: var(--text); font: 12px var(--font-mono);
    -webkit-font-smoothing: antialiased;
  }
  html[data-crt="on"] body::after {
    content: ""; position: fixed; inset: 0; pointer-events: none; z-index: 900; opacity: 0.52;
    background: linear-gradient(rgba(18,16,16,0) 50%, rgba(0,0,0,0.22) 50%), radial-gradient(circle at center, transparent 60%, rgba(0,0,0,0.44) 100%);
    background-size: 100% 3px, 100% 100%;
  }
  #app { display: flex; flex-direction: column; width: 100%; height: 100%; }
  #topbar {
    height: 38px; flex-shrink: 0; display: flex; align-items: center; justify-content: space-between; padding: 0 12px;
    background: var(--bg-elev); border-bottom: 1px solid var(--border); z-index: 20; gap: 10px;
  }
  html[data-native-fs="1"] #topbar { height: calc(38px + var(--native-safe-top)); padding-top: var(--native-safe-top); }
  .brand { display: flex; align-items: center; gap: 10px; font-weight: 700; letter-spacing: 0.08em; color: var(--accent); white-space: nowrap; }
  .pulse-dot { width: 8px; height: 8px; border-radius: 50%; background: var(--accent); box-shadow: 0 0 10px var(--accent); }
  @media (prefers-reduced-motion: no-preference) { .pulse-dot { animation: pulse 2.2s infinite ease-in-out; } }
  .pulse-dot.disconnected { background: var(--err); box-shadow: 0 0 10px var(--err); }
  @keyframes pulse { 0%, 100% { opacity: 1; transform: scale(1); } 50% { opacity: 0.45; transform: scale(0.85); } }
  .hud-stats { display: flex; align-items: center; gap: 14px; color: var(--muted); font-size: 11px; font-variant-numeric: tabular-nums; }
  .hud-stats b { color: var(--text); font-weight: 600; }
  .toolbar { display: flex; align-items: center; gap: 6px; }
  .btn {
    background: rgba(255,255,255,0.03); color: var(--text); border: 1px solid var(--border); border-radius: 3px;
    padding: 4px 9px; font: 11px var(--font-mono); cursor: pointer;
    transition: background-color 140ms ease, border-color 140ms ease, color 140ms ease; white-space: nowrap;
  }
  .btn:hover { background: var(--accent-dim); border-color: var(--border-active); color: var(--accent); }
  .btn.primary { background: var(--accent-dim); border-color: var(--border-active); color: var(--accent); font-weight: 600; }
  #stage-wrap { position: relative; flex: 1; overflow: hidden; padding: 4px; }
  #bsp-stage { position: relative; width: 100%; height: 100%; z-index: 4; pointer-events: none; }
  #standby {
    position: absolute; inset: 0; overflow: hidden; transition: opacity 240ms ease; z-index: 2;
    content-visibility: auto; contain-intrinsic-size: auto none auto 640px;
  }
  #standby.hidden { opacity: 0; pointer-events: none; }
  #standby-canvas { position: absolute; inset: 0; width: 100%; height: 100%; display: block; }
  .hud-overlay {
    position: relative; z-index: 3; width: 100%; height: 100%; display: grid;
    grid-template-columns: 274px minmax(0,1fr) 288px; gap: 12px; padding: 12px; pointer-events: none;
  }
  .hud-col {
    display: flex; flex-direction: column; min-height: 0; background: var(--hud-bg); border: 1px solid var(--border);
    backdrop-filter: blur(8px); -webkit-backdrop-filter: blur(8px); pointer-events: auto; position: relative;
    clip-path: polygon(0 0, calc(100% - 10px) 0, 100% 10px, 100% 100%, 10px 100%, 0 calc(100% - 10px));
  }
  .hud-col-head {
    display: flex; align-items: center; justify-content: space-between; padding: 8px 11px;
    border-bottom: 1px solid var(--border); font-size: 10.5px; font-weight: 700; letter-spacing: 0.12em;
    color: var(--accent); background: rgba(255,255,255,0.02); flex-shrink: 0;
  }
  .hud-col-head span.sub { color: var(--muted); font-weight: 500; letter-spacing: 0.06em; }
  #node-roster, .queue-list, #kernel-log, .pane-body { scrollbar-width: thin; scrollbar-color: var(--border) transparent; }
  #node-roster { flex: 1; overflow-y: auto; padding: 8px; display: flex; flex-direction: column; gap: 6px; }
  .node-row {
    width: 100%; text-align: left; background: rgba(255,255,255,0.02); border: 1px solid rgba(255,255,255,0.07);
    padding: 7px 9px; color: var(--text); font-family: var(--font-mono); cursor: pointer;
    transition: border-color 140ms ease, background-color 140ms ease, transform 140ms ease;
    clip-path: polygon(0 0, calc(100% - 7px) 0, 100% 7px, 100% 100%, 0 100%);
  }
  .node-row:hover, .node-row.locked { border-color: var(--border-active); background: var(--accent-dim); }
  .node-row-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; margin-bottom: 4px; }
  .node-title { display: flex; align-items: center; gap: 7px; min-width: 0; font-size: 11.5px; font-weight: 600; }
  .node-title span.label, .node-row-meta .id-code { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .node-dot { width: 7px; height: 7px; border-radius: 50%; flex-shrink: 0; background: var(--muted); }
  .node-dot.ready_lan { background: var(--ok); box-shadow: 0 0 8px var(--ok); }
  .node-dot.ready_tailscale { background: var(--accent-2); box-shadow: 0 0 8px var(--accent-2); }
  .node-dot.leased { background: var(--warn); box-shadow: 0 0 8px var(--warn); }
  .node-dot.sleeping_wakeable { background: #6aa9ff; box-shadow: 0 0 6px rgba(106,169,255,0.6); }
  .sig-bars { display: inline-flex; align-items: flex-end; gap: 2px; height: 11px; flex-shrink: 0; }
  .sig-bars i { display: block; width: 3px; background: rgba(255,255,255,0.14); }
  .sig-bars i:nth-child(1) { height: 3px; } .sig-bars i:nth-child(2) { height: 6px; }
  .sig-bars i:nth-child(3) { height: 8px; } .sig-bars i:nth-child(4) { height: 11px; }
  .sig-bars.s4 i { background: var(--ok); } .sig-bars.s3 i:nth-child(-n+3) { background: var(--accent-2); }
  .sig-bars.s2 i:nth-child(-n+2) { background: var(--warn); } .sig-bars.s1 i:nth-child(1) { background: #6aa9ff; }
  .node-row-meta {
    display: flex; align-items: center; justify-content: space-between; gap: 6px; font-size: 10px; color: var(--muted);
    letter-spacing: 0.03em;
  }
  .node-tag { color: var(--accent); font-weight: 600; white-space: nowrap; }
  .node-tag.leased { color: var(--warn); } .node-tag.partial { color: var(--accent-2); }
  .queue-panel {
    border-bottom: 1px solid var(--border); background: rgba(255,176,0,0.05); max-height: 210px; display: flex;
    flex-direction: column; flex-shrink: 0;
  }
  .queue-panel.hidden { display: none; }
  .queue-panel-head {
    display: flex; align-items: center; justify-content: space-between; padding: 6px 10px;
    border-bottom: 1px solid rgba(255,176,0,0.2); font-size: 10px; font-weight: 700; letter-spacing: 0.09em;
    color: var(--warn);
  }
  .queue-drain-btn { padding: 2px 7px; font-size: 9.5px; border-color: rgba(255,176,0,0.5); color: var(--warn); }
  .queue-list { overflow-y: auto; padding: 6px 8px; display: flex; flex-direction: column; gap: 5px; }
  .queue-item { background: rgba(0,0,0,0.36); border: 1px solid rgba(255,176,0,0.22); padding: 5px 7px; display: flex; flex-direction: column; gap: 3px; }
  .queue-item-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; font-size: 10px; color: var(--warn); font-weight: 600; }
  .queue-item-cmd { font-size: 10px; color: var(--text); opacity: 0.86; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .queue-cancel-btn {
    background: transparent; border: 1px solid rgba(255,255,255,0.14); color: var(--muted);
    font: 9.5px var(--font-mono); padding: 0 5px; cursor: pointer;
  }
  .queue-cancel-btn:hover { border-color: var(--err); color: var(--err); }
  .hud-center { display: flex; flex-direction: column; justify-content: space-between; min-width: 0; pointer-events: none; }
  .center-reticle-bar {
    display: flex; align-items: flex-start; justify-content: space-between; padding: 4px 6px; font-size: 10px;
    letter-spacing: 0.12em; color: var(--muted); font-variant-numeric: tabular-nums;
  }
  .corner-box { background: var(--hud-bg); border: 1px solid var(--border); padding: 5px 10px; display: flex; flex-direction: column; gap: 2px; }
  .corner-box b { color: var(--accent); font-weight: 700; }
  .center-deck {
    pointer-events: auto; align-self: center; background: var(--hud-bg); border: 1px solid var(--border-active);
    backdrop-filter: blur(8px); -webkit-backdrop-filter: blur(8px); padding: 9px 14px; display: flex;
    align-items: center; gap: 14px; box-shadow: 0 12px 32px rgba(0,0,0,0.55), 0 0 22px var(--accent-dim);
    clip-path: polygon(10px 0, 100% 0, 100% calc(100% - 10px), calc(100% - 10px) 100%, 0 100%, 0 10px);
    margin-bottom: 4px;
  }
  .deck-clock { font-size: 14px; font-weight: 700; color: var(--accent); letter-spacing: 0.08em; font-variant-numeric: tabular-nums; white-space: nowrap; }
  .deck-counts {
    display: flex; align-items: center; gap: 8px; font-size: 10.5px; color: var(--muted);
    font-variant-numeric: tabular-nums; white-space: nowrap;
  }
  .deck-counts b { color: var(--text); }
  .deck-keys { font-size: 10px; color: var(--muted); letter-spacing: 0.06em; white-space: nowrap; }
  .spark-wrap {
    height: 44px; border-bottom: 1px solid var(--border); padding: 6px 10px; display: flex; flex-direction: column;
    justify-content: space-between; flex-shrink: 0; background: rgba(0,0,0,0.25);
  }
  .spark-head { display: flex; justify-content: space-between; font-size: 9.5px; color: var(--muted); letter-spacing: 0.09em; }
  #kernel-spark { width: 100%; height: 20px; display: block; }
  #kernel-log { flex: 1; overflow-y: auto; padding: 8px 10px; font-size: 10.5px; line-height: 1.5; display: flex; flex-direction: column; gap: 4px; }
  .klog-row { display: flex; gap: 6px; align-items: baseline; word-break: break-all; }
  .klog-ts { color: var(--muted); flex-shrink: 0; font-variant-numeric: tabular-nums; }
  .klog-tag { color: var(--accent); font-weight: 700; flex-shrink: 0; }
  .klog-tag.warn { color: var(--warn); } .klog-tag.err { color: var(--err); }
  .klog-msg { color: var(--text); opacity: 0.88; }
  @media (max-width: 1020px) {
    .hud-overlay { grid-template-columns: minmax(0,1fr); grid-template-rows: 1fr auto; }
    .hud-col, .deck-keys { display: none; }
    .center-deck { flex-wrap: wrap; justify-content: center; gap: 8px; }
  }
  .pane {
    position: absolute; padding: 3px; pointer-events: auto; z-index: 5;
    transition: left 340ms cubic-bezier(0.22,1,0.36,1), top 340ms cubic-bezier(0.22,1,0.36,1),
      width 340ms cubic-bezier(0.22,1,0.36,1), height 340ms cubic-bezier(0.22,1,0.36,1),
      opacity 260ms ease, transform 260ms ease;
  }
  .pane.spawning { animation: paneSpawn 240ms cubic-bezier(0.22,1,0.36,1); }
  @media (prefers-reduced-motion: reduce) { .pane { transition: opacity 150ms ease; } .pane.spawning { animation: none; } }
  @keyframes paneSpawn { from { opacity: 0; transform: scale(0.975); } to { opacity: 1; transform: scale(1); } }
  .pane.collapsing { opacity: 0; transform: scale(0.96); pointer-events: none; }
  .pane-card {
    position: relative; display: flex; flex-direction: column; width: 100%; height: 100%; background: var(--pane-bg);
    border: 1px solid var(--border); border-radius: 5px; overflow: hidden; box-shadow: 0 8px 24px rgba(0,0,0,0.45);
  }
  .pane[data-state="running"] .pane-card { border-color: var(--border-active); }
  .pane[data-status="completed"] .pane-card { border-color: var(--ok); box-shadow: 0 0 16px rgba(0,255,156,0.14); }
  .pane[data-status="failed"] .pane-card, .pane[data-status="timed_out"] .pane-card {
    border-color: var(--err); box-shadow: 0 0 18px rgba(255,59,92,0.22);
  }
  .linger-track { height: 2px; width: 100%; background: rgba(255,255,255,0.05); overflow: hidden; flex-shrink: 0; }
  .linger-fill {
    height: 100%; width: 100%; background: var(--accent); transform-origin: left center;
    transition: transform 180ms linear, background-color 180ms ease;
  }
  .pane[data-status="completed"] .linger-fill { background: var(--ok); }
  .pane[data-status="failed"] .linger-fill, .pane[data-status="timed_out"] .linger-fill { background: var(--err); }
  .pane-head {
    display: flex; align-items: center; justify-content: space-between; padding: 5px 8px;
    background: rgba(255,255,255,0.025); border-bottom: 1px solid rgba(255,255,255,0.06); gap: 8px; flex-shrink: 0;
  }
  .pane-meta { display: flex; align-items: center; gap: 6px; min-width: 0; overflow: hidden; }
  .badge {
    padding: 1px 6px; border-radius: 3px; font-size: 10px; font-weight: 600; background: var(--accent-dim);
    color: var(--accent); border: 1px solid var(--border); white-space: nowrap;
  }
  .badge.chan { color: var(--text); background: rgba(255,255,255,0.06); border-color: transparent; }
  .badge.exit-ok { background: rgba(0,255,156,0.16); color: var(--ok); border-color: var(--ok); }
  .badge.exit-err { background: rgba(255,59,92,0.2); color: var(--err); border-color: var(--err); }
  .badge.paused { background: rgba(255,176,0,0.18); color: var(--warn); border-color: var(--warn); }
  .pane-cmd { color: var(--text); font-size: 11px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; opacity: 0.92; }
  .pane-right { display: flex; align-items: center; gap: 6px; flex-shrink: 0; }
  .pane-timer { font-size: 10.5px; color: var(--muted); white-space: nowrap; font-variant-numeric: tabular-nums; }
  .icon-btn {
    background: transparent; border: 1px solid transparent; color: var(--muted); cursor: pointer; padding: 1px 5px;
    border-radius: 3px; font: 11px var(--font-mono);
  }
  .icon-btn:hover, .icon-btn.active { color: var(--accent); border-color: var(--border); background: var(--accent-dim); }
  .pane-body {
    flex: 1; overflow-y: auto; overflow-x: hidden; padding: 8px 10px; font-size: 11.5px; line-height: 1.46;
    white-space: pre-wrap; word-break: break-all;
  }
  .term-line { min-height: 1.46em; }
  .jump-live {
    position: absolute; right: 12px; bottom: 10px; background: var(--bg-elev); color: var(--accent);
    border: 1px solid var(--border-active); border-radius: 4px; padding: 2px 8px; font-size: 10px; cursor: pointer;
    display: none;
  }
  .jump-live.visible { display: block; }
  #dock {
    display: none; align-items: center; gap: 6px; padding: 4px 10px; background: var(--bg-elev);
    border-top: 1px solid var(--border); overflow-x: auto; flex-shrink: 0;
  }
  #dock.visible { display: flex; }
  .dock-chip {
    display: flex; align-items: center; gap: 6px; padding: 3px 9px; border-radius: 4px; border: 1px solid var(--border);
    background: var(--pane-bg); color: var(--text); font-size: 11px; cursor: pointer; white-space: nowrap;
  }
  .dock-chip:hover { border-color: var(--border-active); color: var(--accent); }</style>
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
      <span>PANES <b id="stat-panes">0</b></span><span>QUEUED <b id="stat-queued">0</b></span>
      <span>DOCKED <b id="stat-docked">0</b></span><span>STREAM <b id="stat-rate">0</b> lines/s</span>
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
          <div class="hud-col-head"><span>NODE TOPOLOGY</span><span class="sub" id="hud-node-count">0/0 READY</span></div>
          <div id="node-roster"></div>
        </aside>
        <section class="hud-center" aria-label="Tactical Radar Deck">
          <div class="center-reticle-bar">
            <div class="corner-box"><span>SECTOR // <b>OPL-FLEET-CORE</b></span><span id="hud-target">TARGET // AUTO-ROUTING</span></div>
            <div class="corner-box" style="text-align:right"><span>PORT // <b>LOOPBACK:38475</b></span><span id="hud-mesh-tier">MESH // 3-RING ORBITAL</span></div>
          </div>
          <div class="center-deck">
            <span class="deck-clock" id="deck-clock">00:00:00.000</span>
            <div class="deck-counts" id="deck-counts"><span>NODES <b>0</b></span><span>ONLINE <b>0</b></span><span>WOL <b>0</b></span></div>
            <button class="btn primary" id="btn-deck-demo" type="button">▶ SIMULATE SWARM</button>
            <span class="deck-keys">[S] SWARM · [T] THEME · [C] CRT · [P] RADAR · [F] FULL</span>
          </div>
        </section>
        <aside class="hud-col" aria-label="Dispatch Kernel Bus">
          <div class="hud-col-head"><span>DISPATCH KERNEL</span><span class="sub">LIVE BUS</span></div>
          <div class="spark-wrap">
            <div class="spark-head"><span>HEARTBEAT PULSE</span><span id="spark-status">IDLE // LISTENING</span></div>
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
  const $ = (id) => document.getElementById(id);
  const mk = (tag, cls, text, attrs) => {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text !== undefined) node.textContent = text;
    if (attrs) Object.assign(node, attrs);
    return node;
  };
  const params = new URLSearchParams(location.search);
  const urlToken = params.get('token') || '';
  if (urlToken) { sessionStorage.setItem('opl_matrix_token', urlToken); history.replaceState(null, '', location.pathname); }
  const authToken = sessionStorage.getItem('opl_matrix_token') || '';

  const stageEl = $('bsp-stage'), standbyEl = $('standby'), standbyCanvas = $('standby-canvas'), sparkCanvas = $('kernel-spark');
  const rosterEl = $('node-roster'), kernelLogEl = $('kernel-log'), hudNodeCountEl = $('hud-node-count'), hudTargetEl = $('hud-target');
  const deckClockEl = $('deck-clock'), deckCountsEl = $('deck-counts'), sparkStatusEl = $('spark-status'), dockEl = $('dock');
  const connDot = $('conn-dot'), statPanes = $('stat-panes'), statQueued = $('stat-queued'), statDocked = $('stat-docked');
  const statRate = $('stat-rate'), statConn = $('stat-conn'), queuePanelEl = $('pending-queue-panel'), queueCountEl = $('queue-panel-count');
  const queueListEl = $('pending-queue-list'), topDrainBtn = $('btn-top-drain');

  const MAX_DOM_LINES = 500, MAX_KERNEL_LOGS = 42, panes = new Map(), sparkSamples = new Array(36).fill(0.12);
  let bridgeNodes = [], pendingQueue = [], queuedTotal = 0, prevNodeStates = new Map();
  let lockedNodeId = null, hoveredNodeId = null, linesThisSec = 0, displayRate = 0;
  let radarPaused = false, standbySkipped = false, pageHidden = document.hidden, radarRaf = 0, lastRenderedStandby = false;
  const reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  const radarStartMs = performance.now();
  const EDGE_CHARS = '0123456789ABCDEF#/+:';
  const rainCols = Array.from({ length: 18 }, (_, i) => ({
    side: i < 9 ? 'left' : 'right',
    slot: i % 9,
    y: Math.random() * 600,
    speed: 18 + Math.random() * 24,
    seed: Math.floor(Math.random() * 999),
  }));
  const pad2 = (v) => String(v).padStart(2, '0');

  function pushKernelLog(tag, message, tone = '') {
    const d = new Date();
    const row = mk('div', 'klog-row');
    row.append(
      mk('span', 'klog-ts', [d.getHours(), d.getMinutes(), d.getSeconds()].map(pad2).join(':')),
      mk('span', 'klog-tag' + (tone ? ' ' + tone : ''), '[' + tag + ']'),
      mk('span', 'klog-msg', message),
    );
    kernelLogEl.appendChild(row);
    while (kernelLogEl.childElementCount > MAX_KERNEL_LOGS) kernelLogEl.removeChild(kernelLogEl.firstElementChild);
    kernelLogEl.scrollTop = kernelLogEl.scrollHeight;
  }
  pushKernelLog('BOOT', 'CYBERDECK MATRIX BUS INITIALIZED');

  function readThemeColors() {
    const cs = getComputedStyle(document.documentElement);
    const get = (k, fb) => cs.getPropertyValue(k).trim() || fb;
    return {
      accent: get('--accent', '#00ff9c'),
      accent2: get('--accent-2', '#38e8ff'),
      text: get('--text', '#dafae8'),
      muted: get('--muted', '#6ba189'),
      warn: get('--warn', '#ffb000'),
      err: get('--err', '#ff3b5c'),
    };
  }
  function resizeCanvasHiDpi(canvas) {
    const rect = canvas.getBoundingClientRect(), dpr = Math.min(2, window.devicePixelRatio || 1);
    const w = Math.max(1, Math.floor(rect.width * dpr)), h = Math.max(1, Math.floor(rect.height * dpr));
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    return { width: rect.width, height: rect.height, dpr };
  }
  const tierForNode = (n) =>
    (n.is_local || n.live_state === 'ready_lan' || n.live_state === 'leased')
      ? 1 : (n.live_state === 'ready_tailscale' || n.network_tier === 'wan') ? 2 : 3;
  const signalRank = (n) =>
    (n.is_local || n.live_state === 'ready_lan' || n.live_state === 'leased')
      ? 4 : n.live_state === 'ready_tailscale' ? 3 : n.live_state === 'sleeping_wakeable' ? 1 : 0;

  function drawRadarFrame(nowMs) {
    if (!standbyCanvas) return;
    const { width: w, height: h, dpr } = resizeCanvasHiDpi(standbyCanvas);
    const ctx = standbyCanvas.getContext('2d');
    if (!ctx || w < 10 || h < 10) return;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    const c = readThemeColors(), elapsed = (nowMs - radarStartMs) / 1000;
    const cx = w * 0.5, cy = h * 0.48, baseR = Math.max(90, Math.min(w * 0.28, h * 0.36)), outerR = baseR * 1.04;

    ctx.save(); ctx.strokeStyle = c.accent; ctx.globalAlpha = 0.055; ctx.lineWidth = 1;
    for (let gx = cx % 44; gx < w; gx += 44) { ctx.beginPath(); ctx.moveTo(gx, 0); ctx.lineTo(gx, h); ctx.stroke(); }
    for (let gy = cy % 44; gy < h; gy += 44) { ctx.beginPath(); ctx.moveTo(0, gy); ctx.lineTo(w, gy); ctx.stroke(); }
    ctx.restore();

    if (!reduceMotion && !radarPaused) {
      ctx.save(); ctx.font = '10px "JetBrains Mono", monospace'; ctx.fillStyle = c.accent;
      for (const col of rainCols) {
        col.y = (col.y + col.speed * 0.016) % (h + 120);
        const x = col.side === 'left' ? 10 + col.slot * 11 : w - 18 - col.slot * 11;
        for (let k = 0; k < 7; k++) {
          const yy = (col.y - k * 14 + h + 120) % (h + 120) - 40;
          if (yy < 0 || yy > h) continue;
          ctx.globalAlpha = k === 0 ? 0.14 : Math.max(0.02, 0.09 - k * 0.012);
          ctx.fillText(EDGE_CHARS[(col.seed + k + Math.floor(elapsed * 2)) % EDGE_CHARS.length], x, yy);
        }
      }
      ctx.restore();
    }

    ctx.save(); ctx.strokeStyle = c.accent;
    [0.28, 0.54, 0.80, 1.04].forEach((ratio, i) => {
      ctx.globalAlpha = i === 0 ? 0.42 : 0.17;
      ctx.setLineDash(i === 2 ? [5, 6] : i === 3 ? [2, 8] : []);
      ctx.beginPath(); ctx.arc(cx, cy, baseR * ratio, 0, Math.PI * 2); ctx.stroke();
    });
    ctx.setLineDash([]); ctx.globalAlpha = 0.25; ctx.fillStyle = c.muted; ctx.font = '9.5px "JetBrains Mono", monospace';
    for (let deg = 0; deg < 360; deg += 30) {
      const rad = (deg * Math.PI) / 180;
      ctx.beginPath();
      ctx.moveTo(cx + Math.cos(rad) * (outerR - 5), cy + Math.sin(rad) * (outerR - 5));
      ctx.lineTo(cx + Math.cos(rad) * (outerR + 4), cy + Math.sin(rad) * (outerR + 4));
      ctx.stroke();
      if (deg % 90 === 0) ctx.fillText(String(deg).padStart(3, '0'), cx + Math.cos(rad) * (outerR + 14) - 10, cy + Math.sin(rad) * (outerR + 14) + 3);
    }
    if (!reduceMotion) {
      const sweep = ctx.createConicGradient((radarPaused ? -Math.PI / 4 : (elapsed * 0.85) % (Math.PI * 2)) - 0.55, cx, cy);
      sweep.addColorStop(0, 'transparent'); sweep.addColorStop(0.14, c.accent + '22'); sweep.addColorStop(0.16, c.accent + '77'); sweep.addColorStop(0.17, 'transparent');
      ctx.globalAlpha = 0.72; ctx.fillStyle = sweep; ctx.beginPath(); ctx.arc(cx, cy, outerR, 0, Math.PI * 2); ctx.fill();
    }
    const coreAngle = reduceMotion || radarPaused ? 0 : elapsed * 0.45;
    ctx.globalAlpha = 0.75; ctx.strokeStyle = c.accent; ctx.lineWidth = 1.6;
    for (let s = 0; s < 3; s++) { const a0 = coreAngle + (s * Math.PI * 2) / 3; ctx.beginPath(); ctx.arc(cx, cy, baseR * 0.21, a0, a0 + 1.1); ctx.stroke(); }
    ctx.globalAlpha = 0.9; ctx.fillStyle = c.accent; ctx.beginPath(); ctx.arc(cx, cy, 4, 0, Math.PI * 2); ctx.fill();
    ctx.font = '700 10px "JetBrains Mono", monospace'; ctx.textAlign = 'center'; ctx.fillText('OPL CORE', cx, cy + 19); ctx.restore();

    const focusId = hoveredNodeId || lockedNodeId, buckets = { 1: [], 2: [], 3: [] };
    for (const node of bridgeNodes) buckets[tierForNode(node)].push(node);
    const positioned = [];
    for (const tier of [1, 2, 3]) {
      const list = buckets[tier], radius = baseR * (tier === 1 ? 0.54 : tier === 2 ? 0.80 : 1.04), offset = tier === 1 ? -0.45 : tier === 2 ? 0.35 : -0.9;
      list.forEach((node, idx) => {
        const angle = offset + (idx / Math.max(1, list.length)) * Math.PI * 2;
        positioned.push({ node, nx: cx + Math.cos(angle) * radius, ny: cy + Math.sin(angle) * radius, angle });
      });
    }
    for (const { node, nx, ny, angle } of positioned) {
      const isFocused = focusId === node.node_id, dimmed = focusId && !isFocused;
      const online = node.is_local || ['ready_lan', 'ready_tailscale', 'leased'].includes(node.live_state);
      const lineColor = node.live_state === 'leased' ? c.warn
        : node.live_state === 'ready_tailscale' ? c.accent2
          : node.live_state === 'sleeping_wakeable' ? '#6aa9ff' : online ? c.accent : c.muted;
      ctx.save(); ctx.strokeStyle = lineColor; ctx.lineWidth = isFocused ? 1.8 : 1;
      ctx.globalAlpha = dimmed ? 0.14 : isFocused ? 0.92 : online ? 0.42 : 0.2;
      if (!online) ctx.setLineDash([4, 5]);
      const ctrlX = (cx + nx) * 0.5 + (ny - cy) * 0.12, ctrlY = (cy + ny) * 0.5 - (nx - cx) * 0.12;
      ctx.beginPath(); ctx.moveTo(cx, cy); ctx.quadraticCurveTo(ctrlX, ctrlY, nx, ny); ctx.stroke(); ctx.setLineDash([]);
      if (online && !reduceMotion && !radarPaused) {
        const t = (elapsed * (node.live_state === 'ready_lan' ? 0.65 : 0.38) + angle) % 1;
        ctx.globalAlpha = dimmed ? 0.2 : 0.95; ctx.fillStyle = lineColor; ctx.beginPath();
        ctx.arc((1 - t) * (1 - t) * cx + 2 * (1 - t) * t * ctrlX + t * t * nx, (1 - t) * (1 - t) * cy + 2 * (1 - t) * t * ctrlY + t * t * ny, isFocused ? 2.8 : 2, 0, Math.PI * 2);
        ctx.fill();
      }
      ctx.globalAlpha = dimmed ? 0.3 : 1; ctx.fillStyle = lineColor; ctx.beginPath(); ctx.arc(nx, ny, isFocused ? 5.5 : 4, 0, Math.PI * 2); ctx.fill();
      if (isFocused) {
        ctx.strokeStyle = lineColor; ctx.lineWidth = 1.3; ctx.beginPath(); ctx.arc(nx, ny, 11, 0, Math.PI * 2); ctx.stroke();
        ctx.beginPath();
        ctx.moveTo(nx - 16, ny); ctx.lineTo(nx - 8, ny);
        ctx.moveTo(nx + 8, ny); ctx.lineTo(nx + 16, ny);
        ctx.moveTo(nx, ny - 16); ctx.lineTo(nx, ny - 8);
        ctx.moveTo(nx, ny + 8); ctx.lineTo(nx, ny + 16);
        ctx.stroke();
      }
      const nMax = node.max_slots >= 1 ? node.max_slots : 1, nUsed = node.used_slots >= 0 ? node.used_slots : (node.active_lease_owner ? 1 : 0);
      const nTags = Array.isArray(node.held_exclusive_tags) ? node.held_exclusive_tags : [];
      const slotHud = (nMax > 1 || nUsed > 0) ? (' [' + nUsed + '/' + nMax + (nTags.length ? ' 🔒' + nTags.join(',') : '') + ']') : '';
      ctx.font = (isFocused ? '700 ' : '600 ') + '10.5px "JetBrains Mono", monospace';
      ctx.textAlign = nx >= cx ? 'left' : 'right';
      const lx = nx >= cx ? nx + 11 : nx - 11;
      ctx.fillStyle = c.text; ctx.fillText(node.node_id, lx, ny - 2);
      ctx.font = '9.5px "JetBrains Mono", monospace'; ctx.fillStyle = lineColor;
      ctx.fillText(String(node.live_state || 'offline').toUpperCase() + slotHud, lx, ny + 10);
      ctx.restore();
    }
    if (!bridgeNodes.length) {
      ctx.save(); ctx.fillStyle = c.muted; ctx.font = '11px "JetBrains Mono", monospace'; ctx.textAlign = 'center';
      ctx.fillText('AWAITING FLEET PROBE SNAPSHOT…', cx, cy + baseR * 0.42); ctx.restore();
    }
  }

  function drawSparkline() {
    if (!sparkCanvas) return;
    const { width: w, height: h, dpr } = resizeCanvasHiDpi(sparkCanvas);
    const ctx = sparkCanvas.getContext('2d');
    if (!ctx || w < 10) return;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0); ctx.clearRect(0, 0, w, h);
    ctx.strokeStyle = readThemeColors().accent; ctx.lineWidth = 1.4; ctx.beginPath();
    sparkSamples.forEach((v, i) => {
      const x = (i / (sparkSamples.length - 1)) * w;
      const y = h - 2 - Math.min(1, Math.max(0.05, v)) * (h - 4);
      if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    });
    ctx.stroke();
  }

  const shouldAnimateRadar = () => !Array.from(panes.values()).some((p) => !p.data.docked) && !radarPaused && !standbySkipped && !pageHidden && !reduceMotion;
  function syncRadarLoop() {
    if (shouldAnimateRadar()) {
      if (!radarRaf) {
        const tick = (now) => { if (!shouldAnimateRadar()) { radarRaf = 0; return; } drawRadarFrame(now); radarRaf = requestAnimationFrame(tick); };
        radarRaf = requestAnimationFrame(tick);
      }
    } else {
      if (radarRaf) { cancelAnimationFrame(radarRaf); radarRaf = 0; }
      if (!Array.from(panes.values()).some((p) => !p.data.docked) && !standbySkipped && !pageHidden) drawRadarFrame(performance.now());
    }
  }

  function computeBspRects(ids, aspect) {
    if (!ids.length) return [];
    const out = [];
    (function part(list, x, y, w, h) {
      if (!list.length) return;
      if (list.length === 1) { out.push({ id: list[0], x, y, w, h }); return; }
      const n1 = Math.ceil(list.length / 2), ratio = list.length === 3 ? 0.52 : n1 / list.length;
      if (w * aspect >= h * 1.05) { const w1 = w * ratio; part(list.slice(0, n1), x, y, w1, h); part(list.slice(n1), x + w1, y, w - w1, h); }
      else { const h1 = h * ratio; part(list.slice(0, n1), x, y, w, h1); part(list.slice(n1), x, y + h1, w, h - h1); }
    })(ids, 0, 0, 100, 100);
    return out;
  }

  const ANSI_16 = ['#2e3436','#ff5555','#50fa7b','#f1fa8c','#58a6ff','#ff79c6','#8be9fd','#e6edf3','#6e7681','#ff6e6e','#69ff94','#ffffa5','#79c0ff','#ff92df','#a4ffff','#ffffff'];
  function color256(n) {
    if (n < 16) return ANSI_16[n];
    if (n >= 232) { const g = 8 + (n - 232) * 10; return 'rgb(' + g + ',' + g + ',' + g + ')'; }
    const idx = n - 16, map = [0, 95, 135, 175, 215, 255];
    return 'rgb(' + map[Math.floor(idx / 36)] + ',' + map[Math.floor((idx % 36) / 6)] + ',' + map[idx % 6] + ')';
  }
  const escHtml = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  function ansiToHtml(text) {
    if (!text) return '';
    const clean = text.replace(/\\x1b\\[[0-9;?]*[A-HJKSTfmin]/g, (m) => m.endsWith('m') ? m : '');
    let fg = null, bg = null, bold = false, dim = false, under = false, out = '', lastIdx = 0, match;
    const re = /\\x1b\\[([0-9;]*)m/g;
    const wrap = (seg) => {
      if (!seg) return '';
      const styles = [fg && 'color:' + fg, bg && 'background:' + bg, bold && 'font-weight:700', dim && 'opacity:0.65', under && 'text-decoration:underline'].filter(Boolean);
      return styles.length ? '<span style="' + styles.join(';') + '">' + escHtml(seg) + '</span>' : escHtml(seg);
    };
    while ((match = re.exec(clean)) !== null) {
      out += wrap(clean.slice(lastIdx, match.index)); lastIdx = re.lastIndex;
      const codes = match[1] === '' ? [0] : match[1].split(';').map(Number);
      for (let i = 0; i < codes.length; i++) {
        const c = codes[i];
        if (c === 0) { fg = bg = null; bold = dim = under = false; }
        else if (c === 1) bold = true; else if (c === 2) dim = true; else if (c === 4) under = true;
        else if (c === 22) { bold = false; dim = false; } else if (c === 24) under = false;
        else if (c === 39) fg = null; else if (c === 49) bg = null;
        else if (c >= 30 && c <= 37) fg = ANSI_16[c - 30]; else if (c >= 90 && c <= 97) fg = ANSI_16[c - 82];
        else if (c >= 40 && c <= 47) bg = ANSI_16[c - 40];
        else if ((c === 38 || c === 48) && codes[i + 1] === 5 && codes[i + 2] !== undefined) {
          if (c === 38) fg = color256(codes[i + 2]); else bg = color256(codes[i + 2]);
          i += 2;
        }
        else if (c === 38 && codes[i + 1] === 2 && codes[i + 4] !== undefined) { fg = 'rgb(' + codes[i+2] + ',' + codes[i+3] + ',' + codes[i+4] + ')'; i += 4; }
      }
    }
    return out + wrap(clean.slice(lastIdx));
  }

  async function postAction(action, paneId, extra = {}) {
    try {
      await fetch('/matrix/action', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...(authToken ? { Authorization: 'Bearer ' + authToken } : {}) },
        body: JSON.stringify({ action, paneId, ...extra }),
      });
    } catch {}
  }

  const WAIT_MAP = {
    slot_capacity_exceeded: 'SLOTS FULL', all_candidates_busy: 'ALL BUSY',
    active_lease: 'LEASE HELD', host_busy: 'HOST BUSY', host_interactive_busy: 'INTERACTIVE BUSY',
  };
  function formatQueueWaitReason(reason) {
    if (!reason) return 'QUEUED';
    if (String(reason).startsWith('exclusive_tag_conflict')) { const t = String(reason).split(':')[1]; return t ? ('TAG LOCK:' + t.toUpperCase()) : 'TAG LOCK'; }
    return WAIT_MAP[reason] || String(reason).toUpperCase().slice(0, 22);
  }

  function renderPendingQueue(emitLog = false) {
    const count = Math.max(pendingQueue.length, Number(queuedTotal) || 0);
    if (statQueued) { statQueued.textContent = String(count); statQueued.style.color = count > 0 ? 'var(--warn)' : ''; }
    if (topDrainBtn) topDrainBtn.style.display = count > 0 ? 'inline-block' : 'none';
    if (!queuePanelEl || !queueListEl || !queueCountEl) return;
    queueCountEl.textContent = String(count); queuePanelEl.classList.toggle('hidden', count === 0); queueListEl.innerHTML = '';
    pendingQueue.forEach((item, idx) => {
      const tagsTxt = Array.isArray(item.exclusive_tags) && item.exclusive_tags.length ? (' · 🔒' + item.exclusive_tags.join(',')) : '';
      const pos = typeof item.position === 'number' ? item.position : idx + 1;
      const label = '#' + pos + ' ' + (item.target_host || 'auto').toUpperCase()
        + ' · ' + (item.slots || 1) + 'S' + tagsTxt + ' · ' + formatQueueWaitReason(item.wait_reason);
      const left = mk('span', '', label);
      const cancelBtn = mk('button', 'queue-cancel-btn', '✕', {
        type: 'button',
        title: '取消排队任务 ' + item.queue_id,
        onclick: () => {
          pushKernelLog('QUEUE', 'CANCEL ' + item.queue_id, 'warn');
          postAction('cancel_queued', undefined, { queueId: item.queue_id });
        },
      });
      const top = mk('div', 'queue-item-top'); top.append(left, cancelBtn);
      const card = mk('div', 'queue-item'); card.append(top, mk('div', 'queue-item-cmd', item.summary || item.kind || item.queue_id, { title: item.summary || '' }));
      queueListEl.appendChild(card);
    });
    if (emitLog && count > 0) pushKernelLog('QUEUE', count + ' PENDING WORKLOAD(S) WAITING FOR SLOTS', 'warn');
  }

  function renderBridgeStandby(emitDiffLog = false) {
    rosterEl.innerHTML = '';
    let onlineCount = 0, wolCount = 0, totalMax = 0, totalUsed = 0;
    for (const n of bridgeNodes) {
      const st = n.live_state || 'offline', prevSt = prevNodeStates.get(n.node_id);
      if (emitDiffLog && prevSt && prevSt !== st) pushKernelLog('NODE', n.node_id + ' ' + prevSt.toUpperCase() + ' -> ' + st.toUpperCase(), st === 'offline' ? 'warn' : '');
      prevNodeStates.set(n.node_id, st);
      const isOnline = n.is_local || ['ready_lan', 'ready_tailscale', 'leased'].includes(st);
      const maxSlots = n.max_slots >= 1 ? n.max_slots : 1, usedSlots = n.used_slots >= 0 ? n.used_slots : (n.active_lease_owner ? 1 : 0);
      const heldTags = Array.isArray(n.held_exclusive_tags) ? n.held_exclusive_tags : [];
      if (isOnline) { onlineCount++; totalMax += maxSlots; }
      totalUsed += usedSlots; if (st === 'sleeping_wakeable') wolCount++;
      const row = mk('button', 'node-row' + (lockedNodeId === n.node_id ? ' locked' : ''), undefined, { type: 'button' });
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
      const title = mk('div', 'node-title'); title.append(mk('span', 'node-dot ' + st), mk('span', 'label', n.display_name || n.node_id));
      const bars = mk('span', 'sig-bars s' + signalRank(n)); bars.setAttribute('aria-hidden', 'true'); bars.innerHTML = '<i></i><i></i><i></i><i></i>';
      const top = mk('div', 'node-row-top'); top.append(title, bars);
      const full = st === 'leased' || Boolean(n.exclusive_node_held) || usedSlots >= maxSlots;
      const tagText = (full && isOnline) ? ('LEASED ' + usedSlots + '/' + maxSlots)
        : usedSlots > 0 ? (usedSlots + '/' + maxSlots + ' BUSY')
          : (isOnline && maxSlots > 1) ? ((st === 'ready_tailscale' ? 'TAIL ' : 'LAN ') + '0/' + maxSlots)
            : (st === 'ready_lan' ? 'LAN' : st === 'ready_tailscale' ? 'TAILNET' : st === 'sleeping_wakeable' ? 'WOL' : 'OFF');
      const meta = mk('div', 'node-row-meta');
      const idText = n.node_id + ' · ' + (n.site ? String(n.site).toUpperCase() : 'POOL')
        + (heldTags.length ? (' · 🔒' + heldTags.join(',')) : '');
      meta.append(
        mk('span', 'id-code', idText),
        mk('span', 'node-tag' + (full ? ' leased' : usedSlots > 0 ? ' partial' : ''), tagText),
      );
      row.append(top, meta); rosterEl.appendChild(row);
    }
    hudNodeCountEl.textContent = onlineCount + '/' + bridgeNodes.length + ' READY';
    const qCount = Math.max(pendingQueue.length, Number(queuedTotal) || 0);
    const tailHtml = qCount > 0
      ? ('<span>QUEUED <b style="color:var(--warn)">' + qCount + '</b></span>')
      : ('<span>WOL <b>' + wolCount + '</b></span>');
    deckCountsEl.innerHTML = '<span>NODES <b>' + bridgeNodes.length + '</b></span>'
      + '<span>ONLINE <b>' + onlineCount + '</b></span>'
      + '<span>SLOTS <b>' + totalUsed + '/' + totalMax + '</b></span>' + tailHtml;
    if (!radarRaf) drawRadarFrame(performance.now());
  }

  function createPaneDom(paneData) {
    const el = mk('section', 'pane spawning'); el.dataset.paneId = paneData.paneId;
    const card = mk('div', 'pane-card'), track = mk('div', 'linger-track'), lingerEl = mk('div', 'linger-fill'); track.appendChild(lingerEl);
    const head = mk('div', 'pane-head'), meta = mk('div', 'pane-meta'), right = mk('div', 'pane-right'), timerEl = mk('span', 'pane-timer');
    const pinBtn = mk('button', 'icon-btn', '📌', {
      title: '固定窗格（阻止自动回收）',
      onclick: (e) => {
        e.stopPropagation();
        const en = panes.get(paneData.paneId);
        if (en) postAction(en.data.pinned ? 'unpin' : 'pin', paneData.paneId);
      },
    });
    const dockBtn = mk('button', 'icon-btn', '▁', { title: '最小化至底栏 Dock', onclick: (e) => { e.stopPropagation(); postAction('dock', paneData.paneId); } });
    const closeBtn = mk('button', 'icon-btn', '✕', { title: '立即关闭窗格', onclick: (e) => { e.stopPropagation(); postAction('dismiss', paneData.paneId); } });
    right.append(timerEl, pinBtn, dockBtn, closeBtn); head.append(meta, right);
    const bodyEl = mk('div', 'pane-body'), jumpBtn = mk('button', 'jump-live', '↓ LIVE');
    const entry = { data: paneData, el, bodyEl, headMetaEl: meta, timerEl, lingerEl, pinBtn, jumpBtn, stickBottom: true, partial: '', pendingChunks: [] };
    bodyEl.addEventListener('scroll', () => {
      entry.stickBottom = bodyEl.scrollHeight - bodyEl.scrollTop - bodyEl.clientHeight < 28;
      jumpBtn.classList.toggle('visible', !entry.stickBottom);
    });
    jumpBtn.onclick = () => { entry.stickBottom = true; bodyEl.scrollTop = bodyEl.scrollHeight; jumpBtn.classList.remove('visible'); };
    card.addEventListener('mouseenter', () => { if (entry.data.lifecycle === 'lingering' && !entry.data.pinned) postAction('freeze', paneData.paneId); });
    card.addEventListener('mouseleave', () => { if (entry.data.lingerFrozen) postAction('unfreeze', paneData.paneId); });
    card.append(track, head, bodyEl, jumpBtn); el.appendChild(card); stageEl.appendChild(el);
    setTimeout(() => el.classList.remove('spawning'), 260);
    return entry;
  }

  function appendLineDom(entry, lineText, replaceLast) {
    if (replaceLast && entry.bodyEl.lastElementChild) { entry.bodyEl.lastElementChild.innerHTML = ansiToHtml(lineText); return; }
    const div = mk('div', 'term-line'); div.innerHTML = ansiToHtml(lineText); entry.bodyEl.appendChild(div);
    while (entry.bodyEl.childElementCount > MAX_DOM_LINES) entry.bodyEl.removeChild(entry.bodyEl.firstElementChild);
  }
  function flushEntryChunks(entry) {
    if (!entry.pendingChunks.length) return;
    const joined = entry.partial + entry.pendingChunks.join('').replace(/\\r\\n/g, '\\n');
    entry.pendingChunks.length = 0;
    const parts = joined.split('\\n'); entry.partial = parts.pop() || '';
    for (const seg of parts) {
      const cr = seg.split('\\r'), eff = cr[cr.length - 1];
      if (cr.length > 1 && seg.startsWith('\\r')) appendLineDom(entry, eff, true);
      else { appendLineDom(entry, eff, false); linesThisSec++; }
    }
    if (entry.partial.includes('\\r')) { const cr = entry.partial.split('\\r'); appendLineDom(entry, cr[cr.length - 1], entry.partial.startsWith('\\r')); entry.partial = ''; }
    if (entry.stickBottom) entry.bodyEl.scrollTop = entry.bodyEl.scrollHeight;
  }
  function updatePaneHeader(entry) {
    const d = entry.data;
    entry.el.dataset.state = d.lifecycle; entry.el.dataset.status = d.status;
    entry.el.classList.toggle('collapsing', d.lifecycle === 'collapsing');
    entry.pinBtn.classList.toggle('active', Boolean(d.pinned));
    entry.headMetaEl.innerHTML = '';
    entry.headMetaEl.append(
      mk('span', 'badge', (d.woken ? '⚡ ' : '') + d.executedOn),
      mk('span', 'badge chan', (d.routeChannel || 'local').toUpperCase() + ' · ' + d.taskCategory),
    );
    if (d.lifecycle === 'lingering' || d.lifecycle === 'collapsing') {
      const ok = d.status === 'completed';
      const label = ok ? ('EXIT ' + (d.exitCode ?? 0) + ' ✓')
        : (d.status === 'timed_out' ? 'TIMEOUT ✗' : 'EXIT ' + (d.exitCode ?? 1) + ' ✗');
      entry.headMetaEl.append(mk('span', 'badge ' + (ok ? 'exit-ok' : 'exit-err'), label));
      if (d.lingerFrozen && !d.pinned) entry.headMetaEl.append(mk('span', 'badge paused', '⏸ PAUSED'));
    }
    entry.headMetaEl.append(mk('span', 'pane-cmd', d.commandSummary, { title: d.commandSummary }));
  }
  function relayout() {
    const visibleIds = [], dockedItems = [];
    for (const [id, entry] of panes.entries()) {
      entry.el.style.display = entry.data.docked ? 'none' : 'block';
      if (entry.data.docked) dockedItems.push(entry.data); else visibleIds.push(id);
    }
    const nowStandby = visibleIds.length === 0;
    standbyEl.classList.toggle('hidden', !nowStandby);
    if (nowStandby !== lastRenderedStandby) { lastRenderedStandby = nowStandby; if (nowStandby) pushKernelLog('STAGE', 'ALL PANES RECLAIMED -> STANDBY RADAR'); }
    syncRadarLoop(); statPanes.textContent = String(visibleIds.length); statDocked.textContent = String(dockedItems.length);
    dockEl.classList.toggle('visible', dockedItems.length > 0); dockEl.innerHTML = '';
    for (const d of dockedItems) {
      dockEl.appendChild(mk('div', 'dock-chip', '▣ ' + d.executedOn + ' · ' + d.commandSummary.slice(0, 38), {
        onclick: () => postAction('undock', d.paneId),
      }));
    }
    if (!visibleIds.length) return;
    const rect = stageEl.getBoundingClientRect();
    for (const cell of computeBspRects(visibleIds, rect.height > 0 ? rect.width / rect.height : 16 / 9)) {
      const e = panes.get(cell.id);
      if (e) Object.assign(e.el.style, { left: cell.x + '%', top: cell.y + '%', width: cell.w + '%', height: cell.h + '%' });
    }
  }
  function upsertPane(paneData, replaceLines) {
    let entry = panes.get(paneData.paneId);
    const isNew = !entry, prevDocked = entry?.data?.docked;
    if (!entry) {
      entry = createPaneDom(paneData);
      panes.set(paneData.paneId, entry);
      replaceLines = true;
      pushKernelLog('SPAWN', paneData.executedOn + ' :: ' + paneData.commandSummary.slice(0, 42));
    }
    entry.data = paneData;
    if (replaceLines && Array.isArray(paneData.lines)) {
      entry.bodyEl.innerHTML = ''; paneData.lines.forEach((ln) => appendLineDom(entry, ln, false));
      if (entry.stickBottom) entry.bodyEl.scrollTop = entry.bodyEl.scrollHeight;
    }
    updatePaneHeader(entry);
    if (isNew || prevDocked !== paneData.docked) relayout();
  }
  let rafScheduled = false;
  const scheduleFlush = () => { if (!rafScheduled) { rafScheduled = true; requestAnimationFrame(() => { rafScheduled = false; panes.forEach(flushEntryChunks); }); } };

  setInterval(() => {
    const now = Date.now(); displayRate = linesThisSec; linesThisSec = 0; statRate.textContent = String(displayRate);
    const d = new Date(now);
    const ms = String(d.getMilliseconds()).padStart(3, '0');
    deckClockEl.textContent = pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds()) + '.' + ms;
    sparkSamples.push(Math.min(1, 0.1 + displayRate / 40 + panes.size * 0.12)); sparkSamples.shift();
    if (!standbySkipped && !pageHidden && panes.size === 0) { drawSparkline(); sparkStatusEl.textContent = radarPaused ? 'RADAR PAUSED' : 'ONLINE // WATCHING BUS'; }
    for (const entry of panes.values()) {
      const pd = entry.data;
      if (pd.lifecycle === 'running' || pd.lifecycle === 'spawning') {
        entry.timerEl.textContent = Math.max(0, (now - Date.parse(pd.startedAt)) / 1000).toFixed(1) + 's';
        entry.lingerEl.style.transform = 'scaleX(1)';
      } else if (pd.lifecycle === 'lingering') {
        entry.timerEl.textContent = ((pd.durationMs || 0) / 1000).toFixed(1) + 's' + (pd.peakRssMb ? (' · ' + Math.round(pd.peakRssMb) + 'MB') : '');
        if (pd.pinned) entry.lingerEl.style.transform = 'scaleX(1)';
        else if (!pd.lingerFrozen && pd.lingerTotalMs > 0) {
          pd.lingerRemainingMs = Math.max(0, pd.lingerRemainingMs - 250);
          entry.lingerEl.style.transform = 'scaleX(' + (pd.lingerRemainingMs / pd.lingerTotalMs).toFixed(3) + ')';
        }
      }
    }
  }, 250);

  standbyEl.addEventListener('contentvisibilityautostatechange', (e) => { standbySkipped = Boolean(e.skipped); syncRadarLoop(); });
  document.addEventListener('visibilitychange', () => { pageHidden = document.hidden; syncRadarLoop(); });
  window.addEventListener('resize', () => { relayout(); if (lastRenderedStandby) { drawRadarFrame(performance.now()); drawSparkline(); } });

  const triggerDemo = () => { pushKernelLog('SWARM', 'TRIGGERED 5-NODE DEMO CHOREOGRAPHY'); postAction('demo_swarm'); };
  const triggerDrain = () => { pushKernelLog('QUEUE', 'MANUAL DRAIN REQUESTED'); postAction('drain_queue'); };
  $('btn-demo').onclick = triggerDemo; $('btn-deck-demo').onclick = triggerDemo; $('btn-clear').onclick = () => postAction('clear_finished');
  if ($('btn-queue-drain')) $('btn-queue-drain').onclick = triggerDrain;
  if (topDrainBtn) topDrainBtn.onclick = triggerDrain;
  const radarBtn = $('btn-radar');
  const toggleRadar = () => {
    radarPaused = !radarPaused;
    radarBtn.textContent = radarPaused ? '▶ RADAR' : '⏸ RADAR';
    pushKernelLog('RADAR', radarPaused ? 'SWEEP PAUSED BY OPERATOR' : 'SWEEP RESUMED');
    syncRadarLoop();
  };
  radarBtn.onclick = toggleRadar;

  const nativeHost = window.webkit?.messageHandlers?.matrixHost || null, fsBtn = $('btn-fs');
  let nativeFullscreen = false;
  const syncFsButton = (isFull) => {
    if (!fsBtn) return;
    fsBtn.textContent = isFull ? '⤢ EXIT' : '⛶ FULL';
    fsBtn.classList.toggle('primary', Boolean(isFull));
    fsBtn.title = isFull ? '退出全屏 (F / Esc)' : '全屏模式 (F)';
  };
  window.__oplMatrixSetFullscreenState = (isFull, safeTopPx = 0) => {
    nativeFullscreen = Boolean(isFull);
    document.documentElement.dataset.nativeFs = nativeFullscreen ? '1' : '0';
    document.documentElement.style.setProperty('--native-safe-top', (nativeFullscreen && Number(safeTopPx) > 0 ? Math.round(Number(safeTopPx)) : 0) + 'px');
    syncFsButton(nativeFullscreen);
    requestAnimationFrame(() => { relayout(); if (lastRenderedStandby) { drawRadarFrame(performance.now()); drawSparkline(); } });
  };
  const linkBtn = $('btn-link');
  linkBtn.onclick = async () => {
    const url = location.origin + location.pathname + (authToken ? '?token=' + encodeURIComponent(authToken) : '');
    try {
      if (nativeHost) nativeHost.postMessage({ action: 'copyText', text: url }); else await navigator.clipboard.writeText(url);
      linkBtn.textContent = 'COPIED ✓'; pushKernelLog('AUTH', authToken ? 'COPIED TOKENIZED URL TO CLIPBOARD' : 'COPIED COOKIE-AUTH URL');
      setTimeout(() => { linkBtn.textContent = '🔗 LINK'; }, 1500);
    } catch {}
  };
  const themes = ['phosphor', 'amber', 'obsidian'], themeBtn = $('btn-theme'), crtBtn = $('btn-crt');
  const cycleTheme = () => {
    const cur = document.documentElement.dataset.theme || 'phosphor';
    const next = themes[(themes.indexOf(cur) + 1) % themes.length];
    document.documentElement.dataset.theme = next;
    themeBtn.textContent = 'THEME: ' + next.toUpperCase();
    drawRadarFrame(performance.now());
    drawSparkline();
  };
  const toggleCrt = () => {
    const next = document.documentElement.dataset.crt === 'on' ? 'off' : 'on';
    document.documentElement.dataset.crt = next;
    crtBtn.textContent = 'CRT: ' + next.toUpperCase();
  };
  const toggleFs = () => {
    if (nativeHost) nativeHost.postMessage({ action: 'toggleFullscreen' });
    else if (!document.fullscreenElement) document.documentElement.requestFullscreen?.();
    else document.exitFullscreen?.();
  };
  themeBtn.onclick = cycleTheme; crtBtn.onclick = toggleCrt; if (fsBtn) fsBtn.onclick = toggleFs;
  document.addEventListener('fullscreenchange', () => { if (!nativeHost) syncFsButton(Boolean(document.fullscreenElement)); });
  window.addEventListener('keydown', (e) => {
    if (e.target?.closest?.('input, textarea, select')) return;
    if (e.key === 'Escape' && nativeHost && nativeFullscreen) { e.preventDefault(); nativeHost.postMessage({ action: 'exitFullscreen' }); return; }
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const fn = { f: toggleFs, s: triggerDemo, t: cycleTheme, c: toggleCrt, p: toggleRadar }[e.key.toLowerCase()];
    if (fn) fn();
  });

  function connectSse() {
    const es = new EventSource('/matrix/events' + (authToken ? '?token=' + encodeURIComponent(authToken) : ''));
    es.onopen = () => { connDot.classList.remove('disconnected'); statConn.textContent = 'LIVE SSE'; pushKernelLog('SSE', 'EVENT STREAM LOCKED :: READY'); };
    es.onerror = () => { connDot.classList.add('disconnected'); statConn.textContent = 'RECONNECTING…'; pushKernelLog('SSE', 'LINK INTERRUPTED -> RETRYING', 'warn'); };
    es.onmessage = (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === 'snapshot') {
          const incoming = new Set((msg.panes || []).map((p) => p.paneId));
          for (const [id, entry] of panes.entries()) if (!incoming.has(id)) { entry.el.remove(); panes.delete(id); }
          for (const p of msg.panes || []) upsertPane(p, true);
          bridgeNodes = msg.bridgeNodes || []; pendingQueue = msg.pendingQueue || [];
          queuedTotal = typeof msg.queuedTotal === 'number' ? msg.queuedTotal : pendingQueue.length;
          renderPendingQueue(false); renderBridgeStandby(false); pushKernelLog('MESH', 'SYNCED ' + bridgeNodes.length + ' FLEET NODES'); relayout();
        } else if (msg.type === 'pane_upsert') {
          upsertPane(msg.pane, false);
        } else if (msg.type === 'pane_chunk') {
          const entry = panes.get(msg.paneId);
          if (entry) {
            if (entry.data.lifecycle === 'spawning') { entry.data.lifecycle = 'running'; updatePaneHeader(entry); }
            entry.pendingChunks.push(msg.chunk);
            scheduleFlush();
          }
        } else if (msg.type === 'pane_remove') {
          const entry = panes.get(msg.paneId);
          if (entry) { pushKernelLog('RECLAIM', entry.data.executedOn + ' (' + entry.data.status.toUpperCase() + ')'); entry.el.remove(); panes.delete(msg.paneId); relayout(); }
        } else if (msg.type === 'bridge_nodes') {
          bridgeNodes = msg.bridgeNodes || []; renderBridgeStandby(true);
        } else if (msg.type === 'pending_queue') {
          pendingQueue = msg.pendingQueue || []; queuedTotal = typeof msg.queuedTotal === 'number' ? msg.queuedTotal : pendingQueue.length;
          renderPendingQueue(true); renderBridgeStandby(false);
        }
      } catch {}
    };
  }
  drawSparkline(); syncRadarLoop(); connectSse();
})();
</script>
</body>
</html>`;
}
