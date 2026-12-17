// The last setup, kept as one small JSON file. A missing, unreadable or
// half-written file just means defaults: settings must never stop a trace.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Where the settings live; null keeps nothing. Tests point it elsewhere.
@visibleForTesting
File? Function() settingsFile = () => defaultSettingsFile(Platform.operatingSystem, Platform.environment);

@visibleForTesting
File? defaultSettingsFile(String os, Map<String, String> env) {
  final home = env['HOME'];
  final dir = switch (os) {
    'windows' => env['APPDATA'],
    'macos' => home == null ? null : '$home/Library/Application Support',
    _ => env['XDG_CONFIG_HOME'] ?? (home == null ? null : '$home/.config'),
  };
  return dir == null ? null : File('$dir/Pantrace/settings.json');
}

Map<String, dynamic> loadSettings() {
  try {
    final f = settingsFile();
    if (f == null || !f.existsSync()) return {};
    final json = jsonDecode(f.readAsStringSync());
    return json is Map<String, dynamic> ? json : {};
  } catch (_) {
    return {};
  }
}

void saveSettings(Map<String, dynamic> settings) {
  try {
    settingsFile()
      ?..parent.createSync(recursive: true)
      ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert(settings));
  } catch (_) {
    // Read-only home, full disk: the setup is simply not remembered.
  }
}
