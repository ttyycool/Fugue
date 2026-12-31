# Fugue Mobile (Flutter · iOS & Android)

Cross-platform mobile client for `fugue-server`, built with **Flutter** and designed with strict separation between reusable core logic and modular UI components so future UI iterations stay fast and low-risk.

## Reusable Architecture

```text
lib/
├── core/                       # 100% UI-independent reusable layer
│   ├── protocol/               # 12-byte LE framing, snapshots, live /v1/ws client
│   ├── terminal/               # ANSI SGR parser & Agent Reader card parser
│   ├── storage/                # PreferencesStore abstraction (SharedPreferences + InMemory)
│   └── state/                  # FugueController (single source of truth) + Demo dataset
├── theme/                      # Centralized Design Tokens (ThemeExtension<FugueTokens>)
│   ├── fugue_tokens.dart       # Merino Dark & Lavender Postcard Light palettes/radii
│   └── fugue_theme.dart
└── ui/                         # Modular, independently replaceable widgets
    ├── components/             # StatusDot, SegmentedPill, FugueSheetScaffold
    ├── sections/               # TopBar, TabStrip, TerminalView, ReaderView, InputDock
    ├── sheets/                 # SessionsSheet, ConnectServerSheet, SnippetsSheet, SettingsSheet
    └── screens/                # MobileHomeScreen composition
```

## Development Commands

```bash
flutter pub get
flutter test
flutter analyze
flutter build apk --debug
flutter build ios --no-codesign
```
