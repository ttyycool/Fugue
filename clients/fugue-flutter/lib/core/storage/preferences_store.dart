import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../protocol/fugue_models.dart';

/// Persistence abstraction so `FugueController` stays cleanly testable without
/// touching platform channels.
abstract class PreferencesStore {
  Future<bool> readDarkMode({bool fallback = true});
  Future<void> writeDarkMode(bool isDark);

  Future<double> readFontSize({double fallback = 13.0});
  Future<void> writeFontSize(double size);

  Future<bool> readWrapLines({bool fallback = true});
  Future<void> writeWrapLines(bool wrap);

  Future<List<SavedHost>> readSavedHosts();
  Future<void> writeSavedHosts(List<SavedHost> hosts);
}

class InMemoryPreferencesStore implements PreferencesStore {
  bool _dark = true;
  double _fontSize = 13.0;
  bool _wrap = true;
  List<SavedHost> _hosts = [];

  @override
  Future<bool> readDarkMode({bool fallback = true}) async => _dark;

  @override
  Future<void> writeDarkMode(bool isDark) async => _dark = isDark;

  @override
  Future<double> readFontSize({double fallback = 13.0}) async => _fontSize;

  @override
  Future<void> writeFontSize(double size) async => _fontSize = size;

  @override
  Future<bool> readWrapLines({bool fallback = true}) async => _wrap;

  @override
  Future<void> writeWrapLines(bool wrap) async => _wrap = wrap;

  @override
  Future<List<SavedHost>> readSavedHosts() async => List.unmodifiable(_hosts);

  @override
  Future<void> writeSavedHosts(List<SavedHost> hosts) async =>
      _hosts = List<SavedHost>.from(hosts);
}

class SharedPreferencesStore implements PreferencesStore {
  SharedPreferencesStore(this._prefs);

  static const _kDark = 'fugue.mobile.dark';
  static const _kFontSize = 'fugue.mobile.fontSize';
  static const _kWrap = 'fugue.mobile.wrap';
  static const _kHosts = 'fugue.mobile.savedHosts';

  final SharedPreferences _prefs;

  static Future<SharedPreferencesStore> create() async {
    final prefs = await SharedPreferences.getInstance();
    return SharedPreferencesStore(prefs);
  }

  @override
  Future<bool> readDarkMode({bool fallback = true}) async =>
      _prefs.getBool(_kDark) ?? fallback;

  @override
  Future<void> writeDarkMode(bool isDark) async =>
      _prefs.setBool(_kDark, isDark);

  @override
  Future<double> readFontSize({double fallback = 13.0}) async =>
      _prefs.getDouble(_kFontSize) ?? fallback;

  @override
  Future<void> writeFontSize(double size) async =>
      _prefs.setDouble(_kFontSize, size);

  @override
  Future<bool> readWrapLines({bool fallback = true}) async =>
      _prefs.getBool(_kWrap) ?? fallback;

  @override
  Future<void> writeWrapLines(bool wrap) async => _prefs.setBool(_kWrap, wrap);

  @override
  Future<List<SavedHost>> readSavedHosts() async {
    final raw = _prefs.getString(_kHosts);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map<String, dynamic>>()
          .map(SavedHost.fromJson)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<void> writeSavedHosts(List<SavedHost> hosts) async {
    final encoded = jsonEncode(hosts.map((h) => h.toJson()).toList());
    await _prefs.setString(_kHosts, encoded);
  }
}
