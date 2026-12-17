// The measurement session: which buses are open, what is sent, shared and
// replayed. No widgets and no file dialogs, so all of it is testable without
// the UI; the page renders this state and calls these methods.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'backends/slcan.dart';
import 'can.dart';
import 'dbc.dart';
import 'log/log.dart';
import 'registry.dart';
import 'share.dart';
import 'trace.dart';
import 'transmit.dart';

/// Everything that exists once per traced bus.
class Channel {
  CanBus? bus;
  CanShare? share;
  CanDevice? device;
  int bitrate = 500000;

  /// CAN FD data-phase bitrate; null runs the channel as classic CAN.
  int? dataBitrate;
  bool connecting = false;
  bool get connected => bus != null;
}

class Session extends ChangeNotifier {
  /// Told about problems the user has to see; routine notices go to the
  /// model's status log instead.
  final void Function(String message) onProblem;
  Session({required this.onProblem});

  final model = TraceModel();
  final channels = List.generate(TraceModel.channels, (_) => Channel());

  /// How many channels the UI offers. Most people trace one bus, so CAN2 only
  /// shows up when asked for or when something needs it.
  int visibleChannels = 1;
  List<CanDevice> devices = [];
  bool scanning = false;
  late final tx = TxScheduler(sendFrame);
  LogReplay? replay;
  bool _disposed = false;

  bool get anyConnected => channels.any((c) => c.connected);

  /// Drivers and scans finish on their own time, possibly after the window
  /// is gone.
  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _problem(String message) {
    if (!_disposed) onProblem(message);
  }

  @override
  void dispose() {
    _disposed = true;
    tx.dispose();
    replay?.dispose();
    // Unawaited: finishing the log only patches its header and closes it.
    model.stopRecording();
    for (final c in channels) {
      c.share?.stop();
      c.bus?.close();
    }
    model.dispose();
    super.dispose();
  }

  void showChannels(int n) {
    visibleChannels = n;
    _changed();
  }

  // --- interfaces ------------------------------------------------------------

  Future<void> refreshDevices() async {
    scanning = true;
    _changed();
    final found = await discoverAll();
    if (_disposed) return;
    final hw = found.where((d) => d.backend != 'virtual').length;
    model.addStatus(hw == 0
        ? 'scan: no CAN interfaces found (virtual bus only)'
        : 'scan: $hw CAN interface${hw == 1 ? '' : 's'} found');
    scanning = false;
    devices = found;
    for (final (i, c) in channels.indexed) {
      if (c.device != null && !found.contains(c.device)) c.device = null;
      // CAN1 defaults to the first interface, CAN2 to the second if any.
      c.device ??= i < found.length ? found[i] : null;
    }
    _changed();
  }

  void setDevice(int ch, CanDevice? d) {
    channels[ch].device = d;
    if (d == null || !backendById(d.backend).supportsFd) channels[ch].dataBitrate = null;
    _changed();
  }

  void setBitrate(int ch, int b) {
    channels[ch].bitrate = b;
    _changed();
  }

  void setDataBitrate(int ch, int? b) {
    channels[ch].dataBitrate = b;
    _changed();
  }

  /// True lists every serial port, not only detected CAN adapters.
  bool get allPorts => !(backendById('slcan') as SlcanBackend).probe;
  set allPorts(bool v) {
    (backendById('slcan') as SlcanBackend).probe = !v;
    refreshDevices();
  }

  // --- connection ------------------------------------------------------------

  Future<void> connect(int ch) async {
    final c = channels[ch];
    final d = c.device;
    if (d == null) return;
    // One physical interface cannot be two buses; the virtual one can.
    if (d.backend != 'virtual' &&
        channels.any((o) => o != c && o.connected && o.device == d)) {
      _problem('${d.label} is already in use by another channel');
      return;
    }
    c.connecting = true;
    _changed();
    try {
      final b = backendById(d.backend).create();
      b.frames.listen((f) => model.add(f.withChannel(ch)));
      b.status.listen((s) {
        model.addStatus('CAN${ch + 1}: $s');
        // The backend closes itself when the device goes away.
        if (!b.isOpen && c.bus == b) {
          c.bus = null;
          _changed();
        }
      });
      final fd = backendById(d.backend).supportsFd ? c.dataBitrate : null;
      await b.open(d.address, c.bitrate, dataBitrate: fd);
      if (_disposed) return unawaited(b.close()); // window closed meanwhile
      model.bitrates[ch] = c.bitrate;
      model.dataBitrates[ch] = fd;
      model.addStatus('CAN${ch + 1}: connected to ${d.label} at ${c.bitrate} bit/s'
          '${fd == null ? '' : ', CAN FD data phase $fd bit/s'}');
      c.bus = b;
    } catch (e) {
      model.addStatus('CAN${ch + 1}: $e');
      _problem('$e');
    } finally {
      c.connecting = false;
      _changed();
    }
  }

  Future<void> disconnect(int ch) async {
    final c = channels[ch];
    tx.stopAll(channel: ch);
    await setShared(ch, false);
    await c.bus?.close();
    model.addStatus('CAN${ch + 1}: disconnected');
    c.bus = null;
    _changed();
  }

  Future<void> setShared(int ch, bool on) async {
    final c = channels[ch];
    await c.share?.stop();
    c.share = null;
    final b = c.bus;
    if (on && b != null) {
      final s = CanShare(b,
          onClientSent: (f) => model.add(f.withChannel(ch)),
          busEchoes: c.device?.backend == 'virtual');
      try {
        final endpoints = await s.start();
        c.share = s;
        model.addStatus(
            'CAN${ch + 1}: sharing bus as SLCAN on ${endpoints.join(' and ')}');
      } catch (e) {
        _problem('Could not share the bus: $e');
      }
    }
    _changed();
  }

  // --- sending ---------------------------------------------------------------

  /// Transmits [template] on channel [ch] as a fresh, now-stamped Tx frame.
  /// The one path every sender (dialog, cyclic list, replay) goes through.
  Future<void> sendFrame(int ch, CanFrame template) async {
    final c = channels[ch];
    final bus = c.bus;
    if (bus == null) throw CanBusException('CAN${ch + 1} is not connected');
    checkSendable(template, fdMode: c.dataBitrate != null);
    final frame = CanFrame(
        id: template.id,
        // FD payloads only come in some lengths; pad like the controller would.
        data: template.fd && fdPaddedLength(template.data.length) != template.data.length
            ? (Uint8List(fdPaddedLength(template.data.length))..setAll(0, template.data))
            : template.data,
        extended: template.extended,
        rtr: template.rtr,
        fd: template.fd,
        brs: template.fd && template.brs,
        direction: FrameDirection.tx);
    await bus.send(frame);
    // Drivers that do not echo transmissions still need the frame traced.
    if (c.device?.backend != 'virtual') {
      model.add(frame.withChannel(ch));
      c.share?.relay(frame);
    }
  }

  /// Plays [r] onto the connected buses, replacing a running replay.
  void startReplay(LogReplay r) {
    replay?.dispose();
    r.addListener(_changed);
    replay = r;
    model.addStatus('replaying ${r.name}: ${r.frames.length} frames at ${r.speed}x'
        '${r.loop ? ', looped' : ''}');
    r.start();
    _changed();
  }

  void stopReplay() => replay?.stop();

  // --- databases -------------------------------------------------------------

  /// CANoe's offline mode: a recorded log goes into the trace views. Returns
  /// how many frames were loaded.
  int openLog(String name, DecodedLog log) {
    final dropped = model.addOffline(log.frames);
    final notes = [
      if (log.skipped > 0) '${log.skipped} unsupported records skipped',
      if (dropped > 0) '$dropped frames on channels beyond CAN${TraceModel.channels}',
    ];
    final loaded = log.frames.length - dropped;
    model.addStatus('loaded $loaded frames from $name'
        '${notes.isEmpty ? '' : ' (${notes.join(', ')})'}');
    for (final f in log.frames) {
      if (f.channel < TraceModel.channels) _reveal(f.channel);
    }
    _changed();
    return loaded;
  }

  void _reveal(int ch) {
    if (ch >= visibleChannels) visibleChannels = ch + 1;
  }

  /// Throws when [bytes] is not a readable DBC; a loaded one then stays.
  void loadDbc(int ch, String name, List<int> bytes) {
    // DBCs from older tools are latin-1; allowMalformed keeps those readable.
    final db = parseDbc(utf8.decode(bytes, allowMalformed: true));
    model.loadDbc(ch, db, name);
    model.addStatus('CAN${ch + 1}: loaded $name: '
        '${db.messageCount} messages, ${db.signalCount} signals');
    _reveal(ch);
    _changed();
  }
}
