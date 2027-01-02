import Foundation

/// Self-contained zero-CDN Web / PWA Two-Way DeskCraft Studio served directly by DeskCraft Host.
/// - On localhost (127.0.0.1): opens the minimal v1.3.0 Two-Way Hub (让别人连我 / 我要连别人 + collapsible ⚙️ 高级设置).
/// - From a remote IP: opens the direct PIN login screen to control that host (never exposes local-only APIs).
enum WebClientHTML {
    static let page: String = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no" />
<title>DeskCraft — 极简远程桌面</title>
<style>
  :root {
    --bg: #0e1014;
    --chrome: #161920;
    --elevated: #1e222c;
    --input: #101218;
    --border: rgba(255,255,255,0.09);
    --accent: #22c7d8;
    --text: #f3f5f8;
    --muted: rgba(255,255,255,0.58);
  }
  * { box-sizing: border-box; user-select: none; -webkit-user-select: none; }
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100%;
    background: var(--bg); color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
    overflow: hidden;
  }

  #hubOverlay {
    position: fixed; inset: 0; overflow-y: auto;
    display: flex; align-items: center; justify-content: center; padding: 24px 16px;
    background: radial-gradient(circle at 50% 25%, rgba(34,199,216,0.13), transparent 55%), var(--bg);
    z-index: 50;
  }
  .hubWrap {
    width: 520px; max-width: 96vw; background: var(--chrome);
    border: 1px solid var(--border); border-radius: 18px; overflow: hidden;
    box-shadow: 0 26px 70px rgba(0,0,0,0.58);
  }
  .hubHeader {
    display: flex; align-items: center; justify-content: space-between; gap: 10px;
    padding: 13px 18px; border-bottom: 1px solid var(--border); background: rgba(255,255,255,0.02);
    flex-wrap: wrap;
  }
  .brand { font-size: 16px; font-weight: 700; display: flex; align-items: center; gap: 8px; }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--accent); box-shadow: 0 0 12px var(--accent); }
  .verBadge { font-size: 11px; color: var(--muted); font-weight: 500; }
  .segBar {
    display: inline-flex; gap: 4px; padding: 3px; border-radius: 10px;
    background: var(--input); border: 1px solid var(--border);
  }
  .segBtn {
    border: none; background: transparent; color: var(--muted);
    padding: 6px 13px; border-radius: 7px; font-size: 12.5px; font-weight: 600; cursor: pointer;
  }
  .segBtn.active { background: var(--accent); color: #061418; }
  .hubBody { padding: 20px; }

  .card {
    background: var(--elevated); border: 1px solid var(--border);
    border-radius: 14px; padding: 18px; margin-bottom: 14px;
  }
  .card:last-child { margin-bottom: 0; }
  .cardTitle { font-size: 13px; font-weight: 700; margin-bottom: 12px; color: var(--text); display: flex; justify-content: space-between; align-items: center; }

  .pinWrap {
    display: flex; align-items: center; justify-content: center; gap: 10px;
    margin: 6px 0 16px;
  }
  .pinDisplay {
    font-size: 36px; font-weight: 800; letter-spacing: 6px; color: var(--accent);
    font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
    text-align: center;
  }
  .routePill {
    display: inline-flex; align-items: center; gap: 7px;
    padding: 6px 13px; border-radius: 999px; font-size: 11.5px; color: rgba(255,255,255,0.78);
    background: var(--input); border: 1px solid var(--border); margin-bottom: 14px;
  }
  .routeDot { width: 7px; height: 7px; border-radius: 50%; background: #34d399; }

  .sub { font-size: 12px; color: var(--muted); line-height: 1.5; margin-bottom: 12px; }
  label { display: block; font-size: 11.5px; color: var(--muted); margin-bottom: 5px; }
  input, select, textarea {
    width: 100%; background: var(--input); color: var(--text);
    border: 1px solid rgba(255,255,255,0.12); border-radius: 9px;
    padding: 9px 11px; font-size: 13px; outline: none; user-select: text; -webkit-user-select: text;
  }
  input:focus, select:focus, textarea:focus { border-color: var(--accent); }
  .btn {
    display: inline-flex; align-items: center; justify-content: center; gap: 6px;
    padding: 8px 13px; border-radius: 9px; border: 1px solid var(--border);
    background: rgba(255,255,255,0.06); color: var(--text); font-size: 12px; font-weight: 600;
    cursor: pointer; white-space: nowrap;
  }
  .btn:hover { opacity: 0.9; }
  .btn.primary { background: var(--accent); color: #061418; border-color: transparent; }
  .btn.sm { padding: 5px 10px; font-size: 11.5px; border-radius: 7px; }
  .btn.lg { padding: 11px 16px; font-size: 13.5px; border-radius: 10px; }
  .btn.full { width: 100%; margin-top: 10px; }
  .btn.active { border-color: var(--accent); background: rgba(34,199,216,0.16); color: var(--accent); }
  .row { margin-bottom: 11px; }
  .rowHeader { display: flex; justify-content: space-between; font-size: 11.5px; margin-bottom: 5px; color: var(--muted); }
  .rowHeader strong { color: var(--accent); }
  .btnRow { display: flex; gap: 8px; margin-top: 8px; }
  .err { color: #ff6b6b; font-size: 12px; margin-top: 10px; min-height: 16px; }
  .peerItem {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    padding: 9px 11px; background: var(--input); border: 1px solid var(--border);
    border-radius: 9px; margin-bottom: 7px;
  }
  .peerItem:last-child { margin-bottom: 0; }
  .trustBadge {
    display: inline-flex; align-items: center; gap: 4px;
    padding: 2px 7px; border-radius: 999px; font-size: 10px; font-weight: 600;
    background: rgba(52, 211, 153, 0.16); color: #34d399;
    border: 1px solid rgba(52, 211, 153, 0.35);
  }
  .collapseBtn {
    background: transparent; border: none; color: var(--muted); font-size: 12px;
    font-weight: 600; cursor: pointer; padding: 4px 0; display: inline-flex; align-items: center; gap: 5px;
  }
  .collapseBtn:hover { color: var(--text); }
  .presetGrid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; margin-bottom: 12px; }
  .presetCard {
    text-align: left; padding: 9px 10px; border-radius: 10px; cursor: pointer;
    background: var(--input); border: 1px solid var(--border); color: var(--text);
  }
  .presetCard.active { border-color: var(--accent); background: rgba(34,199,216,0.14); }
  .presetTitle { font-size: 12px; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .presetCard.active .presetTitle { color: var(--accent); }
  .presetSub { font-size: 10.5px; color: var(--muted); font-family: ui-monospace, Menlo, Consolas, monospace; margin-top: 3px; white-space: nowrap; }
  .epVal { font-size: 11.5px; font-family: ui-monospace, Menlo, Consolas, monospace; color: #fff; word-break: break-all; user-select: text; -webkit-user-select: text; }

  /* Connected Remote Desktop HUD */
  #hud {
    position: fixed; top: 10px; left: 50%; transform: translateX(-50%);
    display: none; align-items: center; gap: 8px; flex-wrap: nowrap;
    background: rgba(20, 23, 30, 0.88); backdrop-filter: blur(14px);
    border: 1px solid rgba(255,255,255,0.12); border-radius: 999px;
    padding: 6px 12px; z-index: 30; box-shadow: 0 10px 30px rgba(0,0,0,0.45);
    max-width: 96vw; overflow-x: auto;
  }
  .metric { font-size: 11.5px; font-variant-numeric: tabular-nums; color: var(--muted); white-space: nowrap; }
  .metric b { color: var(--accent); font-weight: 600; }
  .hudBtn {
    background: rgba(255,255,255,0.07); color: var(--text); border: 1px solid rgba(255,255,255,0.09);
    border-radius: 999px; padding: 4px 10px; font-size: 11.5px; font-weight: 500; cursor: pointer; white-space: nowrap;
  }
  .hudBtn.active { background: rgba(34,199,216,0.22); border-color: var(--accent); color: #fff; }
  .hudBtn.danger { color: #ff7b7b; }

  #popover {
    position: fixed; top: 56px; left: 50%; transform: translateX(-50%);
    width: 340px; max-width: 94vw; display: none;
    background: rgba(22, 25, 32, 0.96); backdrop-filter: blur(16px);
    border: 1px solid rgba(255,255,255,0.13); border-radius: 14px;
    padding: 16px; z-index: 40; box-shadow: 0 18px 48px rgba(0,0,0,0.6);
  }
  #stage {
    position: fixed; inset: 0; display: flex; align-items: center; justify-content: center;
    background: #08090c;
  }
  #screen {
    max-width: 100vw; max-height: 100vh; width: auto; height: auto;
    object-fit: contain; cursor: default; touch-action: none;
  }
  #toast {
    position: fixed; bottom: 20px; left: 50%; transform: translateX(-50%);
    background: rgba(24,28,36,0.94); border: 1px solid rgba(255,255,255,0.15);
    padding: 7px 14px; border-radius: 999px; font-size: 12px; display: none; z-index: 60;
  }
  .helpBtn {
    width: 28px; height: 28px; padding: 0; border-radius: 999px; font-weight: 700; font-size: 13px;
  }
  #helpModalOverlay {
    position: fixed; inset: 0; z-index: 70;
    background: rgba(6, 8, 12, 0.72); backdrop-filter: blur(6px);
    display: flex; align-items: center; justify-content: center; padding: 16px;
  }
  .helpModal {
    width: 480px; max-width: 96vw; max-height: 86vh; overflow-y: auto;
    background: var(--chrome); border: 1px solid var(--border); border-radius: 16px;
    box-shadow: 0 24px 64px rgba(0,0,0,0.65);
  }
  .helpHeader {
    display: flex; align-items: center; justify-content: space-between;
    padding: 14px 18px; border-bottom: 1px solid var(--border);
  }
  .helpBody { padding: 16px 18px; display: flex; flex-direction: column; gap: 10px; }
  .helpCard {
    background: var(--elevated); border: 1px solid var(--border); border-radius: 11px; padding: 12px 13px;
  }
  .helpCardTitle { font-size: 12.5px; font-weight: 700; color: var(--text); margin-bottom: 5px; }
  .helpCardBody { font-size: 11.5px; color: var(--muted); line-height: 1.55; }
</style>
</head>
<body>
<div id="hubOverlay">
  <div id="hubContainer" class="hubWrap"></div>
</div>

<div id="hud">
  <span class="metric" id="mHost" style="color:#fff;font-weight:600"></span>
  <span class="metric"><b id="mFps">0</b> FPS</span>
  <span class="metric"><b id="mRtt">--</b> ms</span>
  <span class="metric"><b id="mMbps">0.0</b> Mbps</span>
  <span class="metric" id="mRes">--</span>
  <button id="btnSettings" class="hudBtn">画质与带宽</button>
  <button id="btnClipboard" class="hudBtn active">剪贴板同步</button>
  <button id="btnFullscreen" class="hudBtn">全屏</button>
  <button id="btnDisconnect" class="hudBtn danger">断开</button>
</div>

<div id="popover"></div>

<div id="stage">
  <canvas id="screen" tabindex="0"></canvas>
</div>
<div id="toast"></div>

<script>
(() => {
  const $ = id => document.getElementById(id);
  const canvas = $('screen');
  const ctx = canvas.getContext('2d');
  let ws = null;
  let authed = false;
  let decoder = null;
  let lastSpsPpsKey = '';
  let supportsWebCodecs = typeof VideoDecoder !== 'undefined' && typeof EncodedVideoChunk !== 'undefined';
  let currentConfig = {
    resolution: '720p',
    fps: 30,
    maxBitrateMbps: 3.0,
    codec: supportsWebCodecs ? 'h264' : 'jpeg',
    jpegQuality: 0.72,
    clipboardSync: true,
    displayIndex: 0
  };
  let displays = [];
  let frameCounter = 0;
  let byteCounter = 0;
  let lastStatAt = performance.now();
  let lastRtt = 0;
  let remoteClipboardText = '';
  let activePopover = null;
  let pingTimer = null;
  let decodingJpeg = false;
  let localInfo = null;
  let trustedDevices = [];
  let pendingConnectHosts = [];
  let pendingUsedTrustToken = false;
  let pendingAttemptedPin = '';
  let activeHubTab = 'host'; // 'host' | 'client'
  let showAdvancedSettings = false;
  let showFineQuality = false;
  let showGeekAddress = false;
  let showManualClient = false;
  let showHelpModal = false;
  let lastConnectError = '';

  function escHtml(s) {
    return String(s ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function showToast(msg) {
    const el = $('toast');
    el.textContent = msg;
    el.style.display = 'block';
    clearTimeout(el._t);
    el._t = setTimeout(() => el.style.display = 'none', 2300);
  }

  function copyTextRobust(txt) {
    if (navigator.clipboard && window.isSecureContext) {
      return navigator.clipboard.writeText(txt);
    }
    return new Promise((resolve, reject) => {
      try {
        const ta = document.createElement('textarea');
        ta.value = txt;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        const ok = document.execCommand('copy');
        document.body.removeChild(ta);
        ok ? resolve() : reject(new Error('execCommand copy failed'));
      } catch (e) { reject(e); }
    });
  }

  function parseSmartInput(raw) {
    const t = (raw || '').trim();
    if (!t) return null;
    const parts = t.split(/\s+/);
    let pin = (parts.length >= 2 && /^\d+$/.test(parts[1])) ? parts[1] : null;
    let alts = [];
    const cand = parts[0].includes('://') ? parts[0] : ('http://' + parts[0]);
    try {
      const u = new URL(cand);
      if (u.searchParams.get('pin')) pin = u.searchParams.get('pin').trim();
      if (u.searchParams.get('alt')) {
        alts = u.searchParams.get('alt').split(',').map(s => s.trim()).filter(Boolean);
      }
      return { host: u.hostname, altHosts: alts, port: u.port ? parseInt(u.port, 10) : null, pin };
    } catch {
      const cleanHost = parts[0].replace(/^(https?|wss?|deskcraft):\/\//i, '').split('/')[0];
      return { host: cleanHost, altHosts: [], port: null, pin };
    }
  }

  function getOrCreateDeviceId() {
    try {
      let id = (localStorage.getItem('deskcraft.deviceId') || '').trim();
      if (id) return id;
      if (window.crypto && typeof window.crypto.randomUUID === 'function') {
        id = window.crypto.randomUUID().toLowerCase();
      } else {
        const bytes = new Uint8Array(16);
        if (window.crypto && window.crypto.getRandomValues) {
          window.crypto.getRandomValues(bytes);
        } else {
          for (let i = 0; i < 16; i++) bytes[i] = Math.floor(Math.random() * 256);
        }
        id = Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
      }
      localStorage.setItem('deskcraft.deviceId', id);
      return id;
    } catch {
      return 'web-' + Math.random().toString(36).slice(2, 12);
    }
  }

  function sanitizePeerEntry(p) {
    if (!p || !p.host) return null;
    const parsed = parseSmartInput(String(p.host));
    const cleanHost = (parsed && parsed.host) ? parsed.host : String(p.host).trim();
    if (!cleanHost) return null;
    const cleanPort = (parsed && parsed.port) ? parsed.port : (Number(p.port) || 17900);
    const hosts = [cleanHost];
    if (Array.isArray(p.hosts)) {
      for (const h of p.hosts) {
        const hp = parseSmartInput(String(h || ''));
        const ch = (hp && hp.host) ? hp.host : String(h || '').trim();
        if (ch && !hosts.includes(ch)) hosts.push(ch);
      }
    }
    const cleanToken = String(p.trustToken || '').trim();
    const hasTrust = Boolean(p.isTrusted && cleanToken);
    const cleanName = String(p.name || '').trim() || cleanHost;
    return {
      host: cleanHost,
      hosts,
      port: cleanPort,
      pin: String(p.pin || '').trim(),
      name: cleanName,
      trustToken: hasTrust ? cleanToken : '',
      isTrusted: hasTrust
    };
  }

  function loadRecentPeers() {
    try {
      const rawList = JSON.parse(localStorage.getItem('deskcraft.recentPeers') || '[]');
      const cleaned = [];
      const seen = new Set();
      let changed = false;
      for (const item of rawList) {
        const c = sanitizePeerEntry(item);
        if (!c) { changed = true; continue; }
        if (c.host !== item.host || c.port !== Number(item.port)) changed = true;
        const key = `${c.host.toLowerCase()}:${c.port}`;
        if (!seen.has(key)) {
          seen.add(key);
          cleaned.push(c);
        } else {
          changed = true;
        }
      }
      if (changed) {
        localStorage.setItem('deskcraft.recentPeers', JSON.stringify(cleaned.slice(0, 12)));
      }
      return cleaned.slice(0, 12);
    } catch {
      return [];
    }
  }

  function findSavedPeer(hosts, port) {
    const lowerSet = new Set((hosts || []).map(h => String(h || '').trim().toLowerCase()).filter(Boolean));
    return loadRecentPeers().find(p =>
      Number(p.port) === Number(port) &&
      (p.hosts || [p.host]).some(h => lowerSet.has(h.toLowerCase()))
    ) || null;
  }

  function saveRecentPeer(host, port, pin, extra = {}) {
    const allHosts = [host, ...(Array.isArray(extra.hosts) ? extra.hosts : [])];
    const existing = findSavedPeer(allHosts, port);
    const clean = sanitizePeerEntry({
      host,
      hosts: [...allHosts, ...(existing?.hosts || [])],
      port,
      pin: pin || existing?.pin || '',
      name: extra.name || existing?.name || host,
      trustToken: extra.trustToken || existing?.trustToken || '',
      isTrusted: Boolean(extra.isTrusted || extra.trustToken || existing?.isTrusted)
    });
    if (!clean) return;
    const cleanLower = new Set(clean.hosts.map(h => h.toLowerCase()));
    let list = loadRecentPeers().filter(p => !(Number(p.port) === clean.port && (p.hosts || [p.host]).some(h => cleanLower.has(h.toLowerCase()))));
    list.unshift(clean);
    if (list.length > 12) list = list.slice(0, 12);
    try { localStorage.setItem('deskcraft.recentPeers', JSON.stringify(list)); } catch {}
  }

  function clearPeerTrust(host, port) {
    const lower = String(host || '').trim().toLowerCase();
    const list = loadRecentPeers().map(p => {
      if (Number(p.port) === Number(port) && (p.hosts || [p.host]).some(h => h.toLowerCase() === lower)) {
        return { ...p, trustToken: '', isTrusted: false };
      }
      return p;
    });
    try { localStorage.setItem('deskcraft.recentPeers', JSON.stringify(list)); } catch {}
  }

  function removeRecentPeer(host, port) {
    const list = loadRecentPeers().filter(p => !(p.host === host && String(p.port) === String(port)));
    try { localStorage.setItem('deskcraft.recentPeers', JSON.stringify(list)); } catch {}
    renderHub();
  }

  function formatPairedTime(unixSec) {
    if (!unixSec) return '';
    try {
      const d = new Date(Number(unixSec) * 1000);
      const pad = n => String(n).padStart(2, '0');
      return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
    } catch {
      return '';
    }
  }

  async function refreshTrustedDevices() {
    if (!localInfo) { trustedDevices = []; return; }
    try {
      const resp = await fetch('/api/local-trusted', { cache: 'no-store' });
      if (resp.ok) {
        const data = await resp.json();
        trustedDevices = Array.isArray(data) ? data : (Array.isArray(data?.devices) ? data.devices : []);
      }
    } catch {}
  }

  async function refreshLocalInfo() {
    try {
      const resp = await fetch('/api/local-info', { cache: 'no-store' });
      localInfo = resp.ok ? await resp.json() : null;
    } catch {
      localInfo = null;
    }
    if (localInfo) {
      await refreshTrustedDevices();
    } else {
      trustedDevices = [];
    }
    renderHub();
  }

  function renderHub() {
    const container = $('hubContainer');
    if (!localInfo) {
      const remotePort = Number(location.port || (location.protocol === 'https:' ? 443 : 80));
      const pairedRemote = findSavedPeer([location.hostname], remotePort);
      const hasRemoteTrust = Boolean(pairedRemote && pairedRemote.isTrusted && pairedRemote.trustToken);
      container.style.width = '360px';
      container.innerHTML = `
        <div class="hubBody">
          <div class="brand" style="margin-bottom:8px"><span class="dot"></span>DeskCraft</div>
          <div class="sub">${hasRemoteTrust ? '此设备已配对信任，可直接免密连接，或输入新访问码重新配对。' : '输入主机上显示的 6 位访问码，开始低延迟远程控制与双向剪贴板同步。'}</div>
          ${hasRemoteTrust ? `<button id="remoteTrustBtn" class="btn primary lg full" style="margin-top:0;margin-bottom:12px">免密直连</button>` : ''}
          <div class="row">
            <label for="remotePinInput">6 位访问码 (PIN)</label>
            <input id="remotePinInput" type="text" inputmode="numeric" maxlength="12" placeholder="例如 482910" autocomplete="off" />
          </div>
          <button id="remoteConnectBtn" class="btn ${hasRemoteTrust ? '' : 'primary'} lg full">${hasRemoteTrust ? '使用访问码连接' : '立即连接'}</button>
          <div id="connectErr" class="err">${escHtml(lastConnectError)}</div>
        </div>
      `;
      if (hasRemoteTrust && $('remoteTrustBtn')) {
        $('remoteTrustBtn').onclick = () => {
          connectToTargetAuto(pairedRemote.hosts || [location.hostname], remotePort, '', pairedRemote.trustToken);
        };
      }
      $('remoteConnectBtn').onclick = () => {
        const pin = $('remotePinInput').value.trim();
        connectToTargetAuto([location.hostname], remotePort, pin);
      };
      $('remotePinInput').addEventListener('keydown', e => {
        if (e.key === 'Enter') $('remoteConnectBtn').click();
      });
      return;
    }

    container.style.width = '520px';
    const allIps = [
      ...(localInfo.lanAddresses || []).map(a => a.ip),
      ...(localInfo.tailscaleAddresses || []).map(a => a.ip)
    ].filter((ip, idx, arr) => ip && arr.indexOf(ip) === idx);
    const primaryIp = allIps[0] || '127.0.0.1';
    const altIps = allIps.slice(1);
    const smartToken = altIps.length
      ? `http://${primaryIp}:${localInfo.port}/?pin=${localInfo.pin}&alt=${altIps.join(',')}`
      : `http://${primaryIp}:${localInfo.port}/?pin=${localInfo.pin}`;
    const routeSummary = allIps.join('  ·  ') || '仅本机回环';

    const cfg = localInfo.config || currentConfig;
    const recent = loadRecentPeers();
    const recentHtml = recent.length
      ? recent.map((p, idx) => {
          const isPaired = Boolean(p.isTrusted && p.trustToken);
          const hostsLabel = (p.hosts && p.hosts.length ? p.hosts : [p.host]).join(' · ');
          return `
          <div class="peerItem">
            <div style="min-width:0;flex:1">
              <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                <span style="font-size:12.5px;font-weight:600">${escHtml(p.name || p.host)}</span>
                ${isPaired ? '<span class="trustBadge">免密直连</span>' : ''}
              </div>
              <div style="font-size:11px;color:var(--muted);font-family:ui-monospace,Menlo,Consolas,monospace;margin-top:2px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${escHtml(hostsLabel)}:${Number(p.port)}</div>
            </div>
            <div style="display:flex;gap:6px">
              <button class="btn primary sm" data-reconn-idx="${idx}">${isPaired ? '免密直连' : '连接'}</button>
              <button class="btn sm" data-del-host="${escHtml(p.host)}" data-del-port="${Number(p.port)}">删</button>
            </div>
          </div>`;
        }).join('')
      : `<div class="sub" style="margin-bottom:0">连接过的设备会保存在这里，下次点一下就能连。</div>`;

    const trustedHtml = trustedDevices.length
      ? trustedDevices.map(d => `
          <div class="peerItem">
            <div style="min-width:0;flex:1">
              <div style="font-size:12.5px;font-weight:600">${escHtml(d.deviceName || '未命名设备')}</div>
              <div style="font-size:11px;color:var(--muted);font-family:ui-monospace,Menlo,Consolas,monospace;margin-top:2px">配对于 ${escHtml(formatPairedTime(d.pairedAt))} · ID ${escHtml(String(d.deviceId || '').slice(0, 8))}</div>
            </div>
            <button class="btn sm" style="color:#ff7b7b" data-revoke-id="${escHtml(d.deviceId)}">取消信任</button>
          </div>`).join('')
      : `<div class="sub" style="margin-bottom:0">暂无已信任的设备。对方首次输入 6 位访问码连入本机后会自动配对，之后可免口令直连；你随时可以在这里一键撤销。</div>`;

    const isEco = cfg.resolution === '540p' && cfg.fps <= 20 && cfg.maxBitrateMbps <= 2.0;
    const isBal = cfg.resolution === '720p' && cfg.fps === 30 && Math.abs(cfg.maxBitrateMbps - 3.0) < 0.6;
    const isPro = cfg.resolution === '1080p' && cfg.fps === 60 && cfg.maxBitrateMbps >= 6.0;

    container.innerHTML = `
      <div class="hubHeader">
        <div class="brand">
          <span class="dot"></span>DeskCraft
          <span class="verBadge">v${escHtml(localInfo.version)}</span>
        </div>
        <div class="segBar">
          <button id="tabHost" class="segBtn ${activeHubTab==='host'?'active':''}">让别人连我</button>
          <button id="tabClient" class="segBtn ${activeHubTab==='client'?'active':''}">我要连别人</button>
        </div>
        <div style="display:flex;align-items:center;gap:6px">
          <button id="btnHelpFaq" class="btn sm helpBtn" title="常见问题" aria-label="常见问题">?</button>
          <button id="btnToggleAdv" class="btn sm ${showAdvancedSettings ? 'active' : ''}">⚙️ 高级设置</button>
        </div>
      </div>
      <div class="hubBody">
        ${activeHubTab === 'host' ? `
          <div class="card" style="text-align:center">
            <div class="epLabel" style="margin-bottom:2px">${localInfo.activeClients > 0 ? `已连接 ${localInfo.activeClients} 台设备` : '本机 6 位访问码'}</div>
            <div class="pinWrap">
              <div class="pinDisplay" id="localPinVal">${escHtml(localInfo.pin)}</div>
              <button id="btnRefreshPin" class="btn sm" title="刷新访问码">↻</button>
            </div>
            <div>
              <span class="routePill">
                <span class="routeDot"></span>
                <span>${allIps.length ? '已就绪 · 自动优选局域网与异地线路' : '仅本机回环 · 请检查网络连接'}</span>
              </span>
            </div>
            <button id="btnCopySmartToken" class="btn primary lg full" style="margin-top:2px">复制连接口令</button>
          </div>
        ` : `
          <div class="card">
            <div class="cardTitle">连接对方电脑</div>
            <div style="display:flex;gap:8px;align-items:center">
              <input id="targetHostInput" type="text" placeholder="粘贴对方发来的连接口令" style="flex:1" />
              <button id="btnPasteConnect" class="btn primary lg">粘贴并连接</button>
            </div>
            <div style="margin-top:10px">
              <button id="btnToggleManual" class="collapseBtn">${showManualClient ? '▾' : '▸'} 手动输入地址</button>
            </div>
            ${showManualClient ? `
              <div style="display:grid;grid-template-columns:1.4fr 0.7fr 1fr auto;gap:8px;margin-top:10px;align-items:end">
                <div>
                  <label for="manualHostInput">主机 IP</label>
                  <input id="manualHostInput" type="text" placeholder="192.168.1.100" value="${escHtml(recent[0]?.host || '')}" />
                </div>
                <div>
                  <label for="targetPortInput">端口</label>
                  <input id="targetPortInput" type="text" value="${Number(recent[0]?.port || 17900)}" />
                </div>
                <div>
                  <label for="targetPinInput">6 位访问码</label>
                  <input id="targetPinInput" type="text" inputmode="numeric" maxlength="12" placeholder="482910" value="${escHtml(recent[0]?.pin || '')}" />
                </div>
                <button id="btnConnectManual" class="btn primary">连接</button>
              </div>
            ` : ''}
            <div id="connectErr" class="err">${escHtml(lastConnectError)}</div>
          </div>
          <div class="card">
            <div class="cardTitle">最近连接</div>
            ${recentHtml}
          </div>
        `}

        ${showAdvancedSettings ? `
          <div class="card" style="margin-top:14px">
            <div class="cardTitle">⚙️ 画质与省流（开箱默认：办公均衡）</div>
            <div class="presetGrid">
              <button class="presetCard ${isEco ? 'active' : ''}" id="preEco">
                <div class="presetTitle">流畅优先</div>
                <div class="presetSub">540p · 20fps · 1.5M</div>
              </button>
              <button class="presetCard ${isBal ? 'active' : ''}" id="preBal">
                <div class="presetTitle">办公均衡（推荐）</div>
                <div class="presetSub">720p · 30fps · 3M</div>
              </button>
              <button class="presetCard ${isPro ? 'active' : ''}" id="prePro">
                <div class="presetTitle">清晰优先</div>
                <div class="presetSub">1080p · 60fps · 8M</div>
              </button>
            </div>
            <div style="margin-bottom:8px">
              <button id="btnToggleFineQuality" class="collapseBtn">${showFineQuality ? '▾' : '▸'} 高级画质微调</button>
            </div>
            ${showFineQuality ? `
              <div style="padding-top:4px">
                <div class="row">
                  <div class="rowHeader"><span>清晰度</span><strong>${escHtml(cfg.resolution)}</strong></div>
                  <select id="hRes">
                    <option value="original" ${cfg.resolution==='original'?'selected':''}>原画 (100%)</option>
                    <option value="1080p" ${cfg.resolution==='1080p'?'selected':''}>超清 1080p</option>
                    <option value="720p" ${cfg.resolution==='720p'?'selected':''}>高清 720p</option>
                    <option value="540p" ${cfg.resolution==='540p'?'selected':''}>省流 540p</option>
                  </select>
                </div>
                <div class="row">
                  <div class="rowHeader"><span>帧率上限</span><strong>${cfg.fps} FPS</strong></div>
                  <select id="hFps">
                    <option value="60" ${cfg.fps===60?'selected':''}>60 FPS（丝滑）</option>
                    <option value="30" ${cfg.fps===30?'selected':''}>30 FPS（均衡）</option>
                    <option value="15" ${cfg.fps===15?'selected':''}>15 FPS（省流）</option>
                  </select>
                </div>
                <div class="row">
                  <div class="rowHeader"><span>带宽上限</span><strong id="hBitVal">${Number(cfg.maxBitrateMbps).toFixed(1)} Mbps</strong></div>
                  <input id="hBit" type="range" min="1" max="30" step="0.5" value="${Number(cfg.maxBitrateMbps)}" />
                </div>
                <button id="btnSaveHostCfg" class="btn primary full" style="margin-bottom:10px">应用画质参数</button>
              </div>
            ` : ''}
            <div style="display:flex;align-items:center;gap:8px;padding-top:6px;border-top:1px solid var(--border)">
              <input id="hClip" type="checkbox" style="width:auto" ${cfg.clipboardSync?'checked':''} />
              <label for="hClip" style="margin:0;color:#fff;font-size:12px">两台电脑互通复制粘贴（剪贴板同步）</label>
            </div>
          </div>

          <div class="card">
            <div class="cardTitle">已信任的电脑 (${trustedDevices.length})</div>
            ${trustedHtml}
          </div>

          <div class="card">
            <div class="cardTitle">网络与代理（连不上？点此诊断）</div>
            <div class="sub" style="margin-bottom:10px">
              ${localInfo.hasTunProxy
                ? `检测到代理 / TUN 网卡${localInfo.detectedProxy && localInfo.detectedProxy !== 'unknown_or_none' ? ` (${escHtml(localInfo.detectedProxy)})` : ''}，建议放行局域网与 100.64.0.0/10`
                : '若开启了代理软件导致连不上，可一键写入 Clash 直连规则'}
            </div>
            <div class="btnRow" style="margin-top:0">
              <button id="btnAutoFixClash" class="btn primary sm">一键配置 Clash 直连</button>
              <button id="btnCopyClashRule" class="btn sm">复制通用直连规则</button>
            </div>
            <div id="clashFixResult" class="epLabel" style="color:#22c7d8;line-height:1.45;margin-top:8px">${localInfo.clashConfigured ? '✅ 检测到 Clash Verge Merge.yaml 已包含直连分流规则' : ''}</div>
            <div style="margin-top:10px;padding-top:10px;border-top:1px solid var(--border)">
              <button id="btnToggleGeekAddr" class="collapseBtn">${showGeekAddress ? '▾' : '▸'} 查看本机完整连接地址（给极客看）</button>
              ${showGeekAddress ? `
                <div style="margin-top:8px;background:var(--input);border:1px solid var(--border);border-radius:9px;padding:10px">
                  <div class="epLabel" style="margin-bottom:4px">可用线路：${escHtml(routeSummary)}</div>
                  <div class="epVal">${escHtml(smartToken)}</div>
                </div>
              ` : ''}
            </div>
          </div>
        ` : ''}
      </div>
      ${showHelpModal ? `
        <div id="helpModalOverlay">
          <div class="helpModal" role="dialog" aria-modal="true" aria-label="常见问题与小贴士">
            <div class="helpHeader">
              <div style="font-size:14px;font-weight:700;display:flex;align-items:center;gap:8px">
                <span style="color:var(--accent)">?</span>常见问题与小贴士
              </div>
              <button id="btnCloseHelp" class="btn primary sm">知道了</button>
            </div>
            <div class="helpBody">
              <div class="helpCard">
                <div class="helpCardTitle">⌨️ 打字突然变成组合键（如按 U 变 Command+U）？</div>
                <div class="helpCardBody">DeskCraft 已内置防卡键保护：切窗、失焦、关闭程序或断线都会自动松开 Ctrl / Command / Alt / Shift。若偶发异常，轻按一下 Ctrl 键即可瞬间恢复。</div>
              </div>
              <div class="helpCard">
                <div class="helpCardTitle">🌐 连不上或画面卡顿怎么办？</div>
                <div class="helpCardBody">请确认两台电脑在同一局域网或都已登录 Tailscale。若开了梯子/代理导致绕路，点右上角「⚙️ 高级设置 → 一键配置 Clash 直连」即可恢复高速直连。</div>
              </div>
              <div class="helpCard">
                <div class="helpCardTitle">✨ 画面不够清晰或想更省流量？</div>
                <div class="helpCardBody">默认已开启「办公均衡 + 局部省流」（静止画面零流量）。在「⚙️ 高级设置」里可随时无感切换流畅优先或清晰优先。</div>
              </div>
              <div class="helpCard">
                <div class="helpCardTitle">⏻ 人不在家，电脑重启或误关窗口怎么不断线？</div>
                <div class="helpCardBody">Windows 关闭主窗口默认隐藏到右下角系统托盘（不会断开远程连接），可右键托盘退出；运行安装脚本或命令行 <code>--install-autostart</code> 即可开机静默上线。</div>
              </div>
            </div>
          </div>
        </div>
      ` : ''}
    `;

    $('tabHost').onclick = () => { activeHubTab = 'host'; lastConnectError = ''; renderHub(); };
    $('tabClient').onclick = () => { activeHubTab = 'client'; lastConnectError = ''; renderHub(); };
    $('btnHelpFaq').onclick = () => { showHelpModal = true; renderHub(); };
    if (showHelpModal) {
      $('btnCloseHelp').onclick = () => { showHelpModal = false; renderHub(); };
      $('helpModalOverlay').onclick = e => {
        if (e.target === $('helpModalOverlay')) { showHelpModal = false; renderHub(); }
      };
    }
    $('btnToggleAdv').onclick = () => { showAdvancedSettings = !showAdvancedSettings; renderHub(); };

    if (activeHubTab === 'host') {
      $('btnCopySmartToken').onclick = () => {
        copyTextRobust(smartToken).then(() => showToast('已复制，发给对方粘贴即可'));
      };
      $('btnRefreshPin').onclick = async () => {
        const r = await fetch('/api/local-pin/refresh', { method: 'POST' });
        if (r.ok) {
          const data = await r.json();
          localInfo.pin = data.pin;
          renderHub();
          showToast('🔑 已刷新 6 位访问码');
        }
      };
    } else {
      $('btnToggleManual').onclick = () => { showManualClient = !showManualClient; renderHub(); };
      $('btnPasteConnect').onclick = async () => {
        let raw = $('targetHostInput').value.trim();
        if (!raw && navigator.clipboard && window.isSecureContext) {
          try {
            raw = (await navigator.clipboard.readText()).trim();
            if (raw) $('targetHostInput').value = raw;
          } catch {}
        }
        if (!raw) {
          showToast('请先粘贴对方发来的连接口令');
          $('targetHostInput').focus();
          return;
        }
        const parsed = parseSmartInput(raw);
        if (!parsed || !parsed.host) {
          lastConnectError = '无法识别连接口令，请检查格式或展开「手动输入地址」';
          renderHub();
          return;
        }
        const port = parsed.port || 17900;
        if (!parsed.pin) {
          showManualClient = true;
          lastConnectError = '已识别地址，请补充 6 位访问码';
          renderHub();
          if ($('manualHostInput')) $('manualHostInput').value = parsed.host;
          if ($('targetPortInput')) $('targetPortInput').value = String(port);
          return;
        }
        connectToTargetAuto([parsed.host, ...(parsed.altHosts || [])], port, parsed.pin);
      };
      $('targetHostInput').addEventListener('keydown', e => {
        if (e.key === 'Enter') $('btnPasteConnect').click();
      });
      if ($('btnConnectManual')) {
        $('btnConnectManual').onclick = () => {
          const h = $('manualHostInput').value.trim();
          const p = parseInt($('targetPortInput').value, 10) || 17900;
          const pin = $('targetPinInput').value.trim();
          const parsed = parseSmartInput(h);
          if (parsed && parsed.host) {
            connectToTargetAuto([parsed.host, ...(parsed.altHosts || [])], parsed.port || p, pin || parsed.pin || '');
          } else {
            connectToTargetAuto([h], p, pin);
          }
        };
      }
      if ($('targetPinInput')) {
        $('targetPinInput').addEventListener('keydown', e => {
          if (e.key === 'Enter' && $('btnConnectManual')) $('btnConnectManual').click();
        });
      }
      container.querySelectorAll('[data-reconn-idx]').forEach(btn => {
        btn.onclick = () => {
          const idx = parseInt(btn.getAttribute('data-reconn-idx'), 10);
          const p = recent[idx];
          if (!p) return;
          const hosts = (p.hosts && p.hosts.length) ? p.hosts : [p.host];
          if (p.isTrusted && p.trustToken) {
            connectToTargetAuto(hosts, Number(p.port) || 17900, '', p.trustToken);
          } else {
            connectToTargetAuto(hosts, Number(p.port) || 17900, p.pin || '');
          }
        };
      });
      container.querySelectorAll('[data-del-host]').forEach(btn => {
        btn.onclick = () => removeRecentPeer(btn.getAttribute('data-del-host'), btn.getAttribute('data-del-port'));
      });
    }

    if (showAdvancedSettings) {
      async function applyHostPreset(res, fps, mbps, name) {
        const nextCfg = { ...cfg, resolution: res, fps, maxBitrateMbps: mbps, codec: 'h264', clipboardSync: $('hClip').checked };
        const r = await fetch('/api/local-config', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(nextCfg) });
        if (r.ok) { localInfo.config = await r.json(); renderHub(); showToast(`⚡ 已切换「${name}」`); }
      }
      $('preEco').onclick = () => applyHostPreset('540p', 20, 1.5, '流畅优先');
      $('preBal').onclick = () => applyHostPreset('720p', 30, 3.0, '办公均衡');
      $('prePro').onclick = () => applyHostPreset('1080p', 60, 8.0, '清晰优先');
      $('btnToggleFineQuality').onclick = () => { showFineQuality = !showFineQuality; renderHub(); };
      $('btnToggleGeekAddr').onclick = () => { showGeekAddress = !showGeekAddress; renderHub(); };

      $('hClip').onchange = async () => {
        const nextCfg = { ...cfg, clipboardSync: $('hClip').checked };
        const r = await fetch('/api/local-config', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(nextCfg) });
        if (r.ok) {
          localInfo.config = await r.json();
          showToast($('hClip').checked ? '已开启剪贴板互通' : '已关闭剪贴板互通');
        }
      };

      if (showFineQuality) {
        $('hBit').oninput = e => { $('hBitVal').textContent = `${parseFloat(e.target.value).toFixed(1)} Mbps`; };
        $('btnSaveHostCfg').onclick = async () => {
          const nextCfg = {
            ...cfg,
            resolution: $('hRes').value,
            fps: parseInt($('hFps').value, 10),
            maxBitrateMbps: parseFloat($('hBit').value),
            clipboardSync: $('hClip').checked
          };
          const r = await fetch('/api/local-config', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify(nextCfg)
          });
          if (r.ok) {
            localInfo.config = await r.json();
            showToast('✅ 画质参数已热更新');
          }
        };
      }

      const clashSnippet = `# Clash Verge / Mihomo 直连分流规则（避免 DeskCraft 走代理绕远）
- PROCESS-NAME,DeskCraft,DIRECT
- PROCESS-NAME,deskcraft-agent.exe,DIRECT
- PROCESS-NAME,DropCraft,DIRECT
- PROCESS-NAME,dropcraft-agent.exe,DIRECT
- IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
- IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
- IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
- IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
# TUN 模式 tun.route-exclude-address 建议加入：100.64.0.0/10、192.168.0.0/16、10.0.0.0/8`;
      $('btnAutoFixClash').onclick = async () => {
        const btn = $('btnAutoFixClash');
        const resEl = $('clashFixResult');
        btn.disabled = true;
        btn.textContent = '配置中…';
        try {
          const r = await fetch('/api/local-fix-clash', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: '{}'
          });
          const data = await r.json();
          if (resEl) {
            resEl.style.color = data.ok ? '#22c7d8' : '#ff6b6b';
            resEl.textContent = data.message || (data.ok ? '✅ 配置完成' : '❌ 配置失败');
          }
          if (data.ok) {
            localInfo.clashConfigured = true;
            showToast(data.status === 'not_installed' ? '⚠️ 未检测到 Clash Verge，可点「复制通用直连规则」' : '✅ 已自动配置 Clash 直连规则');
          } else {
            showToast('❌ Clash 自动配置失败');
          }
        } catch (e) {
          if (resEl) {
            resEl.style.color = '#ff6b6b';
            resEl.textContent = '请求失败，请点右侧「复制通用直连规则」';
          }
        } finally {
          btn.disabled = false;
          btn.textContent = '一键配置 Clash 直连';
        }
      };
      $('btnCopyClashRule').onclick = () => copyTextRobust(clashSnippet).then(() => showToast('✅ 已复制通用直连规则'));
      container.querySelectorAll('[data-revoke-id]').forEach(btn => {
        btn.onclick = async () => {
          const did = btn.getAttribute('data-revoke-id');
          if (!did) return;
          const r = await fetch('/api/local-trusted/revoke', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ deviceId: did })
          });
          if (r.ok) {
            await refreshTrustedDevices();
            renderHub();
            showToast('已取消对该设备的信任');
          }
        };
      });
    }
  }

  function sendCtrl(obj) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(obj));
    }
  }

  function setupH264Decoder(sps, pps) {
    if (!supportsWebCodecs || !sps || sps.length < 4) return;
    try {
      if (decoder) { try { decoder.close(); } catch {} }
      const avcC = buildAvcC(sps, pps);
      const codecStr = `avc1.${hex2(sps[1])}${hex2(sps[2])}${hex2(sps[3])}`;
      decoder = new VideoDecoder({
        output: frame => {
          if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
            canvas.width = frame.displayWidth;
            canvas.height = frame.displayHeight;
            $('mRes').textContent = `${frame.displayWidth}×${frame.displayHeight}`;
          }
          ctx.drawImage(frame, 0, 0);
          frame.close();
          frameCounter++;
        },
        error: e => {
          console.warn('VideoDecoder error, falling back to JPEG', e);
          supportsWebCodecs = false;
          currentConfig.codec = 'jpeg';
          sendCtrl({ type: 'stream_config', config: currentConfig });
        }
      });
      decoder.configure({ codec: codecStr, description: avcC, optimizeForLatency: true });
    } catch (e) {
      console.warn('H264 configure failed:', e);
      supportsWebCodecs = false;
      currentConfig.codec = 'jpeg';
      sendCtrl({ type: 'stream_config', config: currentConfig });
    }
  }

  function hex2(n) { return (n || 0).toString(16).padStart(2, '0'); }

  function buildAvcC(sps, pps) {
    const out = new Uint8Array(11 + sps.length + pps.length);
    out[0] = 1; out[1] = sps[1]; out[2] = sps[2]; out[3] = sps[3];
    out[4] = 0xff; out[5] = 0xe1;
    out[6] = (sps.length >> 8) & 0xff; out[7] = sps.length & 0xff;
    out.set(sps, 8);
    let o = 8 + sps.length;
    out[o++] = 1;
    out[o++] = (pps.length >> 8) & 0xff; out[o++] = pps.length & 0xff;
    out.set(pps, o);
    return out;
  }

  async function handleBinaryFrame(buf) {
    byteCounter += buf.byteLength;
    const view = new DataView(buf);
    if (buf.byteLength < 18 || view.getUint8(0) !== 0xDC) return;
    const ftype = view.getUint8(1);
    const tsHi = view.getUint32(10);
    const tsLo = view.getUint32(14);
    const tsMs = tsHi * 4294967296 + tsLo;
    const payload = new Uint8Array(buf, 18);

    if (ftype === 0x03) {
      if (decodingJpeg) return;
      decodingJpeg = true;
      try {
        const blob = new Blob([payload], { type: 'image/jpeg' });
        const bmp = await createImageBitmap(blob);
        if (canvas.width !== bmp.width || canvas.height !== bmp.height) {
          canvas.width = bmp.width;
          canvas.height = bmp.height;
          $('mRes').textContent = `${bmp.width}×${bmp.height}`;
        }
        ctx.drawImage(bmp, 0, 0);
        bmp.close();
        frameCounter++;
      } finally {
        decodingJpeg = false;
      }
      return;
    }

    if (ftype === 0x01 && supportsWebCodecs) {
      if (payload.length < 4) return;
      const sLen = (payload[0] << 8) | payload[1];
      if (payload.length < 4 + sLen) return;
      const sps = payload.slice(2, 2 + sLen);
      const pOff = 2 + sLen;
      const pLen = (payload[pOff] << 8) | payload[pOff + 1];
      if (payload.length < pOff + 2 + pLen) return;
      const pps = payload.slice(pOff + 2, pOff + 2 + pLen);
      const avcc = payload.slice(pOff + 2 + pLen);
      const keyStr = Array.from(sps).join(',') + '|' + Array.from(pps).join(',');
      if (!decoder || decoder.state !== 'configured' || keyStr !== lastSpsPpsKey) {
        lastSpsPpsKey = keyStr;
        setupH264Decoder(sps, pps);
      }
      if (decoder && decoder.state === 'configured') {
        decoder.decode(new EncodedVideoChunk({ type: 'key', timestamp: tsMs * 1000, data: avcc }));
      }
    } else if (ftype === 0x02 && decoder && decoder.state === 'configured') {
      decoder.decode(new EncodedVideoChunk({ type: 'delta', timestamp: tsMs * 1000, data: payload }));
    }
  }

  function connectToTargetAuto(hosts, port, pin, trustToken = '') {
    const list = (hosts || []).map(s => (s || '').trim()).filter((s, i, a) => s && a.indexOf(s) === i);
    if (!list.length) { lastConnectError = '请输入连接口令或主机 IP'; renderHub(); return; }
    const cleanPin = (pin || '').trim();
    const saved = !trustToken ? findSavedPeer(list, port) : null;
    const effToken = (trustToken || (saved && saved.isTrusted ? saved.trustToken : '') || '').trim();
    if (!cleanPin && !effToken) { lastConnectError = '请输入 6 位访问码'; renderHub(); return; }
    pendingConnectHosts = list;
    pendingAttemptedPin = cleanPin;
    pendingUsedTrustToken = Boolean(!cleanPin && effToken);
    connectToTarget(list[0], port, cleanPin, list.slice(1), effToken);
  }

  function connectToTarget(host, port, pin, fallbackHosts = [], trustToken = '') {
    if (!host) { lastConnectError = '请输入目标主机 IP'; renderHub(); return; }
    const cleanPin = (pin || '').trim();
    const effToken = (trustToken || '').trim();
    if (!cleanPin && !effToken) { lastConnectError = '请输入 6 位访问码'; renderHub(); return; }
    if (!pendingConnectHosts.length) pendingConnectHosts = [host, ...fallbackHosts];
    lastConnectError = '';
    const errEl = $('connectErr');
    if (errEl) errEl.textContent = `正在自动检测线路并连接 ${host}:${port}…`;

    if (ws) { try { ws.close(); } catch {} }
    const proto = (location.protocol === 'https:' && host === location.hostname) ? 'wss' : 'ws';
    const targetAddr = host.includes(':') ? `[${host}]:${port}` : `${host}:${port}`;
    const curWs = new WebSocket(`${proto}://${targetAddr}/ws`);
    ws = curWs;
    curWs.binaryType = 'arraybuffer';

    let failoverTimer = null;
    if (fallbackHosts.length > 0) {
      failoverTimer = setTimeout(() => {
        if (!authed && ws === curWs && curWs.readyState !== WebSocket.OPEN) {
          try { curWs.close(); } catch {}
          connectToTarget(fallbackHosts[0], port, cleanPin, fallbackHosts.slice(1), effToken);
        }
      }, 2200);
    }

    curWs.onopen = () => {
      clearTimeout(failoverTimer);
      sendCtrl({
        type: 'auth',
        pin: cleanPin,
        clientName: localInfo ? localInfo.hostName : 'Web Browser',
        deviceId: getOrCreateDeviceId(),
        trustToken: effToken || undefined,
        trustDevice: true,
        config: currentConfig
      });
    };

    curWs.onerror = () => {
      clearTimeout(failoverTimer);
      if (!authed && ws === curWs) {
        if (fallbackHosts.length > 0) {
          connectToTarget(fallbackHosts[0], port, cleanPin, fallbackHosts.slice(1), effToken);
        } else {
          lastConnectError = `无法连接到 ${host}:${port}，请确认对方已开启 DeskCraft 且端口放行`;
          renderHub();
        }
      }
    };

    ws.onmessage = async ev => {
      if (typeof ev.data === 'string') {
        let msg;
        try { msg = JSON.parse(ev.data); } catch { return; }
        if (msg.type === 'auth_ok') {
          authed = true;
          const allHosts = pendingConnectHosts.length ? pendingConnectHosts : [host];
          const issuedToken = msg.trustToken || effToken || '';
          const paired = Boolean(msg.trustToken || msg.trustedPaired || effToken);
          if (!(localInfo && (host === '127.0.0.1' || host === 'localhost'))) {
            saveRecentPeer(host, port, cleanPin, {
              hosts: allHosts,
              name: msg.hostName || host,
              trustToken: issuedToken,
              isTrusted: paired
            });
          }
          if (msg.config) currentConfig = msg.config;
          if (msg.displays) displays = msg.displays;
          $('mHost').textContent = msg.hostName || host;
          $('hubOverlay').style.display = 'none';
          $('hud').style.display = 'flex';
          showToast(msg.trustToken ? `已连接到 ${msg.hostName || host} · 已记住免密信任` : `已连接到 ${msg.hostName || host}`);
          canvas.focus();
          startStatsLoop();
        } else if (msg.type === 'auth_fail') {
          if (pendingUsedTrustToken) {
            clearPeerTrust(host, port);
            lastConnectError = '对方已取消信任，请重新粘贴连接口令';
          } else {
            lastConnectError = msg.message || '访问码不正确';
          }
          ws.close();
          renderHub();
        } else if (msg.type === 'pong' && msg.ts) {
          lastRtt = Math.max(1, Math.round(Date.now() - msg.ts));
          $('mRtt').textContent = String(lastRtt);
        } else if (msg.type === 'clipboard_sync' && typeof msg.text === 'string') {
          remoteClipboardText = msg.text;
          if (currentConfig.clipboardSync) {
            copyTextRobust(msg.text).then(
              () => showToast('📋 已同步远端剪贴板'),
              () => showToast('📋 收到远端剪贴板（点顶部「剪贴板同步」复制）')
            );
          }
        } else if (msg.type === 'stream_config' && msg.config) {
          currentConfig = msg.config;
          if (activePopover === 'settings') renderSettingsPopover();
        }
      } else if (ev.data instanceof ArrayBuffer) {
        await handleBinaryFrame(ev.data);
      }
    };

    curWs.onclose = () => {
      clearTimeout(failoverTimer);
      if (ws !== curWs) return;
      clearInterval(pingTimer);
      if (authed) {
        authed = false;
        $('hud').style.display = 'none';
        $('popover').style.display = 'none';
        $('hubOverlay').style.display = 'flex';
        lastConnectError = '连接已断开';
        renderHub();
      }
    };
  }

  function startStatsLoop() {
    clearInterval(pingTimer);
    pingTimer = setInterval(() => {
      const now = performance.now();
      const dt = Math.max(0.1, (now - lastStatAt) / 1000);
      const fps = Math.round(frameCounter / dt);
      const mbps = (byteCounter * 8) / (dt * 1_000_000);
      $('mFps').textContent = String(fps);
      $('mMbps').textContent = mbps.toFixed(1);
      frameCounter = 0;
      byteCounter = 0;
      lastStatAt = now;
      sendCtrl({ type: 'ping', ts: Date.now() });
    }, 1000);
  }

  function normPos(ev) {
    const r = canvas.getBoundingClientRect();
    const x = Math.min(1, Math.max(0, (ev.clientX - r.left) / Math.max(1, r.width)));
    const y = Math.min(1, Math.max(0, (ev.clientY - r.top) / Math.max(1, r.height)));
    return { x, y };
  }

  let lastMoveSent = 0;
  canvas.addEventListener('pointermove', ev => {
    if (!authed) return;
    const now = performance.now();
    if (now - lastMoveSent < 12) return;
    lastMoveSent = now;
    const p = normPos(ev);
    if (ev.buttons) {
      const btn = (ev.buttons & 2) ? 2 : ((ev.buttons & 4) ? 1 : 0);
      sendCtrl({ type: 'input_mouse', action: 'drag', button: btn, x: p.x, y: p.y });
    } else {
      sendCtrl({ type: 'input_mouse', action: 'move', x: p.x, y: p.y });
    }
  });
  canvas.addEventListener('pointerdown', ev => {
    if (!authed) return;
    canvas.focus();
    const p = normPos(ev);
    sendCtrl({ type: 'input_mouse', action: 'down', button: ev.button, x: p.x, y: p.y });
  });
  canvas.addEventListener('pointerup', ev => {
    if (!authed) return;
    const p = normPos(ev);
    sendCtrl({ type: 'input_mouse', action: 'up', button: ev.button, x: p.x, y: p.y });
  });
  canvas.addEventListener('contextmenu', ev => ev.preventDefault());
  canvas.addEventListener('wheel', ev => {
    if (!authed) return;
    ev.preventDefault();
    const p = normPos(ev);
    const mult = ev.deltaMode === 1 ? 20 : 1;
    sendCtrl({ type: 'input_scroll', x: p.x, y: p.y, deltaX: ev.deltaX * mult, deltaY: ev.deltaY * mult });
  }, { passive: false });

  const pressedModifiers = new Map();
  const MODIFIER_CODES = new Set([
    'ShiftLeft', 'ShiftRight',
    'ControlLeft', 'ControlRight',
    'AltLeft', 'AltRight',
    'MetaLeft', 'MetaRight'
  ]);
  function releaseRemoteModifiers() {
    if (!authed || pressedModifiers.size === 0) {
      pressedModifiers.clear();
      return;
    }
    for (const [code, key] of pressedModifiers.entries()) {
      sendCtrl({
        type: 'input_key', isDown: false, key, code,
        shift: false, ctrl: false, alt: false, meta: false
      });
    }
    pressedModifiers.clear();
  }

  window.addEventListener('keydown', ev => {
    if (ev.key === 'Escape' && activePopover) {
      togglePopover(activePopover);
      return;
    }
    if (!authed || activePopover) return;
    ev.preventDefault();
    if (MODIFIER_CODES.has(ev.code)) {
      pressedModifiers.set(ev.code, ev.key);
    }
    sendCtrl({
      type: 'input_key', isDown: true, key: ev.key, code: ev.code,
      shift: ev.shiftKey, ctrl: ev.ctrlKey, alt: ev.altKey, meta: ev.metaKey
    });
  });
  window.addEventListener('keyup', ev => {
    if (MODIFIER_CODES.has(ev.code)) {
      pressedModifiers.delete(ev.code);
    }
    if (!authed) return;
    if (!activePopover) {
      ev.preventDefault();
    }
    sendCtrl({
      type: 'input_key', isDown: false, key: ev.key, code: ev.code,
      shift: ev.shiftKey, ctrl: ev.ctrlKey, alt: ev.altKey, meta: ev.metaKey
    });
  });
  window.addEventListener('blur', releaseRemoteModifiers);
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) releaseRemoteModifiers();
  });

  function togglePopover(kind) {
    const pop = $('popover');
    if (activePopover === kind) {
      activePopover = null;
      pop.style.display = 'none';
      return;
    }
    releaseRemoteModifiers();
    activePopover = kind;
    pop.style.display = 'block';
    if (kind === 'settings') renderSettingsPopover();
    else renderClipboardPopover();
  }

  function renderSettingsPopover() {
    const pop = $('popover');
    const dispOpts = displays.map(d =>
      `<option value="${Number(d.index) || 0}" ${currentConfig.displayIndex === d.index ? 'selected' : ''}>${escHtml(d.name)} (${Number(d.width) || 0}×${Number(d.height) || 0})</option>`
    ).join('');
    pop.innerHTML = `
      <div class="row">
        <div class="rowHeader"><span>清晰度 / 分辨率</span><strong>${escHtml(currentConfig.resolution)}</strong></div>
        <select id="sRes">
          <option value="original" ${currentConfig.resolution==='original'?'selected':''}>原画 (100%)</option>
          <option value="1080p" ${currentConfig.resolution==='1080p'?'selected':''}>超清 1080p</option>
          <option value="720p" ${currentConfig.resolution==='720p'?'selected':''}>高清 720p</option>
          <option value="540p" ${currentConfig.resolution==='540p'?'selected':''}>省流 540p</option>
        </select>
      </div>
      <div class="row">
        <div class="rowHeader"><span>目标帧率</span><strong>${Number(currentConfig.fps)} FPS</strong></div>
        <select id="sFps">
          <option value="60" ${currentConfig.fps===60?'selected':''}>60 FPS（丝滑）</option>
          <option value="30" ${currentConfig.fps===30?'selected':''}>30 FPS（均衡）</option>
          <option value="15" ${currentConfig.fps===15?'selected':''}>15 FPS（极省流）</option>
        </select>
      </div>
      <div class="row">
        <div class="rowHeader"><span>带宽上限</span><strong id="sBitVal">${Number(currentConfig.maxBitrateMbps).toFixed(1)} Mbps</strong></div>
        <input id="sBit" type="range" min="1" max="30" step="0.5" value="${Number(currentConfig.maxBitrateMbps)}" />
      </div>
      <div class="row">
        <div class="rowHeader"><span>编码通道</span></div>
        <select id="sCodec">
          <option value="h264" ${currentConfig.codec==='h264'?'selected':''}>H.264 硬件加速（推荐）</option>
          <option value="jpeg" ${currentConfig.codec==='jpeg'?'selected':''}>兼容帧模式 (JPEG)</option>
        </select>
      </div>
      ${displays.length > 1 ? `<div class="row"><div class="rowHeader"><span>显示器切换</span></div><select id="sDisp">${dispOpts}</select></div>` : ''}
      <div class="btnRow">
        <button id="applySettings" class="btn primary" style="flex:1">立即生效（不断连）</button>
        <button id="closePop" class="btn">关闭</button>
      </div>
    `;
    $('sBit').oninput = e => { $('sBitVal').textContent = `${parseFloat(e.target.value).toFixed(1)} Mbps`; };
    $('applySettings').onclick = () => {
      currentConfig.resolution = $('sRes').value;
      currentConfig.fps = parseInt($('sFps').value, 10);
      currentConfig.maxBitrateMbps = parseFloat($('sBit').value);
      currentConfig.codec = $('sCodec').value;
      if ($('sDisp')) currentConfig.displayIndex = parseInt($('sDisp').value, 10);
      sendCtrl({ type: 'stream_config', config: currentConfig });
      showToast(`✅ 已切换：${currentConfig.resolution} · ${currentConfig.fps}fps · ${currentConfig.maxBitrateMbps}Mbps`);
      togglePopover('settings');
    };
    $('closePop').onclick = () => togglePopover('settings');
  }

  function renderClipboardPopover() {
    const pop = $('popover');
    pop.innerHTML = `
      <div class="row">
        <div class="rowHeader"><span>双向剪贴板同步</span><strong>${currentConfig.clipboardSync ? '已开启' : '已暂停'}</strong></div>
        <textarea id="clipBox" rows="4" placeholder="在此粘贴或编辑文本，一键同步到远端电脑…"></textarea>
      </div>
      <div class="btnRow">
        <button id="pushClip" class="btn primary" style="flex:1">发送到远端</button>
        <button id="copyRemote" class="btn" style="flex:1">复制到本机</button>
      </div>
      <div class="btnRow">
        <button id="toggleClip" class="btn" style="flex:1">${currentConfig.clipboardSync ? '暂停自动同步' : '开启自动同步'}</button>
        <button id="closePop" class="btn">关闭</button>
      </div>
    `;
    $('clipBox').value = remoteClipboardText;
    $('pushClip').onclick = () => {
      const txt = $('clipBox').value;
      sendCtrl({ type: 'clipboard_sync', text: txt });
      showToast('📤 已推送到远端剪贴板');
    };
    $('copyRemote').onclick = () => {
      copyTextRobust($('clipBox').value).then(
        () => showToast('📋 已复制到本机剪贴板'),
        () => showToast('⚠️ 浏览器限制，请手动全选复制')
      );
    };
    $('toggleClip').onclick = () => {
      currentConfig.clipboardSync = !currentConfig.clipboardSync;
      $('btnClipboard').classList.toggle('active', currentConfig.clipboardSync);
      sendCtrl({ type: 'stream_config', config: currentConfig });
      renderClipboardPopover();
    };
    $('closePop').onclick = () => togglePopover('clipboard');
  }

  $('btnSettings').onclick = () => togglePopover('settings');
  $('btnClipboard').onclick = () => togglePopover('clipboard');
  $('btnFullscreen').onclick = () => {
    if (!document.fullscreenElement) document.documentElement.requestFullscreen?.();
    else document.exitFullscreen?.();
  };
  $('btnDisconnect').onclick = () => ws?.close();

  refreshLocalInfo().then(() => {
    const urlPin = new URLSearchParams(location.search).get('pin');
    if (urlPin && !localInfo) {
      try { history.replaceState(null, '', location.pathname); } catch {}
      connectToTargetAuto([location.hostname], location.port || (location.protocol === 'https:' ? 443 : 80), urlPin.trim());
    }
  });
})();
</script>
</body>
</html>
"""#
}
