/// Self-contained mobile-first PWA client talking directly to `fugue-server`'s
/// unified 12-byte binary frame protocol over `/v1/ws`.
pub fn render_mobile_pwa_html(token_hint: Option<&str>) -> String {
    let token_json = serde_json::to_string(token_hint.unwrap_or("")).unwrap_or_else(|_| "\"\"".into());
    format!(
        r#"<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<title>Fugue Mobile</title>
<link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/@xterm/xterm@5.5.0/css/xterm.min.css">
<style>
*{{margin:0;padding:0;box-sizing:border-box}}
html,body{{width:100%;height:100%;background:#15161e;color:#c0caf5;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;overflow:hidden;overscroll-behavior:none}}
body{{display:flex;flex-direction:column;height:100dvh;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)}}
#topbar{{display:flex;align-items:center;gap:8px;padding:8px 10px;background:#1f2335;border-bottom:1px solid #2f3549}}
#picker{{flex:1;min-width:0;background:#292e42;color:#c0caf5;border:1px solid #3b4261;border-radius:8px;padding:6px 8px;font-size:13px}}
.btn{{background:#3b4261;color:#c0caf5;border:none;border-radius:8px;padding:6px 10px;font-size:13px;font-weight:500;cursor:pointer;white-space:nowrap}}
.btn.primary{{background:#7aa2f7;color:#15161e}}
#dot{{width:8px;height:8px;border-radius:50%;background:#f7768e;flex-shrink:0}}
#dot.ok{{background:#9ece6a}}
#term{{flex:1;min-height:0;width:100%;padding:4px}}
#keys{{display:flex;gap:6px;padding:6px 8px;background:#1f2335;border-top:1px solid #2f3549;overflow-x:auto;-webkit-overflow-scrolling:touch}}
#keys button{{background:#292e42;color:#c0caf5;border:1px solid #3b4261;border-radius:6px;padding:6px 11px;font-size:12px;font-family:ui-monospace,SFMono-Regular,monospace;flex-shrink:0}}
</style>
</head>
<body>
<div id="topbar">
  <span id="dot" title="Connection"></span>
  <select id="picker"><option>Loading sessions…</option></select>
  <button class="btn primary" id="newBtn">+ New</button>
</div>
<div id="term"></div>
<div id="keys">
  <button data-seq="&#x1b;">ESC</button>
  <button data-seq="&#x09;">TAB</button>
  <button data-seq="&#x03;">^C</button>
  <button data-seq="&#x04;">^D</button>
  <button data-seq="&#x1b;[A">↑</button>
  <button data-seq="&#x1b;[B">↓</button>
  <button data-seq="&#x1b;[D">←</button>
  <button data-seq="&#x1b;[C">→</button>
  <button data-seq="&#x0d;">⏎</button>
</div>
<script src="https://cdn.jsdelivr.net/npm/@xterm/xterm@5.5.0/lib/xterm.min.js"></script>
<script src="https://cdn.jsdelivr.net/npm/@xterm/addon-fit@0.10.0/lib/addon-fit.min.js"></script>
<script>
const VER = 1;
const K = {{
  RPC_REQ: 0x01, PTY_IN: 0x02, PTY_RESIZE: 0x03, SUB: 0x04, UNSUB: 0x05, PING: 0x06,
  RPC_RESP: 0x81, EVENT: 0x82, SNAP_BEGIN: 0x83, SNAP_CHUNK: 0x84, SNAP_READY: 0x85, PTY_OUT: 0x86, META: 0x87
}};
const enc = new TextEncoder(), dec = new TextDecoder();
const token = new URLSearchParams(location.search).get('token') || {token_json};
const term = new Terminal({{ cursorBlink: true, fontSize: 13, theme: {{ background: '#15161e', foreground: '#c0caf5' }} }});
const fit = new FitAddon.FitAddon();
term.loadAddon(fit);
term.open(document.getElementById('term'));
fit.fit();

const dot = document.getElementById('dot');
const picker = document.getElementById('picker');
let ws = null, rpcSeq = 1, streamSeq = 1, activeBlock = null, activeStream = 0;
const pending = new Map();
let snapChunks = [];

function packFrame(kind, streamId, payloadBytes) {{
  const buf = new ArrayBuffer(12 + payloadBytes.length);
  const dv = new DataView(buf);
  dv.setUint8(0, VER);
  dv.setUint8(1, kind);
  dv.setUint16(2, 0, true);
  dv.setUint32(4, streamId, true);
  dv.setUint32(8, payloadBytes.length, true);
  new Uint8Array(buf, 12).set(payloadBytes);
  return buf;
}}

function sendJson(kind, streamId, obj) {{
  if (ws && ws.readyState === WebSocket.OPEN) {{
    ws.send(packFrame(kind, streamId, enc.encode(JSON.stringify(obj))));
  }}
}}

function rpc(method, params = {{}}) {{
  const id = 'm' + (rpcSeq++);
  return new Promise((resolve, reject) => {{
    pending.set(id, {{ resolve, reject }});
    sendJson(K.RPC_REQ, 0, {{ id, method, params }});
  }});
}}

function subscribeBlock(blockId) {{
  if (!blockId || !ws || ws.readyState !== WebSocket.OPEN) return;
  // The server protects the current stream for this connection. Subscribe the
  // replacement before releasing the previous tab, including after reconnect.
  const previousBlock = activeBlock, previousStream = activeStream;
  activeBlock = blockId;
  activeStream = streamSeq++;
  sendJson(K.SUB, 0, {{ block_id: blockId, stream_id: activeStream, format: 'vt' }});
  if (previousBlock && previousStream) {{
    sendJson(K.UNSUB, 0, {{ block_id: previousBlock, stream_id: previousStream }});
  }}
  snapChunks = [];
  term.reset();
  sendJson(K.PTY_RESIZE, 0, {{ block_id: blockId, cols: term.cols, rows: term.rows, cell_width: 9, cell_height: 20 }});
  const opt = [...picker.options].find(o => o.value === blockId);
  if (opt) opt.textContent = optionText(blockId, false);
  markSeen();
}}

// A done, blocked or error report no client has shown yet: the tab's dot in Fugue.
function hasUnseen(statuses) {{
  return Object.values(statuses || {{}}).some(r => r.state >= 2 && r.state <= 4 && r.seen === false);
}}
const labelByBlock = new Map();
function optionText(id, unseen) {{
  return (unseen ? '\u25CF ' : '') + (labelByBlock.get(id) || id);
}}
// Showing a terminal here in front marks its reports seen on every client.
function markSeen() {{
  if (!activeBlock || document.visibilityState !== 'visible' || !ws || ws.readyState !== WebSocket.OPEN) return;
  rpc('block.mark_seen', {{ block_id: activeBlock }}).catch(() => {{}});
}}
document.addEventListener('visibilitychange', markSeen);

async function refreshSessions() {{
  const st = await rpc('server.state');
  picker.innerHTML = '';
  const blocks = [];
  labelByBlock.clear();
  for (const s of (st.sessions || [])) {{
    for (const w of (s.windows || [])) {{
      for (const b of (w.blocks || [])) {{
        labelByBlock.set(b.block_id, `${{s.label}} · ${{b.label || b.title}}`);
        blocks.push({{ id: b.block_id, label: optionText(b.block_id, b.block_id !== activeBlock && hasUnseen(b.statuses)) }});
      }}
    }}
  }}
  if (blocks.length === 0) {{
    const created = await rpc('session.create', {{ cols: term.cols, rows: term.rows }});
    return refreshSessions();
  }}
  for (const b of blocks) {{
    const opt = document.createElement('option');
    opt.value = b.id;
    opt.textContent = b.label;
    picker.appendChild(opt);
  }}
  if (!activeBlock || !blocks.some(b => b.id === activeBlock)) {{
    picker.value = blocks[0].id;
    subscribeBlock(blocks[0].id);
  }} else {{
    picker.value = activeBlock;
    if (!activeStream) subscribeBlock(activeBlock);
  }}
}}

function connect() {{
  const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const basePath = location.pathname.replace(/\/mobile\/?$/, '');
  const q = token ? `?token=${{encodeURIComponent(token)}}` : '';
  ws = new WebSocket(`${{proto}}//${{location.host}}${{basePath}}/v1/ws${{q}}`);
  ws.binaryType = 'arraybuffer';
  ws.onopen = () => {{ activeStream = 0; dot.classList.add('ok'); refreshSessions(); }};
  ws.onclose = () => {{ dot.classList.remove('ok'); setTimeout(connect, 2000); }};
  ws.onmessage = (ev) => {{
    if (!(ev.data instanceof ArrayBuffer) || ev.data.byteLength < 12) return;
    const dv = new DataView(ev.data);
    const kind = dv.getUint8(1);
    const sid = dv.getUint32(4, true);
    const len = dv.getUint32(8, true);
    const body = new Uint8Array(ev.data, 12, len);
    if (kind === K.RPC_RESP) {{
      const resp = JSON.parse(dec.decode(body));
      const p = pending.get(resp.id);
      if (p) {{
        pending.delete(resp.id);
        resp.ok ? p.resolve(resp.result) : p.reject(new Error(resp.error));
      }}
    }} else if (kind === K.SNAP_BEGIN && sid === activeStream) {{
      snapChunks = [];
    }} else if (kind === K.SNAP_CHUNK && sid === activeStream) {{
      snapChunks.push(body.slice());
    }} else if (kind === K.SNAP_READY && sid === activeStream) {{
      for (const c of snapChunks) term.write(c);
      snapChunks = [];
    }} else if (kind === K.PTY_OUT && sid === activeStream && body.length > 8) {{
      term.write(body.subarray(8));
    }} else if (kind === K.META && sid === activeStream) {{
      // Another client (Fugue on the Mac) resized the terminal: draw at its size, or the
      // program's redraws for that size garble this screen.
      const size = JSON.parse(dec.decode(body)).pty_size;
      if (size && (term.cols !== size.cols || term.rows !== size.rows)) term.resize(size.cols, size.rows);
    }} else if (kind === K.EVENT) {{
      const e = JSON.parse(dec.decode(body));
      if (['session.created','window.created','block.created','block.closed','window.closed'].includes(e.event)) {{
        refreshSessions();
      }} else if (e.event === 'block.meta_changed' && e.block_id) {{
        const unseen = hasUnseen(e.payload && e.payload.statuses);
        if (e.block_id === activeBlock) {{
          if (unseen) markSeen();
        }} else {{
          const opt = [...picker.options].find(o => o.value === e.block_id);
          if (opt) opt.textContent = optionText(e.block_id, unseen);
        }}
      }}
    }}
  }};
}}

picker.addEventListener('change', () => subscribeBlock(picker.value));
document.getElementById('newBtn').addEventListener('click', async () => {{
  const b = await rpc('window.new', {{ cols: term.cols, rows: term.rows }});
  await refreshSessions();
  if (b && b.block_id) {{ picker.value = b.block_id; subscribeBlock(b.block_id); }}
}});
term.onData(data => {{
  if (activeStream && ws && ws.readyState === WebSocket.OPEN) {{
    ws.send(packFrame(K.PTY_IN, activeStream, enc.encode(data)));
  }}
}});
document.querySelectorAll('#keys button').forEach(btn => {{
  btn.addEventListener('click', () => {{
    const seq = btn.getAttribute('data-seq');
    if (seq && activeStream && ws && ws.readyState === WebSocket.OPEN) {{
      ws.send(packFrame(K.PTY_IN, activeStream, enc.encode(seq)));
      term.focus();
    }}
  }});
}});
window.addEventListener('resize', () => {{
  fit.fit();
  if (activeBlock) sendJson(K.PTY_RESIZE, 0, {{ block_id: activeBlock, cols: term.cols, rows: term.rows, cell_width: 9, cell_height: 20 }});
}});
connect();
</script>
</body>
</html>"#
    )
}
