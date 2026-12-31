# Fugue project rules

These rules apply to every coding agent working in this repository: Codex reads this file,
and Claude Code reads it through `CLAUDE.md`.

## This repository is public

- Never commit real data of a person or a machine: names, mail addresses, hosts, tokens, session
  ids, or text taken from someone's own terminal or conversation. That covers code, comments,
  tests, fixtures, file names, pictures and commit messages.
- Tests, fixtures and demo data use made-up names and texts from the start.
- Look at every new or re-recorded picture before committing it.

## Where things are described

- `README.md`: what is in the repository, how to build and run each part.
- `shared/README.md`: files more than one client reads. Put text, tables and pictures that several
  platforms show there, not in one of them.
- `docs/rust-server-architecture.md`: `fugue-server`, its protocol and the files it keeps.
- `docs/fugue-deck-install.md`: how Fugue, Fugue Agents and the server install, update and restart.
- `relay/README.md` (Chinese): deploying the relay.

## Where code goes

- What every platform needs is written once, in `server/`: recognising the agents, reading their
  conversations, titles, activity, Feishu, scheduled tasks. The clients ask for it and show it.
- Text, tables, pictures and fixtures that several clients read go in `shared/`.
- `apps/<platform>` holds what differs by platform: windows, drawing, input, menus, the system's own
  services. Inside it the terminal and Fugue Agents are apart (`apps/macos/Sources/Terminal` and
  `Agents`, `apps/windows/src/terminal` and `agents`).
- When a client's own copy of something moves to the server, the server's version ships first, under a
  feature name the client checks. The copy goes in a later release: after an update an older server
  may still be running.

## Testing

- After a code change, do not run the full regression suite (`swift test` with no filter).
  Verify only what the change affects:
  - run the test classes that cover the touched code, in `apps/macos` with
    `swift test --filter "ClassA|ClassB"`;
  - add or update tests for the changed behaviour, and run those too;
  - check live in the app when the change is visual or about interaction. Use the dev flavour
    (`sh scripts/run.sh --dev`, see README): it never touches an installed Fugue. Do not launch
    `dist/Fugue.app` next to an installed copy; it shares the installed app's identity and state.
- Run the full suite only before a release.
- When reporting a change, name which test classes ran and their results.

## Full regression (refactors and releases)

- Before and after a refactor, and before a release, run the full regression described in the
  `fugue-full-regression` skill (`.agents/skills/fugue-full-regression/SKILL.md`):
  `python3 scripts/full-regression.py`.
- It covers every `swift test` class plus UI, appearance and interaction scenarios with visual
  baselines. It is not part of everyday verification above.
- When a feature changes what the app shows or how it reacts, add or update a scenario in
  `apps/macos/Tests/Regression/scenarios.py` in the same change. Re-record baselines only for intended changes.

## CI & SDK compatibility (Xcode 16.1 / macOS 15.1 SDK)

- Release builds compile with **Xcode 16.1 / Swift 6.0.2 (macOS 15.1 SDK)**, even though dev
  machines may run Xcode 26 / macOS 26 SDK.
- Never reference macOS 15.2+ or macOS 26.0+ SDK symbols directly inside `#available(...)` without
  a `#if compiler(...)` guard (and an Objective-C runtime bridge in `#else` when the feature should
  still work on newer macOS at runtime).
- Follow the `fugue-ci-sdk-compat` skill (`.agents/skills/fugue-ci-sdk-compat/SKILL.md`) whenever
  adding version-gated AppKit/SwiftUI APIs, Swift 6.1+/6.2+ syntax, or modifying release scripts.
