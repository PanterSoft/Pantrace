part of '../main.dart';

/// One row per bus, then one row of trace tools. What a first trace needs is
/// in plain sight; everything else about a bus is behind its Advanced menu.
class _Toolbar extends StatelessWidget {
  final _TracerPageState state;
  const _Toolbar({required this.state});

  @override
  Widget build(BuildContext context) {
    final session = state.session;
    return Container(
      width: double.infinity, // or the rows float in the middle
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          for (var ch = 0; ch < session.visibleChannels; ch++)
            _ChannelRow(session: session, ch: ch, onLoadDbc: () => state._loadDbc(ch)),
          _ToolRow(state: state),
        ],
      ),
    );
  }
}

/// A Wrap per row: on a narrow window a row breaks, but a control never ends
/// up on another channel's line.
Widget _toolbarRow(List<Widget> children) => Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: children,
    );

class _ChannelRow extends StatelessWidget {
  final Session session;
  final int ch;
  final VoidCallback onLoadDbc;
  const _ChannelRow({required this.session, required this.ch, required this.onLoadDbc});

  @override
  Widget build(BuildContext context) {
    final c = session.channels[ch];
    final connected = c.connected;
    final dbc = session.model.dbcPaths[ch];
    final last = ch == session.visibleChannels - 1;
    return _toolbarRow([
      Text('CAN${ch + 1}',
          style: TextStyle(
              fontWeight: FontWeight.bold,
              color: connected ? const Color(0xFF3DDC84) : Colors.grey)),
      SizedBox(
        width: 260,
        child: DropdownButtonFormField<CanDevice>(
          key: ValueKey('device$ch'),
          initialValue: c.device,
          isExpanded: true,
          decoration: const InputDecoration(
              labelText: 'Interface', border: OutlineInputBorder(), isDense: true),
          items: session.devices
              .map((d) => DropdownMenuItem(
                  value: d,
                  child: Text(d.label, overflow: TextOverflow.ellipsis)))
              .toList(),
          onChanged: connected ? null : (d) => session.setDevice(ch, d),
        ),
      ),
      SizedBox(
        width: 130,
        child: DropdownButtonFormField<int>(
          key: ValueKey('bitrate$ch'),
          initialValue: c.bitrate,
          isExpanded: true,
          decoration: InputDecoration(
              // FD is set in the Advanced menu; say so where the speed is read.
              labelText: c.dataBitrate == null
                  ? 'Bitrate'
                  : 'Bitrate + ${_fdLabel(c.dataBitrate!)}',
              border: const OutlineInputBorder(),
              isDense: true),
          items: kStandardBitrates
              .map((b) => DropdownMenuItem(
                  value: b,
                  child: Text('${b ~/ 1000} kbit/s', overflow: TextOverflow.ellipsis)))
              .toList(),
          onChanged: connected ? null : (b) => session.setBitrate(ch, b!),
        ),
      ),
      // Fixed width: 'Disconnect' is wider than 'Connect', and letting the
      // button resize moves everything after it on every connect.
      SizedBox(
        width: 150,
        child: FilledButton.icon(
          onPressed: c.connecting || (!connected && c.device == null)
              ? null
              : connected
                  ? () => session.disconnect(ch)
                  : () => session.connect(ch),
          icon: Icon(connected ? Icons.stop : Icons.play_arrow),
          label: Text(connected ? 'Disconnect' : 'Connect'),
        ),
      ),
      Tooltip(
        message: dbc == null ? 'Name messages and signals from a DBC file' : 'Loaded: $dbc',
        child: OutlinedButton.icon(
          onPressed: onLoadDbc,
          icon: const Icon(Icons.description),
          label: const Text('Load DBC'),
        ),
      ),
      _AdvancedMenu(session: session, ch: ch),
      if (ch == 0)
        IconButton(
          tooltip: 'Rescan for devices',
          onPressed:
              session.anyConnected || session.scanning ? null : session.refreshDevices,
          icon: session.scanning
              ? const SizedBox(
                  width: 24, height: 24,
                  child: Padding(
                      padding: EdgeInsets.all(3),
                      child: CircularProgressIndicator(strokeWidth: 2)))
              : const Icon(Icons.refresh),
        ),
      if (last && ch + 1 < session.channels.length)
        TextButton.icon(
          onPressed: () => session.showChannels(ch + 2),
          icon: const Icon(Icons.add),
          label: Text('Add CAN${ch + 2}'),
        ),
      if (last && ch > 0)
        IconButton(
          tooltip: connected ? 'Disconnect CAN${ch + 1} to hide it' : 'Hide CAN${ch + 1}',
          onPressed: connected || c.connecting ? null : () => session.showChannels(ch),
          icon: const Icon(Icons.close),
        ),
    ]);
  }
}

String _fdLabel(int dataBitrate) => 'FD ${dataBitrate ~/ 1000000}M';

/// CAN FD, sharing, unloading the DBC and the serial port escape hatch. A dot
/// marks the button while FD or sharing is on.
class _AdvancedMenu extends StatelessWidget {
  final Session session;
  final int ch;
  const _AdvancedMenu({required this.session, required this.ch});

  @override
  Widget build(BuildContext context) {
    final c = session.channels[ch];
    final dev = c.device;
    final fdCapable = dev != null && backendById(dev.backend).supportsFd;
    final dbc = session.model.dbcPaths[ch];
    return MenuAnchor(
      menuChildren: [
        SubmenuButton(
          key: ValueKey('mode$ch'),
          menuChildren: [
            for (final b in [null, if (fdCapable) ...kFdDataBitrates])
              MenuItemButton(
                leadingIcon: Icon(Icons.check,
                    size: 18, color: b == c.dataBitrate ? null : Colors.transparent),
                onPressed: c.connected ? null : () => session.setDataBitrate(ch, b),
                child: Text(b == null ? 'Classic CAN' : _fdLabel(b)),
              ),
          ],
          child: Text('Mode: ${c.dataBitrate == null ? 'classic CAN' : _fdLabel(c.dataBitrate!)}'),
        ),
        Tooltip(
          message: 'Let other tools use this bus as an SLCAN device '
              '(TCP on localhost, plus a virtual serial port on macOS/Linux)',
          child: CheckboxMenuButton(
            value: c.share != null,
            onChanged: c.connected ? (v) => session.setShared(ch, v!) : null,
            child: const Text('Share with other tools'),
          ),
        ),
        MenuItemButton(
          onPressed: dbc == null ? null : () => session.unloadDbc(ch),
          child: Text(dbc == null ? 'Unload DBC' : 'Unload $dbc'),
        ),
        const Divider(height: 1),
        Tooltip(
          message: 'List every serial port instead of only detected CAN adapters',
          child: CheckboxMenuButton(
            value: session.allPorts,
            onChanged: session.anyConnected ? null : (v) => session.allPorts = v!,
            child: const Text('List all serial ports'),
          ),
        ),
      ],
      builder: (context, menu, _) => Badge(
        isLabelVisible: c.dataBitrate != null || c.share != null,
        smallSize: 8,
        backgroundColor: const Color(0xFF3DDC84),
        child: OutlinedButton.icon(
          key: ValueKey('advanced$ch'),
          onPressed: () => menu.isOpen ? menu.close() : menu.open(),
          icon: const Icon(Icons.tune),
          label: const Text('Advanced'),
        ),
      ),
    );
  }
}

/// View, recording, logs, sending and the filter: the trace, not one bus.
class _ToolRow extends StatelessWidget {
  final _TracerPageState state;
  const _ToolRow({required this.state});

  @override
  Widget build(BuildContext context) {
    final model = state.model;
    final session = state.session;
    return _toolbarRow([
      SegmentedButton<TraceView>(
        segments: const [
          ButtonSegment(
              value: TraceView.grouped,
              icon: Icon(Icons.view_list),
              label: Text('Grouped')),
          ButtonSegment(
              value: TraceView.live,
              icon: Icon(Icons.stream),
              label: Text('Live')),
          ButtonSegment(
              value: TraceView.graphics,
              icon: Icon(Icons.show_chart),
              label: Text('Graphics')),
        ],
        selected: {model.view},
        onSelectionChanged: (s) => model.setView(s.first),
      ),
      IconButton.filledTonal(
        tooltip: model.paused ? 'Resume' : 'Pause',
        onPressed: () => model.setPaused(!model.paused),
        icon: Icon(model.paused ? Icons.play_arrow : Icons.pause),
      ),
      IconButton.filledTonal(
        tooltip: 'Clear trace',
        onPressed: model.clear,
        icon: const Icon(Icons.delete_sweep),
      ),
      _RecordButton(state: state),
      _LogMenu(state: state),
      OutlinedButton.icon(
        onPressed: session.anyConnected
            ? () => showDialog(
                context: context, builder: (_) => _SendDialog(state: state))
            : null,
        icon: const Icon(Icons.send),
        label: const Text('Send'),
      ),
      IconButton(
        tooltip: 'Cyclic transmit list',
        onPressed: () => showDialog(
            context: context, builder: (_) => _TxListDialog(state: state)),
        icon: Badge(
          isLabelVisible: session.tx.running > 0,
          label: Text('${session.tx.running}'),
          child: const Icon(Icons.repeat),
        ),
      ),
      SizedBox(
        width: 180,
        child: TextField(
          decoration: const InputDecoration(
            labelText: 'ID filter (hex)',
            hintText: '100, 200-2FF',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onChanged: model.setFilter,
        ),
      ),
      // macOS has these in the system menu bar, the version under About.
      if (!_nativeMenus)
        PopupMenuButton<void Function()>(
          tooltip: 'More',
          icon: const Icon(Icons.more_vert),
          onSelected: (action) => action(),
          itemBuilder: (_) => [
            PopupMenuItem(
              value: () => state._checkUpdate(manual: true),
              child: const ListTile(
                  dense: true,
                  leading: Icon(Icons.system_update),
                  title: Text('Check for updates')),
            ),
            const PopupMenuItem(
              value: openReleasePage,
              child: ListTile(
                  dense: true,
                  leading: Icon(Icons.info_outline),
                  title: Text('Releases'),
                  subtitle: Text('Pantrace $appVersion')),
            ),
            PopupMenuItem(
              value: state._showLicenses,
              child: const ListTile(
                  dense: true,
                  leading: Icon(Icons.gavel),
                  title: Text('Licenses')),
            ),
          ],
        ),
    ]);
  }
}
