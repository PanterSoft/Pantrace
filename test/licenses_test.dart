import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pantrace/main.dart' as app;

void main() {
  testWidgets('the license page is in the overflow menu', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 800));
    await tester.pumpWidget(const app.PantraceApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Licenses'));
    await tester.pumpAndSettle();
    expect(find.byType(LicensePage), findsOneWidget);
  });

  testWidgets('libserialport: notice, LGPL and GPL are registered', (tester) async {
    app.main();
    final texts = (await tester.runAsync(() => LicenseRegistry.licenses
            .where((l) => l.packages.contains('libserialport'))
            .map((l) => l.paragraphs.map((p) => p.text).join('\n'))
            .toList()))!
        .join('\n');
    expect(texts, contains('Martin Ling'));
    expect(texts, contains('libserialport-0.1.1.tar.gz'));
    expect(texts, contains('supplemented by the additional permissions')); // LGPL
    expect(texts, contains('TERMS AND CONDITIONS')); // GPL
  });

  test('the notice names the versions that ship', () {
    final notice = File('licenses/libserialport.txt').readAsStringSync();
    final lock = File('pubspec.lock').readAsStringSync().replaceAll('\r', '');
    String version(String package) =>
        RegExp('^  $package:\\n(?:    .*\\n)*?    version: "([^"]+)"', multiLine: true)
            .firstMatch(lock)!
            .group(1)!;
    for (final p in ['flutter_libserialport', 'libserialport']) {
      expect(notice, contains('/packages/$p/versions/${version(p)}.tar.gz'));
    }
    final native = RegExp(r'^  - libserialport \((.+)\)', multiLine: true)
        .firstMatch(File('macos/Podfile.lock').readAsStringSync())!
        .group(1);
    expect(notice, contains('libserialport-$native.tar.gz'));
  });
}
