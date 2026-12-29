import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pantrace/main.dart';
import 'package:pantrace/src/licenses.dart';

void main() {
  testWidgets('the license page is in the overflow menu', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 800));
    await tester.pumpWidget(const PantraceApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Licenses'));
    await tester.pumpAndSettle();
    expect(find.byType(LicensePage), findsOneWidget);
  });

  testWidgets('libserialport: notice, LGPL and GPL are registered', (tester) async {
    registerLicenses();
    final texts = (await tester.runAsync(() => LicenseRegistry.licenses
            .where((l) => l.packages.contains('libserialport'))
            .map((l) => l.paragraphs.map((p) => p.text).join('\n'))
            .toList()))!
        .join('\n');
    expect(texts, contains('Martin Ling'));
    expect(texts, contains('libserialport-0.1.1.tar.gz'));
    expect(texts, contains('GNU LESSER GENERAL PUBLIC LICENSE'));
    expect(texts, contains('TERMS AND CONDITIONS'));
  });

  test('the notice names the versions that ship', () {
    final notice = File('licenses/libserialport.txt').readAsStringSync();
    final lock = File('pubspec.lock').readAsStringSync();
    String version(String package) =>
        RegExp('^  $package:\\n(?:    .*\\n)*?    version: "([^"]+)"', multiLine: true)
            .firstMatch(lock)!
            .group(1)!;
    for (final p in ['flutter_libserialport', 'libserialport']) {
      expect(notice, contains('/packages/$p/versions/${version(p)}.tar.gz'));
    }
  });
}
