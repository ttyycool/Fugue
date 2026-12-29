import Foundation

/// The web terminal's tab icon: a crisp compact inline SVG depicting Fugue's terminal glyph,
/// embedded directly so every page (including error pages) renders it without an extra request.
enum FeishuWebTerminalIcon {
    static let mimeType = "image/svg+xml"
    static let dataURI = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64'%3E%3Crect width='64' height='64' rx='15' fill='%231a1b26'/%3E%3Crect x='2' y='2' width='60' height='60' rx='13' fill='none' stroke='%233b4261' stroke-width='2'/%3E%3Cpath d='M18 22l14 10-14 10' fill='none' stroke='%237aa2f7' stroke-width='5.5' stroke-linecap='round' stroke-linejoin='round'/%3E%3Cline x1='35' y1='42' x2='48' y2='42' stroke='%23c0caf5' stroke-width='5.5' stroke-linecap='round'/%3E%3C/svg%3E"
}
