---
name: fugue-full-regression
description: Fugue's full regression for refactors and releases, separate from everyday targeted tests. It runs every swift test class plus UI, appearance and interaction scenarios with visual baselines. Use before and after a refactor, before a release, when asked for a full or complete regression (全量回归, 完整回归测试), or when adding a scenario or updating a baseline. Do not use for everyday changes.
---

# Fugue full regression

Everyday changes use targeted tests only (see `AGENTS.md` › Testing). This suite is the
heavier check for refactors and releases: it should catch any change to what Fugue shows or
how it reacts, not only the behaviour the unit tests name.

## What it covers

1. **Units:** the whole `swift test` suite.
   - About 9 minutes.
   - Some tests open real windows and post events, and a few need the foreground
     (`FloatingPaneTests` drag).
   - When the foreground is unavailable, `FUGUE_BACKGROUND_FIXTURE=1` runs those through
     their handlers instead. Say so in the report.
2. **Scenarios** (`apps/macos/Tests/Regression/scenarios.py`): about 5 minutes. Each one:
   - runs in a fresh FugueDebug instance, with isolated preferences, the fixture shell, a
     1280×800 window, light appearance, animation off, a steady cursor, the session named
     "regression" and the cwd `/tmp/fugue-regression/home`;
   - asserts on the app's debug `state` (panes, tabs, palette page and rows, preferences);
   - compares real window captures with `apps/macos/Tests/Regression/baselines/*.png`.

   Areas:
   - `appearance`: light and dark, tab styles, sidebar, pane styles and headers, theme.
   - `interaction`: split, close, zoom, float, tabs, activity, session switcher, find.
   - `palette`: root list, search ranking and highlighting, every kind of page, typed values,
     Go to Directory, renames.
   - `settings`: every Settings page, and Interface in dark.

   List them with `python3 scripts/full-regression.py --list`.

## Running it

```sh
python3 scripts/full-regression.py                    # everything; exit code 0 only if all pass
python3 scripts/full-regression.py --skip-units       # scenarios only
python3 scripts/full-regression.py --area palette     # one area; --only NAME for single scenarios
python3 scripts/full-regression.py --no-build         # reuse .cache/debug/FugueDebug.app
python3 scripts/full-regression.py --skip-scenarios --units-filter "ClassA|ClassB"   # check the runner only
```

A run with `--units-filter` is not a full regression; the report says so.

- Leave the machine alone while it runs. The scenarios bring debug windows to the front.
- Screenshots are real window captures, so the terminal running the suite needs Screen
  Recording access.
- Input goes only through the debug channel, never through global synthetic keystrokes.
- A run never touches the user's Fugue, even from a shell inside a Fugue tab:
  - every debug instance and the `swift test` run start without the shell's `FUGUE_*`
    variables (`isolated_environment`);
  - each instance gets its own preferences, debug socket and state folder (`/tmp/fgreg-*`), and
    runs local terminals (`FUGUE_USE_LOCAL_PTY=1`);
  - a scenario registered with `server=True` instead starts a scratch fugue-server in its state
    folder (sockets there too, no menu bar helper: `FUGUE_NO_MENU_BAR_HELPER=1`); the runner
    stops it and deletes the folder after the scenario. Settings › Integrations, Scheduled
    Tasks and Remote Hosts use this: the server keeps those settings, and a fresh one draws
    them the same every run. That server is told a made-up machine name (`MACHINE_NAME`), so
    that no picture shows the name of the machine it was recorded on.

### Reading the report

The report goes to `reports/full-regression/<timestamp>/`:
- `summary.md`: units and the scenario table;
- `results.json`;
- `actual/`: every screenshot;
- `diff/`: baseline | actual | changed pixels in red, for each failed shot.

The pass rules:
- A shot passes while at most 400 pixels change by more than 24 per channel. The text
  insertion point fits inside that; a moved row or a recoloured control does not.
- A failed assertion names what was expected and shows the palette state at the time.
- Launch and preparation are retried once (`retriedPreparation`); scenario steps never are.

For each failure, decide whether it is a regression or an intended change:
- **A regression:** fix the code.
- **An intended change:** follow "Updating baselines" below.

Never re-record a baseline to make a failure go away without looking at its diff.

## Updating baselines

After an intended visual change:

```sh
python3 scripts/full-regression.py --skip-units --record --only NAME [--only NAME…]
```

- Look at the new images in `apps/macos/Tests/Regression/baselines/`. They are published: nothing in them may
  identify you or your machine.
- Run the suite again without `--record` to confirm it passes.
- Name the re-recorded baselines and the reason in the change report and the commit body.

Baselines depend on the machine: fonts, display scale and macOS version.
- `baselines/manifest.json` records where they were made, and the report warns when the
  current machine differs.
- On a new machine, record the whole set from a known-good build first, then compare.

## Adding a scenario

Add one when a feature changes what Fugue shows or how it reacts. Follow the pattern in
`apps/macos/Tests/Regression/scenarios.py`:

```python
@scenario('palette-example', 'palette')
def palette_example(d):
    """One line on what this protects."""
    d.palette('Change Theme')                     # ⇧⌘P, set the query, ↩ on the first row
    d.expect(lambda w: w['palette']['subpage'] == 'Theme', 'theme page')
    d.shot('palette-example')                     # compared with baselines/palette-example.png
```

The driver (`scripts/full-regression.py`, class `Driver`) provides:
- **Debug operations:** `op(name, **fields)` (see `python3 scripts/fugue-debug.py schema`).
- **Keys:** `key(name, modifiers)`, with names from `scenarios.KEY`.
- **Typing:** `type(text)` into the focused field or terminal.
- **Palette:** `open_palette()`, `set_query(text)`, `palette(command)`, `close_palette()`.
- **Fixtures:** `cd_fixture()`, a folder with `alpha`, `beta` and `gamma`.
- **Settings:** `op('toggle', value='settings:<page>')`, `wait_settings()` (or
  `wait_server_settings()` for a page the server keeps, in a `server=True` scenario: it waits
  until the page has read the scratch server's settings), and `shot(name, target='settings')`.
- **Checks:** `expect(predicate, description)`, which polls `state`.
- **Screenshots:** `shot(name)`, which first waits for every terminal to settle.

Rules:
- Start from the prepared instance; never rely on another scenario.
- Assert on state before taking a screenshot.
- Keep content deterministic: no clocks, random names, network, or the user's files.
- Record the new baseline with `--record --only NAME`, then run it again without `--record`.

If `state` lacks what you need to assert on, add a field to `snapshot` in
`apps/macos/Sources/Terminal/DebugControl.swift`. For example, `palette.subpage` and `palette.rows` came
from `WorkspaceModel.paletteRenderedRows`.

## Not covered

Run these separately when the refactor touches them, and say so in the report:
- **Real pointer hover and drag, and system dark mode:** use `scripts/fugue-debug.py ui-smoke`
  and `os-drag-smoke`, and the native scripts in `apps/macos/Tests/DebugChannel/`. Their health is not
  tracked by this suite.
- **Release packaging and the Dock icon:** run `sh scripts/build.sh`, then launch
  `dist/Fugue.app`.

## Reporting

State:
- which layers ran: units, and which scenario areas;
- the pass and fail counts;
- every failure and whether it was judged a regression or an intended change;
- any re-recorded baselines and why;
- anything skipped, such as background mode or areas not run.
