// Trace buffer and statistics.
//
// The hot path is [add], which is called once per received frame — at 1 Mbit
// that can be several thousand times a second. It does bookkeeping only; the
// UI is told to repaint on a fixed 20 Hz timer instead of per frame, because
// rebuilding a table per frame is what makes naive tracers unusable under load.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'can.dart';
import 'dbc.dart';
import 'log/csv.dart';
import 'log/log.dart';
import 'signals.dart';

/// One row of the grouped ("fixed position") view: the latest state of an id.
class TraceRow {
  final int id;
  final bool extended;
  final int channel;

  /// A remote frame: a request for the message, so it gets a row of its own
  /// instead of blanking the one with the data.
  final bool rtr;
  int count = 0;
  Uint8List data;
  FrameDirection direction;
  DateTime lastSeen;
  DateTime? prevSeen;

  /// The last frame's CAN FD flags.
  bool fd = false;
  bool brs = false;

  /// Bytes that differed between the last two frames — drives change highlighting.
  int changedMask = 0;

  TraceRow(this.id, this.extended, this.channel, this.data, this.lastSeen,
      this.direction, {this.rtr = false});

  /// Mean interval over the last two occurrences, in milliseconds.
  double? get periodMs {
    final p = prevSeen;
    if (p == null) return null;
    return lastSeen.difference(p).inMicroseconds / 1000.0;
  }

  /// Unique per (channel, id, extended, rtr); the same id on two buses is two
  /// rows.
  int get key => rowKey(channel, id, extended, rtr);

  static int rowKey(int channel, int id, bool extended, bool rtr) =>
      (channel << 33) | (rtr ? 1 << 32 : 0) | DbcDatabase.key(id, extended);
}

enum TraceView { live, grouped, graphics }

/// How the live view shows time: wall clock, seconds since the measurement
/// started, or the gap to the previous frame — CANoe's trace time modes.
enum TimeMode { absolute, relative, delta }

/// Sortable columns of the grouped view.
enum TraceSort { channel, id, name, length, data, count, cycle }

class TraceModel extends ChangeNotifier {
  /// ponytail: two buses is what a gateway needs; the model is index-based so
  /// raising this is a constant, the toolbar is the part that would need work.
  static const channels = 2;

  /// ponytail: fixed-size ring of the most recent frames. A tracer that keeps
  /// every frame forever eventually eats all RAM; raise the cap or spill to
  /// disk if you need a long capture.
  static const liveCapacity = 20000;

  final _live = ListQueue<CanFrame>();
  final Map<int, TraceRow> _rows = {};
  Timer? _repaint;

  final dbcs = List<DbcDatabase?>.filled(channels, null);
  final dbcPaths = List<String?>.filled(channels, null);

  bool paused = false;
  TraceView view = TraceView.grouped;
  TimeMode timeMode = TimeMode.absolute;

  /// First frame since the last [clear]; the zero of [TimeMode.relative].
  DateTime? measurementStart;

  /// Signals plotted in the graphics view, sampled from every traced frame.
  final plot = SignalPlot();

  /// Set while frames are being logged to disk. Recording sees every frame,
  /// whatever the pause state or view filter.
  LogRecorder? recorder;
  final _sinceFlush = Stopwatch()..start();

  TraceSort sort = TraceSort.id;
  bool sortAscending = true;

  // Filters
  String idFilter = '';
  List<(int, int)> _idRanges = const [];

  // Statistics
  int totalFrames = 0;
  int errorFrames = 0;
  int _framesSinceTick = 0;

  /// Averaged over the last second, like the bus load: over one repaint a bus
  /// with ten frames a second would flicker between 0 and 20.
  double framesPerSecond = 0;

  /// What each tick of that second counted: its start, frames, bits per bus.
  final _ticks = ListQueue<(int, int, List<double>)>();
  final _clock = Stopwatch()..start();
  int _tickStart = 0;
  final _bitsSinceTick = List<double>.filled(channels, 0);
  final busLoadPercent = List<double>.filled(channels, 0);
  final bitrates = List<int>.filled(channels, 500000);

  /// Data-phase bitrate per channel when it runs CAN FD, null for classic.
  final dataBitrates = List<int?>.filled(channels, null);
  final List<String> statusLog = [];

  TraceModel() {
    _repaint = Timer.periodic(const Duration(milliseconds: 50), _tick);
  }

  void _tick(Timer _) {
    if (_sinceFlush.elapsedMilliseconds >= 1000) {
      _sinceFlush.reset();
      _record((r) => r.flush());
    }
    final now = _clock.elapsedMicroseconds;
    _ticks.addLast((_tickStart, _framesSinceTick, List.of(_bitsSinceTick)));
    while (_ticks.length > 20) {
      _ticks.removeFirst();
    }
    // At least the nominal time; more when the machine was too busy to tick.
    final seconds = math.max(_ticks.length * 0.05, (now - _ticks.first.$1) / 1e6);
    framesPerSecond = _ticks.fold(0, (n, t) => n + t.$2) / seconds;
    for (var c = 0; c < channels; c++) {
      final bits = _ticks.fold(0.0, (n, t) => n + t.$3[c]);
      final br = bitrates[c];
      busLoadPercent[c] = br == 0 ? 0 : (bits / seconds / br * 100).clamp(0, 100);
      _bitsSinceTick[c] = 0;
    }
    _framesSinceTick = 0;
    _tickStart = now;
    notifyListeners();
  }

  /// Nominal frame length on the wire, ignoring bit stuffing (which adds up to
  /// ~20% on pathological payloads). Good enough for a load indicator.
  static int frameBits(CanFrame f) {
    if (!f.fd) return (f.extended ? 67 : 47) + (f.rtr ? 0 : 8 * f.data.length);
    return fdArbitrationBits(f) + fdDataBits(f);
  }

  /// FD bits at the nominal rate: SOF, identifier, control bits up to BRS, and
  /// CRC delimiter, ACK, EOF and intermission after the data phase.
  static int fdArbitrationBits(CanFrame f) => f.extended ? 51 : 32;

  /// FD bits in the data phase: ESI, DLC, the padded payload, stuff count and
  /// the 17- or 21-bit CRC.
  static int fdDataBits(CanFrame f) {
    final n = fdPaddedLength(f.data.length);
    return 5 + 8 * n + 4 + (n > 16 ? 21 : 17);
  }

  /// The time [f] occupies the bus, in bit times of the nominal [bitrate]:
  /// with BRS the data phase runs [dataBitrate]/[bitrate] times faster.
  static double busBits(CanFrame f, int bitrate, int? dataBitrate) {
    if (!f.fd || !f.brs || dataBitrate == null || dataBitrate <= 0) {
      return frameBits(f).toDouble();
    }
    return fdArbitrationBits(f) + fdDataBits(f) * bitrate / dataBitrate;
  }

  /// Runs [action] on the running recording, if any.
  void _record(void Function(LogRecorder) action) {
    final r = recorder;
    if (r == null) return;
    try {
      action(r);
    } catch (e) {
      // Disk full, drive unplugged: stop logging, keep tracing. What did get
      // written is still worth a proper file end.
      recorder = null;
      r.stop().ignore();
      addStatus('recording to ${r.path} stopped: $e');
    }
  }

  void add(CanFrame frame) {
    _record((r) => r.write(frame));
    // Error frames carry no payload, so they are counted on their own and kept
    // out of the rate and bus-load figures and out of the grouped view.
    if (!frame.isError) {
      _framesSinceTick++;
      final ch = frame.channel;
      _bitsSinceTick[ch] += busBits(frame, bitrates[ch], dataBitrates[ch]);
    }
    if (paused) {
      // Still counted; only the views are frozen.
      if (frame.isError) {
        errorFrames++;
      } else {
        totalFrames++;
      }
      return;
    }
    _ingest(frame);
  }

  /// Loads frames read from a log file into the trace (CANoe's offline mode).
  /// They go into the views and counters, but not into the live rate, the bus
  /// load or a running recording. Frames on channels this trace does not have
  /// are dropped; returns how many.
  int addOffline(Iterable<CanFrame> frames) {
    var dropped = 0;
    for (final f in frames) {
      if (f.channel < 0 || f.channel >= channels) {
        dropped++;
        continue;
      }
      _ingest(f);
    }
    notifyListeners();
    return dropped;
  }

  void _ingest(CanFrame frame) {
    measurementStart ??= frame.timestamp;
    _live.addLast(frame);
    if (_live.length > liveCapacity) _live.removeFirst();
    if (frame.isError) {
      errorFrames++;
      return;
    }
    totalFrames++;
    plot.feed(frame, messageFor(frame.channel, frame.id, frame.extended));

    final key = TraceRow.rowKey(frame.channel, frame.id, frame.extended, frame.rtr);
    final existing = _rows[key];
    if (existing == null) {
      _rows[key] = TraceRow(frame.id, frame.extended, frame.channel, frame.data,
          frame.timestamp, frame.direction, rtr: frame.rtr)
        ..count = 1
        ..fd = frame.fd
        ..brs = frame.brs;
    } else {
      var mask = 0;
      final n = frame.data.length;
      for (var i = 0; i < n; i++) {
        if (i >= existing.data.length || existing.data[i] != frame.data[i]) {
          mask |= 1 << i;
        }
      }
      existing
        ..changedMask = mask
        ..data = frame.data
        ..count += 1
        ..prevSeen = existing.lastSeen
        ..lastSeen = frame.timestamp
        ..direction = frame.direction
        ..fd = frame.fd
        ..brs = frame.brs;
    }
  }

  void addStatus(String message) {
    statusLog.add('${DateTime.now().toIso8601String().substring(11, 23)}  $message');
    if (statusLog.length > 500) statusLog.removeAt(0);
  }

  void clear() {
    _live.clear();
    _rows.clear();
    totalFrames = 0;
    errorFrames = 0;
    measurementStart = null;
    plot.clearData();
    notifyListeners();
  }

  /// Plots [signal] of [msg] on [channel], filled from the trace buffer so
  /// what is already on screen shows up at once. False when it cannot be
  /// added (all plot slots taken, or already plotted).
  bool plotSignal(int channel, DbcMessage msg, DbcSignal signal) {
    final s = plot.add(channel, msg, signal);
    if (s == null) return false;
    for (final f in _live) {
      if (f.channel != channel || f.isError) continue;
      final m = messageFor(f.channel, f.id, f.extended);
      if (identical(m, msg)) SignalPlot.sample(s, msg, f);
    }
    notifyListeners();
    return true;
  }

  void setTimeMode(TimeMode m) {
    timeMode = m;
    notifyListeners();
  }

  /// Starts logging every frame to [path]; the format follows the extension.
  /// A recording already running is finished first.
  void startRecording(String path, {LogFormat format = LogFormat.blf}) {
    stopRecording().ignore(); // reports its own outcome in the status log
    recorder = LogRecorder.start(path, format: format);
    addStatus('recording to $path (${recorder!.format.label})');
    notifyListeners();
  }

  /// Finishes the log file. Returns the recorder that was running, if any;
  /// throws when the end of the file could not be written.
  Future<LogRecorder?> stopRecording() async {
    final r = recorder;
    if (r == null) return null;
    recorder = null;
    try {
      await r.stop();
    } catch (e) {
      addStatus('recording to ${r.path} could not be finished: $e');
      rethrow;
    }
    addStatus('recorded ${r.frames} frames to ${r.path}');
    notifyListeners();
    return r;
  }

  /// Everything in the live buffer, oldest first — what an export writes.
  List<CanFrame> get bufferedFrames => List.unmodifiable(_live);

  void setPaused(bool v) {
    paused = v;
    notifyListeners();
  }

  void setView(TraceView v) {
    view = v;
    notifyListeners();
  }

  /// Clicking the same header again flips the direction; a new one starts
  /// ascending.
  void setSort(TraceSort column) {
    if (sort == column) {
      sortAscending = !sortAscending;
    } else {
      sort = column;
      sortAscending = true;
    }
    notifyListeners();
  }

  void setFilter(String text) {
    idFilter = text.trim();
    _idRanges = parseIdFilter(idFilter);
    notifyListeners();
  }

  void loadDbc(int channel, DbcDatabase db, String path) {
    // Plotted signals belong to the old database's definitions.
    plot.removeChannel(channel);
    dbcs[channel] = db;
    dbcPaths[channel] = path;
    notifyListeners();
  }

  void clearDbc(int channel) {
    dbcs[channel] = null;
    dbcPaths[channel] = null;
    plot.removeChannel(channel);
    notifyListeners();
  }

  DbcMessage? messageFor(int channel, int id, bool extended) =>
      dbcs[channel]?.lookup(id, extended);

  /// The id ranges of a filter of comma-separated hex ids and hex ranges,
  /// e.g. "123, 200-2FF". Parts that are neither are left out.
  static List<(int, int)> parseIdFilter(String filter) {
    final out = <(int, int)>[];
    for (final part in filter.split(',')) {
      final ends = part.split('-').map((e) => int.tryParse(e.trim(), radix: 16)).toList();
      if (ends case [final int lo, final int hi] || [final int lo && final int hi]) {
        out.add((lo, hi));
      }
    }
    return out;
  }

  /// Whether [filter] lets [id] through. Empty means everything.
  static bool matchesIdFilter(int id, String filter) =>
      filter.isEmpty || _inRanges(id, parseIdFilter(filter));

  static bool _inRanges(int id, List<(int, int)> ranges) {
    for (final (lo, hi) in ranges) {
      if (id >= lo && id <= hi) return true;
    }
    return false;
  }

  /// Error frames have no id to filter on, and hiding them behind an id filter
  /// would hide exactly what the filter is usually being used to chase.
  bool _passes(int id) => idFilter.isEmpty || _inRanges(id, _idRanges);

  /// Newest first, so the interesting end is at the top and no scroll
  /// management is needed.
  List<CanFrame> get liveFrames {
    final out = <CanFrame>[];
    for (var i = _live.length - 1; i >= 0; i--) {
      final f = _live.elementAt(i); // O(1) on a ListQueue
      if (f.isError || _passes(f.id)) out.add(f);
    }
    return out;
  }

  static int _byId(TraceRow a, TraceRow b) {
    if (a.extended != b.extended) return a.extended ? 1 : -1;
    return a.id.compareTo(b.id);
  }

  /// Unsigned lexicographic compare of the payloads, shorter first on a tie.
  static int _byData(TraceRow a, TraceRow b) {
    final n = a.data.length < b.data.length ? a.data.length : b.data.length;
    for (var i = 0; i < n; i++) {
      final c = a.data[i].compareTo(b.data[i]);
      if (c != 0) return c;
    }
    return a.data.length.compareTo(b.data.length);
  }

  /// Rows without a cycle time yet sort last in both directions — they carry
  /// no information to order by.
  static int _byCycle(TraceRow a, TraceRow b, bool ascending) {
    final x = a.periodMs, y = b.periodMs;
    if (x == null || y == null) {
      if (x == y) return 0;
      return (x == null ? 1 : -1) * (ascending ? 1 : -1);
    }
    return x.compareTo(y);
  }

  List<TraceRow> get groupedRows {
    final out = _rows.values.where((r) => _passes(r.id)).toList();
    final sign = sortAscending ? 1 : -1;
    out.sort((a, b) {
      final c = switch (sort) {
        TraceSort.channel => a.channel.compareTo(b.channel),
        TraceSort.id => _byId(a, b),
        TraceSort.name => (messageFor(a.channel, a.id, a.extended)?.name ?? '')
            .compareTo(messageFor(b.channel, b.id, b.extended)?.name ?? ''),
        TraceSort.length => a.data.length.compareTo(b.data.length),
        TraceSort.data => _byData(a, b),
        TraceSort.count => a.count.compareTo(b.count),
        TraceSort.cycle => _byCycle(a, b, sortAscending),
      };
      // Ties keep a stable, predictable order instead of hash order; the same
      // id on both buses ends up adjacent, which is what a gateway check wants.
      if (c != 0) return sign * c;
      final byId = _byId(a, b);
      return byId != 0 ? byId : a.key.compareTo(b.key); // channel, then data before RTR
    });
    return out;
  }

  /// CSV of the live buffer, in chronological order.
  String toCsv() {
    final sink = MemorySink();
    final w = CsvWriter(sink, DateTime.now());
    _live.forEach(w.write);
    return utf8.decode(sink.bytes);
  }

  @override
  void dispose() {
    _repaint?.cancel();
    plot.dispose();
    super.dispose();
  }
}
