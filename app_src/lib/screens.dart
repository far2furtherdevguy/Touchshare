import 'package:flutter/material.dart';

import 'engine.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  void _open(BuildContext context, bool sending) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => SessionScreen(sending: sending),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 24),
              const Icon(Icons.nfc, size: 72),
              const SizedBox(height: 12),
              const Text('TouchShare',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 32, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              const Text(
                'Send any file by touching two devices together.\nNo NFC chip needed.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70),
              ),
              const Spacer(),
              _BigButton(
                  icon: Icons.upload_file,
                  label: 'Send',
                  onTap: () => _open(context, true)),
              const SizedBox(height: 16),
              _BigButton(
                  icon: Icons.download,
                  label: 'Receive',
                  onTap: () => _open(context, false)),
              const Spacer(),
              const Text(
                'Turn on Bluetooth and Wi-Fi on both devices.\nOn Android 10-12 also turn on Location.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BigButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  const _BigButton(
      {required this.icon, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 110,
      child: FilledButton.tonal(
        onPressed: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 40),
            const SizedBox(height: 8),
            Text(label, style: const TextStyle(fontSize: 22)),
          ],
        ),
      ),
    );
  }
}

class SessionScreen extends StatefulWidget {
  final bool sending;
  const SessionScreen({super.key, required this.sending});

  @override
  State<SessionScreen> createState() => _SessionScreenState();
}

class _SessionScreenState extends State<SessionScreen>
    with SingleTickerProviderStateMixin {
  late final SessionController c = SessionController(widget.sending);
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat(reverse: true);

  @override
  void initState() {
    super.initState();
    c.init();
  }

  @override
  void dispose() {
    c.dispose();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: c,
      builder: (context, _) {
        final green = c.phase == Phase.connecting || c.phase == Phase.done;
        return Scaffold(
          appBar: AppBar(
            title: Text(widget.sending ? 'Send' : 'Receive'),
            backgroundColor: green ? Colors.green.shade800 : null,
          ),
          body: SafeArea(child: _body()),
        );
      },
    );
  }

  Widget _body() {
    switch (c.phase) {
      case Phase.pick:
        return _pick();
      case Phase.starting:
        return const Center(child: CircularProgressIndicator());
      case Phase.touching:
        return _touch();
      case Phase.connecting:
        return _connecting();
      case Phase.offer:
        return _offer();
      case Phase.transferring:
        return _transferring();
      case Phase.done:
        return _done();
      case Phase.declined:
        return _message(Icons.block, Colors.orangeAccent,
            'The other device declined the transfer.');
      case Phase.error:
        return _message(Icons.error_outline, Colors.redAccent, c.error);
    }
  }

  // ---------- pick files ----------
  Widget _pick() {
    final total = c.files.fold<int>(0, (a, f) => a + f.size);
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FilledButton.icon(
            onPressed: c.pickFiles,
            icon: const Icon(Icons.attach_file),
            label: Text(c.files.isEmpty ? 'Choose files' : 'Choose different files'),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: c.files.isEmpty
                ? const Center(
                    child: Text(
                      'Pick any files: photos, videos, documents, APKs.\nNo size limit.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white70),
                    ),
                  )
                : ListView(
                    children: [
                      for (final f in c.files)
                        ListTile(
                          dense: true,
                          leading: const Icon(Icons.insert_drive_file),
                          title: Text(f.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(fmtBytes(f.size)),
                        ),
                    ],
                  ),
          ),
          if (c.files.isNotEmpty)
            Text('${c.files.length} file(s) - ${fmtBytes(total)}',
                textAlign: TextAlign.center),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: c.files.isEmpty ? null : c.startTouch,
            child: const Text('Next: touch the devices'),
          ),
        ],
      ),
    );
  }

  // ---------- touch ----------
  Widget _flagRow(String label, Flag? f) {
    final color = f == null
        ? Colors.white38
        : (f.ok ? Colors.greenAccent : Colors.redAccent);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Icon(f == null || f.ok ? Icons.circle : Icons.warning_amber,
              size: 12, color: color),
          const SizedBox(width: 8),
          SizedBox(
              width: 100,
              child: Text(label, style: const TextStyle(color: Colors.white70))),
          Expanded(child: Text(f?.msg ?? '...', style: TextStyle(color: color))),
        ],
      ),
    );
  }

  Widget _touch() {
    final near = c.nearby();
    final total = c.files.fold<int>(0, (a, f) => a + f.size);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Center(
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.85, end: 1.0).animate(
                CurvedAnimation(parent: _pulse, curve: Curves.easeInOut)),
            child: Container(
              width: 170,
              height: 170,
              decoration: const BoxDecoration(
                  shape: BoxShape.circle, color: Color(0x3326A69A)),
              child: const Icon(Icons.nfc, size: 84),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          widget.sending
              ? 'Touch this device to the receiving device'
              : 'Touch this device to the sending device',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 18),
        ),
        if (widget.sending)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('${c.files.length} file(s) - ${fmtBytes(total)}',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70)),
          ),
        const SizedBox(height: 16),
        const Text('Nearby', style: TextStyle(color: Colors.white70)),
        if (near.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              widget.sending
                  ? 'Looking for a device in Receive mode...'
                  : 'Looking for a device in Send mode...',
              style: const TextStyle(color: Colors.white54),
            ),
          ),
        for (final p in near)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(p.type == 2 ? Icons.tablet_android : Icons.smartphone),
            title: Text(p.label),
            subtitle: Text(
                '${p.avgRssi?.round() ?? "?"} dBm - ${c.distanceLabel(p.avgRssi ?? -100)}'),
            trailing: OutlinedButton(
              onPressed: () => c.connectManually(p),
              child: const Text('Connect'),
            ),
          ),
        const Divider(height: 24),
        _flagRow('Bluetooth TX', c.flags['adv']),
        _flagRow('Bluetooth RX', c.flags['scan']),
        _flagRow('Tap sensor', c.flags['accel']),
        if (c.useUltra) _flagRow('Ultrasound', c.flags['mic']),
        if (c.flags['loc'] != null) _flagRow('Location', c.flags['loc']),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('Tuning'),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Text('Closeness threshold: ${c.threshold.round()} dBm'),
            ),
            Slider(
              value: c.threshold,
              min: -90,
              max: -30,
              divisions: 60,
              label: '${c.threshold.round()} dBm',
              onChanged: (v) {
                c.threshold = v;
                setState(() {});
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Ultrasound (media volume up)'),
              value: c.useUltra,
              onChanged: c.setUltra,
            ),
            if (c.useUltra)
              LinearProgressIndicator(value: c.level.clamp(0.0, 1.0)),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: c.simulateTap,
              child: const Text('Simulate tap (press on both devices together)'),
            ),
            const SizedBox(height: 8),
            for (final l in c.log)
              Text(l,
                  style: const TextStyle(fontSize: 12, color: Colors.white60)),
          ],
        ),
      ],
    );
  }

  // ---------- states ----------
  Widget _message(IconData icon, Color color, String text) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 90, color: color),
            const SizedBox(height: 16),
            Text(text,
                textAlign: TextAlign.center, style: const TextStyle(fontSize: 18)),
            const SizedBox(height: 24),
            FilledButton(onPressed: c.retry, child: const Text('Try again')),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Back'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _connecting() {
    return Container(
      color: Colors.green.shade900,
      width: double.infinity,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.check_circle, size: 110, color: Colors.white),
              const SizedBox(height: 12),
              const Text('Touch detected',
                  style: TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                      color: Colors.white)),
              const SizedBox(height: 6),
              Text('${c.connectedWith} - ${c.triggerMethod}',
                  style: const TextStyle(color: Colors.white70)),
              const SizedBox(height: 24),
              const CircularProgressIndicator(color: Colors.white),
              const SizedBox(height: 16),
              Text(c.stageMsg,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 16, color: Colors.white)),
              const SizedBox(height: 24),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _offer() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('${c.offerFrom} wants to send you',
              textAlign: TextAlign.center, style: const TextStyle(fontSize: 20)),
          const SizedBox(height: 4),
          Text('${c.offerFiles.length} file(s) - ${fmtBytes(c.total)}',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70)),
          const SizedBox(height: 12),
          Expanded(
            child: ListView(
              children: [
                for (final f in c.offerFiles)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.insert_drive_file),
                    title: Text(f.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(fmtBytes(f.size)),
                  ),
              ],
            ),
          ),
          FilledButton(
              onPressed: () => c.respond(true), child: const Text('Accept')),
          const SizedBox(height: 8),
          OutlinedButton(
              onPressed: () => c.respond(false), child: const Text('Decline')),
        ],
      ),
    );
  }

  Widget _transferring() {
    final frac = c.total <= 0 ? 0.0 : (c.done / c.total).clamp(0.0, 1.0);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.sending ? 'Sending...' : 'Receiving...',
                style: const TextStyle(fontSize: 24)),
            const SizedBox(height: 24),
            LinearProgressIndicator(value: frac, minHeight: 10),
            const SizedBox(height: 12),
            Text('${(frac * 100).toStringAsFixed(0)}%  -  '
                '${fmtBytes(c.done)} / ${fmtBytes(c.total)}'),
            const SizedBox(height: 4),
            Text('${fmtBytes(c.speed)}/s',
                style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 12),
            if (c.curFile.isNotEmpty)
              Text('File ${c.idx}/${c.count}: ${c.curFile}',
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 24),
            const Text('Keep both screens on until it finishes.',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 8),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _done() {
    return Container(
      color: Colors.green.shade900,
      width: double.infinity,
      child: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const SizedBox(height: 16),
          const Icon(Icons.check_circle, size: 120, color: Colors.white),
          const SizedBox(height: 12),
          Text(
            widget.sending
                ? 'Sent ${c.sentCount} file(s)'
                : 'Received ${c.saved.length} file(s)',
            textAlign: TextAlign.center,
            style: const TextStyle(
                fontSize: 28, fontWeight: FontWeight.bold, color: Colors.white),
          ),
          if (widget.sending)
            Text(fmtBytes(c.sentBytes),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70)),
          if (!widget.sending)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text('Saved in Downloads / Pictures / Movies / Music > TouchShare',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 12)),
            ),
          const SizedBox(height: 16),
          if (!widget.sending)
            for (final f in c.saved)
              ListTile(
                leading: const Icon(Icons.insert_drive_file, color: Colors.white),
                title: Text(f.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(fmtBytes(f.size)),
                trailing: TextButton(
                  onPressed: () => c.openSaved(f),
                  child: const Text('Open'),
                ),
              ),
          const SizedBox(height: 16),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: Colors.green.shade900),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }
}
