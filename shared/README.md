# Shared files

What more than one client, or a client and `fugue-server`, reads. Nothing here belongs to one
platform: a file only one of them uses stays with that one.

| Folder | What | Read by |
| --- | --- | --- |
| `resources/Localization` | Simplified Chinese, one table keyed by the English text | Mac apps and Windows client, server (page and tray) |
| `resources/Tables/settings-search.json` | The settings the Settings search finds, with their page and words | Mac apps, Windows client |
| `resources/Tables/palette-keywords.json` | Extra words the Command Palette's search matches | Mac app, Windows client |
| `resources/Themes`, `InterfaceMaterials`, `SymbolFonts`, `ProgramGlyphs`, `SettingsArt`, `ActivitySounds` | Colours, fonts, pictures and sounds | Mac apps, Windows client, server (web page) |
| `resources/Help`, `LuaConfig`, `ShellIntegration`, `AgentIntegration` | Help pages, configuration prelude, shell and agent hooks | Mac app, Windows client, server |
| `resources/WebTerminalAssets` | The Web Shell page as built by `scripts/build-web-shell.sh`; do not edit | Server |
| `lua` | Vendored Lua with process and native-code access removed (`provenance.json`) | Mac app, Windows client |
| `icons` | Sources of the app icons (`scripts/build-app-icon.sh`) | Mac apps, Windows client |
| `contracts` | Lists each client writes in its own code, in the order they must have | Tests only |
| `fixtures` | Test data replayed on every platform | Tests only |

- Text shown on more than one platform goes into `resources/Localization`. A client's own table is
  only for words no other client shows.
- `contracts` holds what a client cannot read at run time, because each entry is tied to code: the
  Shortcuts page's actions, the Command Palette's list, the agents, the bot's permissions. Each
  platform's tests compare its code with the file (`SharedContractsTests` on the Mac). Change the
  file and every client together, or name the difference in the test of the client that has it.
- The Swift package reaches these folders through links in its targets (`apps/macos/Sources/Terminal/Shared`,
  `apps/macos/Sources/Agents/Shared`, `apps/macos/Sources/CLua`), and packs them into `Fugue_Fugue.bundle`. A new
  folder in `resources` is added to `sharedResources` in `apps/macos/Package.swift`.
- The server and the Windows client embed them when they are built.
- `fixtures/conversations/<agent>/<case>` holds an agent's log and the conversation it reads as
  (`deck.json`). The server's readers and the Mac's both have to give that conversation
  (`every_shared_conversation_reads_the_same_here`, `SharedConversationTests`). After an intended
  change write the files again with `FUGUE_WRITE_CONVERSATIONS=1 swift test --filter
  SharedConversationTests`, look at the difference, and run the server's test. The logs are made
  up: never put a real one here.
