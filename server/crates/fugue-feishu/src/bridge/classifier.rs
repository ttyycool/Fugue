//! Semantic classification of coding-agent terminal output for Feishu cards, as the Mac app
//! does it: every line of a capture is tagged (startup banner, user prompt, thinking, timing,
//! tool call, narrative, interactive prompt, chrome noise), consecutive tool calls fold into one
//! batch, and a turn is sliced into card-sized segments. A port of `FeishuOutputClassifier`
//! (Sources/FugueCodingAgents/FeishuOutputClassifier.swift).
//!
//! Character counts are Unicode scalar counts where Swift counts grapheme clusters; they differ
//! only for combining sequences (`⚠️`, flags), which can only nudge where a card splits.

use crate::bridge::screen_chrome;
use crate::bridge::segmenter::{
    self, SegmentSlice, TerminalViewportCursorSnapshot, DEFAULT_MAX_PANELS_PER_CARD, DEFAULT_MAX_SEGMENT_BYTES,
    DEFAULT_MAX_SEGMENT_CHARACTERS,
};
use fugue_agents::screen::cursor as cursor_spinner;
use fugue_conversations::text::truncate_inline;
use std::collections::{HashMap, HashSet};
use std::ops::Range;

/// What a line or block of agent output is (`AgentOutputCategory` / `FeishuOutputCategory`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum OutputCategory {
    StartupBanner,
    UserPrompt,
    Thinking,
    TimingMeta,
    ToolCall,
    Narrative,
    InteractivePrompt,
    ChromeNoise,
}

impl OutputCategory {
    pub const ALL: [OutputCategory; 8] = [
        Self::StartupBanner,
        Self::UserPrompt,
        Self::Thinking,
        Self::TimingMeta,
        Self::ToolCall,
        Self::Narrative,
        Self::InteractivePrompt,
        Self::ChromeNoise,
    ];

    /// The Swift enum's raw value (`startupBanner`, …).
    pub fn raw(self) -> &'static str {
        match self {
            Self::StartupBanner => "startupBanner",
            Self::UserPrompt => "userPrompt",
            Self::Thinking => "thinking",
            Self::TimingMeta => "timingMeta",
            Self::ToolCall => "toolCall",
            Self::Narrative => "narrative",
            Self::InteractivePrompt => "interactivePrompt",
            Self::ChromeNoise => "chromeNoise",
        }
    }

    pub fn display_label(self) -> &'static str {
        match self {
            Self::StartupBanner => "启动横幅 (startupBanner)",
            Self::UserPrompt => "用户输入 (userPrompt)",
            Self::Thinking => "思考过程 (thinking)",
            Self::TimingMeta => "耗时与快捷提示 (timingMeta)",
            Self::ToolCall => "工具调用 (toolCall)",
            Self::Narrative => "正式回复 (narrative)",
            Self::InteractivePrompt => "交互确认 (interactivePrompt)",
            Self::ChromeNoise => "界面噪音 (chromeNoise)",
        }
    }
}

/// A tool call's name and short detail (`FeishuClassifiedToolSummary`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassifiedToolSummary {
    pub name: String,
    pub detail: String,
    pub source_line: String,
}

/// Consecutive capture lines of one category (`FeishuClassifiedBlock`). `line_range` indexes the
/// classified lines.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassifiedBlock {
    pub category: OutputCategory,
    pub lines: Vec<String>,
    pub line_range: Range<usize>,
    pub tool_summary: Option<ClassifiedToolSummary>,
}

impl ClassifiedBlock {
    pub fn new(category: OutputCategory, lines: Vec<String>, line_range: Range<usize>) -> Self {
        Self { category, lines, line_range, tool_summary: None }
    }

    pub fn text(&self) -> String {
        self.lines.join("\n")
    }

    /// Characters of the lines joined by newlines.
    pub fn character_count(&self) -> usize {
        if self.lines.is_empty() {
            return 0;
        }
        self.lines.iter().map(|l| l.chars().count()).sum::<usize>() + self.lines.len() - 1
    }
}

/// A visible block, or a run of tool calls folded into one panel (`FeishuClassifiedCoalescedItem`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CoalescedItem {
    Block(ClassifiedBlock),
    ToolBatch { tools: Vec<ClassifiedToolSummary>, blocks: Vec<ClassifiedBlock>, folded_title: String },
}

impl CoalescedItem {
    pub fn block_count(&self) -> usize {
        match self {
            Self::Block(_) => 1,
            Self::ToolBatch { blocks, .. } => blocks.len(),
        }
    }

    pub fn character_count(&self) -> usize {
        match self {
            Self::Block(block) => block.character_count(),
            Self::ToolBatch { blocks, .. } => blocks.iter().map(ClassifiedBlock::character_count).sum(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CategoryMetrics {
    pub block_count: usize,
    pub line_count: usize,
    pub character_count: usize,
}

/// All blocks of a classified capture, in order (`FeishuClassificationResult`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ClassificationResult {
    pub blocks: Vec<ClassifiedBlock>,
}

impl ClassificationResult {
    /// Every block, consecutive tool calls folded (`coalescedItems`).
    pub fn coalesced_items(&self) -> Vec<CoalescedItem> {
        coalesce(&self.blocks, &HashSet::new())
    }

    /// The blocks without `hidden` categories, so tool calls separated only by hidden thinking,
    /// timing or chrome merge into one batch (`coalescedItems(hiding:)`).
    pub fn coalesced_items_hiding(&self, hidden: &HashSet<OutputCategory>) -> Vec<CoalescedItem> {
        coalesce(&self.blocks, hidden)
    }

    pub fn metrics_by_category(&self) -> HashMap<OutputCategory, CategoryMetrics> {
        compute_metrics_by_category(&self.blocks)
    }

    pub fn tool_batch_count(&self) -> usize {
        self.coalesced_items().iter().filter(|i| matches!(i, CoalescedItem::ToolBatch { .. })).count()
    }
}

/// A card-sized slice with its already classified visible items (`FeishuClassifiedSegment`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassifiedSegment {
    pub slice: SegmentSlice,
    pub visible_items: Vec<CoalescedItem>,
}

impl ClassifiedSegment {
    pub fn text(&self) -> &str {
        &self.slice.text
    }

    pub fn start_line(&self) -> usize {
        self.slice.start_line
    }

    pub fn end_line(&self) -> usize {
        self.slice.end_line
    }

    pub fn starts_with_user_prompt(&self) -> bool {
        matches!(self.visible_items.first(), Some(CoalescedItem::Block(b)) if b.category == OutputCategory::UserPrompt)
    }

    pub fn is_startup_banner_only(&self) -> bool {
        !self.visible_items.is_empty()
            && self
                .visible_items
                .iter()
                .all(|i| matches!(i, CoalescedItem::Block(b) if b.category == OutputCategory::StartupBanner))
    }

    pub fn is_prompt_only(&self) -> bool {
        if self.visible_items.is_empty() {
            return false;
        }
        let mut saw_prompt = false;
        for item in &self.visible_items {
            let CoalescedItem::Block(block) = item else { return false };
            match block.category {
                OutputCategory::UserPrompt => saw_prompt = true,
                OutputCategory::StartupBanner => {}
                _ => return false,
            }
        }
        saw_prompt
    }
}

/// Which optional categories a card shows (`FeishuOutputDisplayOptions`; default: tool calls on,
/// thinking off).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct OutputDisplayOptions {
    pub show_tool_calls: bool,
    pub show_thinking_process: bool,
    /// The lines were written from the agent's own record (`track_a::render_virtual_screen`),
    /// not read off a screen: they are classified by how they were written
    /// (`classify_transcript_lines`).
    pub transcript: bool,
    /// The agent keeps no record the server reads (`track_a::reads_record_of`): its card has no
    /// conversation to wait for, and says so.
    pub recordless: bool,
}

impl Default for OutputDisplayOptions {
    fn default() -> Self {
        Self { show_tool_calls: true, show_thinking_process: false, transcript: false, recordless: false }
    }
}

impl OutputDisplayOptions {
    /// `lines` classified the way these options say they were made.
    pub fn classify(&self, lines: &[String]) -> ClassificationResult {
        if self.transcript {
            classify_transcript_lines(lines)
        } else {
            classify_normalized_lines(lines, None)
        }
    }
}

impl OutputDisplayOptions {
    pub fn hidden_categories(&self) -> HashSet<OutputCategory> {
        let mut hidden: HashSet<OutputCategory> = [OutputCategory::TimingMeta, OutputCategory::ChromeNoise].into();
        if !self.show_tool_calls {
            hidden.insert(OutputCategory::ToolCall);
        }
        if !self.show_thinking_process {
            hidden.insert(OutputCategory::Thinking);
        }
        hidden
    }
}

/// `FeishuOutputClassifier.defaultFeishuHiddenCategories`.
pub fn default_feishu_hidden_categories() -> HashSet<OutputCategory> {
    [OutputCategory::Thinking, OutputCategory::TimingMeta, OutputCategory::ChromeNoise].into()
}

/// The budgets `segment_for_feishu_cards` slices with (the Swift's default arguments).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SegmentOptions {
    pub max_characters: usize,
    pub max_bytes: usize,
    pub max_panels_per_card: usize,
    pub display_options: OutputDisplayOptions,
}

impl Default for SegmentOptions {
    fn default() -> Self {
        Self {
            max_characters: DEFAULT_MAX_SEGMENT_CHARACTERS,
            max_bytes: DEFAULT_MAX_SEGMENT_BYTES,
            max_panels_per_card: DEFAULT_MAX_PANELS_PER_CARD,
            display_options: OutputDisplayOptions::default(),
        }
    }
}

/// Tool calls render as one collapsed panel per batch, so against `max_characters` a batch costs
/// only this much per card, not its full text; its full text still counts toward `max_bytes`.
pub const FOLDED_TOOL_PANEL_WEIGHT: usize = 40;


// MARK: - Text helpers (Swift `CharacterSet` and `trimmingCharacters` semantics)

/// `CharacterSet.whitespaces`: tab and the Unicode space separators (Zs).
fn is_h_space(c: char) -> bool {
    matches!(
        c,
        '\t' | ' ' | '\u{A0}' | '\u{1680}' | '\u{2000}'..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}'
    )
}

/// `trimmingCharacters(in: .whitespaces)`.
fn trim_h(s: &str) -> &str {
    s.trim_matches(is_h_space)
}

fn is_blank(s: &str) -> bool {
    trim_h(s).is_empty()
}

fn starts_indented(line: &str) -> bool {
    line.starts_with(' ') || line.starts_with('\t')
}

const INVISIBLE_CLASSIFIER_SCALARS: &str = "\u{200B}\u{200C}\u{200D}\u{FEFF}\u{2060}\u{FE0E}\u{FE0F}";
const LEADING_UI_GLYPHS: &str =
    "∴✢✳✶✻✽◐◓◑◒⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏·•●⏺▸▾▶▼▷▽►◄✦✧❖◇◆▪▫◦○◎◉✓✔✗✘⚙🔧⟳↻⏳⌛⚡💭💡🧠⏱❯›→";
const TREE_GLYPHS: &str = "└├⎿─";
const ACTION_TOOL_GLYPHS: &str = "✢✳✶✻✽◐◓◑◒⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏▸▾▶▼▷▽►◄✦✧❖◇◆▪▫◦○◎◉✓✔✗✘⚙🔧⟳↻⏳⌛⚡→";
const SPINNER_CHARS: &str = "✢✳✶✻✽◐◓◑◒⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";

fn strip_invisible_scalars(raw: &str) -> String {
    if !raw.chars().any(|c| INVISIBLE_CLASSIFIER_SCALARS.contains(c)) {
        return raw.to_string();
    }
    raw.chars().filter(|c| !INVISIBLE_CLASSIFIER_SCALARS.contains(*c)).collect()
}

/// Drops leading glyphs of `charset` (and the spaces after them) from `raw` without invisible
/// scalars: whether any glyph was dropped, and the trimmed rest.
fn strip_leading_scalar_prefixes(raw: &str, charset: &dyn Fn(char) -> bool) -> (bool, String) {
    let cleaned = strip_invisible_scalars(raw);
    let cleaned = trim_h(&cleaned);
    let mut stripped_any = false;
    let mut rest = cleaned;
    while let Some(first) = rest.chars().next() {
        if charset(first) {
            stripped_any = true;
        } else if !(stripped_any && is_h_space(first)) {
            break;
        }
        rest = &rest[first.len_utf8()..];
    }
    (stripped_any, trim_h(rest).to_string())
}

fn leading_ui_glyph(c: char) -> bool {
    LEADING_UI_GLYPHS.contains(c)
}

fn leading_tree_or_ui_glyph(c: char) -> bool {
    LEADING_UI_GLYPHS.contains(c) || TREE_GLYPHS.contains(c)
}

fn action_tool_glyph(c: char) -> bool {
    ACTION_TOOL_GLYPHS.contains(c)
}

fn spinner_char(c: char) -> bool {
    SPINNER_CHARS.contains(c)
}

fn unwrap_emphasis_and_brackets(raw: &str) -> String {
    const PAIRS: [(&str, &str); 6] = [("**", "**"), ("__", "__"), ("*", "*"), ("_", "_"), ("[", "]"), ("(", ")")];
    let mut current = trim_h(raw).to_string();
    let mut changed = true;
    while changed {
        changed = false;
        for (open, close) in PAIRS {
            if current.chars().count() > open.len() + close.len()
                && current.starts_with(open)
                && current.ends_with(close)
            {
                current = trim_h(&current[open.len()..current.len() - close.len()]).to_string();
                changed = true;
            }
        }
    }
    current
}

macro_rules! static_regex {
    ($name:ident, $pattern:expr) => {
        fn $name() -> &'static regex::Regex {
            static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
            RE.get_or_init(|| regex::Regex::new($pattern).expect("static regex"))
        }
    };
}

static_regex!(
    thinking_line_regex,
    r"(?i)^(?:thought\s+(?:for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h|hr|hrs|min|mins|sec|secs)\s*)+|\(\s*(?:<\s*)?\d+(?:\.\d+)?\s*(?:ms|s|m|h)[^)]*\))|reasoned\s+for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h)\s*)+|(?:thinking(?:\s+process)?|reasoning|compacting)(?:\.{3}|…|:|\s*\(|\s|$)|working(?:\.{3}|…|\s+on\b|\s+for\b))"
);
static_regex!(
    timing_meta_regex,
    r"(?i)^(?:worked|cooked|baked|churned|brewed|crunched|sautéed)\s+for\s+(?:<\s*)?\d+|^(?:\(?\s*ctrl\+[a-z]\s+to\s+(?:expand|collapse|review|send|stop|cancel|interrupt)[^)]*\)?)$"
);
static_regex!(
    agy_strict_past_tool_regex,
    r"^(?:Ran|Explored|Applying\s+patch|Edited|Wrote|Listed|Searched|Called|Deleted|Browsed|Spawned|Executed)\b"
);
static_regex!(
    agy_past_or_present_tool_regex,
    r"^(?:Ran|Running|Read|Reading|View|Viewed|Viewing|List|Listed|Listing|Edit|Edited|Editing|Write|Wrote|Writing|Update|Updated|Updating|Create|Created|Creating|Delete|Deleted|Deleting|Search|Searched|Searching|Explore|Explored|Exploring|Execute|Executed|Executing|Call|Called|Calling|Check|Checked|Checking|Browse|Browsed|Browsing|Message|Messaged|Messaging|Spawn|Spawned|Spawning|Applying\s+patch|Explored\s+\d+)\b"
);
static_regex!(
    icon_bare_tool_verb_regex,
    r"(?i)^(?:read(?:ing)?|view(?:ed|ing)?|edit(?:ed|ing)?|writ(?:e|ing)|wrote|search(?:ed|ing)?|grep(?:ping)?|glob(?:bing)?|find(?:ing)?|list(?:ed|ing)?|ls|applying\s+patch)(?:\.{3}|…|:|\s|\(|$)"
);
static_regex!(
    transient_status_chrome_regex,
    r"(?i)^(?:running\s+(?:shell\s+)?commands?|sending\s+message)(?:\s*\([^)]*\)|\s*\d+(?:\.\d+)?\s*(?:ms|s|m))?(?:\.{2,3}|…|:|\s)*$"
);
static_regex!(transient_tree_tip_regex, r"(?i)^(?:⎿|└─*|├─*)\s*tip:\s+");
static_regex!(
    transient_known_tip_regex,
    r"(?i)^(?:tip:\s+)?start\s+your\s+message\s+with\s+!\s+to\s+run\s+a\s+shell\s+command\.?$"
);
static_regex!(
    bare_tool_artifact_hint_regex,
    r#"`[^`]+`|"[^"]+"|'[^']+'|[A-Za-z0-9_.\-]+/[A-Za-z0-9_.\-/]+|\b[A-Za-z0-9_\-]+\.[A-Za-z0-9]{1,8}\b|\b\d+\s+(?:file|files|line|lines|match|matches|search|searches|test|tests|command|commands)\b"#
);
static_regex!(menu_choice_line_regex, r"^\s*(?:[❯>▶*\-]\s*)?[1-9][0-9]*[\.\)]\s+.+$");
static_regex!(slash_command_prompt_regex, r"^[>❯›]\s+/[A-Za-z][\w:.-]*(?:\s.*)?$");
static_regex!(exited_slash_command_regex, r"^⎿\s+Exited /[\w:.-]+ command$");
static_regex!(
    thinking_duration_header_regex,
    r"(?i)^(?:thought\s+(?:for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h|hr|hrs|min|mins|sec|secs)\s*)+|\(\s*(?:<\s*)?\d+(?:\.\d+)?\s*(?:ms|s|m|h)[^)]*\))|reasoned\s+for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h)\s*)+)"
);
static_regex!(inline_thinking_label_prefix_regex, r"(?i)^(?:thinking(?:\s+process)?|reasoning)\s*:\s*");

// MARK: - Classification

/// Classifies a raw terminal capture (ANSI, private-use glyphs and mascots removed first).
pub fn classify_terminal_output(
    raw_capture: &str,
    viewport_snapshot: Option<&TerminalViewportCursorSnapshot>,
) -> ClassificationResult {
    let (cleaned, _) = segmenter::preprocess_normalized_lines(raw_capture);
    classify_normalized_lines(&cleaned, viewport_snapshot)
}

/// Classifies already normalized lines. Chrome rows stay in the result as `ChromeNoise` blocks.
pub fn classify_normalized_lines(
    normalized_lines: &[String],
    viewport_snapshot: Option<&TerminalViewportCursorSnapshot>,
) -> ClassificationResult {
    use OutputCategory as C;
    if normalized_lines.is_empty() {
        return ClassificationResult::default();
    }
    let lines = normalized_lines;
    let line_count = lines.len();
    let mut categories = vec![C::Narrative; line_count];
    let mut tools: Vec<Option<ClassifiedToolSummary>> = vec![None; line_count];

    let chrome = detect_chrome_line_indices(lines, viewport_snapshot);
    for (idx, is_chrome) in chrome.iter().enumerate() {
        if *is_chrome {
            categories[idx] = C::ChromeNoise;
        }
    }

    // Leading startup banner rows (headline + up to 3 metadata rows).
    let mut first_content = 0;
    while first_content < line_count && (chrome[first_content] || is_blank(&lines[first_content])) {
        if is_blank(&lines[first_content]) {
            categories[first_content] = C::ChromeNoise;
        }
        first_content += 1;
    }
    if first_content < line_count && is_startup_banner_start(&lines[first_content]) {
        categories[first_content] = C::StartupBanner;
        let mut cursor = first_content + 1;
        let mut meta_rows = 0;
        while cursor < line_count && meta_rows < 3 {
            let raw = &lines[cursor];
            let trimmed = trim_h(raw);
            if chrome[cursor]
                || trimmed.is_empty()
                || segmenter::is_horizontal_border_line(trimmed)
                || trimmed.starts_with("```")
                || trimmed.starts_with("~~~")
                || is_top_level_prompt_line(lines, cursor)
                || trimmed.starts_with('⏺')
                || trimmed.starts_with('●')
                || trimmed.starts_with("• ")
                || is_tool_call_line(raw, trimmed)
                || is_thinking_line(trimmed)
            {
                break;
            }
            categories[cursor] = C::StartupBanner;
            cursor += 1;
            meta_rows += 1;
        }
    }

    // Main semantic pass over the remaining lines.
    let mut in_code_fence = false;
    let mut active: Option<OutputCategory> = None;
    for idx in 0..line_count {
        if chrome[idx] || categories[idx] == C::StartupBanner {
            active = None;
            continue;
        }
        let line = lines[idx].as_str();
        let trimmed = trim_h(line);

        if trimmed.is_empty() {
            if in_code_fence {
                categories[idx] = if active == Some(C::ToolCall) { C::ToolCall } else { C::Narrative };
            } else {
                categories[idx] = C::ChromeNoise;
                active = None;
            }
            continue;
        }
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_code_fence = !in_code_fence;
            let fence_category = if active == Some(C::ToolCall) { C::ToolCall } else { C::Narrative };
            categories[idx] = fence_category;
            active = Some(fence_category);
            continue;
        }
        if in_code_fence {
            categories[idx] = if active == Some(C::ToolCall) { C::ToolCall } else { C::Narrative };
            continue;
        }
        if segmenter::is_horizontal_border_line(trimmed) {
            categories[idx] = C::ChromeNoise;
            active = None;
            continue;
        }
        // Live spinner status row (`⣟  Running command...`): repainted every frame, never on a card.
        if is_braille_spinner_status_line(trimmed) {
            categories[idx] = C::ChromeNoise;
            active = None;
            continue;
        }
        let is_prompt_continuation = active == Some(C::UserPrompt) && starts_indented(line);
        if !is_prompt_continuation
            && (segmenter::is_interactive_prompt_line_at(lines, idx)
                || (active == Some(C::InteractivePrompt) && menu_choice_line_regex().is_match(trimmed)))
        {
            categories[idx] = C::InteractivePrompt;
            active = Some(C::InteractivePrompt);
            continue;
        }
        if is_top_level_prompt_line(lines, idx) {
            categories[idx] = C::UserPrompt;
            active = Some(C::UserPrompt);
            continue;
        }
        if is_indented_thinking_summary_line(line, trimmed) {
            categories[idx] = C::Thinking;
            active = Some(C::Thinking);
            continue;
        }
        if is_timing_meta_line(trimmed) {
            categories[idx] = C::TimingMeta;
            active = Some(C::TimingMeta);
            continue;
        }
        if is_transient_status_chrome_line(trimmed) || is_transient_tip_chrome_line(trimmed) {
            categories[idx] = C::ChromeNoise;
            active = None;
            continue;
        }
        if is_explicit_thinking_header(trimmed) {
            categories[idx] = C::Thinking;
            active = Some(C::Thinking);
            continue;
        }
        if let Some(summary) = extract_tool_summary(line, trimmed) {
            categories[idx] = C::ToolCall;
            tools[idx] = Some(summary);
            active = Some(C::ToolCall);
            continue;
        }
        if is_spinner_thinking_line(trimmed) {
            categories[idx] = C::Thinking;
            active = Some(C::Thinking);
            continue;
        }
        if is_tree_subline(trimmed) {
            categories[idx] = C::ToolCall;
            active = Some(C::ToolCall);
            continue;
        }
        // Box-framed content (`│ ... │`, `┃ ...`) not already dismissed as a promo toast.
        if let Some(boxed) = segmenter::extract_boxed_callout_inner(trimmed) {
            let boxed = boxed.as_str();
            if boxed.is_empty() || is_transient_status_chrome_line(boxed) || is_transient_tip_chrome_line(boxed) {
                categories[idx] = C::ChromeNoise;
                active = None;
            } else if is_timing_meta_line(boxed) {
                categories[idx] = C::TimingMeta;
                active = Some(C::TimingMeta);
            } else if is_thinking_line(boxed) {
                categories[idx] = C::Thinking;
                active = Some(C::Thinking);
            } else if let Some(boxed_tool) = extract_tool_summary(boxed, boxed) {
                categories[idx] = C::ToolCall;
                tools[idx] = Some(boxed_tool);
                active = Some(C::ToolCall);
            } else if is_interactive_prompt_line(boxed) {
                categories[idx] = C::InteractivePrompt;
                active = Some(C::InteractivePrompt);
            } else if active == Some(C::ToolCall) {
                categories[idx] = C::ToolCall;
            } else {
                categories[idx] = C::Narrative;
                active = Some(C::Narrative);
            }
            continue;
        }
        // Bullet narrative (`⏺ Answer`, `● Answer`, `• Answer`) that wasn't thinking or a tool.
        if is_record_bullet_narrative(line) {
            categories[idx] = C::Narrative;
            active = Some(C::Narrative);
            continue;
        }
        // Indented lines continue the active block.
        if starts_indented(line) {
            match active {
                Some(C::Thinking) => categories[idx] = C::Thinking,
                Some(C::ToolCall) => categories[idx] = C::ToolCall,
                Some(C::InteractivePrompt) => categories[idx] = C::InteractivePrompt,
                Some(C::UserPrompt) => categories[idx] = C::UserPrompt,
                _ => {
                    categories[idx] = C::Narrative;
                    active = Some(C::Narrative);
                }
            }
        } else {
            categories[idx] = C::Narrative;
            active = Some(C::Narrative);
        }
    }

    hide_local_slash_commands(lines, &mut categories, &mut tools);
    blocks_from_categories(lines, &categories, &tools)
}

/// `classify_normalized_lines` for lines written from the agent's own record
/// (`track_a::render_virtual_screen`): `> ` starts a prompt (indented lines continue it),
/// `  💭 ` is a thinking summary, `● Name(detail)` a tool call, and everything else is the
/// reply. The screen's rules would take a reply that begins "Reasoning…", "Thinking…" or
/// "Working on…" for the agent's spinner and hide it (user report 2026-12-17, a reply
/// "Reasoning effort for this session: 80" missing from its card).
pub fn classify_transcript_lines(lines: &[String]) -> ClassificationResult {
    use OutputCategory as C;
    let mut categories = vec![C::Narrative; lines.len()];
    let mut tools: Vec<Option<ClassifiedToolSummary>> = vec![None; lines.len()];
    let mut active: Option<C> = None;
    let mut in_code_fence = false;
    for (idx, line) in lines.iter().enumerate() {
        let trimmed = trim_h(line);
        if trimmed.is_empty() {
            if in_code_fence {
                categories[idx] = C::Narrative;
            } else {
                categories[idx] = C::ChromeNoise;
                active = None;
            }
            continue;
        }
        if !in_code_fence {
            if line.starts_with("> ") || line == ">" {
                categories[idx] = C::UserPrompt;
                active = Some(C::UserPrompt);
                continue;
            }
            if active == Some(C::UserPrompt) && starts_indented(line) {
                categories[idx] = C::UserPrompt;
                continue;
            }
            if line.starts_with("  💭 ") {
                categories[idx] = C::Thinking;
                active = Some(C::Thinking);
                continue;
            }
            if line.starts_with("● ") {
                categories[idx] = C::ToolCall;
                tools[idx] = extract_tool_summary(line, trimmed);
                active = Some(C::ToolCall);
                continue;
            }
        }
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_code_fence = !in_code_fence;
        }
        categories[idx] = C::Narrative;
        active = Some(C::Narrative);
    }
    blocks_from_categories(lines, &categories, &tools)
}

/// Runs of lines of one category as blocks; a tool call keeps the lines under it.
fn blocks_from_categories(lines: &[String], categories: &[OutputCategory], tools: &[Option<ClassifiedToolSummary>]) -> ClassificationResult {
    use OutputCategory as C;
    let line_count = lines.len();
    let mut blocks: Vec<ClassifiedBlock> = Vec::new();
    let mut cursor = 0;
    while cursor < line_count {
        let category = categories[cursor];
        let mut end = cursor + 1;
        if category == C::ToolCall {
            while end < line_count && categories[end] == C::ToolCall && tools[end].is_none() {
                end += 1;
            }
            let tool = tools[cursor].clone().unwrap_or_else(|| ClassifiedToolSummary {
                name: "tool".into(),
                detail: truncate_inline(trim_h(&lines[cursor]), 60),
                source_line: lines[cursor].clone(),
            });
            blocks.push(ClassifiedBlock {
                category,
                lines: lines[cursor..end].to_vec(),
                line_range: cursor..end,
                tool_summary: Some(tool),
            });
        } else {
            while end < line_count && categories[end] == category {
                end += 1;
            }
            blocks.push(ClassifiedBlock::new(category, lines[cursor..end].to_vec(), cursor..end));
        }
        cursor = end;
    }
    ClassificationResult { blocks }
}

/// The first line of a user prompt with its `>`, `❯` or `›` marker shown as `›`.
pub fn normalize_prompt_first_line(raw_first_line: &str) -> String {
    let trimmed = trim_h(raw_first_line);
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.starts_with("> ") || trimmed.starts_with("❯ ") || trimmed.starts_with("› ") {
        let first_len = trimmed.chars().next().map_or(0, char::len_utf8);
        let rest = trim_h(&trimmed[first_len..]);
        return if rest.is_empty() { "›".into() } else { format!("› {rest}") };
    }
    if trimmed == ">" || trimmed == "❯" || trimmed == "›" {
        return "›".into();
    }
    if let Some(rest) = trimmed.strip_prefix('>') {
        return format!("›{rest}");
    }
    trimmed.to_string()
}

/// The reasoning lines of a thinking block as `  💭 <text>`, without duration headers and
/// spinner rows, so showing thinking stays clean and re-classifies the same. Empty for other
/// categories.
pub fn substantive_thinking_lines(block: &ClassifiedBlock) -> Vec<String> {
    if block.category != OutputCategory::Thinking {
        return Vec::new();
    }
    block.lines.iter().filter_map(|l| extract_substantive_thinking_line(l)).collect()
}

fn extract_substantive_thinking_line(line: &str) -> Option<String> {
    let trimmed = trim_h(line);
    if trimmed.is_empty() {
        return None;
    }
    if is_indented_thinking_summary_line(line, trimmed) {
        let summary = trim_h(trimmed.strip_prefix("💭").unwrap_or(trimmed).strip_prefix(' ').unwrap_or(""));
        return (!summary.is_empty()).then(|| format!("  💭 {summary}"));
    }
    let unboxed = segmenter::extract_boxed_callout_inner(trimmed).unwrap_or_else(|| trimmed.to_string());
    let cleaned_owned = strip_invisible_scalars(&unboxed);
    let cleaned = trim_h(&cleaned_owned);
    if cleaned.is_empty()
        || segmenter::is_horizontal_border_line(cleaned)
        || is_braille_spinner_status_line(cleaned)
        || is_spinner_thinking_line(cleaned)
        || is_timing_meta_line(cleaned)
        || is_transient_status_chrome_line(cleaned)
        || is_transient_tip_chrome_line(cleaned)
    {
        return None;
    }
    if is_explicit_thinking_header(cleaned) {
        let (_, without_glyphs) = strip_leading_scalar_prefixes(cleaned, &leading_ui_glyph);
        let unwrapped = unwrap_emphasis_and_brackets(&without_glyphs);
        if thinking_duration_header_regex().is_match(&unwrapped) {
            return None;
        }
        if let Some(m) = inline_thinking_label_prefix_regex().find(&unwrapped) {
            let rest = trim_h(&unwrapped[m.end()..]);
            if rest.is_empty() || rest == "..." || rest == "…" {
                return None;
            }
            return Some(format!("  💭 {rest}"));
        }
        if cleaned.starts_with("∴ ") || cleaned.starts_with("∴\t") {
            let after_symbol = trim_h(&cleaned['∴'.len_utf8()..]);
            let unwrapped_after = unwrap_emphasis_and_brackets(after_symbol);
            if !unwrapped_after.is_empty()
                && !thinking_line_regex().is_match(&unwrapped_after)
                && unwrapped_after != "..."
                && unwrapped_after != "…"
            {
                return Some(format!("  💭 {unwrapped_after}"));
            }
        }
        return None;
    }
    Some(format!("  💭 {cleaned}"))
}

/// Track A's indented `  💭 <summary>` lines; collapsed duration headers (`💭 Thought (6s)`) are not.
fn is_indented_thinking_summary_line(line: &str, trimmed: &str) -> bool {
    if !(line.starts_with("  ") || line.starts_with('\t')) || !trimmed.starts_with("💭 ") {
        return false;
    }
    let body = trim_h(&trimmed["💭 ".len()..]);
    !body.is_empty() && !thinking_duration_header_regex().is_match(&unwrap_emphasis_and_brackets(body))
}

fn is_explicit_thinking_header(trimmed: &str) -> bool {
    let cleaned_owned = strip_invisible_scalars(trimmed);
    let cleaned = trim_h(&cleaned_owned);
    if cleaned.is_empty() {
        return false;
    }
    if cleaned.starts_with("∴ ") || cleaned.starts_with("∴\t") || cleaned == "∴" {
        return true;
    }
    let (_, without_glyphs) = strip_leading_scalar_prefixes(cleaned, &leading_ui_glyph);
    thinking_line_regex().is_match(&unwrap_emphasis_and_brackets(&without_glyphs))
}

fn is_spinner_thinking_line(trimmed: &str) -> bool {
    let cleaned_owned = strip_invisible_scalars(trimmed);
    let cleaned = trim_h(&cleaned_owned);
    match cleaned.chars().next() {
        Some(first) if spinner_char(first) => {}
        _ => return false,
    }
    let (_, rest) = strip_leading_scalar_prefixes(cleaned, &spinner_char);
    if rest.is_empty() || rest.ends_with('…') || rest.ends_with("...") {
        return true;
    }
    thinking_line_regex().is_match(&unwrap_emphasis_and_brackets(&rest))
}

fn is_thinking_line(trimmed: &str) -> bool {
    is_explicit_thinking_header(trimmed) || is_spinner_thinking_line(trimmed)
}

fn is_timing_meta_line(trimmed: &str) -> bool {
    let (_, without_glyphs) = strip_leading_scalar_prefixes(trimmed, &leading_ui_glyph);
    timing_meta_regex().is_match(&unwrap_emphasis_and_brackets(&without_glyphs))
}

fn is_tree_subline(trimmed: &str) -> bool {
    segmenter::tree_subline_regex().is_match(trimmed)
}

/// A row that starts with a Braille pattern (U+2800–U+28FF) followed by whitespace, or the bare
/// spinner glyph alone.
pub fn is_braille_spinner_status_line(trimmed: &str) -> bool {
    segmenter::is_braille_spinner_status_line(trimmed)
}

fn is_transient_status_chrome_line(trimmed: &str) -> bool {
    let (_, without_glyphs) = strip_leading_scalar_prefixes(trimmed, &leading_ui_glyph);
    !without_glyphs.is_empty() && transient_status_chrome_regex().is_match(&without_glyphs)
}

fn is_transient_tip_chrome_line(trimmed: &str) -> bool {
    let cleaned_owned = strip_invisible_scalars(trimmed);
    let cleaned = trim_h(&cleaned_owned);
    if cleaned.is_empty() {
        return false;
    }
    if transient_tree_tip_regex().is_match(cleaned) {
        return true;
    }
    let (_, rest) = strip_leading_scalar_prefixes(cleaned, &leading_tree_or_ui_glyph);
    transient_known_tip_regex().is_match(&rest)
}

pub fn is_interactive_prompt_line(trimmed: &str) -> bool {
    segmenter::is_interactive_prompt_line(trimmed)
}

fn is_record_bullet_narrative(line: &str) -> bool {
    !starts_indented(line) && (line.starts_with('⏺') || line.starts_with('●') || line.starts_with("• "))
}

fn is_tool_call_line(line: &str, trimmed: &str) -> bool {
    extract_tool_summary(line, trimmed).is_some()
}

fn is_startup_banner_start(raw: &str) -> bool {
    segmenter::startup_banner_headline_regex().is_some_and(|re| re.is_match(trim_h(raw)))
}

fn is_top_level_prompt_line(lines: &[String], index: usize) -> bool {
    let Some(raw) = lines.get(index) else { return false };
    if starts_indented(raw) {
        return false;
    }
    if !(raw.starts_with("> ") || raw.starts_with("❯ ") || raw.starts_with("› ")) {
        return false;
    }
    let first_len = raw.chars().next().map_or(0, char::len_utf8);
    !trim_h(&raw[first_len..]).is_empty() && !segmenter::is_numbered_menu_choice(lines, index)
}

fn matches_prose_safe_bullet_tool_body(body: &str) -> bool {
    segmenter::tool_call_parens_regex().is_match(body)
        || agy_strict_past_tool_regex().is_match(body)
        || (agy_past_or_present_tool_regex().is_match(body) && bare_tool_artifact_hint_regex().is_match(body))
}

fn matches_strict_tool_body(body: &str) -> bool {
    segmenter::is_tool_header_body(body) || matches_prose_safe_bullet_tool_body(body)
}

fn extract_tool_summary(line: &str, trimmed: &str) -> Option<ClassifiedToolSummary> {
    let cleaned_owned = strip_invisible_scalars(trimmed);
    let cleaned = trim_h(&cleaned_owned);
    if cleaned.is_empty() || is_transient_status_chrome_line(cleaned) {
        return None;
    }
    let leading_spaces = line.chars().take_while(|c| *c == ' ').count();
    if leading_spaces > 8 {
        return None;
    }

    // 1. Action / spinner / disclosure / checkmark / arrow prefixes (`⠋ Reading Foo.swift`, `▸ Read`).
    let (had_prefix, body) = strip_leading_scalar_prefixes(cleaned, &action_tool_glyph);
    if had_prefix {
        if body.is_empty() {
            return None;
        }
        if matches_prose_safe_bullet_tool_body(&body) || icon_bare_tool_verb_regex().is_match(&body) {
            return Some(parse_tool_header(&body, line));
        }
        return None;
    }

    // 2. Bullet-prefixed tool headers (`⏺ Read(...)`, `● Bash(...)`, `• Ran ...`); `• ` stays strict so
    // bullet prose (`• Read the docs`) never folds.
    for prefix in ["⏺", "●", "• "] {
        if let Some(rest) = cleaned.strip_prefix(prefix) {
            let body = trim_h(rest);
            if body.is_empty() {
                return None;
            }
            let matched =
                if prefix == "• " { matches_prose_safe_bullet_tool_body(body) } else { matches_strict_tool_body(body) };
            return matched.then(|| parse_tool_header(body, line));
        }
    }

    // 3. An arrow tool row (`→ Read ...`).
    if segmenter::arrow_tool_regex().is_match(cleaned) {
        let first_len = cleaned.chars().next().map_or(0, char::len_utf8);
        return Some(parse_tool_header(trim_h(&cleaned[first_len..]), line));
    }

    // 4. Bare top-level or slightly indented tool status lines (`read_file ...`, `Ran git status`).
    if leading_spaces <= 4 && matches_strict_tool_body(cleaned) {
        return Some(parse_tool_header(cleaned, line));
    }
    None
}

fn parse_tool_header(body: &str, source_line: &str) -> ClassifiedToolSummary {
    if let Some(open) = body.find('(') {
        if body.ends_with(')') {
            let name = trim_h(&body[..open]).to_string();
            let detail_start = open + 1;
            let detail_end = body.len() - 1;
            let detail =
                if detail_start <= detail_end { truncate_inline(&body[detail_start..detail_end], 60) } else { String::new() };
            return ClassifiedToolSummary { name, detail, source_line: source_line.to_string() };
        }
    }
    let rest = body.trim_start_matches(char::is_whitespace);
    let (name, detail) = match rest.char_indices().find(|(_, c)| c.is_whitespace()) {
        Some((i, c)) => (rest[..i].to_string(), truncate_inline(&rest[i + c.len_utf8()..], 60)),
        None if rest.is_empty() => ("tool".to_string(), String::new()),
        None => (rest.to_string(), String::new()),
    };
    ClassifiedToolSummary { name, detail, source_line: source_line.to_string() }
}

/// A slash command the agent handles itself (`> /model` answered only by `⎿ Model set to …` or
/// `⎿ Exited /model command`) starts no turn, so the command and its result are chrome. A slash
/// command followed by anything else (a skill or custom command that runs a turn) stays.
fn hide_local_slash_commands(
    lines: &[String],
    categories: &mut [OutputCategory],
    tools: &mut [Option<ClassifiedToolSummary>],
) {
    use OutputCategory as C;
    let mut idx = 0;
    while idx < lines.len() {
        if categories[idx] != C::UserPrompt || !slash_command_prompt_regex().is_match(&lines[idx]) {
            idx += 1;
            continue;
        }
        let mut cursor = idx + 1;
        while cursor < lines.len() && categories[cursor] == C::UserPrompt {
            cursor += 1;
        }
        let mut last_result: Option<usize> = None;
        let mut only_exited_notes = true;
        while cursor < lines.len() {
            let trimmed = trim_h(&lines[cursor]);
            if trimmed.is_empty() || categories[cursor] == C::ChromeNoise {
                cursor += 1;
                continue;
            }
            if !(categories[cursor] == C::ToolCall
                && tools[cursor].is_none()
                && (last_result.is_some() || trimmed.starts_with('⎿')))
            {
                break;
            }
            last_result = Some(cursor);
            only_exited_notes = only_exited_notes && exited_slash_command_regex().is_match(trimmed);
            cursor += 1;
        }
        // `Exited /x command` closes a panel, which never runs a turn, whatever follows it.
        if let Some(last) = last_result {
            if only_exited_notes || cursor == lines.len() || categories[cursor] == C::UserPrompt {
                for k in idx..=last {
                    categories[k] = C::ChromeNoise;
                    tools[k] = None;
                }
            }
        }
        idx = cursor.max(idx + 1);
    }
    for idx in 0..lines.len() {
        if categories[idx] == C::ToolCall && exited_slash_command_regex().is_match(trim_h(&lines[idx])) {
            categories[idx] = C::ChromeNoise;
            tools[idx] = None;
        }
    }
}

fn mark(chrome: &mut [bool], start: usize, end: usize) {
    let end = end.min(chrome.len());
    for c in chrome.iter_mut().take(end).skip(start) {
        *c = true;
    }
}

/// Which lines are terminal chrome: pre-agent shell history, Cursor's welcome, dismissable promo
/// boxes, panels under the composer, the bottom composer and its footer rows, live spinner rows.
fn detect_chrome_line_indices(lines: &[String], viewport: Option<&TerminalViewportCursorSnapshot>) -> Vec<bool> {
    let count = lines.len();
    let mut chrome = vec![false; count];
    let blank = |i: usize| is_blank(&lines[i]);

    // 1. Leading pre-agent shell history, launch echoes and Cursor's startup welcome header.
    let pre_agent_cut = segmenter::pre_agent_shell_prefix_count(lines).min(count);
    mark(&mut chrome, 0, pre_agent_cut);
    let welcome = segmenter::cursor_startup_welcome_prefix_count(lines, pre_agent_cut);
    mark(&mut chrome, pre_agent_cut, pre_agent_cut + welcome);
    let mut scan = pre_agent_cut + welcome;
    let mut in_welcome_fence = false;
    while scan < count {
        let trimmed = trim_h(&lines[scan]);
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_welcome_fence = !in_welcome_fence;
            scan += 1;
            continue;
        }
        if !in_welcome_fence && !trimmed.is_empty() {
            if let Some(end) = segmenter::cursor_startup_welcome_block_end(lines, scan, true) {
                mark(&mut chrome, scan, end);
                scan = end.max(scan + 1);
                continue;
            }
        }
        scan += 1;
    }

    // 2. Dismissable callout blocks (`esc to dismiss` promo boxes) and Cursor's follow-up boxes.
    let mut i = 0;
    while i < count {
        if let Some(end) = segmenter::cursor_follow_up_box_end(lines, i) {
            mark(&mut chrome, i, end);
            i = end.max(i + 1);
            continue;
        }
        let Some(first_inner) = segmenter::extract_boxed_callout_inner(&lines[i]) else {
            i += 1;
            continue;
        };
        let mut end = i + 1;
        let mut inners = vec![first_inner];
        while end < count && end - i < 8 {
            let Some(next) = segmenter::extract_boxed_callout_inner(&lines[end]) else { break };
            inners.push(next);
            end += 1;
        }
        if inners.iter().any(|inner| segmenter::dismissable_callout_regex().is_match(inner)) {
            let mut remove_start = i;
            let mut remove_end = end;
            if remove_start > 0 && segmenter::is_horizontal_border_line(&lines[remove_start - 1]) {
                remove_start -= 1;
            }
            if remove_end < count && segmenter::is_horizontal_border_line(&lines[remove_end]) {
                remove_end += 1;
            }
            mark(&mut chrome, remove_start, remove_end);
            i = remove_end;
        } else {
            i = end;
        }
    }

    // 3. Panels open under the composer, also ones a full-screen redraw left mid-capture, with
    //    the footer rows under them.
    for hint_index in 0..count {
        if !screen_chrome::shared().is_composer_picker_hint(trim_h(&lines[hint_index])) {
            continue;
        }
        let Some(cut_start) = segmenter::composer_picker_cut_start(lines, hint_index) else { continue };
        let mut end = hint_index + 1;
        while end < count && (blank(end) || segmenter::is_bottom_footer_hint_line(&lines[end])) {
            end += 1;
        }
        mark(&mut chrome, cut_start, end);
    }

    // 4. The bottom composer (idle placeholder or a draft being typed) and its footer hints.
    if let Some(cut_start) = segmenter::bottom_composer_cursor_cut_start(lines, viewport) {
        mark(&mut chrome, cut_start, count);
    }

    let mut tail: isize = count as isize - 1;
    let at = |t: isize| t as usize;
    while tail >= 0 && (chrome[at(tail)] || blank(at(tail))) {
        if blank(at(tail)) {
            chrome[at(tail)] = true;
        }
        tail -= 1;
    }
    let mut stripped_cursor_footer = false;
    if tail >= 0 && segmenter::is_bare_workspace_path_line(&lines[at(tail)]) {
        let mut above = tail - 1;
        while above >= 0 && (chrome[at(above)] || blank(at(above))) {
            above -= 1;
        }
        if above >= 0 {
            if segmenter::is_agent_status_line(&lines[at(above)]) {
                chrome[at(tail)] = true;
                stripped_cursor_footer = true;
                tail -= 1;
                while tail >= 0 && (chrome[at(tail)] || blank(at(tail))) {
                    if blank(at(tail)) {
                        chrome[at(tail)] = true;
                    }
                    tail -= 1;
                }
            } else if segmenter::is_cursor_allowlist_model_line(&lines[at(above)])
                && segmenter::has_cursor_composer_above(lines, at(above))
            {
                mark(&mut chrome, at(above), at(tail) + 1);
                stripped_cursor_footer = true;
                tail = above - 1;
                while tail >= 0 && (chrome[at(tail)] || blank(at(tail))) {
                    if blank(at(tail)) {
                        chrome[at(tail)] = true;
                    }
                    tail -= 1;
                }
            }
        }
    }
    let mut hints_removed = 0;
    let mut bottom_rows_removed = 0;
    while tail >= 0
        && (segmenter::is_background_task_status_row(&lines[at(tail)])
            || (hints_removed < 4 && segmenter::is_bottom_footer_hint_line(&lines[at(tail)])))
    {
        let line = &lines[at(tail)];
        if segmenter::is_agent_status_line(line) || segmenter::is_cursor_task_count_row(line) {
            stripped_cursor_footer = true;
        }
        if !segmenter::is_background_task_status_row(line) {
            hints_removed += 1;
        }
        chrome[at(tail)] = true;
        bottom_rows_removed += 1;
        tail -= 1;
        while tail >= 0 && blank(at(tail)) {
            chrome[at(tail)] = true;
            tail -= 1;
        }
    }
    let mut stripped_composer = false;
    if tail >= 0 {
        let cut = segmenter::composer_picker_cut_start(lines, at(tail)).or_else(|| {
            segmenter::bottom_composer_box_cut_start(lines, at(tail), bottom_rows_removed, stripped_cursor_footer)
        });
        if let Some(cut_start) = cut {
            mark(&mut chrome, cut_start, at(tail) + 1);
            stripped_composer = true;
            tail = cut_start as isize - 1;
            while tail >= 0 && (chrome[at(tail)] || blank(at(tail))) {
                if blank(at(tail)) {
                    chrome[at(tail)] = true;
                }
                tail -= 1;
            }
        }
    }
    if (stripped_composer || stripped_cursor_footer) && tail >= 0 && segmenter::is_cursor_tip_line(&lines[at(tail)]) {
        let mut prev = tail - 1;
        while prev >= 0 && (chrome[at(prev)] || blank(at(prev))) {
            prev -= 1;
        }
        if prev >= 0 && cursor_spinner::is_spinner_status_line(trim_h(&lines[at(prev)])) {
            chrome[at(tail)] = true;
            tail = prev;
        }
    }
    while tail >= 0 && cursor_spinner::is_spinner_status_line(trim_h(&lines[at(tail)])) {
        chrome[at(tail)] = true;
        tail -= 1;
        while tail >= 0 && (chrome[at(tail)] || blank(at(tail))) {
            if blank(at(tail)) {
                chrome[at(tail)] = true;
            }
            tail -= 1;
        }
    }
    // Codex/TRAE's ticking working line ("• Working (57s • esc to interrupt)"), wherever it sits.
    for (idx, line) in lines.iter().enumerate() {
        if segmenter::is_codex_working_line(line) {
            chrome[idx] = true;
        }
    }
    chrome
}

// MARK: - Coalescing

/// Folds consecutive tool-call blocks into batches, skipping `hidden` categories. A blank chrome
/// row between two tool calls does not split their batch.
pub fn coalesce(blocks: &[ClassifiedBlock], hidden: &HashSet<OutputCategory>) -> Vec<CoalescedItem> {
    let mut coalesced: Vec<CoalescedItem> = Vec::new();
    let mut pending: Vec<ClassifiedBlock> = Vec::new();
    fn flush(pending: &mut Vec<ClassifiedBlock>, out: &mut Vec<CoalescedItem>) {
        if pending.is_empty() {
            return;
        }
        let tools: Vec<ClassifiedToolSummary> = pending.iter().filter_map(|b| b.tool_summary.clone()).collect();
        let folded_title = format_folded_tool_batch_title(&tools);
        out.push(CoalescedItem::ToolBatch { tools, blocks: std::mem::take(pending), folded_title });
    }
    for (idx, block) in blocks.iter().enumerate() {
        if hidden.contains(&block.category) {
            continue;
        }
        if block.category == OutputCategory::ToolCall {
            pending.push(block.clone());
        } else if block.category == OutputCategory::ChromeNoise
            && !pending.is_empty()
            && block.lines.iter().all(|l| is_blank(l))
            && blocks.get(idx + 1).is_some_and(|b| b.category == OutputCategory::ToolCall)
        {
            continue;
        } else {
            flush(&mut pending, &mut coalesced);
            coalesced.push(CoalescedItem::Block(block.clone()));
        }
    }
    flush(&mut pending, &mut coalesced);
    coalesced
}

pub fn compute_metrics_by_category(blocks: &[ClassifiedBlock]) -> HashMap<OutputCategory, CategoryMetrics> {
    let mut metrics: HashMap<OutputCategory, CategoryMetrics> = HashMap::new();
    for block in blocks {
        let entry = metrics.entry(block.category).or_default();
        entry.block_count += 1;
        entry.line_count += block.lines.len();
        entry.character_count += block.character_count();
    }
    metrics
}

/// `🔧 工具调用 ×N（Read ×2, Bash）` for a batch's collapsed panel (at most four names, then `, …`).
pub fn format_folded_tool_batch_title(tools: &[ClassifiedToolSummary]) -> String {
    if tools.is_empty() {
        return "🔧 工具调用".into();
    }
    let mut ordered: Vec<&str> = Vec::new();
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for tool in tools {
        let name = if tool.name.is_empty() { "tool" } else { tool.name.as_str() };
        if !counts.contains_key(name) {
            ordered.push(name);
        }
        *counts.entry(name).or_default() += 1;
    }
    let breakdown = ordered
        .iter()
        .take(4)
        .map(|name| {
            let c = counts.get(name).copied().unwrap_or(1);
            if c > 1 { format!("{name} ×{c}") } else { name.to_string() }
        })
        .collect::<Vec<_>>()
        .join(", ");
    let suffix = if ordered.len() > 4 { ", …" } else { "" };
    format!("🔧 工具调用 ×{}（{breakdown}{suffix}）", tools.len())
}

// MARK: - Segmentation into cards

/// Slices lines into Feishu card texts (`segmentForFeishuCards`).
pub fn segment_for_feishu_cards(lines: &[String], options: &SegmentOptions) -> Vec<SegmentSlice> {
    segment_classified_for_feishu_cards(lines, options).into_iter().map(|s| s.slice).collect()
}

fn count(s: &str) -> i64 {
    s.chars().count() as i64
}

fn bytes(s: &str) -> i64 {
    s.len() as i64
}

fn estimated_line_wire_bytes(line: &str, is_tool: bool) -> i64 {
    let mut total = bytes(line) + 2; // the `\n` in the JSON string
    if is_tool {
        let trimmed = trim_h(line);
        if trimmed.starts_with('⎿') || trimmed.starts_with('└') || trimmed.starts_with('├') {
            total += 44; // `<font color='grey'>↳ ...</font>`
        } else {
            total += 12; // ``▸ `...` ``
        }
    } else {
        total += 4;
    }
    total
}

fn estimated_lines_wire_bytes(lines: &[String], is_tool: bool) -> i64 {
    lines.iter().map(|l| estimated_line_wire_bytes(l, is_tool)).sum()
}

#[derive(Default)]
struct CardDraft {
    chunks: Vec<(String, String)>,
    blocks: Vec<ClassifiedBlock>,
    /// Visible characters; a collapsed tool batch counts as `FOLDED_TOOL_PANEL_WEIGHT`.
    char_count: i64,
    /// UTF-8 bytes of everything on the card, folded tool text included.
    byte_count: i64,
    /// Estimated Card 2.0 JSON wire bytes (panel wrappers and tool markup included).
    wire_byte_count: i64,
    panel_count: i64,
    has_non_banner_content: bool,
    last_was_banner: bool,
    last_was_tool: bool,
    start_line: Option<usize>,
    end_line: usize,
}

impl CardDraft {
    fn is_empty(&self) -> bool {
        self.chunks.is_empty()
    }

    #[allow(clippy::too_many_arguments)]
    fn append(
        &mut self,
        text: String,
        block: ClassifiedBlock,
        separator: &str,
        is_banner: bool,
        is_tool: bool,
        visible_characters: Option<i64>,
        wire_bytes: Option<i64>,
    ) {
        let effective_sep = if self.chunks.is_empty() { "" } else { separator };
        self.char_count += visible_characters.unwrap_or(count(effective_sep) + count(&text));
        let raw_delta = bytes(effective_sep) + bytes(&text);
        self.byte_count += raw_delta;
        self.wire_byte_count += wire_bytes.unwrap_or(raw_delta + if is_tool { 16 } else { 4 });
        if !is_banner {
            self.has_non_banner_content = true;
        }
        self.last_was_banner = is_banner;
        self.last_was_tool = is_tool;
        if self.start_line.is_none() {
            self.start_line = Some(block.line_range.start);
        }
        if block.line_range.end > self.end_line {
            self.end_line = block.line_range.end;
        }
        self.chunks.push((text, effective_sep.to_string()));
        self.blocks.push(block);
    }

    fn build_segment(&self) -> Option<ClassifiedSegment> {
        let start = self.start_line?;
        if self.chunks.is_empty() {
            return None;
        }
        let mut joined = String::new();
        for (text, sep) in &self.chunks {
            joined.push_str(sep);
            joined.push_str(text);
        }
        if joined.trim().is_empty() {
            return None;
        }
        Some(ClassifiedSegment {
            slice: SegmentSlice { text: joined, start_line: start, end_line: (start + 1).max(self.end_line) },
            visible_items: coalesce(&self.blocks, &HashSet::new()),
        })
    }
}

struct CardSegmenter {
    max: i64,
    max_bytes: i64,
    max_wire_bytes: i64,
    segments: Vec<ClassifiedSegment>,
    draft: CardDraft,
}

fn fallback_tool_summary(text: &str) -> ClassifiedToolSummary {
    ClassifiedToolSummary { name: "tool".into(), detail: truncate_inline(text, 60), source_line: text.to_string() }
}

impl CardSegmenter {
    fn flush(&mut self) {
        if let Some(segment) = self.draft.build_segment() {
            self.segments.push(segment);
        }
        self.draft = CardDraft::default();
    }

    fn append_split_block_lines(
        &mut self,
        block_lines: &[String],
        base_line: usize,
        category: OutputCategory,
        tool_summary: Option<&ClassifiedToolSummary>,
        is_tool: bool,
    ) {
        let mut idx = 0;
        while idx < block_lines.len() {
            let sep = if self.draft.is_empty() {
                ""
            } else if is_tool && self.draft.last_was_tool {
                "\n"
            } else {
                "\n\n"
            };
            let remaining = self.max - self.draft.char_count - count(sep);
            let remaining_bytes = self.max_bytes - self.draft.byte_count - bytes(sep);
            let remaining_wire = self.max_wire_bytes - self.draft.wire_byte_count - bytes(sep);
            let first_line = &block_lines[idx];
            let first_line_wire = estimated_line_wire_bytes(first_line, is_tool);

            // Too little room on the active card for even the first line: start a fresh card.
            if !self.draft.is_empty()
                && (remaining < 240
                    || count(first_line) > remaining
                    || bytes(first_line) > remaining_bytes
                    || first_line_wire > remaining_wire)
            {
                self.flush();
                continue;
            }

            let budget = if self.draft.is_empty() { self.max } else { remaining };
            let byte_budget = if self.draft.is_empty() { self.max_bytes } else { remaining_bytes };
            let wire_budget = if self.draft.is_empty() { self.max_wire_bytes } else { remaining_wire };
            if (count(first_line) > budget || bytes(first_line) > byte_budget) && self.draft.is_empty() {
                // A single line longer than a card: page it by characters.
                let line_range = (base_line + idx)..(base_line + idx + 1);
                let page_size = self.max.min(200.max(self.max_bytes / 3)) as usize;
                let pages = segmenter::paginate_deterministically(first_line, page_size);
                let page_count = pages.len();
                for (page_idx, page) in pages.into_iter().enumerate() {
                    if page.is_empty() {
                        continue;
                    }
                    if !self.draft.is_empty() {
                        self.flush();
                    }
                    if is_tool && page_idx > 0 {
                        self.draft.panel_count = 1;
                    }
                    let page_block = ClassifiedBlock {
                        category,
                        lines: vec![page.clone()],
                        line_range: line_range.clone(),
                        tool_summary: is_tool
                            .then(|| tool_summary.cloned().unwrap_or_else(|| fallback_tool_summary(&page))),
                    };
                    let wire = estimated_line_wire_bytes(&page, is_tool);
                    self.draft.append(page, page_block, "", false, is_tool, None, Some(wire));
                    if page_idx + 1 < page_count {
                        self.flush();
                    }
                }
                idx += 1;
                continue;
            }

            // Pack as many whole lines as fit.
            let start_idx = idx;
            let mut accumulated = first_line.clone();
            let mut acc_count = count(first_line);
            let mut acc_bytes = bytes(first_line);
            let mut acc_wire = first_line_wire;
            idx += 1;
            while idx < block_lines.len() {
                let next = &block_lines[idx];
                let candidate_len = acc_count + 1 + count(next);
                let candidate_bytes = acc_bytes + 1 + bytes(next);
                let candidate_wire = acc_wire + estimated_line_wire_bytes(next, is_tool);
                if candidate_len > budget || candidate_bytes > byte_budget || candidate_wire > wire_budget {
                    break;
                }
                accumulated.push('\n');
                accumulated.push_str(next);
                acc_count = candidate_len;
                acc_bytes = candidate_bytes;
                acc_wire = candidate_wire;
                idx += 1;
            }
            let slice_lines = block_lines[start_idx..idx].to_vec();
            let first = slice_lines.first().cloned().unwrap_or_default();
            let slice_block = ClassifiedBlock {
                category,
                lines: slice_lines,
                line_range: (base_line + start_idx)..(base_line + idx),
                tool_summary: is_tool.then(|| tool_summary.cloned().unwrap_or_else(|| fallback_tool_summary(&first))),
            };
            self.draft.append(accumulated, slice_block, sep, false, is_tool, None, Some(acc_wire + bytes(sep)));
            if idx < block_lines.len() {
                self.flush();
            }
        }
    }

    /// A narrative, interactive prompt or (shown) thinking block: whole if it fits, else split.
    fn append_prose_block(&mut self, block: ClassifiedBlock, lines: &[String], extra_wire_per_line: i64) {
        let text = lines.join("\n");
        let sep = "\n\n";
        let sep_len = if self.draft.is_empty() { 0 } else { count(sep) };
        let wire_delta = estimated_lines_wire_bytes(lines, false) + lines.len() as i64 * extra_wire_per_line + sep_len;
        let base = block.line_range.start;
        let category = block.category;
        if self.draft.char_count + sep_len + count(&text) <= self.max
            && self.draft.byte_count + sep_len + bytes(&text) <= self.max_bytes
            && self.draft.wire_byte_count + wire_delta <= self.max_wire_bytes
        {
            self.draft.append(text, block, sep, false, false, None, Some(wire_delta));
        } else if self.draft.is_empty() {
            self.append_split_block_lines(lines, base, category, None, false);
        } else {
            let remaining = self.max - self.draft.char_count - sep_len;
            // Fill the remaining room only when there is real room and splitting keeps a streaming
            // large block prefix-stable or fits whole lines cleanly.
            if !(remaining >= 400 && (count(&text) > self.max || lines.len() > 1)) {
                self.flush();
            }
            self.append_split_block_lines(lines, base, category, None, false);
        }
    }
}

/// Slices lines into Feishu cards, each with its classified visible items, in one pass
/// (`segmentClassifiedForFeishuCards`): thinking (unless shown), timing and chrome are hidden; a
/// banner and the bold first line of each prompt stay; one turn stays on one card until it nears
/// `max_characters` of visible text, `max_bytes` of raw text or `max_panels_per_card`, then splits
/// deterministically without losing a character.
pub fn segment_classified_for_feishu_cards(lines: &[String], options: &SegmentOptions) -> Vec<ClassifiedSegment> {
    use OutputCategory as C;
    if lines.is_empty() {
        return Vec::new();
    }
    let max = 200.max(options.max_characters as i64);
    let max_bytes = 800.max(options.max_bytes as i64);
    // Card 2.0 JSON and markdown escaping overhead: a ~26 KB wire cap leaves room for the card shell
    // and mention footer under Feishu's 30 KB limit.
    let max_wire_bytes = max_bytes.max(26_000.min(max_bytes + 5_000));
    let max_panels = 2.max(options.max_panels_per_card as i64);
    let display = options.display_options;
    let visible_items = display.classify(lines).coalesced_items_hiding(&display.hidden_categories());
    if visible_items.is_empty() {
        return Vec::new();
    }

    let mut seg = CardSegmenter { max, max_bytes, max_wire_bytes, segments: Vec::new(), draft: CardDraft::default() };
    for item in visible_items {
        match item {
            CoalescedItem::Block(block) => match block.category {
                C::StartupBanner => {
                    let text = block.lines.join("\n");
                    let sep = if seg.draft.last_was_banner { "\n" } else { "\n\n" };
                    let needed = if seg.draft.is_empty() { 0 } else { count(sep) } + count(&text);
                    if !seg.draft.is_empty() && seg.draft.char_count + needed > max {
                        seg.flush();
                    }
                    seg.draft.append(text, block, sep, true, false, None, None);
                }
                C::UserPrompt => {
                    let first_line = normalize_prompt_first_line(block.lines.first().map_or("", String::as_str));
                    if first_line.is_empty() {
                        continue;
                    }
                    // A new prompt after earlier output starts a new card: one turn per card.
                    if seg.draft.has_non_banner_content {
                        seg.flush();
                    }
                    let sep = "\n\n";
                    let needed = if seg.draft.is_empty() { 0 } else { count(sep) } + count(&first_line);
                    if !seg.draft.is_empty() && seg.draft.char_count + needed > max {
                        seg.flush();
                    }
                    let base = block.line_range.start;
                    let prompt_block = ClassifiedBlock::new(C::UserPrompt, vec![first_line.clone()], block.line_range);
                    if count(&first_line) <= max {
                        seg.draft.append(first_line, prompt_block, sep, false, false, None, None);
                    } else {
                        seg.append_split_block_lines(&[first_line], base, C::UserPrompt, None, false);
                    }
                }
                C::Narrative | C::InteractivePrompt => {
                    let lines = block.lines.clone();
                    seg.append_prose_block(block, &lines, 0);
                }
                C::Thinking => {
                    if !display.show_thinking_process {
                        continue;
                    }
                    let thinking_lines = substantive_thinking_lines(&block);
                    if thinking_lines.is_empty() {
                        continue;
                    }
                    let cleaned = ClassifiedBlock::new(C::Thinking, thinking_lines.clone(), block.line_range);
                    seg.append_prose_block(cleaned, &thinking_lines, 36);
                }
                C::TimingMeta | C::ChromeNoise | C::ToolCall => {}
            },
            CoalescedItem::ToolBatch { blocks: tool_blocks, .. } => {
                if tool_blocks.is_empty() {
                    continue;
                }
                if !seg.draft.is_empty() && seg.draft.panel_count >= max_panels {
                    seg.flush();
                }
                let mut registered_panel = false;
                for tool_block in tool_blocks {
                    let tool_text = tool_block.lines.join("\n");
                    let sep = if seg.draft.last_was_tool { "\n" } else { "\n\n" };
                    let sep_len = if seg.draft.is_empty() { 0 } else { count(sep) };
                    // The batch shows as one collapsed panel: its title is what takes visible room.
                    let panel_weight = if registered_panel { 0 } else { FOLDED_TOOL_PANEL_WEIGHT as i64 };
                    let panel_overhead = if registered_panel { 0 } else { 360 };
                    let tool_wire = estimated_lines_wire_bytes(&tool_block.lines, true) + sep_len + panel_overhead;
                    if seg.draft.char_count + panel_weight <= max
                        && seg.draft.byte_count + sep_len + bytes(&tool_text) <= max_bytes
                        && seg.draft.wire_byte_count + tool_wire <= max_wire_bytes
                    {
                        if !registered_panel {
                            seg.draft.panel_count += 1;
                            registered_panel = true;
                        }
                        seg.draft.append(tool_text, tool_block, sep, false, true, Some(panel_weight), Some(tool_wire));
                    } else if seg.draft.is_empty() {
                        seg.draft.panel_count = 1;
                        seg.draft.wire_byte_count += 360;
                        let summary = tool_block.tool_summary.clone();
                        seg.append_split_block_lines(
                            &tool_block.lines,
                            tool_block.line_range.start,
                            C::ToolCall,
                            summary.as_ref(),
                            true,
                        );
                        registered_panel = true;
                    } else {
                        seg.flush();
                        seg.draft.panel_count = 1;
                        registered_panel = true;
                        let fresh_wire = estimated_lines_wire_bytes(&tool_block.lines, true) + 360;
                        if bytes(&tool_text) <= max_bytes && fresh_wire <= max_wire_bytes {
                            seg.draft.append(
                                tool_text,
                                tool_block,
                                "",
                                false,
                                true,
                                Some(FOLDED_TOOL_PANEL_WEIGHT as i64),
                                Some(fresh_wire),
                            );
                        } else {
                            seg.draft.wire_byte_count += 360;
                            let summary = tool_block.tool_summary.clone();
                            seg.append_split_block_lines(
                                &tool_block.lines,
                                tool_block.line_range.start,
                                C::ToolCall,
                                summary.as_ref(),
                                true,
                            );
                        }
                    }
                }
            }
        }
    }
    seg.flush();
    seg.segments
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::segmenter::clean_terminal_lines;

    fn v(lines: &[&str]) -> Vec<String> {
        lines.iter().map(|s| s.to_string()).collect()
    }

    fn block_count(result: &ClassificationResult, category: OutputCategory) -> usize {
        result.metrics_by_category().get(&category).map_or(0, |m| m.block_count)
    }

    fn kind(item: &CoalescedItem) -> String {
        match item {
            CoalescedItem::Block(b) => b.category.raw().to_string(),
            CoalescedItem::ToolBatch { .. } => "tools".into(),
        }
    }

    /// The test-side `AgentVirtualScreenBuilder` (AgentTranscriptTrackA.swift): `> prompt`,
    /// two-space-indented reply lines, `● Tool(detail)` rows, a blank line between blocks except
    /// between consecutive tools.
    #[derive(Default)]
    struct VirtualScreen {
        lines: Vec<String>,
        last_was_tool: bool,
    }

    impl VirtualScreen {
        fn append(&mut self, block: Vec<String>, is_tool: bool) {
            if !self.lines.is_empty() && !(is_tool && self.last_was_tool) {
                self.lines.push(String::new());
            }
            self.lines.extend(block);
            self.last_was_tool = is_tool;
        }

        fn prompt(&mut self, text: &str) -> &mut Self {
            let mut parts = text.trim().split('\n');
            let mut block = vec![format!("> {}", parts.next().unwrap_or(""))];
            block.extend(parts.map(|l| if l.is_empty() { String::new() } else { format!("  {l}") }));
            self.append(block, false);
            self
        }

        fn reply(&mut self, text: &str) -> &mut Self {
            let block = text.trim().split('\n').map(|l| if l.is_empty() { String::new() } else { format!("  {l}") }).collect();
            self.append(block, false);
            self
        }

        fn tool(&mut self, name: &str, detail: &str) -> &mut Self {
            let detail = truncate_inline(detail, 60).replace('(', "（").replace(')', "）");
            self.append(vec![format!("● {name}({detail})")], true);
            self
        }

        fn thinking_summary(&mut self, text: &str) -> &mut Self {
            self.append(vec![format!("  💭 {}", truncate_inline(text, 280))], false);
            self
        }
    }

    fn feishu_card_text(screen: &[String]) -> String {
        let clean = clean_terminal_lines(&screen.join("\n"), None);
        segment_for_feishu_cards(&clean, &SegmentOptions::default())
            .into_iter()
            .map(|s| s.text)
            .collect::<Vec<_>>()
            .join("\n")
    }

    fn agy_banner() -> Vec<String> {
        v(&["  Antigravity CLI 1.5.10", "  user@example.com (Google AI Ultra)", "  Orchestrator (Carbon)", "  ~/work/demo", ""])
    }

    fn agy_rule() -> String {
        "─".repeat(100)
    }

    fn agy_status() -> String {
        format!("{}auto · Orchestrator (Carbon)", " ".repeat(80))
    }

    #[test]
    fn an_antigravity_turn_separates_thinking_timing_tool_batches_prompts_and_noise() {
        let capture = [
            "~ ✔ agy --dangerously-skip-permissions",
            "",
            "      ▄▀▀▄        Antigravity CLI 1.5.6",
            "     ▀▀▀▀▀▀       user@example.com (Google AI Ultra)",
            "    ▀▀▀▀▀▀▀▀      Gemini 4 Carbon (High)",
            "",
            "› 查一下 Feishu 卡片为啥发这么多通知",
            "",
            "∴ Thought for 6s  (Gemini 4 Carbon, 1,240 tokens)",
            "  Analyzing FeishuDualTrackExtractor and terminal segmentation rules.",
            "(ctrl+o to expand)",
            "",
            "● Read(Sources/Fugue/FeishuDualTrackExtractor.swift)",
            "  ⎿  Read 120 lines",
            "● Search(Sources/Fugue)",
            "  ⎿  Found 12 matches",
            "● Ran swift test --filter FeishuBridgeTests",
            "  ⎿  Passed 34 tests",
            "",
            "● 问题已经定位到了：",
            "  - 工具调用和正文交替时会拆成多张卡；",
            "  - `Thought for 6s` 目前没有过滤，也会一起发出去。",
            "",
            "  ```swift",
            "  // Thought for 99s and ● Read(inside_fence) must stay narrative",
            "  let keepCodeFence = true",
            "  ```",
            "",
            "Worked for 14s • 7:52 PM",
            "",
            "────────────────────────────────────────",
            "> Ask Antigravity CLI to do anything",
            "────────────────────────────────────────",
            "? for shortcuts                     Gemini 4 Carbon · high",
        ]
        .join("\n");
        let result = classify_terminal_output(&capture, None);

        assert_eq!(block_count(&result, OutputCategory::StartupBanner), 1);
        assert_eq!(block_count(&result, OutputCategory::UserPrompt), 1);
        assert_eq!(block_count(&result, OutputCategory::Thinking), 1);
        assert_eq!(block_count(&result, OutputCategory::TimingMeta), 2);
        assert_eq!(block_count(&result, OutputCategory::ToolCall), 3);
        assert_eq!(result.tool_batch_count(), 1, "all 3 consecutive tool calls coalesce into one batch");

        let narrative = result
            .blocks
            .iter()
            .filter(|b| b.category == OutputCategory::Narrative)
            .map(ClassifiedBlock::text)
            .collect::<Vec<_>>()
            .join("\n");
        assert!(narrative.contains("问题已经定位到了"));
        assert!(narrative.contains("Thought for 99s"));
        assert!(!narrative.contains("∴ Thought for 6s"));
        assert!(!narrative.contains("Analyzing FeishuDualTrackExtractor"));
        assert!(!narrative.contains("ctrl+o to expand"));
        assert!(!narrative.contains("Worked for 14s"));

        let batch = result.coalesced_items().into_iter().find(|i| matches!(i, CoalescedItem::ToolBatch { .. }));
        let Some(CoalescedItem::ToolBatch { tools, folded_title, .. }) = batch else { panic!("expected a tool batch") };
        assert_eq!(tools.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(), ["Read", "Search", "Ran"]);
        assert_eq!(folded_title, "🔧 工具调用 ×3（Read, Search, Ran）");

        let chrome = result
            .blocks
            .iter()
            .filter(|b| b.category == OutputCategory::ChromeNoise)
            .map(ClassifiedBlock::text)
            .collect::<Vec<_>>()
            .join("\n");
        assert!(chrome.contains("? for shortcuts"));
        assert!(chrome.contains("Ask Antigravity CLI to do anything"));
    }

    #[test]
    fn an_approval_prompt_is_neither_hidden_nor_folded_into_tools() {
        let capture = [
            "● Edit(Sources/Fugue/FeishuOutputClassifier.swift)",
            "  ⎿  Updated 10 lines",
            "",
            "Do you want to make this edit to FeishuOutputClassifier.swift?",
            "  ❯ 1. Yes",
            "    2. No (esc)",
        ]
        .join("\n");
        let result = classify_terminal_output(&capture, None);
        assert_eq!(block_count(&result, OutputCategory::ToolCall), 1);
        assert_eq!(block_count(&result, OutputCategory::InteractivePrompt), 1);
        let prompt = result.blocks.iter().find(|b| b.category == OutputCategory::InteractivePrompt).unwrap().text();
        assert!(prompt.contains("Do you want to make this edit"));
        assert!(prompt.contains("❯ 1. Yes"));
    }

    fn tool_block(name: &str, range: Range<usize>) -> ClassifiedBlock {
        ClassifiedBlock {
            category: OutputCategory::ToolCall,
            lines: vec![format!("● {name}(x)")],
            line_range: range,
            tool_summary: Some(ClassifiedToolSummary { name: name.into(), detail: "x".into(), source_line: format!("● {name}(x)") }),
        }
    }

    /// The coalescing half of `testClassifiesAntigravityHistoricalTranscriptJSONLAndCoalescesToolBursts`
    /// on hand-built blocks (the agy transcript classifier is an adapter, not ported here).
    #[test]
    fn hiding_thinking_merges_the_tool_calls_around_it_into_one_batch() {
        let burst = vec![
            tool_block("read_file", 0..1),
            tool_block("read_file", 1..2),
            tool_block("run_command", 2..3),
        ];
        let result = ClassificationResult { blocks: burst };
        assert_eq!(result.tool_batch_count(), 1);
        let Some(CoalescedItem::ToolBatch { tools, folded_title, .. }) = result.coalesced_items().into_iter().next() else {
            panic!("expected a batch")
        };
        assert_eq!(tools.len(), 3);
        assert_eq!(folded_title, "🔧 工具调用 ×3（read_file ×2, run_command）");

        let interleaved = ClassificationResult {
            blocks: vec![
                ClassifiedBlock::new(OutputCategory::Thinking, v(&["  💭 Step 1"]), 0..1),
                tool_block("read_file", 1..2),
                ClassifiedBlock::new(OutputCategory::Thinking, v(&["  💭 Step 2"]), 2..3),
                tool_block("edit_file", 3..4),
                ClassifiedBlock::new(OutputCategory::Narrative, v(&["  已完成修改。"]), 4..5),
            ],
        };
        assert_eq!(interleaved.tool_batch_count(), 2);
        let merged = interleaved.coalesced_items_hiding(&default_feishu_hidden_categories());
        assert_eq!(merged.len(), 2, "hidden thinking merges both tool steps into one batch + one narrative");
        let CoalescedItem::ToolBatch { tools, folded_title, .. } = &merged[0] else { panic!("expected a batch first") };
        assert_eq!(tools.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(), ["read_file", "edit_file"]);
        assert_eq!(folded_title, "🔧 工具调用 ×2（read_file, edit_file）");
    }

    #[test]
    fn a_turn_over_the_card_budget_splits_without_losing_a_character() {
        let mut lines = v(&["› 执行超长重构验证任务", "● Read(Package.swift)", "  ⎿  Read 40 lines"]);
        let mut tokens = Vec::new();
        for idx in 1..=60 {
            let token = format!("TOKEN_{idx:03}_KEEP_ALL_CONTENT_VERBATIM");
            lines.push(format!("Line {idx}: {token} — structured diagnostic detail for overflow pagination."));
            tokens.push(token);
        }
        let slices = segment_for_feishu_cards(&lines, &SegmentOptions { max_characters: 900, ..Default::default() });
        assert!(slices.len() >= 3, "a turn over the card budget splits across cards");
        for pair in slices.windows(2) {
            assert!(pair[1].start_line >= pair[0].end_line, "slice line ranges stay monotonic");
        }
        let combined = slices.iter().map(|s| s.text.as_str()).collect::<Vec<_>>().join("\n");
        assert!(combined.contains("Read(Package.swift)"));
        for token in tokens {
            assert!(combined.contains(&token), "missing {token}");
        }
    }

    fn visible_kinds(slice: &SegmentSlice) -> Vec<String> {
        let lines: Vec<String> = slice.text.split('\n').map(String::from).collect();
        classify_normalized_lines(&lines, None)
            .coalesced_items_hiding(&default_feishu_hidden_categories())
            .iter()
            .map(kind)
            .collect()
    }

    #[test]
    fn collapsed_tool_calls_do_not_fill_a_card_on_their_own() {
        for (tool_count, reply_length) in [(60, 30), (120, 30), (40, 1_500)] {
            let mut screen = VirtualScreen::default();
            screen.prompt("看一下这个问题").reply("我先看看相关代码。");
            for idx in 0..tool_count {
                screen.tool("Read", &format!("Sources/Fugue/FeishuBridgeCoordinator{idx}.swift"));
            }
            screen.reply(&"结论文字。".repeat(reply_length / 5));
            let slices = segment_for_feishu_cards(&screen.lines, &SegmentOptions::default());
            assert_eq!(slices.len(), 1, "{tool_count} tools: {:?}", slices.iter().map(visible_kinds).collect::<Vec<_>>());
            assert_eq!(visible_kinds(&slices[0]), ["userPrompt", "narrative", "tools", "narrative"]);
        }
    }

    #[test]
    fn tool_heavy_turns_split_by_byte_size_without_losing_a_line() {
        let mut lines = v(&["› 跑一遍全部检查"]);
        for idx in 0..300 {
            lines.push(format!("● Bash(swift test --filter Case{idx})"));
            lines.push(format!("  ⎿  TOKEN_{idx}_KEEP {}", "输出".repeat(30)));
        }
        lines.push("全部检查通过。".into());
        let slices = segment_for_feishu_cards(&lines, &SegmentOptions::default());
        assert!(slices.len() > 1);
        for slice in &slices {
            assert!(slice.text.len() <= DEFAULT_MAX_SEGMENT_BYTES);
        }
        let combined = slices.iter().map(|s| s.text.as_str()).collect::<Vec<_>>().join("\n");
        for idx in 0..300 {
            assert!(combined.contains(&format!("TOKEN_{idx}_KEEP ")), "missing TOKEN_{idx}");
        }
        assert!(slices.last().unwrap().text.ends_with("全部检查通过。"));
    }

    #[test]
    fn a_large_reply_stays_on_one_card_until_the_character_cap() {
        let section = |idx: usize| {
            format!("Section {idx}: Detailed architecture notes explaining cache invalidation, concurrency, and fallback semantics.")
        };
        let mut large = v(&["› 生成完整架构分析"]);
        large.extend((1..=60).map(section));
        let reply_slices = segment_for_feishu_cards(&large, &SegmentOptions::default());
        assert_eq!(reply_slices.len(), 1, "a 6,500-character reply stays on one card");
        assert!(reply_slices[0].text.chars().count() > 6_000);

        let mut overflow = large.clone();
        overflow.extend((61..=85).map(section));
        let overflow_slices = segment_for_feishu_cards(&overflow, &SegmentOptions::default());
        assert_eq!(overflow_slices.len(), 2, "a 9,200-character reply splits into 2 cards under the 8,000 cap");
        assert!(overflow_slices.iter().map(|s| s.text.as_str()).collect::<Vec<_>>().join("\n").contains("Section 85:"));

        let mut interleaved = v(&["› 依次排查 12 个模块"]);
        for idx in 1..=12 {
            interleaved.push(format!("● Read(Sources/Module{idx}.swift)"));
            interleaved.push("  ⎿  Read 30 lines".into());
            interleaved.push(format!("模块 {idx} 检查完成。"));
        }
        let panel_slices = segment_for_feishu_cards(&interleaved, &SegmentOptions::default());
        assert_eq!(panel_slices.len(), 1, "12 interleaved tool panels fit within 14 panels per card");
    }

    #[test]
    fn the_agy_model_picker_and_slash_typeahead_never_reach_cards() {
        let conversation = v(&["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]);
        let mut picker = agy_banner();
        picker.extend(conversation.clone());
        picker.extend([agy_rule(), ">".into(), agy_rule()]);
        picker.extend(v(&[
            "Switch Model",
            "",
            "  Search:",
            &format!("          {}", "─".repeat(20)),
            "",
            "  Gemini 4 Carbon",
            "  Gemini 4 Argon",
            "> Orchestrator          (current)",
            "  Claude Opus 5.5",
            "",
            "  Planner   [Carbon]   Argon",
            "",
            "Keyboard: ↑/↓ Navigate  ←/→/tab Planner  enter Select  esc Go Back",
            "",
        ]));
        picker.push(agy_status());
        let mut typeahead = agy_banner();
        typeahead.extend(conversation);
        typeahead.extend([agy_rule(), "> /model".into(), agy_rule()]);
        typeahead.extend(v(&[
            "> /model              Set a model, or run a single prompt on another model",
            "  /add-dir            Add a directory to the workspace",
            "   ↓ 50 more",
            "  ↑/↓ Navigate · enter Select · tab Complete",
        ]));
        typeahead.push(format!("esc to cancel{}", agy_status()));
        for (name, screen) in [("picker", picker), ("typeahead", typeahead)] {
            let card = feishu_card_text(&screen);
            assert!(card.contains("这是一个演示项目。"), "{name}: {card}");
            for noise in [
                "Switch Model",
                "Gemini 4 Argon",
                "Orchestrator          (current)",
                "Keyboard:",
                "Navigate",
                "Set a model",
                "50 more",
                "auto · Orchestrator",
            ] {
                assert!(!card.contains(noise), "{name} leaked {noise}: {card}");
            }
        }
    }

    #[test]
    fn agy_slash_command_panels_under_the_composer_never_reach_cards() {
        let conversation = v(&["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]);
        let promo = v(&[" ┃ Introducing a new model", " ┃ esc to dismiss"]);
        let frame = |rows: &[&str]| {
            let mut out = vec![agy_rule(), ">".into(), agy_rule()];
            out.extend(v(rows));
            out.push(agy_status());
            out
        };
        let mut resume = promo.clone();
        resume.extend(frame(&[
            "  Conversations",
            "> Building Always-On Agents Article        demo    3398 steps",
            "  [1-10 of 131 items]",
            "Keyboard: ↑/↓ Navigate  ←/→ Page  enter Select  f2 Rename  tab Switch",
            "  esc Go back / Clear search",
        ]));
        let context = frame(&[
            "└ Context Usage",
            "  System prompt   4.1k",
            "  Messages        12k",
            "  ↑/↓ Scroll · pgup/pgdown Page · ctrl+end Bottom · ctrl+home Top · esc Close",
        ]);
        let hooks = frame(&[
            " Hooks",
            "   5 hook types",
            " > PreToolUse      Before tool execution  1 hook",
            "   ↑/↓ Navigate · enter Select",
        ]);
        for (name, panel) in [("resume", resume), ("context", context), ("hooks", hooks)] {
            let mut screen = agy_banner();
            screen.extend(conversation.clone());
            screen.extend(panel);
            let card = feishu_card_text(&screen);
            assert!(card.contains("这是一个演示项目。"), "{name}: {card}");
            for noise in [
                "Conversations",
                "3398 steps",
                "Keyboard:",
                "Clear search",
                "Context Usage",
                "pgup/pgdown",
                "hook types",
                "PreToolUse",
                "Navigate",
                "auto · Orchestrator",
            ] {
                assert!(!card.contains(noise), "{name} leaked {noise}: {card}");
            }
        }

        // A typeahead a full redraw left mid-capture goes too, and what follows stays.
        let mut redrawn = agy_banner();
        redrawn.extend([agy_rule(), "> /diff".into(), agy_rule()]);
        redrawn.extend(v(&["> /diff  View uncommitted changes and per-turn diffs", "", "  ↑/↓ Navigate · enter Select · tab Complete"]));
        redrawn.push(format!("esc to cancel{}", agy_status()));
        redrawn.push(String::new());
        redrawn.extend(conversation);
        redrawn.extend([agy_rule(), ">".into(), agy_rule(), format!("? for shortcuts{}", agy_status())]);
        let card = feishu_card_text(&redrawn);
        assert!(card.contains("这是一个演示项目。"), "{card}");
        assert!(!card.contains("View uncommitted changes"), "{card}");
        assert!(!card.contains("tab Complete"), "{card}");
    }

    #[test]
    fn an_agy_full_screen_panel_is_cut_using_the_viewport() {
        let mut scrollback = agy_banner();
        scrollback.extend(v(&["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]));
        let mut changelog = v(&[
            "   Antigravity CLI Changelog",
            "",
            "  ## 1.5.10",
            "  • Added accept-edits mode to remote sessions.",
            "  (1–56 of 2855 lines)",
            "  ↑/↓ Navigate · esc Cancel",
        ]);
        changelog.push(agy_status());
        let mut viewport = changelog.clone();
        viewport.extend(v(&["", "", ""]));
        let snapshot = TerminalViewportCursorSnapshot {
            viewport_lines: viewport.clone(),
            cursor_row: 0,
            cursor_column: 0,
            cursor_visible: false,
            is_scrolled_to_bottom: true,
        };
        let mut all = scrollback;
        all.extend(viewport);
        let clean = clean_terminal_lines(&all.join("\n"), Some(&snapshot));
        assert!(clean.contains(&"● 这是一个演示项目。".to_string()), "{clean:?}");
        assert!(
            !clean.iter().any(|l| l.contains("Changelog") || l.contains("accept-edits") || l.contains("Navigate")),
            "{clean:?}"
        );

        // The folder-trust question takes the whole viewport too, but must be answered: it stays.
        let mut trust = v(&[
            "Accessing workspace:",
            "~/work/demo",
            "",
            "Do you trust the contents of this project?",
            "> Yes, I trust this folder",
            "  No, exit",
            "  ↑/↓ Navigate · enter Confirm",
        ]);
        trust.push(agy_status());
        let trust_clean = clean_terminal_lines(
            &trust.join("\n"),
            Some(&TerminalViewportCursorSnapshot {
                viewport_lines: trust.clone(),
                cursor_row: 0,
                cursor_column: 0,
                cursor_visible: false,
                is_scrolled_to_bottom: true,
            }),
        );
        assert!(trust_clean.contains(&"Do you trust the contents of this project?".to_string()), "{trust_clean:?}");
    }

    #[test]
    fn a_local_slash_command_echo_is_hidden_but_slash_command_turns_stay() {
        let mut screen = agy_banner();
        screen.extend(v(&[
            "> /model",
            "  ⎿  Exited /model command",
            "",
            "> /model",
            "  ⎿  Model set to Orchestrator (Carbon)",
            "",
            "> /review the latest diff",
            "● Bash(git diff)",
            "  ⎿  2 files changed",
            "● The diff looks good.",
            "",
        ]));
        screen.extend([agy_rule(), ">".into(), agy_rule(), format!("? for shortcuts{}", agy_status())]);
        let card = feishu_card_text(&screen);
        assert!(!card.contains("/model"), "{card}");
        assert!(!card.contains("Model set to"), "{card}");
        assert!(card.contains("/review the latest diff"), "{card}");
        assert!(card.contains("The diff looks good."), "{card}");

        // A slash command still waiting for its turn is not hidden either.
        let mut pending = agy_banner();
        pending.extend(v(&["> /review the latest diff", ""]));
        let pending = feishu_card_text(&pending);
        assert!(pending.contains("/review the latest diff"), "{pending}");

        // Panel notes and command output whose prompt was redrawn away or that run on into other
        // output are hidden too.
        let mut notes = agy_banner();
        notes.extend(v(&[
            "> /keybindings",
            "  ⎿  <output +13 lines>",
            "       \"edit.yank\": [\"ctrl+y\"],",
            "     }",
            "",
            "> 继续",
            "● 好的。",
            "",
            "> /artifact",
            "  ⎿  Exited /artifact command",
            "",
            "● 还有别的吗？",
        ]));
        let notes = feishu_card_text(&notes);
        for noise in ["/artifact", "Exited", "/keybindings", "edit.yank"] {
            assert!(!notes.contains(noise), "leaked {noise}: {notes}");
        }
        assert!(notes.contains("好的。"), "{notes}");
        assert!(notes.contains("还有别的吗？"), "{notes}");
    }

    #[test]
    fn approval_menus_under_the_composer_stay_visible() {
        let mut screen = agy_banner();
        screen.push("● Bash(rm -rf build)".into());
        screen.extend([agy_rule(), ">".into(), agy_rule()]);
        screen.extend(v(&["Do you want to run this command?", "❯ 1. Yes", "  2. No", "  ↑/↓ Navigate · enter Select"]));
        let clean = clean_terminal_lines(&screen.join("\n"), None);
        let prompts: Vec<String> = classify_normalized_lines(&clean, None)
            .blocks
            .into_iter()
            .filter(|b| b.category == OutputCategory::InteractivePrompt)
            .flat_map(|b| b.lines)
            .collect();
        assert!(prompts.contains(&"Do you want to run this command?".to_string()), "{clean:?}");
        assert!(prompts.contains(&"❯ 1. Yes".to_string()), "{clean:?}");
    }

    #[test]
    fn decorated_thought_headers_are_hidden_while_prose_and_code_fences_stay() {
        let decorated = [
            "Thought for 6s, 772 tokens",
            "▸ Thought for 6s, 772 tokens",
            "▾ Thought for 1m 2s, 772 tokens",
            "💭 Thought (6s, 772 tokens)",
            "✦ Thought for <1s",
            "│ Thought for 6s, 772 tokens",
            "**Thought for 6s, 772 tokens**",
            "[Thought for 6s]",
            "\u{200B}Thought for 6s, 772 tokens",
        ];
        for variant in decorated {
            let single = classify_normalized_lines(&v(&[variant]), None);
            assert_eq!(single.blocks.first().map(|b| b.category), Some(OutputCategory::Thinking), "variant {variant:?}");
        }
        let mut lines = v(&decorated);
        lines.extend(v(&[
            "Thought this might help explain the issue.",
            "```swift",
            "// Thought for 99s must stay inside code fences",
            "```",
        ]));
        let rendered = classify_normalized_lines(&lines, None)
            .coalesced_items_hiding(&default_feishu_hidden_categories())
            .into_iter()
            .filter_map(|i| match i {
                CoalescedItem::Block(b) => Some(b.lines.join("\n")),
                CoalescedItem::ToolBatch { .. } => None,
            })
            .collect::<Vec<_>>()
            .join("\n");
        assert!(!rendered.contains("772 tokens"));
        assert!(!rendered.contains("Thought for <1s"));
        assert!(!rendered.contains("[Thought for 6s]"));
        assert!(rendered.contains("Thought this might help explain the issue."));
        assert!(rendered.contains("// Thought for 99s must stay inside code fences"));
    }

    #[test]
    fn a_streaming_read_tool_call_classifies_as_a_tool_at_once() {
        for line in [
            "● Read(~/repos/Fugue/Sources/Fugue/FeishuOutputClassifier.swift)",
            "● Bash(swift test --filter \"FeishuOutputClassifierTests|FeishuBridgeTests\") (ctrl+o to expand)",
            "○ Schedule(90s: Frame recording should be done) (ctrl+o to expand)",
            "● ManageTask(list)",
            "▾ Read Package.swift",
            "✔ Read Package.swift",
            "│ Read(Package.swift)",
            "    ● Read(Package.swift)",
        ] {
            let result = classify_normalized_lines(&v(&[line]), None);
            assert_eq!(result.blocks.first().map(|b| b.category), Some(OutputCategory::ToolCall), "{line}");
        }
        // Bulleted prose that starts with `Read` must not fold into a tool panel.
        let prose = classify_normalized_lines(&v(&["• Read the docs first before running."]), None);
        assert_eq!(prose.blocks.first().map(|b| b.category), Some(OutputCategory::Narrative));
    }

    #[test]
    fn the_agy_live_spinner_row_and_background_task_list_never_reach_cards() {
        for variant in ["⣟  Running command...", "⣾  Generating...", "⡿  Editing files...", "⠋ Working...", "⣽"] {
            assert_eq!(
                classify_normalized_lines(&v(&[variant]), None).blocks.first().map(|b| b.category),
                Some(OutputCategory::ChromeNoise),
                "spinner row {variant:?} must be hidden"
            );
        }
        let frame_tail = v(&[
            "▸ Thought for 3s",
            "",
            "  While that records, I'll read the start of the earlier capture to see agy's banner and turn format.",
            "",
            "● Bash(sed -n '1,80p' agy_capture.txt) (ctrl+o to expand)",
            "⢿  The agy process already maps to its conversation id and data directory through the presence lock",
            "└ Tip: Use /skills to browse and manage agent skills.",
            "────────────────────────────────────────────────────────────",
            ">",
            "────────────────────────────────────────────────────────────",
            "  ● [00:23:45] 1m 30s timer running",
            "  ● [00:22:28] sh scratch/record_frames.sh 150 running",
            "esc to cancel                                   auto · Claude Opus 5.5 · high",
        ]);
        let cleaned = clean_terminal_lines(&frame_tail.join("\n"), None);
        assert!(!cleaned.iter().any(|l| l.contains("timer running")), "background-task rows under the composer are stripped");
        assert!(!cleaned.contains(&">".to_string()), "the empty agy composer is stripped");
    }

    #[test]
    fn running_command_rows_and_shell_tips_stay_out_of_tool_panels() {
        let lines = v(&[
            "● Read(Package.swift)",
            "  ⎿  Read 40 lines",
            "Running command",
            "⠋ Running command...",
            "└ Tip: Start your message with ! to run a shell command.",
            "Tip: Start your message with ! to run a shell command.",
            "Completed analysis.",
        ]);
        let visible = classify_normalized_lines(&lines, None).coalesced_items_hiding(&default_feishu_hidden_categories());
        assert_eq!(visible.len(), 2);
        let CoalescedItem::ToolBatch { tools, blocks, .. } = &visible[0] else { panic!("expected a tool batch first: {:?}", visible[0]) };
        assert_eq!(tools.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(), ["Read"]);
        let tool_text = blocks.iter().map(ClassifiedBlock::text).collect::<Vec<_>>().join("\n");
        assert!(!tool_text.contains("Running command"));
        assert!(!tool_text.contains("Start your message with !"));
    }

    #[test]
    fn a_bordered_draft_prompt_at_the_bottom_is_chrome_but_the_sent_prompt_stays() {
        let lines = v(&[
            "❯ 检查构建失败的原因",
            "• 构建失败是因为缺少依赖。",
            "────────────────────────────────────────",
            "❯ 我正在输入下一个问题还没有回车",
            "  第二行草稿内容",
            "────────────────────────────────────────",
            "? for shortcuts",
        ]);
        let result = classify_normalized_lines(&lines, None);
        assert_eq!(result.blocks.first().map(|b| b.category), Some(OutputCategory::UserPrompt));
        let visible = result
            .coalesced_items_hiding(&default_feishu_hidden_categories())
            .into_iter()
            .filter_map(|i| match i {
                CoalescedItem::Block(b) => Some(b.text()),
                CoalescedItem::ToolBatch { .. } => None,
            })
            .collect::<Vec<_>>()
            .join("\n");
        assert!(visible.contains("检查构建失败的原因"));
        assert!(visible.contains("构建失败是因为缺少依赖。"));
        assert!(!visible.contains("我正在输入下一个问题还没有回车"));
        assert!(!visible.contains("第二行草稿内容"));
    }

    #[test]
    fn multi_command_shell_history_before_the_startup_banner_is_stripped() {
        let capture = [
            ".../repos/Features/EditorAPI/ttjs-migaration develop ⇡3 ✔ cd ../../../",
            "",
            "~/repos ✔ ls",
            "Games   Features   build-tools-platform",
            "~/repos ✔ cd Fugue",
            "",
            "~/repos/Fugue feat/feishu-turn-completion-mention !? ✔ agy --dangerously-skip-permissions",
            "",
            "      ▄▀▀▄        Antigravity CLI 1.5.9",
            "     ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)",
            "    ▀▀▀▀▀▀▀▀      Orchestrator (Carbon)",
            "   ▄▀▀    ▀▀▄     ~/repos/Fugue",
            "  ▄▀▀      ▀▀▄",
            "",
            "> 你好",
            "● 你好，请问有什么可以帮您？",
        ]
        .join("\n");
        let cleaned = clean_terminal_lines(&capture, None);
        let joined = cleaned.join("\n");
        assert!(!joined.contains("cd ../../../"));
        assert!(!joined.contains("AGame"));
        assert!(!joined.contains("cd Fugue"));
        assert!(!joined.contains("agy --dangerously-skip-permissions"));
        assert_eq!(cleaned.first().map(String::as_str), Some("Antigravity CLI 1.5.9"));

        let raw_lines: Vec<String> = capture.split('\n').map(String::from).collect();
        let all = segment_for_feishu_cards(&raw_lines, &SegmentOptions::default())
            .into_iter()
            .map(|s| s.text)
            .collect::<Vec<_>>()
            .join("\n");
        assert!(!all.contains("cd ../../../"));
        assert!(!all.contains("AGame"));
        assert!(!all.contains("agy --dangerously-skip-permissions"));
        assert!(all.contains("Antigravity CLI 1.5.9"));
        assert!(all.contains("你好，请问有什么可以帮您？"));
    }

    /// The Track A screens are built with the test-side builder instead of the agy transcript
    /// renderer (not ported); the viewport-extractor half of the Swift test is not ported either.
    #[test]
    fn numbered_user_prompts_start_new_turn_cards_without_breaking_menus() {
        let mut screen = VirtualScreen::default();
        screen
            .prompt("继续")
            .reply("「都做」全量收工啦！")
            .prompt("1. 不用 2. 建立MR合并到main并跳过approve直接合入")
            .tool("RunCommand", "git status")
            .reply("稳稳合入 main 啦！");
        let track_a = screen.lines.clone();
        assert_eq!(segmenter::count_top_level_user_prompts(&track_a), 2);
        let last = segmenter::last_top_level_user_prompt_index(&track_a).expect("a last prompt");
        assert_eq!(track_a[last], "> 1. 不用 2. 建立MR合并到main并跳过approve直接合入");

        let classified = classify_normalized_lines(&track_a, None);
        assert_eq!(block_count(&classified, OutputCategory::UserPrompt), 2);
        assert_eq!(block_count(&classified, OutputCategory::InteractivePrompt), 0);
        let segments = segment_classified_for_feishu_cards(&track_a, &SegmentOptions::default());
        assert_eq!(segments.len(), 2, "a numbered prompt flushes the previous turn and starts its own card");
        assert!(segments[1].starts_with_user_prompt());
        assert!(segments[1].text().contains("› 1. 不用 2. 建立MR合并到main并跳过approve直接合入"));
        assert!(segments[1].text().contains("稳稳合入 main 啦！"));

        // A Claude Code screen prompt `❯ 1. ...` with no menu around it is a prompt too.
        let claude = v(&["● Done with previous task.", "", "❯ 1. 不用 2. 建立MR合并到main并跳过approve直接合入", "", "● Bash(git status)"]);
        let claude_segments = segment_classified_for_feishu_cards(&claude, &SegmentOptions::default());
        assert_eq!(claude_segments.len(), 2);
        assert!(claude_segments[1].starts_with_user_prompt());
        assert!(claude_segments[1].text().contains("› 1. 不用 2. 建立MR合并到main并跳过approve直接合入"));

        // A multi-line numbered prompt stays a prompt, not an interactive menu.
        let mut multi = VirtualScreen::default();
        multi.prompt("上一轮").reply("完成。").prompt("1. 不用\n2. 建立MR合并到main并跳过approve直接合入").reply("已合入。");
        let multi_classified = classify_normalized_lines(&multi.lines, None);
        assert_eq!(block_count(&multi_classified, OutputCategory::UserPrompt), 2);
        assert_eq!(block_count(&multi_classified, OutputCategory::InteractivePrompt), 0);
        let multi_segments = segment_classified_for_feishu_cards(&multi.lines, &SegmentOptions::default());
        assert_eq!(multi_segments.len(), 2);
        assert!(multi_segments[1].starts_with_user_prompt());

        // Resume picker choices are not user prompts.
        let resume = v(&["Resume Session", "❯ 1. Previous task", "Enter to select · Esc to cancel"]);
        assert_eq!(segmenter::count_top_level_user_prompts(&resume), 0);
        assert_eq!(segmenter::last_top_level_user_prompt_index(&resume), None);
    }

    #[test]
    fn indented_numbered_markdown_lists_stay_narrative_while_real_menus_stay_interactive() {
        let mut screen = VirtualScreen::default();
        screen.prompt("修好后告诉我").reply(
            "接下来需要我做哪几步？\n1. 直接帮你把上面这 3 条 `claude --resume` 发到对应的现有 Fugue tab 里恢复它们；\n2. 把这次修复提交并推到分支/提 MR（当前改动仅在本地工作区，尚未重编或重启正在运行的 Fugue）。",
        );
        let track_a = classify_normalized_lines(&screen.lines, None);
        assert_eq!(block_count(&track_a, OutputCategory::InteractivePrompt), 0);
        assert_eq!(block_count(&track_a, OutputCategory::Narrative), 1);

        let pty = v(&[
            "接下来需要我做哪几步？",
            "",
            "  1. 直接帮你把上面这 3 条 claude --resume 发到对应的现有 Fugue tab 里恢复它们；",
            "  2. 把这次修复提交并推到分支/提 MR（当前改动仅在本地工作区，尚未重编或重启正在运行的 Fugue）。",
        ]);
        assert_eq!(block_count(&classify_normalized_lines(&pty, None), OutputCategory::InteractivePrompt), 0);

        let verbs = v(&[
            "  Next steps:",
            "  1. Continue migrating the remaining handlers in FeishuBridgeSyncEngine.swift.",
            "  2. Skip the deprecated tests and run claude --resume to resume the conversation.",
        ]);
        assert_eq!(block_count(&classify_normalized_lines(&verbs, None), OutputCategory::InteractivePrompt), 0);

        let cursor_on_second = v(&["  1. Use local cache", "❯ 2. Rebuild from scratch", "  3. Clean and exit"]);
        let classified = classify_normalized_lines(&cursor_on_second, None);
        assert_eq!(block_count(&classified, OutputCategory::InteractivePrompt), 1);
        assert_eq!(
            classified.blocks.iter().find(|b| b.category == OutputCategory::InteractivePrompt).map(|b| b.lines.len()),
            Some(3)
        );

        let four = v(&[
            "Would you like to run `git status`?",
            "  1. Yes, once",
            "  2. Always for this repo",
            "  3. Edit command",
            "  4. No",
        ]);
        let classified = classify_normalized_lines(&four, None);
        assert_eq!(block_count(&classified, OutputCategory::InteractivePrompt), 1);
        assert_eq!(
            classified.blocks.iter().find(|b| b.category == OutputCategory::InteractivePrompt).map(|b| b.lines.len()),
            Some(5)
        );
    }

    #[test]
    fn display_options_toggle_tool_calls_and_thinking_in_segments() {
        let pty = v(&[
            "› 检查 Feishu 输出开关",
            "",
            "∴ Thought for 6s  (Gemini 4 Carbon)",
            "  Inspecting FeishuOutputClassifier visibility options.",
            "▸ Thought for 3s, 420 tokens",
            "✽ Working…",
            "",
            "● Read(Sources/Fugue/FeishuBridgePreferences.swift)",
            "  ⎿  Read 80 lines",
            "● Bash(swift test --filter FeishuOutputClassifierTests)",
            "  ⎿  Passed",
            "",
            "● 两个子设置已经接入完成。",
        ]);
        let render = |show_tool_calls: bool, show_thinking_process: bool| {
            let options = SegmentOptions {
                display_options: OutputDisplayOptions { show_tool_calls, show_thinking_process, ..Default::default() },
                ..Default::default()
            };
            let segments = segment_classified_for_feishu_cards(&pty, &options);
            assert_eq!(segments.len(), 1);
            segments.into_iter().next().unwrap()
        };
        let default = render(true, false);
        assert!(default.visible_items.iter().any(|i| matches!(i, CoalescedItem::ToolBatch { folded_title, .. } if folded_title.contains("工具调用 ×2"))));
        assert!(!default.text().contains("Inspecting FeishuOutputClassifier"));
        assert!(default.text().contains("两个子设置已经接入完成。"));

        let clean = render(false, false);
        assert!(!clean.visible_items.iter().any(|i| matches!(i, CoalescedItem::ToolBatch { .. })));
        assert!(!clean.text().contains("FeishuBridgePreferences.swift"));
        assert!(clean.text().contains("检查 Feishu 输出开关"));

        let both = render(true, true);
        assert!(both.text().contains("  💭 Inspecting FeishuOutputClassifier visibility options."));
        assert!(!both.text().contains("Thought for 3s"));
        assert!(!both.text().contains("420 tokens"));
        assert!(!both.text().contains("Working…"));
    }

    #[test]
    fn thinking_summaries_are_hidden_by_default_and_shown_when_asked() {
        let mut screen = VirtualScreen::default();
        screen
            .prompt("查一下光标拖尾")
            .thinking_summary("The cursor overlay erroneously detects phantom cursor movements during tab transitions.")
            .tool("RunCommand", "git diff")
            .thinking_summary("Working on verifying `TerminalView.swift` focus state.")
            .tool("ReadFile", "/repo/TerminalView.swift");
        let hidden = segment_for_feishu_cards(&screen.lines, &SegmentOptions::default());
        assert_eq!(hidden.len(), 1);
        assert!(!hidden[0].text.contains("phantom cursor movements"));
        assert!(!hidden[0].text.contains("Working on verifying"));

        let shown = segment_for_feishu_cards(
            &screen.lines,
            &SegmentOptions {
                display_options: OutputDisplayOptions { show_tool_calls: true, show_thinking_process: true, ..Default::default() },
                ..Default::default()
            },
        );
        assert_eq!(shown.len(), 1);
        assert!(shown[0].text.contains("  💭 The cursor overlay erroneously detects phantom cursor movements"));
        assert!(shown[0].text.contains("  💭 Working on verifying `TerminalView.swift` focus state."));
    }

    #[test]
    fn prompt_first_lines_show_the_marker_as_a_chevron() {
        assert_eq!(normalize_prompt_first_line("> hello"), "› hello");
        assert_eq!(normalize_prompt_first_line("❯   spaced  "), "› spaced");
        assert_eq!(normalize_prompt_first_line(">"), "›");
        assert_eq!(normalize_prompt_first_line(">_ logo"), "›_ logo");
        assert_eq!(normalize_prompt_first_line("  plain  "), "plain");
        assert_eq!(normalize_prompt_first_line("   "), "");
    }

    #[test]
    fn a_folded_title_names_at_most_four_tools() {
        let tools: Vec<ClassifiedToolSummary> = ["A", "B", "A", "C", "D", "E", ""]
            .iter()
            .map(|n| ClassifiedToolSummary { name: n.to_string(), detail: String::new(), source_line: String::new() })
            .collect();
        assert_eq!(format_folded_tool_batch_title(&tools), "🔧 工具调用 ×7（A ×2, B, C, D, …）");
        assert_eq!(format_folded_tool_batch_title(&[]), "🔧 工具调用");
    }
}

#[cfg(test)]
mod transcript_classification_tests {
    use super::*;

    fn lines(text: &[&str]) -> Vec<String> {
        text.iter().map(|s| s.to_string()).collect()
    }

    /// The lines a transcript is rendered into keep their kinds: a reply that reads like the
    /// agent's spinner ("Reasoning…", "Working on…") is still the reply.
    #[test]
    fn transcript_lines_are_classified_by_how_they_were_written() {
        let rendered = lines(&[
            "> print reasoning effort value",
            "",
            "  💭 check the session",
            "",
            "● Bash(echo hi)",
            "",
            "  Reasoning effort for this session: **80**",
            "",
            "  Working on the next step now.",
        ]);
        let screen = OutputDisplayOptions::default();
        let transcript = OutputDisplayOptions { transcript: true, ..screen };
        let text = |display: OutputDisplayOptions| {
            segment_classified_for_feishu_cards(&rendered, &SegmentOptions { display_options: display, ..Default::default() })
                .iter()
                .map(|s| s.text().to_string())
                .collect::<Vec<_>>()
                .join("\n")
        };
        let shown = text(transcript);
        assert!(shown.contains("Reasoning effort for this session: **80**"), "{shown}");
        assert!(shown.contains("Working on the next step now."), "{shown}");
        assert!(!shown.contains("check the session"), "thinking stays hidden: {shown}");
        assert!(!text(screen).contains("Reasoning effort for this session"), "the screen's rules hide it (why the flag exists)");

        let blocks = classify_transcript_lines(&rendered).blocks;
        let kinds: Vec<OutputCategory> = blocks.iter().filter(|b| b.category != OutputCategory::ChromeNoise).map(|b| b.category).collect();
        assert_eq!(
            kinds,
            vec![OutputCategory::UserPrompt, OutputCategory::Thinking, OutputCategory::ToolCall, OutputCategory::Narrative, OutputCategory::Narrative]
        );
        assert_eq!(blocks.iter().find_map(|b| b.tool_summary.as_ref()).map(|t| t.name.as_str()), Some("Bash"));
    }
}
