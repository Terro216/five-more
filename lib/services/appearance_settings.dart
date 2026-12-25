import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppearanceSettings extends ChangeNotifier {
  static final instance = AppearanceSettings();
  ThemeMode mode = ThemeMode.dark;
  bool saving = false;
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    mode = switch (prefs.getString('five_more.theme')) {
      'light' => ThemeMode.light,
      'system' => ThemeMode.system,
      _ => ThemeMode.dark,
    };
    notifyListeners();
  }

  Future<void> toggle() =>
      select(mode == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark);

  Future<void> select(ThemeMode next) async {
    if (saving) return;
    saving = true;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString('five_more.theme', next.name)) {
        throw StateError('Theme was not saved');
      }
      mode = next;
    } finally {
      saving = false;
      notifyListeners();
    }
  }
}
