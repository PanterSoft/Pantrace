// DBC (Vector CANdb) parser and signal decoder. Pure Dart, fully unit-tested.
import 'dart:math' as math;
import 'dart:typed_data';

enum ByteOrder { motorola, intel } // @0 = motorola/big, @1 = intel/little

class DbcSignal {
  final String name;
  final int startBit;
  final int length;
  final ByteOrder byteOrder;
  final bool signed;
  final double factor;
  final double offset;
  final double min;
  final double max;
  final String unit;
  final List<String> receivers;

  /// null = not multiplexed, -1 = this signal IS the multiplexor ('M'),
  /// >=0 = only present when the multiplexor equals this value, e.g. 'm3').
  final int? multiplexValue;

  /// Extended multiplexing ('m3M'): only on some pages, and itself the
  /// selector of further signals.
  final bool nestedMultiplexor;

  /// From SG_MUL_VAL_: the selector this signal depends on (null: the
  /// message's 'M') and the selector values it is present for.
  DbcSignal? multiplexedBy;
  List<(int, int)>? multiplexRanges;

  /// From SIG_VALTYPE_: the bits are an IEEE float (32) or double (64).
  bool isFloat = false;

  /// Value table from VAL_, e.g. {0: 'Off', 1: 'On'}.
  final Map<int, String> valueTable;

  String comment;

  DbcSignal({
    required this.name,
    required this.startBit,
    required this.length,
    required this.byteOrder,
    required this.signed,
    required this.factor,
    required this.offset,
    required this.min,
    required this.max,
    required this.unit,
    required this.receivers,
    this.multiplexValue,
    this.nestedMultiplexor = false,
    Map<int, String>? valueTable,
    this.comment = '',
  }) : valueTable = valueTable ?? {};

  /// True when a payload of [bytes] bytes holds every bit of this signal. A
  /// shorter frame does not carry it, so there is no value to show.
  bool fits(int bytes) {
    // Motorola counts down within a byte; make that a running position.
    final first = byteOrder == ByteOrder.intel ? startBit : (startBit & ~7) + 7 - (startBit & 7);
    return (first + length - 1) >> 3 < bytes;
  }

  /// Pull this signal's raw integer out of [data].
  ///
  /// Bit numbering follows the DBC convention: bit i lives in byte i~/8 at
  /// position i%8, where position 0 is the byte's LSB.
  int rawFrom(Uint8List data) {
    var raw = 0;
    if (byteOrder == ByteOrder.intel) {
      for (var i = 0; i < length; i++) {
        final bit = startBit + i;
        final byte = bit >> 3;
        if (byte >= data.length) break;
        raw |= ((data[byte] >> (bit & 7)) & 1) << i;
      }
    } else {
      // Motorola: start at the MSB and walk down through the sawtooth layout,
      // hopping to bit 7 of the next byte each time we fall off a byte.
      var bit = startBit;
      for (var i = 0; i < length; i++) {
        final byte = bit >> 3;
        if (byte >= data.length) {
          raw <<= 1;
        } else {
          raw = (raw << 1) | ((data[byte] >> (bit & 7)) & 1);
        }
        if ((bit & 7) == 0) {
          bit += 15;
        } else {
          bit -= 1;
        }
      }
    }
    if (signed && length < 64 && (raw & (1 << (length - 1))) != 0) {
      raw -= 1 << length;
    }
    return raw;
  }

  /// Write [raw] into [data] at this signal's bit positions (mirror of [rawFrom]).
  void rawInto(Uint8List data, int raw) {
    if (byteOrder == ByteOrder.intel) {
      for (var i = 0; i < length; i++) {
        final bit = startBit + i;
        final byte = bit >> 3;
        if (byte >= data.length) break;
        final mask = 1 << (bit & 7);
        data[byte] = ((raw >> i) & 1) != 0 ? data[byte] | mask : data[byte] & ~mask;
      }
    } else {
      var bit = startBit;
      for (var i = 0; i < length; i++) {
        final byte = bit >> 3;
        if (byte < data.length) {
          final mask = 1 << (bit & 7);
          final v = (raw >> (length - 1 - i)) & 1;
          data[byte] = v != 0 ? data[byte] | mask : data[byte] & ~mask;
        }
        if ((bit & 7) == 0) {
          bit += 15;
        } else {
          bit -= 1;
        }
      }
    }
  }

  double decode(Uint8List data) => _physical(rawFrom(data));

  static const _two64 = 18446744073709551616.0;

  double _physical(int raw) {
    if (isFloat) {
      final b = ByteData(8)..setInt64(0, raw, Endian.little);
      return (length == 32 ? b.getFloat32(0, Endian.little) : b.getFloat64(0, Endian.little)) *
              factor + offset;
    }
    // Dart's int is signed: the top half of an unsigned 64-bit range is negative.
    return (raw < 0 && !signed ? raw + _two64 : raw.toDouble()) * factor + offset;
  }

  /// The physical values this signal can carry, lowest first.
  (double, double) get range {
    if (isFloat) return (double.negativeInfinity, double.infinity);
    final lo = signed ? -math.pow(2.0, length - 1) : 0.0;
    final hi = math.pow(2.0, signed ? length - 1 : length) - 1;
    final a = lo * factor + offset, b = hi * factor + offset;
    return a <= b ? (a, b) : (b, a);
  }

  /// The raw value for [physical]. Throws a [RangeError] when it does not fit:
  /// cut to the signal's length it would be a different value on the bus.
  int encodeRaw(double physical) {
    final scaled = (physical - offset) / factor;
    if (!scaled.isFinite) throw RangeError('$name cannot be $physical');
    if (isFloat) {
      final b = ByteData(8);
      if (length == 32) {
        b.setFloat32(0, scaled, Endian.little);
        return signed ? b.getInt32(0, Endian.little) : b.getUint32(0, Endian.little);
      }
      b.setFloat64(0, scaled, Endian.little);
      return b.getInt64(0, Endian.little);
    }
    final v = scaled.roundToDouble();
    final lo = signed ? -math.pow(2.0, length - 1) : 0;
    if (v < lo || v >= math.pow(2.0, signed ? length - 1 : length)) {
      throw RangeError('$name cannot be $physical');
    }
    return (length == 64 && !signed && v >= _two64 / 2 ? v - _two64 : v).toInt();
  }

  /// Decimals a value needs so that one raw step is visible: at least three,
  /// none when factor and offset are whole numbers.
  late final int decimals = () {
    int places(double x) {
      final m = RegExp(r'^-?\d+(?:\.(\d+))?(?:e([+-]\d+))?$').firstMatch('$x')!;
      final digits = m[1] == null || m[1] == '0' ? 0 : m[1]!.length;
      return digits - int.parse(m[2] ?? '0');
    }

    final n = math.max(places(factor), places(offset));
    return n <= 0 ? 0 : n.clamp(3, 10);
  }();

  /// [v] with the digits that mean something, without trailing zeros.
  String number(double v) {
    if (!v.isFinite) return '$v';
    final r = double.parse(isFloat
        ? v.toStringAsPrecision(length == 32 ? 7 : 15)
        : v.toStringAsFixed(decimals));
    return r == r.roundToDouble() && r.abs() < 1e15 ? '${r.toInt()}' : '$r';
  }

  /// Human-readable value: value-table name if one matches, else scaled number.
  String format(Uint8List data) {
    if (!fits(data.length)) return '—';
    final raw = rawFrom(data);
    final named = valueTable[raw];
    if (named != null) return '$named ($raw)';
    final phys = _physical(raw);
    final text = isFloat ? number(phys) : phys.toStringAsFixed(decimals);
    return unit.isEmpty ? text : '$text $unit';
  }
}

class DbcMessage {
  final int id;
  final bool extended;
  final String name;
  final int length;
  final String sender;
  final List<DbcSignal> signals;
  String comment;

  /// Sent as CAN FD: the VFrameFormat attribute says so, or it is longer than
  /// a classic frame can carry.
  bool get fd => fdFormat || length > 8;
  bool fdFormat = false;

  DbcMessage({
    required this.id,
    required this.extended,
    required this.name,
    required this.length,
    required this.sender,
    required this.signals,
    this.comment = '',
  });

  DbcSignal? get multiplexor =>
      signals.where((s) => s.multiplexValue == -1).firstOrNull;

  /// Signals actually present in this particular frame, resolving multiplexing.
  List<DbcSignal> signalsFor(Uint8List data) => signals.any((s) => (s.multiplexValue ?? -1) >= 0)
      ? signals.where((s) => selects(s, data)).toList()
      : signals;

  /// Whether the selector values in [data] put [s] into this frame.
  bool selects(DbcSignal s, Uint8List data, [int depth = 0]) {
    final page = s.multiplexValue;
    if (page == null || page == -1) return true;
    final by = s.multiplexedBy ?? multiplexor;
    if (by == null) return true;
    // A selector can sit on a page itself; the limit is for circular files.
    if (depth > signals.length || !selects(by, data, depth + 1)) return false;
    final value = by.rawFrom(data);
    return (s.multiplexRanges ?? [(page, page)]).any((r) => value >= r.$1 && value <= r.$2);
  }
}

class DbcDatabase {
  final Map<int, DbcMessage> messages; // keyed by the composite key below
  final List<String> nodes;

  DbcDatabase(this.messages, this.nodes);

  /// DBC stores the extended flag in bit 31 of the message id; we keep the two
  /// apart in [DbcMessage] but still need one lookup key.
  static int key(int id, bool extended) => extended ? (id | 0x80000000) : id;

  DbcMessage? lookup(int id, bool extended) {
    return messages[key(id, extended)] ??
        // Some tools emit standard ids without the flag even for 29-bit frames.
        messages[key(id, !extended)];
  }

  int get messageCount => messages.length;
  int get signalCount =>
      messages.values.fold(0, (sum, m) => sum + m.signals.length);
}

class DbcParseException implements Exception {
  final String message;
  final int line;
  DbcParseException(this.message, this.line);
  @override
  String toString() => 'DBC parse error on line $line: $message';
}

final _boRe = RegExp(r'^BO_\s+(\d+)\s+([A-Za-z0-9_]+)\s*:\s*(\d+)\s+([A-Za-z0-9_]+)');
final _sgRe = RegExp(
  r'^SG_\s+([A-Za-z0-9_]+)\s*(M|m\d+M?)?\s*:\s*'
  r'(\d+)\|(\d+)@([01])([+-])\s*'
  r'\(([^,]+),([^)]+)\)\s*'
  r'\[([^|]*)\|([^\]]*)\]\s*'
  r'"([^"]*)"\s*(.*)$',
);
final _frameFormatRe = RegExp(r'^BA_\s+"VFrameFormat"\s+BO_\s+(\d+)\s+(\d+)\s*;');
final _mulValRe = RegExp(r'^SG_MUL_VAL_\s+(\d+)\s+([A-Za-z0-9_]+)\s+([A-Za-z0-9_]+)\s+(.*);');
final _rangeRe = RegExp(r'(\d+)\s*-\s*(\d+)');
final _valTypeRe = RegExp(r'^SIG_VALTYPE_\s+(\d+)\s+([A-Za-z0-9_]+)\s*:?\s*([0-3])\s*;');
final _valRe = RegExp(r'^VAL_\s+(\d+)\s+([A-Za-z0-9_]+)\s+(.*);');
final _valPairRe = RegExp(r'(-?\d+)\s+"([^"]*)"');
final _cmMsgRe = RegExp(r'^CM_\s+BO_\s+(\d+)\s+"(.*)"\s*;', dotAll: true);
final _cmSigRe = RegExp(r'^CM_\s+SG_\s+(\d+)\s+([A-Za-z0-9_]+)\s+"(.*)"\s*;', dotAll: true);
final _buRe = RegExp(r'^BU_\s*:\s*(.*)$');

/// Parse DBC source text. Unknown sections are skipped rather than fatal —
/// real-world DBCs carry plenty of tool-specific noise we don't need.
DbcDatabase parseDbc(String source) {
  final messages = <int, DbcMessage>{};
  var nodes = <String>[];
  // Signal lookup by (rawId, signalName) so VAL_/CM_ can attach afterwards.
  final byRawId = <int, DbcMessage>{};
  DbcSignal? signal(String rawId, String name) =>
      byRawId[int.parse(rawId)]?.signals.where((s) => s.name == name).firstOrNull;

  final lines = source.split(RegExp(r'\r?\n'));
  DbcMessage? current;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line.isEmpty) continue;

    if (line.startsWith('BO_ ')) {
      final m = _boRe.firstMatch(line);
      if (m == null) throw DbcParseException('malformed BO_: $line', i + 1);
      // CANdb++ parks signals without a message under this name.
      if (m.group(2) == 'VECTOR__INDEPENDENT_SIG_MSG') {
        current = null;
        continue;
      }
      final rawId = int.parse(m.group(1)!);
      final extended = (rawId & 0x80000000) != 0;
      final msg = DbcMessage(
        id: rawId & 0x1FFFFFFF,
        extended: extended,
        name: m.group(2)!,
        length: int.parse(m.group(3)!),
        sender: m.group(4)!,
        signals: [],
      );
      messages[DbcDatabase.key(msg.id, extended)] = msg;
      byRawId[rawId] = msg;
      current = msg;
      continue;
    }

    if (line.startsWith('SG_ ')) {
      if (current == null) continue; // orphan signal, ignore
      final m = _sgRe.firstMatch(line);
      if (m == null) throw DbcParseException('malformed SG_: $line', i + 1);
      final muxTag = m.group(2);
      int? mux;
      if (muxTag == 'M') {
        mux = -1;
      } else if (muxTag != null && muxTag.startsWith('m')) {
        mux = int.parse(muxTag.substring(1).replaceAll('M', ''));
      }
      current.signals.add(DbcSignal(
        name: m.group(1)!,
        startBit: int.parse(m.group(3)!),
        length: int.parse(m.group(4)!),
        byteOrder: m.group(5) == '1' ? ByteOrder.intel : ByteOrder.motorola,
        signed: m.group(6) == '-',
        factor: double.parse(m.group(7)!.trim()),
        offset: double.parse(m.group(8)!.trim()),
        min: double.tryParse(m.group(9)!.trim()) ?? 0,
        max: double.tryParse(m.group(10)!.trim()) ?? 0,
        unit: m.group(11)!,
        receivers: m.group(12)!.trim().split(RegExp(r'[,\s]+')).where((s) => s.isNotEmpty).toList(),
        multiplexValue: mux,
        nestedMultiplexor: muxTag != null && muxTag.length > 1 && muxTag.endsWith('M'),
      ));
      continue;
    }

    if (line.startsWith('BU_')) {
      final m = _buRe.firstMatch(line);
      if (m != null) {
        nodes = m.group(1)!.trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
      }
      current = null;
      continue;
    }

    if (line.startsWith('VAL_ ')) {
      final m = _valRe.firstMatch(line);
      if (m == null) continue;
      final sig = signal(m.group(1)!, m.group(2)!);
      if (sig == null) continue;
      for (final p in _valPairRe.allMatches(m.group(3)!)) {
        sig.valueTable[int.parse(p.group(1)!)] = p.group(2)!;
      }
      continue;
    }

    if (line.startsWith('SG_MUL_VAL_ ')) {
      final m = _mulValRe.firstMatch(line);
      if (m == null) continue;
      final sig = signal(m.group(1)!, m.group(2)!);
      final by = signal(m.group(1)!, m.group(3)!);
      if (sig == null || by == null) continue;
      sig
        ..multiplexedBy = by
        ..multiplexRanges = [
          for (final r in _rangeRe.allMatches(m.group(4)!))
            (int.parse(r.group(1)!), int.parse(r.group(2)!)),
        ];
      continue;
    }

    if (line.startsWith('SIG_VALTYPE_ ')) {
      // 0 = integer, 1 = 32-bit IEEE float, 2 = 64-bit IEEE double.
      final m = _valTypeRe.firstMatch(line);
      final sig = m == null ? null : signal(m.group(1)!, m.group(2)!);
      if (sig != null) {
        sig.isFloat = switch (m!.group(3)) { '1' => sig.length == 32, '2' => sig.length == 64, _ => false };
      }
      continue;
    }

    if (line.startsWith('CM_ ')) {
      // Comments may wrap across lines; gather until the terminating semicolon.
      var block = line;
      var j = i;
      while (!block.trimRight().endsWith(';') && j + 1 < lines.length) {
        j++;
        block += '\n${lines[j]}';
      }
      i = j;
      final ms = _cmSigRe.firstMatch(block);
      if (ms != null) {
        signal(ms.group(1)!, ms.group(2)!)?.comment = ms.group(3)!;
        continue;
      }
      final mm = _cmMsgRe.firstMatch(block);
      if (mm != null) {
        byRawId[int.parse(mm.group(1)!)]?.comment = mm.group(2)!;
      }
      continue;
    }

    // VFrameFormat 14 / 15 is StandardCAN_FD / ExtendedCAN_FD.
    final fdm = _frameFormatRe.firstMatch(line);
    if (fdm != null) {
      final v = int.parse(fdm.group(2)!);
      byRawId[int.parse(fdm.group(1)!)]?.fdFormat = v == 14 || v == 15;
      continue;
    }

    // BO_TX_BU_, other BA_, NS_, etc. — not needed for tracing.
    if (line.startsWith('BO_') || line.startsWith('SG_')) continue;
  }

  return DbcDatabase(messages, nodes);
}

extension<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
