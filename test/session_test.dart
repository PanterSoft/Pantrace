// The session without any widget: the rules about buses that used to live in
// the window code.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pantrace/src/can.dart';
import 'package:pantrace/src/log/log.dart';
import 'package:pantrace/src/registry.dart';
import 'package:pantrace/src/session.dart';
import 'package:pantrace/src/settings.dart';
import 'package:pantrace/src/trace.dart';

class _Bus implements CanBus {
  final _frames = StreamController<CanFrame>.broadcast();
  final _status = StreamController<String>.broadcast();
  Completer<void>? opening;
  bool failSend = false;
  final sent = <CanFrame>[];
  @override
  bool isOpen = false;
  @override
  Stream<CanFrame> get frames => _frames.stream;
  @override
  Stream<String> get status => _status.stream;
  @override
  Future<void> open(String address, int bitrate, {int? dataBitrate}) async {
    await opening?.future;
    isOpen = true;
  }

  @override
  Future<void> close() async => isOpen = false;
  @override
  Future<void> send(CanFrame frame) async {
    if (failSend) throw CanBusException('tx queue full');
    sent.add(frame);
  }
}

class _Backend extends CanBackend {
  final buses = <_Bus>[];
  List<CanDevice> found = const [CanDevice('stub', 'a', 'Stub A'), CanDevice('stub', 'b', 'Stub B')];
  Completer<void>? opening;
  @override
  String get id => 'stub';
  @override
  String get name => 'Stub';
  @override
  bool get available => true;
  @override
  bool get supportsFd => false;
  @override
  Future<List<CanDevice>> discover() async => found;
  @override
  CanBus create() {
    final b = _Bus()..opening = opening;
    buses.add(b);
    return b;
  }
}

void main() {
  late _Backend stub;
  late Session session;
  late List<String> problems;
  setUp(() async {
    backends.insert(0, stub = _Backend());
    problems = [];
    session = Session(onProblem: problems.add);
    await session.refreshDevices();
  });
  tearDown(() => backends.remove(stub));

  test('one adapter cannot be two buses', () async {
    await session.connect(0);
    session.setDevice(1, session.channels[0].device);
    await session.connect(1);
    expect(problems.single, contains('already in use'));
    expect(session.channels[1].connected, isFalse);
    session.dispose();
  });

  test('an adapter that goes away frees its channel and says so', () async {
    await session.connect(0);
    expect(session.anyConnected, isTrue);
    var changes = 0;
    session.addListener(() => changes++);
    stub.buses.single
      ..isOpen = false
      .._status.add('device removed');
    await pumpEventQueue();
    expect(session.anyConnected, isFalse);
    expect(changes, 1);
    expect(session.model.statusLog.last, endsWith('CAN1: device removed'));
    session.dispose();
  });

  test('two channels cannot open one adapter at the same moment', () async {
    session.setDevice(1, session.channels[0].device);
    stub.opening = Completer();
    final first = session.connect(0), second = session.connect(1);
    stub.opening!.complete();
    await Future.wait([first, second]);
    expect(problems.single, contains('already in use'));
    expect(stub.buses.length, 1);
    session.dispose();
  });

  test('a scan leaves a connected channel alone', () async {
    // An adapter in use does not answer the probe, so the scan misses it.
    await session.connect(0);
    stub.found = const [CanDevice('stub', 'b', 'Stub B')];
    await session.refreshDevices();
    expect(session.channels[0].device!.address, 'a');
    expect(session.devices, contains(session.channels[0].device)); // still in the list
    session.dispose();
  });

  group('sharing', () {
    Future<Socket> client() async {
      final line = session.model.statusLog.last;
      final port = int.parse(RegExp(r'127\.0\.0\.1:(\d+)').firstMatch(line)!.group(1)!);
      return Socket.connect(InternetAddress.loopbackIPv4, port);
    }

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('ends for clients that are still connected', () async {
      await session.connect(0);
      await session.setShared(0, true);
      final c = await client();
      var closed = false;
      c.listen((_) {}, onDone: () => closed = true, onError: (_) => closed = true);
      c.write('t1231AA\r');
      await until(() => stub.buses.single.sent.isNotEmpty);
      expect(stub.buses.single.sent.length, 1);

      await session.setShared(0, false);
      await until(() => closed);
      expect(closed, isTrue);
      try {
        c.write('t1231BB\r');
        await c.flush();
      } catch (_) {
        // The socket is gone, which is the point.
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(stub.buses.single.sent.length, 1);
      c.destroy();
      session.dispose();
    });

    test('a client frame the bus refused is not in the trace', () async {
      await session.connect(0);
      await session.setShared(0, true);
      stub.buses.single.failSend = true;
      final c = await client();
      c.write('t1231AA\r');
      await until(() => session.model.statusLog.last.contains('tx queue full'));
      expect(session.model.statusLog.last, contains('tx queue full'));
      expect(session.model.totalFrames, 0);
      c.destroy();
      session.dispose();
    });

    test('stops with the adapter, and so do its cyclic frames', () async {
      await session.connect(0);
      await session.setShared(0, true);
      session.tx.add(0, CanFrame(id: 1, data: Uint8List(1)), const Duration(seconds: 9));
      stub.buses.single
        ..isOpen = false
        .._status.add('device removed');
      await until(() => session.channels[0].share == null);
      expect(session.channels[0].share, isNull);
      expect(session.tx.running, 0);
      // Sharing after a reconnect serves the new connection.
      await session.connect(0);
      await session.setShared(0, true);
      final c = await client();
      c.write('t1231AA\r');
      await until(() => stub.buses.last.sent.isNotEmpty);
      expect(stub.buses.last.sent.length, 1);
      c.destroy();
      session.dispose();
    });
  });

  test('a big log says that only its end is on screen', () {
    final t = DateTime(2026);
    final n = TraceModel.liveCapacity + 5;
    session.openLog('big.blf', DecodedLog([
      for (var i = 0; i < n; i++)
        CanFrame(id: 1, data: Uint8List(0), timestamp: t.add(Duration(milliseconds: i))),
    ]));
    expect(session.model.statusLog.last, contains('loaded $n frames'));
    expect(session.model.statusLog.last, contains('the live view holds the last 20000'));
    session.dispose();
  });

  test('opening a log replaces the trace, unless a bus is feeding it', () async {
    DecodedLog log(int year, int id) => DecodedLog(
        [CanFrame(id: id, data: Uint8List(0), timestamp: DateTime(year))]);
    session.openLog('new.blf', log(2026, 1));
    session.openLog('old.blf', log(2020, 2));
    expect(session.model.groupedRows.map((r) => r.id), [2]);
    // Times count from the first frame of the log on screen.
    expect(session.model.measurementStart, DateTime(2020));

    await session.connect(0);
    session.openLog('new.blf', log(2026, 1));
    expect(session.model.groupedRows.map((r) => r.id), unorderedEquals([1, 2]));
    session.dispose();
  });

  test('a bus that opens after the window closed is closed again', () async {
    stub.opening = Completer();
    final connecting = session.connect(0);
    session.dispose();
    stub.opening!.complete();
    await connecting;
    expect(stub.buses.single.isOpen, isFalse);
  });

  test('a broken DBC leaves the loaded one in place', () {
    session.loadDbc(0, 'demo.dbc', File('example/demo.dbc').readAsBytesSync());
    expect(() => session.loadDbc(0, 'bad.dbc', utf8.encode('BO_ 291 X: 8 ECU\n SG_ broken\n')),
        throwsA(anything));
    expect(session.model.dbcPaths[0], 'demo.dbc');
    session.dispose();
  });

  test('a DBC saved by a Windows tool keeps its units', () {
    // Latin-1, as Vector's editors write it: the degree sign is one byte.
    session.loadDbc(0, 'win.dbc',
        latin1.encode('BO_ 1 M: 8 E\n SG_ T : 0|8@1+ (1,0) [0|0] "\u00b0C" X\n'));
    expect(session.model.dbcs[0]!.lookup(1, false)!.signals.single.unit, '\u00b0C');
    session.dispose();
  });

  group('remembered setup', () {
    late Directory dir;
    late File file;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('pantrace_settings');
      file = File('${dir.path}/sub/settings.json');
      settingsFile = () => file;
    });
    tearDown(() {
      settingsFile = () => null;
      dir.deleteSync(recursive: true);
    });

    Future<Session> restart() async {
      session.dispose();
      session = Session(onProblem: problems.add)..restore();
      await session.refreshDevices();
      return session;
    }

    test('interface, bitrate, DBC and CAN2 come back, but nothing connects', () async {
      const dbc = 'example/demo.dbc';
      session.showChannels(2);
      session.setDevice(0, session.devices[1]);
      session.setBitrate(0, 250000);
      session.loadDbc(0, 'demo.dbc', File(dbc).readAsBytesSync(), file: dbc);
      final s = await restart();
      expect(s.visibleChannels, 2);
      expect(s.channels[0].device!.address, 'b');
      expect(s.channels[0].bitrate, 250000);
      expect(s.model.dbcPaths[0], 'demo.dbc');
      expect(s.anyConnected, isFalse);

      // Unloaded and hidden stays that way.
      s.unloadDbc(0);
      s.showChannels(1);
      await restart();
      expect(session.model.dbcs[0], isNull);
      expect(session.visibleChannels, 1);
      session.dispose();
    });

    test('an unplugged choice is replaced for now, and back when plugged in', () async {
      session.setDevice(0, session.devices[1]);
      backends.remove(stub);
      await restart();
      expect(session.channels[0].device?.backend, isNot('stub'));
      session.setBitrate(0, 125000); // saving now must not forget the choice
      await restart();
      backends.insert(0, stub);
      await session.refreshDevices();
      expect(session.channels[0].device!.address, 'b');
      session.dispose();
    });

    test('a DBC that moved is reported and does not stop the start', () async {
      final copy = File('example/demo.dbc').copySync('${dir.path}/gone.dbc');
      session.loadDbc(0, 'gone.dbc', copy.readAsBytesSync(), file: copy.path);
      copy.deleteSync();
      await restart();
      expect(session.model.dbcs[0], isNull);
      expect(session.model.statusLog.join(), contains('gone.dbc not loaded again'));
      session.dispose();
    });

    test('a damaged or foreign file means defaults', () async {
      file.parent.createSync(recursive: true);
      for (final text in ['{"chan', '[]', '{"channels": 3, "visibleChannels": 99}',
          '{"channels": [{"bitrate": 123, "dataBitrate": "x", "dbc": 5, "backend": 1}]}']) {
        file.writeAsStringSync(text);
        await restart();
        expect(session.channels[0].bitrate, 500000, reason: text);
        expect(session.visibleChannels, inInclusiveRange(1, 2), reason: text);
      }
      session.dispose();
    });

    test('lives in each platform\'s config folder', () {
      String? at(String os, Map<String, String> env) => defaultSettingsFile(os, env)?.path;
      expect(at('macos', {'HOME': '/u'}), '/u/Library/Application Support/Pantrace/settings.json');
      expect(at('linux', {'HOME': '/u'}), '/u/.config/Pantrace/settings.json');
      expect(at('linux', {'HOME': '/u', 'XDG_CONFIG_HOME': '/c'}), '/c/Pantrace/settings.json');
      expect(at('windows', {'APPDATA': r'C:\A'}), r'C:\A/Pantrace/settings.json');
      expect(at('linux', {}), isNull);
    });
  });
}
