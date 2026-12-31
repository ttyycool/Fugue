"""Run the isolated Windows visual fixture and compare chrome against macOS.

Requires Rust MSVC, Python 3 and Pillow. Run on an interactive Windows desktop.
The fixture opens its own GPUI windows. Input events stay inside its own GPUI views.
"""

from pathlib import Path
import base64
import json
import os
import shutil
import subprocess
import tempfile

from io import BytesIO
from PIL import Image, ImageCms, ImageChops

ROOT = Path(__file__).resolve().parent
REGRESSION = ROOT.parent / "macos" / "Tests" / "Regression"
SCENARIOS = REGRESSION / "scenarios.py"
# A source-only checkout can use the reference PNGs from another checkout.
# Keep executable scenario code pinned to this checkout.
BASELINES = Path(os.environ.get("FUGUE_MAC_BASELINES") or REGRESSION / "baselines").resolve()
SETTINGS_SIZE = (740, 572)
DIAGNOSTICS = tuple("diagnostics-" + page for page in (
    "stopped", "running", "update", "update-confirm", "restart", "stop", "logs",
    "binary", "binary-zh", "gpu-dark", "gpu",
))
ABOUT = ("about", "about-hover", "about-pressed", "about-refocused", "about-selection", "about-copied", "about-update", "about-dark-zh")
ICON_FRAMES = ("shell", "start", "middle", "agent", "adding", "split", "swapping", "swapped", "off")
LIFT = ("first", "second", "third", "paused", "hover", "close-cancelled",
        "top-capsule", "top-half", "top-card", "top-return",
        "side-capsule", "side-half", "side-card", "side-return",
        "split-source", "split-capsule", "split-unavailable", "split-card", "split-output", "split-again", "split-return", "split-landed")
ATTENTION = ("top", "side", "dark", "off", "fallback", "report", "legacy", "lead", "scroll", "resized", "message",
             "title", "right", "no-icons", "selected", "seen", "top-hover", "top-close", "side-close")
SESSION_HEADERS = ("idle", "hover", "plus-held", "plus-cross", "fold-held", "fold-out", "fold-return",
                   "long", "long-tail", "folded", "filtered", "skip", "first", "menu", "remote", "rename",
                   "ime", "moved", "lifted", "lean-right", "level", "lean-left", "lean-dark",
                   "question-start", "question-lean", "question-level", "muted-lean", "muted-level",
                   "mixed-start", "mixed-left", "mixed-right", "mixed-return",
                   "right", "remote-dark", "new", "drop-revoked", "drop-first", "drop-expanded",
                   "drop-moved", "drop-swap", "drop-last", "drop-new", "drop-above", "drop-window", "drop-middle")
TOOLBARS = ("hover", "tip", "tip-warm", "tip-dismissed",
            "pressed", "press-outside", "press-return", "press-cancel", "hold", "context-drag", "context-cancel", "buttons", "hidden", "restore", "panes", "disabled",
            "standard-227", "standard-226", "standard-197", "standard-196", "standard-167",
            "compact-215", "compact-214", "compact-185", "compact-184", "right", "above", "scheme", "active",
            "styles-tabs", "styles-tabs-right", "styles-sidebar", "styles-panes", "styles-panes-compact",
            "caption-light", "caption-dark", "caption-large", "caption-above",
            "header-right", "header-right-off", "header-compact-off", "header-left-off",
            "right-hidden", "compact-right-hidden", "right-palette", "compact-right-palette")
TAB_MENUS = ("caption", "control-drag", "key-takeover",
             "above", "close-pane", "dark", "destinations", "filter", "first", "ime", "moved", "muted",
             "rename", "right", "selected", "split", "groups", "group-choice", "new-session", "return")
TAB_PREVIEWS = ("fade-gap", "fade-resumed", "balanced", "overflow", "plan-empty", "plan-first", "plan-left", "report-left",
                "report-idle", "report-legacy", "report-server", "report-done", "report-error", "report-clear",
                "layout-swap", "layout-close", "layout-still", "layout-resumed", "long-title",
                "pending", "left-window", "reentered", "shell", "todos", "dark", "complete", "split", "row", "row-corner", "focused",
                "error", "dismissed", "left-card", "close-slot", "close-tip", "right", "above", "above-left")
BINDING_PAGES = ("direct", "return", "end", "hover", "selected", "ime", "empty", "invalid",
                 "custom", "reset", "cancel", "zh", "zh-record")
FADE_PAGES = ("root", "directory", "theme", "host", "query")
HOST_FIELDS = ("selected", "ime", "empty", "press", "address")
PICKER_PAGES = ("current", "folder-end", "folder-ime", "folder-empty", "sound", "sound-parent",
                "theme-filter", "theme-empty", "theme-end", "theme-saved")
METRIC_PAGES = ("wrap", "hover", "custom", "dark", "ime", "filter", "invalid", "padding", "spacing")
VALUE_PAGES = ("marked", "limit", "pane", "tab-zh", "tab-reset", "points")
OUTSIDE = ("inside", "selected", "context", "confirm", "rename")
TAB_INPUT = ("tap", "above", "hover", "last", "edge", "edge-cancelled", "edge-confirm",
             "menu-right", "menu-control",
             "filtered-held", "filtered-click", "activity-session", "activity-priority",
             "left", "pressed", "confirm", "right", "right-cancelled", "closed", "retained", "find-cancelled")
STRIP_SCROLL = ("top-start", "top-narrow", "top-end", "top-held", "top-released",
                "top-close-before", "top-close-title", "top-close-renamed", "top-close-muted",
                "top-mute-restored", "top-close-waiting", "top-close-restored",
                "top-wheel", "top-pinch", "top-caption-wheel", "top-drag", "top-committed",
                "side-start", "side-end", "side-held", "side-released",
                "side-wheel", "side-pinch", "side-drag", "side-cancel")
PEER_TABS = ("above", "cancel", "focused", "folded", "expanded", "returned")
WINDOW_MOVE_STEPS = ("preview", "local-preview", "palette", "source", "destination", "input", "new-tab", "closed", "reopen-source", "reopen-moved")
SHORTCUT_GROUP_STEPS = ("split", "focus", "move", "tabs", "record", "mode", "resize", "send", "dark",
                        "appearance", "import", "import-zh", "session", "close", "updates", "idle", "scheme-light", "scheme-dark",
                        "action-absent", "action-zh", "action-en", "action-theme")
TAB_KEY_STEPS = ("first", "last", "palette", "eleven", "ninth", "queued", "shortcut")
PANE_KEY_STEPS = ("equal", "palette", "default", "mode", "limit", "queued", "float", "float-up", "docked")
FLOAT_DRAG_STEPS = ("idle", "corner", "release", "minimum", "moved", "zoom", "group",
                    "group-zooming", "group-zoomed", "group-unzooming",
                    "group-grip-held", "group-grip-drag", "group-grip-release", "minimizing", "restoring",
                    "minimized", "hover", "tip", "program-long", "program-accent", "program-theme",
                    "program-empty", "left-window", "restored", "dark", "dark-restored",
                    "transparent", "held", "held-out", "held-return", "tab-return",
                    "two", "sliding", "remaining", "find-minimized", "find-restored", "find-edge")
PANE_FADE_STEPS = ("off", "surface", "content", "both", "header", "inactive", "inactive-disabled",
                   "compact-inactive", "glass-inactive", "pane-glass-inactive", "pane-glass",
                   "output", "refocused")
DIVIDER_STEPS = ("idle", "system-light", "system-dark", "system-glass", "system-restored",
                 "hover", "drag", "limit", "release", "double", "balanced",
                 "row-idle", "row-hover", "row-drag", "row-release", "left-window", "reentered", "peer",
                 "glass-dark", "glass-dark-theme", "glass-dark-hover", "glass-dark-inactive",
                 "glass-light", "glass-light-theme", "glass-floating", "glass-floating-hover")
SIDEBAR_WIDTHS = {"left": 240, "closing": 144, "opening": 96, "minimum": 167, "maximum": 480, "release": 340, "escape": 273,
                  "right-maximum": 480, "right-minimum": 167, "right-release": 340, "hidden": 0, "protected": 264,
                  "bottom": 264, "returned": 264}
OFFLINE_STEPS = ("idle", "local-header", "local-folded", "local-menu", "empty-hover", "create-held",
                 "reconnect-held", "remote-menu", "hover", "menu", "remove", "empty", "none", "retry", "compact", "lost", "edit",
                 "find-header", "find-folded", "find-menu", "find-activity", "edit-sheet",
                 "edit-error", "edit-error-selected", "edit-return")
FOOTER_STEPS = ("idle", "find-hosts", "find-return", "folded-target", "hidden-target",
                "remote-header", "remote-folded", "idle-dark", "filter-padding", "new-held", "tip-new-tab", "tip-collapse", "tip-close-tab", "hover", "tip-filter", "left-window",
                "tip-session", "tip-host", "tip-clear", "tip-switch", "tip-right-zh", "ime", "filtered-hover", "filtered", "hosts", "online", "only", "multiple", "local",
                "drag-filter", "host-hover", "host-held", "host-cross", "check-held",
                "session", "session-long", "session-held", "closing", "reversed", "right", "right-session", "right-closing")
KEYMAP_STEPS = ("reload", "action", "sequence", "mode", "mode-held", "mode-out", "expanded", "collapsed", "exclusive", "prefix",
                "through", "by-key", "record", "transfer", "restore", "error", "empty", "filter", "root",
                "configured", "add", "invalid", "added", "remove", "delete-hint", "prefix-conflict", "name", "options", "reset",
                "controls", "controls-zh", "changing", "proposal", "cancelled", "confirmed",
                "binding-index", "binding-zh", "binding-edge", "binding-add", "binding-reset", "binding-drag", "options-drag")
ACTIVITY_PANEL = ("closing", "reopened", "departed", "keyboard-held", "pointer-reordered", "pointer-return", "close-replaced", "row-replaced",
                  "opening", "grouped", "progress", "changed", "retabbed", "hover", "left-window", "preview", "close-tip", "close",
                  "match", "selection", "none", "chosen", "options", "rolled", "many", "last", "reordered", "short",
                  "marked", "filtered-zh", "options-zh", "empty-zh", "reporting-split", "renamed-split")
ACTIVITY_LIST = ("sessions", "out", "glide", "reverse", "return", "crossed", "in", "priority", "header", "disclosure", "disclosure-held", "header-exit", "collapsed", "hover",
                 "preview", "menu", "close-hover", "close-crossed", "close-released", "close", "selected", "filtered", "no-match", "command",
                 "session", "restored", "right-zh", "updated", "empty", "explicit-idle", "exclude-idle",
                 "suffix-wide", "suffix-thin", "session-question")
PROMPT_STEPS = ("live", "previous", "older", "next", "command", "command-zh", "next-zh", "recovered",
                "theme", "program", "program-dark", "slot-reset", "theme-dark", "theme-return")
WEB_COMMANDS = ("off", "fallback", "on", "on-zh", "settings-zh", "off-zh", "refreshed")
SCHEME_STEPS = ("light", "dark", "auto", "no-config", "migrate", "migrated", "replaced",
                "invalid", "inline", "file-command", "file", "file-ready", "file-loading",
                "editor-standard", "editor-alert", "editor-extended", "editor-invalid", "editor-last",
                "editor-picker", "editor-picker-step",
                "invalid-zh", "invalid-zh-held", "invalid-zh-out")
PERMISSION_STEPS = ("command", "offline", "windows", "inactive", "hover", "pressed", "refocused",
                    "dark-zh", "disconnected", "reconnected", "badge")
ONBOARDING_STEPS = ("command", "welcome", "appearance", "appearance-dark", "theme-grip", "theme-end", "right",
                    "integrations", "back-held", "back-corner", "offline", "migration", "agent-held", "agent-out", "codex", "skip", "done",
                    "copied", "missing", "applied", "retained", "welcome-zh")
STATES = (
    "agents-install-command", "agents-installing", "agents-installed", "agents-installed-dark-zh",
    "ime-idle", "ime-hidden", "ime-selection", "ime-cancel", "ime-ended", "ime-edge", "ime-wrap", "ime-commit",
    "ime-tall-start", "ime-tall-end", "ime-tall-cancel", "ime-palette-long", "ime-palette-end",
    "slider-segment-tip", "slider-segment-held", "slider-segment-out", "slider-segment-cancel",
    "slider-segment-return", "slider-icons-tip", "slider-right", "slider-above-again",
    "slider-drag", "slider-zh", "slider-dark",
    "slider-minimum", "slider-maximum", "slider-limited", "slider-size", "slider-inactive", "slider-restored",
    "badge-unread", "badge-tabs-off",
    "status-question", "status-processes", "status-grouped", "status-done", "status-acknowledged",
    "status-acknowledged-menu", "status-exited", "status-exit-caption", "status-exit-handle", "status-exited-split",
    "alert-blocked", "alert-idle", "alert-error", "alert-open",
    "notice-default", "notice-off", "notice-chinese",
    "palette-catalog-pinned", "palette-catalog-interface", "palette-catalog-interface-saved",
    "palette-catalog-cursor", "palette-catalog-cursor-saved", "palette-catalog-fade",
    "palette-catalog-fade-saved", "palette-catalog-force", "palette-catalog-force-saved",
    "palette-catalog-filtered", "palette-catalog-chinese", "palette-catalog-spaces",
    "palette-catalog-workspace", "palette-catalog-machine", "palette-catalog-machine-zh",
    "palette-catalog-accent", "palette-catalog-updates", "palette-catalog-updates-saved",
    "palette-catalog-updates-zh", "palette-catalog-updates-zh-saved",
    "shared-collapsed", "shared-expanded", "shared-above", "shared-restored", "shared-input",
    *("window-move-" + name for name in WINDOW_MOVE_STEPS),
    *("shortcut-groups-" + name for name in SHORTCUT_GROUP_STEPS),
    *("tab-keys-" + name for name in TAB_KEY_STEPS),
    *("pane-keys-" + name for name in PANE_KEY_STEPS),
    *("float-drag-" + name for name in FLOAT_DRAG_STEPS),
    *("divider-" + name for name in DIVIDER_STEPS),
    *("pane-fade-" + name for name in PANE_FADE_STEPS),
    *("sidebar-resize-" + name for name in SIDEBAR_WIDTHS),
    "sidebar-resize-frame-left", "sidebar-resize-frame-right", "sidebar-resize-frame-minimum",
    "window-limit-background", "window-limit-columns",
    *("offline-" + name for name in OFFLINE_STEPS),
    *("footer-" + name for name in FOOTER_STEPS),
    *("keymap-" + name for name in KEYMAP_STEPS),
    *("activity-panel-" + name for name in ACTIVITY_PANEL),
    *("activity-list-" + name for name in ACTIVITY_LIST),
    *("prompt-" + name for name in PROMPT_STEPS),
    *("web-cmd-" + name for name in WEB_COMMANDS),
    *("scheme-" + name for name in SCHEME_STEPS),
    *("permissions-" + name for name in PERMISSION_STEPS),
    *("onboarding-" + name for name in ONBOARDING_STEPS),
    *("binding-" + name for name in BINDING_PAGES),
    *("palette-material-" + phase for phase in ("light", "reversed", "dark", "clear")),
    "palette-scroll-held", "palette-scroll-return",
    *("palette-press-" + phase for phase in ("idle", "held", "out", "return", "replaced")),
    "fade-root-30", "fade-root-75",
    *(f"fade-{name}-{phase}" for name in FADE_PAGES for phase in ("open", "close")),
    *("host-field-" + name for name in HOST_FIELDS),
    *("picker-" + name for name in PICKER_PAGES),
    *("metric-" + name for name in METRIC_PAGES),
    *("value-" + name for name in VALUE_PAGES),
    *("outside-" + name for name in OUTSIDE),
    *("tab-input-" + name for name in TAB_INPUT),
    *("strip-scroll-" + name for name in STRIP_SCROLL),
    *("peer-" + name for name in PEER_TABS),
    *("session-header-" + name for name in SESSION_HEADERS),
    *("toolbar-" + name for name in TOOLBARS),
    *("tab-menu-" + name for name in TAB_MENUS),
    *("tab-preview-" + name for name in TAB_PREVIEWS),
    *("lift-" + name for name in LIFT),
    *("attention-" + name for name in ATTENTION),
    *("icons-" + name for name in ICON_FRAMES),
    *ABOUT, "app-menu-update", "update-bottom", "update-top-zh",
    *DIAGNOSTICS,
    "titles-shell", "titles-dark", "titles-label", "titles-short", "titles-long", "titles-session",
    "titles-left-status", "tabs-right-dark-mixed-caption", "titles-left", "titles-left-dark", "titles-right", "titles-above-three", "titles-left-three",
    "titles-agent", "titles-side", "titles-tab", "titles-reported",
    "cursor-history-live", "cursor-history-block", "cursor-history-bar", "cursor-history-line",
    "cursor-trail-sweep", "cursor-trail-retreat", "cursor-trail-tapered", "cursor-trail-idle",
    "cursor-history-wide", "cursor-history-hidden", "cursor-history-outside", "cursor-history-returned",
    "cursor-inline-images", "cursor-inline-animated", "cursor-inline-delete", "cursor-inline-restored",
    "cursor-sprites", "cursor-sprites-selected", "cursor-sprites-update",
    "cursor-icons", "cursor-icons-selected", "cursor-icons-fallback",
    "cursor-hidden", "cursor-green", "cursor-forced", "cursor-bar", "cursor-dark", "cursor-reset",
    "cursor-blink-on", "cursor-blink-off", "cursor-steady", "cursor-ime-cancel",
    "cursor-split-right", "cursor-split-left", "cursor-split-rest",
    "cursor-dpi-125", "cursor-dpi-150", "cursor-dpi-200", "cursor-dpi-100",
    "focus-key-menu", "focus-key-restored", "focus-output-resumed", "focus-output-shown",
    "focus-sole-zoom", "focus-sole-split", "focus-sole-reclaimed",
    "focus-bar", "focus-find", "focus-find-first", "focus-find-last", "focus-underline", "focus-block", "focus-restored", "focus-rejected-text",
    "focus-pointer-pinned", "focus-pointer-selected",
    "focus-interrupt-find", "focus-interrupt-selection", "focus-interrupt-scroll",
    "focus-reflow-wide", "focus-reflow-narrow", "focus-reflow-copy",
    "focus-reflow-restored", "focus-reflow-alternate",
    "focus-wheel-smooth", "focus-wheel-notch", "focus-wheel-resumed", "focus-wheel-aligned",
    "pane-border-single",
    "pane-border-right",
    "pane-border-left",
    "pane-border-move",
    "pane-border-moved",
    "pane-border-instant",
    "pane-border-zoom",
    "pane-border-float",
    "pane-border-palette",
    "settings-border-active",
    "settings-border-choices",
    "settings-border-custom",
    "settings-border-transition",
    "settings-border-padding",
    "pane-menu-single", "pane-menu-partner", "pane-menu-zoomed",
    "terminal-link-hover", "terminal-link-shift",
    "terminal-approval-top", "terminal-approval-bottom", "terminal-approval-dismissed",
    "terminal-menu-empty", "terminal-menu-skip", "terminal-menu-copy", "terminal-menu-link",
    "terminal-menu-file", "terminal-menu-paste", "terminal-menu-corner", "terminal-menu-split",
    "terminal-menu-zoom", "terminal-menu-float", "terminal-paste-review", "terminal-paste-selected",
    "terminal-paste-zh", "terminal-paste-sent", "terminal-drop-paths",
    "terminal-paste-long", "terminal-paste-page", "terminal-paste-tail",
    "terminal-paste-thumb", "terminal-paste-thumb-released", "terminal-paste-drag",
    "terminal-paste-wrap", "terminal-paste-wrap-selected",
    "handoff-export", "handoff-selection", "handoff-ime", "handoff-closing", "handoff-filter",
    "palette-agent-relay", "palette-shortcut-page", "shortcut-recording", "shortcut-conflict",
    "mirror-history-before", "mirror-history-after", "mirror-history-live", "mirror-history-resumed",
    "mirror-history-pinned", "mirror-history-short", "mirror-history-tall",
    "palette-status-page", "settings-notifications", "palette-go-to-directory", "tab-mirror-source", "tab-mirror-window",
    "floating", "floating-moved", "floating-resized", "floating-split",
    "floating-zoomed", "floating-minimized", "floating-restored", "floating-docked", "floating-new",
    "palette-option-font",
    "palette-option-face",
    "palette-option-count",
    "palette-option-color",
    "palette-option-shell",
    "palette-option-line",
    "palette-option-invalid",
    "palette-option-typed",
    "palette-option-spacing",
    "palette-option-padding",
    "palette-option-extend",
    "palette-option-selection",
    "palette-option-copy",
    "palette-option-effects",
    "palette-option-links",
    "palette-option-motion",
    "palette-option-position",
    "palette-option-sidebar",
    "palette-option-language",
    "palette-option-zh",
    "grid-inset-header", "grid-inset-no-header", "grid-inset-background",
    "palette-option-notice",
    "palette-host-session", "palette-host-remote", "palette-host-add", "palette-host-link", "palette-host-connecting", "palette-host-retry", "palette-host-edit", "palette-host-empty", "palette-host-zh", "palette-host-move", "palette-host-return",
    "palette-search-change-t", "language-chinese-palette", "language-chinese-settings",
    "unseen-dot-left", "unseen-dot-left-dark", "palette-blink",
    "find-bar", "find-first", "find-wrap", "find-previous", "find-selection", "find-ime",
    "find-empty", "find-dark", "find-closed", "find-output", "find-split", "find-narrow",
    "find-focus-left", "find-focus-right", "find-focus-terminal",
    "find-scrollback", "find-scroll-closed", "find-resume", "find-next-tip", "find-dark-glass",
    "find-history-copy-tip", "find-next-pressed", "find-next-out",
    "find-drag-out", "find-next-replaced", "find-history-copy-held", "find-history-copy-cancelled",
    "find-history-collapse-held", "find-history-interrupted",
    "find-history-anchor-click", "find-history-anchor-back", "find-history-anchor-forward",
    "find-agent-long", "find-agent-long-selected",
    *("find-agent-" + name for name in ("conversation", "previous-zh", "nearby-zh", "copied-zh", "isolated", "live")),
    *("find-history-" + name for name in ("mixed", "context", "copied", "collapsed", "last",
                                          "clicked", "only-zh", "wrap-zh", "unicode-live", "unicode-moved", "exit", "clusters")),
    "selection-word", "selection-line", "selection-drag", "selection-shine",
    "selection-square", "selection-rectangle", "selection-all", "selection-autoscroll",
    "selection-program", "selection-program-all", "selection-program-palette",
    "selection-tall", "selection-tall-start", "selection-tall-center", "selection-tall-end",
    "selection-split-start", "selection-split-both", "selection-split-left",
    "history-bottom", "history-hover", "history-page", "history-drag", "history-top",
    "history-find", "history-dark", "history-smooth", "history-split",
    "history-left-window", "history-reentered", "history-release", "history-interrupted",
    "history-find-edge", "history-pinned", "history-following",
    "palette-theme-page", "theme-page-dark", "theme-merino-dark",
    "tabs-left-dark", "zoomed", "palette-rename-session", "palette-rename-pane",
    "pane-renamed", "palette-font-size-empty", "palette-font-size-invalid", "font-size-14",
    "main-light", "main-dark", "tabs-left", "tabs-right", "sidebar-hidden",
    "close-target", "close-confirm-pane", "close-confirm-tab", "close-confirm-session",
    "close-confirm-window", "close-confirm-quit", "close-confirm-others", "close-confirm-zh",
    "close-confirm-tabs", "close-kept",
    "quit-alert-pressed", "quit-alert-cancel", "quit-alert-many", "quit-alert-changed", "quit-alert-shorter",
    "close-background-prompt", "close-background-arrow", "close-background-go",
    "close-background-bottom", "close-background-pressed", "close-background-closed",
    "close-background-chord", "close-background-outside", "close-background-cancel",
    "close-background-arrow-held", "close-background-fading",
    "quit-alert-quit-held", "quit-alert-quit-out", "quit-alert-refocused",
    "pane-transfer-new", "pane-transfer-picker", "pane-transfer-filtered", "pane-transfer-empty",
    "pane-transfer-back", "pane-transfer-joined", "pane-transfer-zh", "pane-transfer-floating",
    "pane-motion-wide-grid", "pane-motion-idle", "pane-motion-disabled", "pane-motion-split",
    "pane-motion-zooming", "pane-motion-zoom", "pane-motion-restored",
    "pane-motion-lifting", "pane-motion-lifted", "pane-motion-docking",
    "pane-motion-created", "pane-motion-created-rest",
    "pane-motion-minimize-start", "pane-motion-minimize-mid",
    "pane-motion-restore-start", "pane-motion-restore-mid",
    "pane-motion-close-before", "pane-motion-close-start", "pane-motion-close-mid",
    "pane-header-idle", "pane-header-band", "pane-header-handle", "pane-header-reveal", "pane-header-action",
    "pane-header-tip", "pane-header-left-window", "pane-header-return", "pane-header-shift", "pane-header-down-hover",
    "pane-header-middle", "pane-header-out", "pane-header-over-title-held", "pane-header-reenter",
    "pane-header-dark", "pane-header-split", "pane-drag-swap", "pane-drag-snapshot", "pane-drag-left",
    "pane-drag-right", "pane-drag-up", "pane-drag-down", "pane-drag-cancel", "pane-drag-invalidated",
    "pane-drag-desktop", "pane-drag-outside", "pane-drag-interrupted",
    "pane-drag-swapped", "pane-drag-stacked", "pane-drag-leave", "pane-drag-spring", "pane-drag-cross",
    "pane-drag-received", "pane-drag-find", "pane-drag-new-tab", "pane-drag-sidebar", "pane-drag-sidebar-received",
    "pane-action-left", "pane-action-up", "pane-action-focus", "pane-action-move",
    "pane-action-best-fit", "pane-action-split-search", "pane-action-move-search",
    "tabs-above-three", "tabs-left-three", "split-three", "pane-compact",
    "headers-hidden", "activity-split-rollup", "activity", "palette-root", "palette-no-results", "palette-empty-cleared", "palette-filter-after-wrap",
    "palette-last", "palette-grouped", "palette-text-selection", "palette-text-ime",
    "palette-destinations", "palette-destination-last", "palette-destinations-zh",
    "gesture-left",
    "gesture-hidden",
    "gesture-revealed",
    "gesture-right",
    "gesture-right-hidden",
    "gesture-zoom",
    "gesture-restore",
    "gesture-disabled",
    "gesture-editor",
    "gesture-editor-off",
    "switch-corner", "switch-held", "switch-away", "switch-return",
    "switch-on", "switch-on-held", "switch-cancel", "switch-restored",
    "settings-nav-category-down", "settings-nav-category-out", "settings-nav-category-return",
    "settings-nav-disabled", "settings-nav-hover", "settings-nav-back", "settings-nav-tooltip", "settings-nav-pressed",
    "settings-nav-cancel", "settings-nav-middle", "settings-nav-forward", "settings-nav-end",
    "settings-nav-disabled-tip", "settings-nav-forward-pressed", "settings-nav-forward-out",
    "settings-nav-forward-return",
    "settings-nav-branch", "settings-nav-ime", "settings-nav-ime-ended", "settings-nav-whitespace", "settings-nav-selection", "settings-nav-all", "settings-nav-result",
    "settings-nav-reactivated", "settings-nav-localized", "settings-nav-localized-empty",
    "settings-nav-hosts", "settings-nav-return",
    "settings-nav-reopened",
    "settings-notify-press", "settings-notify-cancel",
    "settings-card-held", "settings-card-out", "settings-card-reenter", "settings-card-quick",
    "settings-card-icon-held", "settings-card-theme-held", "settings-card-context",
    "settings-card-context-selected", "settings-card-theme-grip", "settings-card-theme-end",
    "settings-notify-top", "settings-notify-blocked", "settings-notify-sounds",
    "settings-notify-preview", "settings-notify-muted", "settings-notify-disabled",
    "settings-notify-working", "settings-notify-error", "settings-notify-done",
    "settings-search-updates", "settings-updates", "settings-updates-drag-top", "settings-updates-drag-bottom", "settings-updates-menu", "settings-updates-notify",
    "settings-updates-install", "settings-updates-held", "settings-updates-error", "settings-updates-zh",
    "settings-updates-restored",
    "settings-split-release", "settings-split-min", "settings-split-max", "settings-split-themes",
    "settings-split-back", "settings-split-forward", "settings-split-restored",
    "settings-split-hosts", "settings-split-integrations",
    "settings-search-range",
    "settings-search-drag",
    "settings-search-long",
    "settings-search-preedit",
    "settings-remoteHosts-range",
    "settings-remoteHosts-token",
    "settings-remoteHosts-name",
    "settings-shortcuts-selection",
    "settings-shortcuts-ime",
    "settings-interface-icon",
    "settings-interface-icon-bright",
    "settings-interface-icon-twilight",
    "settings-interface-icon-menu",
    "settings-interface-icon-taskbar",
    "settings-interface-icon-tray",
    "settings-interface-icon-dark",
    "settings-interface-icon-zh",
    "palette-app-icon",
    "palette-icon-visibility",
    "palette-app-icon-saved", "palette-icon-visibility-saved",
    "settings-interface-startup",
    "settings-interface-startup-hidden",
    "settings-interface-startup-both",
    "settings-interface-startup-keep",
    "settings-interface-startup-zh",
    "settings-interface-startup-dark",
    "palette-startup",
    "palette-keep-running",
    "settings-interface-window",
    "settings-interface-swipe",
    "settings-interface-swipe-alt",
    "settings-interface-disabled",
    "settings-interface-panes",
    "settings-interface-motion",
    "settings-interface-language",
    "settings-interface-zh",
    "directory-windows", "directory-exact", "directory-session", "directory-tab", "directory-restored",
    "session-corner", "session-capsule", "session-title-wide", "session-capsule-compact",
    "session-title-menu", "session-title-menu-control", "session-title-menu-zh", "session-title-customize", "session-title-popup",
    "session-switcher", "session-compact", "session-create", "session-current", "session-hover",
    "session-host", "session-host-filter", "session-list-top", "session-list-bottom",
    "session-create-held", "session-create-out", "session-new-held", "session-host-held",
    "session-new-moved", "session-new-return", "session-list-filtered",
    "session-sidebar-held", "session-list-fading", "session-list-reopened",
    "session-reordered", "session-equivalent", "session-list-follow",
    "session-sidebar-left", "session-sidebar-up", "session-sidebar-right-zh",
    "session-ime", "session-create-zh", "session-invalid",
    "settings-interface", "settings-interface-dark",
    "settings-search-font",
    "settings-search-row-held", "settings-search-row-out", "settings-search-clear-held",
    "settings-search-bottom", "settings-search-first",
    "settings-search-selected",
    "settings-search-spacing",
    "settings-search-terminal",
    "settings-search-back",
    "settings-search-origin",
    "settings-search-forward",
    "settings-search-cursor",
    "settings-search-advanced",
    "settings-search-pane",
    "settings-search-shortcut",
    "settings-search-feishu",
    "settings-search-empty",
    "settings-search-zh",
    "settings-interface-colors", "settings-interface-glass", "settings-interface-sidebar",
    "settings-terminal-fonts",
    "settings-terminal-filter",
    "settings-terminal-empty",
    "settings-terminal-style",
    "settings-terminal-size",
    "settings-type-neither", "settings-type-bold", "settings-type-italic",
    "settings-type-available", "settings-type-always",
    "settings-font-held", "settings-font-selection", "settings-font-ime",
    "settings-font-hover", "settings-font-keyboard",
    "settings-font-scope-held", "settings-font-sliding", "settings-font-all",
    "settings-number-caret", "settings-number-selection", "settings-number-draft",
    "settings-number-drag", "settings-number-ime", "settings-number-applied", "settings-number-invalid",
    "settings-number-pressed", "settings-number-repeat", "settings-number-maximum", "settings-number-minimum",
    "settings-colors-contrast-off", "settings-colors-locked", "settings-colors-p3", "settings-colors-dark",
    *(f"settings-paper-{mode}-{sample}" for mode in ("srgb", "p3", "restored")
      for sample in ("type", "cursor", "selection")),
    "settings-terminal-14",
    "settings-terminal-advanced",
    "settings-terminal-leading",
    "settings-terminal-fallback",
    "settings-terminal-added",
    "settings-terminal-reordered",
    "settings-terminal-spacing-reset",
    "settings-terminal-synthesis",
    "settings-terminal-cursor",
    "settings-blink-drag", "settings-terminal-blink",
    "settings-terminal-custom",
    "settings-terminal-effects",
    "title-generated", "title-reported", "title-renamed", "shell-new-split",
    "settings-restore", "settings-restore-on", "settings-restore-zh",
    "palette-restore-sessions", "palette-restore-disable", "restore-editor", "restore-logs",
    "path-browser-middle", "path-browser-selection", "path-browser-long-hint",
    "path-browser-wheel", "path-browser-drag", "path-browser-bottom", "path-browser-faded",
    "path-browser-replaced",
    "path-browser", "path-browser-ime-ended", "path-browser-complete", "path-browser-folder", "path-browser-file",
    "path-browser-recent", "path-browser-removed", "path-browser-hidden", "path-browser-empty",
    "path-browser-ime", "path-browser-chinese", "path-browser-scroll", "path-browser-zh",
    "directory-from-popup", "path-inserted", "settings-path-browser", "settings-path-browser-off", "settings-path-browser-zh",
    "settings-titles", "settings-titles-reported", "settings-shell-error", "settings-shell",
    "settings-shell-selection", "settings-shell-ime", "settings-shell-zh",
    "palette-option-key", "key-sequence", "key-sequence-single", "key-sequence-expanded", "key-sequence-hidden",
    "resize-held", "resize-committed", "resize-live",
    "settings-keyboard", "settings-keyboard-options", "settings-keyboard-left", "settings-keyboard-zh",
    "settings-resizing-off", "settings-links", "settings-links-options", "settings-links-never",
    "settings-selection", "settings-selection-options", "settings-selection-inverse",
    "settings-selection-zh",
    "settings-scrolling", "settings-scrolling-on", "settings-scrolling-options",
    "settings-scrolling-64", "settings-scrolling-zh",
    "settings-themes", "settings-themes-dark", "settings-themes-menu", "settings-themes-chroma", "settings-themes-editor",
    "settings-themes-invalid", "settings-themes-custom", "settings-themes-conflict", "settings-terminal", "settings-shortcuts",
    "settings-integrations",
    "agent-session-clear", "agent-session-rotated",
    "settings-agents-reading", "settings-agents-default", "settings-agents-template", "settings-agents-outdated",
    "settings-agents-updating", "settings-agents-error", "settings-agents-current",
    "settings-agents-revisited", "settings-agents-unsupported", "settings-agents-unsupported-zh",
    "settings-agents-status-error", "settings-agents-restored",
    "settings-web-enabling", "settings-web-rejected", "settings-web-rotating", "settings-web-disabling",
    "settings-web-enabled", "settings-web-enabled-dark", "settings-web-revealed",
    "settings-web-drag", "settings-web-selected", "settings-web-qr", "settings-web-private",
    "settings-web-copied", "settings-web-expired", "settings-web-rotated", "settings-web-starting",
    "settings-web-local", "settings-web-relay", "settings-web-retry", "settings-web-failed",
    "settings-web-disconnected", "settings-web-zh", "settings-web-dark", "settings-web-relay-selection",
    "settings-schedules",
    "settings-integrations-manual",
    "settings-integrations-manual-ime",
    "settings-integrations-manual-selection",
    "settings-integrations-qr",
    "settings-integrations-dark",
    "settings-integrations-scan-start",
    "settings-integrations-scan-failed",
    "settings-integrations-qr-zh",
    "settings-integrations-feishu-change",
    "settings-integrations-feishu-change-editor",
    "settings-integrations-feishu-saving",
    "settings-integrations-feishu-rejected",
    "settings-schedules-paused",
    "settings-schedules-unsupported",
    "settings-integrations-unsupported",
    "settings-integrations-feishu-unsupported",
    "settings-integrations-feishu-top",
    "settings-integrations-feishu-oauth",
    "settings-integrations-feishu-oauth-copy",
    "settings-integrations-feishu-oauth-consent",
    "settings-integrations-feishu-oauth-active",
    "settings-integrations-feishu-oauth-refreshing",
    "settings-integrations-feishu-oauth-error",
    "settings-integrations-feishu-oauth-success",
    "settings-integrations-feishu-oauth-zh",
    "settings-integrations-feishu-oauth-revoked",
    "settings-integrations-feishu-waiting",
    "settings-integrations-feishu-paused",
    "settings-integrations-feishu-missing",
    "settings-integrations-feishu-grant",
    "settings-integrations-feishu-checking",
    "settings-integrations-feishu-unavailable",
    "settings-integrations-feishu-unchecked",
    "settings-integrations-feishu-grant-start",
    "settings-integrations-feishu-grant-failed",
    "settings-integrations-feishu-grant-verified",
    "settings-integrations-feishu-collaborators",
    "settings-integrations-feishu-collaborators-zh",
    "settings-integrations-feishu-collaborators-empty",
    "settings-integrations-feishu-advanced",
    "settings-integrations-feishu-groups",
    "settings-integrations-feishu-invalid",
    "settings-integrations-feishu-draft",
    "settings-integrations-feishu-preview",
    "settings-integrations-feishu-failed",
    "settings-integrations-feishu-zh",
    "settings-integrations-feishu-dark",
    "settings-integrations-connected",
    "settings-schedules-connected",
    "settings-schedules-defaults-clean",
    "settings-schedules-defaults-mode",
    "settings-schedules-defaults-group",
    "settings-schedules-defaults-menu",
    "settings-schedules-defaults-long",
    "settings-schedules-defaults-unknown",
    "settings-schedules-defaults-saved",
    "settings-schedules-defaults-dirty",
    "settings-schedules-defaults-reset",
    "settings-schedules-defaults-invalid",
    "settings-schedules-defaults-title",
    "settings-schedules-defaults-checking",
    "settings-schedules-defaults-failed-zh",
    "settings-schedules-defaults-disabled-dark",
    "settings-schedules-editor",
    "settings-schedules-selection",
    "settings-schedules-pickers",
    "settings-schedules-group",
    "settings-schedules-prompt",
    "settings-schedules-prompt-ime",
    "settings-schedules-prompt-long",
    "settings-schedules-reminder",
    "settings-schedules-script",
    "settings-schedules-validation",
    "settings-schedules-trigger-once",
    "settings-schedules-trigger-once-zh",
    "settings-schedules-trigger-macro",
    "settings-schedules-trigger-interval-dark",
    "settings-schedules-trigger-fallback",
    "settings-schedules-trigger-title-error",
    "settings-schedules-trigger-zone-error",
    "settings-schedules-trigger-range",
    "settings-schedules-trigger-once-error",
    "settings-schedules-trigger-interval-error",
    "settings-schedules-trigger-corrected",
    "settings-schedules-trigger-agent",
    "settings-schedules-new-zh",
    "settings-schedules-delete",
    "settings-schedules-ledger",
    "settings-schedules-ledger-zh",
    "settings-schedules-empty",
    "settings-schedules-runs",
    "settings-schedules-runs-zh",
    "settings-schedules-runs-dark",
    "settings-schedules-runs-empty",
    "settings-schedules-runs-live",
    "settings-schedules-runs-range",
    "settings-schedules-delete-dismiss",
    "settings-schedules-error",
    "settings-schedules-chinese",
    "settings-host-connecting", "settings-host-connect-error", "settings-host-timeout",
    "settings-host-auth", "settings-host-auth-zh", "settings-host-online", "settings-host-menu",
    "settings-host-menu-end", "settings-host-menu-held", "settings-host-menu-cancel",
    "settings-host-renamed", "settings-host-edit-error", "settings-host-retry",
    "settings-host-recovered", "settings-host-disconnected", "settings-host-menu-offline",
    "settings-remoteHosts",
    "settings-remoteHosts-reading",
    "settings-remoteHosts-dark",
    "settings-remoteHosts-chinese",
    "settings-remoteHosts-invalid",
    "settings-remoteHosts-draft",
    "settings-remoteHosts-revealed", "settings-remoteHosts-masked", "settings-remoteHosts-rotated",
    "settings-remoteHosts-partial", "settings-remoteHosts-partial-restored",
    "settings-remoteHosts-cleartext",
    "settings-remoteHosts-applying", "settings-remoteHosts-apply-edit",
    "settings-remoteHosts-apply-reply", "settings-remoteHosts-unauthorized",
    "settings-remoteHosts-reconnecting",
    "settings-remoteHosts-deploy",
    "settings-remoteHosts-deploy-closed",
    "settings-remoteHosts-directory", "settings-remoteHosts-directory-dark",
    "settings-remoteHosts-directory-chinese", "settings-remoteHosts-directory-empty",
    "settings-remoteHosts-directory-loading", "settings-remoteHosts-directory-refreshing",
    "settings-remoteHosts-directory-unavailable", "settings-remoteHosts-directory-replaced",
    "settings-remoteHosts-route-relay", "settings-remoteHosts-route-held",
    "settings-remoteHosts-route-direct",
    "settings-remoteHosts-route-range", "settings-remoteHosts-route-ime",
    "settings-remoteHosts-route-token", "settings-remoteHosts-route-replaced",
    "settings-remoteHosts-route-revealed", "settings-remoteHosts-route-optional",
    "settings-remoteHosts-lan",
    "settings-remoteHosts-loopback",
    "settings-remoteHosts-loopback-fixed",
    "settings-remoteHosts-lan-saving", "settings-remoteHosts-lan-rejected",
    "settings-remoteHosts-connected",
    "settings-remoteHosts-failed",
    "settings-remoteHosts-locked",
    "settings-remoteHosts-remove",
    "settings-remoteHosts-add",
    "settings-remoteHosts-qr-menu", "settings-remoteHosts-qr-held",
    "settings-remoteHosts-imported",
    "settings-remoteHosts-bare-address",
    "settings-remoteHosts-edit",
    "settings-remoteHosts-offline",
    "settings-developer", "settings-developer-enabled", "settings-developer-details",
    "settings-developer-folded", "settings-developer-cached", "settings-developer-zh",
    "settings-developer-dark", "settings-developer-off", "lights-hover", "lights-pressed", "lights-cancel",
    "lights-window-leave", "lights-held-leave", "lights-close-chord", "lights-minimize-cross", "lights-minimize-reenter",
    "lights-minimize-held", "lights-zoom-held", "lights-option-held", "lights-drag-out",
    "lights-option", "lights-fullscreen", "lights-exit", "lights-inactive",
    "lights-settings", "maximized", "restored", "fullscreen-hidden", "fullscreen-reenter", "fullscreen-away",
    "fullscreen-leave", "fullscreen-settings",
    "tile-menu", "tile-highlight", "tile-chinese", "tile-left", "tile-drag", "tile-quarter", "tile-recovered",
    "tile-keyboard-over-pointer", "tile-pointer-return", "tile-item-outside", "tile-item-return",
    "tile-item-cross", "tile-item-released",
    "tile-keyboard-column", "tile-keyboard-wrap", "tile-keyboard-back",
    "tile-return", "tile-settings", "tile-item-held", "tile-keyboard-stay", "tile-closing", "tile-dismissed",
    "tile-middle-click",
    "fullscreen-drag-held", "fullscreen-drag-release", "fullscreen-cancel-held", "fullscreen-cancelled",
    "app-menu-edit-field", "app-menu-find", "app-menu-find-zh", "app-menu-find-next",
    "app-menu-fugue", "app-menu-file", "app-menu-edit", "app-menu-view",
    "app-menu-help", "app-menu-help-zh",
    "app-menu-customize", "app-menu-scheme", "app-menu-tabs", "app-menu-panes",
    "app-menu-interface", "app-menu-tabs-hover", "app-menu-tabs-left",
    "app-menu-session", "app-menu-session-host", "app-menu-session-back",
    "app-menu-pane", "app-menu-window", "app-menu-windows", "app-menu-minimized", "app-menu-zh", "app-menu-dark", "app-menu-fullscreen", "app-menu-exit",
)


def selected_row(image, bottom=196, *, min_red=50):
    """Find the extent of the first filled accent row, ignoring text and caret pixels."""
    rgb = image.convert("RGB").resize((1280, 800))
    points = []
    for y in range(120, bottom):
        xs = []
        for x in range(460, 820):
            r, g, b = rgb.getpixel((x, y))
            if b > r + 48 and b > g + 50 and b > 120 and r > min_red:
                xs.append(x)
        if len(xs) > 185:
            points.append((xs[0], xs[-1], y))
    if not points:
        raise AssertionError("No selected command found")
    left, right, ys = zip(*points)
    return min(left), min(ys), max(right), max(ys)


def compare_surfaces(name, baseline, shot):
    settings = "settings" in name
    size = SETTINGS_SIZE if settings else (1280, 800)
    mac = srgb_reference(baseline).resize(size)
    win = srgb_reference(shot).resize(size)
    # Stay clear of platform-dependent glyphs, shell text and controls.
    samples = [(210, 490), (550, 36)] if settings else [(500, 5), (580, 350), (100, 550)]
    if settings:
        samples.extend([(26, 26), (49, 26), (72, 26)])
    for pos in samples:
        a, b = mac.getpixel(pos), win.getpixel(pos)
        if max(abs(x - y) for x, y in zip(a, b)) > 5:
            raise AssertionError(f"{name} surface at {pos} was {b}, expected {a}")


def floating_edges(image):
    """Measure the floating surface independently of the Rust layout model."""
    rgb = image.convert("RGB").resize((1280, 800))
    # The light theme's paper is brighter than either the inactive pane or its shadow.
    xs = [x for x in range(9, 1272) if rgb.getpixel((x, 413))[1] >= 242]
    ys = [y for y in range(95, 791) if rgb.getpixel((1010, y))[1] >= 242]
    if not xs or not ys:
        raise AssertionError("No floating surface")
    return min(xs), min(ys), max(xs), max(ys)


def pane_menu(name, image):
    """Check enabled and disabled text contrast on all three pane header menus."""
    view = image.convert("RGB").resize((1280, 800))
    origin = 980 if name == "pane-menu-partner" else 490
    if name == "pane-menu-single":
        centers = (85, 110, 135, 169, 194, 228, 253, 287)
        disabled = {5, 6, 7}
    else:
        centers = (85, 110, 135, 160, 185, 219, 244, 278, 303, 337)
        disabled = {5, 6} if name == "pane-menu-zoomed" else set()
    for i, y in enumerate(centers):
        # The glyph rasterizer may differ with DPI. Sample inside the text column.
        ink = view.crop((origin + 32, y - 9, origin + 140, y + 9)).getchannel("G").getextrema()[0]
        if ink > 201 or (ink > 120) != (i in disabled):
            raise AssertionError(f"{name} row {i} has unexpected contrast ({ink})")


def srgb_reference(img):
    """Convert tagged Mac display captures to the Windows swap chain's sRGB space."""
    profile = img.info.get("icc_profile")
    rgb = img.convert("RGB")
    if profile:
        rgb = ImageCms.profileToProfile(rgb, ImageCms.getOpenProfile(BytesIO(profile)),
                                        ImageCms.createProfile("sRGB"))
    return rgb


def difference_percent(mac, win):
    # A diagnostic for manual review, never an automatic visual pass threshold.
    with Image.open(mac) as baseline, Image.open(win) as shot:
        reference = srgb_reference(baseline).resize(shot.size, Image.Resampling.LANCZOS)
        diff = ImageChops.difference(reference, shot.convert("RGB"))
        red, green, blue = diff.split()
        hist = ImageChops.lighter(ImageChops.lighter(red, green), blue).histogram()
        return round(100 * sum(hist[25:]) / sum(hist), 2)


def pane_action(name, shot):
    view = shot.convert("RGB").resize((1280, 800))
    green = view.getchannel("G")
    if name.endswith("-search"):
        # The first two matches have right-aligned key bindings and one selected row.
        if green.getpixel((632, 166)) >= 165 or green.getpixel((632, 196)) < 190:
            raise AssertionError(f"{name} expected just the first row selected")
        for y in (166, 196):
            lo, hi = green.crop((733, y - 7, 790, y + 7)).getextrema()
            if hi - lo < 40:
                raise AssertionError(f"{name} missing shortcut on row at {y}")
        return
    # Background samples distinguish the focused pane from inactive panes.
    points = [(120, 240), (120, 645), (420, 240), (900, 240)]
    expected = {
        "pane-action-left": (0, 1, 2),
        "pane-action-up": (0, 2),
        "pane-action-focus": (1,),
        "pane-action-move": (0, 2),
        "pane-action-best-fit": (2,),
    }[name]
    samples = [green.getpixel(p) for p in points]
    if min(samples[i] for i in expected) - max(v for i, v in enumerate(samples) if i not in expected) < 4:
        raise AssertionError(f"{name} wrong pane highlighted {samples}")
    # A two- or three-icon stack must leave a clear gap before the second tab's title.
    end = 484 if name == "pane-action-left" else 491
    if green.crop((end, 15, end + 4, 31)).getextrema()[0] < 190:
        raise AssertionError(f"{name} icon stack overlaps the caption")
    if green.crop((end + 5, 15, end + 54, 31)).getextrema()[0] > 160:
        raise AssertionError(f"{name} missing tab caption")


def close_background(directory):
    """Check the program, target, pointer direction, click feedback and surviving shell."""
    def frame(name):
        with Image.open(directory / f"close-background-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    def ink(image, box):
        return sum(image.crop(box).convert("L").histogram()[:175])

    normal, hover, pressed = (frame(n) for n in ("prompt", "arrow", "pressed"))
    if ink(normal, (24, 180, 36, 192)) < 35 or ink(normal, (159, 179, 172, 192)) < 90:
        raise AssertionError("Missing Codex glyph or navigation arrow in the sidebar prompt")
    # CloseConfirmationView uses plain buttons. Hover keeps the label colour,
    # and only the held button dims, including its glyph or capsule.
    def darkest(image, box):
        return image.crop(box).getchannel("G").getextrema()[0]

    for key, box in (("arrow-held", (159, 179, 172, 192)), ("cancel", (38, 209, 104, 228)),
                     ("pressed", (143, 209, 223, 228)), ("chord", (143, 209, 223, 228))):
        base = darkest(normal, box)
        if darkest(frame(key), box) - base < 27:
            raise AssertionError(f"Missing close confirmation press feedback in {key}")
        if any(abs(darkest(image, box) - base) > 5 for image in (hover, frame("outside"))):
            raise AssertionError(f"Hover or cross-button drag changed the resting colour in {key}")
    bottom = frame("bottom")
    fading = frame("fading")
    for box in ((251, 682, 302, 700), (125, 612, 255, 646)):
        if not darkest(bottom, box) + 40 < darkest(fading, box) < 185:
            raise AssertionError("Cancel should leave a partially visible popover after 30 ms")
    if ink(bottom, (256, 685, 300, 698)) < 90 or any(
        bottom.getpixel((213, 714))[1] - bottom.getpixel((x, 714))[1] < 6 for x in (205, 221)
    ):
        raise AssertionError("The lower tab needs a popover above it with a downward tip")
    go, closed = frame("go"), frame("closed")
    if go.getpixel((114, 158))[1] - go.getpixel((114, 91))[1] < 7 or ink(go, (365, 44, 453, 59)) < 100:
        raise AssertionError("The arrow did not reveal the busy background pane")
    if closed.getpixel((114, 91))[1] < 245 or ink(closed, (21, 116, 62, 131)) > 10:
        raise AssertionError("Closing Review must retain the original session")
    if ink(closed, (249, 60, 330, 71)) < 135:
        raise AssertionError("The original terminal did not render its reply after closing Review")


def quit_alert(directory):
    """Test the alert's own client area, distinct from the workspace behind it."""
    frames = {}
    for name, rows, dark, cancel in (("close-confirm-quit", 2, False, False),
                                    ("quit-alert-pressed", 2, False, False),
                                    ("quit-alert-quit-held", 2, False, False),
                                    ("quit-alert-quit-out", 2, False, False),
                                    ("quit-alert-refocused", 2, False, False),
                                    ("quit-alert-cancel", 2, False, True),
                                    ("quit-alert-many", 7, True, False),
                                    ("quit-alert-changed", 7, True, True),
                                    ("quit-alert-shorter", 3, True, True)):
        height = 180 + rows * 17
        with Image.open(directory / f"{name}.png") as shot:
            if abs(shot.height * 324 / shot.width - height) > 2:
                raise AssertionError(f"Unexpected alert dimensions at {name}: {shot.size}")
            frame = shot.convert("RGB").resize((324, height))
        frames[name] = frame
        if (frame.getpixel((30, 30))[1] < 100) != dark:
            raise AssertionError(f"{name} appearance did not follow its workspace")
        red, green, blue = frame.getpixel((143, 63))
        if red < 225 or not 145 < green < 215 or blue > 85:
            raise AssertionError("Missing warning icon")
        for x in (35, 275):
            r, g, b = frame.getpixel((x, height - 31))
            if (b - r > 120) != ((x == 35) == cancel):
                raise AssertionError(f"Wrong default button at {name}")
        for y in [101] + [124 + i * 17 for i in range(rows)]:
            lo, hi = frame.crop((65, y-5, 260, y+6)).convert("L").getextrema()
            if hi - lo < 70:
                raise AssertionError(f"Missing title or program at {name}, y={y}")
    if frames["close-confirm-quit"].getpixel((35, 183))[1] - frames["quit-alert-pressed"].getpixel((35, 183))[1] < 10:
        raise AssertionError("No press feedback on Cancel")
    def blue(name):
        return frames[name].getpixel((275, 183))[2]
    if min(blue("quit-alert-quit-out"), blue("quit-alert-refocused")) - blue("quit-alert-quit-held") < 15:
        raise AssertionError("Quit press survived a drag out or a change of activation")
    tail = (121, 218, 201, 234)
    if frames["quit-alert-many"].crop(tail).tobytes() == frames["quit-alert-changed"].crop(tail).tobytes():
        raise AssertionError("The localized remaining task count did not refresh")


def close_confirmation(name, shot):
    # Check each popover against its own button or session anchor.
    x, y = {
        "window": (184, 132), "tab": (717, 136), "session": (621, 141),
        "pane": (1211, 165), "others": (1196, 165),
        "zh": (671, 164), "tabs": (388, 122),
    }[name.removeprefix("close-confirm-")]
    view = shot.convert("RGB").resize((1280, 800))
    button = view.crop((x - 62, y - 9, x + 62, y + 9))
    ink = sum(1 for i in range(button.width) for j in range(button.height)
              for r, g, b in [button.getpixel((i, j))] if r - g > 70 and r - b > 45)
    if ink < 100:
        raise AssertionError(f"{name} missing red action at the target")
    if name == "close-confirm-zh" and view.getpixel((540, 166))[1] > 90:
        raise AssertionError("Chinese close prompt did not follow dark mode")


def transfer_state(name, shot):
    step = name.removeprefix("pane-transfer-")
    view = shot.convert("RGB").resize((1280, 800)).getchannel("G")
    if step in ("new", "joined", "floating"):
        if view.getpixel((643, 24)) < 241:
            raise AssertionError(f"{name} selection moved to the wrong tab")
        left, middle, right = (view.getpixel(p) for p in [(230, 565), (755, 475), (1110, 475)])
        if (left > 241, middle > 241, right > 241) != {
            "new": (True, True, True), "joined": (False, True, True), "floating": (False, False, True)
        }[step]:
            raise AssertionError(f"{name} focused pane or receiving layer is wrong")
        return
    active_rows = [y for y in (145, 165, 180) if view.getpixel((698, y)) < 150]
    expected = {"empty": [], "filtered": [180], "back": [165], "zh": [145], "picker": [145]}
    if active_rows != expected[step]:
        raise AssertionError(f"{name} selected rows {active_rows}")
    if step == "empty" and view.crop((555, 154, 710, 172)).getextrema()[0] > 175:
        raise AssertionError("Missing empty pane destination message")
    if step in ("picker", "filtered", "zh"):
        for y in (150, 180):
            lo, hi = view.crop((488, y - 7, 572, y + 7)).getextrema()
            if hi - lo < 70:
                raise AssertionError(f"{name} missing destination at {y}")


def active_border(name, shot):
    """Verify an inside 2 pt stroke on exactly one pane, including zoom and float."""
    view = shot.convert("RGB").resize((1280, 800))
    role = name.removeprefix("pane-border-")
    if role == "palette":
        if view.getpixel((760, 162))[2] - view.getpixel((760, 162))[1] < 65:
            raise AssertionError("Missing active edge command selection")
        return
    x, width = 8, 628
    y, height = 46, 746
    if role in ("right", "moved"):
        x = 644
    if role in ("single", "zoom"):
        width = 1264
    if role == "float":
        y, height = 195, 448

    def stroke(pos):
        r, g, b = view.getpixel(pos)
        return b - r > 125 if role in ("single", "left", "right") else r - g > 110

    def sides(start, span):
        return [start, start + 1, start + span - 2, start + span - 1]

    horizontal = [i for i in range(1280) if stroke((i, 467))]
    vertical = [i for i in range(42, 800) if stroke((x + width // 2, i))]
    if horizontal != sides(x, width) or vertical != sides(y, height):
        raise AssertionError(f"{role} border at {horizontal}, {vertical}")
    if stroke((x, y)) or stroke((x + width - 1, y)):
        raise AssertionError(f"{role} has a square corner")


def border_controls(directory):
    def frame(name):
        with Image.open(directory / f"settings-border-{name}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    for state, y in (("active", 250), ("choices", 290), ("transition", 372)):
        r, g, b = frame(state).getpixel((682, y))
        if b - g < 65 or b - r < 40:
            raise AssertionError(f"Missing pane border switch or selection in {state}")
    custom = frame("custom")
    padding = frame("padding")
    for view in (custom, padding):
        if max(abs(a - b) for a, b in zip(view.getpixel((685, 330)), (76, 139, 245))) > 2:
            raise AssertionError("Missing custom highlight color swatch")
    for box in [(574, 61, 607, 82), (652, 61, 687, 82), (639, 360, 680, 380)]:
        diff = ImageChops.difference(custom.crop(box), padding.crop(box))
        if not diff.getbbox():
            raise AssertionError(f"Padding or transition field did not change at {box}")


def sidebar_gestures(directory):
    def shot(suffix):
        with Image.open(directory / f"gesture-{suffix}.png") as image:
            return image.convert("RGB")

    opened = shot("left")
    if shot("revealed").size != opened.size or abs(shot("hidden").width / opened.width - 1040 / 1280) > 0.005:
        raise AssertionError("Resizing the left sidebar did not preserve terminal width")
    for name in ("right", "right-hidden", "zoom", "restore", "disabled"):
        if shot(name).size != opened.size:
            raise AssertionError(f"Window width changed during {name}")

    def frame(suffix):
        return shot(suffix).resize((1280, 800))

    # The center gap disappears while zoomed. A disabled gesture cannot re-open the sidebar.
    zoom = frame("zoom").getpixel((640, 125))
    for suffix in ("right-hidden", "restore", "disabled"):
        view = frame(suffix)
        if zoom[0] - view.getpixel((640, 125))[0] < 4 or view.getpixel((1200, 125)) != zoom:
            raise AssertionError(f"Unexpected split or sidebar layout after {suffix}")
    for suffix in ("editor", "editor-off"):
        view = frame(suffix)
        canvas = (28, 54, 92)
        if view.getpixel((875, 125)) != canvas:
            raise AssertionError("Missing terminal program background")
        enabled = suffix == "editor"
        if (view.getpixel((875, 25)) == canvas) != enabled:
            raise AssertionError(f"Unexpected pane header surface in {suffix}")
        if enabled and view.convert("L").crop((676, 16, 750, 37)).getextrema()[1] < 180:
            raise AssertionError("Dark program surface needs a light pane title")
        # This fixture runs with two columns and a hidden right sidebar.
        # The toggle must use the upper-right editor's header contrast.
        lo, hi = view.getchannel("G").crop((1246, 17, 1264, 33)).getextrema()
        if (enabled and hi < 155) or (not enabled and lo > 155):
            raise AssertionError(f"Right toggle lost contrast over {suffix}")


def interface_sections(directory):
    def frame(suffix):
        with Image.open(directory / f"settings-interface-{suffix}.png") as image:
            return image.convert("RGB").resize(SETTINGS_SIZE)

    for suffix, selected in [
        ("", 0), ("-bright", 1), ("-twilight", 2), ("-menu", 2), ("-taskbar", 2),
        ("-tray", 2), ("-zh", 0), ("-dark", 0),
    ]:
        image = frame("icon" + suffix)
        for index, x in enumerate((354, 530, 652)):
            for y in (88, 154):
                r, g, b = image.getpixel((x, y))
                if (b - g > 55) != (index == selected):
                    raise AssertionError(f"Incorrect app icon selection ring {suffix} at {(x, y)}")
            for y in (71, 176):
                r, g, b = image.getpixel((x, y))
                if b - r > 55:
                    raise AssertionError(f"Wallpaper outside the card {suffix} at {(x, y)}")
        for x in (296, 399, 531):
            if min(image.getpixel((x, 108))) < 170:
                raise AssertionError(f"Missing light icon preview {suffix} at {x}")
        for x in (348, 650):
            if max(image.getpixel((x, 108))) > 75:
                raise AssertionError(f"Missing dark icon preview {suffix} at {x}")
    for name in ("palette-app-icon", "palette-icon-visibility"):
        for suffix, selected in (("", 0), ("-saved", 1)):
            with Image.open(directory / f"{name}{suffix}.png") as image:
                page = image.convert("RGB").resize((1280, 800))
                for index, y in enumerate((148, 181, 211)):
                    r, g, b = page.getpixel((486, y))
                    if (b - g > 65 and b - r > 40) != (index == selected):
                        raise AssertionError(f"{name}{suffix} did not select the current option")
    for suffix, show, keep in [
        ("", True, False), ("-both", True, True), ("-hidden", False, False),
        ("-keep", False, True), ("-zh", False, True), ("-dark", False, True),
    ]:
        image = frame("startup" + suffix)
        for y, expected in [(329, show), (369, keep)]:
            r, g, b = image.getpixel((679, y))
            if (b - g > 65 and b - r > 40) != expected or (not expected and min(r, g, b) < 220):
                raise AssertionError(f"Incorrect startup switch in startup{suffix} at {y}: {(r,g,b)}")

    for name, x, y in [("window", 679, 137), ("window", 679, 377), ("panes", 679, 325),
                       ("swipe", 690, 176), ("language", 694, 225), ("icon-menu", 694, 209)]:
        r, g, b = frame(name).getpixel((x, y))
        if b - g < 65 or b - r < 40:
            raise AssertionError(f"Missing active switch or menu selection in {name} at {(x, y)}")
    for name, x, y in [("window", 553, 283), ("panes", 663, 90),
                       ("panes", 578, 418), ("motion", 690, 418), ("zh", 686, 418)]:
        r, g, b = frame(name).getpixel((x, y))
        if b - g < 80 or b - r < 100:
            raise AssertionError(f"Missing selected segment in {name} at {(x, y)}")
    before = frame("swipe-alt").convert("L")
    after = frame("disabled").convert("L")
    box = (245, 160, 705, 191)
    if after.crop(box).getextrema()[0] - before.crop(box).getextrema()[0] < 40:
        raise AssertionError("Sidebar gesture row failed to dim")
    if frame("disabled").getpixel((678, 519))[1] < 160:
        raise AssertionError("Disabled trackpad switch is still on")


def feishu_registration(directory, *, forms_only=False):
    """Check the Mac-sized QR tile, labels and distinct registration states."""
    def frame(state):
        with Image.open(directory / f"settings-integrations-{state}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    def ink(im, box):
        return sum(im.crop(box).convert("L").histogram()[:180])

    def accent(im, box):
        return sum(count for count, (r,g,b) in im.crop(box).getcolors(740*572)
                   if b-g > 65 and b-r > 40)

    for state in ("qr", "qr-zh"):
        shot = frame(state)
        tile = shot.crop((257, 346, 407, 496)).convert("L")
        if tile.histogram()[255] < 17000 or tile.histogram()[0] < 3600:
            raise AssertionError(f"{state} is missing the white tile or its modules")
        # The fixture uses 29 modules at 3 px each and a white quiet zone.
        # Verify the finder patterns instead of accepting any patch of black.
        for x, y in ((32, 32), (98, 32), (32, 98)):
            for row in range(7):
                for col in range(7):
                    dark = max(abs(row-3), abs(col-3)) != 2
                    if (tile.getpixel((x+3*col+1, y+3*row+1)) < 100) != dark:
                        raise AssertionError(f"{state} QR finder missing at {(x, y)}")
        if accent(shot, (418,441,542,469)) < 1400 or ink(shot,(544,440,610,471)) < 60:
            raise AssertionError(f"{state} open or cancel button is clipped")
    # Moving the highlight must leave the checkmark beside the saved
    # selection. Reopening after Return aligns the chosen row to the button.
    for state, center in (("highlight", 393), ("selected", 367)):
        with Image.open(directory / f"settings-platform-{state}.png") as shot:
            menu = shot.convert("RGB").resize(SETTINGS_SIZE)
        if accent(menu, (524, center-11, 713, center+11)) < 3300:
            raise AssertionError(f"Platform {state} lost the highlighted Lark row")
        def checkmark(y):
            return menu.crop((530, y-7, 545, y+7)).convert("L").getextrema()
        if state == "highlight":
            if checkmark(center-26)[0] > 130 or checkmark(center)[1] > 165:
                raise AssertionError("Platform selection changed before Return")
        elif checkmark(center)[1] < 190 or checkmark(center-26)[0] < 180:
            raise AssertionError("Platform checkmark did not follow the selected row")
    def picker_frame(state):
        with Image.open(directory / f"settings-{state}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    import runpy
    runpy.run_path(str(SCENARIOS))["windows_service_picker"](picker_frame)
    service_input_fields(directory, manual_only=forms_only)
    if forms_only:
        return
    start = frame("scan-start")
    if ink(start, (246,485,264,504)) < 15 or ink(start, (271,487,496,506)) < 200:
        raise AssertionError("Registration progress or text missing")
    failed = frame("scan-failed")
    # Escape/failure returns to the unscrolled card, unlike the active scan.
    if ink(failed, (246,511,264,530)) < 60 or ink(failed, (636,505,706,539)) < 100:
        raise AssertionError("Registration warning or retry button missing")
    change = frame("feishu-change")
    if ink(change,(646,449,712,475)) < 120 or accent(change,(247,473,438,514)) < 3000:
        raise AssertionError("The compact switch bot card is missing")
    task_sheet_fields(directory)
    schedule_inspection(directory)
    schedule_defaults(directory)
    for state in ("manual", "feishu-change-editor"):
        editor = frame(state)
        if ink(editor,(687,428,708,449)) < 24 or ink(editor,(361,514,507,541)) < 135:
            raise AssertionError(f"{state} missing the secret visibility or copy control")
        enabled = accent(editor,(613,516,709,541)) > 1200
        if enabled != (state == "manual"):
            raise AssertionError(f"{state} connect button does not match draft completeness")



def service_input_fields(directory, *, manual_only=False):
    """Only the dragged substring should have a selection background."""
    for state, selected, prefix in (
        ("integrations-manual-selection", (525, 393, 567, 411), (506, 393, 521, 411)),
        ("schedules-selection", (289, 135, 324, 153), (239, 135, 283, 153)),
    ):
        if manual_only and state == "schedules-selection":
            continue
        with Image.open(directory / f"settings-{state}.png") as shot:
            image = shot.convert("RGB").resize(SETTINGS_SIZE)

        def tinted(box):
            colors = image.crop(box).getcolors(740 * 572)
            return sum(count for count, (r, g, b) in colors
                       if 165 < g < 224 and b - g > 20 and b - r > 12)

        if tinted(selected) < 170 or tinted(prefix) > 60:
            raise AssertionError(f"{state} lost the partial selection")
    with Image.open(directory / "settings-integrations-manual-ime.png") as shot:
        preedit = shot.convert("RGB").resize(SETTINGS_SIZE)
    if sum(preedit.crop((525, 393, 549, 411)).convert("L").histogram()[:180]) < 35:
        raise AssertionError("App ID is missing Chinese composition after the prefix")


def task_sheet_fields(directory):
    """Editing, scrolling and validation must not displace the sheet controls."""
    def frame(suffix):
        with Image.open(directory / f"settings-schedules-{suffix}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    def count(im, rect, predicate):
        return sum(n for n, rgb in im.crop(rect).getcolors(740*572) if predicate(*rgb))

    def accent(r, g, b):
        return b - g > 60 and b - r > 36

    def selected(r, g, b):
        return 165 < g < 224 and b - g > 20 and b - r > 12

    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_schedule_editor"](frame)
    scenarios["windows_agent_picker"](frame)
    for state in ("editor", "selection", "group", "prompt", "prompt-ime",
                  "prompt-long", "script", "validation", "reminder", "new-zh"):
        im = frame(state)
        if count(im, (569, 518, 656, 551), accent) < 535:
            raise AssertionError(f"{state} lost the pinned save action")
        if count(im, (89, 22, 295, 63), lambda r,g,b: g < 150) < 155:
            raise AssertionError(f"{state} lost the sheet header")
        if im.getpixel((35, 175))[1] > 211:
            raise AssertionError(f"{state} has no modal dimming")
    if count(frame("pickers"), (196, 110, 476, 384), accent) < 1800:
        raise AssertionError("No highlighted agent row in popup")
    if count(frame("validation"), (87, 513, 515, 553), lambda r,g,b: r-g > 61 and r-b > 61) < 50:
        raise AssertionError("Missing inline precondition warning")
    for state in ("prompt", "prompt-long", "script"):
        if count(frame(state), (96, 114, 643, 508), selected) < 240:
            raise AssertionError(f"Multiline selection missing in {state}")

    def red(r, g, b):
        return r - g > 60 and r - b > 55

    for name in ("once", "once-zh", "macro", "interval-dark", "fallback", "title-error",
                 "zone-error", "range", "once-error", "interval-error", "corrected", "agent"):
        shot = frame("trigger-" + name)
        if count(shot, (569, 518, 656, 551), accent) < 480:
            raise AssertionError(f"Trigger {name} displaced the pinned save button")
        error = count(shot, (87, 511, 512, 555), red)
        if (error > 40) != (name.endswith("-error") or name == "range"):
            raise AssertionError(f"Trigger {name} unexpected footer warning ({error})")
    if count(frame("trigger-range"), (90, 524, 194, 545), selected) < 230:
        raise AssertionError("Missing selection on the cron validation error")
    if count(frame("trigger-agent"), (195, 20, 477, 435), accent) < 1800:
        raise AssertionError("Unrecognized launcher lost its selected menu row")
    for name, y in (("once", 342), ("once-zh", 342), ("macro", 412),
                    ("fallback", 412), ("interval-dark", 377)):
        def preview_ink(r, g, b):
            return g > 80 if name == "interval-dark" else g < 165

        if count(frame("trigger-" + name), (230, y, 533, y + 15), preview_ink) < 280:
            raise AssertionError(f"Missing rendered title below the {name} template")
    if count(frame("trigger-title-error"), (228, 409, 637, 446), red) < 300:
        raise AssertionError("Template validation must also replace the inline preview")


def schedule_defaults(directory):
    """Compare reset, persisted and pending defaults independently of the task list."""
    def frame(name):
        with Image.open(directory / f"settings-schedules-defaults-{name}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    def count(state, rect, predicate):
        return sum(n for n, color in frame(state).crop(rect).getcolors(740 * 572) if predicate(*color))

    def accent(r, g, b):
        return b - g > 60 and b - r > 36

    def error(r, g, b):
        return r - g > 55 and r - b > 48

    # The footer and fields are stable across a reset. Exclude the clock in the preview.
    clean, reset = frame("clean"), frame("reset")
    for box in [(235, 54, 716, 192), (235, 225, 716, 552)]:
        if ImageChops.difference(clean.crop(box), reset.crop(box)).getbbox():
            raise AssertionError("Reset left changes in the defaults card")
    for state in ("clean", "dirty", "saved"):
        apply = count(state, (645, 57, 716, 106), accent) > 400
        dedicated = count(state, (670, 392, 716, 429), accent) > 35
        automatic = count(state, (670, 494, 716, 539), accent) > 35
        if (apply, dedicated, automatic) != (state == "dirty", state != "clean", state != "saved"):
            raise AssertionError(f"Incorrect apply, workspace or calendar state in {state}")
    for state, box in [("invalid", (239, 445, 711, 480)), ("title", (453, 169, 714, 223)),
                       ("failed-zh", (240, 490, 575, 552))]:
        if count(state, box, error) < 55:
            raise AssertionError(f"Missing inline error for {state}")
    for state in ("mode", "menu"):
        if count(state, (481, 87, 735, 310), accent) < 2600:
            raise AssertionError(f"Missing selected menu option in {state}")
    # The caption now starts directly below the group ID field. Keep
    # consecutive 14pt lines separate to catch an ellipsis or lost wrap.
    for state in ("group", "unknown", "long"):
        if count(state, (456, 179, 709, 193), lambda r, g, b: g < 165) < 150:
            raise AssertionError(f"Missing group caption in {state}")
    if count("long", (456, 193, 709, 207), lambda r, g, b: g < 165) < 180:
        raise AssertionError("Long group name did not wrap")
    normal = count("clean", (580, 500, 658, 533), lambda r, g, b: g < 165)
    busy = count("checking", (580, 500, 648, 529), lambda r, g, b: g < 165)
    if normal < 65 or busy > 10:
        raise AssertionError("Check Now was not replaced during a refresh")
    if frame("disabled-dark").getpixel((352, 353))[1] > 75:
        raise AssertionError("Disabled calendar did not use dark appearance")


def schedule_inspection(directory):
    """Check list, modal boundaries and an update in the same history viewport."""
    def frame(state):
        with Image.open(directory / f"settings-schedules-{state}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)
    def count(image, box, condition):
        return sum(n for n, color in image.crop(box).getcolors(740*572) if condition(*color))
    def red(r, g, b):
        return r - g > 63 and r - b > 60
    def green(r, g, b):
        return g - r > 48 and g - b > 20
    def blue(r, g, b):
        return b - r > 65 and b - g > 25
    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_schedule_refresh"](frame)
    scenarios["windows_schedule_history_button"](frame, standalone=False)
    scenarios["windows_schedule_history_scroll"](frame)
    for state in ("ledger", "ledger-zh"):
        im = frame(state)
        if count(im, (245, 108, 714, 492), red) < 60 or count(im, (244, 110, 720, 215), green) < 10:
            raise AssertionError(f"{state} missing task badges or failure statistics")
    for state in ("runs", "runs-zh", "runs-dark"):
        im = frame(state)
        area = (120, 127, 619, 465)
        if min(count(im, area, predicate) for predicate in (red, green, blue)) < 10:
            raise AssertionError(f"{state} missing run outcome colors")
    empty, live = frame("runs-empty"), frame("runs-live")
    if count(empty, (125, 137, 604, 220), green) or count(live, (125, 137, 604, 220), green) < 10:
        raise AssertionError("Three-second history refresh did not show the completed run")
    def backdrop(state):
        # Use an empty area below the sidebar icons, independent of their stroke or tint.
        return sum(frame(state).crop((28, 458, 86, 508)).getchannel("G").getdata()) / (58*50)
    for state in ("runs", "runs-empty", "delete"):
        if backdrop(state) > 214:
            raise AssertionError(f"Missing dialog backdrop in {state}")
    if count(frame("delete"), (230, 275, 515, 427), red) < 15:
        raise AssertionError("Missing destructive action on the delete confirmation")
    if count(frame("runs-range"), (137, 180, 221, 197), lambda r,g,b: b-g > 20 and b-r > 12 and g > 155) < 230:
        raise AssertionError("Missing selected text in the history detail")
    if backdrop("delete-dismiss") < 218:
        raise AssertionError("Escape left an overlay on the task list")


def server_bot_controls(directory):
    """Check the standalone Feishu rows and the editor immediately above them."""
    def frame(state):
        with Image.open(directory / f"server-settings-bot-{state}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    def count(image, rect, predicate):
        return sum(n for n, rgb in image.crop(rect).getcolors(740 * 572) if predicate(*rgb))

    def purple(r, g, b):
        return b - g > 65 and b - r > 40

    def ink(r, g, b):
        return max(r, g, b) < 170

    controls, menu, owner, empty = [frame(s) for s in ("controls", "launcher", "owner", "unpaired-zh")]
    # The two-line description puts the switch centre at y=423.
    # Check the full track in both captures, including its top half.
    inbound = (667, 406, 718, 439)
    if count(controls, inbound, purple) < 160 or count(owner, inbound, purple) > 12:
        raise AssertionError("Inbound Feishu control did not switch off")
    if count(menu, (517, 391, 733, 426), purple) < 2400:
        raise AssertionError("The launcher did not highlight the third agent")
    if count(owner, (485, 499, 648, 524), lambda r,g,b: b-g > 20 and b-r > 15) < 900:
        raise AssertionError("The owner selection does not span the abbreviated ID")
    if count(controls, (651, 498, 711, 529), ink) < 35 or count(empty, (634, 486, 716, 538), ink) < 38:
        raise AssertionError("Missing the owner action or unpaired status")
    if count(frame("editor"), (361, 514, 507, 541), ink) < 135:
        raise AssertionError("Additional Feishu rows pushed the bot editor out of view")


def oauth_controls(directory):
    """Assert actual account and feedback ink, not just allocated row height."""
    def frame(suffix):
        with Image.open(directory / f"settings-integrations-feishu-oauth{suffix}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    def count(state, rect, predicate):
        return sum(n for n, rgb in frame(state).crop(rect).getcolors(740*572)
                   if predicate(*rgb))

    def green(r, g, b):
        return g - r > 75 and g - b > 48

    def dark(r, g, b):
        return max(r, g, b) < 182

    if count("", (605, 311, 710, 380), green) or count("-active", (607, 306, 715, 356), green) < 22:
        raise AssertionError("Missing authorization state change")
    if count("-active", (244, 352, 663, 386), dark) < 320:
        raise AssertionError("Missing the account and localized expiry details")
    if count("", (316, 395, 591, 414), dark) < 170:
        raise AssertionError("Missing the redirect URI")
    # Copied expands the right-aligned button to the left. Its pressed
    # label can be lighter than the idle Copy label.
    if count("-copy", (657, 396, 669, 414), dark) < 11 or count("", (657, 396, 669, 414), dark) > 2:
        raise AssertionError("Copy did not display the Copied label")
    if count("-refreshing", (246, 427, 492, 448), dark) >= count("-active", (246, 427, 492, 448), dark):
        raise AssertionError("Refresh did not dim the action buttons")
    if count("-error", (244, 430, 707, 451), lambda r,g,b:r-g>65 and r-b>65) < 36:
        raise AssertionError("The authorization error is missing or invisible")
    for state in ("-consent", "-success"):
        if count(state, (244, 431, 702, 451), dark) < 205:
            raise AssertionError("Missing authorization feedback " + state)
    if count("-zh", (632, 302, 712, 361), green) < 20 or count("-revoked", (632, 302, 712, 361), green):
        raise AssertionError("Revocation did not clear the dark-mode authorization badge")
    if count("-revoked", (244, 430, 707, 451), lambda r,g,b:min(r,g,b) > 88) < 90:
        raise AssertionError("Missing revocation feedback in Chinese")


def legacy_server_controls(directory):
    """A missing server feature must not look like an unconfigured bot."""
    def frame(page):
        with Image.open(directory / f"settings-{page}-unsupported.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    setup = frame("integrations")
    button = setup.crop((249, 280, 414, 300))
    muted = sum(n for n, (r, g, b) in button.getcolors(8192)
                if r > 145 and 35 < b - g < 90)
    focused = setup.crop((496, 384, 712, 417))
    if muted < 1800 or sum(n for n, (r, g, b) in focused.getcolors(8192)
                           if b - g > 80) < 100:
        raise AssertionError("Expected disabled scan and focused manual App ID")

    tasks = frame("schedules").convert("L")
    if (sum(tasks.crop((242, 70, 700, 96)).histogram()[:175]) < 400
            or tasks.crop((240, 115, 705, 525)).getextrema()[0] < 190):
        raise AssertionError("Expected a single server update notice on Scheduled Tasks")

    footer = frame("integrations-feishu")
    for y, width in ((520, 365), (534, 65)):
        line = footer.crop((330, y - 6, 330 + width, y + 6))
        if sum(n for n, (r, g, b) in line.getcolors(8192) if r - g > 60) < width // 2:
            raise AssertionError("Unsupported script feedback is missing or truncated")


def feishu_controls(directory):
    """Detect clipped forms, missing state feedback and hidden menus."""
    def frame(name):
        with Image.open(directory / f"settings-integrations-feishu-{name}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE).crop((226, 0, 737, 572))

    def expect_pixels(state, box, minimum, predicate):
        colors = frame(state).crop(box).getcolors(740 * 572)
        if sum(count for count, rgb in colors if predicate(*rgb)) < minimum:
            raise AssertionError(f"Feishu {state} missing expected pixels at {box}")

    def purple(r, g, b):
        return b - g > 65 and b - r > 40

    def red(r, g, b):
        return r - g > 80 and r - b > 80

    # Submitting credentials keeps the active button background while its text
    # becomes a spinner. A rejection scrolls the masked editor and its banner in.
    expect_pixels("saving", (386, 515, 483, 541), 1400, purple)
    expect_pixels("saving", (427, 519, 445, 537), 8, lambda r,g,b: min(r,g,b) > 172)
    expect_pixels("rejected", (14, 526, 480, 563), 85, red)
    expect_pixels("rejected", (386, 484, 483, 524), 1400, purple)
    expect_pixels("top", (395, 51, 485, 73), 15, lambda r, g, b: g - r > 75)
    expect_pixels("waiting", (380, 51, 485, 73), 15, lambda r, g, b: r - b > 100)
    # Grant rows follow the bot card. Match the destructive header, per-row
    # action and scope detail after switching language and removing one row.
    for state, top, centers in (("collaborators",370,(415,470,525)),
                                ("collaborators-zh",425,(470,525))):
        expect_pixels(state, (426, top-9, 486, top+9), 30, red)
        for y in centers:
            expect_pixels(state, (420, y-9, 481, y+9), 36, lambda r,g,b: max(r,g,b) < 176)
            expect_pixels(state, (43, y+4, 301, y+18), 95, lambda r,g,b: max(r,g,b) < 180)
    if any(red(*rgb) for rgb in frame("collaborators-empty").crop((420,320,489,550)).getdata()):
        raise AssertionError("An empty grant list still shows Revoke All")
    expect_pixels("missing", (358, 140, 484, 200), 900, purple)
    expect_pixels("zh", (350, 125, 484, 182), 900, purple)
    # The 136 pt symbol has a 6 pt white inset. Inspect the three finder
    # patterns of the 29-module fixture after normalizing display scale.
    tile = frame("grant").crop((29, 282, 177, 430)).convert("L")
    histogram = tile.histogram()
    if sum(histogram[248:]) < 14800 or sum(histogram[:80]) < 3000:
        raise AssertionError("Permission code lost the white tile or the QR modules")
    for x, y in ((31, 31), (97, 31), (31, 97)):
        for row in range(7):
            for col in range(7):
                dark = min(row, col, 6 - col, 6 - row) != 1
                if (tile.getpixel((x + 3 * col + 1, y + 3 * row + 1)) < 128) != dark:
                    raise AssertionError("Permission QR finder pattern was clipped")
    expect_pixels("grant", (186, 382, 315, 409), 1100, purple)

    def ink(r, g, b):
        return max(r, g, b) < 178

    for y in (222, 256):
        expect_pixels("missing", (426, y - 10, 480, y + 10), 28, ink)
        expect_pixels("missing", (25, y, 370, y + 15), 150, ink)
    expect_pixels("checking", (462, 145, 488, 174), 16, ink)
    expect_pixels("grant-start", (410, 206, 483, 234), 50, ink)
    expect_pixels("grant-failed", (406, 219, 479, 249), 60, ink)
    expect_pixels("grant-verified", (18, 198, 224, 215), 140, ink)
    expect_pixels("groups", (204, 368, 484, 405), 3500, purple)
    expect_pixels("invalid", (16, 339, 399, 409), 100, red)
    expect_pixels("invalid", (407, 340, 484, 408), 750, purple)
    expect_pixels("failed", (105, 509, 481, 545), 50, red)
    expect_pixels("preview", (105, 509, 481, 545), 70, lambda r, g, b: max(r,g,b) < 175)
    expect_pixels("dark", (10, 409, 484, 547), 40000, lambda r, g, b: max(r,g,b) < 90)
    if not ImageChops.difference(frame("advanced"), frame("draft")).crop((23, 481, 330, 511)).getbbox():
        raise AssertionError("Editing the footer did not update the command field")
    # This short, unscrolled page still shows the logo strip and the
    # local naming accessory. Only the identity row remains under Feishu.
    paused = frame("paused").convert("L")
    if (paused.crop((56, 435, 139, 469)).getextrema()[0] > 155
            or paused.crop((19, 479, 481, 566)).getextrema()[0] < 180):
        raise AssertionError("Paused bot should hide advanced controls")


def settings_search(directory):
    """Check the result card, selection and history independently of platform font metrics."""
    def frame(suffix):
        with Image.open(directory / f"settings-search-{suffix}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    def selection(image, box):
        left, top, right, bottom = box
        pixels = image.load()
        return sum(1 for y in range(top, bottom) for x in range(left, right)
                   for r, g, b in [pixels[x, y]] if b - g > 19 and b - r > 12 and 110 < g < 240)

    for name, selected, other in [
        ("range", (79, 69, 126, 87), (50, 69, 75, 87)),
        ("drag", (50, 69, 75, 87), (79, 69, 126, 87)),
    ]:
        image = frame(name)
        if selection(image, selected) < 200 or selection(image, other) > 35:
            raise AssertionError(f"Wrong {name} selection after keyboard or mouse input")
    if frame("long").crop((143, 70, 174, 86)).convert("L").getextrema()[0] > 125:
        raise AssertionError("End of long search query not in view")
    if frame("preedit").crop((51, 86, 74, 87)).convert("L").getextrema()[0] > 135:
        raise AssertionError("Missing composition underline")
    for name, box in [("range", (568, 380, 610, 398)), ("name", (639, 462, 682, 480))]:
        with Image.open(directory / f"settings-remoteHosts-{name}.png") as image:
            if selection(image.convert("RGB").resize(SETTINGS_SIZE), box) < 150:
                raise AssertionError(f"Missing relay field selection in {name}")
    with Image.open(directory / "settings-remoteHosts-token.png") as image:
        bullets = image.convert("RGB").resize(SETTINGS_SIZE).crop((584, 423, 681, 437)).convert("L")
        if sum(bullets.histogram()[:90]) < 40:
            raise AssertionError("Missing masked relay token")
    for name in ("settings-interface", "settings-interface-dark"):
        with Image.open(directory / f"{name}.png") as shot, Image.open(BASELINES / f"{name}.png") as ref:
            def prompt(im):
                im = im.convert("RGB").resize(SETTINGS_SIZE)
                channel = 1 if name.endswith("dark") else 0
                return (*im.getpixel((166, 80)), *(v[channel] for v in im.crop((53, 69, 146, 87)).getextrema()))
            if max(abs(a-b) for a, b in zip(prompt(shot), prompt(srgb_reference(ref)))) > 12:
                raise AssertionError(f"Search field differs from macOS in {name}: {prompt(shot)} vs {prompt(ref)}")
    with Image.open(directory / "settings-shortcuts-selection.png") as image:
        if selection(image.convert("RGB").resize(SETTINGS_SIZE), (303, 69, 326, 87)) < 150:
            raise AssertionError("Missing shortcut filter selection after undo")
    with Image.open(directory / "settings-shortcuts-ime.png") as image:
        if image.convert("L").resize(SETTINGS_SIZE).crop((304, 86, 327, 87)).getextrema()[0] > 135:
            raise AssertionError("Missing marked text in shortcut filter")
    for suffix in ("font", "spacing", "shortcut", "feishu", "zh"):
        result = frame(suffix).convert("L")
        for item, box in [
            ("clear button", (180, 69, 196, 86)),
            ("result count", (650, 64, 710, 82)),
            ("breadcrumb", (244, 96, 362, 111)),
            ("title", (244, 112, 362, 128)),
            ("description", (244, 130, 394, 146)),
            ("disclosure arrow", (697, 104, 712, 139)),
        ]:
            lo, hi = result.crop(box).getextrema()
            if hi - lo < 45:
                raise AssertionError(f"Search {suffix} missing {item}")
    if frame("empty").convert("L").crop((243, 110, 469, 134)).getextrema()[0] > 182:
        raise AssertionError("Missing empty search explanation")
    regular = frame("font")
    def darkest(image, box):
        return image.getchannel("G").crop(box).getextrema()[0]

    held, outside = frame("row-held"), frame("row-out")
    for label, box, minimum in [
        ("title", (245, 112, 410, 128), 35),
        ("arrow", (695, 105, 713, 140), 10),
        ("clear", (183, 72, 191, 83), 25),
    ]:
        pressed = frame("clear-held") if label == "clear" else held
        base = darkest(regular, box)
        if darkest(pressed, box) - base < minimum or abs(darkest(outside, box) - base) > 5:
            raise AssertionError(f"Wrong press feedback for search {label}")
    # Find the inset rule even if DPI scaling splits it across two scanlines.
    green = regular.getchannel("G")
    for margin, inner in [(240, 249), (716, 701)]:
        if max(green.getpixel((margin, y)) - green.getpixel((inner, y)) for y in range(152, 155)) < 6:
            raise AssertionError("Search result rule missing its horizontal inset")
    bottom, first = frame("bottom"), frame("first")
    for page, y in [(bottom, 535), (first, 85)]:
        if green.getpixel((684, y)) - page.getpixel((684, y))[1] < 12:
            raise AssertionError("Keyboard navigation lost the highlighted search result")
    if (abs(held.getpixel((236, 91))[1] - green.getpixel((236, 91))) > 3
            or bottom.getpixel((236, 570))[1] - bottom.getpixel((260, 570))[1] < 12):
        raise AssertionError("Press or selection painted over the result card corners")
    selected = frame("selected")
    if regular.getpixel((687, 179))[1] - selected.getpixel((687, 179))[1] < 10:
        raise AssertionError("Second row did not highlight on Down")
    # Forward clears focusTarget. Compare the entire restored page to a
    # direct visit at the same offset, including the fixed navigation shadow.
    content = (235, 52, 720, 542)
    with Image.open(directory / "settings-terminal.png") as shot:
        default = shot.convert("RGB").resize(SETTINGS_SIZE).crop(content)
    # Independent GPU captures may round a blended edge by one level.
    # Keep the full-page comparison and reject any shift or larger change.
    diff = ImageChops.difference(frame("forward").crop(content), default)
    if any(hi > 1 for _, hi in diff.getextrema()) or sum(sum(channel.histogram()[1:]) for channel in diff.split()) > 8:
        raise AssertionError("Forward did not restore the default terminal settings page")
    if ImageChops.difference(frame("spacing").crop(content), frame("back").crop(content)).getbbox():
        raise AssertionError("Back did not restore the original search results")
    # The search result scrolls Typography up by 12 pt. The navigation and
    # sidebar shadows stay fixed, so only compare the translated body past them.
    focused = frame("terminal").crop((340, 52, 720, 542))
    restored = frame("forward").crop((340, 64, 720, 554))
    if ImageChops.difference(focused, restored).getbbox():
        raise AssertionError("Search did not align Typography at the top of the page")


# AppKit control fills in sRGB, including the pressed and inactive states.
LIGHT_FILLS = ((255, 92, 96), (250, 200, 0), (53, 199, 89))
LIGHT_MUTED = (211, 209, 216)


LIGHT_STATES = tuple(name for name in STATES if name.startswith("lights-") or name in ("maximized", "restored"))


def check_light_edges(directory, *, states=None):
    """Check the half-point rim and the outer arc separately from the solid fill."""
    centers = {"main-light": 23, "main-dark": 23, "tabs-left": 25, "tabs-left-dark": 25,
               "tabs-right": 25, "pane-compact": 19, "settings-interface": 26,
               "settings-interface-dark": 26}
    for name in (centers if states is None else states):
        center = centers[name]
        size = SETTINGS_SIZE if name.startswith("settings-") else (1280, 800)
        with Image.open(BASELINES / f"{name}.png") as ref, Image.open(directory / f"{name}.png") as shot:
            fractional = shot.width % size[0] != 0
            mac, win = (srgb_reference(im).resize(size, Image.Resampling.BOX) for im in (ref, shot))
        # Fractional DPI can snap opposite edges in different directions.
        # Average coverage over a wider annulus in that case.
        inner, outer = (5, 9) if fractional else (6, 7.75)
        ring = [(x, y) for x in range(-9, 9) for y in range(-9, 9)
                if inner**2 <= (x + .5)**2 + (y + .5)**2 <= outer**2]
        for index in range(3):
            cx = center + index * 23
            delta = [tuple(a - b for a, b in zip(mac.getpixel((cx+x, center+y)),
                                                 win.getpixel((cx+x, center+y)))) for x, y in ring]
            error = sum(abs(sum(c)) if fractional else sum(map(abs, c))
                        for c in zip(*delta)) / (3 * len(delta))
            if error > (12 if fractional else 5):
                raise AssertionError(f"{name} button {index} rim differs from macOS by {error:.2f}")


def check_lights(directory):
    """Exercise actual click and release paths, including releases within one frame."""
    with Image.open(directory / "main-light.png") as initial:
        scale = initial.width / 1280
        original = initial.size
    for name in LIGHT_STATES:
        with Image.open(directory / f"{name}.png") as shot:
            if name in ("lights-exit", "restored") and shot.size != original:
                raise AssertionError(f"{name} did not restore the original window size")
            lights = shot.convert("RGB").crop((0, 0, round(100*scale), round(50*scale))).resize((100, 50))
        center = {"lights-settings": 26, "lights-fullscreen": 14}.get(name, 23)
        step = 20 if name == "lights-fullscreen" else 23
        fills = list(LIGHT_FILLS)
        if name in ("lights-pressed", "lights-close-chord"):
            fills[0] = (212, 54, 57)
        elif name in ("lights-minimize-held", "lights-minimize-reenter"):
            fills[1] = (215, 149, 0)
        elif name in ("lights-zoom-held", "lights-option-held"):
            fills[2] = (0, 167, 47)
        elif name in ("lights-settings", "lights-fullscreen"):
            fills[1] = LIGHT_MUTED
        elif name == "lights-inactive":
            fills = [LIGHT_MUTED] * 3
        for index, fill in enumerate(fills):
            x, y = center + index*step, center
            color = lights.getpixel((x+4, y))
            if max(abs(a-b) for a,b in zip(color, fill)) > 8:
                raise AssertionError(f"{name} button {index} has fill {color}, expected {fill}")
            if name == "maximized":
                continue  # The pointer can leave the cluster as the origin changes.
            ink = lights.crop((x-4, y-4, x+4, y+4)).getchannel("G")
            glyph = name in ("lights-pressed", "lights-hover", "lights-option",
                             "lights-close-chord", "lights-minimize-cross", "lights-minimize-reenter",
                             "lights-minimize-held", "lights-zoom-held", "lights-option-held",
                             "lights-settings", "lights-fullscreen") and fill != LIGHT_MUTED
            if (ink.getextrema()[0] < fill[1]-35) != glyph:
                raise AssertionError(f"{name} button {index} expected glyph visible={glyph}")
            if index == 2 and glyph:
                # Plus meets at the center, outward arrows reach the corners.
                plus = ink.getpixel((3, 3)) < 130
                outward = ink.getpixel((1, 1)) < 130
                zoom = name in ("lights-option", "lights-option-held")
                if plus != zoom or outward != (not zoom and name != "lights-fullscreen"):
                    raise AssertionError(f"{name} wrong green button symbol")


def window_tiles(directory):
    """Check the native menu's icons and selection independently of its hit tests."""
    with Image.open(directory / "main-light.png") as start:
        scale = start.width / 1280

    def corner(name):
        with Image.open(directory / f"{name}.png") as frame:
            return frame.convert("RGB").crop((0, 0, round(260*scale), round(280*scale))).resize((260, 280))

    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_fullscreen_retraction"](directory)
    scenarios["windows_tile_recovery"](corner)
    scenarios["windows_tile_press"](corner)
    for name in ("fullscreen-hidden", "fullscreen-away", "fullscreen-leave", "fullscreen-drag-release",
                 "fullscreen-cancelled"):
        bar = corner(name).crop((3, 3, 75, 31))
        if bar.getchannel("G").getextrema()[0] < 180:
            raise AssertionError(f"Window controls should be offscreen in {name}")
    for name in ("lights-fullscreen", "fullscreen-reenter", "fullscreen-settings",
                 "fullscreen-drag-held", "fullscreen-cancel-held"):
        bar=corner(name)
        for x, fill in zip((14,34,54),(LIGHT_FILLS[0], LIGHT_MUTED, LIGHT_FILLS[2])):
            actual=bar.getpixel((x+4,14))
            if max(abs(a-b) for a,b in zip(fill,actual)) > 10:
                raise AssertionError(f"{name} misplaced button at {x} or wrong enabled state")
    # A caught slide must settle on the same glyphs and inactive yellow
    # as a normal reveal, with no residual highlight from the press.
    controls = (0, 0, 75, 28)
    normal = corner("lights-fullscreen").crop(controls)
    returned = corner("fullscreen-reenter").crop(controls)
    if ImageChops.difference(normal, returned).getbbox():
        raise AssertionError("Fullscreen controls changed after reentry")
    # Sample each quadrant of every miniature screen. They must depict the
    # same arrangement that the corresponding native click actually produced.
    masks = ["1010", "0101", "1100", "0011", "1000", "0100", "0010", "0001"]
    for name, offset in (("tile-menu", 0), ("tile-settings", 3)):
        menu = corner(name)
        for n, expected in enumerate(masks):
            x, y = 44 + offset + n % 4 * 53, 82 + offset + n // 4 * 34
            mask = "".join("1" if menu.getpixel((x+i, y+j))[1] < 166 else "0"
                           for j in (-5, 5) for i in (-7, 7))
            if mask != expected:
                raise AssertionError(f"{name} diagram {n} shows {mask}, expected {expected}")
        lo = menu.crop((50, 204+offset, 202, 221+offset)).getchannel("G").getextrema()[0]
        if not 150 < lo < 216:
            raise AssertionError(f"{name} previous size must be disabled before placing the window")
    # In the closing frame the first-row Left icon is still visible.
    # Measure the upper half of the glyph, above the first line of shell
    # output that becomes visible as the popover disappears.
    def layout_contrast(name):
        image = corner(name).crop((31, 72, 56, 84)).getchannel("G")
        return sum(max(0, 229 - i) * n for i, n in enumerate(image.histogram()))
    on, mid, off = map(layout_contrast, ("tile-menu", "tile-closing", "tile-dismissed"))
    if not (off < on * 0.1 and on * 0.18 < mid < on * 0.8):
        raise AssertionError(f"Unexpected green menu fade at 30 ms: {on}, {mid}, {off}")
    for name, point in (("tile-highlight", (25, 82)), ("tile-drag", (183, 116)),
                        ("tile-item-held", (25, 82)), ("tile-keyboard-stay", (78, 82)),
                        ("tile-keyboard-over-pointer", (78, 82)), ("tile-pointer-return", (25, 82)),
                        ("tile-keyboard-column", (78, 116)), ("tile-keyboard-wrap", (220, 239)),
                        ("tile-keyboard-back", (78, 82)),
                        ("tile-chinese", (81, 116)), ("tile-return", (220, 212))):
        expected = {"tile-chinese": (10, 132, 255), "tile-item-held": (0, 94, 196)}.get(name, (0, 122, 255))
        actual = corner(name).getpixel(point)
        if max(abs(a-b) for a, b in zip(actual, expected)) > 10:
            raise AssertionError(f"Missing active selection in {name}: {actual}")


def check_file_menu(directory):
    """Option switches the session action without changing selection or layout."""
    def panel(state):
        with Image.open(directory / f"app-menu-{state}.png") as image:
            return image.convert("RGB").resize((1280, 800)).crop((14, 48, 459, 360))

    base, host, back = (panel(key) for key in ("session", "session-host", "session-back"))
    if ImageChops.difference(base, back).getbbox():
        raise AssertionError("File menu did not return to New Session on Alt release")
    delta = ImageChops.difference(base, host)
    bounds = delta.getbbox()
    if not bounds or bounds[1] < 64 or bounds[3] > 96:
        raise AssertionError(f"Alt must only replace the New Session row, changed {bounds}")
    for box in ((32, 64, 250, 96), (300, 64, 435, 96)):
        if delta.crop(box).getchannel("G").getextrema()[1] < 40:
            raise AssertionError(f"Missing title or shortcut change in {box}")
    # Close Window follows eight visible actions and one separator.
    for state, top in (("file", 85 + 8*29 + 10), ("session", 114),
                       ("session-host", 114), ("session-back", 114)):
        frame = panel(state)
        rows = [y for y in range(81, 360) if max(abs(a-b) for a,b in zip(
            frame.getpixel((244 - 14, y - 48)), (122, 91, 191))) < 12]
        if not rows or abs(rows[0] - top) > 1 or not 26 <= len(rows) <= 30:
            raise AssertionError(f"Wrong File menu highlight in {state} at {rows}")
        for x, y in ((84, 61), (24, top + 14), (449, top + 14)):
            pixel = frame.getpixel((x - 14, y - 48))
            if max(abs(a-b) for a,b in zip(pixel, (122, 91, 191))) > 12:
                raise AssertionError(f"Missing File menu selection in {state} at {x}, {y}")


def check_agents_window(directory):
    """Agents uses its own canvas, sidebar, and 25 pt control centers."""
    def frame(name):
        with Image.open(directory / f"agents-{name}.png") as shot:
            return shot.convert("RGB").resize((1380, 860))

    def check(image, x, y, expected):
        color = image.getpixel((x, y))
        if max(abs(a - b) for a, b in zip(color, expected)) > 8:
            raise AssertionError(f"Agents at {(x, y)} has {color}, expected {expected}")

    chat = frame("chat")
    dark = frame("dark")
    for i, fill in enumerate(LIGHT_FILLS):
        check(chat, 29 + i*23, 25, fill)
    for image, sidebar, canvas in ((chat, (245, 246, 248), (252, 252, 253)),
                                   (dark, (16, 17, 19), (10, 10, 12))):
        check(image, 260, 470, sidebar)
        check(image, 268, 470, canvas)
        low, high = image.crop((280, 11, 460, 38)).convert("L").getextrema()
        if high - low < 80:
            raise AssertionError("Missing Agents title")
    check(frame("hidden"), 140, 470, (252, 252, 253))
    if not ImageChops.difference(chat, frame("updated")).crop((310, 50, 1360, 830)).getbbox():
        raise AssertionError("Updated messages were not painted")
    if frame("terminal").crop((280, 55, 740, 220)).convert("L").getextrema()[0] > 170:
        raise AssertionError("Missing Agents terminal preview")

    # Both link menus use the same accent. Verify the selected row has a
    # foreground label and the unselected rows are present above or below it.
    for name, x, selected, count in (("file-menu", 605, 1, 2), ("web-menu", 464, 0, 3)):
        menu = frame(name)
        for row in range(count):
            y = 685 + 25 * row
            label = menu.crop((x + 35, y - 8, x + 158, y + 9)).convert("L")
            if row == selected:
                check(menu, x + 175, y, (122, 91, 191))
                if label.getextrema()[1] < 240:
                    raise AssertionError(f"{name} missing selected label")
            elif label.getextrema()[0] > 115:
                raise AssertionError(f"{name} missing row {row + 1}")

    activity = frame("activity")
    folded = frame("activity-fold")
    session = frame("session-fold")
    for image in (activity, folded):
        if image.crop((60, 57, 95, 68)).getchannel("G").getextrema()[0] > 80:
            raise AssertionError("Missing blocked group or attention indicator")
    check(activity, 37, 90, (239, 68, 68))
    check(folded, 37, 90, (245, 246, 248))
    check(activity, 202, 178, (227, 228, 229))
    check(folded, 202, 178, (245, 246, 248))
    check(folded, 202, 144, (227, 228, 229))
    check(session, 202, 144, (245, 246, 248))
    for image, top in ((activity, 169), (folded, 123), (session, 123)):
        if image.crop((47, top - 6, 139, top + 6)).convert("L").getextrema()[0] > 100:
            raise AssertionError("Missing row after changing sidebar groups")
    if activity.crop((220, 99, 245, 115)).convert("L").getextrema()[0] > 190:
        raise AssertionError("Missing activity age")


def check_agent_pictures(directory):
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_inspector_pictures"](directory)


def check_agent_links(directory):
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_inspector_links"](directory)


def check_agent_web(directory):
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_inspector_web"](directory)


def check_agent_diff(directory):
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_inspector_diff"](directory)


def check_agent_folders(directory):
    import runpy
    cases = runpy.run_path(str(SCENARIOS))
    cases["windows_agent_folder_sheet"](directory)


def check_live_handoff(directory):
    import runpy
    cases = runpy.run_path(str(SCENARIOS))
    cases["windows_live_agent_switch"](directory)


def check_agent_editors(directory):
    import runpy
    cases = runpy.run_path(str(SCENARIOS))
    cases["windows_agent_editor_selection"](directory)


def check_model_submission(directory):
    import runpy
    cases = runpy.run_path(str(SCENARIOS))
    cases["windows_agent_model_submission"](directory)


def check_agents_models(directory):
    import runpy
    cases = runpy.run_path(str(SCENARIOS))
    cases["windows_agent_model_picker"](directory)


def check_agents_web(directory):
    """Pair GPUI's toolbar capture with the corresponding native browser surface."""
    for step in ("start", "next", "address", "return"):
        name = f"agents-web-{step}"
        with Image.open(directory / f"{name}.png") as shot:
            frame = shot.convert("RGB").resize((1380, 860))
            scale = shot.width / 1380
        with Image.open(directory / f"{name}-page.png") as shot:
            if abs(shot.width / scale - 435) > 2 or abs(shot.height / scale - 742) > 2:
                raise AssertionError(f"{name} browser bounds do not fit the inspector")
            page = shot.convert("RGB").resize((435, 742))
        color = (225, 243, 236) if step == "start" else (230, 237, 255)
        if (max(abs(a-b) for a, b in zip(page.getpixel((210, 450)), color)) > 5 or
                page.crop((20, 40, 390, 155)).convert("L").getextrema()[0] > 110):
            raise AssertionError(f"{name} page did not render the expected document")

        def ink(box):
            return frame.crop(box).convert("L").getextrema()[0]

        if (ink((972, 45, 1089, 64)) > 115 or ink((985, 85, 1160, 105)) > 115 or
                ink((280, 752, 410, 790)) > 115):
            raise AssertionError(f"{name} missing title, address or draft")
        if ((ink((1242, 54, 1260, 72)) < 145) != (step != "start") or
                ink((1269, 54, 1287, 72)) < 145):
            raise AssertionError(f"{name} wrong navigation button state")
        r, _, b = frame.getpixel((1120, 82))
        if (b - r > 45) != (step == "address"):
            raise AssertionError(f"{name} unexpected address focus")


def check_agents_quotes(directory):
    """Inspect transfer controls, paired quote cards and a stable fold anchor."""
    def frame(name):
        with Image.open(directory / f"agents-{name}.png") as shot:
            return shot.convert("RGB").resize((1380, 860))

    waiting, moved, folded, opened, light = map(
        frame, ("waiting-quote", "moved-quote", "sent-quotes", "sent-expanded", "sent-light"))

    def accent(color):
        r, _, b = color
        return b - r > 55 and b > 145

    if sum(map(accent, waiting.crop((1248, 703, 1333, 726)).getdata())) < 30:
        raise AssertionError("Missing action to bring quotes into the current draft")
    if (sum(map(accent, moved.crop((301, 681, 313, 720)).getdata())) < 40 or
            moved.crop((460, 684, 607, 702)).convert("L").getextrema()[0] > 145 or
            moved.crop((299, 731, 349, 752)).convert("L").getextrema()[0] > 115):
        raise AssertionError("Transferred quote lost the source title or the prompt")

    def stripes(image):
        # Locate each card's accent bar. Localized headings can change the
        # column width, but the two cards must stay aligned with each other.
        best = []
        for x in range(730, 1000):
            ys = [y for y in range(492, 694) if accent(image.getpixel((x, y)))]
            if len(ys) > len(best):
                best = ys
        groups = []
        for y in best:
            if not groups or y > groups[-1][1] + 1:
                groups.append([y, y])
            groups[-1][1] = y
        if len(groups) != 2 or groups[0][1] - groups[0][0] < 26:
            raise AssertionError(f"Expected two aligned cards, saw {groups}")
        return groups

    a, b, c = map(stripes, (folded, opened, light))
    if a[0] != b[0] or a[1][0] != b[1][0] or not 45 <= b[1][1] - a[1][1] <= 51:
        raise AssertionError("Expanding the quote should reveal three lines in place")
    if abs(c[1][1] - a[1][1]) > 2:
        raise AssertionError("Card did not return to its folded height")
    if folded.crop((293, 729, 388, 752)).convert("L").getextrema()[1] < 165:
        raise AssertionError("Existing draft was hidden by the sent quote")


def check_agents_replies(directory):
    """Visible formatting, drag selection, quote tray and inline source link."""
    def frame(name):
        with Image.open(directory / f"agents-{name}.png") as shot:
            return shot.convert("RGB").resize((1380, 860))

    markdown, excerpt, quoted, linked = map(
        frame, ("markdown", "excerpt", "quoted", "reply-file"))
    if markdown.crop((1240, 640, 1355, 665)).convert("L").getextrema()[0] > 145:
        raise AssertionError("Reply hover actions are missing")
    if markdown.crop((345, 383, 408, 478)).convert("L").getextrema()[0] > 145:
        raise AssertionError("Table second column was not painted")
    if not any(b-g > 90 for r,g,b in markdown.crop((300, 530, 474, 596)).getdata()):
        raise AssertionError("Missing syntax colors in the Rust block")
    if not any(b-r > 95 for r,g,b in markdown.crop((430, 610, 535, 638)).getdata()):
        raise AssertionError("Missing file link in the reply")
    selected = (290, 613, 345, 636)
    def blue_area(image):
        return sum(b-r > 30 for r,g,b in image.crop(selected).getdata())
    if blue_area(excerpt) - blue_area(markdown) < 210:
        raise AssertionError("Dragging did not highlight the Chinese excerpt")
    if quoted.crop((317, 686, 472, 720)).convert("L").getextrema()[0] > 145:
        raise AssertionError("Quote heading or excerpt missing")
    if not any(b-r > 100 for r,g,b in quoted.crop((303, 684, 313, 718)).getdata()):
        raise AssertionError("Missing accent stripe on quoted text")
    if linked.getpixel((1210, 112))[0] + 10 >= linked.getpixel((1210, 132))[0]:
        raise AssertionError("File link did not highlight line two")


def check_agents_terminal(directory):
    """Verify the three heights, live ANSI output, and independent command field."""
    def frame(name):
        with Image.open(directory / f"agents-{name}.png") as shot:
            return shot.convert("RGB").resize((1380, 860))

    split, direct, taller, full, dark = map(
        frame, ("split-terminal", "direct", "taller", "max-terminal", "dark-terminal"))
    for image, top in ((split, 494), (direct, 494), (taller, 430), (full, 44)):
        header = image.crop((279, top + 3, 395, top + 30))
        if header.convert("L").getextrema()[0] > 100:
            raise AssertionError(f"Missing terminal header at {top}")
        if abs(image.getpixel((820, top + 44))[1] - 250) > 4:
            raise AssertionError(f"Terminal viewport misplaced below {top}")
        if not any(r - g > 80 for r, g, _ in image.crop((1180, 697, 1240, 721)).getdata()):
            raise AssertionError("Ctrl+C key moved or lost its warning color")
    if not any(g - r > 42 for r, g, _ in direct.crop((276, 531, 490, 685)).getdata()):
        raise AssertionError("ANSI green output was not painted")
    # The reply footer now reserves space for the two hover actions.
    if (split.crop((435, 420, 570, 445)).convert("L").getextrema()[0] > 125 or
            not any(b-r > 95 for r,g,b in split.crop((571, 420, 680, 445)).getdata())):
        raise AssertionError("Opening the terminal hid the latest reply")
    if direct.crop((301, 702, 398, 718)).convert("L").getextrema()[0] > 75:
        raise AssertionError("Terminal command is missing from the direct field")
    if dark.getpixel((720, 500))[1] > 18 or dark.getpixel((500, 746))[1] < 20:
        raise AssertionError("Dark drawer must leave the conversation editor visible")


def check_agents_inspector(directory):
    """Check painted file content and panel geometry after each interaction."""
    def frame(name):
        with Image.open(directory / f"agents-{name}.png") as shot:
            return shot.convert("RGB").resize((1380, 860))

    def color(image, point, expected):
        actual = image.getpixel(point)
        if max(abs(a - b) for a, b in zip(actual, expected)) > 7:
            raise AssertionError(f"Inspector at {point} has {actual}, expected {expected}")

    changes = frame("changes")
    divider = (228, 229, 231)
    removed = (244, 226, 229)
    # The stroke is centered in the seven-point drag handle. The resize
    # capture still has the pointer over it, so the blue hover tint remains.
    color(changes, (940, 406), divider)
    resized = frame("resized")
    for x in (896, 897):
        color(resized, (x, 406), (155, 183, 245))
    color(changes, (1160, 183), removed)
    color(changes, (1160, 205), (224, 239, 232))
    color(frame("collapsed"), (1160, 205), removed)
    color(changes, (1110, 321), removed)
    color(frame("filtered"), (1110, 321), (248, 249, 251))
    for x in (962, 991):
        if changes.crop((x, 153, x + 23, 252)).convert("L").getextrema()[0] > 195:
            raise AssertionError("Missing old or new line numbers")
    preview = frame("preview")
    if not any(b - g > 80 for _, g, b in preview.crop((995, 82, 1160, 160)).getdata()):
        raise AssertionError("Preview lacks highlighted code")
    # Ignore the blinking caret at x=299. The placeholder must remain the same
    # while the previously empty row above it gains the line reference.
    draft = (305, 730, 412, 752)
    tray = (299, 694, 475, 718)
    citation = frame("citation")
    if (preview.crop(draft).convert("L").getextrema()[0] < 100 or
            citation.crop(draft).tobytes() != preview.crop(draft).tobytes() or
            preview.crop(tray).convert("L").getextrema()[0] < 200 or
            citation.crop(tray).convert("L").getextrema()[0] > 125):
        raise AssertionError("Line references belong above the unmodified draft")
    selected = frame("file-select")
    ink = lambda shot, box: shot.crop(box).convert("L").getextrema()[0]
    def blue(shot):
        return sum(b-r > 30 for r, g, b in shot.crop((974, 91, 1089, 108)).getdata())
    if blue(selected) - blue(preview) < 170 or ink(selected, draft) < 100:
        raise AssertionError("Source drag must select text without adding a citation")
    rendered, source = frame("file-markdown"), frame("file-source")
    if ink(rendered, (959, 93, 1110, 137)) > 125 or ink(source, (953, 90, 970, 214)) > 195:
        raise AssertionError("Missing rendered heading or source line numbers")
    if not any(b-r > 95 for r, g, b in rendered.crop((962, 255, 1170, 675)).getdata()):
        raise AssertionError("Missing relative file link in rendered Markdown")
    fit, actual = frame("file-fit"), frame("file-actual")
    # The same SVG is scaled to fit, then shown at 840 x 420 with a 12px inset.
    for shot, point, sample in ((fit, (1065, 389), (32, 46, 74)),
                                (fit, (1262, 402), (255, 206, 116)),
                                (actual, (1065, 120), (32, 46, 74)),
                                (actual, (1065, 480), (162, 226, 204))):
        color(shot, point, sample)
    if ink(fit, (1020, 834, 1290, 858)) > 190:
        raise AssertionError("Missing image dimensions or size")
    if ink(frame("file-unavailable"), (997, 410, 1320, 535)) > 170:
        raise AssertionError("Missing binary preview notice")
    restored = frame("preview-return")
    hidden, closed = frame("preview-hidden"), frame("preview-closed")
    if (ink(restored, (289, 753, 435, 778)) > 100 or
            ink(hidden, (1110, 14, 1180, 36)) > 145 or
            ink(closed, (1110, 14, 1180, 36)) < 190):
        raise AssertionError("Draft or preview tab did not follow visibility and close")
    source_body = (953, 89, 1320, 447)
    if restored.crop(source_body).tobytes() != source.crop(source_body).tobytes():
        raise AssertionError("Returning to the conversation changed its Markdown source")
    for label in ("copy-text", "copy-image"):
        copied = frame(label)
        notice = copied.crop((580, 799, 800, 839))
        green = sum(g - r > 65 and g - b > 40 for r, g, b in notice.getdata())
        if green < 42 or notice.convert("L").getextrema()[0] > 95:
            raise AssertionError(f"{label} missing centered confirmation")
    if sum(g-r > 65 and g-b > 40 for r, g, b in
           restored.crop((580, 799, 800, 839)).getdata()) > 10:
        raise AssertionError("Copy confirmation remained after its deadline")


def check_agents_composer(directory):
    """The resting editor grows upward, keeping the send button anchored."""
    def frame(name):
        with Image.open(directory / f"agents-{name}.png") as shot:
            return shot.convert("RGB").resize((1380, 860))

    idle, ready, retained, dark, tall = map(
        frame, ("chat", "multiline", "retained", "dark", "expanded"))
    # The 26 pt directory and Git strip is below the entire composer.
    # The top hairline and two rows of text sit inside a 54 pt field.
    if idle.getpixel((786, 716))[1] > 246 or idle.getpixel((786, 721))[1] < 251:
        raise AssertionError("Wrong resting editor height")
    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_agents_composition_menu"](frame)
    scenarios["windows_agents_prompt_history"](frame)
    for y in (730, 751):
        if ready.crop((297, y, 407, y+19)).convert("L").getextrema()[0] > 150:
            raise AssertionError("Missing multiline prompt")
    # Sample inside the circle but outside the arrow.
    for image, expected in ((idle, 228), (ready, 21), (dark, 244), (tall, 244)):
        if abs(image.getpixel((1345, 799))[1]-expected) > 18:
            raise AssertionError("Incorrect send state or vertical placement")
    # Mouse up on Send must not leave a pressed style on the next draft.
    if frame("released").getpixel((1345, 799))[1] < 202:
        raise AssertionError("Send remains pressed after mouse up")
    if not any(r > 165 and g < 126 for r,g,_ in retained.crop((320,784,922,812)).getdata()):
        raise AssertionError("Failed input must retain a visible explanation")
    if tall.getpixel((800, 559))[1] > 17 or tall.getpixel((800, 572))[1] < 19:
        raise AssertionError("Editor should stop at the nine-line height")


def check_app_menus(directory, *, window_menus_only=False):
    """The window-menus capture omits update and active Find editor fixtures."""
    with Image.open(directory / "main-light.png") as initial:
        scale = initial.width / 1280
    check_file_menu(directory)
    for suffix, category, top in (
        ("fugue", 24, 153), ("edit", 124, 298), ("view", 165, 143),
        ("pane", 165, 182), ("window", 212, 298), ("zh", 212, 85), ("dark", 212, 114),
        # Full Screen follows eleven View rows and four separators.
        ("fullscreen", 212, 153), ("exit", 165, 85 + 11*29 + 4*10), ("update", 24, 114),
    ):
        if window_menus_only and suffix == "update":
            continue
        with Image.open(directory / f"app-menu-{suffix}.png") as shot:
            menu = shot.convert("RGB").crop((0, 0, round(465*scale), round(585*scale))).resize((465, 585))
        accent = (47, 129, 247) if suffix in ("dark", "update") else (122, 91, 191)
        def selected(x, y):
            return max(abs(a-b) for a,b in zip(menu.getpixel((x,y)), accent)) < 12
        rows = [y for y in range(81, 570) if selected(244, y)]
        if not selected(category, 61) or not rows or abs(rows[0]-top)>1 or not 26<=len(rows)<=30:
            raise AssertionError(f"Application menu {suffix} has wrong category or row {rows}")
        if not all(selected(x, top+14) for x in (24, 449)):
            raise AssertionError(f"Application menu {suffix} has clipped selection")
        if suffix in ("window", "fullscreen"):
            # Selecting the sole tab can restore its split. Only the two
            # reorder commands are disabled. All four keep their shortcuts.
            green = menu.getchannel("G")
            for y in (350, 379, 408, 437):
                label = green.crop((45, y - 9, 210, y + 10)).getextrema()[0]
                shortcut = green.crop((315, y - 9, 450, y + 10)).getextrema()[0]
                if max(label, shortcut) > 195 or (label < 100) != (y < 400):
                    raise AssertionError(f"Unexpected tab command state in {suffix} at {y}")

    # Help follows Window. The translated title changes while the right
    # aligned shortcut and selection stay put.
    labels = []
    for name in ("app-menu-help", "app-menu-help-zh"):
        with Image.open(directory / f"{name}.png") as image:
            frame = image.convert("RGB").resize((1280, 800))
        strip = frame.crop((255, 51, 366, 73))
        accent = (122, 91, 191)
        if sum(count for count, rgb in strip.getcolors(4096) if rgb == accent) < 430:
            raise AssertionError(f"Missing Help category in {name}")
        for x in (24, 449):
            if max(abs(a-b) for a, b in zip(frame.getpixel((x, 99)), accent)) > 12:
                raise AssertionError(f"Help row not selected in {name}")
        if frame.crop((361, 89, 443, 109)).getchannel("G").getextrema()[1] < 195:
            raise AssertionError(f"Missing Help shortcut in {name}")
        labels.append(frame.crop((46, 88, 169, 110)))
    if not ImageChops.difference(*labels).getbbox():
        raise AssertionError("Help labels must follow the workspace language")

    # Every ancestor of the open leaf must stay highlighted. The pane
    # submenu has to fit below the top edge even on a short window.
    def menu_frame(suffix):
        with Image.open(directory / f"app-menu-{suffix}.png") as source:
            return source.convert("RGB").resize((1280, 800))

    def highlight(image, suffix, x, y):
        actual = image.getpixel((x, y))
        if max(abs(a-b) for a, b in zip(actual, (122, 91, 191))) > 12:
            raise AssertionError(f"Missing {suffix} selection at {x}, {y}: {actual}")

    pane = menu_frame("pane")
    for x in (466, 823):
        highlight(pane, "pane", x, 190)
    for suffix, branch, leaf in (
        ("customize", 235, None), ("scheme", 274, 274), ("tabs", 303, 303),
        ("panes", 332, 332), ("interface", 361, 361),
        ("tabs-hover", 303, 332), ("tabs-left", 303, 303),
    ):
        frame = menu_frame(suffix)
        for x, y in ((24, 235), (449, 235), (466, branch), (687, branch)):
            highlight(frame, suffix, x, y)
        if leaf is not None:
            for x in (702, 925):
                highlight(frame, suffix, x, leaf)
        if suffix in ("tabs", "tabs-hover", "tabs-left"):
            # Checkmark and keyboard/hover highlight are independent.
            check = 332 if suffix == "tabs-left" else 303
            for y in (303, 332, 361):
                ink = frame.crop((706, y-8, 724, y+8)).getchannel("G")
                present = ink.getextrema()[1] > 180 if y == leaf else ink.getextrema()[0] < 150
                if present != (y == check):
                    raise AssertionError(f"Incorrect selected layout in {suffix} at {y}")

    for suffix, top in (("windows",531), ("minimized",599)):
        with Image.open(directory / f"app-menu-{suffix}.png") as shot:
            menu = shot.convert("RGB").crop((0,0,round(465*scale),round(639*scale))).resize((465,639))
        for x in (24, 449):
            if max(abs(a-b) for a,b in zip(menu.getpixel((x,top+14)),(122,91,191)))>12:
                raise AssertionError(f"Window menu selection clipped in {suffix}")
        ink = menu.convert("L")
        if ink.crop((28,576,42,592)).getextrema()[0] > 188:
            raise AssertionError("Missing current window checkmark")
        if suffix == "minimized":
            if ink.crop((28,605,42,622)).getextrema()[1] < 220:
                raise AssertionError("Missing minimized window marker")
            if ink.crop((48,605,210,622)).getextrema()[1] < 220:
                raise AssertionError("Missing selected window title")
        elif ink.crop((48,605,210,622)).getextrema()[0] > 188:
            raise AssertionError("Missing second window title")

    for suffix, child_y in (("find",341),("find-zh",341),("find-next",380)):
        if window_menus_only and suffix == "find-next":
            continue
        with Image.open(directory / f"app-menu-{suffix}.png") as shot:
            menu = shot.convert("RGB").crop((0,0,round(708*scale),round(435*scale))).resize((708,435))
        dark = suffix.endswith("-zh")
        accent = (47,129,247) if dark else (122,91,191)
        for point in ((244,341),(468,child_y),(686,child_y)):
            if max(abs(a-b) for a,b in zip(menu.getpixel(point),accent))>14:
                raise AssertionError(f"Missing highlighted Find menu row {suffix} at {point}")
        if not dark:
            if menu.crop((582,399,682,418)).getchannel("G").getextrema()[0]>210:
                raise AssertionError("Missing shared shortcut for Find Previous")
    for name, enabled in (("app-menu-edit",False),("app-menu-edit-field",True)):
        if window_menus_only and enabled:
            continue
        with Image.open(directory / f"{name}.png") as shot:
            menu=shot.convert("L").crop((0,0,round(450*scale),round(320*scale))).resize((450,320))
        if enabled and menu.getpixel((221,99))>150:
            raise AssertionError("Undo must be active when editing the Find query")
        for y in (167,196,254):
            ink=menu.crop((46,y-9,105,y+9)).getextrema()[0]
            if (ink<110)!=enabled:
                raise AssertionError(f"Editing availability in {name} at {y} with ink {ink}")


def relay_form(directory):
    """Check the input contents, focus, locks, warnings and in-flight feedback."""
    def frame(suffix):
        with Image.open(directory / f"settings-remoteHosts-{suffix}.png") as shot:
            return srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    def ink(img, box, level=186):
        return img.crop(box).getchannel("G").point(lambda v: 255 if v < level else 0).getbbox()

    def count(img, box, predicate):
        return sum(n for n, rgb in img.crop(box).getcolors(65536) if predicate(*rgb))

    with Image.open(BASELINES / "settings-remoteHosts.png") as ref, \
            Image.open(directory / "settings-remoteHosts.png") as shot:
        mac, win = (srgb_reference(im).resize(SETTINGS_SIZE) for im in (ref, shot))
        # Only compare labels and prompts shared between platforms.
        for box in ((237, 72, 420, 95), (240, 96, 540, 109), (240, 109, 540, 123),
                    (242, 159, 470, 181), (242, 277, 480, 299), (240, 379, 410, 399),
                    (452, 379, 707, 399), (452, 420, 683, 439), (240, 419, 415, 440),
                    (257, 499, 524, 528)):
            a, b = ink(mac, box), ink(win, box)
            if not a or not b or max(abs(x-y) for x, y in zip(a, b)) > 3:
                raise AssertionError(f"Relay label at {box} moved from {a} to {b}")

    revealed, masked = frame("revealed"), frame("masked")
    for img, small in ((revealed, False), (masked, True)):
        box = ink(img, (570, 419, 681, 439), 160)
        if not box or box[2]-box[0] < 70 or (box[3]-box[1] <= 6) != small:
            raise AssertionError(f"Unexpected token mask geometry {box}, masked={small}")
    eye = ImageChops.difference(revealed, masked).crop((690, 420, 711, 441))
    if sum(eye.getchannel("G").histogram()[45:]) < 8:
        raise AssertionError("Reveal button did not change")
    partial = frame("partial")
    if (count(partial, (448, 416, 688, 443), lambda r,g,b: b-g > 65) < 120
            or partial.getpixel((493, 468))[1] > 249
            or not ink(partial, (245, 514, 257, 532))):
        raise AssertionError("Expected focused token, disabled name and lock icon")
    warning = frame("cleartext")
    if (count(warning, (244, 499, 259, 518), lambda r,g,b: r > 220 and g < 199 and b < 95) < 12
            or not ink(warning, (262, 516, 660, 539))):
        raise AssertionError("Missing HTTP warning icon or explanation")
    busy = frame("applying")
    # Sample the blank left inset of each field, away from the token hint.
    if (count(busy, (575, 504, 593, 522), lambda r,g,b: g < 186) < 15
            or busy.getpixel((666, 507))[1] < masked.getpixel((666, 507))[1] + 35
            or any(abs(busy.getpixel((453, y))[1] - masked.getpixel((453, y))[1]) > 5
                   for y in (389, 429, 468))):
        raise AssertionError("Expected a busy indicator, disabled Apply and editable relay fields")
    editing, replied = frame("apply-edit"), frame("apply-reply")
    for image in (editing, replied):
        if (count(image, (448, 455, 711, 483), lambda r,g,b: b-g > 65) < 120
                or not ink(image, (620, 461, 703, 480))):
            raise AssertionError("Relay reply lost the focused name editor or its draft")
    if editing.getpixel((666, 507))[1] < replied.getpixel((666, 507))[1] + 35:
        raise AssertionError("Apply did not re-enable for the newer relay draft")
    for name, color in (("unauthorized", (231, 72, 64)), ("reconnecting", (255, 149, 0))):
        img = frame(name)
        dot = img.getpixel((248, 513))
        if max(abs(a-b) for a,b in zip(dot, color)) > 8 or not ink(img, (260, 499, 480, 525)):
            raise AssertionError(f"Missing {name} status")
        if name == "unauthorized" and count(img, (260, 499, 625, 526), lambda r,g,b: r-g > 85) < 80:
            raise AssertionError("Access token rejection should be red")


def relay_directory(directory):
    """Inspect both endpoints of the disclosure and the actual route picker."""
    import runpy
    cases = runpy.run_path(str(SCENARIOS))
    cases["windows_relay_machine_replacement"](directory)
    cases["windows_host_import_menu"](directory)
    cases["windows_host_token_eye"](directory)
    cases["windows_host_route_tracking"](directory)
    cases["windows_pairing_availability"](directory)

    def frame(suffix):
        with Image.open(directory / f"settings-remoteHosts-{suffix}.png") as shot:
            return srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    def blue(img, x, y):
        r, g, b = img.getpixel((x, y))
        return b-g > 52

    # The relay header can become busy without dimming or replacing the
    # last successful machine rows. The manual-refresh icon stays in place.
    ready = frame("directory")
    refreshing = frame("directory-refreshing")
    failed = frame("directory-unavailable")
    loading = frame("directory-loading")
    # Restrict the comparison to the empty-state explanation. A change
    # elsewhere (clock, sidebar, or configured hosts) cannot satisfy it.
    explanation = (247, 386, 650, 411)
    first_read = ImageChops.difference(loading, frame("directory-empty")).crop(explanation)
    if sum(first_read.getchannel("G").histogram()[40:]) < 100:
        raise AssertionError("A pending first read must not show the completed empty state")
    header = (650, 151, 717, 198)
    busy_delta = ImageChops.difference(ready, refreshing).crop(header).getchannel("G")
    if sum(busy_delta.histogram()[24:]) < 18:
        raise AssertionError("Missing machine refresh progress and disabled refresh button")
    errors = failed.crop((240, 148, 680, 199)).getcolors(65536)
    if sum(n for n, (r, g, b) in errors if r-g > 70 and r-b > 50) < 32:
        raise AssertionError("Expected an inline directory error above the retained rows")

    for state in ("directory", "directory-chinese", "directory-dark", "directory-empty",
                  "directory-refreshing", "directory-unavailable"):
        img = frame(state)
        low, high = img.getchannel("G").crop((722, 355, 737, 426)).getextrema()
        if high-low > 20:
            raise AssertionError(f"{state} has text outside the relay card")
        if state == "directory-empty":
            if img.getchannel("G").crop((247, 388, 495, 406)).getextrema()[0] > 185:
                raise AssertionError("Missing explanation for empty directory")
            continue
        # Both localized loopback notices now occupy two lines.
        if blue(img, 668, 226) or not all(blue(img, 703, y) for y in (282, 338)):
            raise AssertionError(f"{state} has incorrect saved or available host actions")
        for y in (226, 282, 338):
            colors = img.crop((250, y-8, 269, y+8)).getcolors(1024)
            if sum(n for n, (r,g,b) in colors if b-g > 45) < 12:
                raise AssertionError(f"{state} missing machine icon at {y}")

    opened = frame("deploy")
    closed = frame("deploy-closed")
    for img, y in ((opened, 470), (closed, 360)):
        if img.crop((246, y-7, 355, y+9)).getchannel("G").getextrema()[0] > 155:
            raise AssertionError("Deployment instructions overlap the directory header")
    if opened.crop((693, 353, 708, 368)).getchannel("G").getextrema()[0] > 155:
        raise AssertionError("Deployment copy control is missing")

    for state in ("relay", "direct", "range", "ime", "token", "optional"):
        img = frame("route-" + state)
        relay = state in ("relay", "optional")
        missing = state not in ("token", "optional")
        y = 197 if missing else 213
        if blue(img, 189, y) != relay or blue(img, 386, y) == relay:
            raise AssertionError(f"Wrong route selection in {state}")
        if blue(img, 502, 447 if missing else 431) == missing:
            raise AssertionError(f"Wrong Connect state in {state}")
        if missing and img.getchannel("G").crop((176, 346, 464, 358)).getextrema()[0] > 165:
            raise AssertionError(f"Missing instructions for the required server token in {state}")
        if state == "range":
            colors = img.crop((176, 392, 242, 413)).getcolors(2048)
            highlight = sum(n for n, (r, g, b) in colors if 196 < g < 224 and b-g > 18)
            if not 65 < highlight < 285:
                raise AssertionError("Expected only the last two letters of the machine name selected")
        if state == "ime":
            underline = img.getchannel("G").crop((178, 409, 220, 412))
            if sum(underline.histogram()[:160]) < 32:
                raise AssertionError("Missing preedit underline in the host name")
        if state == "token":
            ink = img.getchannel("G").crop((176, 320, 525, 338))
            dots = ink.point(lambda value: 255 if value < 145 else 0).getbbox()
            if not dots or dots[3]-dots[1] > 6 or dots[2]-dots[0] < 75:
                raise AssertionError("Pairing link did not populate the masked server token")


def remote_connections(directory):
    """Both servers are disposable. Ignore their ephemeral ports when checking the rows."""
    import runpy
    cases = runpy.run_path(str(SCENARIOS))
    cases["windows_host_connection_errors"](directory)
    cases["windows_host_menu_tracking"](directory)
    for name in (s for s in STATES if s.startswith("settings-host-")):
        with Image.open(directory / f"{name}.png") as shot:
            frame = srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
        state = name.removeprefix("settings-host-")
        if state == "connecting":
            if frame.crop((171, 371, 186, 386)).getchannel("G").getextrema()[0] > 185:
                raise AssertionError("Missing progress indicator while connecting to a host")
            continue
        if state.endswith("-error") or state in ("auth", "auth-zh", "timeout"):
            warning = frame.crop((169, 368, 510, 390)).getcolors(8192)
            if sum(n for n, (r, g, b) in warning if r > 180 and g < 140) < 200:
                raise AssertionError(f"{name} missing inline error")
            y = 340 if state == "edit-error" else 282
            ink = frame.getchannel("G").crop((178, y-7, 527, y+7))
            box = ink.point(lambda value: 255 if value < 155 else 0).getbbox()
            if not box or box[2] - box[0] < 75 or box[3] - box[1] > 6:
                raise AssertionError(f"{name} missing or unmasked token")
            continue
        online = state in ("online", "renamed", "recovered", "menu", "menu-end", "menu-held", "menu-cancel")
        expected = (52, 199, 89) if online else (255, 149, 0) if state == "retry" else (111, 103, 124)
        if max(abs(a-b) for a, b in zip(frame.getpixel((249, 224)), expected)) > 20:
            raise AssertionError(f"{name} wrong connection status")
        if frame.getchannel("G").crop((664, 215, 678, 233)).getextrema()[0] > 165:
            raise AssertionError(f"{name} missing edit action")
        if state == "menu-offline":
            r, g, b = frame.getpixel((530, 303))
            if b - g < 65:
                raise AssertionError(f"{name} missing keyboard selection")
        elif state in ("menu", "menu-end", "menu-held"):
            continue  # Command highlights were checked across all rows above.
        elif (frame.getchannel("G").crop((485, 214, 565, 234)).getextrema()[0] < 165) != online:
            raise AssertionError(f"{name} unexpected New Session button state")


def agent_session_captions(directory):
    """Check rendered label spans in addition to the CLI and tab model assertions."""
    for state, rect, expected in (
        ("clear", (42, 80, 216, 103), (6, 124)),
        ("rotated", (219, 12, 306, 34), (5, 84)),
    ):
        with Image.open(directory / f"agent-session-{state}.png") as shot:
            image = srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)
        caption = image.crop(rect).convert("L").point(lambda value: 255 if value < 153 else 0)
        bounds = caption.getbbox()
        if not bounds or any(abs(a - b) > 3 for a, b in zip(bounds[::2], expected)):
            raise AssertionError(f"SessionStart caption {state} is displaced or clipped: {bounds}")


def agent_logo_strip(frame):
    """Same five 18 pt template glyphs in both hosts and both appearances."""
    gray = frame.convert("L")
    background = gray.getpixel((239, 107))
    ink = gray.point(lambda value: 255 if abs(value - background) > 42 else 0)
    for i, name in enumerate(("Claude", "Codex", "TRAE", "Antigravity", "Cursor")):
        x = 245 + i * 28
        glyph = ink.crop((x, 98, x+18, 116))
        bounds = glyph.getbbox()
        if (not bounds or min(bounds[2]-bounds[0], bounds[3]-bounds[1]) < 11
                or not 45 <= glyph.histogram()[255] <= 235):
            raise AssertionError(f"Agent strip missing or clipping {name}")
        if ink.crop((x+20, 98, x+26, 116)).getbbox():
            raise AssertionError(f"Missing space after {name} in agent strip")


def agent_settings(directory):
    """Local naming stays independent from the server's install/update state."""
    def frame(state):
        with Image.open(directory / f"settings-agents-{state}.png") as shot:
            return srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    def ink(img, box):
        return sum(img.crop(box).getchannel("G").histogram()[:186])

    reading = frame("reading")
    agent_logo_strip(reading)
    agent_logo_strip(frame("revisited"))
    restored = frame("restored")
    agent_logo_strip(restored)
    failed = frame("status-error")
    agent_logo_strip(failed)
    if ink(failed, (245, 208, 570, 240)) < 600:
        raise AssertionError("A status error hid the local tab name preference")
    for image, expected in ((failed, True), (restored, False)):
        red = sum(n for n, (r, g, b) in image.crop((242, 252, 612, 283)).getcolors(12000)
                  if r - g > 80)
        if (red > 45) != expected:
            raise AssertionError("Agent read error missing or retained after recovery")
    if ink(failed, (660, 256, 707, 279)) < 30:
        raise AssertionError("Agent status error needs an inline retry action")
    for name in ("unsupported", "unsupported-zh"):
        legacy = frame(name)
        if ink(legacy, (245, 94, 690, 128)) < 130 or ink(legacy, (245, 134, 624, 151)) > 10:
            raise AssertionError(f"Expected the server update message without agent controls in {name}")
    if (ink(reading, (630, 130, 650, 150)) < 15
            or ink(reading, (240, 251, 555, 271))
            or reading.getpixel((681, 140))[1] > 252):
        raise AssertionError("Initial read needs a spinner, disabled switch and no missing-agent warning")
    base, custom = frame("default"), frame("template")
    if min(ink(img, (245, 208, 570, 240)) for img in (base, custom)) < 600:
        raise AssertionError("Missing new-session naming control")
    if ink(custom, (661, 264, 707, 282)) < 65 or ink(base, (661, 264, 707, 282)) > 10:
        raise AssertionError("Reset should appear only for a custom template")
    preview = (243, 290, 552, 307)
    if ink(custom, preview) < 120 or ink(base, preview) <= ink(custom, preview):
        raise AssertionError("The example did not follow the edited template")
    ready, busy = frame("outdated"), frame("updating")
    returned = frame("revisited")
    if (returned.getpixel((680, 140))[1] < 160
            or ink(returned, (243, 377, 366, 399)) > 5
            or ink(returned, (243, 274, 330, 296)) < 65):
        raise AssertionError("Back retained the old hooks, update action or extra settings rows")
    if ink(busy, (630, 130, 650, 150)) < 15 or ink(ready, (630, 130, 650, 150)) > 3:
        raise AssertionError("Unexpected agent update indicator")
    for y in (140, 257):
        if busy.getpixel((680, y))[1] - ready.getpixel((680, y))[1] < 35:
            raise AssertionError("Agent switches should dim during the update")
    for state in ("error", "current"):
        shot = frame(state)
        red = sum(n for n, (r, g, b) in shot.crop((241, 373, 708, 395)).getcolors(12000)
                  if r - g > 80)
        if (red > 60) != (state == "error") or shot.getpixel((680, 257))[1] > 128:
            raise AssertionError(f"Incorrect inline error or naming state after {state}")


def web_shell(directory):
    """Inspect the card at logical size, including transient selection and copy feedback."""
    frames = {}
    for name in (s for s in STATES if s.startswith("settings-web-")):
        with Image.open(directory / f"{name}.png") as shot:
            frame = srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
        state = name.removeprefix("settings-web-")
        if state in ("enabled", "enabled-dark", "zh"):
            agent_logo_strip(frame)
        frames[state] = frame
        # Pending changes keep the previous server state in the switch.
        # Neither the spinner nor the disabled tint belongs on Coding Agents.
        pending = state in ("enabling", "rotating", "disabling")
        if pending or state == "rejected":
            gray = frame.getchannel("G")
            progress = sum(gray.crop((643, 326, 664, 346)).histogram()[:183])
            if (progress >= 12) != pending:
                raise AssertionError(f"Incorrect Web Shell progress feedback in {state}")
            if gray.getpixel((681, 140)) < 252 or gray.crop((634, 130, 651, 149)).getextrema()[0] < 185:
                raise AssertionError(f"Web Shell incorrectly locked the agent card in {state}")
            if state in ("enabling", "rejected"):
                knob = gray.getpixel((681, 336))
                if knob < 238 or gray.getpixel((704, 336)) > 225:
                    raise AssertionError(f"Web Shell switched on before confirmation in {state}")
                if (knob < 252) != pending:
                    raise AssertionError(f"Off switch did not follow request state in {state}")
                red = sum(n for n, (r, g, b) in frame.crop((243, 374, 699, 399)).getcolors(15000)
                          if r - g > 65 and r - b > 55)
                if (red > 60) != (state == "rejected"):
                    raise AssertionError(f"Wrong inline Web Shell error state in {state}")
                continue
        status = (64, 186, 99)
        if state in ("retry", "disconnected", "starting"):
            status = (239, 158, 53)
        if state == "failed":
            status = (228, 86, 70)
        # Opening the 176 pt card scrolls just enough to expose its lower
        # edge and 6 pt of space. Other states keep the original offset.
        scroll = 66 if state == "qr" else 0
        pixels = frame.crop((499, 277-scroll, 715, 293-scroll)).getcolors(4096)
        dots = sum(n for n, color in pixels if max(abs(a-b) for a, b in zip(status, color)) < 20)
        if not 15 <= dots <= 52:
            raise AssertionError(f"{name} has the wrong Web Shell status indicator")
        dark = state.endswith("dark")
        if (frame.getpixel((643, 392-scroll))[1] < 100) != dark:
            raise AssertionError(f"Wrong URL field appearance in {name}")
        green = frame.getpixel((680, 336-scroll))[1]
        if pending:
            if not 135 <= green < 212:
                raise AssertionError(f"Expected the dimmed on-state during {state}")
        elif abs(green - (129 if dark else 91)) > 12:
            raise AssertionError(f"Missing enabled switch in {name}")

    def ink(state, box):
        return sum(frames[state].getchannel("G").crop(box).histogram()[:220])

    url = (251, 387, 660, 407)
    if not (ink("starting", url) < ink("enabled", url) < ink("revealed", url)
            < ink("drag", url) < ink("selected", url)):
        raise AssertionError("URL masking, revealing or partial/full selection is missing")
    if abs(ink("private", url) - ink("enabled", url)) > 22:
        raise AssertionError("The URL remained revealed on reactivation")
    for state in ("qr", "enabled", "private"):
        tile = frames[state].getchannel("G").crop((255, 400, 411, 556))
        qr = tile.histogram()
        if (sum(qr[:25]) > 3400 and sum(qr[250:]) > 9300) != (state == "qr"):
            raise AssertionError(f"Wrong Web Shell QR visibility in {state}")
        if state == "qr" and tile.crop((10, 150, 146, 154)).getextrema()[0] < 245:
            raise AssertionError("The Web Shell QR tile is clipped at the bottom")
    if frames["starting"].getpixel((249, 435))[1] - frames["enabled"].getpixel((249, 435))[1] < 42:
        raise AssertionError("Web Shell actions must be disabled without a URL")

    def button_ink(state):
        # The pointer may still be over the button. Compare the icon and label
        # shapes independently of hover opacity and the two-point width change.
        glyphs = frames[state].crop((250, 428, 329, 442)).getchannel("G")
        low, high = glyphs.getextrema()
        # Exclude half-covered antialiased edges in both hover states.
        return glyphs.point(lambda v: 255 if v > low + .55 * (high - low) else 0)

    normal = button_ink("enabled")
    checkmark = ImageChops.difference(normal, button_ink("copied")).histogram()[255]
    expired = ImageChops.difference(normal, button_ink("expired")).histogram()[255]
    if checkmark < 80 or expired > 40:
        raise AssertionError("Web Shell copy feedback did not expire")
    for name in ("rotating", "disabling"):
        if abs(ink(name, url) - ink("enabled", url)) > 22:
            raise AssertionError(f"Pending {name} should retain the last masked URL")
        if ink(name, (245, 539, 650, 561)) > 15:
            raise AssertionError(f"Stale confirmation while {name}")
    for name in ("copied", "expired", "rotated"):
        if ink(name, (245, 539, 650, 561)) < 150:
            raise AssertionError(f"Web Shell note is missing after {name}")
    for y in (514, 529):
        rect = (244, y-6, 411, y+6)
        if ink("relay-selection", rect) - ink("relay", rect) < 750:
            raise AssertionError(f"Relay selection missing on line at {y}")


def typography_controls(directory):
    """Check the shared preview, native dropdown anchors and blink presets at 14 pt."""
    def frame(name):
        with Image.open(directory / f"settings-terminal-{name}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    def accent(im, x, y):
        r, g, b = im.getpixel((x, y))
        return b-g > 56 and b-r > 40

    terminal, advanced = frame("14"), frame("advanced")
    a = terminal.crop((252, 107, 695, 158))
    b = advanced.crop((252, 81, 695, 132))
    if sum(ImageChops.difference(a, b).convert("L").histogram()[20:]) > 30:
        raise AssertionError("Opening Advanced changed the 14 pt font preview")
    added, reset, ordered = (frame(name) for name in ("added", "spacing-reset", "reordered"))

    def contrast(image, x, y):
        lo, hi = image.crop((x-6, y-7, x+7, y+7)).getchannel("G").getextrema()
        return hi-lo

    # A disabled reset arrow must stay visible and reserve the same space.
    if not 24 < contrast(reset, 574, 174) < contrast(added, 574, 174)-30:
        raise AssertionError("Reset arrow disappeared or stayed enabled at zero spacing")
    if ImageChops.difference(added, reset).crop((244, 195, 708, 230)).getbbox():
        raise AssertionError("Resetting character spacing changed the line height control")
    for y, enabled, disabled in ((472, 669, 640), (512, 640, 669)):
        if contrast(ordered, enabled, y) < contrast(ordered, disabled, y)+35:
            raise AssertionError(f"Wrong fallback boundary button enabled at {y}")
    synthesis = frame("synthesis")
    if synthesis.crop((552, 284, 620, 303)).getchannel("R").getextrema()[1] < 195:
        raise AssertionError("Selected font style must have a light label")
    if min(abs(synthesis.getpixel((651, 340))[1] - synthesis.getpixel((651, y))[1])
           for y in (338, 342)) < 8:
        raise AssertionError("Missing divider before the individual font styles")
    for name, expected in (("cursor", 216), ("blink", 255), ("effects", 374), ("synthesis", 294)):
        im = frame(name)
        selected = [y for y in range(120, 500) if accent(im, 667, y)]
        if len(selected) < 24 or abs(sum(selected) / len(selected) - expected) > 2:
            raise AssertionError(f"Incorrect {name} anchor or menu selection")
    blink, cursor, custom = frame("blink"), frame("cursor"), frame("custom")
    with Image.open(directory / "settings-blink-drag.png") as image:
        held = image.convert("RGB").resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
    if not accent(held, 667, 283) or accent(held, 667, 255):
        raise AssertionError("Tracking Fast must move the highlight while the blink setting is still Normal")
    # The prompt still shows a bar until a choice is accepted.
    if not accent(held, 334, 172) or accent(held, 340, 172):
        raise AssertionError("Dragging a preset changed the cursor style")
    # Block and bar start at the same column. The prompt ignores the sample's extra spacing.
    if not all(accent(im, 334, 172) for im in (cursor, blink)) or not accent(cursor, 340, 172) or accent(blink, 340, 172):
        raise AssertionError("Block and bar preview widths or prompt columns differ")
    for y in (208, 301):
        center = blink.getpixel((651, y))[1]
        if min(abs(center - blink.getpixel((651, y + d))[1]) for d in (-2, 2)) < 8:
            raise AssertionError(f"Missing blink menu divider at {y}")
    if not all(accent(custom, 615, y) for y in (283, 305)):
        raise AssertionError("Missing focused custom interval editor")


def typography_styles(directory):
    """Same ink and text across all modes. Only the two styled spans should change."""
    def frame(name):
        with Image.open(directory / f"settings-type-{name}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    plain = frame("neither")
    warning = plain.crop((250, 122, 690, 136)).convert("L").point(lambda k: 255 if k < 180 else 0)
    x0, _, x1, _ = warning.getbbox()
    # The warning occupies 52 cells. Split inside the space before the italic suffix.
    split = round(250 + x0 + (x1 - x0) * 15.6 / 52)
    message = (250, 136, split, 152)
    timing = (split, 136, 490, 152)

    def changed(a, b, box):
        diff = ImageChops.difference(a.crop(box), b.crop(box)).convert("L")
        return sum(diff.histogram()[12:])

    bold = frame("bold")
    italic = frame("italic")
    for name, sample, expected, untouched in [
        ("bold", bold, message, timing), ("italic", italic, timing, message)
    ]:
        if changed(plain, sample, expected) < 80 or changed(plain, sample, untouched) > 3:
            raise AssertionError(f"Incorrect {name} preview or adjacent text shifted")
    for name in ("always", "available"):
        sample = frame(name)
        if changed(sample, bold, message) > 3 or changed(sample, italic, timing) > 3:
            raise AssertionError(f"Missing bold or italic in {name} preview")
    for name in ("always", "available", "bold", "italic"):
        if changed(plain, frame(name), (250, 105, 690, 136)) > 3:
            raise AssertionError(f"Regular preview lines changed in {name}")


def numeric_settings(directory):
    """Verify drafts, selection, preview reflow, step limits and palette overrides."""
    def frame(name):
        with Image.open(directory / f"settings-{name}.png") as shot:
            return srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    def preview_bottom(image):
        return next(y for y in range(117, 345) if image.getpixel((250, y))[1] < 235)

    with Image.open(BASELINES / "settings-terminal.png") as baseline:
        mac = srgb_reference(baseline).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
    win = frame("terminal")

    # Compare aligned labels and digits independently of antialiasing and font weight.
    def ink(image, rect):
        return image.crop(rect).getchannel("G").point(lambda k: 255 if k < 185 else 0).getbbox()

    for rect in ((243, 57, 378, 85), (636, 212, 675, 230), (243, 379, 450, 397),
                 (243, 399, 595, 418), (243, 444, 580, 462)):
        a, b = ink(mac, rect), ink(win, rect)
        if not a or not b or any(abs(x-y) > 3 for x, y in zip(a, b)):
            raise AssertionError(f"Terminal settings text moved in {rect}: {a} vs {b}")

    def highlighted(image, y):
        r, g, b = image.getpixel((559, y))
        return b - r > 40 and b - g > 60

    held = frame("font-held")
    if highlighted(held, 93) or win.getpixel((695, 182))[1] - held.getpixel((695, 182))[1] < 12:
        raise AssertionError("The chooser should appear only after release over the button")
    def scope_span(name):
        image = frame("font-" + name)
        xs = []
        for x in range(330, 620):
            r, g, b = image.getpixel((x, 53))
            if b - r > 95 and b - g > 55:
                xs.append(x)
        if not xs or abs(xs[-1] - xs[0] - 131) > 4:
            raise AssertionError(f"Incorrect font scope segment width at {name}")
        return xs[0]

    start, mid, end = map(scope_span, ("scope-held", "sliding", "all"))
    if abs(end - start - 138) > 2 or not start < mid < end or scope_span("selection") != start:
        raise AssertionError(f"Font scope selection or transition missing: {start}, {mid}, {end}")
    if frame("font-scope-held").getpixel((578, 61))[1] + 20 > frame("font-selection").getpixel((578, 61))[1]:
        raise AssertionError("Font scope has no feedback while the mouse is held")

    choice, marked = frame("font-selection"), frame("font-ime")
    if not all(highlighted(im, 93) and not highlighted(im, 119) for im in (choice, marked)):
        raise AssertionError("Marked text should not commit the font filter")
    selection = (362, 16, 394, 40)
    ink_delta = sum(choice.crop(selection).getchannel("G").histogram()[:220]) - sum(
        marked.crop(selection).getchannel("G").histogram()[:220])
    # Use the whole underline, independent of the caret blink phase or a
    # one-pixel shift in the localized button that anchors the popover.
    underline = max(sum(marked.getpixel((x, y))[1] < 135 for x in range(370, 402))
                    for y in range(35, 40))
    if ink_delta < 80 or underline < 22:
        raise AssertionError("Font search selection or composition underline missing")
    tip = [y for y in range(167, 198) if choice.getpixel((624, y))[1] > 238]
    if not tip or len(tip) > 16 or abs((tip[0] + tip[-1]) / 2 - 182) > 1:
        raise AssertionError(f"Font popover arrow missed the Choose button: {tip}")
    # Entering the second row highlights it. After Up, motion within that
    # same row must leave the keyboard selection on the first result.
    for name, row in (("hover", 119), ("keyboard", 93)):
        result = frame("font-" + name)
        if not highlighted(result, row) or highlighted(result, 212 - row):
            raise AssertionError(f"Incorrect font highlight after {name}")

    selected = {}
    for state in ("caret", "selection", "draft", "drag", "ime"):
        image = frame("number-" + state)
        ring = image.crop((637, 206, 651, 213)).getchannel("G")
        if ring.getextrema()[0] > 150 or abs(preview_bottom(image) - 156) > 2:
            raise AssertionError(f"Numeric focus or preview changed during {state}")
        field = image.crop((652, 210, 670, 229)).getchannel("G")
        selected[state] = sum(field.histogram()[:220])
    if selected["drag"] - selected["selection"] < 35 or selected["selection"] - selected["caret"] < 30:
        raise AssertionError(f"Partial and full selection are indistinguishable: {selected}")
    invalid = frame("number-invalid")
    if not any(r > 200 and g < 130 and b < 120 for r, g, b in
               (invalid.getpixel((645, y)) for y in range(215, 222))):
        raise AssertionError("Invalid font size is missing the red border")

    for state, bottom in (("applied", 165), ("minimum", 144), ("maximum", 339)):
        image = frame("number-" + state)
        if abs(preview_bottom(image) - bottom) > 2:
            raise AssertionError(f"Preview height did not update at {state}")
        y = bottom + 64
        for offset, disabled in ((-5, "maximum"), (5, "minimum")):
            arrow = image.crop((679, y+offset-3, 688, y+offset+3)).getchannel("G")
            darkest = arrow.getextrema()[0]
            if darkest > 185 or (darkest > 100) != (state == disabled):
                raise AssertionError(f"Wrong stepper arrow at {state}, offset {offset}")
    pressed = frame("number-pressed")
    if pressed.getpixel((679, 216))[1] > 150 or preview_bottom(frame("number-repeat")) < 167:
        raise AssertionError("Press or repeat feedback is missing")

    for state, expected in (("contrast-off", (255, 255, 255)), ("locked", (167, 91, 255)),
                            ("p3", (255, 255, 91)), ("dark", (255, 255, 129))):
        image = frame("colors-" + state)
        for y, value in zip((397, 443, 489), expected):
            if abs(image.getpixel((680, y))[1] - value) > 16:
                raise AssertionError(f"Wrong color switch during {state} at {y}")
        if (image.getpixel((630, 391))[1] < 120) != (state == "dark"):
            raise AssertionError(f"Wrong color card appearance during {state}")
        if state == "dark" and image.crop((491, 321, 672, 330)).getchannel("G").getextrema()[1] > 80:
            raise AssertionError("Unexpected tooltip above the dark color card")

    terminal_preview_colors(directory)


def terminal_preview_colors(directory):
    # The source values are #f2c691 and #ac6a86. Compare to their converted
    # sRGB values at the middle of the paper and inside the selection fill.
    from PIL import ImageChops
    for sample, y in (("type", 126), ("cursor", 151), ("selection", 319)):
        for mode in ("srgb", "p3", "restored"):
            with Image.open(directory / f"settings-paper-{mode}-{sample}.png") as shot:
                image = srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
            def near(color, expected):
                return all(abs(a-b) <= 2 for a, b in zip(color, expected))
            paper, selected = ((251, 196, 137), (183, 102, 135)) if mode == "p3" else (
                (242, 198, 145), (172, 106, 134))
            if not near(image.getpixel((660, y)), paper):
                raise AssertionError(f"Incorrect preview background in {mode} {sample}")
            if sample == "selection":
                fill = image.crop((317, y-7, 423, y+7))
                if sum(n for n, c in fill.getcolors(2000) if near(c, selected)) < 150:
                    raise AssertionError(f"Incorrect selection color in {mode}")
            top, bottom = {"type": (100, 158), "cursor": (136, 170), "selection": (305, 335)}[sample]
            box = image.crop((245, top, 710, bottom))
            if mode == "srgb":
                original = box
            if mode == "restored" and ImageChops.difference(original, box).getbbox():
                raise AssertionError(f"Restoring sRGB did not restore {sample}")


SIDEBAR_ITEMS = (
    ("界面", 120), ("主题", 152), ("终端", 197), ("快捷键", 229), ("集成", 261),
    ("计划任务", 293), ("远程主机", 325), ("通知", 357), ("开发者", 402),
)


def sidebar_pair(directory, name):
    with Image.open(BASELINES / f"{name}.png") as ref, Image.open(directory / f"{name}.png") as shot:
        mac = srgb_reference(ref).convert("RGB").resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
        win = shot.convert("RGB").resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
    return mac, win


def sidebar_gallery(directory, name):
    """Embed only the measured 20 pt regions so comparisons also work offline."""
    def thumbnail(frame, platform):
        buf = BytesIO()
        frame.save(buf, "PNG")
        data = base64.b64encode(buf.getvalue()).decode("ascii")
        return f'<div><img width="60" height="60" alt="{platform}" src="data:image/png;base64,{data}">{platform}</div>'

    mac, win = sidebar_pair(directory, name)
    cards = []
    total = 0
    for title, y in SIDEBAR_ITEMS:
        box = (26, y - 10, 46, y + 10)
        a, b = mac.crop(box), win.crop(box)
        red, green, blue = ImageChops.difference(a, b).split()
        count = sum(ImageChops.lighter(ImageChops.lighter(red, green), blue).histogram()[25:])
        total += count
        cards.append(f'<article><strong>{title}</strong>{thumbnail(a, "macOS")}{thumbnail(b, "Windows")}'
                     f'<span>差异 {count} / 400</span></article>')
    return (f'<summary>设置侧栏图标 · 3 倍放大　差异 {total} / {400 * len(cards)} 像素</summary>'
            + '<div class="tiles">' + ''.join(cards) + '</div>')


def settings_artwork(directory):
    """Compare the sidebar and the history control against color-managed Mac references."""
    for name in ("settings-interface", "settings-interface-dark"):
        mac, win = sidebar_pair(directory, name)
        error = ImageChops.difference(mac, win)
        for page, y in SIDEBAR_ITEMS:
            icon = error.crop((26, y - 10, 46, y + 10))
            channels = icon.split()
            avg = sum(sum(i * count for i, count in enumerate(c.histogram()))
                      for c in channels) / (20 * 20 * 3)
            limit = 7
            if avg > limit:
                raise AssertionError(f"{name} {page} icon mean channel error {avg:.2f} exceeds {limit}")
        if name.endswith("-dark"):
            for at in ((8, 44), (214, 50), (66, 563), (66, 564), (177, 120),
                       (259, 8), (258, 43), (223, 26), (295, 26)):
                if max(error.getpixel(at)) > 7:
                    raise AssertionError(f"Wrong dark sidebar or history edge at {at}: {win.getpixel(at)}")


def picker_artwork(directory):
    """Measure the rendered indicator against the macOS form at one logical scale."""
    for name, rows in (
        ("settings-interface", (453, 491)),
        ("settings-interface-dark", (453, 491)),
        ("settings-terminal", (260,)),
        ("language-chinese-settings", (260,)),
    ):
        mac, win = sidebar_pair(directory, name)
        for y in rows:
            def center(frame):
                gray = frame.convert("L")
                bg = gray.getpixel((681, y))
                # Use both the circular fill and the strokes. A text font
                # change should not move the button relative to the row.
                weights = [sum(abs(gray.getpixel((x, row)) - bg) for x in range(685, 708))
                           for row in range(y - 13, y + 13)]
                if not sum(weights):
                    raise AssertionError(f"Missing picker at {name} y={y}")
                return sum((i + .5 + y - 13) * n for i, n in enumerate(weights)) / sum(weights)
            region = (683, y - 13, 710, y + 13)
            delta = ImageChops.difference(mac.crop(region), win.crop(region)).convert("L")
            mean = sum(i * n for i, n in enumerate(delta.histogram())) / (delta.width * delta.height)
            if abs(center(mac) - center(win)) > .8 or mean > 9:
                raise AssertionError(f"{name} picker at {y}, expected center {center(mac):.2f}, "
                                     f"got {center(win):.2f}, mean luma error {mean:.2f}")


def settings_updates(directory):
    """Check the software update card, menu and in-place changes on retry."""
    def frame(suffix):
        with Image.open(directory / f"settings-updates{suffix}.png") as image:
            return image.convert("RGB").resize(SETTINGS_SIZE)

    def changed(before, after, rect):
        a, b = before.crop(rect), after.crop(rect)
        red, green, blue = ImageChops.difference(a, b).split()
        peak = ImageChops.lighter(red, ImageChops.lighter(green, blue))
        return sum(peak.histogram()[16:])

    idle, notify, install, held, error, zh, restored = map(
        frame, ("", "-notify", "-install", "-held", "-error", "-zh", "-restored"))
    for before, after in [(idle, notify), (notify, install)]:
        if changed(before, after, (500, 446, 706, 478)) < 65 or changed(before, after, (242, 529, 718, 560)) < 170:
            raise AssertionError("Changing the update policy must update both the selection and the footer")
    if changed(install, held, (563, 487, 708, 523)) < 320:
        raise AssertionError("No press feedback on Check for Updates")
    for before, after in [(install, error), (zh, restored)]:
        if changed(before, after, (241, 501, 558, 529)) < 60:
            raise AssertionError("The update subtitle did not switch between version and feed error")
    menu = frame("-menu")
    for suffix in ("-drag-top", "-drag-bottom"):
        if changed(frame(suffix), menu, (531, 420, 708, 498)) > 30:
            raise AssertionError(f"Popup changed position or selection with {suffix}")
    r, g, b = frame("-menu").getpixel((693, 485))
    if b-g < 55:
        raise AssertionError("Update policy menu did not highlight Install when Idle")


def hosted_integration_box(box, *, standalone=False):
    # The Mac captures predate SettingsAgentLogoStrip (18 + 8) in both
    # hosts and the Terminal's local naming accessory (52 + 10).
    x, y, right, bottom = box
    shift = (26 if y >= 90 else 0) + (62 if y >= 170 and not standalone else 0)
    return x, y + shift, right, bottom + shift


def settings_text_metrics(directory, *, standalone=False, services_only=False):
    """Measure text independently of antialiasing and the surrounding card."""
    interface = {
        "Selected category": (53, 108, 164, 132),
        "Themes": (53, 141, 180, 164),
        "Scheduled Tasks": (53, 282, 196, 303),
        "Remote Hosts": (53, 313, 196, 337),
        "Search prompt": (55, 67, 191, 88),
        "Appearance": (241, 57, 361, 87),
        "Color scheme": (245, 97, 385, 120),
        "Tint with theme": (239, 222, 435, 249),
        "Tabs": (241, 276, 354, 306),
        "Tab style": (240, 320, 355, 349),
        "Fill available space": (240, 365, 425, 389),
        "Show tab icons": (240, 402, 401, 428),
        "Use color for tab icons": (240, 439, 440, 468),
        "Shell icon theme": (240, 477, 407, 507),
        "Window": (241, 536, 360, 565),
    }
    samples = {
        "interface": interface,
        "interface-dark": interface,
        "themes": {
            "Light Mode": (240, 60, 318, 85),
            "Active": (318, 60, 391, 85),
            "New": (679, 60, 714, 85),
            "New icon": (659, 63, 677, 83),
            "Default": (246, 320, 317, 348),
            "Built-in": (382, 320, 449, 348),
            "Ivory": (252, 197, 358, 220),
            "Lavender": (369, 197, 481, 220),
            "Newsprint": (486, 197, 606, 220),
            "Orchard": (611, 197, 719, 220),
            "Dark Mode": (240, 286, 352, 311),
            "Use extended theme palette": (242, 225, 538, 256),
            "Import Theme": (240, 512, 384, 540),
            "Merino": (249, 423, 361, 441),
            "Basalt": (511, 423, 616, 441),
            "Themes": (301, 13, 440, 46),
            "Card preview": (261, 135, 290, 166),
        },
        "terminal": {
            "Typography": (241, 57, 353, 87),
            "Terminal font": (241, 166, 389, 196),
            "Font size": (241, 204, 345, 239),
            "Style": (241, 247, 340, 276),
            "Advanced": (241, 285, 340, 313),
            "Colors": (241, 338, 332, 371),
            "Improve contrast": (241, 377, 445, 398),
            "Force palette": (241, 424, 450, 445),
            "Display P3": (241, 469, 445, 491),
            "Cursor": (241, 538, 324, 565),
        },
        "chinese": {
            "界面": (53, 109, 180, 131),
            "终端": (53, 184, 192, 209),
            "字体排印": (241, 57, 355, 87),
            "终端字体": (241, 165, 388, 195),
            "字号": (241, 204, 344, 239),
            "样式": (241, 247, 328, 276),
            "高级": (241, 285, 350, 313),
            "颜色": (241, 338, 360, 371),
            "对比度": (241, 378, 455, 399),
            "对比度说明": (241, 400, 550, 418),
            "调色板": (241, 424, 460, 445),
            "调色板说明": (241, 446, 560, 462),
            "P3": (241, 469, 451, 490),
            "P3 说明": (241, 492, 550, 510),
            "光标": (241, 536, 325, 564),
        },
        "integrations": {
            "Coding Agents": (242, 59, 381, 87),
            "Agent integration": (241, 95, 515, 115),
            "Agent description": (241, 116, 634, 135),
            "Web Shell status": (690, 182, 715, 209),
            "Feishu status": (627, 306, 715, 332),
            "Agent footnote": (241, 143, 712, 169),
            "Web Shell": (241, 180, 338, 210),
            "Permanent URL": (241, 217, 480, 241),
            "Permanent URL hint": (243, 243, 643, 274),
            "Feishu": (241, 303, 345, 333),
            "Feishu connection": (291, 342, 580, 366),
            "Feishu connection hint": (291, 366, 693, 412),
            "Existing bot": (245, 461, 580, 484),
        },
        "schedules": {
            "Scheduled Tasks": (300, 10, 536, 42),
            "Connect Feishu": (291, 71, 622, 96),
            "Connection required": (291, 96, 705, 130),
            "Go to Feishu Settings": (298, 136, 430, 156),
        },
        "remoteHosts": {
            "Remote Hosts": (243, 70, 392, 94),
            "Host subtitle": (242, 95, 555, 128),
            "Configured Hosts": (242, 151, 427, 186),
            "Empty list": (242, 198, 700, 238),
            "Relay Server": (242, 270, 365, 299),
            "Relay status": (258, 503, 490, 526),
            "Relay toggle": (243, 310, 420, 331),
            "Relay URL": (243, 374, 431, 404),
            "Relay token": (243, 414, 441, 443),
            "Relay address prompt": (452, 379, 707, 398),
            "Deploy server": (257, 542, 450, 565),
        },
    }

    def measure(frame, box):
        crop = frame.crop(box)
        # The background is the modal shade in these text-only regions.
        histogram = crop.histogram()
        bg = max(range(256), key=histogram.__getitem__)
        # The same labels use light ink on a dark card in dark appearance.
        polarity = -1 if bg > 127 else 1
        contrast = crop.point(lambda value: polarity * (value - bg) - 5)
        bounds = contrast.point(lambda value: 255 if value > 22 else 0).getbbox()
        if not bounds:
            raise AssertionError(f"Missing settings text in {box}")
        rows = [sum(i * n for i, n in enumerate(contrast.crop((0, y, crop.width, y+1)).histogram()))
                for y in range(crop.height)]
        return (bounds[2] - bounds[0], bounds[3] - bounds[1],
                sum(i * n for i, n in enumerate(rows)) / sum(rows), sum(rows))

    def frame(folder, filename):
        with Image.open(folder / f"{filename}.png") as image:
            return srgb_reference(image).convert("L").resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    # The helper has its own sidebar, but the detail panels use the same
    # geometry and text as the terminal's settings on both platforms.
    helper_pages = {
        "integrations": "server-settings-integrations",
        "schedules": "server-settings-schedules",
        "remoteHosts": "server-settings-hosts",
    }
    for page, labels in samples.items():
        if (standalone or services_only) and page not in helper_pages:
            continue
        name = "language-chinese-settings" if page == "chinese" else f"settings-{page}"
        mac = frame(BASELINES, name)
        win = frame(directory, helper_pages[page] if standalone else name)
        if page == "integrations":
            agent_logo_strip(win)
        for name, box in labels.items():
            w0, h0, y0, ink0 = measure(mac, box)
            actual = hosted_integration_box(box, standalone=standalone) if page == "integrations" else box
            w, h, y, ink = measure(win, actual)
            yield page, name, w - w0, h - h0, y - y0, ink / ink0, w0


def check_settings_text(directory, *, standalone=False, services_only=False):
    # Glyphs differ across platforms. Constrain the extent, center of ink
    # and total contrast rather than comparing individual rasterized pixels.
    differences = []
    interface = []
    import runpy
    metrics = list(settings_text_metrics(
        directory, standalone=standalone, services_only=services_only))
    runpy.run_path(str(SCENARIOS))["windows_server_card_labels"](metrics)
    for page, label, dw, dh, dy, ratio, width in metrics:
        if (abs(dw) > max(4, width * .055) or abs(dh) > 2 or abs(dy) > 1.5
                or abs(ratio - 1) > .22):
            raise AssertionError(
                f"{page} / {label} differs from macOS by {dw:+d} x {dh:+d} pt, "
                f"center {dy:+.2f} pt, contrast {ratio:.1%}"
            )
        differences.append(abs(ratio - 1))
        if page in ("interface", "interface-dark"):
            interface.append(abs(ratio - 1))
    if interface:
        mean = sum(interface) / len(interface)
        if mean > .08:
            raise AssertionError(f"Mean interface label contrast difference from macOS is {mean:.1%}")
    mean = sum(differences) / len(differences)
    if mean > .11:
        raise AssertionError(f"Mean text contrast difference from macOS is {mean:.1%}")
    print(f"Compared {len(differences)} settings labels with macOS, mean contrast difference {mean:.1%}")


def service_controls(directory):
    """Compare light button labels and dark symbols independently of the card."""
    def ink(frame, box, light):
        crop = frame.crop(box).convert("L")
        bg = max(range(256), key=crop.histogram().__getitem__)
        polarity = 1 if light else -1
        mask = crop.point(lambda v: (v - bg) * polarity - 5)
        bounds = mask.point(lambda v: 255 if v > 18 else 0).getbbox()
        if not bounds:
            raise AssertionError(f"Missing service control in {box}")
        return bounds, sum(i * n for i, n in enumerate(mask.histogram()))

    for name, controls in (
        ("settings-integrations", (
            ("QR finder", (257, 423, 278, 441), True),
            ("Scan to connect", (280, 423, 408, 441), True),
            ("Manual setup chevron", (692, 461, 710, 484), False),
        )),
        ("settings-remoteHosts", (
            ("Add Remote Host", (574, 90, 706, 108), True),
            ("Reveal token", (688, 416, 711, 444), False),
            ("Disabled Apply", (664, 504, 706, 522), True),
        )),
    ):
        mac, win = sidebar_pair(directory, name)
        for label, box, light in controls:
            a, ref = ink(mac, box, light)
            target = hosted_integration_box(box) if name == "settings-integrations" else box
            b, actual = ink(win, target, light)
            if max(abs(x-y) for x, y in zip(a, b)) > 2 or abs(actual/ref - 1) > 0.22:
                raise AssertionError(f"{label}: {a} vs {b}, relative contrast {actual/ref:.2f}")


def settings_forms(directory):
    """Check the shared forms and the controls hidden by notification policy changes."""
    def image(name, source=directory):
        with Image.open(source / f"settings-{name}.png") as shot:
            return srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.BOX)

    check_settings_text(directory)
    service_controls(directory)
    # Compare integrated contrast across the two sides of a half point.
    # This catches missing lines on high DPI and one-pixel rounding at 1x.
    for page, x, positions in [
        ("interface", 406, (215.5, 356.5, 395.5, 433.5, 472)),
        ("interface-dark", 406, (215.5, 356.5, 395.5, 433.5, 472)),
        ("terminal", 510, (198, 241, 279.5, 419.5, 465.5)),
        ("themes", 550, (220, 446)),
        ("notifications", 507, (282, 321, 360, 453, 498)),
    ]:
        reference, actual = image(page, BASELINES), image(page)
        for y in positions:
            def profile(frame):
                g = frame.getchannel("G")
                bg = g.getpixel((x, int(y) - 3))
                return [abs(g.getpixel((x, row)) - bg) for row in range(int(y)-1, int(y)+3)]
            a, b = profile(reference), profile(actual)
            if abs(sum(a)-sum(b)) > 7 or max(abs(i-j) for i,j in zip(a,b)) > 7:
                raise AssertionError(f"{page} divider near {y} expected {a}, got {b}")

    normal, moved = image("notifications"), image("notify-top")
    for frame, selected in [(normal, 5), (moved, 0)]:
        for i in range(6):
            x, y = 608 + 37*(i%3), 112 + 38*(i//3)
            r, g, b = frame.getpixel((x, y))
            if (b-g > 55) != (i == selected):
                raise AssertionError(f"Wrong notification position {selected}, slot {i}")
    held, cancelled = image("notify-press"), image("notify-cancel")
    def green(frame, x, y):
        return frame.getpixel((x, y))[1]

    rest = green(normal, 682, 150)
    if not rest + 20 < green(held, 682, 150) < rest + 75:
        raise AssertionError("Notification position press not visible")
    if abs(green(moved, 608, 112) - rest) > 3 or abs(green(cancelled, 682, 150) - rest) > 3:
        raise AssertionError("Notification position retained its pressed style after release")
    if abs(green(image("notify-preview"), 695, 304) - green(image("notify-blocked"), 695, 304)) > 4:
        raise AssertionError("Preview button stayed pressed")
    reference = image("notifications", BASELINES)
    for at in [(604, 112), (655, 130), (645, 149), (682, 148)]:
        if max(abs(a-b) for a,b in zip(normal.getpixel(at), reference.getpixel(at))) > 5:
            raise AssertionError(f"Notification position preview differs from macOS at {at}")

    def ink(frame, box):
        low, high = frame.crop(box).convert("L").getextrema()
        return high - low

    for name in ("blocked", "working", "muted", "disabled", "preview", "error", "done"):
        frame = image("notify-" + name)
        for box in [(245, 69, 273, 102), (283, 68, 618, 85), (283, 86, 622, 104)]:
            if ink(frame, box) < 35:
                raise AssertionError(f"Missing {name} status icon, title or description in {box}")
        enabled = name != "disabled"
        sound = enabled and name not in ("muted", "working")
        for box, visible in [((245, 122, 434, 230), enabled), ((246, 245, 418, 281), enabled),
                             ((245, 289, 426, 321), sound), ((685, 289, 708, 321), sound)]:
            if (ink(frame, box) > 42) != visible:
                raise AssertionError(f"Unexpected {name} controls at {box}")
    menu = image("notify-sounds")
    if ink(menu, (521, 310, 664, 463)) < 70:
        raise AssertionError("Missing sound choices")


def server_network_controls(directory):
    """Compare real field and switch rendering across normal, failed and fixed binds."""
    def frame(suffix):
        with Image.open(directory / f"server-settings{suffix}.png") as shot:
            return shot.convert("RGB").resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)

    # Sample above the glyphs. Only the active field should be highlighted,
    # and the path selection must cover both sides of the central omission.
    path, mask = (frame("-selection-" + name).getchannel("G") for name in ("config", "mask"))
    for x in (360, 520, 695):
        if mask.getpixel((x, 195)) - path.getpixel((x, 195)) < 24:
            raise AssertionError("Path selection missing or still visible after changing fields")
    for x in (521, 551, 577):
        if path.getpixel((x, 536)) - mask.getpixel((x, 536)) < 24:
            raise AssertionError("Masked value was not selected across its visible range")
    if abs(mask.getpixel((480, 536)) - path.getpixel((480, 536))) > 8:
        raise AssertionError("Masked selection extends into blank space")
    normal, locked, invalid = (frame(s) for s in ("", "-locked", "-invalid"))

    def changed(a, b, box):
        diff = ImageChops.difference(a.getchannel("G"), b.getchannel("G")).crop(box)
        return sum(diff.histogram()[18:])

    # Back should restore the selected row of a long result list. Ignore
    # the search cursor, toolbar navigation and transient scrollbar.
    if changed(frame("-search-deep"), frame("-search-back"), (244, 78, 704, 553)) > 450:
        raise AssertionError("Back did not reveal the same selected search result")
    # These actions come from different cards. Both should place the relay
    # heading at the top of the detail pane, even after navigating back.
    relay = frame("-web-relay")
    if changed(relay, frame("-feishu-relay"), (240, 54, 718, 344)) > 120:
        raise AssertionError("Feishu and Web Shell opened different relay sections")
    if changed(relay, frame("-hosts"), (240, 54, 718, 344)) < 3000:
        raise AssertionError("The helper did not scroll to the relay section")

    def ink(shot, box, dark=False):
        values = shot.crop(box).convert("L").histogram()
        return sum(values[90:] if dark else values[:180])

    # The center of the detail pane is (477.5, 312) after the toolbar.
    # No controls from the form should show through the connection screen.
    for suffix, dark in (("-disconnected", False), ("-unavailable-zh", True), ("-denied-zh", True)):
        failed = frame(suffix)
        for region, minimum in (((461, 253, 495, 286), 35),
                                ((370, 291, 585, 316), 150),
                                ((370, 317, 585, 340), 70),
                                ((436, 345, 520, 370), 45)):
            if ink(failed, region, dark) < minimum:
                raise AssertionError(f"Missing connection content in {region} on {suffix}")
        if ink(failed, (241, 85, 705, 236), dark) > 20:
            raise AssertionError(f"Stale content behind the connection message on {suffix}")
    if changed(frame("-unavailable-zh"), frame("-denied-zh"), (302, 317, 653, 340)) < 100:
        raise AssertionError("Access denied should have a distinct localized connection reason")
    pending = frame("-connecting")
    if (ink(pending, (468, 289, 488, 310)) < 10
            or ink(pending, (357, 312, 599, 338)) < 120
            or ink(pending, (436, 345, 520, 370)) > 10):
        raise AssertionError("Retry must replace the action with progress and its label")
    if ink(frame("-recovered"), (241, 70, 710, 250), True) < 500:
        raise AssertionError("Remote Hosts did not return after the server reconnected")

    if changed(frame("-relay-resumed"), frame("-recovered"), (240, 66, 706, 338)) < 2200:
        raise AssertionError("Reconnect did not restore the relay section before scrolling back")
    # Add Host starts at the address field. After a connection interruption
    # the name field should regain focus, with no stale sheet in the meantime.
    opened = frame("-host-open")
    resumed = frame("-host-resumed")
    interrupted = frame("-host-interrupted")
    closed = frame("-host-closed")

    def border(shot, top):
        return sum(shot.getchannel("B").crop((168, top - 3, 575, top + 4)).histogram()[160:])

    for shot, focus_y, other_y in ((opened, 228, 286), (resumed, 286, 228)):
        if border(shot, focus_y) < 270 or border(shot, other_y) > 80:
            raise AssertionError("Unexpected focus ring in Add Host")
    if border(interrupted, 228) > 80 or ink(interrupted, (430, 345, 520, 370), True) < 45:
        raise AssertionError("Disconnected host sheet still obscures Retry")
    if changed(closed, frame("-recovered"), (152, 165, 588, 406)) > 100:
        raise AssertionError("Host sheet did not return to the original settings page")

    # The dimming scrim covers the window buttons too. The mid-animation
    # capture is omitted when Windows disables client-area animations.
    def red_light(shot):
        # The rollover glyph crosses the centre. Sample the fill within
        # the disc so leaving the pointer on Close cannot darken the result.
        return shot.crop((22, 22, 31, 31)).getchannel("R").getextrema()[1]

    if red_light(closed) - red_light(resumed) < 35:
        raise AssertionError("The parent title bar remained above the host sheet")
    if (directory / "server-settings-host-closing.png").exists():
        fading = red_light(frame("-host-closing"))
        if not red_light(resumed) < fading < red_light(closed):
            raise AssertionError("Missing intermediate Add Host dismissal frame")

    row, actions = frame("-host-row"), frame("-host-actions")
    adding, editing = frame("-host-add-web"), frame("-host-edit")
    enabled, kept = frame("-host-permission"), frame("-host-token-kept")
    # Both forms have three fields, but HTTP(S) puts the token second
    # when adding and last when editing an existing host.
    if (changed(adding, editing, (174, 199, 548, 228)) < 155
            or changed(adding, editing, (174, 309, 548, 343)) < 75):
        raise AssertionError("Add and Edit do not show distinct field orders")
    if changed(editing, enabled, (530, 364, 571, 391)) < 155:
        raise AssertionError("Permission switch did not move after clicking")
    if changed(editing, kept, (176, 316, 486, 340)) < 95:
        raise AssertionError("Expected the saved token placeholder when clearing a token")
    for modal in (editing, kept, frame("-host-conflict")):
        if ink(modal, (596, 219, 656, 243), True) > 10:
            raise AssertionError("An Edit tooltip appeared above the host sheet")
    error = frame("-host-conflict").crop((170, 370, 565, 420))
    if sum(ImageChops.subtract(error.getchannel("R"), error.getchannel("G")).histogram()[70:]) < 40:
        raise AssertionError("Missing conflict notice when permission was revoked during editing")
    badge = frame("-host-badge")
    if (changed(badge, row, (335, 193, 525, 217)) < 120
            or changed(badge, row, (245, 219, 655, 232)) > 24):
        raise AssertionError("Peer control badge is missing or displaced the address")
    # Selection follows the address width, including the omitted middle,
    # without highlighting the host name, badge, edit button or trash icon.
    for plain, selected, left, right in (
        (row, frame("-selection-address"), 245, 378),
        (frame("-address-long"), frame("-selection-long"), 245, 650),
        (frame("-address-narrow"), frame("-selection-narrow"), 330, 650),
    ):
        if changed(plain, selected, (left, 217, right, 233)) < (right - left) * 7:
            raise AssertionError("Address selection does not cover the visible label")
        if (changed(plain, selected, (left, 194, 650, 216)) > 12
                or changed(plain, selected, (658, 198, 710, 235)) > 12):
            raise AssertionError("Address selection escaped its row")
    if changed(row, frame("-selection-relay"), (256, 494, 365, 526)) < 490:
        raise AssertionError("Relay status does not show a selection")
    if changed(frame("-pairing"), frame("-selection-pairing"), (402, 420, 690, 458)) < 1450:
        raise AssertionError("Masked pairing link does not show a selection")

    unsupported = frame("-host-unsupported")
    if (changed(unsupported, closed, (245, 193, 708, 240)) < 250
            or changed(unsupported, closed, (570, 87, 710, 110)) < 1000):
        raise AssertionError("Older server should explain why adding a host is disabled")
    if (ink(row, (245, 195, 405, 236), True) < 80
            or ink(row, (425, 195, 650, 236), True) > 10
            or ink(row, (657, 202, 709, 232), True) < 10):
        raise AssertionError("Expected host details, Edit and Remove without terminal actions")
    if (changed(actions, row, (330, 216, 526, 288)) < 250
            or changed(actions, row, (330, 296, 526, 327)) > 25):
        raise AssertionError("The server menu should only contain Edit and Remove")
    if changed(row, frame("-host-cancelled"), (220, 175, 716, 387)) > 80:
        raise AssertionError("Cancel must restore the host and dismiss the sheet")
    for suffix in ("-host-confirm", "-host-confirm-zh"):
        dialog = frame(suffix)
        baseline = frame("-host-removed") if suffix == "-host-confirm" else closed
        if red_light(baseline) - red_light(dialog) < 35:
            raise AssertionError("Removal sheet does not cover the window controls")
        focus = dialog.crop((240, 323, 500, 329)).convert("RGB")
        if sum(ImageChops.subtract(focus.getchannel("B"), focus.getchannel("R")).histogram()[51:]) < 240:
            raise AssertionError("Cancel should have keyboard focus on opening")
    if changed(frame("-host-confirm"), frame("-host-removed"), (225, 202, 516, 368)) < 2000:
        raise AssertionError("Removal confirmation did not close")

    if changed(normal, frame("-selection-status"), (510, 98, 710, 114)) < 1200:
        raise AssertionError("The server status line did not show its selection")
    # The form is available before server.info completes. No temporary
    # counts, PID or version should appear in place of the missing data.
    reading = frame("-status-pending")
    if ink(reading, (240, 289, 710, 490)) < 500:
        raise AssertionError("Network settings are missing while waiting for server.info")
    if changed(reading, frame("-partial"), (241, 115, 710, 159)) < 100:
        raise AssertionError("The pending status still includes a terminal count row")
    if changed(reading, normal, (450, 96, 710, 115)) < 100:
        raise AssertionError("The pending status still includes old process details")
    # The ServerPage error footer remains selectable after a timeout.
    timeout = frame("-status-timeout")
    region = (241, 464, 710, 558)
    red, green, blue = timeout.crop(region).split()
    if sum(ImageChops.subtract(red, ImageChops.lighter(green, blue)).histogram()[46:]) < 75:
        raise AssertionError("Missing status warning after a successful config read")
    if changed(timeout, frame("-selection-status-error"), region) < 1000:
        raise AssertionError("The status warning did not show the text selection")
    # Like ServerPage on macOS, form validation and rejected writes appear
    # below the last network row. Listener failures stay beside the address.
    for source, selected in ((invalid, "-selection-invalid"),
                             (frame("-rejected"), "-selection-save-error")):
        region = (242, 497, 712, 560)
        red, green, blue = source.crop(region).split()
        warning = ImageChops.subtract(red, ImageChops.lighter(green, blue))
        if sum(warning.histogram()[46:]) < 75:
            raise AssertionError(f"Missing network footer warning for {selected}")
        if changed(source, frame(selected), region) < 1600:
            raise AssertionError(f"Missing selectable error text for {selected}")
    narrow = frame("-selection-error")
    for top in (92, 106):
        row = narrow.crop((395, top, 710, top + 13)).convert("L")
        if sum(row.histogram()[:185]) < 90:
            raise AssertionError("The narrow status line should wrap onto two rows")
    for top in (376, 390):
        row = narrow.crop((349, top, 695, top + 14))
        red, green, blue = row.split()
        if sum(green.histogram()[:215]) < 1800 or sum(ImageChops.subtract(red, green).histogram()[45:]) < 65:
            raise AssertionError("Wrapped warning text or its selection was clipped")
    visible, copied, restored, hidden = (
        frame("-token-" + state) for state in ("visible", "copied", "restored", "hidden")
    )
    # Hover follows the pointer, so compare only the label, then the feedback button.
    value = (500, 532, 588, 553)
    if changed(visible, hidden, value) < 110 or changed(normal, hidden, value) > 10:
        raise AssertionError("Token visibility did not round-trip")
    if changed(visible, restored, value) > 10 or changed(copied, restored, (640, 532, 710, 553)) < 90:
        raise AssertionError("Copy feedback should expire without hiding the token")

    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_server_token_refresh"](frame)
    scenarios["windows_schedule_history_button"](lambda suffix: frame("-" + suffix), standalone=True)

    port = (625, 348, 677, 368)
    def ink(image, box):
        return image.crop(box).convert("L").getextrema()[0]
    if ink(locked, port) < ink(normal, port) + 25:
        raise AssertionError("Startup-pinned port did not dim")
    # Same saved port in both text fields, with a different runtime listener.
    # Compare glyph shapes after removing the disabled field's dimming.
    def port_mask(shot):
        crop = shot.crop(port).convert("L")
        low, high = crop.getextrema()
        return crop.point(lambda p: 255 if p < (low + high) * .5 else 0)
    if ImageChops.difference(port_mask(normal), port_mask(locked)).histogram()[255] > 25:
        raise AssertionError("Startup override replaced the saved port in the text field")
    if changed(normal, locked, (545, 375, 710, 404)) < 30:
        raise AssertionError("Listener did not reflect the startup override")
    name = (490, 476, 709, 498)
    if abs(ink(normal, name) - ink(locked, name)) > 8:
        raise AssertionError("The bind flag must leave the node name editable")
    for shot, on in ((normal, False), (locked, True)):
        left, right = (min(shot.getpixel((x, 438))) for x in (681, 702))
        if abs(left - right) < 25 or (right > left) != on:
            raise AssertionError("LAN switch disagrees with the actual listener")
    # Revealing the footer also scrolls the Apply button up with its row.
    if ink(invalid, (654, 296, 710, 369)) > 190:
        raise AssertionError("Port draft is missing its Apply control")


def settings_groups(directory):
    """Compare flat interiors only, away from edges, labels and separators."""
    for path in sorted(BASELINES.glob("*settings*.png")):
        with Image.open(path) as ref, Image.open(directory / path.name) as shot:
            mac = srgb_reference(ref).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
            win = srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
        fill = (16, 20, 25) if path.stem.endswith("-dark") else (233, 231, 238)
        points = [(x, y) for x in range(250, 715, 10) for y in range(94, 550, 10)
                  if mac.crop((x-3, y-3, x+4, y+4)).getcolors(1) == [(49, fill)]]
        if path.stem == "settings-integrations":
            # Use the same row offsets as the text, switch and icon comparisons.
            shifted = (hosted_integration_box((x, y, x, y)) for x, y in points)
            points = [(x, y) for x, y, _, _ in shifted if y < win.height]
        if len(points) < 50:
            raise AssertionError(f"Missing reference group surface in {path.name}")
        matches = sum(max(abs(a-b) for a, b in zip(win.getpixel(p), fill)) <= 1 for p in points)
        if matches < 0.95 * len(points):
            raise AssertionError(f"{path.name}: {matches}/{len(points)} group pixels match {fill}")


def settings_navigation(directory):
    """Check both history segments, pointer feedback, sidebar selection and title alignment."""
    settings_forms(directory)
    settings_groups(directory)
    def frame(path):
        with Image.open(path) as shot:
            return srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS).getchannel("G")

    # A plain sidebar button dims its content only while the captured
    # pointer is inside the original row. Selection stays on Interface.
    for phase in ("down", "out", "return"):
        state = frame(directory / f"settings-nav-category-{phase}.png")
        inside = phase != "out"
        for box in ((52, 140, 150, 164), (26, 140, 46, 164)):
            ink = state.crop(box).getextrema()[0]
            if ink > 180 or (ink > 96) != inside:
                raise AssertionError(f"Sidebar category press feedback at {phase} in {box}: {ink}")
        fills = tuple(state.getpixel((183, y)) < 240 for y in (120, 152, 197))
        # SwiftUI plain sidebar buttons dim their contents on press.
        # Passing over a different category must not paint a second selection.
        if fills != (True, False, False):
            raise AssertionError(f"Unexpected sidebar selection at {phase}: {fills}")

    # Switching languages must repaint both the category list and the results,
    # even when the input and history remain unchanged.
    localized = frame(directory / "settings-nav-localized.png")
    empty = frame(directory / "settings-nav-localized-empty.png")
    for box in ((27, 156, 80, 175), (245, 154, 480, 213)):
        if localized.crop(box).getextrema()[0] > 160 or empty.crop(box).getextrema()[0] < 200:
            raise AssertionError(f"Stale localized settings search in {box}")

    before = frame(directory / "settings-nav-ime.png")
    after = frame(directory / "settings-nav-ime-ended.png")
    if not ImageChops.difference(before, after).crop((51, 66, 112, 88)).getbbox():
        raise AssertionError("Native IME end did not repaint the settings search")
    blank = frame(directory / "settings-nav-whitespace.png")
    if blank.crop((177, 70, 196, 86)).getextrema()[0] < 210:
        raise AssertionError("A blank settings query should have no clear button")
    if blank.crop((52, 71, 60, 85)).getextrema()[0] > 180:
        raise AssertionError("Missing insertion caret after typing a space")
    for name in ("selection", "all", "result", "reactivated"):
        selected_field = frame(directory / f"settings-nav-{name}.png")
        # The top of the selection is above the glyphs and spans all four letters.
        if selected_field.crop((53, 70, 73, 72)).getextrema()[1] > 215:
            raise AssertionError(f"Search selection lost in {name}")
        if selected_field.crop((177, 70, 196, 86)).getextrema()[0] > 155:
            raise AssertionError(f"Missing clear button in {name}")

    for name, selected, back, forward in (
        ("disabled", 120, False, False), ("hover", 120, False, False), ("whitespace", 120, True, False),
        ("back", 197, True, False), ("pressed", 197, True, False),
        ("cancel", 197, True, False), ("middle", 152, True, True),
        ("forward", 120, False, True), ("end", 197, True, False),
        ("disabled-tip", 120, False, False), ("forward-pressed", 120, False, True),
        ("forward-out", 120, False, True), ("forward-return", 120, False, True),
        ("branch", 120, True, False), ("selection", 120, True, False), ("reactivated", 120, True, True),
        ("all", 120, True, True), ("result", 165, True, False),
        ("hosts", 325, True, False), ("return", 152, True, True), ("reopened", 152, True, True),
    ):
        image = frame(directory / f"settings-nav-{name}.png")
        for x, enabled in ((241, back), (278, forward)):
            ink = image.crop((x-7, 17, x+7, 35)).getextrema()[0]
            if ink > 205 or (ink < 128) != enabled:
                raise AssertionError(f"Wrong history arrow in {name} at {x}")
        # A down/up pair can arrive in one frame. Neither fast clicks nor releasing
        # outside the capsule should leave an enabled segment in its pressed state.
        left, right = image.getpixel((232, 26)), image.getpixel((269, 26))
        expected = {"back": (240, 251), "forward": (251, 240), "pressed": (224, 251),
                    "forward-pressed": (251, 224), "forward-return": (251, 224)}
        if any(abs(a-b) > 5 for a, b in zip((left, right), expected.get(name, (251, 251)))):
            raise AssertionError(f"History button stuck or missing feedback in {name}: {left}, {right}")
        if image.getpixel((183, selected)) >= 240:
            raise AssertionError(f"Missing selected page in {name}")
        if name in ("disabled", "hover") and image.getpixel((183, 152)) < 240:
            raise AssertionError(f"Unselected Themes row gained a selection fill in {name}")
    tooltip = frame(directory / "settings-nav-tooltip.png")
    pressed = frame(directory / "settings-nav-pressed.png")
    # The label extends beyond the page title. A press dismisses it immediately.
    box = (369, 30, 431, 49)
    if tooltip.crop(box).getextrema()[0] > 155 or pressed.crop(box).getextrema()[0] < 185:
        raise AssertionError("Navigation tooltip did not appear on hover or dismiss on press")
    disabled = frame(directory / "settings-nav-disabled-tip.png")
    if disabled.crop((405, 30, 445, 49)).getextrema()[0] > 155:
        raise AssertionError("Disabled history segment lost its explanation")
    for name, (centers, _) in SETTINGS_PAIRS.items():
        with Image.open(BASELINES / f"{name}.png") as reference, Image.open(directory / f"{name}.png") as actual:
            images = [srgb_reference(im).resize(SETTINGS_SIZE, Image.Resampling.BOX) for im in (reference, actual)]
        for x, y in centers:
            crops = [im.crop((x-9, y-9, x+9, y+9)) for im in images]
            diff = ImageChops.difference(*crops)
            mean = sum((i % 256) * n for i, n in enumerate(diff.histogram())) / (18 * 18 * 3)
            if mean > (4 if y == 26 else 9):
                raise AssertionError(f"Settings control {name} at {x},{y} differs by {mean:.2f}")
    # Compare the title and category baselines to the actual Mac shapes at logical size.
    def bounds(g, rect):
        glyphs = g.crop(rect)
        tone = glyphs.getpixel((0, 0))
        mask = ImageChops.difference(glyphs, Image.new("L", glyphs.size, tone))
        box = mask.point(lambda k: 255 if k > 35 else 0).getbbox()
        if not box:
            raise AssertionError(f"No settings text in {rect}")
        return box

    for name in ("settings-terminal", "settings-interface", "settings-integrations",
                 "settings-developer", "settings-remoteHosts", "settings-notifications",
                 "settings-schedules", "settings-shortcuts", "settings-themes",
                 "language-chinese-settings", "settings-interface-dark"):
        mac, win = (frame(folder / f"{name}.png") for folder in (BASELINES, directory))
        for rect in [(301, 13, 502, 39)] + [(53, y-12, 194, y+12) for y in
                                            (120, 152, 197, 229, 261, 293, 325, 357, 402)]:
            a, b = bounds(mac, rect), bounds(win, rect)
            # Allow different glyph overhangs, but catch row shifts or truncation.
            if abs(a[1]-b[1]) > 2 or abs(a[3]-b[3]) > 3 or abs(a[0]-b[0]) > 3 or abs(a[2]-b[2]) > 7:
                raise AssertionError(f"{name} text at {rect} differs from macOS: {a} vs {b}")


def settings_layout(directory):
    def frame(name):
        with Image.open(directory / f"settings-{name}.png") as shot:
            width, height = shot.size
            if abs(width * SETTINGS_SIZE[1] / SETTINGS_SIZE[0] - height) > 1:
                raise AssertionError(f"Unexpected settings aspect ratio in {name}: {shot.size}")
            return shot.convert("RGB").resize(SETTINGS_SIZE)

    for suffix, width in (("release", 247), ("min", 200), ("max", 300), ("themes", 300), ("back", 300),
                          ("forward", 300), ("restored", 215), ("hosts", 300), ("integrations", 300)):
        shot = frame("split-" + suffix)
        # The light sidebar has a bright 1pt trailing edge. The search field and
        # navigation controls on its two sides should move with the divider.
        r = shot.getchannel("R")
        if max(r.getpixel((x, 248)) for x in range(width-2, width+1)) < 249:
            raise AssertionError(f"Missing settings divider at {width} in {suffix}")
        if r.getpixel((width-22, 78)) > 236 or r.getpixel((width-4, 78)) < 241:
            raise AssertionError(f"Settings search width inconsistent in {suffix}")
        if r.getpixel((width+15, 26)) < 245:
            raise AssertionError(f"Navigation capsule not beside divider in {suffix}")
        if suffix in ("max", "back", "min", "release"):
            b = shot.getchannel("B")
            blue = [x for x in range(width + 25, 725) if b.getpixel((x, 145))-r.getpixel((x,145))>55]
            if not blue or max(blue) < 675 or max(blue) > 712:
                raise AssertionError(f"Appearance cards clipped in {suffix}")
        if suffix in ("themes", "forward", "restored"):
            if r.crop((650, 558, 710, 572)).getextrema()[0] > 180:
                raise AssertionError(f"Import button clipped in {suffix}")
        if suffix == "hosts" and (r.getpixel((540,403))<250 or r.getpixel((706,403))<250):
            raise AssertionError("Relay field did not shrink to the narrow detail pane")
        if suffix == "integrations" and r.crop(hosted_integration_box((333,428,460,462))).getextrema()[0] > 155:
            raise AssertionError("QR action clipped in narrow Integrations")

    with Image.open(BASELINES / "settings-developer.png") as baseline:
        reference = srgb_reference(baseline).resize(SETTINGS_SIZE)
    initial = frame("developer")
    for pt in ((238, 106), (683, 112), (704, 112), (248, 247), (238, 405)):
        if max(abs(a-b) for a,b in zip(reference.getpixel(pt),initial.getpixel(pt)))>6:
            raise AssertionError(f"Developer Mode default differs at {pt}")
    for suffix in ("enabled", "details", "folded", "cached", "zh", "dark", "off"):
        shot = frame("developer-" + suffix)
        scrolled = suffix in ("cached", "zh", "dark")
        for y in ((73, 525) if scrolled else (113,)):
            r, g, b = shot.getpixel((681, y))
            if (b-g > 65) != (suffix != "off"):
                raise AssertionError(f"Developer switch state {suffix} at {y}")
        if suffix in ("details", "folded"):
            has_details = shot.crop((327, 383, 480, 430)).getchannel("R").getextrema()[0] < 145
            if has_details != (suffix == "details"):
                raise AssertionError(f"Developer installation disclosure {suffix}")
        if suffix == "off" and shot.crop((280, 164, 696, 520)).getchannel("G").getextrema()[1] > 60:
            raise AssertionError("Disabling Developer Mode left advanced cards visible")


def about_window(directory):
    def frame(name, extent=(300, 282)):
        with Image.open(directory / (name + ".png")) as shot:
            if abs(shot.width * extent[1] / extent[0] - shot.height) > 1:
                raise AssertionError(f"{name} wrong window proportions {shot.size}")
            return shot.convert("RGB").resize(extent)

    regular = frame("about")
    for name in ABOUT:
        shot = frame(name)
        dark = name == "about-dark-zh"
        if (shot.getpixel((12, 112))[0] < 100) != dark:
            raise AssertionError(f"Unexpected About appearance in {name}")
        close = (212, 54, 57) if name == "about-pressed" else LIGHT_FILLS[0]
        if max(abs(a-b) for a,b in zip(shot.getpixel((24, 20)), close)) > 7:
            raise AssertionError(f"Wrong close button fill in {name}")
        glyph = name in ("about-hover", "about-pressed", "about-refocused")
        if (shot.crop((17, 17, 23, 23)).getchannel("G").getextrema()[0] < 30) != glyph:
            raise AssertionError(f"Incorrect close glyph in {name}")
        for x in (43, 66):
            expected = (48, 52, 58) if dark else LIGHT_MUTED
            if max(abs(a-b) for a,b in zip(shot.getpixel((x, 20)), expected)) > 6:
                raise AssertionError(f"{name} enabled a disabled window control at {x}")
        icon = shot.crop((118, 46, 182, 110))
        if sum(1 for r,g,b in icon.getdata() if r-g>45 and g-b>50) < 40:
            raise AssertionError(f"Missing About icon artwork in {name}")
        for area in [(123,128,177,153), (83,157,216,173), (95,187,206,207), (92,222,207,238)]:
            low, high = shot.crop(area).convert("L").getextrema()
            if high - low < 48:
                raise AssertionError(f"{name} missing text in {area}")
        if name == "about-selection":
            diff = ImageChops.difference(regular, shot).crop((84,156,208,173)).convert("L")
            if sum(diff.histogram()[15:]) < 400:
                raise AssertionError("Version drag selection missing")
        if name == "about-copied":
            diff = ImageChops.difference(regular, shot).crop((85,185,220,210)).convert("L")
            if sum(diff.histogram()[30:]) < 240:
                raise AssertionError("About version copy feedback missing")
        if name == "about-update":
            if sum(1 for r,g,b in shot.crop((18,222,282,238)).getdata() if r-b>70 and r-g>35) < 80:
                raise AssertionError("The missing update feed was not surfaced in About")
    for name, box in [("update-bottom", (862,726,1274,799)), ("update-top-zh", (451,53,834,126))]:
        pill = frame(name, (1280,800)).crop(box)
        warnings = [(x,y) for y in range(pill.height) for x in range(pill.width)
                    if (lambda r,g,b: r>220 and 95<g<185 and b<70)(*pill.getpixel((x,y)))]
        if len(warnings)<45 or max(x for x,_ in warnings) > 90:
            raise AssertionError(f"{name} is missing its anchored update warning")


def diagnostic_pixels(image):
    if hasattr(image, "get_flattened_data"):
        return image.get_flattened_data()
    return image.getdata()


def diagnostics_states(directory):
    if not (directory / "passed.txt").is_file():
        raise RuntimeError("Diagnostics did not finish")
    diagnostics(directory)
    def panel(name):
        with Image.open(directory / f"diagnostics-{name}.png") as image:
            return image.convert("RGB").resize((960, 600))
    for name in ("unavailable", "starting", "restarting"):
        pixels = diagnostic_pixels(panel(name).crop((177, 69, 198, 104)))
        count = sum(r > 190 and (g < 110 if name == "unavailable" else g > 115 and b < 100)
                    for r, g, b in pixels)
        if count < 16:
            raise AssertionError("Missing state icon for " + name)
    for name in ("pairing", "pairing-cn"):
        shot = panel(name)
        if (shot.getpixel((280, 70))[0] < 80) != name.endswith("-cn"):
            raise AssertionError("Pairing details did not follow the theme")
        for line, region in (("pairing explanation", (400, 410, 928, 445)),
                             ("Feishu status", (720, 464, 928, 488))):
            low, high = shot.crop(region).convert("L").getextrema()
            if high - low < 60:
                raise AssertionError(f"Missing {line} on {name}")
    if not ImageChops.difference(panel("pairing-cn"), panel("clear-cn")).crop((320, 238, 628, 358)).getbbox():
        raise AssertionError("Missing log confirmation")
    print("Diagnostics passed in 15 states with an isolated server")


def diagnostics(directory):
    """Check actual utility captures separately from the main and settings windows."""
    for name in DIAGNOSTICS:
        with Image.open(directory / (name + ".png")) as image:
            if abs(image.width * 600 / 960 - image.height) > 1:
                raise AssertionError(f"{name} expected a 960 by 600 point utility, got {image.size}")
            shot = image.convert("RGB").resize((960, 600))
        modal = name in ("diagnostics-update-confirm", "diagnostics-restart", "diagnostics-stop")
        dark = name.endswith(("-zh", "-dark"))
        if modal:
            # Sample the padding. Text can cover the centre of a populated sheet.
            if shot.getpixel((316, 249))[0] < 228 or shot.getpixel((280, 70))[0] > 195:
                raise AssertionError(f"Missing confirmation sheet or dimming in {name}")
            # Six agent names and the overflow row precede the action buttons.
            # Check separated text bands so a generic two-line warning cannot pass.
            body = shot.crop((325, 211, 604, 394)).convert("L")
            ink = [body.crop((0, y, body.width, y+1)).getextrema()[0] < 158
                   for y in range(body.height)]
            bands = sum(bit and (i == 0 or not ink[i-1]) for i, bit in enumerate(ink))
            if bands < 7:
                raise AssertionError(f"Missing busy terminal rows in {name}: {bands} text bands")
            continue
        if dark != (shot.getpixel((280, 70))[0] < 80):
            raise AssertionError(f"Wrong scheme in {name}")
        row = 142 if "gpu" in name else 109 if "binary" in name else 76
        wide = "gpu" in name or name.endswith("-zh")
        x = 203 if wide else 132
        # Windows leaves utility windows inactive if another application has focus.
        # The lights and list selection should become muted together.
        active = shot.getpixel((26, 26))[1] < 150 and shot.getpixel((26, 26))[0] > 185
        if active:
            for i, expected in enumerate(LIGHT_FILLS):
                actual = shot.getpixel((26+i*23, 26))
                if max(abs(a-b) for a,b in zip(expected, actual)) > 9:
                    raise AssertionError(f"Wrong traffic light {i} on {name}: {actual}")
        for y in (76, 109, 142):
            r,g,b = shot.getpixel((x, y))
            if (b - g > 60) != (active and y == row):
                raise AssertionError(f"Unexpected sidebar selection at {(x, y)} on {name}")
        if "gpu" in name:
            for color in (0,1):
                pixels = diagnostic_pixels(shot.crop((247, 480, 364, 501)))
                if sum((b > r + 65 if color == 0 else g > r + 65) for r,g,b in pixels) < 18:
                    raise AssertionError(f"Missing GPU chart series {color} on {name}")
        elif "binary" in name:
            lo,hi = shot.crop((520, 243, 896, 266)).convert("L").getextrema()
            if hi-lo < 70:
                raise AssertionError(f"Missing executable digest on {name}")
        elif name in ("diagnostics-running", "diagnostics-update"):
            blue = sum(b > r + 60 for r,g,b in diagnostic_pixels(shot.crop((512, 61, 756, 123))))
            if (blue > 400) != (name == "diagnostics-update"):
                raise AssertionError(f"Unexpected primary Update Server button in {name}")
            r,g,b = shot.getpixel((182, 90))
            if g-r < 65:
                raise AssertionError("Running server needs a green status indicator")
        elif name == "diagnostics-logs" and shot.crop((188, 316, 828, 429)).convert("L").getextrema()[0] > 140:
            raise AssertionError("Missing log output")


def session_targets(directory):
    """Exercise the local pipe and a separate loopback remote host."""
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Session host checks passed":
        raise RuntimeError("Session host checks did not finish")
    runpy.run_path(str(SCENARIOS))["windows_session_targets"](directory)


def session_switcher(directory):
    """Check popup position, sidebar alignment, keyboard and pointer selection, and fixed footer."""
    def frame(name):
        with Image.open(directory / f"session-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    def bounds(shot, sidebar):
        area = (475, 130, 805, 205) if sidebar else (8, 90, 288, 440)
        x0, y0, x1, y1 = area
        pixels = shot.load()
        bands = []
        for y in range(y0, y1):
            ink = []
            for x in range(x0, x1):
                r, g, b = pixels[x, y]
                if b > 120 and b - r > 48 and b - g > 50:
                    ink.append(x)
            if len(ink) > (220 if sidebar else 125):
                bands.append((ink[0], y, ink[-1]))
        if not bands:
            return None
        left, ys, right = zip(*bands)
        return min(left), min(ys), max(right), max(ys)

    with Image.open(BASELINES / "session-switcher.png") as mac:
        reference = srgb_reference(mac).resize((1280, 800))
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_session_title"](directory)
    popup = frame("switcher")
    rect = bounds(reference, False)
    if bounds(frame("title-popup"), False) != rect:
        raise AssertionError("Change Session opened at a different anchor from Ctrl+K")
    def directory_frame(state):
        with Image.open(directory / f"directory-{state}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))
    for state in ("windows", "exact"):
        shot = directory_frame(state)
        if bounds(shot, False) != rect:
            raise AssertionError(f"Cross-window selection misplaced in {state}")
    for state in ("session", "tab"):
        shot = directory_frame(state)
        actual = selected_row(shot)
        if any(abs(a-b) > 2 for a,b in zip(actual, (481,152,798,182))):
            raise AssertionError(f"Missing cross-window {state} result at {actual}")
        for box in ((491,154,555,165), (491,169,546,182), (727,156,793,177)):
            low, high = shot.crop(box).convert("L").getextrema()
            if high-low < 42:
                raise AssertionError(f"Cross-window {state} missing text in {box}")
    corner, capsule = frame("corner"), frame("capsule")
    if bounds(corner, False) or bounds(capsule, False):
        raise AssertionError("Moving over the session title opened the popup without a click")
    if corner.getpixel((129, 12))[1] - capsule.getpixel((129, 12))[1] < 6:
        raise AssertionError("Only the inside of the title capsule should apply the hover tint")
    wide = frame("title-wide")
    selected = bounds(wide, False)
    if not selected or selected[0] < rect[0] + 12 or selected[1] != rect[1] + 28:
        raise AssertionError(f"Renaming the session should shift the arrow and preserve row two: {selected}")
    tip = (selected[0] + selected[2] + 1) // 2
    if wide.getpixel((tip, 48))[1] - wide.getpixel((tip - 22, 48))[1] < 4:
        raise AssertionError("The session arrow was left at the previous title position")
    if not rect or bounds(popup, False) != rect:
        raise AssertionError(f"Session picker extent {bounds(popup, False)} differs from {rect}")
    for p in ((151, 109), (180, 109)):
        if max(abs(a-b) for a, b in zip(popup.getpixel(p), reference.getpixel(p))) > 2:
            raise AssertionError(f"Session accent differs from the tagged macOS capture at {p}")
    for p in ((136, 49), (188, 70), (222, 137), (136, 168), (136, 175)):
        if max(abs(a-b) for a, b in zip(popup.getpixel(p), reference.getpixel(p))) > 7:
            raise AssertionError(f"Session picker material or accent differs at {p}")
    if popup.getpixel((136, 48))[1] - popup.getpixel((115, 48))[1] < 4:
        raise AssertionError("Missing arrow above the session popover")
    def arrow_tip(im):
        green = im.getchannel("G")
        return next((y for y in range(38, 52)
                     if green.getpixel((136, y)) - green.getpixel((115, y)) >= 5), None)

    actual_tip, expected_tip = arrow_tip(popup), arrow_tip(reference)
    if actual_tip is None or expected_tip is None or abs(actual_tip - expected_tip) > 1:
        raise AssertionError("Session arrow height differs from the macOS capture")
    for box in ((51, 62, 76, 86), (76, 62, 220, 86), (46, 134, 75, 165), (75, 134, 165, 165)):
        def ink_bounds(im):
            return im.crop(box).getchannel("G").point(lambda v: 255 if v < 178 else 0).getbbox()
        actual, expected = ink_bounds(popup), ink_bounds(reference)
        if not actual or not expected or abs(actual[0] - expected[0]) > 1 or abs(actual[1] - expected[1]) > 2:
            raise AssertionError(f"Misaligned search field or New Session at {box}: {actual} vs {expected}")

    for (x, y), title in zip(*SWITCHER_PAIRS["session-switcher"]):
        box = (x-8, y-8, x+8, y+8)
        diff = ImageChops.difference(popup.crop(box), reference.convert("RGB").crop(box))
        mean = sum((i % 256) * n for i, n in enumerate(diff.histogram())) / (diff.width * diff.height * 3)
        if mean > 12:
            raise AssertionError(f"Session icon {title} at {x},{y} differs by {mean:.2f}")
    positions = {
        "compact": (39, 94), "create": (45, 125), "current": (25, 125),
        "hover": (25, 97), "host": (45, 97), "host-filter": (45, 97),
        "list-top": (45, 97), "list-bottom": (45, 401),
        "list-reopened": (45, 97), "create-out": (45, 125),
        "new-moved": (25, 97), "new-return": (25, 97), "list-filtered": (45, 97),
        "new-held": (25, 97), "host-held": (45, 97),
        "list-follow": (45, 401), "reordered": (481, 136), "equivalent": (481, 136),
        "sidebar-left": (481, 164), "sidebar-up": (481, 136),
        "sidebar-right-zh": (481, 136), "ime": (481, 136), "create-zh": (481, 136)
    }
    for name, (x, y) in positions.items():
        sidebar = x == 481
        selected = bounds(frame(name), sidebar)
        wanted = (x, y, x + (317 if sidebar else 181), y + 27)
        if not selected or any(abs(a-b) > 1 for a,b in zip(selected, wanted)):
            raise AssertionError(f"session-{name} row {selected}, expected {wanted}")
    for regular, held, point in (("create", "create-held", (61, 139)),
                                 ("sidebar-left", "sidebar-held", (762, 174))):
        if frame(held).getpixel(point)[1] - frame(regular).getpixel(point)[1] < 35:
            raise AssertionError(f"Missing session press feedback in {held}")
    for regular, held, box in (("hover", "new-held", (55, 166, 155, 183)),
                                ("host", "host-held", (75, 194, 151, 218))):
        low = frame(regular).getchannel("G").crop(box).getextrema()[0]
        if frame(held).getchannel("G").crop(box).getextrema()[0] - low < 45:
            raise AssertionError(f"Missing footer press in session-{held}")
    # The footer follows the inserted row. Once it returns under the mouse,
    # both the icon and the label must be back to normal even before mouse-up.
    for box in ((32, 166, 54, 183), (55, 166, 155, 183)):
        idle = frame("hover").getchannel("G").crop(box)
        for state, dy in (("new-moved", 28), ("new-return", 0)):
            l, t, r, b = box
            now = frame(state).getchannel("G").crop((l, t + dy, r, b + dy))
            if ImageChops.difference(idle, now).getextrema()[1] > 5:
                raise AssertionError(f"Stale session footer press or layout change in {state}")
    bottom = frame("list-bottom").getpixel((60, 410))[1]
    fading = frame("list-fading").getpixel((60, 410))[1]
    reopened = frame("list-reopened").getpixel((60, 410))[1]
    if not bottom + 20 < fading < reopened - 45:
        raise AssertionError("The closing session list lost its scroll offset or carried it into reopening")

    for name in ("reordered", "equivalent"):
        shot = frame(name).convert("L")
        # Café, then the Studio badge, then a flexible gap before the checkmark.
        for box in ((492, 141, 520, 158), (528, 141, 568, 158), (773, 141, 792, 158)):
            lo, hi = shot.crop(box).getextrema()
            if hi - lo < 40:
                raise AssertionError(f"Missing session name, adjacent host or checkmark in {name}")
        lo, hi = shot.crop((585, 141, 765, 158)).getextrema()
        if hi - lo > 12:
            raise AssertionError(f"Host badge pushed to the far edge in {name}")
    if bounds(frame("invalid"), True):
        raise AssertionError("Invalid name offered as a new session")

    for name, box in (
        ("switcher", (54, 102, 69, 121)), ("switcher", (178, 103, 218, 120)),
        ("switcher", (51, 138, 72, 158)), ("switcher", (163, 140, 219, 156)),
        ("compact", (179, 136, 211, 153)), ("host", (127, 131, 175, 147)),
        ("host-filter", (205, 129, 221, 146)), ("sidebar-up", (774, 170, 792, 186)),
        ("sidebar-left", (688, 235, 790, 250)), ("sidebar-right-zh", (774, 143, 792, 157)),
        ("create-zh", (490, 140, 565, 159)), ("invalid", (490, 150, 554, 164)),
        ("list-top", (77, 444, 160, 459)), ("list-bottom", (77, 444, 160, 459)),
    ):
        lo, hi = frame(name).crop(box).convert("L").getextrema()
        if hi - lo < 43:
            raise AssertionError(f"session-{name} missing label, checkmark or shortcut at {box}")
    marked = frame("ime")
    if max(sum(marked.getpixel((x, y))[1] > 130 for x in range(515, 541))
           for y in range(119, 122)) < 21:
        raise AssertionError("Missing IME underline in session search")


def agent_handoff(directory):
    def shot(name):
        with Image.open(directory / (name + ".png")) as im:
            return im.convert("RGB").resize((1280, 800))

    with Image.open(BASELINES / "palette-agent-relay.png") as ref:
        expected = selected_row(ref)
    for name in ("palette-agent-relay", "handoff-filter", "handoff-selection", "handoff-ime"):
        actual = selected_row(shot(name))
        if max(abs(a-b) for a, b in zip(actual, expected)) > 3:
            raise AssertionError(f"Handoff row {name} at {actual}, expected {expected}")
    first = shot("handoff-selection")
    marked = shot("handoff-ime")
    box = (588, 101, 790, 126)
    pixels = ImageChops.difference(first.crop(box), marked.crop(box)).convert("L")
    if sum(pixels.histogram()[20:]) < 140:
        raise AssertionError("Handoff composition did not replace the visible selection")
    last = shot("handoff-export")
    l, top, r, bottom = selected_row(last, 565)
    if top < 470 or bottom > 559 or bottom - top < 27:
        raise AssertionError(f"Handoff Export row is clipped at {top}..{bottom}")
    closing = shot("handoff-closing")
    def contrast(im):
        region = im.crop((500, top-10, 780, bottom+1))
        return ImageChops.subtract(region.getchannel("B"), region.getchannel("G")).getextrema()[1]
    if not 0.35 < contrast(closing) / contrast(last) < 0.95:
        raise AssertionError("Handoff fade lost the scrolled Export row")


def palette_style(directory):
    """Compare the centered material stroke and text with the AppKit captures."""
    def pair(name):
        with Image.open(BASELINES / f"{name}.png") as mac, Image.open(directory / f"{name}.png") as win:
            return (srgb_reference(mac).resize((1280, 800), Image.Resampling.BOX),
                    win.convert("RGB").resize((1280, 800)))

    def ink(frame, bounds):
        left, top, right, bottom = bounds
        reference = frame.getpixel((left, top))[1]
        points = [(x, y) for x in range(left, right) for y in range(top, bottom)
                  if abs(frame.getpixel((x, y))[1] - reference) > 44]
        if not points:
            raise AssertionError(f"Empty palette text in {bounds}")
        xs, ys = zip(*points)
        return min(xs), min(ys), max(xs), max(ys)

    for name in ("palette-root", "palette-agent-relay", "palette-shortcut-page", "palette-status-page",
                 "palette-theme-page", "theme-page-dark", "palette-search-change-t", "palette-no-results"):
        mac, win = pair(name)
        # Sample both halves. A stroke drawn entirely inside leaves a bright line
        # in dark mode and a discontinuity where the outer half meets the shadow.
        for x, y in [(474, 149), (475, 149), (804, 149), (805, 149), (550, 91), (550, 92)]:
            expected = mac.getpixel((x, y))
            actual = win.getpixel((x, y))
            if name == "palette-agent-relay" and y == 91:
                # The translucent outer edge crosses a live shell prompt.
                # Sample its prevailing colour across the flat segment so
                # a glyph from the temporary path cannot decide the result.
                from collections import Counter
                def edge(frame):
                    return Counter(frame.getpixel((i, y)) for i in range(510, 770)).most_common(1)[0][0]
                expected, actual = edge(mac), edge(win)
            if max(abs(a-b) for a, b in zip(actual, expected)) > 5:
                raise AssertionError(f"{name} rim {x},{y} expected {expected}, got {actual}")
        if name == "palette-search-change-t":
            for bounds in [(490, 132, 590, 150), (490, 154, 670, 177)]:
                left, right = ink(mac, bounds), ink(win, bounds)
                if abs(left[1]-right[1]) > 2 or abs(left[3]-right[3]) > 2 or abs(left[2]-right[2]) > 5:
                    raise AssertionError(f"Group or selected title shifted: {left} vs {right}")
        if name == "palette-root":
            errors = []
            for i in range(14):
                y = 139 + i * 30
                bounds = (489, y, 670, y + 22)
                left, right = ink(mac, bounds), ink(win, bounds)
                errors.append(abs(left[2] - right[2]))
                if max(abs(left[k] - right[k]) for k in (0, 1, 3)) > 2:
                    raise AssertionError(f"Row {i} text bounds {left} vs {right}")
            if sum(errors) / len(errors) > 3 or max(errors) > 7:
                raise AssertionError(f"Command title advance errors {errors}")

        if name in PALETTE_PAIRS:
            for x, y in PALETTE_PAIRS[name][0]:
                # Mask the neighbouring shortcut or label outside the glyph.
                dx, dy = (8, 8) if x == 499 else (5, 7)
                rect = (x-dx, y-dy, x+dx, y+dy)
                diff = ImageChops.difference(mac.crop(rect), win.crop(rect))
                mean = sum((i % 256) * n for i, n in enumerate(diff.histogram())) / (diff.width * diff.height * 3)
                if mean > 11:
                    raise AssertionError(f"{name} palette symbol at {x},{y} differs by {mean:.2f}")
        if name == "palette-no-results":
            for x in (128, 1055):
                if max(abs(a-b) for a, b in zip(mac.getpixel((x, 360)), win.getpixel((x, 360)))) > 3:
                    raise AssertionError(f"Missing split under empty palette at x={x}")

    # Compare the original Display P3 accent in the screenshot's output
    # colour space. The limited-gamut fallback blue is visibly less saturated.
    for name, y in [("palette-root", 150), ("theme-page-dark", 150),
                    ("palette-agent-relay", 167), ("palette-shortcut-page", 167),
                    ("palette-go-to-directory", 167)]:
        mac, win = pair(name)
        for x in (640, 726):
            expected, actual = mac.getpixel((x, y)), win.getpixel((x, y))
            if max(abs(a-b) for a, b in zip(expected, actual)) > 2:
                raise AssertionError(f"{name} accent {actual}, expected {expected}")

    # Compare the text itself. Equal row rectangles can still hide
    # different ascents between the Latin font and the CJK fallback.
    for name, regions in [
        ("language-chinese-palette", [(490, 130, 541, 154), (494, 158, 579, 181)]),
        ("palette-no-results", [(584, 139, 695, 189)]),
        ("palette-search-change-t", [(491, 130, 560, 151)]),
    ]:
        mac, win = pair(name)
        for bounds in regions:
            def baseline(im):
                crop = im.crop(bounds).convert("L")
                bg = crop.getpixel((crop.width-1, 0))
                weights = [sum(max(0, abs(crop.getpixel((x,y)) - bg) - 30)
                               for x in range(crop.width)) for y in range(crop.height)]
                if not sum(weights):
                    raise AssertionError(f"Missing {name} text in {bounds}")
                return sum((y+.5)*weight for y, weight in enumerate(weights)) / sum(weights)
            if abs(baseline(mac) - baseline(win)) > .9:
                raise AssertionError(f"{name} text center at {bounds}: {baseline(mac):.2f} vs {baseline(win):.2f}")


def palette_material(directory):
    """Terminal colours diffuse locally without tinting selection or surviving clear."""
    def frame(phase):
        with Image.open(directory / f"palette-material-{phase}.png") as im:
            return im.convert("RGB").resize((1280, 800))

    def warmth(shot, x, y):
        r, _, b = shot.getpixel((x, y))
        return r - b

    neutral = frame("clear")
    for phase, direction in (("light", 1), ("reversed", -1), ("dark", -1)):
        im = frame(phase)
        for x in (680, 768):  # Inside the 80-column peer grid and beyond its right edge.
            if not (15 < direction * warmth(im, x, 180) < 50
                    and 15 < -direction * warmth(im, x, 360) < 50):
                raise AssertionError(f"{phase} missing terminal colour at x={x}")
            for y in (180, 360):
                if abs(warmth(neutral, x, y)) > 9:
                    raise AssertionError("Terminal tint survived clear")
        if direction * warmth(im, 774, 120) < 12:
            raise AssertionError(f"{phase} search field covered the material")
        if phase != "dark" and im.getpixel((634, 150)) != neutral.getpixel((634, 150)):
            raise AssertionError("Terminal colour leaked through selection")
        # Locate the actual split on the unobstructed terminal, independent
        # of font metrics, and check that the panel softened its sharp edge.
        seam = next(y for y in range(180, 330) if direction * warmth(im, 383, y) < -100)
        ramp = [direction * warmth(im, 670, y) for y in range(seam-36, seam+37, 4)]
        if ramp[0] - ramp[-1] < 42 or max(abs(a-b) for a, b in zip(ramp, ramp[1:])) > 12:
            raise AssertionError(f"{phase} material transition {ramp}")


def palette_long_lists(directory):
    """Check jumps between disjoint viewports and compare multi-line labels."""
    def frame(name):
        with Image.open(directory / f"{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    top = frame("palette-press-idle")
    bottom = frame("palette-scroll-held")
    returned = frame("palette-scroll-return")
    panel = (482, 137, 797, 550)
    if sum(ImageChops.difference(top, returned).crop(panel).convert("L").histogram()[10:]) > 8:
        raise AssertionError("First viewport did not return after an offscreen release")
    if sum(ImageChops.difference(top, bottom).crop(panel).convert("L").histogram()[20:]) < 8000:
        raise AssertionError("Held row failed to scroll out")
    for y in (142, 250, 365, 501):
        if bottom.crop((490, y, 705, y+44)).convert("L").getextrema()[0] > 160:
            raise AssertionError(f"Blank area after jumping to the bottom near {y}")

    def center(im, rect):
        gray = im.crop(rect).getchannel("G")
        bg = gray.getpixel((gray.width - 1, 0))
        weights = [sum(max(0, abs(gray.getpixel((x,y))-bg)-36)
                       for x in range(gray.width)) for y in range(gray.height)]
        if sum(weights) < 500:
            raise AssertionError(f"Missing label {rect}")
        return sum((y+.5)*w for y, w in enumerate(weights)) / sum(weights)

    for name, boxes in [
        ("palette-shortcut-page", [(490,133,590,151), (490,153,650,178),
                                    (490,184,650,207), (490,275,612,298), (490,299,641,326)]),
        ("palette-agent-relay", [(491,152,692,169), (491,169,605,183),
                                  (491,202,605,216), (489,383,561,403)]),
    ]:
        win = frame(name)
        with Image.open(BASELINES / f"{name}.png") as reference:
            mac = srgb_reference(reference).resize(win.size, Image.Resampling.BOX)
        for rect in boxes:
            expected, observed = center(mac, rect), center(win, rect)
            if abs(expected-observed) > .85:
                raise AssertionError(f"{name} text shifted at {rect}: {expected:.2f} vs {observed:.2f}")


def palette_press(directory):
    def frame(phase):
        with Image.open(directory / f"palette-press-{phase}.png") as img:
            return img.convert("RGB").resize((1280, 800))
    idle, held, out, back, changed = map(frame, ("idle", "held", "out", "return", "replaced"))
    for x in (484, 636, 756):
        rest = idle.getpixel((x, 150))[1]
        pressed = held.getpixel((x, 150))[1]
        if rest > 125 or not rest+28 < pressed < rest+90:
            raise AssertionError(f"Missing plain button feedback at {x}: {rest} -> {pressed}")
        if abs(out.getpixel((x, 150))[1] - rest) > 3 or abs(back.getpixel((x, 150))[1] - pressed) > 3:
            raise AssertionError(f"Pressed state did not follow drag-out and reentry at {x}")
        if abs(changed.getpixel((x, 165))[1] - rest) > 3 or changed.getpixel((x, 138))[1] < 180:
            raise AssertionError("The new first row inherited a cancelled press")


def palette_results(directory):
    def frame(name):
        with Image.open(directory / f"palette-{name}.png") as source:
            return source.convert("RGB").resize((1280, 800))

    # Wrapping upward pins the end, including CommandPaletteView's 4pt
    # vertical padding. The viewport ends at y=558, as in fade-root-open.
    for name, top, bottom in (("last", 526, 553), ("grouped", 152, 179),
                              ("empty-cleared", 136, 163), ("filter-after-wrap", 152, 179),
                              ("text-ime", 152, 179), ("text-selection", 152, 179),
                              ("destinations", 152, 182), ("destination-last", 306, 336)):
        bounds = selected_row(frame(name), 560)
        expected = (481, top, 798, bottom)
        if any(abs(a - b) > 2 for a, b in zip(bounds, expected)):
            raise AssertionError(f"palette-{name} visible selection {bounds}, expected {expected}")

    selection = frame("text-selection")
    # The selection fills the query's width without tinting the trailing empty space.
    tint = selection.getpixel((530, 105))
    if tint[2] - tint[1] < 18 or selection.getpixel((596, 105))[1] - tint[1] < 16:
        raise AssertionError("Missing selection over the edited query")
    marked = frame("text-ime")
    if max(sum(marked.getpixel((x, y))[1] < 154 for x in range(519, 547))
           for y in range(119, 122)) < 23:
        raise AssertionError("Missing IME underline")

    for name in ("destinations", "destinations-zh"):
        shot = frame(name)
        dark = name.endswith("-zh")
        for box in ((490, 136, 554, 151), (490, 220, 541, 241),
                    (490, 246, 617, 259), (490, 260, 616, 274),
                    (706, 246, 791, 274), (706, 308, 791, 337)):
            lo, hi = shot.crop(box).convert("L").getextrema()
            if hi - lo < 38:
                raise AssertionError(f"palette-{name} missing section, subtitle or detail in {box}")
        if dark:
            r, g, b = shot.getpixel((685, 170))
            if b - r < 130 or b - g < 60:
                raise AssertionError("Missing dark-theme destination selection")

    grouped = frame("grouped")
    if grouped.crop((491, 453, 570, 474)).convert("L").getextrema()[0] > 170:
        raise AssertionError("Missing second search section")


def native_tip_visible(directory, name, *, dark=False):
    """Check an owned popup separately from its parent PrintWindow capture."""
    path = directory / f"{name}-popup.png"
    # A later capture on a flush edge can draw in the owner again.
    if not path.is_file() or path.stat().st_mtime_ns < (directory / f"{name}.png").stat().st_mtime_ns:
        return False
    with Image.open(path) as shot:
        scale = shot.height / 44
        width = round(shot.width / scale)
        if width < 36:
            raise AssertionError(f"{name} popup too narrow for its margins")
        panel = srgb_reference(shot).resize((width, 44), Image.Resampling.LANCZOS)
    center = panel.getchannel("G").crop((13, 12, width - 13, 32))
    histogram = center.histogram()
    ink = sum(histogram[95:] if dark else histogram[:180])
    if ink < 24 or ink > center.width * center.height * .65:
        raise AssertionError(f"{name} missing title or popup background")
    return True


def terminal_find(directory):
    """Check pane-relative layout, navigation, marked text and cell highlights."""
    def frame(name):
        with Image.open(directory / f"find-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    with Image.open(BASELINES / "find-bar.png") as mac:
        reference = srgb_reference(mac).resize((1280, 800))
    bar = frame("bar")
    for p in ((904, 107), (1263, 107), (1100, 90), (1100, 123), (1100, 91), (1100, 122)):
        if max(abs(a-b) for a, b in zip(bar.getpixel(p), reference.getpixel(p))) > 6:
            raise AssertionError(f"Find bar differs from macOS at {p}")
    for (cx, cy), title in zip(*FIND_PAIRS["find-bar"]):
        rect = (cx-7, cy-7, cx+7, cy+7)
        diff = ImageChops.difference(reference.convert("RGB").crop(rect), bar.crop(rect))
        error = sum((i % 256) * n for i, n in enumerate(diff.histogram())) / (14 * 14 * 3)
        if error > 7:
            raise AssertionError(f"Find symbol {title} differs from macOS by {error:.2f}")
    # A drag outside the bar must paint the same selection as Ctrl+F.
    rect = (914, 97, 960, 115)
    drag = frame("drag-out").crop(rect)
    if ImageChops.difference(drag, frame("selection").crop(rect)).convert("L").getextrema()[1] > 6:
        raise AssertionError("Dragging below the Find field lost part of the query selection")
    for name, x, pressed in (("next-pressed", 1226, True), ("next-out", 1226, False),
                             ("next-replaced", 1226, False),
                             ("previous", 1204, False), ("dark", 1226, False)):
        image = frame(name)
        base = image.getpixel((x, 94))[1]
        fill = image.getpixel((x, 99))[1]
        if (abs(base - fill) > 4) != pressed:
            raise AssertionError(f"Incorrect Find press feedback at {name}: {base}, {fill}")
    for name, expected in [("dark", (12, 14, 17)), ("dark-glass", (36, 36, 38))]:
        actual = frame(name).getpixel((1030, 94))
        if any(abs(a-b) > 2 for a, b in zip(actual, expected)):
            raise AssertionError(f"{name} Find surface is {actual}, expected {expected}")
    for tip, base, area in (("next-tip", "first", (1170, 123, 1278, 161)),
                            ("history-copy-tip", "history-context", (1130, 192, 1278, 224))):
        if native_tip_visible(directory, "find-" + tip):
            continue
        delta = ImageChops.difference(frame(tip).crop(area), frame(base).crop(area)).convert("L")
        if sum(delta.histogram()[35:]) < 100:
            raise AssertionError(f"Missing anchored Find hint at {tip}")
    for name, expected in (("bar", (False, False)), ("first", (False, True)),
                           ("wrap", (True, True)), ("empty", (False, False))):
        image = frame(name)
        for x, enabled in zip((1197, 1219, 1241), (*expected, True)):
            ink = image.crop((x, 100, x+14, 114)).getchannel("G").getextrema()[0]
            if ink > 215 or (ink < 156) != enabled:
                raise AssertionError(f"find-{name}: incorrect button state at {x}")
    for name in ("empty", "first", "narrow", "split"):
        ink = frame(name).crop((1110, 98, 1189, 117)).getchannel("G").getextrema()[0]
        if (ink < 177) == (name == "narrow"):
            raise AssertionError(f"find-{name}: count visibility")
    for target in ("left", "right", "terminal"):
        image = frame(f"focus-{target}")
        for side, x, width in (("left", 279, 42), ("right", 915, 22)):
            strip = image.crop((x, 98, x + width, 101))
            selected = sum(b - g > 20 and g < 225 for r, g, b in strip.getdata())
            if (selected > width * 2) != (target == side):
                raise AssertionError(f"find-focus-{target}: incorrect {side} query selection")
    marked = frame("ime")
    if max(sum(marked.getpixel((x, y))[1] < 155 for x in range(915, 939))
           for y in range(111, 117)) < 20:
        raise AssertionError("Missing marked text underline in terminal find")
    for name, row in (("first", 2), ("wrap", 0), ("previous", 1), ("dark", 2),
                      ("output", 4), ("scrollback", -1)):
        image = frame(name)
        active, other = ((128, 93, 57), (99, 86, 53)) if name == "dark" else ((231, 180, 113), (245, 228, 171))
        def matches(x, y, color):
            return max(abs(a-b) for a, b in zip(image.getpixel((x, y)), color)) < 6
        y = 98 + row * 14
        if not any(matches(20, y+i, active) for i in range(14)):
            raise AssertionError(f"find-{name}: missing active highlight")
        if not any(matches(20, y, other) for y in range(98, 140)):
            raise AssertionError(f"find-{name}: missing inactive highlights")
        if matches(13, y+4, active):
            raise AssertionError(f"find-{name}: extends into the grid margin")
    for name in ("closed", "scroll-closed"):
        image = frame(name)
        if image.crop((905, 97, 1260, 118)).convert("L").getextrema()[0] < 200:
            raise AssertionError(f"find-{name}: bar still present")
        if any(image.getpixel((20, y)) in ((231, 180, 113), (245, 228, 171)) for y in range(84, 149)):
            raise AssertionError(f"find-{name}: lingering highlight")

    def history_selection(step, x=1198):
        image = frame("history-" + step)
        return [y for y in range(130, 410)
                if image.getpixel((x, y))[2] - image.getpixel((x, y))[1] > 60]

    for name, box in (("copy-held", (1232, 168, 1250, 190)),
                      ("collapse-held", (1236, 134, 1252, 151))):
        base = frame("history-context").crop(box).getchannel("G")
        held = frame("history-" + name).crop(box).getchannel("G")
        def contrast(image):
            low, high = image.getextrema()
            return high - low
        if contrast(base) - contrast(held) < 15:
            raise AssertionError(f"Missing history button press feedback in {name}")
    copy = (1232, 168, 1250, 190)
    if ImageChops.difference(frame("history-copy-cancelled").crop(copy),
                             frame("history-context").crop(copy)).convert("L").getextrema()[1] > 5:
        raise AssertionError("History copy button stayed pressed after a wheel gesture")
    # Moving back to the beginning of history must override in-flight keyboard centering.
    top = (920, 165, 1100, 190)
    if ImageChops.difference(frame("history-interrupted").crop(top),
                             frame("history-mixed").crop(top)).convert("L").getextrema()[1] > 5:
        raise AssertionError("The history glide overrode manual scrolling")
    for step in ("mixed", "collapsed", "exit", "interrupted"):
        if history_selection(step):
            raise AssertionError(f"Unexpected history selection in {step}")
    for step, top, height in (("context", 164, 57), ("copied", 164, 57),
                              ("clicked", 196, 57), ("only-zh", 164, 57),
                              ("last", 353, 41), ("wrap-zh", 337, 57)):
        rows = history_selection(step)
        if not rows or abs(rows[0] - top) > 3 or abs(len(rows) - height) > 3:
            raise AssertionError(f"History row in {step} missing or outside viewport at {rows[:1]}")
    for left, right, box in (("copied", "context", (1232, 168, 1250, 190)),
                             ("collapsed", "mixed", (912, 165, 1100, 375)),
                             ("exit", "only-zh", (912, 132, 1100, 156))):
        diff = ImageChops.difference(frame("history-" + left).crop(box), frame("history-" + right).crop(box))
        if diff.convert("L").getextrema()[1] < 40:
            raise AssertionError(f"History panel failed to show {left}")

    if not history_selection("anchor-click") or any(
            history_selection("anchor-" + name) for name in ("back", "forward")):
        raise AssertionError("History selection did not return to the live terminal")
    # Both directions leave the history panel open, with different live matches.
    selected, idle = (128, 93, 57), (99, 86, 53)
    for step, expected in (("back", (idle, selected, idle)), ("forward", (selected, idle, idle))):
        live = frame("history-anchor-" + step)
        actual = tuple(live.getpixel((x, 85)) for x in (27, 83, 139))
        if actual != expected:
            raise AssertionError(f"Wrong live match on {step} from history: {actual}")

    # The two-line preview has the same match at both ends of a long path.
    # Both highlighted spans must remain visible on different lines.
    preview = frame("agent-long")
    for top in (228, 243):
        amber = sum(r - b > 50 and r > g > b
                    for r, g, b in preview.crop((916, top, 1225, top + 15)).getdata())
        if amber < 90:
            raise AssertionError(f"Missing long history highlight at {top} ({amber} pixels)")
    expanded = frame("agent-long-selected")
    active = [y for y in range(154, 305)
              if expanded.getpixel((914, y))[2] - expanded.getpixel((914, y))[1] > 60]
    if not active or abs(active[0] - 196) > 3 or abs(len(active) - 86) > 3:
        raise AssertionError(f"Unexpected four-line history preview at {active[:1]}, height {len(active)}")

    # Saved conversation results have no terminal paging button. Each selected
    # row has a single neighbouring message in this two-turn conversation.
    for step, top in (("agent-conversation", 164), ("agent-previous-zh", 196),
                      ("agent-nearby-zh", 164), ("agent-copied-zh", 164),
                      ("agent-isolated", None), ("agent-live", None)):
        image = frame(step)
        selected = [y for y in range(130, 250)
                    if image.getpixel((1198, y))[2] - image.getpixel((1198, y))[1] > 60]
        header = image.crop((915, 135, 1089, 152)).convert("L").getextrema()
        if top is None:
            if selected or header[1] - header[0] > 12:
                raise AssertionError(f"{step} retained a stale transcript panel")
        else:
            if not selected or abs(selected[0] - top) > 2 or abs(len(selected) - 41) > 2:
                raise AssertionError(f"Unexpected selection in {step} at {selected[:1]}")
            for box, visible in (((1018, 135, 1085, 152), True), ((1210, 135, 1226, 152), False)):
                lo, hi = image.crop(box).convert("L").getextrema()
                if (hi - lo > 35) != visible:
                    raise AssertionError(f"Unexpected source badge or paging control in {step}")


    # The first two rows use different encodings of the same visible
    # glyphs. The third omits the marks while keeping the same cell count.
    clusters = frame("history-clusters").convert("L")
    def cluster_diff(left, right, row):
        base = clusters.crop((left, 84, right, 98))
        other = clusters.crop((left, 84 + 14 * row, right, 98 + 14 * row))
        return ImageChops.difference(base, other).getextrema()[1]

    if cluster_diff(49, 171, 1) > 10 or cluster_diff(130, 169, 2) > 10:
        raise AssertionError("Accent composition changed the shape or following columns")
    if min(cluster_diff(54, 96, 2), cluster_diff(116, 127, 2)) < 55:
        raise AssertionError("Missing combining accents on e or x")

    badge = (1232, 168, 1250, 190)
    copied = frame("agent-copied-zh").crop(badge)
    idle = frame("agent-nearby-zh").crop(badge)
    if ImageChops.difference(copied, idle).convert("L").getextrema()[1] < 40:
        raise AssertionError("Missing copy feedback on the bounded transcript result")
    # The pointer remains on Copy and its tooltip can cover the right edge.
    moved = history_selection("unicode-moved", x=1110)
    if not moved or abs(moved[0] - 164) > 3:
        raise AssertionError("Find moved the selected history row when a new result arrived")


def shortcut_configuration(directory):
    """File shortcuts keep their bindings through errors and GUI resets."""
    import runpy
    def frame(name):
        panel = ("error", "empty", "filter", "root", "configured", "add", "invalid", "added",
                 "remove", "delete-hint", "prefix-conflict", "name", "options", "reset",
                "controls", "controls-zh", "changing", "proposal", "cancelled", "confirmed",
                "binding-index", "binding-zh", "binding-edge", "binding-add", "binding-reset", "binding-drag", "options-drag")
        size = (740, 572) if name in panel else (1280, 800)
        with Image.open(directory / f"keymap-{name}.png") as shot:
            return shot.convert("RGB").resize(size)

    def count(image, area, match):
        sample = image.crop(area)
        return sum(n for n, color in sample.getcolors(sample.width * sample.height) if match(*color))

    def accent(r, g, b):
        return b - g > 65 and b - r > 40

    def red(r, g, b):
        return r > 180 and r - g > 95 and b < 145

    def ink(r, g, b):
        return max(r, g, b) < 165

    def orange(r, g, b):
        return r > 160 and r - g > 55 and b < 145

    for state in ("reload", "action", "by-key", "record", "restore"):
        if count(frame(state), (460, 125, 820, 200), accent) < 3000:
            raise AssertionError(f"{state} palette result is missing")
    if count(frame("transfer"), (460, 135, 820, 200), accent) < 900:
        raise AssertionError("Missing key transfer confirmation")
    if count(frame("configured"), (525, 200, 544, 218), ink) < 55:
        raise AssertionError("Missing add button on hover")
    for state in ("add", "invalid", "remove"):
        if count(frame(state), (546, 251, 665, 280), accent) < 250:
            raise AssertionError(f"Missing active recorder outline in {state}")
    if count(frame("invalid"), (546, 281, 698, 305), ink) < 120:
        raise AssertionError("Missing inline shortcut hint")
    if count(frame("added"), (546, 251, 665, 280), ink) < 105:
        raise AssertionError("New shortcut not displayed")
    if count(frame("remove"), (675, 254, 709, 275), orange) < 55:
        raise AssertionError("Missing cancel button on a recorded shortcut")
    runpy.run_path(str(SCENARIOS))["windows_shortcut_conflict"](
        frame("remove"), frame("delete-hint"), frame("prefix-conflict"))
    arguments = frame("name")
    if count(arguments, (242, 328, 540, 352), orange) < 150 or count(arguments, (245, 366, 477, 394), ink) < 240:
        raise AssertionError("Missing argument warning or second invocation")
    for state in ("sequence", "mode", "through", "prefix", "exclusive", "collapsed"):
        if count(frame(state), (535, 700, 747, 785), ink) < 40:
            raise AssertionError(f"{state} shortcut hint missing")
    runpy.run_path(str(SCENARIOS))["windows_sequence_hint_press"](
        frame("mode"), frame("mode-held"), frame("mode-out"))
    for rect in ((432, 695, 551, 729), (432, 730, 550, 762), (731, 730, 850, 762)):
        if count(frame("expanded"), rect, ink) < 60 or count(frame("collapsed"), rect, ink) > 30:
            raise AssertionError(f"Incorrect mode preview expansion at {rect}")
    for state in ("through", "prefix"):
        if count(frame(state), (680, 731, 830, 776), ink) < 45:
            raise AssertionError(f"Single-choice hint must explain Esc in {state}")
    if count(frame("error"), (230, 135, 712, 224), red) < 80:
        raise AssertionError("Shortcut configuration failure was not shown")
    filtered = frame("filter")
    for rect in ((240, 158, 500, 212), (240, 217, 410, 263), (240, 275, 410, 325), (240, 333, 688, 390)):
        if count(filtered, rect, ink) < 75:
            raise AssertionError(f"Navigation explanation, binding or blocked key missing at {rect}")
    if count(filtered, (235, 395, 717, 530), ink) > 20:
        raise AssertionError("Shortcut mode filter did not isolate navigation keys")
    root = frame("root")
    if count(root, (240, 154, 710, 233), ink) < 120 or count(root, (236, 241, 710, 540), ink) > 20:
        raise AssertionError("Root scope did not isolate the Ctrl+K action")
    if count(frame("empty"), (465, 65, 701, 190), ink) < 270:
        raise AssertionError("Configuration menu has no summary or actions")
    if count(frame("options"), (465, 161, 701, 192), accent) < 3000:
        raise AssertionError("Reset All should be selected")
    if count(frame("reset"), (439, 300, 528, 368), red) < 800:
        raise AssertionError("Missing destructive reset button")

    plain, dark, changing = frame("controls"), frame("controls-zh"), frame("changing")
    # Keep the English guidance on the same two lines as the Swift view.
    # Windows uses Ctrl+K for the example, which adds a little to line two.
    with Image.open(BASELINES / "settings-shortcuts.png") as baseline:
        mac = srgb_reference(baseline).resize(SETTINGS_SIZE, Image.Resampling.LANCZOS)
    for area in ((244, 108, 712, 121), (244, 122, 712, 136), (244, 234, 700, 254)):
        def extent(image):
            return image.crop(area).getchannel("G").point(lambda v: 255 if v < 205 else 0).getbbox()
        expected, actual = extent(mac), extent(plain)
        if not actual or not expected or abs(expected[2] - actual[2]) > 9:
            raise AssertionError(f"Shortcut guidance bounds in {area}: {actual}, expected {expected}")
    # Right-click a row, a particular chord and the last visible action.
    # Disabled separators and the reset explanation are never selected.
    for name, x, y, width in (("add", 309, 365, 191), ("zh", 309, 365, 191),
                              ("index", 454, 272, 272), ("edge", 535, 497, 191)):
        image = frame("binding-" + name)
        if count(image, (x, y, x+width, y+26), accent) < 0.70*width*26:
            raise AssertionError(f"Shortcut menu highlight missed the {name} anchor")
        if count(image, (x, y-6, x+width, y-2), accent) > 15:
            raise AssertionError(f"Shortcut menu highlight overflowed in {name}")
    runpy.run_path(str(SCENARIOS))["windows_shortcut_menu_drag"](
        frame("binding-add"), frame("binding-drag"), frame("options"), frame("options-drag"))
    reset_menu = frame("binding-reset")
    if count(reset_menu, (460, 357, 718, 409), ink) < 330 or count(
        reset_menu, (454, 425, 726, 545), accent
    ) < 4800:
        raise AssertionError("Missing shortcut reset explanation or final selected item")
    if frame("binding-add").getpixel((218, 286)) != plain.getpixel((218, 286)):
        raise AssertionError("A context menu must not dim the settings window")
    for x in (709, 714, 719):
        if count(plain, (x - 2, 23, x + 2, 29), ink) < 2:
            raise AssertionError("Shortcut options should have three distinct dots")
    if max(dark.getpixel((275, 140))) > 60 or count(
        dark, (241, 108, 710, 135), lambda r, g, b: min(r, g, b) > 65
    ) < 400:
        raise AssertionError("Missing localized guidance on the dark shortcuts page")
    if count(changing, (668, 312, 690, 336), orange) < 65:
        raise AssertionError("The active recorder is missing the undo arrow")
    if count(changing, (540, 303, 709, 340), accent) < 260:
        raise AssertionError("The active recorder is missing its focus ring")

    def key_ink(image):
        # The modal dims the underlying row. Compare glyph shapes, ignoring the scrim.
        crop = image.crop((609, 315, 651, 333))
        return {(x, y) for x in range(crop.width) for y in range(crop.height)
                if max(crop.getpixel((x, y))) < 115}

    before, preview = key_ink(plain), key_ink(frame("proposal"))
    after = key_ink(frame("confirmed"))
    if len(before ^ after) < 40 or len(preview ^ after) > 25:
        raise AssertionError("Conflict dialog should preview the proposed shortcut on the target row")
    if key_ink(frame("cancelled")) != before:
        raise AssertionError("Escape should restore the original shortcut label")


def activity_popover(directory):
    """Horizontal activity follows the selected process through regrouping and scrolling."""
    import runpy

    def frame(step):
        with Image.open(directory / f"activity-panel-{step}.png") as im:
            if step == "short":
                return im.convert("RGB")
            return im.convert("RGB").resize((1280, 800))

    runpy.run_path(str(SCENARIOS))["windows_activity_reporting_pane"](frame)

    def accent(image, x, start=50):
        def selected(pixel):
            r, g, b = pixel
            return b - g > 65 and b - r > 40
        return [y for y in range(start, image.height) if selected(image.getpixel((x, y)))]

    for step, top in (("grouped", 82), ("progress", 222), ("changed", 126), ("retabbed", 82), ("hover", 82), ("left-window", 82),
                      ("match", 82), ("selection", 82), ("rolled", 82), ("many", 82), ("last", 372),
                      ("reordered", 56), ("pointer-reordered", 82), ("pointer-return", 82),
                      ("keyboard-held", 152), ("close-replaced", 82), ("row-replaced", 82),
                      ("marked", 372), ("filtered-zh", 82)):
        selected = accent(frame(step), 1150)
        if not selected or abs(selected[0] - top) > 2 or abs(len(selected) - 44) > 3:
            raise AssertionError(f"Unexpected activity selection in {step} at {selected[:1]}")
    for step, close in (("hover", True), ("left-window", False),
                        ("pointer-reordered", True), ("pointer-return", True), ("close-replaced", True)):
        area = frame(step).crop((1242, 98, 1254, 109))
        if (sum(g > 190 for _, g, _ in area.getdata()) >= 7) != close:
            raise AssertionError(f"Wrong activity close visibility in {step}")
    for step in ("none", "empty-zh", "chosen"):
        if accent(frame(step), 1150):
            raise AssertionError(f"Stale process highlight in {step}")
    for step, before, box in (
        ("hover", "grouped", (1240, 94, 1260, 108)),
        ("preview", "hover", (683, 81, 965, 205)),
        ("close-tip", "hover", (1200, 125, 1275, 145)),
        ("close", "hover", (1016, 130, 1240, 230)),
        ("options", "grouped", (1038, 403, 1268, 458)),
        ("options-zh", "filtered-zh", (1038, 150, 1268, 211)),
    ):
        if step == "close-tip" and native_tip_visible(directory, "activity-panel-close-tip"):
            continue
        diff = ImageChops.difference(frame(step).crop(box), frame(before).crop(box)).convert("L")
        if diff.getextrema()[1] < 38:
            raise AssertionError(f"Missing activity detail in {step}")
    selection = (1004, 208, 1017, 226)
    delta = ImageChops.difference(frame("selection").crop(selection), frame("match").crop(selection))
    if sum(1 for v in delta.convert("L").getdata() if v >= 20) < 50:
        raise AssertionError("Ctrl+A did not visibly select the activity filter text")
    opening = frame("opening").getpixel((1150, 103))[1]
    shown = frame("grouped").getpixel((1150, 103))[1]
    if opening != shown and not shown + 40 < opening < 227:
        raise AssertionError("Unexpected fade in the horizontal popover")
    closing = frame("closing").getpixel((1150, 103))[1]
    reopened = frame("reopened").getpixel((1150, 103))[1]
    if abs(reopened - closing) > 4:
        raise AssertionError(f"Reopening the activity panel flashed from {closing} to {reopened}")
    if opening != shown and not shown + 25 < closing < opening:
        raise AssertionError(f"Missing outgoing fade at 25 ms: {shown}, {closing}, {opening}")
    if accent(frame("departed"), 1150):
        raise AssertionError("Activity panel was still visible after closing")
    # The long Build preview has a progress list here. The two-pane
    # Bundle preview is much shorter when the row moves back.
    def lower_card_ink(key):
        return sum(g < 175 for _, g, _ in frame(key).crop((700, 212, 947, 297)).getdata())
    if lower_card_ink("pointer-reordered") < 120 or lower_card_ink("pointer-return") > 10:
        raise AssertionError("Activity preview did not follow the new process under the pointer")
    if frame("grouped").crop((1193, 245, 1256, 265)).convert("L").getextrema()[0] > 193:
        raise AssertionError("Activity progress and age are missing")
    short = frame("short")
    scale = short.width / 780
    if short.height / scale >= 455:
        raise AssertionError("Small-window scenario did not reduce the viewport")
    bottom = accent(short, round(650 * scale), round(50 * scale))
    if not bottom or abs((short.height - bottom[-1]) / scale - 51) > 6:
        raise AssertionError("The final process should remain just above the filter on resize")



def empty_activity_alignment(directory):
    """Match the AppKit empty filter's top, height and fill independently of edge clamping."""
    def band(folder, x):
        with Image.open(folder / "activity.png") as shot:
            image = shot.convert("RGB").resize((1280, 800), Image.Resampling.BOX)
            surface = image.getpixel((x, 91))
            fill = image.getpixel((x, 113))
            rows = [y for y in range(92, 136)
                    if abs(image.getpixel((x, y))[1] - fill[1]) <= 1]
            if surface[1] - fill[1] < 6 or not rows:
                raise AssertionError("Missing empty activity filter")
            return rows[0], rows[-1], *surface, *fill

    mac, win = band(BASELINES, 1140), band(directory, 1080)
    if max(abs(a - b) for a, b in zip(mac, win)) > 1:
        raise AssertionError(f"Empty activity filter alignment / color mismatch {mac}, {win}")


def activity_lists(directory):
    """Check selection position, group transitions, hover and age labels on the rendered sidebar."""
    def frame(step):
        with Image.open(directory / f"activity-list-{step}.png") as image:
            return image.convert("RGB").resize((1280, 800))

    def selected(step, right=False):
        image = frame(step)
        x = 1176 if right else 136
        bg = image.getpixel((x, 475))[1]
        return [y for y in range(50, 458) if image.getpixel((x, y))[1] > bg + 4]

    for step, top, height in (("sessions", 76, 30), ("priority", 356, 44),
                              ("collapsed", 310, 44), ("selected", 278, 44),
                              ("filtered", 154, 44), ("session", 108, 30), ("restored", 108, 30),
                              ("right-zh", 76, 44), ("updated", 324, 44)):
        rows = selected(step, step in ("right-zh", "updated"))
        if not rows or abs(rows[0] - top) > 2 or abs(len(rows) - height) > 3:
            raise AssertionError(f"Activity selection in {step} should start at {top} with height {height}")
    labels = (42, 46, 163, 308)
    if ImageChops.difference(frame("session").crop(labels), frame("restored").crop(labels)).getbbox():
        raise AssertionError("Sidebar activity labels changed after switching tab placement")
    if selected("no-match") or selected("empty", True):
        raise AssertionError("Empty activity list retained a selected row")
    if selected("glide") != selected("priority"):  # Reduced motion skips the transition.
        positions = [selected(step)[0] for step in ("sessions", "out", "glide", "in", "priority")]
        if any(b <= a for a, b in zip(positions, positions[1:])):
            raise AssertionError("The selected row did not glide to its new group")
        if frame("glide").crop((16, 48, 225, 255)).convert("L").getextrema()[0] < 205:
            raise AssertionError("Other rows should be invisible between the two fades")
        glide, reverse, back = (selected(step) for step in ("glide", "reverse", "return"))
        if not reverse or abs(glide[0]-reverse[0]) > 1 or abs(len(glide)-len(reverse)) > 2:
            raise AssertionError("The selected pill jumped on reversing the activity transition")
        if not back or not positions[0] < back[0] < glide[0] or len(back) >= len(glide):
            raise AssertionError("A reversed pill must move and shrink towards the session list")
        crossed = selected("crossed")
        if not crossed or abs(crossed[0]-278) > 2 or abs(len(crossed)-44) > 3:
            raise AssertionError("The animated row took the underlying working tab's click")

    priority, hover = frame("priority"), frame("hover")
    badge = priority.crop((60, 54, 86, 66))
    if ImageChops.subtract(badge.getchannel("R"), badge.getchannel("G")).getextrema()[1] <= 60:
        raise AssertionError("Missing Blocked badge")
    for image, step in ((priority, "dots"), (hover, "close")):
        if image.crop((201, 286, 221, 299)).convert("L").getextrema()[0] > 175:
            raise AssertionError(f"Working row lacks {step} in the title line")
    for step, bounds in (("header", (206, 50, 224, 68)), ("hover", (200, 284, 223, 299)),
                         ("preview", (242, 100, 700, 575)), ("menu", (16, 60, 355, 450)),
                         ("close", (30, 100, 660, 640)), ("command", (300, 60, 980, 490))):
        delta = ImageChops.difference(priority.crop(bounds), frame(step).crop(bounds)).convert("L")
        if delta.getextrema()[1] < 24:
            raise AssertionError(f"Activity {step} did not appear")
    arrow = (206, 50, 224, 68)
    for step in ("header", "disclosure-held", "header-exit"):
        if frame(step).crop(arrow).getchannel("G").getextrema()[0] - frame("disclosure").crop(arrow).getchannel("G").getextrema()[0] < 22:
            raise AssertionError(f"Missing activity disclosure tint change in {step}")
    if frame("header-exit").crop(arrow).getchannel("G").getextrema()[0] < 210:
        raise AssertionError("Activity disclosure stayed visible after window exit")
    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_activity_close_tracking"](directory)
    scenarios["windows_activity_idle_filter"](frame)
    scenarios["windows_activity_suffixes"](frame)
    scenarios["windows_activity_session_question"](frame, selected("glide") != selected("priority"))
    close_hover = frame("close-hover")
    label = (174, 304, 219, 314)
    if ImageChops.difference(hover.crop(label), close_hover.crop(label)).getbbox():
        raise AssertionError("Close overlaps the progress and age line")
    if close_hover.crop((205, 288, 216, 298)).convert("L").getextrema()[0] > 110:
        raise AssertionError("Close did not highlight after dismissing the tab menu")
    for image in (priority, hover):
        if image.crop((174, 303, 219, 314)).convert("L").getextrema()[0] > 202:
            raise AssertionError("Activity progress and age should stay visible on hover")


def prompt_navigation(directory):
    """Verify the actual painted terminal and scrollbar independently of the VT parser."""
    def frame(step):
        with Image.open(directory / f"prompt-{step}.png") as image:
            return image.convert("RGB").resize((1280, 800))

    def thumb(image):
        background = image.getpixel((1246, 625))[1]
        return [y for y in range(84, 784)
                if abs(image.getpixel((1266, y))[1] - background) > 30]

    latest, older, again, dark = [frame(step) for step in ("previous", "older", "next", "next-zh")]
    if thumb(frame("live")):
        raise AssertionError("Live output should not show an idle scroll thumb")
    recent, earlier = thumb(latest), thumb(older)
    if not recent or not earlier or earlier[-1] >= recent[0]:
        raise AssertionError("Previous prompt did not scroll to an earlier command")
    for image in (again, dark):
        if thumb(image) != recent:
            raise AssertionError("Next prompt did not restore the same scroll position")
    box = (18, 84, 114, 390)
    if ImageChops.difference(latest.crop(box), again.crop(box)).getbbox():
        raise AssertionError("Prompt round trip did not restore the same text")
    if not ImageChops.difference(latest.crop(box), older.crop(box)).getbbox():
        raise AssertionError("Command output did not move")
    for step in ("command", "command-zh"):
        image = frame(step)
        red, _, blue = image.getpixel((711, 167))
        low, high = image.crop((722, 155, 790, 178)).getchannel("G").getextrema()
        if blue - red < 54 or high - low < 55:
            raise AssertionError(f"Missing highlighted prompt and shortcut in {step}")
    # Text from the last incomplete DEC synchronized update must be painted
    # without a key event, subsequent PTY write or a blinking cursor.
    image = frame("recovered")
    if sum(image.crop((83, 135, 202, 151)).convert("L").histogram()[110:]) < 75:
        raise AssertionError("Synchronized output did not appear after the VTE deadline")

    # OSC changes must recolor text that is already on the screen. Compare
    # the ANSI slot and an extended index separately from the default paper.
    light, program, switched, single, dark, restored = [
        frame(step) for step in ("theme", "program", "program-dark", "slot-reset",
                                 "theme-dark", "theme-return")
    ]
    # The frame behind a pane must still be visible outside its rounded corners.
    for img in (light, program, switched, single, dark, restored):
        paper = img.getpixel((2, 40))
        for point in ((9, 47), (1270, 47), (9, 790), (1270, 790)):
            if max(abs(a - b) for a, b in zip(img.getpixel(point), paper)) > 3:
                raise AssertionError(f"Program background covered the pane corner at {point}")

    def samples(im):
        return tuple(im.getpixel(p) for p in ((40, 117), (145, 117), (320, 180)))

    def close(actual, expected):
        return all(abs(a - b) <= 2 for a, b in zip(actual, expected))

    expected = ((225, 68, 111), (30, 175, 164), (23, 35, 65))
    for name, image in (("light", program), ("dark", switched)):
        if not all(close(a, b) for a, b in zip(samples(image), expected)):
            raise AssertionError(f"Program colors lost in {name} theme: {samples(image)}")
        if max(image.crop((19, 84, 98, 98)).getchannel("R").getdata()) < 170:
            raise AssertionError("Existing text did not adopt the OSC foreground")
    if samples(single) != (samples(dark)[0], *samples(switched)[1:]):
        raise AssertionError("OSC 104;1 changed another palette entry or the background")
    if any(close(a, b) for a, b in zip(samples(dark), expected)):
        raise AssertionError("OSC reset retained a program override")
    if close(samples(light)[2], samples(dark)[2]):
        raise AssertionError("Theme switch did not change the underlying terminal background")
    if ImageChops.difference(light.crop((19, 84, 320, 192)), restored.crop((19, 84, 320, 192))).getbbox():
        raise AssertionError("Going back to the light theme did not restore the original grid")


def terminal_history(directory):
    """Locate the painted thumb independently of the state in the native fixture."""
    def thumb(name, x=1266):
        with Image.open(directory / f"history-{name}.png") as img:
            image = img.convert("RGB").resize((1280, 800))
        background = image.getpixel((x - 20, 625))[1]
        def ink(col, y):
            return abs(image.getpixel((col, y))[1] - background) > 31
        ys = [y for y in range(84, 785) if ink(x, y)]
        if not ys:
            return None
        width = sum(ink(col, ys[len(ys)//2]) for col in range(x-10, x+4))
        return ys[0], ys[-1], width

    if thumb("bottom") or thumb("split"):
        raise AssertionError("History at rest or on an empty right pane should be hidden")
    for name, x, width in (("top", 1266, 5), ("hover", 1266, 8), ("drag", 1266, 8),
                           ("find", 1266, 5), ("dark", 1266, 5), ("smooth", 1266, 5),
                           ("split", 630, 5)):
        box = thumb(name, x)
        if not box or abs(box[2] - width) > 1:
            raise AssertionError(f"history-{name}: missing thumb or wrong width {box}")
    top, hover, drag, page = (thumb(k) for k in ("top", "hover", "drag", "page"))
    if not page or abs(top[0] - 86) > 2 or abs(hover[1] - 782) > 2 or abs(thumb("find")[0] - 134) > 2:
        raise AssertionError("Wrong track inset, find bar overlap or missing page scroll")
    if not top[0] < drag[0] < hover[0] or not top[0] < page[0] < hover[0]:
        raise AssertionError("Page and drag must both move the history thumb")
    if not 0 < hover[1] - thumb("smooth")[1] <= 10:
        raise AssertionError("Precision wheel did not move the thumb by a fraction of a row")
    for name in ("left-window", "interrupted", "following"):
        if thumb(name):
            raise AssertionError(f"Unexpected visible history thumb in {name}")
    for name, reference, width in (("reentered", hover, 8), ("release", drag, 5),
                                   ("find-edge", thumb("find"), 8)):
        box = thumb(name)
        if not box or abs(box[2] - width) > 1 or any(abs(a - b) > 2 for a, b in zip(box[:2], reference[:2])):
            raise AssertionError(f"Unexpected {name} track {box}, reference {reference}")
    pinned = thumb("pinned")
    if not pinned or not top[0] < pinned[0] < hover[0] or abs(pinned[2] - 5) > 1:
        raise AssertionError(f"Background output moved reader to an edge: {pinned}")
    with Image.open(directory / "history-following.png") as image:
        frame = image.convert("L").resize((1280, 800))
        if sum(frame.crop((16, 744, 136, 784)).histogram()[:160]) < 55:
            raise AssertionError("New terminal output missing after returning to the live screen")
    for suffix in ("", "-on", "-64", "-zh", "-options"):
        with Image.open(directory / f"settings-scrolling{suffix}.png") as img:
            image = img.convert("RGB").resize(SETTINGS_SIZE)
        if suffix == "-options":
            for y in range(400, 541, 28):
                lo, hi = image.crop((550, y-9, 613, y+8)).convert("L").getextrema()
                if hi - lo < 40:
                    raise AssertionError(f"Missing scrollback preset at {y}")
            continue
        red, green, blue = image.getpixel((680, 442))
        if (blue - green > 50 and blue - red > 30) != bool(suffix):
            raise AssertionError(f"Wrong smooth scrolling toggle in settings-scrolling{suffix}")
        for box in ((245, 396, 335, 418), (245, 430, 364, 455), (245, 465, 373, 489),
                    (626, 468, 679, 487), (245, 501, 590, 531)):
            lo, hi = image.crop(box).convert("L").getextrema()
            if hi - lo < 37:
                raise AssertionError(f"Missing scrolling label in {box}")


def agents_sidebar(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents sidebar passed":
        raise AssertionError("Agents sidebar exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_sidebar"](directory)


def agents_footer(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents footer passed":
        raise AssertionError("Agents footer exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_footer"](directory)


def agents_host_groups(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents host groups passed":
        raise AssertionError("Agents host exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_host_groups"](directory)


def agents_draft_sessions(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents draft sessions passed":
        raise AssertionError("Agents draft exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_draft_sessions"](directory)


def agents_activity_rows(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents activity rows passed":
        raise AssertionError("Agents activity exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_activity_rows"](directory)


def agents_visible_panes(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents visible panes passed":
        raise AssertionError("Agents visibility exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_visible_panes"](directory)


def agents_selection(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents selection passed":
        raise AssertionError("Agents selection exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_selection"](directory)


def agents_navigation(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents navigation passed":
        raise AssertionError("Agents navigation exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_navigation"](directory)


def agents_preferences(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents preferences passed":
        raise AssertionError("Agents preferences exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_preferences"](directory)


def agents_motion(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents motion passed":
        raise AssertionError("Agents motion exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_motion"](directory)


def agents_reading(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents reading passed":
        raise AssertionError("Agents reading exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_reading"](directory)


def agents_tabs(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Agents tabs passed":
        raise AssertionError("Agents tab drag exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_tabs"](directory)


def agents_drop(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Composer drop passed":
        raise AssertionError("Agents drop exercise did not finish")
    runpy.run_path(str(SCENARIOS))["windows_agents_drop"](directory)


def terminal_drop(directory):
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Terminal drop passed":
        raise AssertionError("Native transfer did not finish")
    runpy.run_path(str(SCENARIOS))["windows_terminal_drop"](directory)


def terminal_context(directory):
    """Compare rendered menu groups, key equivalents and paste sheets with the exercised inputs."""
    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_link_notice"](directory)
    scenarios["windows_paste_wrapped_selection"](directory)
    def frame(name):
        with Image.open(directory / f"terminal-{name}.png") as img:
            return img.convert("RGB").resize((1280, 800))

    def accent(image, x, y):
        red, green, blue = image.getpixel((x, y))
        return blue - green > 58 and blue - red > 38

    scenarios["windows_pane_context_tracking"](frame)
    # The pointer stays on the second terminal row while Ctrl and Shift change.
    # Compare both lines of the inline tip against the unobscured terminal.
    hover = frame("link-hover")
    clear = frame("link-shift")
    delta = ImageChops.difference(hover, clear).convert("L")
    changed = [y for y in range(115, 169)
               if sum(delta.getpixel((x, y)) > 35 for x in range(42, 236)) >= 6]
    if len(changed) < 10 or changed[-1] - changed[0] < 18:
        raise AssertionError("Missing terminal link address or Ctrl-click hint")
    empty = frame("menu-empty")
    for i, y in enumerate((277, 302, 336, 361, 386, 411, 436, 461, 495, 520)):
        ink = empty.crop((260, y - 8, 355, y + 8)).getchannel("G").getextrema()[0]
        # The terminal menu can close the last pane, including in an unsplit tab.
        if ink > 192 or (ink > 119) != (i in {0, 1, 6, 7}):
            raise AssertionError(f"Unexpected idle terminal menu row {i}, green={ink}")
    for y in (277, 302):
        if empty.crop((385, y - 8, 468, y + 8)).convert("L").getextrema()[0] > 201:
            raise AssertionError("Copy or paste key equivalent missing")
    for name, x, center in (("skip", 425, 336), ("copy", 515, 277),
                            ("paste", 515, 302), ("link", 236, 145)):
        image = frame("menu-" + name)
        ys = [y for y in range(center - 20, center + 21) if accent(image, x, y)]
        if not ys or abs(ys[0] - center + 12) > 2 or not 23 <= len(ys) <= 27:
            raise AssertionError(f"Wrong highlight position or height in terminal-menu-{name}")
    file_menu = frame("menu-file")
    if file_menu.crop((104, 199, 242, 214)).convert("L").getextrema()[0] > 120:
        raise AssertionError("File link reveal command missing")
    corner = frame("menu-corner")
    if any(corner.crop((1050, y - 8, 1145, y + 8)).convert("L").getextrema()[1] < 118
           for y in (533, 558, 592, 776)):
        raise AssertionError("Chinese terminal menu clipped at bottom-right")
    for name, x, y in (("review", 675, 499), ("selected", 501, 499), ("zh", 675, 490)):
        image = frame("paste-" + name)
        scenarios["windows_sheet_controls"](image, True, "paste-" + name, center=23)
        # The warning icon adds 64 px plus a 12 px gap to the centered sheet.
        shift = 38
        warning = image.crop((610, 244, 670, 303)).convert("RGB")
        if sum(r > 235 and 145 < g < 215 and b < 80 for r, g, b in warning.getdata()) < 400:
            raise AssertionError(f"Missing warning icon in paste-{name}")
        y += shift
        if not accent(image, x, y) or accent(image, 1176 - x, y):
            raise AssertionError(f"Incorrect primary action in paste-{name}")
        for box in ((525, 324, 754, 358), (471, 358, 806, 389),
                    (477, 398, 676, 436), (492, y-9, 610, y+9), (668, y-9, 787, y+9)):
            low, high = image.crop(box).convert("L").getextrema()
            if high - low < 60:
                raise AssertionError(f"Missing text in paste-{name} at {box}")
        if accent(image, 604, 384 + shift) != (name == "selected"):
            raise AssertionError("Unexpected preview text selection")
    # Read the actual scroll thumb, including its held appearance. The
    # terminal behind the review must retain its original selection.
    thumbs = {}
    for name in ("long", "page", "tail", "thumb", "thumb-released", "drag"):
        image = frame("paste-" + name)
        ys = [y for y in range(396, 500) if image.getpixel((803, y))[1] < 201]
        if len(ys) < 14 or len(ys) > 36:
            raise AssertionError(f"Missing preview scrollbar in {name}: {ys}")
        thumbs[name] = (ys[0], ys[-1], image.getpixel((803, ys[len(ys)//2]))[1])
        if not accent(image, 675, 537):
            raise AssertionError(f"Text selection switched the default button in {name}")
    if not thumbs["long"][0] < thumbs["page"][0] < thumbs["tail"][0]:
        raise AssertionError(f"Keyboard scrolling did not reach the end: {thumbs}")
    if abs(thumbs["thumb"][0] - thumbs["long"][0]) > 1 or thumbs["thumb"][2] >= thumbs["long"][2] - 15:
        raise AssertionError(f"Dragging the thumb did not return to the top: {thumbs}")
    if abs(thumbs["thumb-released"][0] - thumbs["long"][0]) > 1 or thumbs["thumb-released"][2] <= thumbs["thumb"][2] + 15:
        raise AssertionError(f"Final thumb position or release state was lost: {thumbs}")
    if thumbs["drag"][0] <= thumbs["page"][0]:
        raise AssertionError(f"Drag selection did not scroll past the first page: {thumbs}")
    dropped = frame("drop-paths")
    # Compare the new input with the prompt before the drop. An earlier
    # link in this fixture adds a terminal row above the PowerShell prompt.
    added = ImageChops.subtract(frame("paste-sent"), dropped).getchannel("G")
    for left, right in ((152, 281), (312, 430)):
        if sum(added.crop((left, 166, right, 184)).histogram()[50:]) < 100:
            raise AssertionError(f"Dropped path is missing at {left}")


def terminal_selection(directory):
    """Check actual ink, including the copy band clipped to the selected rows."""
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_split_copy_feedback"](directory)

    def state(name):
        with Image.open(directory / f"selection-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    def selected(im, x, y):
        _, green, blue = im.getpixel((x, y))
        return blue - green > 15

    program, highlighted = state("program"), state("program-all")
    # A selection spanning the viewport changes the grid but leaves the
    # program-colored pane header and vertical padding unchanged.
    for pos in [(350, 64), (640, 64), (640, 785)]:
        original = program.getpixel(pos)
        if max(abs(a-b) for a, b in zip(original, (21, 48, 80))) > 3:
            raise AssertionError(f"Missing program paper at {pos}: {original}")
        if highlighted.getpixel(pos) != original:
            raise AssertionError(f"Selection tinted the program outside the grid at {pos}")
    from PIL import ImageChops
    # Leave two logical pixels for the resize filter at fractional scales.
    changed = ImageChops.difference(program, highlighted).crop((12, 49, 1268, 791)).getbbox()
    if not changed or changed[1] + 49 < 82 or changed[3] + 49 > 786:
        raise AssertionError(f"Selection leaked beyond the terminal rows: {changed}")
    if highlighted.getpixel((640, 405))[1] < 130:
        raise AssertionError("The grid lost its selection on top of program paper")

    palette = state("program-palette")
    # Check the command highlight, its material, and both exposed strips
    # under the scrim. A uniformly dimmed terminal is not an open palette.
    for pos, expected in [((605, 150), (122, 90, 194)), ((605, 178), (226, 225, 234)),
                          ((635, 63), (19, 42, 71)), ((635, 787), (19, 43, 72))]:
        if max(abs(a - b) for a, b in zip(palette.getpixel(pos), expected)) > 8:
            raise AssertionError(f"Unexpected palette or program paper at {pos}")

    # A narrow selection exposes the difference between a diagonal strip
    # and the clipped, projected gradient used by the AppKit renderer.
    tall = state("tall")
    box = (40, 175, 145, 640)
    for frame in ("start", "end"):
        diff = ImageChops.difference(tall, state("tall-" + frame)).crop(box)
        if max(hi for _, hi in diff.getextrema()) > 3:
            raise AssertionError(f"Copy band visible at {frame} of a tall selection")
    diff = ImageChops.difference(tall, state("tall-center"))
    lit = diff.crop(box).convert("L").point(lambda v: 255 if v > 3 else 0).getbbox()
    if not lit:
        raise AssertionError("Missing copy band on tall selection")
    left, top, right, bottom = (v + box[i % 2] for i, v in enumerate(lit))
    if not (68 <= left <= 74 and 104 <= right <= 110
            and 194 <= top <= 201 and 611 <= bottom <= 618):
        raise AssertionError(f"Copy gradient lost projection or clipping: {lit}")
    def peak(y):
        return diff.crop((82, y, 96, y + 8)).convert("L").getextrema()[1]
    if not (peak(402) > peak(220) > 3 and peak(402) > peak(584) > 3):
        raise AssertionError("Copy highlight must taper towards the ends of a tall selection")

    word, line = state("word"), state("line")
    if not selected(word, 70, 196) or selected(word, 95, 196) or selected(word, 51, 196):
        raise AssertionError("Double click must select only the word")
    if not all(selected(line, x, 210) for x in (14, 240, 1264)) or selected(line, 250, 224):
        raise AssertionError("Triple click must highlight the logical line")
    drag, square, shine = state("drag"), state("square"), state("shine")
    for im in (drag, square):
        if [y for y in range(165, 288) if selected(im, 400, y)] != list(range(196, 252)):
            raise AssertionError("Selection has gaps or moved during reverse drag")
        if not selected(im, 116, 264) or selected(im, 170, 264):
            raise AssertionError("Wrong selection endpoint")
    if selected(drag, 61, 196) or not selected(square, 61, 196):
        raise AssertionError("Missing round or square corner")
    def span(y):
        values = [shine.getpixel((x, y))[1] for x in range(220, 1260)]
        return max(values) - min(values)
    if span(225) < 8 or span(191) > 2 or span(259) > 2:
        raise AssertionError("Copy highlight missing or escaped the selection")
    rect = state("rectangle")
    for y in range(196, 266, 14):
        if rect.getpixel((70, y))[1] < 135 or rect.getpixel((95, y))[1] > 65:
            raise AssertionError("Rectangle should cover the same four columns in each row")
    if not selected(state("all"), 640, 654) or not selected(state("autoscroll"), 640, 120):
        raise AssertionError("Select all or edge scrolling lost its highlight")
    for suffix in ("", "-options", "-inverse", "-zh"):
        with Image.open(directory / f"settings-selection{suffix}.png") as img:
            im = img.convert("RGB").resize(SETTINGS_SIZE)
        for box in ((244, 268, 325, 291), (255, 310, 414, 331), (244, 350, 330, 370),
                    (244, 385, 343, 407), (244, 422, 315, 438), (244, 460, 320, 478),
                    (244, 495, 327, 517)):
            low, high = im.crop(box).convert("L").getextrema()
            if high - low < 50:
                raise AssertionError(f"Missing selection setting in {box} for {suffix}")
        if suffix == "-options":
            for y in (434, 462, 490):
                low, high = im.crop((548, y-8, 620, y+8)).convert("L").getextrema()
                if high - low < 60:
                    raise AssertionError("Missing color source")
        if suffix in ("", "-inverse"):
            for y, on in ((360, bool(suffix)), (396, not suffix), (504, not suffix)):
                r, g, b = im.getpixel((680, y))
                if (b - g > 50 and b - r > 30) != on:
                    raise AssertionError(f"Wrong selection switch at {y}")
            if (im.getpixel((345, 315))[1] < 150) != bool(suffix):
                raise AssertionError("Selection preview must honor foreground and background")


def palette_values(directory, *, fields_only=False):
    '''Compare prompts, text insertion points and the single action row to AppKit.'''
    def frame(name, reference=False):
        with Image.open((BASELINES if reference else directory) / f"{name}.png") as shot:
            return (srgb_reference(shot) if reference else shot.convert("RGB")).resize((1280, 800))

    def box(image, area, predicate):
        x0, y0, x1, y1 = area
        pixels = image.load()
        ink = [(x, y) for y in range(y0, y1) for x in range(x0, x1)
               if predicate(*pixels[x, y][:3])]
        if not ink:
            return None
        xs, ys = zip(*ink)
        return min(xs), min(ys), max(xs), max(ys)

    def row(image):
        return box(image, (478, 133, 803, 194),
                   lambda r, g, b: b-r > 48 and b-g > 48 and b > 130)

    def prompt(image):
        return box(image, (498, 140, 781, 188), lambda r, g, b: g < 167)

    def caret(image):
        return box(image, (525, 102, 790, 123), lambda r, g, b: b-g > 53 and g > 72)

    action = row(frame("palette-rename-pane", True))
    assert action
    for name in ("palette-rename-session", "palette-rename-pane", "palette-font-size-empty",
                 "palette-font-size-invalid"):
        ref, win = frame(name, True), frame(name)
        checks = [(caret, 3), (row, 0)] if row(ref) else [(caret, 3), (prompt, 4)]
        for metric, tolerance in checks:
            a, b = metric(ref), metric(win)
            if not a or not b or any(abs(x-y) > tolerance for x, y in zip(a, b)):
                raise AssertionError(f"{name} {metric.__name__} expected {a}, got {b}")
    if fields_only:
        return
    for name in VALUE_PAGES:
        image = frame("value-" + name)
        if name in ("limit", "marked"):
            if row(image) is not None:
                raise AssertionError(f"Unexpected action during {name}")
        elif row(image) != action:
            raise AssertionError(f"Action row for {name} differs from {action}")
    dark = frame("value-limit")
    if dark.getpixel((505, 142))[1] > 65 or not box(dark, (520, 152, 760, 173), lambda r, g, b: g > 108):
        raise AssertionError("Missing dark mode title validation hint")
    marked = frame("value-marked")
    if sum(marked.getpixel((x, 121))[1] < 160 for x in range(601, 629)) < 20:
        raise AssertionError("Missing marked range underline")


def agent_installation(directory):
    """The delayed fixture never writes to real agents. Check the progress and installed views."""
    def settings(name):
        with Image.open(directory / f"agents-{name}.png") as im:
            if abs(im.width * SETTINGS_SIZE[1] / SETTINGS_SIZE[0] - im.height) > 1:
                raise AssertionError("Agent installation must open the Settings window")
            return im.convert("RGB").resize(SETTINGS_SIZE)

    waiting = settings("installing")
    agent_logo_strip(waiting)
    if waiting.crop((630, 130, 650, 150)).getchannel("G").getextrema()[0] > 185:
        raise AssertionError("Missing installation progress indicator")
    if waiting.getpixel((682, 140))[0] < 230 or waiting.getpixel((704, 140))[0] > 220:
        raise AssertionError("Integration should remain off while waiting for the server")
    for name in ("installed", "installed-dark-zh"):
        shot = settings(name)
        agent_logo_strip(shot)
        r, g, b = shot.getpixel((682, 140))
        if b - r < 55 or min(shot.getpixel((704, 140))) < 230:
            raise AssertionError("Agent integration toggle did not reflect the server reply")
        if (shot.getpixel((233, 49))[0] < 80) != name.endswith("-zh"):
            raise AssertionError("Agent settings did not follow appearance")
        for area in ((245, 169, 314, 195), (561, 168, 711, 195), (244, 233, 399, 263)):
            low, high = shot.crop(area).getchannel("G").getextrema()
            if high - low < 50:
                raise AssertionError(f"Missing installed agent detail at {area}")


def web_commands(directory):
    """Check row visibility, the active result and both Integrations destinations."""
    for step in WEB_COMMANDS:
        with Image.open(directory / f"web-cmd-{step}.png") as shot:
            is_settings = step in ("fallback", "settings-zh")
            extent = (740, 572) if is_settings else (1280, 800)
            if abs(shot.width / shot.height - extent[0] / extent[1]) > 0.01:
                raise AssertionError(f"Unexpected Web Shell window size in {step}")
            frame = shot.convert("RGB").resize(extent)
        dark = step.endswith("-zh") or step == "refreshed"
        if (frame.getpixel((30, 390))[0] < 100) != dark:
            raise AssertionError(f"Incorrect appearance in {step}")
        if is_settings:
            if frame.getpixel((26, 26))[0] < 230:
                raise AssertionError(f"Missing Settings close control in {step}")
            if dark:
                # The enabled section is scrolled to the top with the switch on.
                red, _, blue = frame.getpixel((679, 135))
                if blue - red < 140:
                    raise AssertionError("Web Shell switch is missing or disabled")
                boxes = [(244, 73, 420, 96), (251, 184, 585, 208), (247, 224, 537, 249)]
            else:
                # Jumping to the shorter disabled card bottom-aligns the
                # document. Check the Web Shell title, description and switch.
                boxes = [(240, 247, 370, 270), (243, 289, 610, 337)]
                if frame.getpixel((680, 310))[1] < 249 or frame.getpixel((704, 310))[1] > 215:
                    raise AssertionError("Missing disabled Web Shell switch after fallback")
            for box in boxes:
                low, high = frame.crop(box).getchannel("G").getextrema()
                if high - low < 75:
                    raise AssertionError(f"Missing Web Shell setting in {step} at {box}")
            continue
        enabled = not step.startswith("off")
        highlight = []
        for i, y in enumerate((155, 186, 215, 245, 274, 305)):
            red, _, blue = frame.getpixel((780, y + 10))
            if blue - red > 48:
                highlight.append(i)
            low, high = frame.crop((488, y, 709, y + 20)).getchannel("G").getextrema()
            if i < 3 and high - low < 75:
                raise AssertionError(f"Missing Web Shell command {i} in {step}")
            if i == 5 and (high - low > 80) != enabled:
                raise AssertionError(f"Wrong number of results in {step}")
        if highlight != ([2] if step == "refreshed" else [0]):
            raise AssertionError(f"Wrong Web Shell selection in {step}: {highlight}")


def theme_imports(directory):
    """Check real painted checkmarks, import results and both modal hosts."""
    import runpy
    settings = {}
    for step in SCHEME_STEPS:
        in_settings = step in ("file", "file-ready", "file-loading") or step.startswith(("editor-", "invalid-zh"))
        extent = SETTINGS_SIZE if in_settings else (1280, 800)
        with Image.open(directory / f"scheme-{step}.png") as shot:
            if abs(shot.width / shot.height - extent[0] / extent[1]) > 0.01:
                raise AssertionError(f"Unexpected {step} window size {shot.size}")
            frame = shot.convert("RGB").resize(extent)
        if in_settings:
            settings[step] = frame
        schemes = ("auto", "dark", "light")
        if step in schemes:
            marks = []
            for name, y in zip(schemes, (155, 186, 215)):
                low, high = frame.crop((776, y, 791, y+20)).getchannel("G").getextrema()
                if high - low > 55:
                    marks.append(name)
            if marks != [step]:
                raise AssertionError(f"Incorrect color scheme indicator for {step}: {marks}")
        if step in ("no-config", "migrate", "file-command"):
            if (frame.getpixel((780, 165))[1] < 160) != (step != "no-config"):
                raise AssertionError(f"Incorrect theme command visibility for {step}")
        colors = {
            "migrated": ((235, 330), (15, 36, 53)),
            "replaced": ((235, 330), (21, 45, 41)),
            "inline": ((235, 330), (250, 248, 238)),
            "file": ((175, 290), (245, 247, 250)),
            "invalid": ((536, 505), (250, 252, 251)),
            "invalid-zh": ((312, 384), (39, 57, 74)),
        }
        if step in colors:
            position, expected = colors[step]
            if max(abs(a-b) for a, b in zip(frame.getpixel(position), expected)) > 6:
                raise AssertionError(f"Wrong imported color or missing button in {step}")
        if step in ("invalid", "invalid-zh"):
            box = (239, 278, 502, 353) if step == "invalid-zh" else (510, 385, 770, 471)
            low, high = frame.crop(box).getchannel("G").getextrema()
            if high - low < 95:
                raise AssertionError(f"Missing import error text for {step}")


    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_theme_alert_button"](settings)
    scenarios["windows_theme_picker_focus"](settings)
    ready, loading = settings["file-ready"], settings["file-loading"]
    delta = ImageChops.difference(ready, loading).convert("L")
    if sum(delta.crop((620, 427, 642, 451)).histogram()[10:]) < 40:
        raise AssertionError("Missing import progress indicator")
    if sum(delta.crop((240, 418, 615, 459)).histogram()[12:]) > 25:
        raise AssertionError("Theme import description moved while loading")

    def ink_bounds(image, box):
        crop = image.crop(box).convert("L")
        bg = max(range(256), key=crop.histogram().__getitem__)
        mask = crop.point(lambda v: 255 if abs(v - bg) > 30 else 0)
        bounds = mask.getbbox()
        if not bounds:
            raise AssertionError(f"No visible text in {box}")
        return bounds

    label = (652, 432, 705, 447)
    if any(abs(a - b) > 2 for a, b in zip(ink_bounds(ready, label), ink_bounds(loading, label))):
        raise AssertionError("Import label changed position or width while disabled")
    standard, extended = settings["editor-standard"], settings["editor-extended"]
    for box in ((90, 293, 238, 315), (90, 403, 238, 425)):
        if ink_bounds(standard, box)[2] < 65:
            raise AssertionError("Missing ANSI group heading")
    for box in ((92, 278, 482, 296), (92, 337, 482, 355)):
        if ink_bounds(extended, box)[2] < 180:
            raise AssertionError("Missing extended palette description")
    if standard.getpixel((350, 55))[0] > 90 or extended.getpixel((350, 55))[0] < 180:
        raise AssertionError("Turning off preview did not restore the light workspace appearance")
    invalid = settings["editor-invalid"]
    warning = invalid.crop((230, 518, 485, 550))
    if sum(r > 190 and g < 125 and b < 125 for r, g, b in warning.getdata()) < 20:
        raise AssertionError("Missing hex validation message")
    if invalid.getpixel((573, 529))[0] - extended.getpixel((573, 529))[0] < 65:
        raise AssertionError("Save & Apply did not dim on invalid input")
    if ink_bounds(settings["editor-last"], (602, 481, 647, 502))[2] < 27:
        raise AssertionError("Last extended color did not scroll into view")


def permission_window(directory):
    """Check actual titlebar colors and the offline, connected and reconnected forms."""
    def frame(step):
        with Image.open(directory / f"permissions-{step}.png") as shot:
            extent = (1280, 800) if step in ("command", "badge") else (560, 460)
            if abs(shot.width * extent[1] / extent[0] - shot.height) > 1:
                raise AssertionError(f"{step} wrong permissions window proportions {shot.size}")
            return shot.convert("RGB").resize(extent)

    for step in PERMISSION_STEPS:
        shot = frame(step)
        if step in ("command", "badge"):
            continue
        dark = step in ("dark-zh", "disconnected", "reconnected")
        if (shot.getpixel((15, 260))[0] < 100) != dark:
            raise AssertionError(f"{step} did not follow the workspace appearance")
        disabled = (48, 52, 58) if dark else LIGHT_MUTED
        close = {"inactive": disabled, "pressed": (212, 54, 57)}.get(step, (255, 92, 96))
        for x, expected in ((24, close), (43, disabled), (66, disabled)):
            if max(abs(a - b) for a, b in zip(shot.getpixel((x, 20)), expected)) > 7:
                raise AssertionError(f"{step} unexpected control at x={x}")
        if (shot.crop((17, 17, 23, 23)).getchannel("G").getextrema()[0] < 30) != (step in ("hover", "pressed", "refocused")):
            raise AssertionError(f"{step} incorrect permissions close symbol")
        low, high = shot.crop((390, 86, 528, 118)).getchannel("G").getextrema()
        if (high - low > 90) != (step in ("offline", "disconnected")):
            raise AssertionError(f"{step} incorrect manual settings fallback")
        for box in ((175, 9, 385, 30), (20, 51, 200, 78), (32, 85, 330, 116)):
            low, high = shot.crop(box).getchannel("G").getextrema()
            if high - low < 40:
                raise AssertionError(f"{step} missing permissions label in {box}")
    crop = (20, 48, 540, 135)
    if ImageChops.difference(frame("dark-zh").crop(crop), frame("reconnected").crop(crop)).getbbox():
        raise AssertionError("Permission report did not recover after the local server restarted")


def onboarding_pages(directory):
    """Verify tab previews, the default selection, the two migration routes and titlebar insets."""
    import runpy
    def frame(step):
        with Image.open(directory / f"onboarding-{step}.png") as image:
            return image.convert("RGB")

    light, dark = frame("appearance"), frame("appearance-dark")
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_guide_back_button"](
        frame("integrations"), frame("back-held"), frame("back-corner"))
    scenarios["windows_theme_scrollbar"](
        frame("theme-grip"), frame("theme-end"), compact=True)
    # Lavender starts centered in the light row. The factory dark theme
    # reveals both group headings and the divider after its first card.
    for image, x in ((light, 420), (dark, 420), (dark, 553)):
        lo, hi = image.crop((x, 592, x + 84, 608)).convert("L").getextrema()
        if hi - lo < 60:
            raise AssertionError(f"Missing compact theme group heading at x={x}")
    # Sample inside the vertical rule, away from its rounded endpoints.
    divider = [dark.crop((541, y, 547, y + 1)).getchannel("G").getextrema()
               for y in (634, 650, 666)]
    if any(high - low < 12 for low, high in divider):
        raise AssertionError("Missing divider after the factory theme")
    if not any(b - g > 50 for r, g, b in light.crop((582, 632, 589, 664)).getdata()):
        raise AssertionError("The selected onboarding theme is no longer centered")
    for im in (light, dark):
        if im.getpixel((396, 510)) != im.getpixel((322, 300)):
            raise AssertionError("Tab wallpaper overflowed the appearance card")
        if any(im.getpixel((x, 510))[2] < 100 for x in (421, 578, 730)):
            raise AssertionError("Missing tab preview wallpaper")
    if light.getpixel((322, 300))[0] < 210 or dark.getpixel((322, 300))[0] > 50:
        raise AssertionError("Color scheme did not change immediately")
    if any(max(pixel) > 120 for pixel in frame("right").crop((81, 12, 92, 34)).getdata()):
        raise AssertionError("Onboarding title overlaps left-hand window controls")
    unselected, chosen, skipped = map(frame, ("migration", "codex", "skip"))
    tile = (498, 407, 570, 456)
    held, away = frame("agent-held"), frame("agent-out")
    if ImageChops.difference(unselected, away).crop(tile).getbbox():
        raise AssertionError("The agent stayed dim after dragging off its card")
    if ImageChops.difference(unselected, held).crop(tile).convert("L").getextrema()[1] < 40:
        raise AssertionError("The agent did not dim while pressed")
    if (directory / "onboarding-crossfade.png").exists():
        # These bands are clear on the opposite page. Both titles should be
        # partially visible in the same frame, while the pane title stays put.
        mixed, welcome = frame("crossfade"), frame("welcome")
        for settled, box in ((light, (421, 193, 850, 235)), (welcome, (478, 424, 797, 466))):
            def contrast(image):
                low, high = image.crop(box).convert("L").getextrema()
                return high - low
            if not 0.2 < contrast(mixed) / max(1, contrast(settled)) < 0.85:
                raise AssertionError(f"Missing partial onboarding title at {box}")
        if ImageChops.difference(mixed, welcome).crop((15, 54, 282, 79)).getbbox():
            raise AssertionError("The guide header should not participate in the crossfade")
    if unselected.getpixel((618, 642))[1] - chosen.getpixel((618, 642))[1] < 65:
        raise AssertionError("Continue should be disabled until a migration choice is made")
    for x in (490, 798):
        if not ImageChops.difference(chosen, skipped).crop((x, 396, x+91, 466)).getbbox():
            raise AssertionError("Migration highlight did not move")
    for first, second in (("integrations", "offline"), ("missing", "applied"), ("done", "retained")):
        if not ImageChops.difference(frame(first), frame(second)).crop((400, 300, 880, 690)).getbbox():
            raise AssertionError(f"Missing onboarding transition {first} to {second}")


def shortcut_pages(directory):
    """Check the shortcut subpage separately from the Settings shortcut editor."""
    def frame(name):
        with Image.open(directory / f"{name}.png") as image:
            return image.convert("RGB").resize((1280, 800))

    def selection(image):
        pixels = image.load()
        def accent(x, y):
            r, g, b = pixels[x, y]
            return b - max(r, g) > 54 and b > 138
        ys = [y for y in range(132, 560) if accent(660, y) and accent(608, y)
              and sum(accent(x, y) for x in range(481, 799, 3)) > 66]
        if not ys:
            return None
        return min(ys), max(ys)

    page = frame("palette-shortcut-page")
    with Image.open(BASELINES / "palette-shortcut-page.png") as reference:
        mac = srgb_reference(reference).resize((1280, 800))
    if selected_row(page) != selected_row(mac):
        raise AssertionError("The first shortcut row moved relative to the macOS reference")
    for box in ((487, 133, 551, 150), (487, 280, 527, 296), (487, 302, 641, 323)):
        def ink_y(image):
            ys = [y for y in range(box[1], box[3]) if
                  image.crop((box[0], y, box[2], y+1)).convert("L").getextrema()[0] < 168]
            return (ys[0] + ys[-1]) / 2
        if abs(ink_y(page) - ink_y(mac)) > 2:
            raise AssertionError(f"Shortcut section alignment differs in {box}")

    expected = {"direct": 180, "return": 152, "end": 530, "hover": 208, "selected": 152,
                "ime": 152, "empty": None, "invalid": 172, "custom": 152,
                "reset": 180, "cancel": 210, "zh": 152, "zh-record": 172}
    for name in BINDING_PAGES:
        image = frame("binding-" + name)
        top = expected[name]
        actual = selection(image)
        if top is None:
            if actual or image.crop((527, 146, 752, 179)).convert("L").getextrema()[0] > 166:
                raise AssertionError("Shortcut search did not show the empty state")
        elif not actual or abs(actual[0]-top)>1 or abs(actual[1]-top-27)>1:
            raise AssertionError(f"Invalid shortcut highlight in {name}: {actual}")
        if name in ("selected", "custom"):
            width = sum(b-r > 16 and b-g > 24 for r, g, b in
                        (image.getpixel((x, 105)) for x in range(580, 792)))
            if (name == "selected" and width < 49) or (name == "custom" and width > 3):
                raise AssertionError(f"{name} has the wrong search selection")
        if name in ("ime", "empty"):
            underline = sum(image.crop((604, 121, 633, 122)).convert("L").histogram()[:160])
            if (underline > 19) != (name == "ime"):
                raise AssertionError(f"Marked text underline incorrect for {name}")
        if name.startswith("zh") and image.getpixel((501, 131))[1] > 80:
            raise AssertionError(f"{name} should be in dark mode")
    if selection(frame("shortcut-recording")) != selection(frame("binding-direct")):
        raise AssertionError("Search and Ctrl+Enter should have the same recording rows")
    conflict = frame("shortcut-conflict")
    if sum(1 for r,g,b in (conflict.getpixel((x,y)) for x in range(703,783) for y in range(156,182)) if b-max(r,g)>50) < 750:
        raise AssertionError("Missing shortcut replacement confirmation")


def palette_close_frames(directory):
    """Compare each open list with the same native window 30 ms into its 150 ms exit."""
    def frame(name):
        with Image.open(directory / f"{name}.png") as image:
            return image.convert("RGB").resize((1280, 800))

    def dark(image, bounds):
        return sum(image.crop(bounds).convert("L").histogram()[:176])

    def accent(image):
        pixels = image.load()

        def purple(x, y):
            r, g, b = pixels[x, y]
            return b > max(r, g) + 28 and r < 192

        ys = [y for y in range(134, 790) if purple(722, y) and purple(753, y)]
        if not ys:
            raise AssertionError("The selected row disappeared from the scrolled list")
        mid = ys[len(ys)//2]
        xs = [x for x in range(468, 814) if purple(x, mid)]
        return min(xs), min(ys), max(xs), max(ys), pixels[722, mid][1]

    # The palette scales around the top of the window. The selected
    # result must stay just inside the clipping edge throughout the lift.
    for name, scale in (("30", .98617), ("75", .99369), ("open", 1.)):
        im = frame("fade-root-" + name)
        ys = [y for y in range(460, 590) if all(
            im.getpixel((x,y))[2] - im.getpixel((x,y))[1] > 16 for x in (722, 753))]
        if not ys or abs(ys[-1] / scale - 553) > 2 or abs(len(ys) / scale - 28) > 2:
            raise AssertionError(f"Palette last row clipped or displaced at {name}: {ys}")

    for name in FADE_PAGES:
        opened = frame("fade-" + name + "-open")
        closing = frame("fade-" + name + "-close")
        if name == "query":
            # The suffix is a line of lowercase i's. The blank strip under
            # the dots disappears if the field jumps back to its W prefix.
            for shot in (opened, closing):
                ink = [dark(shot, (536, y, 776, y+1)) for y in range(108, 117)]
                if min(ink[:4]) > 55 or max(ink[4:]) < 75:
                    raise AssertionError("The long query moved horizontally during dismissal")
            continue
        x, y, r, end, green = accent(opened)
        a, b, c, last, faded = accent(closing)
        if not (x == 481 and r == 798 and 508 <= y <= 532 and 550 <= end <= 558
                and 0 < a-x <= 2 and 0 < r-c <= 2 and 0 <= y-b <= 5 and 0 <= end-last <= 5
                and 33 <= faded-green <= 48):
            raise AssertionError(f"{name} exit jumped or lost its opacity/scale: {accent(opened)} -> {accent(closing)}")
        if dark(closing, (488, 612, 794, 778)) > 4:
            raise AssertionError(f"{name} results overflow the closing panel")


def host_query_fields(directory):
    for name in HOST_FIELDS:
        with Image.open(directory / f"host-field-{name}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800))
        if name in ("selected", "address"):
            width = sum(b-r > 16 and b-g > 24 for r, g, b in
                        (image.getpixel((x, 105)) for x in range(585, 790)))
            if abs(width - (9 if name == "selected" else 36)) > 4:
                raise AssertionError(f"Incorrect host text selection in {name}: {width}")
        if name in ("ime", "empty"):
            underline = sum(image.crop((653, 121, 679, 122)).convert("L").histogram()[:160])
            if (underline > 22) != (name == "ime"):
                raise AssertionError(f"Unexpected composition underline in {name}")
        if name == "empty":
            if sum(image.crop((540, 147, 740, 179)).convert("L").histogram()[:165]) < 90:
                raise AssertionError("The empty host filter needs feedback")
            continue
        expected = (156, 183) if name == "press" else (136, 177)
        _, y, _, bottom = selected_row(image, 210)
        if (y, bottom) != expected:
            raise AssertionError(f"Unexpected host result in {name}: {(y, bottom)}")


def picker_pages(directory):
    """Pin the selected row to the reference, including long lists with scrolling insets."""
    def selection(image):
        pixels = image.load()
        def accent(x, y):
            r, g, b = pixels[x, y]
            return b > max(r, g) + 50 and b > 140
        ys = [y for y in range(131, 560) if accent(500, y) and accent(745, y)]
        if not ys:
            return None
        xs = [x for x in range(466, 814) if accent(x, ys[0] + 5)]
        return min(xs), ys[0], max(xs), ys[-1]

    def check_row(name, top=None, paired=False):
        with Image.open(directory / f"{name}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800))
        actual = selection(image)
        if paired:
            with Image.open(BASELINES / f"{name}.png") as reference:
                expected = selection(srgb_reference(reference).resize((1280, 800)))
            assert expected is not None
        else:
            expected = None if top is None else (481, top, 798, top + 27)
        if (actual is None) != (expected is None) or (
                actual and any(abs(x-y) > 1 for x, y in zip(actual, expected))):
            raise AssertionError(f"{name} selection {actual} differs from {expected}")
        if name in ("picker-current", "picker-sound", "picker-theme-filter", "palette-theme-page"):
            y = actual[1]
            if sum(image.crop((774, y, 794, y+28)).convert("L").histogram()[205:]) < 10:
                raise AssertionError(f"{name} selected row lost its checkmark")
        if name.endswith("-empty"):
            if image.crop((535, 150, 745, 179)).convert("L").getextrema()[0] > 171:
                raise AssertionError(f"{name} lost its empty message")

    for name in ("palette-go-to-directory", "palette-status-page", "palette-theme-page", "theme-page-dark"):
        check_row(name, paired=True)
    for name, top in {"current": 166, "folder-end": 530, "folder-ime": 156, "folder-empty": None,
                      "sound": 166, "sound-parent": 286, "theme-filter": 136,
                      "theme-empty": None, "theme-end": 530, "theme-saved": 530}.items():
        check_row("picker-" + name, top)


def metric_pages(directory):
    '''The highlighted result, checked preset and IME field have separate lifetimes.'''
    def frame(name):
        with Image.open(directory / f"{name}.png") as image:
            return image.convert("RGB").resize((1280, 800))

    def count(image, rect, limit=167):
        return sum(image.convert("L").crop(rect).histogram()[:limit])

    def selection(image):
        pixels = image.load()
        points = [(x, y) for y in range(132, 259) for x in range(477, 802)
                  if pixels[x, y][2] - max(pixels[x, y][:2]) > 55 and pixels[x, y][2] > 140]
        if not points:
            return None
        x, y = zip(*points)
        return min(x), min(y), max(x), max(y)

    with Image.open(BASELINES / "palette-blink.png") as mac:
        ref = srgb_reference(mac).resize((1280, 800))
    first = selection(ref)
    if first != selection(frame("palette-blink")) or not first:
        raise AssertionError("The cursor blink page should open with the first row selected")
    for name in METRIC_PAGES:
        image = frame("metric-" + name)
        offset = {"wrap": 90, "hover": 60}.get(name, 0)
        wanted = None if name == "invalid" else (first[0], first[1]+offset, first[2], first[3]+offset)
        if selection(image) != wanted:
            raise AssertionError(f"Unexpected selected row for {name}: {selection(image)}")
        if name in ("wrap", "hover") and count(image, (775, 142, 792, 158)) < 16:
            raise AssertionError(f"Off lost its checkmark during {name}")
        if name == "invalid":
            for top in (153, 171):
                if count(image, (501, top, 779, top+15)) < 140:
                    raise AssertionError("Missing line of the blink interval validation message")
            for left in (481, 780):
                if count(image, (left, 148, left+18, 193)) > 8:
                    raise AssertionError("The validation text runs into the horizontal inset")
        if name in ("dark", "ime", "filter", "padding", "spacing") and image.getpixel((505, 131))[1] > 80:
            raise AssertionError(f"Lost dark appearance in {name}")
    if count(frame("metric-filter"), (737, 140, 791, 160), 82) < 50:
        raise AssertionError("Filtered preset lost its interval")
    with Image.open(directory / "grid-inset-background.png") as shot:
        grid = shot.convert("RGB").resize((1280, 800))
        if selection(grid):
            raise AssertionError("A preference page remained open above the new tab")


def outside_input(directory):
    frames = {}
    for name in OUTSIDE:
        with Image.open(directory / f"outside-{name}.png") as shot:
            frames[name] = shot.convert("RGB").resize((1280, 800))

    def ink(name, rect):
        return sum(frames[name].convert('L').crop(rect).histogram()[:175])

    if ink("inside", (510, 145, 750, 231)) < 1000:
        raise AssertionError("Non-primary clicks inside the query dismissed the palette")
    for name, y in (("inside", 91), ("selected", 123), ("context", 123),
                    ("confirm", 123), ("rename", 187)):
        frame = frames[name]
        levels = {row: frame.getpixel((185, row))[1] for row in (91, 123, 187)}
        if levels[y] - max(value for row, value in levels.items() if row != y) < 5:
            raise AssertionError(f"Wrong tab after {name} press: {levels}")
        dimmed = frame.getpixel((1100, 310))[1] < 232
        if dimmed != (name == "inside") or ink(name, (250, 45, 412, 61)) < 210:
            raise AssertionError(f"Unexpected dimming or missing PTY after {name}")
    for name, minimum in (("context", 400), ("confirm", 180)):
        if ink(name, (134, 195, 380, 240)) < minimum:
            raise AssertionError(f"Expected {name} on the background tab")
    if ink("rename", (427, 44, 498, 59)) < 112:
        raise AssertionError("The new terminal did not repaint while the session rename was pending")
    if ink("rename", (44, 52, 63, 66)) > 10 or ink("selected", (44, 52, 63, 66)) < 20:
        raise AssertionError("The old session label did not shorten on outside press")


def tab_input(directory):
    frames = {}
    for name in TAB_INPUT:
        with Image.open(directory / f"tab-input-{name}.png") as shot:
            frames[name] = srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)

    import runpy
    runpy.run_path(str(SCENARIOS))["windows_tab_context_click"](frames)

    def ink(name, x, y, dark=False):
        area = frames[name].crop((x-14, y-6, x+14, y+6)).getchannel("G")
        return sum(area.histogram()[70:] if dark else area.histogram()[:154])

    # The full set of matches stays in place under a held pointer. A
    # release on its own row moves the selection from row three to one.
    for name, selected, other in (("filtered-held", 155, 91), ("filtered-click", 91, 155)):
        green = frames[name].getchannel("G")
        if green.getpixel((140, selected)) - green.getpixel((140, other)) < 20:
            raise AssertionError(f"Filtered sidebar selected the wrong row in {name}")
        for y in range(91, 412, 32):
            if sum(green.crop((15, y-8, 38, y+8)).histogram()[60:]) < 50:
                raise AssertionError(f"Filtered tab lifted out of its row at {y}")
    for name, rows in (("activity-session", (91, 123)), ("activity-priority", (98, 144))):
        green = frames[name].getchannel("G")
        for y in rows:
            if sum(green.crop((15, y-8, 38, y+8)).histogram()[60:]) < 50:
                raise AssertionError(f"Activity tab lifted out of its row in {name}")
        if ImageChops.difference(frames[name], frames["filtered-held"]).crop((250, 44, 403, 62)).getbbox():
            raise AssertionError(f"Outside release replaced the terminal in {name}")

    # Short presses produce no hints. In an 11-tab session only the first
    # eight and the last accept a number. Hovering the third swaps its badge.
    for name in ("tap", "above", "last", "hover"):
        shown = {i for i in range(11) if ink(name, 247+89*i, 23) >= 58}
        expected = set() if name == "tap" else set(range(8)) | {10}
        if name == "hover":
            expected.remove(2)
        if shown != expected:
            raise AssertionError(f"Unexpected shortcut badges in {name}: {shown}")
    for name, x, y in (("left", 204, 91), ("right", 1243, 80)):
        shown = {i for i in range(13) if ink(name, x, y+32*i, name=="left") >= 64}
        if shown != set(range(8)) | {10}:
            raise AssertionError(f"Wrong active session hints in {name}: {shown}")
    for name, selected in (("above", 222), ("last", 1110)):
        if frames[name].getpixel((selected, 13))[1] < 243:
            raise AssertionError(f"Missing selected capsule in {name}")
    # The third capsule must retain both its close glyph and selection
    # when the pointer sits on the first pixel shared with the fourth.
    def close_glyph(x):
        area = frames["edge"].crop((x-5, 18, x+5, 28)).getchannel("G")
        return sum(area.histogram()[:154])

    if close_glyph(433) < 8 or close_glyph(522) > 5:
        raise AssertionError("The shared edge showed Close on the wrong tab")
    if frames["edge"].getpixel((400, 13))[1] < 243 or frames["edge"].getpixel((489, 13))[1] >= 243:
        raise AssertionError("Clicking the shared edge moved the selected capsule")
    if (ink("edge-cancelled", 425, 83) != ink("edge", 425, 83)
            or frames["edge-cancelled"].getpixel((400, 13))[1] < 243):
        raise AssertionError("Cancelled middle press changed the selection or opened a close prompt")
    if ink("edge-confirm", 425, 83) <= ink("edge", 425, 83):
        raise AssertionError("Missing busy tab confirmation after shared edge release")
    # CloseConfirmation.tabClose anchors the question to the trailing
    # close control. Check the pointer as well as the title after release.
    if ink("pressed", 212, 513, True) or ink("confirm", 212, 513, True) < 42:
        raise AssertionError("Busy-tab confirmation must appear on middle release only")
    pointer = frames["confirm"].getchannel("G")
    if pointer.getpixel((212, 491)) - max(pointer.getpixel((x, 491)) for x in (200, 225)) < 12:
        raise AssertionError("Busy-tab confirmation should point to the tab close button")
    if any(ink("right-cancelled", 1068, y) < 65 for y in (464, 496)):
        raise AssertionError("Lost capture removed a background tab before the next press")
    match = frames["find-cancelled"].crop((116, 78, 144, 92))
    warm = ImageChops.subtract(match.getchannel("R"), match.getchannel("B"))
    # The counter now uses tabular digits. Check the word and the numeric
    # tail separately instead of sampling across the space after "Match".
    if (ink("find-cancelled", 936, 100) < 40
            or ink("find-cancelled", 1147, 100) < 55 or ink("find-cancelled", 1181, 100) < 28
            or sum(warm.histogram()[60:]) < 100):
        raise AssertionError("Cancelling a tab press hid Find, its count or the terminal match")
    for name, y in (("right-cancelled", 144), ("closed", 144), ("retained", 208)):
        if frames[name].getpixel((1170, y))[1] < 245 or frames[name].getpixel((168, 45))[1] > 135:
            raise AssertionError(f"Selected tab or its terminal cursor moved after {name}")


def strip_scroll(directory):
    frames = {}
    for name in STRIP_SCROLL:
        with Image.open(directory / f"strip-scroll-{name}.png") as shot:
            frames[name] = srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS).getchannel("G")

    def sample(name, x, y):
        return frames[name].getpixel((x, y))

    # First and last capsule stay legible at the outer document inset. A
    # clipped tab fades only where more content can be revealed.
    if sample("top-start", 215, 13) < 243 or sample("top-narrow", 215, 13) > 241:
        raise AssertionError("Session title failed to reserve space ahead of the selected tab")
    if sample("top-end", 1154, 13) < 246 or sample("top-committed", 1154, 13) >= 246:
        raise AssertionError("The trailing fade should clear at the final tab only")
    for name in ("top-end", "top-wheel", "top-committed"):
        if sample(name, 179, 13) - sample(name, 193, 13) < 4:
            raise AssertionError(f"Missing leading edge fade in {name}")
    for name in ("top-start", "top-wheel"):
        if sample(name, 1164, 13) - sample(name, 1148, 13) < 4:
            raise AssertionError(f"Missing trailing edge fade in {name}")

    # Holding tab 31 selects it in place. Only the release brings the
    # trailing edge into alignment and uncovers the next seven tabs.
    for name, at_end in (("top-held", False), ("top-released", True)):
        if (sample(name, 1139, 13) >= 245) != at_end:
            raise AssertionError(f"Wrong trailing selection in {name}")
    # Compare the portion away from both the pointer and the edge mask.
    # Wheel input via the caption inset should move exactly as far as the row.
    from PIL import ImageChops
    def changed(a, b, box):
        delta = ImageChops.difference(frames[a].crop(box), frames[b].crop(box))
        return sum(delta.histogram()[15:])
    # Tab 27 is four 65 pt steps back from the last revealed tab.
    close = (878, 14, 896, 32)
    if frames["top-close-title"].crop(close).getextrema()[0] > 175:
        raise AssertionError("Missing narrow tab close glyph")
    for name in ("top-close-renamed", "top-close-muted", "top-close-waiting"):
        if changed("top-close-title", name, close) > 2:
            raise AssertionError(f"Content underneath Close in {name}")
    for name in ("top-close-before", "top-mute-restored"):
        if changed("top-close-title", name, close) < 12:
            raise AssertionError(f"Close did not replace {name}")
    if changed("top-close-before", "top-close-restored", (837, 9, 900, 37)) > 2:
        raise AssertionError("Tab did not return to its initial state after hover")
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_strip_magnification"](frames)
    if changed("top-wheel", "top-caption-wheel", (545, 9, 1100, 37)) > 20:
        raise AssertionError("Caption wheel and tab wheel have different offsets")
    if changed("side-held", "side-released", (18, 57, 175, 370)) < 200:
        raise AssertionError("The clipped sidebar row did not move into view on release")

    # Divider to the right of 01 is suppressed because that tab is selected.
    def divider(x):
        return sum(min(sample("top-start", i, y) for i in range(x-1, x+2)) < 209
                   for y in range(10, 36))
    # The document origin follows the measured session label. Check the
    # 65-point pitch across three dividers at a common origin.
    if not any(divider(origin) <= 4 and all(16 <= divider(origin + step) <= 20
                                            for step in (65, 130, 195))
               for origin in range(245, 249)):
        raise AssertionError("Unexpected selected neighbour or 18 pt tab divider")

    for name, first in (("side-start", True), ("side-end", False), ("side-cancel", True)):
        if (sample(name, 101, 91) > 35) != first or (sample(name, 101, 744) > 35) == first:
            raise AssertionError(f"Wrong selection after scrolling in {name}")


def peer_tabs(directory):
    """Native mirror windows have a smaller client area than the main fixture."""
    frames = {}
    for name in PEER_TABS:
        with Image.open(directory / f"peer-{name}.png") as shot:
            frames[name] = srgb_reference(shot).resize((824, 571), Image.Resampling.LANCZOS)

    def accent(name, rect):
        return sum(b-g > 48 and b-r > 36 for r, g, b in frames[name].crop(rect).getdata())

    slot = (408, 7, 436, 39)
    if not 26 <= accent("above", slot) <= 68 or accent("cancel", slot):
        raise AssertionError("Expected the two-point drop line between Notes and Logs only during drag")
    if accent("folded", (2, 79, 10, 97)) or accent("expanded", (2, 79, 10, 97)) < 12:
        raise AssertionError("The outlined group must grow to include Build on stationary hover")
    for name, rect in (("focused", (158, 78, 184, 103)), ("returned", (388, 40, 415, 65))):
        if accent(name, rect) < 60:
            raise AssertionError(f"Missing active terminal cursor after transfer in peer-{name}")
    if accent("returned", (2, 79, 10, 97)):
        raise AssertionError("The drag highlight survived mouse-up")


def session_headers(directory):
    import runpy
    frames = {}
    for key in SESSION_HEADERS:
        with Image.open(directory / f"session-header-{key}.png") as shot:
            frames[key] = srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)

    def ink(key, x, y, width=16, height=14, cutoff=180):
        region = frames[key].crop((x, y, x+width, y+height))
        dark = key in ("right", "new", "remote-dark")
        return sum(g > 85 if dark else g < cutoff for _, g, _ in region.getdata())

    if ink("idle", 183, 53, 42) or ink("hover", 183, 53) < 19 or ink("hover", 207, 53) < 5:
        raise AssertionError("Expected hover-only title controls")
    # Distinguish an active hover from normal or pressed half-strength
    # ink. The other control must still be visible in every held frame.
    def shade(name, center):
        band = frames[name].crop((center-9, 51, center+9, 68))
        return band.getchannel("G").getextrema()[0]

    for name, plus, fold in (("hover", True, False), ("plus-held", False, False),
                             ("plus-cross", False, True), ("fold-held", False, False),
                             ("fold-out", False, False), ("fold-return", False, False)):
        for center, bright in ((191, plus), (215, fold)):
            level = shade(name, center)
            if level > 200 or (level < 114) != bright:
                raise AssertionError(f"Unexpected session control tint {name} at {center}: {level}")

    # Two fixtures differ only at the last character in each name. An
    # end-clipped label, invisible suffix or overflowing badge loses a delta.
    diff = ImageChops.difference(frames["long"], frames["long-tail"]).getchannel("G")
    def changed(left, right, y):
        return diff.crop((left, y-10, right, y+10)).getextrema()[1] > 12

    if not changed(145, 181, 60) or changed(20, 95, 60):
        raise AssertionError("The local session must retain both ends of its name")
    if not changed(55, 115, 188) or not changed(135, 181, 188) or changed(180, 230, 188):
        raise AssertionError("The remote session and host must retain distinct suffixes before the controls")

    if ink("right", 1223, 41) < 15 or ink("right", 1248, 41) < 4:
        raise AssertionError("Compact session controls missing on the right")
    for name, ys in (("idle", (86, 151, 214)), ("folded", (119, 182)), ("filtered", (86,))):
        if any(ink(name, 20, y) < 125 for y in ys):
            raise AssertionError(f"Unexpected session row positions in {name}")
    if ink("folded", 20, 86) > 80 or ink("filtered", 20, 151) > 2:
        raise AssertionError("Hidden session rows leaked into the sidebar")
    for name, up, down in (("first", False, True), ("filtered", False, False), ("menu", True, True),
                            ("remote", True, False)):
        y = {"first": 140, "filtered": 140, "menu": 204, "remote": 269}[name]
        enabled = tuple(ink(name, 115, top, 100, 16, 135) > 130 for top in (y, y+25))
        if enabled != (up, down):
            raise AssertionError(f"Wrong session movement availability for {name}")
    if ink("skip", 115, 204, 100, 16, 135) < 925:
        raise AssertionError("Menu navigation must skip disabled move actions")
    if frames["rename"].getpixel((30, 118))[1] > 220 or ink("ime", 20, 119) < 68:
        raise AssertionError("Missing inline session selection or composition")
    if ink("remote-dark", 1030, 340, 100, 16) < 65:
        raise AssertionError("Missing localized host actions")
    if ink("lifted", 20, 132) < 95 or ink("lifted", 183, 98, 42) > 10:
        raise AssertionError("Dragged session should lift together with its rows, without controls")

    runpy.run_path(str(SCENARIOS))["windows_sidebar_insertion_marks"](frames)
    if ink("drop-moved", 20, 84) < 100 or ink("drop-moved", 20, 116) < 100:
        raise AssertionError("Lost a tab after cross-session insertion")
    if ink("drop-swap", 22, 111, 16, 10) < 95 or ink("drop-swap", 22, 99, 16, 8) > 15:
        raise AssertionError("Dragged tab lost the original mouse grip")
    right = frames["drop-middle"]
    line = [y for y in range(84, 110) if all(
        right.getpixel((x, y))[2] - right.getpixel((x, y))[1] > 80 for x in (1160, 1200, 1250))]
    if line != [96, 97]:
        raise AssertionError(f"Right sidebar insertion line between rows: {line}")
    new = frames["drop-new"]
    dashes = [new.getpixel((x, 273))[1] < 190 for x in range(30, 170)]
    if abs(sum(dashes)-80) > 4 or sum(a != b for a, b in zip(dashes, dashes[7:])) > 4:
        raise AssertionError("New Session border must repeat a 4/3 dash pattern")
    if new.getpixel((15, 275))[1] > 229 or ink("drop-new", 76, 279, 90, 16) < 90:
        raise AssertionError("Missing New Session target below all rows")
    # A vertical pull of 15 points in the top strip yields a 6.66 point
    # offset. After tear-off, the card expands about the capsule centre.
    above = frames["drop-above"]
    # Stop at the first gap after the grip. The one-pixel pane border
    # immediately below it can also cross this brightness threshold.
    bottom = next(y for y in range(34, 58) if above.getpixel((502, y))[1] < 43) - 1
    if abs(bottom - 44) > 1:
        raise AssertionError(f"Top grip has the wrong resistance: {bottom}")
    card = frames["drop-window"]
    # The fixture pulls the capsule from 12 pt before the next tab's
    # centre to that centre. Measure both frames in the same coordinates.
    grip = [x for x in range(345, 735) if above.getpixel((x, 32))[1] >= 42]
    body = [x for x in range(340, 730) if card.getpixel((x, 140))[1] >= 42]
    if not grip or abs(max(grip)-min(grip)+1-242) > 3:
        raise AssertionError("Unexpected width of the lifted top tab")
    target = (min(grip)+max(grip))/2+12
    if not body or abs(max(body)-min(body)+1-328) > 2 or abs((min(body)+max(body))/2-target) > 2:
        raise AssertionError(f"Detached card did not expand about the pointer at {target}")

    # The "t" of "test" fits, so it must retain the same ink as the rest
    # of the name while the group leans in either sidebar.
    if (frames["lean-right"].crop((39, 95, 43, 111)).getchannel("G").getextrema()[0] > 170
            or frames["lean-dark"].crop((1079, 113, 1083, 128)).getchannel("G").getextrema()[1] < 100):
        raise AssertionError("Short session title fades before the final letter")

    # Measure the bottom rim at both ends. The active group has a bright
    # selected capsule directly above the rim, so use its falling edge.
    def edge(key, x, center):
        green = frames[key].getchannel("G")
        if key == "lean-dark":
            # Follow the selected capsule down to the dark plate, avoiding
            # both the tab caption above it and the next header below.
            for y in range(center - 7, center + 8):
                if sum(green.getpixel((i, y)) for i in range(x-3, x+4)) < 7 * 30:
                    return y
            raise AssertionError("Dark selected capsule did not end at the card rim")
        def drop(y):
            return sum(green.getpixel((i, y-1)) - green.getpixel((i, y+1)) for i in range(x-3, x+4))
        y = max(range(center - 7, center + 8), key=drop)
        if drop(y) < 45:
            raise AssertionError(f"{key} missing card edge near {x},{center}")
        return y

    difference = ImageChops.difference(frames["question-start"], frames["question-level"])
    if sum(difference.getchannel("G").crop((49, 130, 199, 149)).histogram()[32:]) < 200:
        raise AssertionError("Leaning reset the scrolling question to its initial position")

    def caption_center(key, left, right):
        # Both shots show the same row on the lifted card. Use the ink's
        # centre of mass, since the question scrolls between the two frames.
        band = frames[key].getchannel("G").crop((left, 126, right, 152))
        weights = [sum(max(0, 205 - band.getpixel((x, y))) for x in range(band.width))
                   for y in range(band.height)]
        if sum(weights) < 350:
            raise AssertionError(f"Missing row ink in {key} at {left}..{right}")
        return sum(y * weight for y, weight in enumerate(weights)) / sum(weights)

    # A displaced but upright glyph would pass a whole-line slope test.
    # Follow the left stem of H and each half of the program badge separately.
    for key, sign in (("mixed-left", -1), ("mixed-right", 1)):
        shot = frames[key]
        green = shot.getchannel("G")
        centres = []
        for y in range(125, 152):
            stem = [max(0, 210 - green.getpixel((x, y))) for x in range(46, 53)]
            if sum(stem) > 46:
                centres.append(sum(x * w for x, w in enumerate(stem)) / sum(stem))
        if len(centres) < 8 or sign * (sum(centres[:3]) - sum(centres[-3:])) / 3 < 0.12:
            raise AssertionError(f"Missing tilt within the H stem in {key}")
        if sign * (caption_center(key, 32, 36) - caption_center(key, 22, 26)) < 0.14:
            raise AssertionError(f"Program badge did not rotate with its row in {key}")
        if (ink(key, 90, 126, 31, 26) < 58 or
                sum(shot.getpixel((x, y))[2] > shot.getpixel((x, y))[0] + 40
                    for x in range(123, 150) for y in range(125, 153)) < 55):
            raise AssertionError(f"Mixed-script caption lost Chinese or colour emoji in {key}")
    area = (14, 124, 215, 153)
    if ImageChops.difference(frames["mixed-start"], frames["mixed-return"]).crop(area).getbbox():
        raise AssertionError("Session caption or badge changed after the reverse swing settled")

    for state, direction, trailing in (("question", -1, (151, 194)), ("muted", 1, (187, 210))):
        def slope(pose):
            key = f"{state}-{pose}"
            return caption_center(key, *trailing) - caption_center(key, 50, 90)
        level, lean = slope("level"), slope("lean")
        if abs(level) > 2.5 or not 2.5 < direction * (lean - level) < 10:
            raise AssertionError(f"{state} detached from session rotation: {lean} vs {level}")

    for key, center, direction in (("lifted", 154, 0), ("lean-right", 155, 1),
                                    ("question-lean", 155, -1), ("question-level", 155, 0),
                                    ("muted-lean", 155, 1), ("muted-level", 155, 0),
                                    ("mixed-left", 155, -1), ("mixed-right", 155, 1),
                                    ("level", 155, 0), ("lean-left", 125, -1),
                                    ("lean-dark", 203, 1)):
        offset = 1040 if key == "lean-dark" else 0
        a, b = (edge(key, offset+x, center) for x in (50, 190))
        if abs((a+b)/2 - center) > 2 or (abs(b-a) > 1 if not direction else not 3 <= direction*(b-a) <= 9):
            raise AssertionError(f"{key} unexpected slope or translation: {a}, {b}")


CHROME_PAIRS = ("main-light", "main-dark", "tabs-left", "tabs-left-dark", "tabs-right")


def chrome_regions(name):
    """Return toolbar and first tab artwork centers in logical window coordinates."""
    if name.startswith("main"):
        y, controls, tab = 23, (106, 1189, 1223, 1257), (224, 23)
    elif name == "tabs-right":
        y, controls, tab = 25, (1255, 1124, 1094, 1064), (1069, 91)
    else:
        y, controls, tab = 25, (107, 156, 186, 216), (29, 91)
    return y, controls, tab


FOOTER_PAIRS = {"footer-idle": "tabs-left", "footer-idle-dark": "tabs-left-dark"}
FOOTER_CENTERS = ((25, 775), (180, 775), (216, 775))


PANE_PAIRS = {
    "floating": (tuple((x, 214) for x in (1134, 1158, 1182, 1206, 1230, 1254)),
                 ("向右拆分", "向下拆分", "停靠", "放大", "最小化", "关闭")),
    "zoomed": (((1230, 64), (1254, 64)), ("还原", "关闭")),
}


def pane_header_symbols(directory):
    """Compare the 18 pt templates in single, floating and zoomed headers."""
    groups = {name: pair[0] for name, pair in PANE_PAIRS.items()}
    groups["main-light"] = tuple((x, 64) for x in (1158, 1182, 1206, 1230, 1254))
    for name, centers in groups.items():
        with Image.open(BASELINES / f"{name}.png") as baseline, Image.open(directory / f"{name}.png") as shot:
            images = [srgb_reference(im).resize((1280, 800), Image.Resampling.BOX) for im in (baseline, shot)]
        for x, y in centers:
            crops = [im.crop((x-9, y-9, x+9, y+9)) for im in images]
            diff = ImageChops.difference(*crops)
            mean = sum((i % 256) * n for i, n in enumerate(diff.histogram())) / (18 * 18 * 3)
            ink = []
            for crop in crops:
                mask = crop.getchannel("G")
                bg = mask.getpixel((0, 0))
                ink.append(sum(abs(i - bg) * n for i, n in enumerate(mask.histogram())))
            if mean > 5 or not 0.83 * ink[0] < ink[1] < 1.17 * ink[0]:
                raise AssertionError(f"Pane glyph {name} {x} differs by {mean:.2f}, contrast {ink}")


SETTINGS_ARROWS = ((241, 26), (278, 26))
SETTINGS_PAIRS = {
    "settings-interface": (SETTINGS_ARROWS, ("后退", "前进")),
    "settings-interface-dark": (SETTINGS_ARROWS, ("后退", "前进")),
    "settings-terminal": (SETTINGS_ARROWS + ((684, 218), (697, 261), (706, 300)),
                          ("后退", "前进", "字号", "样式", "高级")),
    "language-chinese-settings": (SETTINGS_ARROWS, ("后退", "前进")),
}


FIND_PAIRS = {
    "find-bar": (((1204, 107), (1226, 107), (1248, 107)), ("上一项", "下一项", "完成")),
}


SWITCHER_PAIRS = {
    "session-switcher": (((62, 74), (62, 111), (62, 148)), ("搜索", "当前会话", "新建会话")),
}


PALETTE_PAIRS = {
    "palette-root": (((499, 113), (785, 150), (785, 270)), ("搜索", "当前命令", "其他命令")),
    "palette-search-change-t": (((499, 113), (785, 166), (785, 196)), ("搜索", "首项", "下一项")),
    "palette-no-results": (((499, 113),), ("搜索",)),
    "palette-status-page": (((785, 300),), ("声音子页",)),
    "palette-shortcut-page": (((785, 166), (785, 196)), ("选中快捷键", "未选快捷键")),
}


def chrome_gallery(directory, name):
    if name in FIND_PAIRS:
        return chrome_tiles(directory, name, name, *FIND_PAIRS[name])
    if name in SWITCHER_PAIRS:
        return chrome_tiles(directory, name, name, *SWITCHER_PAIRS[name])
    if name in PALETTE_PAIRS:
        return chrome_tiles(directory, name, name, *PALETTE_PAIRS[name])
    if name in SETTINGS_PAIRS:
        return chrome_tiles(directory, name, name, *SETTINGS_PAIRS[name], width=SETTINGS_SIZE[0])
    if name in PANE_PAIRS:
        return chrome_tiles(directory, name, name, *PANE_PAIRS[name])
    if name in FOOTER_PAIRS:
        return chrome_tiles(directory, name, FOOTER_PAIRS[name], FOOTER_CENTERS,
                            ("筛选主机", "新建会话", "添加主机"))
    y, controls, tab = chrome_regions(name)
    lights = [(y+23*i, y) for i in range(3)]
    centers = lights + [(x, y) for x in controls] + [tab]
    titles = ("关闭窗口", "最小化", "全屏", "会话" if y == 23 else "侧栏", "活动", "命令面板", "新建标签", "终端图标")
    return chrome_tiles(directory, name, name, centers, titles)


def chrome_tiles(directory, name, reference, centers, titles, width=1280):
    with Image.open(BASELINES / f"{reference}.png") as baseline, Image.open(directory / f"{name}.png") as shot:
        sources = (srgb_reference(baseline), srgb_reference(shot))
    cards = []
    for i, (title, (x, cy)) in enumerate(zip(titles, centers)):
        r = 13 if i == 7 else 10
        crops, pictures = [], []
        for platform, image in zip(("macOS", "Windows"), sources):
            rect = tuple(round(v * image.width / width) for v in (x-r, cy-r, x+r, cy+r))
            crop = image.crop(rect)
            crops.append(crop.resize((2*r, 2*r), Image.Resampling.BOX))
            buf = BytesIO()
            crop.save(buf, "PNG")
            data = base64.b64encode(buf.getvalue()).decode("ascii")
            pictures.append(f'<div><img width="{6*r}" height="{6*r}" alt="{platform} {title}" '
                            f'src="data:image/png;base64,{data}">{platform}</div>')
        diff = ImageChops.difference(*crops)
        total = sum((i % 256) * n for i, n in enumerate(diff.histogram()))
        mean = total / (diff.width * diff.height * 3)
        cards.append(f'<article><strong>{title}</strong>{"".join(pictures)}'
                     f'<span>平均通道差 {mean:.2f}</span></article>')
    return (f'<div id="chrome-{name}" class="chrome-tiles" hidden>' + "".join(cards) + "</div>")


def toolbar_symbols(directory):
    """Compare control bounds and stroke coverage at each native capture scale."""
    def measure(image, x, y):
        scale = image.width / 1280
        left, top = round((x - 10) * scale), round((y - 10) * scale)
        side = round(20 * scale)
        green = image.crop((left, top, left + side, top + side)).getchannel("G")
        bg = green.getpixel((0, 0))
        delta = green.point(lambda v: abs(v - bg))
        box = delta.point(lambda v: 255 if v > 25 else 0).getbbox()
        if not box:
            raise AssertionError(f"Missing toolbar symbol at {x}, {y}")
        edges = tuple((v + (left if i % 2 == 0 else top)) / scale for i, v in enumerate(box))
        coverage = sum(v * count for v, count in enumerate(delta.histogram())) / scale ** 2
        return edges, coverage

    # Total coverage alone cannot detect a shifted stem, a square iris or
    # missing rows in the session stack. Normalize each mask to its own
    # background, then compare the shape in logical pixels.
    def mask(image, x, y):
        scale = image.width / 1280
        rect = tuple(round(z * scale) for z in (x-9, y-9, x+9, y+9))
        tile = image.crop(rect).resize((18, 18), Image.Resampling.BOX).getchannel("G")
        bg = tile.getpixel((0, 0))
        return tile.point(lambda v: abs(v-bg))

    def total(channel):
        return sum(i*n for i, n in enumerate(channel.histogram()))

    for name in CHROME_PAIRS:
        y, centers, tab = chrome_regions(name)
        with Image.open(BASELINES / f"{name}.png") as baseline, Image.open(directory / f"{name}.png") as shot:
            mac, win = srgb_reference(baseline), srgb_reference(shot)
            for x in centers:
                expected, area = measure(mac, x, y)
                actual, ink = measure(win, x, y)
                if max(abs(a - b) for a, b in zip(actual, expected)) > 1.5 or abs(ink / area - 1) > .15:
                    raise AssertionError(f"{name} symbol at {x}: {actual} vs {expected}, ink {ink:.0f}/{area:.0f}")
                # At fractional DPI the native layout rounds the crop and
                # the glyph independently. Use exact sampling at 1x only.
                if win.width == 1280:
                    ref, got = mask(mac, x, y), mask(win, x, y)
                    error = total(ImageChops.difference(ref, got)) / max(1, total(ref))
                    limit = .21 if x in (107, 1255) else .18
                    if error > limit:
                        raise AssertionError(f"{name} symbol at {x} differs from macOS by {error:.1%}")
            if win.width == 1280:
                # Measure the shell artwork separately from the adjacent
                # platform-specific label and the tab selection shadow.
                x, y = tab
                box = (x-13, y-12, x+13, y+12)
                ref = mac.resize(win.size, Image.Resampling.BOX).crop(box)
                diff = ImageChops.difference(ref, win.crop(box))
                average = sum(total(channel) for channel in diff.split()) / (26*24*3)
                if average > (3.5 if name.endswith("-dark") else 5.5):
                    raise AssertionError(f"{name} terminal tile channel error {average:.2f}")


def caption_mask_pixels(image, key):
    # The fixture has a 240 pt sidebar with 10 pt outer and inner insets,
    # a 9.5 pt close slot and a 7 pt stack gap. Snap the absolute trailing
    # edge (203.5 pt) to a device pixel, then sample the six-point mask.
    # A downsampled frame would mix the first/last samples with neighbours.
    scale = image.width / 1280
    device = lambda points: int(points * scale + 0.5)
    end = device(240 - 10 - 10 - 9.5 - 7)
    n = device(6)
    y = device(185)
    g = image.getchannel("G")
    bg = g.getpixel((device(42), y))
    def contrast(x):
        return abs(g.getpixel((x, y)) - bg)

    # The repeated full blocks overlap at their antialiased edges. Compare
    # each sample with the same part of an earlier, unmasked block. At
    # fractional DPI use a whole-pixel repeat to preserve the raster phase.
    pitch = (15 if key == "caption-large" else 13) * scale
    repeat = next((round(k * pitch) for k in range(1, 5)
                   if abs(k * pitch - round(k * pitch)) < 1e-6), None)
    ramp = [contrast(x) for x in range(end - n - 1, end + 1)]
    reference = [contrast(x - repeat) if repeat else ramp[0] for x in range(end - n, end)]
    if (ramp[0] < 90 or ramp[-1] > 8 or min(reference) < 90 or
            any(abs(v / reference[i] - (1 - (i + 0.5) / n)) > .08
                for i, v in enumerate(ramp[1:-1]))):
        raise AssertionError(f"{key} incorrect caption fade at {scale:g}x: {ramp} vs {reference}")


def toolbar_captions(frames):
    def contrast(image, rect, bg):
        lo, hi = image.crop(rect).getextrema()
        return max(abs(bg - lo), abs(bg - hi))

    for key in ("caption-light", "caption-dark", "caption-large", "caption-above"):
        g = frames[key].getchannel("G")
        above = key == "caption-above"
        positions = [(224, 23), (466, 23), (706, 23)] if above else [(47, 91), (47, 123)]
        for x, y in positions:
            bg = g.getpixel((x, y - 8))
            title = contrast(g, (x, y-9, x+60, y+9), bg)
            path = contrast(g, (x+82, y-9, x+147, y+9), bg)
            if title < 90 or abs(path / title - .6) > .10:
                raise AssertionError(f"{key} title and path contrast at {x},{y}: {title}/{path}")
        if above:
            continue
        # The pointer left the command button after closing the palette.
        if abs(g.getpixel((186, 15)) - g.getpixel((137, 15))) > 4:
            raise AssertionError(f"{key} stale command button hover")
        bg = g.getpixel((42, 155))
        if contrast(g, (112, 146, 202, 164), bg) > 8:
            raise AssertionError(f"{key} named tab still shows its directory")
        label = g.crop((46, 145, 115, 165)).point(lambda v: 255 if abs(v - bg) > 25 else 0).getbbox()
        if not label or abs(label[2] - (51 if key == "caption-large" else 44)) > 3:
            raise AssertionError(f"{key} incorrect label size: {label}")


def check_top_plus(frame):
    # The 1x macOS reference has 20 opaque stroke pixels. Counting only
    # dark pixels rejected its antialiased edges. Compare both axes and
    # their coverage against the actual reference at the same resolution.
    box = (1250, 16, 1264, 30)
    with Image.open(BASELINES / "main-light.png") as baseline:
        mac = srgb_reference(baseline).resize((1280, 800), Image.Resampling.BOX)

    def strokes(image):
        tile = image.crop(box).getchannel("G")
        bg = tile.getpixel((0, 0))
        return tile.point(lambda v: max(0, bg-v))

    def total(tile):
        return sum(value * n for value, n in enumerate(tile.histogram()))

    ref, actual = strokes(mac), strokes(frame)
    if (abs(total(actual) / total(ref) - 1) > .12 or
            total(ImageChops.difference(ref, actual)) / total(ref) > .22):
        raise AssertionError("New Tab plus shape or position differs from the top toolbar")


def toolbars(directory):
    toolbar_symbols(directory)
    pane_header_symbols(directory)
    toolbar_interactions(directory)


def toolbar_interactions(directory):
    """Validate the standalone toolbar capture without requiring unrelated window baselines."""
    frames = {}
    for key in TOOLBARS:
        with Image.open(directory / f"toolbar-{key}.png") as shot:
            native = srgb_reference(shot)
            if key in ("caption-light", "caption-dark", "caption-large"):
                caption_mask_pixels(native, key)
            frames[key] = native.resize((1280, 800), Image.Resampling.LANCZOS)

    import runpy
    runpy.run_path(str(SCENARIOS))["windows_customize_view"](frames)
    toolbar_captions(frames)
    for key, center in (("tip", 216), ("tip-warm", 186)):
        ink = frames[key].crop((center-50, 51, center+50, 67)).getchannel("G")
        if sum(ink.histogram()[:180]) < 75:
            raise AssertionError(f"Missing toolbar shortcut tip in {key}")
    if frames["tip-dismissed"].crop((152, 52, 234, 66)).getchannel("G").getextrema()[0] < 180:
        raise AssertionError("Toolbar shortcut tip reappeared after Escape")
    # Header actions and title disappear together. The terminal gets the
    # vacated space on the left, and clears the buttons on exposed corners.
    for key, x, y in (("header-right-off", 16, 45), ("header-compact-off", 6, 36),
                      ("header-left-off", 246, 10)):
        green = frames[key].getchannel("G")
        if green.crop((x, y, x+220, y+24)).getextrema()[0] > 160:
            raise AssertionError(f"{key} first terminal row missing")
        if key != "header-left-off" and green.crop((145, 12, 1015, 34)).getextrema()[0] < 165:
            raise AssertionError(f"{key} has a stale caption or buttons")
    if frames["header-right"].getchannel("G").crop((100, 13, 295, 35)).getextrema()[0] > 155:
        raise AssertionError("Right sidebar pane caption missing")
    check_top_plus(frames["above"])

    def ink(key, x, y, half=9):
        light_ink = key.startswith("compact") or key in ("active", "disabled")
        region = frames[key].crop((x-half, y-half, x+half, y+half))
        return sum(g > 95 if light_ink else g < 145 for r, g, b in region.getdata())

    for x in (155, 185, 215):
        if ink("hover", x, 25) < 24 or ink("hidden", x, 25) > 3:
            raise AssertionError(f"Toolbar visibility at {x}")
    for y in (42, 68, 92):
        if ink("buttons", 201, y) < 12:
            raise AssertionError("Missing toolbar checkmark")
    for y in (56, 81):
        if ink("hold", 250, y) < 45:
            raise AssertionError("New Tab hold menu obscured")
    for key, x, y in (("standard-227", 203, 25), ("standard-226", 202, 25),
                      ("standard-197", 173, 25), ("compact-215", 195, 19),
                      ("compact-214", 194, 19), ("compact-185", 165, 19),
                      ("right", 1137, 25), ("above", 1257, 23)):
        if ink(key, x, y) < 14:
            raise AssertionError(f"Missing plus in {key}")
    for key, x, y in (("standard-226", 172, 25), ("standard-197", 143, 25),
                      ("standard-196", 172, 25), ("standard-167", 143, 25),
                      ("compact-214", 164, 19), ("compact-185", 135, 19),
                      ("compact-184", 164, 19)):
        if ink(key, x, y, 4) > ink(key, x, y, 9) - 5 or ink(key, x + 10, y + 31) < 24:
            raise AssertionError(f"Missing overflow or activity item in {key}")
    for x in (1189, 1223):
        if ink("above", x, 23) < 25:
            raise AssertionError(f"Top strip button missing at {x}")
    for key, x, y in (("restore", 232, 195), ("restore", 468, 338), ("restore", 661, 338),
                      ("panes", 586, 651)):
        pixels = frames[key].crop((x-18, y-8, x+18, y+8)).getdata()
        if sum(b-g > 58 for r, g, b in pixels) < 320:
            raise AssertionError(f"Missing toolbar menu selection in {key} at {x}, {y}")


def tab_menus(directory):
    import runpy

    frames = {}
    for key in TAB_MENUS:
        with Image.open(directory / f"tab-menu-{key}.png") as shot:
            frames[key] = srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)

    def pixels(key, box, test=lambda r,g,b: g < 145):
        return sum(test(*pixel) for pixel in frames[key].crop(box).getdata())

    def highlight(key, x, y):
        return pixels(key, (x, y-7, x+35, y+7), lambda r,g,b: b-g > 58) > 335

    runpy.run_path(str(SCENARIOS))["windows_tab_context_tracking"](frames)
    for key, x, y in (("selected", 269, 165), ("first", 234, 192), ("destinations", 264, 249),
                      ("right", 904, 313), ("dark", 1140, 313)):
        if not highlight(key, x, y):
            raise AssertionError(f"Missing active row in {key} at {x}, {y}")
    if highlight("dark", 904, 313):
        raise AssertionError("Esc should hide the left-opening submenu only")
    if pixels("destinations", (423, 237, 540, 285)) < 160:
        raise AssertionError("Missing New Session and New Window")
    for key, y in (("first", 167), ("filter", 167), ("filter", 192)):
        if pixels(key, (120, y-9, 402, y+9)):
            raise AssertionError(f"Expected a disabled move at {y} in {key}")
    for y in (199, 224):
        if pixels("split", (275, y-9, 411, y+9)) < 90:
            raise AssertionError("Missing move hotkey")
    if pixels("split", (318, 275, 410, 291)) or pixels("split", (330, 299, 410, 318)) < 40:
        raise AssertionError("Background split must expose only the tab close hotkey")
    if pixels("muted", (200, 155, 224, 175)) < 12:
        raise AssertionError("Unmute label missing")
    if pixels("above", (555, 90, 679, 137)) < 250:
        raise AssertionError("Missing top strip horizontal actions")
    # CloseConfirmation.anchor(.pane) falls back to the selected tab row
    # when the background pane has no visible header in this window.
    if (pixels("close-pane", (16, 125, 222, 146)) < 230
            or pixels("close-pane", (17, 145, 220, 168)) < 160
            or pixels("close-pane", (130, 176, 211, 205), lambda r, g, b: r-g > 70) < 90
            or pixels("close-pane", (540, 83, 745, 106)) > 15):
        raise AssertionError("Expected agent and destructive action under the selected sidebar tab")
    if pixels("moved", (20, 113, 40, 132)) < 70 or pixels("moved", (20, 81, 40, 101)) > 65:
        raise AssertionError("Right drag failed to move the split before PowerShell")
    if not highlight("groups", 997, 115) or not highlight("group-choice", 997, 174):
        raise AssertionError("Group menu must skip the already bound group")
    if pixels("groups", (855, 139, 971, 158)) or pixels("groups", (550, 82, 714, 97)) < 120:
        raise AssertionError("Missing Web Shell link or enabled bound group")
    if not highlight("return", 761, 149) or pixels("return", (630, 175, 786, 191)):
        raise AssertionError("Expected the original session and disabled New Session for the sole tab")
    if pixels("new-session", (120, 13, 317, 32)) < 120 or pixels("new-session", (210, 15, 232, 31), lambda r,g,b:r-b>60) < 35:
        raise AssertionError("New session did not select the moved split")
    if pixels("ime", (576, 119, 607, 122)) < 20:
        raise AssertionError("Marked text underline missing")
    # The label chip and its text can move by a couple of pixels as
    # fonts snap. Measure the caret relative to the final glyph of Review.
    def column(x, test):
        return pixels("rename", (x, 102, x+1, 124), test)

    blue = [x for x in range(575, 648) if column(x, lambda r,g,b: b-g > 60) >= 12]
    letters = [x for x in range(575, 648) if column(x, lambda r,g,b: g < 145 and b-g < 45)]
    if (not blue or not letters or not 39 <= letters[-1] - letters[0] <= 53
            or not 1 <= blue[0] - letters[-1] <= 3 or blue[-1] - blue[0] > 2):
        raise AssertionError("Undo must restore the text and put the caret at its end")


def desktop_tab_preview(directory):
    """Read the owned HWND itself, including the shadow outside the parent."""
    with Image.open(directory / "tab-preview-split.png") as owner:
        scale = owner.width / 1280
    with Image.open(directory / "tab-preview-desktop.png") as panel:
        size = tuple(round(n / scale) for n in panel.size)
        image = srgb_reference(panel).resize(size, Image.Resampling.LANCZOS)
    width, height = size
    # 220 pt anchor minus 2, capped at 280, plus 13 pt shadow on each side.
    if not 243 <= width <= 307 or height < 185:
        raise AssertionError(f"Unexpected desktop preview geometry {size}")
    # Both panes must remain visible beneath the task list. Measure relative
    # to the bottom so a different label width cannot move the test region.
    for row in (0, 1):
        bottom = height - 18 - 37 * row
        band = image.crop((29, bottom - 34, width - 29, bottom - 3)).getchannel("G")
        count = sum(band.histogram()[:190])
        if count < 65 or count > band.width * band.height * .65:
            raise AssertionError(f"Missing or clipped desktop preview pane {2 - row}")


def tab_previews(directory):
    """Check the card, actual progress bar, pane selection and program artwork."""
    import runpy
    desktop_tab_preview(directory)
    runpy.run_path(str(SCENARIOS))["windows_preview_pane_hit"](directory)
    frames = {}
    for key in TAB_PREVIEWS:
        with Image.open(directory / f"tab-preview-{key}.png") as shot:
            frames[key] = srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)

    def count(key, box, test):
        return sum(test(*pixel) for pixel in frames[key].crop(box).getdata())

    def ink(key, box):
        return count(key, box, lambda r, g, b: g < 190)

    # With a short peer the longer label can use more than half the row.
    # When both overflow, each needs a readable prefix and a clear gap.
    error = lambda r, g, b: r-g > 50
    for key in ("balanced", "overflow"):
        if ink(key, (392, 139, 440, 155)) < 65 or ink(key, (457, 139, 506, 155)) < 100:
            raise AssertionError(f"Short process state cut the pane title in half in {key}")
        if ink(key, (448, 139, 457, 155)) or ink(key, (450, 192, 507, 206)) < 70:
            raise AssertionError(f"Missing label gap or OSC pane directory suffix in {key}")
        if count(key, (414, 176, 505, 191), error) < 140:
            raise AssertionError(f"Missing error label on the second pane in {key}")
        # The final dots sit on the baseline. A clipped stem reaches into
        # the upper part of this box even when the label is the right width.
        if (count(key, (497, 178, 506, 184), error) > 1
                or count(key, (497, 184, 506, 189), error) < 3):
            raise AssertionError(f"Error message needs a trailing ellipsis in {key}")
    shared = (310, 176, 368, 191)
    if count("balanced", shared, error) < 120 or count("overflow", shared, error):
        raise AssertionError("The short title did not give its spare space to the error")
    if ink("overflow", shared) < 100 or ink("overflow", (375, 176, 388, 191)):
        raise AssertionError("Long title and error must remain legible and separated")

    # The same card gains and loses a process row under a stationary pointer.
    for key in ("shell", "report-clear"):
        if ink(key, (240, 104, 445, 135)) or ink(key, (244, 79, 448, 101)) < 100:
            raise AssertionError(f"Idle shell should have only a title and directory in {key}")
    label = (340, 103, 445, 123)
    idle, running = (ink(key, label) for key in ("report-idle", "report-server"))
    if idle < 35 or running < idle + 35:
        raise AssertionError("Explicit idle and the running process message must both appear")
    for key, color in (("report-legacy", lambda r, g, b: r-b > 40 and r-g < 43),
                       ("report-done", lambda r, g, b: g-r > 30),
                       ("report-error", lambda r, g, b: r-g > 40)):
        if count(key, label, color) < 40:
            raise AssertionError(f"Missing process status color in {key}")

    if ink("layout-swap", (245, 80, 440, 170)) < 150:
        raise AssertionError("The visible preview did not follow the new row under a stationary pointer")
    for key, x in (("layout-close", 180), ("layout-still", 212), ("layout-resumed", 212)):
        if ink(key, (x-6, 85, x+7, 97)) < 7:
            raise AssertionError(f"Close did not follow sidebar width in {key}")
        if (ink(key, (248, 79, 448, 120)) >= 100) != (key == "layout-resumed"):
            raise AssertionError(f"Unexpected preview timing in {key}")
    if ink("fade-resumed", (248, 116, 448, 215)) < 200:
        raise AssertionError("Missing split preview after crossing during a fade")
    for key in ("left-window", "reentered", "left-card", "close-slot", "fade-gap"):
        if ink(key, (248, 79, 448, 215)):
            raise AssertionError(f"Unexpected tab preview after {key}")
    # The first physical pixel in the close slot still owns Close Tab.
    # Count the label separately from the pane card and the adjacent row.
    for key in ("close-slot", "close-tip"):
        if ink(key, (187, 144, 235, 160)) < 80 or ink(key, (260, 110, 430, 215)):
            raise AssertionError(f"Only the Close Tab tip should be visible in {key}")
        # The selected tab has a lighter background. Compare the hover
        # wash to the same row just outside its 20 pt circle in each state.
        row = frames[key].getchannel("G")
        wash = row.getpixel((199, 123)) - row.getpixel((205, 123))
        if not 9 <= wash <= 18:
            raise AssertionError(f"Unexpected close hover contrast in {key}: {wash}")
    if ink("above-left", (417, 56, 585, 123)):
        raise AssertionError("Top tab preview remained after leaving the window")
    for key, y, over in (("left-window", 91, False), ("reentered", 91, True),
                         ("left-card", 123, False), ("close-slot", 123, True), ("close-tip", 123, True)):
        if (ink(key, (206, y-6, 219, y+6)) > 6) != over:
            raise AssertionError(f"Wrong tab close visibility in {key}")
    if ink("pending", (244, 79, 448, 101)) or ink("shell", (244, 79, 448, 101)) < 100:
        raise AssertionError("Shell preview must wait for dwell and show the title and directory")
    for key, x, y in (("split", 233, 109), ("right", 767, 109), ("above", 402, 42)):
        if ink(key, (x+12, y+7, x+107, y+22)) < 65:
            raise AssertionError(f"{key} preview title missing at the edge of the tab")
        for dy in (31, 68):
            if ink(key, (x+9, y+dy, x+23, y+dy+14)) < 12:
                raise AssertionError(f"{key} missing pane program icon")
        if count(key, (x+154, y+65, x+275, y+84), lambda r, g, b: r-b > 55) < 42:
            raise AssertionError(f"{key} missing agent question")
    # The first completed item in a hundred must be visible. Tabular
    # digits keep the track fixed as the numerator changes from 0 to 1.
    def track(key):
        # Follow the rightmost continuous run to exclude the last digit.
        result = []
        for x in range(385, 314, -1):
            if frames[key].getpixel((x, 145))[1] < 240:
                result.append(x)
            elif result:
                break
        return result[::-1]

    empty, first = track("plan-empty"), track("plan-first")
    if len(first) not in range(42, 47) or empty != first:
        raise AssertionError(f"Progress track shifted between 0/100 and 1/100: {empty[:1]}, {first[:1]}")
    blue = lambda r, g, b: b-r > 65
    bar = (325, 142, 386, 150)
    if count("plan-empty", bar, blue) or count("plan-first", bar, blue) not in range(3, 14):
        raise AssertionError("Expected a single round cap only on the first nonzero step")
    if count("plan-first", (265, 171, 401, 187), blue) < 65:
        raise AssertionError("Whitespace-only active text should leave the task name visible")
    for key in ("todos", "dark"):
        # Locate the 10 px disc within the 12 px icon slot before sampling
        # its halves. The tab edge can round to an adjacent physical pixel.
        columns = [x for x in range(248, 262) if count(key, (x, 191, x+1, 201), blue)]
        if not columns or not 9 <= columns[-1] - columns[0] + 1 <= 11:
            raise AssertionError(f"Expected a 10 px active task disc in {key}")
        center = (columns[0] + columns[-1] + 1) // 2
        left = count(key, (center-5, 191, center, 201), blue)
        right = count(key, (center, 191, center+5, 201), blue)
        if left < 25 or left < right + 12:
            raise AssertionError(f"Active task should have a left-filled circle in {key}")
        if count(key, (248, 173, 260, 187), lambda r,g,b: g-r > 18) < 45:
            raise AssertionError(f"Completed task missing its green disc in {key}")
    if ink("todos", (248, 207, 260, 219)) not in range(14, 48):
        raise AssertionError("Pending task should be an empty circle")
    for key in ("report-left", "plan-left"):
        if ink(key, (245, 80, 435, 360)):
            raise AssertionError(f"Stale hover card after its content shrank in {key}")
    if count("todos", (323, 143, 368, 148), lambda r, g, b: b-g > 65) not in range(38, 69):
        raise AssertionError("Expected a 6/14 progress bar")
    if count("dark", (245, 187, 425, 205), lambda r, g, b: b-r > 70) < 70:
        raise AssertionError("Missing active task in dark mode")
    if count("complete", (323, 143, 368, 148), lambda r, g, b: g-r > 32) < 95:
        raise AssertionError("Completed bar must be full and green")
    if ink("split", (248, 224, 500, 379)):
        raise AssertionError("Completed tasks remained on the next turn")
    if frames["row"].getpixel((365, 179))[1] > frames["split"].getpixel((365, 179))[1] - 5:
        raise AssertionError("No hover feedback on second pane")
    if count("focused", (20, 113, 40, 133), lambda r,g,b: r-b > 54) < 35:
        raise AssertionError("Claude did not move to the front of the stack")
    for y, test in ((155, lambda r,g,b: b-r > 40), (187, lambda r,g,b: g-r > 23)):
        if count("shell", (21, y-7, 39, y+7), test) < 36:
            raise AssertionError(f"Missing program art at y={y}")
    if count("error", (375, 169, 446, 190), lambda r,g,b: r-g > 60) < 32 or ink("dismissed", (245, 144, 450, 207)):
        raise AssertionError("Failed program preview missing or did not dismiss")


def tab_lift(directory):
    """Check both working indicators, the card footprint and the return to the strip."""
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_lift_command"](directory)

    def frame(key):
        with Image.open(directory / f"lift-{key}.png") as shot:
            return srgb_reference(shot).getchannel("G").resize((1280, 800), Image.Resampling.LANCZOS)

    def peak(img, left, y):
        ink = [img.crop((x-2, y-2, x+2, y+2)).getextrema()[0]
               for x in (left, left+5, left+11)]
        if sorted(ink)[1] - min(ink) < 45:
            raise AssertionError(f"Indistinct working indicator at {left}, {y} with levels {ink}")
        return ink.index(min(ink))

    # The document's native window controls stay anchored while the lifted
    # tab moves. Check all three layouts without requiring a separate launch.
    for strip, center in (("top", 23), ("side", 25), ("split", 19)):
        with Image.open(directory / f"lift-{strip}-card.png") as shot:
            lights = srgb_reference(shot).resize((1280, 800), Image.Resampling.BOX)
        for index, fill in enumerate(LIGHT_FILLS):
            x, y = center + 23 * index, center
            disc = lights.crop((x - 9, y - 9, x + 9, y + 9))
            points = [(i + .5, j + .5) for i in range(18) for j in range(18)
                      if max(abs(a - b) for a, b in zip(disc.getpixel((i, j)), fill)) <= 12]
            if not 90 <= len(points) <= 165 or any(
                    abs(sum(axis) / len(points) - 9) > 1 for axis in zip(*points)):
                raise AssertionError(f"Misplaced or missing {strip} window control {index}")

    animated = True
    if os.name == "nt":
        import ctypes as ct
        enabled = ct.c_int(1)
        ct.windll.user32.SystemParametersInfoW(0x1042, 0, ct.byref(enabled), 0)
        animated = bool(enabled.value)
    for i, key in enumerate(("first", "second", "third", "paused")):
        img = frame(key)
        for x in (408, 649):
            if peak(img, x, 23) != (i % 3 if animated else 0):
                raise AssertionError(f"Wrong working indicator phase in {key} at {x}")
    hover = frame("hover")
    # At 1x the pixel at x=413 falls on the antialiased edge. Require
    # the cross centre and all four arms, with both outer dots gone.
    arms = ((408, 19), (415, 19), (408, 26), (415, 26), (412, 23))
    if (any(hover.crop((x-1, y-1, x+2, y+2)).getextrema()[0] > 165 for x, y in arms)
            or any(hover.getpixel((x, 23)) < 210 for x in (408, 419))):
        raise AssertionError("Hover should replace the three dots with the close button")
    if peak(frame("close-cancelled"), 408, 23) != (2 if animated else 0):
        raise AssertionError("Working dots did not return after releasing Close outside its row")

    for strip, sizes in (("top", ((283, 128), (328, 228))),
                         ("side", ((242, 132), (270, 238)))):
        for stage, (width, height) in zip(("half", "card"), sizes):
            img = frame(f"{strip}-{stage}")
            # The light rim encloses the scaled terminal, excluding the drop shadow.
            bg = img.getpixel((400, 200))
            box = img.crop((310, 100, 970, 600)).point(lambda p: 255 if p > bg + 1 else 0).getbbox()
            if not box or abs(box[2]-box[0]-width) > 3 or abs(box[3]-box[1]-height) > 3:
                raise AssertionError(f"Wrong {strip} {stage} preview bounds {box}")
            if stage == "card" and max(abs(box[0]+box[2]-660), abs(box[1]+box[3]-480)) > 5:
                raise AssertionError(f"Expanded {strip} card missed the pointer")
        for stage, offset in (("capsule", 1), ("return", 0)):
            img = frame(f"{strip}-{stage}")
            x, y = (407 + 24*offset, 23) if strip == "top" else (191, 91 + 12*offset)
            if peak(img, x, y) != (2 if animated else 0):
                raise AssertionError(f"Missing working dots on {strip} {stage}")
            if img.crop((420, 145, 840, 510)).getextrema()[0] < 230:
                raise AssertionError(f"Stale card on {strip} {stage}")


    # Compare the captured work area against the card, independent of text
    # shaping. HALFTONE and BOX can differ slightly on high-contrast edges.
    from PIL import ImageStat

    def rgb(key):
        with Image.open(directory / f"lift-{key}.png") as shot:
            return srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)

    def count(img, predicate):
        return sum(n for n, color in img.getcolors(img.width * img.height) if predicate(*color))

    for strip, source, box in (
        ("top", (8, 46, 1272, 792), (482, 262, 798, 448)),
        ("side", (240, 8, 1272, 792), (511, 257, 769, 453)),
        ("split", (0, 0, 1041, 800), (510, 251, 770, 451)),
    ):
        img = rgb(strip + "-card")
        preview = img.crop(box)
        # A popup has a 20-point transparent margin on each side.
        # Compare title and terminal separately so neither can disappear
        # while the other still looks correct. Allow device rounding.
        if strip in ("top", "split"):
            popup_size = (368, 268) if strip == "top" else (312, 274)
            for edge in ("left", "right"):
                name = f"lift-desktop-{strip}-{edge}"
                with Image.open(directory / f"{name}.png") as shot:
                    popup = srgb_reference(shot).resize(popup_size, Image.Resampling.LANCZOS)
                x = (popup.width - preview.width) // 2
                y = popup.height - 26 - preview.height
                for region in [(x, y, x + preview.width, y + preview.height),
                               (27, 24, popup.width - 27, y - 4)]:
                    content = popup.crop(region)
                    left = box[0] + region[0] - x
                    top = box[1] + region[1] - y
                    def mismatch(dx, dy):
                        source = img.crop((left + dx, top + dy, left + dx + content.width,
                                           top + dy + content.height))
                        diff = ImageChops.difference(content, source)
                        return max(ImageStat.Stat(diff).mean), sum(diff.getchannel("G").histogram()[48:])
                    difference, changed = min(mismatch(i, j) for i in (-1, 0, 1) for j in (-1, 0, 1))
                    if difference > 1.5 or changed > 95:
                        raise AssertionError(f"Desktop preview changed at {name} {region}: {difference}, {changed}")
        expected = rgb(strip + "-capsule").crop(source).resize(preview.size, Image.Resampling.BOX)
        # Allow a pixel of rounding when dragging from an odd-width slot.
        def error(i, j):
            actual = img.crop((box[0]+i, box[1]+j, box[2]+i, box[3]+j))
            diff = ImageChops.difference(expected, actual)
            return sum(ImageStat.Stat(diff.crop((0, 0, diff.width, 54))).mean) / 3

        if min(error(i, j) for i in range(-1, 2) for j in range(-1, 2)) > 4:
            raise AssertionError(f"{strip} preview differs from the source workspace")
        text = preview.crop((0, 18, 65, 50))
        if (count(text, lambda r, g, b: r-g > 90 and r-b > 70) < 55
                or count(text, lambda r, g, b: g-r > 75 and g-b > 22) < 55):
            raise AssertionError(f"{strip} preview lost the two ANSI backgrounds")
        if count(text, lambda r, g, b: b-r > 30 and b-g > 52 and g < 195 and r > g) < 2:
            raise AssertionError(f"{strip} preview lost the block cursor")
        if strip == "split":
            missing = rgb("split-unavailable")
            if missing.crop((515, 256, 765, 446)).getchannel("G").getextrema()[0] < 221:
                raise AssertionError("Failed capture leaked text into the empty preview")
            if missing.crop((519, 224, 706, 247)).getchannel("G").getextrema()[0] > 160:
                raise AssertionError("Failed capture also hid the lifted tab header")
            if count(preview.crop((125, 8, 180, 32)), lambda r, g, b: b-r > 80 and b-g > 72) < 50:
                raise AssertionError("Inactive pane was missing from the compact split preview")
            for stage in ("output", "again"):
                live = rgb("split-" + stage)
                if ImageChops.difference(preview, live.crop(box)).getbbox():
                    raise AssertionError(f"Snapshot changed during the same drag at {stage}")
                if (count(live.crop((0, 120, 225, 195)), lambda r, g, b: min(r,b)-g > 85) < 600
                        or count(live.crop((520, 55, 745, 135)), lambda r, g, b: min(g,b)-r > 60 and b > g) < 600):
                    raise AssertionError(f"Real terminal stopped refreshing during {stage}")
        else:
            half = rgb(strip + "-half").crop((496, 177, 783, 250) if strip == "top" else (330, 305, 578, 400))
            # The image scales at full opacity through the spring. A second
            # 50% fade cuts the red/green separation to about 98.
            if count(half, lambda r, g, b: r-g > 130 and r-b > 90) < 12:
                raise AssertionError(f"{strip} clipped or faded the preview at half expansion")


    # The moving surface survives Escape and mouse-up. Compare the actual
    # handoff, including the portion outside the sidebar's clipping region.
    def same(a, b, region):
        delta = ImageChops.difference(rgb(a).crop(region), rgb(b).crop(region))
        if max(ImageStat.Stat(delta).mean) > 0.6 or sum(delta.getchannel("G").histogram()[32:]) > 36:
            raise AssertionError(f"Jump from {a} to {b} in {region}")

    same("split-return", "split-landed", (0, 0, 1000, 800))
    if animated:
        same("top-card", "escape-start", (460, 212, 825, 470))
        same("release-held", "release-start", (0, 68, 270, 117))
        for key, x, y in (("release-start", 35, 84), ("release-flight", 23, 81),
                          ("release-repressed", 10, 76)):
            area = frame(key).crop((0, 70, 274, 116))
            box = area.point(lambda p: 255 if p > 245 else 0).getbbox()
            if not box or abs(box[0]-x) > 2 or abs(box[1]+70-y) > 2 or abs(box[2]-box[0]-218) > 3:
                raise AssertionError(f"{key} was clipped or misplaced at {box}")
        # Natural spring applied to both the centre and the extent of the
        # lifted rectangle. The old clipped slot cannot paint into this area.
        for key, expected in (("escape-start", (476, 226, 804, 454)),
                              ("escape-flight", (335, 118, 620, 249)),
                              ("escape-landed", None)):
            area = frame(key).crop((225, 70, 900, 500))
            box = area.point(lambda p: 255 if p > 245 else 0).getbbox()
            if expected is None:
                if box:
                    raise AssertionError(f"Stray card after landing at {box}")
            elif not box or any(abs(p+off-q) > 3 for p, off, q in zip(box,(225,70,225,70),expected)):
                raise AssertionError(f"{key} did not follow the Mac spring: {box}")


def tab_attention(directory, *, compare_unseen=True):
    """The standalone attention run captures captions. The full run also captures macOS dot pairs."""
    def frame(name, folder=directory):
        with Image.open(folder / f"{name}.png") as shot:
            return srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)

    def dot(img, x, y, failed=False):
        # Include the full 6.5-point hop, but no part of a neighboring row.
        pts = []
        for i in range(x-5, x+6):
            for j in range(y-11, y+6):
                r, g, b = img.getpixel((i, j))
                if (r-g > 72 and r-b > 65) if failed else (b-g > 45 and b-r > 80):
                    pts.append((i, j))
        if not pts:
            return None
        if not 20 <= len(pts) <= 50:
            raise AssertionError(f"Unexpected dot area {len(pts)} at {(x, y)}")
        return tuple(sum(axis)/len(pts) for axis in zip(*pts))

    references = ("unseen-dot-left", "unseen-dot-left-dark") if compare_unseen else ()
    for name in references:
        mac, win = frame(name, BASELINES), frame(name)
        for pos in ((36, 86), (163, 20)):
            a, b = dot(mac, *pos), dot(win, *pos)
            if not a or not b or max(abs(l-r) for l, r in zip(a, b)) > 1:
                raise AssertionError(f"{name} dot position {b} differs from macOS {a}")
            if max(abs(l-r) for l, r in zip(mac.getpixel(pos), win.getpixel(pos))) > 12:
                raise AssertionError(f"{name} dot color differs from macOS at {pos}")
            # Include the rim and highlight. A jagged edge can pass both the
            # center-color and position checks, particularly at 100% scaling.
            x, y = pos
            side = 9 if x == 163 else 8
            box = (x-4, y-4, x-4+side, y-4+side)
            delta = ImageChops.difference(mac.crop(box), win.crop(box))
            error = sum((i % 256) * count for i, count in enumerate(delta.histogram())) / (3 * side**2)
            if error > 15:
                raise AssertionError(f"{name} unread disc and rim differ at {pos} by {error:.1f}")

    states = {key: frame("attention-" + key) for key in ATTENTION}
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_tab_report_captions"](states)
    for key, img in states.items():
        if key in ("top", "lead", "scroll", "resized", "no-icons", "seen", "selected", "top-hover", "top-close"):
            coords = [(376, 16), (539, 16), (703, 16)]
        else:
            coords = [(1065 if key == "right" else 36, y) for y in (117, 149, 181)]
        for i, pos in enumerate(coords):
            expected = key != "no-icons" and (i != 0 or key not in ("seen", "selected", "top-hover", "top-close", "side-close"))
            if bool(dot(img, *pos, failed=i == 1)) != expected:
                raise AssertionError(f"Unexpected unread mark in {key} at {pos}")

    def difference(a, b, box):
        img = ImageChops.difference(states[a].crop(box), states[b].crop(box))
        return sum(img.getchannel("G").histogram()[16:])

    for key, x, y in (("top-hover", 982, 23), ("top-close", 982, 23), ("side-close", 224, 219)):
        # Both diagonal strokes must occupy the 10-point symbol, replacing
        # the horizontal working ellipsis at exactly the same center.
        cross = states[key].getchannel("G").crop((x-5, y-5, x+5, y+5))
        for dx, dy in ((0, 0), (6, 0), (0, 6), (6, 6)):
            if cross.crop((dx, dy, dx+4, dy+4)).getextrema()[0] > 160:
                raise AssertionError(f"Missing close cross in {key}")
    # The 7.5% close wash darkens the track by 12–13 levels on the light theme.
    for key, target in (("top-hover", (233, 230, 237)), ("top-close", (220, 217, 224))):
        sample = states[key].getpixel((975, 23))
        if max(abs(a-b) for a, b in zip(sample, target)) > 4:
            raise AssertionError(f"{key} close wash {sample} differs from macOS {target}")
    if difference("top-hover", "top-close", (846, 10, 871, 34)) > 5:
        raise AssertionError("Hovering Close displaced the program icon")
    if states["top-hover"].getchannel("G").crop((851, 14, 873, 32)).getextrema()[0] > 85:
        raise AssertionError("Expected a program icon at the left of the hovered tab")

    caption = (46, 110, 194, 136)
    if difference("message", "title", caption) < 180 or difference("off", "title", caption) > 10:
        raise AssertionError("Waiting tab must return to its normal title, motion off must keep it")
    if difference("fallback", "message", caption) < 140:
        raise AssertionError("Missing localized fallback for empty question")
    if difference("lead", "scroll", (389, 10, 499, 36)) < 230:
        raise AssertionError("Long question did not scroll")
    if difference("lead", "resized", (389, 10, 499, 36)) > 10:
        raise AssertionError("A change in caption width should restart the long question at its first character")
    if difference("lead", "scroll", (500, 11, 518, 35)) > 3:
        raise AssertionError("Question spilled into the next tab")
    if difference("seen", "selected", (391, 12, 480, 35)) < 130:
        raise AssertionError("Waiting tab should alternate again after leaving it")
    if states["off"].getchannel("G").crop((194, 245, 208, 258)).getextrema()[0] > 180:
        raise AssertionError("Missing muted tab symbol")


TITLE_BASELINES = {
    "titles-shell": "main-light", "titles-dark": "main-dark", "titles-label": "pane-renamed",
    "titles-left": "tabs-left", "titles-left-dark": "tabs-left-dark", "titles-right": "tabs-right",
    "titles-above-three": "tabs-above-three", "titles-left-three": "tabs-left-three",
}


def tab_icons(directory):
    """Read the actual program tile without including changing caption text."""
    def tile(name):
        with Image.open(directory / f"icons-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800)).crop((208, 10, 239, 36))

    frames = {key: tile(key) for key in ICON_FRAMES}

    def changed(left, right):
        delta = ImageChops.difference(frames[left], frames[right]).convert("L")
        return sum(delta.histogram()[20:])

    if changed("start", "shell") or changed("off", "split"):
        raise AssertionError("First animated frame or immediate focus swap did not match its resting pose")
    for a, b in (("start", "middle"), ("middle", "agent"), ("start", "agent"),
                 ("agent", "adding"), ("adding", "split"), ("split", "swapping"),
                 ("swapping", "swapped"), ("split", "swapped")):
        if changed(a, b) < 35:
            raise AssertionError(f"Program tile skipped the transition between {a} and {b}")
    # The first shell uses the same artwork as the two matching-input title captures.
    # Check the light/dark rim against sRGB-normalized AppKit artwork.
    for name in ("titles-shell", "titles-dark"):
        box = (206, 8, 242, 38)
        with Image.open(BASELINES / (TITLE_BASELINES[name] + ".png")) as source:
            mac = srgb_reference(source).resize((1280, 800), Image.Resampling.LANCZOS).crop(box)
        with Image.open(directory / (name + ".png")) as shot:
            win = shot.convert("RGB").resize((1280, 800)).crop(box)
        delta = ImageChops.difference(mac, win)
        error = sum(sum(n * count for n, count in enumerate(ch.histogram())) for ch in delta.split())
        mean = error / (delta.width * delta.height * 3)
        if mean > (11 if name == "titles-shell" else 7):
            raise AssertionError(f"{name} program tile differs from AppKit by {mean:.2f} levels per channel")


def pane_titles(directory):
    """Compare title and path extents with equal macOS inputs, independent of shell startup."""
    def frame(state):
        with Image.open(directory / f"{state}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    def ink(image, box, threshold=36):
        region = image.crop(box)
        background = Image.new("RGB", region.size, region.getpixel((0, 0)))
        delta = ImageChops.difference(region, background).convert("L")
        edges = delta.point(lambda n: 255 if n > threshold else 0).getbbox()
        if not edges:
            raise AssertionError(f"Missing title ink in {box}")
        return tuple(value + box[i % 2] for i, value in enumerate(edges))

    for state, reference in TITLE_BASELINES.items():
        win = frame(state)
        with Image.open(BASELINES / f"{reference}.png") as source:
            mac = srgb_reference(source).resize((1280, 800))
        if reference.startswith(("tabs-left", "tabs-right")):
            left = reference.startswith("tabs-left")
            x = 0 if left else 1040
            boxes = [(x + 18, 50, x + 114, 73), (x + 44, 83, x + 211, 104),
                     (269, 12, 530, 40) if left else (112, 12, 374, 40)]
            if reference == "tabs-left-three":
                boxes.extend([(44, 115, 211, 136), (44, 147, 211, 168)])
        else:
            boxes = [(93, 10, 115, 40), (116, 10, 192, 40), (241, 10, 272, 36),
                     (15, 52, 36, 79), (37, 53, 350, 79), (15, 81, 109, 103)]
            if reference == "tabs-above-three":
                boxes.extend([(482, 10, 513, 36), (723, 10, 754, 36)])
        for box in boxes:
            actual, expected = ink(win, box), ink(mac, box)
            if any(abs(a-b) > 2 for a, b in zip(actual, expected)):
                raise AssertionError(f"{state} label at {actual}, expected {expected}")
    # The sidebar no longer carries its own separator. Both session
    # headers must start at the same local x, regardless of docking side.
    left = ink(frame("titles-left"), (18, 50, 114, 73))
    right = ink(frame("titles-right"), (1058, 50, 1154, 73))
    if right[0] - 1040 != left[0] or right[2] - 1040 != left[2]:
        raise AssertionError(f"Side-dependent session caption origin: {left}, {right}")
    status = frame("titles-left-status")
    # The trailing close slot is always reserved. Both rows must end the
    # path before the icon, including the six-point fade on the last glyph.
    for y, start, limit in ((124, 203, 183), (156, 191, 186)):
        end = ink(status, (44, y - 9, start, y + 9), 24)[2]
        mark = ink(status, (start, y - 9, 222, y + 9), 24)
        if not 170 <= end <= limit or mark[0] - end < 6:
            raise AssertionError(f"Sidebar path overlaps status at {y}: {end}, {mark}")
    mixed = frame("tabs-right-dark-mixed-caption")
    if ink(mixed, (1084, 83, 1252, 104))[2] < 1230:
        raise AssertionError("Mixed-script tab lost its trailing Latin text")
    original = frame("titles-shell")
    # The front rectangle sits at the lower right of the Float Pane glyph.
    with Image.open(BASELINES / "main-light.png") as source:
        mac = srgb_reference(source).resize((1280, 800))
    for surface in (mac, original):
        icon = ink(surface, (1196, 55, 1216, 76), 7)
        if any(abs(a-b) > 1 for a, b in zip(icon, (1199, 59, 1213, 70))):
            raise AssertionError(f"Incorrect Float Pane extent {icon}")
        def edge(x):
            return min(surface.getpixel((i, y))[1] for i in range(x-1, x+2) for y in (66, 67))
        if edge(1202) >= edge(1209):
            raise AssertionError("Float Pane windows overlapped in the wrong order")
    renamed = frame("titles-label")
    if ImageChops.difference(original, renamed).crop((0, 0, 1280, 46)).getbbox():
        raise AssertionError("Pane rename changed the tab strip")
    short = frame("titles-short")
    if ImageChops.difference(short, renamed).crop((36, 52, 97, 78)).getbbox():
        raise AssertionError("A short path clipped the pane label")
    if ink(short, (98, 52, 132, 78))[2] < 104:
        raise AssertionError("Missing working directory after pane rename")
    long = frame("titles-long")
    if not 1090 <= ink(long, (36, 53, 1144, 79))[2] <= 1138:
        raise AssertionError("Middle-truncated path is missing or collides with the controls")
    if not 205 <= ink(frame("titles-session"), (116, 10, 234, 39))[2] <= 230:
        raise AssertionError("Session name exceeded the 110 point label or lost its suffix")
    if ink(frame("titles-agent"), (37, 53, 310, 79))[2] < 190:
        raise AssertionError("Agent title lost its directory")
    side, tab, reported = map(frame, ("titles-side", "titles-tab", "titles-reported"))
    if ink(side, (42, 84, 231, 115))[2] < 192 or ink(tab, (42, 84, 231, 115))[2] > 110:
        raise AssertionError("Independent sidebar label failed to replace the generated caption")
    if ImageChops.difference(side, tab).crop((264, 0, 500, 38)).getbbox():
        raise AssertionError("Tab rename changed the pane header")
    if ink(tab, (307, 3, 590, 37))[2] - ink(reported, (307, 3, 590, 37))[2] < 50:
        raise AssertionError("Ordinary program title should omit the directory")


def terminal_dpi(directory):
    """Inspect native device pixels before the gallery scales the screenshots."""
    for percent in (125, 150, 200, 100):
        scale = percent / 100
        with Image.open(directory / f"cursor-dpi-{percent}.png") as shot:
            im = shot.convert("RGB")
        if im.size != (round(896 * scale), round(480 * scale)):
            raise AssertionError(f"{percent}% wrong client extent {im.size}")

        for i, color in enumerate(LIGHT_FILLS):
            cx, cy = (23 + 23*i)*scale, 23*scale
            r = 9*scale
            points = [(x + .5, y + .5)
                      for y in range(round(cy-r), round(cy+r))
                      for x in range(round(cx-r), round(cx+r))
                      if max(abs(a-b) for a,b in zip(im.getpixel((x,y)),color)) < 42]
            if not points:
                raise AssertionError(f"{percent}% missing window control {i}")
            x, y = (sum(axis)/len(points) for axis in zip(*points))
            if abs(x-cx) > 1 or abs(y-cy) > 1 or not 115 <= len(points)/scale**2 <= 171:
                raise AssertionError(f"{percent}% control {i} centroid {(x,y)} area {len(points)}")

        # OSC 12 green is unique in this part of the otherwise monochrome TUI.
        area = im.crop((0, round(84*scale), round(500*scale), round(280*scale)))
        red, green, blue = area.split()
        mask = ImageChops.subtract(green, ImageChops.lighter(red,blue)).point(lambda v: 255 if v > 55 else 0)
        box = mask.getbbox()
        if not box:
            raise AssertionError(f"{percent}% missing block cursor")
        left, top, right, bottom = box
        w, h = right-left, bottom-top
        # Derive the expected grid position from the actual block dimensions.
        if (abs(left - (19*scale + 24*w)) > 2 or abs(top - 6*h) > 2
                or not 6 <= w/scale <= 8 or not 13 <= h/scale <= 16
                or mask.histogram()[255] < .95*w*h):
            raise AssertionError(f"{percent}% misaligned or incomplete cursor {box}")


def history_cursor(directory):
    """A live cursor in retained rows must follow the text, including sub-row scrolls."""
    for suffix, expected in (
        ("live", (68, 112, 75, 126)),
        ("block", (68, 140, 75, 154)),
        ("bar", (68, 147, 70, 161)),
        ("line", (68, 159, 75, 161)),
        ("wide", (68, 147, 82, 161)),
        ("hidden", None),
        ("outside", None),
        ("returned", (68, 126, 82, 140)),
    ):
        with Image.open(directory / f"cursor-history-{suffix}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800))
        red, green, blue = image.split()
        mask = ImageChops.subtract(green, ImageChops.lighter(red, blue)).point(
            lambda v: 255 if v > 65 else 0)
        mask.paste(0, (0, 0, 1280, 84))  # Exclude traffic lights and the program icon.
        box = mask.getbbox()
        if expected is None:
            if box:
                raise AssertionError(f"Stray history cursor in {suffix} at {box}")
        elif not box or any(abs(a - b) > 1 for a, b in zip(box, expected)):
            raise AssertionError(f"History cursor {suffix} at {box}, expected {expected}")


def terminal_inline_images(directory):
    """Check BGRA conversion, cursor advance, text over a negative-z strip and deletion by id."""
    for state in ("images", "animated", "delete", "restored"):
        with Image.open(directory / f"cursor-inline-{state}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800))
        # Origin (20, 84), cell 6.8 x 14. Sample near each texel centre.
        for x, y, expected in (
            (34, 98, (255, 0, 0)), (61, 98, (0, 255, 0)),
            (34, 126, (0, 0, 255)), (61, 126, (255, 255, 0)),
            # The outer corners must stay opaque at high magnification.
            (23, 87, (255, 0, 0)), (70, 87, (0, 255, 0)),
            (23, 136, (0, 0, 255)), (70, 136, (255, 255, 0)),
        ):
            color = image.getpixel((x, y))
            if state in ("animated", "restored"):
                expected = (255, 0, 255)
            matches = max(abs(a - b) for a, b in zip(color, expected)) < 60
            if matches != (state != "delete") or (state == "delete" and min(color) < 150):
                raise AssertionError(f"Kitty {state} at {(x, y)} gave {color}")
        if any(min(image.getpixel(p)) < 150 for p in ((15, 90), (80, 90), (80, 136))):
            raise AssertionError(f"Kitty {state} painted outside its placement")
        if state == "restored":
            continue
        strip = list(image.crop((25, 142, 119, 152)).getdata())
        teal = sum(r < 25 and abs(g - 128) < 25 and abs(b - 128) < 25 for r, g, b in strip)
        if not 300 < teal < len(strip) - 45:
            raise AssertionError(f"Kitty {state} missing strip or overlaid glyphs ({teal} teal pixels)")


def terminal_icons(directory):
    """Check private-use icon fitting on the regular and enlarged grids."""
    def frame(suffix):
        with Image.open(directory / f"cursor-icons{suffix}.png") as im:
            return im.convert("L").resize((1280, 800), Image.Resampling.BOX)

    regular, selected, large = map(frame, ("", "-selected", "-fallback"))
    for im, width in ((regular, 7), (large, 14)):
        height = width * 2
        def region(row, col, span):
            x, y = 19 + col * width, 84 + row * height
            return im.crop((x, y, x + span * width, y + height))

        # All eight symbols must be present, including the supplementary
        # code points. A row of identical missing-glyph boxes is a failure.
        for row, span in [(0, 2), (1, 1)]:
            shapes = set()
            for i in range(8):
                mask = region(row, i * span, span).point(lambda p: 255 if p > 90 else 0)
                box = mask.getbbox()
                if not box or box[3] - box[1] < height * 0.25:
                    raise AssertionError(f"Missing terminal icon in row {row}, slot {i}")
                shapes.add(mask.tobytes())
            if len(shapes) < 7:
                raise AssertionError("Repeated replacement glyphs in the private-use grid")
        # A folder extends into a blank. Different paper or a following
        # block restricts it to its own column, preserving the next cell.
        if region(0, 1, 1).crop((1, 1, width-1, height-1)).getextrema()[1] < 140:
            raise AssertionError("Icon never expanded into a matching blank")
        lo, hi = region(2, 1, 1).crop((1, 1, width-1, height-1)).getextrema()
        if lo < 34 or hi > 50 or region(2, 3, 1).getpixel((width//2, height//2)) < 235:
            raise AssertionError("Borrowed icon space across different content")
    if selected.crop((27, 85, 32, 97)).getextrema()[1] > 20:
        raise AssertionError("Folder crossed the selection boundary")
    lo, hi = selected.crop((20, 85, 25, 97)).getextrema()
    if hi - lo < 80:
        raise AssertionError("Selected icon lost its foreground")
    # U+E700 is the three-line menu only in the explicit Segoe fallback.
    # The bundled font has a different symbol at the same code point.
    ys = [y for y in range(28) if large.getpixel((29, 168 + y)) > 120]
    if len([y for y in ys if y-1 not in ys]) != 3:
        raise AssertionError("Explicit fallback face lost precedence over the bundled font")


def terminal_sprites(directory):
    """Compare cell coverage with TerminalCustomGlyphs, not the active font."""
    def frame(name):
        with Image.open(directory / f"cursor-sprites{name}.png") as shot:
            return shot.convert("L").resize((1280, 800), Image.Resampling.BOX)

    def region(im, row, col, length=1):
        x, y = 19 + col * 7, 84 + row * 14
        return im.crop((x, y, x + length * 7, y + 14))

    normal, selected, updated = map(frame, ("", "-selected", "-update"))
    # All 32 block characters, including the three translucent shades.
    eighths = (4, 1, 2, 3, 4, 5, 6, 7, 8, 7, 6, 5, 4, 3, 2, 1,
               4, 2, 4, 6, 1, 1, 2, 2, 2, 6, 4, 6, 6, 2, 4, 6)
    for col, n in enumerate(eighths):
        coverage = sum(region(normal, 0, col).getdata()) / (7 * 14 * 255)
        if abs(coverage - n / 8) > 0.10:
            raise AssertionError(f"Wrong coverage at U+{0x2580+col:04X}: {coverage}")
    masks = (4, 8, 1, 13, 9, 7, 11, 2, 6, 14)
    for col, expected in enumerate(masks, 22):
        tile = region(normal, 0, col)
        actual = sum(1 << bit for bit, pos in enumerate(((1, 3), (5, 3), (1, 10), (5, 10)))
                     if tile.getpixel(pos) > 120)
        if actual != expected:
            raise AssertionError(f"Wrong quadrants at U+{0x2580+col:04X}: {actual}")
    for col in range(18):
        tile = region(normal, 1, col)
        low, high = tile.getextrema()
        if high < 120 or low > 80:
            raise AssertionError(f"Missing Powerline shape {col}")
    # Mirrored dividers must face opposite ways, with the same ink at the stem.
    for col in (0, 4, 8, 12, 16):
        right = region(normal, 1, col)
        left = region(normal, 1, col + (1 if col == 16 else 2))
        delta = sum(abs(right.getpixel((x, y)) - left.getpixel((6-x, y)))
                    for x in range(7) for y in range(14))
        if delta / 98 > 24:
            raise AssertionError(f"Powerline pair {col} is asymmetric")
    if region(normal, 2, 0, 16).crop((1, 1, 111, 13)).getextrema()[0] < 238:
        raise AssertionError("Full block strip contains gaps")
    for col in (0, 8):
        tile = region(normal, 3, col, 8)
        if not any(min(tile.crop((1, y, 55, y+1)).getdata()) > 90 for y in range(14)):
            raise AssertionError("Missing underline or strikethrough on blank cells")
    for im in (normal, selected):
        lo, hi = region(im, 4, 0, 8).crop((3, 2, 55, 12)).getextrema()
        if hi - lo > 6:
            raise AssertionError("SGR 8 painted concealed text, a wide glyph or a sprite")
    if region(selected, 4, 0).getpixel((3, 7)) < 180 or region(selected, 4, 8).getpixel((3, 7)) > 110:
        raise AssertionError("Selection did not recolor the paper and visible block independently")
    if region(normal, 4, 8).getpixel((3, 7)) < 230:
        raise AssertionError("SGR 28 did not restore the next glyph")
    if region(normal, 5, 0).getpixel((3, 2)) > 20 or region(normal, 5, 0).getpixel((3, 11)) < 235:
        raise AssertionError("Inverse video did not swap sprite and paper")
    if abs(region(normal, 6, 0).getpixel((3, 7)) - 32) > 3:
        raise AssertionError("Minimum contrast broke the graphic fill")
    strip = region(updated, 2, 0, 16)
    if strip.crop((1, 1, 111, 6)).getextrema()[1] > 16 or strip.crop((1, 8, 111, 13)).getextrema()[0] < 238:
        raise AssertionError("Previous full blocks survived in-place TUI output")


def terminal_cursor(directory):
    """Validate rendered pixels across color overrides, shape changes and blink phases."""
    terminal_sprites(directory)
    terminal_icons(directory)
    terminal_dpi(directory)
    history_cursor(directory)
    import runpy
    animated = True
    if os.name == "nt":
        import ctypes as ct
        enabled = ct.c_int(1)
        ct.windll.user32.SystemParametersInfoW(0x1042, 0, ct.byref(enabled), 0)
        animated = bool(enabled.value)
    cursor_cases = runpy.run_path(str(SCENARIOS))
    cursor_cases["windows_cursor_trail"](directory, animated)
    cursor_cases["windows_cursor_ime_cancel"](directory)
    terminal_inline_images(directory)
    def frame(state):
        with Image.open(directory / f"cursor-{state}.png") as shot:
            return shot.convert("RGB").resize((1280, 800)).crop((56, 104, 86, 129))
    hidden, green, forced, bar = map(frame, ("hidden", "green", "forced", "bar"))
    dark, reset, on, off, steady = map(frame, ("dark", "reset", "blink-on", "blink-off", "steady"))
    for current, reference, edges, color in (
        (green, hidden, (12, 8, 19, 22), (0, 255, 0)),
        (forced, hidden, (12, 20, 19, 22), (99, 251, 101)),
        (bar, hidden, (12, 8, 14, 22), (99, 251, 101)),
        (dark, reset, (12, 8, 19, 22), (0, 255, 0)),
        (on, off, (12, 8, 19, 22), (47, 129, 247)),
    ):
        # Ignore resampling fringes on high-DPI monitors.
        delta = ImageChops.difference(current, reference).convert("L").point(lambda p: 255 if p > 18 else 0)
        box = delta.getbbox()
        if not box or any(abs(a-b) > 1 for a, b in zip(box, edges)):
            raise AssertionError(f"Cursor shape {box} differs from {edges}")
        center = ((edges[0]+edges[2])//2, (edges[1]+edges[3])//2)
        if any(abs(a-b) > 30 for a, b in zip(current.getpixel(center), color)):
            raise AssertionError(f"Cursor pixel {current.getpixel(center)} differs from {color}")
    for lit in (steady, on):
        if ImageChops.difference(lit, reset).getbbox():
            raise AssertionError("Steady cursor should look like the lit blink phase after OSC 112")


    # Both PTYs use the same row and column. Count the saturated trail
    # between endpoints, excluding the blue block and hollow cursors.
    def motion_pixels(name):
        with Image.open(directory / f"cursor-split-{name}.png") as shot:
            area = shot.convert("RGB").resize((1280, 800)).crop((215, 240, 805, 365))
        return sum(max(c) - min(c) > 60 for c in area.getdata())

    if motion_pixels("rest") > 20:
        raise AssertionError("Cursor trail remained after the animation finished")
    # The same capture run records strip animation frames only with motion enabled.
    enabled = (directory / "strip-motion-close.png").exists()
    if enabled:
        scenarios = runpy.run_path(str(SCENARIOS))
        scenarios["windows_sidebar_tab_insertion"](directory)
        scenarios["windows_retiring_tab_mark"](directory)
    for direction in ("left", "right"):
        count = motion_pixels(direction)
        if (count > 150) != enabled:
            raise AssertionError(f"Unexpected split cursor trail moving {direction}: {count} pixels")


def directory_keys(directory):
    """Check the real tab destination and the visible selected row together."""
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Directory keys passed":
        raise RuntimeError("Directory navigation did not finish")
    runpy.run_path(str(SCENARIOS))["windows_directory_keys"](directory)


def pane_topics(directory):
    """The server process must use its recording messenger, never a bot account."""
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Pane topics passed":
        raise RuntimeError("Pane topic checks did not finish")
    runpy.run_path(str(SCENARIOS))["windows_pane_topics"](directory)


def menu_scroll(directory):
    """Check keyboard navigation, diagonal pointer travel, scrolling and fades in context menus."""
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Menu scroll passed":
        raise RuntimeError("Long menu checks did not finish")
    runpy.run_path(str(SCENARIOS))["windows_menu_scroll"](directory)


def zoom_focus(directory):
    """Check both PTYs and the visible pane when joining a zoomed session."""
    import runpy
    if (directory / "passed.txt").read_text(encoding="utf8") != "Zoom focus passed":
        raise RuntimeError("Zoomed session input checks did not finish")
    runpy.run_path(str(SCENARIOS))["windows_zoom_focus"](directory)


def terminal_focus(directory):
    """Check DECSCUSR, theme text contrast and the two-cell inactive outline."""
    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_sole_tab_zoom"](directory)
    scenarios["windows_terminal_reshown"](directory)
    scenarios["windows_refused_terminal_input"](directory)

    def frame(state):
        with Image.open(directory / f"focus-{state}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    paper, tinted = (247,244,251), (172,152,215)
    def expect(image, points, color, state):
        for point in points:
            if max(abs(a - b) for a, b in zip(image.getpixel(point), color)) > 15:
                raise AssertionError(f"{state} at {point}: {image.getpixel(point)}")

    bar = frame("bar")
    expect(bar, [(68,112), (68,116), (68,125)], tinted, "Bar at wide character start")
    expect(bar, [(73,112), (81,112)], paper, "Narrow cursor bar")
    outline = frame("find")
    expect(outline, [(73,112), (81,112), (78,125), (81,125)], (203,190,230), "Unfocused outline")
    expect(outline, [(73,124)], paper, "Hollow cursor")
    for state in ("find-first", "find-last"):
        query = frame(state).crop((915, 98, 937, 101))
        if sum(b - g > 20 and g < 225 for r, g, b in query.getdata()) < 44:
            raise AssertionError(f"focus-{state}: query was not fully selected")
    interrupted = frame("interrupt-find")
    expect(interrupted, [(73,112), (81,112), (78,125), (81,125)], (203,190,230), "Find after mouse drag")
    # A delayed mouse-up after returning to the tab cannot extend the selected word.
    restored = frame("interrupt-selection")
    if ImageChops.difference(restored.crop((16, 78, 120, 96)),
                             frame("restored").crop((16, 78, 120, 96))).getbbox():
        raise AssertionError("Interrupted selection changed across minimize and restore")
    menu, released = frame("key-menu"), frame("key-restored")
    if not ImageChops.difference(menu.crop((10, 60, 270, 171)), released.crop((10, 60, 270, 171))).getbbox():
        raise AssertionError("The application menu did not open during the held key")
    if ImageChops.difference(released.crop((16, 78, 120, 96)), restored.crop((16, 78, 120, 96))).getbbox():
        raise AssertionError("Release while the application menu was open changed the selection")
    # TerminalRenderCoordinator extends a selected last grid column all
    # the way to the pane edge, even if a mirror is narrower than this view.
    def highlight(state, box):
        area = frame("reflow-" + state).crop(box)
        return sum(175 < g < 230 and b - g > 16 and b - r > 10 for r, g, b in area.getdata())

    for state in ("wide", "restored"):
        if highlight(state, (75, 238, 347, 252)) < 1800 or highlight(state, (354, 224, 1260, 252)):
            raise AssertionError(f"Single-row mirror selection is misplaced in {state}")
    if highlight("narrow", (400, 224, 1260, 238)) < 11500 or highlight("narrow", (15, 238, 135, 252)) < 720:
        raise AssertionError("Wrapped mirror selection must continue across the pane boundary")
    if highlight("narrow", (145, 238, 1260, 252)) or highlight("alternate", (15, 130, 1260, 310)):
        raise AssertionError("Mirror selection leaked beyond its text or into the alternate screen")
    for name in ("underline", "restored"):
        underline = frame(name)
        expect(underline, [(68,125), (78,125), (81,125)], tinted, "Wide underline")
        expect(underline, [(68,112), (81,112)], paper, "Underline only")
    block = frame("block")
    expect(block, [(68,112), (73,112), (73,124)], (122,91,191), "Theme cursor")
    if block.crop((68,113,75,124)).convert("L").getextrema()[1] < 210:
        raise AssertionError("Text hidden under block cursor")
    expect(frame("restored"), [(20,84), (40,96), (50,84)], (226,214,245), "Selection after restore")
    resumed = frame("output-resumed")
    expect(resumed, [(20,84), (40,96), (50,84)], (226,214,245), "Selection during background output")
    # Row 8 has 24 coloured cells on the final redraw. Earlier frames use a
    # different colour and fewer cells, and the original screen has no bar.
    expect(resumed, [(20,188), (92,188), (182,188)], (24,151,119), "Latest hidden TUI update")
    expect(resumed, [(195,188), (92,178), (92,198)], paper, "Progress bar bounds")
    if resumed.crop((202,182,295,196)).convert("L").getextrema()[0] > 160:
        raise AssertionError("Missing Agent progress label on restore")
    # A 62-row PTY in a 50-row view. The local drag must highlight only
    # "Agent mouse" at the bottom. Invisible rows must not move the hit.
    pinned, selected = frame("pointer-pinned"), frame("pointer-selected")
    for box in ((18, 84, 140, 98), (18, 770, 148, 784)):
        if sum(pinned.crop(box).convert("L").histogram()[:185]) < 150:
            raise AssertionError(f"Missing text at the edge of the shared terminal: {box}")
    delta = ImageChops.difference(pinned, selected).crop((0, 82, 850, 790))
    changed = delta.convert("L").point(lambda value: 255 if value > 12 else 0).getbbox()
    if not changed or any(abs(a-b) > 2 for a,b in zip(changed, (9,688,96,702))):
        raise AssertionError(f"Selection missed the last visible row: {changed}")
    expect(selected, [(14, 777), (43, 770), (90, 783)], (226,214,245), "Bottom row selection")
    expect(selected, [(43, 769), (43, 784), (98, 770)], paper, "Outside bottom row selection")

    # The same rows must snap down by half of the 14 px line height when
    # DEC mouse tracking starts. Compare the labels and changing row numbers
    # throughout the viewport, excluding the partially clipped edge rows.
    smooth, aligned = frame("wheel-smooth"), frame("wheel-aligned")
    notch, resumed = frame("wheel-notch"), frame("wheel-resumed")
    # After a full notch the next half-row motion must bring back
    # fractional painting. Check the entire label, including batch IDs.
    for top in (115, 347, 589):
        box = (26, top, 300, top + 126)
        shifted = (26, top + 7, 300, top + 133)
        row = notch.crop(box)
        def difference(other):
            return sum(ImageChops.difference(row, other).convert("L").histogram()[31:])
        if difference(resumed.crop(box)) < 4000 or difference(resumed.crop(shifted)) > 600:
            raise AssertionError(f"Fractional scroll did not resume after a full notch at {box}")

    def changed(box, shift):
        x, y, right, bottom = box
        diff = ImageChops.difference(smooth.crop(box), aligned.crop((x, y+shift, right, bottom+shift)))
        return sum(diff.convert("L").histogram()[31:])

    for box in ((26, 98, 300, 205), (26, 320, 300, 459), (26, 580, 300, 755)):
        if changed(box, 0) < 4000 or changed(box, 7) > 600:
            raise AssertionError(f"History rows moved incorrectly during mouse takeover at {box}")
    bottom = (18, 779, 162, 784)
    if (sum(smooth.crop(bottom).convert("L").histogram()[:180]) < 60 or
            sum(aligned.crop((18, 781, 162, 784)).convert("L").histogram()[:180]) > 5):
        raise AssertionError("The extra prompt row must be clipped after mouse takeover")


def terminal_keyboard(directory):
    """Check rendered setting labels, the menu rows and bottom-aligned sequence hints."""
    def frame(name):
        with Image.open(directory / f"{name}.png") as image:
            size = SETTINGS_SIZE if name.startswith("settings-") else (1280, 800)
            return image.convert("RGB").resize(size)

    def ink(image, box):
        low, high = image.crop(box).convert("L").getextrema()
        return high - low > 40

    for suffix in ("", "-left", "-options", "-zh"):
        image = frame("settings-keyboard" + suffix)
        for y in (122, 158, 194, 224):
            if not ink(image, (245, y-8, 408, y+8)):
                raise AssertionError(f"Missing keyboard row at {y} in {suffix}")
        r, g, b = image.getpixel((680, 158))
        if (b - g > 50 and b - r > 30) != (suffix == ""):
            raise AssertionError(f"Wrong keyboard switch in {suffix}")
        if suffix == "-options":
            for y in (195, 223, 251, 279, 307):
                if not ink(image, (480, y-9, 569, y+9)):
                    raise AssertionError(f"Missing Option behavior at {y}")
    image = frame("settings-resizing-off")
    if not ink(image, (245, 167, 440, 184)) or not ink(image, (245, 185, 440, 202)):
        raise AssertionError("Missing resize title or subtitle")
    for suffix in ("", "-options", "-never"):
        image = frame("settings-links" + suffix)
        if not ink(image, (245, 473, 380, 490)) or not ink(image, (245, 505, 475, 533)):
            raise AssertionError("Missing app link policy or explanation")
        if suffix == "-options":
            for y in (484, 512, 540):
                if not ink(image, (550, y-9, 640, y+9)):
                    raise AssertionError(f"Missing links option at {y}")
    image = frame("palette-option-key")
    for y in range(150, 271, 30):
        if not ink(image, (490, y-8, 549, y+8)):
            raise AssertionError(f"Missing keyboard palette option at {y}")
    for suffix in ("", "-single", "-expanded", "-hidden"):
        image = frame("key-sequence" + suffix)
        if ink(image, (414, 741, 866, 775)) != (suffix != "-hidden"):
            raise AssertionError(f"Wrong sequence hint visibility in {suffix}")
        for x in (440, 663):
            if ink(image, (x, 708, x+175, 734)) != (suffix == "-expanded"):
                raise AssertionError(f"Wrong sequence choices at {x} in {suffix}")
    for name, center in (("held", 496), ("committed", 496), ("live", 737)):
        image = frame("resize-" + name)
        gutter = image.crop((center-9, 596, center+9, 602)).convert("L")
        if gutter.getextrema()[1] - gutter.getextrema()[0] < 6:
            raise AssertionError(f"Missing split divider in resize-{name}")


def exit_header(directory, name, code):
    """Check the rendered exit field against the live version of this same pane."""
    def load(state):
        with Image.open(directory / f"{state}.png") as image:
            return image.convert("L").resize((1280, 800))

    before = load("status-acknowledged" if name == "status-exited" else "pty-live")
    after = load(name)
    field = (120, 56, 169, 72)
    # The final stroke of "0" reaches x=161 at 100% scaling. Check the
    # first digit separately and look for a second only inside its own cell.
    first = sum(after.crop((156, 56, 162, 72)).histogram()[:200])
    second = sum(after.crop((164, 56, 169, 72)).histogram()[:200])
    if (sum(before.crop(field).histogram()[:200]) > 5
            or sum(after.crop(field).histogram()[:200]) < 95
            or first < 8 or (second > 6) != (code == 37)):
        raise AssertionError(f"Missing or premature Exited {code} in {name}")


def header_centers(directory):
    """Split Right button centers in the 1280 x 800 AppKit reference windows."""
    for state, x, y in (("main-light", 1158, 64.5), ("tabs-left", 1158, 25.5),
                        ("pane-compact", 1167, 56.5)):
        with Image.open(directory / f"{state}.png") as image:
            grid = image.convert("L").resize((1280, 800))
        bg = grid.getpixel((x, int(y) - 9))
        ink = [(u + .5, v + .5, max(0, bg - grid.getpixel((u, v)) - 2))
               for u in range(x - 9, x + 9) for v in range(int(y) - 9, int(y) + 9)]
        total = sum(p[2] for p in ink)
        if not total or any(abs(sum(p[k] * p[2] for p in ink) / total - target) > .65
                            for k, target in enumerate((x, y))):
            raise AssertionError(f"Split Right button off center in {state}")


def local_status(directory):
    """Check foreground selection, process rows, unread indicator and live terminal output."""
    exit_header(directory, "status-exited", 37)
    with Image.open(directory / "status-exit-caption.png") as over_exit, \
            Image.open(directory / "status-exit-handle.png") as over_handle:
        delta = ImageChops.difference(over_exit.convert("RGB").resize((1280, 800)),
                                      over_handle.convert("RGB").resize((1280, 800)))
        # Font metrics can shift the start of Exited by a few pixels.
        # Check the whole glyph run, excluding the rounded end of the title.
        caption = over_exit.convert("RGB").resize((1280, 800)).getchannel("R")
        first = next((x for x in range(118, 130)
                      if caption.crop((x, 54, x + 1, 74)).getextrema()[0] < 220), None)
        if first is None or delta.crop((first, 54, first + 50, 74)).getbbox():
            raise AssertionError("Title hover moved or highlighted the exit code")
        if delta.crop((17, 54, 34, 74)).getchannel("R").getextrema()[1] < 25:
            raise AssertionError("Exit label and pane title were treated as one drag handle")
    with Image.open(directory / "status-acknowledged-menu.png") as popup, \
            Image.open(directory / "status-acknowledged.png") as previous:
        menu = popup.convert("L").resize((1280, 800))
        before = previous.convert("L").resize((1280, 800))
        if ImageChops.difference(menu, before).crop((18, 82, 280, 159)).getbbox():
            raise AssertionError("Acknowledging the error changed earlier shell output")
        split = sum(menu.crop((625, 480, 722, 576)).histogram()[:150])
        reset = sum(menu.crop((625, 668, 722, 694)).histogram()[:150])
        if split < 350 or reset < 120:
            raise AssertionError("Right-click acknowledgement did not show the terminal menu")

    # The left pane is 24% wide. Long title and path must yield to the
    # complete exit field, while the action buttons and final line stay visible.
    with Image.open(directory / "status-exited.png") as full, \
            Image.open(directory / "status-exited-split.png") as split:
        label = full.convert("L").resize((1280, 800)).crop((120, 55, 168, 73))
        narrow = split.convert("L").resize((1280, 800))
        if not any(sum(ImageChops.difference(label, narrow.crop((x, 55, x + 48, 73)))
                       .histogram()[28:]) < 25 for x in range(117, 134)):
            raise AssertionError("Exit code truncated in a narrow split")
        # Check all five controls independently. Counting only the darkest
        # pixels across the row is sensitive to antialiasing and lets one
        # heavy glyph mask a missing neighbour.
        for x in (195, 219, 243, 267, 291):
            icon = narrow.crop((x - 8, 56, x + 8, 73))
            bg = narrow.getpixel((x, 55))
            if sum(icon.histogram()[:bg - 22]) < 20:
                raise AssertionError(f"Missing header control at x={x} on exit")
        line = (17, 154, 130, 167)
        last = narrow.crop(line)
        before = full.convert("L").resize((1280, 800)).crop(line)
        if (sum(last.histogram()[:200]) < 50
                or sum(ImageChops.difference(before, last).histogram()[28:]) > 24):
            raise AssertionError("Missing or changed last terminal output after split")
    for state in ("question", "processes", "grouped", "done", "acknowledged"):
        with Image.open(directory / f"status-{state}.png") as shot:
            view = shot.convert("RGB").resize((1280, 800))
        gray = view.convert("L")
        if (gray.getpixel((392, 21)) < gray.getpixel((643, 21))) != (state in ("done", "acknowledged")):
            raise AssertionError(f"Local task focus moved at the wrong time in {state}")
        r, g, b = view.getpixel((1196, 18))
        if (b > r + 70) != (state == "question"):
            raise AssertionError(f"Incorrect local unread dot in {state}")
        if state in ("processes", "grouped"):
            r, g, b = view.getpixel((1150, 95))
            if b - g < 70 or gray.crop((1010, 88, 1100, 104)).getextrema()[1] < 205:
                raise AssertionError(f"Missing selected activity record in {state}")
            for y in (166, 210):
                if (gray.crop((1013, y-6, 1065, y+6)).getextrema()[0] < 150) != (state == "processes"):
                    raise AssertionError(f"Wrong number of local process rows in {state}")
        if state in ("done", "acknowledged"):
            if gray.crop((15, 117, 163, 139)).getextrema()[0] > 110:
                raise AssertionError(f"Missing terminal completion text in {state}")
            # Leave the first cell out. Before input the live block cursor
            # occupies that cell on the line which will show "Input K".
            if (gray.crop((29, 143, 74, 153)).getextrema()[0] < 150) != (state == "acknowledged"):
                raise AssertionError(f"Missing keyboard response in {state}")


def activity_badges(directory):
    """Unseen tab dots follow the tab channel independently of the shell overlay."""
    for name, visible in (("badge-unread", True), ("badge-tabs-off", False)):
        with Image.open(directory / f"{name}.png") as shot:
            view = shot.convert("RGB").resize((1280, 800))
        for box in ((30, 100, 45, 127), (162, 11, 183, 26)):
            dots = sum(1 for r, g, b in view.crop(box).getdata() if b > r + 65 and b > g + 28)
            if (dots > 16) != visible:
                raise AssertionError(f"{name} has {dots} blue pixels in {box}")
    for count in (0, 1, 10, 11, 99, 256):
        with Image.open(directory / f"badge-taskbar-{count}.png") as icon:
            assert icon.size == (32, 32)
            assert bool(icon.getchannel("A").getbbox()) == bool(count)
        with Image.open(directory / f"badge-tray-{count}.png") as icon:
            assert icon.size == (32, 32) and icon.getpixel((26, 26)) == (52, 199, 89, 255)


def terminal_ime(directory):
    """Check actual terminal pixels independently of the input handler's geometry."""
    def shot(name):
        with Image.open(directory / f"ime-{name}.png") as image:
            return image.convert("RGB").resize((1280, 800))
    idle, hidden, selection, cancel, wrap, commit = map(
        shot, ("idle", "hidden", "selection", "cancel", "wrap", "commit"))
    def delta(a, b, region=(30, 90, 275, 170)):
        return ImageChops.difference(a.crop(region), b.crop(region))
    box = delta(idle, hidden).getbbox()
    if not box or box[2] - box[0] < 45 or box[3] - box[1] < 8:
        raise AssertionError("Hidden VT cursor suppressed marked text")
    if not delta(hidden, selection).getbbox():
        raise AssertionError("Changing the marked selection did not repaint")
    if delta(idle, cancel).getbbox():
        raise AssertionError("Cancel left marked text behind")
    if delta(idle, shot("ended")).getbbox():
        raise AssertionError("Native IME end left a stale mark")
    edge = ImageChops.difference(shot("edge"), commit).crop((1200, 700, 1280, 800)).getbbox()
    if not edge or edge[3] - edge[1] < 8:
        raise AssertionError("Missing last-column preedit")
    start, end, clear = map(shot, ("tall-start", "tall-end", "tall-cancel"))
    for region in [(0, 30, 180, 140), (0, 700, 180, 800)]:
        if not delta(start, end, region).getbbox() or not delta(end, clear, region).getbbox():
            raise AssertionError(f"Missing multi-line composition at {region}")
    palette = ImageChops.difference(shot("palette-long"), shot("palette-end"))
    # A 330-point palette leaves 272 points between the magnifier and right inset.
    changed = palette.crop((510, 98, 795, 127)).getbbox()
    if not changed or changed[0] > 10 or changed[2] < 276 or changed[3] - changed[1] < 10:
        raise AssertionError("Long palette composition did not disappear")
    folded = ImageChops.difference(wrap, commit)
    left = folded.crop((0, 700, 180, 800)).getbbox()
    right = folded.crop((1100, 700, 1280, 800)).getbbox()
    if not left or not right or left[1] <= right[1]:
        raise AssertionError("Marked text did not wrap from the penultimate row to the last")


def settings_sliders(directory):
    """Verify the painted position, active state and the two sidebar track layouts."""
    def frame(state):
        with Image.open(directory / f"slider-{state}.png") as image:
            return image.convert("RGB").resize(SETTINGS_SIZE)

    # Sample above the labels. Press feedback belongs to the segment where
    # tracking started and must not commit a new selection on secondary up.
    frames = {name: frame(name) for name in (
        "maximum", "segment-tip", "segment-held", "segment-out", "segment-return",
        "segment-cancel", "limited", "icons-tip", "right", "above-again", "inactive")}
    for state, im in frames.items():
        expected = {"limited": 1, "icons-tip": 1, "right": 2, "inactive": -1}.get(state, 0)
        for index, x in enumerate((465, 552, 651)):
            r, g, b = im.getpixel((x, 324))
            if (b - r > 130) != (index == expected):
                raise AssertionError(f"Wrong segment selection in {state} at {x}")
        held = im.getpixel((552, 324))[1] < 190
        if state.startswith("segment-") and held != (state in ("segment-held", "segment-return")):
            raise AssertionError(f"Segment did not follow the initiating press in {state}")
    for state, base, box in (("segment-tip", "maximum", (560, 335, 625, 355)),
                             ("icons-tip", "limited", (365, 381, 606, 396))):
        diff = ImageChops.difference(frames[state].crop(box), frames[base].crop(box))
        if sum(diff.convert("L").histogram()[36:]) < 100:
            raise AssertionError(f"Missing help in {state}")
    region = (430, 315, 710, 429)
    for state in ("above-again", "segment-cancel"):
        if ImageChops.difference(frames[state].crop(region), frames["maximum"].crop(region)).getbbox():
            raise AssertionError(f"Five-icon layout changed after {state}")

    # The 1x bar sits on half points, leaving half-coverage samples on
    # BOTH long edges. Compare the active track in the screen color space.
    for mode, page in (("restored", "settings-interface"), ("dark", "settings-interface-dark")):
        with Image.open(directory / f"slider-{mode}.png") as im, Image.open(BASELINES / f"{page}.png") as ref:
            mac = srgb_reference(ref).resize(SETTINGS_SIZE, Image.Resampling.BOX)
            win = im.convert("RGB").resize(SETTINGS_SIZE, Image.Resampling.BOX)
            # Check both halves of each track and thumb. GPUI can lose
            # the bottom sample on D3D even with the right logical bounds.
            if im.size == SETTINGS_SIZE:
                mac_luma, win_luma = mac.convert("L"), win.convert("L")
                for x, y in ((683, 227), (683, 243), (701, 368), (701, 384), (628, 405), (628, 423)):
                    ref_y, win_y = mac_luma.getpixel((x, y)), win_luma.getpixel((x, y))
                    if abs(ref_y - win_y) > 13:
                        raise AssertionError(f"{mode} control edge at {x},{y} expected {ref_y}, got {win_y}")
            points = [(465, 321), (565, 414)]
            if im.size == SETTINGS_SIZE:
                points += [(465, 317), (465, 345), (565, 412), (565, 416)]
            for point in points:
                if max(abs(a-b) for a, b in zip(mac.getpixel(point), win.getpixel(point))) > 14:
                    raise AssertionError(f"Segment or slider edge in {mode} at {point} differs from macOS")
            for box in ((438, 324, 455, 339), (517, 324, 535, 339), (612, 324, 630, 339)):
                delta = ImageChops.difference(mac.crop(box), win.crop(box))
                error = sum((i % 256) * n for i, n in enumerate(delta.histogram())) / (3 * delta.width * delta.height)
                if error > (22 if im.size == SETTINGS_SIZE else 42):
                    raise AssertionError(f"{mode} segment symbol at {box} differs by {error:.2f}")

    def thumb(view, x, y, left=530, right=695):
        white = [i for i in range(left, right) if min(view.getpixel((i, y))) > 245]
        if not 6 <= len(white) <= 11 or abs((white[0] + white[-1]) / 2 - x) > 1.5:
            raise AssertionError(f"Expected slider thumb at {(x, y)}, got {white}")

    for suffix, x, y in (("minimum", 538, 415), ("maximum", 688, 415), ("restored", 628, 415),
                         ("dark", 628, 415), ("right", 688, 377), ("above-again", 688, 415),
                         ("limited", 688, 377), ("drag", 588, 377),
                         ("size", 588, 377), ("inactive", 588, 377), ("zh", 688, 377)):
        with Image.open(directory / f"slider-{suffix}.png") as shot:
            view = shot.convert("RGB").resize(SETTINGS_SIZE)
        thumb(view, x, y)
        r, g, b = view.getpixel((558, y))
        if suffix == "inactive":
            if max(r, g, b) - min(r, g, b) > 10 or not 145 <= r <= 175:
                raise AssertionError("Inactive slider retained its tint")
        elif (b - g > 45) != (suffix != "minimum"):
            raise AssertionError(f"Slider fill at {suffix} has color {(r, g, b)}")
        if suffix in ("drag", "limited", "size", "zh"):
            thumb(view, {"drag": 652, "limited": 502, "size": 604, "zh": 604}[suffix], 547, 490, 685)
            if suffix != "limited" and view.crop((692, 539, 710, 557)).convert("L").getextrema()[0] > 155:
                raise AssertionError(f"Missing sidebar reset arrow in {suffix}")


def titles_boot(executable, directory, env):
    """Use a recording PTY peer in its own window and profile."""
    with tempfile.TemporaryDirectory(prefix="titles-", dir=directory) as scratch:
        env = dict(env, FUGUE_GPUI_DEV_DIR=scratch, FUGUE_GPUI_CAPTURE="titles")
        subprocess.run([str(executable)], cwd=ROOT, env=env, timeout=75, check=True)
        if not (Path(scratch) / "passed.txt").exists():
            raise RuntimeError("The pane and tab title checks did not finish")
        for prefix in ("titles", "icons"):
            for shot in Path(scratch).glob(f"{prefix}-*.png"):
                shutil.copy2(shot, directory / shot.name)


def cursor_boot(executable, directory, env):
    """Use a recording PTY peer in its own window and profile."""
    with tempfile.TemporaryDirectory(prefix="cursor-", dir=directory) as scratch:
        env = dict(env, FUGUE_GPUI_DEV_DIR=scratch, FUGUE_GPUI_CAPTURE="cursor")
        subprocess.run([str(executable)], cwd=ROOT, env=env, timeout=75, check=True)
        if not (Path(scratch) / "passed.txt").exists():
            raise RuntimeError("The terminal cursor checks did not finish")
        for pattern in ("cursor-*.png", "strip-motion-*.png"):
            for shot in Path(scratch).glob(pattern):
                shutil.copy2(shot, directory / shot.name)


def ime_boot(executable, directory, env):
    """Use a recording PTY peer in its own window and profile."""
    with tempfile.TemporaryDirectory(prefix="ime-", dir=directory) as scratch:
        env = dict(env, FUGUE_GPUI_DEV_DIR=scratch, FUGUE_GPUI_CAPTURE="ime")
        subprocess.run([str(executable)], cwd=ROOT, env=env, timeout=75, check=True)
        if not (Path(scratch) / "passed.txt").exists():
            raise RuntimeError("The terminal IME checks did not finish")
        for shot in Path(scratch).glob("ime-*.png"):
            shutil.copy2(shot, directory / shot.name)


def slider_boot(executable, directory, env):
    """Changing defaults and deactivating the window need an isolated settings profile."""
    with tempfile.TemporaryDirectory(prefix="sliders-", dir=directory) as scratch:
        env = dict(env, FUGUE_GPUI_DEV_DIR=scratch, FUGUE_GPUI_CAPTURE="sliders")
        subprocess.run([str(executable)], cwd=ROOT, env=env, timeout=75, check=True)
        if not (Path(scratch) / "passed.txt").exists():
            raise RuntimeError("The settings slider checks did not finish")
        for shot in Path(scratch).glob("slider-*.png"):
            shutil.copy2(shot, directory / shot.name)


def badge_boot(executable, directory, env):
    """Only this isolated launch needs a live notification-area icon."""
    with tempfile.TemporaryDirectory(prefix="badges-", dir=directory) as scratch:
        env = dict(env, FUGUE_GPUI_DEV_DIR=scratch, FUGUE_GPUI_CAPTURE="badges")
        subprocess.run([str(executable)], cwd=ROOT, env=env, timeout=100, check=True)
        if not (Path(scratch) / "passed.txt").exists():
            raise RuntimeError("The taskbar and tray checks did not finish")
        for image in Path(scratch).glob("badge-*.png"):
            shutil.copy2(image, directory / image.name)


def activity_alerts(directory):
    """Tab feedback is immediate and independent of the delayed notification."""
    for state in ("blocked", "idle", "error", "open"):
        with Image.open(directory / f"alert-{state}.png") as shot:
            view = shot.convert("RGB").resize((1280, 800))
        def dots(box):
            counts = view.crop(box).getcolors(2000)
            blue = sum(n for n, (r, g, b) in counts if b > r + 65 and b > g + 28)
            red = sum(n for n, (r, g, b) in counts if r > g + 70 and r > b + 45)
            return blue > 16, red > 16
        if dots((30, 100, 45, 127)) != (state == "blocked", state == "error"):
            raise AssertionError(f"Unexpected tab unread indicator for {state}")
        if dots((162, 11, 183, 26))[0] != (state in ("blocked", "error")):
            raise AssertionError(f"Unexpected activity button badge for {state}")
        if (view.getpixel((193, 91))[0] < view.getpixel((193, 122))[0]) != (state == "open"):
            raise AssertionError(f"Notification focus changed early for {state}")
        if (view.crop((95, 109, 158, 135)).convert("L").getextrema()[0] < 184) != (state == "blocked"):
            raise AssertionError(f"Unexpected question text for {state}")


def terminal_notices(directory):
    """Check the anchor, enabled and disabled indicators, and translated dark mode."""
    for state in ("default", "off", "chinese"):
        with Image.open(directory / f"notice-{state}.png") as shot:
            view = shot.convert("RGB").resize(SETTINGS_SIZE)
        gray = view.convert("L")
        for top, bottom in [(349, 371), (390, 411), (447, 469), (482, 500), (504, 521), (533, 555)]:
            low, high = gray.crop((244, top, 554, bottom)).getextrema()
            if high - low < 50:
                raise AssertionError(f"Notification row missing at {top} in {state}")
        if (gray.getpixel((595, 486)) < 128) != (state == "chinese"):
            raise AssertionError(f"Notification card appearance in {state}")
        for y in (360, 400, 501):
            r, g, b = view.getpixel((680, y))
            if (b - g > 40) != (y != 501 or state != "off"):
                raise AssertionError(f"Unexpected notification switch in {state} at {y}")


def palette_catalog(directory):
    """Require the selection, text and checkmark to move together after reopening."""
    frames = {}
    for name, top in (("pinned", 152), ("spaces", 136), ("workspace", 152), ("machine", 152),
                      ("machine-zh", 156), ("interface", 136), ("interface-saved", 166),
                      ("cursor", 136), ("cursor-saved", 166), ("fade", 226), ("fade-saved", 196),
                      ("updates", 166), ("updates-saved", 136),
                      ("updates-zh", 166), ("updates-zh-saved", 196),
                      ("force", 152), ("force-saved", 152), ("filtered", 136), ("chinese", 196)):
        with Image.open(directory / f"palette-catalog-{name}.png") as shot:
            image = shot.convert("RGB").resize((1280, 800))
        gray = frames[name] = image.convert("L")
        for y in (top + 2, top + 24):
            r, g, b = image.getpixel((741, y))
            if b - max(r, g) < 42:
                raise AssertionError(f"No selected background in {name}")
        for x0, x1 in [(489, 590), (774, 790)]:
            if x0 == 774 and name in ("force", "force-saved", "filtered"):
                continue
            low, high = gray.crop((x0, top + 4, x1, top + 24)).getextrema()
            if high - low < 65:
                raise AssertionError(f"Missing selected text or checkmark in {name} at {x0}")
    for y in (144, 286):
        if frames["pinned"].crop((490, y-6, 555, y+6)).getextrema()[0] > 175:
            raise AssertionError(f"Missing pinned or commands heading at {y}")
    with Image.open(directory / "palette-catalog-accent.png") as shot:
        accent = shot.convert("RGB").resize((1280, 800))
        # Both spellings are visible. Down selects the tab, leaving the
        # unselected session's matched title in accent ink.
        if not any(b - max(r, g) > 45 for r, g, b in accent.crop((490, 151, 525, 180)).getdata()):
            raise AssertionError("No matching accent in the session name")
        if not any(b - max(r, g) > 45 for r, g, b in accent.crop((617, 200, 630, 240)).getdata()):
            raise AssertionError("The matching tab was not selected")
    verb = (490, 155, 547, 178)
    if frames["force"].crop(verb).tobytes() == frames["force-saved"].crop(verb).tobytes():
        raise AssertionError("Force cursor action did not change its verb")
    if frames["chinese"].getpixel((600, 143)) > 80:
        raise AssertionError("Chinese cursor picker lost its dark background")


def shared_preferences(directory):
    """Check the rendered terminal edge in both windows, including inactive frames."""
    frames = {}
    for step, edge in (("collapsed", 1271), ("expanded", 1002), ("above", 1271),
                       ("restored", 1039), ("input", 1002)):
        with Image.open(directory / f"shared-{step}.png") as shot:
            frame = frames[step] = shot.convert("L").resize((1280, 800))
        dark = step in ("collapsed", "expanded")
        if (frame.getpixel((320, 500)) < 90) != dark:
            raise AssertionError(f"Missed shared color scheme in {step}")
        low, high = frame.crop((edge-2, 305, edge+3, 375)).getextrema()
        if high - low < 6:
            raise AssertionError(f"Wrong local sidebar width in {step}")
        low, high = frame.crop((1100, 70, 1232, 98)).getextrema()
        if (high - low > 55) != (edge < 1200):
            raise AssertionError(f"Wrong sidebar visibility in {step}")
    if frames["input"].crop((22, 66, 109, 80)).getextrema()[0] > 190:
        raise AssertionError("Missing PTY echo after switching layout and changing font size")


def mirror_history(directory):
    """Check the actual pixels while the origin window appends rows on a shared PTY."""
    def shot(state):
        with Image.open(directory / f"mirror-history-{state}.png") as capture:
            return capture.convert("RGB").resize((1280, 800))

    def selection(view):
        pixels = view.crop((9, 82, 85, 99)).getcolors(2000)
        return sum(count for count, (r, g, b) in pixels if b - r > 15 and b - g > 27)

    before, after, live, resumed = map(shot, ("before", "after", "live", "resumed"))
    # Ignore the frame, thumb and toolbar, which legitimately change as the history grows.
    delta = ImageChops.difference(before, after).crop((12, 83, 1210, 745))
    if delta.getbbox() is not None:
        raise AssertionError(f"Mirror moved during output at {delta.getbbox()}")
    if selection(after) < 270 or selection(resumed) > 40:
        raise AssertionError("Selection should stay on the first history row until local input")
    for name, frame in (("live", live), ("resumed", resumed)):
        delta = ImageChops.difference(after, frame).convert("L").crop((8, 82, 420, 710))
        if sum(delta.histogram()[22:]) < 2000:
            raise AssertionError(f"Mirror history test missed the {name} redraw")

    # The source first follows the last 26 rows of a 50-row terminal.
    # Check the actual command and response pixels, including the new prompt.
    def measured(state):
        with Image.open(directory / f"mirror-history-{state}.png") as raw:
            return raw.convert("L").resize((1280, round(raw.height * 1280 / raw.width)))

    pinned, short, tall = map(measured, ("pinned", "short", "tall"))
    if pinned.size != short.size or tall.height - short.height < 285:
        raise AssertionError(f"Expected two different mirror heights: {pinned.size}, {short.size}, {tall.size}")

    def ink(frame, row, left, right):
        y = 84 + 14 * row
        return sum(frame.crop((left, y, right, y + 14)).histogram()[:188])

    if ink(pinned, 25, 220, 450) < 155:
        raise AssertionError("Last command is clipped while the taller mirror owns the PTY")
    for image, row in ((short, 23), (tall, 25)):
        if (ink(image, row, 220, 450) < 155 or ink(image, row + 1, 17, 110) < 125
                or ink(image, row + 1, 120, 450) > 15 or ink(image, row + 2, 17, 180) < 100):
            raise AssertionError(f"Missing mirror command, row count or prompt at row {row + 1}")


def window_move(directory):
    """Distinguish moving a live tab from sharing the entire source strip."""
    frames = {}
    for name in WINDOW_MOVE_STEPS:
        with Image.open(directory / f"window-move-{name}.png") as shot:
            frames[name] = shot.convert("L").resize((1280, 800))
    # Both windows were released at (640, 230) with a grip 30 points
    # left of centre. Measure the actual lifted surface independently of
    # the HWND position assertions in visual_presentation.rs.
    for key in ("preview", "local-preview"):
        preview = frames[key]
        region = preview.crop((360, 80, 950, 390))
        bg = preview.getpixel((940, 380))
        area = region.point(lambda p: 255 if p > bg + 1 else 0).getbbox()
        expected = (146, 36, 474, 264)
        if not area or any(abs(a-b) > 3 for a, b in zip(area, expected)):
            raise AssertionError(f"{key} missed its card centre or top edge at {area}")
        if preview.crop((512, 121, 680, 145)).getextrema()[0] > 175:
            raise AssertionError(f"{key} has no title")
    # Capture the source behind the destination. The icon, title and
    # frozen terminal must stay in place and all three must disappear.
    phases = ("release", "fading", "revealed")
    if any((directory / f"window-move-{phase}.png").exists() for phase in phases):
        for phase in phases:
            with Image.open(directory / f"window-move-{phase}.png") as shot:
                frames[phase] = shot.convert("L").resize((1280, 800))
        for region in ((517, 121, 544, 143), (548, 120, 680, 141), (515, 145, 610, 180)):
            original = frames["preview"].crop(region)
            released = frames["release"].crop(region)
            delta = ImageChops.difference(original, released)
            if sum(delta.histogram()[24:]) > 16:
                raise AssertionError(f"Tear-off jumped on release at {region}")
            def ink(img):
                return sum(max(0, 230-i)*n for i, n in enumerate(img.histogram()))
            before = ink(released)
            fading = ink(frames["fading"].crop(region))
            if before < 500 or not 0.12*before < fading < 0.6*before:
                raise AssertionError(f"Missing fade in {region}: {before} to {fading}")
        if frames["revealed"].crop((484, 96, 856, 372)).getextrema()[0] < 231:
            raise AssertionError("Preview or shadow remained after 200 ms")
    command = frames["palette"].crop((483, 156, 662, 176))
    if command.getextrema()[0] > 150 or command.getextrema()[1] < 240:
        raise AssertionError("No highlighted Move Tab to New Window action")
    for name in ("source", "new-tab", "closed"):
        screen = frames[name]
        if screen.getpixel((300, 12)) > 235 or screen.getpixel((540, 12)) < 245:
            raise AssertionError(f"{name} lost the second tab selection")
    for name in ("destination", "input"):
        screen = frames[name]
        if screen.getpixel((300, 12)) < 245 or screen.crop((480, 12, 650, 34)).getextrema()[0] < 235:
            raise AssertionError(f"Unexpected extra tab in {name}")
    if frames["input"].crop((17, 121, 106, 136)).getextrema()[0] > 155:
        raise AssertionError("No response in the moved terminal")
    if frames["closed"].crop((17, 97, 113, 116)).getextrema()[0] > 155:
        raise AssertionError("The original terminal stopped responding")
    if frames["reopen-source"].crop((218, 15, 387, 33)).tobytes() == frames["reopen-moved"].crop((218, 15, 387, 33)).tobytes():
        raise AssertionError("Independent windows restored the same tab label")


def server_labels(directory):
    """Check the painted selection and QR frames alongside the native copy and decode assertions."""
    from PIL import ImageChops
    if (directory / "passed.txt").read_text(encoding="utf8") != "Server label checks passed":
        raise RuntimeError("The settings label checks did not finish")
    frames = {}
    for state in ("lan", "masked", "masked-range", "shown", "shown-range", "changed",
                  "relay", "relay-range", "sessions", "retry", "web-qr", "web-closed"):
        with Image.open(directory / f"server-labels-{state}.png") as shot:
            scale = shot.width / SETTINGS_SIZE[0]
            frames[state] = shot.convert("L").resize(SETTINGS_SIZE)

    def delta(a, b, box):
        return ImageChops.difference(frames[a].crop(box), frames[b].crop(box))

    for state in ("masked", "shown"):
        changed = delta(state, state + "-range", (405, 410, 687, 510))
        bounds = changed.getbbox()
        if not bounds or not 40 <= bounds[3] - bounds[1] <= 44 or sum(changed.histogram()[15:]) < 8700:
            raise AssertionError(f"The three-line pairing selection is missing in {state}")
    if sum(delta("masked", "shown", (539, 430, 685, 510)).histogram()[15:]) < 200:
        raise AssertionError("The end of the pairing link did not change on reveal")
    relay = (245, 506, 522, 541)
    if sum(delta("relay", "relay-range", relay).histogram()[15:]) < 3100:
        raise AssertionError("The two-line relay highlight is missing")
    if delta("relay-range", "sessions", relay).getbbox():
        raise AssertionError("The relay selection changed on an unrelated refresh")
    if sum(delta("sessions", "retry", relay).histogram()[15:]) < 3100:
        raise AssertionError("Stale relay status after reconnect")
    for state in ("lan", "masked", "shown", "changed", "web-qr"):
        web = state == "web-qr"
        long_link = state in ("masked", "shown")
        top = 383 if long_link else 391
        box = (255, 400, 411, 556) if web else (245, top, 393, top + 148)
        tile = frames[state].crop(box)
        matrix = tile.point(lambda p: 255 if p < 40 else 0).crop((5, 5, tile.width-5, tile.height-5))
        bounds = matrix.getbbox()
        # Each fixture has a known number of modules. Measure only the
        # matrix, excluding the surrounding white padding and border.
        modules = 41 if web else 61 if long_link else 33
        pitch = int((140 if web else 132) * scale / modules)
        expected = modules * pitch / scale
        if not bounds or any(abs(size - expected) > 3 for size in
                             (bounds[2]-bounds[0], bounds[3]-bounds[1])):
            raise AssertionError(f"Unexpected QR matrix size in {state}: {bounds}")
    if sum(delta("web-closed", "retry", (240, 300, 710, 535)).histogram()[30:]) > 350:
        raise AssertionError("Hiding the Web Shell QR did not restore the original position")


def shortcut_groups(directory):
    """Validate grouped headings, editable controls, fixed arguments and actual appearance changes."""
    frames = {}
    for name in SHORTCUT_GROUP_STEPS:
        size = (1280, 800) if name.startswith("scheme-") else (740, 572)
        with Image.open(directory / f"shortcut-groups-{name}.png") as shot:
            frames[name] = shot.convert("L").resize(size)
    for name, count in (("split", 5), ("focus", 6), ("move", 4), ("tabs", 2), ("dark", 5)):
        frame = frames[name]
        for i in range(count + 1):
            y = 210 + 39 * i
            for x0, x1 in [(245, 358), (575, 691) if i else (691, 711)]:
                low, high = frame.crop((x0, y - 10, x1, y + 10)).getextrema()
                if high - low < 60:
                    raise AssertionError(f"Missing {name} shortcut or group on row {i}")
    if frames["record"].crop((555, 278, 702, 298)).getextrema()[1] < 235:
        raise AssertionError("Second split action did not show the recorder")
    for name in ("import", "import-zh"):
        row = frames[name]
        for box in [(245, 200, 370, 220), (692, 200, 712, 220)]:
            lo, hi = row.crop(box).getextrema()
            if hi - lo < 55:
                raise AssertionError(f"Missing theme import title or help icon in {name}")
        lo, hi = row.crop((565, 200, 684, 220)).getextrema()
        if hi - lo > 30:
            raise AssertionError(f"Theme import unexpectedly shows a recording control in {name}")
    for name, count in (("resize", 1), ("mode", 3), ("appearance", 1), ("session", 1)):
        for i in range(count):
            y = 210 + 40 * i
            if frames[name].crop((692, y - 10, 712, y + 10)).getextrema()[0] > 165:
                raise AssertionError(f"Missing argument help in {name} on row {i}")
    for name, count in (("close", 1), ("updates", 2), ("idle", 1)):
        for i in range(count):
            y = 210 + 39 * i
            for x0, x1 in ((245, 398), (530, 708)):
                low, high = frames[name].crop((x0, y - 11, x1, y + 11)).getextrema()
                if high - low < 55:
                    raise AssertionError(f"Missing shortcut title or key in {name} on row {i}")
    for i in range(5):
        y = 247 + 34 * i
        for x0, x1 in [(263, 316), (333 if i else 373, 450)]:
            if frames["send"].crop((x0, y - 8, x1, y + 8)).getextrema()[0] > 165:
                raise AssertionError(f"Missing shell shortcut on row {i + 1}")
    for locale in ("action-zh", "action-en"):
        # The shortcut action adds a result row with a breadcrumb and detail.
        lo, hi = frames[locale].crop((240, 100, 680, 169)).getextrema()
        if hi - lo < 60:
            raise AssertionError(f"Missing configured shortcut in {locale}")
    for a, b in (("action-absent", "action-zh"), ("action-en", "action-theme")):
        diff = ImageChops.difference(frames[a], frames[b]).crop((236, 60, 712, 248))
        if diff.getextrema()[1] < 60:
            raise AssertionError(f"Settings did not redraw from {a} to {b}")
    for point in ((640, 32), (460, 280), (830, 730)):
        if frames["scheme-light"].getpixel(point) - frames["scheme-dark"].getpixel(point) < 130:
            raise AssertionError(f"Mode change did not reach {point}")


def tab_keys(directory):
    """Check the active pill, the current terminal output and shortcut editor."""
    frames = {}
    for name in TAB_KEY_STEPS:
        with Image.open(directory / f"tab-keys-{name}.png") as shot:
            frames[name] = shot.convert("L").resize((1280, 800))
    outputs = set()
    for name, x in (("first", 300), ("last", 540), ("eleven", 1110), ("ninth", 940), ("queued", 410)):
        frame = frames[name]
        if frame.getpixel((x, 12)) < 245 or frame.getpixel((x - 110 if x > 300 else 540, 12)) > 245:
            raise AssertionError(f"Incorrect active tab in {name}")
        if frame.crop((17, 98, 133, 110)).getextrema()[0] > 145:
            raise AssertionError(f"Terminal prompt missing after {name}")
        outputs.add(frame.crop((131, 84, 147, 96)).tobytes())
    if len(outputs) != 5:
        raise AssertionError("The switched terminal retained an earlier workspace number")
    if frames["palette"].getpixel((640, 160)) > 155:
        raise AssertionError("Shortcut dismissed the palette")
    with Image.open(directory / "tab-keys-shortcut.png") as shot:
        settings = shot.convert("L").resize((740, 572))
    for i in range(9):
        y = 263 + 34 * i
        badge = settings.crop((267, y - 8, 309, y + 8))
        argument = settings.crop((322, y - 8, 381, y + 8))
        if badge.getextrema()[0] > 150 or argument.getextrema()[0] > 160:
            raise AssertionError(f"Missing tab binding or argument on row {i + 1}")
    if settings.crop((376, 529, 385, 542)).getextrema()[0] > 175:
        raise AssertionError("Missing index -1 on the final row")


def pane_keys(directory):
    """Check measured keyboard movement and the physical terminal minimum."""
    frames = {}
    for name in PANE_KEY_STEPS:
        with Image.open(directory / f"pane-keys-{name}.png") as shot:
            frames[name] = shot.convert("L").resize((1280, 800))
    palette = frames["palette"]
    for box in ((490, 155, 614, 176), (744, 155, 794, 176)):
        ink = palette.crop(box)
        if ink.getextrema()[0] > 145 or sum(ink.histogram()[208:]) < 20:
            raise AssertionError("New Floating Pane title or configured shortcut missing")
    for name, x in (("equal", 640), ("default", 703), ("mode", 452), ("limit", 1008), ("queued", 272)):
        frame = frames[name]
        for edge in (x - 5, x + 4):
            if frame.crop((edge - 1, 190, edge + 2, 191)).getextrema()[0] >= 235:
                raise AssertionError(f"{name} split missing at {edge}")
        if frame.crop((18, 84, 115, 110)).getextrema()[0] >= 180:
            raise AssertionError(f"Agent output vanished in {name}")
    for name, y in (("float", 419), ("float-up", 385)):
        frame = frames[name]
        if frame.crop((466, y - 2, 467, y + 2)).getextrema()[1] < 26:
            raise AssertionError(f"{name} floating divider missing near {y}")
        if frame.crop((18, y + 38, 110, y + 52)).getextrema()[1] < 165:
            raise AssertionError(f"No text below the floating divider in {name}")
    docked = frames["docked"]
    for edge in (635, 644):
        if docked.crop((edge - 1, 128, edge + 2, 129)).getextrema()[1] < 26:
            raise AssertionError("The new tiled pane is missing behind the floating terminal")
    if docked.crop((465, 380, 467, 425)).getextrema()[1] >= 25:
        raise AssertionError("The old split remained inside the floating group after docking")


def float_drag(directory, *, tip_directory=None):
    """Check the painted layer, including separately captured native tips."""
    if tip_directory is None:
        tip_directory = directory
    frames = {}
    for name in FLOAT_DRAG_STEPS:
        with Image.open(directory / f"float-drag-{name}.png") as shot:
            frames[name] = shot.convert("L").resize((1280, 800))
    # Look for the Find selection paint in each of the three editors.
    # A minimized group leaves the final CJK grapheme selected below it.
    # Restoring selects the lower member, the resize grip focuses the upper.
    regions = ((911, 94, 1004, 118), (422, 304, 511, 329), (422, 476, 511, 502))
    for name, expected in (("find-minimized", (14, 0, 0)),
                           ("find-restored", (0, 0, 59)),
                           ("find-edge", (0, 27, 0))):
        with Image.open(directory / f"float-drag-{name}.png") as shot:
            paint = shot.convert("RGB").resize((1280, 800))
        for box, width in zip(regions, expected):
            field = paint.crop(box)
            # Isolated tinted font pixels do not form a selection band.
            columns = sum(sum(b - g > 20 and g < 225 for r, g, b in
                              field.crop((x, 0, x + 1, field.height)).getdata()) >= 9
                          for x in range(field.width))
            if abs(columns - width) > max(2, width * 0.2):
                raise AssertionError(f"{name} selection at {box} spans {columns}, expected {width}")

    for name, left, top, right, bottom in (
        ("idle", 348, 196, 892, 538), ("corner", 348, 196, 918, 561),
        ("release", 348, 196, 940, 576), ("minimum", 632, 196, 892, 538),
        ("moved", 238, 260, 782, 602), ("group", 238, 260, 782, 602),
        ("restored", 238, 260, 782, 602),
        ("group-grip-drag", 136, 135, 1068, 713),
        ("group-grip-release", 152, 135, 1068, 713),
    ):
        frame = frames[name]
        x = (left + right) // 2
        for a, b, dx, dy in [(left, 310, 1, 0), (right - 1, 310, -1, 0),
                             (x, top, 0, 1), (x, bottom - 1, 0, -1)]:
            strip = [frame.getpixel((a + dx * n, b + dy * n)) for n in (-1, 0, 1)]
            if min(strip) >= 232 or frame.getpixel((a + dx * 4, b + dy * 4)) < 235:
                raise AssertionError(f"Missing {name} edge at {a}, {b}")
    for name, y, left, right in [("minimized", 765, 1085, 1258), ("hover", 765, 1082, 1261),
                                 ("left-window", 765, 1085, 1258),
                                 ("dark", 773, 1092, 1267)]:
        row = frames[name]
        pixels = [x for x in range(1050, 1270) if row.getpixel((x, y)) > (24 if name == "dark" else 250)]
        if not pixels or abs(min(pixels) - left) > 1 or abs(max(pixels) - right) > 1:
            raise AssertionError(f"Unexpected capsule size or position at {name}")
    for name in ("hover", "left-window", "transparent", "held", "held-out", "held-return"):
        ink = sum(frames[name].crop((1050, 716, 1278, 746)).histogram()[:186])
        if ink > 50:
            raise AssertionError(f"Unexpected restore hint ink in {name}: {ink}")
    # The monitor may extend below the workspace. PrintWindow excludes
    # owned windows, so inspect that surface when the tip projects outside.
    for name in ("tip", "program-long"):
        if native_tip_visible(tip_directory, "float-drag-" + name):
            continue
        with Image.open(tip_directory / f"float-drag-{name}.png") as shot:
            inline = shot.convert("L").resize((1280, 800))
        ink = sum(inline.crop((1050, 716, 1278, 746)).histogram()[:186])
        if ink <= 50:
            raise AssertionError(f"Missing restore hint in {name}: {ink}")
    # In the idle capsule the 20 pt program slot starts 10 pt from the left,
    # followed by an 8 pt gap and one line of text. A wider icon slot would
    # steal space from the tail of the path.
    caption = frames["minimized"]
    first = next((x for x in range(1115, 1160)
                  if min(caption.crop((x, 758, x + 1, 773)).getdata()) < 150), -1)
    if abs(first - 1123) > 2:
        raise AssertionError(f"Minimized title starts at {first}, expected 1123")
    for name in ("program-accent", "program-theme"):
        diff = ImageChops.difference(frames["program-long"], frames[name])
        if sum(diff.crop((1088, 753, 1116, 777)).histogram()[24:]) < 45:
            raise AssertionError(f"{name} did not recolor the minimized shell icon")
        if diff.crop((1118, 753, 1250, 777)).getextrema()[1] > 4:
            raise AssertionError(f"{name} moved the title or directory")
    long = frames["program-long"]
    if long.crop((1216, 756, 1240, 775)).getextrema()[0] > 195:
        raise AssertionError("Long minimized directory missing its visible tail")
    if long.crop((1198, 757, 1239, 774)).getextrema()[0] < 88:
        raise AssertionError("Minimized path must retain the secondary text color")
    if sum(long.crop((1248, 755, 1256, 775)).histogram()[:195]):
        raise AssertionError("Long minimized directory painted into the trailing padding")
    if frames["program-empty"].crop((1214, 756, 1250, 775)).getextrema()[0] < 215:
        raise AssertionError("Stale directory after a program change")
    # Sampling just the icon/label excludes the shadow and the background
    # pane. The hover transform must survive a press and reverse on exit.
    def contrast(name):
        lo, hi = frames[name].crop((1096, 754, 1187, 776)).getextrema()
        return hi - lo

    for name in ("held", "held-return"):
        if not 0.35 <= contrast(name) / max(1, contrast("hover")) <= 0.67:
            raise AssertionError(f"Restore press feedback missing in {name}")
    for name in ("transparent", "held-out"):
        delta = ImageChops.difference(frames[name], frames["minimized"]).crop((1070, 747, 1270, 785))
        if sum(delta.histogram()[12:]) > 12:
            raise AssertionError(f"Unexpected restore hover in {name}")
    for x in (924, 1108):
        if frames["tab-return"].crop((x-8, 762, x+25, 784)).getextrema()[1] < 185:
            raise AssertionError(f"Minimized group disappeared after a tab switch at {x}")
    for name, x in (("two", 919), ("sliding", 995), ("remaining", 1103)):
        # Track the light program glyph on the first dark capsule as it
        # slides 184 points right during the second capsule's fade.
        left = next((col for col in range(884, 1268)
                     if sum(frames[name].getpixel((col, y)) > 200 for y in range(764, 781)) >= 10), -1)
        if abs(left - x) > 2:
            raise AssertionError(f"Floating capsule at {left}, expected {x} during {name}")
    if frames["zoom"].crop((18, 84, 118, 110)).getextrema()[0] >= 175:
        raise AssertionError("Floating terminal content disappeared after zoom")
    # At 70 ms the backdrop interpolates from the entire group, but
    # the active card comes from the lower half. Its sibling stays behind.
    for name, left, top, text in (
        ("group-zooming", 143, 171, (146, 303, 222, 325)),
        ("group-zoomed", 9, 47, (15, 84, 104, 99)),
        ("group-unzooming", 105, 135, (108, 244, 194, 262)),
        ("group-grip-held", 105, 135, (108, 244, 194, 262)),
    ):
        frame = frames[name]
        x = next((x for x in range(400) if frame.getpixel((x, 512)) >= 244), -1)
        y = next((y for y in range(40, 320) if frame.getpixel((440, y)) >= 244), -1)
        if abs(x - left) > 2 or abs(y - top) > 2:
            raise AssertionError(f"Floating backdrop shifted during {name}: {x}, {y}")
        if sum(frame.crop(text).histogram()[:170]) < 110:
            raise AssertionError(f"Agent text vanished during {name}")
        if frame.crop((260, 290, 416, 369)).getextrema()[0] < 235:
            raise AssertionError(f"Outgoing sibling painted over the active pane during {name}")
    for name, text in (("minimizing", (255, 465, 339, 487)), ("restoring", (255, 485, 332, 500))):
        frame = frames[name]
        if not 125 < frame.crop(text).getextrema()[0] < 205:
            raise AssertionError(f"Expected partially visible floating terminal at {name}")
        if not 243 < frame.crop((1091, 750, 1260, 780)).getextrema()[1] < 253:
            raise AssertionError(f"Expected a fading restore capsule at {name}")
    done = (249, 483, 276, 494)
    if frames["group"].crop(done).getextrema()[0] < 200 or frames["restored"].crop(done).getextrema()[0] >= 150:
        raise AssertionError("Output written while minimized was not painted on restore")
    if frames["dark-restored"].crop((248, 482, 277, 496)).getextrema()[1] < 160:
        raise AssertionError("Agent output disappeared after compact restore")


def pane_fade(directory):
    """Black and white ANSI cells expose the actual opacity independent of the backdrop."""
    frames = {}
    for name in PANE_FADE_STEPS:
        with Image.open(directory / f"pane-fade-{name}.png") as shot:
            frames[name] = shot.convert("L").resize((1280, 800))
    for name, left, right in [
            ("off", 1, 1), ("surface", 1, 1), ("content", 1, .6), ("both", 1, .6),
            ("header", 1, .6), ("inactive", .85, .5), ("inactive-disabled", 1, .6),
            ("compact-inactive", .6, .6), ("glass-inactive", .8, .5),
            ("pane-glass-inactive", .5, .5), ("pane-glass", 1, .8),
            ("output", 1, .6), ("refocused", .6, 1)]:
        frame = frames[name]
        y = 82 if name == "compact-inactive" else 92
        for x, alpha in [(54, left), (700, right)]:
            contrast = (frame.getpixel((x + 110, y)) - frame.getpixel((x, y))) / 255
            if abs(contrast - alpha) > .035:
                raise AssertionError(f"{name} at {x},{y} expected {alpha}, got {contrast:.3f}")
    base = frames["off"].getpixel((980, 250))
    paper = frames["surface"].getpixel((980, 250))
    if abs(base - paper) < 2 or abs(frames["both"].getpixel((980, 250)) - paper) > 1:
        raise AssertionError("Inactive paper must be stable when content fade is enabled")
    for name, area in (("output", (657, 130, 808, 147)), ("refocused", (657, 147, 808, 163))):
        if sum(frames[name].crop(area).histogram()[:180]) < 30:
            raise AssertionError(f"Terminal update missing in {name}")


def divider(directory):
    """Verify actual hit-band pixels separately from the split ratio and PTY checks."""
    pane_fade(directory)
    from PIL import ImageChops
    frames = {}
    for name in DIVIDER_STEPS:
        with Image.open(directory / f"divider-{name}.png") as shot:
            frames[name] = shot.convert("RGB").resize((1280, 800))
    # TerminalTheme resolves neutral chrome without changing the Classic
    # terminal palette. Sample away from text and the cursor in both panes.
    for name, window, selected in (
        ("system-light", (236, 236, 238), (250, 250, 250)),
        ("system-dark", (36, 36, 38), (58, 58, 60)),
    ):
        for point, color in (((1000, 23), window), ((365, 13), selected)):
            actual = frames[name].getpixel(point)
            if max(abs(a - b) for a, b in zip(actual, color)) > 2:
                raise AssertionError(f"{name} chrome at {point}: {actual}, expected {color}")
    for box in ((18, 83, 425, 220), (665, 83, 1040, 220)):
        if ImageChops.difference(frames["idle"], frames["system-light"]).crop(box).getbbox():
            raise AssertionError("System chrome changed Classic terminal colors")
    for box in ((300, 7, 410, 39), (960, 10, 1040, 32), (21, 83, 416, 165)):
        if ImageChops.difference(frames["idle"], frames["system-restored"]).crop(box).getbbox():
            raise AssertionError(f"Switching back from glass left stale colors at {box}")
    for prefix, bounds, point in [("", (636, 70, 644, 768), (640, 340)),
                                  ("row-", (24, 416, 1256, 424), (300, 418))]:
        idle = frames[prefix + "idle"]
        hover = frames[prefix + "hover"]
        actual = ImageChops.difference(idle, hover).getbbox()
        if not actual or any(abs(a - b) > 1 for a, b in zip(actual, bounds)):
            raise AssertionError(f"Unexpected {prefix}divider highlight {actual}, expected {bounds}")
        if any(abs((255 + a) / 2 - b) > 3 for a, b in zip(idle.getpixel(point), hover.getpixel(point))):
            raise AssertionError(f"Unexpected {prefix}divider highlight opacity")
    for name, baseline in (("left-window", "idle"), ("reentered", "hover")):
        area = (620, 54, 660, 784)
        if ImageChops.difference(frames[name].crop(area), frames[baseline].crop(area)).getbbox():
            raise AssertionError(f"Stale divider highlight in {name}")
    # Sample away from all text and corners, on both sides of the 1-point line.
    def gray(name, x, y):
        return sum(frames[name].getpixel((x, y))) / 3

    for name, x, y, vertical in (("glass-light", 640, 370, True), ("glass-dark", 300, 420, False),
                                 ("glass-floating", 600, 367, False)):
        center = gray(name, x, y)
        for delta in (-2, 2):
            side = gray(name, x + delta * vertical, y + delta * (not vertical))
            if (center - side if name == "glass-dark" else side - center) < 75:
                raise AssertionError(f"Missing high-contrast glass divider at {name}: {center}, {side}")
    for name, x, y, vertical in (("glass-dark", 300, 420, False), ("glass-light", 640, 370, True),
                                 ("glass-floating", 600, 367, False)):
        for direction in (-1, 1):
            def near(distance):
                return gray(name, x + distance * direction * vertical, y + distance * direction * (not vertical))
            if abs(near(1) - near(3)) > 6:
                raise AssertionError(f"Extra pane edge beside the glass separator at {name}")
    for name, x, y in (("glass-dark-hover", 300, 417), ("glass-floating-hover", 600, 364)):
        plain = gray(name.removesuffix("-hover"), x, y)
        if abs(gray(name, x, y) - (plain + 255) / 2) > 5:
            raise AssertionError(f"Missing glass divider highlight at {name}")
    if gray("glass-dark-inactive", 300, 417) > 90 or gray("glass-dark-inactive", 300, 420) >= gray("glass-dark", 300, 420):
        raise AssertionError("Window deactivation must clear the band and dim the dark separator")
    if gray("glass-dark-theme", 300, 420) >= gray("glass-dark", 300, 420) or gray("glass-light-theme", 640, 370) <= gray("glass-light", 640, 370):
        raise AssertionError("Theme tint must use the theme material recipe")
    for name, x in [("idle", 640), ("drag", 740), ("limit", 1008), ("release", 776),
                    ("double", 776), ("balanced", 640)]:
        frame = frames[name].convert("L")
        for edge in (x - 5, x + 4):
            if frame.crop((edge - 1, 330, edge + 2, 331)).getextrema()[0] >= 235:
                raise AssertionError(f"Missing {name} vertical divider edge at {edge}")
        if frame.crop((17, 84, 108, 110)).getextrema()[0] > 175:
            raise AssertionError(f"Agent output vanished at {name}")
    for name, y in [("row-hover", 420), ("row-drag", 340), ("row-release", 320)]:
        frame = frames[name].convert("L")
        if frame.crop((300, y - 2, 301, y + 2)).getextrema()[0] < 95:
            raise AssertionError(f"Missing {name} horizontal highlight at {y}")


def sidebar_resize(directory):
    """Verify the rendered seam, terminal text and traffic lights throughout a drag."""
    for name, width, height in (
        ("sidebar-resize-frame-left", 1040, 800),
        ("sidebar-resize-frame-right", 1040, 800),
        ("sidebar-resize-frame-minimum", 760, 440),
        ("window-limit-background", 800, 440),
        ("window-limit-columns", 1068, 440),
    ):
        with Image.open(directory / f"{name}.png") as image:
            if abs(image.width / image.height - width / height) > 0.01:
                raise AssertionError(f"Wrong workspace size at {name}: {image.size}")
            frame = image.convert("RGB").resize((width, height))
        # All five captures use the comfortable pane style.
        for x, expected in zip((25, 48, 71), ((255, 92, 96), (250, 200, 0), (53, 199, 89))):
            if any(abs(a - b) > 6 for a, b in zip(frame.getpixel((x, 25)), expected)):
                raise AssertionError(f"Traffic lights moved at {name}")
        if name == "window-limit-columns":
            for x in (264,532,800):
                if frame.crop((x+5,10,x+90,42)).convert("L").getextrema()[0] > 175:
                    raise AssertionError(f"Missing pane header at {x} in minimum-width split")
    for name, width in SIDEBAR_WIDTHS.items():
        with Image.open(directory / f"sidebar-resize-{name}.png") as image:
            viewport = 800 if name in ("protected", "bottom", "returned") else 1280
            if abs(image.width / image.height - viewport / 800) > 0.01:
                raise AssertionError(f"Unexpected window size at {name}: {image.size}")
            frame = image.convert("RGB").resize((viewport, 800))
        compact = name.startswith("right-") or name == "hidden"
        center = 19 if compact else 25
        for i, expected in enumerate(((255, 92, 96), (250, 200, 0), (53, 199, 89))):
            actual = frame.getpixel((center + 23 * i, center))
            if any(abs(a - b) > 6 for a, b in zip(actual, expected)):
                raise AssertionError(f"Window control {i} shifted while resizing {name}")
        if name == "opening":
            # The stationary sidebar toggle occupies x=99..114. The moving
            # header should leave a gap before the agent icon at x=130.
            gray = frame.convert("L")
            if (gray.crop((98, 17, 115, 34)).getextrema()[0] > 190
                    or gray.crop((118, 17, 128, 34)).getextrema()[0] < 216
                    or gray.crop((130, 17, 149, 34)).getextrema()[0] > 190):
                raise AssertionError("The moving pane icon must clear the sidebar toggle")
        row = frame.crop((0, 335, viewport, 336)).getchannel("R")
        if name == "hidden":
            if row.crop((3, 0, viewport - 3, 1)).getextrema()[1] > 18:
                raise AssertionError("Hidden sidebar still occupies terminal space")
        else:
            edge = viewport - width if compact else width
            # The sidebar and terminal use distinct surfaces on either side of the divider.
            seam = row.crop((edge - 3, 0, edge + 4, 1))
            if compact:
                if seam.getextrema()[1] < 18 or row.getpixel((edge + 8, 0)) >= row.getpixel((edge - 8, 0)):
                    raise AssertionError(f"Expected dark sidebar at x={edge} in {name}")
            elif seam.getextrema()[0] > 238 or row.getpixel((edge - 8, 0)) >= row.getpixel((edge + 8, 0)):
                raise AssertionError(f"Expected light sidebar at x={edge} in {name}")
        start, top = (0, 38) if compact else (width, 46)
        # The server is still 58 rows tall in a 56-row viewport. The last
        # line comes into view when selected and Home restores both top lines.
        if name == "bottom":
            last = frame.crop((start + 8, 753, start + 111, 782)).convert("L")
            if sum(last.histogram()[:185]) < 75:
                raise AssertionError("Missing selection at the bottom of the held terminal")
            continue
        for dy in (0, 13):
            text = frame.crop((start + 8, top + dy, start + 109, top + dy + 12)).convert("L")
            ink = sum(text.histogram()[92:] if compact else text.histogram()[:185])
            if ink < 75:
                raise AssertionError(f"Terminal text disappeared in {name} at {top + dy}")


def sidebar_hosts(directory):
    """Offline rows, keyboard selection, retry colors and the two empty lists."""
    import runpy
    runpy.run_path(str(SCENARIOS))["windows_workspace_host_error"](directory)
    frames = {}
    for step in OFFLINE_STEPS:
        with Image.open(directory / f"offline-{step}.png") as shot:
            frames[step] = shot.convert("RGB").resize((1280, 800))

    idle, hover = frames["idle"], frames["hover"]
    area = ImageChops.difference(idle, hover).crop((0, 124, 240, 197)).getbbox()
    if not area or any(abs(a - b) > 2 for a, b in zip(area, (10, 13, 229, 52))):
        raise AssertionError(f"Hover did not cover the 39 pt offline row: {area}")
    arrow = (201, 149, 216, 164)
    if hover.crop(arrow).getchannel("R").getextrema()[0] + 25 >= idle.crop(arrow).getchannel("R").getextrema()[0]:
        raise AssertionError("Hovering over the label must brighten the reconnect glyph")
    def darkest(step, box):
        return frames[step].crop(box).getchannel("G").getextrema()[0]

    create = (211, 51, 231, 71)
    for key, hovering in (("idle", "local-header"), ("idle", "find-header"),
                          ("empty", "empty-hover")):
        if darkest(key, create) < 210 or darkest(hovering, create) > 130:
            raise AssertionError(f"New Session must appear only on hover in {key}")
    def accent(step, box):
        return sum(b - g > 20 for _, g, b in frames[step].crop(box).getdata())

    # The last glyph of local-测 stays selected while using the sidebar.
    selection = (945, 56, 961, 78)
    for step in ("find-header", "find-folded", "find-activity", "empty", "create-held"):
        if accent(step, selection) < 140:
            raise AssertionError(f"Lost the Find selection in {step}")
    if accent("find-menu", (78, 157, 250, 178)) < 1800:
        raise AssertionError("The offline menu must receive Home while Find is open")
    sheet_name, query = (447, 346, 788, 369), (682, 49, 730, 69)
    if accent("edit-sheet", sheet_name) < 3000 or accent("edit-sheet", query) > 80:
        raise AssertionError("The host editor must take selection from Find")
    if accent("edit-return", sheet_name) > 80 or accent("edit-return", query) < 400:
        raise AssertionError("Closing the host editor must return focus to Find")
    if darkest("create-held", create) - darkest("empty-hover", create) < 25:
        raise AssertionError("Missing host creation press feedback")
    if darkest("reconnect-held", arrow) - darkest("hover", arrow) < 25:
        raise AssertionError("Missing reconnect press feedback")
    if darkest("local-folded", arrow) < 210 or darkest("local-folded", (201, 91, 216, 106)) > 155:
        raise AssertionError("Collapsing the local machine must move the offline row up by 58pt")
    for state in ("local-menu", "remote-menu"):
        # The translated title may cover any single point in the highlight.
        fill = frames[state].crop((78, 69, 252, 88))
        if sum(b - r > 40 and r - g > 15 for r, g, b in fill.getdata()) < 2000:
            raise AssertionError(f"Home did not select the creation action in {state}")
    if darkest("remote-menu", (68, 174, 205, 202)) > 170:
        raise AssertionError("Remote machine actions are missing from the menu")

    for state, y in (("menu", 167), ("remove", 231)):
        red, green, blue = frames[state].getpixel((270, y))
        if blue < red + 40 or red < green + 15:
            raise AssertionError(f"Missing selection in {state}")
    if sum(n for n, (r, g, b) in frames["menu"].crop((88, 220, 218, 241)).getcolors(3000)
           if r - max(g, b) > 70) < 80:
        raise AssertionError("Remove Host must be marked as destructive")
    r, g, b = frames["edit"].getpixel((1080, 186))
    if b - r < 100:
        raise AssertionError("Compact menu did not open to the left of the window edge")

    for step, dot, label in (("retry", (23, 157), (32, 158, 198, 171)),
                             ("compact", (1062, 146), (1070, 147, 1236, 161))):
        frame = frames[step]
        r, g, b = frame.getpixel(dot)
        orange = sum(n for n, (r, g, b) in frame.crop(label).getcolors(3000) if r - b > 50 and r - g > 25)
        if not (r > 230 and 125 < g < 185 and b < 30 and orange > 120):
            raise AssertionError(f"Missing orange retry indicator or label in {step}")
    if frames["compact"].crop((1210, 132, 1230, 147)).getchannel("R").getextrema()[1] < 135:
        raise AssertionError("Long host name lost its trailing identifier")
    if max(frames["lost"].getpixel((1062, 146))) > 140:
        raise AssertionError("Disconnected host must return to a neutral status dot")

    widths = {}
    for state in ("none", "empty"):
        frame = frames[state].crop((1, 73 if state == "empty" else 49, 239, 265))
        bounds = ImageChops.difference(frame, Image.new("RGB", frame.size, frame.getpixel((2, 17)))).getbbox()
        if not bounds or abs(bounds[0] + bounds[2] - frame.width) > 4 or not 24 <= bounds[1] <= 32:
            raise AssertionError(f"Missing or misaligned empty host message in {state}: {bounds}")
        widths[state] = bounds[2] - bounds[0]
    if widths["none"] + 18 >= widths["empty"]:
        raise AssertionError("Empty selection and unavailable hosts need different labels")


def sidebar_footer(directory):
    """Check the filter capsule, host selection and both edges during motion."""
    frames = {}
    for step in FOOTER_STEPS:
        with Image.open(directory / f"footer-{step}.png") as shot:
            frames[step] = shot.convert("RGB").resize((1280, 800))

    def ink(step, x, y=775):
        return frames[step].crop((x - 7, y - 7, x + 7, y + 7)).getchannel("R").getextrema()

    def accent(step, box):
        return sum(n for n, (r, g, b) in frames[step].crop(box).getcolors(512)
                   if b > r + 40 and r > g + 15)

    # Only the footer is common to the paired captures (the host fixtures
    # differ). At fractional DPI the divider and glyph can snap independently.
    # The right-side session popover leaves all three buttons at rest.
    # They should translate by the column origin without a separator inset.
    for key, reference in (*FOOTER_PAIRS.items(), ("footer-right-session", "tabs-left-dark")):
        offset = 1040 if key == "footer-right-session" else 0
        with Image.open(BASELINES / f"{reference}.png") as baseline, Image.open(directory / f"{key}.png") as shot:
            mac = srgb_reference(baseline).resize((1280, 800), Image.Resampling.BOX)
            win = srgb_reference(shot).resize((1280, 800), Image.Resampling.BOX)
            for x, y in FOOTER_CENTERS:
                box = (x-9, y-9, x+9, y+9)
                target = (x+offset-9, y-9, x+offset+9, y+9)
                diff = ImageChops.difference(mac.crop(box), win.crop(target))
                average = sum((i % 256) * n for i, n in enumerate(diff.histogram())) / (18*18*3)
                limit = 12 if shot.width == 1280 else 31
                if average > limit:
                    raise AssertionError(f"{key} button at {x} differs from macOS by {average:.2f} levels")

    for x, state in ((25, "hover"), (180, "tip-session"), (216, "tip-host")):
        if ink("idle", x)[0] - ink(state, x)[0] < 22:
            raise AssertionError(f"Missing button tint in {state}")
    if ink("new-held", 180)[0] - ink("tip-session", 180)[0] < 40:
        raise AssertionError("New Session should dim while pressed")
    if ink("filter-padding", 25)[0] - ink("hover", 25)[0] < 20:
        raise AssertionError("The filter button still owns the capsule padding")
    if ink("filter-padding", 25)[0] > 180 or ink("new-held", 216) != ink("idle", 216):
        raise AssertionError("A neighbouring footer glyph incorrectly changed during hover or press")

    idle = frames["idle"]
    # A 24pt header precedes each session stack. The second machine
    # follows the 26pt session + 32pt tab and 10pt inter-machine gap.
    for y in (61, 153):
        if idle.crop((10, y-8, 110, y+8)).getchannel("G").getextrema()[0] > 170:
            raise AssertionError(f"Missing machine label at y={y}")
    folded = frames["remote-folded"]
    if ImageChops.difference(idle, folded).crop((12, 75, 221, 129)).getbbox():
        raise AssertionError("Folding a remote machine moved the local terminal")
    if folded.crop((10, 219, 228, 256)).getchannel("G").getextrema()[0] < 210:
        raise AssertionError("Collapsed sessions still occupy the bottom of the host list")
    if frames["remote-header"].crop((211, 143, 231, 163)).getchannel("G").getextrema()[0] > 150:
        raise AssertionError("Missing remote creation button")
    bounds = ImageChops.difference(idle, frames["hover"]).crop((0, 756, 240, 800)).getbbox()
    if not bounds or any(abs(a - b) > 2 for a, b in zip(bounds, (10, 4, 162, 34))):
        raise AssertionError(f"Filter hover should expand to a 30 pt capsule, got {bounds}")
    if ImageChops.difference(idle, frames["left-window"]).crop((0, 756, 240, 800)).getbbox():
        raise AssertionError("The filter capsule stayed open after window exit")
    if ImageChops.difference(idle, frames["drag-filter"]).crop((45, 762, 150, 787)).getbbox():
        raise AssertionError("Dragging over the filter prematurely expanded the capsule")

    # Hover belongs to the whole row, but only the pressed button dims.
    def brightest(step, box):
        return frames[step].getchannel("G").crop(box).getextrema()[1]

    for box, held, unchanged in [
        ((40, 698, 105, 714), "host-held", "check-held"),
        # The antialiased border is painted over the fill, so sample the interior.
        ((179, 701, 189, 711), "check-held", "host-held"),
    ]:
        regular = brightest("host-hover", box)
        if regular - brightest(held, box) < 30 or abs(regular - brightest(unchanged, box)) > 5:
            raise AssertionError(f"Host label and check box must have separate press feedback in {held}")
        if abs(regular - brightest("host-cross", box)) > 5:
            raise AssertionError("Dragging from a host label to its check box left it pressed")
    for step in ("host-hover", "host-held", "host-cross", "check-held"):
        if frames[step].getpixel((155, 706))[1] > 155:
            raise AssertionError(f"Missing host row hover in {step}")
    for key, x in (("filter", 43), ("session", 180), ("host", 216), ("clear", 184)):
        if native_tip_visible(directory, "footer-tip-" + key):
            continue
        area = frames["tip-" + key].crop((max(0, x-44), 730, x+44, 751)).getchannel("G")
        if sum(area.histogram()[:180]) < 45:
            raise AssertionError(f"Missing footer tip above {key}")
    # Measure the title and shortcut together. Close Tab should stay a
    # short label even if the user has a binding for closing a tab.
    for key, box, low, high in (
        ("new-tab", (135, 102, 260, 123), 30, 65),
        ("collapse", (140, 102, 290, 123), 66, 105),
        ("close-tab", (155, 132, 271, 154), 36, 72),
        ("session", (80, 730, 290, 751), 103, 175),
        ("switch", (66, 50, 211, 66), 100, 144),
    ):
        ink_box = frames["tip-" + key].crop(box).getchannel("G").point(lambda v: 255 if v < 185 else 0).getbbox()
        if not ink_box or not low <= ink_box[2] - ink_box[0] <= high:
            raise AssertionError(f"Unexpected label or shortcut width in {key} at {ink_box}")
    if (not native_tip_visible(directory, "footer-tip-right-zh", dark=True)
            and frames["tip-right-zh"].crop((1192, 730, 1276, 751)).getchannel("G").getextrema()[1] < 80):
        raise AssertionError("Missing dark footer tip by the right edge")
    if max(ink("idle", x)[0] for x in (25, 180, 216)) > 180:
        raise AssertionError("Missing footer control")
    if not ImageChops.difference(frames["ime"], frames["filtered"]).crop((40, 781, 68, 786)).getbbox():
        raise AssertionError("Missing marked text underline")
    glyph = (17, 767, 33, 783)
    for state in ("filtered", "online", "local"):
        if accent(state, glyph) < 65:
            raise AssertionError(f"{state} should fill the filter icon")
    if accent("idle", glyph) > 10:
        raise AssertionError("Inactive filter should be neutral")
    # A query hides Add Remote Host and moves New Session into its slot.
    for before, after in (("idle", "filtered"), ("tip-session", "filtered-hover")):
        new = frames[before].crop((171, 766, 189, 784))
        moved = frames[after].crop((207, 766, 225, 784))
        if ImageChops.difference(new, moved).getchannel("R").getextrema()[1] > 20:
            raise AssertionError(f"New Session did not replace Add Remote Host in {after}")

    # Following a hidden target changes the pane badge without exposing
    # a collapsed remote session or clearing the host picker.
    for state in ("folded-target", "hidden-target"):
        if accent(state, (335, 16, 379, 35)) < 70:
            raise AssertionError(f"Missing remote host badge after navigating to {state}")
    if frames["folded-target"].crop((10, 219, 228, 256)).getchannel("G").getextrema()[0] < 210:
        raise AssertionError("Keyboard selection expanded the remote host")
    if accent("hidden-target", glyph) < 65 or accent("folded-target", glyph) > 10:
        raise AssertionError("Keyboard navigation changed the filter indicator")
    restored = frames["find-return"]
    selected = restored.crop((911, 54, 951, 81))
    if sum(n for n, (_, g, b) in selected.getcolors(1100) if b-g > 20) < 360:
        raise AssertionError("Canceling the host menu lost the pane's Find selection")
    if restored.crop((38, 766, 66, 783)).getchannel("G").getextrema()[0] > 145:
        raise AssertionError("The committed sidebar query disappeared on closing the menu")
    for state, expected in (("hosts", (True, True, True)), ("online", (True, True, False)),
                            ("only", (False, True, False)), ("multiple", (False, True, True))):
        # Hover inverts the box to white with an accent checkmark.
        visible = tuple(accent(state, (178, y - 6, 190, y + 6)) >= 4 for y in (678, 706, 734))
        if visible != expected:
            raise AssertionError(f"{state} selected {visible}, expected {expected}")
    if frames["online"].crop((10, 233, 229, 280)).getchannel("R").getextrema()[0] < 220:
        raise AssertionError("Offline host remained in online-only view")
    long_names = frames["session-long"].getchannel("G")
    for tail in [(222, 660, 250, 676), (192, 690, 219, 705), (237, 690, 274, 705)]:
        if long_names.crop(tail).getextrema()[0] > 180:
            raise AssertionError("A host suffix or Offline label was clipped")
    lo, hi = frames["session-held"].getchannel("G").crop((113, 726, 217, 740)).getextrema()
    if not (lo < 130 and 155 < hi < 222):
        raise AssertionError("Missing press feedback on Add Remote Host")
    for state, x in (("session", 270), ("session-long", 270), ("right-session", 1257)):
        r, g, b = frames[state].getpixel((x, 669))
        if g - max(r, b) < 60:
            raise AssertionError(f"Missing online marker in {state}")
    for state, frame in frames.items():
        for x in (25, 48, 71):
            if frame.getpixel((x, 25)) != idle.getpixel((x, 25)):
                raise AssertionError(f"{state} moved or faded the traffic lights")
    if not ink("reversed", 25)[0] < 150 < ink("closing", 25)[0] < 225:
        raise AssertionError("Left filter failed to fade and recover at the same location")
    if not ink("right-closing", 1065)[1] < 25 < ink("right-closing", 1256)[1] < ink("right", 1256)[1]:
        raise AssertionError("Right sidebar failed to clip from the inside edge")


def pane_motion(directory):
    """Inspect actual button coverage and layout at the ends of the spring."""
    import runpy
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_pane_exit_header"](directory)
    scenarios["windows_pane_header_reversal"](directory)

    def frame(name):
        with Image.open(directory / f"pane-motion-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    def icon(image, x):
        return image.crop((x - 7, 57, x + 7, 72)).getchannel("R").getextrema()[0]

    # A 400-column cap leaves the marker and the last-column cursor
    # short of this edge. The row background may extend into the padding.
    edge = frame("wide-grid").crop((1230, 86, 1263, 151))
    if sum(r < 50 and g > 150 and b < 145 for r, g, b in edge.getdata()) < 100:
        raise AssertionError("Terminal output beyond column 400 did not reach the right edge")
    if sum(b - g > 48 and b - r > 30 for r, g, b in edge.crop((23, 0, 33, 65)).getdata()) < 6:
        raise AssertionError("Missing cursor in the final column of the compact grid")

    idle = frame("idle")
    hover = frame("disabled")
    bounds = ImageChops.difference(idle, hover).crop((1238, 48, 1270, 80)).getbbox()
    if not bounds or any(abs(a - b) > 2 for a, b in zip(bounds, (5, 6, 27, 28))):
        raise AssertionError(f"Disabled header action needs a 22 pt hover circle, got {bounds}")
    if not icon(idle, 1158) < 200 < icon(hover, 1254) < icon(idle, 1254):
        raise AssertionError("Disabled glyph should remain faint while hovered")
    split = frame("split")
    if max(icon(split, x) for x in (1158, 1182, 1206, 1230, 1254)) >= 205:
        raise AssertionError("Split pane lacks active header controls")
    if split.getpixel((500, 340))[0] + 4 >= split.getpixel((820, 340))[0]:
        raise AssertionError("Split pane focus is missing")
    zoom = frame("zoom")
    if min(icon(zoom, x) for x in (1158, 1182, 1206)) <= 236 or max(icon(zoom, x) for x in (1230, 1254)) >= 205:
        raise AssertionError("Zoom must leave only Restore and Close")
    # The moving card stays centred at y=419. Its terminal ink stays
    # opaque throughout both directions, with no copy at the tiled origin.
    for name, top, neighbor in (("lifting", 109, 390), ("lifted", 196, 19), ("docking", 134, 284)):
        im = frame(name).convert("L")
        edge = [y for y in range(60, 780) if im.getpixel((284, y)) >= 244]
        if not edge or abs(min(edge) - top) > 3 or abs(max(edge) - (838 - top)) > 4:
            raise AssertionError(f"Layer position or opacity at {name}: {edge[:2]}, {edge[-2:]}")
        if sum(im.crop((17, top + 36, 175, top + 52)).histogram()[:125]) < 140:
            raise AssertionError(f"Terminal text faded while {name}")
        if im.crop((neighbor - 2, 55, neighbor + 21, 72)).getextrema()[0] >= 190:
            raise AssertionError(f"Adjacent pane didn't move during {name}")
        if name != "lifted" and im.crop((15, 53, 170, 100)).getextrema()[0] < 216:
            raise AssertionError(f"Duplicate pane remained under the moving header at {name}")
    created, ready = frame("created"), frame("created-rest")
    # The new terminal scales from 90% at the centre of the right-hand
    # frame. It should be lighter and inset on the way in.
    for image, x, y, low, high in ((created, 673, 219, 135, 190), (ready, 655, 206, 35, 105)):
        heading = image.crop((646, 198, 791, 266)).convert("L")
        box = heading.point(lambda v: 255 if v < 195 else 0).getbbox()
        if not box or abs(box[0] + 646 - x) > 3 or abs(box[1] + 198 - y) > 4:
            raise AssertionError(f"Unexpected new floating pane content offset {box}")
        if not low <= heading.getextrema()[0] <= high:
            raise AssertionError("New floating pane did not fade in")
    original = (15, 83, 180, 96)
    if (ImageChops.difference(created.crop(original), ready.crop(original)).getbbox()
            or ready.crop(original).convert("L").getextrema()[0] > 185):
        raise AssertionError("The original terminal changed under the new floating pane")
    restored = frame("restored")
    if ImageChops.difference(idle, restored).crop((1144, 52, 1268, 78)).getbbox():
        raise AssertionError("The original header was not restored")


def pane_drag(directory):
    """Check header hover feedback and drop geometry in logical window coordinates."""
    import runpy

    def frame(name):
        with Image.open(directory / f"pane-{name}.png") as shot:
            return shot.convert("RGB").resize((1280, 800))

    def sample(image, point, expected, tolerance=5):
        actual = image.getpixel(point)
        if max(abs(a - b) for a, b in zip(actual, expected)) > tolerance:
            raise AssertionError(f"Pane pixel {point} is {actual}, expected {expected}")

    runpy.run_path(str(SCENARIOS))["windows_pane_drag_interruption"](frame)
    idle = frame("header-idle")
    hidden = ("header-idle", "header-left-window", "drag-cancel")
    for state in (*hidden, "header-band", "header-handle", "header-reveal", "header-action", "header-return",
                  "header-shift", "header-middle", "header-over-title-held"):
        image = frame(state)
        for x in (522, 546, 570, 594, 618):
            icon = image.crop((x - 9, 55, x + 9, 75)).getchannel("R")
            visible = state not in hidden and not (state == "header-shift" and x == 522)
            if (icon.getextrema()[0] < 215) != visible:
                raise AssertionError(f"Incorrect control visibility in {state} at {x}")
        sample(image, (53, 56), (236, 233, 240) if state == "header-handle" else (240, 237, 244), 2)
        for x, hovered in ((517, ("header-action", "header-return")), (541, ("header-shift", "header-middle"))):
            sample(image, (x, 58), (233, 230, 237) if state in hovered else (240, 237, 244), 2)
        icon = ImageChops.difference(image, idle).crop((17, 55, 34, 74))
        if (icon.getchannel("R").getextrema()[1] > 25) != (state == "header-handle"):
            raise AssertionError(f"Wrong title drag icon in {state}")

    # Keep a press through a middle click and a pointer excursion. The
    # neighbouring control must not inherit it if the layout changes.
    def row_contrast(state):
        patch = frame("header-" + state).crop((539, 56, 555, 73)).getchannel("G")
        lo, hi = patch.getextrema()
        return hi - lo

    hover = row_contrast("down-hover")
    held = row_contrast("middle")
    if not (0.35 * hover <= held <= 0.66 * hover and abs(row_contrast("reenter") - held) <= 4
            and held < row_contrast("out") < hover and 0.82 * hover <= row_contrast("shift") <= 1.18 * hover):
        raise AssertionError("Incorrect pane button press, exit, re-entry or reassignment")

    for state, expected in (("header-tip", True), ("header-shift", False), ("header-left-window", False)):
        ink = frame(state).crop((469, 84, 617, 104)).getchannel("G")
        if (sum(ink.histogram()[:180]) > 80) != expected:
            raise AssertionError(f"Incorrect pane shortcut tip in {state}")
    dark = frame("header-dark")
    sample(dark, (53, 56), (15, 19, 25), 2)
    sample(dark, (105, 56), (9, 13, 19), 2)
    if dark.crop((510, 54, 630, 76)).getchannel("R").getextrema()[1] < 75:
        raise AssertionError("Missing dark background pane controls")

    # The preview covers the current target with a four-point inset, even if
    # the source will be removed and the resulting layout will expand.
    for name, bounds in {
        "swap": (649, 51, 1267, 787), "left": (649, 51, 958, 787),
        "right": (958, 51, 1267, 787), "up": (649, 51, 1267, 419),
        "down": (649, 419, 1267, 787), "cross": (13, 51, 640, 787),
        "cancel": None, "invalidated": None, "outside": None, "swapped": None, "stacked": None, "spring": None,
        "received": None, "new-tab": None,
    }.items():
        image = frame("drag-" + name)
        r, _, b = image.split()
        outline = ImageChops.subtract(b, r).point(lambda channel: 255 if channel > 190 else 0)
        actual = outline.getbbox()
        if bool(actual) != bool(bounds) or (bounds and any(abs(x-y) > 2 for x, y in zip(actual, bounds))):
            raise AssertionError(f"Wrong {name} preview bounds {actual}, expected {bounds}")
        if bounds:
            x, top, right, bottom = bounds
            y = bottom - 48
            sample(image, (x+12, y), (185, 213, 252))
            stroke = sum(outline.crop((x-3, y, x+6, y+1)).getdata()) / 255
            if not 1 <= stroke <= 3:
                raise AssertionError(f"Wrong {name} preview border width {stroke}")
    # The header updates during the press. The image beside the pointer
    # must preserve the program tile, label and extent captured at lift.
    start, renamed = frame("drag-swap"), frame("drag-snapshot")
    diff = ImageChops.difference(start, renamed)
    if not diff.crop((38, 54, 225, 74)).getbbox() or diff.crop((960, 351, 1150, 381)).getbbox():
        raise AssertionError("Drag chip changed when its terminal title changed")
    def check_tile(image, x, y):
        tile = image.crop((x + 11, y + 2, x + 37, y + 28))
        if sum(r > 165 and r - g > 40 and r - b > 45 for r, g, b in tile.getdata()) < 80:
            raise AssertionError(f"Missing orange program tile near {(x, y)}")
    check_tile(start, 960, 351)
    # The owned window includes twelve points of shadow around the same
    # captured chip. Normalize by height since the title determines its width.
    with Image.open(directory / "pane-drag-desktop.png") as surface:
        desktop = surface.convert("RGB").resize((round(surface.width * 54 / surface.height), 54))
    check_tile(desktop, 12, 12)
    sample(desktop, (21, 27), (234, 236, 237))
    if (directory / "pane-drag-return.png").is_file():
        # Halfway through the ease-out back to (56,64), 1/8 of the
        # displacement remains. The preview is cleared immediately.
        returning = frame("drag-return")
        check_tile(returning, 177, 153)
        if ImageChops.difference(returning, frame("drag-cancel")).crop((650, 421, 1270, 780)).getbbox():
            raise AssertionError("Cancelled split preview survived into the return animation")
    sample(frame("drag-left"), (731, 366), (234, 236, 237))
    sample(frame("drag-sidebar"), (161, 192), (43, 43, 46))
    sample(frame("drag-sidebar-received"), (161, 192), (9, 13, 19))


def session_restore(directory):
    """Inspect the selected tab, split geometry and minimized layer in both windows."""
    def frame(name, size=(1280, 800)):
        with Image.open(directory / f"{name}.png") as image:
            return image.convert("RGB").resize(size)

    def ink(image, box):
        lo, hi = image.crop(box).convert("L").getextrema()
        return hi - lo > 45

    for suffix, y in [("", 432), ("-on", 432), ("-zh", 446)]:
        image = frame("settings-restore" + suffix, SETTINGS_SIZE)
        if not all(ink(image, (244, top-8, 389, top+9)) for top in (y-36, y, y+31, y+63)):
            raise AssertionError("Missing restore heading, label or explanation")
        if (min(image.getpixel((704, y))) > 248) != bool(suffix):
            raise AssertionError("Restore preference and toggle disagree")
    for name in ("palette-restore-sessions", "palette-restore-disable"):
        image = frame(name)
        r, g, b = image.getpixel((484, 165))
        if b-g < 70 or not ink(image, (492, 157, 717, 175)):
            raise AssertionError("Missing selected restore command")

    for name in ("restore-editor", "restore-logs"):
        image = frame(name)
        editor = name == "restore-editor"
        # At mid-height the working directory can extend across the sample.
        # Compare both tab backgrounds above the labels, requiring a visible difference.
        delta = image.getpixel((408, 12))[0] - image.getpixel((632, 12))[0]
        if (delta if editor else -delta) < 10:
            raise AssertionError(f"{name} restored the wrong tab")
        # The custom split is at 36% of the inner canvas. Its right header is Build.
        strip = [image.getpixel((x, 303))[0] for x in range(453, 477)]
        if (max(strip) - min(strip) > 10) != editor:
            raise AssertionError(f"{name} restored the wrong split position")
        if editor and not ink(image, (477, 54, 533, 75)):
            raise AssertionError("The right pane lost its header")
        if ink(image, (1094, 755, 1210, 777)) != editor:
            raise AssertionError(f"{name} minimized pane visibility changed")
        if not editor and not ink(image, (155, 80, 420, 103)):
            raise AssertionError("Logs did not reopen in the saved subfolder")


def directory_palette(directory):
    """Use the four-folder Mac reference and the long list opened from the popup."""
    name = "palette-go-to-directory"
    with Image.open(BASELINES / f"{name}.png") as reference:
        expected = selected_row(reference)
        mac = srgb_reference(reference).resize((1280, 800), Image.Resampling.BOX)
        surface = reference.convert("RGB").resize((1280, 800))
    shots = [name, "directory-from-popup"]
    if (directory / "remote-directory.png").is_file():
        shots.append("remote-directory")
    for shot in shots:
        with Image.open(directory / f"{shot}.png") as capture:
            win = capture.convert("RGB").resize((1280, 800))
            actual = selected_row(capture, min_red=0 if shot != name else 50)
        if any(abs(x-y) > 3 for x, y in zip(actual, expected)):
            raise AssertionError(f"{shot} selection {actual}, expected {expected}")
        for y in (170, 200):
            top, bottom = win.getpixel((500, y-2)), win.getpixel((500, y+4))
            if top[1] < bottom[1] + 10 or bottom[2] < bottom[0] + 90:
                raise AssertionError(f"Missing directory icon gradient at y={y}")
            for delta in (-2, 2, 4):
                point = (500, y + delta)
                if max(abs(a-b) for a,b in zip(mac.getpixel(point), win.getpixel(point))) > 22:
                    raise AssertionError(f"{shot} folder gradient diverged at {point}")
        if shot == name:
            for p, ref, tolerance in [((640, 167), mac, 2), ((726, 167), mac, 2),
                                       ((490, 96), surface, 4), ((490, 109), surface, 4)]:
                if max(abs(a-b) for a,b in zip(ref.getpixel(p), win.getpixel(p))) > tolerance:
                    raise AssertionError(f"{shot} surface {win.getpixel(p)}, expected {ref.getpixel(p)} at {p}")


def remote_floating(directory):
    """Compare the floating surface and exposed shadow to the macOS frame."""
    def frame(path):
        with Image.open(path) as shot:
            return shot.convert("RGB").resize((1280, 800), Image.Resampling.BOX)

    reference = frame(BASELINES / "floating.png")
    points = ((840, 188), (840, 453), (639, 442), (648, 442), (720, 646))
    for name in ("remote-float", "remote-float-restored"):
        image = frame(directory / f"{name}.png")
        for x, y in points:
            colors = zip(image.getpixel((x, y)), reference.getpixel((x, y)))
            if max(abs(a - b) for a, b in colors) > 4:
                raise AssertionError(f"{name} shadow or fill changed at {x},{y}")
        # The sharpest luminance step just inside each edge is its border.
        # Do not include the terminal labels, which depend on the remote shell.
        def edge(im, axis, center):
            def green(i):
                point = (i, 451) if axis == "x" else (841, i)
                return im.getpixel(point)[1]
            at = max(range(center - 6, center + 7), key=lambda i: abs(green(i) - green(i - 1)))
            if abs(green(at) - green(at - 1)) < 5:
                raise AssertionError(f"{name} missing {axis} edge at {center}")
            return at
        for axis, center in (("x", 644), ("y", 195), ("y", 642)):
            if abs(edge(image, axis, center) - edge(reference, axis, center)) > 2:
                raise AssertionError(f"{name} misplaced floating {axis} edge near {center}")
    collapsed = frame(directory / "remote-float-minimized.png")
    if collapsed.crop((1084, 754, 1248, 778)).convert("L").getextrema()[0] > 160:
        raise AssertionError("Minimized floating terminal has no restore label")
    if collapsed.getpixel((639, 442))[1] < 240:
        raise AssertionError("Floating shadow remained after minimization")


def terminal_paths(directory):
    """Check the caret popup independently of the desktop's DPI and origin."""
    directory_palette(directory)
    if (directory / "remote-directory.png").is_file():
        remote_floating(directory)
    def ink(image, box):
        low, high = image.crop(box).convert("L").getextrema()
        return high - low > 40

    if (directory / "remote-directory.png").is_file():
        for state in ("list", "recent"):
            with Image.open(directory / f"remote-paths-{state}.png") as shot:
                remote = shot.convert("RGB").resize((360, 330))
            selected = [i for i in range(40, 308)
                        if remote.getpixel((9, i))[2] - remote.getpixel((9, i))[1] > 65]
            if selected != list(range(42, 66)):
                raise AssertionError(f"Remote {state} selection misplaced")
            for y in (42, 66, 90):
                if not ink(remote, (12, y+2, 30, y+22)) or not ink(remote, (36, y+2, 115, y+22)):
                    raise AssertionError(f"Missing remote {state} row at {y}")
            if ink(remote, (12, 116, 160, 135)):
                raise AssertionError("Recent path appeared twice or a hidden entry was shown")

    for name in (n for n in STATES if n.startswith("path-browser")):
        with Image.open(directory / f"{name}.png") as shot:
            if abs(shot.width * 330 - shot.height * 360) > 720:
                raise AssertionError(f"{name} should be 360 by 330 points")
            image = shot.convert("RGB").resize((360, 330))
        if not ink(image, (12, 13, 345, 32)) or not ink(image, (12, 310, 220, 325)):
            raise AssertionError(f"{name} is missing the input or keyboard guide")
        empty = name in ("path-browser-ime", "path-browser-ime-ended", "path-browser-empty")
        y = 282 if name == "path-browser-scroll" else 42
        selected = [i for i in range(40, 308)
                    if image.getpixel((9, i))[2] - image.getpixel((9, i))[1] > 65]
        scrolled = name in ("path-browser-wheel", "path-browser-drag", "path-browser-bottom", "path-browser-faded")
        if selected != ([] if empty or scrolled else list(range(y, y+24))):
            raise AssertionError(f"{name} has an incorrectly positioned selection")
        if empty:
            if not ink(image, (12, 65, 126, 86)):
                raise AssertionError(f"{name} is missing the empty result message")
        elif scrolled:
            if not ink(image, (36, 42, 138, 305)):
                raise AssertionError(f"{name} lost the visible path rows")
            bar = [y for y in range(42, 306) if max(image.getpixel((348, y))) < 208]
            if name.endswith("faded"):
                if bar:
                    raise AssertionError("Idle path thumb did not fade")
            else:
                if not 16 <= len(bar) <= 24:
                    raise AssertionError(f"{name} unexpected scroll thumb {bar}")
                low, high = {"path-browser-wheel": (44, 52), "path-browser-drag": (158, 176),
                             "path-browser-bottom": (283, 286)}[name]
                if not low <= min(bar) <= high:
                    raise AssertionError(f"{name} thumb top {min(bar)} outside {(low,high)}")
        elif not ink(image, (12, y+2, 30, y+22)) or not ink(image, (36, y+2, 105, y+22)):
            raise AssertionError(f"{name} is missing its icon or filename")
        if name in ("path-browser-middle", "path-browser-selection") and ink(image, (31, 14, 98, 31)):
            raise AssertionError(f"{name} still draws a completion while editing the prefix")
        if name == "path-browser-long-hint" and not ink(image, (294, 14, 345, 31)):
            raise AssertionError("Long inline path completion disappeared")
        if name in ("path-browser-recent", "path-browser-removed"):
            if ink(image, (245, 45, 342, 63)) != name.endswith("-recent"):
                raise AssertionError(f"{name} should show a long filename only before removal")
        if name in ("path-browser-chinese", "path-browser-complete", "path-browser-hidden"):
            if not ink(image, (30, 14, 70, 31)):
                raise AssertionError(f"{name} is missing completion text")

    for suffix, y in [("", 228), ("-off", 228), ("-zh", 256)]:
        with Image.open(directory / f"settings-path-browser{suffix}.png") as shot:
            image = shot.convert("RGB").resize(SETTINGS_SIZE)
        if not all(ink(image, (244, top-9, 405, top+9)) for top in (y-36, y, y+31)):
            raise AssertionError("Missing path preference heading, label or explanation")
        for x in (680, 704):
            if (min(image.getpixel((x, y))) > 248) != (x == (680 if suffix else 704)):
                raise AssertionError("Incorrect recent paths toggle position")


def terminal_launch(directory):
    """Check the two title sources, user labels, command field and validation feedback."""
    def frame(name):
        size = SETTINGS_SIZE if name.startswith("settings-") else (1280, 800)
        with Image.open(directory / f"{name}.png") as shot:
            return shot.convert("RGB").resize(size)

    def ink(image, box):
        low, high = image.crop(box).convert("L").getextrema()
        return high - low > 42

    for name in ("generated", "reported", "renamed"):
        image = frame("title-" + name)
        if not ink(image, (485, 14, 542, 31)) or not ink(image, (40, 54, 76, 73)):
            raise AssertionError("Missing tab or pane title")
        if ink(image, (201, 54, 387, 73)) != (name != "reported"):
            raise AssertionError(f"Wrong directory visibility for {name}")
        if ink(image, (550, 13, 592, 31)) != (name != "renamed"):
            raise AssertionError("Renamed tab should not repeat the path")
    split = frame("shell-new-split")
    for x in (21, 658):
        if not ink(split, (x, 80, x+100, 100)):
            raise AssertionError("Missing startup output in a split pane")
    for name in ("titles", "titles-reported", "shell-error", "shell", "shell-selection", "shell-ime", "shell-zh"):
        image = frame("settings-" + name)
        for y in (328, 364, 397, 447, 482):
            if not ink(image, (244, y-9, 368, y+9)):
                raise AssertionError(f"Missing label in settings-{name} at {y}")
        r, g, b = image.getpixel((680, 364))
        if (b-g > 50 and b-r > 30) != (name == "titles"):
            raise AssertionError(f"Wrong title switch for {name}")
        if not ink(image, (560, 471, 708, 495)):
            raise AssertionError(f"Missing startup command in {name}")
        red = sum(1 for r, g, b in image.crop((244, 503, 510, 530)).getdata() if r-g > 95 and r-b > 95)
        if (red > 26) != (name == "shell-error"):
            raise AssertionError(f"Wrong startup validation feedback in {name}")
        if name == "shell-ime" and ink(image, (440, 472, 671, 495)):
            raise AssertionError("Marked text should replace the selected range for display")
        if name == "shell-selection":
            r, g, b = image.getpixel((544, 475))
            if b-g < 20:
                raise AssertionError("Missing startup command selection")


def pane_edges(directory):
    """Check card strokes, exposed compact edges and the gutter beside each sidebar."""
    from PIL import ImageStat
    card = ((8, 132), (640, 46), (1271, 132), (600, 791))
    left = ((239, 120), (240, 120), (600, 8), (229, 91), (230, 91))
    samples = {
        "main-light": card, "main-dark": card, "headers-hidden": card,
        "tabs-left": left, "tabs-left-dark": left, "tabs-left-three": left,
        "tabs-right": ((1039, 350), (1040, 350), (600, 8), (1049, 91), (1050, 91)),
        "split-three": ((635, 352), (644, 352), (8, 364), (365, 46)),
        "pane-compact": ((0, 364), (1279, 400), (210, 799), (810, 799),
                         (365, 40), (810, 40), (639, 352), (640, 352)),
        "floating": ((1020, 195), (1020, 196)),
    }
    for name, points in samples.items():
        with Image.open(BASELINES / f"{name}.png") as ref, Image.open(directory / f"{name}.png") as shot:
            fractional = shot.width % 1280 != 0
            mac, win = (srgb_reference(im).resize((1280, 800), Image.Resampling.BOX) for im in (ref, shot))
        for x, y in points:
            if fractional:
                # Compare local coverage where the border straddles two device pixels.
                box = (max(0, x - 1), max(0, y - 1), min(1280, x + 2), min(800, y + 2))
                expected, actual = (ImageStat.Stat(im.crop(box)).mean for im in (mac, win))
            else:
                expected, actual = (im.getpixel((x, y)) for im in (mac, win))
            if max(abs(a - b) for a, b in zip(expected, actual)) > (6 if fractional else 2):
                raise AssertionError(f"{name} pane edge {(x, y)}: {actual}, expected {expected}")


def selected_tab_edges(directory):
    """Compare both edges of each selected capsule without sampling shell-specific titles."""
    for name in ("main-light", "main-dark", "tabs-above-three", "pane-compact",
                 "tabs-left", "tabs-left-three", "tabs-left-dark", "tabs-right"):
        with Image.open(BASELINES / f"{name}.png") as ref, Image.open(directory / f"{name}.png") as shot:
            # Area sampling preserves coverage of the Mac half-point bands at 1x.
            fractional = shot.width % 1280 != 0
            reference = srgb_reference(ref)
            if fractional:
                reference = reference.resize(shot.size, Image.Resampling.BOX)
            mac, win = (im.resize((1280, 800), Image.Resampling.BOX)
                        for im in (reference, srgb_reference(shot)))
        side = name.startswith(("tabs-left", "tabs-right"))
        if not side:
            # A synthetic mouse move after Restore can keep the session button lit.
            x, y = 142, 9 if name == "pane-compact" else 11
            if max(abs(a - b) for a, b in zip(mac.getpixel((x, y)), win.getpixel((x, y)))) > 4:
                raise AssertionError(f"{name} unexpected hover on the idle session button")
        x = (1190 if name == "tabs-right" else 155) if side else 352
        start, end = (76, 106) if side else (6, 34) if name == "pane-compact" else (8, 38)
        for top in (start - 3, end - 2):
            # At fractional DPI the border can straddle device pixels.
            # Compare coverage across each edge to allow for pixel snapping.
            region = (x, top, x + 1, top + 5)
            size = (1, 1 if fractional else 5)
            expected, actual = (im.crop(region).resize(size, Image.Resampling.BOX) for im in (mac, win))
            if any(high > 5 for _, high in ImageChops.difference(expected, actual).getextrema()):
                raise AssertionError(f"{name} selected tab edge near {x}, {top} differs from macOS")


def segment_gallery(directory):
    """Show paired 2x crops, keeping the segment, switch and slider in one row group."""
    groups = []
    for name in ("settings-interface", "settings-interface-dark"):
        pair = []
        for label, folder in (("macOS", BASELINES), ("Windows", directory)):
            with Image.open(folder / f"{name}.png") as shot:
                view = srgb_reference(shot).resize(SETTINGS_SIZE, Image.Resampling.BOX)
                card = view.crop((422, 309, 720, 435))
            data = BytesIO()
            card.save(data, format="PNG")
            src = base64.b64encode(data.getvalue()).decode("ascii")
            pair.append(f'<div>{label}<img width="596" height="252" alt="{label} 标签样式和图标数量" '
                        f'src="data:image/png;base64,{src}"></div>')
        groups.append(f'<section id="controls-{name}" hidden>{"".join(pair)}</section>')
    return "".join(groups)


def switch_gallery(directory):
    labels = ("点击圆角", "按住", "拖出", "移回", "松开并开启", "开启时按住", "跨开关取消", "快速关闭")
    names = [name for name in STATES if name.startswith("switch-")]
    if not all((directory / f"{name}.png").exists() for name in names):
        return ""
    tiles = []
    for name, label in zip(names, labels, strict=True):
        with Image.open(directory / f"{name}.png") as shot:
            track = shot.convert("RGB").resize(SETTINGS_SIZE).crop((670, 365, 714, 388))
        buf = BytesIO()
        track.save(buf, format="PNG")
        data = base64.b64encode(buf.getvalue()).decode("ascii")
        tiles.append(f'<button value="{name}"><img alt="" width="132" height="69" '
                     f'src="data:image/png;base64,{data}">{label}</button>')
    return "".join(tiles)


SWITCH_ROWS = {
    "settings-interface": (235, 376), "settings-interface-dark": (235, 376),
    "settings-terminal": (397, 443, 489), "settings-notifications": (263, 302, 341, 380),
    "settings-developer": (113,), "settings-integrations": (114, 248), "settings-remoteHosts": (322,),
}


def switch_differences(directory):
    """Measure knob, track and shadow together against each AppKit capture."""
    for state, centers in SWITCH_ROWS.items():
        with Image.open(directory / f"{state}.png") as shot, Image.open(BASELINES / f"{state}.png") as ref:
            fractional = shot.width % SETTINGS_SIZE[0] != 0
            mac, win = (srgb_reference(im).resize(SETTINGS_SIZE, Image.Resampling.BOX) for im in (ref, shot))
        for y in centers:
            rect = (672, y - 10, 712, y + 10)
            actual = hosted_integration_box(rect) if state == "settings-integrations" else rect
            a, b = mac.crop(rect), win.crop(actual)
            if fractional:
                # Average pairs of pixels to account for physical snapping.
                a, b = (im.resize((20, 10), Image.Resampling.BOX) for im in (a, b))
            diff = ImageChops.difference(a, b)
            error = sum((i % 256) * n for i, n in enumerate(diff.histogram())) / (3 * diff.width * diff.height)
            yield state, y, error, fractional


def appearance_cards(directory):
    """Compare the actual preview surface after rapid presses and cancellations."""
    import runpy
    def frame(name):
        with Image.open(directory / f"settings-{name}.png") as image:
            return image.convert("RGB").resize(SETTINGS_SIZE)

    def changes(left, right, rect):
        diff = ImageChops.difference(frame(left), frame(right)).crop(rect)
        return sum(max(pixel) > 12 for pixel in diff.getdata())

    tile = (430, 130, 500, 178)
    for state in ("card-held", "card-reenter"):
        if changes("interface", state, tile) < 400:
            raise AssertionError(f"Missing press feedback in {state}")
    for state in ("card-out", "card-quick"):
        if changes("interface", state, tile) > 40:
            raise AssertionError(f"Dark appearance stayed dimmed in {state}")
    if changes("interface-icon", "card-icon-held", (486, 95, 581, 146)) < 400:
        raise AssertionError("Bright app icon did not show its press")
    if changes("themes", "card-theme-held", (495, 133, 596, 193)) < 120:
        raise AssertionError("Theme preview did not show its press")
    scenarios = runpy.run_path(str(SCENARIOS))
    scenarios["windows_theme_card_menu"](frame("card-context"), frame("card-context-selected"))
    scenarios["windows_theme_scrollbar"](frame("card-theme-grip"), frame("card-theme-end"), compact=False)


def settings_switches(directory):
    """Track the two visible ends of the thumb and test every release path."""
    for page, y, error, fractional in switch_differences(directory):
        if error > (12 if fractional else 6):
            raise AssertionError(f"{page} switch at y={y} differs from macOS by {error:.2f}")
    switch_tracking(directory)


def switch_tracking(directory):
    extents = {}
    for state in ("corner", "held", "away", "return", "on", "on-held", "cancel", "restored"):
        with Image.open(directory / f"switch-{state}.png") as shot:
            win = shot.convert("RGB").resize(SETTINGS_SIZE)
        on = state in ("on", "on-held", "cancel")
        track = win.getpixel((679 if on else 705, 376))
        if (track[2] - track[1] > 55) != on:
            raise AssertionError(f"Unexpected track color during {state}: {track}")
        pixels = [x for x in range(674, 710) if min(win.getpixel((x, 376))) >= 240]
        if not pixels or pixels != list(range(pixels[0], pixels[-1] + 1)):
            raise AssertionError(f"Broken switch thumb during {state}")
        extents[state] = pixels[0], pixels[-1]
        if abs(pixels[0] - (688 if on else 676)) > (3 if state == "on-held" else 1):
            raise AssertionError(f"Thumb moved to wrong side during {state}: {pixels}")
    for base, held, sign in (("corner", "held", 1), ("on", "on-held", -1)):
        l, r = extents[base]
        pl, pr = extents[held]
        if (pr - pl) - (r - l) not in (1, 2, 3) or (pl != l if sign > 0 else pr != r):
            raise AssertionError(f"Thumb did not expand inward: {extents}")
    for a, b in (("corner", "away"), ("held", "return"), ("on", "cancel"), ("corner", "restored")):
        if extents[a] != extents[b]:
            raise AssertionError(f"Switch did not restore its width from {a} to {b}: {extents}")


def settings_shadow_edges(directory):
    """Sample empty space next to the sidebar and below the history controls."""
    for name in ("settings-interface", "settings-interface-dark"):
        with Image.open(BASELINES / f"{name}.png") as ref, Image.open(directory / f"{name}.png") as shot:
            mac, win = (srgb_reference(im).resize(SETTINGS_SIZE, Image.Resampling.BOX)
                        for im in (ref, shot))
        # Check both sides of the split at the top, including the first
        # unaffected row below the title bar's one-point highlight.
        for x, y in [(x, y) for x in (120, 600) for y in (0, 1)] + [
                (x, 290) for x in (216, 222, 230, 240)] + [
                (x, y) for x in (225, 240, 260, 280, 295) for y in (46, 51, 58)]:
            expected, actual = mac.getpixel((x, y)), win.getpixel((x, y))
            if max(abs(a - b) for a, b in zip(expected, actual)) > 5:
                raise AssertionError(f"{name} shadow at {x}, {y} differs from macOS {expected} vs {actual}")


def palette_window_controls(directory):
    """Only the workspace dims while a palette opens or fades away."""
    def image(folder, name):
        with Image.open(folder / f"{name}.png") as shot:
            return srgb_reference(shot).resize((1280, 800), Image.Resampling.LANCZOS)

    main = image(BASELINES, "main-light")
    colors = [main.getpixel((23 + 23 * i, 23)) for i in range(3)]

    def lights(name, frame, center=23):
        for i, color in enumerate(colors):
            actual = frame.getpixel((center + 23 * i, center))
            if max(abs(x - y) for x, y in zip(actual, color)) > 3:
                raise AssertionError(f"{name} window button {i} dimmed or moved {actual} vs {color}")

    for name in ("palette-root", "palette-search-change-t", "palette-no-results",
                 "language-chinese-palette", "palette-shortcut-page", "palette-status-page",
                 "palette-go-to-directory", "palette-agent-relay", "palette-blink",
                 "palette-rename-session", "palette-rename-pane", "palette-font-size-empty",
                 "palette-font-size-invalid", "palette-theme-page", "theme-page-dark",
                 "session-switcher"):
        frame = image(directory, name)
        lights(name, frame)
        if name != "session-switcher":
            mac = image(BASELINES, name)
            # The no-results Mac capture has an inactive split underneath.
            # Compare the shadow relative to each pane's own background.
            def depth(im, x):
                return tuple(a-b for a, b in zip(im.getpixel((365, 159)), im.getpixel((x, 159))))

            for x in (395, 410, 428, 445, 460, 468):
                expected, actual = depth(mac, x), depth(frame, x)
                if max(abs(a-b) for a,b in zip(expected, actual)) > 3:
                    raise AssertionError(f"{name} shadow at {x} differs from macOS {expected} vs {actual}")
        if name == "session-switcher" and frame.getpixel((365, 314))[1] < 240:
            raise AssertionError("Anchored session picker dimmed the terminal")

    for page in FADE_PAGES:
        for phase, green in (("open", 220), ("close", 227)):
            name = f"fade-{page}-{phase}"
            frame = image(directory, name)
            lights(name, frame)
            # The closing capture is held 30 ms into a 150 ms ease-out.
            if abs(frame.getpixel((365, 314))[1] - green) > 2:
                raise AssertionError(f"Wrong workspace opacity during {name}")
    for name in ("session-sidebar-left", "session-sidebar-right-zh"):
        lights(name, image(directory, name), 25)
    for prefix, x, y in (("", 1255, 25), ("compact-", 1261, 19)):
        for suffix in ("palette", "hidden"):
            name = f"toolbar-{prefix}right-{suffix}"
            frame = image(directory, name)
            lights(name, frame, y)
            glyph = frame.getchannel("G").crop((x - 9, y - 9, x + 9, y + 9))
            lo, hi = glyph.getextrema()
            if hi - lo < 96:
                raise AssertionError(f"Right toggle missing from {name}")
            gap = frame.getchannel("G").crop((x - 21, y - 9, x - 10, y + 9))
            lo, hi = gap.getextrema()
            if hi - lo > 5:
                raise AssertionError(f"Right toggle overlaps header controls or has a stale hover in {name}")


def check(directory):
    palette_window_controls(directory)
    selected_tab_edges(directory)
    pane_edges(directory)
    settings_shadow_edges(directory)
    settings_switches(directory)
    appearance_cards(directory)
    terminal_ime(directory)
    settings_sliders(directory)
    activity_badges(directory)
    local_status(directory)
    header_centers(directory)
    terminal_notices(directory)
    activity_alerts(directory)
    palette_catalog(directory)
    shared_preferences(directory)
    mirror_history(directory)
    window_move(directory)
    close_background(directory)
    quit_alert(directory)
    shortcut_groups(directory)
    tab_keys(directory)
    pane_keys(directory)
    float_drag(directory)
    divider(directory)
    sidebar_resize(directory)
    sidebar_hosts(directory)
    sidebar_footer(directory)
    pane_motion(directory)
    pane_drag(directory)
    session_restore(directory)
    terminal_paths(directory)
    terminal_launch(directory)
    terminal_keyboard(directory)
    session_headers(directory)
    peer_tabs(directory)
    strip_scroll(directory)
    agent_installation(directory)
    web_commands(directory)
    theme_imports(directory)
    permission_window(directory)
    onboarding_pages(directory)
    shortcut_configuration(directory)
    shortcut_pages(directory)
    palette_close_frames(directory)
    palette_material(directory)
    palette_press(directory)
    palette_long_lists(directory)
    host_query_fields(directory)
    picker_pages(directory)
    metric_pages(directory)
    palette_values(directory)
    outside_input(directory)
    tab_input(directory)
    toolbars(directory)
    tab_menus(directory)
    tab_previews(directory)
    tab_lift(directory)
    tab_attention(directory)
    pane_titles(directory)
    tab_icons(directory)
    terminal_cursor(directory)
    terminal_focus(directory)
    terminal_context(directory)
    terminal_selection(directory)
    activity_popover(directory)
    empty_activity_alignment(directory)
    activity_lists(directory)
    prompt_navigation(directory)
    terminal_history(directory)
    terminal_find(directory)
    session_switcher(directory)
    palette_style(directory)
    palette_results(directory)
    agent_handoff(directory)
    about_window(directory)
    diagnostics(directory)
    relay_form(directory)
    relay_directory(directory)
    remote_connections(directory)
    agent_settings(directory)
    agent_session_captions(directory)
    web_shell(directory)
    typography_controls(directory)
    typography_styles(directory)
    numeric_settings(directory)
    settings_artwork(directory)
    picker_artwork(directory)
    settings_navigation(directory)
    settings_updates(directory)
    settings_layout(directory)
    check_app_menus(directory)
    check_lights(directory)
    check_light_edges(directory)
    window_tiles(directory)
    if not (directory / "passed.txt").exists():
        raise RuntimeError("The window state checks did not finish")
    for name in STATES:
        with Image.open(directory / f"{name}.png") as shot:
            if shot.convert("L").getextrema()[1] - shot.convert("L").getextrema()[0] < 30:
                raise AssertionError(f"{name} is blank")
            if name.startswith("close-confirm-") and name != "close-confirm-quit":
                close_confirmation(name, shot)
            if name.startswith("pane-transfer-"):
                transfer_state(name, shot)
            if name.startswith("pane-border-"):
                active_border(name, shot)
            if name.startswith("pane-action-"):
                pane_action(name, shot)
            if name.startswith("pane-menu-"):
                pane_menu(name, shot)
            if name in ("palette-startup", "palette-keep-running"):
                view = shot.convert("RGB").resize((1280, 800))
                r, g, b = view.getpixel((484, 171))
                if b - g < 65 or b - r < 40:
                    raise AssertionError(f"{name}: missing selected command")
                if view.crop((495, 157, 728, 175)).getchannel("G").getextrema()[1] < 220:
                    raise AssertionError(f"{name}: missing title")
                if view.crop((788, 157, 796, 175)).getchannel("G").getextrema()[1] > 180:
                    raise AssertionError(f"{name}: clipped title")
            if name == "palette-root":
                view = shot.convert("RGB").resize((1280, 800))
                # Shortcuts share the command baseline in a right-aligned column.
                for i in (3, 4, 9, 10, 11, 13):
                    y = 150 + i * 30
                    ink = view.crop((733, y - 8, 789, y + 8)).getchannel("G").getextrema()[0]
                    if ink > 190:
                        raise AssertionError(f"Missing or wrapped shortcut on row {i}")
                for y in range(195, 540, 30):
                    if view.crop((496, y - 3, 788, y + 3)).getchannel("G").getextrema()[0] < 190:
                        raise AssertionError(f"Command rows overlap at {y}")
            if name.startswith("grid-inset-"):
                view=shot.convert("RGB").resize((1280,800))
                def colored(x, y):
                    r, g, b=view.getpixel((x, y))
                    return r > g+40 and r > b+25
                start = 61 if name == "grid-inset-no-header" else 84
                painted = [y for y in range(start, 760) if colored(41, y)]
                if len(painted) < 14:
                    raise AssertionError(f"{name}: terminal color sample missing")
                for y in painted:
                    margin = view.getpixel((20, y))
                    interior = view.getpixel((41, y))
                    if name == "grid-inset-background":
                        if colored(20, y):
                            raise AssertionError(f"{name}: unexpected color at margin {y}")
                    elif max(abs(a-b) for a,b in zip(margin, interior)) > 4:
                        raise AssertionError(f"{name}: inconsistent extension at {y}")
            if name.startswith("palette-option-"):
                kind = name.removeprefix("palette-option-")
                if kind == "notice":
                    view = shot.convert("RGB").resize((1280, 800))
                    # The confirmation must expose the app, URL and both choices.
                    for left, right in [(908, 1060), (1083, 1151), (1174, 1202)]:
                        if view.crop((left, 724, right, 772)).getchannel("G").getextrema()[0] > 175:
                            raise AssertionError("Missing application-link confirmation content")
                elif kind in ("line", "invalid"):
                    try:
                        selected_row(shot)
                    except AssertionError:
                        pass
                    else:
                        raise AssertionError(f"Invalid preference entry offered a result in {name}")
                else:
                    actual = selected_row(shot, 559)
                    # Open on the saved choice. The system font order varies by machine.
                    if kind in ("face", "font"):
                        y = actual[1]
                        marks = shot.convert("L").resize((1280, 800)).crop((774, y, 794, y+28))
                        if sum(marks.histogram()[205:]) < 10:
                            raise AssertionError(f"{name} did not open on the saved font")
                    else:
                        index = {"count": 3, "effects": 2, "extend": 1, "language": 1,
                                 "position": 5, "zh": 2}.get(kind, 0)
                        y = 136 + 30 * index
                    if any(abs(a - b) > 2 for a, b in zip(actual, (481, y, 798, y + 27))):
                        raise AssertionError(f"Incorrect selected option in {name}: {actual}")
            if name.startswith("palette-host-"):
                kind = name.removeprefix("palette-host-")
                if kind in ("add", "empty"):
                    try:
                        selected_row(shot, 250)
                    except AssertionError:
                        pass
                    else:
                        raise AssertionError(f"Unexpected active result on {name}")
                else:
                    top = 180 if kind in ("remote", "edit") else 156 if kind in ("move", "return") else 136
                    height = 28 if kind in ("move", "return") else 42
                    left, y, right, end = selected_row(shot, 270)
                    if abs(left - 481) > 2 or abs(right - 798) > 2 or abs(y - top) > 2 or end - y + 1 < height - 2:
                        raise AssertionError(f"Invalid host picker row for {name}: {(left, y, right, end)}")
            if name in ("palette-root", "palette-status-page", "palette-go-to-directory", "palette-blink", "theme-page-dark"):
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = baseline.convert("RGB").resize((1280, 800))
                    win = shot.convert("RGB").resize((1280, 800))
                    for pos in [(490, 96), (490, 109)]:
                        if max(abs(x - y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 4:
                            raise AssertionError(f"{name} palette surface at {pos} differs from macOS")
            if name in ("settings-integrations", "settings-schedules"):
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    # Both icon gradients are Display P3 on macOS. Compare
                    # their sRGB values with the Windows client surface.
                    mac = srgb_reference(baseline).resize(SETTINGS_SIZE)
                    win = shot.convert("RGB").resize(SETTINGS_SIZE)
                    # Controls, card interiors, icon gradients and the sidebar selection.
                    samples = ([(25, 261), (183, 260), (238, 112), (682, 114), (704, 114), (682, 248),
                                (704, 248), (250, 355), (275, 374), (252, 430), (412, 431),
                                (250, 451), (716, 464), (246, 337)] if name == "settings-integrations"
                               else [(27, 302), (252, 83), (276, 105), (238, 110), (304, 155),
                                     (439, 147), (717, 121)])
                    for pos in samples:
                        x0, y0 = pos
                        if name == "settings-integrations" and x0 >= 235:
                            x0, y0, _, _ = hosted_integration_box((x0, y0, x0, y0))
                        if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel((x0, y0)))) > 6:
                            raise AssertionError(f"{name} at {pos} differs from macOS")
            if name == "settings-remoteHosts":
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = srgb_reference(baseline).resize(SETTINGS_SIZE)
                    win = shot.convert("RGB").resize(SETTINGS_SIZE)
                    # Compare the sidebar, panels, primary action, relay switch,
                    # all three input interiors and the disabled Apply action.
                    for pos in [(30, 324), (245, 71), (242, 214), (539, 106), (580, 97),
                                (694, 94), (682, 321), (704, 321), (300, 363), (472, 390),
                                (494, 422), (534, 470), (701, 517), (249, 512)]:
                        if max(abs(a-b) for a, b in zip(mac.getpixel(pos), win.getpixel(pos))) > 8:
                            raise AssertionError(f"Remote Hosts at {pos} differs from macOS")
            if name in ("settings-remoteHosts", "settings-remoteHosts-chinese"):
                panel = shot.convert("L").resize(SETTINGS_SIZE)
                for top in [204, 217]:
                    if panel.crop((244, top, 688, top+13)).getextrema()[0] > 175:
                        raise AssertionError(f"{name} empty-state explanation is missing a line")
                if panel.crop((714, 204, 737, 232)).getextrema()[0] < 184:
                    raise AssertionError(f"{name} explanation extends outside the card")
            if name in ("settings-remoteHosts-add", "settings-remoteHosts-imported",
                        "settings-remoteHosts-bare-address", "settings-remoteHosts-edit"):
                panel = shot.convert("RGB").resize(SETTINGS_SIZE)
                outside = panel.getpixel((110, 500))
                inside = panel.getpixel((162, 259))
                if max(outside) > 210 or min(inside) < 220:
                    raise AssertionError(f"{name} is missing its modal or dimming layer")
                if name.endswith("-bare-address"):
                    # A bare HTTP destination needs a visible Required label and
                    # a focused token input. An SSH address has neither.
                    fields = panel.crop((165, 222, 584, 324))
                    colors = fields.getcolors(65536)
                    orange = sum(n for n, (r, g, b) in colors if r - g > 60 and g - b > 50)
                    blue = sum(n for n, (r, g, b) in colors if b - r > 70 and b > g)
                    if orange < 5 or blue < 80:
                        raise AssertionError("Bare HTTP host is missing its required token field")
                if name.endswith("-imported"):
                    # A valid QR import enables Connect. Check both button fill and field content.
                    r, g, b = panel.getpixel((558, 413))
                    address = panel.convert("L").crop((178, 219, 335, 242))
                    note = panel.convert("L").crop((188, 371, 502, 387))
                    if b-r < 40 or address.getextrema()[0] > 120 or note.getextrema()[0] > 160:
                        raise AssertionError("Pairing import is incomplete")
            if name in ("settings-terminal", "language-chinese-settings"):
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = srgb_reference(baseline).resize(SETTINGS_SIZE)
                    win = shot.convert("RGB").resize(SETTINGS_SIZE)
                    for pos in [(680, 397), (680, 443), (680, 489), (492, 214), (640, 219), (275, 106)]:
                        if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 7:
                            raise AssertionError(f"{name} at {pos} differs from macOS")
                    # DirectWrite can use Cascadia Mono when Menlo isn't installed.
                    # Compare ink bounds and baselines independently of the surface.
                    def preview_line(image, low, high):
                        gray = image.convert("L")
                        ink = [(x, y) for y in range(low, high) for x in range(252, 688)
                               if gray.getpixel((x, y)) < 180]
                        if not ink:
                            raise AssertionError(f"{name} has a missing preview line at {low}")
                        return (min(x for x, y in ink), max(x for x, y in ink),
                                sum(y for x, y in ink) / len(ink))
                    for top, bottom in [(107, 122), (123, 135), (136, 151)]:
                        expected = preview_line(mac, top, bottom)
                        actual = preview_line(win, top, bottom)
                        if any(abs(a-b) > t for a, b, t in zip(expected, actual, (2, 24, 1))):
                            raise AssertionError(f"{name} preview line {actual}, expected {expected}")
            if name == "settings-terminal-fallback":
                win = shot.convert("RGB").resize(SETTINGS_SIZE)
                center = win.getpixel((643, 426))[1]
                if any(abs(center - win.getpixel((643, y))[1]) < 10 for y in (414, 438)):
                    raise AssertionError("The clamped fallback font chooser must point to Add")
            if name in ("settings-terminal-filter", "settings-terminal-empty", "settings-terminal-effects"):
                win = shot.convert("RGB").resize(SETTINGS_SIZE)
                pos = (664, 372) if name.endswith("-effects") else (540, 93)
                r, g, b = win.getpixel(pos)
                selected = b-g > 60 and b-r > 40
                if selected == name.endswith("-empty"):
                    raise AssertionError(f"{name} has the wrong menu selection")
            if name == "settings-shortcuts":
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = baseline.convert("RGB").resize(SETTINGS_SIZE)
                    win = shot.convert("RGB").resize(SETTINGS_SIZE)
                    for y in [209, 324, 363, 402, 441, 536]:
                        for x in [555, 705]:
                            if max(abs(a-b) for a,b in zip(mac.getpixel((x,y)), win.getpixel((x,y)))) > 6:
                                raise AssertionError(f"Shortcut button at {(x,y)} differs from macOS")
            if name in ("settings-interface", "settings-interface-dark"):
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = srgb_reference(baseline).resize(SETTINGS_SIZE)
                    win = shot.convert("RGB").resize(SETTINGS_SIZE)
                    for pos in [(294, 143), (317, 155), (341, 149), (385, 155), (462, 155),
                                (574, 146), (681, 377), (626, 413), (604, 349), (535, 422),
                                (412, 150), (542, 161), (460, 321), (218, 144), (509, 156)]:
                        if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 10:
                            raise AssertionError(f"{name} appearance control at {pos} differs from macOS")
            if name == "settings-themes":
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = srgb_reference(baseline).resize(SETTINGS_SIZE)
                    win = shot.convert("RGB").resize(SETTINGS_SIZE)
                    # The selection, cursor, both extended palette switches and card backgrounds.
                    for pos in [(680, 241), (680, 467), (318, 140), (452, 139), (529, 142),
                                (677, 139), (301, 369), (605, 375), (635, 375), (237, 340)]:
                        if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 9:
                            raise AssertionError(f"Theme picker at {pos} differs from macOS")
                    for x, y in [(369, 157), (250, 387)]:
                        if win.getpixel((x, y))[2] < 150 or win.getpixel((x, y))[0] > 140:
                            raise AssertionError("Selected theme lost its accent border")
            if name == "settings-themes-dark":
                win = shot.convert("RGB").resize(SETTINGS_SIZE)
                if win.getpixel((680, 241))[0] < 210 or win.getpixel((680, 467))[0] > 90:
                    raise AssertionError("Light and dark palette switches must be independent")
            if name == "settings-themes-chroma":
                win = shot.convert("RGB").resize(SETTINGS_SIZE)
                # Match ThemeChromaPicker's 184 pt plane and three tracks.
                # The cursor seed is #0969DA, the neutral center is OKLCH L≈0.54.
                red, green, blue = win.getpixel((370, 281))
                if not (90 < green < 135 and max(red, green, blue) - min(red, green, blue) < 14):
                    raise AssertionError("Chroma plane has no neutral center")
                for x, y, high, low in [(394, 281, 0, 1), (346, 281, 1, 0), (370, 305, 2, 0)]:
                    pixel = win.getpixel((x, y))
                    if pixel[high] - pixel[low] < 15:
                        raise AssertionError(f"Chroma plane hue or channel order at {x}, {y}")
                for y in (402, 440, 478):
                    track = [win.getpixel((x, y)) for x in range(288, 453, 3)]
                    if max(max(ch) - min(ch) for ch in zip(*track)) < 45:
                        raise AssertionError(f"Missing chroma picker gradient at y={y}")
            if name in ("settings-themes-invalid", "settings-themes-conflict"):
                win = shot.convert("RGB").resize(SETTINGS_SIZE)
                if not any(r > 180 and g < 120 and b < 120 for _, (r, g, b) in win.crop((150, 519, 450, 548)).getcolors(9000)):
                    raise AssertionError(f"No visible validation warning in {name}")
            if name == "settings-themes-custom":
                r, g, b = shot.convert("RGB").resize(SETTINGS_SIZE).getpixel((501, 38))
                if g - r < 20 or g - b < 10:
                    raise AssertionError("Mint theme did not update the settings surface")
            if name == "settings-notifications":
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = baseline.convert("RGB").resize(SETTINGS_SIZE)
                    win = shot.convert("RGB").resize(SETTINGS_SIZE)
                    for pos in [(680, 263), (680, 302), (680, 341), (680, 380), (682, 148)]:
                        if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 6:
                            raise AssertionError(f"Notification switch or position at {pos} differs from macOS")
            if name.startswith("tab-mirror-"):
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    mac = baseline.convert("RGB").resize((1280, 800))
                    win = shot.convert("RGB").resize((1280, 800))
                    for pos in [(310, 14), (580, 14), (820, 14)]:
                        if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 5:
                            raise AssertionError(f"{name} tab selection at {pos} differs from macOS")
            if name == "floating":
                with Image.open(BASELINES / "floating.png") as baseline:
                    expected, actual = floating_edges(baseline), floating_edges(shot)
                    if any(abs(x-y) > 2 for x, y in zip(expected, actual)):
                        raise AssertionError(f"Floating pane was {actual}, expected {expected}")
                    mac = baseline.convert("RGB").resize((1280, 800))
                    win = shot.convert("RGB").resize((1280, 800))
                    # The frame itself can line up even if the shadow is twice
                    # as wide. Sample the falloff outside each unobstructed edge.
                    points = [pos for i in range(2, 49) for pos in
                              ((644 - i, 455), (912, 195 - i), (909, 642 + i))]
                    error = sum(abs(x - y) for pos in points
                                for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) / (len(points) * 3)
                    if error > 1.5:
                        raise AssertionError(f"Floating shadow differs from macOS by {error:.2f} levels")
                    for pos in [(644, 195), (644, 400), (1040, 195), (1040, 642), (656, 330)]:
                        if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 8:
                            raise AssertionError(f"Floating edge at {pos} differs from macOS")
            if name in ("palette-root", "palette-agent-relay", "palette-shortcut-page", "palette-status-page", "palette-go-to-directory", "palette-search-change-t", "language-chinese-palette"):
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    expected = selected_row(baseline)
                    actual = selected_row(shot)
                    if name == "palette-agent-relay":
                        pos = (746, 168)
                        a, b = (img.convert("RGB").resize((1280, 800)).getpixel(pos) for img in (baseline, shot))
                        if max(abs(x-y) for x, y in zip(a, b)) > 5:
                            raise AssertionError(f"Relay selection color was {b}, expected {a}")
                    if any(abs(x - y) > 3 for x, y in zip(actual, expected)):
                        raise AssertionError(f"{name} selected row was {actual}, expected {expected}")
            if name in ("main-light", "main-dark", "tabs-left", "split-three",
                        "settings-interface", "settings-interface-dark",
                        "settings-terminal", "language-chinese-settings"):
                with Image.open(BASELINES / f"{name}.png") as baseline:
                    compare_surfaces(name, baseline, shot)
            if name not in ("main-light", "main-dark", "tabs-left", "tabs-right",
                            "sidebar-hidden", "tabs-above-three", "tabs-left-three",
                            "split-three", "pane-compact", "headers-hidden"):
                continue
            compare_main_lights(name, shot)
    settings_search(directory)
    border_controls(directory)
    feishu_controls(directory)
    legacy_server_controls(directory)
    oauth_controls(directory)
    feishu_registration(directory)
    sidebar_gestures(directory)
    interface_sections(directory)
    print(f"Checked {len(STATES)} captures, 10 pane and tab title states, {len(ICON_FRAMES)} icon transition states, 9 terminal cursor states, 6 terminal IME states, 4 mirror history and 3 shared grid states, 17 settings segment and slider states, 11 relay directory, disclosure and route states, 10 remote connection states, 23 Web Shell states, 15 numeric and color states, {sum(name.startswith('settings-nav-') for name in STATES)} settings history states, 18 sidebar icons, 20 pane header and drag states, 7 restore states, 16 path browser states, 11 shell and title states, {len(SESSION_HEADERS)} session header states, {len(TOOLBARS)} toolbar states, {len(TAB_MENUS)} tab menu states, {len(TAB_PREVIEWS)} tab previews, 16 tab attention states, 9 focus, cursor, wheel and pointer states, 16 keyboard, resize and link states, 10 terminal menu states, 5 paste and drop states, 8 terminal selection states, 4 selection settings states, 9 terminal history states, 5 scrolling settings states, 14 terminal find states, 28 session picker and 5 cross-window destination states, 7 palette navigation and input states, {len(ABOUT)} About states, 2 update warnings, {len(DIAGNOSTICS)} diagnostics states, 10 gesture and editor states, 8 interface section states, 10 app icon states, 8 switch tracking states, 12 startup switches, 9 pane border states, 5 border settings states, 23 settings search states, 2 shortcut filter states, 12 relay form states, 7 close popovers, 9 quit alerts, 11 background session states, 8 pane transfers, 7 directional pane states, 9 settings split layouts, 8 developer states, 17 application menu states, {len(LIGHT_STATES)} window control interaction states, 30 window control positions, areas and colors, 12 settings lights, 30 appearance and 10 theme samples, 28 pane menu states, 7 selected rows, 21 option states, 3 grid inset states, 30 surface colors, 12 terminal controls and surfaces, 6 preview lines, 5 style modes, 3 font and effect menu states, 5 notification controls, 6 shortcut buttons, 20 server settings colors, 14 remote host samples, pairing QR and host editor states, registration QR, 6 mirror tab colors and the floating pane frame")


# Optional live Codex probes are recorded only when the isolated PTY
# runner has a local Codex executable. Show the sequence as a complete set.
ORDER_CAPTURES = ("pty-codex-order", "pty-codex-peer", "pty-codex-muted", "pty-codex-return")
LABEL_CAPTURES = ("pty-codex-named", "pty-codex-reordered", "pty-codex-named-side", "pty-codex-pane-only")
REQUEST_CAPTURES = ("pty-codex-focus-shell", "pty-codex-revealed")
STRUCTURE_CAPTURES = ("pty-codex-peer-split", "pty-codex-peer-zoom", "pty-codex-peer-restored")
CODEX_CAPTURES = ORDER_CAPTURES + LABEL_CAPTURES + REQUEST_CAPTURES + STRUCTURE_CAPTURES
SIDEBAR_CAPTURES = ("pty-codex-closing", "pty-codex-opening")
LAYER_CAPTURES = ("pty-codex-lifting", "pty-codex-docking")
FLOAT_ZOOM_CAPTURES = ("pty-codex-float-zooming", "pty-codex-float-zoomed")
FOCUS_CAPTURES = CODEX_CAPTURES + SIDEBAR_CAPTURES + LAYER_CAPTURES + FLOAT_ZOOM_CAPTURES + ("pty-exited",)
GRID_CAPTURES = ("pty-peer-tall", "pty-keys", "pty-local-restored")
# No intermediate animation frames are produced when Windows reduces motion.
PANE_RETURN_CAPTURES = ("pane-drag-return",)
GUIDE_MOTION_CAPTURES = ("onboarding-crossfade",)
TAB_MOTION_CAPTURES = ("lift-desktop-top-right", "lift-desktop-top-left",
                       "lift-desktop-split-right", "lift-desktop-split-left",
                       "window-move-release", "window-move-fading", "window-move-revealed",
                       "strip-motion-close", "strip-motion-left", "strip-motion-right",
                       "lift-escape-start", "lift-escape-flight", "lift-escape-landed",
                       "lift-release-held", "lift-release-start", "lift-release-flight", "lift-release-repressed")


def compare_main_lights(name, shot):
    with Image.open(BASELINES / f"{name}.png") as baseline:
        # Sample the actual RGB centers of the three AppKit controls.
        # A missing, right-aligned, inactive or swapped button must fail.
        mac = srgb_reference(baseline).resize((1280, 800))
        win = srgb_reference(shot).resize((1280, 800))
        for channel in range(3):
            def center(image):
                points = []
                for y in range(8, 35):
                    for x in range(9, 82):
                        r, g, b = image.getpixel((x, y))
                        if (r > 210 and g < 150 and b < 150,
                            r > 210 and g > 155 and b < 130,
                            g > 135 and r < 145 and b < 155)[channel]:
                            points.append((x, y))
                if len(points) < 85:
                    raise AssertionError(f"{name} missing light {channel}")
                return tuple(sum(v) / len(v) for v in zip(*points)), len(points)
            expected, area = center(mac)
            actual, measured = center(win)
            pos = tuple(round(v) for v in expected)
            if max(abs(x-y) for x, y in zip(mac.getpixel(pos), win.getpixel(pos))) > 5:
                raise AssertionError(f"{name} light {channel} has the wrong color")
            if max(abs(a - b) for a, b in zip(expected, actual)) > 1.1 or abs(measured - area) > 36:
                raise AssertionError(f"{name} light {channel}: {actual}, expected {expected}, areas {measured}/{area}")


def shared_baselines(directory):
    """Check recorded geometry and colors, keeping aggregate differences diagnostic."""
    for path in sorted(BASELINES.glob("*.png")):
        name = path.stem
        with Image.open(directory / path.name) as shot, Image.open(path) as baseline:
            if shot.width * baseline.height != shot.height * baseline.width:
                raise AssertionError(f"{name} aspect ratio: {shot.size} vs {baseline.size}")
            if name in ("theme-page-dark", "theme-merino-dark"):
                # Both captures must keep the left sidebar while opening and
                # cancelling the picker. Find the pane border below all text.
                def edge(im):
                    im = srgb_reference(im).resize((1280, 800))
                    return max(range(200, 281), key=lambda x: im.getpixel((x, 400))[1])
                if abs(edge(shot) - edge(baseline)) > 2:
                    raise AssertionError(f"{name}: left pane boundary moved")
                compare_main_lights(name, shot)
                compare_surfaces(name, baseline, shot)
            if name in ("main-light", "main-dark", "tabs-left", "split-three") or "settings" in name:
                compare_surfaces(name, baseline, shot)
            if name in ("main-light", "main-dark", "tabs-left", "tabs-right", "sidebar-hidden",
                        "tabs-above-three", "tabs-left-three", "split-three", "pane-compact", "headers-hidden"):
                compare_main_lights(name, shot)
    comparison_page(directory, paired_only=True)
    print(f"Shared Windows and macOS comparisons saved in {directory / 'compare.html'}")


def comparison_page(directory, paired_only=False):
    """Keep shell captures local. The page uses only files on this computer."""
    states = {file.stem: file for file in BASELINES.glob("*.png")}
    # Keep real PowerShell beside the controlled shell fixtures. These use
    # the same references with identical title and prompt inputs.
    if not paired_only:
        for name, original in TITLE_BASELINES.items():
            states[name] = states[original]
        captures = set(STATES)
        if all((directory / f"{name}.png").is_file() for name in FOCUS_CAPTURES):
            captures.update(FOCUS_CAPTURES)
        captures.update(name for name in GRID_CAPTURES + TAB_MOTION_CAPTURES + GUIDE_MOTION_CAPTURES + PANE_RETURN_CAPTURES
                        if (directory / f"{name}.png").is_file())
    else:
        captures = set(states)
    rows = [{"name": name,
             "mac": states[name].as_uri() if name in states else None,
             "win": f"{name}.png" if name in captures else None}
            for name in sorted(set(states).union(captures))]
    for row in rows:
        if row["mac"] and row["win"]:
            row["difference"] = difference_percent(states[row["name"]], directory / row["win"])
    if paired_only:
        # Embed both originals so the comparison survives moving the file.
        for row in rows:
            for key, path in (("mac", states[row["name"]]), ("win", directory / row["win"])):
                row[key] = "data:image/png;base64," + base64.b64encode(path.read_bytes()).decode("ascii")
    template = (ROOT / "compare_windows.html").read_text(encoding="utf-8")
    page = template.replace("/*STATES*/[]", json.dumps(rows, ensure_ascii=False))
    for key, name in (("LIGHT", "settings-interface"), ("DARK", "settings-interface-dark")):
        page = page.replace(f"<!--{key}_ICONS-->", sidebar_gallery(directory, name))
    gallery = "".join(chrome_gallery(directory, name) for name in (*CHROME_PAIRS, *FOOTER_PAIRS, *PANE_PAIRS, *SETTINGS_PAIRS, *PALETTE_PAIRS, *SWITCHER_PAIRS, *FIND_PAIRS)
                      if FOOTER_PAIRS.get(name, name) in states and (directory / f"{name}.png").exists())
    page = page.replace("<!--CHROME_ICONS-->", gallery)
    page = page.replace("<!--SWITCH_STATES-->", "" if paired_only else switch_gallery(directory))
    page = page.replace("<!--SEGMENT_PAIRS-->", segment_gallery(directory))
    (directory / "compare.html").write_text(page, encoding="utf-8")


def check_executable_icon(executable):
    """Inspect actual RT_GROUP_ICON/RT_ICON entries without executing the binary."""
    import ctypes as ct
    import struct
    kernel = ct.WinDLL("kernel32", use_last_error=True)
    ptr = ct.c_void_p
    kernel.LoadLibraryExW.argtypes = [ct.c_wchar_p, ptr, ct.c_uint]
    kernel.LoadLibraryExW.restype = ptr
    kernel.FindResourceW.argtypes = [ptr, ptr, ptr]
    kernel.FindResourceW.restype = ptr
    kernel.SizeofResource.argtypes = [ptr, ptr]
    kernel.LoadResource.argtypes = [ptr, ptr]
    kernel.LoadResource.restype = ptr
    kernel.LockResource.argtypes = [ptr]
    kernel.LockResource.restype = ptr
    kernel.FreeLibrary.argtypes = [ptr]
    module = kernel.LoadLibraryExW(str(executable.resolve()), None, 2)  # LOAD_LIBRARY_AS_DATAFILE
    if not module:
        raise ct.WinError(ct.get_last_error())

    def resource(kind, number):
        entry = kernel.FindResourceW(module, number, kind)
        if not entry:
            raise ct.WinError(ct.get_last_error())
        size = kernel.SizeofResource(module, entry)
        address = kernel.LockResource(kernel.LoadResource(module, entry))
        if not address or not size:
            raise AssertionError(f"Empty resource {number} of type {kind}")
        return ct.string_at(address, size)

    try:
        group = resource(14, 1)
        reserved, kind, count = struct.unpack_from("<HHH", group)
        if (reserved, kind, count) != (0, 1, 10):
            raise AssertionError("Unexpected icon directory")
        sizes = set()
        for i in range(count):
            width, height, _, _, _, _, length, number = struct.unpack_from("<BBBBHHIH", group, 6 + 14*i)
            data = resource(3, number)
            size = (width or 256, height or 256)
            with Image.open(BytesIO(data)) as icon:
                if icon.size != size or len(data) != length or icon.mode != "RGBA":
                    raise AssertionError(f"Unexpected icon format at {size}")
                if icon.getpixel((0, 0))[3] != 0 or icon.getpixel((size[0]//2, size[1]//2))[3] < 240:
                    raise AssertionError(f"Unexpected icon alpha at {size}")
            sizes.add(size)
        if sizes != {(n, n) for n in [16,20,24,32,40,48,64,96,128,256]}:
            raise AssertionError(f"Wrong executable icon sizes {sizes}")
        print("Verified 10 embedded icon sizes in", executable)
    finally:
        kernel.FreeLibrary(module)


def restore_boots(executable, directory, env):
    """Exercise app quit, last-window close and disabling restore in a temporary profile."""
    with tempfile.TemporaryDirectory(prefix="restore-", dir=directory) as scratch:
        env = dict(env, FUGUE_GPUI_DEV_DIR=scratch)
        env.pop("FUGUE_GPUI_CAPTURE", None)
        root = Path(scratch)
        for mode, count in (("seed", 2), ("reopen", 1), ("clear", 0), ("separate", 3), ("separate-reopen", 0)):
            env["FUGUE_GPUI_RESTORE_TEST"] = mode
            subprocess.run([str(executable)], cwd=ROOT, env=env, timeout=60, check=True)
            if not (root / f"restore-{mode}.txt").is_file():
                raise AssertionError(f"Early exit during restore {mode}")
            path = root / "session-restore.json"
            if count:
                state = json.loads(path.read_text(encoding="utf-8"))
                if len(state["windows"]) != count or len(state["sessions"]) != 2 or state["unconfirmed"]:
                    raise AssertionError(f"Wrong saved workspace after {mode}")
            elif path.exists():
                raise AssertionError("Disabling restore must delete the snapshot")
        for name in ("restore-editor.png", "restore-logs.png", "window-move-reopen-source.png", "window-move-reopen-moved.png"):
            shutil.copy2(root / name, directory / name)
        print("Session restore passed across five launches", flush=True)


def lifecycle(executable, directory):
    """Use a fresh profile and target only the dev tray icon."""
    with tempfile.TemporaryDirectory(prefix="tray-", dir=directory) as scratch:
        profile = Path(scratch) / "gpui-prefs.json"
        profile.write_text(json.dumps({"show_window_on_launch": False,"app_icon_visibility":"tray"}), encoding="utf-8")
        env = dict(os.environ, FUGUE_GPUI_DEV_DIR=scratch)
        env.pop("FUGUE_GPUI_CAPTURE", None)
        modes = [("hidden", []), ("forced", ["--open-settings"]), ("quit", [])]
        if env.get("FUGUE_TEST_SERVER"):
            modes.insert(0, ("reveal", []))
        for mode, args in modes:
            env["FUGUE_GPUI_LIFECYCLE"] = mode
            result = subprocess.run([str(executable), *args], cwd=ROOT, env=env, timeout=50,
                                    stderr=subprocess.STDOUT, stdout=subprocess.PIPE,
                                    encoding="utf-8", errors="replace")
            print(result.stdout, flush=True)
            result.check_returncode()
            if "RefCell already borrowed" in result.stdout:
                raise AssertionError("Workspace activation caused a nested GPUI update")
            if not (Path(scratch) / f"lifecycle-{mode}.txt").exists():
                raise AssertionError(f"Unexpected early exit at {mode}")
            if mode == "hidden":
                import runpy
                runpy.run_path(str(SCENARIOS))["windows_visibility_group"](result.stdout)
        data = json.loads(profile.read_text(encoding="utf-8"))
        if not data["show_window_on_launch"] or data["keep_running_after_last_window_closed"]:
            raise AssertionError("Startup preference changes did not persist")
        print("Tray lifecycle passed", flush=True)


def prepare_agent_restore(directory):
    import sqlite3
    for prefix, title in [('before', 'Meridian 标题检查'), ('after', 'Meridian 发布计划')]:
        db = sqlite3.connect(directory / (prefix + '.sqlite'))
        try:
            db.execute('CREATE TABLE threads(id TEXT PRIMARY KEY, name TEXT, title TEXT, '
                       'first_user_message TEXT, attached_thread_parent_id TEXT)')
            db.executemany("INSERT INTO threads VALUES (?,?, '', '', '')", [
                ('01a25e98-f090-7c9c-bb16-d264e1234567', title),
                ('01a25e98-f090-7c9c-bb16-d264e1234568', 'Other thread')])
            db.commit()
        finally:
            db.close()


def check_agent_restore(directory):
    import runpy
    if (directory / 'passed.txt').read_text() != 'Agent restore passed':
        raise AssertionError('Agent restore fixture did not finish')
    runpy.run_path(str(SCENARIOS))["windows_agent_startup_title"](directory)

    def read(suffix):
        with Image.open(directory / f'restore-{suffix}.png') as shot:
            return shot.convert('L').resize((1280, 800))

    def diff(a, b, bounds):
        return sum(ImageChops.difference(a, b).crop(bounds).histogram()[40:])

    before, named, loading, updated, reset, shell = map(
        read, ('before', 'named', 'loading', 'updated', 'default', 'shell'))
    pane = (38, 52, 225, 76)
    if diff(before, named, pane) < 100 or diff(updated, reset, pane) < 100:
        raise AssertionError('Pane label did not update')
    if diff(named, loading, pane) > 20 or diff(loading, updated, pane) > 20:
        raise AssertionError('The saved pane label changed while the agent was loading')
    caption = (221, 10, 365, 36)
    if diff(loading, updated, caption) < 100 or diff(updated, reset, caption) > 20:
        raise AssertionError('The tab title did not follow the verified conversation')
    if diff(reset, shell, pane) < 100:
        raise AssertionError('The shell did not reclaim the pane title')


def check_codex_draft(directory):
    """Observe the actual editable row independently of the terminal grid."""
    def read(suffix):
        with Image.open(directory / f"pty-draft{suffix}.png") as shot:
            return shot.convert("L").resize((1280, 800))

    initial, history, marked, restored = map(read, ("", "-history", "-marked", "-restored"))

    def rules(image):
        # The two horizontal dividers straddle the current prompt. Their
        # absolute position depends on the Codex footer and the terminal DPI.
        return [y for y in range(84, 785)
                if sum(image.crop((350, y, 930, y + 1)).histogram()[:220]) > 500]

    rows = rules(initial)
    if not rows or rules(history):
        raise AssertionError("Scrolling did not move the composer out of view")
    for image in (marked, restored):
        lines = rules(image)
        if not lines or abs(lines[-1] - rows[-1]) > 2:
            raise AssertionError("The live composer did not return to the input row")

    def underline(image):
        # The marked syllables span eight cells. The converted Chinese
        # characters and the caret alone must not leave that underline.
        bottom = rules(image)[-1]
        return max(sum(image.crop((75, y, 134, y + 1)).histogram()[:170])
                   for y in range(bottom - 12, bottom - 4))

    if underline(marked) < 46 or max(underline(initial), underline(restored)) >= 46:
        raise AssertionError("Missing or stale IME underline on the Codex prompt")
    y = rows[-1]
    changed = ImageChops.difference(initial, restored).crop((75, y - 23, 125, y - 3))
    if sum(changed.histogram()[50:]) < 70:
        raise AssertionError("The edited draft did not repaint after returning to its tab")

    rejoined, live = read("-rejoined"), read("-live")
    if not rules(rejoined) or not rules(live):
        raise AssertionError("Missing Codex prompt after resubscribing to the live terminal")
    y = rules(rejoined)[-1]
    if abs(rules(live)[-1] - y) > 2:
        raise AssertionError("The first keystroke after reconnect moved the prompt")
    # Only the last few cells change. Compare the rasterized text as well
    # as the client search and server viewport assertions in visual_composer.
    edited = ImageChops.difference(rejoined, live).crop((102, y - 23, 157, y - 3))
    if sum(edited.histogram()[38:]) < 15:
        raise AssertionError("The first key after reconnect did not repaint the draft")


    pane, tab, reset = map(read, ("-pane-name", "-tab-name", "-reset-name"))
    def pixels(a, b, region):
        return sum(ImageChops.difference(a, b).crop(region).histogram()[38:])

    header = (38, 52, 225, 76)
    caption = (211, 10, 340, 36)
    if pixels(live, pane, header) < 100 or pixels(live, pane, caption) > 15:
        raise AssertionError("Pane rename did not repaint just the pane title")
    if pixels(pane, tab, caption) < 100 or pixels(pane, tab, header) > 15:
        raise AssertionError("Tab rename did not repaint just the tab title")
    for region in (header, caption, (17, 54, 36, 75), (180, 11, 207, 35)):
        if pixels(live, reset, region) > 15:
            raise AssertionError("Reset did not restore the Codex names and icons")


def check_codex_find(directory):
    # The first match is in scrollback. A correct count without a reveal
    # would render the live draft and leave the orange highlight offscreen.
    def highlight(suffix):
        with Image.open(directory / f"pty-draft-find{suffix}.png") as image:
            grid = image.convert("RGB").resize((1280, 800))
            pixels = grid.load()
            ys = [y for y in range(80, 787) for x in range(10, 170)
                  if all(abs(c - t) < 12 for c, t in zip(pixels[x, y], (231, 180, 113)))]
        if len(ys) < 220 or max(ys) - min(ys) > 18:
            raise AssertionError(f"Missing or repeated Find highlight in {suffix!r}")
        return sum(ys) / len(ys)

    old, new, draft = map(highlight, ("", "-rejoined", "-live"))
    if abs(old - new) > 2 or new >= 150 or draft <= 650:
        raise AssertionError(f"Wrong terminal rows after reconnect: {old}, {new}, {draft}")


def check_terminal_stream(directory):
    """Confirm that live data reached the rendered pixels as well as the emulator."""
    if not (directory / "passed.txt").exists():
        raise RuntimeError("The PTY round trip did not complete")

    def lines(name):
        with Image.open(directory / f"pty-{name}.png") as shot:
            grid = shot.convert("L").resize((1280, 800))
            # Standard 12 pt Cascadia Mono measures 7 × 14 at the fixture scale.
            return [sum(grid.crop((17, y, 185, y+14)).histogram()[:186])
                    for y in (84, 112, 126, 140, 154)]

    for name, count in (("wait", 2), ("live", 3), ("keys", 5), ("local-restored", 4)):
        rows = lines(name)
        if any(x < 30 for x in rows[:count]) or any(x > 15 for x in rows[count:]):
            raise AssertionError(f"Unexpected TUI rows in {name}: {rows}")
    # The echo extends past the label and the following rows retain the
    # progress bars. Verify the rendered frame, in addition to the VT grid.
    with Image.open(directory / "pty-stream.png") as shot:
        stream = shot.convert("L").resize((1280, 800))
        for rect in ((112, 168, 203, 182), (18, 182, 520, 196), (18, 196, 520, 210)):
            if sum(stream.crop(rect).histogram()[:186]) < 100:
                raise AssertionError(f"Streaming TUI output missing at {rect}")
    # With a peer's taller grid and the cursor at home, only the last
    # prompt should be visible. The following local Return restores "keys".
    with Image.open(directory / "pty-peer-tall.png") as shot:
        grid = shot.convert("L").resize((1280, 800))
        above = sum(grid.crop((17, 84, 200, 770)).histogram()[:186])
        prompt = sum(grid.crop((17, 770, 200, 784)).histogram()[:186])
        if above > 15 or prompt < 200:
            raise AssertionError(f"Peer-sized TUI lost bottom alignment: {above=}, {prompt=}")
    exit_header(directory, "pty-exited", 0)
    # The optional Codex probe highlights its current option with a leading
    # arrow. Check that the marker itself moved, independent of the animated logo.
    if (directory / "pty-codex.png").is_file():
        check_codex_draft(directory)
        check_codex_find(directory)
        def marker(name):
            with Image.open(directory / f"pty-{name}.png") as shot:
                left = shot.convert("L").resize((1280, 800)).crop((18, 84, 27, 785))
                return [y for y in range(left.height)
                        if left.crop((0, y, left.width, y + 1)).getextrema()[0] < 200]
        before, after = marker("codex"), marker("codex-down")
        if not before or not after or min(after) <= max(before):
            raise AssertionError(f"Codex selection did not move down: {before}, {after}")
        # The second client should promote the shell icon, leaving the title
        # and the effective Codex keyboard target alone. The mute changes
        # only the trailing icon. Returning focus restores the original strip.
        strips = []
        for name in ORDER_CAPTURES:
            with Image.open(directory / f"{name}.png") as shot:
                strips.append(shot.convert("RGB").resize((1280, 800)).crop((0, 0, 1280, 46)))
        order, peer, muted, returned = strips
        def changed(a, b):
            return ImageChops.difference(a, b).convert("L").point(lambda p: 255 if p > 18 else 0)
        tiles = changed(order, peer)
        mute = changed(peer, muted)
        if not tiles.getbbox() or tiles.getbbox()[0] < 180 or tiles.getbbox()[2] > 250 or tiles.histogram()[255] < 90:
            raise AssertionError(f"Shared icon order changed unexpected pixels {tiles.getbbox()}")
        if not mute.getbbox() or mute.getbbox()[0] < 390 or mute.getbbox()[2] > 460 or mute.histogram()[255] < 12:
            raise AssertionError(f"Peer mute indicator changed unexpected pixels {mute.getbbox()}")
        if changed(order, returned).getbbox():
            raise AssertionError("Switching back to Codex did not restore the original tab strip")
        for name in CODEX_CAPTURES:
            if name == "pty-codex-named-side":
                continue  # The left sidebar shifts and reflows the grid.
            rows = marker(name.removeprefix("pty-"))
            expected = after if name in ("pty-codex-muted", "pty-codex-reordered",
                                          "pty-codex-revealed", "pty-codex-peer-split") else before
            if not rows or abs(min(rows) - min(expected)) > 3:
                raise AssertionError(f"Wrong Codex selection during peer focus at {name}: {rows}")
        # Check the two actual shell headers, the divider and the background
        # tab independently from the selection marker in the Codex terminal.
        regions = ((652, 54, 735, 76), (652, 312, 735, 341), (434, 13, 494, 35))
        for name, expected in zip(STRUCTURE_CAPTURES, ((True, True, True), (False, False, True),
                                                         (True, False, False))):
            with Image.open(directory / f"{name}.png") as shot:
                frame = shot.convert("L").resize((1280, 800))
            visible = tuple(sum(frame.crop(rect).histogram()[:186]) > 90 for rect in regions)
            if visible != expected:
                raise AssertionError(f"Peer pane or tab visibility at {name}: {visible}")
            if name == "pty-codex-peer-split":
                # Top inset 46, bottom inset 8 and eight points between panes.
                target = 46 + round((800 - 46 - 8 - 8) * .35)
                edges = [y for y in range(target - 4, target + 13) if frame.getpixel((854, y)) < 233]
                if not edges or abs(min(edges) - target) > 3 or abs(max(edges) - target - 8) > 3:
                    raise AssertionError(f"Peer split did not reach 35%: {edges}")
        # Same title and position before and after each focus change. Compare
        # both states to avoid depending on the exact ClearType glyph coverage.
        headers = []
        for name in REQUEST_CAPTURES:
            with Image.open(directory / f"{name}.png") as shot:
                frame = shot.convert("L").resize((1280, 800))
            headers.append([frame.crop(rect).histogram() for rect in
                            ((19, 53, 110, 75), (652, 52, 736, 74))])
        for pane, focused in enumerate((1, 0)):
            bright, dim = headers[focused][pane], headers[1 - focused][pane]
            if (sum(bright[:115]) < 80 or sum(dim[:115]) > 10
                    or sum(dim[:180]) < 60 or sum(bright[:92]) - sum(dim[:92]) < 30):
                raise AssertionError(f"Pane {pane} did not change emphasis at {REQUEST_CAPTURES[focused]}")
        # Match the actual text pixels across the two slots. The pane keeps
        # its own name even after the tab label is cleared.
        frames = []
        for name in LABEL_CAPTURES:
            with Image.open(directory / f"{name}.png") as shot:
                frames.append(shot.convert("L").resize((1280, 800)))
        named, reordered, side, cleared = frames
        label = named.crop((221, 12, 300, 34))
        if (sum(label.histogram()[:163]) < 140
                or changed(label, reordered.crop((462, 12, 541, 34))).histogram()[255] > 40
                or changed(label, cleared.crop((221, 12, 300, 34))).histogram()[255] < 100
                or sum(side.crop((51, 240, 130, 262)).histogram()[:163]) < 140):
            raise AssertionError("Peer rename, tab reorder or restoring the program title failed")
        # The sidebar removes the 38 pt tab strip and raises header content by 1 pt.
        header = (39, 53, 108, 75)
        pane = named.crop(header)
        if sum(pane.histogram()[:163]) < 100 or any(
                changed(pane, other).histogram()[255] > 40 for other in
                (reordered.crop(header), side.crop((371, 14, 440, 36)), cleared.crop(header))):
            raise AssertionError("Pane label changed with the tab label or tab style")
        moved = marker("codex-independent")
        if not moved or abs(min(moved) - min(after)) > 1 or abs(max(moved) - max(after)) > 1:
            raise AssertionError(f"Independent window lost the second Codex option: {moved}")
        # Moving the tab strip to the right frees 38 pt above the grid.
        sidebar = marker("codex-sidebar")
        if not sidebar or abs(min(after) - 38 - min(sidebar)) > 3:
            raise AssertionError(f"Codex selection after sidebar dismissal: {after}, {sidebar}")
        for name, expected in zip(SIDEBAR_CAPTURES, (before, after)):
            rows = marker(name.removeprefix("pty-"))
            if not rows or abs(min(expected) - 38 - min(rows)) > 3 or abs(max(expected) - 38 - max(rows)) > 3:
                raise AssertionError(f"Codex input did not repaint during sidebar motion at {name}: {rows}")
        resized = marker("codex-resized")
        if not resized or abs(min(before) - 38 - min(resized)) > 3 or max(resized) >= min(sidebar):
            raise AssertionError(f"Codex Up failed after resizing: {sidebar}, {resized}")
        with Image.open(directory / "pty-codex-resized.png") as shot:
            frame = shot.convert("L").resize((1280, 800))
            border = frame.crop((938, 345, 942, 346)).getextrema()[0]
            if border + 5 >= min(frame.getpixel((936, 345)), frame.getpixel((945, 345))):
                raise AssertionError("Codex right sidebar did not stay at 340 pt on Escape")
        split = marker("codex-divider")
        if not split or abs(min(split) - min(before)) > 3:
            raise AssertionError(f"Codex Up failed after divider release: {split}")
        with Image.open(directory / "pty-codex-divider.png") as shot:
            frame = shot.convert("L").resize((1280, 800))
            for edge in (751, 760):
                if frame.crop((edge - 1, 330, edge + 2, 331)).getextrema()[0] >= 234:
                    raise AssertionError(f"Codex split did not follow the final release at {edge}")
        # Follow the same narrow Codex grid through a reversal. The header
        # shifts with the card, so sample below the header in pane coordinates.
        first = marker("codex-divider")
        if not first:
            raise AssertionError("No selection before Codex began floating")
        for name, dy, option in zip(LAYER_CAPTURES, (62, 36), (1, 0)):
            with Image.open(directory / f"{name}.png") as shot:
                frame = shot.convert("L").resize((1280, 800))
                edge = next((y for y in range(40, 180) if frame.getpixel((463, y)) >= 244), 0)
            if abs(edge - 47 - dy) > 3:
                raise AssertionError(f"Unexpected moving pane edge at {name}: {edge}")
            rows = [y for y in marker(name.removeprefix("pty-")) if y + 84 > edge + 45]
            distance = dy + option * (min(after) - min(before))
            if not rows or abs(min(rows) - min(first) - distance) > 3 or abs(max(rows) - max(first) - distance) > 3:
                raise AssertionError(f"Wrong selection in the moving Codex pane at {name}: {rows}")
        for name, top, baseline, reference_top in zip(
                FLOAT_ZOOM_CAPTURES, (134, 47), ("codex-floating", "codex-divider"), (196, 47)):
            with Image.open(directory / f"{name}.png") as shot:
                frame = shot.convert("L").resize((1280, 800))
                edge = next((y for y in range(40, 300) if frame.getpixel((448, y)) >= 244), 0)
            if abs(edge - top) > 3:
                raise AssertionError(f"Floating Codex zoom frame jumped at {name}: {edge}")
            rows = [y for y in marker(name.removeprefix("pty-")) if y + 84 > edge + 50]
            ref = [y for y in marker(baseline) if y + 84 > reference_top + 50]
            if not rows or not ref or any(abs((f(rows) - edge) - (f(ref) - reference_top)) > 3
                                          for f in (min, max)):
                raise AssertionError(f"Codex selection did not follow zoom at {name}: {rows}")
        with Image.open(directory / "pty-codex-floating.png") as shot:
            frame = shot.convert("L").resize((1280, 800))
            if frame.crop((18, 298, 27, 310)).getextrema()[0] > 195:
                raise AssertionError("Restored Codex did not redraw the first menu selection")
            if frame.getpixel((853, 354)) - frame.getpixel((858, 354)) < 8:
                raise AssertionError("Restored floating terminal lost its resized right edge")
        with Image.open(directory / "pty-codex-new-pane.png") as shot:
            frame = shot.convert("L").resize((1280, 800))
            for edge in (509, 518):
                if frame.crop((edge - 1, 135, edge + 2, 136)).getextrema()[0] >= 232:
                    raise AssertionError("Expected a 40% tiled split behind Codex")
            if frame.crop((18, 298, 27, 310)).getextrema()[0] > 195:
                raise AssertionError("Creating a tiled pane lost the original floating terminal")
        with Image.open(directory / "pty-codex-new-floating.png") as shot:
            frame = shot.convert("L").resize((1280, 800))
            if frame.getpixel((648, 314)) - frame.getpixel((642, 314)) < 10:
                raise AssertionError("Expected a separate floating terminal on the right")
        print("Codex input, split resize, floating creation, restoration, docking and independent redraw passed")
    print("Terminal input, background updates and shared redraws passed")


def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--status", action="store_true", help="Check local OSC 7501 processes, groups and acknowledgement")
    group.add_argument("--notices", action="store_true", help="Check terminal notifications and activation")
    group.add_argument("--catalog", action="store_true", help="Check pinned commands, preference pages and switches")
    group.add_argument("--shared", action="store_true", help="Check appearance, shortcuts and local sidebar state across windows")
    group.add_argument("--scroll-tabs", action="store_true", help="Check overflow, held selection and tab dragging on both axes")
    group.add_argument("--server-labels", action="store_true", help="Check pairing links and Web Shell status selections")
    group.add_argument("--shortcut-groups", action="store_true", help="Check shortcut sections, shell keys and color modes")
    group.add_argument("--tab-keys", action="store_true", help="Check tab selection, input routing and Lua positions")
    group.add_argument("--pane-keys", action="store_true", help="Check configured pane resizing and floating dock actions")
    group.add_argument("--float-drag", action="store_true", help="Exercise floating window pointer capture, zoom and minimize")
    group.add_argument("--divider", action="store_true", help="Drag pane dividers and check hover geometry and terminal sizes")
    group.add_argument("--sidebar-resize", action="store_true", help="Drag both sidebar edges and check PTY grid sizes")
    group.add_argument("--offline", action="store_true", help="Check disconnected hosts and reconnect with a temporary server")
    group.add_argument("--confirmation", action="store_true", help="Check close popovers and the app-wide quit alert")
    group.add_argument("--footer", action="store_true", help="Check sidebar filter, host menu, focus and fade")
    group.add_argument("--pane-motion", action="store_true", help="Check pane buttons, split and zoom springs, and PTY sizing")
    group.add_argument("--keymap", action="store_true", help="Check Lua keymaps and shortcut settings")
    group.add_argument("--palette-style", action="store_true", help="Check palette material, grouped text, IME and handoff together")
    group.add_argument("--history", action="store_true", help="Check terminal scrollback, overlay thumb and scrolling settings")
    group.add_argument("--find", action="store_true", help="Check Find, scrollback and alternate-screen history")
    group.add_argument("--schemes", action="store_true", help="Check theme import, editor, validation and palette focus")
    group.add_argument("--directory-keys", action="store_true", help="Check rapid directory navigation and filtered theme selection")
    group.add_argument("--pane-topics", action="store_true", help="Check Feishu pane actions, relay partners and sibling handoff order")
    group.add_argument("--window-controls", action="store_true",
                       help="Check window buttons, fullscreen transitions and the green layout menu")
    group.add_argument("--toolbar", action="store_true", help="Check toolbar gestures, overflow and Customize View menus")
    group.add_argument("--session-targets", action="store_true", help="Verify new sessions on local and remote hosts")
    group.add_argument("--session-switcher", action="store_true", help="Check the title menu, session picker and window controls")
    group.add_argument("--menu-scroll", action="store_true", help="Check context menu selection, diagonal pointer travel, scrolling and transitions")
    group.add_argument("--zoom-focus", action="store_true", help="Check PTY input when joining a zoomed split")
    group.add_argument("--preview", action="store_true", help="Check tab menus, preview transitions and pane selection")
    group.add_argument("--lift", action="store_true", help="Check tab lift, close cancellation and spring return in all three layouts")
    group.add_argument("--activity-panel", action="store_true", help="Check the activity popover above horizontal tabs")
    group.add_argument("--activity-list", action="store_true", help="Check sidebar activity and selection")
    group.add_argument("--prompts", action="store_true", help="Check prompt navigation and synchronized repaint recovery")
    group.add_argument("--web-commands", action="store_true", help="Check the Web Shell palette on a private server")
    group.add_argument("--reconnect", action="store_true", help="Drop the local pipe with a live PTY and a pending host draft")
    group.add_argument("--diagnostics", action="store_true", help="Check the Diagnostics utility against an isolated local server")
    group.add_argument("--topic-routing", action="store_true", help="Check the terminal's Feishu topic routing card and management sheet")
    group.add_argument("--command-notice", action="store_true",
                       help="Check terminal command captions, notice transitions and retry on a private RPC stream")
    group.add_argument("--agent-commands", action="store_true",
                       help="Check the Agent Commands settings page and sheets with an isolated registry")
    group.add_argument("--server-settings", action="store_true",
                       help="Check the standalone four-page server window using isolated data")
    group.add_argument("--service-forms", action="store_true",
                       help="Check Remote Hosts and Integrations together in the main Settings window")
    group.add_argument("--baselines", action="store_true",
                       help="Capture the shared macOS states in one isolated Windows run")
    group.add_argument("--settings-navigation", action="store_true",
                       help="Check category artwork, search focus and Settings back and forward")
    group.add_argument("--typography", action="store_true", help="Check ANSI faces, all five preview styles and cursor menus")
    group.add_argument("--agents-pictures", action="store_true",
                       help="Check image previews with the Windows HEIF and HEVC extensions installed")
    group.add_argument("--agents-links", action="store_true",
                       help="Check transcript links and line navigation in a private Git workspace")
    group.add_argument("--agents-web", action="store_true",
                       help="Check the embedded WebView2 preview with an offline loopback site")
    group.add_argument("--agents-diff", action="store_true",
                       help="Check the Changes inspector with a private Git workspace and large patch")
    group.add_argument("--agents-folders", action="store_true",
                       help="Check host selection, completion, folder creation and launch over WebSocket")
    group.add_argument("--agents-editors", action="store_true",
                       help="Check native text selections and Antigravity role choices")
    group.add_argument("--agents-model-submit", action="store_true",
                       help="Check a held prompt and PTY input ordering across a model change")
    group.add_argument("--agents-switch", action="store_true",
                       help="Run a full handoff with a private server and offline CLI fixtures")
    group.add_argument("--agents", action="store_true",
                       help="Check Agents window, file inspector and composer with an isolated server")
    group.add_argument("--agents-sidebar", action="store_true",
                       help="Check Agents sidebar context actions against a temporary server")
    group.add_argument("--agents-footer", action="store_true",
                       help="Check Agents sidebar filter and host picker with temporary servers")
    group.add_argument("--agents-host-groups", action="store_true",
                       help="Check Agents host groups and reconnection with temporary servers")
    group.add_argument("--agents-draft-sessions", action="store_true",
                       help="Check Agents draft session naming and first send with an offline CLI")
    group.add_argument("--agents-activity-rows", action="store_true",
                       help="Check Agents activity rows, progress, hover and regrouping")
    group.add_argument("--agents-visible-panes", action="store_true",
                       help="Check Agent visibility, split close and hidden shell ordering")
    group.add_argument("--agents-selection", action="store_true",
                       help="Check Agents selection across reopen, moves and fallback")
    group.add_argument("--agents-navigation", action="store_true",
                       help="Check thread numbers, cycling, collapsed sections and model shortcuts")
    group.add_argument("--agents-preferences", action="store_true",
                       help="Check Agents send shortcut, server pages, settings reuse, focus and search")
    group.add_argument("--agents-motion", action="store_true",
                       help="Check Agents sidebar and palette transitions, input during dismissal and motion off")
    group.add_argument("--agents-reading", action="store_true",
                       help="Check Agents transcript previews, column width, nested scrolling and work log folds")
    group.add_argument("--agents-tabs", action="store_true",
                       help="Check Agents sidebar tab drags against a temporary server")
    group.add_argument("--agents-drop", action="store_true",
                       help="Check the native Agents attachment target, images, text and remote drafts")
    group.add_argument("--terminal-drop", action="store_true",
                       help="Exercise Windows OLE text and file drops in two disposable terminal panes")
    group.add_argument("--tab-input", action="store_true",
                       help="Check tab gestures, context menus, filtering and middle-click without the hosted TUI pass")
    group.add_argument("--workspace", action="store_true",
                       help="Batch tab, focus, hosted TUI, cursor and caption checks in one workspace")
    group.add_argument("--pty", action="store_true", help="Only exercise the live server TUI over named pipe and WebSocket")
    group.add_argument("--restore-agent", action="store_true", help="Restore a named thread after a local server restart")
    group.add_argument("--composer", action="store_true", help="Edit an unsent draft in an isolated Codex TUI")
    args = parser.parse_args()
    directory = Path(tempfile.mkdtemp(prefix="fugue-gpui-"))
    print(f"Captures: {directory}", flush=True)
    cargo = shutil.which("cargo") or str(Path.home() / ".cargo" / "bin" / "cargo.exe")
    mode = "1"
    if args.agents_pictures:
        mode = "agents-pictures"
    elif args.agents_links:
        mode = "agents-links"
    elif args.agents_web:
        mode = "agents-web"
    elif args.agents_diff:
        mode = "agents-context"
    elif args.agents_folders:
        mode = "agents-folders"
    elif args.agents_editors:
        mode = "agents-editors"
    elif args.agents_model_submit:
        mode = "agents-model-submit"
    elif args.agents_switch:
        mode = "agents-switch"
    elif args.agents:
        mode = "agents-only"
    elif args.agents_sidebar:
        mode = "agents-sidebar"
    elif args.agents_footer:
        mode = "agents-footer"
    elif args.agents_host_groups:
        mode = "agents-host-groups"
    elif args.agents_draft_sessions:
        mode = "agents-draft-sessions"
    elif args.agents_activity_rows:
        mode = "agents-activity-rows"
    elif args.agents_visible_panes:
        mode = "agents-visible-panes"
    elif args.agents_selection:
        mode = "agents-selection"
    elif args.agents_navigation:
        mode = "agents-navigation"
    elif args.agents_preferences:
        mode = "agents-preferences"
    elif args.agents_motion:
        mode = "agents-motion"
    elif args.agents_reading:
        mode = "agents-reading"
    elif args.agents_tabs:
        mode = "agents-tabs"
    elif args.agents_drop:
        mode = "agents-drop"
    elif args.terminal_drop:
        mode = "terminal-drop"
    elif args.tab_input:
        mode = "tab-input"
    elif args.workspace:
        mode = "workspace"
    elif args.restore_agent:
        mode = "restore-agent"
        prepare_agent_restore(directory)
    elif args.composer:
        mode = "composer"
    elif args.pty:
        mode = "pty"
    elif args.reconnect:
        mode = "reconnect"
    elif args.diagnostics:
        mode = "diagnostics"
    elif args.topic_routing:
        mode = "topic-routing"
    elif args.service_forms:
        mode = "hosts"
    elif args.baselines:
        mode = "baselines"
    elif args.settings_navigation:
        mode = "navigation"
    elif args.web_commands:
        mode = "webcommands"
    elif args.status:
        mode = "status"
    elif args.notices:
        mode = "notices"
    elif args.catalog:
        mode = "catalog"
    elif args.shared:
        mode = "shared"
    elif args.scroll_tabs:
        mode = "scroll-tabs"
    elif args.server_labels:
        mode = "server-labels"
    elif args.shortcut_groups:
        mode = "shortcut-groups"
    elif args.tab_keys:
        mode = "tab-keys"
    elif args.pane_keys:
        mode = "pane-keys"
    elif args.float_drag:
        mode = "float-drag"
    elif args.divider:
        mode = "divider"
    elif args.sidebar_resize:
        mode = "sidebar-resize"
    elif args.offline:
        mode = "offline"
    elif args.confirmation:
        mode = "confirmation"
    elif args.footer:
        mode = "footer"
    elif args.pane_motion:
        mode = "pane-motion"
    elif args.keymap:
        mode = "keymap"
    elif args.palette_style:
        mode = "palette-style"
    elif args.history:
        mode = "history"
    elif args.find:
        mode = "find"
    elif args.schemes:
        mode = "schemes"
    elif args.directory_keys:
        mode = "directory-keys"
    elif args.pane_topics:
        mode = "pane-topics"
    elif args.window_controls:
        mode = "traffic"
    elif args.toolbar:
        mode = "toolbar"
    elif args.session_targets:
        mode = "session-targets"
    elif args.session_switcher:
        mode = "switcher"
    elif args.menu_scroll:
        mode = "menu-scroll"
    elif args.zoom_focus:
        mode = "zoom-focus"
    elif args.preview:
        mode = "preview"
    elif args.lift:
        mode = "lift"
    elif args.activity_panel:
        mode = "activity-panel"
    elif args.activity_list:
        mode = "activity-list"
    elif args.prompts:
        mode = "prompts"
    env = dict(os.environ, FUGUE_GPUI_DEV_DIR=str(directory), FUGUE_GPUI_CAPTURE=mode)
    env.setdefault("CARGO_PROFILE_DEV_DEBUG", "0")
    if args.composer:
        exe = env.get("FUGUE_TEST_CODEX") or shutil.which("codex.exe")
        if not exe:
            parser.error("The composer check requires codex.exe or FUGUE_TEST_CODEX")
        env["FUGUE_TEST_CODEX"] = str(Path(exe).resolve(strict=True))
    if args.agents or args.agents_reading or args.agents_motion or args.agents_preferences or args.agents_navigation or args.agents_selection or args.agents_visible_panes or args.agents_activity_rows or args.agents_draft_sessions or args.agents_host_groups or args.agents_footer or args.agents_sidebar or args.agents_tabs or args.agents_editors or args.agents_model_submit or args.agents_switch or args.agents_folders or args.agents_pictures or args.agents_links or args.agents_web or args.agents_diff or args.workspace or args.zoom_focus or args.pane_topics or args.restore_agent:
        # Keep the one-window batch independent of the optional external
        # Codex smoke test and its extra windows. --pty still supports it.
        env.pop("FUGUE_TEST_CODEX", None)
        if "FUGUE_TEST_SERVER" in env:
            env["FUGUE_TEST_SERVER"] = str(Path(env["FUGUE_TEST_SERVER"]).resolve(strict=True))
        else:
            # Use the same SDK as the dev package. The raw Cargo output
            # directory does not contain the DLL that ships with the server.
            import platform
            arch = "arm64" if platform.machine().lower() in ("arm64", "aarch64") else "x86_64"
            cache = ROOT.parents[1] / ".cache"
            sdk = Path(env.get("FUGUE_GHOSTTY_VT_DIR") or cache / f"ghostty-vt-windows-{arch}").resolve()
            if (sdk / "bin/ghostty-vt.dll").is_file():
                env["FUGUE_GHOSTTY_VT_DIR"] = str(sdk)
                env["PATH"] = str(sdk / "bin") + os.pathsep + env.get("PATH", "")
            zig = cache / f"zig-{arch}-windows-0.17.0/zig.exe"
            if zig.is_file():
                env.setdefault("FUGUE_ZIG_BIN", str(zig))
    if "FUGUE_TEST_SERVER" not in env:
        exe = ROOT.parents[1] / "dist/server/windows-x86_64/fugue-server.exe"
        if args.agents or args.agents_reading or args.agents_motion or args.agents_preferences or args.agents_navigation or args.agents_selection or args.agents_visible_panes or args.agents_activity_rows or args.agents_draft_sessions or args.agents_host_groups or args.agents_footer or args.agents_sidebar or args.agents_tabs or args.agents_editors or args.agents_model_submit or args.agents_switch or args.agents_folders or args.agents_pictures or args.agents_links or args.agents_web or args.agents_diff or args.workspace or args.zoom_focus or args.pane_topics or args.restore_agent or not exe.is_file():
            server = ROOT.parents[1] / "server"
            subprocess.run([cargo, "build", "--locked", "--bin", "fugue-server"], cwd=server, env=env, check=True)
            exe = server / env.get("CARGO_TARGET_DIR", "target") / "debug/fugue-server.exe"
        env["FUGUE_TEST_SERVER"] = str(exe)
    if args.agents_web and "FUGUE_TEST_CLI" not in env:
        server = ROOT.parents[1] / "server"
        subprocess.run([cargo, "build", "--locked", "-p", "fugue-cli", "--bin", "fugue"], cwd=server, env=env, check=True)
        env["FUGUE_TEST_CLI"] = str(server / env.get("CARGO_TARGET_DIR", "target") / "debug/fugue.exe")
    if not Path(env["FUGUE_TEST_SERVER"]).is_file():
        raise FileNotFoundError("FUGUE_TEST_SERVER must point to the Windows server executable")
    if args.command_notice:
        import runpy
        env["FUGUE_GPUI_CAPTURE"] = "command-notice"
        subprocess.run([cargo, "run", "--locked", "--features", "visual-tests", "--", "--light"],
                       cwd=ROOT, env=env, check=True)
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Terminal command notice check did not finish")
        runpy.run_path(str(SCENARIOS))["windows_command_notice"](directory)
        return
    if args.agent_commands:
        import runpy
        env["FUGUE_GPUI_CAPTURE"] = "agent-commands"
        subprocess.run([cargo, "run", "--locked", "--features", "visual-tests", "--",
                        "--server-settings", "--page", "agentCommands", "--light"], cwd=ROOT, env=env, check=True)
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Agent Commands settings did not finish")
        runpy.run_path(str(SCENARIOS))["windows_agent_commands"](directory)
        return
    if args.server_settings:
        env["FUGUE_GPUI_CAPTURE"] = "server-settings"
        subprocess.run([cargo, "run", "--locked", "--features", "visual-tests", "--",
                        "--server-settings", "--page", "schedules", "--light"], cwd=ROOT, env=env, check=True)
        if not (directory / "server-settings.ok").is_file():
            raise RuntimeError("Standalone settings did not finish")
        for suffix in (
            "", "-selection-config", "-selection-mask", "-selection-status", "-editing", "-partial", "-status-pending", "-status-timeout",
            "-selection-status-error", "-invalid",
            "-selection-invalid", "-rejected", "-selection-save-error", "-locked", "-failed", "-selection-error",
            "-token-visible", "-token-copied", "-token-restored", "-token-hidden",
            "-token-cancel-show", "-token-cancel-copy",
            "-integrations", "-schedules", "-hosts", "-dark-zh", "-search", "-pairing", "-relay",
            "-search-deep", "-search-back", "-web-relay", "-feishu-relay", "-disconnected", "-connecting",
            "-unavailable-zh", "-denied-zh", "-relay-resumed", "-recovered",
            "-host-open", "-host-interrupted", "-host-resumed", "-host-closed",
            "-host-add-web", "-host-edit", "-host-permission", "-host-token-kept", "-host-badge",
            "-host-conflict",
            "-host-unsupported", "-host-row", "-host-actions", "-host-confirm-zh", "-host-cancelled",
            "-host-confirm", "-host-removed", "-selection-pairing", "-selection-address",
            "-address-long", "-selection-long", "-address-narrow", "-selection-narrow",
            "-selection-relay", "-jump-agents", "-jump-web", "-jump-feishu",
            "-jump-repeat", "-jump-draft", "-bot-editor", "-bot-controls",
            "-bot-launcher", "-bot-owner", "-bot-unpaired-zh",
        ):
            with Image.open(directory / ("server-settings" + suffix + ".png")) as image:
                if abs(image.width / image.height - SETTINGS_SIZE[0] / SETTINGS_SIZE[1]) > .04:
                    raise AssertionError("Incorrect server settings frame " + suffix)
                low, high = image.convert("L").getextrema()
                if high - low < 60:
                    raise AssertionError("Empty server settings frame " + suffix)
        def linked_panel(suffix):
            with Image.open(directory / f"server-settings-jump-{suffix}.png") as shot:
                return shot.convert("RGB").resize(SETTINGS_SIZE).crop((235, 59, 708, 310))

        first, repeat = linked_panel("feishu"), linked_panel("repeat")
        if ImageChops.difference(first, repeat).convert("L").getextrema()[1] > 8:
            raise AssertionError("Repeating a Feishu request after scrolling did not return to the same row")
        server_network_controls(directory)
        server_bot_controls(directory)
        check_settings_text(directory, standalone=True)
        print("Standalone server settings, validation and startup overrides passed")
        return
    launch = [cargo, "run", "--locked", "--features", "visual-tests"]
    if args.agents_pictures:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Picture checks passed":
            raise RuntimeError("Picture preview scenario did not finish")
        check_agent_pictures(directory)
        print("SVG text, scrolling, orientation, HEIC, copy and image errors passed")
        return
    if args.agents_links:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Path checks passed":
            raise RuntimeError("Transcript link scenario did not finish")
        check_agent_links(directory)
        print("File target resolution, copy, cite and line navigation passed")
        return
    if args.agents_web:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Web checks passed":
            raise RuntimeError("WebView2 scenario did not finish")
        check_agent_web(directory)
        print("WebView2 navigation, loading, retry and return checks passed")
        return
    if args.agents_diff:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Context checks passed":
            raise RuntimeError("Changes inspector checks did not finish")
        check_agent_diff(directory)
        print("Changes inspector and working-directory checks passed")
        return
    if args.agents_folders:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Folder sheets passed":
            raise RuntimeError("Remote folder checks did not finish")
        check_agent_folders(directory)
        print("Remote folder sheets and launch passed")
        return
    if args.agents_editors:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Agents window checks passed":
            raise RuntimeError("Agent text selection checks did not finish")
        check_agent_editors(directory)
        print("Agent selections and Orchestrator choices passed")
        return
    if args.agents_model_submit:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Agents window checks passed":
            raise RuntimeError("Model submission checks did not finish")
        check_model_submission(directory)
        print("Model change and queued PTY submission passed")
        return
    if args.agents_switch:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Live server handoff passed":
            raise RuntimeError("Live server handoff did not finish")
        check_live_handoff(directory)
        print("Live agent handoff passed")
        return
    if args.agents:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        marker = directory / "passed.txt"
        if not marker.is_file() or marker.read_text(encoding="utf8") != "Agents window checks passed":
            raise RuntimeError("Agents window checks did not finish")
        check_agents_window(directory)
        check_agents_inspector(directory)
        check_agents_composer(directory)
        check_agents_terminal(directory)
        check_agents_replies(directory)
        check_agents_quotes(directory)
        check_agents_web(directory)
        check_agents_models(directory)
        print("Agents window, inspector, composer, terminal, replies, quotes, browser and models passed")
        return
    if args.agents_sidebar:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_sidebar(directory)
        print("Agents sidebar menus, pins and inline editing passed")
        return
    if args.agents_footer:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_footer(directory)
        print("Agents footer filter and host choice passed")
        return
    if args.agents_host_groups:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_host_groups(directory)
        print("Agents host groups and reconnection passed")
        return
    if args.agents_draft_sessions:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_draft_sessions(directory)
        print("Agents draft session naming and first send passed")
        return
    if args.agents_activity_rows:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_activity_rows(directory)
        print("Agents activity rows passed")
        return
    if args.agents_visible_panes:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_visible_panes(directory)
        print("Agents visible panes passed")
        return
    if args.agents_selection:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_selection(directory)
        print("Agents selection passed")
        return
    if args.agents_navigation:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_navigation(directory)
        print("Agents navigation passed")
        return
    if args.agents_preferences:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_preferences(directory)
        print("Agents preferences passed")
        return
    if args.agents_motion:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_motion(directory)
        print("Agents motion passed")
        return
    if args.agents_reading:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_reading(directory)
        print("Agents reading passed")
        return
    if args.agents_tabs:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_tabs(directory)
        print("Agents sidebar tab reorder and session moves passed")
        return
    if args.agents_drop:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        agents_drop(directory)
        print("Agents attachment drops, feedback, draft routing and cancellation passed")
        return
    if args.terminal_drop:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        terminal_drop(directory)
        print("Terminal text and file drops, Find exclusion and paste sheet passed")
        return
    if args.directory_keys:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        directory_keys(directory)
        print("Directory key order, edit cancellation and initial theme selection passed")
        return
    if args.pane_topics:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        pane_topics(directory)
        print("Feishu pane actions, relay partner and sibling handoff checks passed")
        return
    if args.window_controls:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Window state checks passed":
            raise RuntimeError("Window control checks did not finish")
        check_lights(directory)
        window_tiles(directory)
        check_light_edges(directory, states=("main-light", "settings-interface", "settings-interface-dark"))
        print("Window controls, fullscreen bar and layout menu passed")
        return
    if args.toolbar:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Toolbar checks passed":
            raise RuntimeError("Toolbar checks did not finish")
        toolbar_interactions(directory)
        print(f"Checked {len(TOOLBARS)} toolbar states, layout changes and window controls")
        return
    if args.session_targets:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        session_targets(directory)
        print("Session destination, host chooser and stale menu checks passed")
        return
    if args.session_switcher:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Window state checks passed":
            raise RuntimeError("Session picker and window state checks did not finish")
        with Image.open(directory / "main-light.png") as shot:
            compare_main_lights("main-light", shot)
        session_switcher(directory)
        print("Session title menu, picker, cross-window directory and window controls passed")
        return
    if args.menu_scroll:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        menu_scroll(directory)
        print("Menu prefix selection, keyboard scrolling and submenu reopening passed")
        return
    if args.zoom_focus:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        zoom_focus(directory)
        print("Zoomed session input and restored split passed")
        return
    if args.tab_input:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        if (directory / "passed.txt").read_text(encoding="utf8") != "Tab input checks passed":
            raise RuntimeError("Tab input checks did not finish")
        tab_input(directory)
        print(f"Checked {len(TAB_INPUT)} tab states, context clicks and drag cancellation")
        return
    if args.workspace:
        subprocess.run([*launch, "--", "--light"], cwd=ROOT, env=env, check=True)
        marker = directory / "passed.txt"
        if not marker.is_file() or marker.read_text(encoding="utf8") != "Workspace interaction checks passed":
            raise RuntimeError("Workspace batch did not finish")
        tab_input(directory)
        terminal_focus(directory)
        check_terminal_stream(directory)
        terminal_cursor(directory)
        print("Tab drag, PTY focus, hosted stream, cursor and caption checks passed in one workspace")
        return
    if args.typography:
        # Use independent preference directories. The face picker changes the
        # primary font and spacing, while the numeric checks use the default face.
        for capture in ("typography", "numeric", "split"):
            output = directory / capture
            output.mkdir()
            subprocess.run(launch, cwd=ROOT, check=True, env=dict(
                env, FUGUE_GPUI_DEV_DIR=str(output), FUGUE_GPUI_CAPTURE=capture))
            if not (output / "passed.txt").is_file():
                raise RuntimeError(f"{capture} did not finish")
        typography_controls(directory / "typography")
        typography_styles(directory / "numeric")
        numeric_settings(directory / "numeric")
        print("Terminal faces, font settings, cursor menus and cached ANSI rendering passed")
        return
    subprocess.run(launch, cwd=ROOT, env=env, check=True)
    if args.reconnect:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Local reconnect did not finish")
        def frame(state):
            with Image.open(directory / f"reconnect-{state}.png") as image:
                return image.convert("RGB")
        for a, b in (("draft", "offline"), ("offline", "recovered"), ("before", "live"), ("live", "auto"),
                     ("stopped", "dismissed"), ("dismissed", "restart"), ("restart", "restart-zh"),
                     ("restart-zh", "restored"), ("hosted", "handoff"), ("handoff", "crash")):
            if not ImageChops.difference(frame(a), frame(b)).getbbox():
                raise AssertionError(f"No visual change between {a} and {b}")
        import runpy
        runpy.run_path(str(SCENARIOS))["windows_requested_session"](frame)
        # All three states must keep the last terminal frame readable. Only
        # the lower-right notice may change once the child has stopped.
        before = frame("dismissed")
        width, height = before.size
        for state in ("stopped", "restart"):
            change = ImageChops.difference(before, frame(state))
            if change.crop((0, 0, width, height // 2)).getbbox():
                raise AssertionError(f"Lost terminal changed while read-only in {state}")
            region = change.crop((width // 2, height * 4 // 5, width, height))
            if sum(region.convert("L").histogram()[26:]) < 300:
                raise AssertionError(f"Missing bottom-right notification in {state}")
        print("Live terminal, settings draft, pipe recovery, daemon restart, split restore, ConPTY handoff and input passed")
        return
    if args.diagnostics:
        diagnostics_states(directory)
        return
    if args.topic_routing:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Topic routing did not finish")
        def panel(name):
            with Image.open(directory / ("routing-" + name + ".png")) as shot:
                return shot.convert("RGB").resize(SETTINGS_SIZE)

        for name in ("card", "sheet", "filter", "routed", "collapsed", "expanded-search", "picker", "default", "applied",
                     "dark", "paused", "empty", "reset-menu", "offline"):
            low, high = panel(name).convert("L").getextrema()
            if high - low < 65:
                raise AssertionError("Blank topic routing frame " + name)
        for first, second in (("sheet", "filter"), ("sheet", "routed"), ("routed", "collapsed"),
                              ("collapsed", "expanded-search"), ("empty", "reset-menu"),
                              ("sheet", "picker"), ("default", "applied"), ("dark", "paused")):
            if not ImageChops.difference(panel(first), panel(second)).crop((40, 115, 700, 370)).getbbox():
                raise AssertionError(f"No route list change between {first} and {second}")
        print("Feishu topic routing and management sheet passed in 14 states")
        return
    if args.service_forms:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Service form checks did not finish")
        check_settings_text(directory, services_only=True)
        feishu_registration(directory, forms_only=True)
        service_controls(directory)
        relay_form(directory)
        relay_directory(directory)
        print("Remote Hosts, relay settings and Integrations controls passed")
        return
    if args.settings_navigation or args.baselines:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Settings navigation did not finish")
        settings_navigation(directory)
        switch_tracking(directory)
        settings_updates(directory)
        settings_artwork(directory)
        picker_artwork(directory)
        if args.baselines:
            shared_baselines(directory)
        print("Settings search, shortcut modifiers, switch tracking, sidebar artwork and history control passed")
        return
    if args.status:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Local ConPTY status test did not finish")
        local_status(directory)
        print("Local status reports, group selection, acknowledgement and exit passed")
        return
    if args.notices:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Terminal notification test did not finish")
        terminal_notices(directory)
        activity_alerts(directory)
        print("Terminal notification delivery, focus and preferences passed")
        return
    if args.catalog:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Command catalog test did not finish")
        palette_catalog(directory)
        print("Pinned commands, live setting changes and localized selection passed")
        return
    if args.shared:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Shared settings test did not finish")
        shared_preferences(directory)
        print("Independent workspace settings, sidebar persistence, shortcuts and PTY echo passed")
        return
    if args.scroll_tabs:
        if (directory / "passed.txt").read_text(encoding="utf8") != "Tab scroll checks passed":
            raise RuntimeError("The long tab strip checks did not finish")
        strip_scroll(directory)
        print("Long strip selection, scrolling, edge drag and cancellation passed")
        return
    if args.server_labels:
        server_labels(directory)
        print("Pairing links and Web Shell status selections passed")
        return
    if args.shortcut_groups:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The shortcut groups test did not finish")
        shortcut_groups(directory)
        print("Shortcut groups, editing keys, read-only rows and color schemes passed")
        return
    if args.tab_keys:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The tab key test did not finish")
        tab_keys(directory)
        print("Tab selection, read-only shortcut rows and Lua targeting passed")
        return
    if args.pane_keys:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The pane key test did not finish")
        pane_keys(directory)
        print("Pane key mappings, keyboard resize and docking passed")
        return
    if args.float_drag:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The floating window pointer test did not finish")
        float_drag(directory)
        print("Floating window edges, header drag, zoom, minimize and focus passed")
        return
    if args.divider:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The divider test did not finish")
        divider(directory)
        print("Divider geometry, grab offset, release, double-click and PTY sizes passed")
        return
    if args.sidebar_resize:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The sidebar resize test did not finish")
        sidebar_resize(directory)
        print("Sidebar bounds, mouse release, Escape, protected split and PTY size checks passed")
        return
    if args.offline:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The offline host test did not finish")
        sidebar_hosts(directory)
        print("Offline rows, host menu, reconnect and session preservation passed")
        return
    if args.confirmation:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The close and quit confirmation run did not finish")
        close_background(directory)
        quit_alert(directory)
        for name in STATES:
            if name.startswith("close-confirm-") and name != "close-confirm-quit":
                with Image.open(directory / f"{name}.png") as shot:
                    close_confirmation(name, shot)
        print("Close popovers, program navigation, quit alert and focus checks passed")
        return
    if args.footer:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The sidebar filter test did not finish")
        sidebar_footer(directory)
        print("Sidebar filter, IME, host selection, focus and motion checks passed")
        return
    if args.pane_motion:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The pane transition test did not finish")
        pane_motion(directory)
        print("Disabled button, pane springs, zoom reversal, and PTY resize checks passed")
        return
    if args.keymap:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The keymap test did not finish")
        shortcut_configuration(directory)
        print("Lua keymaps, sequences, modes, reload and GUI overrides passed")
        return
    if args.palette_style:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The palette style test did not finish")
        palette_style(directory)
        palette_values(directory, fields_only=True)
        palette_results(directory)
        agent_handoff(directory)
        print("Command palette stroke, labels, grouped results, IME and agent handoff passed")
        return
    if args.history:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The terminal history test did not finish")
        terminal_history(directory)
        print("Terminal history, overlay thumb, output and scrolling settings passed")
        return
    if args.preview:
        if (directory / "passed.txt").read_text(encoding="utf8") != "Tab preview checks passed":
            raise RuntimeError("Tab preview checks did not finish")
        tab_menus(directory)
        tab_previews(directory)
        print("Tab menus, hover timing, pane selection and desktop preview passed")
        return
    if args.lift:
        if (directory / "passed.txt").read_text(encoding="utf8") != "Tab lift checks passed":
            raise RuntimeError("Tab lift checks did not finish")
        tab_lift(directory)
        print("Tab lift, release, Escape, re-press, and working indicator checks passed")
        return
    if args.schemes:
        if (directory / "passed.txt").read_text(encoding="utf8") != "Theme checks passed":
            raise RuntimeError("Theme checks did not finish")
        theme_imports(directory)
        print(f"Theme commands, import, editor and extended palette passed in {len(SCHEME_STEPS)} states")
        return
    if args.find:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The terminal search test did not finish")
        terminal_find(directory)
        print("Find, IME, pane layout and alternate-screen history passed")
        return
    if args.activity_panel:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The horizontal activity test did not finish")
        activity_popover(directory)
        print("Activity popover, selection, process grouping, IME and scrolling checks passed")
        return
    if args.activity_list:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The sidebar activity test did not finish")
        activity_lists(directory)
        print("Activity priority, grouping, row animation, hover, filter and empty states passed")
        return
    if args.prompts:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The prompt navigation test did not finish")
        prompt_navigation(directory)
        print("Prompt navigation, scroll thumb and synchronized update deadline passed")
        return
    if args.web_commands:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("The Web Shell command test did not finish")
        web_commands(directory)
        print("Web Shell commands, links, settings and selection passed")
        return
    if args.restore_agent:
        check_agent_restore(directory)
        print("Agent restore, launch title, custom pane label and return to shell passed")
        return
    if args.composer:
        if not (directory / "passed.txt").is_file():
            raise RuntimeError("Codex composer fixture did not finish")
        check_codex_draft(directory)
        check_codex_find(directory)
        print("Real Codex draft editing, scrollback, composition, tab restoration and reconnect passed")
        return
    if args.pty:
        check_terminal_stream(directory)
        return
    target = Path(env.get("CARGO_TARGET_DIR", ROOT / "target"))
    if not target.is_absolute():
        target = ROOT / target
    titles_boot(target / "debug" / "fugue-gpui.exe", directory, env)
    cursor_boot(target / "debug" / "fugue-gpui.exe", directory, env)
    ime_boot(target / "debug" / "fugue-gpui.exe", directory, env)
    slider_boot(target / "debug" / "fugue-gpui.exe", directory, env)
    badge_boot(target / "debug" / "fugue-gpui.exe", directory, env)
    restore_boots(target / "debug" / "fugue-gpui.exe", directory, env)
    check(directory)
    comparison_page(directory)
    check_executable_icon(target / "debug" / "fugue-gpui.exe")
    lifecycle(target / "debug" / "fugue-gpui.exe", directory)


if __name__ == "__main__":
    main()
