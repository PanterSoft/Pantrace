// Pantrace's flat CSV: one row per frame, spreadsheet-friendly.
//
//   timestamp,channel,direction,id,extended,dlc,data,flags
//   2026-09-26T09:30:00.123456,1,rx,123,false,3,010203,
//   2026-09-26T09:30:00.150000,1,rx,300,false,12,00112233445566778899AABB,FD BRS
//   2026-09-26T09:30:00.200000,1,error,,,,"bus off"
//
// dlc is the payload length in bytes. flags lists RTR, FD, BRS and ESI.
//
// Also read: the CSV of CSS Electronics' CANsub (webCAN, python-can-cansub)
// and CANedge (mdf2csv), semicolon-separated with epoch seconds:
//
//   TimestampEpoch;BusChannel;ID;IDE;DLC;DataLength;Dir;EDL;BRS;ESI;RTR;DataBytes
//   1767225600.000100;1;110;0;8;8;0;0;0;0;0;0102030405060708
import 'dart:convert';
import 'dart:typed_data';

import '../can.dart';
import 'log.dart';

const csvHeader = 'timestamp,channel,direction,id,extended,dlc,data,flags';

class CsvWriter extends LogWriter {
  CsvWriter(super.sink, super.start) {
    sink.add(utf8.encode('$csvHeader\n'));
  }

  @override
  void writeFrame(CanFrame f) {
    final t = f.timestamp.toIso8601String();
    final line = f.isError
        ? '$t,${f.channel + 1},error,,,,"${f.error!.replaceAll('"', '""')}"'
        : '$t,${f.channel + 1},${f.direction.name},${f.idHex},${f.extended},'
            '${f.data.length},${f.dataHex.replaceAll(' ', '')},'
            '${[if (f.rtr) 'RTR', if (f.fd) f.fdLabel].join(' ')}';
    sink.add(utf8.encode('$line\n'));
  }
}

DecodedLog readCsv(Uint8List bytes) {
  final lines = const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true));
  if (lines.isNotEmpty && lines.first.startsWith('TimestampEpoch;')) return _readEpochCsv(lines);
  final frames = <CanFrame>[];
  var skipped = 0;
  for (final line in lines) {
    if (line.isEmpty || line.startsWith('timestamp,')) continue;
    final c = line.split(',');
    if (c.length < 7) {
      skipped++;
      continue;
    }
    final t = DateTime.tryParse(c[0]);
    final ch = int.tryParse(c[1]);
    if (t == null || ch == null) {
      skipped++;
      continue;
    }
    if (c[2] == 'error') {
      var msg = c.sublist(6).join(',');
      if (msg.startsWith('"') && msg.endsWith('"') && msg.length >= 2) {
        msg = msg.substring(1, msg.length - 1).replaceAll('""', '"');
      }
      frames.add(CanFrame.error(msg, timestamp: t, channel: ch - 1));
      continue;
    }
    final id = int.tryParse(c[3], radix: 16);
    final flags = c.length > 7 ? c[7].trim().split(' ') : const <String>[];
    final fd = flags.contains('FD');
    final hex = c[6].trim();
    if (id == null || hex.length.isOdd || hex.length > (fd ? 128 : 16) ||
        !RegExp(r'^[0-9A-Fa-f]*$').hasMatch(hex)) {
      skipped++;
      continue;
    }
    frames.add(CanFrame(
      id: id,
      extended: c[4] == 'true',
      rtr: flags.contains('RTR'),
      fd: fd,
      brs: flags.contains('BRS'),
      esi: flags.contains('ESI'),
      data: _bytes(hex),
      timestamp: t,
      direction: c[2] == 'tx' ? FrameDirection.tx : FrameDirection.rx,
      channel: ch - 1,
    ));
  }
  return DecodedLog(frames, skipped);
}

Uint8List _bytes(String hex) {
  final data = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < data.length; i++) {
    data[i] = int.parse(hex.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return data;
}

/// The CANsub / CANedge CSV, columns found by name.
DecodedLog _readEpochCsv(List<String> lines) {
  final col = {for (final (i, name) in lines.first.split(';').indexed) name.trim(): i};
  final frames = <CanFrame>[];
  var skipped = 0;
  for (final line in lines.skip(1)) {
    if (line.isEmpty) continue;
    final c = line.split(';');
    String at(String name) {
      final i = col[name];
      return i != null && i < c.length ? c[i].trim() : '';
    }

    // Epoch seconds with up to 6 decimals, parsed exactly.
    final t = RegExp(r'^(\d+)(?:\.(\d{1,6})\d*)?$').firstMatch(at('TimestampEpoch'));
    final ch = int.tryParse(at('BusChannel'));
    final id = int.tryParse(at('ID'), radix: 16);
    final fd = at('EDL') == '1';
    final rtr = at('RTR') == '1';
    final hex = at('DataBytes');
    if (t == null || ch == null || id == null || hex.length.isOdd ||
        hex.length > (fd ? 128 : 16) || !RegExp(r'^[0-9A-Fa-f]*$').hasMatch(hex)) {
      skipped++;
      continue;
    }
    frames.add(CanFrame(
      id: id,
      extended: at('IDE') == '1',
      rtr: rtr,
      fd: fd,
      brs: fd && at('BRS') == '1',
      esi: fd && at('ESI') == '1',
      // A remote frame has no payload, only the length it asks for.
      data: rtr ? Uint8List((int.tryParse(at('DLC')) ?? 0).clamp(0, 8)) : _bytes(hex),
      timestamp: DateTime.fromMicrosecondsSinceEpoch(
          int.parse(t[1]!) * 1000000 + int.parse((t[2] ?? '').padRight(6, '0'))),
      direction: at('Dir') == '1' ? FrameDirection.tx : FrameDirection.rx,
      channel: ch - 1,
    ));
  }
  return DecodedLog(frames, skipped);
}
