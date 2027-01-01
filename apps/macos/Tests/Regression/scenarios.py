"""Full regression scenarios: UI, appearance and interaction, for refactors.

Each scenario runs in a fresh FugueDebug instance (isolated preferences, its own state folder,
fixture shell, 1280x800 window, light appearance, no animation, steady cursor, session
"regression"), on local terminals, or on a scratch fugue-server of its own (`server=True`).
A scenario drives the app through the debug channel, asserts on `state`, and takes named
screenshots that are compared with apps/macos/Tests/Regression/baselines. See the
`fugue-full-regression` skill for how to run, read and extend this suite.

Rules for new scenarios:
- Start from the prepared instance; never depend on another scenario's leftovers.
- Assert on state first (it explains failures); a screenshot is the appearance check.
- Keep content deterministic: no clocks, random names, network, or the user's files.
"""

import json
import time

KEY = {'return': 36, 'escape': 53, 'tab': 48, 'down': 125, 'up': 126, 'p': 35, 'd': 2, 't': 17,
       'w': 13, 'comma': 43, 'slash': 44, 'period': 47, 'k': 40, 'g': 5, 'f': 3}

SCENARIOS = []


def scenario(name, area, server=False):
    """server: the instance runs its terminals and settings on a scratch fugue-server of its own
    (private state folder, stopped after the scenario) instead of local terminals. Only what needs
    a server uses one: the Settings pages the server keeps."""
    def register(function):
        SCENARIOS.append({'name': name, 'area': area, 'run': function, 'doc': (function.__doc__ or '').strip(),
                          'server': server})
        return function
    return register


# Kitty graphics: a still image (2x2 RGB scaled to 8x4 cells) placed at the cursor, then a
# teal strip under text (z<0). Raw RGB payloads keep it deterministic and decoder-free.
INLINE_IMAGES_COMMAND = (
    "printf '\\033_Ga=T,f=24,s=2,v=2,c=8,r=4,i=1,q=2;/wAAAP8AAAD///8A\\033\\\\\\n'; "
    "printf '\\033_Ga=T,f=24,s=1,v=1,c=16,r=1,i=2,z=-1,C=1,q=2;AICA\\033\\\\text over image\\n'\n"
)


# Appearance: window chrome, tab styles, pane styles, themes

@scenario('window-controls', 'interaction')
def window_controls(d):
    """Keep the three standard controls together at the top left across tab and pane layouts."""
    def at_origin(w, center):
        buttons = w.get('windowControls', [])
        if len(buttons) != 3 or not all(button['enabled'] for button in buttons):
            return False
        frames = [button['rect'] for button in buttons]
        xs = [r['x'] + r['width'] / 2 for r in frames]
        ys = [r['y'] + r['height'] / 2 for r in frames]
        return (abs(xs[0] - center) <= 1 and all(abs(y - center) <= 1 for y in ys)
                and all(abs((b - a) - 23) <= 1 for a, b in zip(xs, xs[1:])))

    # The Windows F10 fixture opens Help at the end of the category strip
    # and steps left again to Window. Both retain these first two actions.
    d.expect(lambda w: w.get('windowMenuActions', [])[:2] == ['performMiniaturize:', 'performZoom:'],
             'Minimize and Zoom begin the Window menu')
    d.expect(lambda w: w.get('windowMenuActions', [])[2:5] == [
        'diagnostics:', 'openFugueDeck:', 'openServerSettings:'],
        'Fugue Agents is between Diagnostics and Server Settings')
    d.expect(lambda w: 'arrangeInFront:' in w.get('windowMenuActions', []),
             'Bring All to Front is available from the Window menu')
    d.expect(lambda w: w.get('windowTitle', '').endswith(' - ' + w['workspaceName']),
             'Window title includes the active session')
    d.expect(lambda w: at_origin(w, 23), 'close, minimize and zoom above the first pane')
    # The Windows region tests measure these centers against the alpha
    # contours of main-light and settings-interface at both 1x and 2x.
    d.expect(lambda w: all(b['rect']['x'] > 0 and b['rect']['y'] > 0
                           for b in w['windowControls']),
             'all three controls remain inset from the curved title bar')
    # Rollover must leave the native controls enabled and the window in place.
    for x in (23, 46, 69):
        d.op('hover', x=x, y=23)
        d.expect(lambda w: at_origin(w, 23), f'window controls stay anchored on hover at {x}')
        if x == 23:
            d.shot('lights-hover')
    d.op('hover', value='exit', x=120, y=23)
    d.expect(lambda w: at_origin(w, 23), 'leaving the controls preserves the window frame')
    # A release over another light without a matching press must be inert.
    # Drive the native window since the controls live outside its content view.
    for button in d.window()['windowControls']:
        rect = button['rect']
        x, y = rect['x'] + rect['width'] / 2, rect['y'] + rect['height'] / 2
        d.op('pointer', event='move', x=x, y=y)
        d.op('pointer', event='up', x=x, y=y)
        d.expect(lambda w: at_origin(w, 23), f'unpaired release at {x} leaves controls in place')
    # Changing buttons mid-gesture must not arm the destination. The Windows
    # fixtures additionally cover native capture loss, Escape on the utility
    # close buttons and secondary releases while the primary is held.
    original_frame = d.window()['screenFrame']
    d.op('pointer', event='down', x=23, y=23)
    d.op('pointer', event='drag', x=46, y=23)
    d.op('pointer', event='up', x=46, y=23)
    d.expect(lambda w: at_origin(w, 23) and w['screenFrame'] == original_frame,
             'moving from close to minimize before release leaves the window unchanged')
    # A direct layout click and a press dragged down from green can also
    # lose native capture. The Windows fixture queues WM_CANCELMODE immediately
    # before release for both routes. Cover the ordinary cross-button path here.
    d.op('pointer', event='down', x=46, y=23)
    d.op('pointer', event='drag', x=69, y=23)
    d.op('pointer', event='up', x=69, y=23)
    d.expect(lambda w: at_origin(w, 23) and w['screenFrame'] == original_frame,
             'releasing a minimize press over green does not zoom or minimize')
    # Losing the original target must not keep the controls tracking after
    # release. Windows also covers WM_CANCELMODE without a release on the
    # sliding fullscreen title bar and arrow navigation in the native menu.
    d.op('pointer', event='down', x=46, y=23)
    d.op('pointer', event='drag', x=300, y=125)
    d.op('pointer', event='up', x=300, y=125)
    d.op('hover', x=23, y=23)
    d.expect(lambda w: at_origin(w, 23) and w['screenFrame'] == original_frame,
             'an outside release restores group rollover without minimizing')
    # A release in the titlebar below green must cancel the zoom gesture.
    d.op('pointer', event='down', x=69, y=23)
    # Cross the drag threshold in stages. Neither the intermediate
    # caption hits nor the final release should start moving the window.
    d.op('pointer', event='drag', x=69, y=32)
    d.op('pointer', event='drag', x=80, y=38)
    d.op('pointer', event='up', x=69, y=42)
    d.expect(lambda w: at_origin(w, 23) and w['screenFrame'] == original_frame,
             'releasing outside green keeps the original window frame')
    # A drag from minimize can leave the whole group and
    # return over green. The final release belongs to the original press.
    d.op('pointer', event='down', x=46, y=23)
    d.op('pointer', event='drag', x=280, y=125)
    d.op('pointer', event='drag', x=69, y=23)
    d.op('pointer', event='up', x=69, y=23)
    d.expect(lambda w: at_origin(w, 23) and w['screenFrame'] == original_frame,
             'returning over green after leaving the group does not zoom')
    # The Windows fullscreen overlay also checks a return while the bar
    # is sliding away, with and without a mouse move before the press.
    # Crossing from green to close must leave both actions uncommitted.
    d.op('pointer', event='down', x=69, y=23)
    d.op('pointer', event='drag', x=23, y=23)
    d.op('pointer', event='up', x=23, y=23)
    d.expect(lambda w: at_origin(w, 23) and w['screenFrame'] == original_frame,
             'a green press released on close keeps the window open at the same size')
    # Reenter directly on the same light after a window exit.
    d.op('hover', value='exit', x=69, y=23)
    d.op('hover', x=69, y=23)
    d.op('pointer', event='up', x=69, y=23)
    d.expect(lambda w: at_origin(w, 23) and w['screenFrame'] == original_frame,
             'returning to green without a press leaves the frame intact')
    d.op('hover', value='exit', x=120, y=23)
    # Windows also exercises the pending and already open layout menu.
    original_tab = d.window()['selectedTab']
    d.op('newTab')
    second_tab = d.expect(lambda w: w['selectedTab'] != original_tab, 'second tab for window controls')['selectedTab']
    d.op('pointer', event='move', x=69, y=23)
    d.op('key', keyCode=48, text='\t', modifiers=['control'])
    d.expect(lambda w: w['selectedTab'] == original_tab and w['screenFrame'] == original_frame,
             'Control-Tab on green switches tabs without moving the window')
    d.op('key', keyCode=48, text='\t', modifiers=['control', 'shift'])
    d.expect(lambda w: w['selectedTab'] == second_tab and w['screenFrame'] == original_frame,
             'Control-Shift-Tab returns to the second tab')
    d.op('hover', value='exit', x=120, y=23)
    # A cancelled green-button hover must also leave Return with the
    # focused terminal instead of committing a window layout.
    d.type("printf 'green-%s\\n' 'cancelled'")
    d.key('return')
    d.expect(lambda w: w['selectedTab'] == second_tab and w['screenFrame'] == original_frame
             and any(p['focused'] and 'green-cancelled' in p['viewport'] for p in w['panes']),
             'Return after leaving green goes to the terminal without changing the window')
    for side in ('left', 'right'):
        d.op('tabStyle', value=side)
        d.expect(lambda w: at_origin(w, 25), f'controls stay on the left with the {side} sidebar')
    # Move the button out from under a stationary cursor by switching
    # density. Windows also checks that the previous dwell cannot open a menu.
    d.op('pointer', event='move', x=75, y=25)
    d.op('paneStyle', value='compact')
    d.expect(lambda w: at_origin(w, 19), 'compact sidebar controls')
    d.op('pointer', event='up', x=75, y=25)
    d.expect(lambda w: at_origin(w, 19) and w['screenFrame'] == original_frame,
             'release at the old green position after layout change is inert')
    d.op('tabStyle', value='above')
    d.expect(lambda w: at_origin(w, 19), 'compact tab bar controls')
    for width, height in ((820, 500), (1280, 800)):
        d.op('resize', width=width, height=height)
        d.expect(lambda w: at_origin(w, 19), f'controls stay anchored after resize to {width} × {height}')


@scenario('main-light', 'appearance')
def main_light(d):
    """Main window in light appearance, tabs above, one pane."""
    d.expect(lambda w: w['tabStyle'] == 'above' and len(w['panes']) == 1, 'one pane, tabs above')
    d.shot('main-light')


@scenario('main-dark', 'appearance')
def main_dark(d):
    """Main window in dark appearance."""
    d.op('appearance', value='dark')
    d.expect(lambda w: w['dark'] is True, 'dark appearance')
    d.shot('main-dark')


@scenario('tabs-left-sidebar', 'appearance')
def tabs_left(d):
    """Tabs on the left side: sidebar with the session and its tab."""
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarVisible'], 'left sidebar shown')
    d.shot('tabs-left')
    d.op('appearance', value='dark')
    d.shot('tabs-left-dark')
    # The Windows View > Customize View > Tab Style fixture uses the
    # pointer to select Left Side, then the keyboard to return to Above.
    tab = d.window()['selectedTab']
    d.op('tabStyle', value='above')
    d.expect(lambda w: w['tabStyle'] == 'above' and w['selectedTab'] == tab
             and w['dark'], 'restoring tabs above keeps the focused tab and color scheme')


@scenario('divider', 'interaction')
def divider(d):
    """Keep the grab offset and apply a final delta even without another drag event."""
    d.op('animation', value='off')
    d.op('resize', width=1280, height=800)
    d.op('tabStyle', value='above')
    for axis, delta, release in [('columns', 100, 136), ('rows', -80, -100)]:
        columns = axis == 'columns'
        if not columns:
            d.op('newTab')
            d.op('appearance', value='dark')
            d.op('paneStyle', value='compact')
        d.op('split', axis=axis)
        prefix = 'divider-' if columns else 'divider-row-'

        def handle(w):
            return next((c['rect'] for c in w['controls'] if c.get('kind') == 'DividerView'
                         and c.get('axis') == axis and not c['hidden']), None)

        def center(rect):
            return (rect['x'] + rect['width'] / 2, rect['y'] + rect['height'] / 2)

        rect = handle(d.expect(lambda w: handle(w), 'split divider visible'))
        assert abs(rect['width' if columns else 'height'] - 8) < 1
        x, y = center(rect)
        initial = x if columns else y
        grab = 3 if columns else -2

        def send(event, offset):
            d.op('pointer', event=event, x=x + (offset if columns else 0),
                 y=y + (0 if columns else offset))

        def at(offset):
            d.expect(lambda w: handle(w) and abs(center(handle(w))[0 if columns else 1]
                     - initial - offset) < 1, f'{axis} divider moved by {offset}')

        send('move', -80)
        d.shot(prefix + 'idle')
        if columns:
            for state, dark, glass, tint in [
                ('light', False, False, False), ('dark', True, False, False),
                ('glass', True, True, False), ('restored', False, False, True),
            ]:
                d.op('appearance', value='dark' if dark else 'light')
                appearance = dict(format='fugue-interface-appearance-v1',
                                  style='glass' if glass else 'classic',
                                  tintWithTheme=tint, paneGlass=glass)
                d.op('interface', interface=appearance)
                d.expect(lambda w: w['interfaceAppearance'] == appearance,
                         'split window uses ' + state + ' chrome')
                at(0)
                d.wait(0.35)
                d.shot('divider-system-' + state)
        send('move', 0)
        d.shot(prefix + 'hover')
        d.op('hover', value='exit', x=x, y=y)
        at(0)
        send('move', 0)
        at(0)
        send('down', grab)
        try:
            send('drag', grab + delta)
            at(delta)
            d.shot(prefix + 'drag')
            if columns:
                send('drag', 1279 - x)
                w = d.expect(lambda w: center(handle(w))[0] > x + delta, 'right pane at minimum')
                limit = center(handle(w))[0]
                d.shot(prefix + 'limit')
                send('drag', 1180 - x)
                at(limit - x)
                send('drag', grab + 102)
                at(102)
        finally:
            send('up', grab + release)
        at(release)
        d.shot(prefix + 'release')
        if columns:
            for _ in range(2):
                send('click', grab + release)
            at(release)
            d.shot(prefix + 'double')
            d.op('balance')
            at(0)
            d.shot(prefix + 'balanced')
        else:
            for tinted in (True, False):
                d.op('interface', interface=dict(format='fugue-interface-appearance-v1', style='glass',
                                                 tintWithTheme=tinted, paneGlass=False))
                at(release)
                send('move', release)
                send('move', release + 90)
                at(release)


@scenario('animated-tab-input', 'interaction')
def animated_tab_input(d):
    """Opening or removing a tab hands off input immediately in all three layouts."""
    for side, motion, n in [('above', 'natural', 37), ('above', 'snappy', 41),
                            ('left', 'natural', 43), ('right', 'snappy', 47), ('above', 'off', 53)]:
        d.op('tabStyle', value=side)
        d.op('animation', value=motion)
        before = d.window()
        d.op('newTab')
        d.op('text', text=f'echo ready-$(({n}*5))\n')
        d.expect(lambda w: len(w['tabs']) == len(before['tabs']) + 1
                 and w['selectedTab'] != before['selectedTab']
                 and any(p['focused'] and f'ready-{n*5}' in json.dumps(p) for p in w['panes']),
                 'the newly selected tab receives input and paints the result')
        # A fading label is paint-only. Input goes to the surviving terminal
        # even before the old slot has finished closing.
        d.op('closePane')
        d.op('text', text=f'echo survivor-$(({n}*13))\n')
        d.expect(lambda w: w['selectedTab'] == before['selectedTab']
                 and len(w['tabs']) == len(before['tabs'])
                 and any(p['focused'] and f'survivor-{n*13}' in json.dumps(p) for p in w['panes']),
                 'the surviving terminal receives the first input after closing a tab')


@scenario('sidebar-terminal-input', 'interaction')
def sidebar_terminal_input(d):
    """Terminal input and output survive animated sidebar changes on both edges."""
    def terminal(w):
        return next((p for p in w['panes'] if p['focused']), {})

    for side, motion, number in [('left', 'snappy', 17), ('right', 'natural', 19)]:
        d.op('animation', value=motion)
        d.op('tabStyle', value=side)
        w = d.expect(lambda w: w['tabStyle'] == side and w['sidebarVisible']
                     and terminal(w).get('grid', [0])[0] > 0, 'focused terminal with visible sidebar')
        cols = terminal(w)['grid'][0]
        d.op('sidebar', value='hidden')
        d.op('text', text=f'echo closing-$(({number}*7))\n')
        d.expect(lambda w: not w['sidebarVisible'] and terminal(w).get('grid', [0])[0] > cols
                 and f'closing-{number*7}' in json.dumps(terminal(w)), 'shell redraw after hide')
        d.op('sidebar', value='shown')
        d.op('text', text=f'echo opening-$(({number}*9))\n')
        d.expect(lambda w: w['sidebarVisible'] and terminal(w).get('grid', [0])[0] == cols
                 and f'opening-{number*9}' in json.dumps(terminal(w)), 'shell redraw after show')


@scenario('terminal-wide-grid', 'interaction')
def terminal_wide_grid(d):
    """Use the entire available width with a narrow character advance."""
    d.op('tabStyle', value='above')
    d.op('resize', width=1280, height=800)
    d.wait(0.45)
    window = d.window()
    original = {k: v for k, v in window['typography'].items() if k != 'boldItalic'}
    def grid(w):
        return next(p for p in w['panes'] if p['focused'])['grid']
    try:
        compact = dict(original, characterSpacing=-45, characterSpacingUnit='percent')
        d.op('typography', typography=compact, fontSize=8)
        d.expect(lambda w: grid(w)[0] > 400, 'compact terminal spans over 400 columns')
    finally:
        d.op('typography', typography=original, fontSize=window['fontSize'])
    d.expect(lambda w: grid(w) == grid(window), 'restore original terminal geometry')


@scenario('sidebar-resize', 'interaction')
def sidebar_resize(d):
    """Resize from either edge, including a release beyond the last drag event."""
    d.op('animation', value='off')
    d.op('resize', width=1280, height=800)

    def handle(window):
        return next((item for item in window['controls'] if item.get('kind') == 'SidebarResizeView'
                     and not item['hidden']), None)

    for side in ('left', 'right'):
        compact = side == 'right'
        if compact:
            d.op('paneStyle', value='compact')
            d.op('appearance', value='dark')
        d.op('tabStyle', value=side)
        w = d.expect(lambda w: w['tabStyle'] == side and handle(w), 'sidebar divider available')
        rect = handle(w)['rect']
        assert abs(rect['width'] - 6) < 1
        x = rect['x'] + rect['width'] / 2
        y = rect['y'] + rect['height'] / 2
        prefix = 'sidebar-resize-right-' if compact else 'sidebar-resize-'
        d.op('pointer', event='down', x=x, y=y)
        try:
            d.expect(lambda w: handle(w)['dragging'], 'divider captured')
            for raw, width, step in [(112, 167, 'minimum'), (908, 480, 'maximum'), (304, 304, '')]:
                d.op('pointer', event='drag', x=1280 - raw if compact else raw, y=y)
                d.expect(lambda w: w['sidebarWidth'] == width and handle(w)['dragging'], str(width))
                if step:
                    d.shot(prefix + step)
        finally:
            d.op('pointer', event='up', x=940 if compact else 340, y=y)
        w = d.expect(lambda w: w['sidebarWidth'] == 340 and not handle(w)['dragging'], 'release width')
        d.shot(prefix + 'release')
        if not compact:
            d.op('pointer', event='down', x=337, y=y)
            try:
                d.op('pointer', event='drag', x=273, y=y)
                d.expect(lambda w: w['sidebarWidth'] == 273 and handle(w)['dragging'], 'move before Escape')
                d.key('escape')
                d.expect(lambda w: not handle(w)['dragging'], 'Escape ends resize')
            finally:
                d.op('pointer', event='up', x=410, y=y)
            d.expect(lambda w: w['sidebarWidth'] == 273, 'late release ignored')
            d.shot('sidebar-resize-escape')


@scenario('sidebar-resize-protected', 'interaction')
def sidebar_resize_protected(d):
    """A background split reserves room for both panes without switching tabs."""
    d.op('animation', value='off')
    d.op('tabStyle', value='left')
    first = d.window()['selectedTab']
    d.op('newTab')
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs'][-1]['panes']) == 2, 'second tab split into columns')
    d.op('selectTab', tab=first)
    d.op('resize', width=800, height=800)
    w = d.expect(lambda w: w['selectedTab'] == first and abs(w['maximumSidebarWidth'] - 264) < 1,
                 'two 260 pt panes, 8 pt gutter and 8 pt outer inset')
    rect = next(c['rect'] for c in w['controls'] if c.get('kind') == 'SidebarResizeView' and not c['hidden'])
    y = rect['y'] + rect['height'] / 2
    d.op('pointer', event='down', x=rect['x'] + rect['width'] / 2, y=y)
    try:
        d.op('pointer', event='drag', x=520, y=y)
        d.expect(lambda w: w['sidebarWidth'] == 264, 'background split constrains resize')
    finally:
        d.op('pointer', event='up', x=520, y=y)
    d.expect(lambda w: w['selectedTab'] == first and w['sidebarWidth'] == 264,
             'original tab still active')
    d.shot('sidebar-resize-protected')
    d.op('resize', width=800, height=440)
    d.expect(lambda w: w['selectedTab'] == first and abs(w['maximumSidebarWidth'] - 264) < 1,
             'minimum height retains the space reserved by the other tab')
    d.shot('window-limit-background')


@scenario('sidebar-empty-hosts', 'interaction')
def sidebar_empty_hosts(d):
    """Hiding all hosts and losing a selected host leave the terminal intact."""
    d.op('tabStyle', value='left')
    before = d.expect(lambda w: w['sidebarIncludesLocalHost'] and w['panes'], 'local host visible')
    try:
        for state, name in [('none', 'offline-none'), ('missing', 'offline-empty')]:
            d.op('toggle', value='sidebarHosts:' + state)
            window = d.expect(lambda w: not w['sidebarIncludesLocalHost']
                              and w['sidebarHostSelectionEmpty'] == (state == 'none'), state)
            assert [p['id'] for p in window['panes']] == [p['id'] for p in before['panes']]
            d.shot(name)
    finally:
        d.op('toggle', value='sidebarHosts:all')
    d.expect(lambda w: w['sidebarIncludesLocalHost'], 'local host restored')
    # The sidebar can hide the active host while its terminal owns Find.
    # The Windows loopback case also covers reconnect and host edit sheets.
    d.op('find')
    d.type('local-测')
    d.op('find')
    def editor_intact(w):
        return w['activeInput']['kind'] == 'find' and any(
            p['focused'] and p['searchQuery'] == 'local-测'
            and p.get('searchSelection') == {'location': 0, 'length': 7}
            for p in w['panes'])
    d.expect(editor_intact, 'active terminal owns its Find selection')
    try:
        d.op('toggle', value='sidebarHosts:none')
        d.expect(lambda w: not w['sidebarIncludesLocalHost'] and editor_intact(w),
                 'filtering out the current host preserves Find')
    finally:
        d.op('toggle', value='sidebarHosts:all')
    d.expect(lambda w: w['sidebarIncludesLocalHost'] and editor_intact(w),
             'showing the host again preserves Find')


@scenario('sidebar-filter', 'interaction')
def sidebar_filter(d):
    """Hover keeps the filter centred, typing hides Add Host and Escape cancels in two steps."""
    d.op('tabStyle', value='left')
    d.op('hover', value='exit', x=0, y=0)
    def frames(w):
        return w['sidebarChromeFrames']
    def center(r):
        return r['x'] + r['width'] / 2, r['y'] + r['height'] / 2
    before = frames(d.expect(lambda w: {'filterButton', 'newSessionButton', 'addRemoteHostButton'} <= frames(w).keys(),
                             'footer controls mounted'))
    x, y = center(before['filterButton'])
    for key in ('filterButton', 'newSessionButton', 'addRemoteHostButton'):
        assert abs(before[key]['width'] - 30) < 1 and abs(before[key]['height'] - 30) < 1
        assert abs(center(before[key])[1] - y) < 1
    assert abs(center(before['addRemoteHostButton'])[0] - center(before['newSessionButton'])[0] - 36) < 1
    d.op('hover', x=x, y=y)
    shown = frames(d.expect(lambda w: 'filterCapsule' in frames(w), 'filter preview on hover'))
    assert abs(shown['filterCapsule']['x'] - 10) < 1
    assert abs(shown['filterButton']['width'] - 22) < 1
    assert abs(shown['filterButton']['height'] - 22) < 1
    assert abs(center(shown['filterButton'])[1] - y) < 1
    assert abs(center(shown['filterButton'])[0] - x) < 1
    assert abs(center(shown['newSessionButton'])[0] - center(before['newSessionButton'])[0]) < 1
    d.shot('footer-hover')
    tips = {tip['title']: tip for tip in d.window()['footerTips']}
    assert tips['New Session']['above'] and tips['New Session']['shortcut']
    assert tips['Add Remote Host']['above'] and not tips['Add Remote Host']['shortcut']
    for tip in tips.values():
        assert tip['freeCenter'] == 1254 and tip['freeBottom'] == 45, tip
        assert tip['flushRight'] == min(1276, 1254 + tip['width'] / 2), tip
    d.op('hover', value='exit', x=0, y=0)
    d.expect(lambda w: not w['sidebarFilterExpanded'] and not w['shortcutTip'],
             'exiting the filter closes the preview and its tip')
    d.shot('footer-left-window')
    # A fresh hover should expand the same capsule without taking keyboard focus.
    d.op('hover', x=x, y=y)
    reopened = frames(d.expect(lambda w: 'filterCapsule' in frames(w), 'reopen the filter preview'))
    assert abs(reopened['filterCapsule']['width'] - shown['filterCapsule']['width']) < 1
    assert abs(center(reopened['filterButton'])[0] - x) < 1
    d.op('hover', value='exit', x=0, y=0)
    d.expect(lambda w: 'filterCapsule' not in frames(w), 'dismiss second hover preview')
    d.palette('Focus Tab Filter')
    d.expect(lambda w: w['sidebarFilterExpanded'], 'focus sidebar filter')
    d.type('regression')
    d.expect(lambda w: w['sidebarFilterQuery'] == 'regression' and len(w['sidebarDisplayedTabs']) == 1
             and 'addRemoteHostButton' not in frames(w), 'active text filter hides Add Host')
    d.shot('footer-filtered')
    # The session name matches every tab. Filtered rows are still ordinary
    # buttons and cannot be lifted into a second window.
    filtered = d.window()
    strip = next(c for c in filtered['controls']
                 if c.get('kind') == 'NativeTabStripView' and not c.get('hidden'))
    row = next(t['rect'] for t in strip['tabs'] if t['id'] == filtered['selectedTab'])
    rx, ry = center(row)
    d.op('pointer', event='down', x=rx, y=ry)
    d.op('pointer', event='drag', x=rx + 260, y=ry)
    d.expect(lambda w: w['tabDrag']['phase'] == 'idle'
             and w['screenFrame'] == filtered['screenFrame'], 'filtered tab cannot detach')
    d.op('pointer', event='up', x=rx + 260, y=ry)
    d.expect(lambda w: w['selectedTab'] == filtered['selectedTab']
             and w['sidebarFilterQuery'] == 'regression', 'outside release leaves filter intact')
    d.key('escape')
    d.expect(lambda w: not w['sidebarFilterQuery'] and w['sidebarFilterExpanded'], 'clear without closing')
    d.key('escape')
    d.expect(lambda w: not w['sidebarFilterExpanded'] and w['activeInput']['kind'] == 'terminal',
             'return to terminal')

    # Find belongs to the pane while the sidebar owns the keyboard.
    d.op('find')
    d.type('keep-find')
    d.expect(lambda w: w['activeInput']['kind'] == 'find'
             and any(p['focused'] and p['searchQuery'] == 'keep-find' for p in w['panes']),
             'the focused pane owns a Find query')
    d.op('hover', x=x, y=y)
    capsule = frames(d.expect(lambda w: 'filterCapsule' in frames(w), 'preview while Find is active'))['filterCapsule']
    d.op('pointer', event='click', x=capsule['x'] + 48, y=y)
    d.expect(lambda w: w['activeInput']['kind'] == 'sidebarFilter', 'click transfers focus to the filter')
    d.type('regression')
    d.op('hover', value='exit', x=0, y=0)
    d.expect(lambda w: w['sidebarFilterQuery'] == 'regression'
             and any(p['focused'] and p['searchQuery'] == 'keep-find' for p in w['panes']),
             'sidebar input leaves the pane query untouched')
    d.key('escape')
    d.key('escape')
    d.expect(lambda w: w['activeInput']['kind'] == 'find' and not w['sidebarFilterExpanded']
             and any(p['focused'] and p['searchQuery'] == 'keep-find' for p in w['panes']),
             'closing the filter restores Find on the focused pane')
    d.palette('Focus Tab Filter')
    d.expect(lambda w: w['activeInput']['kind'] == 'sidebarFilter', 'reopen the filter over Find')
    d.op('sidebar', value='hidden')
    d.expect(lambda w: not w['sidebarVisible'] and w['activeInput']['kind'] == 'find'
             and any(p['focused'] and p['searchQuery'] == 'keep-find' for p in w['panes']),
             'hiding the sidebar gives the keyboard back to the open Find editor')
    d.key('escape')


@scenario('sidebar-filter-hidden-targets', 'interaction')
def sidebar_filter_hidden_targets(d):
    """The sidebar host picker controls display, not the filter's keyboard order."""
    d.op('tabStyle', value='left')
    first = d.window()['selectedTab']
    d.op('newTab')
    second = d.expect(lambda w: w['selectedTab'] != first, 'second filter target')['selectedTab']
    try:
        d.op('toggle', value='sidebarHosts:none')
        d.expect(lambda w: not w['sidebarIncludesLocalHost'], 'host list hidden')
        d.palette('Focus Tab Filter')
        d.expect(lambda w: w['activeInput']['kind'] == 'sidebarFilter', 'keyboard in filter')
        d.key('down')
        d.expect(lambda w: w['selectedTab'] == first and w['activeInput']['kind'] == 'sidebarFilter'
                 and not w['sidebarIncludesLocalHost'], 'Down wraps without revealing hidden host')
        d.key('up')
        d.expect(lambda w: w['selectedTab'] == second and w['activeInput']['kind'] == 'sidebarFilter',
                 'Up restores the second tab')
        d.key('return')
        d.expect(lambda w: w['selectedTab'] == second and w['activeInput']['kind'] == 'terminal'
                 and not w['sidebarIncludesLocalHost'], 'submit keeps current tab and returns focus')
    finally:
        d.op('toggle', value='sidebarHosts:all')


@scenario('tabs-right-sidebar', 'appearance')
def tabs_right(d):
    """Tabs on the right side."""
    d.op('tabStyle', value='right')
    d.expect(lambda w: w['tabStyle'] == 'right', 'right sidebar')
    assert d.window()['geometry']['headerContentOffset'] == -1
    d.shot('tabs-right')
    d.open_palette()
    d.expect(lambda w: w['palette']['visible'] and w['sidebarVisible'],
             'palette opens without changing the right sidebar')
    d.shot('toolbar-right-palette')
    d.close_palette()
    d.op('sidebar', value='hidden')
    d.expect(lambda w: not w['sidebarVisible'] and w['tabStyle'] == 'right',
             'hiding keeps the toggle on the right edge')
    d.shot('toolbar-right-hidden')
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left' and not w['sidebarVisible'],
             'moving a hidden sidebar to the other edge keeps it hidden')
    d.op('tabStyle', value='above')
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarVisible'],
             'switching through the top strip restores the sidebar')


@scenario('sidebar-frame', 'interaction')
def sidebar_frame(d):
    """Hiding either sidebar shrinks the window without widening the terminal."""
    d.op('animation', value='off')
    d.op('tabStyle', value='left')
    d.op('sidebar', value='shown')
    d.palette('Disable Preserve Width When Resizing Sidebar')
    try:
        for side in ('left', 'right'):
            d.op('tabStyle', value=side)
            before = d.expect(lambda w: w['tabStyle'] == side and w['sidebarVisible'],
                              side + ' sidebar visible')
            selected = before['selectedTab']
            width = before['canvas']['width']
            d.palette('Hide Sidebar')
            # Hiding the sidebar can restore a small outer inset on its side.
            d.expect(lambda w: not w['sidebarVisible'] and w['selectedTab'] == selected
                     and abs(w['canvas']['width'] - width) <= 16, side + ' terminal width preserved')
            d.shot('sidebar-resize-frame-' + side)
            d.palette('Show Sidebar')
            d.expect(lambda w: w['sidebarVisible'] and w['selectedTab'] == selected
                     and abs(w['canvas']['width'] - width) < 1, side + ' window restored')
    finally:
        d.palette('Enable Preserve Width When Resizing Sidebar')


@scenario('sidebar-hidden', 'appearance')
def sidebar_hidden(d):
    """Side tab style with the sidebar hidden."""
    d.op('tabStyle', value='left')
    selected = d.window()['selectedTab']
    d.op('sidebar', value='hidden')
    d.expect(lambda w: not w['sidebarVisible'] and w['selectedTab'] == selected,
             'hiding the sidebar keeps the same conversation')
    d.shot('sidebar-hidden')


@scenario('pane-style-compact', 'appearance')
def pane_compact(d):
    """Compact pane style with two panes."""
    d.op('split', axis='columns')
    d.op('paneStyle', value='compact')
    d.expect(lambda w: w['paneStyle'] == 'compact' and len(w['panes']) == 2, 'compact, two panes')
    geometry = d.window()['geometry']
    assert geometry['topInset'] + geometry['headerContentOffset'] == -2
    assert geometry['outerInset'] == -1 and geometry['gutter'] == 0, 'compact outer strokes lie outside the window'
    d.shot('pane-compact')


@scenario('pane-headers-hidden', 'appearance')
def headers_hidden(d):
    """Pane headers hidden."""
    d.op('split', axis='columns')
    d.op('paneHeaders', value='hidden')
    d.expect(lambda w: w['showsPaneHeaders'] is False, 'headers hidden')
    d.shot('headers-hidden')
    for side in ('right', 'left'):
        d.op('tabStyle', value=side)
        for state in ('shown', 'hidden'):
            d.op('sidebar', value=state)
            d.expect(lambda w: w['tabStyle'] == side and w['sidebarVisible'] == (state == 'shown')
                     and len(w['panes']) == 2 and all(p['headerHeight'] == 0 for p in w['panes']),
                     f'headers stay hidden with {side} sidebar {state}')


@scenario('theme-palette-schemes', 'appearance')
def theme_palette_schemes(d):
    """Show all three modes with the current one checked and list the file importer."""
    for scheme in ('light', 'dark', 'auto'):
        d.palette(scheme.title() + ' Color Scheme')
        d.expect(lambda w: w['colorScheme'] == scheme, scheme + ' appearance')
        d.open_palette()
        d.set_query('Color Scheme')
        d.expect(lambda w: {'Light Color Scheme', 'Dark Color Scheme', 'Auto Color Scheme'}
                 .issubset(w['palette']['rows']), 'all color schemes available')
        d.shot('scheme-' + scheme)
        d.close_palette()
    d.op('appearance', value='light')
    d.open_palette()
    d.set_query('Import Theme File')
    d.expect(lambda w: w['palette']['rows'][:1] == ['Import Theme File…'], 'import command listed')
    d.shot('scheme-file-command')
    d.close_palette()


@scenario('theme-import-replace', 'appearance')
def theme_import_replace(d):
    """Import a dark file from light mode, then replace it without duplicating the theme."""
    from pathlib import Path
    import tempfile

    d.op('appearance', value='light')
    initial = d.window()['themeID']
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / 'Evening Sky'
        colors = ''.join(f'palette = {index}=#{index * 0x101010:06x}\n' for index in range(16))
        for index, background in enumerate(('0f2435', '152d29')):
            path.write_text(f'background = #{background}\nforeground = #f2f6fa\n' + colors, encoding='utf-8')
            d.op('themeImport', path=str(path))
            state = d.expect(lambda w: any(t['name'] == 'Evening Sky' for t in w['customThemes']),
                             'custom theme imported')
            matches = [t for t in state['customThemes'] if t['name'] == 'Evening Sky']
            assert len(matches) == 1 and matches[0]['appearance'] == 'dark'
            if index == 0:
                assert state['themeID'] == initial
                theme_id = matches[0]['id']
                d.palette('Dark Color Scheme')
            else:
                assert matches[0]['id'] == theme_id
            d.expect(lambda w: w['themeID'] == theme_id, 'dark theme selected')
            d.shot(('scheme-migrated', 'scheme-replaced')[index])
        # Replacing with a light background moves the same record to
        # Light Mode and releases the stale selection in Dark Mode.
        path.write_text('background = #e0ffec\nforeground = #123456\n' + colors, encoding='utf-8')
        d.op('themeImport', path=str(path))
        d.expect(lambda w: w['themeID'] != theme_id
                 and w['themes']['light'] == theme_id and w['themes']['dark'] != theme_id
                 and [t['appearance'] for t in w['customThemes'] if t['id'] == theme_id] == ['light'],
                 'the imported record changes appearance without duplicating its ID')
        d.palette('Light Color Scheme')
        d.expect(lambda w: w['themeID'] == theme_id, 'replacement is selected in Light Mode')
        d.op('themeRemove', value=theme_id)
        d.expect(lambda w: w['themeID'] != theme_id and
                 all(t['id'] != theme_id for t in w['customThemes']),
                 'removing the selected custom theme restores an available light theme')


@scenario('theme-dark-merino', 'appearance')
def theme_dark(d):
    """Dark appearance with the Merino Dark theme and tabs on the left."""
    d.op('appearance', value='dark')
    d.op('tabStyle', value='left')
    d.palette('Change Theme')
    d.expect(lambda w: w['palette']['subpage'] == 'Theme', 'theme page')
    d.expect(lambda w: w['palette']['rows'][:1] == ['Merino Dark'], 'Merino Dark listed first')
    d.shot('theme-page-dark')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 1, 'second dark theme highlighted')
    d.close_palette()
    d.expect(lambda w: w['tabStyle'] == 'left' and not w['palette']['visible'],
             'dismissing the theme list keeps the sidebar on the left')
    d.shot('theme-merino-dark')


# Layout interactions

@scenario('split-layout', 'interaction')
def split_layout(d):
    """Split right then down: three panes, the new one focused."""
    d.op('split', axis='columns')
    d.op('split', axis='rows')
    # Windows repeats both shortcuts over WebSocket, including a late
    # reply after switching away from the tab containing the split.
    d.expect(lambda w: len(w['panes']) == 3 and sum(bool(p['focused']) for p in w['panes']) == 1,
             'three panes with one keyboard target')
    # The real pointer may rest over a pane header wherever the window opened: leave hover first.
    d.op('hover', x=0, y=0, value='exit')
    d.expect(
        lambda w: all(
            len(p['header']['buttons']) == (5 if p['focused'] else 0)
            for p in w['panes']
        ),
        'only focused pane shows header buttons at rest',
    )
    unfocused = next(p for p in d.window()['panes'] if not p['focused'])
    rect = unfocused['header']['actual']
    d.op('hover', x=rect['x'] + rect['width'] * 0.5, y=rect['y'] + rect['height'] * 0.5)
    d.expect(
        lambda w: len(next(p for p in w['panes'] if p['id'] == unfocused['id'])['header']['buttons']) == 5,
        'hovering unfocused pane header reveals its buttons',
    )
    d.op('hover', x=0, y=0, value='exit')
    d.expect(
        lambda w: len(next(p for p in w['panes'] if p['id'] == unfocused['id'])['header']['buttons']) == 0,
        'exiting hover hides unfocused pane header buttons',
    )
    d.shot('split-three')


@scenario('window-caption', 'interaction')
def window_caption(d):
    """The blank part of the header is a window handle on either side."""
    d.op('animation', value='off')
    d.op('resize', width=1280, height=800)
    for side in ('left', 'right'):
        d.op('tabStyle', value=side)
        d.op('sidebar', value='shown')
        initial = d.expect(lambda w: w['sidebarVisible'] and w['tabStyle'] == side
                           and len(w['panes']) == 1, side + ' sidebar')
        rect = initial['panes'][0]['header']['actual']
        # Single-pane title presses must not detach or swap a pane.
        # On Windows check_caption_drag.py also follows the native region
        # through a held move and checks all eight resize directions.
        tx = rect['x'] + (45 if side == 'left' else 135)
        ty = rect['y'] + rect['height'] / 2
        # Cross from content to caption and press without another move.
        # The Windows companion covers maximized drags with and without
        # a preceding caption hit, plus a late release after repositioning.
        d.op('pointer', event='move', x=tx, y=ty + rect['height'])
        d.op('pointer', event='move', x=tx, y=ty)
        d.op('hover', x=tx, y=ty)
        d.expect(lambda w: w['panes'][0]['header']['titleHovered'] and not w['windowMovable'],
                 side + ' single pane title reserves window movement')
        d.op('pointer', event='down', x=tx, y=ty)
        d.op('pointer', event='drag', x=tx + 80, y=ty + 12)
        d.op('pointer', event='up', x=tx + 80, y=ty + 12)
        d.expect(lambda w: w['screenFrame'] == initial['screenFrame']
                 and w['selectedTab'] == initial['selectedTab']
                 and [p['id'] for p in w['panes']] == [initial['panes'][0]['id']],
                 side + ' single pane retains its window and tab on title drag')
        x = rect['x'] + rect['width'] * 0.65
        y = rect['y'] + rect['height'] / 2
        d.op('hover', x=x, y=y)
        d.expect(lambda w: w['windowMovable'] and w['panes'][0]['header']['buttons']
                 and not w['panes'][0]['header']['titleHovered'],
                 side + ' header space outside the pane handle')
        d.op('pointer', event='click', x=x, y=y)
        d.expect(lambda w: w['windowMovable'] and w['screenFrame'] == initial['screenFrame']
                 and w['selectedTab'] == initial['selectedTab'], 'plain click retains window and tab')
        d.op('hover', x=0, y=0, value='exit')
        # A stationary caption press must dismiss the transient panel
        # before handing the same event to the window.
        d.open_palette()
        x = rect['x'] + rect['width'] * 0.56
        d.op('pointer', event='move', x=x, y=y)
        d.wait(0.15)
        d.op('pointer', event='click', x=x, y=y)
        d.expect(lambda w: not w['palette']['visible'] and w['selectedTab'] == initial['selectedTab']
                 and w['screenFrame'] == initial['screenFrame'], side + ' caption dismisses palette')
        d.op('resize', width=1192, height=768)
        d.expect(lambda w: w['screenFrame'] != initial['screenFrame']
                 and w['selectedTab'] == initial['selectedTab'], side + ' window resizes after a caption press')
        d.op('resize', width=1280, height=800)
        d.expect(lambda w: w['screenFrame']['width'] == initial['screenFrame']['width']
                 and w['screenFrame']['height'] == initial['screenFrame']['height'],
                 side + ' frame size restored')

    d.op('tabStyle', value='above')
    d.op('split', axis='columns')
    split = d.expect(lambda w: len(w['panes']) == 2, 'split into two terminals')
    left, right = split['tabs'][-1]['panes']
    for pane, other in ((left, right), (right, left)):
        rect = next(p['header']['actual'] for p in split['panes'] if p['id'] == pane)
        x, y = rect['x'] + rect['width'] * 0.64, rect['y'] + rect['height'] / 2
        d.op('pointer', event='down', x=x, y=y)
        try:
            # The threshold is radial from the press, independent of
            # distance travelled while jittering inside that radius.
            for dx, dy in ((-2, -2), (3, 2), (-3, 2), (0, 0), (2, 1)):
                d.op('pointer', event='drag', x=x + dx, y=y + dy)
                d.wait(0.05)
                held = d.window()
                assert held['tabs'][-1]['focused'] == other
                assert held['selectedTab'] == split['selectedTab']
                assert held['tabs'][-1]['panes'] == split['tabs'][-1]['panes']
                assert held['screenFrame'] == split['screenFrame']
        finally:
            d.op('pointer', event='up', x=x + 2, y=y + 1)
        d.expect(lambda w: w['tabs'][-1]['focused'] == pane and w['screenFrame'] == split['screenFrame']
                 and w['selectedTab'] == split['selectedTab'],
                 'short press focuses on release without moving the window')

    # The second press can still turn into a cancelled double-click.
    # Returning to the original position must not re-arm window zoom.
    d.op('pointer', event='down', x=x, y=y, clickCount=2)
    try:
        d.op('pointer', event='drag', x=x+4, y=y, clickCount=2)
        d.op('pointer', event='drag', x=x, y=y, clickCount=2)
    finally:
        d.op('pointer', event='up', x=x, y=y, clickCount=2)
    d.wait(0.2)
    d.expect(lambda w: w['screenFrame'] == split['screenFrame']
             and w['tabs'][-1]['focused'] == right,
             'a four-point drag during the second press cancels window zoom and movement')

    # Release the original caption press over an identically positioned
    # split in a different tab. The new header never received a down.
    d.op('newTab')
    d.op('split', axis='columns')
    replacement = d.expect(lambda w: len(w['panes']) == 2
                           and w['selectedTab'] != split['selectedTab'], 'second split tab')
    active = replacement['tabs'][-1]['focused']
    target_index = next(i for i, pane in enumerate(replacement['tabs'][-1]['panes']) if pane != active)
    target = split['tabs'][-1]['panes'][target_index]
    d.op('selectTab', tab=split['selectedTab'])
    original = d.expect(lambda w: w['selectedTab'] == split['selectedTab'], 'original split tab')
    rect = next(p['header']['actual'] for p in original['panes'] if p['id'] == target)
    x, y = rect['x'] + rect['width'] * 0.64, rect['y'] + rect['height'] / 2
    d.op('pointer', event='down', x=x, y=y)
    try:
        d.op('selectTab', tab=replacement['selectedTab'])
        d.expect(lambda w: w['selectedTab'] == replacement['selectedTab'], 'tab changes during press')
    finally:
        d.op('pointer', event='up', x=x, y=y)
    d.expect(lambda w: w['selectedTab'] == replacement['selectedTab']
             and w['tabs'][-1]['focused'] == active and w['screenFrame'] == original['screenFrame'],
             'a late release cannot transfer focus to a different split tab')


@scenario('pane-header-background-close', 'interaction')
def pane_header_background_close(d):
    """Close a background split while editing Find in a nonadjacent pane."""
    d.op('split', axis='columns')
    d.op('split', axis='rows')
    state = d.expect(lambda w: len(w['tabs'][-1]['panes']) == 3, 'three visible panes')
    left, middle, right = state['tabs'][-1]['panes']
    d.op('find')
    d.type('keep-find')
    d.expect(lambda w: w['tabs'][-1]['focused'] == right and w['activeInput']['kind'] == 'find',
             'Find owns input on the third pane')

    def header(w):
        return next(p['header'] for p in w['panes'] if p['id'] == left)

    rect = header(d.window())['actual']
    d.op('hover', x=rect['x'] + 45, y=rect['y'] + rect['height'] / 2)
    revealed = d.expect(lambda w: any(b['label'] == 'Close Pane' for b in header(w)['buttons']),
                        'the first pane offers its close control')
    button = next(b['rect'] for b in header(revealed)['buttons'] if b['label'] == 'Close Pane')
    x, y = button['x'] + button['width'] / 2, button['y'] + button['height'] / 2
    for event in ('move', 'down', 'up'):
        d.op('pointer', event=event, x=x, y=y)
    d.expect(lambda w: w['tabs'][-1]['panes'] == [middle, right] and w['tabs'][-1]['focused'] == right
             and w['activeInput']['kind'] == 'find'
             and any(p['id'] == right and p['searchQuery'] == 'keep-find' for p in w['panes']),
             'the close leaves Find on the third pane')
    d.op('zoom')
    d.expect(lambda w: w['zoomed'] == right and w['activeInput']['kind'] == 'find',
             'zoom restores the active Find editor')
    d.type('after-zoom')
    d.expect(lambda w: any(p['id'] == right and p['searchQuery'] == 'after-zoom' for p in w['panes']),
             'zoom selects the query for replacement')
    d.key('escape')


@scenario('pane-hover-focus', 'interaction')
def pane_hover_focus(d):
    """Following the pointer applies to terminal content and leaves editors alone."""
    d.op('split', axis='columns')
    w = d.expect(lambda w: len(w['tabs'][-1]['panes']) == 2, 'two terminals')
    left, right = w['tabs'][-1]['panes']
    panes = {p['id']: p for p in w['panes']}
    original = str(w['paneBehavior']['focusFollowsMouse']).lower()
    d.op('toggle', value='lookSetting:focusFollowsMouse=true')
    try:
        header = panes[left]['header']['actual']
        d.op('pointer', event='move', x=header['x'] + 45, y=header['y'] + header['height'] / 2)
        d.expect(lambda w: next(p for p in w['panes'] if p['id'] == left)['header']['titleHovered']
                 and w['tabs'][-1]['focused'] == right, 'a background header only reveals its controls')
        body = panes[left]['actual']
        d.op('pointer', event='move', x=body['x'] + 90, y=body['y'] + 120)
        d.expect(lambda w: w['tabs'][-1]['focused'] == left, 'the terminal surface receives focus')
        d.op('find')
        d.type('hold')
        body = panes[right]['actual']
        d.op('pointer', event='move', x=body['x'] + 90, y=body['y'] + 120)
        d.type('ing')
        d.expect(lambda w: w['tabs'][-1]['focused'] == left
                 and any(p['id'] == left and p['searchQuery'] == 'holding' for p in w['panes']),
                 'the Find editor keeps focus when the pointer crosses the split')
        d.key('escape')
        d.op('pointer', event='move', x=body['x'] + 91, y=body['y'] + 120)
        d.expect(lambda w: w['tabs'][-1]['focused'] == right,
                 'the first movement after dismissing Find restores pointer focus')
    finally:
        d.op('toggle', value='lookSetting:focusFollowsMouse=' + original)


@scenario('pane-header-drag', 'interaction')
def pane_header_drag(d):
    """Reveal controls without stealing focus, swap, stack and move a terminal to another tab."""
    d.op('newTab')
    receiver = d.window()['selectedTab']
    d.op('newTab')
    source = d.window()['selectedTab']
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs'][-1]['panes']) == 2, 'two docked panes')
    left, right = d.window()['tabs'][-1]['panes']

    def header(w, pane):
        return next(p['header'] for p in w['panes'] if p['id'] == pane)

    d.op('hover', x=0, y=0, value='exit')
    d.expect(lambda w: not header(w, left)['buttons'] and w['tabs'][-1]['focused'] == right,
             'background controls hidden')
    d.shot('pane-header-idle')
    rect = header(d.window(), left)['actual']
    x = rect['x'] + 45
    d.op('hover', x=x, y=rect['y'] + rect['height'] / 2)
    d.expect(lambda w: header(w, left)['titleHovered'], 'title is a pane move handle')
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'] and not header(w, left)['titleHovered']
             and not header(w, left)['buttons'] and w['tabs'][-1]['focused'] == right,
             'activity takes hover away from the background title without focusing it')
    d.op('toggle', value='activity')
    d.expect(lambda w: not w['activityVisible'], 'dismiss activity before resuming header tracking')
    for y in (rect['y'] + 3, rect['y'] + rect['height'] - 3):
        d.op('hover', x=x, y=y)
        d.expect(lambda w: not header(w, left)['titleHovered']
                 and len(header(w, left)['buttons']) == 5 and w['tabs'][-1]['focused'] == right,
                 'outside the title capsule the header reveals actions without a pane drag')
    d.shot('pane-header-band')
    d.op('hover', x=rect['x'] + rect['width'] / 2, y=rect['y'] + rect['height'] / 2)
    d.expect(lambda w: len(header(w, left)['buttons']) == 5 and w['tabs'][-1]['focused'] == right,
             'hover leaves focus on the other pane')
    d.shot('pane-header-reveal')
    d.op('hover', x=0, y=0, value='exit')
    d.expect(lambda w: not header(w, left)['buttons'] and w['tabs'][-1]['focused'] == right,
             'exiting the background header hides actions without changing focus')
    d.op('hover', x=rect['x'] + rect['width'] / 2, y=rect['y'] + rect['height'] / 2)
    d.expect(lambda w: len(header(w, left)['buttons']) == 5 and w['tabs'][-1]['focused'] == right,
             'returning directly to the same header restores its actions')
    def header_button_layout(w):
        rects = sorted((b['rect'] for b in header(w, left)['buttons']), key=lambda r: r['x'])
        return (len(rects) == 5 and all(r['width'] == r['height'] == 22 for r in rects)
                and all(abs(b['x'] - a['x'] - 24) < 0.1 and a['y'] == b['y']
                        for a, b in zip(rects, rects[1:])))
    d.expect(header_button_layout, 'pane buttons keep 22 point targets with 2 point gaps')
    action = header(d.window(), left)['buttons'][0]['rect']
    d.op('hover', x=action['x'] + action['width'] / 2, y=action['y'] + action['height'] / 2)
    d.op('hover', x=0, y=0, value='exit')
    d.wait(0.85)
    d.expect(lambda w: not w['shortcutTip'] and not header(w, left)['buttons']
             and w['tabs'][-1]['focused'] == right, 'exiting a pane action cancels its pending tip')
    # Replacing the header while its title is held retires the original press.
    before = d.window()
    original_style = before['paneStyle']
    alternate = 'compact' if original_style == 'comfortable' else 'comfortable'
    rect = header(before, left)['actual']
    tx, ty = rect['x'] + 45, rect['y'] + rect['height'] / 2
    d.op('pointer', event='down', x=tx, y=ty)
    try:
        d.op('paneStyle', value=alternate)
        d.expect(lambda w: w['paneStyle'] == alternate, 'pane geometry changed during a press')
        d.op('pointer', event='drag', x=tx + 20, y=ty + 12)
    finally:
        d.op('pointer', event='up', x=tx + 20, y=ty + 12)
        d.op('paneStyle', value=original_style)
    d.expect(lambda w: w['paneStyle'] == original_style and w['selectedTab'] == source
             and w['tabs'][-1]['panes'] == [left, right] and w['tabs'][-1]['focused'] == right,
             'stale pane drag leaves focus and order unchanged')
    d.op('toggle', value='paneMove:cancel:' + left)
    d.expect(lambda w: w['tabs'][-1]['panes'] == [left, right] and w['tabs'][-1]['focused'] == right,
             'a late release after cancellation cannot swap panes or change focus')
    d.op('toggle', value='paneMove:drop:swap:' + left)
    d.expect(lambda w: w['tabs'][-1]['panes'] == [right, left] and w['tabs'][-1]['focused'] == right,
             'exchange positions and preserve focus')
    d.shot('pane-drag-swapped')
    d.op('toggle', value='paneMove:drop:down:' + left)
    d.expect(lambda w: w['tabs'][-1]['panes'] == [left, right]
             and abs(header(w, left)['actual']['x'] - header(w, right)['actual']['x']) < 1,
             'stack panes vertically')
    d.shot('pane-drag-stacked')
    d.op('find')
    d.type('editor-测')
    d.op('find')
    def find_preserved(w):
        pane = next(p for p in w['panes'] if p['id'] == right)
        return pane['searchOpen'] and pane['searchQuery'] == 'editor-测' and \
            pane.get('searchSelection') == {'location': 0, 'length': 8}
    d.expect(find_preserved, 'the focused pane owns a selected search query')
    # End the drag with no destination, as when released outside the window.
    # The Windows fixture also checks the desktop image and native capture.
    d.op('toggle', value='paneMove:cancel:' + left)
    d.expect(lambda w: not w['paneDrag']['active'] and 'preview' not in w['paneDrag']
             and w['selectedTab'] == source and w['tabs'][-1]['panes'] == [left, right]
             and w['activeInput']['kind'] == 'find' and find_preserved(w),
             'cancel outside preserves the original split and Find selection')
    d.op('toggle', value='paneMove:strip:' + receiver)
    d.expect(lambda w: w['selectedTab'] == receiver and w['tabs'][1]['focused'] == right
             and w['tabs'][1]['panes'][-1] == right and w['tabs'][-1]['id'] == source
             and w['tabs'][-1]['panes'] == [left], 'move the same pane and select the receiving tab')
    d.expect(find_preserved, 'the selected query follows its pane across tabs')
    d.type('ready')
    d.expect(lambda w: any(p['id'] == right and p['searchQuery'] == 'ready' for p in w['panes']),
             'typing replaces the selection and stays out of the terminal')
    d.shot('pane-drag-find')
    d.key('escape')
    d.shot('pane-drag-strip')
    d.op('tabStyle', value='left')
    before = d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarVisible'],
                      'sidebar ready to accept the pane')
    # NativeTabStrip passes nil when no tab is under the pointer.
    d.op('toggle', value='paneMove:strip:empty')
    d.expect(lambda w: len(w['tabs']) == len(before['tabs']) + 1
             and w['selectedTab'] == w['tabs'][-1]['id']
             and w['tabs'][-1]['panes'] == [right] and w['tabs'][-1]['focused'] == right,
             'dropping in empty sidebar space appends a tab for the same pane')


@scenario('active-pane-border', 'interaction')
def active_pane_border(d):
    """Follow the active edge through focus changes, zoom and a floating group."""
    def look(key, value):
        d.op('toggle', value=f'lookSetting:{key}={value}')

    d.palette('Show Border on Active Pane')
    d.expect(lambda w: w['paneBehavior']['highlightActivePane'], 'active edge enabled')
    d.shot('pane-border-single')
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2 and len(w['panes']) == 1, 'new tab selected')
    left = d.window()['panes'][0]['id']
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'split into columns')
    right = next(p['id'] for p in d.window()['panes'] if p['id'] != left)
    d.shot('pane-border-right')
    # Reverse focus before the previous crossfade has had time to settle.
    d.op('focus', pane=left)
    d.op('focus', pane=right)
    d.op('focus', pane=left)
    d.expect(lambda w: any(p['id'] == left and p['focused'] for p in w['panes']),
             'a rapid focus reversal returns focus to the last requested pane')
    d.wait(0.25)
    d.shot('pane-border-left')
    look('activeBorderCustomHex', '#E3304D')
    look('activeBorderColor', 'custom')
    look('activeBorderAnimation', 'move')
    d.shot('pane-border-move')
    d.op('focus', pane=right)
    d.wait(0.55)
    d.shot('pane-border-moved')
    look('activeBorderAnimation', 'off')
    d.op('focus', pane=left)
    d.shot('pane-border-instant')
    d.op('zoom')
    d.expect(lambda w: bool(w['zoomed']), 'zoomed edge')
    d.shot('pane-border-zoom')
    d.op('zoom')
    d.op('float')
    d.wait(0.55)
    d.shot('pane-border-float')
    d.open_palette()
    d.set_query('border on active')
    d.shot('pane-border-palette')


@scenario('cursor-split', 'interaction')
def cursor_split(d):
    """Track the overlay across sibling focus and wait for its last frame to clear."""
    original = d.window()['cursorShadersEnabled']
    try:
        d.op('toggle', value='lookSetting:cursorShaders=true')
        left = d.window()['panes'][0]['id']
        d.op('split', axis='columns')
        d.expect(lambda w: len(w['panes']) == 2, 'two cursor positions')
        right = next(p['id'] for p in d.window()['panes'] if p['id'] != left)
        d.op('focus', pane=right)
        d.wait(0.75)
        for pane in (left, right, left):
            before = d.window()['cursorEffect']['transitions']
            d.op('focus', pane=pane)
            d.expect(lambda w: any(p['id'] == pane and p['focused'] for p in w['panes']),
                     'focus moved to sibling')
            if d.window()['cursorMotionAllowed']:
                d.expect(lambda w: w['cursorEffect']['transitions'] > before, 'cursor crossed split')
            d.wait(0.6)
            d.expect(lambda w: not w['cursorEffect']['animating'], 'cursor trail cleared')
    finally:
        d.op('toggle', value='lookSetting:cursorShaders=' + str(original).lower())


@scenario('directional-panes', 'interaction')
def directional_panes(d):
    """Follow pane identity through directional splits, focus and a swap."""
    def focused(w):
        return next(p for p in w['panes'] if p['focused'])

    d.palette('Split Pane Left')
    d.expect(lambda w: len(w['panes']) == 2 and focused(w)['id'] == w['panes'][0]['id'], 'new left pane focused')
    left = focused(d.window())['id']
    d.shot('pane-action-left')
    d.palette('Split Pane Up')
    d.expect(lambda w: len(w['panes']) == 3 and focused(w)['id'] != left, 'new top pane focused')
    d.shot('pane-action-up')
    d.palette('Focus Pane Down')
    d.expect(lambda w: focused(w)['id'] == left, 'lower pane focused')
    d.shot('pane-action-focus')
    d.palette('Move Pane Up')
    d.expect(lambda w: focused(w)['id'] == left and w['panes'][0]['id'] == left, 'moved pane keeps focus')
    d.shot('pane-action-move')
    d.palette('Split Pane Best Fit')
    d.expect(lambda w: len(w['panes']) == 4, 'best fit split')
    d.shot('pane-action-best-fit')


@scenario('terminal-busy-input', 'interaction')
def terminal_busy_input(d):
    """Preserve queued input and background output across a tab switch."""
    first = d.window()['selectedTab']
    d.type('echo begin-$((6*7)); sleep 1; echo background-$((7*9))\n')
    d.expect(lambda w: 'begin-42' in json.dumps(w['panes']), 'shell started the foreground task')
    d.type('echo queued-$((6*9))\n')
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first, 'second tab is active')
    d.expect(lambda w: 'background-63' in json.dumps(w['panes']), 'output reached the background tab')
    d.op('selectTab', tab=first)
    d.expect(lambda w: 'queued-54' in json.dumps(w['panes']), 'queued line ran after the busy task')
    d.type('echo restored-$((7*11))\n')
    d.expect(lambda w: 'restored-77' in json.dumps(w['panes']), 'restored tab accepted the next line')


@scenario('close-others', 'interaction')
def close_others(d):
    """Keep the focused terminal in the current tab and leave background tabs untouched."""
    initial = d.window()['tabs'][0]['id']
    d.op('newTab')
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs']) == 2 and len(w['panes']) == 3, 'one background tab and a split')
    d.shot('close-target')
    keep = d.window()['tabs'][1]['focused']
    d.palette('Close Other Panes')
    d.expect(lambda w: len(w['tabs']) == 2 and w['tabs'][1]['panes'] == [keep], 'keep only the focused terminal in the split')
    d.op('selectTab', tab=initial)
    d.palette('Close Other Tabs')
    d.expect(lambda w: len(w['tabs']) == 1 and w['selectedTab'] == initial, 'leave only the original tab')
    d.shot('close-kept')


@scenario('close-pane', 'interaction')
def close_pane(d):
    """Closing the focused pane returns to one pane."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')
    d.op('closePane')
    d.expect(lambda w: len(w['panes']) == 1, 'back to one pane')


@scenario('terminal-trackpad', 'interaction')
def terminal_trackpad(d):
    """Only a horizontal gesture toggles the sidebar. Pinch commits once per gesture."""
    d.op('tabStyle', value='left')
    before = d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarVisible'], 'left sidebar visible')
    pane = before['panes'][0]['id']

    def gesture(kind, phase, x=0, y=0):
        d.op('gesture', pane=pane, action=kind, value=phase, x=x, y=y)

    gesture('sidebar', 'began', -4, 4)
    gesture('sidebar', 'changed', -60)
    gesture('sidebar', 'ended')
    assert d.window()['sidebarVisible']
    gesture('sidebar', 'began', -32)
    gesture('sidebar', 'cancelled')
    gesture('sidebar', 'began', -16)
    assert d.window()['sidebarVisible']
    gesture('sidebar', 'changed', -32)
    gesture('sidebar', 'ended')
    d.expect(lambda w: not w['sidebarVisible'], 'leftward swipe reaches the 48 point threshold')
    d.wait(0.5)
    gesture('sidebar', 'began', 48)
    gesture('sidebar', 'ended')
    d.expect(lambda w: w['sidebarVisible'], 'rightward swipe restores the sidebar')
    d.wait(0.5)
    d.op('split', axis='columns')
    split = d.expect(lambda w: len(w['panes']) == 2, 'two panes for pinch')
    pane = next(p['id'] for p in split['panes'] if p['id'] != pane)
    d.wait(0.5)
    gesture('pinch', 'began', 0.1)
    assert not d.window()['zoomed']
    gesture('pinch', 'changed', 0.06)
    d.expect(lambda w: w['zoomed'] == pane, 'pinch zooms the target pane')
    gesture('pinch', 'changed', -0.22)
    gesture('pinch', 'ended')
    assert d.window()['zoomed'] == pane
    gesture('pinch', 'began', -0.16)
    gesture('pinch', 'ended')
    d.expect(lambda w: not w['zoomed'], 'next pinch restores both panes')


@scenario('pane-motion', 'interaction')
def pane_motion(d):
    """Disabled header actions, spring layout changes and restoration of the original pane."""
    d.op('animation', value='snappy')
    initial = d.window()['panes'][0]
    close = next(b for b in initial['header']['buttons'] if b['label'] == 'Close Pane')
    assert not close['enabled']
    rect = close['rect']
    d.op('hover', x=rect['x'] + rect['width'] / 2, y=rect['y'] + rect['height'] / 2)
    d.shot('pane-motion-disabled')
    d.op('hover', x=0, y=0, value='exit')
    d.op('split', axis='columns')
    split = d.expect(lambda w: len(w['panes']) == 2, 'new pane alongside original')
    added = next(p['id'] for p in split['panes'] if p['id'] != initial['id'])
    d.wait(0.65)
    d.shot('pane-motion-split')
    d.op('zoom')
    d.expect(lambda w: w['zoomed'] == added, 'zoom the new pane')
    d.wait(0.65)
    d.shot('pane-motion-zoom')
    d.op('zoom')
    d.expect(lambda w: not w['zoomed'], 'return to the split')
    d.wait(0.65)
    d.op('closePane')
    d.expect(lambda w: [p['id'] for p in w['panes']] == [initial['id']], 'original pane survives')
    d.wait(0.65)
    d.shot('pane-motion-restored')


@scenario('pane-layer-motion', 'interaction')
def pane_layer_motion(d):
    """Move a live terminal across layers, then create a new floating terminal."""
    d.op('animation', value='natural')
    initial = d.window()['panes'][0]
    d.op('split', axis='columns')
    split = d.expect(lambda w: len(w['panes']) == 2, 'pair ready for floating')
    added = next(p['id'] for p in split['panes'] if p['id'] != initial['id'])
    d.wait(0.65)
    d.op('focus', pane=initial['id'])

    def focused_original(w):
        return next((p for p in w['panes'] if p['id'] == initial['id'] and p['focused']), {})

    original = d.expect(lambda w: focused_original(w), 'focus original before floating')
    grid = focused_original(original)['grid']
    d.op('float')
    d.op('text', text='echo motion-$((15*4))\n')
    d.expect(lambda w: focused_original(w).get('floating')
             and focused_original(w)['grid'][1] < grid[1] and 'motion-60' in json.dumps(focused_original(w)),
             'the same terminal keeps focus and redraws in the shorter floating frame')
    d.wait(0.65)
    d.shot('pane-motion-lifted')
    d.op('float')
    d.op('text', text='echo dock-$((17*4))\n')
    d.expect(lambda w: focused_original(w).get('floating') is False
             and focused_original(w)['grid'] == grid and 'dock-68' in json.dumps(focused_original(w)),
             'docking restores the split grid and accepts input')
    d.wait(0.65)
    d.op('focus', pane=added)
    d.op('closePane')
    d.expect(lambda w: [p['id'] for p in w['panes']] == [initial['id']], 'only the original pane remains')
    d.wait(0.65)
    d.palette('New Floating Pane')
    d.expect(lambda w: len(w['panes']) == 2 and any(
        p['id'] != initial['id'] and p['floating'] and p['focused'] for p in w['panes']),
        'new terminal enters as a focused floating pane')
    d.wait(0.65)
    d.shot('pane-motion-created-rest')
    d.op('closePane')
    d.expect(lambda w: len(w['panes']) == 1 and focused_original(w).get('grid') is not None,
             'closing the last floating card immediately restores the original input target')
    d.op('text', text='echo restored-$((9*8))\n')
    d.expect(lambda w: 'restored-72' in focused_original(w).get('viewport', ''),
             'the exiting floating card does not hold terminal input')
    d.op('interface', interface=dict(format='fugue-interface-appearance-v1', style='glass',
                                     tintWithTheme=False, paneGlass=True))
    d.palette('New Floating Pane')
    d.expect(lambda w: any(p['floating'] and p['focused'] for p in w['panes']), 'glass pane is active')
    d.wait(0.65)
    d.op('closePane')
    d.expect(lambda w: len(w['panes']) == 1 and focused_original(w)
             and w['activeInput']['kind'] == 'terminal', 'glass closes without holding terminal focus')


@scenario('zoom-pane', 'interaction')
def zoom_pane(d):
    """Zoom the focused pane of two."""
    d.op('split', axis='columns')
    d.op('zoom')
    d.expect(lambda w: w['zoomed'] != '', 'a pane is zoomed')
    d.shot('zoomed')
    state = d.window()
    original, pane = state['selectedTab'], state['zoomed']
    for modifiers in (['control'], ['control', 'shift']):
        d.op('key', keyCode=48, text='\t', modifiers=modifiers)
        d.expect(lambda w: w['selectedTab'] == original and not w['zoomed']
                 and len(w['panes']) == 2 and w['activeInput']['kind'] == 'terminal'
                 and any(p['id'] == pane and p['focused'] for p in w['panes']),
                 'cycling the only tab reveals both panes without moving input')
        d.op('zoom')
        d.expect(lambda w: w['zoomed'] == pane, 'zoom the same pane again')
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != original and not w['zoomed'], 'new tab opens at normal size')
    d.op('closePane')
    d.expect(lambda w: w['selectedTab'] == original and not w['zoomed']
             and len(w['tabs']) == 1 and len(w['tabs'][0]['panes']) == 2,
             'closing the last pane returns to the complete split')


@scenario('tab-keys', 'interaction')
def tab_keys(d):
    """Check last-tab shortcuts, one-based Lua arguments and callbacks."""
    path = d.session / 'init.lua'
    with path.open('x', encoding='utf-8') as config:
        config.write("""
fugue.bind("cmd+g", "client.tab.goto", {index=9})
fugue.action{name="third", title="Third", run=function()
    fugue.client.queue("client.tab.goto", {index=3})
end}
fugue.bind("cmd+k", "third")
""")
    try:
        d.op('animation', value='off')
        d.op('resize', width=1280, height=800)
        d.op('tabStyle', value='above')
        d.palette('Reload Config')
        d.op('newTab')

        def selected(index, name):
            d.expect(lambda w: w['selectedTab'] == w['tabs'][index]['id'], name)
            d.shot('tab-keys-' + name)

        d.op('key', keyCode=18, text='1', modifiers=['command'])
        selected(0, 'first')
        d.op('key', keyCode=25, text='9', modifiers=['command'])
        selected(1, 'last')
        for _ in range(9):
            d.op('newTab')
        d.expect(lambda w: len(w['tabs']) == 11, 'eleven open tabs')
        d.op('key', keyCode=18, text='1', modifiers=['command'])
        d.expect(lambda w: w['selectedTab'] == w['tabs'][0]['id'], 'first of eleven')
        d.op('key', keyCode=25, text='9', modifiers=['command'])
        selected(10, 'eleven')
        d.key('g', ['command'])
        selected(8, 'ninth')
        d.key('k', ['command'])
        selected(2, 'queued')
    finally:
        path.unlink()


@scenario('pane-keys', 'interaction')
def pane_keys(d):
    """Resize with a configured action and create from both a tiled and a floating terminal."""
    path = d.session / 'init.lua'
    with path.open('x', encoding='utf-8') as config:
        config.write("""
fugue.bind("cmd+g", "pane.resize", {direction="right"})
fugue.bind("cmd+k", "pane.resize", {direction="left", amount=10})
fugue.bind("cmd+d", "pane.new_floating")
""")
    try:
        d.op('animation', value='off')
        d.op('resize', width=1280, height=800)
        d.op('tabStyle', value='above')
        d.palette('Reload Config')
        d.op('split', axis='columns')

        def seam(w):
            rect = next(c['rect'] for c in w['controls'] if c.get('kind') == 'DividerView'
                        and c.get('axis') == 'columns' and not c['hidden'])
            return rect['x'] + rect['width'] / 2

        w = d.expect(lambda w: len(w['panes']) == 2, 'two panes')
        start = seam(w)
        d.shot('pane-keys-equal')
        d.open_palette()
        d.set_query('scratchpad')
        d.expect(lambda w: 'New Floating Pane' in w['palette']['rows'], 'new floating pane by keyword')
        d.shot('pane-keys-palette')
        d.close_palette()
        d.key('g', ['command'])
        w = d.expect(lambda w: 60 < seam(w) - start < 65, 'default five percent step')
        d.shot('pane-keys-default')
        d.key('k', ['command'])
        d.key('k', ['command'])
        d.expect(lambda w: 185 < start - seam(w) < 192, 'two ten percent steps')
        d.shot('pane-keys-mode')
        d.op('closePane')
        d.expect(lambda w: len(w['panes']) == 1, 'single tiled terminal')
        d.key('d', ['command'])
        w = d.expect(lambda w: len(w['panes']) == 2 and any(
            p['floating'] and p['focused'] for p in w['panes']), 'created a new floating terminal')
        layer_pane = next(p['id'] for p in w['panes'] if p['floating'])
        # Windows also compares the layer to the WebSocket snapshot before
        # and after a capsule restore, and holds a split while switching tabs.
        d.op('toggle', value='minimizeFloating')
        d.expect(lambda w: any(p['focused'] and not p['floating'] for p in w['panes']),
                 'minimize returns keyboard focus to the tiled terminal')
        d.op('toggle', value='minimizeFloating')
        d.expect(lambda w: any(p['id'] == layer_pane and p['focused'] for p in w['panes']),
                 'restore keeps the same terminal and restores focus')
        d.key('d', ['command'])
        d.expect(lambda w: len(w['panes']) == 3 and [p['id'] for p in w['panes'] if p['floating']] == [layer_pane]
                 and any(p['focused'] and not p['floating'] for p in w['panes']), 'second action preserves the layer')
        d.shot('pane-keys-docked')
        d.op('closePane')
        d.expect(lambda w: len(w['panes']) == 2
                 and any(p['focused'] and not p['floating'] for p in w['panes'])
                 and any(p['id'] == layer_pane and p['floating'] for p in w['panes']),
                 'closing the docked terminal selects its tiled neighbour and preserves the layer')
    finally:
        path.unlink()


@scenario('float-titlebar', 'interaction')
def float_titlebar(d):
    """A zoomed floating pane leaves room for both the window controls and the sidebar toggle."""
    d.op('animation', value='off')
    d.op('split', axis='columns')
    d.op('float')
    pane = d.expect(lambda w: any(p['floating'] and p['focused'] for p in w['panes']),
                    'focused floating terminal')
    target = next(p['id'] for p in pane['panes'] if p['focused'])
    d.op('zoom')
    for side in ('left', 'right'):
        d.op('tabStyle', value=side)
        d.op('sidebar', value='hidden')
        for style, clearance in [('comfortable', 90), ('compact', 83)]:
            d.op('paneStyle', value=style)
            def clear(w):
                if w['zoomed'] != target or w['sidebarVisible'] or w['tabStyle'] != side:
                    return False
                header = next(p['header'] for p in w['panes'] if p['id'] == target)
                x = header['actual']['x'] + header['titleRegion']['x']
                expected = clearance + (40 if side == 'left' else 0) - 2
                return abs(x - expected) <= 1 and header['titleRegion']['height'] == 22

            layout = d.expect(clear, f'{side} {style} floating title clears the controls')
            rect = next(p['header']['actual'] for p in layout['panes'] if p['id'] == target)
            d.op('hover', x=rect['x'] + rect['width'] * 0.65, y=rect['y'] + rect['height'] / 2)
            d.expect(lambda w: w['windowMovable'] and w['zoomed'] == target,
                     f'{side} {style} zoomed floating header releases the window caption')
            d.op('hover', x=0, y=0, value='exit')


@scenario('float-drag', 'interaction')
def float_drag(d):
    """Exercise every edge, the last release delta, and recent focus in a minimized group."""
    d.op('animation', value='off')
    d.op('resize', width=1280, height=800)
    d.op('tabStyle', value='above')
    d.op('split', axis='columns')
    d.op('float')

    def handles(w):
        return {c['resizeEdge']: c['rect'] for c in w['controls']
                if c['kind'] == 'FloatingPointerView' and c.get('resizing') and not c['hidden']}

    def point(r):
        return r['x'] + r['width'] / 2, r['y'] + r['height'] / 2

    edges = [('leading', 1, 0), ('trailing', -1, 0), ('top', 0, 1), ('bottom', 0, -1),
             ('topLeading', 1, 1), ('topTrailing', -1, 1),
             ('bottomLeading', 1, -1), ('bottomTrailing', -1, -1)]
    w = d.expect(lambda w: len(handles(w)) == 8, 'all eight floating controls')
    d.shot('float-drag-idle')
    for edge, dx, dy in edges:
        r = handles(w)[edge]
        x, y = point(r)
        if dx:
            assert abs(r['width'] - (16 if dy else 8)) < 1
        if dy:
            assert abs(r['height'] - (16 if dx else 8)) < 1

        def reached(state, delta):
            if edge not in handles(state):
                return False
            a, b = point(handles(state)[edge])
            return abs(a - x - dx * delta) < 1 and abs(b - y - dy * delta) < 1

        d.op('pointer', event='down', x=x, y=y)
        try:
            d.op('pointer', event='drag', x=x + dx * 8, y=y + dy * 8)
            d.expect(lambda state: reached(state, 8), 'drag ' + edge)
            if edge == 'bottomTrailing':
                d.shot('float-drag-corner')
        finally:
            d.op('pointer', event='up', x=x + dx * 12, y=y + dy * 12)
        w = d.expect(lambda state: reached(state, 12), 'release ' + edge)
    d.shot('float-drag-release')
    d.op('split', axis='rows')
    w = d.expect(lambda w: sum(p.get('floating', False) for p in w['panes']) == 2,
                 'a pair of floating terminals')
    recent = next(p['id'] for p in w['panes'] if p['focused'])
    d.shot('float-drag-group')
    original_handles = handles(w)
    original_grids = {p['id']: p['grid'] for p in w['panes']}
    d.op('animation', value='natural')
    d.op('zoom')
    d.expect(lambda state: state['zoomed'] == recent and not handles(state),
             'zoom floating member and hide resize handles')
    d.wait(0.65)
    d.expect(lambda state: all(p['floating'] and p['focused'] and p['grid'][1] > original_grids[recent][1]
                               if p['id'] == recent else p['grid'] == original_grids[p['id']]
                               for p in state['panes']), 'only the focused floating terminal resizes')
    d.shot('float-drag-group-zoomed')
    d.op('zoom')
    d.wait(0.65)
    d.expect(lambda state: not state['zoomed'] and len(handles(state)) == 8
             and {p['id']: p['grid'] for p in state['panes']} == original_grids,
             'restore all three grids and floating handles')
    restored_handles = handles(d.window())
    for edge, rect in original_handles.items():
        assert all(abs(a - b) < 1 for a, b in zip(point(rect), point(restored_handles[edge]))), edge
    d.op('animation', value='snappy')
    d.op('toggle', value='minimizeFloating')
    d.expect(lambda w: sum(p.get('minimized', False) for p in w['panes']) == 2,
             'both floating terminals minimized')
    d.wait(0.65)
    d.shot('float-drag-minimized')
    d.op('pointer', event='move', x=1086, y=752)
    d.wait(0.95)
    d.expect(lambda w: not w['shortcutTip'], 'transparent restore corner has no shortcut hint')
    d.shot('float-drag-transparent')
    d.op('pointer', event='move', x=1172, y=765)
    d.shot('float-drag-hover')
    d.expect(lambda w: w['shortcutTip'] and sum(p.get('minimized', False) for p in w['panes']) == 2,
             'restore hint appears without restoring the floating group')
    d.shot('float-drag-tip')
    d.op('hover', value='exit', x=1172, y=765)
    d.wait(0.24)
    d.op('pointer', event='move', x=1172, y=765)
    d.op('pointer', event='down', x=1172, y=765)
    d.shot('float-drag-held')
    d.op('pointer', event='drag', x=930, y=765)
    d.wait(0.2)
    d.shot('float-drag-held-out')
    d.op('pointer', event='drag', x=1172, y=765)
    d.wait(0.2)
    d.shot('float-drag-held-return')
    d.op('pointer', event='drag', x=930, y=765)
    d.op('pointer', event='up', x=930, y=765)
    d.expect(lambda w: sum(p.get('minimized', False) for p in w['panes']) == 2
             and all(not p.get('minimized', False) for p in w['panes'] if p['focused']),
             'dragging off the restore capsule leaves focus on a visible pane')
    d.op('pointer', event='move', x=1172, y=765)
    d.op('pointer', event='click', x=1172, y=765)
    d.expect(lambda w: any(p['id'] == recent and p['focused'] and not p['minimized']
                           for p in w['panes']), 'restore the recent pane')
    d.wait(0.65)
    d.shot('float-drag-restored')
    # A restore through the capsule returns to the member's open Find
    # editor, even if the tiled pane opened a separate editor meanwhile.
    d.op('animation', value='off')
    d.op('find')
    d.type('waiting-测')
    d.op('toggle', value='minimizeFloating')
    d.expect(lambda state: any(p['id'] == recent and p['minimized'] for p in state['panes']),
             'floating search owner minimized')
    d.op('find')
    d.type('shell-测')
    d.op('pointer', event='click', x=1172, y=765)
    d.expect(lambda state: state['activeInput']['kind'] == 'find' and any(
        p['id'] == recent and p['focused'] and p['searchQuery'] == 'waiting-测'
        and p.get('searchSelection') == {'location': 0, 'length': 9}
        for p in state['panes']), 'restore selects only the floating search query')
    d.type('恢复')
    d.expect(lambda state: any(p['id'] == recent and p['searchQuery'] == '恢复'
                               for p in state['panes'])
             and any(not p['floating'] and p['searchQuery'] == 'shell-测' for p in state['panes']),
             'typing after restore leaves the tiled query untouched')


@scenario('float-pane', 'interaction')
def float_pane(d):
    """Float the focused pane and capture its shadow on three exposed sides."""
    d.op('split', axis='columns')
    d.op('float')
    d.expect(lambda w: any(t.get('floating') for t in w['tabs']) or w['materials'], 'pane floated')
    d.shot('floating')
    d.op('toggle', value='minimizeFloating')
    d.expect(lambda w: len(w['panes']) == 2 and any(p.get('minimized') for p in w['panes']),
             'minimizing keeps the floating pane alive')
    d.op('toggle', value='minimizeFloating')
    d.expect(lambda w: not any(p.get('minimized') for p in w['panes']), 'floating pane restored')
    d.op('float')
    d.expect(lambda w: len(w['panes']) == 2 and not any(p.get('floating') for p in w['panes']),
             'docking returns both panes to the split')


@scenario('pane-transfer', 'interaction')
def pane_transfer(d):
    """Detach a pane, pick the second identically named tab, then join a floating layer."""
    d.op('newTab')
    source = d.window()['selectedTab']
    d.op('split', axis='columns')
    moved = d.window()['tabs'][1]['focused']
    d.palette('Move Pane to New Tab')
    d.expect(lambda w: w['selectedTab'] == source and len(w['tabs']) == 3
             and w['tabs'][2]['panes'] == [moved], 'new tab leaves the source selected')
    d.shot('pane-transfer-new')
    tabs = [t['id'] for t in d.window()['tabs']]
    for tab in tabs:
        d.op('selectTab', tab=tab)
        d.palette('Rename Tab')
        d.set_query('Desktop #1')
        d.key('return')
    d.op('selectTab', tab=source)
    joining = d.window()['tabs'][1]['focused']
    d.palette('Move Pane to Tab…')
    d.expect(lambda w: w['palette']['mode'] == 'paneTabTransfer'
             and [row['id'] for row in w['palette']['destinations']] == [tabs[0], tabs[2]]
             and w['palette']['rows'] == ['Desktop #1', 'Desktop #1'], 'duplicates retain distinct tab ids')
    d.shot('pane-transfer-picker')
    d.type('TOP #1')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 1, 'case insensitive filter and arrow selection')
    d.shot('pane-transfer-filtered')
    d.type('zzqx')
    d.expect(lambda w: w['palette']['rows'] == [], 'no matching destination')
    d.shot('pane-transfer-empty')
    d.key('escape')
    d.expect(lambda w: w['palette']['query'] == '' and w['palette']['mode'] == 'paneTabTransfer', 'clear filter')
    d.key('escape')
    d.expect(lambda w: w['palette']['mode'] == 'commands' and w['palette']['query'] == 'Move Pane to Tab…', 'return to previous search')
    d.shot('pane-transfer-back')
    d.key('return')
    d.key('down')
    d.key('return')
    d.expect(lambda w: len(w['tabs']) == 2 and w['selectedTab'] == tabs[2]
             and w['tabs'][1]['panes'] == [moved, joining] and w['tabs'][1]['focused'] == joining,
             'close the empty source and focus the moved pane')
    d.shot('pane-transfer-joined')
    d.op('float')
    d.op('newTab')
    floating = d.window()['tabs'][2]['focused']
    d.op('toggle', value='language:zh-Hans')
    d.palette('Move Pane to Tab…')
    d.expect(lambda w: w['palette']['rows'] == ['Desktop #1', 'Desktop #1'], 'tab names remain verbatim')
    d.shot('pane-transfer-zh')
    d.key('down')
    d.key('return')
    d.op('toggle', value='language:en')
    d.expect(lambda w: len(w['tabs']) == 2 and w['tabs'][1]['focused'] == floating
             and any(p.get('floating') and p['id'] == floating for p in w['panes']), 'join the focused layer')
    d.shot('pane-transfer-floating')


@scenario('tabs-create-select', 'interaction')
def tabs_create(d):
    """New tabs, then select the first: tab strip and sidebar rows."""
    d.op('newTab')
    d.op('newTab')
    # Windows also holds a WebSocket response while typing, then switches
    # tabs before delivery and checks that the late reply leaves focus alone.
    d.expect(lambda w: len(w['tabs']) == 3 and w['selectedTab'] == w['tabs'][-1]['id'],
             'two consecutive creations select the last tab')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first and w['tabStyle'] == 'above'
             and any(c.get('kind') == 'NativeTabStripView' and not c['vertical']
                     and not c['hidden'] and c['selectionRevealInset'] == 3
                     and len(c['tabs']) == 3 for c in w['controls']),
             'the top strip reserves space for the first selected capsule')
    d.shot('tabs-above-three')
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarVisible']
             and w['selectedTab'] == first, 'left sidebar retains the selected tab')
    d.shot('tabs-left-three')

    # An explicit tab name replaces the sidebar path. Keep the selection
    # stable while exercising clipping in both arrangements.
    d.palette('Rename Tab')
    d.set_query('Fugue client · ' * 6 + 'Terminal')
    d.key('return')
    d.expect(lambda w: w['selectedTab'] == first and not w['palette']['visible'],
             'renaming a long caption keeps the original selection')
    d.shot('tabs-left-long-caption')
    d.op('tabStyle', value='above')
    d.expect(lambda w: w['tabStyle'] == 'above' and w['selectedTab'] == first,
             'the named tab remains selected in the top strip')
    d.shot('tabs-above-long-caption')
    d.op('appearance', value='dark')
    d.op('tabStyle', value='right')
    d.expect(lambda w: w['tabStyle'] == 'right' and w['sidebarVisible']
             and w['selectedTab'] == first, 'dark right sidebar keeps the first row selected')
    d.shot('tabs-right-dark-long-caption')

    d.palette('Rename Tab')
    d.set_query('检查 Windows 客户端 · Review')
    d.key('return')
    d.expect(lambda w: w['selectedTab'] == first and not w['palette']['visible'],
             'mixed script caption retains the original tab')
    d.shot('tabs-right-dark-mixed-caption')


@scenario('session-start-tab-captions', 'interaction')
def session_start_tab_captions(d):
    """Compare the default and custom placeholder text across both native tab layouts."""
    # Windows supplies these names through the server's SessionStart event.
    # The Mac driver sets the same strings via Rename Tab. Hook semantics are
    # covered separately by SessionClearTabNamingTests.
    d.op('animation', value='off')
    d.palette('Rename Session')
    d.set_query('Studio')
    d.key('return')
    first = d.expect(lambda w: w['workspaceName'] == 'Studio', 'studio workspace')['selectedTab']
    for style, caption, shot in [('left', 'new · Studio · Codex', 'agent-session-clear'),
                                 ('above', '[Codex] Studio', 'agent-session-rotated')]:
        d.op('tabStyle', value=style)
        d.palette('Rename Tab')
        d.set_query(caption)
        d.key('return')
        d.expect(lambda w: w['selectedTab'] == first and w['tabStyle'] == style
                 and not w['palette']['visible'] and w['windowTitle'] == caption + ' - Studio',
                 'session caption reaches the selected tab and window title')
        d.shot(shot)


@scenario('sidebar-caption-status', 'interaction')
def sidebar_caption_status(d):
    """The status glyph and the close slot each keep their own space."""
    d.op('animation', value='off')
    d.op('tabStyle', value='left')
    d.op('newTab')
    d.op('newTab')
    first = d.expect(lambda w: len(w['tabs']) == 3, 'three sidebar rows')['tabs'][0]['id']
    second, third = [t['id'] for t in d.window()['tabs'][1:]]
    d.op('selectTab', tab=second)
    d.type("printf '\\033]7501;state=working:app=claude-code\\007'\n")
    d.op('selectTab', tab=first)
    d.op('tabMenuAction', tab=third, value='Mute Tab')
    d.expect(lambda w: w['selectedTab'] == first and w['tabs'][2]['muted']
             and (not any(p['usesServerActivity'] for p in w['panes'])
                  or any(p['activityPhase'] == 'working' for p in w['panes'])),
             'status space reserved on both background rows')
    d.shot('titles-left-status')


def windows_strip_magnification(frames):
    """Shift-wheel round trip and a pinch leave the same visible tab rows."""
    from PIL import ImageChops

    # Exclude hover controls around the pointer and both fade masks.
    for axis, box in (("top", (545, 9, 1100, 37)), ("side", (22, 80, 175, 350))):
        before = frames[f"{axis}-wheel"].crop(box)
        after = frames[f"{axis}-pinch"].crop(box)
        if sum(ImageChops.difference(before, after).histogram()[15:]) > 20:
            raise AssertionError(f"Magnification shifted the {axis} tab strip")


@scenario('tab-strip-overflow', 'interaction')
def tab_strip_overflow(d):
    """A selection reveals its full row in either orientation without displacing a visible sidebar row."""
    d.op('resize', width=820, height=500)
    d.op('tabStyle', value='above')
    for n in range(2, 19):
        d.op('newTab')
        d.expect(lambda w: len(w['tabs']) == n, f'tab {n} opened')
    ids = [t['id'] for t in d.window()['tabs']]

    def strip(w, vertical):
        return next((c for c in w['controls'] if c.get('kind') == 'NativeTabStripView'
                     and c['vertical'] == vertical and not c['hidden']), None)

    def revealed(w, vertical, tab):
        bar = strip(w, vertical)
        if not bar: return False
        frame = next((t['rect'] for t in bar['tabs'] if t['id'] == tab), None)
        if not frame: return False
        edge, length = ('y', 'height') if vertical else ('x', 'width')
        viewport = bar['rect']
        inset = bar['selectionRevealInset']
        return (w['selectedTab'] == tab and frame[edge] >= viewport[edge]+inset-1
                and frame[edge]+frame[length] <= viewport[edge]+viewport[length]-inset+1)

    for vertical, style in ((False, 'above'), (True, 'left')):
        d.op('tabStyle', value=style)
        d.op('holdCommand', value='down')
        expected = list(range(1, 9)) + [None] * (len(ids)-9) + [9]
        d.expect(lambda w: w['shortcutHintsShown'] and [t.get('shortcutHint') for t in w['tabs']] == expected,
                 f'{style} numbers the first eight tabs and the last tab')
        d.op('holdCommand', value='up')
        d.expect(lambda w: not w['shortcutHintsShown'] and all(t.get('shortcutHint') is None for t in w['tabs']),
                 'releasing the modifier clears the number badges')
        for i in (0, -1):
            d.op('selectTab', tab=ids[i])
            d.expect(lambda w: revealed(w, vertical, ids[i]), f'{style} reveals tab {i}')
            if not vertical and i == 0:
                d.wait(0.4)
                tabs = {t['id']: t['rect'] for t in strip(d.window(), False)['tabs']}
                first, second = tabs[ids[0]], tabs[ids[1]]
                right = first['x'] + first['width']
                assert second['x'] < right
                y = first['y'] + first['height'] / 2
                d.op('pointer', event='click', x=(second['x'] + right) / 2, y=y)
                d.wait(0.18)
                assert d.window()['selectedTab'] == ids[0], 'selected tab owns the shared edge'
                d.op('pointer', event='click', x=right + 2, y=y)
                d.expect(lambda w: w['selectedTab'] == ids[1], 'click beyond edge selects neighbour')
        if not vertical:
            # Select a visible tab well before the end of a scrolled strip.
            # The 5 pt lift threshold is measured in window coordinates.
            bar = strip(d.window(), False)
            earlier = ids[-4]
            frame = next(t['rect'] for t in bar['tabs'] if t['id'] == earlier)
            x, y = frame['x'] + 16, frame['y'] + frame['height'] / 2
            assert bar['rect']['x'] <= x < bar['rect']['x'] + bar['rect']['width']
            # Revealing Close on a compressed tab must not shift its hit target.
            d.op('pointer', event='move', x=x, y=y)
            d.wait(0.16)
            hovered = strip(d.window(), False)
            current = next(t['rect'] for t in hovered['tabs'] if t['id'] == earlier)
            assert all(abs(current[k] - frame[k]) < 1 for k in ('x', 'width')), 'hover moved the tab'
            assert d.window()['selectedTab'] == ids[-1], 'hover changed the selection'
            d.op('pointer', event='down', x=x, y=y)
            try:
                d.expect(lambda w: w['selectedTab'] == earlier, 'mouse down selects the pressed tab')
                d.op('pointer', event='drag', x=x+3, y=y+2)
                d.wait(0.2)
                held = strip(d.window(), False)
                assert abs(held['clip']['x'] - bar['clip']['x']) < 1, 'held tab slipped before lift'
            finally:
                d.op('pointer', event='up', x=x+3, y=y+2)
            d.expect(lambda w: revealed(w, False, earlier) and [t['id'] for t in w['tabs']] == ids,
                     'a sub-threshold gesture selects without reordering')
            d.op('selectTab', tab=ids[-1])
            d.expect(lambda w: revealed(w, False, ids[-1]), 'reveal last tab after a held click')
        if vertical:
            before = strip(d.window(), True)['clip']['y']
            d.op('selectTab', tab=ids[-2])
            d.expect(lambda w: revealed(w, True, ids[-2]) and abs(strip(w, True)['clip']['y']-before)<1,
                     'the previous row is already visible and stays in place')
        # Keep a visible row in view across layout changes. The Windows
        # strip fixture also tests manual wheel movement before first layout.
        selected = ids[-2] if vertical else ids[-1]
        d.op('resize', width=760, height=455)
        d.expect(lambda w: revealed(w, vertical, selected), f'{style} preserves selection after shrinking')
        d.op('selectTab', tab=ids[0])
        d.expect(lambda w: revealed(w, vertical, ids[0]), f'{style} reveals the first tab again')
        d.op('resize', width=820, height=500)
        d.expect(lambda w: revealed(w, vertical, ids[0]), f'{style} keeps the first tab after widening')


@scenario('activity-panel', 'interaction')
def activity(d):
    """Show Activity from the toolbar action."""
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'], 'activity shown')
    d.shot('activity')


@scenario('tab-title-press', 'interaction')
def tab_title_press(d):
    """A title press can select, lift a tab, or dismiss Activity without moving its window."""
    d.op('tabStyle', value='above')
    first = d.window()['selectedTab']
    d.op('newTab')
    w = d.expect(lambda w: len(w['tabs']) == 2 and w['selectedTab'] != first, 'two tabs')
    second = w['selectedTab']
    strip = next(c for c in w['controls'] if c.get('kind') == 'NativeTabStripView' and not c.get('hidden'))
    rect = next(t['rect'] for t in strip['tabs'] if t['id'] == first)
    x, y = rect['x'] + rect['width'] / 2, rect['y'] + rect['height'] / 2
    d.op('pointer', event='move', x=x, y=y)
    close = next(c['rect'] for c in strip['closeTargets'] if c['id'] == first)
    gap = close['x'] - 1.5
    d.op('pointer', event='move', x=gap, y=y)
    d.op('pointer', event='down', x=gap, y=y)
    d.op('pointer', event='drag', x=gap - 24, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'idle' and win['selectedTab'] == second
             and win['screenFrame'] == w['screenFrame'], 'the margin before Close cannot lift a tab')
    d.op('pointer', event='up', x=gap - 24, y=y)
    d.expect(lambda win: [t['id'] for t in win['tabs']] == [first, second]
             and win['selectedTab'] == second, 'the margin cannot trigger Close or select the row')
    # The first column belongs to the title, even where the leading
    # inset for moving the window ends at the same coordinate.
    edge = rect['x']
    d.op('pointer', event='move', x=edge, y=y)
    d.op('pointer', event='down', x=edge, y=y)
    d.op('pointer', event='drag', x=edge + 3, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'pressed' and win['selectedTab'] == first
             and win['screenFrame'] == w['screenFrame'], 'leading edge presses the tab, not the caption')
    d.op('pointer', event='up', x=edge + 3, y=y)
    d.op('selectTab', tab=second)
    d.expect(lambda win: win['selectedTab'] == second and win['tabDrag']['phase'] == 'idle',
             'leading edge click finishes without a reorder')
    d.op('pointer', event='move', x=x, y=y)
    d.op('pointer', event='down', x=x, y=y, modifiers=['shift'])
    d.op('pointer', event='drag', x=x + 16, y=y)
    d.op('pointer', event='up', x=x + 16, y=y)
    d.expect(lambda win: win['selectedTab'] == second and win['tabDrag']['phase'] == 'idle'
             and win['screenFrame'] == w['screenFrame'], 'modified press leaves the tab and window in place')
    d.op('toggle', value='activity')
    d.expect(lambda win: win['activityVisible'], 'activity panel opens')
    d.op('pointer', event='down', x=x, y=y)
    d.expect(lambda win: not win['activityVisible'] and win['selectedTab'] == first,
             'pressing the title selects the tab while dismissing Activity')
    d.op('pointer', event='drag', x=x + 16, y=y + 72)
    d.expect(lambda win: win['tabDrag']['phase'] == 'idle' and win['screenFrame'] == w['screenFrame'],
             'the dismissing press cannot lift the tab or move the window')
    d.op('pointer', event='up', x=x + 16, y=y + 72)

    # Changing the toolbar invalidates the old strip geometry even though
    # both the selected tab and the tab order remain the same.
    before = d.window()['visibleTabButtons']
    d.op('pointer', event='down', x=x, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'pressed', 'title held during toolbar customization')
    d.op('toolbarMenuAction', value='activity')
    d.expect(lambda win: win['visibleTabButtons'] != before and win['tabDrag']['phase'] == 'idle',
             'reflow cancelled the pending drag')
    d.op('pointer', event='drag', x=x + 36, y=y)
    d.op('pointer', event='up', x=x + 36, y=y)
    d.op('toolbarMenuAction', value='activity')
    d.expect(lambda win: win['visibleTabButtons'] == before and win['selectedTab'] == first
             and [t['id'] for t in win['tabs']] == [first, second] and win['screenFrame'] == w['screenFrame'],
             'a stale press cannot reorder tabs or move the window')

    # Short motion still belongs to the original press. Escape cancels it
    # before the reorder starts, even if a later drag crosses the threshold.
    d.op('pointer', event='down', x=x, y=y)
    d.op('pointer', event='drag', x=x + 3, y=y + 3)
    d.expect(lambda win: win['tabDrag']['phase'] == 'pressed',
             'diagonal motion below five points does not lift a tab')
    d.key('escape')
    d.expect(lambda win: win['tabDrag']['phase'] == 'idle', 'Escape cancels a pending tab press')
    d.op('pointer', event='drag', x=x + 24, y=y)
    d.op('pointer', event='up', x=x + 24, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'idle' and win['screenFrame'] == w['screenFrame']
             and [t['id'] for t in win['tabs']] == [first, second],
             'a cancelled tab press cannot restart or move its window')

    d.op('pointer', event='down', x=x, y=y)
    d.op('pointer', event='drag', x=x + 3, y=y + 4)
    d.expect(lambda win: win['tabDrag']['phase'] == 'dragging' and not win['tabDrag']['detaching'],
             'exactly five points lifts the title within its strip')
    d.op('pointer', event='drag', x=edge - 1.5, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'dragging' and win['screenFrame'] == w['screenFrame'],
             'crossing the leading gap during tab drag keeps the window in place')
    tail = strip['rect']['x'] + strip['rect']['width'] - 8
    assert tail > max(t['rect']['x'] + t['rect']['width'] for t in strip['tabs'])
    d.op('pointer', event='drag', x=tail, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'dragging' and not win['tabDrag']['detaching']
             and win['screenFrame'] == w['screenFrame'],
             'unused width after the last tab stays inside the reorder strip')
    d.key('escape')
    d.op('pointer', event='up', x=tail, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'idle' and win['selectedTab'] == first
             and win['screenFrame'] == w['screenFrame'], 'Escape restores the selected tab in place')

    d.op('pointer', event='down', x=x, y=y)
    d.op('pointer', event='drag', x=x + 3, y=y)
    d.expect(lambda win: win['tabDrag']['phase'] == 'pressed', 'press held before a tab list change')
    d.op('newTab')
    changed = d.expect(lambda win: len(win['tabs']) == 3 and win['tabDrag']['phase'] == 'idle',
                       'a new tab invalidates the pending drag')
    d.op('pointer', event='drag', x=x + 80, y=y + 82)
    d.op('pointer', event='up', x=x + 80, y=y + 82)
    d.expect(lambda win: win['tabDrag']['phase'] == 'idle' and win['selectedTab'] == changed['selectedTab']
             and [t['id'] for t in win['tabs']] == [t['id'] for t in changed['tabs']]
             and win['screenFrame'] == w['screenFrame'],
             'motion from the old layout cannot lift or move a tab after the change')


@scenario('activity-panel-reports', 'interaction')
def activity_panel_reports(d):
    """The eye above the tabs groups live pane reports and preserves the foreground tab."""
    d.op('tabStyle', value='above')
    for state, app in (('done', 'Bundle'), ('error', 'Tests'), ('blocked:kind=permission', 'Review')):
        current = d.window()['selectedTab']
        d.type("sleep 1; printf '\\033]7501;state=" + state + ":app=" + app + "\\007'; sleep 3600\n")
        d.op('newTab')
        d.expect(lambda w: w['selectedTab'] != current, 'leave a reporting process in the background')
    foreground = d.window()['selectedTab']
    d.expect(lambda w: {r[0] for r in w['activityPanelRows']} >= {'Review', 'Tests', 'Bundle'},
             'all three process labels available')
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'] and w['selectedTab'] == foreground, 'popover retains foreground tab')
    d.shot('activity-panel-reports')
    d.op('toggle', value='activity')
    d.expect(lambda w: not w['activityVisible'] and w['selectedTab'] == foreground, 'dismiss without activating a row')

    d.op('find')
    d.type('retained')
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'], 'open Activity over a live Find query')
    d.key('j', ['command'])
    d.expect(lambda w: w['activityVisible'] and w['selectedTab'] == foreground,
             'an unbound shortcut keeps Activity open above Find')
    d.op('toggle', value='activity')
    d.expect(lambda w: not w['activityVisible'] and w['activeInput']['kind'] == 'find'
             and any(p['focused'] and p['searchQuery'] == 'retained' for p in w['panes']),
             'closing Activity returns to Find in the same pane')
    d.key('escape')

    # Change the priority of an existing process while the panel is open.
    reporter = foreground
    d.type("printf '\\033]7501;state=working:app=Compile\\007'; sleep 2; "
           "printf '\\033]7501;state=blocked:kind=permission:app=Approve\\007'; sleep 3600\n")
    d.op('newTab')
    foreground = d.expect(lambda w: 'Compile' in {r[0] for r in w['activityPanelRows']}
                          and w['selectedTab'] != foreground, 'background build visible')['selectedTab']
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'] and w['selectedTab'] == foreground
             and 'Approve' in {r[0] for r in w['activityPanelRows']}
             and 'Compile' not in {r[0] for r in w['activityPanelRows']}
             and not w['closeConfirmationVisible'], 'regrouping keeps the panel open and the terminal focused')
    d.op('toggle', value='activity')
    d.expect(lambda w: not w['activityVisible'], 'panel released its old row anchors')
    d.op('selectTab', tab=reporter)
    source = d.expect(lambda w: w['selectedTab'] == reporter, 'select reporting tab')
    pane = next(t['focused'] for t in source['tabs'] if t['id'] == reporter)
    d.op('toggle', value='paneMove:tab:' + foreground)
    d.expect(lambda w: all(t['id'] != reporter for t in w['tabs'])
             and any(t['id'] == foreground and pane in t['panes'] for t in w['tabs']),
             'the same reporting pane now belongs to another tab')
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'] and w['selectedTab'] == foreground
             and sum(r[0] == 'Approve' for r in w['activityPanelRows']) == 1,
             'the moved process appears once under the destination tab')
    d.op('toggle', value='activity')


@scenario('local-program-status', 'interaction')
def local_program_status(d):
    """One local terminal can show a build, tests and a nested review without duplicating the root."""
    d.op('tabStyle', value='above')
    first = d.window()['selectedTab']
    d.type("sleep 1; printf '\\033]7501;state=working:app=codex:progress=23:title=QnVpbGQ=\\007"
           "\\033]7501;state=working:id=verify:progress=36:title=VGVzdHM=\\007"
           "\\033]7501;state=blocked:id=verify/review:kind=permission:msg=UmV2aWV3IGNoYW5nZXM/:title=UmV2aWV3\\007'; "
           "read -r answer; printf '\\033]7501;state=clear:id=verify\\007"
           "\\033]7501;state=done:app=codex:title=QnVpbGQ=:msg=QWxsIGNoZWNrcyBwYXNzZWQ=\\007'; sleep 3600\n")
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first and len(w['activityPanelRows']) == 3
             and {row[0] for row in w['activityPanelRows']} == {'Build', 'Tests', 'Review'}
             and w['lastTerminalNotification'].get('body') == 'Review changes?', 'three records and a single review')
    d.shot('status-question')
    # A background preview can read child reports without taking input
    # away from the foreground shell or acknowledging the waiting process.
    current = d.window()['selectedTab']
    d.op('tabPreview', tab=first)
    d.expect(lambda w: w['selectedTab'] == current and len(w['activityPanelRows']) == 3
             and w['lastTerminalNotification'].get('body') == 'Review changes?',
             'preview leaves the active shell and all process reports intact')
    d.op('pointer', event='move', x=750, y=400)
    time.sleep(0.55)
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'], 'per-process list opened')
    d.shot('status-processes')
    d.op('toggle', value='activity')
    d.palette('Hide Each Process in Tabs')
    d.expect(lambda w: len(w['activityPanelRows']) == 1, 'one row for the tab')
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'], 'grouped list opened')
    d.shot('status-grouped')
    d.op('toggle', value='activity')
    d.palette('Show Each Process in Tabs')
    d.op('selectTab', tab=first)
    d.type('y\n')
    d.expect(lambda w: [r[0] for r in w['activityPanelRows']] == ['Build']
             and w['lastTerminalNotification'].get('body') == 'All checks passed', 'child subtree cleared')


@scenario('activity-sidebar', 'interaction')
def activity_sidebar(d):
    """Switch a sidebar between report priority and session order without moving focus."""
    d.op('tabStyle', value='left')
    d.op('toggle', value='activityPriority')
    d.expect(lambda w: w['sidebarShowsActivity'] and not w['sidebarActivityRows'], 'no reports yet')
    d.shot('activity-sidebar-empty')
    d.op('toggle', value='activity')
    for report in ('done:id=bundle', 'blocked:kind=permission:id=review:msg=QWxsb3cgY2hhbmdlcz8=', 'error:id=tests'):
        current = d.window()['selectedTab']
        d.type("sleep 1; printf '\\033]7501;state=" + report + ":app=probe\\007'; sleep 3600\n")
        d.op('newTab')
        d.expect(lambda w: w['selectedTab'] != current, 'leave the reporter in the background')
    selected = d.window()['selectedTab']
    d.op('toggle', value='activityPriority')
    d.expect(lambda w: [r[0] for r in w['sidebarActivityRows']] == ['blocked', 'error', 'done'],
             'waiting and failed reports precede completed work')
    d.shot('activity-sidebar-priority')
    d.op('hover', x=215, y=60)
    d.op('hover', value='exit', x=0, y=0)
    d.expect(lambda w: not w['shortcutTip'] and w['selectedTab'] == selected,
             'leaving a priority header clears its hover without changing the selected terminal')
    d.op('toggle', value='activitySession')
    d.expect(lambda w: [r[0] for r in w['sidebarActivityRows']] == ['done', 'blocked', 'error'],
             'session order follows the tabs')
    d.shot('activity-sidebar-session')
    d.op('tabStyle', value='above')
    d.expect(lambda w: w['tabStyle'] == 'above' and not w['activityShown'],
             'sidebar activity does not open the horizontal popover')
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityShown'], 'open the horizontal popover')
    d.op('toggle', value='activity')
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarShowsActivity']
             and [r[0] for r in w['sidebarActivityRows']] == ['done', 'blocked', 'error'],
             'the sidebar keeps session order after the popover closes')
    d.op('toggle', value='activity')
    d.expect(lambda w: not w['activityShown'] and w['selectedTab'] == selected, 'retain the idle tab')

    # A selected reporter appears in both branches. Reverse the animation
    # and verify that the temporary row never becomes a separate tab.
    d.op('animation', value='snappy')
    order = [t['id'] for t in d.window()['tabs']]
    d.op('selectTab', tab=order[1])
    d.expect(lambda w: w['selectedTab'] == order[1], 'select the blocked reporter')
    d.op('toggle', value='activityPriority')
    d.wait(0.1)
    d.op('toggle', value='activity')
    d.wait(0.4)
    d.expect(lambda w: not w['sidebarShowsActivity'] and w['selectedTab'] == order[1]
             and [t['id'] for t in w['tabs']] == order, 'reverse activity without moving the selected tab')
    d.op('animation', value='off')
    d.op('toggle', value='activitySession')
    def rows(w):
        return [row for control in w['controls']
                if control.get('kind') == 'NativeTabStripView' and not control.get('hidden')
                for row in control['tabs']]
    w = d.expect(lambda w: w['sidebarShowsActivity'] and len(rows(w)) == 3
                 and any(row['id'] == order[1] for row in rows(w)), 'idle tab has no activity row')
    rect = next(row['rect'] for row in rows(w) if row['id'] == order[1])
    x, y = rect['x'] + rect['width'] / 2, rect['y'] + rect['height'] / 2
    d.op('pointer', event='down', x=x, y=y)
    try:
        d.op('pointer', event='drag', x=x, y=y + 10)
        d.expect(lambda w: w['tabDrag']['phase'] == 'idle' and w['selectedTab'] == order[1],
                 'a partial session cannot start a reorder')
    finally:
        d.op('pointer', event='up', x=x, y=y + 10)
    d.expect(lambda w: [t['id'] for t in w['tabs']] == order, 'hidden tab retains its position')


@scenario('activity-badge', 'interaction')
def activity_badge(d):
    '''Local reports share one tab dot but count separately on the Dock.'''
    first = d.window()['selectedTab']
    d.type("sleep 1; printf '\\033]7501;state=done:id=build:app=probe\\007"
           "\\033]7501;state=error:id=test:app=probe\\007'; "
           "read -r answer; printf '\\033]7501;state=clear:id=build\\007"
           "\\033]7501;state=clear:id=test\\007'; sleep 3600\n")
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first and w['activityDockBadgeCount'] == 2
             and w['dockBadgeLabel'] == '2', 'two tasks on a single background tab')
    d.op('selectTab', tab=first)
    d.expect(lambda w: all(p['unseenStatusState'] == -1 for p in w['panes'])
             and w['dockBadgeLabel'] == '2', 'reading local reports keeps the Dock count')
    d.type('ok\n')
    d.expect(lambda w: w['activityDockBadgeCount'] == 0 and w['dockBadgeLabel'] == '',
             'clearing both reports removes the badge')


@scenario('unseen-report-dot', 'interaction')
def unseen_report_dot(d):
    """A Done report made out of view: the reference app's dot on the tab's tile and on the Activity eye."""
    d.op('tabStyle', value='left')
    first = d.window()['tabs'][0]['id']
    # The report comes once the second tab is in front; `sleep` goes on after it, so the first tab
    # is still titled "sleep" in both shots (a title that falls back to "bash" when a short sleep
    # ends raced the dark shot).
    d.type("sleep 1; printf '\\033]7501;state=done:id=regression:app=probe\\007'; sleep 3600\n")
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2 and w['selectedTab'] != first, 'second tab selected')
    d.expect(lambda w: any(p['unseenStatusState'] == 2 for p in w['panes']), 'the Done report is unseen')
    d.expect(lambda w: [p['title'] for p in w['panes'] if p['id'] in next(t for t in w['tabs'] if t['id'] == first)['panes']] == ['sleep'],
             'the first tab runs sleep')
    d.shot('unseen-dot-left')
    d.op('appearance', value='dark')
    d.shot('unseen-dot-left-dark')
    d.expect(lambda w: w['selectedTab'] != first and
             [p['unseenStatusState'] for p in w['panes'] if p['unseenStatusState'] != -1] == [2],
             'switching appearance preserves the background Done report')
    d.op('selectTab', tab=first)
    d.expect(lambda w: all(p['unseenStatusState'] == -1 for p in w['panes']), 'seen once shown')


@scenario('session-header-drag', 'interaction')
def session_header_drag(d):
    """A lateral swing leans the group. Escape keeps the drag active until release."""
    d.op('tabStyle', value='left')
    first = d.window()['workspaceName']
    d.op('tabMenuAction', tab=d.window()['selectedTab'], value='Mute Tab')
    d.expect(lambda w: w['tabs'][0]['muted'], 'show the mute glyph before moving its session')
    d.palette('New Session')

    def sidebar_rows(w):
        strip = next(c for c in w['controls'] if c.get('kind') == 'NativeTabStripView'
                     and c.get('vertical') and not c.get('hidden'))
        return sorted((entry['rect'] for entry in strip['tabs']), key=lambda r: r['y'])

    w = d.expect(lambda w: len(w['sessionNames']) == 2 and len(sidebar_rows(w)) == 2,
                 'one row in each session')
    second = w['workspaceName']
    assert w['sessionNames'] == [first, second]
    top, bottom = sidebar_rows(w)
    x, y = top['x'] + 54, top['y'] - 14
    end = y + bottom['y'] - top['y']
    # Only the name can reorder a session. Keep the button strip and
    # modified presses out of the reorder controller.
    for start_x, modifiers in [(top['x'] + top['width'] - 22, []), (x, ['shift'])]:
        d.op('pointer', event='down', x=start_x, y=y, modifiers=modifiers)
        try:
            d.op('pointer', event='drag', x=start_x, y=end, modifiers=modifiers)
            assert not d.window()['sessionDragLifted']
        finally:
            d.op('pointer', event='up', x=start_x, y=end, modifiers=modifiers)
    d.expect(lambda w: w['sessionNames'] == [first, second] and len(sidebar_rows(w)) == 2
             and w['workspaceName'] == second, 'button and modified drags leave both groups alone')
    d.op('pointer', event='click', x=x, y=y)
    d.wait(.07)
    d.op('pointer', event='click', x=x, y=y)
    d.wait(.6)
    d.expect(lambda w: len(sidebar_rows(w)) == 2 and w['workspaceName'] == second
             and abs(sidebar_rows(w)[1]['y'] - bottom['y']) < 1,
             'a second click during collapse returns the lower group to its original position')
    d.op('pointer', event='down', x=x, y=y)
    try:
        d.op('pointer', event='drag', x=x+2, y=y+2)
        assert not d.window()['sessionDragLifted']
        d.op('pointer', event='drag', x=x, y=end)
        d.expect(lambda w: w['sessionDragLifted'], 'session lifted')
        d.op('pointer', event='drag', x=x+94, y=end)
        d.expect(lambda w: 0 < w['sessionDragTilt'] <= 3, 'rightward lean')
        d.expect(lambda w: w['sessionDragTilt'] == 0 and w['sessionDragLifted'], 'level while held')
        d.op('pointer', event='drag', x=x-24, y=end)
        d.expect(lambda w: -3 <= w['sessionDragTilt'] < 0 and w['sessionDragLifted'],
                 'the muted session tilts left when the pointer reverses')
        d.expect(lambda w: w['sessionDragTilt'] == 0 and w['sessionDragLifted'],
                 'the same drag returns to level after the reverse swing')
        d.key('escape')
        d.expect(lambda w: w['sessionDragLifted'], 'Escape does not end a session drag')
    finally:
        d.op('pointer', event='up', x=x-24, y=end)
    d.expect(lambda w: not w['sessionDragLifted'] and w['sessionNames'] == [second, first]
             and w['workspaceName'] == second, 'release reorders without changing focus')
    d.op('pointer', event='click', x=x, y=bottom['y'] + bottom['height'] / 2)
    d.expect(lambda w: w['workspaceName'] == first and w['tabs'][0]['muted'],
             'the moved session keeps its muted tab')


@scenario('session-header-actions', 'interaction')
def session_header_actions(d):
    """Rename and move a background group, retaining terminal focus until a new tab is created."""
    d.op('tabStyle', value='left')
    first = d.window()['workspaceName']
    d.palette('New Session')
    second = d.expect(lambda w: len(w['sessionNames']) == 2 and w['workspaceName'] != first,
                      'second session is current')['workspaceName']
    d.op('sessionHeaderAction', value=first, action='Rename Session…')
    d.expect(lambda w: w['activeInput']['kind'] == 'sessionRename', 'the background header edits inline')
    # The header elides the middle, while actions must still identify the full name.
    renamed = 'Archive 项目 · continuous integration and deployment · release-08'
    d.type(renamed)
    d.key('return')
    d.expect(lambda w: w['workspaceName'] == second and w['sessionNames'] == [renamed, second]
             and w['activeInput']['kind'] == 'terminal', 'inline rename returns focus')
    d.op('find')
    d.type('retained')
    for key in ('escape', 'return'):
        d.op('sessionHeaderAction', value=renamed, action='Rename Session…')
        d.expect(lambda w: w['activeInput']['kind'] == 'sessionRename', 'rename while Find is open')
        if key == 'escape':
            d.type('Discarded')
        d.key(key)
        d.expect(lambda w: w['sessionNames'] == [renamed, second]
                 and w['activeInput']['kind'] == 'find'
                 and any(p['focused'] and p['searchQuery'] == 'retained' for p in w['panes']),
                 'return to the same Find query after rename with ' + key)
    d.key('escape')
    d.op('sessionHeaderAction', value=renamed, action='Move Session Down')
    d.expect(lambda w: w['workspaceName'] == second and w['sessionNames'] == [second, renamed],
             'moving the background session preserves selection')
    d.op('sessionHeaderAction', value=renamed, action='New Tab in Session')
    d.expect(lambda w: w['workspaceName'] == renamed and len(w['tabs']) == 2, 'tab opens in target session')


@scenario('close-background-session', 'interaction')
def close_background_session(d):
    """Closing a different group leaves the current terminal ready for input."""
    d.op('tabStyle', value='left')
    first = d.window()['workspaceName']
    d.palette('New Session')
    current = d.expect(lambda w: len(w['sessionNames']) == 2 and w['workspaceName'] != first,
                       'new session active')
    d.op('sessionHeaderAction', value=first, action='Close Session')
    d.expect(lambda w: w['sessionNames'] == [current['workspaceName']]
             and w['selectedTab'] == current['selectedTab'] and w['activeInput']['kind'] == 'terminal',
             'only the background session closed')
    d.type('echo retained-$((7*8))\n')
    d.expect(lambda w: 'retained-56' in json.dumps(w['panes']), 'foreground shell accepted input')
    d.shot('close-background-closed')

    d.palette('New Session')
    second = d.expect(lambda w: len(w['sessionNames']) == 2, 'second group')['workspaceName']
    d.palette('New Session')
    third = d.expect(lambda w: len(w['sessionNames']) == 3, 'third group')['workspaceName']
    d.op('sessionHeaderAction', value=third, action='Move Session Up')
    d.expect(lambda w: w['sessionNames'] == [current['workspaceName'], third, second]
             and w['workspaceName'] == third, 'active session moved to the middle')
    d.op('sessionHeaderAction', value=third, action='Close Session')
    d.expect(lambda w: w['sessionNames'] == [current['workspaceName'], second]
             and w['workspaceName'] == second, 'the next session fills the vacated slot')
    d.op('find')
    d.type('retained')
    d.expect(lambda w: w['activeInput']['kind'] == 'find'
             and any(p['focused'] and p['searchQuery'] == 'retained' for p in w['panes']),
             'Find active before closing another session')
    d.op('sessionHeaderAction', value=current['workspaceName'], action='Close Session')
    d.expect(lambda w: w['sessionNames'] == [second] and w['activeInput']['kind'] == 'find',
             'a background close leaves Find focused')
    d.type('-query')
    d.expect(lambda w: any(p['focused'] and p['searchQuery'] == 'retained-query' for p in w['panes']),
             'the next text lands at the existing Find cursor')
    # A session disappearing restores the next pane's Find editor. Windows
    # visual_offline also drives this transition on a remote host disconnect.
    d.palette('New Session')
    temporary = d.expect(lambda w: len(w['sessionNames']) == 2 and w['workspaceName'] != second,
                         'another session is foreground')['workspaceName']
    d.op('sessionHeaderAction', value=temporary, action='Close Session')
    d.expect(lambda w: w['sessionNames'] == [second] and w['activeInput']['kind'] == 'find'
             and any(p['focused'] and p['searchQuery'] == 'retained-query'
                     and p.get('searchSelection') == {'location': 0, 'length': len('retained-query')}
                     for p in w['panes']),
             'returning to the remaining session selects its preserved Find query')
    d.key('escape')


@scenario('toolbar-buttons', 'interaction')
def toolbar_buttons(d):
    """Hide every button, then restore through the background menu in each tab style."""
    order = ['activity', 'commandPalette', 'newTab']
    for style in ('left', 'right', 'above'):
        d.op('tabStyle', value=style)
        d.op('hover', value='exit', x=0, y=0)
        d.wait(0.3)
        d.shot('toolbar-symbols-' + style)
        for button in order + order[::-1]:
            before = d.window()['visibleTabButtons']
            expected = [b for b in order if (b in before) != (b == button)]
            d.op('toolbarMenuAction', value=button)
            d.expect(lambda w: w['visibleTabButtons'] == expected, f'{style} toggle {button}')


@scenario('tab-menu-target', 'interaction')
def tab_menu_target(d):
    """The tab strip's menu acts on its original tab without changing selection."""
    d.op('tabStyle', value='above')
    first = d.window()['selectedTab']
    d.op('newTab')
    second = d.expect(lambda w: len(w['tabs']) == 2 and w['selectedTab'] != first,
                      'second tab selected')['selectedTab']
    d.op('toggle', value='activity')
    d.expect(lambda w: w['activityVisible'] and w['selectedTab'] == second,
             'Activity is open over the foreground tab')
    d.op('tabMenuAction', tab=first, value='Mute Tab')
    d.expect(lambda w: not w['activityVisible'] and w['selectedTab'] == second
             and [t['muted'] for t in w['tabs']] == [True, False],
             'the context click dismissed Activity and muted only the background tab')
    d.op('tabMenuAction', tab=first, value='Move Tab Right')
    d.expect(lambda w: [t['id'] for t in w['tabs']] == [second, first] and w['tabs'][1]['muted']
             and w['selectedTab'] == second, 'mute follows the tab to the right')
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarVisible'], 'sidebar shown')
    d.op('tabMenuAction', tab=first, value='Move Tab Up')
    d.op('tabMenuAction', tab=first, value='Unmute Tab')
    d.expect(lambda w: [t['id'] for t in w['tabs']] == [first, second] and not any(t['muted'] for t in w['tabs'])
             and w['selectedTab'] == second, 'original order restored without stealing focus')

    d.op('find')
    d.type('find-one')
    current = d.expect(lambda w: w['activeInput']['kind'] == 'find'
                       and any(p['focused'] and p['searchQuery'] == 'find-one' for p in w['panes']),
                       'the selected tab has a live Find cursor')
    strip = next(c for c in current['controls'] if c.get('kind') == 'NativeTabStripView'
                 and c.get('vertical') and not c.get('hidden'))
    rect = next(t['rect'] for t in strip['tabs'] if t['id'] == second)
    x, y = rect['x'] + rect['width'] / 2, rect['y'] + rect['height'] / 2
    for event in ('move', 'down', 'up'):
        d.op('pointer', event=event, x=x, y=y)
    d.type('-two')
    d.expect(lambda w: w['activeInput']['kind'] == 'find' and w['selectedTab'] == second
             and any(p['focused'] and p['searchQuery'] == 'find-one-two' for p in w['panes']),
             'pressing the current title preserves the insertion point')
    d.op('pointer', event='down', x=x, y=y)
    d.expect(lambda w: w['tabDrag']['phase'] == 'pressed' and w['tabDrag']['tab'] == second,
             'selected title captures the press while Find retains focus')
    d.key('escape')
    d.op('pointer', event='up', x=x, y=y + 10)
    d.expect(lambda w: w['tabDrag']['phase'] == 'idle' and w['selectedTab'] == second
             and [t['id'] for t in w['tabs']] == [first, second]
             and w['activeInput']['kind'] == 'find', 'cancel does not dismiss Find or reorder tabs')
    d.type('-three')
    d.expect(lambda w: any(p['focused'] and p['searchQuery'] == 'find-one-two-three'
                           for p in w['panes']), 'Find still receives typing after the cancelled press')
    d.key('escape')


@scenario('close-middle-tab', 'interaction')
def close_middle_tab(d):
    """Closing the final terminal in a tab selects its next neighbour, then its previous one."""
    first = d.window()['selectedTab']
    d.op('newTab')
    middle = d.expect(lambda w: len(w['tabs']) == 2, 'second tab opened')['selectedTab']
    d.op('newTab')
    last = d.expect(lambda w: len(w['tabs']) == 3, 'third tab opened')['selectedTab']
    d.op('selectTab', tab=middle)
    d.expect(lambda w: w['selectedTab'] == middle, 'middle tab selected')
    d.op('closePane')
    d.expect(lambda w: [t['id'] for t in w['tabs']] == [first, last] and w['selectedTab'] == last,
             'the tab to the right takes the vacated slot')
    d.op('closePane')
    d.expect(lambda w: len(w['tabs']) == 1 and w['selectedTab'] == first,
             'closing the last tab in the strip selects its predecessor')


@scenario('server-focus', 'interaction')
def server_focus(d):
    """An explicit server focus selects a background tab or a specific terminal inside it."""
    d.op('split', axis='columns')
    split = d.expect(lambda w: len(w['tabs'][0]['panes']) == 2, 'two terminals')['tabs'][0]
    other = next(pid for pid in split['panes'] if pid != split['focused'])
    d.op('newTab')
    second = d.expect(lambda w: w['selectedTab'] != split['id'], 'second tab selected')['selectedTab']
    d.op('serverFocus', tab=split['id'], pane=other)
    d.expect(lambda w: w['selectedTab'] == split['id'] and w['tabs'][0]['focused'] == other,
             'block request selects the correct pane of the background tab')
    d.op('serverFocus', tab=second)
    d.expect(lambda w: w['selectedTab'] == second, 'window request selects the second tab')
    d.expect(lambda w: sum(bool(p['responder']) for p in w['panes']) == 1
             and any(p['focused'] and p['responder'] for p in w['panes']),
             'the newly selected terminal alone owns keyboard input')
    d.op('find')
    d.type('retained')
    d.op('serverFocus', tab=split['id'])
    d.expect(lambda w: w['selectedTab'] == split['id'] and w['activeInput']['kind'] == 'terminal',
             'leaving Find by server focus routes input to the destination terminal')
    d.op('serverFocus', tab=second)
    d.expect(lambda w: w['selectedTab'] == second and w['activeInput']['kind'] == 'find'
             and any(p['focused'] and p['searchQuery'] == 'retained' for p in w['panes']),
             'returning by server focus restores the pane search')
    d.key('escape')
    d.op('serverFocus', tab=split['id'])
    d.expect(lambda w: w['selectedTab'] == split['id'] and w['tabs'][0]['focused'] == other,
             'window request preserves the previous terminal selection')
    d.op('zoom')
    d.expect(lambda w: w['zoomed'] == other and len(w['tabs'][0]['panes']) == 2,
             'zoom displays the requested terminal and retains the other one')
    d.op('serverFocus', tab=split['id'], pane=other)
    d.expect(lambda w: w['zoomed'] == other, 'a repeat server focus keeps the same pane zoomed')
    d.op('zoom')
    d.expect(lambda w: not w['zoomed'] and w['tabs'][0]['focused'] == other,
             'restoring the split keeps the requested terminal focused')
    d.op('closePane')
    d.expect(lambda w: w['selectedTab'] == split['id']
             and w['tabs'][0]['panes'] == [split['focused']]
             and w['tabs'][0]['focused'] == split['focused'],
             'closing the focused pane returns input to the remaining terminal')
    d.op('serverFocus', tab=second)
    d.expect(lambda w: w['selectedTab'] == second, 'select the single-pane tab')
    d.op('closePane')
    d.expect(lambda w: len(w['tabs']) == 1 and w['selectedTab'] == split['id']
             and w['tabs'][0]['focused'] == split['focused'],
             'closing the selected tab returns to the original terminal')


@scenario('tab-preview-selection', 'interaction')
def tab_preview_selection(d):
    """Inspect a background split without switching tabs, then choose its other pane."""
    d.op('tabStyle', value='left')
    d.op('split', axis='columns')
    w = d.expect(lambda w: len(w['tabs'][0]['panes']) == 2, 'two preview rows')
    split = w['tabs'][0]
    # Use a caption that needs more than half a row next to a short status.
    # Windows also supplies a short OSC title with a long path in the other row.
    caption = 'Package release artifacts for QA'
    d.palette('Rename Pane')
    d.set_query(caption)
    d.key('return')
    d.expect(lambda w: any(p['id'] == split['focused'] and p['displayTitle'] == caption
                           for p in w['panes']), 'long pane title before preview')
    other = next(pid for pid in split['panes'] if pid != split['focused'])
    d.op('newTab')
    w = d.expect(lambda w: w['selectedTab'] != split['id'] and any(
        c.get('kind') == 'NativeTabStripView' and c.get('vertical') and not c.get('hidden')
        and len(c['tabs']) == 2 for c in w['controls']), 'background split in sidebar')
    current = w['selectedTab']
    assert w['previewEdge'] == {'left': 234, 'top': 716, 'bottom': 846, 'flushBottom': 792}
    # Native synthetic events do not move NSEvent.mouseLocation. Check
    # that the close slot follows the real sidebar before opening the card.
    def close_x(state):
        strip = next(c for c in state['controls'] if c.get('kind') == 'NativeTabStripView'
                     and c.get('vertical') and not c.get('hidden'))
        return next((t['rect']['x'] for t in strip['closeTargets'] if t['id'] == split['id']), None)

    w = d.expect(lambda w: close_x(w) is not None, 'background close slot measured')
    original, start = w['sidebarWidth'], close_x(w)
    for width in (208, original):
        edge = next(c['rect'] for c in w['controls'] if c.get('kind') == 'SidebarResizeView'
                    and not c.get('hidden'))
        y = edge['y'] + edge['height'] / 2
        d.op('pointer', event='down', x=edge['x'] + edge['width'] / 2, y=y)
        try:
            d.op('pointer', event='drag', x=width, y=y)
        finally:
            d.op('pointer', event='up', x=width, y=y)
        w = d.expect(lambda w: w['sidebarWidth'] == width and w['selectedTab'] == current
                     and close_x(w) is not None and abs(close_x(w) - start - width + original) < 1,
                     'sidebar width moves the close slot without changing the selection')
    strip = next(c for c in w['controls'] if c.get('kind') == 'NativeTabStripView'
                 and c.get('vertical') and not c.get('hidden'))
    close = next(t['rect'] for t in strip['closeTargets'] if t['id'] == split['id'])
    assert abs(close['width'] - 22) < 0.5 and abs(close['height'] - 22) < 0.5, close
    d.op('pointer', event='move', x=close['x'] + 0.5, y=close['y'] + close['height'] / 2)
    time.sleep(0.9)
    d.expect(lambda w: w['selectedTab'] == current and w['tabs'][0]['focused'] == split['focused'],
             'dwelling on the outer edge of the close target preserves selection and focus')
    d.op('pointer', event='move', x=750, y=400)
    def preview_tab(state):
        return next(c['previewTab'] for c in state['controls'] if c.get('kind') == 'NativeTabStripView'
                    and c.get('vertical') and not c.get('hidden'))

    for action in ('key', 'click'):
        d.op('tabPreview', tab=split['id'])
        d.expect(lambda w: preview_tab(w) == split['id'], 'preview shown before ' + action)
        if action == 'key':
            d.key('escape')
        else:
            d.op('pointer', event='click', x=750, y=400)
        d.expect(lambda w: not preview_tab(w) and w['selectedTab'] == current
                 and w['tabs'][0]['focused'] == split['focused'],
                 action + ' dismisses preview without selecting the background split')
    d.op('tabPreview', tab=split['id'])
    d.expect(lambda w: w['selectedTab'] == current and w['tabs'][0]['focused'] == split['focused'],
             'previewing a background split preserves selection')
    # Drive NativeTabStripView's mouseMoved path twice. The second exit
    # during the 330 ms linger must not move focus or revive the card.
    d.op('pointer', event='move', x=750, y=400)
    d.expect(lambda w: w['selectedTab'] == current and w['tabs'][0]['focused'] == split['focused'],
             'leaving a preview during linger keeps focus in the foreground tab')
    d.op('pointer', event='move', x=755, y=400)
    time.sleep(0.45)
    # AppKit clears presentedTabID when the fade starts. The Windows
    # preview fixture also enters another tab during those final 100 ms.
    d.expect(lambda w: not preview_tab(w) and w['selectedTab'] == current
             and w['tabs'][0]['focused'] == split['focused'],
             'the outgoing card is retired without moving focus after the fade')
    d.op('tabPreview', tab=split['id'])
    d.op('tabPreview', tab=split['id'], pane=other)
    d.expect(lambda w: w['selectedTab'] == split['id'] and w['tabs'][0]['focused'] == other,
             'preview row activates the matching pane and tab')
    d.expect(lambda w: any(p['id'] == split['focused'] and p['displayTitle'] == caption
                           for p in w['panes']), 'selecting the other preview row preserves the caption')
    d.op('zoom', pane=other)
    w = d.expect(lambda w: w['zoomed'] == other, 'zoom the selected preview pane')
    strip = next(c for c in w['controls'] if c.get('kind') == 'NativeTabStripView'
                 and c.get('vertical') and not c.get('hidden'))
    frame = next(t['rect'] for t in strip['tabs'] if t['id'] == split['id'])
    d.op('pointer', event='click', x=frame['x'] + 60, y=frame['y'] + frame['height'] / 2)
    d.expect(lambda w: w['zoomed'] == other, 'pressing the current title preserves zoom')
    d.op('tabPreview', tab=split['id'])
    d.op('tabPreview', tab=split['id'], pane=other)
    d.expect(lambda w: not w.get('zoomed') and w['tabs'][0]['focused'] == other,
             'selecting the zoomed pane via the card restores the full split')


@scenario('agent-alert-settle', 'interaction')
def agent_alert_settle(d):
    """A transient startup question is replaced by one stable failure, without stealing focus."""
    start = d.window()
    original = start['selectedTab']
    count = start['notificationRequestCount']
    sounds = start['activitySoundRequestCount']
    d.type("sleep 1; printf '\\033]7501;state=blocked:kind=auth:app=probe\\007'; "
           "sleep 0.06; printf '\\033]7501;state=idle:app=probe\\007'; "
           "sleep 0.6; printf '\\033]7501;state=error:app=probe:msg=QnVpbGQgZmFpbGVk\\007'; sleep 3600\n")
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != original, 'left the reporting tab')
    d.expect(lambda w: w['notificationRequestCount'] == count + 1
             and w['lastTerminalNotification']['body'] == 'Build failed', 'only the stable failure notified')
    d.wait(0.45)
    w = d.window()
    assert w['selectedTab'] != original and w['activeInput']['kind'] == 'terminal'
    assert w['notificationRequestCount'] == count + 1 and w['activitySoundRequestCount'] == sounds + 1


@scenario('tab-attention', 'interaction')
def tab_attention(d):
    """Show a question and a failure out of view, then read them independently."""
    d.op('tabStyle', value='left')
    first = d.window()['selectedTab']
    d.type("sleep 1; printf '\\033]7501;state=blocked:kind=permission:id=review:app=probe:msg=QWxsb3cgY2hhbmdlcz8=\\007'; sleep 3600\n")
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first, 'leave the waiting tab')
    second = d.window()['selectedTab']
    d.type("sleep 1; printf '\\033]7501;state=error:id=tests:app=probe\\007'; sleep 3600\n")
    d.op('newTab')
    d.expect(lambda w: {3, 4}.issubset({p['unseenStatusState'] for p in w['panes']}),
             'waiting and failed tabs each retain their unread report')
    # Changing the caption width must not acknowledge the background question.
    foreground = d.window()['selectedTab']
    for style in ('above', 'left'):
        d.op('tabStyle', value=style)
        d.expect(lambda w: w['tabStyle'] == style and w['selectedTab'] == foreground
                 and {3, 4}.issubset({p['unseenStatusState'] for p in w['panes']}),
                 'caption reflow keeps both background reports unread')
    d.op('selectTab', tab=first)
    d.expect(lambda w: [p['unseenStatusState'] for p in w['panes'] if p['unseenStatusState'] != -1] == [4],
             'only the error remains unread')
    d.op('tabStyle', value='above')
    d.op('selectTab', tab=second)
    d.expect(lambda w: all(p['unseenStatusState'] == -1 for p in w['panes']), 'failure read')


@scenario('activity-split-rollup', 'interaction')
def activity_split_rollup(d):
    """fugue-server activity (D2): a split whose focused shell is done while its agent works shows
    the agent's working dots on the tab row, and the shell's unseen done as the tile's dot."""
    d.op('tabStyle', value='left')
    d.type("printf '\\033]7501;state=working:app=claude-code\\007'\n")
    d.op('split', axis='columns')
    d.type("printf '\\033]7501;state=done:id=job:app=make\\007'\n")
    d.op('newTab')
    d.expect(lambda w: not any(p['usesServerActivity'] for p in w['panes'])
             or (any(p['activityPhase'] == 'working' for p in w['panes'])
                 and any(p['activityPhase'] == 'done' for p in w['panes'])), 'the agent works, the shell is done')
    d.shot('activity-split-rollup')


@scenario('session-switcher', 'interaction')
def session_switcher(d):
    """The session switcher popup (⌘K)."""
    # Transparent ends of the 34 pt title capsule belong to the caption.
    d.op('tabStyle', value='above')
    current = d.window()['workspaceName']
    d.op('pointer', event='click', x=87, y=34)
    d.expect(lambda w: not w['sessionSwitcherVisible'] and w['workspaceName'] == current,
             'the transparent lower corner leaves the session picker closed')
    d.op('pointer', event='click', x=123, y=22)
    d.expect(lambda w: w['sessionSwitcherVisible'] and w['workspaceName'] == current,
             'the session name opens its anchored popover')
    d.wait(0.3)
    d.shot('session-switcher')
    # Windows also holds a real server reply while changing the selected
    # tab, then creates named sessions and relays into a background tab.
    # A press on the footer must end on that same button.
    names = d.window()['sessionNames']
    d.op('pointer', event='down', x=105, y=148)
    d.op('pointer', event='drag', x=105, y=111)
    d.op('pointer', event='up', x=105, y=111)
    d.expect(lambda w: w['sessionSwitcherVisible'] and w['sessionNames'] == names
             and w['workspaceName'] == current, 'releasing on the current row cancels creation')
    d.type(current[:3])
    d.key('down')
    d.wait(0.25)
    d.shot('session-create')
    d.key('escape')
    d.expect(lambda w: w['sessionSwitcherVisible'], 'clear the session query first')
    d.key('escape')
    d.expect(lambda w: not w['sessionSwitcherVisible'], 'dismiss the session popover')
    d.op('toggle', value='sessionSwitcher')
    d.wait(0.25)
    d.key('return')
    d.expect(lambda w: not w['sessionSwitcherVisible'] and w['workspaceName'] == current,
             'reopening resets the selection without creating a session')


@scenario('session-switcher-sidebar', 'interaction')
def session_switcher_sidebar(d):
    """Create a partial match, wrap from the current session and clear before dismissing."""
    d.op('tabStyle', value='left')
    initial = d.window()
    first = initial['workspaceName']
    cwd = next(p['cwd'] for p in initial['panes'] if p['focused'])
    partial = first[:-1]
    assert partial and partial != first
    d.op('toggle', value='sessionSwitcher')
    d.expect(lambda w: w['sessionSwitcherVisible'], 'sidebar session picker')
    d.wait(0.25)
    d.type(partial)
    d.key('down')
    d.key('return')
    d.expect(lambda w: not w['sessionSwitcherVisible'] and w['workspaceName'] == partial
             and first in w['sessionNames'] and w['sessionNames'].count(partial) == 1
             and any(p['focused'] and p['cwd'] == cwd for p in w['panes']),
             'create one named session in the current pane directory despite a partial match')
    d.op('tabStyle', value='right')
    d.op('toggle', value='sessionSwitcher')
    d.wait(0.25)
    d.key('down')
    d.key('return')
    d.expect(lambda w: not w['sessionSwitcherVisible'] and w['workspaceName'] == first, 'wrap to first session')
    d.op('toggle', value='sessionSwitcher')
    d.wait(0.25)
    d.type('quasar')
    d.key('escape')
    d.wait(0.2)
    d.expect(lambda w: w['sessionSwitcherVisible'], 'Escape clears the query')
    d.key('escape')
    d.expect(lambda w: not w['sessionSwitcherVisible'], 'second Escape dismisses the picker')
    d.op('toggle', value='sessionSwitcher')
    d.wait(0.25)
    d.type('Café')
    d.key('return')
    d.expect(lambda w: w['workspaceName'] == 'Café', 'create named session with a composed accent')
    expected = d.window()['sessionNames']
    d.op('toggle', value='sessionSwitcher')
    d.wait(0.25)
    d.type('CAFE\u0301')
    d.key('down')
    d.key('return')
    d.expect(lambda w: not w['sessionSwitcherVisible'] and w['workspaceName'] == 'Café'
             and w['sessionNames'] == expected, 'equivalent spelling selects the existing session')


@scenario('palette-outside-input', 'interaction')
def palette_outside_input(d):
    '''One sidebar press dismisses the transient panel and selects the underlying shell.'''
    d.op('tabStyle', value='left')
    first = d.window()['selectedTab']
    d.op('newTab')
    w = d.expect(lambda w: len(w['tabs']) == 2 and w['selectedTab'] != first, 'two shell tabs')
    second = w['selectedTab']
    for panel, target in [('palette', first), ('sessionSwitcher', second)]:
        d.op('toggle', value=panel)
        def visible(w):
            return w['palette']['visible'] if panel == 'palette' else w['sessionSwitcherVisible']
        d.expect(visible, panel)
        d.wait(0.25)
        strip = next(c for c in d.window()['controls'] if c.get('kind') == 'NativeTabStripView'
                     and c.get('vertical') and not c.get('hidden'))
        rect = next(t['rect'] for t in strip['tabs'] if t['id'] == target)
        x, y = rect['x'] + rect['width'] / 2, rect['y'] + rect['height'] / 2
        d.op('pointer', event='down', x=x, y=y)
        try:
            d.expect(lambda w: not visible(w), 'outside press dismisses ' + panel)
        finally:
            d.op('pointer', event='up', x=x, y=y)
        d.expect(lambda w: w['selectedTab'] == target and any(p['responder'] for p in w['panes']),
                 'the same click selects the tab and restores terminal focus')


@scenario('find-bar', 'interaction')
def find_bar(d):
    """Find in the focused pane."""
    d.expect(lambda w: w['panes'][0]['responder'], 'terminal begins with keyboard focus')
    d.op('find')
    d.expect(lambda w: w['panes'][0]['searchOpen'] and not w['panes'][0]['responder'],
             'Find takes keyboard focus without changing the selected pane')
    d.wait(0.3)
    d.shot('find-bar')
    d.key('escape')
    d.expect(lambda w: not w['panes'][0]['searchOpen'] and w['panes'][0]['responder'],
             'closing Find returns keyboard focus to the terminal')
    # Keep the literal needle out of the echoed command.
    d.type("printf 'Fugue%s\\n' 42 42 42\n")
    d.op('find')
    d.type('fugue42')
    d.expect(lambda w: w['panes'][0]['searchTotal'] == 3
             and w['panes'][0].get('searchSelected') == 0, 'newest match selected')
    # Dragging from Next onto Done activates neither action.
    d.op('pointer', event='down', x=1226, y=107)
    d.op('pointer', event='drag', x=1248, y=107)
    d.op('pointer', event='up', x=1248, y=107)
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 0 and w['panes'][0]['searchOpen'],
             'crossing from Next to Done keeps the selection and the Find field')
    # A release with no matching press cannot advance the active result.
    d.op('pointer', event='up', x=1226, y=107)
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 0 and w['panes'][0]['searchOpen'],
             'orphan release on Find Next leaves the search unchanged')
    d.key('g', ['command'])
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 1, 'Edit > Find > Find Next')
    d.open_palette()
    d.key('g', ['command', 'shift'])
    d.expect(lambda w: w['palette']['subpage'] == 'Go to Directory'
             and w['panes'][0].get('searchSelected') == 1,
             'Go to Directory takes priority over Find behind the palette')
    d.key('escape')
    d.key('escape')
    d.key('g', ['command'])
    d.expect(lambda w: not w['palette']['visible'] and w['activeInput']['kind'] == 'find'
             and w['panes'][0].get('searchSelected') == 2
             and w['panes'][0].get('searchSelection') == {'location': 0, 'length': 7},
             'Find Next dismisses the palette and restores the selected query')
    d.key('g', ['command', 'shift'])
    d.key('g', ['command', 'shift'])
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 0,
             'Find Previous navigates the restored query')
    d.op('find')
    d.key('g', ['command', 'shift'])
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 2,
             'Find Previous works immediately after refocusing the same query')
    d.key('g', ['command'])
    d.key('return', ['shift'])
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 2, 'previous wraps to oldest')
    d.key('return')
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 0, 'next wraps to newest')
    d.op('find')
    d.expect(lambda w: w['panes'][0].get('searchSelection') == {'location': 0, 'length': 7},
             'refocus selects the query')
    d.type('zzqx')
    d.expect(lambda w: w['panes'][0]['searchQuery'] == 'zzqx'
             and not w['panes'][0]['searchTotal'], 'replacement has no matches')
    d.key('escape')
    d.expect(lambda w: not w['panes'][0]['searchOpen']
             and not w['panes'][0]['searchQuery'], 'close clears search')



@scenario('find-tab-input', 'interaction')
def find_tab_input(d):
    """Returning to a pane with Find open selects that pane's query."""
    first = d.window()['selectedTab']
    d.op('find')
    d.type('界面')
    d.op('newTab')
    second = d.expect(lambda w: w['selectedTab'] != first, 'switch to a clean terminal')['selectedTab']
    d.op('find')
    d.type('ABC')
    for tab, text, shot in ((first, '界面', 'focus-find-first'), (second, 'ABC', 'focus-find-last')):
        d.op('selectTab', tab=tab)
        def selected(w):
            pane = next((p for p in w['panes'] if p['focused']), None)
            return (w['selectedTab'] == tab and pane and pane['searchOpen']
                    and pane['searchQuery'] == text and not pane['responder']
                    and pane.get('searchSelection') == {'location': 0, 'length': len(text)})
        d.expect(selected, 'select the original query on tab navigation')
        d.shot(shot)
    d.type('x')
    d.expect(lambda w: any(p['focused'] and p['searchQuery'] == 'x' for p in w['panes']),
             'keyboard input replaces the query without going to the shell')
    # The Windows fixture also injects a late composition result between
    # closing the editor and the first terminal key, before the next paint.
    d.key('escape')
    d.type("printf 'focus-%s\\n' restored\n")
    d.expect(lambda w: any(p['focused'] and p['responder'] and not p['searchOpen']
                           and not p['preedit']['marked'] and 'focus-restored' in p['viewport']
                           for p in w['panes']),
             'the first command after closing Find reaches the active terminal')


@scenario('find-tab-new-window', 'interaction', server=True)
def find_tab_new_window(d):
    """Each pane keeps its own Find query when a tab gets its own window."""
    d.op('animation', value='off')
    source = d.window()
    d.op('find')
    d.type('source')
    d.op('newTab')
    tab = d.expect(lambda w: len(w['tabs']) == 2, 'a second terminal')['selectedTab']
    d.op('find')
    d.type('移走')
    d.palette('Move Tab to New Window')

    def has_query(w, tab_id, text):
        return (w['selectedTab'] == tab_id and len(w['tabs']) == 1
                and any(p['focused'] and p['searchOpen'] and p['searchQuery'] == text
                        for p in w['panes']))

    def moved_window():
        return next((w for w in d.call({'op': 'state', 'text': 'capture'})['windows']
                     if w['id'] != source['id'] and w['selectedTab'] == tab), None)

    d.expect(lambda w: has_query(w, source['selectedTab'], 'source') and moved_window(),
             'the source keeps its own Find bar and the peer opens')
    peer = moved_window()
    d.window_id = peer['id']
    try:
        d.expect(lambda w: has_query(w, tab, '移走') and w['activeInput']['kind'] == 'find'
                 and any(p['focused'] and p.get('searchSelection') == {'location': 0, 'length': 2}
                         for p in w['panes']), 'the moved Find editor selects its query')
        d.type('changed')
        d.expect(lambda w: has_query(w, tab, 'changed'), 'the first input replaces only the moved query')
    finally:
        d.window_id = source['id']
        d.op('key', window=peer['id'], keyCode=KEY['w'], text='w', modifiers=['command', 'shift'])
    d.expect(lambda w: has_query(w, source['selectedTab'], 'source'),
             'closing the destination leaves the original search intact')


@scenario('find-alternate-history', 'interaction', server=True)
def find_alternate_history(d):
    """Alternate-screen redraws share a Find navigation loop with the live frame."""
    import shlex
    probe = r"""import os, tty, termios
old = termios.tcgetattr(0)
try:
    tty.setraw(0)
    os.write(1, b'\x1b[?1049h\x1b[2J\x1b[HBuild 01\r\n---\r\n___\r\n===\r\nBuild 02\r\nReady\r\nCafe\xcc\x81 report\r\nLive 00')
    os.read(0, 1)
    os.write(1, b'\x1b[2J\x1b[HBuild 03\r\nRunning\r\nLive 01 Live 02 Live 03')
    os.read(0, 1)
    os.write(1, b'\x1b[2J\x1b[HBuild 04\r\nRunning\r\nLive 01 Live 02 Live 03')
    received = b''
    while not received.endswith(b'q'):
        received += os.read(0, 32)
finally:
    os.write(1, b'\x1b[?1049l')
    termios.tcsetattr(0, termios.TCSANOW, old)
print('browse', 'accepted' if received == b'\x1b[5~q' else 'unexpected')"""

    def send(text):
        d.op('renderProbe', value='send', text=text)

    send('/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    d.expect(lambda w: w['panes'][0]['alternateScreen'] and 'Build 02' in w['panes'][0]['viewport'],
             'the TUI rendered its first frame', timeout=10)
    d.wait(0.55)
    send('a')
    d.expect(lambda w: 'Build 03' in w['panes'][0]['viewport'], 'the TUI replaced both lines')
    d.wait(0.55)
    d.op('find')
    d.type('build')
    d.expect(lambda w: w['panes'][0]['searchTotal'] == 1 and w['panes'][0]['historyTotal'] == 2,
             'two previous lines and one live match')
    d.expect(lambda w: w['panes'][0].get('historySource') == 'screen',
             'a TUI without an agent transcript labels its matches as screen history')
    d.key('return')
    d.expect(lambda w: w['panes'][0].get('historySelection') == 0, 'newest history row')
    d.key('return')
    d.expect(lambda w: w['panes'][0].get('historySelection') == 1, 'oldest history row')
    d.key('return')
    d.expect(lambda w: 'historySelection' not in w['panes'][0] and w['panes'][0].get('searchSelected') == 0,
             'return to the live match')
    d.key('return')
    d.expect(lambda w: w['panes'][0].get('historySelection') == 0, 'navigate back into history')
    d.op('find')
    d.expect(lambda w: 'historySelection' not in w['panes'][0]
             and w['panes'][0]['searchQuery'] == 'build' and w['panes'][0]['searchTotal'] == 1,
             'explicit Find refocuses the query and returns to live matches')
    d.type('live')
    d.expect(lambda w: w['panes'][0]['searchTotal'] == 3 and w['panes'][0]['historyTotal'] == 1,
             'three live matches and a single off-screen row')
    d.key('return')
    d.expect(lambda w: w['panes'][0].get('searchSelected') == 1, 'choose the middle live match')
    rect = d.window()['panes'][0]['actual']
    d.op('pointer', event='click', x=rect['x'] + rect['width'] - 8 - 176,
         y=rect['y'] + 8 + 34 + 6 + 49)
    d.expect(lambda w: w['panes'][0].get('historySelection') == 0, 'open history directly by mouse')
    d.key('return', ['shift'])
    d.expect(lambda w: 'historySelection' not in w['panes'][0]
             and w['panes'][0].get('searchSelected') == 1,
             'stepping back out of a history row restores the prior live selection')
    d.op('find')
    d.type('build')
    d.expect(lambda w: w['panes'][0]['historyTotal'] == 2 and w['panes'][0]['searchTotal'] == 1,
             'build history is ready for a live redraw')
    d.key('return')
    d.expect(lambda w: w['panes'][0].get('historySelection') == 0, 'first history row selected')
    send('b')
    d.expect(lambda w: w['panes'][0]['historyTotal'] == 3 and w['panes'][0].get('historySelection') == 0,
             'new output keeps the highlighted row in place')
    d.key('return')
    d.expect(lambda w: w['panes'][0].get('historySelection') == 1,
             'the next key steps from the retained row')
    d.op('resize', width=1192, height=768)
    d.wait(0.45)
    d.expect(lambda w: w['panes'][0].get('historySelection') == 1
             and w['panes'][0]['historyTotal'] == 3,
             'reflow preserves the selected history row')
    d.key('escape')
    d.expect(lambda w: w['panes'][0]['responder'] and w['panes'][0]['historyTotal'] == 0
             and 'historySource' not in w['panes'][0], 'dismiss Find and clear the history badge')
    d.palette('Select All in Pane')
    assert d.op('terminalMenu')['copyEnabled']
    d.op('find')
    d.type('CAFÉ')
    d.expect(lambda w: w['panes'][0]['historyTotal'] == 1 and w['panes'][0].get('historySelection') == 0,
             'composed query finds the decomposed accent in the captured frame')
    # The history header starts 6 points below the 34-point Find field.
    rect = d.window()['panes'][0]['actual']
    d.wait(0.3)
    d.op('pointer', event='click', x=rect['x'] + rect['width'] - 8 - 46,
         y=rect['y'] + 8 + 34 + 6 + 14)
    d.key('escape')
    d.expect(lambda w: w['panes'][0]['responder'] and not w['panes'][0]['searchOpen'],
             'restore terminal input after history search')
    assert d.op('terminalMenu')['copyEnabled'], 'browsing history preserves the terminal selection'
    send('q')
    d.expect(lambda w: not w['panes'][0]['alternateScreen'] and 'browse accepted' in w['panes'][0]['viewport'],
             'the TUI received one Page Up and the exit key')


@scenario('terminal-link-hover', 'interaction')
def terminal_link_hover(d):
    """Changing modifiers over a link updates the pointer without opening the destination."""
    d.op('renderProbe', value='send', text="printf '\\033[2J\\033[H\\033[8;1Hhttps://example.test/Fugue\\n'\r")
    w = d.expect(lambda w: 'https://example.test/Fugue' in w['panes'][0]['viewport'],
                 'link is visible')
    pane = w['panes'][0]
    origin, cell, frame = pane['firstCell'], pane['cellSize'], pane['actual']
    x = frame['x'] + origin['x'] + 8.5 * cell['width']
    y = frame['y'] + origin['y'] + 7.5 * cell['height']
    for flags, cursor in (([], 'iBeam'), (['command'], 'pointingHand'),
                          (['command', 'shift'], 'iBeam'), ([], 'iBeam')):
        d.op('pointer', event='move', x=x, y=y, modifiers=flags)
        d.expect(lambda w: w['pointerCursor'] == cursor and w['panes'][0]['responder'],
                 f'link pointer with {flags} keeps the terminal focused')


def windows_paste_wrapped_selection(directory):
    """Shift+End selects the first visible row of a wrapped paste preview."""
    from PIL import Image, ImageChops

    def frame(suffix):
        with Image.open(directory / f'terminal-paste-wrap{suffix}.png') as image:
            return image.convert('RGB').resize((1280, 800))

    plain, selected = frame(''), frame('-selected')
    delta = ImageChops.difference(plain, selected).convert('L')
    changed = [y for y in range(396, 490)
               if sum(delta.getpixel((x, y)) > 30 for x in range(478, 790)) > 95]
    if not changed or changed[0] > 411 or not 9 <= changed[-1] - changed[0] <= 18:
        raise AssertionError(f'Wrapped selection should highlight exactly one visible row, got {changed}')
    for y in (417, 432, 447):
        if plain.crop((480, y, 755, y + 12)).convert('L').getextrema()[0] > 170:
            raise AssertionError(f'Wrapped preview is missing the text at y={y}')


def windows_link_notice(directory):
    """The same app-link notice follows the selected corner and vanishes on Escape."""
    from PIL import Image, ImageChops

    def frame(label):
        with Image.open(directory / f'terminal-approval-{label}.png') as image:
            return image.convert('RGB').resize((1280, 800))

    clear = frame('dismissed')
    top = (380, 60, 900, 125)
    bottom = (12, 720, 530, 788)
    for label, current, other in [('top', top, bottom), ('bottom', bottom, top)]:
        delta = ImageChops.difference(frame(label), clear).convert('L')
        def changes(box):
            return sum(delta.crop(box).histogram()[35:])
        if changes(current) < 480 or changes(other) > 220:
            raise AssertionError(f'Application-link notice misplaced or left behind at {label}')
        left, y, right, end = current
        center = (left + right) // 2
        if changes((left, y, center, end)) < 180 or changes((center, y, right, end)) < 110:
            raise AssertionError(f'Missing application name, address or approval actions at {label}')


@scenario('terminal-context-menu', 'interaction')
def terminal_context_menu(d):
    """Inspect the focused terminal's actual native menu without pasting or opening a link."""
    def menu(text=''):
        return d.op('terminalMenu', text=text)

    state = menu('echo safe')
    assert state['titles'] == [
        'Copy', 'Paste', 'Split Right', 'Split Left', 'Split Down', 'Split Up',
        'Float Pane', 'Zoom Pane', 'Close Pane', 'Reset Terminal']
    assert not state['copyEnabled'] and not state['wouldWarn']
    assert menu('one\x1b[201~two')['wouldWarn']
    long_preview = '中e\u0301👩‍💻 Review only\n' + '\n'.join(f'# preview-row-{i:02}' for i in range(1, 25))
    assert menu(long_preview + '\x1b[201~')['wouldWarn']
    # The sheet previews 4096 characters. The decision covers the complete
    # payload, including a bracket terminator beyond the visible selection.
    assert menu('e\u0301' * 4096 + '\x1b[201~')['wouldWarn']
    assert not menu('e\u0301' * 4096)['wouldWarn']
    assert not menu()['copyEnabled'], 'reviewing a paste leaves the terminal selection untouched'
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two context menu targets')
    d.wait(0.4)
    d.palette('Select All in Pane')
    assert menu()['copyEnabled']
    d.op('zoom')
    d.wait(0.4)
    assert 'Restore Pane' in menu()['titles']
    d.op('zoom')
    d.op('float')
    d.wait(0.55)
    assert 'Dock Pane' in menu()['titles']


@scenario('terminal-selection', 'interaction')
def terminal_selection(d):
    """Verify selection settings on the actual terminal without writing the system clipboard."""
    def prefs(w):
        return w['panes'][0]['selectionPreferences']

    d.expect(lambda w: prefs(w)['roundedCorners'] and prefs(w)['playAnimationOnCopy']
             and not prefs(w)['copyOnSelection'], 'selection defaults')
    d.palette('Disable Animation on Copy')
    d.expect(lambda w: not prefs(w)['playAnimationOnCopy'], 'copy animation disabled')
    for key, value in [('selectionFg', 'cellBackground'), ('selectionBg', 'cellForeground'),
                       ('copyOnSelect', 'true')]:
        d.op('toggle', value=f'lookSetting:{key}={value}')
    d.expect(lambda w: prefs(w)['foreground'] == 'cellBackground'
             and prefs(w)['background'] == 'cellForeground'
             and prefs(w)['copyOnSelection'], 'inverse selection with automatic copy')
    d.palette('Enable Animation on Copy')
    d.expect(lambda w: prefs(w)['playAnimationOnCopy'], 'copy animation restored')
    before = d.window()['panes'][0]['programBackground']
    d.palette('Select All in Pane')
    d.expect(lambda w: not w['panes'][0]['copyAnimating'], 'select all is not a mouse release')
    d.wait(0.15)
    assert d.window()['panes'][0]['programBackground'] == before, 'selection changed pane tint'
    d.open_palette()
    d.expect(lambda w: w['panes'][0]['programBackground'] == before
             and not w['panes'][0]['copyAnimating'], 'palette leaves selection paper unchanged')
    d.close_palette()
    assert d.op('terminalMenu')['copyEnabled'], 'palette dismissed the selection'


def windows_split_copy_feedback(directory):
    """Copy feedback in a visible split survives a new selection in its sibling."""
    from PIL import Image, ImageChops

    def frame(label):
        with Image.open(directory / f'selection-split-{label}.png') as image:
            return image.convert('RGB').resize((1280, 800))

    start, both, left = (frame(label) for label in ('start', 'both', 'left'))
    # Freeze the two animation clocks at the same point. Exclude pane
    # headers, borders and dividers from each comparison.
    for pane, x in [('left', 0), ('right', 640)]:
        box = (x + 25, 110, x + 590, 430)
        def changed(a, b):
            delta = ImageChops.difference(a.crop(box), b.crop(box)).convert('L')
            return sum(delta.histogram()[8:])
        if changed(start, both) < 150:
            raise AssertionError(f'No copy highlight in the {pane} split')
        expected = both if pane == 'left' else start
        if changed(expected, left) > 35:
            raise AssertionError(f'Reselecting on the right left the wrong highlight in the {pane} split')


@scenario('terminal-selection-reflow', 'interaction')
def terminal_selection_reflow(d):
    """Keep a live selection on the same text while a wide row wraps and unwraps."""
    d.op('resize', width=1280, height=800)
    d.op('renderProbe', value='send', text="printf '\\033[2J\\033[H\\033[8;1H%080d selected-text\\n' 0\r")
    d.expect(lambda w: '0000 selected-text' in w['panes'][0]['viewport'], 'wide row ready')
    pane = d.window()['panes'][0]
    origin, cell, frame = pane['firstCell'], pane['cellSize'], pane['actual']
    x = frame['x'] + origin['x']
    y = frame['y'] + origin['y'] + 7.5 * cell['height']
    d.op('pointer', event='down', x=x + 81.5 * cell['width'], y=y)
    try:
        d.op('pointer', event='drag', x=x + 93.5 * cell['width'], y=y)
    finally:
        d.op('pointer', event='up', x=x + 93.5 * cell['width'], y=y)
    for label, width in [('wide', 1280), ('narrow', 600), ('restored', 1280)]:
        d.op('resize', width=width, height=800)
        d.wait(0.35)
        assert d.op('terminalMenu')['copyEnabled']
        d.shot('terminal-selection-' + label)


@scenario('terminal-selection-interrupted', 'interaction')
def terminal_selection_interrupted(d):
    """Find cancels selection autoscroll and a late drag cannot restart it."""
    def scroll(w):
        return w['panes'][0]['scrollbar']

    d.op('renderProbe', value='send', text="printf 'row %s\\n' {1..240}\r")
    d.expect(lambda w: scroll(w)['total'] >= 240, 'history populated')
    d.wait(0.25)
    pane = d.window()['panes'][0]
    top = pane['actual']['y']
    end = pane['scrollbar']['offset']
    d.op('pointer', event='down', x=130, y=top + 125)
    try:
        d.op('pointer', event='drag', x=130, y=top - 4)
        d.expect(lambda w: 0 < scroll(w)['offset'] < end, 'autoscroll starts')
        d.op('find')
        d.expect(lambda w: w['panes'][0]['searchOpen'] and not w['panes'][0]['responder'],
                 'find interrupts selection')
        d.wait(0.2)
        stopped = scroll(d.window())['offset']
        d.wait(0.25)
        assert scroll(d.window())['offset'] == stopped
        d.key('escape')
        d.expect(lambda w: w['panes'][0]['responder'], 'terminal regains focus')
        d.op('pointer', event='drag', x=130, y=top - 4)
        d.wait(0.2)
        assert scroll(d.window())['offset'] == stopped
    finally:
        d.op('pointer', event='up', x=130, y=top - 4)
    d.wait(0.15)
    assert scroll(d.window())['offset'] == stopped
    # Only a new down can start another autoscroll after an interruption.
    d.op('pointer', event='down', x=130, y=top + 125)
    try:
        d.op('pointer', event='drag', x=130, y=top - 4)
        d.expect(lambda w: scroll(w)['offset'] < stopped, 'new selection scrolls normally')
        # Browse History cancels the active mouse gesture. Windows also
        # queues a late release after capture loss in the scrollbar fixture.
        d.key('down', ['command'])
        d.expect(lambda w: scroll(w)['offset'] == end, 'return to the live edge while dragging')
        d.op('pointer', event='drag', x=130, y=top - 4)
        d.wait(0.2)
        assert scroll(d.window())['offset'] == end
    finally:
        d.op('pointer', event='up', x=130, y=top - 4)


@scenario('terminal-prompt-navigation', 'interaction')
def terminal_prompt_navigation(d):
    """Move between OSC 133 prompt starts and revisit the same viewport via the palette."""
    def position(w):
        return w['panes'][0]['scrollbar']['offset']

    output = (r"for n in {0..5}; do printf '\033]133;A\007\033[32m$ command %s\033[0m\n' $n; "
              r"for i in {0..79}; do printf 'output %s-%02d\n' $n $i; done; done")
    d.op('renderProbe', value='send', text=output + '\r')
    d.expect(lambda w: 'output 5-79' in w['panes'][0]['viewport'], 'prompt series completed', timeout=10)
    d.wait(0.3)
    d.shot('prompt-live')
    d.palette('Jump to Previous Prompt')
    newer = d.expect(lambda w: '$ command 5' in w['panes'][0]['viewport'], 'latest retained prompt')
    d.shot('prompt-previous')
    d.palette('Jump to Previous Prompt')
    older = d.expect(lambda w: '$ command 4' in w['panes'][0]['viewport'], 'older prompt')
    assert position(newer) - position(older) == 81
    d.shot('prompt-older')
    d.palette('Jump to Next Prompt')
    d.expect(lambda w: position(w) == position(newer), 'forward returns to the same prompt')
    d.shot('prompt-next')
    d.palette('Jump to Next Prompt')
    # Windows repeats this navigation after replacing the scrollback with
    # a VT snapshot carrying only out-of-band prompt row numbers.
    d.palette('Jump to Previous Prompt')
    d.expect(lambda w: position(w) == position(newer), 'returning from live restores the latest prompt')
    d.palette('Jump to Next Prompt')
    d.open_palette()
    d.set_query('Jump to Previous Prompt')
    d.expect(lambda w: w['palette']['rows'][:1] == ['Jump to Previous Prompt'], 'prompt entry is first')
    d.shot('prompt-command')
    d.close_palette()


@scenario('terminal-history', 'interaction')
def terminal_history(d):
    """Navigate retained rows without sending history shortcuts to the shell."""
    def scroll(w):
        return w['panes'][0]['scrollbar']

    d.op('renderProbe', value='send', text="printf 'line %s\\n' {1..180}\r")
    d.expect(lambda w: scroll(w)['total'] >= 180, 'output extends beyond the live grid')
    d.wait(0.2)
    state = scroll(d.window())
    end = state['total'] - state['visible']
    d.expect(lambda w: scroll(w)['offset'] == end, 'scroller follows new output')
    # DebugGestureEvent exposes precise scrolling deltas through the sidebar
    # gesture route. A purely vertical gesture is passed to terminal history.
    pane = d.window()['panes'][0]
    smooth = d.window()['terminalInput']['smoothScrolling']
    try:
        d.op('toggle', value='lookSetting:smoothScrolling=true')
        d.op('gesture', pane=pane['id'], action='sidebar', value='began',
             x=0, y=pane['cellSize']['height'] / 4)
        d.expect(lambda w: scroll(w)['offset'] == end - 1
                 and abs(w['panes'][0]['historyScrollFraction'] - 0.75) < 0.01,
                 'a precise quarter-row reveals part of the next row')
        d.op('gesture', pane=pane['id'], action='sidebar', value='ended', x=0, y=0)
        d.op('toggle', value='lookSetting:smoothScrolling=false')
        d.expect(lambda w: w['panes'][0]['historyScrollFraction'] == 0,
                 'disabling smooth history realigns the grid')
        d.key('down', ['command'])
        d.expect(lambda w: scroll(w)['offset'] == end, 'live edge after fractional scrolling')
    finally:
        d.op('toggle', value='lookSetting:smoothScrolling=' + str(smooth).lower())
    d.op('key', keyCode=116, text='\uf72c', modifiers=['shift'])
    d.expect(lambda w: scroll(w)['offset'] == end - state['visible'] + 1,
             'Shift+PageUp retains one row of context')
    d.op('key', keyCode=121, text='\uf72d', modifiers=['shift'])
    d.expect(lambda w: scroll(w)['offset'] == end, 'Shift+PageDown returns to the prompt')
    d.key('up', ['command'])
    d.expect(lambda w: scroll(w)['offset'] == 0, 'oldest retained row')
    d.op('find')
    d.expect(lambda w: w['panes'][0]['searchOpen'] and scroll(w)['offset'] == 0,
             'opening Find keeps the oldest row in view')
    d.key('escape')
    d.expect(lambda w: w['panes'][0]['responder'] and scroll(w)['offset'] == 0,
             'dismissing Find preserves the scroll anchor')
    d.key('down', ['command'])
    d.expect(lambda w: scroll(w)['offset'] == end, 'newest retained row')
    d.op('renderProbe', value='send', text="printf 'Agent live again\\n'\r")
    d.expect(lambda w: scroll(w)['total'] > state['total']
             and scroll(w)['offset'] == scroll(w)['total'] - scroll(w)['visible'],
             'new output follows the live edge after history navigation')


@scenario('shared-terminal-host', 'interaction', server=True)
def shared_terminal_host(d):
    """Two real panes get independent shells with one shared parent."""
    import re

    def identities(w):
        return set(re.findall(r'host-(\d+)-shell-(\d+)', json.dumps(w['panes'])))

    command = 'echo "host-$PPID-shell-$$"\r'
    d.op('renderProbe', value='send', text=command)
    d.expect(lambda w: len(identities(w)) == 1, 'the first shell reports its parent')
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'the second pane opens')
    d.op('renderProbe', value='send', text=command)
    state = d.expect(lambda w: len(identities(w)) == 2, 'two shells report their parents')
    pairs = identities(state)
    assert len({shell for _, shell in pairs}) == 2, pairs
    assert len({host for host, _ in pairs}) == 1, pairs


@scenario('terminal-wheel-protocol', 'interaction', server=True)
def terminal_wheel_protocol(d):
    """Alternate-screen wheel steps follow the application's current keyboard protocol."""
    import shlex
    probe = r"""import os, tty, termios, select, time
saved = termios.tcgetattr(0)
def collect():
    data = b''
    deadline = time.monotonic() + 10
    while select.select([0], [], [], min(.3 if data else 10, max(0, deadline - time.monotonic())))[0]:
        chunk = os.read(0, 256)
        if not chunk:
            break
        data += chunk
    return data
try:
    tty.setraw(0)
    os.write(1, b'\x1b[?1049h\x1b[?1007h\x1b[?1h\x1b[>3u\r\nwheel-' + b'up\r\n')
    up = collect()
    os.write(1, b'\x1b[<u\r\nwheel-' + b'down\r\n')
    down = collect()
finally:
    os.write(1, b'\x1b[?1l\x1b[?1049l')
    termios.tcsetattr(0, termios.TCSANOW, saved)
print('wheel-bytes-' + (up + down).hex() + '-end', flush=True)"""
    d.op('renderProbe', value='send', text='/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    d.expect(lambda w: 'wheel-up' in json.dumps(w['panes']), 'the TUI enabled keyboard events', timeout=10)
    pane = d.window()['panes'][0]
    step = pane['cellSize']['height'] * 2
    d.op('gesture', pane=pane['id'], action='sidebar', value='began', x=0, y=step)
    d.expect(lambda w: 'wheel-down' in json.dumps(w['panes']), 'the TUI restored application arrows')
    d.op('gesture', pane=pane['id'], action='sidebar', value='changed', x=0, y=-step)
    d.op('gesture', pane=pane['id'], action='sidebar', value='ended', x=0, y=0)
    expected = 'wheel-bytes-' + (b'\x1b[1;1:1A' * 2 + b'\x1bOB' * 2).hex() + '-end'
    d.expect(lambda w: expected in json.dumps(w['panes']), 'two CSI-u Up and two SS3 Down presses reached the TUI')


@scenario('terminal-key-protocol', 'interaction', server=True)
def terminal_key_protocol(d):
    """A TUI can distinguish a line break from submission, then return to shell input."""
    import shlex
    probe = r"""import os, tty, select, termios, time
saved = termios.tcgetattr(0)
data = b''
try:
    tty.setraw(0)
    os.write(1, b'\x1b[>1u\r\nkey-' + b'ready\r\n')
    deadline = time.monotonic() + 12
    while not data.endswith(b'\r') and select.select([0], [], [], max(0, deadline - time.monotonic()))[0]:
        chunk = os.read(0, 64)
        if not chunk:
            break
        data += chunk
finally:
    os.write(1, b'\x1b[<u')
    termios.tcsetattr(0, termios.TCSANOW, saved)
print('payload-' + data.hex() + '-end', flush=True)"""
    d.op('renderProbe', value='send', text='/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    d.expect(lambda w: 'key-ready' in json.dumps(w['panes']), 'the TUI requested CSI-u', timeout=10)
    # Shell editing chords keep their logical Ctrl+A and Alt+B identities
    # when the application requests CSI-u input.
    d.op('key', keyCode=123, text='\uf702', modifiers=['command'])
    d.op('key', keyCode=123, text='\uf702', modifiers=['option'])
    d.op('key', keyCode=36, text='\r', modifiers=['shift'])
    d.op('key', keyCode=36, text='\r')
    expected = 'payload-' + b'\x1b[97;5u\x1b[98;3u\x1b[13;2u\r'.hex() + '-end'
    d.expect(lambda w: expected in json.dumps(w['panes']), 'editing chords, Shift+Return and Return arrived in order')
    d.op('renderProbe', value='send', text='echo legacy-$((41+1))')
    d.op('key', keyCode=36, text='\r')
    d.expect(lambda w: 'legacy-42' in json.dumps(w['panes']), 'Return still submits shell commands')


@scenario('terminal-interrupt-escape', 'interaction', server=True)
def terminal_interrupt_escape(d):
    """One Esc stops a turn. A subsequent multi-line paste gets its own single Return."""
    import shlex
    # Probe the PTY half of Stop. DeckInterruptTests covers the choice of key
    # and web-deck-ui.py exercises the actual button on a scratch server.
    probe = """import os, tty, select
tty.setraw(0)
print('probe-' + 'ready', flush=True)
first = os.read(0, 32)
extra = os.read(0, 32) if select.select([0], [], [], 0.35)[0] else b''
print('received-' + (first + extra).hex() + '-end', flush=True)
follow = b''
while not follow.endswith(bytes([13])):
    follow += os.read(0, 64)
print('follow-' + follow.hex() + '-end', flush=True)"""
    d.op('renderProbe', value='send', text='/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    d.expect(lambda w: 'probe-ready' in json.dumps(w['panes']), 'the raw terminal is ready', timeout=10)
    d.op('renderProbe', value='send', text='\x1b')
    d.expect(lambda w: 'received-1b-end' in json.dumps(w['panes']), 'one Esc reached the terminal')
    paste = '\x1b[200~step 1\nstep 2\x1b[201~'
    d.op('renderProbe', value='send', text=paste)
    d.op('renderProbe', value='send', text='\r')
    expected = 'follow-' + (paste + '\r').encode().hex() + '-end'
    d.expect(lambda w: expected in json.dumps(w['panes']), 'the next prompt arrived intact')


@scenario('terminal-history-cursor', 'interaction')
def terminal_history_cursor(d):
    """Keep a primary-screen cursor on the one overlapping row of a page scroll."""
    import shlex
    probe = r"""import os, tty
tty.setraw(0)
os.write(1, b'old line\r\n' * 240 + b'\x1b[2J\x1b[HLive cursor here\x1b[?25h\x1b[5 q')
key = os.read(0, 1)
os.write(1, b'\x1b[0 q\r\nlive-key-' + key.hex().encode() + b'\r\n')"""
    d.op('renderProbe', value='send', text='/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')

    def visible(w):
        pane = w['panes'][0]
        cursor = pane.get('cursor', {})
        return ('Live cursor here' in pane['viewport'] and cursor.get('visible')
                and cursor.get('blinking') and cursor.get('requestedStyle') == 0)

    d.expect(visible, 'blinking bar on the first row')
    state = d.window()['panes'][0]['scrollbar']
    end = state['total'] - state['visible']
    d.op('key', keyCode=116, text='\uf72c', modifiers=['shift'])
    d.expect(lambda w: visible(w) and w['panes'][0]['scrollbar']['offset'] == end - state['visible'] + 1,
             'the last visible row still contains the live cursor')
    d.op('key', keyCode=116, text='\uf72c', modifiers=['shift'])
    d.expect(lambda w: 'cursor' not in w['panes'][0] and 'Live cursor here' not in w['panes'][0]['viewport'],
             'no cursor when only older rows are visible')
    d.op('key', keyCode=121, text='\uf72d', modifiers=['shift'])
    d.expect(lambda w: visible(w) and w['panes'][0]['scrollbar']['offset'] == end - state['visible'] + 1,
             'the blinking cursor returns as soon as its row re-enters the viewport')
    d.key('down', ['command'])
    d.expect(lambda w: visible(w) and w['panes'][0]['scrollbar']['offset'] == end,
             'returning to the live edge restores the application cursor')
    # Windows additionally inspects the blink phase during this no-op in visual_cursor.
    d.key('down', ['command'])
    d.expect(lambda w: visible(w) and w['panes'][0]['scrollbar']['offset'] == end,
             'a repeated scroll to the live edge leaves the cursor in place and sends no input')
    d.type('q')
    d.expect(lambda w: 'live-key-71' in w['panes'][0]['viewport'],
             'the next terminal key reaches the waiting program')
    d.palette('Reset Terminal')
    d.expect(lambda w: w['panes'][0]['responder'] and w['panes'][0].get('cursor', {}).get('visible')
             and 'live-key-71' not in w['panes'][0]['viewport'],
             'reset restores the visible cursor in the active terminal')
    # visual_focus checks both blink deadlines and an unrelated pane reset.


def windows_inspector_pictures(directory):
    """Compare actual fit/scroll positions and the pixels after orientation correction."""
    from PIL import Image, ImageChops

    def shot(label):
        with Image.open(directory / f'agents-live-switch-picture-{label}.png') as image:
            return image.convert("RGB").resize((1380, 860))

    def changes(before, after, box):
        delta = ImageChops.difference(before.crop(box), after.crop(box)).convert('L')
        return sum(delta.histogram()[20:])

    fit, actual, moved = map(shot, ("fit", "actual", "scrolled"))
    def near(frame, x, y, color):
        return max(abs(v - ref) for v, ref in zip(frame.getpixel((x, y)), color)) < 9

    if not near(fit, 960, 400, (229, 239, 253)) or not near(fit, 970, 400, (32, 74, 104)):
        raise AssertionError("Fitted SVG lost its padding or aspect ratio")
    if not near(actual, 960, 110, (229, 239, 253)):
        raise AssertionError("Actual-size image origin is not inset by 12")
    for box in [(1000, 140, 1290, 213), (1000, 244, 1220, 291)]:
        if sum(r > 213 and g > 214 for r, g, b in actual.crop(box).getdata()) < 320:
            raise AssertionError("SVG text was not rendered")
    if changes(actual, moved, (946, 86, 1378, 830)) < 6000:
        raise AssertionError("Actual-size wheel scroll had no visible effect")
    if changes(actual, moved, (970, 836, 1340, 857)) > 12:
        raise AssertionError("Dimensions scrolled with the image")
    portrait = shot("portrait")
    if not (near(portrait, 1162, 330, (32, 94, 152)) and near(portrait, 1162, 580, (223, 146, 63))
            and near(portrait, 1080, 400, (247, 248, 250)) and near(portrait, 1162, 610, (247, 248, 250))):
        raise AssertionError("Rotated JPEG should be centered without upscaling")
    for label in ("error", "night-error"):
        error = shot(label)
        background = Image.new("RGB", error.size, error.getpixel((980, 240)))
        if changes(error, background, (1050, 449, 1275, 491)) < 62:
            raise AssertionError("Image decode error missing")
        if changes(error, background, (952, 505, 1372, 850)) > 8:
            raise AssertionError("Generic error actions or metadata visible over a broken image")
    if changes(shot("night-error"), shot("heic"), (954, 376, 1370, 539)) < 1500:
        raise AssertionError("HEIF image missing")
    for before, after in (("scrolled", "copy"), ("heic", "night-copy")):
        if changes(shot(before), shot(after), (600, 778, 790, 853)) < 260:
            raise AssertionError("No image copy toast")


def windows_inspector_links(directory):
    """Check the actual preview, line highlights and menu for local file links."""
    from PIL import Image, ImageChops

    def shot(label):
        with Image.open(directory / f'agents-live-switch-paths-{label}.png') as image:
            return image.convert("RGB").resize((1380, 860))

    def changes(before, after, box):
        delta = ImageChops.difference(before.crop(box), after.crop(box)).convert('L')
        return sum(delta.histogram()[20:])

    links = shot("links")
    def blue_text(y):
        pixels = links.crop((287, y, 570, y + 19)).getdata()
        return sum(b > r + 65 and b > g + 45 for r, g, b in pixels)

    if blue_text(543) > 4 or blue_text(574) < 160:
        raise AssertionError("Only file-like code spans should use the link color")
    if changes(links, shot("menu"), (285, 540, 600, 680)) < 400:
        raise AssertionError("File context menu did not appear in the transcript")
    def selected_row(label):
        im = shot(label)
        rows = [y for y in range(580, 685)
                if sum(b > r + 40 and b > g + 45
                       for r, g, b in im.crop((296, y, 590, y + 1)).getdata()) > 95]
        if not 16 <= len(rows) <= 26:
            raise AssertionError(f"Expected a single highlighted link action in {label}")
        return rows[0]

    copied = selected_row("type")
    if abs(selected_row("drag") - copied) > 1 or abs(selected_row("reveal") - copied - 25) > 1:
        raise AssertionError("Drag, search and End disagree on local file actions")
    if changes(shot("found"), shot("cited"), (284, 680, 560, 772)) < 180:
        raise AssertionError("File citation missing from composer")
    if changes(shot("guide"), shot("sibling"), (945, 85, 1370, 220)) < 250:
        raise AssertionError("Markdown link did not switch the visible preview to source")
    for label, line in (("found", 3), ("win", 2), ("url", 2), ("drive", 3), ("sibling", 2)):
        frame = shot(label)
        scores = []
        for n in range(3):
            y = 98 + n * 18
            scores.append(sum(b - r for r, g, b in frame.crop((1250, y, 1340, y + 1)).getdata()))
        if scores[line - 1] - min(scores) < 360 or scores.index(max(scores)) != line - 1:
            raise AssertionError(f"{label} did not highlight line {line}: {scores}")
    if changes(shot("make"), shot("win"), (945, 85, 1240, 200)) < 150:
        raise AssertionError("Makefile and Windows path showed identical previews")


def windows_agents_sidebar(directory):
    """Compare sidebar menu, pin and inline-edit frames from the isolated Windows exercise."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    def accent(name, rect):
        red, _, blue = frame(name).crop(rect).split()
        return sum(ImageChops.subtract(blue, red).histogram()[40:])

    # Identical action labels in the top and bottom menus should trade
    # enabled/disabled ink, despite three hidden terminal-only sessions.
    def ink(name, top):
        crop = frame(name).crop((100, top, 316, top + 24))
        return sum(crop.convert("L").histogram()[:126])

    if ink("moves-bottom", 231) < ink("moves-top", 135) + 25:
        raise AssertionError("Move Session Up did not enable at the lower boundary")
    if ink("moves-top", 160) < ink("moves-bottom", 256) + 25:
        raise AssertionError("Move Session Down did not disable at the lower boundary")
    if accent("moves-skip", (100, 161, 315, 184)) < 500 or accent("moves-skip", (100, 136, 315, 159)) > 50:
        raise AssertionError("Keyboard navigation did not skip the disabled movement")
    # The background split must stay unselected throughout pointer tracking
    # and keyboard takeover. Only the highlighted menu row should move.
    for name, y, other in (("control-pin", 337, 362), ("keyboard-copy", 362, 337)):
        if (accent(name, (243, y - 9, 310, y + 9)) < 950
                or accent(name, (243, other - 9, 310, other + 9)) > 50):
            raise AssertionError(f"Wrong sidebar menu highlight in {name}")
        if changed("split-menu", name, (14, 77, 248, 108)) > 20:
            raise AssertionError(f"Tracking a menu changed the active conversation in {name}")
    if changed("hover-child", "moves-child", (325, 264, 545, 401)) > 35:
        raise AssertionError("Diagonal hover and Right must select the same destination")
    if accent("moves-child", (328, 250, 540, 275)) < 500:
        raise AssertionError("Right arrow did not select the first hovered submenu destination")
    for top, bottom, dy in ((51, 201, 96), (211, 298, -160)):
        settled = frame("moves-restored").crop((19, top, 177, bottom))
        moved = frame("moves-swapped").crop((19, top + dy, 177, bottom + dy))
        if sum(ImageChops.difference(settled, moved).convert("L").histogram()[28:]) > 24:
            raise AssertionError("Session menu move changed a title, row or selection")
    if changed("split-menu", "destinations", (326, 220, 580, 375)) < 150:
        raise AssertionError("Missing destination submenu")
    if changed("pinned", "reordered", (12, 49, 245, 112)) < 120:
        raise AssertionError("The pinned section did not appear at the top")
    if changed("muted", "pinned", (102, 93, 323, 405)) < 900:
        raise AssertionError("Missing pinned tab menu")
    # Renaming keeps the tile aligned with its resting position, including
    # on the pinned copy. The border must not consume a point of padding.
    for before, edit, y in (("moves-restored", "rename-empty", 187),
                             ("pinned", "rename-pinned", 91)):
        if changed(before, edit, (19, y - 10, 41, y + 10)) > 14:
            raise AssertionError(f"Rename shifted the program tile in {edit}")
        if accent(edit, (9, y - 16, 255, y + 16)) < 95:
            raise AssertionError(f"Missing inline edit capsule in {edit}")
        if min(frame(edit).getpixel((195, y))) < 253:
            raise AssertionError(f"Wrong raised background in {edit}")
    for name, rect in (("rename-empty", (53, 180, 170, 195)),
                       ("session-empty", (29, 214, 119, 228)),
                       ("draft-empty", (53, 308, 154, 322))):
        if sum(frame(name).crop(rect).convert("L").histogram()[:209]) < 30:
            raise AssertionError(f"Missing inline placeholder in {name}")
    if changed("rename-empty", "rename-ime", (47, 177, 190, 198)) < 55:
        raise AssertionError("Marked text did not replace the empty title prompt")
    if accent("rename-filtered", (9, 75, 255, 107)) < 95:
        raise AssertionError("Filtered title did not own the edit focus")
    if accent("rename", (12, 171, 246, 204)) < 80:
        raise AssertionError("Missing focused tab name editor")
    if changed("session-edit", "rename", (12, 209, 135, 237)) < 36:
        raise AssertionError("Missing inline session title change")
    if changed("session-menu", "session-edit", (102, 225, 320, 387)) < 420:
        raise AssertionError("Missing session actions")
    if changed("draft-menu", "draft-name", (101, 316, 316, 389)) < 150:
        raise AssertionError("Missing draft context actions")


def windows_agents_footer(directory):
    """Compare filter, results and host chooser frames from the isolated Windows exercise."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    def darker(name, rect):
        return sum(frame(name).crop(rect).convert("L").histogram()[:196])

    if changed("collapsed", "hover", (39, 817, 180, 854)) < 30:
        raise AssertionError("Hover did not reveal Filter beside the icon")
    if changed("hover", "query", (11, 817, 261, 854)) < 200:
        raise AssertionError("The query did not change the capsule and trailing buttons")
    if changed("collapsed", "query", (10, 75, 253, 308)) < 350:
        raise AssertionError("Title filter did not isolate the split")
    if changed("group", "query", (10, 49, 253, 142)) < 180:
        raise AssertionError("Session filter did not replace the matching group")
    if changed("query", "disabled", (98, 96, 317, 379)) < 1200:
        raise AssertionError("Filtered split menu is missing")
    if darker("empty", (15, 48, 202, 85)) < 35 or darker("empty", (10, 90, 252, 321)) > 15:
        raise AssertionError("Unexpected rows below the no-match label")
    if changed("empty", "activity", (12, 49, 243, 119)) < 100:
        raise AssertionError("Activity did not use its own no-match state")
    # Filter has a fixed 30 pt glyph slot. Neither the accent outline
    # nor the clear affordance should displace the text or its selection.
    start = (43, 827, 75, 843)
    if changed("filter-empty", "filter-cleared", start) > 6:
        raise AssertionError("Clearing the filter displaced the placeholder")
    if changed("filter-selected", "filter-marked", (40, 826, 91, 845)) < 130:
        raise AssertionError("Filter preedit did not replace the selected text")
    if changed("filter-selected", "filter-marked", (10, 46, 255, 301)) > 25:
        raise AssertionError("Uncommitted input changed the split results")
    if changed("filter-long", "filter-long-inactive", (41, 827, 191, 843)) > 12:
        raise AssertionError("The long filter jumped to its beginning on deactivation")

    def selection(name):
        pixels = frame(name).crop(start)
        return sum(b > r + 22 and b > g + 8
                   for r, g, b in zip(*[band.tobytes() for band in pixels.split()]))

    if selection("filter-selected") < 230 or selection("filter-inactive") > 10:
        raise AssertionError("The filter selection did not follow window activation")
    # The inactive selection is grey. Compare its fill to the adjacent
    # capsule, since the two selection colors can have similar luminance.
    inactive = frame("filter-inactive").convert("L")
    paper = inactive.getpixel((130, 835))
    if sum(inactive.crop(start).histogram()[:paper - 14]) < 400:
        raise AssertionError("The inactive filter lost its selection")
    if changed("direct", "collapsed", (10, 300, 255, 415)) < 100:
        raise AssertionError("The local draft session was not added")
    panel = (94, 646, 314, 810)
    if changed("hosts", "collapsed", panel) < 950:
        raise AssertionError("Missing local and remote host choices")
    if darker("hosts-dark", panel) < 30000:
        raise AssertionError("Dark host popover did not adopt the workspace appearance")
    if changed("hosts-dark", "remote", panel) < 570:
        raise AssertionError("Host popover remained visible after selection")

    def average(name, rect):
        counts = frame(name).crop(rect).convert("L").histogram()
        return sum(i * n for i, n in enumerate(counts)) / sum(counts)

    for name, center in (("hosts-unhovered", 204), ("hosts-filtered", 240)):
        # The arrow sits on the button axis. The title always starts 16 pt
        # in from the left edge, including after the remote button hides.
        tip = average(name, (center - 2, 811, center + 2, 816))
        outside = average(name, (center - 26, 811, center - 22, 816))
        if tip < outside + 5 or darker(name, (center - 96, 650, center + 28, 673)) < 70:
            raise AssertionError(f"Popover detached from its button in {name}")

    if changed("hosts", "hosts-reordered", (109, 705, 304, 760)) < 195:
        raise AssertionError("The host chooser retained a stale snapshot")
    for name, y in (("hosts", 719), ("hosts-reordered", 749), ("hosts-offline", 749)):
        area = (217, y - 7, 249, y + 7)
        if average("hosts-unhovered", area) - average(name, area) < 7:
            raise AssertionError(f"Missing or sticky selected host highlight in {name}")

    # The two middle frames come from the same transition in opposite
    # directions. The panel and foreground both fade into the sidebar.
    title = (108, 651, 237, 707)
    rest = darker("hosts-unhovered", title)
    for name in ("hosts-opening", "hosts-closing"):
        if not 0 < darker(name, title) < rest:
            raise AssertionError(f"Host popover skipped its transition in {name}")
    if changed("hosts-opening", "hosts-closing", title) > 12:
        raise AssertionError("Opening and closing do not share the same midpoint")


def windows_agents_host_groups(directory):
    """Compare host folds, remote connection and destination menus from the isolated Windows exercise."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    def moved_content(name, rect, dy):
        x0, y0, x1, y1 = rect
        ref = frame("hosts-idle").crop(rect).convert("L")
        current = frame(name).crop((x0, y0 + dy, x1, y1 + dy)).convert("L")
        if sum(ImageChops.difference(ref, current).histogram()[32:]) > 24:
            raise AssertionError(f"Session rows did not move as a unit in {name} by {dy}px")

    # The two host-local groups have four and two rows. The lifted card
    # follows the pointer. Siblings yield their slots before mouse-up.
    first = (19, 77, 170, 224)
    second = (19, 237, 170, 321)
    moved_content("groups-lift", first, 24)
    moved_content("groups-pass", first, 110)
    moved_content("groups-pass", second, -160)
    moved_content("groups-swapped", first, 96)
    moved_content("groups-swapped", second, -160)
    if changed("hosts-idle", "groups-cancel", (9, 73, 254, 323)) > 10:
        raise AssertionError("Escape left the session drag card, a fold or a displaced row")
    for name in ("groups-lift", "groups-pass", "groups-swapped"):
        if changed("hosts-idle", name, (10, 335, 250, 412)) > 10:
            raise AssertionError(f"Session drag disturbed another host in {name}")
    if changed("hosts-idle", "hosts-offline", (187, 49, 258, 73)) < 10:
        raise AssertionError("Local New Session button missing on hover")
    if changed("hosts-idle", "hosts-offline", (10, 49, 62, 73)) > 5:
        raise AssertionError("Hover moved the local host label")
    # The local body is two headers, six rows and one gap. Its neighbour
    # follows the spring even after the body has faded out.
    def offline_y(name):
        image = frame(name)
        rows = [y for y in range(74, 370)
                if any(r > g + 35 and r > b + 35
                       for r, g, b in (image.getpixel((x, y)) for x in range(10, 27)))]
        if not rows:
            raise AssertionError(f"Missing offline host icon in {name}")
        return (rows[-1] + rows[0]) / 2

    start, end = offline_y("hosts-offline"), offline_y("hosts-folded")
    if abs(start - end - 250) > 3:
        raise AssertionError(f"Unexpected height of local host section {start - end}")
    for name, height in (("hosts-closing", .494), ("hosts-reversed", .494), ("hosts-opening", .75)):
        actual = offline_y(name)
        if abs(actual - (end + (start - end) * height)) > 3:
            raise AssertionError(f"Host position out of sync in {name} at {actual}")
    if changed("hosts-closing", "hosts-reversed", (10, 49, 253, 296)) > 16:
        raise AssertionError("Host content jumped on reversal")
    if changed("hosts-offline", "hosts-folded", (9, 73, 258, 390)) < 600:
        raise AssertionError("Folding the local host did not move the offline group")
    if changed("hosts-online", "hosts-offline", (10, 295, 253, 442)) < 90:
        raise AssertionError("Reconnect did not remove the offline notice")
    if changed("hosts-online", "hosts-actions", (79, 299, 355, 498)) < 420:
        raise AssertionError("Offline host menu missing")
    if changed("hosts-actions", "hosts-connected-menu", (79, 299, 355, 498)) < 280:
        raise AssertionError("Online and offline host menus are identical")
    if changed("hosts-background", "hosts-destinations", (280, 482, 655, 790)) < 180:
        raise AssertionError("Missing nested host picker")
    if changed("hosts-online", "hosts-draft", (10, 294, 253, 452)) < 180:
        raise AssertionError("Remote draft missing from sidebar")
    if changed("hosts-restored", "hosts-online", (10, 50, 253, 334)) < 390:
        raise AssertionError("Removing the remote did not restore the local layout")


def windows_agents_draft_sessions(directory):
    """Compare draft groups, editing and the handover to server windows from the isolated Windows exercise."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    def blue(name, box):
        return sum(b > r + 32 and b > g + 14 for r, g, b in frame(name).crop(box).getdata())

    # Sidebar rows start at 49, the draft follows two groups with six panes.
    tile = (19, 337, 41, 357)
    if blue("sessions-new", tile) < 6 or blue("sessions-new", (110, 337, 231, 357)) < 18:
        raise AssertionError("Missing accent on the selected draft tile or its status")
    if changed("sessions-new", "sessions-starting", (113, 337, 231, 357)) < 65:
        raise AssertionError("Agent picker status did not change on launch")
    if changed("sessions-starting", "sessions-progress", tile) < 3:
        raise AssertionError("The launch indicator did not rotate")
    if changed("sessions-new", "sessions-retry", (17, 334, 225, 360)) > 35:
        raise AssertionError("The draft tile did not return after a failed start")
    if changed("sessions-notices", "sessions-ticker", (49, 113, 223, 133)) < 95:
        raise AssertionError("Waiting text did not move along the row")
    if blue("sessions-notices", (31, 112, 44, 124)) < 7:
        raise AssertionError("Waiting pane has no blue unread mark")
    red = sum(r > g + 35 and r > b + 30 for r, g, b in
              frame("sessions-notices").crop((31, 144, 44, 156)).getdata())
    if red < 7:
        raise AssertionError("Failed pane has no red unread mark")
    if blue("sessions-night", tile) < 6 or blue("sessions-night", (109, 336, 231, 358)) < 18:
        raise AssertionError("Dark Chinese draft lost its tile or status")
    if blue("sessions-edit-tile", (18, 368, 42, 390)) < 4:
        raise AssertionError("Renaming hid the draft tile")
    if changed("sessions-new","sessions-menu",(80, 301, 395, 462)) < 420:
        raise AssertionError("Missing pending session commands")
    if changed("sessions-rename","sessions-pair",(10, 304, 258, 355)) < 90:
        raise AssertionError("The pending session editor did not change into a label")
    if changed("sessions-new","sessions-pair",(9, 346, 258, 435)) < 240:
        raise AssertionError("Missing the renamed second draft")
    if changed("sessions-pair","sessions-separate",(10, 408, 253, 557)) < 150:
        raise AssertionError("A new group did not appear below the first one")
    if changed("sessions-separate","sessions-background",(85, 520, 379, 738)) < 380:
        raise AssertionError("Background menu missing on a pending session")
    if changed("sessions-pair","sessions-restored",(11, 316, 251, 542)) > 120:
        raise AssertionError("Closing a separate draft group modified the first one")
    if changed("sessions-restored","sessions-started",(270, 46, 1145, 695)) < 1300:
        raise AssertionError("First launch did not switch from a draft to a conversation")
    if changed("sessions-sibling","sessions-complete",(10, 334, 253, 417)) < 100:
        raise AssertionError("Second launch did not replace the last pending tab")


def windows_agents_activity_rows(directory):
    """Check Activity subtitles, hover targets, animation, progress and folding on Windows."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    if changed("rows-all", "rows-dots", (226, 237, 246, 255)) < 2:
        raise AssertionError("The working dots did not animate")
    # Only the edited row contracts from 46 to 32 points. The next
    # program tile should move up by exactly that difference.
    before = frame("rows-dots").crop((19, 166, 41, 186))
    editing = frame("rows-rename").crop((19, 152, 41, 172))
    if (sum(ImageChops.difference(before, editing).convert("L").histogram()[28:]) > 14
            or changed("rows-dots", "rows-rename", (47, 79, 235, 116)) < 120):
        raise AssertionError("Activity rename did not replace just one two-line row")
    if changed("rows-dots", "rows-hover", (226, 237, 246, 255)) < 8:
        raise AssertionError("Hover did not replace the dots with the close button")
    if changed("rows-dots", "rows-hover", (46, 233, 222, 274)) > 12:
        raise AssertionError("Hover moved the selected row's title or subtitle")
    if changed("rows-hover", "rows-close", (223, 234, 248, 258)) < 20:
        raise AssertionError("The upper close button did not highlight")
    if changed("rows-all", "rows-idle-close", (228, 165, 250, 187)) < 12:
        raise AssertionError("The failed row has no centered close button")
    if changed("rows-idle-close", "rows-seen", (12, 157, 217, 197)) < 200:
        raise AssertionError("Failed row did not receive selection")
    if changed("rows-seen", "rows-fold", (15, 234, 253, 402)) < 400:
        raise AssertionError("Folding Working did not move Done up")
    if changed("rows-seen", "rows-finished", (149, 255, 222, 274)) < 32:
        raise AssertionError("Completed progress is still visible")
    if changed("rows-finished", "rows-night", (10, 51, 254, 401)) < 50000:
        raise AssertionError("Dark appearance did not reach the activity list")
    if changed("rows-night", "rows-regroup", (12, 280, 252, 397)) < 350:
        raise AssertionError("The new server group did not move the row")

    def color_count(name, rect, red=False):
        pixels = frame(name).crop(rect)
        rgb = zip(*[band.tobytes() for band in pixels.split()])
        if red:
            return sum(r > b + 45 and r > g + 30 for r, g, b in rgb)
        return sum(b > r + 45 and b > g + 20 for r, g, b in rgb)

    def unread(name, y):
        # The blue dot sits on the top right of the program tile.
        return color_count(name, (31, y - 11, 43, y + 1))

    if unread("rows-all", 300) < 5 or unread("rows-regroup", 378) < 5:
        raise AssertionError("Background work or regrouping swallowed unread completion")
    if unread("rows-all", 176) < 5 or unread("rows-seen", 176) > 2 or unread("rows-seen", 98) < 5:
        raise AssertionError("Reading one split must leave the other split unread")
    if changed("rows-idle", "rows-legacy", (14, 205, 250, 357)) < 300:
        raise AssertionError("Native records did not bring back the Working group")
    # The same row and title stay in Working when switching from a live
    # turn to native background-only work. Its age and unread dot change.
    if (changed("rows-regroup", "rows-legacy", (47, 237, 219, 274)) > 12
            or changed("rows-regroup", "rows-legacy", (221, 253, 248, 274)) < 20
            or unread("rows-regroup", 254) > 2):
        raise AssertionError("Native background work changed the label or retained the previous turn")
    if unread("rows-legacy", 254) < 5 or unread("rows-question", 98) < 5:
        raise AssertionError("The old server's background task or pending question lost its badge")
    if changed("rows-legacy", "rows-question", (14, 77, 250, 274)) < 350:
        raise AssertionError("A legacy question did not outrank background work")
    if changed("rows-question", "rows-idle", (14, 76, 250, 349)) < 350:
        raise AssertionError("Authoritative idle did not suppress stale status records")

    def badge_center(name):
        tile = frame(name).crop((32, 169, 43, 189))
        ys = [y for y in range(tile.height) for x in range(tile.width)
              for r, g, b in [tile.getpixel((x, y))] if b > r + 45 and b > g + 20]
        if len(ys) < 5:
            raise AssertionError(f"Missing unread completion mark in {name}")
        return sum(ys) / len(ys)

    start, peak, end = map(badge_center, ("rows-arrive", "rows-rise", "rows-settle"))
    if not 3.5 <= start - peak <= 5.5 or abs(end - start) > 0.5:
        raise AssertionError(f"Incorrect completion spring heights {start}, {peak}, {end}")
    for state in ("rows-rise", "rows-settle"):
        if changed("rows-arrive", state, (48, 177, 181, 197)) > 8:
            raise AssertionError("The title moved with the bouncing icon")
    if unread("rows-read", 187) > 2:
        raise AssertionError("Reading a completion did not clear its badge")

    # Release, Planning and Documentation must share the same clock even
    # when the main terminal window has focus.
    for name, peak in (("rows-back-first", 0), ("rows-back-next", 1)):
        image = frame(name).convert("L")
        for y in (187, 251, 283):
            levels = [image.crop((x, y - 4, x + 4, y + 4)).getextrema()[0]
                      for x in (228, 234, 240)]
            if any(level - levels[peak] < 25 for i, level in enumerate(levels) if i != peak):
                raise AssertionError(f"Wrong working dot in {name} at y={y}: {levels}")

    eye = (181, 15, 195, 27)
    tile = (31, 269, 43, 286)
    if (color_count("rows-muted-error", tile, red=True) < 5
            or color_count("rows-muted-wait", tile) < 5
            or changed("rows-muted-error", "rows-muted-wait", (47, 273, 180, 293)) < 95):
        raise AssertionError("Muted tab lost its error badge or waiting caption")
    if (color_count("rows-muted-error", eye) < 5
            or color_count("rows-muted-wait", eye) < 5
            or color_count("rows-muted-list", eye) > 2
            or color_count("rows-muted-read", eye) > 2
            or color_count("rows-muted-read", tile) > 2):
        raise AssertionError("The Activity eye or muted tab did not follow read state")
    if (unread("rows-mixed", 91) < 5 or unread("rows-mixed-read", 91) > 2
            or color_count("rows-mixed", eye) < 5 or color_count("rows-mixed-read", eye) > 2):
        raise AssertionError("A running legacy task interfered with an unread completion")


def windows_agents_visible_panes(directory):
    """Check Agents with actual shell and offline agent processes on a private server."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    if changed("visible-mixed", "visible-move", (11, 221, 254, 310)) < 250:
        raise AssertionError("The dragged agent did not lift in Studio")
    if changed("visible-mixed", "visible-ordered", (46, 234, 201, 299)) < 170:
        raise AssertionError("Studio did not show the new order")
    if changed("visible-ordered", "visible-start", (12, 263, 254, 334)) < 250:
        raise AssertionError("The pending launch did not appear")
    if changed("visible-start", "visible-hold", (12, 234, 254, 334)) > 25:
        raise AssertionError("The wrapper caused the selected conversation to jump")
    if changed("visible-hold", "visible-expire", (12, 263, 254, 334)) < 250:
        raise AssertionError("An ordinary shell remained after settling")
    if changed("visible-menu", "visible-close", (99, 162, 345, 433)) < 500:
        raise AssertionError("Missing split menu")
    if changed("visible-expire", "visible-close", (227, 145, 250, 165)) < 12:
        raise AssertionError("Missing pane close affordance")
    if changed("visible-close", "visible-survivor", (47, 108, 230, 220)) < 280:
        raise AssertionError("Split pair did not collapse to a single row")
    if changed("visible-survivor", "visible-night", (10, 52, 253, 268)) < 35000:
        raise AssertionError("Surviving conversations did not follow the dark theme")


def windows_agents_selection(directory):
    """Check the restored split, session fallback, keyboard navigation and drafts."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    def selected(name, y):
        gray = frame("select-" + name).convert("L")
        # Build notes remains unselected. Compare against it so a uniform
        # background cannot pass as a selection in either appearance.
        base = gray.getpixel((186, 91))
        marked = []
        for center in (91, 123, 155, 187, 219, 251, 283):
            strip = gray.crop((173, center - 6, 209, center + 6))
            direction = 1 if name == "night" else -1
            if sum(n for i, n in enumerate(strip.histogram())
                   if 12 <= (i - base) * direction <= 28) > 250:
                marked.append(center)
        if marked != [y]:
            raise AssertionError(f"Expected selection at {y} in {name}, found {marked}")

    for name, y in [("split", 155), ("restored", 283), ("docs", 219),
                    ("fallback", 187), ("keyboard", 251), ("draft", 283),
                    ("back", 187), ("night", 187)]:
        selected(name, y)
    if changed("select-night", "select-back", (0, 0, 260, 810)) < 100000:
        raise AssertionError("Agents did not switch to dark appearance")


def windows_agents_navigation(directory):
    """Check global thread navigation independently of sidebar grouping and draft insertion."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    # The first six live conversations span two sessions. Closing Meridian
    # moves Planning up by four rows. Adding a draft moves it down by one.
    for name, y, other in [("last", 283, 91), ("first", 91, 283), ("split", 155, 91),
                           ("other", 123, 155), ("open", 187, 91),
                           ("skip", 283, 91), ("night", 123, 91)]:
        gray = frame("jump-" + name).convert("L")
        base = gray.getpixel((186, other))
        strip = gray.crop((173, y - 6, 209, y + 6))
        direction = 1 if name == "night" else -1
        if sum(n for i, n in enumerate(strip.histogram())
               if 12 <= (i - base) * direction <= 28) < 350:
            raise AssertionError(f"Expected selection in {name} at y={y}")
    if changed("jump-split", "jump-closed", (10, 70, 252, 305)) < 850:
        raise AssertionError("Collapsing the selected session left its rows visible")
    if changed("jump-model", "jump-palette", (385, 88, 1000, 610)) < 7000:
        raise AssertionError("Model picker and command palette are indistinguishable")


def windows_agents_preferences(directory):
    """Check native Agents shortcut tips, settings lifetime and return to the selected pane."""
    from PIL import Image, ImageChops

    def frame(name, settings=False):
        with Image.open(directory / f"deck-tabs-prefs-{name}.png") as image:
            size = (740, 572) if settings else (1380, 860)
            if abs(image.width / image.height - size[0] / size[1]) > .02:
                raise AssertionError(f"Unexpected frame shape for {name}: {image.size}")
            return image.convert("RGB").resize(size, Image.Resampling.LANCZOS)

    def difference(a, b, rect):
        delta = ImageChops.difference(a.crop(rect), b.crop(rect)).convert("L")
        return sum(delta.histogram()[24:])

    menu = frame("list")
    if difference(menu, frame("match"), (410, 92, 970, 508)) < 12000:
        raise AssertionError("Host, session and agent search did not narrow the palette")
    if difference(menu, frame("night"), (414, 94, 964, 475)) < 140000:
        raise AssertionError("Missing dark command palette")
    current = frame("current")
    # Sidebar control is centred at x=106.75 and ends at y=38. Its help
    # and separate shortcut keycap share a 28 pt panel after a 5 pt gap.
    tip = frame("tip")
    switched = frame("tip-switch")
    if difference(current, tip, (36, 43, 177, 71)) < 450:
        raise AssertionError("Missing sidebar tooltip")
    if difference(current, tip, (119, 48, 166, 66)) < 55:
        raise AssertionError("Missing Ctrl+B keycap")
    if difference(current, switched, (170, 43, 310, 71)) < 450:
        raise AssertionError("Moving to Command Palette lost its shortcut tip")
    if difference(tip, switched, (44, 43, 133, 71)) < 320:
        raise AssertionError("Previous tooltip did not move with the pointer")
    dark_tip = frame("tip-night").convert("L")
    if sum(dark_tip.crop((162, 43, 311, 71)).histogram()[95:]) < 60:
        raise AssertionError("Dark mode New Tab shortcut is not visible")
    returned = frame("return")
    waiting, ready, follow, gone = [frame(f"side-{name}") for name in ("wait", "ready", "draft", "gone")]
    # The fixture has an unrelated multiline prompt below a two-turn side chat.
    if difference(returned, ready, (280, 362, 921, 691)) < 2200:
        raise AssertionError("Missing side chat above the prompt")
    if difference(waiting, ready, (282, 460, 920, 710)) < 160:
        raise AssertionError("Waiting for a turn did not change to an answer")
    if difference(ready, follow, (282, 574, 920, 723)) < 350:
        raise AssertionError("Follow-up editor or send control did not activate")
    if difference(follow, gone, (282, 398, 920, 706)) < 2200:
        raise AssertionError("Closed side chat is still visible")
    if difference(current, returned, (8, 49, 256, 326)) > 600:
        raise AssertionError("The sidebar changed while settings had focus")
    for image in (current, returned):
        if image.convert("L").getpixel((186, 91)) - image.convert("L").getpixel((186, 283)) < 12:
            raise AssertionError("Documentation did not remain selected")
    server = frame("server", True)
    integrations = frame("integrations", True)
    reused = frame("reuse", True)
    content = (200, 50, 727, 551)
    general = frame("general", True)
    ctrl = frame("ctrl-enter", True)
    if difference(general, frame("choices", True), (480, 48, 733, 221)) < 650:
        raise AssertionError("Send Message menu did not open")
    if difference(general, ctrl, (520, 80, 723, 122)) < 35:
        raise AssertionError("Send Message selection did not change")
    if difference(general, ctrl, (206, 134, 717, 208)) < 60:
        raise AssertionError("Shortcut help did not update")
    if difference(ctrl, frame("search", True), content) < 850:
        raise AssertionError("Composer search did not show the General result")
    if difference(general, server, content) < 4000:
        raise AssertionError("General and Server pages should be distinct")
    if difference(server, integrations, content) < 4500:
        raise AssertionError("Settings page transition is missing")
    if difference(integrations, reused, content) > 1500:
        raise AssertionError("Reopening the current settings window reset the current page")
    if difference(ctrl, frame("reopened", True), content) < 160000:
        raise AssertionError("Missing dark settings page after close and reopen")


def windows_agents_motion(directory):
    """Check native frames at held points on the sidebar spring and palette fades."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-motion-{name}.png") as image:
            return image.convert("L").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(left, right, box):
        delta = ImageChops.difference(left.crop(box), right.crop(box))
        return sum(delta.histogram()[12:])

    shown, clipping, hidden = map(frame, ("side", "clip", "hidden"))
    if changed(shown, frame("reopen"), (10, 50, 256, 310)) > 200:
        raise AssertionError("Reopening mid-collapse lost sidebar content")
    if changed(clipping, hidden, (10, 50, 119, 310)) < 350:
        raise AssertionError("The exiting sidebar disappeared too early")
    if changed(clipping, hidden, (142, 50, 258, 312)) > 60:
        raise AssertionError("The clipping edge did not follow the sidebar spring")
    if changed(clipping, hidden, (285, 100, 900, 320)) > 150:
        raise AssertionError("Conversation reflowed while the sidebar faded")

    # Sample the uniform dimming layer away from both dialog and text.
    def shade(name):
        return frame(name).getpixel((171, 430))

    light, dark = shade("side"), shade("search")
    if light - dark < 44:
        raise AssertionError("Missing command palette backdrop")
    for name in ("in", "out", "reverse"):
        if not dark + 7 < shade(name) < light - 7:
            raise AssertionError(f"Missing partial opacity in {name}")
    if abs(shade("out") - shade("reverse")) > 2:
        raise AssertionError("Rapid reopen jumped to a different opacity")
    selected = frame("click")
    if selected.getpixel((186, 155)) - selected.getpixel((186, 187)) < 12:
        raise AssertionError("Click during dismissal did not reach Release")
    if changed(frame("off"), frame("quiet"), (412, 90, 968, 508)) < 12000:
        raise AssertionError("Motion off did not switch the panel in a single step")


def windows_pane_header_reversal(directory):
    """Scale visible action centres with the pane, including both direction changes."""
    from math import cos, exp, sin, sqrt
    from PIL import Image

    def spring(t):
        # Natural pane spring in Appearance.swift. Each new transition
        # starts at the current presentation value.
        decay = 28.95 / 2
        omega = sqrt(340 - decay**2)
        return 1 - exp(-decay*t) * (cos(omega*t) + decay/omega * sin(omega*t))

    def positions(name, progress):
        with Image.open(directory / f"pane-motion-{name}.png") as frame:
            image = frame.convert("L").resize((1280, 800), Image.Resampling.LANCZOS)
        scale = .9 + .1 * progress
        y = round(419 - 206 * scale)
        result = []
        for index in range(6):
            # The 628 x 448 pane is centred at (958, 419). At rest its
            # six controls span 120 pt. A fixed-width row misses by 9 pt.
            x = 958 + (175 + index * 24) * scale
            left = round(x) - 10
            tile = image.crop((left, y - 9, left + 20, y + 9))
            dark, light = tile.getextrema()
            if light - dark < 12:
                raise AssertionError(f"Missing pane action {index} at {name}")
            glyph = tile.point(lambda v: 255 if v < light - (light - dark)*.4 else 0).getbbox()
            center = left + (glyph[0] + glyph[2]) * .5
            if abs(center - x) > 2:
                raise AssertionError(f"Pane action {index} at {name} centred at {center}, expected {x:.2f}")
            result.append(center)
        return result

    entry = spring(.07)
    partial = entry * (1 - spring(.04))
    for previous, following, progress in (("created", "minimize-start", entry),
                                          ("minimize-mid", "restore-start", partial)):
        before = positions(previous, progress)
        after = positions(following, progress)
        if any(abs(a - b) > 1 for a, b in zip(before, after)):
            raise AssertionError(f"Pane actions jumped at {following}: {before} -> {after}")
    positions("restore-mid", partial + (1 - partial) * spring(.07))
    positions("created-rest", 1)


def windows_pane_exit_header(directory):
    """Closing the last floating pane keeps its caption and all six action slots."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"pane-motion-close-{name}.png") as shot:
            return shot.convert("L").resize((1280, 800), Image.Resampling.LANCZOS)

    before, start, mid = map(frame, ("before", "start", "mid"))
    # Compare the text and action masks separately. Removing the backing plate
    # can change the color of the shadow but should never reflow the header.
    def ink(image, box, threshold):
        return image.crop(box).point(lambda p: 255 if p < threshold else 0)

    for part, box, minimum in (("title", (675, 201, 930, 227), 270),
                               ("path", (941, 201, 1108, 227), 125),
                               ("controls", (1121, 201, 1266, 227), 85)):
        a, b = [ink(image, box, 213) for image in (before, start)]
        count = a.histogram()[255]
        changed = ImageChops.difference(a, b).histogram()[255]
        if count < minimum or changed > count * .10:
            raise AssertionError(f"Pane {part} jumped on exit, {count} ink pixels, {changed} changed")
    # The pane contracts around its centre at x=958, y=419. Probe every
    # glyph independently to catch a control set rebuilt for the surviving tab.
    for x in (1133, 1157, 1181, 1205, 1229, 1253):
        at = round(958 + (x - 958) * .956)
        early = start.crop((x - 8, 202, x + 8, 222)).getextrema()[0]
        faded = mid.crop((at - 9, 211, at + 9, 233)).getextrema()[0]
        if not early < 209 or not early + 5 < faded < 231:
            raise AssertionError(f"Pane control at {x} failed to fade with its card, {early} -> {faded}")
    for part, box in (("title", (693, 211, 930, 233)), ("path", (946, 211, 1096, 233))):
        if ink(mid, box, 215).histogram()[255] < 80:
            raise AssertionError(f"Missing pane {part} during the exit spring")


def windows_preview_pane_hit(directory):
    """A second title line moves the pane rows. Rounded corners remain outside the buttons."""
    from PIL import Image, ImageStat

    with Image.open(directory / "tab-preview-long-title.png") as shot:
        title = shot.convert("L").resize((1280, 800), Image.Resampling.LANCZOS)

    # The fixture uses capital H throughout. The last strokes of the
    # second line should only appear at the baseline, unlike a clipped H.
    def ink(box):
        return sum(title.crop(box).histogram()[:190])

    for top in (118, 133):
        if ink((248, top, 467, top + 13)) < 300:
            raise AssertionError(f"Missing wrapped tab title at {top}")
    right = max((x for x in range(470, 502) if ink((x, 133, x + 1, 146))), default=0)
    if right < 477 or ink((right - 6, 133, right + 1, 139)) > 1 or ink((right - 6, 139, right + 1, 146)) < 2:
        raise AssertionError(f"Long preview title needs a visible trailing ellipsis at {right}")
    for top in (155, 192):
        if ink((242, top, 256, top + 14)) < 12:
            raise AssertionError(f"Pane icon did not follow the wrapped title at {top}")

    def strips(name):
        with Image.open(directory / f"tab-preview-{name}.png") as shot:
            image = shot.convert("L").resize((1280, 800), Image.Resampling.LANCZOS)
        # Sample the clear space after the icons and before either text line.
        return [ImageStat.Stat(image.crop((260, top, 355, top + 3))).mean[0]
                for top in (136, 173)]

    idle, over, corner = map(strips, ("split", "row", "row-corner"))
    if abs(idle[0] - over[0]) > 2 or not 7 <= idle[1] - over[1] <= 17:
        raise AssertionError(f"Only the second pane should highlight: {idle} -> {over}")
    if any(abs(a - b) > 2 for a, b in zip(idle, corner)):
        raise AssertionError(f"Preview highlight survived in a transparent corner: {idle} -> {corner}")


def windows_retiring_tab_mark(directory):
    """The outgoing Close must move with the tab and fade, without becoming a hit target."""
    from PIL import Image

    start, moving, y, scale = map(float, (directory / "strip-close-points.txt").read_text().split())
    if moving >= start - 10:
        raise AssertionError("The closing label did not move with the shrinking slot")

    def diagonals(name, x):
        with Image.open(directory / f"strip-motion-{name}.png") as shot:
            image = shot.convert("L")
        # Both strokes of the X must still be present. Sample each arm
        # separately so a row of working dots cannot pass as a close mark.
        def sample(dx, dy):
            return image.getpixel((round((x + dx) * scale - .5), round((y + dy) * scale - .5)))

        bg = sum(sample(dx, dy) for dx in (-6, 6) for dy in (-6, 6)) / 4
        # Inside the circular hover wash but outside either stroke, the
        # contrast against the track must also survive the first 55 ms.
        wash = sum(abs(sample(i, -7) - sample(i, -12)) for i in (-2, 0, 2)) / 3
        if wash < 4:
            raise AssertionError(f"Close hover wash disappeared in {name} ({wash:.1f})")
        # The cursor scenario may have switched to a dark appearance.
        return [max(abs(sample(sx * a, sy * b) - bg) for a in (2, 3, 4) for b in (2, 3, 4))
                for sx in (-1, 1) for sy in (-1, 1)]

    before = diagonals("before-close", start)
    during = diagonals("close", moving)
    if min(before) < 45 or min(during) < 24 or sum(during) < .35 * sum(before):
        raise AssertionError(f"Close glyph disappeared during removal: {before} -> {during}")


def windows_sidebar_tab_insertion(directory):
    """At 55 ms the selected pill follows the opening gap on either side."""
    from PIL import Image

    starts = []
    for side in ("left", "right"):
        with Image.open(directory / f"strip-motion-{side}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800))
        x = 160 if side == "left" else image.width - 160
        paper = image.getpixel((x, 155))[1]
        rows = [y for y in range(74, 140) if abs(image.getpixel((x, y))[1] - paper) > 15]
        # The animated insertion moves the existing selection down about
        # ten points without compressing it or exposing a second selection.
        if not rows or abs(rows[0] - 85) > 2 or abs(len(rows) - 32) > 2 or rows[-1] - rows[0] + 1 != len(rows):
            raise AssertionError(f"Incorrect selected row during {side} insertion: {rows}")
        starts.append(rows[0])
    if abs(starts[0] - starts[1]) > 1:
        raise AssertionError("Sidebar insertion differs between the left and right edges")


def windows_cursor_ime_cancel(directory):
    """A composition cancelled before the first paint should leave a lit VT caret."""
    from PIL import Image, ImageChops

    def input_row(name):
        with Image.open(directory / f"cursor-{name}.png") as image:
            return image.convert("RGB").resize((1280, 800)).crop((56, 104, 150, 129))

    lit = input_row("blink-on")
    if ImageChops.difference(lit, input_row("ime-cancel")).getbbox():
        raise AssertionError("Immediate IME cancellation left marked text or a hidden VT caret")


def windows_cursor_trail(directory, animated):
    """The underline moves to a steady block while the trail contracts independently."""
    from PIL import Image, ImageChops

    def green(name):
        with Image.open(directory / f"cursor-trail-{name}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800)).crop((36, 100, 410, 335))
        r, g, b = image.split()
        return ImageChops.subtract(g, ImageChops.lighter(r, b)).point(lambda v: 255 if v > 55 else 0)

    idle = green("idle")
    tip = idle.getbbox()
    if not tip or not 4 <= tip[2] - tip[0] <= 10 or not 11 <= tip[3] - tip[1] <= 17:
        raise AssertionError(f"Expected just the final block cursor, got {tip}")
    reach = {}
    for name in ("sweep", "retreat", "tapered"):
        frame = green(name)
        if ImageChops.subtract(idle, frame).histogram()[255] > 4:
            raise AssertionError(f"Trail obscured the caret during {name}")
        bounds = ImageChops.subtract(frame, idle).getbbox()
        reach[name] = tip[0] - bounds[0] if bounds else 0
    if not animated:
        if any(reach.values()):
            raise AssertionError(f"Unexpected motion with reduced animation {reach}")
    elif not (8 < reach["retreat"] < 45 and 80 < reach["sweep"] < 145 and reach["tapered"] > 145):
        raise AssertionError(f"Trail did not follow the diagonal or contract on time {reach}")


def windows_visibility_group(log):
    """App-wide toggle restores focus and skips previously minimized workspaces."""
    for step in ("visibility hid both workspaces",
                 "visibility restored both with original focus",
                 "visibility hid only the front workspace",
                 "visibility kept minimized workspace parked"):
        if f"lifecycle: {step}" not in log:
            raise AssertionError(f"Missing native visibility transition: {step}")


def windows_caption_jitter(before, trace, after, offsets, scale):
    """A split-header press moves the window only after four logical points."""
    if not offsets or len(trace) != len(offsets):
        raise AssertionError("Missing held split-header positions")
    for (dx, dy), position in zip(offsets, trace):
        if not 0 < dx * dx + dy * dy < (4 * scale) ** 2:
            raise AssertionError("Caption click fixture crossed the drag threshold")
        if position != before:
            raise AssertionError(f"Window moved during a split-header click at {(dx, dy)}")
    if after != before:
        raise AssertionError("Releasing a split-header click moved the window")


def windows_companion_lifecycle(terminal_pid, agents_pid, before, after, server_pid, host_pid):
    """Both GUIs can quit without destroying or duplicating the shared PTY."""
    roles = (terminal_pid, agents_pid, server_pid, host_pid)
    if not all(roles) or len(set(roles)) != 4:
        raise AssertionError("Terminal, Agents, Server and Host must have distinct processes")

    def identity(sessions):
        return [(s["session_id"], win["window_id"], block["block_id"])
                for s in sessions for win in s["windows"] for block in win["blocks"]]

    if len(before) != 1 or len(identity(before)) != 1 or identity(before) != identity(after):
        raise AssertionError("Session, window or PTY changed across frontend restart")


def windows_caption_frame(outer_size, client, region):
    """Check all four HWND edges before cropping a windowed drag capture."""
    # Even a region that clips exactly to the client can leave DWM composing
    # the original, larger frame behind it.
    outer = (0, 0, *outer_size)
    if client != outer or region != client:
        raise AssertionError(f"Window rim: HWND {outer}, client {client}, region {region}")


def windows_caption_contour(samples, *, restored, live_drag):
    """Compare the native region during a title-bar drag and after release."""
    if not samples or samples[-1][0] != "released":
        raise AssertionError("Missing final window contour")
    if live_drag and not any(phase == "held" for phase, *_ in samples):
        raise AssertionError("No restored window contour while holding the title bar")
    by_dpi = {}
    for phase, dpi, rect, arc in samples:
        # The OS may adjust the restored window's size to fit a work area.
        # Compare only the arc in that case. windows_caption_frame already
        # checked the outer bounds of each restored window.
        signature = arc if restored else (rect, arc)
        if by_dpi.setdefault(dpi, signature) != signature:
            raise AssertionError(f"Window contour changed at {phase} ({dpi} dpi)")


def windows_pane_context_tracking(frame):
    """A context drag keeps the active row in place across input methods."""
    def highlight(name, bounds):
        return {i for i, (r, g, b) in enumerate(frame(name).crop(bounds).getdata())
                if b - g > 58 and b - r > 38}

    area = (99, 114, 316, 186)
    expected = highlight("menu-link", area)
    for name in ("menu-key-takeover", "menu-primary-drag"):
        if len(expected) < 4000 or len(expected ^ highlight(name, area)) > 140:
            raise AssertionError(f"Terminal Copy Link highlight shifted during {name}")

    # The actual header context catcher starts at (54, 64). Ctrl-drag
    # hovers Relay to Agent before the final up over Rename Pane.
    if (len(highlight("menu-header-control", (61, 94, 253, 118))) < 3200
            or len(highlight("menu-header-control", (61, 70, 253, 91))) > 180):
        raise AssertionError("Pane header drag must highlight only the second command")


def windows_tab_context_tracking(frames):
    """Ctrl-drag and keyboard takeover should paint the same active row."""
    def selection(name, area):
        return {i for i, (r, g, b) in enumerate(frames[name].crop(area).getdata())
                if b - g > 58 and b - r > 40}

    # Compare the blank part of the row. The text and icon change between
    # Mute and Unmute, but the background and corner positions stay fixed.
    area = (252, 129, 415, 193)
    expected = selection("selected", area)
    for name in ("control-drag", "key-takeover"):
        if len(expected) < 3000 or len(expected ^ selection(name, area)) > 120:
            raise AssertionError(f"Tab menu highlight moved during {name}")
    if len(selection("caption", (240, 55, 330, 78))) < 1500:
        raise AssertionError("Caption right click did not select the second strip action")


def windows_shortcut_menu_drag(add_key, add_drag, reset_key, reset_drag):
    """A drag from the opener highlights the same row as arrow-key navigation."""
    for key, drag, area in (
        (add_key, add_drag, (309, 330, 500, 391)),
        (reset_key, reset_drag, (466, 95, 708, 191)),
    ):
        def highlighted(frame):
            return {i for i, (r, g, b) in enumerate(frame.crop(area).getdata())
                    if b - g > 65 and b - r > 40}

        expected, actual = highlighted(key), highlighted(drag)
        if len(expected) < 3000 or len(expected ^ actual) > 120:
            raise AssertionError("Shortcut menu drag highlight disagrees with keyboard selection")


def windows_sequence_hint_press(rest, held, outside):
    """The compact key hint tracks a press without expanding on mouse-down."""
    from PIL import ImageChops

    def changes(frame, bounds):
        delta = ImageChops.difference(rest.crop(bounds), frame.crop(bounds))
        return sum(max(pixel) > 12 for pixel in delta.getdata())

    label = (567, 744, 713, 773)
    if changes(held, label) < 100:
        raise AssertionError("Missing pressed state on the compact key hint")
    if changes(outside, label) > 24:
        raise AssertionError("Dragging off the compact key hint left it pressed")
    if changes(held, (425, 690, 855, 728)) > 24:
        raise AssertionError("Key hint expanded before release")


def windows_shortcut_conflict(recording, hint, conflict):
    """Delete leaves the existing binding intact. A prefix opens a modal confirmation."""
    from PIL import ImageChops

    row = (550, 256, 704, 275)
    if sum(ImageChops.difference(recording, hint).crop(row).convert("L").histogram()[30:]) > 32:
        raise AssertionError("Delete changed or closed the existing shortcut recorder")
    if sum(max(p) < 165 for p in hint.crop((547, 281, 705, 304)).getdata()) < 90:
        raise AssertionError("Missing modifier hint after Delete")
    for x, y in ((190, 45), (710, 475)):
        if sum(hint.getpixel((x, y))) - sum(conflict.getpixel((x, y))) < 45:
            raise AssertionError("Shortcut confirmation did not dim the entire Settings window")
    if sum(b - g > 50 and b - r > 45
           for r, g, b in conflict.crop((218, 285, 522, 376)).getdata()) < 1300:
        raise AssertionError("Missing confirmation button for the conflicting sequence")


def windows_guide_back_button(rest, held, corner):
    """The circular Back button loses its pressed appearance in a transparent corner."""
    from PIL import ImageChops

    def changes(frame):
        # Exclude the independently refreshed permissions badge and the title bar.
        area = (500, 535, 620, 730)
        diff = ImageChops.difference(rest.crop(area), frame.crop(area))
        return sum(max(pixel) > 7 for pixel in diff.getdata())

    if changes(held) < 75:
        raise AssertionError("The onboarding Back button did not dim on press")
    if changes(corner) > 12:
        raise AssertionError("The transparent corner kept the Back button pressed")


def windows_theme_scrollbar(held, released, compact):
    """At the trailing stop the thumb disappears without shifting the last theme."""
    from PIL import ImageChops

    track, cards = ((836, 688, 852, 721), (425, 620, 851, 680)) if compact else (
        (694, 201, 710, 230), (250, 128, 706, 190))
    delta = ImageChops.difference(held, released).convert("L")
    if sum(delta.crop(track).histogram()[30:]) < 66:
        raise AssertionError("The dragged theme scrollbar did not reach the trailing edge or stayed visible")
    if sum(delta.crop(cards).histogram()[20:]) > 16:
        raise AssertionError("The theme previews moved after the drag ended")


def windows_theme_card_menu(opened, selected):
    """The keyboard highlight stays inside the single row's six-point inset."""
    from PIL import ImageChops

    delta = ImageChops.difference(opened, selected)
    def changed(box):
        return sum(max(pixel) > 15 for pixel in delta.crop(box).getdata())
    if changed((365, 168, 481, 190)) < 1700:
        raise AssertionError("Missing keyboard highlight on the theme menu command")
    for box in ((360, 162, 486, 164), (360, 194, 486, 196), (359, 166, 361, 191)):
        if changed(box) > 8:
            raise AssertionError("Theme menu highlight leaked into the outer panel")


def windows_theme_picker_focus(settings):
    """The private hex editor yields focus to the slider without closing the picker."""
    from PIL import ImageChops

    field = settings["editor-picker"]
    slider = settings["editor-picker-step"]
    # Sample the two long edges outside the 65 x 22 text field, clear of
    # the insertion bar, validation outline and clipped corners.
    def blue_edges(frame):
        return sum(b - r > 50 and b - g > 25
                   for top in (152, 178)
                   for r, g, b in frame.crop((403, top, 456, top + 4)).getdata())
    if blue_edges(field) < 135 or blue_edges(slider) > 25:
        raise AssertionError("Hex focus ring did not follow keyboard focus")

    delta = ImageChops.difference(field, slider)
    # A 1% step moves the 13pt thumb by 1.68pt. Both the text echo and
    # the lightness control must update in the same frame.
    for box, minimum in [((402, 158, 457, 176), 15), ((365, 469, 390, 487), 12)]:
        if sum(delta.crop(box).convert("L").histogram()[25:]) < minimum:
            raise AssertionError(f"Missing color picker update in {box}")


def windows_theme_alert_button(settings):
    """The alert covers the draft without replacing it and tracks only a left press."""
    from PIL import ImageChops

    # A light Settings alert covers a dark preview. The selected name must
    # remain visible behind it after the one-character preedit is cancelled.
    editor, alert = settings['editor-standard'], settings['editor-alert']
    if sum(alert.crop((236, 216, 504, 340)).convert('L').histogram()[190:]) < 15000:
        raise AssertionError("Missing Settings alert above the dark draft")
    def name_ink(frame):
        name = frame.crop((125, 64, 370, 84)).convert('L')
        return name.point(lambda p: 255 if p >= 120 else 0).getbbox()
    before, behind = name_ink(editor), name_ink(alert)
    if not before or not behind or before[2] < 100 or abs(behind[2] - before[2]) > 4:
        raise AssertionError("Theme name shifted or preedit survived the alert")

    idle, held, outside = (settings['invalid-zh' + suffix] for suffix in ('', '-held', '-out'))
    # Sample the flat interior on either side of the localized label.
    for box in ((265, 381, 333, 389), (405, 381, 475, 389)):
        def changes(image):
            difference = ImageChops.difference(idle.crop(box), image.crop(box))
            return sum(difference.getchannel('G').histogram()[18:])
        if changes(held) < 440 or changes(outside) > 8:
            raise AssertionError(f"Theme alert press did not track the pointer in {box}")


def windows_caption_theme_reset(before, after, expected, restored):
    """A native theme refresh must preserve the restored window's four arcs."""
    if before != after:
        raise AssertionError("Theme change shifted the client or its corner contour")
    if expected is not None and restored != expected:
        raise AssertionError(f"DWM corner preference changed from {expected} to {restored}")


def windows_agents_reading(directory):
    """Check the rendered transcript on return, refresh and manual navigation."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-read-{name}.png") as image:
            return image.convert("L").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(left, right, box):
        delta = ImageChops.difference(left.crop(box), right.crop(box))
        return sum(delta.histogram()[12:])

    body = (286, 77, 918, 650)
    if changed(frame("remote-before"), frame("remote-after"), (286, 49, 918, 190)) < 250:
        raise AssertionError("Loading older remote messages did not reveal the previous page")
    history, other = frame("history"), frame("other")
    if changed(history, other, body) < 3000:
        raise AssertionError("The alternate session still shows the review transcript")
    for name in ("preview", "stable"):
        if changed(history, frame(name), body) > 150:
            raise AssertionError(f"Position lost during {name}")
    if changed(frame("bottom"), history, body) < 600 or changed(history, frame("new"), body) < 600:
        raise AssertionError("Missing jump to the new reply on return")
    moved = frame("scroll")
    if changed(moved, history, body) < 600:
        raise AssertionError("Manual scrolling did not move the viewport")
    for name in ("hold", "late"):
        if changed(moved, frame(name), body) > 150:
            raise AssertionError(f"Live update moved the reader during {name}")
    if changed(moved, frame("jump"), body) < 600:
        raise AssertionError("Jump to latest did not scroll")
    if changed(frame("dark"), frame("stream"), body) < 600:
        raise AssertionError("The longer streamed answer did not bring the end into view")

    def column(name):
        with Image.open(directory / f"deck-tabs-width-{name}.png") as image:
            return image.convert("L").resize((1380, 860), Image.Resampling.LANCZOS)

    # The wide bottom composer starts 20 points from the window edge.
    # A centered 820-point cap would leave this strip empty.
    narrow, wide, restored = map(column, ("narrow", "wide", "restored"))
    if changed(narrow, restored, body) > 150:
        raise AssertionError("Restoring the sidebar moved the conversation")
    if wide.getpixel((43, 768)) - wide.getpixel((9, 768)) < 5:
        raise AssertionError("The regular composer still uses the draft width limit")

    def fold(name):
        with Image.open(directory / f"deck-tabs-fold-{name}.png") as image:
            return image.convert("L").resize((1380, 860), Image.Resampling.LANCZOS)

    # A row expands downward, keeping what precedes it on screen. When
    # collapsing from below, the reply after the tool stays in place instead.
    for kind in ("thought", "burst", "diff"):
        before, opened = fold(kind), fold(kind + "-open")
        if changed(before, opened, (283, 65, 913, 228)) > 180:
            raise AssertionError(f"The history above {kind} moved during expansion")
        if changed(before, opened, (285, 500, 913, 665)) < 900:
            raise AssertionError(f"{kind} did not expand below the current position")
        end, closed = fold(kind + "-end"), fold(kind + "-closed")
        if changed(end, closed, (285, 80, 915, 442)) < 1100:
            raise AssertionError(f"The end of {kind} did not fold away")
        # The expanded thought card's bottom rule ends at y=627. Compare
        # the two following reply lines, excluding the disappearing rule.
        if changed(end, closed, (285, 630, 853, 699)) > 140:
            raise AssertionError(f"The reply following {kind} moved on collapse")
    if changed(fold("diff"), fold("settled"), (280, 68, 918, 658)) > 185:
        raise AssertionError("The settled file diff failed to return to the bottom")

    def wheel(name):
        with Image.open(directory / f"deck-tabs-wheel-{name}.png") as image:
            return image.convert("L").resize((1380, 860), Image.Resampling.LANCZOS)

    start, code, grid = map(wheel, ("start", "code", "grid"))
    if changed(start, code, body) < 250 or changed(code, grid, body) < 250:
        raise AssertionError("Horizontal input did not pan each wide Markdown section")
    for kind in ("code", "grid"):
        if changed(wheel(kind), wheel(kind + "-up"), body) < 1500:
            raise AssertionError(f"Vertical wheel input over {kind} failed to scroll the transcript")
    if changed(grid, wheel("back"), body) > 180:
        raise AssertionError("Jumping back to the bottom lost the nested scroll offsets")

    def quote(name):
        with Image.open(directory / f"deck-tabs-quote-{name}.png") as image:
            return image.convert("L").resize((1380, 860), Image.Resampling.LANCZOS)

    if changed(quote("selected"), quote("previous"), (282, 648, 918, 805)) < 400:
        raise AssertionError("The excerpt from the previous agent did not appear above the composer")


def windows_agents_tabs(directory):
    """Compare drag previews and drop targets to the native release states."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"deck-tabs-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, rect):
        delta = ImageChops.difference(frame(a).crop(rect), frame(b).crop(rect))
        return sum(delta.convert("L").histogram()[28:])

    def accent(name, rect):
        red, _, blue = frame(name).crop(rect).split()
        return sum(ImageChops.subtract(blue, red).histogram()[40:])

    if changed("lift", "escape", (0, 72, 286, 210)) < 350:
        raise AssertionError("Lifted capsule did not return after Escape")
    if changed("outside", "escape", (265, 89, 535, 201)) < 110:
        raise AssertionError("The floating tab did not follow the pointer outside the sidebar")
    if changed("escape", "ordered", (0, 72, 264, 213)) < 220:
        raise AssertionError("The split and neighboring tab did not exchange rows")
    if accent("folded", (0, 199, 264, 250)) < 90:
        raise AssertionError("Collapsed session did not show its target outline")
    if accent("insert", (0, 226, 264, 310)) < 160:
        raise AssertionError("The expanded session is missing its insertion marker")
    if changed("insert", "moved", (0, 83, 264, 320)) < 420:
        raise AssertionError("The destination did not receive the two split rows")
    if accent("new", (0, 291, 264, 367)) < 150:
        raise AssertionError("Missing new session slot below the last group")
    if changed("new", "created", (0, 77, 264, 369)) < 450:
        raise AssertionError("Missing the newly created session after release")


def windows_agents_drop(directory):
    """Verify the dashed attachment target and both editor and file drop results."""
    from PIL import Image, ImageChops

    def shot(name):
        with Image.open(directory / f"card-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def delta(a, b):
        difference = ImageChops.difference(a, b).convert("L")
        return sum(difference.histogram()[36:])

    def target(image):
        red, _, blue = image.split()
        ink = ImageChops.subtract(blue, red).point(lambda n: 255 if n > 48 else 0)
        # A horizontal row through the rounded line spans nearly the entire
        # composer. No individual chip, caret or icon produces a line like it.
        rows = [y for y in range(80, 835)
                if ink.crop((255, y, 1360, y + 1)).histogram()[255] > 165]
        if not rows or rows[-1] - rows[0] < 61:
            raise AssertionError("Missing rounded dashed outline on the Agents composer")
        return rows

    light = shot("hover")
    rows = target(light)
    target(shot("image-hover"))
    region = (255, rows[0] - 2, 1360, rows[-1] + 3)
    before, hover, after = (img.crop(region) for img in (shot("empty"), light, shot("leave")))
    if delta(before, hover) < 1000 or delta(before, after) > 180:
        raise AssertionError("Attachment feedback failed to appear or remained after leaving")
    if delta(after, shot("text").crop(region)) < 100:
        raise AssertionError("Dropped text did not appear in the draft")
    if delta(shot("text"), shot("files")) < 400:
        raise AssertionError("File attachment chips did not appear")
    if delta(shot("image-hover"), shot("image")) < 1200:
        raise AssertionError("Image drop did not dismiss the target")
    if delta(shot("remote"), shot("return")) < 800:
        raise AssertionError("Restoring the original draft did not restore its attachments")


def windows_tab_report_captions(states):
    """The question must stay identical across a server summary, a matching report and legacy data."""
    from PIL import ImageChops

    # Exclude the moving tile. The attention scenario checks its unread
    # mark separately on every frame, including the raw-report frame.
    def caption(key):
        return states[key].getchannel("G").crop((46, 110, 194, 136))

    for key in ("report", "legacy"):
        delta = ImageChops.difference(caption(key), caption("message"))
        if sum(delta.histogram()[16:]) > 10:
            raise AssertionError(f"Waiting question differs from the server caption in {key}")


def windows_activity_reporting_pane(frame):
    """A custom pane header cannot replace the program name in a grouped Activity row."""
    from PIL import ImageChops

    def row(state):
        image = frame(state)
        title = image.crop((1014, 86, 1200, 105))
        if sum(title.getchannel("G").histogram()[190:]) < 35:
            raise AssertionError(f"Missing program title for the reporting pane in {state}")
        return image.crop((982, 86, 1200, 120))

    diff = ImageChops.difference(row("reporting-split"), row("renamed-split"))
    if diff.convert("L").getextrema()[1] > 4:
        raise AssertionError("Renaming the pane changed the grouped Activity icon or program title")

    # The process in the card has not changed. Only the launcher icon in
    # the selected Activity row advertises the registered command.
    plain, studio, build, cleared = (frame(key) for key in (
        "process-card", "command-studio", "command-build", "command-cleared"))

    def changes(first, last, area):
        diff = ImageChops.difference(first.crop(area), last.crop(area))
        return sum(diff.convert("L").histogram()[15:])

    icon = (982, 91, 1011, 121)
    if changes(plain, studio, icon) < 30 or changes(studio, build, icon) < 3:
        raise AssertionError("Missing registered command icon or stale letter in Activity")
    if changes(plain, cleared, icon) > 4:
        raise AssertionError("Activity retained a command mark after removal")
    # The gap above the letter must expose the selected row's accent,
    # including at fractional DPI where its edges blend with the tile.
    accent = studio.getpixel((1150, 103))
    gap = max(sum(max(abs(a - b) for a, b in zip(studio.getpixel((x, y)), accent)) < 30
                  for x in range(998, 1004)) for y in range(105, 108))
    if gap < 3:
        raise AssertionError("The command mark covers the activity selection with an opaque halo")
    card = (691, 84, 967, 197)
    if sum(plain.crop(card).getchannel("G").histogram()[:185]) < 70:
        raise AssertionError("The split process card did not appear beside Activity")
    for marked in (studio, build, cleared):
        if changes(plain, marked, card) > 5 or changes(plain, marked, (1014, 86, 1200, 120)) > 5:
            raise AssertionError("A launcher replaced the displayed process or split description")


def windows_activity_session_question(frame, animated):
    """A session-grouped tab alternates the title with the question unless motion is disabled."""
    from PIL import ImageChops

    box = (1118, 111, 1220, 135)
    before = frame("explicit-idle").crop(box)
    after = frame("session-question").crop(box)
    changed = sum(ImageChops.difference(before, after).convert("L").histogram()[24:])
    if (animated and changed < 70) or (not animated and changed > 5):
        raise AssertionError(f"Unexpected question caption in the session list ({changed} pixels)")


def windows_activity_suffixes(frame):
    """Two long labels with matching prefixes must still be distinguishable in a narrow sidebar."""
    from PIL import ImageChops

    delta = ImageChops.difference(frame("suffix-wide"), frame("suffix-thin")).convert("L")
    # Leave the leading icon, animated working dots and age out of the comparison.
    for line, top in (("tab title", 83), ("session name", 99)):
        if sum(delta.crop((1090, top, 1120, top + 13)).histogram()[24:]) > 5:
            raise AssertionError(f"Long {line} lost its prefix")
        if sum(delta.crop((1150, top, 1224, top + 13)).histogram()[24:]) < 35:
            raise AssertionError(f"Long {line} lost its suffix")


def windows_activity_idle_filter(frame):
    """Hiding idle processes removes Lint while the working split keeps its position."""
    from PIL import ImageChops

    delta = ImageChops.difference(frame("explicit-idle"), frame("exclude-idle")).convert("L")
    if delta.crop((1050, 78, 1190, 102)).getextrema()[1] > 5:
        raise AssertionError("Toggling idle processes moved the working tab")
    if sum(delta.crop((1050, 110, 1190, 136)).histogram()[35:]) < 40:
        raise AssertionError("The explicitly idle process did not follow the session filter")


def windows_activity_close_tracking(directory):
    """Only the owner of Close gets the sidebar wash during a captured drag."""
    from PIL import Image

    def rows(state):
        with Image.open(directory / f"activity-list-{state}.png") as frame:
            image = frame.convert("RGB").resize((1280, 800))
        # Blank space between the captions and Close in the two working rows.
        return tuple(image.getpixel((136, y))[1] for y in (254, 300))

    ordinary, source = rows("hover")
    if ordinary - source < 4:
        raise AssertionError("The unselected working row did not highlight")
    for state, expected in (("close-hover", (ordinary, source)),
                            ("close-crossed", (ordinary, source)),
                            ("close-released", (source, ordinary))):
        actual = rows(state)
        if any(abs(a - b) > 2 for a, b in zip(actual, expected)):
            raise AssertionError(f"{state} highlighted the wrong working row: {actual}")


def windows_agents_prompt_history(frame):
    """A recalled dark draft wraps across two rows after Down restores it."""
    restored = frame("history-wrapped").convert("L")
    # The input is above the 26 pt directory and Git strip. A short
    # history entry or the insertion caret cannot fill either row.
    for y in (730, 751):
        band = restored.crop((304, y, 462, y + 19))
        if sum(band.histogram()[140:]) < 90:
            raise AssertionError(f"Missing wrapped draft text at y={y} after history navigation")


def windows_agents_composition_menu(frame):
    """Enter dismisses tiling, then Ctrl+K and Escape leave the IME draft visible."""
    opened = frame("composition-menu")
    composing = frame("composition")
    # Agents centers the green button at (71, 25), two points down and
    # right of the ordinary top strip. Sample the first four layout icons.
    def quadrants(image):
        return ["".join("1" if image.getpixel((46 + col * 53 + x, 84 + y))[1] < 166 else "0"
                        for y in (-5, 5) for x in (-7, 7)) for col in range(4)]

    layouts = ["1010", "0101", "1100", "0011"]
    if quadrants(opened) != layouts or quadrants(composing) == layouts:
        raise AssertionError("Agents layout menu failed to yield to candidate selection")
    restored = frame("composition-restored")
    for state in (opened, composing, restored):
        if state.crop((297, 730, 363, 754)).convert("L").getextrema()[0] > 170:
            raise AssertionError("Agents lost marked text during menu or shortcut handling")
    # Restoring the same preedit must not add text from the dismissed search.
    from PIL import ImageChops
    area = (297, 730, 490, 754)
    diff = ImageChops.difference(composing.crop(area), restored.crop(area)).convert("L")
    if sum(diff.histogram()[40:]) > 45:
        raise AssertionError("A late IME result changed the restored Agents prompt")


def windows_tile_press(corner):
    """Check passive hover cancellation and direct presses in the layout grid."""
    from PIL import ImageChops

    # Above the first terminal row, the left layout icon must remain absent
    # after clicking the middle button without moving off green.
    glyph = (31, 72, 56, 84)
    idle = corner("tile-dismissed").crop(glyph)
    clicked = corner("tile-middle-click").crop(glyph)
    if sum(ImageChops.difference(idle, clicked).getchannel("G").histogram()[25:]) > 8:
        raise AssertionError("A stationary middle click revealed the green button menu")

    # The original window frame is checked in visual_tiles before release.
    # Compare the heading and both grid rows, excluding the surrounding shadow.
    box = (19, 43, 229, 132)
    for state, reference in (("tile-item-outside", "tile-menu"),
                             ("tile-item-cross", "tile-menu"),
                             ("tile-item-released", "tile-keyboard-over-pointer"),
                             ("tile-item-return", "tile-item-held")):
        current = corner(state).crop(box)
        expected = corner(reference).crop(box)
        if ImageChops.difference(current, expected).getbbox():
            raise AssertionError(f"{state} layout grid or heading changed from {reference}")

    # Fill and Center share the same 16 by 12 screen outline. Their blue
    # interiors have different dimensions but the same center of mass.
    def center_of_ink(y):
        mask = corner("tile-menu").crop((26, y - 6, 46, y + 6))
        points = [(x, v) for x in range(mask.width) for v in range(mask.height)
                  for r, g, b in [mask.getpixel((x, v))] if b - r > 100 and b - g > 45]
        if not points:
            raise AssertionError(f"Missing layout glyph at {y}")
        return len(points), sum(x for x, _ in points) / len(points), sum(v for _, v in points) / len(points)

    fill, center = center_of_ink(158), center_of_ink(185)
    if not (0.32 < center[0] / fill[0] < 0.7 and abs(fill[1] - center[1]) < 0.7
            and abs(fill[2] - center[2]) < 0.7):
        raise AssertionError(f"Center icon does not match its window placement: {fill}, {center}")

    for name, expected in (("tile-menu", (245, 245, 247)), ("tile-chinese", (43, 43, 46))):
        surface = corner(name).getpixel((206, 52))
        if max(abs(a - b) for a, b in zip(surface, expected)) > 5:
            raise AssertionError(f"Window menu inherited the terminal theme in {name}: {surface}")


def windows_tile_recovery(corner):
    """All three controls respond to hovering red after recovering a clipped frame."""
    from PIL import ImageChops

    reference = corner("lights-hover")
    restored = corner("tile-recovered")
    for x in (23, 46, 69):
        area = (x - 7, 16, x + 7, 30)
        diff = ImageChops.difference(reference.crop(area), restored.crop(area))
        if any(sum(channel.histogram()[25:]) > 8 for channel in diff.split()):
            raise AssertionError(f"Window control at {x} changed after restoring the window")


def windows_fullscreen_retraction(directory):
    """A quick edge pass and a full reveal must leave the same title strip."""
    from PIL import Image, ImageChops

    with Image.open(directory / "main-light.png") as main:
        scale = main.width / 1280
    area = (0, 0, round(75 * scale), round(28 * scale))

    def strip(state):
        with Image.open(directory / f"fullscreen-{state}.png") as frame:
            return frame.crop(area).convert("RGB")

    hidden = strip("hidden")
    for state in ("away", "leave", "drag-release", "cancelled"):
        if ImageChops.difference(hidden, strip(state)).getbbox():
            raise AssertionError(f"Fullscreen title strip differs after {state}")


def windows_refused_terminal_input(directory):
    """Rejected paste preserves the selection. Typing returns to the live cursor."""
    from PIL import Image

    for state, green in (("restored", 214), ("rejected-text", 244)):
        with Image.open(directory / f"focus-{state}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800))
        if any(abs(image.getpixel(point)[1] - green) > 10 for point in ((20, 84), (40, 96), (50, 84))):
            raise AssertionError(f"Unexpected text selection after {state}")


def windows_service_picker(frame):
    """Pointer tracking and keyboard focus move the highlight, never the saved check."""
    from PIL import ImageChops

    def accent(image, box):
        return sum(n for n, (r, g, b) in image.crop(box).getcolors(20000)
                   if b - g > 65 and b - r > 40)

    first = (524, 356, 713, 378)
    second = (524, 382, 713, 404)
    held = frame("platform-held")
    if accent(held, first) < 3300 or accent(held, second) > 30:
        raise AssertionError("Pressing the platform button did not open on Feishu")
    for name in ("platform-drag", "platform-row-held"):
        image = frame(name)
        if accent(image, first) > 30 or accent(image, second) < 3300:
            raise AssertionError(f"{name} did not track the second platform")
        if image.crop((530, 360, 545, 374)).convert("L").getextrema()[0] > 130:
            raise AssertionError(f"{name} prematurely removed the check from Feishu")
    outside = frame("platform-outside")
    if accent(outside, first) + accent(outside, second) > 30:
        raise AssertionError("Dragging outside the platform popup left an active option")
    if outside.crop((530, 360, 545, 374)).convert("L").getextrema()[0] > 130:
        raise AssertionError("Dragging outside removed the platform checkmark")
    # Cancel on release must restore the original control, including the
    # draft's selected label, independently of other fields and the caret.
    box = (526, 341, 710, 406)
    diff = ImageChops.difference(frame("platform-cancel").crop(box),
                                 frame("integrations-manual").crop(box))
    if sum(diff.getchannel("G").histogram()[14:]) > 55:
        raise AssertionError("Platform drag-out changed the saved choice or left its menu visible")


def windows_agent_picker(frame):
    """Typing cu selects Cursor while the task's actual agent stays Codex."""
    for state, y in (("pickers", 214), ("picker-hover", 240), ("picker-prefix", 318)):
        image = frame(state)
        row = image.crop((238, y - 11, 426, y + 11))
        if sum(n for n, (r, g, b) in row.getcolors(5000) if b - g > 65 and b - r > 40) < 3300:
            raise AssertionError(f"{state} highlighted the wrong agent")
    for state in ("picker-hover", "picker-prefix"):
        after = frame(state)
        if after.crop((243, 207, 257, 221)).convert("L").getextrema()[0] > 140:
            raise AssertionError(f"{state} committed a different agent")


def windows_schedule_editor(frame):
    """The task form scrolls between the fixed sheet header and action row."""
    from PIL import ImageChops

    def changed(a, b, box):
        delta = ImageChops.difference(a.crop(box), b.crop(box))
        return sum(delta.getchannel("G").histogram()[12:])

    def count(image, box, check):
        return sum(n for n, rgb in image.crop(box).getcolors(10000) if check(*rgb))

    for state in ("editor", "new-zh", "trigger-interval-dark"):
        sheet = frame(state)
        # The same 28 pt blue tile holds a pencil or a calendar glyph,
        # independently of the settings accent.
        tile = (91, 27, 119, 57)
        blue = count(sheet, tile, lambda r, g, b: b > 210 and b - r > 120 and b - g > 86)
        white = count(sheet, (96, 31, 114, 51), lambda r, g, b: min(r, g, b) > 200)
        if blue < 550 or white < 8:
            raise AssertionError(f"{state} missing sheet tile or symbol: {blue}, {white}")

    initial, held, bottom, returned = [frame(name) for name in (
        "selection", "editor-held", "editor-bottom", "editor-returned")]
    # A blank strip just inside the left inset crosses two separate groups.
    surface = initial.getpixel((85, 155))[1]
    for y in (160, 265, 372, 406):
        if not 4 <= surface - initial.getpixel((96, y))[1] <= 11:
            raise AssertionError(f"Task card background missing at y={y}")
    if initial.getpixel((96, 318))[1] != surface:
        raise AssertionError("Task sections lost their vertical spacing")
    for box in ((84, 18, 655, 72), (85, 516, 655, 553)):
        if changed(initial, bottom, box) > 12:
            raise AssertionError("Task editor title or actions scrolled with the form")
    if changed(initial, held, (656, 76, 669, 508)) < 400:
        raise AssertionError("No expanded task editor thumb")
    if changed(initial, held, (85, 80, 653, 506)) > 12:
        raise AssertionError("Grabbing the editor thumb moved the field selection")
    if changed(initial, bottom, (98, 85, 641, 505)) < 1400:
        raise AssertionError("Task editor stayed on the first card")
    # The 20 pt outer padding precedes the first scroll item. Revealing that
    # item aligns its heading with the viewport and focuses Model, not Name.
    before = initial.crop((98, 95, 223, 286))
    after = returned.crop((98, 75, 223, 266))
    if sum(ImageChops.difference(before, after).getchannel("G").histogram()[12:]) > 12:
        raise AssertionError("Tab did not reveal the complete execution card")
    if count(returned, (230, 215, 460, 242), lambda r, g, b: b - g > 70 and b - r > 45) < 240:
        raise AssertionError("Tab did not focus the Model input")
    if count(initial, (289, 135, 324, 153), lambda r, g, b:
             165 < g < 224 and b - g > 20 and b - r > 12) < 170:
        raise AssertionError("Name drag omitted the final release position")


def windows_schedule_history_scroll(frame):
    """Only the run list scrolls. Its overlay thumb fades without moving the cards."""
    from PIL import ImageChops

    initial = frame("runs-range")
    held, bottom, idle, home = [frame("history-scroll-" + state)
                                for state in ("held", "bottom", "idle", "home")]

    def changed(a, b, box):
        diff = ImageChops.difference(a.crop(box), b.crop(box))
        return sum(diff.getchannel("G").histogram()[12:])

    rail = (615, 120, 629, 464)
    cards = (128, 137, 610, 450)
    expanded = changed(initial, held, rail)
    resting = changed(bottom, idle, rail)
    if resting < 100 or expanded < resting * 1.3:
        raise AssertionError(f"History thumb did not expand or fade: {expanded}, {resting}")
    if changed(initial, held, cards) > 12 or changed(bottom, idle, cards) > 12:
        raise AssertionError("Grabbing or fading the history thumb moved a run card")
    if changed(initial, bottom, cards) < 650 or changed(initial, home, cards) > 12:
        raise AssertionError("History drag or Home failed to preserve the selected run")
    if changed(initial, home, rail) < 100 or changed(idle, initial, rail) > 12:
        raise AssertionError("History indicator did not hide at rest and reappear for Home")
    for region in ((115, 66, 625, 115), (115, 473, 625, 502)):
        if changed(initial, bottom, region) > 12:
            raise AssertionError("Scrolling history also moved its title or Close button")


def windows_schedule_history_button(frame, *, standalone):
    """Dragging to the same corner stays pressed only in the terminal sheet."""
    from PIL import ImageChops, ImageStat

    idle, held, edge, cancel, dismissed = [
        frame("history-close-" + name).getchannel("G")
        for name in ("idle", "held", "edge", "cancel", "dismissed")]

    def changed(a, b):
        area = (556, 478, 612, 504)
        return sum(ImageChops.difference(a.crop(area), b.crop(area)).histogram()[6:])

    # Compare the painted top-right shoulder with the sheet just outside.
    baseline = ImageStat.Stat(idle.crop((614, 480, 619, 484))).mean[0]
    shoulder = ImageStat.Stat(idle.crop((607, 480, 609, 482))).mean[0]
    if (baseline - shoulder < 4) != standalone:
        raise AssertionError("Run History Close has the wrong corner shape for its window")
    if changed(idle, held) < 620 or changed(idle, cancel) > 22:
        raise AssertionError("Run History Close failed to press or cancel after dragging out")
    if changed(edge, idle if standalone else held) > 22:
        raise AssertionError("Run History press feedback differs from its painted outline")
    outside = (28, 458, 86, 508)
    if ImageStat.Stat(dismissed.crop(outside)).mean[0] - ImageStat.Stat(idle.crop(outside)).mean[0] < 35:
        raise AssertionError("Run History did not finish dismissing")


def windows_schedule_refresh(frame):
    """The action under a held pointer changes from Pause to Resume on refresh."""
    from PIL import ImageChops

    original = frame("connected")
    pressed = frame("toggle-held")
    paused = frame("toggle-refreshed")

    def changed(first, second, region):
        diff = ImageChops.difference(first.crop(region), second.crop(region))
        return sum(diff.getchannel("G").histogram()[6:])

    # The header subtitle shares its column with the title. Keep all text
    # clear of the count and Add Task column, even on the wrapped line.
    if min(original.crop((603, 92, 707, 115)).getchannel("G").getextrema()) < 168:
        raise AssertionError("Schedule subtitle ran underneath the Add Task button")
    if changed(original, pressed, (335, 191, 404, 224)) < 450:
        raise AssertionError("Pause has no visible press feedback")
    if changed(original, pressed, (255, 191, 331, 224)) > 12:
        raise AssertionError("Pause press darkened the neighboring Run Now button")
    if changed(original, paused, (243, 133, 437, 158)) < 95:
        raise AssertionError("Task status did not change after the refresh")
    if changed(original, paused, (335, 191, 405, 224)) < 115:
        raise AssertionError("Pause was not replaced with Resume")
    if changed(original, paused, (245, 255, 705, 340)) > 20:
        raise AssertionError("Refreshing the first task changed the second row")


def windows_requested_session(frame):
    """An explicit New Session after Stop replaces the read-only terminal."""
    from PIL import ImageChops
    old, new = frame("crash"), frame("requested")
    # Ignore transient banners and compare the terminal area above them.
    width, height = old.size
    change = ImageChops.difference(old, new).convert("L")
    region = change.crop((0, height // 12, width, height * 3 // 4))
    if sum(region.histogram()[26:]) < 100:
        raise AssertionError("The requested server session still shows the stopped terminal")


def windows_server_card_labels(metrics):
    """The Feishu prompt should align as a block in both settings windows."""
    rows = {(page, label): (dy, ratio)
            for page, label, _, _, dy, ratio, _ in metrics}
    prompt = [rows["schedules", name] for name in (
        "Connect Feishu", "Connection required", "Go to Feishu Settings")]
    offset = max((dy for dy, _ in prompt), key=abs)
    if abs(offset) > .75:
        raise AssertionError(f"Feishu prompt text shifted vertically by {offset:+.2f} pt")
    for page, labels in (
        ("integrations", ("Agent description", "Permanent URL hint", "Feishu connection hint", "Existing bot")),
        ("remoteHosts", ("Host subtitle", "Empty list", "Relay status")),
    ):
        difference = sum(abs(rows[page, name][1] - 1) for name in labels) / len(labels)
        if difference > .065:
            raise AssertionError(f"{page} secondary labels differ from macOS by {difference:.1%}")


def windows_server_token_refresh(frame):
    """Releasing a held control after a token change leaves the new value hidden."""
    from PIL import ImageChops

    hidden = frame("-token-hidden").getchannel("G")
    for action in ("show", "copy"):
        current = frame("-token-cancel-" + action).getchannel("G")
        # Ignore hover on the eye and the edges of the copy capsule.
        for area in ((500, 532, 588, 553), (642, 535, 703, 549)):
            diff = ImageChops.difference(hidden, current).crop(area)
            if sum(diff.histogram()[24:]) > 20:
                raise AssertionError(f"Token changed during a press but {action} still fired")


def windows_agent_startup_title(directory):
    """The unnamed agent and its folder appear once, before the store title arrives."""
    from PIL import Image, ImageChops

    def frame(state):
        with Image.open(directory / f"restore-{state}.png") as shot:
            return shot.convert("L").resize((1280, 800))

    startup = frame("startup")
    before = frame("before")

    # A long executable title would keep the text dark across both areas.
    # Compare foreground contrast within each header because tab and pane
    # directories use different secondary colors.
    for title, folder in (((38, 52, 76, 76), (92, 52, 207, 76)),
                          ((220, 10, 260, 36), (270, 10, 363, 36))):
        name = startup.crop(title)
        directory = startup.crop(folder)
        if sum(name.histogram()[:135]) < 35 or sum(directory.histogram()[:200]) < 60:
            raise AssertionError("Missing agent name or working directory at startup")
        if directory.getextrema()[0] - name.getextrema()[0] < 25:
            raise AssertionError("The executable path occupied the agent title")
    diff = ImageChops.difference(startup, before)
    for area in ((38, 52, 225, 76), (221, 10, 365, 36)):
        if sum(diff.crop(area).histogram()[40:]) < 100:
            raise AssertionError("The conversation title did not replace the launch title")


def windows_directory_keys(directory):
    """Check the two list origins, bottom wrap and an edited-away selection."""
    from pathlib import Path
    from PIL import Image

    def load(folder, name):
        with Image.open(folder / f"{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    def selection(frame):
        return [y for y in range(130, 566)
                if sum(b - g > 50 and b - r > 48 for r, g, b in
                       (frame.getpixel((x, y)) for x in range(480, 800, 4))) >= 50]

    baselines = Path(__file__).parent / "baselines"
    for state, native in (("top", "palette-go-to-directory"), ("theme", "theme-page-dark")):
        expected = selection(load(baselines, native))
        actual = selection(load(directory, f"directory-keys-{state}"))
        if (len(expected) < 25 or abs(len(actual) - len(expected)) > 2 or
                any(abs(a - b) > 2 for a, b in zip(actual, expected))):
            raise AssertionError(f"First selected row in {state} is misplaced: {actual}")
    bottom = selection(load(directory, "directory-keys-last"))
    if not 26 <= len(bottom) <= 29 or not 550 <= bottom[-1] <= 559:
        raise AssertionError(f"Wrapped directory selection clipped or missing: {bottom}")
    empty = load(directory, "directory-keys-empty")
    legend = empty.crop((545, 143, 735, 183))
    if selection(empty) or sum(n for n, color in legend.getcolors(8192) if max(color) < 190) < 80:
        raise AssertionError("No matching folders message missing or old row still selected")


def windows_pane_topics(directory):
    """Check header commands and keyboard selection of recently focused siblings."""
    from pathlib import Path
    from PIL import Image

    for name, center in (("bind", 137), ("sync", 137), ("unbind", 162), ("partner", 137)):
        with Image.open(directory / f"pane-topic-{name}.png") as shot:
            frame = shot.convert("RGB").resize((1280, 800))
        active = [y for y in range(75, 350)
                  if sum(b - g > 58 for r, g, b in
                         (frame.getpixel((x, y)) for x in range(338, 373))) >= 27]
        if not 22 <= len(active) <= 27 or any(abs(y - center) > 15 for y in active):
            raise AssertionError(f"Pane menu {name} selection is missing or misplaced: {active}")
        for start, end in ((130, 150), (156, 270)):
            patch = frame.crop((start, center - 9, end, center + 9))
            ink = sum(count for count, rgb in patch.getcolors(4096) if min(rgb) > 190)
            if ink < (25 if start == 130 else 150):
                raise AssertionError(f"Pane menu {name} icon or label missing")
        if name == "partner":
            # Every other enabled action uses the same accent and icon column.
            # The last three groups have a nine-pixel separator before them.
            for y in (87, 112, 162, 187, 212, 246, 271, 305, 330, 364):
                patch = frame.crop((130, y - 9, 152, y + 9))
                ink = sum(n for n, (_, g, b) in patch.getcolors(4096) if b - g > 42)
                if ink < 12:
                    raise AssertionError(f"Missing pane menu icon at y={y}")

    # The first two siblings share one heading. Arrow Down moves exactly one
    # double-line row, with no intervening heading or viewport jump.
    def selected_lines(frame):
        # Sample both insets, outside the variable-width CJK text and badges.
        return [y for y in range(135, 245)
                if all(sum(b - g > 50 and b - r > 48 for r, g, b in
                           (frame.getpixel((x, y)) for x in range(start, start + 5))) >= 3
                       for start in (485, 790))]

    # The Chinese heading has a different line height than the English one.
    # Take its first row origin and the two-line height from the native captures.
    baselines = Path(__file__).parent / "baselines"
    with Image.open(baselines / "language-chinese-palette.png") as shot:
        chinese = selected_lines(shot.convert("RGB").resize((1280, 800)))
    with Image.open(baselines / "palette-agent-relay.png") as shot:
        relay = selected_lines(shot.convert("RGB").resize((1280, 800)))
    if not chinese or len(relay) < 28:
        raise AssertionError("Missing selected row in the macOS palette references")
    for name, index in (("siblings", 0), ("next", 1), ("note", 0)):
        with Image.open(directory / f"pane-relay-{name}.png") as shot:
            frame = shot.convert("RGB").resize((1280, 800))
        selected = selected_lines(frame)
        expected = chinese[0] + index * (len(relay) + 2)
        if (abs(len(selected) - len(relay)) > 2 or abs(selected[0] - expected) > 2
                or selected[-1] - selected[0] + 1 != len(selected)):
            raise AssertionError(f"Sibling handoff selection {name} misplaced: {selected}")
        for top, bottom, minimum in ((1, 16, 100), (17, 30, 24)):
            line = frame.crop((490, selected[0] + top, 658, selected[0] + bottom))
            if sum(n for n, color in line.getcolors(4096) if min(color) > 165) < minimum:
                raise AssertionError(f"Sibling handoff {name} lost title or subtitle")


def windows_sidebar_insertion_marks(frames):
    """A session reorder cancels the insertion mark before the held button is released."""
    def insertion(image):
        return [y for y in range(70, 110) if all(
            image.getpixel((x, y))[2] - image.getpixel((x, y))[1] > 65 for x in (22, 60, 87))]

    # 2 pt slot, 10 pt inset inside the tab, unaffected by the capsule.
    for key, start in (("drop-first", 75), ("drop-expanded", 75), ("drop-last", 105)):
        image = frames[key]
        line = insertion(image)
        if line != [start, start+1] or image.getpixel((10, 66))[1] > 229:
            raise AssertionError(f"{key} group highlight or insertion line incorrect: {line}")
    if insertion(frames['drop-revoked']):
        raise AssertionError("The sidebar insertion mark survived a session reorder")


def windows_session_targets(directory):
    """Keep host-relative and local New Session rows visually distinct by context."""
    from PIL import Image

    def frame(name):
        with Image.open(directory / f"target-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    # Use the empty strip after the title and before the shortcut. Four
    # menus show the same text but place it in different sections.
    for state, x, y in (("title", 298, 89), ("strip", 810, 65), ("hold", 1235, 78),
                        ("left", 256, 135), ("right", 1155, 135),
                        ("this-pc", 521, 160), ("studio", 939, 185)):
        image = frame(state)
        selected = [row for row in range(30, 228) if sum(
            b - g > 58 for _, g, b in (image.getpixel((col, row)) for col in range(x, x + 16))
        ) >= 14]
        if not (22 <= len(selected) <= 27 and all(abs(row - y) <= 15 for row in selected)):
            raise AssertionError(f"Wrong session action in {state}: {selected[:3]} ... {selected[-3:]}")
        if state in ("this-pc", "studio"):
            # A laptop identifies the local computer. The saved host has a globe.
            left = 373 if state == "this-pc" else 791
            for center in (160, 185):
                lo, hi = image.crop((left + 11, center - 9, left + 32, center + 9)).convert("L").getextrema()
                if hi - lo < 44:
                    raise AssertionError(f"Missing host symbol in {state} at {center}")

    for state in ("popup", "named"):
        image = frame(state)
        for box in ((48, 64, 162, 86), (48, 100, 174, 122), (48, 137, 170, 159)):
            low, high = image.crop(box).convert("L").getextrema()
            if high - low < 35:
                raise AssertionError(f"Missing {state} search, row or footer at {box}")


def windows_tab_context_click(frames):
    """The tab close control and tab body share the same context menu."""
    # The fourth tab moves with the window font and sidebar preferences.
    # Locate the first highlighted menu item instead of assuming a tab width.
    right = frames["menu-right"]
    points = [x for x in range(1280)
              if right.getpixel((x, 40))[2] - right.getpixel((x, 40))[1] > 58]
    if len(points) < 185 or not 294 <= points[-1] - points[0] <= 301:
        raise AssertionError("No full-width Rename Tab selection at the close control")
    # Exclude the shadow and corners. The menu includes the two commands,
    # the move group and Close Tab, with two nine-point section dividers.
    box = (points[0], 28, points[-1] + 1, 196)
    if right.crop(box).tobytes() != frames["menu-control"].crop(box).tobytes():
        raise AssertionError("Control-click changed tab commands, highlight or menu placement")


def windows_customize_view(frames):
    """Check the toolbar press sequence and Customize View at 1280 x 800."""
    # The right drag selects Activity. After cancellation neither the
    # selection nor any of the three menu labels should still be visible.
    highlight = (305, 37, 370, 48)
    if frames["context-drag"].getchannel("G").crop(highlight).getextrema()[1] > 175:
        raise AssertionError("The opening drag did not highlight Activity")
    # A shell prompt may occupy the first terminal row behind the menu.
    # Compare the label bands away from the text cursor and the pane header.
    cleared = frames["context-cancel"].getchannel("G")
    for y in (42, 67, 92):
        if cleared.crop((250, y - 3, 360, y + 3)).getextrema()[0] < 195:
            raise AssertionError(f"The cancelled toolbar menu is still visible at {y}")
    # Sample the wash above the command glyph. The hit area is 30 pt,
    # while the resting, hover and held states draw within a 28 pt disc.
    def wash(stage):
        patch = frames[stage].crop((181, 13, 191, 17)).getchannel('G')
        return sum(i * n for i, n in enumerate(patch.histogram())) / 40

    rest, hover, pressed, returned, cancelled = map(wash, (
        'press-outside', 'tip-dismissed', 'pressed', 'press-return', 'press-cancel'))
    if not (rest > hover + 6 and hover > pressed + 7):
        raise AssertionError(f'Indistinct titlebar button states {rest}, {hover}, {pressed}')
    if abs(pressed - returned) > 3 or abs(cancelled - hover) > 3:
        raise AssertionError('Reenter or cancellation left the wrong button state')
    for name, first, count, checked, selected in (
        ("styles-tabs", 158, 3, 0, 0),
        ("styles-tabs-right", 158, 3, 0, 2),
        ("styles-sidebar", 253, 3, 2, 0),
        ("styles-panes", 183, 2, 0, 0),
        ("styles-panes-compact", 180, 2, 1, 0),
    ):
        image = frames[name].getchannel("G")
        for row in range(count):
            y = first + 25 * row
            active = row == selected

            def ink(x, width):
                pixels = image.crop((x, y - 8, x + width, y + 8)).getdata()
                return sum(g > 145 if active else g < 160 for g in pixels)

            if (ink(587, 16) >= 6) != (row == checked):
                raise AssertionError(f"{name} row {row} has the wrong checkmark")
            if ink(608, 17) < 20 or ink(631, 32) < 24:
                raise AssertionError(f"{name} row {row} is missing its icon or label")
            if (image.getpixel((756, y)) < 145) != active:
                raise AssertionError(f"{name} selection did not track keyboard focus")
        # The middle column is text only, without a blank icon slot.
        if image.crop((802, first - 8, 824, first + 8)).getextrema()[1] < 170:
            raise AssertionError(f"{name} submenu title is still indented")


def windows_session_title(directory):
    """Compare the top session control to both macOS pane styles."""
    from pathlib import Path
    from PIL import Image

    def frame(name):
        with Image.open(directory / f"session-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    for state, ref, icon, center in (("capsule", "main-light", 106, 23),
                                    ("capsule-compact", "pane-compact", 101, 20)):
        actual = frame(state)
        with Image.open(Path(__file__).parent / "baselines" / f"{ref}.png") as shot:
            expected = shot.convert("RGB").resize((1280, 800))
        # The rectangle.stack template and first tab's program icon anchor
        # the run. The two operating systems use different shell names.
        for left, right in ((icon - 10, icon + 10), (198, 231)):
            def ink(im):
                box = (left, center - 8, right, center + 8)
                return im.crop(box).getchannel("G").point(lambda v: 255 if v < 162 else 0).getbbox()
            source, win = ink(expected), ink(actual)
            if not source or not win or abs(source[0] - win[0]) > 1:
                raise AssertionError(f"{state} icon alignment at {left}: {source}, {win}")

    def highlighted(im, x, y):
        strip = im.crop((x, y - 7, x + 16, y + 7))
        return sum(n for n, (_, g, b) in strip.getcolors(224) if b - g > 58) > 200

    # The full menu, including the keyboard highlight and shortcut column,
    # must be identical for secondary click and Control + primary click.
    box = (127, 27, 387, 253)
    if frame("title-menu").crop(box).tobytes() != frame("title-menu-control").crop(box).tobytes():
        raise AssertionError("Control-click changed the session menu or its anchor")

    for name, top, selected in (("title-menu", 22, 1), ("title-menu-zh", 19, 3)):
        im = frame(name)
        for i, offset in enumerate((17, 42, 67, 101, 126, 160, 185, 219)):
            y = top + offset
            if highlighted(im, 298, y) != (i == selected):
                raise AssertionError(f"{name} selection at row {i}")
            def contrast(left, right):
                low, high = im.crop((left, y - 9, right, y + 9)).convert("L").getextrema()
                return high - low
            if contrast(158, 250) < 40 or (i < 7 and contrast(133, 154) < 40):
                raise AssertionError(f"{name} missing title or symbol at row {i}")
            if (contrast(350, 381) > 35) != (i in (0, 5, 6, 7)):
                raise AssertionError(f"{name} shortcut or submenu marker at row {i}")

    custom = frame("title-customize")
    if not highlighted(custom, 298, 241) or not highlighted(custom, 552, 241):
        raise AssertionError("Customize View did not open next to the title menu")


def windows_menu_scroll(directory):
    """Verify which destination is highlighted after rapid keyboard navigation."""
    from PIL import Image

    for state, expected in (("bottom", 776), ("reopened", 23), ("wrapped", 776),
                            ("second", 48), ("cycle", 98), ("typed", 776)):
        with Image.open(directory / f"menu-scroll-{state}.png") as shot:
            frame = shot.convert("RGB").resize((1280, 800))
        # Read the plain trailing part of the destination panel. An offscreen
        # selection, a partially clipped row or two highlights must all fail.
        for panel, x, center in (("Move Tab to", 410, 186), ("Destination", 650, expected)):
            active = [y for y in range(800)
                      if sum(b - g > 58 for r, g, b in
                             (frame.getpixel((col, y)) for col in range(x, x + 35))) >= 29]
            if (not 22 <= len(active) <= 27 or active[-1] - active[0] + 1 != len(active)
                    or any(abs(y - center) > 15 for y in active)):
                raise AssertionError(f"{panel} highlight after {state}: {active[:3]} ... {active[-3:]}")

    # Reset Terminal has a different index, title and icon treatment in the
    # English header menu and the Chinese terminal context menu.
    for name, center in (("header", 137), ("terminal", 330)):
        with Image.open(directory / f"menu-type-{name}.png") as shot:
            frame = shot.convert("RGB").resize((1280, 800))
        active = [y for y in range(75, 365)
                  if sum(b - g > 58 for r, g, b in
                         (frame.getpixel((x, y)) for x in range(251, 279))) >= 20]
        if not 23 <= len(active) <= 27 or any(abs(y - center) > 14 for y in active):
            raise AssertionError(f"{name} type selection has the wrong highlight: {active}")
        line = frame.crop((130, center - 9, 249, center + 9))
        if sum(n for n, color in line.getcolors(4096) if min(color) > 190) < 80:
            raise AssertionError(f"{name} selected text is missing")

    # Sample the plain trailing part of each highlight. The parent's opacity
    # must stay fixed as the child opens. Closing must preserve the last row.
    def accents(state):
        with Image.open(directory / f"menu-motion-{state}.png") as shot:
            frame = shot.convert("RGB").resize((1280, 800))
        values = []
        for x, y in ((410, 186), (650, 776), (254, 137)):
            strip = frame.crop((x, y - 2, x + 18, y + 3))
            values.append(sum(n * (b - g) for n, (_, g, b) in strip.getcolors(90)) / 90)
        return values

    opening, opened, child, full, closing, pane, off, gone = map(
        accents, ("opening", "open", "child", "full", "closing", "pane", "off", "gone"))
    for name, index, mid, solid in (("root", 0, opening, opened),
                                    ("child", 1, child, full),
                                    ("closing root", 0, closing, full),
                                    ("closing child", 1, closing, full),
                                    ("pane", 2, pane, off)):
        if not (solid[index] > 58 and gone[index] + 10 < mid[index] < solid[index] - 10):
            raise AssertionError(f"{name} opacity: {gone[index]}, {mid[index]}, {solid[index]}")
    if max(abs(frame[0] - opened[0]) for frame in (child, full)) > 4:
        raise AssertionError("Parent menu changed opacity while opening a submenu")
    if any(abs(frame[1] - gone[1]) > 5 for frame in (opening, opened, pane, off)):
        raise AssertionError("A stale submenu was left on the terminal")
    if max(gone) > 20:
        raise AssertionError(f"Menu lingered with motion off: {gone}")

    # Each path crosses an enabled sibling on the way to the open panel.
    # Inspect both ends of the route. A stale destination list, a highlight
    # that jumped to the crossed row or an orphan detail must all fail.
    paths = {
        "right": ((400, 261), (638, 123)),
        "left": ((1186, 261), (903, 123)),
        "dwell": ((400, 152), (638, 152)),
        "dwell-left": ((1186, 152), (903, 152)),
        "detail": ((330, 166), (560, 200), (775, 259)),
        "return": ((330, 166), (560, None), (775, None)),
    }
    for state, panels in paths.items():
        with Image.open(directory / f"menu-aim-{state}.png") as shot:
            frame = shot.convert("RGB").resize((1280, 800))
        for x, center in panels:
            band = [y for y in range(65, 365) if sum(
                b - g > 58 for _, g, b in (frame.getpixel((col, y)) for col in range(x, x + 20))
            ) >= 16]
            if center is None:
                if band:
                    raise AssertionError(f"Stale highlight after {state} at x={x}, y={band[0]}")
            elif not (22 <= len(band) <= 27 and all(abs(y - center) <= 15 for y in band)):
                raise AssertionError(f"Wrong branch after {state} at x={x}: {band[:3]} ... {band[-3:]}")
        if state == "return":
            # The third panel must be removed even if it has no selection.
            with Image.open(directory / "menu-motion-gone.png") as blank:
                background = blank.convert("RGB").resize((1280, 800))
            # Sample inside the former detail panel beyond the second
            # panel's shadow. Its right side contains a solid surface even
            # when none of the commands is selected.
            region = (760, 195, 818, 268)
            if frame.crop(region).tobytes() != background.crop(region).tobytes():
                raise AssertionError("Detail menu remained after moving back to the root")


def windows_zoom_focus(directory):
    """A green PTY is zoomed at attach. The magenta sibling returns on navigation."""
    from PIL import Image

    def markers(state):
        with Image.open(directory / f"zoom-focus-{state}.png") as frame:
            image = frame.convert("RGB").resize((1280, 800))

        def count(area, target):
            colors = image.crop(area).getcolors(1280 * 800)
            return sum(n for n, rgb in colors if max(abs(a - b) for a, b in zip(rgb, target)) < 22)

        left = (0, 60, 640, 780)
        right = (640, 60, 1280, 780)
        # The inactive terminal is composited over the light workspace.
        focused = count(left, (19, 173, 106))
        dimmed = count(left, (107, 199, 161))
        sibling = count(right, (216, 49, 143))
        return focused, dimmed, sibling

    focused, dimmed, hidden = markers("initial")
    if focused < 400 or max(dimmed, hidden) > 20:
        raise AssertionError(f"Zoomed terminal markers {(focused, dimmed, hidden)}")
    focused, dimmed, sibling = markers("restored")
    if focused > 20 or min(dimmed, sibling) < 400:
        raise AssertionError(f"Restored terminal markers {(focused, dimmed, sibling)}")


def windows_sole_tab_zoom(directory):
    """Check both terminal bodies after Ctrl+Tab on a single zoomed tab."""
    from PIL import Image

    def ink(state, area):
        with Image.open(directory / f"focus-sole-{state}.png") as image:
            patch = image.convert("RGB").resize((1280, 800)).crop(area)
        return sum(n for n, (_, green, _) in patch.getcolors(16384) if green < 155)

    # Both fixtures contain two lines. The empty right side of the zoomed
    # terminal must show the sibling's text once navigation restores the split.
    for state in ("zoom", "split"):
        if ink(state, (12, 75, 155, 136)) < 180:
            raise AssertionError(f"{state} lost the focused terminal")
    right = (646, 75, 805, 136)
    if ink("zoom", right) > 20 or ink("split", right) < 155:
        raise AssertionError("Ctrl+Tab did not restore the second terminal")

    # The right pane was resized to 38 columns by another client while
    # hidden. A fresh TUI frame starts its progress strip at column 40.
    with Image.open(directory / "focus-sole-reclaimed.png") as frame:
        image = frame.convert("RGB").resize((1280, 800))
    def progress(left, right):
        return sum(g - r > 60 and g - b > 12
                   for r, g, b in image.crop((left, 73, right, 196)).getdata())
    if progress(880, 1260) < 180 or progress(8, 630) > 15:
        raise AssertionError("The restored sibling did not paint beyond the peer grid")


def windows_terminal_reshown(directory):
    """SW_HIDE followed by ShowWindow must present the last idle PTY frame."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"focus-output-{name}.png") as image:
            return image.convert("RGB").resize((1280, 800))

    before, shown = frame("resumed"), frame("shown")
    selection = (16, 78, 120, 96)
    if ImageChops.difference(before.crop(selection), shown.crop(selection)).getbbox():
        raise AssertionError("The hidden terminal lost its selection on show")
    # Twelve blue cells replace the previous twenty-four green ones.
    for x, expected in ((20, (28, 105, 192)), (92, (28, 105, 192)), (108, (247, 244, 251))):
        pixel = shown.getpixel((x, 188))
        if max(abs(a - b) for a, b in zip(pixel, expected)) > 15:
            raise AssertionError(f"Stale terminal after ShowWindow at {x}: {pixel}")
    if shown.crop((114, 182, 192, 196)).convert("L").getextrema()[0] > 160:
        raise AssertionError("Missing idle label after ShowWindow")


def windows_terminal_drop(directory):
    """Check both visible terminal panes and the intervening confirmation sheet."""
    from PIL import Image, ImageChops

    def shot(name):
        with Image.open(directory / f"drop-{name}.png") as image:
            return image.convert("RGB").resize((1280, 800), Image.Resampling.LANCZOS)

    def changed(a, b, bounds):
        diff = ImageChops.difference(a.crop(bounds), b.crop(bounds)).convert("L")
        return sum(diff.histogram()[35:])

    before, text, find, review, cancel, files = map(
        shot, ("before", "text", "find", "review", "cancel", "files"))
    left, right = (10, 90, 630, 660), (660, 90, 1270, 660)
    if changed(before, text, left) < 130:
        raise AssertionError("Dropped text did not appear in the destination pane")
    if changed(text, find, (8, 40, 633, 236)) < 500:
        raise AssertionError("Missing Find overlay during the rejected drop")
    if changed(review, cancel, (361, 251, 918, 558)) < 2200:
        raise AssertionError("Multi-line drops need a paste confirmation sheet")
    if changed(cancel, files, right) < 250:
        raise AssertionError("Dropped paths did not appear in the second pane")
    if changed(cancel, files, left) > 150:
        raise AssertionError("File drop changed the other pane")
    if changed(files, shot("activated"), left) < 130:
        raise AssertionError("Dropped text was lost while the window was inactive")

    floating, minimized, exposed, restored, history, collapsed = map(
        shot, ("floating", "minimized", "exposed", "restored", "history", "collapsed"))
    if changed(floating, minimized, (10, 60, 790, 730)) < 2000:
        raise AssertionError("The floating pane did not move out of the way during the drag")
    if changed(minimized, exposed, (10, 54, 1260, 360)) < 90:
        raise AssertionError("The newly exposed terminal did not receive the drop")
    if changed(exposed, restored, (10, 60, 790, 730)) < 2000:
        raise AssertionError("The floating drop target was not restored")
    if changed(history, collapsed, (880, 120, 1272, 480)) < 550:
        raise AssertionError("Find history did not release its rows when collapsed")


def windows_host_import_menu(directory):
    """Follow the QR import selection while dragging and using the keyboard."""
    from PIL import Image

    for state, selected in (("held", 1), ("menu", 0)):
        path = directory / f"settings-remoteHosts-qr-{state}.png"
        with Image.open(path) as source:
            frame = source.convert("RGB").resize((740, 572), Image.Resampling.LANCZOS)
        # Stay clear of the localized titles and rounded corners.
        for index, y in enumerate((311, 337)):
            sample = frame.crop((300, y - 6, 329, y + 6))
            accent = sum(n for n, (r, g, b) in sample.getcolors(512) if b - g > 65)
            if (index == selected and accent < 310) or (index != selected and accent > 10):
                raise AssertionError(f"QR menu {state} has the wrong highlight at row {index}")
        # The menu may cover the name field. The address still owns focus.
        outline = frame.crop((192, 256, 542, 261))
        if sum(n for n, (r, g, b) in outline.getcolors(2048) if b - g > 45) < 210:
            raise AssertionError(f"QR menu {state} lost the address focus outline")

    # A complete pairing link should keep the address focused, even though
    # the sheet has grown to include the token and the import note.
    with Image.open(directory / "settings-remoteHosts-imported.png") as source:
        frame = source.convert("RGB").resize((740, 572), Image.Resampling.LANCZOS)
    def horizontal_accent(top, bottom):
        return max(sum(frame.getpixel((x, y))[2] - frame.getpixel((x, y))[1] > 45
                       for x in range(192, 515)) for y in range(top, bottom))
    if horizontal_accent(201, 250) < 210 or horizontal_accent(318, 368) > 210:
        raise AssertionError("A complete QR import moved focus from the address to the name")


def windows_host_route_tracking(directory):
    """Pressing Direct darkens that segment while Via Relay stays selected."""
    from PIL import Image, ImageChops

    def row(name):
        with Image.open(directory / f"settings-remoteHosts-route-{name}.png") as source:
            return source.convert("RGB").resize((740, 572)).crop((175, 188, 565, 206))

    relay, held, direct = (row(name) for name in ("relay", "held", "direct"))
    delta = ImageChops.difference(relay, held).convert("L")
    if sum(delta.crop((0, 0, 185, 18)).histogram()[24:]) > 60:
        raise AssertionError("Pressing Direct changed the selected relay before release")
    if sum(delta.crop((205, 0, 390, 18)).histogram()[12:]) < 650:
        raise AssertionError("The Direct segment is missing pressed feedback")
    if sum(ImageChops.difference(held, direct).convert("L").histogram()[40:]) < 2000:
        raise AssertionError("The selection did not move to Direct after release")


def windows_host_token_eye(directory):
    """The old press must leave the replacement masked until a fresh click."""
    from PIL import Image, ImageChops

    def token(name):
        with Image.open(directory / f"settings-remoteHosts-route-{name}.png") as source:
            return source.convert("L").resize((740, 572)).crop((176, 320, 525, 338))

    masked = token("token")
    replaced = token("replaced")
    revealed = token("revealed")
    if sum(ImageChops.difference(masked, replaced).histogram()[45:]) > 35:
        raise AssertionError("The stale press exposed the replacement token or lost its selection")
    if sum(ImageChops.difference(replaced, revealed).histogram()[45:]) < 75:
        raise AssertionError("The new host token was not revealed on release after pointer re-entry")


def windows_pairing_availability(directory):
    """Only reachable servers show a QR. A startup lock leaves Copy Token alone."""
    from PIL import Image

    # Both fixture tokens have the same length. Releasing the eye after
    # rotation should leave the same row of dots as the masked original.
    from PIL import ImageChops
    masks = []
    for suffix in ("masked", "rotated"):
        with Image.open(directory / f"settings-remoteHosts-{suffix}.png") as source:
            masks.append(source.convert("L").resize((740, 572)).crop((570, 419, 681, 439)))
    if sum(ImageChops.difference(*masks).histogram()[45:]) > 15:
        raise AssertionError("A stale relay eye press exposed or displaced the replacement token")

    # Returning to the token must restore its selection and leave the
    # address placeholder intact, even if a late IME result arrived in between.
    fields = []
    for suffix in ("partial", "partial-restored"):
        with Image.open(directory / f"settings-remoteHosts-{suffix}.png") as source:
            fields.append(source.convert("L").resize((740, 572)).crop((457, 379, 685, 444)))
    if sum(ImageChops.difference(*fields).histogram()[45:]) > 55:
        raise AssertionError("Switching relay fields left a stale IME result or lost selection")

    # The left-hand relay labels stay in place during the first config read.
    # The right-hand fields and the status text below may change.
    labels = []
    for suffix in ("-reading", ""):
        with Image.open(directory / f"settings-remoteHosts{suffix}.png") as source:
            labels.append(source.convert("L").resize((740, 572)).crop((245, 360, 422, 491)))
    if ImageChops.difference(*labels).point(lambda p: 255 if p > 40 else 0).histogram()[255] > 90:
        raise AssertionError("The relay form shifts when the initial settings arrive")

    widths = {}
    for suffix in ("lan", "connected", "loopback", "loopback-fixed", "lan-saving", "lan-rejected"):
        with Image.open(directory / f"settings-remoteHosts-{suffix}.png") as source:
            rgb = source.convert("RGB").resize((740, 572))
            panel = rgb.convert("L")
        if suffix.startswith("lan-"):
            lower = rgb.crop((243, 440, 709, 535))
            red = sum(n for n, (r, g, b) in lower.getcolors(65536) if r > 200 and r - g > 70 and r - b > 70)
            if (red >= 25) != (suffix == "lan-rejected"):
                raise AssertionError(f"Wrong LAN warning at the bottom of the pairing card in {suffix}")
        qr = panel.crop((245, 389, 393, 537))
        reachable = suffix in ("lan", "connected")
        if (qr.histogram()[0] >= 1600) != reachable:
            raise AssertionError(f"Wrong pairing QR visibility in {suffix}")
        if reachable:
            continue
        # The explanation wraps differently depending on the startup lock.
        # Measure the final line of button labels relative to its own bottom.
        ink = panel.crop((243, 420, 515, 557)).point(lambda p: 255 if p < 130 else 0)
        bounds = ink.getbbox()
        if not bounds:
            raise AssertionError(f"Missing pairing controls in {suffix}")
        bottom = bounds[3]
        left, _, right, _ = ink.crop((0, bottom-12, ink.width, bottom)).getbbox()
        widths[suffix] = right - left
    if abs(widths["lan-rejected"] - widths["loopback"]) > 5:
        raise AssertionError("LAN failure moved the retry or Copy Token button out of view")
    if not 35 <= widths["loopback-fixed"] <= 100 or widths["loopback"] - widths["loopback-fixed"] < 55:
        raise AssertionError(f"Wrong pairing buttons with and without LAN access lock: {widths}")


def windows_relay_machine_replacement(directory):
    """A held Connect button must not open or stay pressed on a refreshed row."""
    from PIL import Image, ImageChops

    def frame(suffix):
        with Image.open(directory / f"settings-remoteHosts-directory{suffix}.png") as source:
            return source.convert("RGB").resize((740, 572), Image.Resampling.LANCZOS)

    before, replaced = frame(""), frame("-replaced")
    diff = ImageChops.difference(before, replaced).convert("L")
    # Build becomes Replacement in the same tunnel. A no-op refresh must
    # not pass, and the route below the renamed machine must stay visible.
    if sum(diff.crop((278, 264, 450, 283)).histogram()[32:]) < 100:
        raise AssertionError("The second relay machine did not change during the press")
    if sum(diff.crop((278, 285, 555, 300)).histogram()[32:]) > 65:
        raise AssertionError("The relay route disappeared behind the host editor")
    for y in (282, 338):
        button = replaced.crop((625, y - 9, 702, y + 9))
        accent = sum(n for n, (r, g, b) in button.getcolors(2048) if b - g > 85)
        if accent < 640:
            raise AssertionError(f"Connect button at {y} is missing, covered or still pressed")


def windows_host_menu_tracking(directory):
    """Verify the host's connection indicator and command selection across retries."""
    from PIL import Image, ImageChops

    def frame(state):
        with Image.open(directory / f"settings-host-{state}.png") as image:
            return image.convert("RGB").resize((740, 572), Image.Resampling.LANCZOS)

    # The endpoint stays in the same row across a lost connection, an
    # automatic retry and a manual disconnect. Sample inside the 8 pt dot.
    for state, expected in (("online", (52, 199, 89)), ("retry", (255, 149, 0)),
                            ("recovered", (52, 199, 89)), ("disconnected", (111, 103, 124))):
        dot = frame(state).crop((247, 222, 251, 226))
        matches = sum(max(abs(a - b) for a, b in zip(pixel, expected)) <= 28
                      for pixel in dot.getdata())
        if matches < 12:
            raise AssertionError(f"{state} has a missing or incorrect host status dot")

    for state, index in (("menu", 0), ("menu-end", 3), ("menu-held", 1)):
        shot = frame(state)
        # Sample beyond the text on the trailing side of each command.
        for row, y in enumerate((238, 272, 298, 331)):
            patch = shot.crop((520, y - 4, 544, y + 4))
            accent = sum(b - g > 65 for r, g, b in patch.getdata())
            if (row == index and accent < 175) or (row != index and accent > 8):
                raise AssertionError(f"{state} incorrect highlight on command {row}")

    # Releasing outside must remove the menu and its shadow without changing
    # the visible saved host. Ignore the moving caret in unrelated controls.
    before, cancelled = frame("renamed"), frame("menu-cancel")
    diff = ImageChops.difference(before, cancelled).crop((250, 191, 598, 351)).convert("L")
    if sum(diff.histogram()[30:]) > 100:
        raise AssertionError("Releasing off the menu must leave the original host intact")


def windows_workspace_host_error(directory):
    """The offline edit sheet owns its error selection while Find is parked."""
    from PIL import Image, ImageChops

    def frame(suffix):
        with Image.open(directory / f"offline-edit-error{suffix}.png") as source:
            return source.convert("RGB").resize((1280, 800))

    before, after = frame(""), frame("-selected")
    message = (450, 409, 835, 525)
    red = sum(r - max(g, b) > 55 for r, g, b in before.crop(message).getdata())
    if red < 55:
        raise AssertionError("Missing localized address error in the edit sheet")
    change = ImageChops.difference(before, after)
    if sum(change.crop(message).getchannel("B").histogram()[18:]) < 450:
        raise AssertionError("Selecting the address error did not highlight its text")
    if sum(change.crop((682, 49, 730, 69)).convert("L").histogram()[20:]) > 40:
        raise AssertionError("Selecting the address error altered the Find field behind the sheet")


def windows_host_connection_errors(directory):
    """Inspect the same sheet across failed attempts, including a language change."""
    from PIL import Image, ImageChops

    def warning(state):
        with Image.open(directory / f"settings-host-{state}.png") as source:
            frame = source.convert("RGB").resize((740, 572), Image.Resampling.LANCZOS)
        region = frame.crop((169, 365, 532, 394))
        red = Image.new("L", region.size)
        red.putdata([255 if r > 170 and r - g > 65 and r - b > 45 else 0
                     for r, g, b in region.getdata()])
        bounds = red.getbbox()
        if not bounds or bounds[2] - bounds[0] < 85 or bounds[2] >= region.width - 1:
            raise AssertionError(f"{state} needs a visible, unclipped inline error")
        return red

    messages = {}
    for state in ("connect-error", "timeout", "auth", "auth-zh"):
        current = warning(state)
        for other, previous in messages.items():
            if ImageChops.difference(previous, current).histogram()[255] < 95:
                raise AssertionError(f"{state} reused the {other} host warning")
        messages[state] = current


def windows_inspector_web(directory):
    """Inspect native toolbar frames alongside the WebView2 surface from the offline site."""
    from PIL import Image, ImageChops

    def frame(label):
        with Image.open(directory / f'agents-live-switch-site-{label}.png') as image:
            return image.convert("RGB")

    def shot(label):
        return frame(label).resize((1380, 860))

    def different(a, b, box, level=18):
        diff = ImageChops.difference(a.crop(box), b.crop(box)).convert('L')
        return sum(diff.histogram()[level:])

    start, loading, stopped = map(shot, ('start', 'loading', 'stop'))
    strip = (945, 114, 1376, 118)
    if different(loading, start, strip, 28) < 30 or different(start, stopped, strip, 28) > 12:
        raise AssertionError('Provisional load must show progress until stopped')
    if different(loading, stopped, (1291, 49, 1318, 77), 12) < 24:
        raise AssertionError('Stop did not return to Reload')
    second, draft = map(shot, ('replaced', 'draft'))
    if different(second, draft, (977, 83, 1280, 109), 20) < 145:
        raise AssertionError('Reload overwrote the unsent address draft')
    failed, night, recovered = map(shot, ('failed', 'failed-dark', 'recovered'))
    error_box = (950, 113, 1370, 150)
    for frame_image in (failed, night):
        if sum(r > max(g, b) + 40 for r, g, b in frame_image.crop(error_box).getdata()) < 48:
            raise AssertionError('No readable browser error message')
    if sum(r > max(g, b) + 40 for r, g, b in recovered.crop(error_box).getdata()) > 12:
        raise AssertionError('Error message survived successful retry')
    for label, color in [('start', (225, 243, 236)), ('replaced', (230, 237, 255)),
                         ('draft', (230, 237, 255)), ('recovered', (225, 243, 236)),
                         ('return', (225, 243, 236)), ('first', (255, 241, 217)),
                         ('from-file', (255, 241, 217)), ('second', (238, 230, 255)),
                         ('reopened', (255, 241, 217)), ('history', (225, 243, 236)),
                         ('other', (230, 237, 255)), ('retained', (225, 243, 236))]:
        page = frame(label + '-page')
        if page.size != frame('start-page').size or page.width < 300 or page.height < 480:
            raise AssertionError(f'WebView2 viewport changed for {label}')
        if max(abs(a-b) for a, b in zip(page.getpixel((8, 8)), color)) > 7:
            raise AssertionError(f'Unexpected WebView2 content for {label}')
        if page.convert('L').getextrema()[0] > 95:
            raise AssertionError(f'No page text in {label}')
    if different(shot('return'), shot('closed'), (950, 42, 1374, 114), 14) < 520:
        raise AssertionError('Closing the page did not restore the folder filter')
    # The fixture gives each request for /sheet a distinct title and color.
    # Check both layers so a restored address alone cannot pass for a restored page.
    for label in ('from-file', 'reopened'):
        before, after = frame('first-page'), frame(label + '-page')
        if different(before, after, (0, 0, before.width, before.height)) > 50:
            raise AssertionError(f'Web document changed on {label}')
        if different(shot('first'), shot(label), (955, 43, 1230, 111)) > 24:
            raise AssertionError(f'Page title or committed address changed on {label}')
    if different(shot('first'), shot('second'), (977, 44, 1225, 65), 12) < 5:
        raise AssertionError('Independent conversations should have distinct document titles')
    if different(shot('first'), shot('second'), (1236, 50, 1262, 75), 12) < 8:
        raise AssertionError('Back should only be enabled in the first conversation')
    if different(shot('first'), shot('file'), (950, 43, 1370, 169)) < 480:
        raise AssertionError('Markdown did not replace the visible browser')
    if different(shot('first'), shot('still-closed'), (1084, 7, 1170, 42)) < 65:
        raise AssertionError('Background web page resurrected a closed preview tab')
    if different(shot('history'), shot('retained'), (955, 43, 1260, 110)) > 25:
        raise AssertionError('Switching conversations did not restore the previous page')


    # The native viewport should shrink exactly once for the named-page strip.
    full = frame('start-page')
    for label, color in [('named', (225, 243, 236)), ('private', (230, 237, 255)),
                         ('selected', (225, 243, 236)), ('private-alone', (225, 243, 236)),
                         ('background', (225, 243, 236))]:
        page = frame(label + '-page')
        scale = full.width / 436.
        if page.width != full.width or abs(full.height - page.height - 27 * scale) > 2:
            raise AssertionError(f'Named page strip did not reserve space for {label}')
        if max(abs(a-b) for a, b in zip(page.getpixel((8, 8)), color)) > 7:
            raise AssertionError(f'Wrong document visible after {label}')
    private, selected = shot('private'), shot('selected')
    def blue(frame_image, box):
        return sum(b > r + 42 and b > g + 15 for r, g, b in frame_image.crop(box).getdata())

    review, qa = (1020, 81, 1078, 107), (1085, 81, 1162, 107)
    if blue(selected, review) <= blue(private, review) or blue(private, qa) <= blue(selected, qa):
        raise AssertionError('Active page accent did not follow the clicked tab')
    single = shot('private-alone')
    if blue(single, (951, 81, 1040, 107)) < 8:
        raise AssertionError('One remaining private page must keep its status label')
    active, paused = shot('active'), shot('paused')
    action = (1280, 82, 1377, 112)
    if different(active, paused, (945, 82, 1379, 113), 12) < 250 or blue(paused, action) < 18:
        raise AssertionError('Stop did not change to the resume action')
    if sum(r > max(g, b) + 30 for r, g, b in active.crop(action).getdata()) < 28:
        raise AssertionError('Stop control missing from agent activity banner')


    # The optional approval row is above the activity row. An existing page
    # remains in view with space reserved for both until the user responds.
    for label, y in [('consent-first', 44), ('consent', 82),
                     ('consent-dark', 82), ('consent-switch', 82)]:
        prompt = shot(label)
        if blue(prompt, (1185, y, 1326, y+32)) < 35:
            raise AssertionError(f'Allow and remember action missing in {label}')
        if sum(r > max(g, b) + 30 for r, g, b in prompt.crop((1322, y, 1374, y+32)).getdata()) < 22:
            raise AssertionError(f'Deny action missing in {label}')
        if sum(r > b+65 and g > b+20 for r, g, b in prompt.crop((951, y, 971, y+32)).getdata()) < 20:
            raise AssertionError(f'Domain shield missing in {label}')
        if sum(r > max(g, b)+30 for r, g, b in prompt.crop((1320, y+32, 1374, y+64)).getdata()) < 20:
            raise AssertionError(f'Stop unavailable during {label}')
    if blue(shot('consent-stopped'), (1260, 82, 1375, 114)) < 18:
        raise AssertionError('Stopping during domain approval must leave a resume button')
    for label, inset, color in [
            ('local', 0, (225, 243, 236)), ('consent', 64, (225, 243, 236)),
            ('consent-dark', 64, (225, 243, 236)), ('consent-switch', 91, (225, 243, 236)),
            ('approved', 0, (255, 241, 217)), ('remembered', 0, (230, 237, 255))]:
        page = frame(label + '-page')
        if page.width != full.width or abs(full.height - page.height - inset * scale) > 2:
            raise AssertionError(f'Wrong space reserved for browser prompt in {label}')
        if max(abs(a-b) for a, b in zip(page.getpixel((8, 8)), color)) > 7:
            raise AssertionError(f'Unexpected content during {label}')


def windows_inspector_diff(directory):
    """Changes uses the real working tree and the Agents window, including both themes."""
    from PIL import Image, ImageChops

    def shot(name):
        with Image.open(directory / f'agents-live-switch-{name}.png') as frame:
            return frame.convert('RGB').resize((1380, 860))

    def changes(a, b, box, level=25):
        delta = ImageChops.difference(a.crop(box), b.crop(box)).convert('L')
        return sum(delta.histogram()[level:])

    plain, clean, light, dark = map(shot, (
        'diff-outside', 'context-clean', 'context-changes', 'context-dark'))
    if changes(plain, light, (950, 90, 1375, 263), 12) < 1800:
        raise AssertionError('Missing changed file after repository detection')
    if changes(light, dark, (974, 92, 1357, 263)) < 50000:
        raise AssertionError('The diff card did not follow the appearance')
    if sum(g > r + 48 and g > b + 16 for r, g, b in
           clean.crop((1135, 392, 1190, 480)).getdata()) < 44:
        raise AssertionError('Missing clean-worktree checkmark')
    selected, cited, actions, copied, folded = map(shot, (
        'diff-select', 'diff-cite', 'diff-actions', 'diff-copied', 'diff-fold'))
    if changes(dark, selected, (1021, 175, 1120, 227), 10) < 74:
        raise AssertionError('Selecting a line did not highlight text')
    if changes(selected, cited, (288, 597, 912, 827), 15) < 320:
        raise AssertionError('The line citation did not appear in the composer')
    if changes(dark, actions, (1270, 96, 1375, 133), 15) < 45:
        raise AssertionError('The header actions did not replace the line counts')
    if changes(actions, copied, (524, 782, 860, 853), 15) < 150:
        raise AssertionError('Missing path copy confirmation')
    if changes(dark, folded, (953, 133, 1363, 244), 12) < 4500:
        raise AssertionError('The folded file still displays diff lines')
    large, wrapped, limit, tail = map(shot, (
        'diff-large', 'diff-wrap', 'diff-limit', 'diff-end'))
    # Dragging the Changes thumb removes it from the top of the track.
    if changes(large, limit, (1372, 100, 1378, 197), 24) < 180:
        raise AssertionError('Missing draggable scrollbar on the Changes list')
    if changes(large, wrapped, (965, 168, 1350, 832), 30) < 3000:
        raise AssertionError('Long patch lines did not wrap')
    if changes(limit, tail, (951, 778, 1368, 850), 12) < 1000:
        raise AssertionError('The end of the expanded patch did not replace Show more')
    files, night, hover, cite, preview = map(shot, (
        'files-light', 'files-dark', 'files-hover', 'files-cite', 'files-preview'))
    if changes(files, night, (954, 123, 1363, 454)) < 100000:
        raise AssertionError('The folder did not follow the appearance')
    if sum(b > r + 65 and b > g + 25 for r, g, b in
           files.crop((958, 129, 982, 182)).getdata()) < 85:
        raise AssertionError('Missing accent folder glyphs')
    if changes(night, hover, (954, 166, 1363, 460), 15) < 900:
        raise AssertionError('Filtering did not remove the other files')
    if changes(hover, cite, (288, 597, 912, 827), 15) < 240:
        raise AssertionError('The file reference did not reach the input')
    if changes(cite, preview, (954, 46, 1370, 182), 12) < 1000:
        raise AssertionError('The file did not open in preview')
    miss, empty, error, retry = map(shot, (
        'files-miss', 'files-empty', 'files-error', 'files-retry'))
    if changes(miss, empty, (978, 408, 1340, 578), 15) < 125:
        raise AssertionError('Empty folder and filter miss look identical')
    if changes(error, retry, (953, 44, 1372, 158), 12) < 550:
        raise AssertionError('Retry did not restore folder controls')
    target, tail = map(shot, ('preview-target', 'preview-tail'))
    # The target is centered in the content below the 44 + 39 px header.
    active = [y for y in range(93, 849)
              if target.getpixel((1310, y))[2] - target.getpixel((1310, y))[0] > 16]
    if not 15 <= len(active) <= 21 or abs(sum(active) / len(active) - 471) > 3:
        raise AssertionError('The target line must be centered and highlighted exactly once')
    if sum(max(pixel) >= 79 for pixel in tail.crop((986, 815, 1250, 851)).getdata()) < 130:
        raise AssertionError('No truncation note below the last source row')
    syntax = shot('preview-syntax').crop((972, 90, 1310, 164))
    colors = list(syntax.getdata())
    for expected in [(210, 168, 254), (126, 211, 252), (134, 239, 172), (253, 186, 116)]:
        if sum(all(abs(c - want) < 45 for c, want in zip(pixel, expected))
               for pixel in colors) < 3:
            raise AssertionError(f'Missing syntax color {expected}')
    rendered, source = map(shot, ('preview-rendered', 'preview-code'))
    if changes(rendered, source, (949, 90, 1335, 234), 25) < 400:
        raise AssertionError('Markdown did not switch to line-numbered source')
    to_code, to_render, light = map(shot, (
        'preview-source-hint', 'preview-render-hint', 'preview-theme-hint'))
    # A tooltip is bound to the current action even if the pointer never left the toolbar.
    button_help = (1252, 65, 1337, 90)
    if changes(rendered, to_code, button_help, 8) < 350:
        raise AssertionError('Source action did not show a tooltip')
    if changes(to_code, to_render, button_help, 17) < 115:
        raise AssertionError('Source tooltip persisted after switching to raw Markdown')
    if sum(max(pixel) < 65 for pixel in light.crop(button_help).getdata()) > 500:
        raise AssertionError('A dark tooltip remained after switching to the light theme')
    fit, actual = map(shot, ('preview-photo', 'preview-original'))
    if changes(fit, actual, (964, 100, 1356, 813)) < 80000:
        raise AssertionError('The actual-size photo still fits the pane')
    binary, selected, missing = map(shot, (
        'preview-binary', 'preview-selection', 'preview-missing'))
    if changes(binary, selected, (991, 406, 1333, 569), 12) < 195:
        raise AssertionError('The file error text did not show a selection')
    if changes(binary, missing, (991, 380, 1333, 576), 12) < 420:
        raise AssertionError('Missing and binary documents must have different recovery actions')


def windows_pane_drag_interruption(frame):
    """The modal must cover a stationary pane drag without retaining its preview."""
    image = frame("drag-interrupted")
    windows_sheet_controls(image, True, "interrupted pane drag", center=23)
    # The right edge of the preview and the orange program icon are clear
    # of both the centered alert and the shell's first line.
    edge = image.crop((1261, 300, 1271, 560))
    if sum(b - r > 110 for r, _, b in edge.getdata()) > 12:
        raise AssertionError("A pane drop outline remained under the import alert")
    tile = image.crop((971, 353, 997, 379))
    if sum(r - g > 32 and r - b > 35 for r, g, b in tile.getdata()) > 20:
        raise AssertionError("The lifted pane title remained under the import alert")


def windows_sheet_controls(image, blocked, state, center=25):
    # Sample the interiors of the three 14 pt discs, away from antialiasing.
    # The dimmer over a colored button still leaves saturated pixels.
    for x in (center, center + 23, center + 46):
        patch = image.crop((x - 3, center - 3, x + 3, center + 3))
        colored = sum(max(rgb) - min(rgb) > 45 for rgb in patch.getdata())
        if (blocked and colored > 3) or (not blocked and colored < 28):
            raise AssertionError(f"Wrong window button state at x={x} in {state}")


def windows_agent_folder_sheet(directory):
    """Review the host menu and modal after the native WebSocket launch checks."""
    from PIL import Image, ImageChops

    def shot(name):
        with Image.open(directory / f'agents-live-switch-{name}.png') as im:
            return im.convert('RGB').resize((1380, 860))

    def changes(a, b, box, level=32):
        delta = ImageChops.difference(a.crop(box), b.crop(box)).convert('L')
        return sum(delta.histogram()[level:])

    # PrintWindow omits pixels owned by the WebView2 child. Inspect that
    # surface separately, before and after changing the server-side CSS.
    from io import BytesIO
    from PIL import ImageCms
    def webview_surface(stage):
        with Image.open(directory / f'agents-live-switch-{stage}-content.png') as surface:
            page = surface.convert('RGB')
            # WebView2 saves device RGB. Transform the CSS reference samples
            # into the embedded profile, including out-of-gamut clipping.
            profile = surface.info.get('icc_profile')
            transform = ImageCms.buildTransform(
                ImageCms.createProfile('sRGB'), ImageCms.ImageCmsProfile(BytesIO(profile)),
                'RGB', 'RGB') if profile else None
        if page.width < 260 or page.height < 260:
            raise AssertionError(f'{stage} has no usable WebView2 surface')
        def matches(tile, expected):
            if transform:
                color = Image.new('RGB', (1, 1), expected)
                expected = ImageCms.applyTransform(color, transform).getpixel((0, 0))
            pixels = tile.width * tile.height
            return sum(n for n, rgb in tile.getcolors(pixels)
                       if all(abs(a - b) <= 4 for a, b in zip(rgb, expected))) / pixels
        return page, matches

    for stage, background in (('remote-page', (22, 74, 109)), ('remote-reload', (86, 47, 115))):
        page, matches = webview_surface(stage)
        if matches(page, background) < .70:
            raise AssertionError(f'{stage} did not render the current remote stylesheet')
        if matches(page.crop((10, 10, 95, 65)), (34, 128, 182)) < .97:
            raise AssertionError(f'{stage} did not render the relative PNG resource')
    if changes(shot('remote-page'), shot('remote-reload'), (900, 45, 1180, 81), 12) < 8:
        raise AssertionError('Remote script did not update the visible preview heading')

    svg, matches = webview_surface('remote-svg')
    if (matches(svg.crop((0, 0, svg.width // 2, svg.height)), (40, 105, 200)) < .95 or
            matches(svg.crop((svg.width // 2, 0, svg.width, svg.height)), (180, 68, 142)) < .95):
        raise AssertionError('Remote SVG did not fill both halves of the browser')
    pdf, _ = webview_surface('remote-pdf')
    # PDF rasterizers may apply their own color management. Require both
    # adjacent rectangles, in order, over a substantial fraction of the view.
    red = green = 0
    for y in range(pdf.height // 10, pdf.height, 4):
        for x in range(0, pdf.width, 4):
            r, g, b = pdf.getpixel((x, y))
            red += x < pdf.width // 2 and r > 150 and r > g + 70 and r > b + 50
            green += x >= pdf.width // 2 and g > 125 and g > r + 65 and g > b + 12
    if min(red, green) * 16 < pdf.width * pdf.height * .055:
        raise AssertionError('Remote PDF preview is missing its two-color page')
    unsupported, hover, binary, missing = map(shot, (
        'remote-unsupported', 'remote-button', 'remote-binary', 'remote-missing'))
    if changes(unsupported, hover, (1070, 492, 1200, 540), 5) < 250:
        raise AssertionError('Download to this computer did not highlight on hover')
    pressed = shot('remote-pressed')
    if changes(hover, pressed, (1070, 492, 1200, 540), 5) < 250:
        raise AssertionError('Download button needs a distinct pressed state')
    failed = shot('remote-failed').crop((460, 800, 918, 850))
    if sum(n for n, (r, g, b) in failed.getcolors(failed.width * failed.height)
           if r > g + 45 and g > b + 35 and r > 160) < 40:
        raise AssertionError('Failed download did not show a warning')
    if changes(binary, missing, (1070, 492, 1200, 540), 10) < 250:
        raise AssertionError('Binary preview needs a download action, a missing file does not')
    if changes(binary, unsupported, (975, 430, 1290, 500), 12) < 90:
        raise AssertionError('Unsupported and binary files need distinct descriptions')
    picture, download, saved = map(shot, ('remote-picture', 'remote-download', 'remote-saved'))
    if sum(abs(r - 34) + abs(g - 128) + abs(b - 182) < 12
           for r, g, b in picture.crop((760, 64, 1375, 810)).getdata()) < 200:
        raise AssertionError('WebSocket image missing from inspector')
    active = download.crop((345, 273, 505, 292))
    if sum(b > r + 40 and b > g + 45 for r, g, b in active.getdata()) < 1500:
        raise AssertionError('Download should be the second remote file action')
    if changes(download, saved, (338, 237, 514, 327)) < 2000:
        raise AssertionError('Remote file menu remained open after download')
    notice = saved.crop((460, 800, 918, 850))
    if sum(n for n, (r, g, b) in notice.getcolors(notice.width * notice.height)
           if g > r + 60 and g > b + 16 and g > 140) < 40:
        raise AssertionError('Missing download success indicator')
    folder = directory / 'Downloads'
    expected = (bytes(range(241)) * (750013 // 241 + 1))[:750013]
    if ((folder / 'report.bin').read_bytes() != b'old' or
            (folder / 'report 2.bin').read_bytes() != expected or
            (folder / 'snapshot.bin').read_bytes() != b'unknown extension' or
            len(list(folder.iterdir())) != 3):
        raise AssertionError('Multi-part download changed data or leaked a temporary file')

    local, blocked, checking, edited = map(shot, (
        'local-attachment', 'blocked-attachment', 'checking', 'edited-before-reply'))
    # Only the remote submission produces the amber notice at the bottom.
    def amber(im):
        tile = im.crop((445, 794, 936, 853))
        return sum(n for n, (r, g, b) in tile.getcolors(tile.width * tile.height)
                   if r > g + 45 and g > b + 35 and r > 160)
    if amber(blocked) < 35 or amber(local) > 5 or amber(checking) > 5:
        raise AssertionError('Local attachment warning is missing or outlived the notice')
    if changes(checking, edited, (440, 401, 930, 467)) < 55:
        raise AssertionError('Edits made during directory validation disappeared')
    hosts, studio, opened, highlighted, nested = map(shot, (
        'hosts', 'studio', 'folders', 'highlight', 'nested'))
    windows_sheet_controls(hosts, False, 'host menu')
    windows_sheet_controls(opened, True, 'folder sheet')
    # Compare the centered headline, host and draft. Permission availability
    # in the footer can change while the remote folder is being validated.
    if changes(studio, checking, (436, 338, 1205, 479)) > 180:
        raise AssertionError('The draft moved to a conversation before folder validation')
    if changes(blocked, studio, (432, 366, 903, 528)) < 400:
        raise AssertionError('The local attachment could not be removed on a remote draft')
    if changes(hosts, studio, (265, 312, 1080, 663)) < 500:
        raise AssertionError('Missing host picker or selected host label')
    if changes(opened, studio, (0, 72, 215, 700), 14) < 118000:
        raise AssertionError('Path sheet did not dim the background')
    if changes(opened, highlighted, (456, 388, 926, 513), 6) < 4500:
        raise AssertionError('Down did not highlight the suggested directory')
    if changes(highlighted, nested, (465, 319, 916, 541)) < 450:
        raise AssertionError('Tab should continue with the chosen directory')
    # The pointer stays over the old folder button. Its delayed tooltip
    # must not float above the modal or protrude below the sheet.
    if nested.crop((557, 565, 805, 578)).convert('L').getextrema()[1] > 227:
        raise AssertionError('A tooltip from the underlying composer covered the path sheet')
    clicked = shot('clicked')
    if changes(nested, clicked, (454, 335, 923, 501)) < 550:
        raise AssertionError('Clicking a suggestion should complete without closing the sheet')
    invalid, missing, dark, alert, started = map(shot, (
        'not-folder', 'missing', 'folders-dark', 'missing-dark', 'remote-started'))
    for image, state in ((invalid, 'invalid path'), (missing, 'missing path'),
                         (dark, 'dark folder sheet'), (alert, 'dark folder alert')):
        windows_sheet_controls(image, True, state)
    windows_sheet_controls(started, False, 'after remote launch')
    if changes(invalid, missing, (465, 335, 918, 537)) < 800:
        raise AssertionError('An existing file and a missing folder need different recovery actions')
    if changes(opened, dark, (480, 345, 900, 514)) < 60000:
        raise AssertionError('Folder sheet did not adopt the dark appearance')
    if changes(missing, alert, (490, 362, 890, 502)) < 47500:
        raise AssertionError('Creation sheet did not adopt the dark appearance')
    if changes(alert, started, (278, 58, 944, 326)) < 700:
        raise AssertionError('No conversation after remote folder creation')
    editing, pending, marked, renamed, compact = map(shot, (
        'header-edit', 'header-pending', 'header-ime', 'header-renamed', 'header-compact'))
    header = (236, 8, 820, 43)
    if changes(editing, pending, header, 20) < 450:
        raise AssertionError('The pending title should have a visible inline editor')
    if changes(marked, renamed, header, 20) < 450:
        raise AssertionError('Missing composition or committed title in the dark header')
    if changes(started, renamed, header) < 180:
        raise AssertionError('Remote rename did not update the displayed title')
    if changes(renamed, compact, (130, 10, 225, 42), 20) < 75:
        raise AssertionError('The title did not move next to the window controls')

    rest, hover, left, right, hidden, bottom, committed = map(shot, (
        'split-rest', 'split-hover', 'split-left', 'split-right', 'split-hidden',
        'split-bottom', 'split-committed'))

    def accent_count(frame, box):
        return sum(b > r + 34 and g > r + 14 and b > 80
                   for r, g, b in frame.crop(box).getdata())

    # In the dark appearance a thin gray resting stroke becomes two blue
    # pixels across the whole divider. A single icon cannot pass this check.
    if (accent_count(rest, (260, 62, 265, 816)) > 10
            or accent_count(hover, (260, 62, 265, 816)) < 1250):
        raise AssertionError('No sidebar highlight inside the full seven-point handle')
    if accent_count(left, (288, 62, 293, 816)) < 1250:
        raise AssertionError('The held sidebar line did not follow the cursor')
    if accent_count(right, (907, 62, 915, 816)) < 1250:
        raise AssertionError('The held inspector divider is misplaced')
    if changes(right, hidden, (940, 10, 1376, 425), 20) < 450:
        raise AssertionError('The inspector did not close from the header button')
    # The PTY prints cyan paths below its toolbar. Count complete strokes
    # instead of summing the ink from all terminal text in the region.
    def blue_rows(frame):
        return [y for y in range(290, 510)
                if accent_count(frame, (312, y, 874, y + 1)) >= 545]

    held = blue_rows(bottom)
    if len(held) != 2 or held[1] != held[0] + 1:
        raise AssertionError('Expected a two-point stroke across the entire drawer')
    if blue_rows(committed):
        raise AssertionError('The drawer kept its active tint after release')
    # Release another 12 points up. The one-point resting line is centred
    # on the same seven-point drag handle, within pixel rounding.
    idle = []
    for y in range(held[0] - 14, held[0] - 9):
        row = committed.crop((312, y, 874, y + 1))
        if sum(24 <= r <= 34 and abs(b-r) <= 4 and abs(g-r) <= 4
               for r, g, b in row.getdata()) >= 545:
            idle.append(y)
    if len(idle) != 1 or abs(held[0] - idle[0] - 12) > 1:
        raise AssertionError('The drawer did not settle at the final mouse-up position')


def windows_live_agent_switch(directory):
    """A disposable server and offline ConPTY fixtures exercise a full tab replacement."""
    from PIL import Image, ImageChops

    def shot(name):
        with Image.open(directory / f'agents-live-switch-{name}.png') as image:
            return image.convert('RGB').resize((1380, 860))

    def count(a, b, rect):
        return sum(ImageChops.difference(a.crop(rect), b.crop(rect)).convert('L').histogram()[40:])

    work, burst, command, thought = map(shot, ('work', 'burst', 'command', 'thought'))
    # The native test clicks actual row controls. Check that they changed the
    # transcript and left the title, sidebar and composer in place.
    for name, opened in [('folded steps', burst), ('command', command), ('thought', thought)]:
        if count(work, opened, (282, 168, 926, 690)) < 700:
            raise AssertionError(f'No visible {name} change')
        # The traffic lights desaturate when the window loses focus.
        if count(work, opened, (0, 44, 264, 660)) > 40:
            raise AssertionError(f'Opening {name} disturbed the sidebar')
        for x in (25, 48, 71):
            if max(opened.getpixel((x, 25))) - min(opened.getpixel((x, 25))) < 20 and min(opened.getpixel((x, 25))) > 235:
                raise AssertionError(f'Missing window control in {name}')
    def samples(frame, box):
        crop = frame.crop(box)
        return crop.get_flattened_data() if hasattr(crop, 'get_flattened_data') else crop.getdata()

    def colors(frame, box, red_gap, green_gap):
        pixels = samples(frame, box)
        return (sum(r > g + red_gap and r > b + 8 for r, g, b in pixels),
                sum(g > r + green_gap and g > b + 4 for r, g, b in pixels))

    dark, selected = map(shot, ('command-dark', 'command-selected'))
    # Sample only the text of the expanded shell result, away from exit badges
    # and the green/red edit below. Both themes must retain SGR styles.
    for frame in (command, dark):
        output_box = (328, 280, 618, 324)
        if min(colors(frame, output_box, 30, 30)) < 15:
            raise AssertionError('Missing colored shell output')
        if sum(1 for r, g, b in samples(frame, output_box) if b > r + 50 and b > g + 24) < 12:
            raise AssertionError('Missing RGB underline in the shell result')
    # The selection blends the blue accent into a dark background. Its blue
    # channel changes far more than its luminance, while the glyphs stay red.
    selection = (328, 280, 510, 306)
    changed = sum(b1 > b0 + 40 and g1 > g0 + 20 and r1 > r0 + 8
                  for (r0, g0, b0), (r1, g1, b1) in zip(samples(dark, selection), samples(selected, selection)))
    if changed < 550 or colors(selected, selection, 30, 30)[0] < 35:
        raise AssertionError('Selection must highlight the background and retain the red glyphs')
    events, hovered, night = map(shot, ('events', 'error-selected', 'events-dark'))
    for frame in (events, hovered, night):
        if colors(frame, (288, 616, 922, 666), 25, 25)[0] < 800:
            raise AssertionError('Missing system error card')
    if min(count(events, hovered, area) for area in [(835, 485, 919, 518), (835, 624, 919, 659)]) < 70:
        raise AssertionError('The command and error Copy controls did not follow the pointer')
    if count(events, hovered, (312, 630, 493, 654)) < 120:
        raise AssertionError('The error text was not selected')
    if night.getpixel((300, 500))[0] > 110 or dark.getpixel((780, 300))[0] > 110:
        raise AssertionError('The conversation did not switch to dark mode')

    held, restored, queue, queued_light, delivered = map(shot, (
        'queue-held', 'queue-restored', 'queue', 'queue-light', 'queue-delivered'))
    if count(held, restored, (294, 530, 930, 824)) < 800:
        raise AssertionError('The held prompt did not return to the composer')
    if count(queue, queued_light, (294, 440, 930, 724)) < 8000:
        raise AssertionError('Queued messages did not follow the window theme')
    if count(queued_light, delivered, (294, 505, 930, 748)) < 120:
        raise AssertionError('Queue actions did not disappear after delivery')
    single, fitted, actual, grid, dark_photo, light_grid = map(shot, (
        'photo-single', 'photo-fit', 'photo-actual', 'photo-grid', 'photo-dark', 'photo-light'))
    # Compare the thumbnail to the original capture, not to the messages
    # previously occupying its position. Both backgrounds are almost white.
    from PIL import ImageStat
    def photo_error(frame, rect, source):
        reduced = frame.crop(rect).resize((80, 50)).convert('L')
        expected = source.resize((80, 50)).convert('L')
        return ImageStat.Stat(ImageChops.difference(reduced, expected)).rms[0]
    # The fixture has just submitted two prompts. While the agent is active,
    # the footer reserves 22 gap + 26 row + 19 bottom padding below the image.
    def photo_rect(frame, x, y, right, bottom):
        # The working directory takes 26 pt below the active composer.
        ink = sum(max(r, g, b) < 172 for r, g, b in samples(frame, (303, 639, 373, 659)))
        shift = 26 + (67 if ink > 25 else 0)
        return (x, y - shift, right, bottom - shift)
    if photo_error(single, photo_rect(single, 576, 478, 896, 677), work) > 5:
        raise AssertionError('The single thumbnail does not match the logged screenshot')
    if photo_error(grid, photo_rect(grid, 488, 507, 620, 589), dark) > 25 or photo_error(grid, photo_rect(grid, 488, 595, 620, 677), work) > 25:
        raise AssertionError('The grid is missing its first or fourth screenshot')
    if count(fitted, actual, (65, 90, 1240, 705)) < 9000:
        raise AssertionError('Click did not change the image scale')
    if fitted.getpixel((20, 350))[0] > 85 or dark_photo.getpixel((20, 350))[0] > 60:
        raise AssertionError('Image viewer has no dimmed backdrop')
    restored = shot('photo-restored')
    animated = (directory / 'agents-live-switch-photo-half.png').is_file()
    closing = shot('photo-half' if animated else 'photo-instant')
    # The unoccupied left gutter is outside the fitted image and its shadow.
    # At 70 ms the SwiftUI ease-out leaves 31.5% of the dimming layer visible.
    def gutter(frame):
        return ImageStat.Stat(frame.crop((9, 320, 34, 430)).convert('L')).median[0]

    before, dimmed, middle, after = map(gutter, (single, fitted, closing, restored))
    if abs(before - after) > 4 or after - dimmed < 110:
        raise AssertionError('Escape failed to restore the conversation background')
    remaining = (after - middle) / (after - dimmed)
    if abs(remaining - (0.315 if animated else 0)) > 0.06:
        raise AssertionError('Wrong lightbox fade or reduced-motion behavior')
    if count(single, restored, (560, 380, 910, 650)) > 200:
        raise AssertionError('Closing the image viewer moved the original message')
    if count(grid, light_grid, (293, 360, 923, 718)) < 10000:
        raise AssertionError('Image grid did not follow appearance')
    idle, release, message, across, context, margin, scrolled = map(shot, (
        'select-idle', 'select-release', 'select-message', 'select-across',
        'select-menu', 'select-margin', 'select-scroll'))
    body = (280, 52, 927, 728)
    if count(idle, release, body) < 100 or count(release, message, body) < 800:
        raise AssertionError('Selection did not extend on release or Select All')
    if count(message, across, body) < 100 or count(across, context, body) < 300:
        raise AssertionError('Cross-message selection or Copy context menu is missing')
    if count(idle, margin, body) < 100 or count(margin, scrolled, body) < 4500:
        raise AssertionError('Missing margin selection or scrolling past the conversation edge')
    earlier, night, loaded, reading, bookmark, latest = map(shot, (
        'earlier', 'earlier-dark', 'prepended', 'reading', 'bookmark', 'latest'))
    if count(earlier, night, body) < 10000 or count(night, loaded, (285, 50, 920, 100)) < 80:
        raise AssertionError('Missing earlier-messages control or appearance change')
    for frame in (night, reading, bookmark):
        if count(frame, loaded, (285, 125, 918, 665)) > 150:
            raise AssertionError('Reader moved while loading, refreshing or returning to the tab')
    if count(bookmark, latest, body) < 1500:
        raise AssertionError('Jump to latest did not move the conversation')
    thinking, retry, compact, beside, waiting, hover, ended = map(shot, (
        'thinking', 'retry', 'compact', 'alongside', 'waiting', 'waiting-hover', 'background'))
    strip = (288, 454, 926, 719)
    if count(thinking, retry, strip) < 280 or count(thinking, compact, strip) < 110:
        raise AssertionError('The retry and compaction states must replace Thinking')
    if min(count(thinking, beside, strip), count(beside, waiting, strip)) < 1000:
        raise AssertionError('The background strip did not change with the main turn')
    if hover.getpixel((305, 534))[0] - waiting.getpixel((305, 534))[0] < 8:
        raise AssertionError('The openable task needs a full-width hover background')
    if ended.getpixel((406, 580))[0] < 185:
        raise AssertionError('The background strip did not follow the light theme')
    child, expanded, finished, bright = map(shot, ('child', 'child-open', 'child-end', 'child-light'))
    windows_sheet_controls(child, True, 'subagent')
    windows_sheet_controls(bright, True, 'light subagent')
    if count(hover, child, (270, 85, 1110, 745)) < 4500:
        raise AssertionError('The subagent sheet did not open')
    if count(child, expanded, (300, 220, 1030, 540)) < 900:
        raise AssertionError('The long task did not expand')
    if count(expanded, finished, (905, 85, 1080, 145)) < 130 or count(expanded, finished, (295, 358, 1060, 746)) < 850:
        raise AssertionError('Missing subagent status or final messages')
    if count(finished, bright, (300, 94, 1040, 675)) < 200000:
        raise AssertionError('The open sheet did not switch theme')
    draft, menu, model, dark, recent, changed = map(shot, (
        'draft', 'draft-menu', 'draft-model', 'draft-dark', 'draft-recent', 'draft-changed'))
    if draft.crop((505, 345, 1110, 399)).convert('L').getextrema()[0] > 95:
        raise AssertionError('Missing centered draft headline')
    if count(draft, menu, (760, 370, 1370, 545)) < 500:
        raise AssertionError('Folder menu did not open at the headline')
    if count(menu, model, (608, 115, 1180, 456)) < 1500:
        raise AssertionError('Model picker did not follow the centered composer')
    if count(dark, recent, (400, 532, 917, 810)) < 450:
        raise AssertionError('Missing current folder and recent choices')
    if count(dark, changed, (460, 348, 1190, 396)) < 300:
        raise AssertionError('The headline did not update with the working directory')
    if count(dark, changed, (440, 414, 780, 458)) > 85:
        raise AssertionError('Changing folders edited the draft')
    if count(draft, dark, (460, 410, 1120, 510)) < 48000:
        raise AssertionError('The draft card did not switch appearance')
    opening, syncing, empty, hosted, light = map(shot, (
        'opening', 'syncing', 'empty', 'empty-hosted', 'empty-light'))
    # A quick read never shows a shell banner. Only a slow read shows
    # progress, and the agent icon then replaces it at the top of the page.
    if opening.crop((286, 63, 926, 362)).convert('L').getextrema()[1] > 65:
        raise AssertionError('Terminal or loading text leaked before the reveal deadline')
    if count(opening, syncing, (502, 119, 904, 160)) < 170:
        raise AssertionError('Missing delayed loading line')
    carried = shot('syncing-history')
    if count(opening, carried, (635, 65, 930, 118)) < 200 or count(opening, carried, (500, 184, 917, 292)) < 145:
        raise AssertionError('Carried turns and delayed progress must both remain visible')
    if count(syncing, empty, (436, 146, 899, 273)) < 900:
        raise AssertionError('Empty conversation needs an agent icon, name and working folder')
    if count(empty, hosted, (395, 245, 1010, 355)) < 220:
        raise AssertionError('The hosted conversation must describe its extra controls')
    if count(empty, light, (555, 114, 1050, 388)) < 105000:
        raise AssertionError('The empty conversation did not follow the palette')
    buffer, selected, drawer, night = map(shot, (
        'buffer', 'buffer-selected', 'buffer-drawer', 'buffer-dark'))
    if buffer.crop((430, 78, 870, 172)).convert('L').getextrema()[0] > 150:
        raise AssertionError('Missing terminal preview or its caption')
    if count(buffer, selected, (430, 106, 1208, 269)) < 170:
        raise AssertionError('Expected selected terminal output')
    if count(selected, drawer, (433, 566, 1205, 850)) < 450:
        raise AssertionError('The terminal drawer did not open below the buffer')
    if count(buffer, night, (430, 72, 1200, 180)) < 63000:
        raise AssertionError('Terminal preview did not follow the dark palette')
    starting, restored, launched = map(shot, ('starting', 'launch-restored', 'launched'))
    if count(starting, restored, (428, 55, 1215, 245)) < 300:
        raise AssertionError('Missing outgoing turn or launching indicator')
    if count(starting, restored, (435, 353, 1208, 530)) < 1800:
        raise AssertionError('Failure must restore the draft and its controls')
    if count(launched, starting, (428, 116, 1215, 300)) < 250:
        raise AssertionError('Missing reply in the new conversation')
    context, copied, changes, night, clean = map(shot, (
        'context', 'context-copy', 'context-changes', 'context-dark', 'context-clean'))
    if (count(context, copied, (585, 796, 799, 845)) < 190
            or colors(copied, (605, 810, 638, 836), 30, 35)[1] < 25):
        raise AssertionError('Working directory copy confirmation is missing or obscured by a tooltip')
    if count(context, changes, (958, 52, 1378, 442)) < 600:
        raise AssertionError('Clicking the branch did not open Changes')
    # The branch trails the full composer, which narrows with the inspector.
    for frame, right in ((context, 1360), (changes, 917), (night, 917)):
        if min(colors(frame, (right - 80, 830, right, 856), 20, 15)) < 4:
            raise AssertionError('Expected both staged line counts next to the branch')
    if max(colors(clean, (837, 830, 917, 856), 20, 15)) > 3:
        raise AssertionError('Clean branch retained a staged line count')
    failure, success = colors(work, (760, 188, 922, 475), 30, 24)
    if failure < 6 or success < 12:
        raise AssertionError('Missing failure or success badges')
    source, picker, staged, result, history = map(shot, ('source','picker','staged','result','history'))
    for frame in (work, burst, command, result):
        if min(colors(frame, (405, 230, 770, 560), 12, 12)) < 2500:
            raise AssertionError('Expected both deletion and insertion bands in the open edit')
    if max(colors(thought, (405, 230, 770, 560), 12, 12)) > 450:
        raise AssertionError('Closed edit still shows its diff')
    if count(source, picker, (380, 310, 1180, 790)) < 1200:
        raise AssertionError('Missing host model picker')
    if count(source, staged, (360, 669, 1210, 714)) < 350:
        raise AssertionError('No handoff separator above the text field')
    if count(source, result, (6, 73, 253, 114)) < 80:
        raise AssertionError('The sidebar still shows the previous agent')
    if count(result, history, (335, 721, 1230, 783)) < 225:
        raise AssertionError('Up did not restore the submitted request into the new composer')
    if count(result, source, (340, 194, 1240, 518)) < 370:
        raise AssertionError('Conversation has no replacement turns')


def windows_agent_completion_scroll(directory):
    """A held thumb starts at the bottom. The final release reaches the top."""
    from PIL import Image, ImageChops

    def frame(state):
        with Image.open(directory / f'agents-slash-{state}.png') as shot:
            return shot.convert('L').resize((1380, 860))

    held, released, faded = map(frame, ('grip', 'released', 'faded'))
    top = (1352, 475, 1355, 565)
    bottom = (1352, 595, 1355, 685)
    if held.crop(bottom).getextrema()[1] > 120 or held.crop(top).getextrema()[0] < 210:
        raise AssertionError('Expected held scrollbar at the last command')
    if released.crop(top).getextrema()[1] > 185 or released.crop(bottom).getextrema()[0] < 210:
        raise AssertionError('Expected released scrollbar at the first command')
    if faded.crop(top).getextrema()[0] < 210:
        raise AssertionError('Command scrollbar did not fade after release')
    rows = (294, 466, 575, 699)
    if sum(ImageChops.difference(held, released).crop(rows).histogram()[40:]) < 250:
        raise AssertionError('Dragging the scrollbar did not move the command rows')
    if sum(ImageChops.difference(released, faded).crop(rows).histogram()[40:]) > 30:
        raise AssertionError('Fading the scrollbar displaced command rows')


def windows_lift_command(directory):
    """A held card keeps its picture and updates the command name and detail."""
    from PIL import Image, ImageChops

    def frame(key):
        with Image.open(directory / f"lift-{key}.png") as image:
            return image.convert("RGB").resize((1280, 800), Image.Resampling.LANCZOS)

    def changed(a, b, area):
        diff = ImageChops.difference(a.crop(area), b.crop(area))
        return sum(diff.convert("L").histogram()[20:])

    for strip, x, y in (("top", 476, 226), ("side", 505, 221)):
        plain, running, failed = (frame(f"{strip}-{state}")
                                  for state in ("card", "command", "failure"))
        icon = (x + 10, y + 3, x + 37, y + 27)
        title = (x + 44, y + 4, x + 80, y + 26)
        detail = (x + 90, y + 4, x + 196, y + 26)
        if changed(plain, running, icon) < 18 or changed(plain, running, title) < 35:
            raise AssertionError(f"{strip} lift still shows the original program or title")
        if changed(running, failed, detail) < 45 or changed(running, failed, title) > 8:
            raise AssertionError(f"{strip} lift did not update only the command detail")
        picture = (x + 10, y + 38, x + 248, y + 185)
        if changed(plain, running, picture) or changed(running, failed, picture):
            raise AssertionError(f"{strip} lift recaptured a live terminal while held")

    held, updated = frame("pane-command"), frame("pane-updated")
    if changed(held, updated, (36, 53, 260, 75)) < 40:
        raise AssertionError("Pane header did not update during the drag")
    if changed(held, updated, (752, 351, 1030, 381)) > 8:
        raise AssertionError("Pane drag image changed after lift")
    if held.crop((797, 355, 835, 377)).convert("L").getextrema()[0] > 120:
        raise AssertionError("Missing command name in pane drag image")


def windows_command_notice(directory):
    """The terminal notice follows the focused pane, location, and launch outcome."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"run-{name}.png") as image:
            return image.convert("RGB")

    def changed(a, b, area):
        diff = ImageChops.difference(frame(a), frame(b)).crop(area)
        return sum(diff.convert("L").histogram()[18:])

    def warning(name, area):
        return sum(r > 155 and r - g > 92 and r - b > 74
                   for r, g, b in frame(name).crop(area).getdata())

    width, height = frame("starting").size
    bottom = (width // 3, height * 2 // 3, width, height)
    top = (width // 6, int(height * .075), width * 5 // 6, height // 3)
    lower_left = (0, height * 2 // 3, width * 2 // 3, height)
    if changed("failed", "dismissed", bottom) < 1100:
        raise AssertionError("The failed command did not show a dismissible notice")
    for visible, cleared, region in (("failed", "other", bottom), ("failed", "dismissed", bottom),
                                     ("reopen", "running", top), ("remote", "cleared", lower_left)):
        if warning(visible, region) - warning(cleared, region) < 10:
            raise AssertionError(f"Missing warning transition from {visible} to {cleared}")
    # The border sits 12 logical points above the bottom. A dark glyph here
    # means a wrapped line escaped the card, even when the button was clickable.
    scale = width / 1280
    foot = frame("failed").crop((int(width * .56), height - round(18 * scale),
                                 int(width * .76), height))
    if sum(max(rgb) < 182 for rgb in foot.getdata()) > 4:
        raise AssertionError("English command explanation overflowed the bottom padding")
    if changed("starting", "failed", (0, 0, width, height // 7)) < 80:
        raise AssertionError("Tab caption did not change on command failure")


def windows_agent_commands(directory):
    """Check the real server settings detail page and its sheet transitions."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"commands-{name}.png") as image:
            return image.convert("RGB").resize((740, 572), Image.Resampling.LANCZOS)

    def changed(a, b, region):
        delta = ImageChops.difference(frame(a), frame(b)).crop(region)
        return sum(delta.convert("L").histogram()[15:])

    detail = (212, 48, 722, 515)
    for a, b, threshold in (
        ("unsupported", "empty", 600), ("empty", "new", 25000),
        ("new", "menu", 1800), ("menu", "checked", 5500),
        ("empty", "saved", 1000), ("saved", "details", 1200),
        ("duplicate", "cancelled", 25000), ("updated", "remove", 4000),
        ("remove", "removed", 4500),
    ):
        if changed(a, b, detail) < threshold:
            raise AssertionError(f"Missing Agent Commands transition {a} to {b}")
    if changed("details", "cancelled", detail) > 250:
        raise AssertionError("Cancel changed the registered command")
    # Verify the filled fields independently of the dialog background.
    # A line with zero intrinsic width can collapse to just its padding.
    filled = frame("checked").convert("L")
    for y in (145, 180, 249):
        field = filled.crop((248, y - 8, 550, y + 8))
        if sum(field.histogram()[:155]) < 45 or field.getpixel((278, 8)) < 240:
            raise AssertionError(f"Missing command field text or width at y={y}")
    if frame("mismatch").convert("L").getpixel((17, 390)) > 140:
        raise AssertionError("Missing dark appearance for the command editor")


def windows_agent_editor_selection(directory):
    """Native drag, coalesced release and selection paint across overlapping fields."""
    from PIL import Image, ImageChops

    def frame(name):
        with Image.open(directory / f"agents-editor-{name}.png") as image:
            return image.convert("RGB").resize((1380, 860), Image.Resampling.LANCZOS)

    def changed(a, b, bounds):
        diff = ImageChops.difference(frame(a), frame(b)).crop(bounds)
        return sum(diff.convert("L").histogram()[12:])

    for field, region in (
        ("command", (270, 32, 1110, 410)),
        ("drawer", (268, 570, 1250, 787)),
        ("header", (264, 0, 1120, 62)),
        ("model", (265, 100, 1320, 690)),
    ):
        if changed(field, f"{field}-selected", region) < 110:
            raise AssertionError(f"No visible selection in the {field} editor")

    # The native check asserts the JSON sent to agent.launch for both states.
    # Also require a visible response to the Executor and Planner clicks.
    for left, right in (("roles", "single"), ("single", "split")):
        if changed(left, right, (400, 135, 1370, 794)) < 550:
            raise AssertionError(f"Missing Orchestrator transition from {left} to {right}")

    if changed("registered", "manual", (265, 100, 1320, 795)) < 850:
        raise AssertionError("The registered model list did not switch to manual entry")

    # The failure card appears above the retained text. Its primary action
    # is blue, within the left half of the composer.
    retry = frame("rejected").crop((435, 155, 760, 407))
    if sum(b > 188 and b - r > 85 and b - g > 45 for r, g, b in retry.getdata()) < 380:
        raise AssertionError("Missing Retry action for an undelivered command prompt")

    # The picker keeps its anchor while the planner, account and composer
    # update in place. A reset must clear both the red and amber bars.
    def warning_pixels(state):
        return sum(r > 155 and g < 155 and b < 75 and r - g > 70
                   for r, g, b in frame(state).crop((265, 80, 1320, 820)).getdata())

    hot, warm, reset = (warning_pixels(s) for s in ("neon", "carbon", "reset"))
    if hot - warm < 150 or warm - reset < 120:
        raise AssertionError(f"Quota bars did not change with the planner and reset: {hot}, {warm}, {reset}")


def windows_agent_model_submission(directory):
    """The held prompt moves into the conversation while the model change waits."""
    from PIL import Image, ImageChops

    def capture(stage):
        with Image.open(directory / f'agents-live-model-{stage}.png') as shot:
            return shot.convert('RGB').resize((1380, 860))

    def changed(a, b, area):
        delta = ImageChops.difference(a.crop(area), b.crop(area)).convert('L')
        return sum(delta.histogram()[45:])

    live_wait, live_hold, live_ready = map(capture, ('wait', 'hold', 'ready'))
    band = (275, 389, 1230, 689)
    if changed(live_wait, live_hold, band) < 450:
        raise AssertionError('Live picker did not close after choosing a model')
    # Standalone capture keeps the inspector open. The full composer
    # scenario closes it before selecting a model.
    right = 917 if live_hold.getpixel((940, 406))[0] < 240 else 1360
    if changed(live_wait, live_hold, (right - 340, 64, right, 140)) < 110:
        raise AssertionError('Missing queued prompt above the empty editor')
    if changed(live_hold, live_ready, (296, 775, 806, 824)) < 65:
        raise AssertionError('Model wait notice did not clear')
    def blue(frame, box):
        return sum(b > r + 100 and b > g + 55 for r, g, b in frame.crop(box).getdata())

    dot = (right - 75, 788, right - 48, 810)
    if blue(live_hold, dot) < blue(live_ready, dot) + 6:
        raise AssertionError('Model switch indicator must clear after acknowledgement')


def windows_agent_model_picker(directory):
    """Check the Windows Agents overlay captured by visual_deck in the same scratch session.

    The Windows runner supplies GPUI captures instead of the macOS debug driver.
    Native input assertions in the fixture cover the chosen IDs, effort, speed,
    and draft isolation. Check the rendered controls separately here.
    """
    from PIL import Image, ImageChops

    def capture(stage):
        with Image.open(directory / f'agents-{stage}.png') as shot:
            return shot.convert('RGB').resize((1380, 860))

    windows_agent_completion_scroll(directory)
    windows_agent_model_submission(directory)
    base = capture('pending-tab')
    opened, hovered, picked, empty, query, other, favorites = [
        capture('models' + suffix)
        for suffix in ('', '-hover', '-choice', '-empty', '-query', '-claude', '-favorites')
    ]
    # The launch menu is anchored to the actual toolbar button. Measure
    # its selected row rather than depending on localized text widths.
    initial, wrapped, picked_plan = [
        capture('permissions-' + name) for name in ('default', 'wrap', 'plan')
    ]

    def permission_highlight(frame):
        rows = []
        for y in range(150, 570):
            row = frame.crop((640, y, 1200, y + 1))
            if sum(b > r + 90 and b > g + 45 for r, g, b in row.getdata()) > 260:
                rows.append(y)
        return rows

    first, last = permission_highlight(initial), permission_highlight(wrapped)
    if not (22 <= len(first) <= 31 and 22 <= len(last) <= 31):
        raise AssertionError('Missing selected permission row')
    if abs(last[0] - first[0] - 150) > 2:
        raise AssertionError('Up should wrap from Default to Manual')
    if permission_highlight(picked_plan):
        raise AssertionError('Choosing Plan left the launch menu open')
    switching, confirmed = capture('permissions-switching'), capture('permissions-confirmed')
    status = ImageChops.difference(switching, confirmed).crop((1175, 782, 1311, 816))
    if sum(status.convert('L').histogram()[45:]) < 115:
        raise AssertionError('Claude permission control did not replace Switching with Plan')

    # The pending composer sits in the center of the window. The 528 pt
    # picker stays anchored to its chip while choosing and filtering.
    def changed(a, b, area):
        delta = ImageChops.difference(a.crop(area), b.crop(area)).convert('L')
        return sum(delta.histogram()[45:])

    # Terminal output is selectable independently of the direct command field.
    # The fixture also checks the exact copied bytes and the absence of PTY input.
    direct, selected_output = capture('direct'), capture('drawer-selected')
    def selection_fill(frame):
        pixels = frame.crop((276, 530, 830, 687))
        return sum(b > r + 32 and b > g + 18 and r > 120 for r, g, b in pixels.getdata())

    if selection_fill(selected_output) < selection_fill(direct) + 100:
        raise AssertionError('Missing selection background in the terminal drawer')
    if not any(g > r + 40 for r, g, b in selected_output.crop((276, 530, 490, 687)).getdata()):
        raise AssertionError('Text selection erased the terminal foreground color')

    # Command palette on a two-thread workspace. The fixture changes the
    # active conversation without changing Meridian's working directory.
    commands, last_row, no_rows, one_row, switched = [
        capture('commands' + suffix) for suffix in ('', '-end', '-empty', '-match', '-other')
    ]
    def green_stat(frame):
        return sum(g > r + 45 and g > b + 20
                   for r, g, b in frame.crop((785, 140, 951, 191)).getdata())

    if min(green_stat(commands), green_stat(switched)) < 3:
        raise AssertionError('Switching conversations lost the Meridian diff count')
    if changed(commands, last_row, (422, 145, 916, 464)) < 550:
        raise AssertionError('Up from the first command did not reveal the last action')
    if changed(no_rows, one_row, (421, 140, 946, 221)) < 145:
        raise AssertionError('Command search did not replace the empty state with one match')

    staged, stripped, rejected, cancelled, carried = [
        capture('handoff-' + suffix) for suffix in ('on','off','failed','cancel','history')
    ]
    # A live 1380 pt window has a 264 pt sidebar and 20 pt gutters.
    # The 26 pt working-directory row sits below the controls. Only the
    # centered launch card later in this scenario uses the 780 pt cap.
    if changed(staged, stripped, (800, 672, 1140, 715)) < 45:
        raise AssertionError('Switching off the summary must clear its checkbox')
    if changed(staged, cancelled, (540, 669, 1120, 714)) < 460:
        raise AssertionError('Handoff separator must disappear on cancel')
    escaped = capture('handoff-escape')
    if changed(escaped, cancelled, (540, 669, 1120, 714)) > 100:
        raise AssertionError('Escape should remove the same handoff separator as clicking cancel')
    empty_switch, working_switch, restored_stop = [
        capture('handoff-working' + suffix) for suffix in ('-empty', '', '-cancel')
    ]
    action = (1308, 781, 1355, 818)
    if changed(empty_switch, working_switch, action) < 240:
        raise AssertionError('Typing a handoff during a reply must enable the switch button')
    if sum(b > r + 100 for r, g, b in working_switch.crop(action).getdata()) < 240:
        raise AssertionError('A staged switch takes the place of Stop during a reply')
    if sum(r > b + 100 for r, g, b in restored_stop.crop(action).getdata()) < 240:
        raise AssertionError('Cancelling a switch must leave the old reply running with Stop visible')
    if changed(rejected, cancelled, (336, 782, 762, 816)) < 175:
        raise AssertionError('Unconfirmed launch needs a visible failure message')
    if changed(carried, cancelled, (416, 118, 1224, 470)) < 300:
        raise AssertionError('Missing carried conversation or current request')
    if not any(b > r + 100 for r,g,b in staged.crop((1308, 781, 1355, 818)).getdata()):
        raise AssertionError('Handoff send control should use the accent')
    active, expanded, paused, complete, hidden = [
        capture('goal-' + name) for name in ('active', 'expanded', 'paused', 'complete', 'dismissed')
    ]
    # The goal rail follows the header when the objective grows from two lines to four.
    for frame, color in [(active, lambda r,g,b: b > r + 85),
                         (paused, lambda r,g,b: r > b + 95),
                         (complete, lambda r,g,b: g > r + 65)]:
        rail = frame.crop((287, 638, 297, 701))
        if sum(color(*pixel) for pixel in rail.getdata()) < 65:
            raise AssertionError('Missing goal status color')
    if changed(active, expanded, (298, 601, 788, 666)) < 430:
        raise AssertionError('The goal did not expand above the composer')
    if changed(paused, active, (1228, 635, 1323, 664)) < 70:
        raise AssertionError('Paused goal has no resume action')
    if changed(complete, hidden, (287, 629, 822, 710)) < 680:
        raise AssertionError('Dismissed goal still covers the transcript')
    todo, long_list, folded, loading, changes, empty, failed, done, after, lengthy, night = [
        capture('todos' + suffix) for suffix in ('', '-long', '-fold', '-loading', '-history',
            '-empty', '-failed', '-done', '-next', '-scroll', '-dark')
    ]
    if changed(todo, folded, (289, 576, 822, 668)) < 640:
        raise AssertionError('Folding the to-do card did not hide its task rows')
    if changed(folded, long_list, (290, 672, 717, 707)) < 120:
        raise AssertionError('A folded list should name the current task')
    if changed(done, after, (289, 672, 567, 707)) < 150:
        raise AssertionError('Finished list must disappear on the following turn')
    if not any(g > r + 45 and g > b + 30 for r,g,b in done.crop((291, 672, 562, 709)).getdata()):
        raise AssertionError('Missing completed progress color')
    if not any(b > r + 80 for r,g,b in todo.crop((294, 624, 597, 648)).getdata()):
        raise AssertionError('Current task must use the accent')
    if changed(changes, loading, (920, 415, 1312, 576)) < 475:
        raise AssertionError('History did not replace the loading state')
    oldest, newest = capture('todos-history-end'), capture('todos-history-home')
    history_rows = (1047, 307, 1350, 547)
    if changed(changes, oldest, history_rows) < 1250:
        raise AssertionError('End did not reveal older to-do changes')
    if changed(changes, newest, history_rows) > 30:
        raise AssertionError('Home did not restore the most recent to-do changes')
    if changed(changes, oldest, (290, 577, 1348, 817)) > 30:
        raise AssertionError('History scrolling changed the underlying to-do card or editor')
    if changed(empty, failed, (930, 500, 1305, 578)) < 105:
        raise AssertionError('History empty and error states must differ')
    if changed(lengthy, long_list, (291, 471, 815, 669)) < 1400:
        raise AssertionError('Long list must show a scrollable group of tasks')
    if night.getpixel((990, 511))[1] > 50 or lengthy.getpixel((990, 511))[1] < 220:
        raise AssertionError('Long to-do list lost the card appearance')
    asking, partial, answer, closed, lost = [
        capture('btw-' + suffix) for suffix in ('asking', 'partial', 'answer', 'closed', 'unanswered')
    ]
    # The independent card grows upward as a second page arrives.
    for image, y in ((asking, 614), (answer, 578), (closed, 578), (lost, 615)):
        if image.crop((291, y + 14, 297, 693)).convert('L').getextrema()[0] > 214:
            raise AssertionError('Missing side question rail')
    if changed(answer, closed, (1168, 582, 1334, 615)) < 70:
        raise AssertionError('Closing the terminal panel must hide its control')
    if changed(answer, closed, (301, 622, 902, 700)) > 30:
        raise AssertionError('Closing the terminal panel must preserve the answer')
    if changed(partial, answer, (297, 636, 838, 704)) < 220:
        raise AssertionError('Did not replace the partial answer note')
    if changed(lost, asking, (298, 665, 792, 703)) < 115:
        raise AssertionError('Missing early-close explanation')
    slash, last, disabled, filtered, dark_command, claude = [
        capture(name) for name in ('slash', 'slash-last', 'slash-disabled', 'slash-filter',
                                   'slash-dark', 'slash-claude')
    ]
    # The list floats over the goal card. The row content and selected
    # background must stay at the same coordinates as in a plain thread.
    over_goal = capture('goal-command')
    command_row = (300, 676, 1343, 696)
    if changed(filtered, over_goal, command_row) > 35:
        raise AssertionError('Goal card displaced or covered command completion')
    if changed(active, over_goal, command_row) < 150:
        raise AssertionError('Command completion did not cover the goal card')
    # First and fourth rows exchange their highlights when Up wraps.
    for y in (587, 677):
        # Selection uses a low-contrast fill, below the text threshold.
        delta = ImageChops.difference(slash, last).convert('L').crop((298, y, 1348, y + 20))
        if sum(delta.histogram()[9:]) < 9000:
            raise AssertionError('Slash command highlight did not wrap')
    if changed(disabled, capture('attachments-menu'), (297, 672, 547, 705)) < 80:
        raise AssertionError('Commands must show a disabled explanation for a nonempty draft')
    if changed(slash, filtered, (297, 582, 1338, 662)) < 520:
        raise AssertionError('Filtering did not narrow the list of commands')
    grip, released, faded = [capture('slash-' + name) for name in ('grip', 'released', 'faded')]
    if changed(grip, released, (300, 477, 690, 685)) < 450:
        raise AssertionError('Dragging the completion thumb did not reveal the first commands')
    if changed(released, faded, (1347, 456, 1363, 585)) < 200:
        raise AssertionError('Completion indicator should disappear after release')
    if changed(released, faded, (300, 474, 1336, 690)) > 45:
        raise AssertionError('Fading the completion indicator moved or changed the results')
    for panel, y, light in [(filtered, 676, True), (dark_command, 676, False), (claude, 247, True)]:
        x = 445 if panel is claude else 297
        label = panel.crop((x, y, x + 70, y + 20)).convert('L')
        lo, hi = label.getextrema()
        if hi - lo < 75 or (label.getpixel((0, 0)) > 127) != light:
            raise AssertionError('Missing command row or incorrect theme')
    menu, mentions, added, files, opened_image, restored_files = [
        capture(name) for name in ('attachments-menu', 'mentions', 'mention-added',
                                   'attachments', 'attachment-open', 'attachments-return')
    ]
    selected_menu = capture('attachments-menu-last')
    row_delta = ImageChops.difference(menu, selected_menu).convert('L')
    if sum(row_delta.crop((300, 676, 534, 696)).histogram()[9:]) < 3300:
        raise AssertionError('Up did not select the last enabled add action')
    if changed(menu, selected_menu, (298, 564, 538, 655)) > 30:
        raise AssertionError('Keyboard navigation unexpectedly closed the add menu')
    if changed(menu, capture('chat'), (277, 549, 582, 715)) < 900:
        raise AssertionError('The add menu should open above the composer')
    expanded_menu = capture('attachment-changes')
    # The parent remains in place, Changes stays selected and the file list
    # has its own highlighted first action. The draft and its viewport stay put.
    if changed(menu, expanded_menu, (299, 591, 528, 632)) > 35:
        raise AssertionError('Opening the changed-file submenu replaced the parent menu')
    for area in ((299, 632, 533, 670), (557, 535, 846, 620)):
        if changed(menu, expanded_menu, area) < 1800:
            raise AssertionError('The add menu lost the selected parent or child action')
    if changed(menu, expanded_menu, (300, 728, 1300, 790)) > 60:
        raise AssertionError('Menu navigation or IME commits altered the covered draft')
    # The pointer rests over the selected file. Hover must not replace
    # the keyboard highlight with a lighter background.
    selected_fill = filtered.getpixel((947, 686))
    if max(abs(a-b) for a,b in zip(mentions.getpixel((947, 686)), selected_fill)) > 3:
        raise AssertionError('File and command completion use different selection fills')
    if changed(mentions, added, (280, 643, 1358, 732)) < 700:
        raise AssertionError('Tab did not replace the file results with a reference')
    if changed(files, added, (287, 646, 892, 728)) < 1400:
        raise AssertionError('Image attachments should have thumbnails')
    if changed(files, opened_image, (348, 205, 1100, 591)) < 40000:
        raise AssertionError('Opening a thumbnail should enlarge the image')
    # The SVG has a navy sky and green foreground. Both must survive the
    # physical-pixel crop, which is separate from the full PNG in the draft.
    thumb = list(files.crop((291, 573, 412, 746)).getdata())
    if (sum(b > r + 30 and b < 100 and g < 80 for r, g, b in thumb) < 1300 or
            sum(g > r + 40 and g > 185 and b > 150 for r, g, b in thumb) < 300):
        raise AssertionError('Composer thumbnail lost its aspect fill or colour channels')
    failed_picture = capture('attachment-error')
    error_line = failed_picture.crop((539, 415, 841, 445)).convert('L')
    if (sum(error_line.histogram()[147:]) < 150 or
            sum(error_line.histogram()[0:105]) < 7000):
        raise AssertionError('An invalid clipboard image must replace the loader with a named error')
    pasted_image = capture('attachment-paste')
    # The file and clipboard use the very same 840 × 420 picture. Only the
    # file gets sidebar, Explorer and default-app buttons beside Close.
    if changed(opened_image, pasted_image, (306, 246, 1070, 601)) > 100:
        raise AssertionError('The same picture changed scale between file and clipboard')
    def white_ink(frame, x):
        return sum(min(pixel) > 170 for pixel in
                   frame.crop((x - 10, 19, x + 10, 39)).getdata())

    for x in (1241, 1277, 1313, 1349):
        if white_ink(opened_image, x) < 5 or (white_ink(pasted_image, x) >= 5) != (x == 1349):
            raise AssertionError(f'Wrong file or clipboard image action at {x}')
    if changed(files, restored_files, (292, 654, 902, 724)) > 220:
        raise AssertionError('Switching away and back lost an attachment')

    # Terminal pickers start unselected even with a highlighted CLI row.
    empty_form, picked_form, own, last, multi = [
        capture('picker-' + stage) for stage in ('empty', 'next', 'own', 'last', 'multi')
    ]
    if changed(empty_form, picked_form, (1253, 662, 1348, 701)) < 450:
        raise AssertionError('Next did not become available after answering')
    if changed(picked_form, own, (300, 618, 682, 656)) < 130:
        raise AssertionError('Custom answer did not appear in the terminal form')
    if changed(picked_form, last, (300, 514, 1348, 701)) < 600:
        raise AssertionError('Final question kept the first question controls')
    if changed(last, multi, (300, 514, 1348, 701)) < 1000:
        raise AssertionError('Multi-select card did not replace the stepped picker')
    if any(changed(empty_form, frame, (296, 723, 1298, 754)) > 65
           for frame in (picked_form, own, last, multi)):
        raise AssertionError('The terminal form changed the chat draft')

    trust, closed, hooks, failed_choice, update, numbered = [
        capture('dialog-' + stage) for stage in
        ('trust', 'done', 'hooks', 'failed', 'update', 'numbered')
    ]
    for frame in (trust, hooks, failed_choice, update, numbered):
        if changed(frame, closed, (282, 474, 1368, 709)) < 1600:
            raise AssertionError('Terminal dialog did not appear or dismiss')
        if changed(frame, closed, (294, 722, 1308, 755)) > 60:
            raise AssertionError('Terminal choice disturbed the chat draft')
    if changed(hooks, failed_choice, (288, 671, 1328, 709)) < 105:
        raise AssertionError('Missing terminal acknowledgement needs visible feedback')
    if changed(update, trust, (290, 504, 1348, 702)) < 800:
        raise AssertionError('Terminal choices did not follow the live screen')

    # Returning to the same request restores both the selected label and
    # custom answer. Enter during IME composition must leave the form open.
    default, custom, marked, restored, in_flight, retry, done = [
        capture('questions-' + name) for name in (
            'default', 'custom', 'ime', 'return', 'sending', 'failed', 'answered'
        )
    ]
    options = (300, 439, 1348, 549)
    if changed(default, custom, options) < 100 or changed(custom, restored, options) > 50:
        raise AssertionError('Question choice did not move and persist across conversations')
    if changed(custom, marked, (301, 549, 1348, 657)) < 250:
        raise AssertionError('Question input did not switch fields')
    if changed(in_flight, restored, (1198, 661, 1348, 704)) < 450:
        raise AssertionError('Question submit button did not enter its sending state')
    if changed(retry, restored, (302, 661, 802, 704)) < 90:
        raise AssertionError('Unconfirmed answer has no feedback')
    if changed(retry, done, (287, 403, 1358, 709)) < 1500:
        raise AssertionError('Successful submission did not dismiss the questions')
    if any(changed(default, frame, (292, 722, 1343, 764)) > 55
           for frame in (custom, marked, restored, in_flight, retry, done)):
        raise AssertionError('Question editing changed the conversation draft')

    # A hosted command, file grant and permission profile share the same
    # dock. Sending must disable the buttons without covering the draft.
    command, selected, sending, failed, files, answered, permissions = [
        capture('approval-' + stage) for stage in (
            'command', 'selected', 'sending', 'failed', 'file', 'answered', 'permissions'
        )
    ]
    controls = (293, 659, 650, 705)
    def blue_selection(frame):
        text = frame.crop((299, 596, 532, 635))
        colors = text.getcolors(text.width * text.height)
        return sum(n for n, (r, g, b) in colors
                   if b > 205 and b > g + 20 and g > r + 8)
    if blue_selection(selected) < blue_selection(command) + 400:
        raise AssertionError('No blue selection on the command awaiting approval')
    if changed(selected, sending, controls) < 200:
        raise AssertionError('Approval buttons did not dim while awaiting a reply')
    if changed(failed, sending, (292, 529, 742, 659)) < 220:
        raise AssertionError('Missing unconfirmed response feedback')
    if changed(files, answered, controls) < 450:
        raise AssertionError('Answered approval still occupies the dock')
    if changed(permissions, files, (292, 499, 702, 654)) < 450:
        raise AssertionError('Permission details were not rendered')
    if any(changed(command, frame, (292, 722, 1343, 764)) > 55
           for frame in (selected, sending, failed, files, answered, permissions)):
        raise AssertionError('The approval card changed the draft')

    # The docked plan follows the approval state until the reader expands
    # it. This must not move the bottom toolbar or clear the draft.
    plan, gate, expanded, speed = [
        capture('hosted-' + key) for key in ('plan', 'gate', 'expanded', 'speed')
    ]
    plan_on = capture('hosted-plan-on')
    permissions, queued, nested = [
        capture('hosted-' + name) for name in ('permissions', 'next-access', 'model-permissions')
    ]
    # The two triggers share the same menu. Its checked mode moves from
    # Agent in row two to Read Only in row one after the toolbar choice.
    def access_row(image, baseline, area):
        left, top, right, bottom = area
        rows = []
        for y in range(top, bottom):
            strip = (left, y, right, y + 1)
            row = image.crop(strip)
            if (sum(b > r + 95 and b > g + 50 for r, g, b in row.getdata()) > 260
                    and changed(image, baseline, strip) > 200):
                rows.append(y)
        if not 22 <= len(rows) <= 31:
            raise AssertionError('Missing selection in the hosted permissions menu')
        return rows[0]

    active_y = access_row(permissions, plan_on, (640, 600, 1290, 780))
    picked_y = access_row(nested, speed, (480, 300, 1360, 785))
    if not (705 <= active_y <= 726 and picked_y < active_y - 35):
        raise AssertionError('Hosted menu selection did not follow its trigger and current mode')
    if changed(queued, plan_on, (970, 782, 1242, 816)) < 160:
        raise AssertionError('The toolbar did not show the pending read-only choice')

    def plan_accent(frame):
        return sum(b - r > 95 and b - g > 55
                   for r, g, b in frame.crop((1248, 785, 1311, 813)).getdata())
    if min(map(plan_accent, (plan_on, gate, expanded))) < plan_accent(plan) + 25:
        raise AssertionError('Plan selection must survive a gate and checklist expansion')
    if changed(plan, plan_on, (290, 570, 1348, 707)) > 30:
        raise AssertionError('Toggling Plan changed the current checklist')

    working, steer = capture('hosted-working'), capture('hosted-steer')
    for frame in (working, steer):
        red = sum(r - g > 100 for r, g, b in frame.crop((1319, 783, 1351, 815)).getdata())
        if red < 460:
            raise AssertionError('Stop must stay at the trailing edge while steering')
    def dark_pixels(frame):
        return sum(max(pixel) < 65 for pixel in frame.crop((1279, 783, 1311, 815)).getdata())
    if dark_pixels(steer) - dark_pixels(working) < 485:
        raise AssertionError('Only a nonempty draft should expose the steer button')

    # The leading accent travels with the header. Unlike a text crop, its
    # location works with both CJK and Latin system font metrics.
    def header_y(image, name):
        xs = range(287, 296) if name == 'goal' else range(295, 314)
        for y in range(561, 705):
            colors = (image.getpixel((x, y)) for x in xs)
            if sum(b > r + 85 and b > g + 45 for r, g, b in colors) >= 2:
                return y
        raise AssertionError(f'Missing {name} header accent')

    for name, before, after in [
            ('todos', todo, folded), ('goal', active, capture('goal-expanded')),
            ('hosted', gate, expanded)]:
        animated = (directory / f'agents-{name}-half.png').is_file()
        middle = capture(name + ('-half' if animated else '-instant'))
        y0, y1 = header_y(before, name), header_y(after, name)
        expected = (y0 + y1) / 2 if animated else y1
        if abs(y0 - y1) < 20 or abs(header_y(middle, name) - expected) > 2.5:
            raise AssertionError(f'Wrong {name} expansion curve or reduced-motion state')
        if changed(middle, after, (292, 785, 1353, 813)) > 12:
            raise AssertionError(f'{name} transition moved the draft toolbar')

    steps = (282, 584, 1358, 709)
    if min(changed(frame, gate, steps) for frame in (plan, expanded)) < 250:
        raise AssertionError('Hosted plan did not collapse and expand above the draft')
    if changed(speed, expanded, (275, 389, 1230, 689)) < 450:
        raise AssertionError('No hosted model picker over the expanded plan')
    def amber(frame, area=(550, 769, 1210, 820)):
        pixels = frame.crop(area)
        colors = pixels.getcolors(pixels.width * pixels.height)
        return sum(n for n, (r, g, b) in colors
                   if r > 170 and r > g + 44 and g > b + 30)
    if amber(gate) < amber(plan) + 8 or amber(expanded) < amber(plan) + 8:
        raise AssertionError('High context usage must remain amber across plan changes')

    def blue(frame, box):
        return sum(b > r + 100 and b > g + 55 for r, g, b in frame.crop(box).getdata())

    # With Codex selected, the rail marker is centered on the third tile,
    # on the right edge of the rail. Use its position to locate the rows.
    marks = [(x, y) for x in range(664, 690) for y in range(185, 225)
             if blue(opened, (x, y, x + 1, y + 11)) >= 10]
    if not marks:
        raise AssertionError('Missing right-side Codex selection marker')
    left = min(x for x, _ in marks) - 40
    top = min(y for _, y in marks) - 96

    def region(x1, y1, x2, y2):
        return left + x1, top + y1, left + x2, top + y2

    star = region(230, 86, 254, 108)
    if changed(opened, hovered, star) < 5:
        raise AssertionError('Hover did not reveal the second row favorite button')
    if amber(picked, star) < 8 or amber(picked, region(10, 329, 133, 355)) < 6:
        raise AssertionError('Favorite star or selected speed bolt lost its amber fill')
    if changed(empty, query, region(65, 51, 278, 230)) < 75:
        raise AssertionError('Clearing an unmatched query did not restore search results')
    band = (615, 108, 1210, 404)
    for stage in (opened, hovered, picked, empty, query, other, favorites):
        if changed(base, stage, band) < 250:
            raise AssertionError('Model picker missing above the composer')
    if changed(opened, picked, band) < 50 or changed(picked, query, band) < 150:
        raise AssertionError('Model selection or filter did not repaint the list')
    if changed(query, other, band) < 100 or changed(other, favorites, band) < 100:
        raise AssertionError('Provider details or favorite rows did not update')
    # Reopening on Claude shifts the anchor left to make room for the
    # permission chip. Compare the unobstructed start of the draft.
    draft = (440, 415, 550, 455)
    if opened.crop(draft).convert('L').getextrema()[0] > 95:
        raise AssertionError('Pending draft was not visible')
    for stage in (picked, query, other, favorites):
        if changed(opened, stage, draft) > 10:
            raise AssertionError('Choosing a provider changed the pending draft')
    if changed(picked, other, (644, 431, 790, 462)) < 100:
        raise AssertionError('Provider-specific speed options did not update')


@scenario('terminal-agent-tab-return', 'interaction', server=True)
def terminal_agent_tab_return(d):
    """A TUI still receives keys and repaints after switching away and back."""
    import shlex
    probe = r"""import os, tty
tty.setraw(0)
os.write(1, b'\x1b[?1049h\x1b[2J\x1b[HWaiting ' + b'for key')
for i in range(2):
    key = os.read(0, 1)
    os.write(1, b'\x1b[2J\x1b[HReceived ' + key)
line = bytearray()
while not line.endswith(b'\r'):
    line.extend(os.read(0, 1))
os.write(1, b'\x1b[2J\x1b[HSubmitted ' + line[:-1])
if os.read(0, 1) == b'\r':
    os.write(1, b'\r\n\x1b[1;32mQuick Return\x1b[0m')
    quoted = bytearray()
    while not quoted.endswith(b'\r'):
        quoted.extend(os.read(0, 1))
    heading, _, body = quoted[:-1].partition(b'\n')
    if '“Launch review”'.encode() in heading:
        os.write(1, '\r\nSource “Launch review”'.encode())
    os.write(1, b'\r\nQuote received ' + body.replace(b'\n', b' / '))
    os.write(1, b'\r\n[Meridian Web](http://127.0.0.1:8080/one)')
    os.write(1, '\r\n[查看源文件](app/状态.rs:2:7)'.encode())
    citation = bytearray()
    while not citation.endswith(b'\r'):
        citation.extend(os.read(0, 1))
    os.write(1, b'\r\nCitation ' + citation[:-1])
    resumed = bytearray()
    while not resumed.endswith(b'\r'):
        resumed.extend(os.read(0, 1))
    os.write(1, b'\r\nResumed ' + resumed[:-1])
    os.read(0, 1)
os.write(1, b'\x1b[?1049l')"""
    first = d.window()['selectedTab']
    d.op('renderProbe', value='send', text='/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    ready = d.expect(lambda w: any('Waiting for key' in p['viewport'] for p in w['panes']),
                     'TUI entered the alternate screen')
    pane = next(p['id'] for p in ready['panes'] if 'Waiting for key' in p['viewport'])

    def shows(window, text):
        return window['selectedTab'] == first and any(
            p['id'] == pane and text in p['viewport'] for p in window['panes'])

    d.type('a')
    d.expect(lambda w: shows(w, 'Received a'), 'first keystroke updated the TUI')
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first, 'second tab is active')
    d.op('selectTab', tab=first)
    d.expect(lambda w: shows(w, 'Received a'), 'TUI screen restored on return')
    d.type('b')
    d.expect(lambda w: shows(w, 'Received b'), 'second keystroke repainted the same pane')
    # Agents sends to the same pane after switching conversations. Exercise
    # the shared receiver with a second trip before ending the interaction.
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first, 'leave the receiving tab')
    d.op('selectTab', tab=first)
    d.expect(lambda w: shows(w, 'Received b'), 'return to the receiving pane')
    d.op('renderProbe', value='send', text='中文草稿\r')
    d.expect(lambda w: shows(w, 'Submitted 中文草稿'), 'one Unicode prompt reached the original TUI')
    d.op('renderProbe', value='send', text='\r')
    d.expect(lambda w: shows(w, 'Quick Return'), 'Return keycap sends a bare carriage return')
    # The quote retains its original conversation title after a transfer.
    d.op('renderProbe', value='send',
         text="> Quoting part of Codex's reply (from another conversation “Launch review” with Codex):\n> 检查通过\n\n继续\r")
    d.expect(lambda w: shows(w, '“Launch review”'), 'the receiving pane gets the quote source')
    d.expect(lambda w: shows(w, '> 检查通过 /  / 继续'), 'quoted excerpt is separated from the prompt')
    # The Windows Agents fixture opens this reply in its own local site.
    # Verify the reply also survives a round trip in the backing TUI.
    d.expect(lambda w: shows(w, '[Meridian Web](http://127.0.0.1:8080/one)'), 'link in agent reply')
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first, 'switch away from the linked reply')
    d.op('selectTab', tab=first)
    d.expect(lambda w: shows(w, '[Meridian Web](http://127.0.0.1:8080/one)'), 'return to the linked reply')
    # The line number in the source gutter attaches a workspace-relative
    # citation. Copy preserves both numbers, while the gutter cites the line.
    d.expect(lambda w: shows(w, '[查看源文件](app/状态.rs:2:7)'), 'source link in restored reply')
    d.op('renderProbe', value='send', text='@app/状态.rs:L2\r')
    d.expect(lambda w: shows(w, 'Citation @app/状态.rs:L2'), 'line citation delivered to the same pane')
    # Keep the preview owner and its citation together when returning.
    # The Windows Agents check also verifies the inspector and source mode.
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first and
             all('Citation @app/状态.rs:L2' not in p['viewport'] for p in w['panes']),
             'other conversation has no citation from the first one')
    d.op('selectTab', tab=first)
    d.expect(lambda w: shows(w, 'Citation @app/状态.rs:L2') and
             shows(w, '[查看源文件](app/状态.rs:2:7)'), 'source reply and citation stayed with their owner')
    # A command search and a pending agent draft stay in the Agents UI.
    # The terminal receiving prompts must still be the original tab and
    # see only the next deliberately submitted message after returning.
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != first, 'leave the agent before opening another draft')
    d.op('selectTab', tab=first)
    d.op('renderProbe', value='send', text='返回原会话\r')
    d.expect(lambda w: shows(w, 'Resumed 返回原会话'), 'original conversation accepts input after returning')
    d.type('q')
    d.expect(lambda w: not shows(w, 'Submitted 中文草稿'), 'TUI relinquished the alternate screen')


@scenario('terminal-agent-cursor', 'interaction', server=True)
def terminal_agent_cursor(d):
    """An application owns its cursor until a user style override, then resumes its latest shape."""
    import shlex
    probe = r"""import os, tty
tty.setraw(0)
def frame(seq):
    os.write(1, seq)
    os.read(0, 1)
frame(b'\x1b[2J\x1b[HPrimary' + b' cursor\x1b[3;1HInput: \x1b[?25h\x1b[6 q')
frame(b'\x1b[?1049h\x1b[2J\x1b[HAgent probe\x1b[3;1HInput: \x1b[?25l\x1b[2 q\x1b]12;#00ff00\x07')
frame(b'\x1b[?25h\x1b[6 q')
frame(b'\x1b[?25l')
frame(b'\x1b[?25h')
frame(b'\x1b[4 q\x1b]112\x07')
os.write(1, b'\x1b[0 q\x1b[?1049l\x1b[0 q')"""

    def send(text):
        d.op('renderProbe', value='send', text=text)

    def cursor(visible, requested, displayed):
        def matches(window):
            pane = window['panes'][0]
            value = pane.get('cursor', {})
            return ('Agent probe' in pane['viewport'] and value.get('visible') is visible
                    and value.get('requestedStyle') == requested and value.get('style') == displayed
                    and value.get('blinking') is False)
        d.expect(matches, f'cursor visibility {visible}, requested {requested}, displayed {displayed}', timeout=10)

    send('/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    # The primary bar and alternate-screen hidden cursor occupy the same
    # coordinates. The Windows paint cache must not bridge this transition.
    d.expect(lambda w: 'Primary cursor' in w['panes'][0]['viewport']
             and w['panes'][0].get('cursor', {}).get('visible')
             and w['panes'][0]['cursor'].get('requestedStyle') == 0,
             'primary screen starts with a visible bar')
    send('t')
    cursor(False, 1, 1)
    send('a')
    cursor(True, 0, 0)
    # A sustained hide must clear the bar, but input can still reveal it.
    send('h')
    cursor(False, 0, 0)
    send('s')
    cursor(True, 0, 0)
    # Keep the live TUI focused while the grid is remeasured and restored.
    for width, height in ((896, 480), (1280, 800)):
        d.op('resize', width=width, height=height)
        cursor(True, 0, 0)
    d.palette('Enable Force Cursor Style')
    cursor(True, 0, 1)
    send('b')
    cursor(True, 2, 1)
    d.palette('Disable Force Cursor Style')
    cursor(True, 2, 2)
    send('q')


@scenario('terminal-agent-queries', 'interaction')
def terminal_agent_queries(d):
    """Local agents can query both grid and pixel extents before accepting a key."""
    import shlex
    probe = r"""import os, re, select, termios, time, tty
old = termios.tcgetattr(0)
try:
    tty.setraw(0)
    os.write(1, b'\x1b[2J\x1b[H\x1b[16t\x1b[14t\x1b[18t')
    data = b''
    deadline = time.monotonic() + 3
    while data.count(b't') < 3 and select.select([0], [], [], max(0, deadline-time.monotonic()))[0]:
        data += os.read(0, 512)
    m = re.fullmatch(rb'\x1b\[6;(\d+);(\d+)t\x1b\[4;(\d+);(\d+)t\x1b\[8;(\d+);(\d+)t', data)
    if m:
        h, w, height, width, rows, cols = map(int, m.groups())
        if min(h, w) > 0 and (height, width) == (h * rows, w * cols):
            os.write(1, b'query-' + b'ready')
            if select.select([0], [], [], 6)[0]:
                os.write(1, b'\r\nreceived-' + os.read(0, 128).hex().encode() + b'-end')
finally:
    termios.tcsetattr(0, termios.TCSANOW, old)"""
    d.op('renderProbe', value='send', text='/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    d.expect(lambda w: 'query-ready' in w['panes'][0]['viewport'], 'ordered geometry replies', timeout=8)
    d.op('renderProbe', value='send', text='k')
    d.expect(lambda w: 'received-6b-end' in w['panes'][0]['viewport'], 'only one key after terminal queries')


@scenario('terminal-agent-stream', 'interaction', server=True)
def terminal_agent_stream(d):
    """An alternate-screen agent accepts input, redraws while idle and accepts another key."""
    import shlex
    probe = r"""import os, time, tty
tty.setraw(0)
os.write(1, b'\x1b[?1049h\x1b[2J\x1b[Hagent-' + b'ready')
key = os.read(0, 1)
os.write(1, b'\x1b[H\x1b[2Kfirst-' + key.hex().encode())
time.sleep(0.25)
os.write(1, b'\x1b[3;1Hbackground-' + b'redraw')
key = os.read(0, 1)
os.write(1, b'\x1b[4;1Hsecond-' + key.hex().encode() + b'\x1b[?25l')
commit = b''
while not commit.endswith(b'\r'):
    commit += os.read(0, 64)
os.write(1, b'\x1b[?25h\x1b[6;1Hcommit-' + commit.hex().encode() + b'-end')
after = os.read(0, 1)
os.write(1, b'\x1b[7;1Hafter-' + after.hex().encode())
os.write(1, b'\x1b[>11u\x1b[8;1Hsegments-' + b'ready')
segments = b''
while not segments.endswith(b'\r'):
    segments += os.read(0, 64)
os.write(1, b'\x1b[11;1Hsegments-' + segments.hex().encode() + b'-end')
os.write(1, b'\x1b[<u\x1b[>1u\x1b[8;1Hkeys-' + b'ready')
for row in (9, 10):
    arrow = b''
    while not arrow.endswith(b'B'):
        arrow += os.read(0, 1)
    os.write(1, ('\x1b[%d;1Harrow-%d-' % (row, row)).encode() + arrow.hex().encode() + b'-end')
os.read(0, 1)
os.write(1, b'\x1b[<u\x1b[?2026h\x1b[?25l\x1b[2J\x1b[Hrestoring')
os.write(1, b'\r\x1b[')
os.write(1, b'2Krestored-' + b'live\x1b[?25h\x1b[?2026l')
last = os.read(0, 1)
os.write(1, b'\x1b[?1049l\r\nreturned-' + last.hex().encode() + b'\r\n')"""
    def send(text):
        d.op('renderProbe', value='send', text=text)

    send('/usr/bin/python3 -c ' + shlex.quote(probe) + '\r')
    d.expect(lambda w: 'agent-ready' in json.dumps(w['panes']), 'alternate screen ready', timeout=10)
    send('a')
    d.expect(lambda w: all(label in json.dumps(w['panes']) for label in ('first-61', 'background-redraw')),
             'live input and redraw without a second key')
    send('\r')
    d.expect(lambda w: 'second-0d' in json.dumps(w['panes']), 'Return reached the same terminal')
    # Use the first responder's insertText path while the agent hides its VT cursor.
    # Windows also starts composition while the draft is offscreen and checks the
    # independent mirror, candidate rectangle and tab switch in visual_composer.
    d.type('fugue1')
    # A direct commit while hovering the green window control still belongs
    # to the agent. Windows also covers the pending press and open menu.
    green = d.window()['windowControls'][2]['rect']
    d.op('pointer', event='move', x=green['x'] + green['width'] / 2,
         y=green['y'] + green['height'] / 2)
    # The Windows IME fixture also switches owners before a late commit,
    # checks the original selection is gone and captures the Glass preedit.
    d.op('interface', interface=dict(format='fugue-interface-appearance-v1', style='glass',
                                     tintWithTheme=False, paneGlass=True))
    d.type('中文')
    d.type('z')
    d.op('interface', interface=dict(format='fugue-interface-appearance-v1', style='classic',
                                     tintWithTheme=True, paneGlass=False))
    d.op('pointer', event='move', x=120, y=23)
    # Keep the unsent draft while Find locates an earlier reply. Windows
    # --composer additionally replaces the pipe with this editor open and
    # rechecks that the match is visible in the replacement scrollback.
    d.op('find')
    d.type('first-61')
    d.expect(lambda w: w['panes'][0]['searchQuery'] == 'first-61'
             and w['panes'][0]['searchTotal'] == 1, 'find earlier output during a draft')
    # The grid can change before the next search refresh. Keep the editor
    # and resolve its live match on each new grid without typing into the TUI.
    for width in (1040, 1280):
        d.op('resize', width=width, height=800)
        d.expect(lambda w: abs(w['screenFrame']['width'] - width) < 2
                 and w['panes'][0]['searchQuery'] == 'first-61'
                 and w['panes'][0]['searchTotal'] == 1
                 and 'first-61' in w['panes'][0]['viewport'],
                 f'Find still targets the live reply after resize to {width}')
    d.key('escape')
    d.expect(lambda w: w['panes'][0]['responder'] and not w['panes'][0]['searchOpen'],
             'closing Find returns input to the original agent')
    d.type('q3')
    send('\r')
    expected = 'commit-' + 'fugue1中文zq3\r'.encode().hex() + '-end'
    d.expect(lambda w: expected in json.dumps(w['panes']) and not w['panes'][0]['preedit']['marked'],
             'one Unicode commit followed by Return with no residual marked text')
    d.type('x')
    d.expect(lambda w: 'after-78' in json.dumps(w['panes']) and not w['panes'][0]['preedit']['marked'],
             'first key after Unicode composition reaches the same agent')
    # The agent can request every key while the input method commits two
    # segments. Only committed Unicode belongs in the PTY, with no CSI-u
    # reports for the letters that produced those segments.
    d.expect(lambda w: 'segments-ready' in json.dumps(w['panes']), 'agent requested full key reports')
    d.type('中')
    d.type('文🙂')
    send('\r')
    segments = 'segments-' + '中文🙂\r'.encode().hex() + '-end'
    d.expect(lambda w: segments in json.dumps(w['panes']) and not w['panes'][0]['preedit']['marked'],
             'two consecutive text commits under enhanced key reporting')
    # DebugControl posts key-downs. Windows also checks the intervening
    # key-up after Shift is lifted via the native HWND in visual_focus.
    d.expect(lambda w: 'keys-ready' in json.dumps(w['panes']), 'agent enabled enhanced keys')
    for row, flags, arrow in [(9, ['shift'], b'\x1b[1;2B'), (10, [], b'\x1b[B')]:
        d.op('key', keyCode=125, text='\uf701', modifiers=flags)
        expected = 'arrow-%d-%s-end' % (row, arrow.hex())
        d.expect(lambda w: expected in json.dumps(w['panes']), 'Down reports its current modifiers')
    send('r')
    # The Windows transport tests split this redraw across a snapshot and its buffered output.
    def restored(w):
        pane = w['panes'][0]
        return (pane['alternateScreen'] and 'restored-live' in pane['viewport']
                and 'restoring' not in pane['viewport'] and pane.get('cursor', {}).get('visible'))

    d.expect(restored, 'complete redraw and visible cursor without another keystroke')
    d.type('q')
    d.expect(lambda w: not w['panes'][0]['alternateScreen'] and 'returned-71' in w['panes'][0]['viewport'],
             'the restored terminal accepted one key and returned to the shell')


@scenario('terminal-exit-status', 'interaction', server=True)
def terminal_exit_status(d):
    '''Keep the last output and numeric exit status on the same pane.'''
    pane = d.window()['panes'][0]['id']
    d.op('renderProbe', value='send', text="printf 'final-%s\\n' output; exit 37\r")
    d.expect(lambda w: any(p['id'] == pane and p.get('exit') == 37
                           and 'final-output' in p.get('capture', '') for p in w['panes']),
             'final output and exit status remain visible', timeout=10)

    def header(w):
        return next(p['header'] for p in w['panes'] if p['id'] == pane)

    h = header(d.window())
    frame, title = h['actual'], h['titleRegion']
    y = frame['y'] + frame['height'] / 2
    x = frame['x'] + title['x']
    d.op('hover', x=x + title['width'] / 2, y=y)
    d.expect(lambda w: header(w)['titleHovered'], 'exited pane retains its title handle')
    d.op('hover', x=x + title['width'] + 10, y=y)
    d.expect(lambda w: not header(w)['titleHovered'], 'exit status stays outside the title handle')


@scenario('program-redraw-whole', 'interaction', server=True)
def program_redraw_whole(d):
    """A program that redraws as Cursor's agent does (Ink: each frame erases the lines it drew and
    writes them all again in one write, 30 times a second, without synchronized output) is never
    drawn half done: every frame the app draws of the pane (the `renderProbe` debug operation) shows
    one whole frame of it. The terminal hands the server a write in 1 KiB pieces; the server passes
    a write on as one (fugue-pty's BurstReader), else the app drew erased lines (flicker)."""
    import re, shutil, tempfile
    from pathlib import Path
    root = Path(__file__).resolve().parents[4]
    source = (root / 'scripts/web-phone.py').read_text()
    stub_text = eval(re.search(r"^INK_STUB = (r'''.*?''')$", source, re.S | re.M).group(1))
    folder = Path(tempfile.mkdtemp(prefix='fgrw-', dir='/tmp'))
    try:
        stub, size = folder / 'ink_stub.py', folder / 'size'
        stub.write_text(stub_text)
        # Typed through the pane's input (`send`): no native input needed.
        def send(text): d.op('renderProbe', value='send', text=text)
        send(f'clear; stty size > {size}\r')
        deadline = time.monotonic() + 5
        while not (size.exists() and size.read_text().strip()) and time.monotonic() < deadline: time.sleep(0.05)
        rows = int(size.read_text().split()[0])
        send(f'/usr/bin/python3 {stub} 30 120 40\r')
        d.expect(lambda w: 'ink stub: press Return' in json.dumps(w['panes']), 'the program waits for Return', timeout=10)
        d.op('renderProbe', value='start', text=str(max(4, min(60, rows - 6))))
        send('\r')
        deadline, probe = time.monotonic() + 30, {}
        while time.monotonic() < deadline and not probe.get('done'):
            time.sleep(0.25)
            probe = d.op('renderProbe', value='read')['probe']
        probe = d.op('renderProbe', value='stop')['probe']
        assert probe.get('done'), f'Expected the program to finish; {probe}'
        assert probe['frames'] >= 60, f'Expected at least 60 drawn frames of the program; {probe}'
        assert probe['torn'] == 0, f"Expected no frame drawn half done: {probe['torn']} of {probe['frames']}; e.g. {probe['examples']}"
        send('\r')  # the program waits for Return before it exits
    finally:
        shutil.rmtree(folder, ignore_errors=True)


@scenario('close-multiple-programs', 'interaction')
def close_multiple_programs(d):
    """A seen completion or an error cannot hide work in the same terminal."""
    first = d.window()['selectedTab']
    d.type("printf '\\033]7501;state=working:id=build:app=probe\\007"
           "\\033]7501;state=done:id=review:app=probe\\007"
           "\\033]7501;state=error:id=tests:app=probe\\007'; "
           "echo reports-$((7*9)); sleep 3600\n")
    d.expect(lambda w: 'reports-63' in w['panes'][0]['viewport'],
             'one terminal published all three reports')
    d.expect(lambda _: d.call({'op': 'state'})['quitProgramCount'] == 1,
             'quit lists the running program exactly once')
    d.op('toggle', value='closeConfirmation:show')
    d.expect(lambda w: w['closeConfirmationVisible'], 'the running build still needs confirmation')
    d.op('toggle', value='closeConfirmation:cancel')
    d.expect(lambda w: not w['closeConfirmationVisible'] and w['selectedTab'] == first
             and w['activeInput']['kind'] == 'terminal', 'cancel keeps the original terminal active')

    # With the sidebar hidden, neither the session name nor the tab can anchor the popover.
    d.op('animation', value='off')
    d.op('tabStyle', value='left')
    d.op('sidebar', value='hidden')
    current = d.expect(lambda w: w['tabStyle'] == 'left' and not w['sidebarVisible'],
                       'session and tab rows hidden')
    d.op('sessionHeaderAction', value=current['workspaceName'], action='Close Session')
    d.expect(lambda w: w['closeConfirmationVisible'], 'busy session confirms without a visible row')
    d.op('toggle', value='closeConfirmation:cancel')
    d.expect(lambda w: not w['closeConfirmationVisible'] and not w['sidebarVisible']
             and w['selectedTab'] == first and w['activeInput']['kind'] == 'terminal',
             'cancel preserves the hidden sidebar and terminal focus')
    assert d.call({'op': 'state'})['quitProgramCount'] == 1


@scenario('quit-programs-across-windows', 'interaction')
def quit_programs_across_windows(d):
    '''Quit accounts for local work in both windows even when a different terminal is active.'''
    first = d.window()['id']
    d.type("printf '\\033]7501;state=working:id=build:app=probe\\007'; sleep 3600\n")
    d.expect(lambda _: d.call({'op': 'state'})['quitProgramCount'] == 1, 'first busy terminal')
    # Cancel through the same presenter as the transient popover's plain button.
    d.op('toggle', value='closeConfirmation:show')
    d.expect(lambda w: w['closeConfirmationVisible'], 'busy program triggers a confirmation')
    d.op('toggle', value='closeConfirmation:cancel')
    d.expect(lambda w: not w['closeConfirmationVisible'] and w['id'] == first
             and w['activeInput']['kind'] == 'terminal', 'cancel restores the original terminal')
    assert d.call({'op': 'state'})['quitProgramCount'] == 1
    d.call({'op': 'newWindow'})
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        other = next((w for w in d.call({'op': 'state'})['windows'] if w['id'] != first and w['key']), None)
        if other:
            break
        time.sleep(0.1)
    else:
        raise AssertionError('Missing second workspace')
    d.call({'op': 'text', 'window': other['id'],
            'text': "printf '\\033]7501;state=blocked:kind=permission:id=review:app=probe\\007'; sleep 3600\n"})
    d.expect(lambda _: d.call({'op': 'state'})['quitProgramCount'] == 2, 'both workspaces need confirmation')


@scenario('new-window-isolated', 'interaction')
def new_window_isolated(d):
    """Opening a new window creates an independent empty workspace (Ghostty-style)."""
    first = d.window()
    before = {w['id'] for w in d.call({'op': 'state'})['windows']}
    d.call({'op': 'newWindow'})  # an app-level operation: it names no window

    def opened():
        added = [w for w in d.call({'op': 'state'})['windows'] if w['id'] not in before]
        return added[0] if added else None

    deadline = time.monotonic() + 4
    while time.monotonic() < deadline and not (opened() or {}).get('key'): time.sleep(0.1)
    second = opened()
    assert second is not None, 'Expected a new window'
    assert second['key'], 'Expected the new window to become the key window'
    assert second['workspaceName'] != first['workspaceName'], 'Expected the new window to get its own session name'
    assert second.get('sessionNames') == [second['workspaceName']], \
        f"Expected the new window to start with only its own fresh session; it has {second.get('sessionNames')}"
    # Keep the target's ordinary Settings window open during the jump.
    d.op('toggle', window=second['id'], value='settings:interface')
    d.expect(lambda _: (opened() or {}).get('settingsWindow', {}).get('key'),
             'the second workspace owns the active Settings window')
    settings_id = opened()['settingsWindow']['id']
    # Search from the original window. The other session stays in its own store.
    d.open_palette()
    d.set_query(second['workspaceName'])
    found = d.expect(lambda w: second['workspaceName'] in w['palette']['rows'],
                     'find the independent session from the original window')
    for _ in range(found['palette']['rows'].index(second['workspaceName'])):
        d.key('down')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'] and w['workspaceName'] == first['workspaceName'],
             'selecting another window keeps the source session')
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline and not (opened() or {}).get('key'):
        time.sleep(0.1)
    assert (opened() or {}).get('key'), 'The matching window must receive focus'
    def settings_in_background(_):
        target = opened() or {}
        settings = target.get('settingsWindow', {})
        return (target.get('key') and not target.get('settingsBlocksInput')
                and settings.get('id') == settings_id and not settings.get('key'))

    d.expect(settings_in_background, 'the same Settings window stays open without blocking input')
    d.op('toggle', window=second['id'], value='settings:close')
    d.expect(lambda _: not (opened() or {}).get('settingsWindow'), 'close peer Settings')
    # Close it again with Close Window (⇧⌘W): the first window is left as it was.
    d.call({'op': 'key', 'window': second['id'], 'keyCode': KEY['w'], 'text': 'w', 'modifiers': ['command', 'shift']})
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline and opened() is not None: time.sleep(0.1)
    assert opened() is None, 'Expected Close Window to close the new window'
    d.expect(lambda w: w['workspaceName'] == first['workspaceName'], 'the first window keeps its session')


@scenario('independent-window-preferences', 'interaction')
def independent_window_preferences(d):
    """Window-local sidebar visibility coexists with shared appearance and tab placement."""
    first = d.window()
    d.call({'op': 'newWindow'})

    def states():
        return {w['id']: w for w in d.call({'op': 'state', 'text': 'capture'})['windows']}

    def wait_for(predicate, description):
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            pair = states()
            if predicate(pair):
                return pair
            time.sleep(0.1)
        raise AssertionError(description)

    pair = wait_for(lambda p: len(p) == 2 and any(k != first['id'] and w['key'] for k, w in p.items()),
                    'Missing second workspace')
    a = first['id']
    b = next(k for k in pair if k != a)
    sessions = {k: w['workspaceName'] for k, w in pair.items()}
    typography = {k: v for k, v in pair[b]['typography'].items() if k != 'boldItalic'}
    d.call({'op': 'tabStyle', 'window': b, 'value': 'right'})
    d.call({'op': 'typography', 'window': b, 'typography': typography, 'fontSize': 16})
    d.call({'op': 'appearance', 'window': b, 'value': 'dark'})
    wait_for(lambda p: all(w['tabStyle'] == 'right' and w['fontSize'] == 16 and w['dark']
                           for w in p.values()), 'The inactive window missed appearance changes')
    d.call({'op': 'sidebar', 'window': a, 'value': 'hidden'})
    d.call({'op': 'appearance', 'window': a, 'value': 'light'})
    wait_for(lambda p: not p[a]['sidebarVisible'] and p[b]['sidebarVisible'] and not p[b]['dark'],
             'The sidebar visibility must stay local when settings propagate back')
    d.call({'op': 'tabStyle', 'window': a, 'value': 'above'})
    pair = wait_for(lambda p: all(w['tabStyle'] == 'above' and w['sidebarVisible'] for w in p.values()),
                    'Moving tabs above should reset folded sidebars in both windows')
    assert {k: w['workspaceName'] for k, w in pair.items()} == sessions


@scenario('tab-moved-to-own-window', 'interaction', server=True)
def tab_moved_to_own_window(d):
    """A tab pulled out of the strip opens a mirror window: the same session and tabs, live in both,
    each window with its own selected tab; closing it ends nothing. Move Tab to New Window (the
    palette) still moves the tab into a window and a session of its own, named after the one it left."""
    first = d.window()
    d.op('newTab')
    w = d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    tabs = [t['id'] for t in w['tabs']]
    strip = next(c for c in w['controls'] if c.get('kind') == 'NativeTabStripView' and not c.get('hidden'))
    rect = {t['id']: t['rect'] for t in strip['tabs']}[tabs[1]]
    sx, sy = rect['x'] + rect['width'] / 2, rect['y'] + rect['height'] / 2

    def windows(): return d.call({'op': 'state', 'text': 'capture'})['windows']
    def other(): return next((x for x in windows() if x['id'] != first['id']), None)
    def wait_for(predicate, description, timeout=6):
        deadline, last = time.monotonic() + timeout, None
        while time.monotonic() < deadline:
            last = other()
            try:
                if last is not None and predicate(last): return last
            except (KeyError, IndexError, TypeError): pass
            time.sleep(0.1)
        raise AssertionError(f'Expected {description}; the other window: {None if last is None else {k: last.get(k) for k in ("sessionNames", "selectedTab", "mirrorWindows")}}')

    # Pulled down out of the strip and released: the tear-off card lifts, a mirror opens.
    d.op('pointer', event='down', x=sx, y=sy)
    for step in range(1, 6):
        d.op('pointer', event='drag', x=sx + 20 * step, y=sy + 50 * step)
    def expanded(w):
        drag = w['tabDrag']
        return (drag['phase'] == 'dragging' and drag['detaching']
                and w['selectedTab'] == tabs[1]
                and drag.get('tearoffExpansion', 0) > .99
                and drag['tearoffPreviewScreenFrame']['height'] > rect['height'])

    first_card = d.expect(expanded, 'the tab lifts into the tear-off card')['tabDrag']
    # The driver accepts content coordinates. A centred grip two points
    # from the edge leaves nearly half the preview outside the document.
    d.op('pointer', event='drag', x=2, y=sy + 250)
    def over_edge(w):
        if not expanded(w): return False
        panel = w['tabDrag']['tearoffPreviewScreenFrame']
        left = w['screenFrame']['x']
        return (panel['x'] < left < panel['x'] + panel['width']
                and abs(panel['x'] + panel['width'] / 2 - left - 2) <= 3)
    edge = d.expect(over_edge, 'the lifted card straddles the left window edge')['tabDrag']
    assert edge['tearoffPreviewWindow'] == first_card['tearoffPreviewWindow'], 'the grip moved to a different panel'
    # Re-enter before the next native paint and reverse again. The final
    # location owns the same preview, with no stale frame at the edge.
    middle = w['content']['width'] / 2
    for x in (middle, 2, middle):
        d.op('pointer', event='drag', x=x, y=sy + 250)

    def back_inside(win):
        if not expanded(win): return False
        preview = win['tabDrag']['tearoffPreviewScreenFrame']
        return (win['tabDrag']['tearoffPreviewWindow'] == first_card['tearoffPreviewWindow']
                and abs(preview['x'] + preview['width'] / 2 - win['screenFrame']['x'] - middle) <= 3)

    d.expect(back_inside, 'the lifted card follows the last edge reversal')
    d.op('pointer', event='drag', x=sx, y=sy)
    d.expect(lambda w: w['tabDrag']['phase'] == 'dragging' and not w['tabDrag']['detaching']
             and abs(w['tabDrag'].get('tearoffExpansion', 1)) < .01,
             'the same drag shrinks back to the strip')
    d.op('pointer', event='drag', x=sx + 100, y=sy + 250)
    next_card = d.expect(expanded, 'the tab can expand again without a new press')['tabDrag']
    assert first_card['tearoffPreviewWindow'] == next_card['tearoffPreviewWindow'], 'reuse one panel for the entire drag'
    for axis in ('width', 'height'):
        before = first_card['tearoffPreviewScreenFrame'][axis]
        after = next_card['tearoffPreviewScreenFrame'][axis]
        assert abs(after - before) < max(3, before * .03), 'preview scale changed on reentry'
    # Cancelling an expanded card settles the same tab into its original slot.
    d.key('escape')
    d.op('pointer', event='up', x=sx + 100, y=sy + 250)
    # A returning tab suppresses hover cards until the spring has settled.
    assert not any(c.get('previewTab') for c in d.window()['controls']
                   if c.get('kind') == 'NativeTabStripView' and not c.get('hidden'))
    d.expect(lambda w: w['tabDrag']['phase'] == 'idle' and [t['id'] for t in w['tabs']] == tabs
             and w['selectedTab'] == tabs[1] and not w['mirrorWindows'],
             'Escape returned the lifted tab without creating another window')
    # Grip off-centre so a mirror anchored on the pointer fails this check.
    grip = min(30, rect['width'] / 4)
    d.op('pointer', event='down', x=sx - grip, y=sy)
    d.op('pointer', event='drag', x=sx + 100, y=sy + 250)
    lifted = d.expect(lambda w: expanded(w) and abs(w['tabDrag']['tearoffExpansion'] - 1) < .001,
                      'a fresh press can lift the settled tab again')
    card = lifted['tabDrag']['tearoffPreviewScreenFrame']
    d.op('pointer', event='up', x=sx + 100, y=sy + 250)

    reveal = []
    def placed(m):
        alpha = m['windowOpacity']
        if reveal and alpha + .001 < reveal[-1]:
            raise AssertionError(f'Window reveal reversed from {reveal[-1]} to {alpha}')
        reveal.append(alpha)
        frame = m['screenFrame']
        # Cocoa's y axis increases upwards, so maxY is the top edge.
        return (m['mirrorWindows'] == [first['id']] and alpha >= .999
                and abs(frame['x'] + frame['width']/2 - card['x'] - card['width']/2) <= 2
                and abs(frame['y'] + frame['height'] - card['y'] - card['height']) <= 2
                and all(abs(frame[k] - first['screenFrame'][k]) <= 2 for k in ('width', 'height')))

    mirror = wait_for(placed, 'a source-sized mirror aligned to the lifted card')
    if len(windows()) != 2: raise AssertionError(f'Expected two windows, found {len(windows())}')
    d.expect(lambda w: w['mirrorWindows'] == [mirror['id']], 'the first window names its mirror')
    d.expect(lambda w: [t['id'] for t in w['tabs']] == tabs and w['sessionNames'] == [first['workspaceName']],
             'nothing left the first window')
    if [t['id'] for t in mirror['tabs']] != tabs: raise AssertionError('Expected the mirror to list the same tabs')
    if mirror['sessionNames'] != [first['workspaceName']]: raise AssertionError(f"Expected the same session, got {mirror['sessionNames']}")
    if mirror['selectedTab'] != tabs[1]: raise AssertionError('Expected the mirror to show the pulled tab')
    d.expect(lambda w: w['tabDrag']['phase'] == 'idle', 'nothing is left of the drag')

    # Live in both: typed in the mirror, shown in the first window, which shows the same tab.
    d.expect(lambda w: w['selectedTab'] == tabs[1], 'the first window shows the pulled tab too')
    d.call({'op': 'text', 'window': mirror['id'], 'text': 'echo typed-in-mirror-$((6*7))\n'})
    d.expect(lambda w: 'typed-in-mirror-42' in json.dumps(w['panes']), 'what the mirror typed shows in the first window')
    # A reader stays on the same document row when the other window writes.
    def scroll(window):
        return next(p['scrollbar'] for p in window['panes'] if p['focused'])

    def at_bottom(window):
        state = scroll(window)
        return state['offset'] + state['visible'] == state['total']

    d.call({'op': 'text', 'window': first['id'], 'text': "printf 'build-%03d\\n' {1..170}\n"})
    wait_for(lambda m: scroll(m)['total'] >= 170 and at_bottom(m), 'mirror follows live output')
    d.call({'op': 'key', 'window': mirror['id'], 'keyCode': 116, 'text': '\uf72c', 'modifiers': ['shift']})
    before = scroll(wait_for(lambda m: not at_bottom(m), 'mirror is reading history'))
    d.call({'op': 'text', 'window': first['id'], 'text': "printf 'build-%03d\\n' {171..214}\n"})
    after = scroll(wait_for(lambda m: scroll(m)['total'] >= before['total'] + 44, 'new rows in both windows'))
    assert after['offset'] == before['offset'], 'appending output moved the mirror reader'
    d.expect(at_bottom, 'the original window still follows the live prompt')
    d.call({'op': 'text', 'window': mirror['id'], 'text': 'echo resume-$((7*13))\n'})
    wait_for(lambda m: at_bottom(m) and 'resume-91' in json.dumps(m['panes']), 'input returns to live output')

    # A taller peer can keep its input prompt below the first window's viewport.
    def terminal(w):
        return next(p for p in w['panes'] if p['focused'])

    def fits(w):
        pane = terminal(w)
        return (pane['gridOwner'] == 'desktop' and pane['grid'][1] == pane['viewRows']
                and pane['firstShownRow'] == 0)

    content = first['content']
    try:
        d.op('resize', width=content['width'], height=460)
        d.expect(fits, 'the short window requests its own terminal size')
        wait_for(lambda m: terminal(m)['gridOwner'] == 'server'
                 and terminal(m)['grid'][1] < terminal(m)['viewRows'], 'the taller mirror follows that size')
        d.call({'op': 'claimSizes', 'window': mirror['id']})
        wait_for(fits, 'the mirror claims its full height')
        d.expect(lambda w: terminal(w)['gridOwner'] == 'server' and terminal(w)['firstShownRow'] > 0
                 and terminal(w)['firstShownRow'] + terminal(w)['viewRows'] == terminal(w)['grid'][1],
                 'the shorter window shows the last row of the shared terminal')
        # Prepare the command in one window, then submit with the first
        # Return in the other. Query the PTY itself before any more input.
        def reports_rows(w, label):
            rows = terminal(w)['viewRows']
            return fits(w) and f'{label}-grid-{rows}' in json.dumps(terminal(w))

        d.call({'op': 'text', 'window': mirror['id'], 'text': "stty size | awk '{print \"short-grid-\" $1}'"})
        d.expect(lambda w: 'short-grid-' in json.dumps(terminal(w)), 'the mirror prepared the command')
        d.op('key', keyCode=36, text='\r')
        d.expect(lambda w: reports_rows(w, 'short'), 'the first Return uses the shorter grid')
        d.op('text', text="stty size | awk '{print \"tall-grid-\" $1}'")
        wait_for(lambda m: 'tall-grid-' in json.dumps(terminal(m)), 'the short window prepared the command')
        d.call({'op': 'key', 'window': mirror['id'], 'keyCode': 36, 'text': '\r'})
        wait_for(lambda m: reports_rows(m, 'tall'), 'the first Return in the mirror uses its taller grid')

        # Report coordinates from the same mouse sequence the Windows
        # fixture checks. The first click reclaims the shorter PTY.
        import shlex
        mouse_probe = r"""import os, select, termios, tty
saved = termios.tcgetattr(0)
data = b''
try:
    tty.setraw(0)
    os.write(1, b'\x1b[?1002h\x1b[?1006h\r\npointer-' + b'ready')
    while not data.endswith(b'm') and select.select([0], [], [], 10)[0]:
        data += os.read(0, 128)
finally:
    os.write(1, b'\x1b[?1002l\x1b[?1006l')
    termios.tcsetattr(0, termios.TCSANOW, saved)
print('\r\npointer-' + data.hex() + '-end', flush=True)"""
        d.call({'op': 'renderProbe', 'window': mirror['id'], 'value': 'send',
                'text': '/usr/bin/python3 -c ' + shlex.quote(mouse_probe) + '\r'})
        ready = d.expect(lambda w: terminal(w)['firstShownRow'] > 0
                         and 'pointer-ready' in json.dumps(terminal(w)), 'the taller mirror enabled mouse reporting', timeout=10)
        pane = terminal(ready)
        origin, cell, frame = pane['firstCell'], pane['cellSize'], pane['actual']
        x = frame['x'] + origin['x']
        y = frame['y'] + origin['y'] + pane['firstShownRow'] * cell['height']
        rows = pane['viewRows']
        for event, col, row in [('down', 5, rows), ('drag', 7, 2), ('up', 7, 2)]:
            d.op('pointer', event=event, x=x + (col - .5) * cell['width'], y=y + (row - .5) * cell['height'])
        reports = f'\x1b[<0;5;{rows}M\x1b[<32;7;2M\x1b[<0;7;2m'.encode()
        d.expect(lambda w: fits(w) and f'pointer-{reports.hex()}-end' in json.dumps(terminal(w)),
                 'press, drag and release report visible cells in the reclaimed terminal')
    finally:
        d.op('resize', width=content['width'], height=content['height'])
    d.call({'op': 'text', 'window': mirror['id'], 'text': 'clear\n'})

    # Each window selects on its own; a tab made in the mirror shows in the first window.
    d.call({'op': 'selectTab', 'window': mirror['id'], 'tab': tabs[0]})
    wait_for(lambda m: m['selectedTab'] == tabs[0], 'the mirror shows the first tab')
    d.expect(lambda w: w['selectedTab'] == tabs[1], 'the first window keeps the pulled tab')
    # With different selections the next input must reach only the mirror's tab.
    d.call({'op': 'text', 'window': mirror['id'], 'text': 'echo peer-input-$((8*9))\n'})
    def focused_text(window):
        return json.dumps(next(p for p in window['panes'] if p['focused']))
    wait_for(lambda m: 'peer-input-72' in focused_text(m), 'the mirror receives input after switching tabs')
    d.expect(lambda w: w['selectedTab'] == tabs[1] and 'peer-input-72' not in focused_text(w),
             'the other window retains its tab and receives no duplicate input')
    d.call({'op': 'newTab', 'window': mirror['id']})
    w = d.expect(lambda w: len(w['tabs']) == 3, 'a tab made in the mirror shows in the first window')
    tabs = [t['id'] for t in w['tabs']]
    wait_for(lambda m: [t['id'] for t in m['tabs']] == tabs, 'both list the same three tabs')
    d.call({'op': 'selectTab', 'window': mirror['id'], 'tab': tabs[0]})
    wait_for(lambda m: m['selectedTab'] == tabs[0], 'the mirror shows the first tab again')
    d.window_id, source_id = mirror['id'], d.window_id
    try: d.shot('tab-mirror-window')
    finally: d.window_id = source_id
    # The first window made key again (a click on its terminal), for its own capture.
    d.op('pointer', event='click', x=640, y=500)
    d.expect(lambda w: w['key'], 'the first window is key')
    d.shot('tab-mirror-source')

    # A terminal in the mirror is outside its tab strip. Keep the card
    # expanded there and leave both windows unchanged on cancellation.
    source = d.window()
    strip = next(c for c in source['controls'] if c.get('kind') == 'NativeTabStripView' and not c.get('hidden'))
    rect = next(t['rect'] for t in strip['tabs'] if t['id'] == source['selectedTab'])
    origin, peer = source['screenFrame'], other()['screenFrame']
    x = peer['x'] + peer['width'] * .5 - origin['x']
    y = origin['y'] + origin['height'] - peer['y'] - peer['height'] * .35
    d.op('pointer', event='down', x=rect['x'] + rect['width'] / 2, y=rect['y'] + rect['height'] / 2)
    d.op('pointer', event='drag', x=x, y=y)
    d.expect(expanded, 'a terminal under the pointer does not claim a tab insertion')
    wait_for(lambda m: not m['tabDrop'], 'the mirror shows no insertion position over its terminal')
    d.key('escape')
    d.op('pointer', event='up', x=x, y=y)
    d.expect(lambda w: w['tabDrag']['phase'] == 'idle' and w['selectedTab'] == source['selectedTab']
             and [t['id'] for t in w['tabs']] == tabs and w['mirrorWindows'] == [mirror['id']],
             'cancelling over the mirror keeps the original tabs and windows')
    wait_for(lambda m: m['selectedTab'] == tabs[0], 'cancellation leaves mirror focus alone')

    # Closing the mirror (Close Window, ⇧⌘W) ends nothing.
    d.call({'op': 'key', 'window': mirror['id'], 'keyCode': KEY['w'], 'text': 'w', 'modifiers': ['command', 'shift']})
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline and other() is not None: time.sleep(0.1)
    if other() is not None: raise AssertionError('Expected Close Window to close the mirror')
    d.expect(lambda w: [t['id'] for t in w['tabs']] == tabs and w['mirrorWindows'] == [], 'the first window keeps every tab')

    # Move Tab to New Window still moves the tab.
    d.open_palette()
    d.set_query('Move Tab to New Window')
    d.expect(lambda w: w['palette']['rows'][:1] == ['Move Tab to New Window'], 'move command available')
    d.shot('window-move-palette')
    d.key('return')
    d.expect(lambda w: len(w['tabs']) == 2, 'the tab left its window and no placeholder stays')
    d.expect(lambda w: w.get('sessionNames') == [first['workspaceName']], 'the window it left keeps its own session only')
    command_opacity = []

    def command_window(m):
        alpha = m['windowOpacity']
        if command_opacity and alpha + .001 < command_opacity[-1]:
            raise AssertionError(f'Move Tab to New Window opacity reversed from {command_opacity[-1]} to {alpha}')
        command_opacity.append(alpha)
        return len(m['tabs']) == 1 and alpha >= .999

    moved = wait_for(command_window, 'the moved tab alone in a fully revealed window')
    if moved['mirrorWindows']: raise AssertionError('Expected the moved tab\'s window not to mirror the first')
    if moved.get('sessionNames') != [first['workspaceName']]:
        raise AssertionError(f"Expected a session of its own named after the one it left, got {moved.get('sessionNames')}")
    d.shot('window-move-source')
    d.window_id, source_id = moved['id'], d.window_id
    try:
        d.shot('window-move-destination')
        d.call({'op': 'text', 'window': moved['id'], 'text': 'echo moved-$((9*7))\n'})
        d.expect(lambda w: 'moved-63' in json.dumps(w['panes']), 'moved terminal accepts input')
        d.shot('window-move-input')
        d.op('newTab')
        d.expect(lambda w: len(w['tabs']) == 2, 'the new tab belongs to the second window')
        d.shot('window-move-new-tab')
    finally:
        d.window_id = source_id
    d.expect(lambda w: len(w['tabs']) == 2, 'the source keeps its two tabs')
    d.call({'op': 'key', 'window': moved['id'], 'keyCode': KEY['w'], 'text': 'w', 'modifiers': ['command', 'shift']})
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline and other() is not None:
        time.sleep(0.1)
    assert other() is None, 'closing the destination left an extra window'
    d.call({'op': 'text', 'window': source_id, 'text': 'echo original-$((8*8))\n'})
    d.expect(lambda w: 'original-64' in json.dumps(w['panes']), 'source terminal survived destination close')
    d.shot('window-move-closed')


@scenario('tab-between-independent-windows', 'interaction', server=True)
def tab_between_independent_windows(d):
    """A drop into a separate window moves the live tab once. Escape leaves both lists alone."""
    d.op('animation', value='off')
    d.op('tabStyle', value='right')
    d.op('sidebar', value='shown')
    d.op('newTab')
    d.op('newTab')
    source = d.expect(lambda w: len(w['tabs']) == 3, 'three tabs before separating one')
    first, moving, last = [t['id'] for t in source['tabs']]
    d.palette('Move Tab to New Window')
    d.expect(lambda w: len(w['tabs']) == 2, 'independent window created')

    def other():
        return next((w for w in d.call({'op': 'state', 'text': 'capture'})['windows']
                     if w['id'] != source['id']), None)

    def row(w, tab):
        strip = next(c for c in w['controls'] if c.get('kind') == 'NativeTabStripView'
                     and c.get('vertical') and not c.get('hidden'))
        return next(t['rect'] for t in strip['tabs'] if t['id'] == tab)

    d.expect(lambda w: (target := other()) and target['selectedTab'] == last and not target['mirrorWindows'],
             'separate session in the receiving window')
    destination = other()['id']
    d.op('resize', window=destination, width=1440, height=700)
    d.op('resize', width=760, height=540)
    d.op('selectTab', tab=moving)
    d.type('echo live-$((53+18))\n')
    start = d.expect(lambda w: 'live-71' in json.dumps(w['panes']), 'source terminal ready')
    receiver = other()
    target = row(receiver, last)
    origin, frame = start['screenFrame'], receiver['screenFrame']
    x = frame['x'] + target['x'] + target['width'] - 44 - origin['x']
    y = origin['y'] + origin['height'] - frame['y'] - frame['height'] + target['y'] + target['height'] * .7
    for cancel in (True, False):
        r = row(d.window(), moving)
        sx, sy = r['x'] + r['width'] / 2, r['y'] + r['height'] / 2
        d.op('pointer', event='down', x=sx, y=sy)
        d.expect(lambda w: w['tabDrag']['phase'] == 'pressed', 'source captured the title')
        d.op('pointer', event='drag', x=x, y=y)
        d.expect(lambda w: w['tabDrag']['phase'] == 'dragging' and not w['tabDrag']['detaching']
                 and other()['tabDrop'].get('index') == 1, 'second window shows the insertion slot')
        if cancel:
            d.key('escape')
            d.op('pointer', event='up', x=sx, y=sy)
            d.expect(lambda w: [t['id'] for t in w['tabs']] == [first, moving]
                     and not other()['tabDrop'] and len(other()['tabs']) == 1, 'neither window changed')
        else:
            d.op('pointer', event='up', x=x, y=y)
    d.expect(lambda w: [t['id'] for t in w['tabs']] == [first] and w['selectedTab'] == first,
             'the source keeps its remaining tab')
    d.expect(lambda w: [t['id'] for t in other()['tabs']] == [last, moving]
             and other()['selectedTab'] == moving and 'live-71' in json.dumps(other()['panes']),
             'the same terminal appears after the destination tab')

    # An independently presented session inherits the original name. It
    # must be reachable by identity even though both windows say the same.
    d.window_id = destination
    try:
        d.palette('Move Tab to…')
        d.expect(lambda w: w['palette']['rows'] == [source['workspaceName'], 'New Session', 'New Window'],
                 'independent namesake is listed before the new destinations')
        d.key('return')
        d.expect(lambda w: not w['palette']['visible'] and [t['id'] for t in w['tabs']] == [last],
                 'returning the tab leaves its neighbour in place')
    finally:
        d.window_id = source['id']
    d.expect(lambda w: [t['id'] for t in w['tabs']] == [first, moving] and w['selectedTab'] == moving
             and 'live-71' in json.dumps(w['panes']), 'palette follows the same terminal back')
    d.op('key', window=destination, keyCode=KEY['w'], text='w', modifiers=['command', 'shift'])


@scenario('tab-dragged-to-session', 'interaction')
def tab_dragged_to_session(d):
    """A tab dragged onto another session of the sidebar shows its slot and moves in on release; under the list it starts a new session."""
    d.op('tabStyle', value='left')
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs in the first session')
    first = d.window()['workspaceName']
    d.palette('New Session')
    d.expect(lambda w: len(w.get('sessionNames', [])) == 2 and w['workspaceName'] != first, 'a second session is shown')
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs in the second session')

    def rows(w):
        strip = next(c for c in w['controls'] if c.get('kind') == 'NativeTabStripView' and c.get('vertical') and not c.get('hidden'))
        return {t['id']: t['rect'] for t in strip['tabs']}
    w = d.expect(lambda w: len(rows(w)) == 4, 'the sidebar lists four rows')
    frames, own = rows(w), [t['id'] for t in w['tabs']]
    others = sorted((r for i, r in frames.items() if i not in own), key=lambda r: r['y'])
    source = frames[own[1]]
    sx, sy = source['x'] + source['width'] / 2, source['y'] + source['height'] / 2
    ty = (others[0]['y'] + others[0]['height'] / 2 + others[1]['y'] + others[1]['height'] / 2) / 2
    bottom = max(r['y'] + r['height'] for r in frames.values())

    d.op('pointer', event='down', x=sx, y=sy)
    d.expect(lambda w: w['tabDrag']['phase'] == 'pressed', 'the tab is pressed')
    for step in range(1, 5):
        d.op('pointer', event='drag', x=sx, y=sy + (ty - sy) * step / 4)
    d.expect(lambda w: w['tabDrag']['phase'] == 'dragging' and not w['tabDrag']['detaching'], 'over a session the tab stays a capsule')
    d.expect(lambda w: w['tabDrop'] == {'session': first, 'index': 1, 'newSession': False}, 'the slot between the first session\'s rows')
    d.op('pointer', event='drag', x=sx, y=bottom + 60)
    d.expect(lambda w: w['tabDrop'].get('newSession') is True, 'under the list: a new session')
    d.op('pointer', event='drag', x=sx, y=ty)
    d.expect(lambda w: w['tabDrop'].get('session') == first, 'back over the first session')
    d.op('pointer', event='up', x=sx, y=ty)
    d.expect(lambda w: w['workspaceName'] == first and len(w['tabs']) == 3, 'the tab moved in and the window follows it')
    d.expect(lambda w: w['tabDrop'] == {} and w['tabDrag']['phase'] == 'idle', 'nothing is left of the drag')
    moved = d.window()
    assert moved['tabs'][1]['id'] == own[1] and moved['selectedTab'] == own[1], 'the exact slot retains focus'
    # Hovering another session must not commit a move before release.
    w = d.expect(lambda w: len(rows(w)) == 4, 'all four terminals survive the transfer')
    frame = rows(w)[own[1]]
    other = rows(w)[own[0]]
    x, y = frame['x'] + 48, frame['y'] + frame['height'] / 2
    dest = other['y'] + other['height'] / 2
    d.op('pointer', event='down', x=x, y=y)
    d.op('pointer', event='drag', x=x, y=dest)
    d.expect(lambda w: w['tabDrop'].get('session') == w['sessionNames'][1], 'possible return to second session')
    d.key('escape')
    d.op('pointer', event='up', x=x, y=dest)
    d.expect(lambda w: w['tabDrop'] == {} and w['tabDrag']['phase'] == 'idle'
             and w['workspaceName'] == first and w['tabs'][1]['id'] == own[1], 'Escape retains the source order')



@scenario('palette-move-tab', 'palette')
def palette_move_tab(d):
    """Move Tab to… lists the other sessions, New Session and New Window, and moves the tab."""
    d.op('newTab')
    first = d.window()['workspaceName']
    d.palette('New Session')
    d.expect(lambda w: len(w.get('sessionNames', [])) == 2 and w['workspaceName'] != first, 'a second session is shown')
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs in the second session')
    d.palette('Move Tab to…')
    d.expect(lambda w: w['palette']['subpage'] == 'Move Tab to' and w['palette']['rows'] == [first, 'New Session', 'New Window'], 'destinations')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'] and w['workspaceName'] == first and len(w['tabs']) == 3, 'moved into the first session')


# Command palette

@scenario('palette-material', 'interaction')
def palette_material(d):
    """Changing terminal colours behind a live material keeps palette navigation intact."""
    # Split the completion marker so command echo cannot satisfy the check.
    d.type("sleep 1; printf '\\033[48;2;235;35;55m\\033[2J\\033[H'; "
           "sleep 0.4; printf '\\033[48;2;20;65;225m\\033[2J\\033[H\\033[0m%s%s\\n' material- ready\n")
    d.open_palette()
    d.key('down')
    d.expect(lambda w: 'material-ready' in w['panes'][0]['viewport'], 'live colour update')
    d.expect(lambda w: w['palette']['visible'] and w['palette']['selection'] == 1,
             'output preserves the active command')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == 0, 'palette still owns keyboard navigation')
    d.close_palette()


@scenario('palette-root', 'palette')
def palette_root(d):
    """⇧⌘P opens the command list with the first command selected."""
    d.open_palette()
    d.expect(lambda w: w['palette']['visible'] and w['palette']['selection'] == 0, 'palette open, first selected')
    d.expect(lambda w: w['palette']['rows'][:3] == ['Change Session…', 'Rename Session', 'Rename Tab'], 'root order')
    # The File menu uses an Option alternate for the host session. Both
    # actions and New Local Session remain independently reachable here.
    d.expect(lambda w: w['palette']['rows'][3:14] == [
        'New Session', 'New Session on Host…', 'New Local Session', 'Add Remote Host…',
        'Edit Remote Host…', 'Manage Remote Hosts…', 'New Tab', 'Go to Directory…',
        'New Window', 'Move Tab to…', 'Close Tab'], 'single-tab commands and order')
    d.expect(lambda w: 'Fugue Server Settings…' not in w['palette']['rows'],
             'the standalone server settings command belongs to the Window menu')
    d.shot('palette-root')
    # A drag to another command must not activate either on release.
    d.op('pointer', event='down', x=560, y=150)
    d.op('pointer', event='drag', x=560, y=180)
    d.op('pointer', event='up', x=560, y=180)
    d.wait(0.18)
    d.expect(lambda w: w['palette']['visible'] and w['palette']['selection'] == 0
             and w['palette']['rows'][:2] == ['Change Session…', 'Rename Session'],
             'dragging off a command cancels its press')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == len(w['palette']['rows']) - 1, 'wrap to the last result')
    d.wait(0.18)
    d.expect(lambda w: w['palette']['selection'] == len(w['palette']['rows']) - 1,
             'last result stays selected after the palette settles')
    d.shot('fade-root-open')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 0, 'wrap to the first result')
    # A filter can collapse the lazy stack to an empty result. The
    # stationary pointer must not select a new command as the list regrows.
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] > 40, 'long list scrolled to its end')
    d.set_query('zzqx')
    d.expect(lambda w: not w['palette']['rows'], 'empty result replaces the long list')
    d.key('escape')
    d.expect(lambda w: w['palette']['visible'] and len(w['palette']['rows']) > 40
             and w['palette']['selection'] == 0, 'clearing the filter restores the first row')
    d.wait(0.18)
    d.expect(lambda w: w['palette']['selection'] == 0, 'selection survives the new layout')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 1, 'down moves the selection')
    d.key('escape')
    d.expect(lambda w: not w['palette']['visible'], 'escape closes')


@scenario('palette-destinations', 'palette')
def palette_destinations(d):
    """Search by session or tab name and open the intended duplicate tab."""
    d.palette('Rename Session')
    d.set_query('Quasar Lab')
    d.key('return')
    d.expect(lambda w: w['workspaceName'] == 'Quasar Lab', 'renamed current session')
    d.op('newTab')
    tabs = [t['id'] for t in d.window()['tabs']]
    for tab in tabs:
        d.op('selectTab', tab=tab)
        d.palette('Rename Tab')
        d.set_query('Quasar Log')
        d.key('return')
        d.expect(lambda w: not w['palette']['visible'] and w['selectedTab'] == tab
                 and w['windowTitle'] == 'Quasar Log - Quasar Lab',
                 'renaming the selected tab updates the native window title')
    d.open_palette()
    d.type('QUASAR')
    d.expect(lambda w: w['palette']['rows'] == ['Quasar Lab', 'Quasar Log', 'Quasar Log'],
             'sessions precede tabs and duplicate titles remain separate')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == 2, 'wrap past headings')
    d.key('up')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'] and w['selectedTab'] == tabs[0], 'first duplicate opened')


@scenario('palette-host-picker', 'palette')
def palette_host_picker(d):
    """Navigate the host picker without contacting or saving a host."""
    d.palette('New Session on Host')
    d.expect(lambda w: w['palette']['subpage'] == 'New Session on Host'
             and w['palette']['rows'][0] == 'This Mac', 'local host is first')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == len(w['palette']['rows']) - 1
             and w['palette']['rows'][-1] == 'Add Remote Host…', 'Up wraps to the New section')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 0, 'Down wraps to the local host')
    d.set_query('add')
    d.expect(lambda w: w['palette']['rows'] == ['Add Remote Host…'], 'nested Add Host')
    d.op('key', keyCode=123, text='\uf702')  # Left
    d.op('key', keyCode=51, text='\x7f')     # Backspace
    d.expect(lambda w: w['palette']['query'] == 'ad', 'edit within the host filter')
    d.set_query('add')
    d.key('return')
    d.expect(lambda w: w['palette']['subpage'] == 'Add Remote Host'
             and not w['palette']['query'], 'clear the nested query')
    d.shot('palette-host-add')
    d.set_query('studio.example.org')
    d.expect(lambda w: w['palette']['query'] == 'studio.example.org' and not w['palette']['rows'],
             'an unfinished host is not an SSH login')
    d.set_query('studio.example.org:17777')
    d.expect(lambda w: w['palette']['rows'] == ['Add Remote Host “studio.example.org:17777”'],
             'bare host and port are offered without starting a connection')
    d.key('escape')
    d.expect(lambda w: not w['palette']['query'] and w['palette']['subpage'] == 'Add Remote Host',
             'clearing a bare host stays in the address field')
    d.type('https://studio.example.org')
    d.expect(lambda w: w['palette']['rows'] == ['Add Remote Host “https://studio.example.org”'],
             'show the destination before connecting')
    d.shot('palette-host-link')
    import socket
    before = d.window()
    with socket.socket() as reserved:
        reserved.bind(('127.0.0.1', 0))
        address = f'http://127.0.0.1:{reserved.getsockname()[1]}'
        d.set_query(address)
        d.expect(lambda w: w['palette']['rows'] == [f'Add Remote Host “{address}”'],
                 'loopback address ready for the failed connection')
        d.key('return')
        d.expect(lambda w: w['palette'].get('hostSaveFailed') and w['palette']['query'] == address
                 and w['selectedTab'] == before['selectedTab'] and w['remoteHosts'] == before['remoteHosts']
                 and w['sessionNames'] == before['sessionNames'],
                 'failed add leaves the address editable without creating a host or session', timeout=15)
    d.key('escape')
    d.expect(lambda w: not w['palette']['query'] and w['palette']['subpage'] == 'Add Remote Host',
             'first escape clears the query')
    d.key('escape')
    d.expect(lambda w: w['palette']['visible'] and w['palette']['query'] == 'New Session on Host',
             'second escape restores the command search')


@scenario('palette-search-ranking', 'palette')
def palette_search(d):
    """The reference app ranking and highlighting: "Change T", "split pane", "Tab", no results."""
    d.open_palette()
    d.type('Change T')
    d.expect(lambda w: w['palette']['rows'][:3] == ['Change Theme', 'Change Dark Theme', 'Change Light Theme'], 'Change T order')
    d.expect(lambda w: w['palette']['rows'][3:11] == [
        'Change Terminal Font', 'Change Tab Icon Count', 'Change Tab Icon Color',
        'Change Shell Icon Theme', 'Change Terminal Font Size', 'Change Terminal Font Style',
        'Change Links That Open Apps', 'Change Terminal Padding Color'], 'terminal choices in rank order')
    d.shot('palette-search-change-t')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 1 and w['palette']['query'] == 'Change T',
             'moving past the first grouped result keeps the filter')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == 0 and w['palette']['rows'][0] == 'Change Theme',
             'the section header is outside the keyboard selection')
    for query, title in [('rename workspace', 'Rename Session'), ('choose machine', 'New Session on Host…'),
                         ('新建 machine', 'New Session on Host…')]:
        d.set_query(query)
        d.expect(lambda w: w['palette']['rows'][:1] == [title], f'first match for {query}')
    d.set_query('split pane')
    d.op('split', axis='columns')  # Split Pane commands are listed with any pane; keep the layout stable
    d.set_query('split pane')
    d.expect(lambda w: w['palette']['rows'][:2] == ['Split Pane Up', 'Split Pane Left'], 'split pane order')
    d.shot('pane-action-split-search')
    d.set_query('move pane')
    d.expect(lambda w: all(title in w['palette']['rows'] for title in ('Move Pane Left', 'Move Pane Right'))
             and not any(title in w['palette']['rows'] for title in ('Move Pane Up', 'Move Pane Down')),
             'only horizontal pane moves in a two-column layout')
    d.shot('pane-action-move-search')
    d.set_query('zzqx')
    d.expect(lambda w: w['palette']['rows'] == [], 'no results')
    d.shot('palette-no-results')
    for key in ('down', 'up', 'return'):
        d.key(key)
    d.expect(lambda w: w['palette']['query'] == 'zzqx' and not w['palette']['rows'],
             'empty results do not submit a previous selection')
    d.key('escape')
    d.expect(lambda w: w['palette']['query'] == '' and w['palette']['selection'] == 0
             and bool(w['palette']['rows']), 'first escape clears and selects the first command')
    d.shot('palette-empty-cleared')
    d.key('up')
    d.type('Change T')
    d.expect(lambda w: w['palette']['selection'] == 0 and w['palette']['rows'][0] == 'Change Theme',
             'a pending jump to the last row does not scroll a new query')
    d.shot('palette-filter-after-wrap')


@scenario('palette-tab-icon-limits', 'palette')
def palette_tab_icon_limits(d):
    """The tab strip offers six icon counts and the sidebar offers four."""
    d.op('tabStyle', value='above')
    d.palette('Change Tab Icon Count')
    d.expect(lambda w: w['palette']['rows'] == list('012345'), 'icons in horizontal tabs')
    d.shot('palette-option-count')
    d.close_palette()
    d.op('tabStyle', value='left')
    d.palette('Change Tab Icon Count')
    d.expect(lambda w: w['palette']['rows'] == list('0123'), 'icons in the sidebar')
    d.close_palette()
    d.palette('Change Tab Icon Color')
    d.type('active tabs')
    d.expect(lambda w: len(w['palette']['rows']) == 1, 'filter icon policies')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'], 'choose filtered policy')


@scenario('palette-app-icon-choices', 'palette')
def palette_app_icon_choices(d):
    '''Reopening an icon or visibility choice starts at the current option.'''
    for command, name in [('Change App Icon', 'palette-app-icon'),
                          ('Change App Icon Visibility', 'palette-icon-visibility')]:
        d.palette(command)
        d.expect(lambda w: w['palette']['selection'] == 0 and len(w['palette']['rows']) == 3,
                 'default position')
        if name == 'palette-app-icon':
            assert d.window()['palette']['rows'] == ['Default', 'Bright', 'Twilight']
        d.shot(name)
        d.key('down')
        d.key('return')
        d.expect(lambda w: not w['palette']['visible'], 'choice applied')
        d.palette(command)
        d.expect(lambda w: w['palette']['selection'] == 1, 'saved item selected')
        d.shot(name + '-saved')
        d.key('up')
        d.key('return')
        d.expect(lambda w: not w['palette']['visible'], 'restored the original setting')


@scenario('terminal-notifications', 'interaction')
def terminal_notifications(d):
    """OSC alerts and the palette share a setting. Disabled output still reaches the shell."""
    before = d.window()['notificationRequestCount']
    d.type("printf '\\033]777;notify;Build;Compile complete\\007'\n")
    d.expect(lambda w: w['notificationRequestCount'] == before + 1
             and w['lastTerminalNotification']['title'] == 'Build'
             and w['lastTerminalNotification']['body'] == 'Compile complete', 'received one OSC 777')
    d.palette('Disable Terminal Notifications')
    d.expect(lambda w: not w['notifications']['terminalNotifications'], 'disabled terminal notifications')
    d.type("printf '\\033]9;Muted\\007'; echo notice-$((8*9))\n")
    d.expect(lambda w: 'notice-72' in json.dumps(w['panes']), 'shell still received input')
    assert d.window()['notificationRequestCount'] == before + 1
    d.palette('Enable Terminal Notifications')
    d.expect(lambda w: w['notifications']['terminalNotifications'], 'enabled terminal notifications')
    d.type("printf '\\033]9;Resumed\\007'\n")
    d.expect(lambda w: w['notificationRequestCount'] == before + 2
             and w['lastTerminalNotification']['body'] == 'Resumed', 'received only new OSC 9')


@scenario('palette-style-catalog', 'palette')
def palette_style_catalog(d):
    """Opening each style page highlights the saved choice, including the last row."""
    for title, slug, labels, initial, step in [
        ('Change Interface Style', 'interface', ['Classic', 'Glass'], 0, 1),
        ('Change Cursor Style', 'cursor', ['Block', 'Bar', 'Underline'], 0, 1),
        ('Change Inactive Pane Fade', 'fade', ['Off', 'Surface', 'Content', 'Surface & Content'], 3, -1),
        ('Change Automatic Updates', 'updates', ['Notify', 'Download', 'Install when Idle'], 1, -1),
    ]:
        for index, direction, suffix in [(initial, step, ''), (initial + step, -step, '-saved')]:
            d.palette(title)
            d.expect(lambda w: w['palette']['rows'] == labels and w['palette']['selection'] == index,
                     f'{title} selected row {index}')
            d.shot(f'palette-catalog-{slug}{suffix}')
            d.key('down' if direction == 1 else 'up')
            d.key('return')
            d.expect(lambda w: not w['palette']['visible'], 'saved style and closed the palette')
    for action, suffix in [('Enable Force Cursor Style', ''), ('Disable Force Cursor Style', '-saved')]:
        d.open_palette()
        d.set_query(action)
        d.expect(lambda w: w['palette']['rows'][:1] == [action], 'force cursor action reflects saved state')
        d.shot('palette-catalog-force' + suffix)
        d.key('return')
        d.expect(lambda w: not w['palette']['visible'], 'changed force cursor and closed the palette')


@scenario('palette-terminal-spacing', 'palette')
def palette_terminal_spacing(d):
    """Invalid and valid typed adjustments to the terminal grid."""
    d.palette('Change Line Height')
    d.shot('palette-option-line')
    d.type('101%')
    d.expect(lambda w: w['palette']['rows'] == [], 'out-of-range line height')
    d.shot('palette-option-invalid')
    d.set_query('25%')
    d.expect(lambda w: w['palette']['rows'] == ['Set Line Height to 25%'], 'valid line height')
    d.shot('palette-option-typed')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'], 'line height applied')
    d.palette('Change Character Spacing')
    d.type('2 px')
    d.expect(lambda w: w['palette']['rows'] == ['Set Character Spacing to 2 px'], 'valid cell width adjustment')
    d.shot('palette-option-spacing')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'], 'character spacing applied')
    d.palette('Change Vertical Padding')
    d.set_query('48.5 pt')
    d.expect(lambda w: w['palette']['rows'] == [], 'padding above the maximum has no action')
    d.set_query('12.5 pt')
    d.expect(lambda w: w['palette']['rows'] == ['Set Vertical Padding to 12.5 pt'], 'fractional padding row')
    d.key('return')
    d.expect(lambda w: w['terminalPadding']['vertical'] == 12.5, 'fractional point padding applied')


@scenario('palette-theme-page', 'palette')
def palette_theme(d):
    """Change Theme page: chip, Merino first, current checked."""
    d.palette('Change Theme')
    d.expect(lambda w: w['palette']['subpage'] == 'Theme' and w['palette']['rows'][0] == 'Merino Light', 'theme page')
    d.shot('palette-theme-page')
    d.set_query('postcard')
    d.expect(lambda w: 'Lavender Postcard' in w['palette']['rows']
             and all('postcard' in row.lower() for row in w['palette']['rows']), 'filter light themes')
    d.set_query('no-such-theme-xyz')
    d.expect(lambda w: not w['palette']['rows'], 'no matching themes')
    d.key('escape')
    d.expect(lambda w: not w['palette']['query'] and w['palette']['rows'][0] == 'Merino Light',
             'Esc clears the query and keeps the theme picker open')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == len(w['palette']['rows']) - 1,
             'Up wraps to the final theme after clearing the filter')
    d.key('escape')
    d.expect(lambda w: w['palette']['visible'] and not w['palette']['subpage']
             and w['palette']['query'] == 'Change Theme', 'return to the original command search')
    d.key('escape')
    d.key('escape')
    d.expect(lambda w: not w['palette']['visible'] and any(p['responder'] for p in w['panes']),
             'dismissal restores terminal keyboard focus')


@scenario('palette-status-page', 'palette')
def palette_status(d):
    """Change Blocked Status page toggles in place."""
    d.palette('Change Blocked Status')
    d.expect(lambda w: w['palette']['subpage'] == 'Blocked Status', 'status page')
    d.expect(lambda w: w['palette']['rows'][:2] == ['Enable status', 'Show activity in tabs'], 'status rows')
    d.shot('palette-status-page')
    before = d.window()['notifications']['policies']['blocked']['tabs']
    d.key('down'); d.key('return')
    d.expect(lambda w: w['palette']['visible'] and w['notifications']['policies']['blocked']['tabs'] != before, 'toggled in place')
    policy = d.window()['notifications']['policies']['blocked']
    d.key('up')
    d.key('return')
    d.expect(lambda w: w['notifications']['policies']['blocked'] == dict(policy, enabled=False),
             'disabling the status preserves its channel and sound preferences')
    d.key('return')
    d.expect(lambda w: w['notifications']['policies']['blocked'] == policy,
             're-enabling the status restores the selected channels')
    d.key('up')
    d.expect(lambda w: w['palette']['rows'][w['palette']['selection']] == 'Sound',
             'the final status row opens the sound picker')
    d.key('return')
    d.expect(lambda w: w['palette']['subpage'] == 'Sound' and w['palette']['rows'],
             'the Sound chevron leads to a list of choices')
    d.key('escape')
    d.expect(lambda w: w['palette']['subpage'] == 'Blocked Status'
             and w['notifications']['policies']['blocked'] == policy,
             'leaving the sound picker preserves the status policy')


@scenario('onboarding-welcome', 'palette')
def onboarding_welcome(d):
    """Open the welcome tab in its own session, leaving the original session intact."""
    before = d.window()
    d.palette('Open Onboarding Session')
    d.expect(lambda w: w['workspaceName'] == 'Onboarding'
             and len(w['sessionNames']) == len(before['sessionNames']) + 1
             and w['selectedTab'] != before['selectedTab'], 'welcome session selected')
    d.shot('onboarding-welcome')
    welcome = d.window()['selectedTab']
    d.op('newTab')
    d.expect(lambda w: w['selectedTab'] != welcome and len(w['tabs']) == 2,
             'a separate terminal tab can sit beside the guide')
    d.op('selectTab', tab=welcome)
    d.op('tabStyle', value='right')
    d.expect(lambda w: w['selectedTab'] == welcome and w['tabStyle'] == 'right'
             and w['workspaceName'] == 'Onboarding', 'guide remains selected after moving the sidebar')
    d.shot('onboarding-welcome-right')


@scenario('keymap-reload', 'palette')
def keymap_reload(d):
    """Locate both configuration commands without changing the clipboard or loading a file."""
    d.open_palette()
    for title in ('Copy Config File Path', 'Reload Config'):
        d.set_query(title)
        d.expect(lambda w: w['palette']['rows'][:1] == [title], 'configuration command ' + title)
    d.shot('keymap-reload')
    d.close_palette()


@scenario('keymap-record', 'palette')
def keymap_record(d):
    """Editing a named Lua action preserves the palette query and selection on cancel."""
    path = d.session / 'init.lua'
    with path.open('x', encoding='utf-8') as config:
        config.write("""
fugue.action{
  name = "work_tab", title = "Open Work Tab", keywords = "project daily",
  run = function(ctx) fugue.client.queue("client.tab.new") end,
}
fugue.bind("cmd+y", "work_tab")
fugue.bind("ctrl+b>f12", "work_tab")
""")
    try:
        d.palette('Reload Config')
        d.open_palette()
        d.set_query('root/cmd+y')
        before = d.expect(lambda w: w['palette']['rows'][:1] == ['Open Work Tab'],
                          'named action found by its key')['palette']
        d.shot('keymap-by-key')
        d.key('return', ['command'])
        d.expect(lambda w: 'Cancel Shortcut Recording' in w['palette']['rows'], 'Lua shortcut recorder')
        d.shot('keymap-record')
        d.key('escape')
        d.expect(lambda w: w['palette']['visible'] and all(
            w['palette'][field] == before[field] for field in ('query', 'selection', 'rows')),
            'restore the Lua action search')
        d.key('escape')
        d.expect(lambda w: w['palette']['visible'] and not w['palette']['query'], 'clear the action search')
        d.close_palette()
        d.op('toggle', value='settings:interface')
        d.wait_settings()
        d.op('toggle', value='settingsSearch:work open tab')
        d.expect(lambda w: w['settingsWindow']['searching'], 'search Settings for the loaded Lua action')
        d.wait(0.35)
        d.shot('settings-search-configured-action', target='settings')
        d.op('toggle', value='settings:close')
    finally:
        path.unlink()


@scenario('palette-shortcut-page', 'palette')
def palette_shortcuts(d):
    """Change Shortcut page: Window section first, records on return."""
    d.palette('Change Shortcut')
    d.expect(lambda w: w['palette']['subpage'] == 'Change Shortcut' and w['palette']['rows'][0] == 'New Window', 'shortcut page')
    d.expect(lambda w: all(title in w['palette']['rows'] for title in
                           ('Close', 'Close Pane', 'Install Update', 'Relaunch when Idle')),
             'both close commands and the update shortcuts are listed')
    d.shot('palette-shortcut-page')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == len(w['palette']['rows']) - 1, 'Up wraps to the final shortcut')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 0, 'Down returns to New Window')
    d.set_query('no-such-action-xyz')
    d.expect(lambda w: not w['palette']['rows'], 'no matching actions')
    d.key('escape')
    d.expect(lambda w: not w['palette']['query'] and w['palette']['subpage'] == 'Change Shortcut',
             'escape clears the shortcut search')
    d.set_query('New Tab')
    d.expect(lambda w: w['palette']['rows'][0] == 'New Tab', 'matched the new tab shortcut')
    d.key('return')
    d.expect(lambda w: 'Cancel Shortcut Recording' in w['palette']['rows'], 'recording can be cancelled')
    d.key('escape')
    d.expect(lambda w: w['palette']['visible'] and w['palette']['query'] == 'New Tab'
             and w['palette']['rows'][0] == 'New Tab', 'cancel restores the shortcut search')


@scenario('palette-value-entry', 'palette')
def palette_value(d):
    """Terminal Font Size page: hint, invalid text, then a typed value applies."""
    d.palette('Change Terminal Font Size')
    d.expect(lambda w: w['palette']['subpage'] == 'Terminal Font Size' and w['palette']['rows'] == [], 'empty value page')
    d.shot('palette-font-size-empty')
    d.type('1499')
    d.shot('palette-font-size-invalid')
    d.set_query('14')
    d.expect(lambda w: w['palette']['rows'] == ['Set Terminal Font Size to 14 pt'], 'set row')
    d.key('return')
    d.expect(lambda w: w['fontSize'] == 14 and not w['palette']['visible'], 'font size applied')
    d.shot('font-size-14')
    d.palette('Change Terminal Font Size')
    d.set_query('14.5 pt')
    d.expect(lambda w: w['palette']['rows'] == ['Set Terminal Font Size to 14.5 pt'], 'fractional point size')
    d.key('return')
    d.expect(lambda w: w['fontSize'] == 14.5 and not w['palette']['visible'], 'fractional size applied')


@scenario('palette-blink-presets', 'palette')
def palette_blink(d):
    """Cursor Blink Interval presets with millisecond details."""
    d.palette('Change Cursor Blink Interval')
    d.expect(lambda w: w['palette']['rows'] == ['Off', 'Fast', 'Normal', 'Slow'], 'blink presets')
    d.shot('palette-blink')
    d.key('up')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'] and w['terminalBehavior']['cursor']['blinkSpeed'] == 'slow',
             'Up wraps from Off to Slow')
    d.palette('Change Cursor Blink Interval')
    d.set_query('0.5 ms')
    d.expect(lambda w: not w['palette']['rows'], 'fractional milliseconds have no action')
    d.set_query('650 ms')
    d.expect(lambda w: w['palette']['rows'] == ['Set Cursor Blink Interval to 650 ms'], 'custom interval row')
    d.key('return')
    d.expect(lambda w: w['terminalBehavior']['cursor']['blinkSpeed'] == 'custom'
             and w['terminalBehavior']['cursor']['blinkIntervalMilliseconds'] == 650, 'custom blink interval')
    d.palette('Change Cursor Blink Interval')
    d.set_query('Off')
    d.expect(lambda w: w['palette']['rows'] == ['Off'], 'disable blinking')
    d.key('return')
    d.expect(lambda w: w['terminalBehavior']['cursor']['blinkSpeed'] == 'off'
             and w['terminalBehavior']['cursor']['blinkIntervalMilliseconds'] == 650,
             'turning blinking off remembers the last interval')


@scenario('palette-go-to-directory', 'palette')
def palette_directory(d):
    """Go to Directory page in the fixture folder; Tab completes, return opens a tab."""
    d.cd_fixture()
    d.palette('Go to Directory')
    d.expect(lambda w: w['palette']['subpage'] == 'Go to Directory', 'directory page')
    d.expect(lambda w: w['palette']['rows'] == ['fixture', 'alpha', 'beta', 'gamma'], 'fixture folders')
    # The palette is as tall as its four rows: a lazily laid out list once kept an estimated
    # height and left a row of blank space below the last folder.
    d.expect(lambda w: all(abs(s['rect']['height'] - s['document']['height']) <= 1 for s in w['palette']['scrollViews']),
             'the list as tall as its rows (no blank space below them)')
    d.shot('palette-go-to-directory')
    seed = d.window()['palette']['query']
    d.key('up')
    d.key('tab')
    d.expect(lambda w: w['palette']['query'].endswith('/fixture/gamma/'), 'Up wraps to the last directory')
    d.op('toggle', value='palettePage:goToDirectory')
    d.expect(lambda w: w['palette']['query'] == seed
             and w['palette']['rows'] == ['fixture', 'alpha', 'beta', 'gamma'],
             'invoking the command again resets the directory without leaving the palette')
    d.type('al')
    d.key('tab')
    d.expect(lambda w: w['palette']['query'].endswith('/fixture/alpha/'), 'tab completes')
    d.key('return')
    d.expect(lambda w: len(w['tabs']) == 2 and not w['palette']['visible'], 'new tab opened')


@scenario('palette-restore-sessions', 'palette')
def palette_restore_sessions(d):
    """Enable Restore Sessions on Launch from the palette turns the Settings › Terminal toggle on."""
    d.expect(lambda w: w['restoreSessionsOnLaunch'] is False, 'off by default')
    original = d.window()
    # The Windows cold-start companion is visual_restore_agent.rs. Switching
    # policy on either platform must leave the running terminal alone.
    def capture(name):
        d.op('toggle', value='settings:terminal')
        d.wait_settings()
        try:
            d.op('toggle', value='settingsTerminalSection:restore')
            d.wait(0.4)
            d.shot(name, target='settings')
        finally:
            d.op('toggle', value='settings:close')

    capture('settings-restore')
    for enabled, shot, title in [(True, 'palette-restore-sessions', 'Enable'),
                                 (False, 'palette-restore-disable', 'Disable')]:
        d.open_palette()
        d.type('restore sessions')
        command = title + ' Restore Sessions on Launch'
        d.expect(lambda w: w['palette']['rows'][:1] == [command], 'offer ' + command)
        d.shot(shot)
        d.key('return')
        d.expect(lambda w: w['restoreSessionsOnLaunch'] == enabled and not w['palette']['visible'], command)
        if enabled:
            capture('settings-restore-on')
        d.expect(lambda w: w['selectedTab'] == original['selectedTab']
                 and w['panes'][0]['id'] == original['panes'][0]['id']
                 and w['panes'][0]['displayTitle'] == original['panes'][0]['displayTitle'],
                 'changing restore policy keeps the running pane and title')


@scenario('palette-rename-pane', 'palette')
def palette_rename_pane(d):
    """Rename Pane page renames the focused pane's header."""
    d.palette('Rename Pane')
    d.expect(lambda w: w['palette']['subpage'] == 'Rename Pane' and w['palette']['rows'] == ['Restore Default Title'], 'rename page')
    d.shot('palette-rename-pane')
    original = d.window()['panes'][0]
    d.type('build logs')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible']
             and w['panes'][0]['displayTitle'] == 'build logs'
             and not w['windowTitle'].startswith('build logs - ')
             and w['panes'][0]['title'] == original['title']
             and w['panes'][0]['titlePath'] == original['titlePath'] != '',
             'pane label preserves the program title and working directory')
    d.shot('pane-renamed')
    d.palette('Rename Pane')
    d.set_query('x' * 129)
    d.expect(lambda w: w['palette']['rows'] == [], 'overlong names hide the rename action')
    d.key('escape')
    d.expect(lambda w: w['palette']['rows'] == ['Restore Default Title'], 'Escape clears the draft')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible'] and w['panes'][0]['displayTitle'] == original['displayTitle'],
             'an empty pane name restores the title')
    d.palette('Rename Tab')
    d.set_query('Release')
    d.key('return')
    d.expect(lambda w: not w['palette']['visible']
             and w['windowTitle'].startswith('Release - ')
             and w['panes'][0]['displayTitle'] == original['displayTitle']
             and w['panes'][0]['titlePath'] == original['titlePath'],
             'a custom tab label keeps the restored pane title and path')


@scenario('palette-rename-session', 'palette')
def palette_rename_session(d):
    """Rename Session page: current name as placeholder, click outside confirms."""
    d.palette('Rename Session')
    d.expect(lambda w: w['palette']['mode'] == 'workspaceRename' and w['palette']['rows'] == [], 'rename session page')
    d.shot('palette-rename-session')
    d.type('renamed-by-click')
    d.op('pointer', event='click', x=40, y=500)
    d.expect(lambda w: not w['palette']['visible'] and w['workspaceName'] == 'renamed-by-click',
             'clicking outside confirms session rename')
    d.palette('Rename Session')
    d.type('x' * 129)
    d.op('pointer', event='click', x=40, y=500)
    d.expect(lambda w: not w['palette']['visible'] and w['workspaceName'] == 'renamed-by-click',
             'outside press ignores an overlong session name')


@scenario('palette-agent-relay', 'palette')
def palette_agent_relay(d):
    """Relay to Agent page lists split/tab handoff targets with Codex first."""
    d.palette('Relay to Agent…')
    d.expect(lambda w: w['palette']['subpage'] == 'Relay to Agent', 'agent relay page')
    d.expect(lambda w: w['palette']['rows'][0] == 'Relay to Codex in Split Pane', 'default target listed first')
    d.shot('palette-agent-relay')
    d.key('up')
    d.expect(lambda w: w['palette']['selection'] == len(w['palette']['rows']) - 1
             and w['palette']['rows'][-1].startswith('Copy Handoff Packet'), 'Up wraps to Export')
    d.key('down')
    d.expect(lambda w: w['palette']['selection'] == 0, 'Down wraps to the first split target')
    d.type('trae')
    d.expect(lambda w: w['palette']['rows'][:2] == ['Relay to TRAE in Split Pane', 'Relay to TRAE in New Tab'],
             'an agent alias narrows the list to both destinations')
    d.expect(lambda w: w['palette']['rows'][2] == 'Compare Claude Code & Codex Side-by-Side'
             and w['palette']['rows'][3:7] == ['Role: Continue Task', 'Role: Implement Plan',
                                                'Role: Review & Verify', 'Role: Diagnose & Fix'],
             'an agent filter keeps comparison and all four handoff roles in order')
    d.type(' check output')
    d.expect(lambda w: w['palette']['rows'][:2] == ['Relay to TRAE in Split Pane', 'Relay to Claude Code in Split Pane'],
             'a handoff note keeps the named agent first and restores the other agents')
    d.key('escape')
    d.expect(lambda w: w['palette']['subpage'] == 'Relay to Agent' and not w['palette']['query']
             and w['palette']['selection'] == 0, 'clear handoff without sending')
    d.key('escape')
    d.expect(lambda w: w['palette']['visible'] and w['palette']['query'] == 'Relay to Agent…',
             'restore the original command search')


# Settings window (every page, light; Interface also dark)

_SETTINGS_PAGE_TITLES = {'schedules': 'Scheduled Tasks', 'remoteHosts': 'Remote Hosts (relay, machines on the relay, this Mac)'}


# The pages whose settings fugue-server keeps (the shared FugueServerSettingsKit pages): they run
# on the scenario's scratch server, whose settings start empty, so they draw the same every run.
_SERVER_PAGES = {'integrations', 'schedules', 'remoteHosts'}


def settings_page(page, dark=False):
    def run(d):
        if dark: d.op('appearance', value='dark')
        d.op('toggle', value='settings:' + page)
        if page in _SERVER_PAGES: d.wait_server_settings()
        else: d.wait_settings()
        if page in _SERVER_PAGES:
            d.expect(lambda w: w['settingsWindow']['visible'] and not w['settingsWindow']['hasSheet'],
                     'server settings open without an editor or registration sheet')
        # Windows samples flat interiors across the same settings groups,
        # including the short Developer and Schedules forms.
        d.expect(lambda w: abs(w['settingsWindow']['sidebarWidth'] - 215) <= 1
                 and abs(w['settingsWindow']['frame']['width'] - 740) <= 1,
                 'use the standard form width for settings group, title and footnote comparisons')
        if page in ('integrations', 'schedules'):
            d.expect(lambda w: w['settingsWindow']['page'] == page and not w['settingsWindow']['hasSheet'],
                     'the requested service page is ready for inline editing')
        if page == 'integrations':
            server_window = d.window()['settingsWindow']['id']
            # The shared template glyphs are decorative. Windows checks
            # the strip's geometry and the switch below it during first read.
            d.expect(lambda w: w['serverSettings']['connected']
                     and w['settingsWindow']['page'] == 'integrations',
                     'agent settings settled after the initial server read')
            # Windows also exercises the Feishu/Lark menu with a local
            # credential draft before checking dismissal and keyboard selection.
            # The terminal-hosted page also contains the local template
            # accessory, independent of the server's agent install state.
            # Default agent, inbound control and owner live only in the standalone
            # server window. Revisit this embedded view through its Feishu results.
            # Revisit manual connection after the two advanced rows. The Windows
            # fixture also submits a dummy secret and checks inline retry and masking.
            for query in ('Integrate with available agents', 'Let agents name tabs',
                          'Reset tab name on new session', 'Lark', 'Target Chat ID',
                          'Custom card footer script', 'App ID', 'App Secret', 'Bot Permissions',
                          'Auto-sync desktop agent sessions', 'User OAuth for Agents', 'Collaborator Grants',
                          'Scan QR to Connect', 'Test Script', 'Scheduled Tasks'):
                d.op('toggle', value='settingsSearch:' + query)
                d.expect(lambda w: w['settingsWindow']['searching'], 'search for ' + query)
                d.op('toggle', value='settingsHistory:back')
                d.expect(lambda w: w['settingsWindow']['page'] == 'integrations'
                         and w['settingsWindow']['id'] == server_window
                         and not w['settingsWindow']['searching'] and not w['settingsWindow']['hasSheet'],
                         'return to the same Integrations window after searching for ' + query)
            # Switch pages without waiting for each report. A delayed read
            # must neither hold the next page busy nor replace its contents.
            for destination in ('schedules', 'remoteHosts', 'integrations'):
                d.op('toggle', value='settings:' + destination)
            d.wait_server_settings()
            d.expect(lambda w: w['settingsWindow']['page'] == 'integrations'
                     and w['settingsWindow']['id'] == server_window
                     and w['serverSettings']['connected'] and w['serverSettings']['hasReadEverything']
                     and not w['settingsWindow']['hasSheet'] and not w['settingsWindow']['searching'],
                     'rapid server page changes settle on the last requested form')
            # Return before the regular service polling interval elapses.
            d.op('toggle', value='settings:schedules')
            d.wait_server_settings()
            d.expect(lambda w: w['settingsWindow']['page'] == 'schedules'
                     and w['settingsWindow']['id'] == server_window, 'visit scheduled tasks inline')
            d.op('toggle', value='settingsHistory:back')
            d.wait_server_settings()
            d.expect(lambda w: w['settingsWindow']['page'] == 'integrations'
                     and w['settingsWindow']['id'] == server_window and w['serverSettings']['connected']
                     and not w['settingsWindow']['hasSheet'], 'return to the connected Integrations page')
        if page == 'schedules':
            server_window = d.window()['settingsWindow']['id']
            # Exercise both the list's calendar/trigger metadata and its default
            # destination and time zone. Windows renders the populated versions in
            # settings-schedules-ledger, settings-schedules-ledger-zh and the group picker.
            for query in ('Scheduled Tasks', 'Schedule Defaults', 'cron interval', 'title template',
                          'workday calendar', 'default target', 'time zone'):
                d.op('toggle', value='settingsSearch:' + query)
                d.expect(lambda w: w['settingsWindow']['searching'] and not w['settingsWindow']['hasSheet'],
                         'search for ' + query + ' without opening a task editor')
                d.op('toggle', value='settingsHistory:back')
                d.expect(lambda w: w['settingsWindow']['page'] == 'schedules'
                         and not w['settingsWindow']['searching'] and not w['settingsWindow']['hasSheet'],
                         'back from ' + query + ' returns to the task list with no stale draft')
            d.op('toggle', value='settings:integrations')
            d.wait_server_settings()
            d.expect(lambda w: w['settingsWindow']['page'] == 'integrations'
                     and w['settingsWindow']['id'] == server_window and w['serverSettings']['connected'],
                     'open the bot setup page in the same connected settings window')
            d.op('toggle', value='settings:schedules')
            d.wait_server_settings()
            d.expect(lambda w: w['settingsWindow']['page'] == 'schedules' and not w['settingsWindow']['hasSheet'],
                     'return to the disconnected task list without opening an editor')
            d.op('toggle', value='settings:close')
            d.expect(lambda w: not w['settingsWindow'] and w['serverSettings']['connected']
                     and w['serverSettings']['hasReadEverything'],
                     'closing the task list dismisses its sheets but keeps the shared server state')
            d.op('toggle', value='settings:schedules')
            d.wait_server_settings()
            d.expect(lambda w: w['settingsWindow']['page'] == 'schedules' and not w['settingsWindow']['hasSheet'],
                     'reopening the task list leaves no stale confirmation or history sheet')
        if page == 'remoteHosts':
            d.expect(lambda w: not w['remoteHosts'], 'empty remote hosts list for the idle relay status')
            # Shared destinations must stay in the same settings window without creating a tab.
            window_id = d.window()['settingsWindow']['id']
            # A blank search must not create a Search entry during navigation.
            d.op('toggle', value='settingsSearch:   ')
            d.expect(lambda w: not w['settingsWindow']['searching']
                     and w['settingsWindow']['page'] == 'remoteHosts',
                     'whitespace leaves the current service page selected')
            for destination in ('integrations', 'schedules', 'remoteHosts'):
                d.op('toggle', value='settings:' + destination)
                d.wait_server_settings()
                d.expect(lambda w: w['settingsWindow']['page'] == destination
                         and w['settingsWindow']['id'] == window_id and not w['settingsWindow']['searching']
                         and not w['settingsWindow']['hasSheet'] and not w['remoteHosts'],
                         'open ' + destination + ' without a host connection or editor')
        if page == 'themes':
            # Windows also checks composition, a swatch swap, the shared
            # picker sequence and dismissal before saving a separate draft.
            d.expect(lambda w: w['settingsWindow']['page'] == 'themes'
                     and not w['settingsWindow']['hasSheet']
                     and not w['themeEditorRequested']
                     and not w['themeImporting'] and not w['themeImportLoading']
                     and not w['themeImportError'],
                     'normal theme selection leaves import available without a sheet or error')
        if page == 'notifications':
            d.expect(lambda w: w['notifications']['position'] == 'bottom-right'
                     and set(w['notifications']['policies']) == {'working', 'blocked', 'error', 'done'}
                     and w['notifications']['policies']['blocked']['sound']
                     and not w['notifications']['policies']['working']['sound'],
                     'the position preview and four status rows have the default policies')
        if page == 'interface':
            d.expect(lambda w: w['settingsWindow']['visible'] and not w['settingsWindow']['hasSheet'],
                     'the sidebar and history buttons are unobstructed')
            d.expect(lambda w: w['dark'] == dark, 'the settings frame follows the workspace appearance')
            # Lock the row geometry before comparing switch edges, slider thumb,
            # sidebar and group titles in both settings-interface captures.
            d.expect(lambda w: w['tabStyle'] == 'above' and w['tabIcons']['maximumIcons'] == 3,
                     'the six-tick slider is on its fourth tick below Fill available space')
        d.shot('settings-' + page + ('-dark' if dark else ''), target='settings')
    title = _SETTINGS_PAGE_TITLES.get(page, page.capitalize())
    run.__doc__ = f'Settings › {title}' + (' in dark appearance' if dark else '') + (', on a scratch server' if page in _SERVER_PAGES else '')
    return run


for _page in ['interface', 'themes', 'terminal', 'shortcuts', 'integrations', 'schedules', 'remoteHosts', 'notifications',
              'developer']:
    scenario('settings-' + _page, 'settings', server=_page in _SERVER_PAGES)(settings_page(_page))
scenario('settings-interface-dark', 'settings')(settings_page('interface', dark=True))
scenario('settings-remoteHosts-dark', 'settings', server=True)(settings_page('remoteHosts', dark=True))
scenario('settings-integrations-dark', 'settings', server=True)(settings_page('integrations', dark=True))


@scenario('about-window', 'settings')
def about_window(d):
    """About is a single fixed-size, closable utility with its own window."""
    d.op('toggle', value='about')
    d.expect(lambda w: len(w['aboutWindows']) == 1, 'About opens')
    about = d.window()['aboutWindows'][0]
    assert about['closable'] and not about['resizable'] and not about['minimizable']
    assert abs(about['frame']['width'] - 300) <= 1 and abs(about['frame']['height'] - 282) <= 1
    d.op('toggle', value='about')
    d.expect(lambda w: [u['id'] for u in w['aboutWindows']] == [about['id']], 'About reuses its window')
    reopened = d.window()['aboutWindows'][0]
    assert not reopened['resizable'] and not reopened['minimizable']
    for axis in ('width', 'height'):
        assert abs(reopened['frame'][axis] - about['frame'][axis]) <= 1, 'reopening preserves utility size'
    d.op('toggle', value='about:close')
    d.expect(lambda w: not w['aboutWindows'], 'About closes')


@scenario('agents-install-command', 'palette', server=True)
def agents_install_command(d):
    """Verify the installation entry without installing skills in the test runner's home."""
    d.open_palette()
    d.set_query('Install Fugue for Agents')
    d.expect(lambda w: w['palette']['rows'][:1] == ['Install Fugue for Agents'],
             'agent setup is the first result')
    d.shot('agents-install-command')
    d.close_palette()


@scenario('system-permissions-window', 'settings', server=True)
def permission_window(d):
    """The permission form opens once, belongs to its own window and leaves the workspace intact."""
    selected = d.window()['selectedTab']
    d.palette('Grant System Permissions')
    w = d.expect(lambda w: len(w['permissionWindows']) == 1, 'permission utility opens')
    utility = w['permissionWindows'][0]
    assert utility['closable'] and not utility['resizable'] and not utility['minimizable']
    assert abs(utility['frame']['width'] - 560) <= 1 and utility['frame']['height'] >= 420
    d.op('toggle', value='permissions')
    d.expect(lambda w: [u['id'] for u in w['permissionWindows']] == [utility['id']],
             'permissions reuses its window')
    reopened = d.window()['permissionWindows'][0]
    assert not reopened['resizable'] and not reopened['minimizable']
    for axis in ('width', 'height'):
        assert abs(reopened['frame'][axis] - utility['frame'][axis]) <= 1, 'reopening preserves utility size'
    d.op('toggle', value='permissions:close')
    d.expect(lambda w: not w['permissionWindows'] and w['selectedTab'] == selected,
             'closing permissions leaves the selected tab unchanged')
    # The utility can be reopened while a server-backed settings page is
    # reading the same server. Neither closing nor raising it changes pages.
    d.op('toggle', value='settings:integrations')
    d.wait_settings()
    settings_id = d.window()['settingsWindow']['id']
    d.op('toggle', value='permissions')
    d.expect(lambda w: len(w['permissionWindows']) == 1
             and w['settingsWindow'].get('id') == settings_id and not w['settingsWindow']['hasSheet'],
             'permissions remains an independent utility alongside settings')
    d.op('toggle', value='permissions:close')
    d.expect(lambda w: not w['permissionWindows'] and w['settingsWindow'].get('id') == settings_id
             and w['selectedTab'] == selected, 'closing permissions leaves settings open')
    d.op('toggle', value='settings:close')


@scenario('diagnostics-window', 'settings', server=True)
def diagnostics_window(d):
    """Diagnostics reuses one utility across its three pages and leaves Settings open."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    settings_id = d.window()['settingsWindow']['id']
    utility_id = None
    for page in ('server', 'server', 'binary', 'gpu', 'server'):
        d.op('toggle', value='diagnostics:' + page)
        d.expect(lambda w: len(w['diagnosticsWindows']) == 1
                 and w['diagnosticsWindows'][0]['page'] == page
                 and w['settingsWindow'].get('id') == settings_id
                 and not w['settingsWindow']['hasSheet'], 'diagnostics ' + page)
        utility = d.window()['diagnosticsWindows'][0]
        if utility_id is None:
            utility_id = utility['id']
        assert utility['id'] == utility_id and utility_id != settings_id
    ready = d.expect(lambda w: w['diagnosticsWindows'][0]['serverPID'] > 0
                     and w['diagnosticsWindows'][0]['terminalCount'] > 0,
                     'Diagnostics sees the scratch server and its live terminal', timeout=12)
    pid = ready['diagnosticsWindows'][0]['serverPID']
    count = ready['diagnosticsWindows'][0]['terminalCount']
    # This scratch service is not a replaced installation. The Windows
    # fixture also supplies a changed image and cancels its update warning.
    assert not ready['diagnosticsWindows'][0]['offersServerUpdate']
    d.op('newTab')
    ready = d.expect(lambda w: w['diagnosticsWindows'][0]['terminalCount'] > count
                     and w['diagnosticsWindows'][0]['id'] == utility_id
                     and w['diagnosticsWindows'][0]['page'] == 'server'
                     and w['settingsWindow']['id'] == settings_id,
                     'the open server page updates terminal counts in place', timeout=12)
    d.op('toggle', value='diagnostics:reviewStop')
    d.expect(lambda w: w['diagnosticsWindows'][0]['serverPID'] == pid
             and w['diagnosticsWindows'][0]['id'] == utility_id
             and w['selectedTab'] == ready['selectedTab'],
             'cancelling the stop warning leaves the server, window and tab in place')
    assert not d.window()['diagnosticsWindows'][0]['offersServerUpdate']
    d.op('toggle', value='diagnostics:close')
    d.expect(lambda w: not w['diagnosticsWindows'] and w['settingsWindow'].get('id') == settings_id,
             'closing diagnostics keeps the settings window')


@scenario('tab-program-icons', 'interaction')
def tab_program_icons(d):
    """Keep program tiles in focus order through a split, focus reversal and removal."""
    d.op('tabStyle', value='above')
    d.op('toggle', value='lookSetting:tabIconCount=3')
    first = d.window()['panes'][0]['id']
    d.op('split', axis='columns')
    w = d.expect(lambda w: len(w['panes']) == 2, 'second shell opened')
    second = next(p['id'] for p in w['panes'] if p['id'] != first)
    d.expect(lambda w: w['tabs'][0]['iconPanes'] == [second, first], 'new pane leads the stack')
    for active, previous in ((first, second), (second, first)):
        d.op('focus', pane=active)
        d.expect(lambda w: w['tabs'][0]['iconPanes'] == [active, previous],
                 'focus reorders the same two tiles')
    tab = d.window()['selectedTab']
    for action, muted in (('Mute Tab', True), ('Unmute Tab', False)):
        d.op('tabMenuAction', tab=tab, value=action)
        d.expect(lambda w: w['selectedTab'] == tab and w['tabs'][0]['muted'] == muted
                 and w['tabs'][0]['iconPanes'] == [second, first],
                 'changing mute preserves pane focus order')
    d.op('closePane')
    d.expect(lambda w: w['tabs'][0]['iconPanes'] == [first], 'closed pane leaves the stack')
    for style in ('above', 'left', 'right'):
        d.op('tabStyle', value=style)
        d.op('split', axis='columns')
        w = d.expect(lambda w: len(w['tabs'][0]['iconPanes']) == 2
                     and w['tabs'][0]['iconPanes'][1] == first, 'original pane is behind the new one')
        front = w['tabs'][0]['iconPanes'][0]
        # Click the exposed edge of the second tile, relative to the tab.
        x = 35.5 if style == 'above' and w['paneStyle'] == 'comfortable' else 29.5
        d.op('tabMenuAction', tab=tab, value='Close Pane', x=x)
        d.expect(lambda w: w['tabs'][0]['iconPanes'] == [front] and w['tabs'][0]['focused'] == front,
                 style + ' close via the rear icon preserves the foreground pane')
        first = front


@scenario('tab-icon-sidebar-stack', 'interaction')
def tab_icon_sidebar_stack(d):
    """Keep the rear tiles addressable when a five-icon tab moves to a sidebar."""
    d.op('animation', value='off')
    d.op('resize', width=1280, height=800)
    d.op('tabStyle', value='above')
    d.op('toggle', value='lookSetting:tabIconCount=5')
    for n, axis in enumerate(('columns', 'rows', 'columns', 'rows'), 2):
        d.op('split', axis=axis)
        d.expect(lambda w: len(w['tabs'][0]['iconPanes']) == n, f'{n} program tiles')
    before = d.window()
    order = before['tabs'][0]['iconPanes']
    tab = before['selectedTab']
    front = before['tabs'][0]['focused']
    for side, x in (('left', 45.5), ('right', 39.5)):
        d.op('tabStyle', value=side)
        d.op('sidebar', value='shown')
        d.expect(lambda w: w['tabStyle'] == side and w['sidebarVisible']
                 and w['tabs'][0]['iconPanes'] == order and w['tabIcons']['maximumIcons'] == 5,
                 side + ' retains the full icon order')
        d.op('tabMenuAction', tab=tab, value='Close Pane', x=x)
        order = order[:-1]
        d.expect(lambda w: w['tabs'][0]['iconPanes'] == order
                 and w['tabs'][0]['focused'] == front and w['selectedTab'] == tab,
                 side + ' rear icon closes only its own pane')


@scenario('settings-slider-limits', 'settings')
def settings_slider_limits(d):
    """The sidebar displays a narrower icon range without rewriting the horizontal preference."""
    d.op('tabStyle', value='above')
    d.op('toggle', value='lookSetting:tabIconCount=5')
    for style in ('left', 'right', 'above'):
        d.op('tabStyle', value=style)
        d.op('toggle', value='settings:interface')
        d.wait_settings()
        d.expect(lambda w: w['tabStyle'] == style and w['tabIcons']['maximumIcons'] == 5,
                 f'five icons remain configured when opening {style} settings')
        if style == 'left':
            d.shot('slider-limited', target='settings')
        if style == 'right':
            d.shot('slider-right', target='settings')
        if style == 'above':
            d.shot('slider-maximum', target='settings')
        d.op('toggle', value='settings:close')
        d.expect(lambda w: not w['settingsVisible'], 'settings closed')
    d.op('toggle', value='lookSetting:tabIconCount=0')
    d.expect(lambda w: not w['tabs'][0]['iconPanes'], 'zero hides the tab icons')
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    d.shot('slider-minimum', target='settings')
    d.op('toggle', value='settings:close')
    d.expect(lambda w: not w['settingsVisible'], 'settings closed after inspecting the minimum')
    d.op('toggle', value='lookSetting:tabIconCount=3')
    d.expect(lambda w: w['tabIcons']['maximumIcons'] == 3 and len(w['tabs'][0]['iconPanes']) == 1,
             'the current shell icon is restored')


@scenario('settings-sidebar-width', 'settings')
def settings_sidebar_width(d):
    """Resize the settings split and return to its initial position without changing the window."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()

    initial = d.window()['settingsWindow']

    def matches(window, width):
        settings = window['settingsWindow']
        frame = settings['frame']
        return (settings['id'] == initial['id'] and frame == initial['frame']
                and abs(frame['width'] - 740) <= 1 and abs(frame['height'] - 572) <= 1
                and abs(settings['sidebarWidth'] - width) <= 1 and settings['detailWidth'] >= 420)

    d.expect(lambda w: matches(w, 215), 'initial settings split')
    for width in (247, 200, 300, 215):
        d.op('toggle', value=f'settingsSidebarWidth:{width}')
        d.expect(lambda w: matches(w, width), f'settings sidebar at {width} points')
        if width == 247:
            d.wait(0.25)
            d.shot('settings-split-release', target='settings')
            d.op('toggle', value='settings:themes')
            d.expect(lambda w: matches(w, width) and w['settingsWindow']['page'] == 'themes',
                     'a category change keeps the resized sidebar')
            d.op('toggle', value='settingsHistory:back')
            d.expect(lambda w: matches(w, width) and w['settingsWindow']['page'] == 'interface',
                     'history keeps the resized sidebar')


@scenario('settings-developer-mode', 'settings')
def settings_developer_mode(d):
    """Keep the experimental renderer preference while Developer Mode is off."""
    d.op('toggle', value='settings:developer')
    d.wait_settings()

    def expect(enabled, renderer):
        d.expect(lambda w: w['developer']['enabled'] == enabled
                 and w['developer']['metalTerminalRenderer'] == renderer,
                 f'developer enabled={enabled}, renderer={renderer}')

    expect(False, False)
    d.op('toggle', value='settingsToggleDeveloperMode')
    expect(True, False)
    d.op('toggle', value='settingsToggleDeveloperRenderer')
    expect(True, True)
    d.op('toggle', value='settingsToggleDeveloperMode')
    expect(False, True)
    d.op('toggle', value='settingsToggleDeveloperMode')
    expect(True, True)


@scenario('pane-fade', 'interaction')
def pane_fade(d):
    """Changing the fade target preserves the selected terminal and both grids."""
    d.op('animation', value='off')
    d.op('split', axis='columns')
    w = d.expect(lambda w: len(w['panes']) == 2 and all('viewFadedSurface' in p for p in w['panes']),
                 'both terminal views attached')
    selected = next(p['id'] for p in w['panes'] if p['focused'])
    grids = {p['id']: p['grid'] for p in w['panes']}
    for mode in ('none', 'surface', 'content', 'surfaceAndContent'):
        surface = mode in ('surface', 'surfaceAndContent')
        d.op('toggle', value='lookSetting:inactiveFade=' + mode)
        d.expect(lambda w: len(w['panes']) == 2 and all(
            p['focused'] == (p['id'] == selected) and p['grid'] == grids[p['id']]
            and p.get('viewFadedSurface') == (surface and p['id'] != selected)
            for p in w['panes']), 'fade mode ' + mode)


@scenario('settings-active-pane', 'settings')
def settings_active_pane(d):
    """Find Pane Behavior and reveal the edge, color and transition options."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    d.op('toggle', value='settingsSearch:padding')
    d.wait(0.35)
    d.op('toggle', value='settingsOpenPaneBehavior')
    d.wait(0.35)
    d.shot('settings-search-pane', target='settings')
    d.op('toggle', value='lookSetting:activeBorder=true')
    d.expect(lambda w: w['paneBehavior']['highlightActivePane'], 'highlight options visible')
    d.shot('settings-border-active', target='settings')
    d.op('toggle', value='lookSetting:activeBorderColor=custom')
    d.expect(lambda w: w['paneBehavior']['highlightColor'] == 'custom', 'custom highlight color shown')
    d.shot('settings-border-custom', target='settings')


@scenario('workspace-host-editor', 'settings', server=True)
def workspace_host_editor(d):
    """Editing a host belongs to its workspace and leaves Settings navigation intact."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    d.op('toggle', value='settingsSearch:font')
    d.expect(lambda w: w['settingsWindow'].get('searching'), 'search is active in Settings')
    before = d.window()

    def same_route(w):
        settings = w['settingsWindow']
        return (all(settings.get(key) == before['settingsWindow'][key]
                    for key in ('id', 'page', 'searching', 'canGoBack', 'canGoForward'))
                and not settings['hasSheet'] and w['remoteHosts'] == before['remoteHosts']
                and w['selectedTab'] == before['selectedTab'])

    d.op('toggle', value='remoteHosts:workspaceEdit')
    d.expect(lambda w: w['workspaceHostEditor'] and same_route(w),
             'the editor attaches to the workspace while Settings keeps its search')
    d.op('toggle', value='remoteHosts:workspaceCancel')
    d.expect(lambda w: not w['workspaceHostEditor'] and same_route(w),
             'cancel keeps the selected tab, hosts and settings route')


@scenario('settings-history', 'settings', server=True)
def settings_history(d):
    """Follow Back and Forward across pages, reopening the window and branching after Back."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()

    def page(name, back, forward, shot=None, searching=False):
        def matches(w):
            state = w['settingsWindow']
            return (state.get('page') == name and state['canGoBack'] == back
                    and state['canGoForward'] == forward and state['searching'] == searching)
        d.expect(matches, 'settings history on ' + name)
        if shot:
            d.wait(0.25)
            d.shot('settings-nav-' + shot, target='settings')

    page('interface', False, False, 'disabled')
    d.op('toggle', value='settings:themes')
    page('themes', True, False)
    d.op('toggle', value='settings:terminal')
    page('terminal', True, False, 'cancel')
    d.op('toggle', value='settingsHistory:back')
    page('themes', True, True, 'middle')
    d.op('toggle', value='settingsHistory:back')
    page('interface', False, True, 'forward-out')
    d.op('toggle', value='settingsHistory:forward')
    page('themes', True, True)
    d.op('toggle', value='settingsHistory:forward')
    page('terminal', True, False, 'end')
    d.op('toggle', value='settingsHistory:back')
    page('themes', True, True)
    d.op('toggle', value='settings:interface')
    page('interface', True, False, 'branch')
    d.op('toggle', value='settingsSearch:font')
    page('interface', True, False, searching=True)
    d.wait(0.25)
    d.op('toggle', value='settingsSearchSelection:font')
    d.op('toggle', value='settingsHistory:font')
    page('terminal', True, False)
    # All Settings invokes the same Back action as the toolbar.
    d.op('toggle', value='settingsHistory:back')
    page('interface', True, True, 'all', searching=True)
    d.op('toggle', value='settingsHistory:forward')
    page('terminal', True, False, 'result')
    d.op('toggle', value='settingsHistory:back')
    page('interface', True, True, searching=True)
    current = d.window()['settingsWindow']['id']
    d.op('toggle', value='settingsHistory:show')
    page('interface', True, True, 'reactivated', searching=True)
    d.expect(lambda w: w['settingsWindow']['id'] == current, 'reuse the existing settings window')
    d.op('toggle', value='settings:remoteHosts')
    d.wait_server_settings()
    page('remoteHosts', True, False, 'hosts')
    d.expect(lambda w: w['settingsWindow']['id'] == current and not w['settingsWindow']['hasSheet'],
             'opening Remote Hosts clears the search in the original settings window')
    d.op('toggle', value='settingsHistory:back')
    page('interface', True, True)
    d.op('toggle', value='settingsHistory:back')
    page('themes', True, True, 'return')
    d.op('toggle', value='settings:close')
    d.expect(lambda w: not w['settingsWindow'], 'close settings')
    d.op('toggle', value='settingsHistory:show')
    d.wait_settings()
    page('themes', True, True, 'reopened')
    d.op('toggle', value='settingsSearch:font')
    page('themes', True, False, searching=True)
    d.op('toggle', value='settingsHistory:font')
    page('terminal', True, False)
    d.op('toggle', value='settingsSearch:')
    page('terminal', True, False)
    d.op('toggle', value='settingsHistory:back')
    page('themes', True, True, searching=True)
    d.op('toggle', value='settingsHistory:back')
    page('themes', True, True)
    d.op('toggle', value='settingsHistory:forward')
    page('terminal', True, False)


@scenario('settings-search', 'settings')
def settings_search(d):
    """Search titles, descriptions and shortcuts, then check empty and localized results."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    # A blank field should keep the entire sidebar and omit the clear button.
    d.op('toggle', value='settingsSearch: ')
    d.wait(0.2)
    d.shot('settings-nav-whitespace', target='settings')
    d.op('toggle', value='settingsSearch:font')
    d.wait(0.3)
    d.op('toggle', value='settingsSearchSelection:font')
    d.wait(0.2)
    d.shot('settings-nav-selection', target='settings')
    d.op('toggle', value='settingsSearchSelection:end')
    for suffix, text in [('font', 'font'), ('spacing', 'font spacing'), ('shortcut', 'new tab'),
                         ('feishu', 'target chat id'), ('updates', 'automatic updates'),
                         ('empty', 'zzqx'), ('zh', '工具调用')]:
        if suffix == 'zh':
            d.op('toggle', value='language:zh-Hans')
            d.expect(lambda w: w['palette']['language'] == 'zh-Hans', 'language set')
        d.op('toggle', value='settingsSearch:' + text)
        d.wait(0.35)
        d.shot('settings-search-' + suffix, target='settings')
        if suffix == 'font':
            # Open the same result again after returning to the card.
            window = d.window()['settingsWindow']['id']
            for _ in range(2):
                d.op('toggle', value='settingsHistory:font')
                d.expect(lambda w: w['settingsWindow']['page'] == 'terminal'
                         and not w['settingsWindow']['searching'], 'open the font group')
                d.op('toggle', value='settingsHistory:back')
                d.expect(lambda w: w['settingsWindow']['searching']
                         and w['settingsWindow']['canGoForward']
                         and w['settingsWindow']['id'] == window, 'return to font results')
            d.op('toggle', value='settingsHistory:forward')
            d.expect(lambda w: w['settingsWindow']['page'] == 'terminal'
                     and w['settingsWindow']['id'] == window and not w['settingsWindow']['searching']
                     and not w['settingsWindow']['canGoForward'], 'forward opens the same result without branching')
            d.op('toggle', value='settingsHistory:back')
            d.expect(lambda w: w['settingsWindow']['id'] == window and w['settingsWindow']['searching']
                     and w['settingsWindow']['canGoForward'], 'back reveals the previous results again')
            d.wait(0.25)
            d.shot('settings-search-font-return', target='settings')


@scenario('shortcut-groups', 'settings')
def shortcut_groups(d):
    """Inspect shortcut groups and the fixed shell editing arguments in Settings."""
    d.op('toggle', value='settings:shortcuts')
    d.wait_settings()
    for suffix, text in [('split', 'Split Pane'), ('focus', 'Focus Pane'), ('move', 'Move Pane'),
                         ('tabs', 'Move Tab'), ('send', 'Send Key'), ('mode', 'Mode'), ('resize', 'Resize Pane'),
                         ('import', 'Import Theme File'), ('appearance', 'Switch Appearance Mode')]:
        d.op('toggle', value='settingsShortcutFilter:' + text)
        d.wait(0.3)
        d.shot('shortcut-groups-' + suffix, target='settings')


@scenario('settings-shortcut-controls', 'settings')
def settings_shortcut_controls(d):
    """Check the unfiltered shortcut recorder, toolbar and localized guidance."""
    d.op('toggle', value='settings:shortcuts')
    d.wait_settings()
    d.shot('keymap-controls', target='settings')
    d.op('appearance', value='dark')
    d.op('toggle', value='language:zh-Hans')
    d.wait(0.4)
    d.shot('keymap-controls-zh', target='settings')


@scenario('settings-shortcut-filter', 'settings')
def settings_shortcut_filter(d):
    """Check root-scope filtering, selection and marked text in the shortcut editor."""
    d.op('toggle', value='settings:shortcuts')
    d.wait_settings()
    for action, suffix in [('Root', 'root'), ('Selection', 'selection'), ('Composition', 'ime')]:
        d.op('toggle', value='settingsShortcut' + action)
        d.wait(0.3)
        d.shot('keymap-root' if suffix == 'root' else 'settings-shortcuts-' + suffix, target='settings')


@scenario('settings-search-editing', 'settings')
def settings_search_editing(d):
    """Capture partial selections, horizontal scrolling and marked text in Settings."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    original = d.window()['settingsWindow']['id']
    for suffix, query, selection in [
        ('range', 'font spacing', 'spacing'),
        ('drag', 'font spacing', 'font'),
        ('long', '0123456789 abcdefghijklmnopqrstuvwxyz 字体', 'end'),
        ('preedit', '0123456789 abcdefghijklmnopqrstuvwxyz 字体', 'marked'),
        ('resumed', 'font spacing', 'end'),
    ]:
        d.op('toggle', value='settingsSearch:' + query)
        d.wait(0.3)
        d.op('toggle', value='settingsSearchSelection:' + selection)
        # Keep the selection and marked range through a normal blink interval.
        # The Windows navigation fixture also checks timer cancellation.
        d.wait(0.7 if selection in ('spacing', 'marked') else 0.2)
        d.expect(lambda w: w['settingsWindow']['id'] == original and w['settingsWindow']['key']
                 and w['settingsWindow']['searching'] and not w['settingsWindow']['hasSheet'],
                 f'search field remains active during {suffix}')
        d.shot('settings-search-' + suffix, target='settings')


@scenario('settings-keyboard', 'settings')
def terminal_keyboard_and_links(d):
    """Keep keyboard, live resizing and link policy changes visible in Terminal settings."""
    def section(name, suffix=''):
        d.op('toggle', value='settingsTerminalSection:' + name)
        d.wait(0.4)
        d.shot('settings-' + name + suffix, target='settings')

    d.op('toggle', value='settings:terminal')
    d.wait_settings()
    section('keyboard')
    d.op('toggle', value='settings:close')
    d.palette('Hide Key Sequence Hints')
    d.palette('Disable Smooth Terminal Resizing')
    d.op('toggle', value='lookSetting:optionKey=leftSendsAlt')
    d.expect(lambda w: w['terminalInput']['optionKey'] == 'leftSendsAlt'
             and not w['terminalInput']['showKeySequenceHints'] and not w['smoothTerminalResizing'],
             'terminal keyboard and resize choices persist after closing settings')
    d.op('toggle', value='settings:terminal')
    d.wait_settings()
    section('keyboard', '-left')
    section('resizing', '-off')
    section('links')
    d.op('toggle', value='lookSetting:applicationLinks=neverOpen')
    d.expect(lambda w: w['terminalBehavior']['applicationLinks'] == 'neverOpen', 'block app links')
    section('links', '-never')
    d.op('toggle', value='settings:close')
    d.op('toggle', value='lookSetting:applicationLinks=askFirst')
    d.op('toggle', value='lookSetting:optionKey=automatic')
    d.palette('Show Key Sequence Hints')
    d.palette('Enable Smooth Terminal Resizing')


@scenario('insert-path-focus', 'interaction')
def insert_path_focus(d):
    """Insert Path gives its child panel keyboard focus, then returns it on dismissal."""
    d.expect(lambda w: w['key'] and w['active'], 'terminal window has focus')
    d.op('key', keyCode=34, text='i', modifiers=['control', 'command'])
    d.expect(lambda w: w['active'] and not w['key'] and not w['palette']['visible'],
             'path panel takes focus without opening the command palette')
    d.op('pointer', event='click', x=360, y=370)
    d.expect(lambda w: w['active'] and w['key'], 'return focus to the terminal window')
    d.op('key', keyCode=34, text='i', modifiers=['control', 'command'])
    d.expect(lambda w: not w['key'] and w['active'], 'one shortcut reopens the dismissed path panel')
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['key'] and w['tabStyle'] == 'left',
             'changing the tab placement dismisses the anchored path panel')
    d.op('tabStyle', value='above')
    d.op('key', keyCode=34, text='i', modifiers=['control', 'command'])
    d.expect(lambda w: not w['key'] and w['active'], 'open a new path panel after the layout change')
    # The Windows client repeats this with a server-backed directory
    # over WebSocket and checks the new tab's actual working directory.
    d.op('toggle', value='palettePage:goToDirectory')
    d.expect(lambda w: w['palette']['visible'] and w['palette']['subpage'] == 'Go to Directory',
             'Go to Directory replaces the insert panel without spawning a tab')
    d.key('escape')
    d.key('escape')
    d.expect(lambda w: w['active'] and w['key'] and not w['palette']['visible'] and len(w['tabs']) == 1,
             'dismiss the folder chooser and return to the original terminal')


@scenario('settings-path-browser', 'settings')
def settings_path_browser(d):
    """Verify the Terminal preference tracks both command palette actions."""
    def capture(suffix):
        d.op('toggle', value='settings:terminal')
        d.wait_settings()
        try:
            d.op('toggle', value='settingsTerminalSection:path-browser')
            d.wait(0.4)
            d.shot('settings-path-browser' + suffix, target='settings')
        finally:
            d.op('toggle', value='settings:close')

    d.expect(lambda w: w['localPreferences']['showRecentPaths'], 'show recent paths by default')
    capture('')
    d.palette('Hide Recently Used Paths')
    try:
        d.expect(lambda w: not w['localPreferences']['showRecentPaths'], 'hide recent paths')
        capture('-off')
    finally:
        d.palette('Show Recently Used Paths')
    d.expect(lambda w: w['localPreferences']['showRecentPaths'], 'restore recent paths')


@scenario('settings-titles', 'settings')
def terminal_titles_and_shell(d):
    """Compare generated titles, shell title overrides and inline command validation."""
    d.op('toggle', value='settings:terminal')
    d.wait_settings()

    def capture(name, section):
        d.op('toggle', value='settingsTerminalSection:' + section)
        d.wait(0.4)
        d.shot('settings-' + name, target='settings')

    d.expect(lambda w: w['terminalSession']['preferGeneratedTitles'], 'generated titles are the default')
    capture('titles', 'titles')
    d.op('toggle', value='lookSetting:preferGeneratedTitles=false')
    d.expect(lambda w: not w['terminalSession']['preferGeneratedTitles'], 'show shell titles')
    capture('titles-reported', 'titles')
    try:
        for sample, suffix, tail in [('unfinished', '-error', 'READY'), ('complete', '', 'READY"')]:
            d.op('toggle', value='lookSetting:shellSample=' + sample)
            d.expect(lambda w: w['terminalSession']['startupCommand'].endswith(tail), 'startup command ' + sample)
            capture('shell' + suffix, 'shell')
    finally:
        d.op('toggle', value='lookSetting:shellSample=empty')
        d.op('toggle', value='lookSetting:preferGeneratedTitles=true')
        d.op('toggle', value='settings:close')


@scenario('settings-cursor-blink', 'settings')
def settings_cursor_blink(d):
    """The interval editor appears only for Custom and disappears on returning to a preset."""
    d.op('toggle', value='settings:terminal')
    d.wait_settings()
    for ms, speed, capture in [(340, 'custom', True), (500, 'normal', False),
                               (250, 'fast', False), (500, 'normal', True)]:
        d.op('toggle', value=f'lookSetting:cursorBlink={ms}')
        d.expect(lambda w: w['terminalBehavior']['cursor']['blinkSpeed'] == speed
                 and w['terminalBehavior']['cursor']['blinkIntervalMilliseconds'] == ms,
                 f'cursor blink speed {speed}')
        d.op('toggle', value='settingsTerminalSection:cursor')
        d.wait(0.4)
        if capture:
            d.shot('settings-cursor-' + speed, target='settings')


@scenario('settings-type-styles', 'settings')
def terminal_type_styles(d):
    """Keep the bold message and italic timing independent at the same text color."""
    d.op('toggle', value='settings:terminal')
    d.wait_settings()
    for value, name in [('neither', 'neither'), ('boldOnly', 'bold'), ('italicOnly', 'italic'),
                        ('ifFontHasThem', 'available'), ('always', 'always')]:
        d.op('toggle', value='lookSetting:boldItalic=' + value)
        d.expect(lambda w: w['typography']['boldItalic'] == value, 'typography style ' + value)
        d.wait(0.25)
        d.shot('settings-type-' + name, target='settings')


@scenario('settings-terminal-14', 'settings')
def terminal_font_size(d):
    """Render the terminal typography preview and its font size control together."""
    typography = d.window()['typography']
    # The debug channel reports boldItalic but sets it through a separate operation.
    d.op('typography', typography={k: v for k, v in typography.items() if k != 'boldItalic'}, fontSize=14)
    d.op('toggle', value='settings:terminal')
    d.wait_settings()
    d.expect(lambda w: w['fontSize'] == 14 and w['typography'] == typography,
             'font size changes without changing the font family or spacing')
    d.shot('settings-terminal-14', target='settings')
    # Check the picker button, style indicator and stepper after the preview shrinks.
    d.op('typography', typography={k: v for k, v in typography.items() if k != 'boldItalic'}, fontSize=12)
    d.expect(lambda w: w['fontSize'] == 12 and w['typography'] == typography,
             'original family and style remain selected at 12 pt')
    d.wait(0.3)
    d.shot('settings-terminal-font-controls', target='settings')
    adjusted = {k: v for k, v in typography.items() if k != 'boldItalic'}
    adjusted.update(characterSpacing=2, characterSpacingUnit='pixels', lineHeightAdjustment=25)
    d.op('typography', typography=adjusted, fontSize=14)
    d.expect(lambda w: w['fontSize'] == 14 and w['typography']['lineHeightAdjustment'] == 25
             and w['typography']['characterSpacing'] == 2, 'spacing and line height applied together')
    d.wait(0.3)
    d.shot('settings-terminal-adjusted-grid', target='settings')
    adjusted['characterSpacing'] = 0
    d.op('typography', typography=adjusted, fontSize=14)
    d.expect(lambda w: w['fontSize'] == 14 and w['typography']['characterSpacing'] == 0
             and w['typography']['characterSpacingUnit'] == 'pixels'
             and w['typography']['lineHeightAdjustment'] == 25,
             'resetting spacing preserves the unit and line height')
    d.wait(0.3)
    d.shot('settings-terminal-spacing-reset', target='settings')


@scenario('settings-remoteHosts-chinese', 'settings', server=True)
def settings_relay_chinese(d):
    """Check the translated relay form before any host or token has been entered."""
    d.op('toggle', value='language:zh-Hans')
    d.expect(lambda w: w['palette']['language'] == 'zh-Hans', 'translated relay settings')
    d.op('toggle', value='settings:remoteHosts')
    d.wait_server_settings()
    d.expect(lambda w: not w['remoteHosts'] and not w['settingsWindow']['hasSheet'],
             'empty host list with relay controls visible')
    d.shot('settings-remoteHosts-chinese', target='settings')


@scenario('settings-remoteHosts-loopback', 'settings', server=True)
def settings_relay_directory(d):
    """Refresh sessions, then jump to Machines on the Relay on the scratch server."""
    # Windows visual_offline also checks a connected host, a manual disconnect
    # and a pending automatic retry using the same Refresh Sessions command.
    before = d.window()
    tabs = [tab['id'] for tab in before['tabs']]
    d.palette('Refresh Sessions')
    d.expect(lambda w: not w['palette']['visible'] and not w['remoteHosts']
             and w['selectedTab'] == before['selectedTab']
             and [tab['id'] for tab in w['tabs']] == tabs,
             'refresh preserves the current terminal and creates no sessions on an empty registry')
    d.op('toggle', value='settings:remoteHosts')
    d.wait_server_settings()
    current = d.window()['settingsWindow']['id']
    d.op('toggle', value='settingsServerDiscovery')
    d.expect(lambda w: w['settingsWindow']['id'] == current
             and w['settingsWindow']['page'] == 'remoteHosts'
             and w['serverSettings']['connected'] and not w['remoteHosts']
             and not w['settingsWindow']['hasSheet'],
             'automatic server discovery stays separate from saved hosts and opens no token sheet')
    # Re-enter while discovery is settling. Windows' directory-loading,
    # directory-refreshing and directory-unavailable fixtures additionally
    # exercise a delayed relay with and without previously loaded machines.
    d.op('toggle', value='settingsRelayDiscovery')
    d.op('toggle', value='settingsRelayDiscovery')
    d.expect(lambda w: w['settingsWindow']['id'] == current
             and w['serverSettings']['connected'] and w['serverSettings']['hasReadEverything']
             and w['settingsWindow']['page'] == 'remoteHosts'
             and not w['settingsWindow']['hasSheet'] and not w['settingsWindow']['searching']
             and not w['remoteHosts'],
             'relay navigation keeps the active settings page without opening a sheet or search')
    # The Windows apply-edit and apply-reply captures hold a relay save
    # open and edit the name before its reply, without using a live relay.
    d.wait(0.6)
    d.shot('settings-remoteHosts-loopback', target='settings')
    # A refresh must not redirect input to search. The Windows standalone
    # server-settings-editing companion also submits a bad port, tabs to Name
    # during a write, and commits marked text across the server reply.
    # It then reverts Name during a pending save and checks the acknowledged
    # name stays selected in that editor when the reply arrives.
    # The Windows --reconnect companion also restarts its isolated daemon,
    # restores a two-tab split manually after loss and automatically after
    # a confirmed restart without handoff. It also checks that a holder-backed
    # restart preserves the shell PID, screen and input with no extra tab.
    # A silent loss lets the desktop start the replacement, while an explicit
    # stop must leave the daemon down even with the terminal window open.
    # Windows tray_menu and service_job tests also cover the busy menu,
    # confirmation and cancellation, English and Chinese status strings
    # and registering a missing icon on the next poll.
    before_refresh = d.window()
    tabs_before_refresh = [tab['id'] for tab in before_refresh['tabs']]
    d.op('toggle', value='settings:remoteHosts')
    d.wait_server_settings()
    d.expect(lambda w: w['settingsWindow']['id'] == current
             and w['settingsWindow']['page'] == 'remoteHosts'
             and w['serverSettings']['connected'] and w['serverSettings']['hasReadEverything']
             and not w['remoteHosts'] and not w['settingsWindow']['searching'] and not w['settingsWindow']['hasSheet'],
             'returning to the active server keeps the remote hosts page unobstructed')
    d.expect(lambda w: [tab['id'] for tab in w['tabs']] == tabs_before_refresh
             and w['selectedTab'] == before_refresh['selectedTab'],
             'refreshing the server preserves the selected tab and cannot duplicate live tabs')
    # Status and warning labels reflow inside the same live settings page.
    for width in (300, 215):
        d.op('toggle', value=f'settingsSidebarWidth:{width}')
        d.expect(lambda w: w['settingsWindow']['id'] == current
                 and w['settingsWindow']['page'] == 'remoteHosts'
                 and abs(w['settingsWindow']['sidebarWidth'] - width) <= 1
                 and w['settingsWindow']['detailWidth'] >= 420
                 and not w['settingsWindow']['searching'] and not w['settingsWindow']['hasSheet']
                 and w['serverSettings']['connected'] and w['serverSettings']['hasReadEverything'],
                 f'live server status remains available at sidebar width {width}')
    # Read-only selections must not create a search or leave a focus trap.
    # Windows exercises actual masked-link and long address drags on this page.
    d.op('toggle', value='settings:integrations')
    d.wait_server_settings()
    d.op('toggle', value='settings:remoteHosts')
    d.wait_server_settings()
    d.expect(lambda w: w['settingsWindow']['id'] == current
             and w['settingsWindow']['page'] == 'remoteHosts'
             and not w['settingsWindow']['searching'] and not w['remoteHosts'],
             'return to the same remote hosts window after relay detail resizing')


@scenario('settings-host-connect-error', 'settings', server=True)
def settings_failed_host(d):
    """Terminal verifies a connection first. The helper can save offline hosts."""
    import socket
    d.op('toggle', value='settings:remoteHosts')
    d.wait_server_settings()
    d.expect(lambda w: not w['remoteHosts'], 'scratch registry starts empty')
    original_window = d.window()['settingsWindow']['id']
    # Reserve a loopback port without listening. No other process can accept the probe.
    with socket.socket() as reserved:
        reserved.bind(('127.0.0.1', 0))
        d.op('toggle', value=f'remoteHosts:probe:{reserved.getsockname()[1]}')
        d.expect(lambda w: w['serverSettings']['rejectedHostProbe'], 'connection refused', timeout=15)
    d.expect(lambda w: not w['remoteHosts'] and w['serverSettings']['connected']
             and w['serverSettings']['hasReadEverything']
             and w['settingsWindow']['id'] == original_window
             and w['settingsWindow']['page'] == 'remoteHosts'
             and not w['settingsWindow']['searching'],
             'failed Terminal probe keeps the current settings window and local configuration')
    # The Windows helper additionally simulates a denied local pipe in
    # exercise_connection and a server.info timeout in exercise_warning.
    # The Windows helper exercises rejected server.set_config writes in the
    # same window, including draft retention, readback and selectable errors.
    # See server_window::exercise_warning and server_network_controls.
    # The independent server form, including offline save and per-host permission
    # changes, is exercised against a disposable registry by server_window.rs.
    # The native Windows helper also exercises a late IME commit during
    # cancellation in server_window::exercise_connection.
    d.op('toggle', value='settings:close')
    d.expect(lambda w: not w['settingsWindow'], 'close the failed host editor')
    d.op('toggle', value='settings:remoteHosts')
    d.wait_server_settings()
    d.expect(lambda w: not w['settingsWindow']['hasSheet']
             and not w['settingsWindow']['searching'] and not w['remoteHosts']
             and w['serverSettings']['connected'] and w['serverSettings']['hasReadEverything'],
             'return to Remote Hosts with fresh settings and no leftover sheet, search or host')
    # The Windows companion also tests menu cancellation and removal with a
    # synthetic host in server_window::exercise_connection. The shared empty
    # state must remain usable when navigating away and back after dismissal.
    window = d.window()['settingsWindow']['id']
    for page in ('integrations', 'remoteHosts'):
        d.op('toggle', value=f'settings:{page}')
        d.wait_server_settings()
        d.expect(lambda w: w['settingsWindow']['id'] == window
                 and w['settingsWindow']['page'] == page
                 and w['serverSettings']['connected'] and w['serverSettings']['hasReadEverything']
                 and not w['settingsWindow']['hasSheet'] and not w['remoteHosts'],
                 f'connected settings without a stale host action or modal on {page}')


@scenario('web-shell-commands', 'palette', server=True)
def web_shell_commands(d):
    """Check both Web Shell command sets without opening a browser or writing the clipboard."""
    shared = {'Copy Web Shell URL', 'Web Shell Settings & QR Code…'}
    live = {'Copy Web Shell Link to Current Tab', 'Open Web Shell in Browser',
            'Rotate Web Shell URL', 'Disable Web Shell'}

    def commands(on):
        d.open_palette()
        d.set_query('Web Shell')
        expected = shared | (live if on else {'Enable Web Shell'})
        hidden = {'Enable Web Shell'} if on else live
        d.expect(lambda w: expected.issubset(w['palette']['rows']) and
                 hidden.isdisjoint(w['palette']['rows']), 'Web Shell command eligibility', timeout=15)
        d.shot('web-cmd-on' if on else 'web-cmd-off')
        d.close_palette()

    commands(False)
    d.palette('Copy Web Shell URL')
    d.wait_server_settings()
    d.shot('web-cmd-fallback', target='settings')
    d.op('toggle', value='settings:close')
    d.expect(lambda w: not w['settingsWindow'], 'return to terminal')
    try:
        d.palette('Enable Web Shell')
        commands(True)
        d.palette('Rotate Web Shell URL')
        d.palette('Web Shell Settings & QR Code…')
        d.wait_server_settings()
        d.expect(lambda w: w['serverSettings']['webShellReady'], 'link ready after rotation', timeout=15)
        d.op('toggle', value='settings:close')
        d.expect(lambda w: not w['settingsWindow'], 'close integrations')
        d.palette('Disable Web Shell')
        d.open_palette()
        d.set_query('Web Shell')
        d.expect(lambda w: 'Enable Web Shell' in w['palette']['rows'], 'Web Shell disabled', timeout=15)
        d.close_palette()
    finally:
        if not d.window()['settingsWindow']:
            d.op('toggle', value='settings:integrations')
            d.wait_server_settings()
        d.op('toggle', value='settingsWebShell:off')


@scenario('settings-web-enabled', 'settings', server=True)
def settings_web_shell(d):
    """Open the masked URL and the read-only relay status on an isolated server."""
    d.op('toggle', value='settings:integrations')
    d.wait_server_settings()
    d.expect(lambda w: not w['serverSettings']['webShellEnabled'], 'Web Shell starts off')
    try:
        d.op('toggle', value='settingsWebShell:on')
        d.expect(lambda w: w['serverSettings']['webShellEnabled'] and w['serverSettings']['webShellReady'],
                 'a permanent link becomes available', timeout=15)
        d.wait(0.5)
        d.shot('settings-web-enabled', target='settings')
        current = d.window()['settingsWindow']['id']
        d.op('appearance', value='dark')
        d.expect(lambda w: w['settingsWindow']['id'] == current
                 and w['settingsWindow']['page'] == 'integrations'
                 and w['serverSettings']['webShellReady'],
                 'the read-only Web Shell address stays available through appearance changes')
        d.wait(0.5)
        d.shot('settings-web-enabled-dark', target='settings')
        # In Windows the server-labels companion also drags over a three-line
        # pairing URL, then refreshes the relay with and without a text change.
        for page in ('remoteHosts', 'integrations'):
            d.op('toggle', value=f'settings:{page}')
            d.wait_server_settings()
            d.expect(lambda w: w['settingsWindow']['id'] == current
                     and w['settingsWindow']['page'] == page
                     and not w['settingsWindow']['hasSheet'],
                     f'keep the same settings window while visiting {page}')
        d.expect(lambda w: w['serverSettings']['webShellEnabled']
                 and w['serverSettings']['webShellReady'],
                 'the permanent link is still ready after returning from Remote Hosts')
        # The same card stays mounted while the server processes a change.
        # Windows also captures the pending and refused states via a delayed reply.
        d.op('toggle', value='settingsWebShell:off')
        d.expect(lambda w: w['settingsWindow']['id'] == current
                 and w['settingsWindow']['page'] == 'integrations'
                 and not w['serverSettings']['webShellEnabled'],
                 'disable Web Shell in place without replacing Integrations', timeout=15)
    finally:
        if d.window()['serverSettings']['webShellEnabled']:
            d.op('toggle', value='settingsWebShell:off')
            d.expect(lambda w: not w['serverSettings']['webShellEnabled'], 'Web Shell disabled again', timeout=15)


@scenario('settings-number-applied', 'settings')
def terminal_number_and_colors(d):
    """Check the preview at both size limits and palette locking with contrast disabled."""
    typography = {k: v for k, v in d.window()['typography'].items() if k != 'boldItalic'}
    d.op('toggle', value='settings:terminal')
    d.wait_settings()
    for size, suffix in ((14, 'applied'), (64, 'maximum'), (8, 'minimum'), (12, None)):
        d.op('typography', typography=typography, fontSize=size)
        d.expect(lambda w: w['fontSize'] == size, f'terminal preview at {size} pt')
        d.wait(0.35)
        if suffix:
            d.shot('settings-number-' + suffix, target='settings')

    def colors(suffix, force, p3):
        d.expect(lambda w: w['terminalColors']['forceThemePalette'] == force
                 and w['terminalColors']['useDisplayP3'] == p3
                 and not w['improveTextContrastPreference']
                 and w['effectiveTextContrast'] == force,
                 'palette override preserves the saved contrast preference')
        d.wait(0.4)
        d.shot('settings-colors-' + suffix, target='settings')

    d.op('toggle', value='lookSetting:textContrast=false')
    colors('contrast-off', False, False)
    d.op('toggle', value='lookSetting:forceThemePalette=true')
    colors('locked', True, False)
    d.op('toggle', value='lookSetting:forceThemePalette=false')
    d.op('toggle', value='lookSetting:useDisplayP3=true')
    colors('p3', False, True)
    d.op('appearance', value='dark')
    colors('dark', False, True)
    # Changing the terminal color space must not edit the underlying theme.
    d.op('appearance', value='light')
    d.op('toggle', value='lookSetting:useDisplayP3=false')
    d.expect(lambda w: not w['terminalColors']['useDisplayP3']
             and not w['terminalColors']['forceThemePalette']
             and not w['improveTextContrastPreference'],
             'restoring sRGB preserves the other color preferences')


@scenario('settings-interface-icon', 'settings')
def interface_icon(d):
    """Exercise the three artworks and the Dock and menu bar policies."""
    d.op('tabStyle', value='left')
    d.op('paneStyle', value='compact')
    d.op('animation', value='off')
    d.op('toggle', value='settings:interface')
    d.wait_settings()

    def check(suffix, icon, visibility):
        d.op('toggle', value='settingsAppIcon:' + icon)
        d.op('toggle', value='settingsAppIconVisibility:' + visibility)
        d.op('toggle', value='settingsInterfaceSection:app-icon')
        d.expect(lambda w: w['appIcon'] == icon and w['appIconVisibility'] == visibility,
                 'app icon selection' + suffix)
        d.wait(0.4)
        d.shot('settings-interface-icon' + suffix, target='settings')

    check('', 'dynamic', 'dockAndMenuBar')
    check('-bright', 'bright', 'dockAndMenuBar')
    check('-twilight', 'twilight', 'dockAndMenuBar')
    check('-taskbar', 'twilight', 'dock')
    check('-tray', 'twilight', 'menuBar')
    d.op('appearance', value='dark')
    check('-dark', 'dynamic', 'menuBar')
    d.op('appearance', value='light')
    d.op('toggle', value='language:zh-Hans')
    check('-zh', 'dynamic', 'menuBar')


@scenario('settings-interface-startup', 'settings')
def interface_startup(d):
    """Check the independent startup and last-window preferences in an isolated profile."""
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    d.op('toggle', value='settingsInterfaceSection:startup')

    def check(suffix, show, keep):
        d.expect(lambda w: w['showWindowOnLaunch'] == show and
                 w['keepRunningAfterLastWindowClosed'] == keep, 'startup preferences' + suffix)
        d.wait(0.4)
        d.shot('settings-interface-startup' + suffix, target='settings')

    check('', True, False)
    # Reverse the spring while the thumb is moving. The other row must stay off.
    d.op('toggle', value='settingsToggleShowWindowOnLaunch')
    d.expect(lambda w: not w['showWindowOnLaunch'], 'switch commits before animation settles')
    d.wait(0.05)
    d.op('toggle', value='settingsToggleShowWindowOnLaunch')
    d.expect(lambda w: w['showWindowOnLaunch'], 'reverse switch immediately')
    # Interrupt the return trip, then reverse again before the thumb settles.
    d.wait(0.04)
    d.op('toggle', value='settingsToggleShowWindowOnLaunch')
    d.expect(lambda w: not w['showWindowOnLaunch'] and not w['keepRunningAfterLastWindowClosed'],
             'rapid changes affect only the pressed row')
    d.wait(0.04)
    d.op('toggle', value='settingsToggleShowWindowOnLaunch')
    check('-reversed', True, False)
    d.op('toggle', value='settingsToggleShowWindowOnLaunch')
    check('-hidden', False, False)
    d.op('toggle', value='settingsToggleKeepRunning')
    check('-keep', False, True)
    d.op('toggle', value='settingsToggleShowWindowOnLaunch')
    check('-both', True, True)
    d.op('toggle', value='settingsToggleShowWindowOnLaunch')
    d.op('toggle', value='language:zh-Hans')
    check('-zh', False, True)
    d.op('toggle', value='language:en')
    d.op('appearance', value='dark')
    check('-dark', False, True)


@scenario('settings-interface-controls', 'settings')
def interface_sections(d):
    """Window, sidebar gestures, pane styles and motion in the lower Interface form."""
    d.op('tabStyle', value='left')
    d.op('animation', value='snappy')
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    d.op('toggle', value='settingsInterfaceSection:window')
    d.wait(0.4)
    d.shot('settings-interface-window', target='settings')
    d.op('paneStyle', value='compact')
    d.op('toggle', value='settingsInterfaceSection:panes')
    d.expect(lambda w: w['paneStyle'] == 'compact', 'compact pane style selected')
    d.wait(0.4)
    d.shot('settings-interface-panes', target='settings')
    d.op('animation', value='off')
    d.expect(lambda w: w['animation'] == 'off', 'animation disabled')
    d.shot('settings-interface-motion', target='settings')
    d.op('toggle', value='language:zh-Hans')
    d.expect(lambda w: w['palette']['language'] == 'zh-Hans', 'translated interface sections')
    d.wait(0.4)
    d.shot('settings-interface-zh', target='settings')


@scenario('settings-interface-glass', 'settings')
def glass_interface(d):
    """Show the additional pane glass switch with theme tint disabled."""
    appearance = dict(format='fugue-interface-appearance-v1', style='glass',
                      tintWithTheme=False, paneGlass=True)
    d.op('interface', interface=appearance)
    d.op('toggle', value='settings:interface')
    d.wait_settings()
    d.expect(lambda w: w['interfaceAppearance'] == appearance, 'untinted glass with glass panes')
    d.shot('settings-interface-glass', target='settings')


@scenario('settings-themes-dark', 'settings')
def dark_theme_picker(d):
    """Choose a light theme independently while dark mode stays active."""
    d.op('appearance', value='dark')
    d.op('theme', themes=dict(format='fugue-theme-selection-v1', light='merino-light',
                              dark='merino-dark', lightExtendedPalette=False, darkExtendedPalette=True))
    d.op('toggle', value='settings:themes')
    d.wait_settings()
    d.expect(lambda w: w['dark'] and w['themeID'] == 'merino-dark'
             and w['themes']['light'] == 'merino-light' and not w['themes']['lightExtendedPalette']
             and w['themes']['darkExtendedPalette'], 'independent light and dark theme selections')
    d.shot('settings-themes-dark', target='settings')



@scenario('settings-feishu-topic-routing', 'settings')
def settings_feishu_topic_routing(d):
    """Settings › Integrations › Feishu › Topic Routing compact card and popup management sheet."""
    d.op('toggle', value='feishuTopicRoutingPreview')
    d.expect(
        lambda w: w.get('feishuTopicRouting', {}).get('defaultGroupID') == 'oc_preview_dispatch'
        and w['feishuTopicRouting']['routedTabs'] == 1
        and w['feishuTopicRouting']['flatTabs'] == 1,
        'preview session default group, inherited routed tab, and flat-bound tab loaded'
    )
    d.op('toggle', value='settings:integrations:topic-routing')
    d.wait_settings()
    original = d.window()['settingsWindow']['id']
    d.expect(lambda w: w['settingsWindow']['page'] == 'integrations' and not w['settingsWindow']['hasSheet'],
             'the routing card belongs to Integrations')
    d.shot('settings-feishu-topic-routing-card', target='settings')
    d.op('toggle', value='settings:integrations:topic-routing-sheet')
    d.expect(lambda w: w.get('feishuTopicRouting', {}).get('sheetVisible') is True, 'topic routing sheet open')
    d.wait(0.4)
    d.shot('settings-feishu-topic-routing-sheet', target='settingsSheet')
    d.op('appearance', value='dark')
    d.expect(lambda w: w['dark'] is True, 'dark appearance')
    d.wait(0.3)
    d.shot('settings-feishu-topic-routing-sheet-dark', target='settingsSheet')
    d.expect(lambda w: w['settingsWindow']['id'] == original
             and w['feishuTopicRouting']['sheetVisible']
             and w['feishuTopicRouting']['routedTabs'] == 1
             and w['feishuTopicRouting']['flatTabs'] == 1,
             'changing appearance keeps routing and flat bindings in the same sheet')


@scenario('language-chinese', 'settings')
def language_chinese(d):
    """Settings › Interface › Language: Simplified Chinese in Settings and the palette, search in either language."""
    d.op('toggle', value='language:zh-Hans')
    d.expect(lambda w: w['palette']['language'] == 'zh-Hans', 'language set')
    d.op('toggle', value='settings:terminal')
    d.wait_settings()
    d.shot('language-chinese-settings', target='settings')
    settings_id = d.window()['settingsWindow']['id']
    d.op('toggle', value='settingsSearch:字体')
    d.expect(lambda w: w['settingsWindow']['searching'], 'search for fonts in Chinese')
    history = d.window()['settingsWindow']
    for language in ('en', 'zh-Hans'):
        d.op('toggle', value='language:' + language)
        d.expect(lambda w: w['palette']['language'] == language
                 and w['settingsWindow']['id'] == settings_id
                 and w['settingsWindow']['searching']
                 and all(w['settingsWindow'][key] == history[key] for key in ('canGoBack', 'canGoForward')),
                 'changing language preserves settings search and history')
    d.op('toggle', value='settings:close')
    d.open_palette()
    d.type('拆分')
    d.expect(lambda w: w['palette']['rows'][:2] == ['Split Pane Left', 'Split Pane Right'], 'Chinese query finds Split Pane')
    d.expect(lambda w: w['palette']['displayedRows'][:2] == ['向左拆分窗格', '向右拆分窗格'], 'rows shown in Chinese')
    d.set_query('split right')
    d.expect(lambda w: w['palette']['rows'][:1] == ['Split Pane Right'], 'English query still works')
    d.shot('language-chinese-palette')
    d.set_query('语言')
    d.expect(lambda w: w['palette']['rows'][:1] == ['Change Language'], 'the palette offers the language setting')
    d.close_palette()
    d.op('toggle', value='language:en')
    d.open_palette()
    d.type('split right')
    d.expect(lambda w: w['palette']['displayedRows'][:1] == ['Split Pane Right'], 'back to English at once')


@scenario('server-inline-images', 'interaction', server=True)
def server_inline_images(d):
    """Image placement belongs to its PTY through a split and a focus change."""
    d.cd_fixture()
    d.type(INLINE_IMAGES_COMMAND)
    state = d.expect(lambda w: any(p.get('imagePlacements') == 2 for p in w['panes']),
                     'a server terminal displays both images')
    original = next(p['id'] for p in state['panes'] if p.get('imagePlacements') == 2)
    d.op('split', axis='columns')
    state = d.expect(lambda w: len(w['panes']) == 2 and
                     all(p.get('imagePlacements') == (2 if p['id'] == original else 0)
                         for p in w['panes']), 'the new shell has no inherited placements')
    other = next(p['id'] for p in state['panes'] if p['id'] != original)
    d.op('focus', pane=other)
    d.type("printf 'second-%s\\n' 42\n")
    d.expect(lambda w: any(p['id'] == other and 'second-42' in json.dumps(p) for p in w['panes']),
             'input reaches the second shell')
    d.op('focus', pane=original)
    d.type("printf '\\033_Ga=d,d=I,i=1,q=2\\033\\\\first-%s\\n' 63\n")
    d.expect(lambda w: any(p['id'] == original and p.get('imagePlacements') == 1
                           and 'first-63' in json.dumps(p) for p in w['panes']),
             'the original shell receives input and deletes only one image')


@scenario('terminal-cell-graphics', 'interaction')
def terminal_cell_graphics(d):
    '''Exercise cell-sized graphics, concealed ink and a same-position redraw.'''
    blocks = ''.join(chr(cp) for cp in range(0x2580, 0x25a0))
    separators = ''.join(chr(cp) for cp in [*range(0xe0b0, 0xe0c0), 0xe0d2, 0xe0d4])
    scene = (r'\033[?25l\033[0m\033[2J\033[H\033[38;2;255;255;255;48;2;0;0;0m'
             + blocks + r'\r\n' + separators + r'\r\n' + '█' * 16
             + r'\r\n\033[4:3m        \033[24;9m        \033[29m\r\n'
             + r'\033[8mhide界█' + chr(0xe0b0) + r'\033[28m█\r\n'
             + r'\033[7m▀▄▌▐\033[27m\r\n\033[38;2;32;32;32m████████\033[0m')
    d.op('renderProbe', value='send', text="printf '" + scene + "'\r")
    d.expect(lambda w: blocks in w['panes'][0]['viewport'] and '█' * 16 in w['panes'][0]['viewport'],
             'block elements and dividers reached the visible grid')
    d.op('renderProbe', value='send', text="printf '\\033[3;1H" + '▄' * 16 + "\\033[?25h\\n'\r")
    d.expect(lambda w: '▄' * 16 in w['panes'][0]['viewport'] and '█' * 16 not in w['panes'][0]['viewport'],
             'an in-place update replaced the full blocks')
    icons = '\uf07b\uf126\uf120\uf17c\uf013\uf023\U000f0004\U000f0028'
    spaced = ' '.join(icons) + ' '
    d.op('renderProbe', value='send',
         text="printf '\\033[2J\\033[H" + spaced + "\\r\\n" + icons + "\\n'\r")
    d.expect(lambda w: icons in w['panes'][0]['viewport'] and spaced.rstrip() in w['panes'][0]['viewport'],
             'private-use icons kept their cell positions with and without trailing room')


@scenario('inline-images', 'appearance')
def inline_images(d):
    """Kitty graphics images: a still image above the text and a strip under a line of text."""
    d.cd_fixture()
    d.type(INLINE_IMAGES_COMMAND)
    d.expect(lambda w: any(p.get('imagePlacements') == 2 for p in w['panes']), 'two image placements on screen')
    d.wait(0.3)
    d.shot('inline-images')
    pane_id = next(p['id'] for p in d.window()['panes'] if p.get('imagePlacements') == 2)
    def animation(playing):
        d.expect(lambda w: any(p['id'] == pane_id and p.get('imageAnimationScheduled') is playing
                               for p in w['panes']), f'inline animation scheduled = {playing}')

    animation(False)
    d.type("printf '\\033_Ga=f,f=24,s=2,v=2,i=1,z=40,q=2;/wD//wD//wD//wD/\\033\\\\"
           "\\033_Ga=a,i=1,r=1,z=40,s=3,v=1,q=2\\033\\\\'\n")
    animation(True)
    d.type("printf '\\033_Ga=a,i=1,s=1,c=1,q=2\\033\\\\'\n")
    animation(False)
    # Editing a single pixel at the far corner must preserve both placements.
    # The Windows cursor-inline captures also check the outermost texels.
    d.type("printf '\\033_Ga=f,f=24,s=1,v=1,i=1,r=1,x=1,y=1,q=2;AP//\\033\\\\corner-%s\\n' 17\n")
    d.expect(lambda w: any(p['id'] == pane_id and p.get('imagePlacements') == 2
                           and 'corner-17' in json.dumps(p) for p in w['panes']),
             'the corner update keeps both images and accepts subsequent text')
    animation(False)
    for image_id, remaining in ((1, 1), (2, 0)):
        d.type(f"printf '\\033_Ga=d,d=I,i={image_id},q=2\\033\\\\'\n")
        d.expect(lambda w: any(p['id'] == pane_id and p.get('imagePlacements') == remaining
                               for p in w['panes']),
                 f'deleting image {image_id} leaves {remaining} placements')


@scenario('catch-up-server-waiting', 'appearance')
def catch_up_server_waiting(d):
    """The capsule a Fugue Server update shows once it has waited a minute for agents mid-turn:
    the terminals keep running, one Restart Now button, and it can be dismissed."""
    d.op('toggle', value='catchUpServerWaiting')
    d.expect(lambda w: w['catchUpNotice'] == 'serverUpdateWaiting', 'server update waiting notice shown')
    d.shot('catch-up-server-waiting')
    d.op('toggle', value='catchUpServerWaiting')
    d.expect(lambda w: w['catchUpNotice'] == '', 'notice gone')


@scenario('settings-agent-commands', 'settings', server=True)
def settings_agent_commands(d):
    """Settings › Integrations › Agent Commands with nothing registered, on a scratch server: what
    it is for and the button to add one."""
    d.op('toggle', value='settings:integrations:agent-commands')
    d.wait_server_settings()
    d.shot('settings-agent-commands', target='settings')
