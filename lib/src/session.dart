// The measurement session: which buses are open, what is sent, shared and
// replayed. No widgets and no file dialogs, so all of it is testable without
// the UI; the page renders this state and calls these methods.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'backends/slcan.dart';
import 'can.dart';
import 'dbc.dart';
import 'log/log.dart';
import 'registry.dart';
import 'settings.dart';
import 'share.dart';
import 'trace.dart';
import 'transmit.dart';

/// Everything that exists once per traced bus.
class Channel {
  CanBus? bus;
  CanShare? share;
  CanDevice? device;

  /// The interface the user last chose, also while it is unplugged and
  /// [device] is a stand-in.
  CanDevice? chosen;

  /// File the loaded DBC came from, to load it again next time.
  String? dbcFile;
  int bitrate = 500000;

  /// CAN FD data-phase bitrate; null runs the channel as classic CAN.
  int? dataBitrate;
  bool connecting = false;
  bool get connected => bus != null;

  /// Has a claim on [device]: a scan must not change it, nobody else open it.
  bool get inUse => connected || connecting;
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

  /// Loading a DBC while restoring must not save the half-restored setup.
  bool _restoring = false;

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
    // Not awaited: finishing the log only patches its header and closes it.
    model.stopRecording().ignore();
    for (final c in channels) {
      c.share?.stop();
      c.bus?.close();
    }
    model.dispose();
    super.dispose();
  }

  /// Before the app quits: the log gets its proper end and every adapter is
  /// closed. Never throws and never takes long, quitting must always work.
  Future<void> shutdown() async {
    replay?.stop();
    try {
      await model.stopRecording();
    } catch (_) {
      // Nothing left to save it with.
    }
    await Future.wait([
      for (final (i, c) in channels.indexed)
        if (c.connected) disconnect(i).catchError((Object _) {}),
    ]).timeout(const Duration(seconds: 3), onTimeout: () => const []);
  }

  // --- remembered setup ------------------------------------------------------

  /// Brings back the last setup. Nothing is connected or shared by itself.
  void restore() {
    final s = loadSettings();
    _restoring = true;
    final slcan = backendById('slcan');
    if (slcan is SlcanBackend && s['allPorts'] is bool) slcan.probe = !s['allPorts'];
    final saved = s['channels'];
    for (final (i, c) in channels.indexed) {
      final v = saved is List && i < saved.length ? saved[i] : null;
      if (v is! Map) continue;
      if (v case {'backend': final String b, 'address': final String a}) {
        c.chosen = CanDevice(b, a, a);
      }
      // Only values the dropdowns offer.
      if (kStandardBitrates.contains(v['bitrate'])) c.bitrate = v['bitrate'];
      if (kFdDataBitrates.contains(v['dataBitrate'])) c.dataBitrate = v['dataBitrate'];
      if (v['dbc'] case final String path) {
        try {
          final f = File(path);
          loadDbc(i, f.uri.pathSegments.last, f.readAsBytesSync(), file: path);
        } catch (e) {
          model.addStatus('CAN${i + 1}: $path not loaded again: $e');
        }
      }
    }
    final n = s['visibleChannels'];
    visibleChannels = n is int ? n.clamp(1, channels.length) : 1;
    _restoring = false;
    _changed();
  }

  void _save() => saveSettings({
        'visibleChannels': visibleChannels,
        'allPorts': allPorts,
        'channels': [
          for (final c in channels)
            {
              'backend': c.chosen?.backend,
              'address': c.chosen?.address,
              'bitrate': c.bitrate,
              'dataBitrate': c.dataBitrate,
              'dbc': c.dbcFile,
            },
        ],
      });

  void showChannels(int n) {
    visibleChannels = n;
    _save();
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
    // An adapter in use does not answer the scan, but it is still there.
    devices = {
      ...found,
      for (final c in channels)
        if (c.inUse && c.device != null) c.device!,
    }.toList();
    for (final (i, c) in channels.indexed) {
      if (c.inUse) continue;
      if (c.device != null && !found.contains(c.device)) c.device = null;
      // The chosen interface wins as soon as it is plugged in.
      final at = c.chosen == null ? -1 : found.indexOf(c.chosen!);
      if (at >= 0) c.device = found[at];
      // CAN1 defaults to the first interface, CAN2 to the second if any.
      c.device ??= i < found.length ? found[i] : null;
      _dropFdIfUnsupported(c);
    }
    _changed();
  }

  void setDevice(int ch, CanDevice? d) {
    final c = channels[ch];
    c.device = c.chosen = d;
    _dropFdIfUnsupported(c);
    _save();
    _changed();
  }

  void _dropFdIfUnsupported(Channel c) {
    final d = c.device;
    if (d == null || !backendById(d.backend).supportsFd) c.dataBitrate = null;
  }

  void setBitrate(int ch, int b) {
    channels[ch].bitrate = b;
    _save();
    _changed();
  }

  void setDataBitrate(int ch, int? b) {
    channels[ch].dataBitrate = b;
    _save();
    _changed();
  }

  /// True lists every serial port, not only detected CAN adapters.
  bool get allPorts => !(backendById('slcan') as SlcanBackend).probe;
  set allPorts(bool v) {
    (backendById('slcan') as SlcanBackend).probe = !v;
    _save();
    refreshDevices();
  }

  // --- connection ------------------------------------------------------------

  Future<void> connect(int ch) async {
    final c = channels[ch];
    final d = c.device;
    if (d == null || c.inUse) return;
    // One physical interface cannot be two buses; the virtual one can.
    if (d.backend != 'virtual' &&
        channels.any((o) => o != c && o.inUse && o.device == d)) {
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
          tx.stopAll(channel: ch);
          if (c.share != null) unawaited(setShared(ch, false));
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
      // A default that worked is as good as a choice; the virtual bus is only
      // the stand-in when nothing is plugged in.
      if (d.backend != 'virtual') {
        c.chosen = d;
        _save();
      }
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
          onRefused: (e) =>
              model.addStatus('CAN${ch + 1}: a frame from a sharing client was not sent: $e'),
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
        // A remote frame has a length but no payload. FD payloads only come in
        // some lengths; pad like the controller would.
        data: template.rtr
            ? Uint8List(template.data.length)
            : template.fd && fdPaddedLength(template.data.length) != template.data.length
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

  /// CANoe's offline mode: a recorded log goes into the trace views, in place
  /// of what is there unless a bus is still adding to it. Returns how many
  /// frames were loaded.
  int openLog(String name, DecodedLog log) {
    if (!anyConnected) model.clear();
    final dropped = model.addOffline(log.frames);
    final loaded = log.frames.length - dropped;
    final notes = [
      if (loaded > TraceModel.liveCapacity)
        'the live view holds the last ${TraceModel.liveCapacity}',
      if (log.skipped > 0) '${log.skipped} unsupported records skipped',
      if (dropped > 0) '$dropped frames on channels beyond CAN${TraceModel.channels}',
    ];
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
  /// [file] is the path to load it from next time.
  void loadDbc(int ch, String name, List<int> bytes, {String? file}) {
    // Vector's editors save the Windows code page, so a degree sign is not
    // valid UTF-8.
    String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      text = latin1.decode(bytes);
    }
    final db = parseDbc(text);
    model.loadDbc(ch, db, name);
    model.addStatus('CAN${ch + 1}: loaded $name: '
        '${db.messageCount} messages, ${db.signalCount} signals');
    channels[ch].dbcFile = file;
    _reveal(ch);
    if (!_restoring) _save();
    _changed();
  }

  void unloadDbc(int ch) {
    model.clearDbc(ch);
    channels[ch].dbcFile = null;
    _save();
    _changed();
  }
}
