import Foundation

/// Self-contained zero-CDN Web / PWA Control Client served directly by DeskCraft Host.
/// Works on Windows, Ubuntu, macOS, iPhone, and iPad browsers (WebCodecs H.264 + JPEG fallback).
enum WebClientHTML {
    static let page: String = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no" />
<title>DeskCraft — 远程桌面控制端</title>
<style>
  :root {
    --bg: #0e1014;
    --chrome: #161920;
    --elevated: #1e222c;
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
  #loginOverlay {
    position: fixed; inset: 0; display: flex; align-items: center; justify-content: center;
    background: radial-gradient(circle at 50% 35%, rgba(34,199,216,0.14), transparent 55%), var(--bg);
    z-index: 50;
  }
  .card {
    width: 340px; max-width: 92vw; background: var(--chrome);
    border: 1px solid var(--border); border-radius: 16px; padding: 26px 24px;
    box-shadow: 0 24px 60px rgba(0,0,0,0.55);
  }
  .brand { font-size: 20px; font-weight: 700; display: flex; align-items: center; gap: 10px; margin-bottom: 6px; }
  .dot { width: 10px; height: 10px; border-radius: 50%; background: var(--accent); box-shadow: 0 0 12px var(--accent); }
  .sub { font-size: 12.5px; color: var(--muted); margin-bottom: 18px; line-height: 1.5; }
  label { display: block; font-size: 11.5px; color: var(--muted); margin-bottom: 6px; }
  input, select, textarea {
    width: 100%; background: #101218; color: var(--text);
    border: 1px solid rgba(255,255,255,0.12); border-radius: 9px;
    padding: 9px 11px; font-size: 13px; outline: none; user-select: text; -webkit-user-select: text;
  }
  input:focus, select:focus, textarea:focus { border-color: var(--accent); }
  .btn {
    display: inline-flex; align-items: center; justify-content: center; gap: 6px;
    padding: 9px 14px; border-radius: 9px; border: 1px solid var(--border);
    background: var(--elevated); color: var(--text); font-size: 12.5px; font-weight: 600;
    cursor: pointer; transition: opacity .15s;
  }
  .btn:hover { opacity: 0.9; }
  .btn.primary { background: var(--accent); color: #081316; border-color: transparent; }
  .btn.full { width: 100%; margin-top: 14px; padding: 11px; font-size: 13.5px; }
  .err { color: #ff6b6b; font-size: 12px; margin-top: 10px; min-height: 16px; }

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
  .row { margin-bottom: 12px; }
  .rowHeader { display: flex; justify-content: space-between; font-size: 12px; margin-bottom: 5px; color: var(--muted); }
  .rowHeader strong { color: var(--accent); }
  .btnRow { display: flex; gap: 8px; margin-top: 8px; }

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
</style>
</head>
<body>
<div id="loginOverlay">
  <div class="card">
    <div class="brand"><span class="dot"></span>DeskCraft</div>
    <div class="sub">输入主机上显示的 6 位访问码，开始超低延迟远程控制与双向剪贴板同步。</div>
    <label for="pinInput">6 位访问码 (PIN)</label>
    <input id="pinInput" type="text" inputmode="numeric" maxlength="12" placeholder="例如 482910" autocomplete="off" />
    <button id="connectBtn" class="btn primary full">立即连接</button>
    <div id="loginErr" class="err"></div>
  </div>
</div>

<div id="hud">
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
    resolution: '1080p',
    fps: 60,
    maxBitrateMbps: 8.0,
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
    el._t = setTimeout(() => el.style.display = 'none', 2200);
  }

  function sendCtrl(obj) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(obj));
    }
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
      decoder.configure({
        codec: codecStr,
        description: avcC,
        optimizeForLatency: true
      });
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
    const w = view.getUint32(2);
    const h = view.getUint32(6);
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

  function connect() {
    const pin = $('pinInput').value.trim();
    if (!pin) { $('loginErr').textContent = '请输入 6 位访问码'; return; }
    $('loginErr').textContent = '正在连接…';
    const proto = location.protocol === 'https:' ? 'wss' : 'ws';
    ws = new WebSocket(`${proto}://${location.host}/ws`);
    ws.binaryType = 'arraybuffer';

    ws.onopen = () => {
      sendCtrl({ type: 'auth', pin, clientName: 'Web Browser', config: currentConfig });
    };

    ws.onmessage = async ev => {
      if (typeof ev.data === 'string') {
        let msg;
        try { msg = JSON.parse(ev.data); } catch { return; }
        if (msg.type === 'auth_ok') {
          authed = true;
          if (msg.config) currentConfig = msg.config;
          if (msg.displays) displays = msg.displays;
          $('loginOverlay').style.display = 'none';
          $('hud').style.display = 'flex';
          showToast(`已连接到 ${msg.hostName || 'DeskCraft 主机'}`);
          canvas.focus();
          startStatsLoop();
        } else if (msg.type === 'auth_fail') {
          $('loginErr').textContent = msg.message || '访问码不正确';
          ws.close();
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

    ws.onclose = () => {
      clearInterval(pingTimer);
      if (authed) {
        authed = false;
        $('hud').style.display = 'none';
        $('popover').style.display = 'none';
        $('loginOverlay').style.display = 'flex';
        $('loginErr').textContent = '连接已断开';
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

  window.addEventListener('keydown', ev => {
    if (ev.key === 'Escape' && activePopover) {
      togglePopover(activePopover);
      return;
    }
    if (!authed || activePopover) return;
    ev.preventDefault();
    sendCtrl({
      type: 'input_key', isDown: true, key: ev.key, code: ev.code,
      shift: ev.shiftKey, ctrl: ev.ctrlKey, alt: ev.altKey, meta: ev.metaKey
    });
  });
  window.addEventListener('keyup', ev => {
    if (!authed || activePopover) return;
    ev.preventDefault();
    sendCtrl({
      type: 'input_key', isDown: false, key: ev.key, code: ev.code,
      shift: ev.shiftKey, ctrl: ev.ctrlKey, alt: ev.altKey, meta: ev.metaKey
    });
  });

  function togglePopover(kind) {
    const pop = $('popover');
    if (activePopover === kind) {
      activePopover = null;
      pop.style.display = 'none';
      return;
    }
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
        <div class="rowHeader"><span>目标帧率</span><strong>${currentConfig.fps} FPS</strong></div>
        <select id="sFps">
          <option value="60" ${currentConfig.fps===60?'selected':''}>60 FPS（丝滑）</option>
          <option value="30" ${currentConfig.fps===30?'selected':''}>30 FPS（均衡）</option>
          <option value="15" ${currentConfig.fps===15?'selected':''}>15 FPS（极省流）</option>
        </select>
      </div>
      <div class="row">
        <div class="rowHeader"><span>带宽上限</span><strong id="sBitVal">${currentConfig.maxBitrateMbps.toFixed(1)} Mbps</strong></div>
        <input id="sBit" type="range" min="1" max="30" step="0.5" value="${currentConfig.maxBitrateMbps}" />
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

  $('connectBtn').onclick = connect;
  $('pinInput').addEventListener('keydown', e => { if (e.key === 'Enter') connect(); });
  $('btnSettings').onclick = () => togglePopover('settings');
  $('btnClipboard').onclick = () => togglePopover('clipboard');
  $('btnFullscreen').onclick = () => {
    if (!document.fullscreenElement) document.documentElement.requestFullscreen?.();
    else document.exitFullscreen?.();
  };
  $('btnDisconnect').onclick = () => ws?.close();
})();
</script>
</body>
</html>
"""#
}
