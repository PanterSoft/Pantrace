// The session without any widget: the rules about buses that used to live in
// the window code.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pantrace/src/can.dart';
import 'package:pantrace/src/registry.dart';
import 'package:pantrace/src/session.dart';

class _Bus implements CanBus {
  final _frames = StreamController<CanFrame>.broadcast();
  final _status = StreamController<String>.broadcast();
  Completer<void>? opening;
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
  Future<void> send(CanFrame frame) async {}
}

class _Backend extends CanBackend {
  final buses = <_Bus>[];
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
  Future<List<CanDevice>> discover() async =>
      const [CanDevice('stub', 'a', 'Stub A'), CanDevice('stub', 'b', 'Stub B')];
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
}
