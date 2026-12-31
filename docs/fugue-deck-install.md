# Fugue, Fugue Agents and fugue-server: how they fit and how they install

Fugue Agents was called Fugue Deck before. Its code, bundle identifier (`dev.fugue.deck`),
executable (`FugueDeck`), settings keys and sockets keep the old internal name.

## One install, four programs

Everything ships inside one bundle, `Fugue.app`, and is updated as one version:

| Program | Where | Role |
| --- | --- | --- |
| Fugue (terminal) | `Fugue.app/Contents/MacOS/Fugue` | Terminal windows, menu bar item, Sparkle updates, settings. |
| Fugue Server | `Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Server` | Runs the menu, settings, terminal state and scrollback, HTTP service, relay tunnel and Feishu bot. The public link `Contents/Helpers/fugue-server` starts this executable. |
| Fugue Host | `Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Host` | Keeps PTYs and hosted Codex and TRAE app-servers alive across a server restart. |
| Fugue Agents | `Fugue.app/Contents/Applications/Fugue Agents.app` (`Fugue Deck.app` before the rename) | Agent-centric front end. Talks to the server (`server.sock`), to Fugue's control socket, to Codex/TRAE app-servers, and reads agents' logs. |
| Launcher | `Fugue.app/Contents/Helpers/Fugue Agents Launcher.app`, installed as `/Applications/Fugue Agents.app` (before the rename: `Fugue Deck Launcher.app`, `/Applications/Fugue Deck.app`) | Opens the embedded Fugue Agents and quits. It exists only so Fugue Agents has an icon in Applications, Launchpad and Spotlight. |
| Headless updater | `Fugue.app/Contents/Helpers/FugueUpdater` | One Sparkle update cycle for the bundle it sits in, without any window. The "Fugue Server" menu bar helper runs it while the terminal app is closed. |

Fugue Agents is not installed or updated on its own. Shipping it as a second full app would let
it, the terminal and the server drift apart in version. They share the server protocol, the control
socket protocol and the state directory, so drift would be hard to diagnose.

## Who starts the server, and what survives what

- **Start.** Fugue starts the server at launch if nothing answers on `server.sock`
  (`FugueServerRuntime.bootstrapIfAvailable`, then `connectOrLaunch`). Fugue Agents does the same
  (`DeckLocalServer.ensureRunning`). Whichever app opens first starts it. The server runs detached
  (`nohup … &`) with its sockets in `/tmp/fugue-<uid>`, so no app owns it. Its lock there
  (`server.lock`) prevents a second copy when both apps start at once. Its settings are kept in
  `~/Library/Application Support/Fugue/server` (see "Where the server keeps its files" in
  `docs/rust-server-architecture.md`).
- **Quitting Fugue or Fugue Agents** leaves the server and every terminal running. The next launch of
  either app reattaches.
- **Stopping the server** (menu: Stop Server, logout, a reboot) ends every terminal.
- **Restarting the server** keeps the terminals running when they run in PTY holders (macOS,
  servers with `pty_holders.v1` and `server.info.pty_holders.terminals_survive_restart`): the
  server hands them to the next server (`server.restart {keep_terminals: true}`), which runs them
  with the same session, window and block ids. The apps then reattach in place: no relaunch, no
  session restore, no question first. A crash leaves them to the next server too. Against a server
  without holders (an older build, `FUGUE_PTY_HOLDERS=0`, or one with a terminal started outside a
  holder) a restart ends every terminal, as before; see "Restarting the server" below.
- **Updating.** Sparkle replaces `Fugue.app` as a whole, so the new Fugue Agents, helper, server binary
  and launcher arrive together. Running processes keep the code they started with, and each
  program catches up on its own: see "After an update" below.
- **Updating while the terminal app is closed.** Only the terminal app runs Sparkle, so an
  install whose terminal is never opened (Fugue Agents alone, or the server for a phone) would never
  update. The "Fugue Server" menu bar helper covers that: 5 minutes after it starts and every
  3 hours after, while the terminal app is not running, it runs `FugueUpdater --app <Fugue.app>`
  (`HelperUpdateChecker`, `apps/macos/Sources/FugueUpdater`). That uses the terminal's feed, channel, key
  and "Automatic updates" setting (`FugueUpdateKit`): "Notify" only reports the update, which
  the helper's menu can then offer; the other two download, verify and replace the bundle,
  relaunching nothing. It backs out whenever the terminal app is running, never runs twice at
  once for one install, shares Sparkle's 6 hour check interval with the terminal, and prints
  one JSON line with the outcome (`HeadlessUpdateOutcome`). A build without a feed answers
  "not configured".
- **Launcher after an update.** Users who got Fugue Agents through Sparkle never saw the DMG.
  The Terminal app, the "Fugue Server" menu bar helper and Fugue Agents each copy the bundled
  launcher into the Applications folder the install runs from, 3 s after they start, since any of
  them may be the first program to run after an update (`DeckLauncherInstaller` in
  FugueServerSettingsKit, which the move to Applications below uses too), with these rules:
  - only when `Fugue.app` is in a folder named `Applications`, not translocated, and carries
    Fugue Agents (under either name);
  - it never touches a `Fugue Agents.app` or a `Fugue Deck.app` with another bundle identifier,
    such as a standalone Deck;
  - it replaces its own launcher only when the bundled one has a higher
    `FugueDeckLauncherRevision` (3 since the rename);
  - once the launcher has been in a folder, Fugue remembers that (`FugueDeckLauncherSeenIn` in the
    Terminal app's preferences, whichever program writes it), and if the user deletes it, Fugue
    does not put it back;
  - **the rename.** The launcher an older Fugue installed, `/Applications/Fugue Deck.app`, opens
    `Contents/Applications/Fugue Deck.app`, which the updated install no longer has. When that
    bundle has the launcher's identifier (`dev.fugue.deck.launcher`, or `<parent>.deck.launcher`
    for QA and dev builds), the current launcher is put in place as `Fugue Agents.app` (unless an
    up-to-date one is already there) and the old one is moved to the Trash (deleted if the Trash
    cannot take it). This happens whether or not the folder was noted before, and notes it. A
    launcher the user deleted is not put back under either name. Nothing moves when someone
    else's `Fugue Agents.app` is in the way;
  - each run holds an exclusive `flock` on the Applications folder itself (no file is written for
    it), so two programs starting at once take turns: the first does the work, the second finds
    it done.

## After an update

The server reports the build it runs (`server.info`: `build`, `revision`, `executable`), and
every bundle's `Info.plist` on disk says what is installed, so each program can tell that it, or
the server, is older than the install around it (`ServerFreshness`, `RunningBuild`,
`ReplacedBundleWatch` in FugueServerSettingsKit). Reopening Fugue Agents leaves every terminal running. The menu updates with the server because
terminals live in the server. Restarting a server whose terminals run in PTY holders ends nothing
either (they keep running in the next server), so that is done silently, but only once no agent is
in the middle of a turn (`server.busy_terminals` lists none working or waiting on the user; a reply
nobody has seen does not count). Whether a Codex or TRAE turn in flight survives its client
reconnecting through the hosted app-server is not verified, so an unattended update waits for it,
without a notice or a question, and asks again on its usual cadence; a server that cannot say waits
too. Restarting any other server ends every terminal, so that is done silently only when it runs
none; the table's "without holders" parts describe that case. A restart the user asks for (Restart
Server, Update Server…, Update Fugue Server… in the Terminal's app menu and Fugue Agents') goes at once.

| Who | Its own bundle was replaced | The server is older than the install |
| --- | --- | --- |
| Fugue (terminal) | Sparkle relaunches it. Replaced some other way (dragged over, another updater), a notice offers "Relaunch Now"; with "Install when Idle" it relaunches by itself when not in use. Relaunching ends no terminal. | While it runs, it decides when the server restarts (`InstallCatchUp.swift`). Terminals in PTY holders: without a word or a notice, whatever the update setting, as soon as no agent is mid-turn (checked again at each `server.info` poll and every 5 s while it waits; at launch, an agent mid-turn leaves it to that); the windows reattach in place. Update Fugue Server… in its menu goes at once. Without holders it keeps the sessions instead (saves them, stops the server, reopens itself on the install's server and restores them): at once when the server runs no terminal; in the launch after an update relaunch when nothing would be lost for good; otherwise when idle with "Install when Idle", or when the user says so in its notice or menu (Update Fugue Server…). A server restarted by something else (the helper, Fugue Agents, a crash): the windows reattach in place to the terminals the next server took over; only sessions it does not run (and every session of a server without holders) bring the Terminal back with its sessions. The helper and Fugue Agents leave all this to it. |
| Fugue Server (helper) | The integrated menu restarts with the server. Quit hides the icon while the server keeps running. Stop opens a menu with `--after-update` so the server stays stopped until Start. Only a standalone menu reopens independently after an update. | No Terminal app running, and no terminal at all, or terminals in PTY holders and no agent mid-turn: restarts it on the install's binary without asking (after three readings in a row, once per installed revision, `server.busy_terminals` read again right before), the terminals running on. While an agent is mid-turn it waits, and the menu line below names the update. Otherwise a line at the top of its menu, "Server update waiting: build A → B", and "Update Server…", which keeps terminals in holders running without asking; without holders it asks first: with the Terminal app running the sessions come back, without it they are closed. A server from another install only gets a disabled line saying where it runs from. |
| Fugue Agents | A notice where the Terminal shows its own (its Settings › Notifications), over the composer too, "Fugue Agents 已更新" with 立即重新打开, that can be closed; it has the look of the Terminal's own notice. When it is not the app in front, holds nothing unsent (typed text, attachments, prompts and answers on their way, questions waiting for an answer) and shows no dialog, it reopens itself behind the other apps: the embedded Fugue Agents of the same install, without this process's `FUGUE_*` environment, on the tab it had selected. Checked every 30 s. | Terminal app running: it restarts the server, and Fugue Agents shows the notice the Terminal shows (not when the Terminal is about to restart it without a word). Terminals in PTY holders: restarted without asking once no agent is mid-turn (looked at again every 30 s), once per installed revision; its tabs stay listed while the server restarts. A restart that has waited for an agent for a minute is named by the notice, which offers to restart now. Whoever restarts the server, the notice goes as soon as Fugue Agents is connected to the next one (the Terminal: with its next `server.info`, at most 4 s). Otherwise, with terminals open: the notice "Fugue Server 更新已就绪" with 立即重启 (after the one about Fugue Agents itself), whose confirmation names the busy agents and says the terminals will be closed; then the server restarts on the install's binary and Fugue Agents reconnects. 更新 Fugue Server… in its app menu does the same, and is there as long as the server is older, also once the notice was closed. No terminal at all: restarted without asking, once per installed revision. |

"The Terminal app is running" means a running application with the bundle identifier of the
`Fugue.app` around the program that asks (`FugueInstall.terminalAppIsRunning`), so QA and dev
builds answer for themselves. The restart itself (`ServerRestart.update`) reads `server.info`
again right before it stops anything, waits for the old process to be gone (it holds
`server.lock` until it exits) and starts the install's binary until it answers.

### Restarting the server

| What | Terminals in PTY holders | Server without holders |
| --- | --- | --- |
| Restart Server (Terminal's Diagnostics menu, the helper's menu) | `server.restart {keep_terminals: true}`, then the binary is started; nothing is asked, saved or armed. The server's own menu bar item asks for `relaunch: true` as well: the server then starts the binary itself, as a new process, because macOS takes no menu bar item from a process that replaced its program (`mac_menu.rs`). The Terminal's panes subscribe to the same blocks on the next server and get its screen as it is (a fresh snapshot). If the server refuses (a terminal started outside a holder meanwhile), the restart that ends terminals is asked about as before. | Asks first (naming busy agents), saves the sessions, stops the server (`server.shutdown`), starts it again; the Terminal restores the sessions. |
| Stop Server | `server.shutdown`: every terminal and its holder ends. The confirmation adds that a restart would keep them running. | `server.shutdown`, asked first. |
| Restarted by another program (`server.stopping` with `keep_terminals`) | The Terminal saves nothing and arms no restore; its windows stay as they are and reattach once the next server answers. It looks for that server every 0.2 s and starts it itself after 10 s if whoever restarted it has not (at most three starts in ten minutes; `ServerComeback.swift`). Fugue Agents keeps the tabs listed for up to 30 s and connects again every half second. | The Terminal saves while the agents still run, arms the restore, and reopens itself once a server runs again. |
| Crash (no `server.stopping`) | The next server rebuilds the layout from `<runtime>/layout.json` and the live holders (`last_start.source` `checkpoint` or `holders`). The Terminal starts it itself 1.5 s after the connection went, unless something else did, and reattaches each session the new server runs; a session it does not run falls back to the restore below. | The Terminal saves when it sees the server gone and reopens itself once a server runs again; the launch restores the sessions. |
| Holders of older holder code | After each server start, whoever started it, the helper hands outdated holders' programs to current holders (`server.restart_holders {only_outdated: true, mode: "handover"}`), silently: the programs keep running (their exit code later reads as unknown). Holders that cannot hand over are skipped and the helper's menu offers "Restart Outdated Terminals (N)…", which asks first: the programs in them end, agent conversations reopen, the scrollback is lost. | — |

On macOS one detached Fugue Host process hosts the terminals of each runtime directory, and
a second one its hosted app-servers, started with the first of them. Each terminal has its
own child, master, output ring and reconnection socket. In `server.info.pty_holders`, `holder_blocks` counts terminals.
Several entries in `blocks` can share a `holder_pid`. Identify a terminal by `block_id`.
The app-servers' host is `keeper_pid` in `app_server.status`. Each host exits after its last
worker finishes. They are apart because a terminal can be handed to a new host and an app-server
cannot: after an update, macOS answers for the terminals' programs by the old app until the host
that started them has exited. Each shell, CLI, upstream app-server
and any tools they start still have their own processes.

On a planned restart from a build that ran app-servers in the terminals' host or in dedicated
keepers, the menu server checks the old local app-server. It moves to the app-servers' host
only if all loaded conversations are idle and saved. Busy, temporary or unverifiable conversations
keep their old process until a later safe restart. A crash never triggers this migration.

After the server restarts it can use the surviving host for new terminals. If the holder
code changed, the previous host stays alive until its last terminal closes or hands over.
Existing dedicated holders can also hand their programs to the shared host. If the host
crashes while the server stays up, the server tries to transfer its master copies to a
replacement. The server keeps the screen and resumes at the last byte it received. Output
still buffered only in the lost host may be missing. Losing the server and the host together
can end the programs.

An exit code of -1 means unknown (a program handed to another holder, or adopted after a crash):
the Terminal's pane header then says only "Exited", and Fugue Agents does not count it as an
error.

## Opened from the disk image

Fugue or Fugue Agents opened straight from the DMG used to run there: the server was started from
the image, and its terminals ended when the image was ejected. Both apps now check where they
run from first thing at launch, before a state directory is made and before any server is
started or reached (`ApplicationsInstallPrompt.runIfNeeded`; the Terminal calls it at the top of
`applicationDidFinishLaunching`, Fugue Agents in `FugueDeckApp.init`).

- **What counts.** A bundle on a read-only volume (the mounted image), or one macOS runs from
  App Translocation (a quarantined app opened where it was downloaded;
  `InstallLocation.problem`). A copy anywhere on a writable volume (`dist/`, Downloads after
  Finder moved it there, a build directory) is left alone. The check is skipped under XCTest, in
  debug builds and for FugueDebug and Fugue Dev, which run from the build directory.
- **The alert** has two buttons: "Move to Applications and Open" and "Quit". Nothing lets the
  app run from the image.
- **Moving.** The outer `Fugue.app` is copied to `/Applications`, or to `~/Applications` when
  that cannot be written (`ApplicationsInstall`). It is copied whole beside the destination and
  then swapped in, with symbolic links and extended attributes kept, so the code signature still
  verifies. The quarantine attribute is removed from the copy: the user already answered
  Gatekeeper for this app, and a quarantined copy that Finder did not move would be translocated
  again at its next launch and ask again. The Fugue Agents launcher goes beside it by the
  launcher rules above. Then the program the user opened (Fugue, or the embedded Fugue Agents) is
  opened from
  the installed copy and this one quits. The copy on the image, or in Downloads, stays.
- **An install already there** (in either folder) decides first:
  - an older or equal build of the same app is replaced. A helper, Fugue Agents or server running from
    it keeps its old code and catches up as after any update;
  - while its Terminal app runs it is not replaced under it: the alert says so and offers to
    open that install instead;
  - a newer build stays, and is opened instead;
  - anything else named `Fugue.app` there is never written over; the alert says what is in the
    way.
- **The launcher on the image** asks nothing itself. It opens the Fugue Agents of the `Fugue.app`
  beside it, and that app shows the alert. A translocated launcher is mirrored alone, so it asks
  Security where it really is (`SecTranslocateCreateOriginalPathForURL`, looked up at run time)
  to find the `Fugue.app` beside it; a Fugue Agents translocated alone finds the app to install
  the same way.

## The DMG

`scripts/build.sh` builds the launcher (SwiftPM target `FugueDeckLauncher`), signs it with
Fugue's identity and places it in `Contents/Helpers` before the outer bundle is signed.
`scripts/make-dmg.sh` copies it to the DMG root as `Fugue Agents.app` when `Fugue.app` embeds
Fugue Agents (an app built before the rename gets `Fugue Deck.app`). The window then shows Fugue
and Fugue Agents framed together, with the Applications drop zone on the right and the line
"Drag both into Applications" (`dmg-background.swift --with-deck`, `make-dmg-dsstore.py
--with-deck --deck-name NAME`). A Fugue.app without Fugue Agents still gets the old two-icon
layout.

The launcher looks for the embedded Fugue Agents (`Contents/Applications/Fugue Agents.app`, then
`Contents/Applications/Fugue Deck.app`) in this order:

1. the `Fugue.app` beside it (beside where it really is, when macOS runs it translocated);
2. the `Fugue.app` it sits in;
3. the app registered for `FugueParentBundleIdentifier` (`local.fugue.terminal`; QA/dev builds
   set their own);
4. `/Applications/Fugue.app`.

If it finds neither, it says so and suggests updating Fugue. `--print-target` prints the app it
would open and opens nothing.

## Open risks

- **Server settings before and after the move out of `/tmp`.** The server used to keep everything
  in `/tmp/fugue-<uid>`, which a reboot clears: the token (phones and remote hosts then got 401),
  the relay tunnel identity (the relay URL changed), Feishu bindings and "Allow LAN". It now keeps
  `server-config.json`, `server.token`, `relay-tunnel.json`, `feishu-config.json` and
  `feishu-bindings.json` in `~/Library/Application Support/Fugue/server` (0700, files 0600);
  sockets, pid, lock, `server.http`, `server-info.json` and `server.log` stay in `/tmp/fugue-<uid>`
  (the `sun_path` length limit). Remaining risks:
  - the move happens when the new server starts. A server started by an older Fugue keeps running
    with the old layout after a Sparkle update; a reboot before it is restarted still loses its
    settings (Fugue pushes the relay and Feishu settings from its own preferences on connect, so
    those come back; the token and tunnel identity do not);
  - the move is once: a file already in the persistent directory wins, and a newer copy left in
    `/tmp` is ignored. Going back to an older Fugue reads `/tmp` again and starts with a new token;
  - QA and Debug builds share the release's runtime directory, so they reach the same server and
    its settings; Fugue Dev pins its own folder and shares nothing.
- **Version skew after an update** is handled as described in "After an update". A server whose
  terminals run in PTY holders is restarted silently, terminals and all, once no agent is in the
  middle of a turn; an agent that keeps working keeps it on the old build until then, or until the
  user restarts it. What remains for a server
  without holders (the first update onto holders included: the server that runs is the old one): with
  terminals open it stays on the old build until the user accepts an offer (the Terminal's notice
  or menu, the helper's menu, the banner in Fugue Agents), or until the Terminal restarts it when
  idle with "Install when Idle". A working agent, a program that cannot be resumed (`ssh`, an
  editor) or a terminal no Terminal window shows keeps that the user's choice.
- **Holders themselves** are not replaced by a server update: a holder keeps the code it started
  with until it hands its program over (silently, see "Restarting the server") or is respawned
  (asked first). A pane whose session the next server does not run after a crash falls back to the
  restore, and a pane in a surviving session whose block is gone disappears with it.
- **The move to Applications copies on the main thread** after the alert: a large bundle shows
  nothing for the seconds the copy takes. Standard users (no write access to `/Applications`)
  get the install in `~/Applications`.
- **Dock: one icon for Fugue, one for Fugue Agents.** The launcher is an agent app
  (`LSUIElement`) and does not create an `NSApplication` on its way to Fugue Agents, so it never
  has a Dock tile, menu bar or ⌘Tab entry, even for the ~0.2 s it runs; only an error alert
  creates one. The Fugue Agents icon in the Dock is the running embedded app, and "Options › Keep
  in Dock" on it pins that same app. One case still shows two icons: a launcher dragged from
  Applications into the Dock is a tile of its own that never runs, next to the running app. Pin
  the running app instead.
- **Spotlight lists Fugue Agents twice** (the launcher in Applications, and the embedded app
  inside Fugue.app). Both carry the name "Fugue Agents" and its icon, and both open the one app,
  so either entry does the same. Neither is hidden on purpose: the embedded app is the one that
  runs and that the Dock pins, and a supported way to keep one bundle out of the index does not
  exist (`.noindex` would mean moving it, which breaks pinned Dock tiles; `.metadata_never_index`
  only works at a volume root; Spotlight metadata xattrs do not survive updates reliably), while
  the launcher is what Applications and Launchpad show.
- **The rename breaks a few things once.** A Dock tile pinned to the old embedded path
  (`Fugue.app/Contents/Applications/Fugue Deck.app`) no longer finds its app: pin the running
  Fugue Agents again. A Fugue Deck process still running from before the update has the old code,
  which looks for the old path, so it cannot reopen itself into the renamed bundle: quit it and
  open Fugue Agents. The old launcher `/Applications/Fugue Deck.app`, clicked after the update but
  before the Terminal, the helper or Fugue Agents has run once, says Fugue Deck is not installed;
  the first of them to start replaces it.
- **An old standalone Deck** (`/Applications/Fugue Deck.app` with the bundle identifier
  `dev.fugue.deck`) is left in place; the launcher goes beside it as `Fugue Agents.app`. Users who
  installed one by hand can delete it.
