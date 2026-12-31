import 'dart:ui' show Color;

/// A styled segment parsed from raw ANSI terminal output.
/// UI widgets render `StyledRun` into `TextSpan` or custom canvas draws without
/// ever touching VT escape-sequence parsing.
class StyledRun {
  const StyledRun({
    required this.text,
    this.fg,
    this.bg,
    this.bold = false,
    this.dim = false,
    this.italic = false,
    this.underline = false,
  });

  final String text;
  final Color? fg;
  final Color? bg;
  final bool bold;
  final bool dim;
  final bool italic;
  final bool underline;

  bool get hasStyle =>
      fg != null || bg != null || bold || dim || italic || underline;
}

class AnsiParser {
  static const List<Color> _ansi16Dark = [
    Color(0xFF1C1F26),
    Color(0xFFFF5F57),
    Color(0xFF34C759),
    Color(0xFFFEBC2E),
    Color(0xFF58A6FF),
    Color(0xFFC084FC),
    Color(0xFF38BDF8),
    Color(0xFFD8DEE9),
    Color(0xFF636C7E),
    Color(0xFFFF7B72),
    Color(0xFF56D364),
    Color(0xFFE3B341),
    Color(0xFF79C0FF),
    Color(0xFFD2A8FF),
    Color(0xFF56D4DD),
    Color(0xFFF8FAFC),
  ];

  static const List<Color> _ansi16Light = [
    Color(0xFF2B2438),
    Color(0xFFD9383A),
    Color(0xFF1D8A43),
    Color(0xFFB45309),
    Color(0xFF2563EB),
    Color(0xFF7C3AED),
    Color(0xFF0E7490),
    Color(0xFF524863),
    Color(0xFF7E7490),
    Color(0xFFEF4444),
    Color(0xFF16A34A),
    Color(0xFFD97706),
    Color(0xFF3B82F6),
    Color(0xFF8B5CF6),
    Color(0xFF06B6D4),
    Color(0xFF1F1A2B),
  ];

  static const Color _lightSoftCodeBg = Color(0x217C5CBF);

  static final RegExp _dcsRe = RegExp(r'\x1b[P^_X][\s\S]*?(?:\x1b\\|\x07)');
  static final RegExp _oscRe = RegExp(r'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)');
  static final RegExp _csiRe = RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]');
  static final RegExp _pureSgrRe = RegExp(r'^\x1b\[[0-9;]*m$');
  static final RegExp _charsetEscRe = RegExp(r'\x1b[()#%+\-./*][0-9A-Za-z]');
  static final RegExp _twoByteEscRe = RegExp(r'\x1b[@-Z\\\-_78=>]');
  static final RegExp _ctrlRe =
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1a\x1c-\x1f\x7f]');
  static final RegExp _sgrMatchRe = RegExp(r'\x1b\[([0-9;]*)m');

  /// Strips non-SGR escape sequences (DCS/OSC/CSI cursor/2-byte ESC like `\x1bH`
  /// and xterm `\x1b[>4;2m`), collapses excess trailing blank rows from VT captures.
  static String stripNonSgrEscapes(String raw) {
    return raw
        .replaceAll('\r\n', '\n')
        .replaceAll(_dcsRe, '')
        .replaceAll(_oscRe, '')
        .replaceAllMapped(
          _csiRe,
          (m) {
            final seq = m.group(0)!;
            return _pureSgrRe.hasMatch(seq) ? seq : '';
          },
        )
        .replaceAll(_charsetEscRe, '')
        .replaceAll(_twoByteEscRe, '')
        .replaceAll(_ctrlRe, '')
        .replaceAll('\r', '')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .replaceFirst(RegExp(r'(?:[ \t]*\n)+$'), '');
  }

  /// Strips all ANSI escapes including SGR color codes.
  static String stripAllAnsi(String raw) {
    return stripNonSgrEscapes(raw).replaceAll(_sgrMatchRe, '');
  }

  static Color _xterm256(int n, {required bool dark}) {
    if (n < 0) n = 0;
    if (n > 255) n = 255;
    if (n < 16) return (dark ? _ansi16Dark : _ansi16Light)[n];
    if (n < 232) {
      final v = n - 16;
      final r = v ~/ 36;
      final g = (v % 36) ~/ 6;
      final b = v % 6;
      int c(int x) => x == 0 ? 0 : 55 + x * 40;
      return Color.fromARGB(255, c(r), c(g), c(b));
    }
    final gr = 8 + (n - 232) * 10;
    return Color.fromARGB(255, gr, gr, gr);
  }

  static Color _xterm256Bg(int n, {required bool dark}) {
    if (!dark && ((n >= 232 && n <= 243) || n == 0 || n == 8)) {
      return _lightSoftCodeBg;
    }
    return _xterm256(n, dark: dark);
  }

  /// Parses raw VT/ANSI text into flat [StyledRun] spans adapted to [dark] mode.
  static List<StyledRun> parse(String raw, {required bool dark}) {
    final clean = stripNonSgrEscapes(raw);
    if (clean.isEmpty) return const [];

    final runs = <StyledRun>[];
    final palette = dark ? _ansi16Dark : _ansi16Light;

    Color? fg;
    Color? bg;
    var bold = false;
    var dim = false;
    var italic = false;
    var underline = false;

    void emit(String text) {
      if (text.isEmpty) return;
      runs.add(
        StyledRun(
          text: text,
          fg: fg,
          bg: bg,
          bold: bold,
          dim: dim,
          italic: italic,
          underline: underline,
        ),
      );
    }

    var lastIndex = 0;
    for (final match in _sgrMatchRe.allMatches(clean)) {
      emit(clean.substring(lastIndex, match.start));
      lastIndex = match.end;

      final paramStr = match.group(1) ?? '';
      final codes = paramStr.isEmpty
          ? const [0]
          : paramStr.split(';').map((s) => int.tryParse(s) ?? 0).toList();

      for (var i = 0; i < codes.length; i++) {
        final c = codes[i];
        if (c == 0) {
          fg = null;
          bg = null;
          bold = false;
          dim = false;
          italic = false;
          underline = false;
        } else if (c == 1) {
          bold = true;
        } else if (c == 2) {
          dim = true;
        } else if (c == 3) {
          italic = true;
        } else if (c == 4) {
          underline = true;
        } else if (c == 22) {
          bold = false;
          dim = false;
        } else if (c == 23) {
          italic = false;
        } else if (c == 24) {
          underline = false;
        } else if (c >= 30 && c <= 37) {
          fg = palette[c - 30];
        } else if (c == 39) {
          fg = null;
        } else if (c >= 90 && c <= 97) {
          fg = palette[c - 90 + 8];
        } else if (c >= 40 && c <= 47) {
          bg = (!dark && c == 40) ? _lightSoftCodeBg : palette[c - 40];
        } else if (c == 49) {
          bg = null;
        } else if (c >= 100 && c <= 107) {
          bg = palette[c - 100 + 8];
        } else if (c == 38 && i + 2 < codes.length && codes[i + 1] == 5) {
          fg = _xterm256(codes[i + 2], dark: dark);
          i += 2;
        } else if (c == 48 && i + 2 < codes.length && codes[i + 1] == 5) {
          bg = _xterm256Bg(codes[i + 2], dark: dark);
          i += 2;
        } else if (c == 38 && i + 4 < codes.length && codes[i + 1] == 2) {
          fg = Color.fromARGB(
            255,
            codes[i + 2].clamp(0, 255),
            codes[i + 3].clamp(0, 255),
            codes[i + 4].clamp(0, 255),
          );
          i += 4;
        } else if (c == 48 && i + 4 < codes.length && codes[i + 1] == 2) {
          final r = codes[i + 2].clamp(0, 255);
          final g = codes[i + 3].clamp(0, 255);
          final b = codes[i + 4].clamp(0, 255);
          bg = (!dark && r < 80 && g < 80 && b < 80)
              ? _lightSoftCodeBg
              : Color.fromARGB(255, r, g, b);
          i += 4;
        }
      }
    }
    emit(clean.substring(lastIndex));
    return runs;
  }
}
