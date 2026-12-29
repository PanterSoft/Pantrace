import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Flutter collects the license of every Dart package by itself, but not that
/// of the native serial port library, nor the GPL text that its LGPL refers to.
void registerLicenses() => LicenseRegistry.addLicense(_nativeLicenses);

Stream<LicenseEntry> _nativeLicenses() async* {
  for (final file in ['libserialport', 'lgpl-3.0', 'gpl-3.0']) {
    yield LicenseEntryWithLineBreaks(
        const ['libserialport'], await rootBundle.loadString('licenses/$file.txt'));
  }
}
