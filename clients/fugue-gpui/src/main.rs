#![cfg_attr(
    all(windows, not(feature = "visual-tests")),
    windows_subsystem = "windows"
)]

fn main() {
    fugue_gpui::run(fugue_gpui::Frontend::Terminal);
}
