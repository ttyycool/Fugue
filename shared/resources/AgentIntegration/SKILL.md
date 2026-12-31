---
name: fugue
description: Use the Fugue CLI to inspect and control live local Fugue workspaces, tabs, terminal panes, and the Fugue Agents side-panel browser (`fugue open`, `fugue browser` for snapshot/click/fill/screenshot/console/network).
metadata:
  fugue-stub: "2"
---
<!-- Installed by fugue skill setup. -->

Read the current installed version's guide before issuing Fugue commands:

```sh
if [ -n "${FUGUE_CLI:-}" ]; then "$FUGUE_CLI" __internal skill --feature-session-naming={{SESSION_NAMING}}; else {{FUGUE_CLI}} __internal skill --feature-session-naming={{SESSION_NAMING}}; fi
```

Use inherited pane context for requests about "here". An explicit target takes
precedence. The guide describes live ID discovery, supported commands and cleanup.
If the command fails, locate the running Fugue app before changing any terminals.
