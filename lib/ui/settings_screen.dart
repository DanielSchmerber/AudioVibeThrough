import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../net/protocol.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _name;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: context.read<AppState>().deviceName);
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final s = app.settings;
    final t = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _name,
              decoration: const InputDecoration(labelText: 'Device name', border: OutlineInputBorder()),
              onSubmitted: app.setDeviceName,
              onTapOutside: (_) => app.setDeviceName(_name.text),
            ),
          ),
          if (!Platform.isAndroid)
            ListTile(
              title: const Text('Role of this device'),
              subtitle: const Text('Host shares its sound and receives mics. '
                  'Client plays sound and sends its mic (e.g. a laptop).'),
              trailing: SegmentedButton<NodeRole>(
                segments: const [
                  ButtonSegment(value: NodeRole.host, label: Text('Host')),
                  ButtonSegment(value: NodeRole.client, label: Text('Client')),
                ],
                selected: {app.role},
                onSelectionChanged: (v) => app.setRole(v.first),
              ),
            ),
          const Divider(),
          _header(t, 'Audio'),
          ListTile(
            title: const Text('Playback buffer'),
            subtitle: Text('${s.bufferMs} ms Â· lower = less delay, higher = fewer dropouts on weak Wi-Fi. '
                'Grows automatically if needed. Applies to new streams.'),
          ),
          Slider(
            value: s.bufferMs.toDouble().clamp(20, 200),
            min: 20,
            max: 200,
            divisions: 18,
            label: '${s.bufferMs} ms',
            onChanged: (v) => app.update((s) => s.bufferMs = v.round()),
          ),
          if (Platform.isAndroid) ...[
            ListTile(
              title: const Text('Microphone processing'),
              subtitle: const Text('Voice call mode removes echo and background noise.'),
              trailing: DropdownButton<int>(
                value: s.micPreset,
                items: const [
                  DropdownMenuItem(value: 1, child: Text('Voice call (AEC)')),
                  DropdownMenuItem(value: 2, child: Text('Raw / unprocessed')),
                  DropdownMenuItem(value: 3, child: Text('Voice recognition')),
                  DropdownMenuItem(value: 4, child: Text('Generic')),
                  DropdownMenuItem(value: 0, child: Text('System default')),
                ],
                onChanged: (v) {
                  app.update((s) => s.micPreset = v ?? 1);
                  for (final x in app.activeSessions) {
                    x.restartLocal(StreamKind.mic);
                  }
                },
              ),
            ),
            SwitchListTile(
              title: const Text('Play as call audio'),
              subtitle: const Text('Turn on if a Bluetooth headset only plays sound while its mic is in use.'),
              value: s.voiceUsage,
              onChanged: (v) {
                app.update((s) => s.voiceUsage = v);
                for (final x in app.activeSessions) {
                  x.restartLocal(StreamKind.sound);
                }
              },
            ),
          ],
          const Divider(),
          _header(t, 'Connection'),
          SwitchListTile(
            title: const Text('Reconnect automatically'),
            subtitle: const Text('Reconnect to the last device on start-up and after network drops.'),
            value: s.autoReconnect,
            onChanged: (v) => app.update((s) => s.autoReconnect = v),
          ),
          if (Platform.isAndroid)
            ListTile(
              title: const Text('Background running'),
              subtitle: Text(app.batteryOptimized
                  ? 'Restricted â€“ Android may pause streaming when the screen is off.'
                  : 'Allowed â€“ streaming continues with the screen off.'),
              trailing: app.batteryOptimized
                  ? FilledButton.tonal(onPressed: app.requestBatteryExemption, child: const Text('Allow'))
                  : const Icon(Icons.check_circle, color: Colors.green),
            ),
          if (Platform.isWindows || Platform.isMacOS) ...[
            const Divider(),
            _header(t, 'Window'),
            SwitchListTile(
              title: Text(Platform.isMacOS ? 'Close to menu bar' : 'Close to tray'),
              subtitle: const Text('Keep streaming in the background when the window is closed.'),
              value: s.closeToTray,
              onChanged: (v) => app.update((s) => s.closeToTray = v),
            ),
            SwitchListTile(
              title: const Text('Start minimised'),
              value: s.startMinimized,
              onChanged: (v) => app.update((s) => s.startMinimized = v),
            ),
          ],
          const Divider(),
          _header(t, 'About'),
          ListTile(
            dense: true,
            title: Text('AudioVibeThrough $appVersion'),
            subtitle: Text('Control port ${app.server.port} Â· discovery UDP $discoveryPort Â· '
                'ID ${s.nodeId.substring(0, 8)}'),
          ),
          if (Platform.isWindows)
            ListTile(
              dense: true,
              title: const Text('Detected virtual mic'),
              subtitle: Text(app.vbCable?.name ?? 'None â€“ install VB-CABLE'),
            ),
          ListTile(
            dense: true,
            title: const Text('Audio engine'),
            subtitle: Text(app.engineError ?? 'miniaudio Â· 48 kHz Â· 16-bit PCM Â· 10 ms packets'),
          ),
        ],
      ),
    );
  }

  Widget _header(ThemeData t, String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Text(text, style: t.textTheme.labelLarge?.copyWith(color: t.colorScheme.primary)),
      );
}

