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
    --bg: #050807;
    --bg-elev: rgba(10, 18, 15, 0.88);
    --pane-bg: rgba(6, 12, 10, 0.94);
    --border: rgba(0, 255, 156, 0.24);
    --border-active: rgba(0, 255, 156, 0.72);
    --accent: #00ff9c;
    --accent-dim: rgba(0, 255, 156, 0.14);
    --text: #d8f8e8;
    --muted: #6fa38b;
    --ok: #00ff9c;
    --err: #ff3b5c;
    --warn: #ffb000;
    --font-mono: "JetBrains Mono", "SF Mono", "Menlo", "Monaco", "Consolas", monospace;
  }
  html[data-theme="amber"] {
    --bg: #090603;
    --bg-elev: rgba(20, 14, 6, 0.90);
    --pane-bg: rgba(13, 9, 4, 0.95);
    --border: rgba(255, 176, 0, 0.26);
    --border-active: rgba(255, 176, 0, 0.78);
    --accent: #ffb000;
    --accent-dim: rgba(255, 176, 0, 0.14);
    --text: #ffe9b8;
    --muted: #b0893e;
    --ok: #ffd166;
  }
  html[data-theme="obsidian"] {
    --bg: #06090f;
    --bg-elev: rgba(13, 18, 28, 0.90);
    --pane-bg: rgba(9, 13, 22, 0.95);
    --border: rgba(88, 166, 255, 0.24);
    --border-active: rgba(88, 166, 255, 0.75);
    --accent: #58a6ff;
    --accent-dim: rgba(88, 166, 255, 0.14);
    --text: #e6edf3;
    --muted: #7d8590;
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

  /* Optional subtle CRT scanline overlay */
  html[data-crt="on"] body::after {
    content: "";
    position: fixed; inset: 0;
    pointer-events: none; z-index: 900;
    background:
      linear-gradient(rgba(18, 16, 16, 0) 50%, rgba(0, 0, 0, 0.22) 50%),
      radial-gradient(circle at center, transparent 62%, rgba(0, 0, 0, 0.42) 100%);
    background-size: 100% 3px, 100% 100%;
    opacity: 0.55;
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
  .brand {
    display: flex; align-items: center; gap: 10px;
    font-weight: 700; letter-spacing: 0.08em; color: var(--accent);
    white-space: nowrap;
  }
  .pulse-dot {
    width: 8px; height: 8px; border-radius: 50%;
    background: var(--accent);
    box-shadow: 0 0 10px var(--accent);
    animation: pulse 2s infinite ease-in-out;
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
  }
  .hud-stats b { color: var(--text); font-weight: 600; }

  .toolbar {
    display: flex; align-items: center; gap: 6px;
  }
  .btn {
    background: rgba(255, 255, 255, 0.03);
    color: var(--text);
    border: 1px solid var(--border);
    border-radius: 4px;
    padding: 4px 9px;
    font-family: var(--font-mono);
    font-size: 11px;
    cursor: pointer;
    transition: all 140ms ease;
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
  }

  /* Ambient Standby Radar when 0 panes are active */
  #standby {
    position: absolute; inset: 0;
    display: flex; flex-direction: column;
    align-items: center; justify-content: center;
    gap: 22px;
    transition: opacity 280ms ease;
    z-index: 2;
  }
  #standby.hidden {
    opacity: 0; pointer-events: none;
  }
  .radar-ring {
    position: relative;
    width: 168px; height: 168px;
    border-radius: 50%;
    border: 1px solid var(--border);
    display: flex; align-items: center; justify-content: center;
    background: radial-gradient(circle, var(--accent-dim) 0%, transparent 70%);
  }
  .radar-ring::before {
    content: "";
    position: absolute; inset: 28px;
    border-radius: 50%;
    border: 1px dashed var(--border);
  }
  .radar-sweep {
    position: absolute; inset: 0;
    border-radius: 50%;
    background: conic-gradient(from 0deg, transparent 0deg, transparent 290deg, var(--accent-dim) 345deg, var(--accent) 360deg);
    mask-image: radial-gradient(circle, transparent 14%, black 16%);
    -webkit-mask-image: radial-gradient(circle, transparent 14%, black 16%);
    opacity: 0.45;
    animation: spin 4.8s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }
  .radar-core {
    font-size: 11px; letter-spacing: 0.14em; color: var(--accent);
    text-align: center; z-index: 2;
  }
  .standby-sub {
    color: var(--muted); font-size: 12px; text-align: center; max-width: 560px; line-height: 1.6;
  }
  #bridge-grid {
    display: flex; flex-wrap: wrap; justify-content: center; gap: 8px;
    max-width: 880px; padding: 0 16px;
  }
  .node-pill {
    display: flex; align-items: center; gap: 7px;
    padding: 5px 10px;
    border: 1px solid var(--border);
    border-radius: 5px;
    background: var(--pane-bg);
    font-size: 11px;
  }
  .node-dot { width: 7px; height: 7px; border-radius: 50%; background: var(--muted); }
  .node-dot.ready_lan, .node-dot.ready_tailscale { background: var(--ok); box-shadow: 0 0 6px var(--ok); }
  .node-dot.leased { background: var(--warn); box-shadow: 0 0 6px var(--warn); }
  .node-dot.sleeping_wakeable { background: #58a6ff; }

  /* Flat Keyed BSP Terminal Pane */
  .pane {
    position: absolute;
    padding: 3px;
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

  /* 2px Linger / Activity Bar */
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

  /* Pane Header HUD */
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

  /* Terminal Output Stream */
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

  /* Bottom Dock for minimized long-running daemons */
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
      <span style="color:var(--muted);font-weight:400;font-size:10px;">v${version} · BSP LIVE WALL</span>
    </div>
    <div class="hud-stats">
      <span>PANES <b id="stat-panes">0</b></span>
      <span>DOCKED <b id="stat-docked">0</b></span>
      <span>STREAM <b id="stat-rate">0</b> lines/s</span>
      <span id="stat-conn">CONNECTING…</span>
    </div>
    <div class="toolbar">
      <button class="btn primary" id="btn-demo" title="演示 5 节点并发动态分屏与回收">▶ SIMULATE SWARM</button>
      <button class="btn" id="btn-theme" title="切换视觉配色 (Phosphor / Amber / Obsidian)">THEME: PHOSPHOR</button>
      <button class="btn" id="btn-crt" title="开关微扫描线质感">CRT: ON</button>
      <button class="btn" id="btn-clear" title="立即回收所有已结束窗格">CLEAR DONE</button>
      <button class="btn" id="btn-fs" title="全屏模式 (F)">⛶ FULL</button>
    </div>
  </header>

  <main id="stage-wrap">
    <div id="standby">
      <div class="radar-ring">
        <div class="radar-sweep"></div>
        <div class="radar-core">FLEET<br/>STANDBY</div>
      </div>
      <div class="standby-sub">
        实时监听 <b>opl-remote-compute</b> · <b>opl-agent-runner</b> · <b>opl-fleet run</b> 命令流。<br/>
        任务投递瞬间自动按长宽比递归二分切屏，滚动 ANSI 输出，完成后倒计时平滑回收。
      </div>
      <div id="bridge-grid"></div>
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
  const bridgeGridEl = document.getElementById('bridge-grid');
  const dockEl = document.getElementById('dock');
  const connDot = document.getElementById('conn-dot');
  const statPanes = document.getElementById('stat-panes');
  const statDocked = document.getElementById('stat-docked');
  const statRate = document.getElementById('stat-rate');
  const statConn = document.getElementById('stat-conn');

  const MAX_DOM_LINES = 500;
  const panes = new Map(); // paneId -> { data, el, bodyEl, headMetaEl, timerEl, lingerEl, pinBtn, jumpBtn, stickBottom, partial }
  let bridgeNodes = [];
  let linesThisSec = 0;
  let displayRate = 0;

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

  async function postAction(action, paneId) {
    try {
      await fetch('/matrix/action', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          ...(authToken ? { Authorization: 'Bearer ' + authToken } : {}),
        },
        body: JSON.stringify({ action, paneId }),
      });
    } catch {}
  }

  function renderBridgeStandby() {
    bridgeGridEl.innerHTML = '';
    for (const n of bridgeNodes) {
      const pill = document.createElement('div');
      pill.className = 'node-pill';
      const dot = document.createElement('span');
      dot.className = 'node-dot ' + (n.live_state || 'offline');
      const name = document.createElement('strong');
      name.textContent = n.display_name || n.node_id;
      const sub = document.createElement('span');
      sub.style.color = 'var(--muted)';
      sub.textContent = n.active_lease_owner ? ('leased:' + n.active_lease_owner) : (n.live_state || 'offline');
      pill.append(dot, name, sub);
      bridgeGridEl.appendChild(pill);
    }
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

    standbyEl.classList.toggle('hidden', visibleIds.length > 0);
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

  // --- 60fps RAF Flush + Timers ---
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

    for (const entry of panes.values()) {
      const d = entry.data;
      if (d.lifecycle === 'running' || d.lifecycle === 'spawning') {
        const sec = Math.max(0, (now - Date.parse(d.startedAt)) / 1000);
        entry.timerEl.textContent = sec.toFixed(1) + 's';
        entry.lingerEl.style.transform = 'scaleX(1)';
      } else if (d.lifecycle === 'lingering') {
        const durSec = ((d.durationMs || 0) / 1000).toFixed(1) + 's';
        const rssTxt = d.peakRssMb ? (' · ' + Math.round(d.peakRssMb) + 'MB') : '';
        entry.timerEl.textContent = durSec + rssTxt;
        if (d.pinned) {
          entry.lingerEl.style.transform = 'scaleX(1)';
        } else if (!d.lingerFrozen && d.lingerTotalMs > 0) {
          d.lingerRemainingMs = Math.max(0, d.lingerRemainingMs - 250);
          entry.lingerEl.style.transform = 'scaleX(' + (d.lingerRemainingMs / d.lingerTotalMs).toFixed(3) + ')';
        }
      }
    }
  }, 250);

  window.addEventListener('resize', () => relayout());

  // --- Toolbar Controls ---
  document.getElementById('btn-demo').onclick = () => postAction('demo_swarm');
  document.getElementById('btn-clear').onclick = () => postAction('clear_finished');
  const themes = ['phosphor', 'amber', 'obsidian'];
  document.getElementById('btn-theme').onclick = (e) => {
    const cur = document.documentElement.dataset.theme || 'phosphor';
    const next = themes[(themes.indexOf(cur) + 1) % themes.length];
    document.documentElement.dataset.theme = next;
    e.currentTarget.textContent = 'THEME: ' + next.toUpperCase();
  };
  document.getElementById('btn-crt').onclick = (e) => {
    const next = document.documentElement.dataset.crt === 'on' ? 'off' : 'on';
    document.documentElement.dataset.crt = next;
    e.currentTarget.textContent = 'CRT: ' + next.toUpperCase();
  };
  function toggleFs() {
    if (!document.fullscreenElement) document.documentElement.requestFullscreen?.();
    else document.exitFullscreen?.();
  }
  document.getElementById('btn-fs').onclick = toggleFs;
  window.addEventListener('keydown', (e) => {
    if (e.key === 'f' || e.key === 'F') toggleFs();
  });

  // --- SSE Live Stream Connection ---
  function connectSse() {
    const qs = authToken ? ('?token=' + encodeURIComponent(authToken)) : '';
    const es = new EventSource('/matrix/events' + qs);
    es.onopen = () => {
      connDot.classList.remove('disconnected');
      statConn.textContent = 'LIVE SSE';
    };
    es.onerror = () => {
      connDot.classList.add('disconnected');
      statConn.textContent = 'RECONNECTING…';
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
          renderBridgeStandby();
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
            entry.el.remove();
            panes.delete(msg.paneId);
            relayout();
          }
        } else if (msg.type === 'bridge_nodes') {
          bridgeNodes = msg.bridgeNodes || [];
          renderBridgeStandby();
        }
      } catch {}
    };
  }

  connectSse();
})();
</script>
</body>
</html>`;
}
