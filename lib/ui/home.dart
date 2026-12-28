import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../net/discovery.dart';
import '../net/protocol.dart';
import 'session_card.dart';
import 'settings_screen.dart';

String kindTitle(StreamKind k, bool host) => switch ((k, host)) {
      (StreamKind.sound, true) => 'Share PC sound',
      (StreamKind.sound, false) => 'Hear PC sound',
      (StreamKind.mic, true) => 'Receive microphone',
      (StreamKind.mic, false) => 'Send microphone',
    };

String deviceLabel(StreamKind k, bool host) => switch ((k, host)) {
      (StreamKind.sound, true) => 'Share sound from',
      (StreamKind.sound, false) => 'Play PC sound on',
      (StreamKind.mic, true) => 'Mic goes to (virtual mic)',
      (StreamKind.mic, false) => 'Microphone',
    };

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final sessions = app.activeSessions;
    final connectedIds = sessions.map((s) => s.peerId).toSet();
    final others = app.peers.where((p) => !connectedIds.contains(p.id)).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('AudioVibeThrough'),
        actions: [
          IconButton(
            tooltip: 'Refresh audio devices',
            icon: const Icon(Icons.refresh),
            onPressed: app.refreshDevices,
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
        children: [
          ..._banners(context, app),
          _SelfCard(app: app),
          for (final s in sessions) SessionCard(session: s),
          const SizedBox(height: 12),
          _SectionTitle(
            others.isEmpty && sessions.isEmpty ? 'Looking for devicesâ€¦' : 'Devices on your network',
            trailing: TextButton.icon(
              icon: const Icon(Icons.add_link, size: 18),
              label: const Text('Connect by IP'),
              onPressed: () => _manualConnect(context, app),
            ),
          ),
          if (others.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Row(children: [
                  const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      sessions.isEmpty
                          ? 'Open AudioVibeThrough on your ${app.isHost ? 'tablet or phone' : 'PC'}. '
                              'Both devices must be on the same Wi-Fi / network.'
                          : 'No other devices found.',
                    ),
                  ),
                ]),
              ),
            ),
          for (final p in others) _PeerTile(peer: p, app: app),
        ],
      ),
    );
  }

  List<Widget> _banners(BuildContext context, AppState app) {
    return [
      if (app.engineError != null)
        _Banner(icon: Icons.error_outline, text: app.engineError!, error: true),
      if (Platform.isWindows && app.isHost && app.vbCable == null)
        _Banner(
          icon: Icons.mic_external_on,
          text: 'To use your tablet as a PC microphone, install the free VB-CABLE driver, then press refresh. '
              'Apps like TeamSpeak then use "CABLE Output" as their microphone.',
          action: TextButton(onPressed: () => launchUrl(Uri.parse(vbCableUrl)), child: const Text('Get VB-CABLE')),
        ),
      if (Platform.isMacOS && app.isHost && app.settings.soundSourceId.isEmpty)
        _Banner(
          icon: Icons.speaker_group_outlined,
          text: 'macOS cannot share its sound directly. Install the free BlackHole 2ch driver, press refresh and '
              'choose it under "Share sound from". Then set BlackHole as the Mac sound output, or a Multi-Output '
              'Device (Audio MIDI Setup) with your speakers and BlackHole to keep hearing it on the Mac.',
          action: TextButton(onPressed: () => launchUrl(Uri.parse(blackHoleUrl)), child: const Text('Get BlackHole')),
        ),
      if (Platform.isMacOS && app.isHost && app.soundCapturesVirtualMic)
        const _Banner(
          icon: Icons.warning_amber,
          text: 'Shared sound and microphone use the same virtual device, so the microphone is sent back to its '
              'sender. Pick a second virtual device (e.g. BlackHole 16ch or VB-Cable) for the microphone.',
          error: true,
        ),
      if (Platform.isMacOS && !app.micPermission)
        const _Banner(
          icon: Icons.mic_off,
          text: 'macOS blocks audio capture. Allow AudioVibeThrough in System Settings > Privacy & Security > '
              'Microphone, then restart the app.',
          error: true,
        ),
      if (Platform.isWindows && app.isHost && app.vbCable != null && app.soundCapturesVirtualMic)
        const _Banner(
          icon: Icons.warning_amber,
          text: '"CABLE Input" is your Windows default output, so PC sound is going into the virtual '
              'microphone. Set your real speakers/headset as default in Windows sound settings, '
              'or pick another device under "Share sound from".',
          error: true,
        ),
      if (Platform.isAndroid && !app.micPermission)
        const _Banner(
          icon: Icons.mic_off,
          text: 'Microphone permission was denied, so your mic cannot be sent. Allow it in Android settings.',
          error: true,
        ),
      if (Platform.isAndroid && app.batteryOptimized)
        _Banner(
          icon: Icons.battery_alert,
          text: 'Battery optimisation may pause the app when the screen is off. '
              'Allow AudioVibeThrough to run in the background for a stable connection.',
          action: TextButton(onPressed: app.requestBatteryExemption, child: const Text('Allow')),
        ),
    ];
  }

  Future<void> _manualConnect(BuildContext context, AppState app) async {
    final host = TextEditingController();
    final port = TextEditingController(text: '$defaultControlPort');
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Connect by IP'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: host,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'IP address', hintText: '192.168.1.20'),
          ),
          TextField(
            controller: port,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Port'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Connect')),
        ],
      ),
    );
    if (ok == true && host.text.trim().isNotEmpty) {
      app.connectManual(host.text.trim(), int.tryParse(port.text) ?? defaultControlPort);
    }
  }
}

class _SelfCard extends StatelessWidget {
  const _SelfCard({required this.app});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(app.isHost ? Icons.computer : Icons.tablet_android, color: t.colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(app.deviceName, style: t.textTheme.titleMedium),
                Text(
                  app.isHost ? 'Host Â· shares sound, receives mics' : 'Client Â· plays sound, sends mic',
                  style: t.textTheme.bodySmall,
                ),
              ]),
            ),
          ]),
          const SizedBox(height: 12),
          for (final k in StreamKind.values) _DevicePicker(app: app, kind: k),
        ]),
      ),
    );
  }
}

class _DevicePicker extends StatelessWidget {
  const _DevicePicker({required this.app, required this.kind});
  final AppState app;
  final StreamKind kind;

  @override
  Widget build(BuildContext context) {
    final devices = app.devicesFor(kind);
    final selected = app.selectedDevice(kind);
    final isVirtualMicSink = app.isHost && kind == StreamKind.mic;
    // On a Mac the default input is the real microphone, not the Mac's sound.
    final needsVirtual = isVirtualMicSink || (Platform.isMacOS && app.isHost);
    final items = <DropdownMenuItem<String>>[
      if (!needsVirtual) const DropdownMenuItem(value: '', child: Text('System default')),
      for (final d in devices)
        DropdownMenuItem(
          value: d.id,
          child: Text(
            d.name + (d.isDefault ? '  (default)' : ''),
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ];
    final value = items.any((i) => i.value == selected) ? selected : null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: DropdownButtonFormField<String>(
        isExpanded: true,
        value: value,
        hint: Text(!needsVirtual
            ? 'System default'
            : Platform.isMacOS
                ? 'Choose a virtual device'
                : 'Choose "CABLE Input"'),
        decoration: InputDecoration(
          labelText: deviceLabel(kind, app.isHost),
          prefixIcon: Icon(kind == StreamKind.sound ? Icons.volume_up_outlined : Icons.mic_none),
          border: const OutlineInputBorder(),
          isDense: true,
          helperText: _helper(),
        ),
        items: items,
        onChanged: (v) => v == null ? null : app.selectDevice(kind, v),
      ),
    );
  }

  String? _helper() {
    if (Platform.isMacOS) {
      if (!app.isHost) return null;
      return kind == StreamKind.sound
          ? 'The Mac sound output must go to this device.'
          : 'In TeamSpeak/Discord pick this device as microphone.';
    }
    if (app.isHost && kind == StreamKind.sound) {
      return 'Tip: to mute the PC while streaming, make an unused output the Windows default and share that.';
    }
    if (app.isHost && kind == StreamKind.mic) {
      return app.vbCable != null ? 'In TeamSpeak/Discord pick "CABLE Output" as microphone.' : null;
    }
    return null;
  }
}

class _PeerTile extends StatelessWidget {
  const _PeerTile({required this.peer, required this.app});
  final Peer peer;
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final b = peer.beacon;
    final compatible = b.role != app.role;
    return Card(
      child: ListTile(
        leading: Icon(b.role == NodeRole.host ? Icons.computer : Icons.tablet_android),
        title: Text(peer.name),
        subtitle: Text(
          '${peer.host} Â· ${b.role == NodeRole.host ? 'host' : 'client'}'
          '${compatible ? '' : ' Â· same role as this device'}',
        ),
        trailing: FilledButton.tonal(
          onPressed: () => app.connectToPeer(peer),
          child: const Text('Connect'),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text, {this.trailing});
  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 0, 4),
        child: Row(children: [
          Expanded(child: Text(text, style: Theme.of(context).textTheme.titleSmall)),
          if (trailing != null) trailing!,
        ]),
      );
}

class _Banner extends StatelessWidget {
  const _Banner({required this.icon, required this.text, this.action, this.error = false});
  final IconData icon;
  final String text;
  final Widget? action;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    return Card(
      color: error ? s.errorContainer : s.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Row(children: [
          Icon(icon, color: error ? s.onErrorContainer : s.onTertiaryContainer),
          const SizedBox(width: 12),
          Expanded(
            child: Text(text, style: TextStyle(color: error ? s.onErrorContainer : s.onTertiaryContainer)),
          ),
          if (action != null) action!,
        ]),
      ),
    );
  }
}

