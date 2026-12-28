import 'dart:async';

import 'package:ave_engine/ave_engine.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../net/protocol.dart';
import '../session.dart';
import 'home.dart';
import 'level_meter.dart';

class SessionCard extends StatelessWidget {
  const SessionCard({super.key, required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: session,
      builder: (context, _) {
        final app = context.read<AppState>();
        final t = Theme.of(context);
        final (label, color) = switch (session.state) {
          SessionState.connected => ('Connected', Colors.green),
          SessionState.connecting => ('Connecting…', Colors.amber),
          SessionState.reconnecting => (
              session.initiator ? 'Reconnecting…' : 'Waiting for ${session.peerName}…',
              Colors.amber
            ),
          SessionState.closed => ('Disconnected', t.colorScheme.outline),
        };
        return Card(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.circle, size: 12, color: color),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(session.peerName, style: t.textTheme.titleMedium),
                    Text(
                      '$label · ${session.peerHost}'
                      '${session.reconnects > 0 ? ' · ${session.reconnects} reconnects' : ''}',
                      style: t.textTheme.bodySmall,
                    ),
                  ]),
                ),
                TextButton(onPressed: () => app.disconnect(session), child: const Text('Disconnect')),
              ]),
              if (session.lastError != null && session.state != SessionState.connected)
                Padding(
                  padding: const EdgeInsets.only(top: 6, right: 8),
                  child: Text(session.lastError!, style: TextStyle(color: t.colorScheme.error, fontSize: 12)),
                ),
              const SizedBox(height: 4),
              for (final k in StreamKind.values) _StreamRow(session: session, kind: k),
            ]),
          ),
        );
      },
    );
  }
}

class _StreamRow extends StatefulWidget {
  const _StreamRow({required this.session, required this.kind});
  final Session session;
  final StreamKind kind;

  @override
  State<_StreamRow> createState() => _StreamRowState();
}

class _StreamRowState extends State<_StreamRow> {
  Timer? _timer;
  StreamStats? _stats;
  double _shown = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 80), (_) {
      final s = widget.session.stats(widget.kind);
      // Peak meter with smooth fall-off.
      final lvl = s?.level ?? 0;
      _shown = lvl > _shown ? lvl : _shown * 0.82;
      if (mounted) setState(() => _stats = s);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final t = Theme.of(context);
    final status = widget.session.status[widget.kind]!;
    final on = status == StreamStatus.on || status == StreamStatus.starting;
    final err = widget.session.errors[widget.kind];
    final s = _stats;

    String sub;
    switch (status) {
      case StreamStatus.off:
        sub = 'Off';
      case StreamStatus.starting:
        sub = 'Starting…';
      case StreamStatus.error:
        sub = err ?? 'Error';
      case StreamStatus.on:
        sub = _describe(s);
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8, right: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(widget.kind == StreamKind.sound ? Icons.headphones : Icons.mic, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(kindTitle(widget.kind, app.isHost), style: t.textTheme.bodyLarge),
              Text(
                sub,
                style: t.textTheme.bodySmall?.copyWith(
                  color: status == StreamStatus.error ? t.colorScheme.error : null,
                ),
              ),
            ]),
          ),
          Switch(
            value: on,
            onChanged: (v) => v ? widget.session.open(widget.kind) : widget.session.closeStream(widget.kind),
          ),
        ]),
        if (status == StreamStatus.on) ...[
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(left: 30),
            child: LevelMeter(level: _shown),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 18),
            child: Row(children: [
              Icon(Icons.volume_down, size: 18, color: t.colorScheme.outline),
              Expanded(
                child: Slider(
                  value: app.volume(widget.kind).clamp(0.0, 2.0),
                  max: 2.0,
                  divisions: 40,
                  label: '${(app.volume(widget.kind) * 100).round()}%',
                  onChanged: (v) => app.setVolume(widget.kind, v),
                ),
              ),
              SizedBox(width: 44, child: Text('${(app.volume(widget.kind) * 100).round()}%')),
            ]),
          ),
        ],
      ]),
    );
  }

  String _describe(StreamStats? s) {
    if (s == null) return 'Streaming';
    if (!s.deviceOk) return 'Audio device unavailable – retrying…';
    final ep = widget.session.endpoints[widget.kind];
    if (ep == null) return 'Streaming';
    final fb = s.usingFallback ? '⚠ Selected device failed – using system default · ' : '';
    if (ep.isSource) {
      return '$fb${s.silent ? 'Streaming (silence)' : 'Streaming'}';
    }
    if (fb.isNotEmpty) return '${fb}Buffer ${s.bufferedMs} ms';
    if (s.msSincePacket < 0 || s.msSincePacket > 2000) {
      return 'No audio arriving – check the firewall on the other device';
    }
    final loss = s.packets > 0 ? (s.lost * 100 / s.packets) : 0;
    return 'Buffer ${s.bufferedMs} ms (target ${s.targetMs})'
        '${loss >= 0.1 ? ' · loss ${loss.toStringAsFixed(1)}%' : ''}'
        '${s.underruns > 0 ? ' · ${s.underruns} dropouts' : ''}';
  }
}
