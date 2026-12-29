# `fugue-server` integration test conventions

## macOS TCC isolation for responsibility-disclaimed test processes

Any test process that disclaims macOS TCC responsibility (`disclaim_responsibility: true`,
`responsibility_spawnattrs_setdisclaim`, a binary inside `<Name>.app/Contents/MacOS/`, or a
binary beside a sibling `Fugue Host`) is evaluated by `tccd` under its own ad-hoc executable path
instead of inheriting the test runner's existing TCC grants. If that process reads anything inside
a TCC-protected folder (`~/Documents`, `~/Desktop`, `~/Downloads`, etc.) — including via a
build-time `LC_RPATH` to `.cache/ghostty-vt/lib`, an inherited repo `cwd`, or user shell startup
files — macOS pops an interactive folder-permission prompt on every test run.

Rules for tests that spawn disclaimed processes:

1. **Do not disclaim unless the test specifically verifies disclaim/bundled behavior.**
   Standalone `target/debug/fugue-server` binaries outside `.app` with no sibling `Fugue Host`
   already keep caller responsibility via `should_disclaim_responsibility`.
2. **Stage self-contained binaries under `/tmp`.**
   Use `holder_support::stage_isolated_server` so `libghostty-vt.dylib` is copied into
   `../Frameworks/`, every build-time non-`@` `LC_RPATH` entry is stripped with
   `install_name_tool -delete_rpath`, and the Mach-O binary is ad-hoc re-signed.
3. **Isolate `cwd`, environment, and child commands.**
   Use `holder_support::configure_isolated_command` / `holder_support::isolated_env` so `cwd`,
   `HOME`, `ZDOTDIR`, and `PWD` point into the `/tmp` scratch directory, `PATH` is `/usr/bin:/bin`,
   `SHELL` is `/bin/sh`, `TMPDIR` is `/tmp`, `FUGUE_REMOTES_FILE` is `none`, and spawned terminal
   commands are system binaries (e.g. `/bin/cat`, `/bin/sleep`, `/bin/sh`) running in `/tmp`.
