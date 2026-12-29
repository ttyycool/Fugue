#!/usr/bin/env python3
"""The images of this computer a reply names, in the Web Shell page's Agents mode (web_terminal_deck_images.rs).

Built on web-phone-deck.py (a scratch server and HOME under /tmp, a headless browser). One conversation
names files of a scratch folder outside its own in every way a reply can: a path written out, right
beside Chinese, `~/`, a Markdown image, a code span, a table, a relative path; and files that must not
show. Each check runs on a phone (390x844) and on a desktop page (1280x800).

Checks:
  show      each image under the text that names it, once a reply and six at most, its path still
            there; within the layout's bounds and never enlarged; a long page cut to its start, a strip
            to its left end; nothing for a missing file, a text or an SVG named .png, one too large,
            a code block, tool output or a prompt
  steady    the conversation is as high before its images load as after (their places are kept)
  copy      a right click and a long press on an image, small or enlarged, reach the browser's own
            menu (no menu of the page's, nothing prevented), on an <img> that holds the file's bytes
  viewer    a click enlarges it to the whole file; a pinch zooms; its button, a tap, Esc and the
            phone's back close it, and the conversation is still there
  drag      enlarged past the window (its actual size, Ctrl and the wheel; a double tap) it follows the left
            button or a finger, stops at its edges, stays open when let go, and keeps the browser's
            menu; the pointer is a hand; fitted, it does none of that and a click closes it
  again     a file written again shows anew, at once and after a reload
  side      a /btw answer from the agent's log shows its image; one read off the screen, its path
  draft     an image pasted into a new conversation shows in its first prompt from the send on, also
            while the draft becomes a tab and before the agent has logged it

Writes <out>/{phone,desktop}-*.png and report.json.

Usage:
  python3 scripts/web-deck-images.py --server <fugue-server> --cli <fugue> [--page clients/fugue-web/index.html] [--only phone|desktop]
"""
import argparse, base64, datetime, hashlib, importlib.util, json, os, struct, sys, time, traceback, zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('fugue_web_phone_deck', ROOT / 'scripts/web-phone-deck.py')
pd = importlib.util.module_from_spec(_spec)
_argv, sys.argv = sys.argv, [sys.argv[0]]
_spec.loader.exec_module(pd)
sys.argv = _argv


DESKTOP_UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'


def png(width, height, colour, noise=False):
    """A PNG: bands of `colour` with a frame and a diagonal, or noise, which does not compress."""
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
    r, g, b = colour
    edge, rows = max(1, min(width, height) // 60), []
    for y in range(height):
        if noise:
            rows.append(b'\0' + os.urandom(width * 3)); continue
        shade = 1 - .5 * (y * 12 // height) / 12
        line = bytearray(bytes((int(r * shade), int(g * shade), int(b * shade))) * width)
        x = y * width // height
        for a, z in ((0, edge), (width - edge, width), (max(0, x - edge), min(width, x + edge))):
            line[a * 3:z * 3] = b'\xff' * ((z - a) * 3)
        if y < edge or y >= height - edge: line[:] = b'\xff' * (width * 3)
        rows.append(b'\0' + bytes(line))
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b''.join(rows), 1)) + chunk(b'IEND', b''))


def fixture(p):
    """The files, and the conversation: [(name of the case, the reply, the images it shows)]."""
    pics, home = p.state_dir / 'pics', p.home
    pics.mkdir(); (home / 'shots').mkdir()
    agent = p.agent('pictures', 'proj-pics', prompts=False)
    (agent['proj'] / 'docs').mkdir()
    sizes = {'bike.png': (1680, 944, (52, 120, 200)), 'login.png': (1179, 2556, (120, 80, 190)), 'code.png': (1200, 800, (40, 140, 110)),
             'long.png': (1200, 9000, (200, 110, 50)), 'wide.png': (4000, 300, (180, 60, 90)), 'icon.png': (24, 24, (230, 160, 30)),
             **{f'n{i}.png': (640, 360, (60 + 20 * i, 90, 220 - 20 * i)) for i in range(1, 9)}}
    for name, (w, h, colour) in sizes.items(): (pics / name).write_bytes(png(w, h, colour))
    (pics / 'big.png').write_bytes(png(2200, 1800, (0, 0, 0), noise=True)); sizes['big.png'] = (2200, 1800, None)
    (pics / 'huge.png').write_bytes(png(2400, 2500, (0, 0, 0), noise=True))
    (home / 'shots/home.png').write_bytes(png(1440, 900, (90, 150, 60))); sizes['home.png'] = (1440, 900, None)
    (agent['proj'] / 'docs/rel.png').write_bytes(png(800, 500, (150, 90, 160))); sizes['rel.png'] = (800, 500, None)
    (pics / 'text.png').write_text('-----BEGIN PRIVATE KEY-----')
    (pics / 'drawing.png').write_text("<svg xmlns='http://www.w3.org/2000/svg'><script>document.title='run'</script></svg>")
    (pics / 'key').write_text('secret'); (pics / 'link.png').symlink_to(pics / 'key')
    many = '\n'.join(f'- {pics}/n{i}.png' for i in range(1, 9))
    cases = [
        ('path', f'拼好的总图：\n\n{pics}/bike.png', ['bike.png']),
        ('chinese', f'登录页的截图在{pics}/login.png里，标题已经改好。', ['login.png']),
        ('home', '首页截图：~/shots/home.png', ['home.png']),
        ('markdown', f'改完以后是这样：\n\n![代码页]({pics}/code.png)\n\n下面接着改设置页。', ['code.png']),
        ('code span', f'图标存在 `{pics}/icon.png`，相对路径 `docs/rel.png` 也行。', ['icon.png', 'rel.png']),
        ('table', f'| 页面 | 截图 |\n| --- | --- |\n| 代码 | {pics}/code.png |', ['code.png']),
        ('many', f'一共八张，第一张再说一遍：\n\n{many}\n\n还是 {pics}/n1.png', [f'n{i}.png' for i in range(1, 7)]),
        ('long', f'整页长图：{pics}/long.png', ['long.png']),
        ('wide', f'横条：{pics}/wide.png', ['wide.png']),
        ('big', f'大图：{pics}/big.png', ['big.png']),
        ('none', f'没有的 {pics}/missing.png，文本 {pics}/text.png，SVG {pics}/drawing.png，软链接 {pics}/link.png，太大 {pics}/huge.png\n\n```\n{pics}/bike.png\n```', []),
    ]
    records, parent = [], None
    def rec(kind, content):
        nonlocal parent
        records.append(json.dumps({'type': kind, 'uuid': f'pic-{len(records)}', 'parentUuid': parent, 'sessionId': 'pics', 'cwd': str(agent['proj']),
                                   'timestamp': '2026-12-24T10:00:00.000Z', 'message': {'role': kind, 'content': content}}))
        parent = f'pic-{len(records) - 1}'
    for i, (name, reply, _) in enumerate(cases):
        rec('user', f'{name}: {pics}/bike.png')
        rec('assistant', [{'type': 'tool_use', 'id': f'toolu_{i}', 'name': 'Bash', 'input': {'command': 'ls'}}])
        rec('user', [{'type': 'tool_result', 'tool_use_id': f'toolu_{i}', 'content': f'{pics}/bike.png'}])
        rec('assistant', [{'type': 'text', 'text': reply}])
    agent['log'].write_text('\n'.join(records) + '\n')
    return agent, pics, cases, sizes


# Holds the page's requests for images until window.__letGo() (put in before the page loads).
HOLD = """(function(){var real=window.fetch,go,gate=new Promise(function(r){go=r;});window.__letGo=go;
  window.fetch=function(u,o){var f=this,a=arguments;return o&&/deckNamedImage/.test(o.body||'')?gate.then(function(){return real.apply(f,a);}):real.apply(f,a);};})()"""
# Keeps the blobs the page makes, by address: what an <img> holds, which is what the browser's menu copies.
KEEP = """(function(){var make=URL.createObjectURL;window.__blobs={};URL.createObjectURL=function(b){var u=make.call(URL,b);window.__blobs[u]=b;return u;};})()"""
HASH = """window.__blobs[%s].arrayBuffer().then(function(b){return crypto.subtle.digest('SHA-256',b)}).then(function(d){return Array.from(new Uint8Array(d)).map(function(x){return ('0'+x.toString(16)).slice(-2)}).join('')})"""
# Each reply: the images under it, as they show, and its text.
READ = """Array.from(document.querySelectorAll('#deck .dw-asst')).map(function(t){return {text:t.textContent,images:Array.from(t.querySelectorAll('.dw-fimg:not(.gone)')).map(function(a){
  var r=a.getBoundingClientRect(),i=a.firstChild;return {name:a.getAttribute('aria-label'),w:Math.round(r.width)-2,h:Math.round(r.height)-2,right:Math.round(r.right),nw:i.naturalWidth,nh:i.naturalHeight,done:i.complete&&i.naturalWidth>0}})}})"""
# What the browser's own menu would come up on, and whether the page kept it from coming.
MENU = """(function(){window.__menu=null;window.addEventListener('contextmenu',function(e){window.__menu={tag:e.target.tagName,prevented:e.defaultPrevented,src:e.target.src||''};});return 1})()"""


def boxes(p):
    """The conversation gone through from its start, so that every image comes near the view."""
    p.ev("(async function(){var s=document.querySelector('#deck .dw-scroll');for(var y=-s.scrollHeight;y<0;y+=500){s.scrollTop=y;await new Promise(function(r){setTimeout(r,60)})}s.scrollTop=0;return 1})()")
    p.wait("Array.from(document.querySelectorAll('#deck .dw-fimg:not(.gone) img')).every(function(i){return i.complete&&i.naturalWidth})", 20)
    return p.ev(READ)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--only', choices=('phone', 'desktop')); parser.add_argument('--page'); parser.add_argument('--server'); parser.add_argument('--cli'); parser.add_argument('--out')
    args = parser.parse_args()
    out = Path(args.out) if args.out else ROOT / 'reports/web-deck-images' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True, exist_ok=True)
    p = pd.PhoneDeck(out, args.page, args.server, args.cli)
    results, failed = {}, 0

    def check(name, fn):
        nonlocal failed
        started = time.monotonic()
        try: results[name] = {'ok': True, **(fn() or {})}
        except Exception as e:
            failed += 1
            results[name] = {'ok': False, 'error': f'{type(e).__name__}: {e}', 'trace': traceback.format_exc()}
            try: p.shot(f'{name}-FAILED')
            except Exception: pass
        print(f"[{'OK  ' if results[name]['ok'] else 'FAIL'}] {name} ({time.monotonic() - started:.1f} s){'' if results[name]['ok'] else ' ' + results[name]['error']}", flush=True)

    try:
        p.up()
        agent, pics, cases, sizes = fixture(p)
        pane = pd.wd.page_id(agent['block'])
        p.do(cmd='init', source=KEEP)
        for layout in ('phone', 'desktop'):
            if args.only and args.only != layout: continue
            phone = layout == 'phone'

            def load(hold=False):
                held = p.do(cmd='init', source=HOLD) if hold else None
                p.phone() if phone else p.do(cmd='desktop', width=1280, height=800, scale=2, ua=DESKTOP_UA)
                p.ev("(localStorage.setItem('fugue.wt.mode','deck'),1)")
                p.do(cmd='reload')
                p.wait("window._wbDeck&&window._wbDeck.state().on&&!!window._wbDeck.state().phone===%s" % json.dumps(phone), 20)
                p.wait("document.querySelector('#deck .dw-row[data-pane=\"%s\"]')" % pane, 15)
                if phone: p.open_thread(pane)
                else: p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
                p.wait("window._wbDeck.state().pane===%s&&document.querySelectorAll('#deck .dw-asst').length===%d" % (json.dumps(pane), len(cases)), 15)
                if held: p.do(cmd='uninit', id=held)

            def to(k, n=0):
                """The n-th image of reply k in the middle of the view; its centre."""
                node = "document.querySelectorAll('#deck .dw-asst')[%d].querySelectorAll('.dw-fimg:not(.gone)')[%d]" % (k, n)
                for _ in range(4):
                    p.ev("(function(){%s.scrollIntoView({block:'center'});return 1})()" % node); time.sleep(.25)
                p.wait(node + ".firstChild.naturalWidth", 15)
                r = p.ev("(function(){var r=%s.getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2]})()" % node)
                return node, r[0], r[1]

            def steady():
                load(hold=True)
                p.wait("document.querySelectorAll('#deck .dw-fimg').length>=10", 10)
                time.sleep(.5)
                height = "document.querySelector('#deck .dw-col').scrollHeight"
                # Every turn laid out once: far ones have an estimated height until then.
                p.ev("(async function(){var s=document.querySelector('#deck .dw-scroll');for(var y=-s.scrollHeight;y<0;y+=400){s.scrollTop=y;await new Promise(function(r){setTimeout(r,50)})}s.scrollTop=0;return 1})()")
                before, empty = p.ev(height), p.ev(READ)
                assert not any(i['nw'] for t in empty for i in t['images']), 'an image loaded early'
                p.shot(f'{layout}-placeholders')
                p.ev('(window.__letGo(),1)')
                boxes(p)
                after = p.ev(height)
                assert before == after, (before, after)
                return {'height': after}

            def show():
                found = boxes(p)
                most_w, most_h = (p.ev("document.querySelector('#deck .dw-col').clientWidth"), 320) if phone else (440, 260)
                for (name, reply, want), got in zip(cases, found):
                    assert [i['name'] for i in got['images']] == want, (name, got)
                    for i in got['images']:
                        w, h = sizes[i['name']][:2]
                        assert (i['nw'], i['nh']) == (w, h), (name, i)
                        assert i['w'] <= min(w, most_w) and i['h'] <= min(h, most_h) and i['right'] <= (390 if phone else 1280), (name, i)
                    if name != 'markdown':
                        assert all(str(pics / n) in got['text'] for n in want if n not in ('home.png', 'rel.png')), (name, got['text'])
                shape = {i['name']: (i['w'], i['h']) for t in found for i in t['images']}
                lefts = p.ev("Array.from(document.querySelectorAll('#deck .dw-iblk')).filter(function(b){return b.offsetHeight&&b.querySelector('.dw-fimg:not(.gone)')}).map(function(b){return b.querySelector('.dw-fimg:not(.gone)').getBoundingClientRect().left-b.getBoundingClientRect().left})")
                assert lefts and not any(lefts), lefts
                assert shape['icon.png'] == (24, 24) and shape['long.png'] == (278, most_h) and shape['wide.png'][1] == 80, shape
                assert abs(shape['bike.png'][0] / shape['bike.png'][1] - 1680 / 944) < .02, shape
                assert p.ev("document.querySelectorAll('#deck .dw-user .dw-fimg,#deck .dw-work .dw-fimg').length") == 0
                assert p.ev('document.title') != 'run'
                for k, (name, _, want) in enumerate(cases):
                    if want: to(k, len(want) // 2)
                    else: p.ev("(function(){document.querySelectorAll('#deck .dw-asst')[%d].scrollIntoView({block:'center'});return 1})()" % k)
                    time.sleep(.2); p.shot(f"{layout}-{name.replace(' ', '-')}")
                return {'shown': shape}

            def press(x, y):
                """The right button's click, or a finger's long press."""
                p.ev('(window.__menu=null,1)')
                if phone: p.do(cmd='hold', x=x, y=y)
                else: p.do(cmd='rightclick', x=x, y=y)
                p.wait('window.__menu', 5); time.sleep(.3)
                menu = p.ev('window.__menu')
                shown = p.ev("Array.from(document.querySelectorAll('.mk-menu,#ph-menu.show')).filter(function(m){return m.offsetWidth>0}).length")
                assert menu['tag'] == 'IMG' and not menu['prevented'] and not shown, (menu, shown)
                return menu['src']

            def copy():
                p.ev(MENU)
                node, x, y = to(7)
                small = press(x, y)
                assert small == p.ev(node + '.firstChild.src') and p.ev("!document.getElementById('dw-viewer')"), small
                if phone: p.do(cmd='tap', x=x, y=y)
                else: p.ev('(%s.click(),1)' % node)
                p.wait("document.querySelector('#dw-viewer img')&&document.querySelector('#dw-viewer img').naturalHeight", 5)
                r = p.ev("(function(){var r=document.querySelector('#dw-viewer img').getBoundingClientRect();return [r.left+r.width/2,Math.min(r.top+r.height/2,innerHeight/2)]})()")
                large = press(*r)
                size = p.ev("(function(){var i=document.querySelector('#dw-viewer img');return [i.naturalWidth,i.naturalHeight]})()")
                assert large == small and size == [1200, 9000], (small, large, size)
                assert p.ev(HASH % json.dumps(large)) == hashlib.sha256((pics / 'long.png').read_bytes()).hexdigest()
                assert p.ev("!!document.getElementById('dw-viewer')"), 'the press closed it'
                p.shot(f'{layout}-viewer-long')
                p.ev("(function(){document.querySelector('#dw-viewer>button').click();return 1})()")
                if phone:  # the words beside it keep the page's own sheet
                    r = p.ev("(function(){var r=%s.closest('.dw-iblk').firstChild.getBoundingClientRect();return [r.left+40,r.top+10]})()" % node)
                    p.do(cmd='hold', x=r[0], y=r[1]); time.sleep(.5)
                    assert p.sheet_labels(), 'no sheet for a long press on the text'
                    p.ev("(document.getElementById('ph-menu').classList.remove('show'),1)")
                return {'menu_on': 'img', 'size': size}

            def viewer():
                node, x, y = to(0)
                opened = "document.querySelector('#dw-viewer img')&&document.querySelector('#dw-viewer img').naturalWidth===1680"
                def enlarge():
                    if phone: p.do(cmd='tap', x=x, y=y)
                    else: p.ev('(%s.click(),1)' % node)
                    p.wait(opened, 5); time.sleep(.4)
                enlarge(); p.shot(f'{layout}-viewer')
                r = p.ev("(function(){var r=document.querySelector('#dw-viewer>button').getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2]})()")
                if phone: p.do(cmd='tap', x=r[0], y=r[1])
                else: p.ev("(function(){document.querySelector('#dw-viewer>button').click();return 1})()")
                p.wait("!document.getElementById('dw-viewer')", 3)
                if phone:
                    enlarge()
                    z = p.ev("""(function(){var v=document.getElementById('dw-viewer');function T(id,x,y){return new Touch({identifier:id,target:v,clientX:x,clientY:y});}
                      function ev(type,list){v.dispatchEvent(new TouchEvent(type,{touches:list,targetTouches:list,changedTouches:list,bubbles:true,cancelable:true}));}
                      ev('touchstart',[T(1,180,420),T(2,210,420)]);for(var k=1;k<=10;k++)ev('touchmove',[T(1,180-k*8,420),T(2,210+k*8,420)]);ev('touchend',[]);
                      return document.querySelector('#dw-viewer img').style.transform})()""")
                    assert 'scale(' in z, z
                    p.shot('phone-viewer-zoomed')
                    for _ in range(2):  # and once more: its place in the history is back
                        p.ev('(history.back(),1)'); p.wait("!document.getElementById('dw-viewer')", 3); time.sleep(.3)
                        assert p.st()['screen'] == 'thread', p.st()
                        enlarge()
                    p.do(cmd='tap', x=195, y=150)
                else:
                    enlarge(); p.do(cmd='key', key='Escape', vk=27)
                p.wait("!document.getElementById('dw-viewer')", 3)
                if phone:
                    assert p.st()['screen'] == 'thread'
                    p.ev('(history.back(),1)'); p.wait("window._wbDeck.state().screen==='list'", 5)
                    p.open_thread(pane)
                return {}

            def drag():
                node, x, y = to(0)
                box = "(function(){var r=document.querySelector('#dw-viewer img').getBoundingClientRect();return [r.left,r.top,r.right,r.bottom].map(Math.round)})()"
                cursor = "getComputedStyle(document.querySelector('#dw-viewer img')).cursor"
                is_open = "!!document.getElementById('dw-viewer')"
                w, h = (390, 844) if phone else (1280, 800)
                def enlarge():
                    if phone: p.do(cmd='tap', x=x, y=y)
                    else: p.ev('(%s.click(),1)' % node)
                    p.wait("document.querySelector('#dw-viewer img')&&document.querySelector('#dw-viewer img').naturalWidth===1680", 5); time.sleep(.5)
                def pull(dx, dy):
                    x1, y1 = w / 2 - dx / 2, h / 2 - dy / 2
                    if phone: p.do(cmd='swipe', x1=x1, y1=y1, x2=x1 + dx, y2=y1 + dy, ms=200)
                    else:
                        p.do(cmd='mouse', type='mouseMoved', x=x1, y=y1); p.do(cmd='mouse', type='mousePressed', x=x1, y=y1)
                        for k in range(1, 6): p.do(cmd='mouse', type='mouseMoved', x=x1 + dx * k / 5, y=y1 + dy * k / 5, held=True)
                        held = p.ev(cursor)
                        p.do(cmd='mouse', type='mouseReleased', x=x1 + dx, y=y1 + dy)
                        assert held == ('grabbing' if before == 'grab' else before), held
                    time.sleep(.4)
                    return p.ev(box) if p.ev(is_open) else None
                enlarge()
                fitted, before = p.ev(box), p.ev(cursor)
                assert before == 'zoom-out' and fitted[0] >= 0 and fitted[2] <= w, (before, fitted)
                if not phone:
                    for t in ('mouseMoved', 'mousePressed', 'mouseReleased'): p.do(cmd='mouse', type=t, x=w / 2, y=h / 2)
                    p.wait('!' + is_open, 3)
                    enlarge()
                    p.do(cmd='wheel', x=300, y=300, dy=-60, ctrl=True); time.sleep(.2)
                    zoomed = p.ev(box)
                    assert zoomed[2] - zoomed[0] > fitted[2] - fitted[0], zoomed
                    p.ev("(document.querySelectorAll('#dw-viewer>button')[1].click(),1)")
                    assert p.ev(box) == fitted, (p.ev(box), fitted)
                    p.ev("(document.querySelectorAll('#dw-viewer>button')[1].click(),1)")
                    assert p.ev(box)[2] - p.ev(box)[0] == 1680, p.ev(box)
                else:
                    p.do(cmd='tap', x=195, y=422); p.do(cmd='tap', x=195, y=422); time.sleep(.5)
                start, before = p.ev(box), p.ev(cursor)
                assert before == 'grab', before
                moved = pull(-90, -50)
                # On a phone only its width is past the window: its height stays in the middle.
                want = [-90, 0 if phone else -50]
                assert moved and abs(moved[0] - start[0] - want[0]) <= (10 if phone else 1) and abs(moved[1] - start[1] - want[1]) <= 1, (start, moved)
                p.shot(f'{layout}-viewer-dragged')
                p.ev(MENU); p.ev('(window.__menu=null,1)')
                assert press(w / 2, h / 2) == p.ev(node + '.firstChild.src') and p.ev(box) == moved
                for _ in range(4): far = pull(-300, -300)
                assert far[2] == w and (phone or far[3] == h), far
                for _ in range(8): back = pull(300, 300)
                assert back[0] == 0 and (phone or back[1] == 0), back
                if phone: p.do(cmd='tap', x=195, y=422)
                else: [p.do(cmd='mouse', type=t, x=w / 2, y=h / 2) for t in ('mousePressed', 'mouseReleased')]
                p.wait("!document.getElementById('dw-viewer')", 3)
                return {'fitted': fitted, 'moved': moved, 'far': far, 'back': back}

            def again():
                node, _, _ = to(0)
                size = (900, 600) if phone else (700, 700)
                (pics / 'bike.png').write_bytes(png(*size, (220, 70, 40)))
                sizes['bike.png'] = (*size, None)
                p.wait(node + ".firstChild.naturalWidth===%d" % size[0], 12)
                load(); to(0)
                assert p.ev(node + '.firstChild.naturalWidth') == size[0]
                p.shot(f'{layout}-again')
                return {}

            def side():
                # The server's answer as `deckScreen` carries it, with the ids the conversation gave out.
                node, _, _ = to(0)
                path, i = str(pics / 'bike.png'), p.ev(node + '._id')
                p.ev("""(function(){var real=window.fetch;window.__side=null;window.fetch=function(u,o){var r=real.apply(this,arguments);if(!window.__side||!o||!/"deckScreen"/.test(o.body||''))return r;
                  return r.then(function(x){return x.json().then(function(j){j.side_question=window.__side;return new Response(JSON.stringify(j),{status:x.status,headers:{'Content-Type':'application/json'}})})})};return 1})()""")
                seen = []
                for markdown in (True, False):
                    asked = {'id': 'q%d' % markdown, 'question': 'which one', 'state': 'answered', 'answer': 'This one: ' + path, 'markdown': markdown, 'partial': False, 'streaming': False, 'panel_open': False, 'followed': False}
                    if markdown: asked['named'] = [{'path': path, 'id': i, 'w': sizes['bike.png'][0], 'h': sizes['bike.png'][1]}]
                    p.ev('(window.__side=%s,1)' % json.dumps(asked))
                    p.wait("(function(){var c=document.querySelector('#deck .dw-side-card .sa');return c&&c.classList.contains('md')===%s&&c.textContent.indexOf(%s)>=0})()" % (json.dumps(markdown), json.dumps(path)), 12)
                    if markdown: p.wait("document.querySelector('#deck .dw-side-card .dw-fimg img').naturalWidth===%d" % sizes['bike.png'][0], 10)
                    seen.append(p.ev("document.querySelectorAll('#deck .dw-side-card img').length"))
                    p.shot(f'{layout}-side-{markdown}')
                assert seen == [1, 0], seen
                return {'images': seen}

            def draft():
                load()
                if phone: p.tap_at('#deck .dp-back', pause=.6); p.tap_at('#deck .dp-fab', pause=.8)
                else: p.ev("(document.querySelector('#deck .dw-band .dw-ibtn:nth-child(1)').click(),1)")
                p.wait('window._wbDeck.state().draft', 8)
                p.ev("""(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();var b=atob(%s),u=new Uint8Array(b.length);for(var k=0;k<b.length;k++)u[k]=b.charCodeAt(k);
                  var dt=new DataTransfer();dt.items.add(new File([u],'image.png',{type:'image/png'}));t.dispatchEvent(new ClipboardEvent('paste',{clipboardData:dt,bubbles:true,cancelable:true}));return 1})()"""
                     % json.dumps(base64.b64encode(png(64, 48, (30, 90, 200))).decode()))
                p.wait("document.querySelector('#deck .dw-chip.img')&&!document.querySelector('#deck .dw-chip.img').style.opacity", 10)
                # Every state of the first prompt's row, a frame at a time: [draft, its image shows].
                p.ev("""(function(){window.__rows=[];(function look(){var r=document.querySelectorAll('#deck .dw-col .dw-user'),n=r[r.length-1],s=window._wbDeck.state();
                  if(n&&(s.draft||s.pane!==%s)){var i=n.querySelector('.dw-istrip img');window.__rows.push([!!s.draft,!!(i&&i.naturalWidth===64&&i.offsetWidth>1),(s.turns||[]).length])}requestAnimationFrame(look)})();return 1})()""" % json.dumps(pane))
                p.type('What is this?')
                if phone: p.tap_at('#deck .dw-send', pause=.2)
                else: p.enter(.2)
                p.wait("!window._wbDeck.state().draft&&window._wbDeck.state().turns&&window._wbDeck.state().turns.length>=2", 30); time.sleep(1)
                rows = p.ev('window.__rows')
                states = [r[:2] for k, r in enumerate(rows) if not k or r[:2] != rows[k - 1][:2]]
                p.shot(f'{layout}-draft')
                # Once the browser has decoded it, it stays: over the draft, over its tab, and once logged.
                assert states == [[True, False], [True, True], [False, True]] or states == [[True, True], [False, True]], states
                missing = sum(not r[1] for r in rows)
                assert missing <= 60, missing
                return {'frames': len(rows), 'without': missing, 'states': states[:12]}

            for name, fn in (('steady', steady), ('show', show), ('copy', copy), ('viewer', viewer), ('drag', drag), ('again', again), ('side', side), ('draft', draft)): check(f'{layout}-{name}', fn)
            (pics / 'bike.png').write_bytes(png(1680, 944, (52, 120, 200))); sizes['bike.png'] = (1680, 944, None)
    finally:
        (out / 'report.json').write_text(json.dumps(results, ensure_ascii=False, indent=2))
        p.down()
    print(out)
    return 1 if failed or not results else 0


if __name__ == '__main__':
    sys.exit(main())
