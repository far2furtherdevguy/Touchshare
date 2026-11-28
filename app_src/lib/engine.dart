import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const MethodChannel _control = MethodChannel('touchshare/control');
const EventChannel _events = EventChannel('touchshare/events');

String fmtBytes(num b) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = b.toDouble();
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  final digits = (i == 0 || v >= 100) ? 0 : 1;
  return '${v.toStringAsFixed(digits)} ${units[i]}';
}

class FileInfo {
  final String name;
  final int size;
  final String mime;
  final String? uri;
  const FileInfo(this.name, this.size, this.mime, [this.uri]);

  factory FileInfo.fromMap(Map<dynamic, dynamic> m) => FileInfo(
        (m['name'] as String?) ?? 'file',
        ((m['size'] as num?) ?? 0).toInt(),
        (m['mime'] as String?) ?? '',
        m['uri'] as String?,
      );
}

class _Sample {
  final DateTime t;
  final int rssi;
  _Sample(this.t, this.rssi);
}

class Peer {
  final String id;
  int type = 1;
  int role = 0; // 1 = sender, 2 = receiver
  bool wantsConnect = false;
  int? lastTapSeq;
  DateTime lastSeen = DateTime.now();
  DateTime? tapObservedAt;
  final List<_Sample> samples = [];

  Peer(this.id);

  void addRssi(int rssi, DateTime now) {
    samples.add(_Sample(now, rssi));
    samples.removeWhere(
        (s) => now.difference(s.t) > const Duration(milliseconds: 1500));
    while (samples.length > 8) {
      samples.removeAt(0);
    }
  }

  double? get avgRssi {
    if (samples.isEmpty) return null;
    var sum = 0;
    for (final s in samples) {
      sum += s.rssi;
    }
    return sum / samples.length;
  }

  String get kind => type == 2 ? 'Tablet' : 'Phone';
  String get label => '$kind #$id';
}

class Flag {
  final bool ok;
  final String msg;
  Flag(this.ok, this.msg);
}

enum Phase {
  pick,
  starting,
  touching,
  connecting,
  offer,
  transferring,
  done,
  declined,
  error,
}

class SessionController extends ChangeNotifier {
  SessionController(this.sending)
      : phase = sending ? Phase.pick : Phase.starting;

  final bool sending;
  Phase phase;
  String error = '';
  String stageMsg = '';
  String myId = '';
  bool isTablet = false;
  bool useUltra = true;
  double threshold = -50;
  double level = 0;

  List<FileInfo> files = [];
  final Map<String, Peer> peers = {};
  final Map<String, Flag> flags = {};
  final List<String> log = [];
  DateTime? myTapAt;
  DateTime? ultraAt;

  String connectedWith = '';
  String triggerMethod = '';

  List<FileInfo> offerFiles = [];
  String offerFrom = '';

  int done = 0;
  int total = 0;
  int idx = 0;
  int count = 0;
  double speed = 0;
  String curFile = '';

  List<FileInfo> saved = [];
  int sentCount = 0;
  int sentBytes = 0;

  StreamSubscription<dynamic>? _sub;
  Timer? _timer;
  bool _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void init() {
    _timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final now = DateTime.now();
      peers.removeWhere(
          (k, p) => now.difference(p.lastSeen) > const Duration(seconds: 10));
      _evaluate();
      _notify();
    });
    if (!sending) startTouch();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _sub?.cancel();
    _invoke('cancelTransfer');
    _invoke('stopTouch');
    _invoke('keepScreenOn', {'on': false});
    super.dispose();
  }

  void _invoke(String method, [Object? args]) {
    unawaited(_control
        .invokeMethod<Object?>(method, args)
        .then<void>((_) {})
        .catchError((Object _) {}));
  }

  void _addLog(String s) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    log.insert(0, '$t  $s');
    while (log.length > 8) {
      log.removeLast();
    }
  }

  // ---------------- actions ----------------

  Future<void> pickFiles() async {
    try {
      final res =
          await _control.invokeListMethod<Map<dynamic, dynamic>>('pickFiles');
      if (res == null || res.isEmpty) return;
      files = res.map(FileInfo.fromMap).toList();
      _notify();
    } on PlatformException catch (e) {
      _fail(e.message ?? e.code);
    }
  }

  Future<void> startTouch() async {
    phase = Phase.starting;
    error = '';
    peers.clear();
    flags.clear();
    log.clear();
    myTapAt = null;
    ultraAt = null;
    level = 0;
    _notify();
    await _sub?.cancel();
    _sub = _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object e) => _addLog('Event error: $e'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    try {
      final ok =
          await _control.invokeMethod<bool>('requestPermissions') ?? false;
      if (!ok) {
        _fail('Permissions are required (Bluetooth / nearby devices / location). '
            'Allow them, then tap Retry.');
        return;
      }
      final res = await _control.invokeMapMethod<String, dynamic>('start', {
        'role': sending ? 1 : 2,
        'ultrasound': useUltra,
      });
      if (res == null || res['ok'] != true) {
        _fail((res?['error'] as String?) ?? 'Could not start.');
        return;
      }
      myId = (res['id'] as String?) ?? '';
      isTablet = res['isTablet'] == true;
      phase = Phase.touching;
      _notify();
    } on PlatformException catch (e) {
      _fail(e.message ?? e.code);
    }
  }

  Future<void> setUltra(bool v) async {
    useUltra = v;
    try {
      await _control.invokeMethod<bool>('stopTouch');
    } catch (_) {}
    await startTouch();
  }

  Future<void> simulateTap() async {
    try {
      await _control.invokeMethod<bool>('manualTap');
    } catch (_) {}
  }

  Future<void> retry() async {
    _invoke('cancelTransfer');
    if (sending && files.isEmpty) {
      phase = Phase.pick;
      _notify();
      return;
    }
    await startTouch();
  }

  void connectManually(Peer p) => _trigger(p, 'Manual connect');

  Future<void> respond(bool accept) async {
    try {
      await _control.invokeMethod<bool>('respondOffer', {'accept': accept});
    } catch (_) {}
    if (accept) {
      done = 0;
      phase = Phase.transferring;
    } else {
      phase = Phase.declined;
      _afterEnd();
    }
    _notify();
  }

  Future<void> openSaved(FileInfo f) async {
    try {
      final ok = await _control.invokeMethod<bool>(
          'openUri', {'uri': f.uri, 'mime': f.mime});
      if (ok != true) {
        _addLog('No app can open ${f.name}');
      }
    } catch (_) {}
  }

  // ---------------- events ----------------

  void _fail(String msg) {
    error = msg;
    phase = Phase.error;
    _afterEnd();
    _notify();
  }

  void _afterEnd() {
    _invoke('stopTouch');
    _invoke('keepScreenOn', {'on': false});
  }

  bool get _inTransfer =>
      phase == Phase.connecting ||
      phase == Phase.offer ||
      phase == Phase.transferring;

  void _onEvent(dynamic raw) {
    if (raw is! Map) return;
    final now = DateTime.now();
    switch (raw['type']) {
      case 'peer':
        _onPeer(raw, now);
        break;
      case 'tap':
        myTapAt = now;
        _addLog('My tap detected');
        break;
      case 'ultra':
        ultraAt = now;
        _addLog('Ultrasound heard');
        break;
      case 'level':
        level = ((raw['level'] as num?) ?? 0).toDouble();
        break;
      case 'state':
        final key = raw['key'] as String?;
        if (key != null) {
          flags[key] = Flag(raw['ok'] == true, (raw['msg'] as String?) ?? '');
        }
        break;
      case 'stage':
        if (_inTransfer) stageMsg = (raw['msg'] as String?) ?? '';
        break;
      case 'offer':
        if (_inTransfer) {
          offerFiles = (raw['files'] as List)
              .map((e) => FileInfo.fromMap(e as Map))
              .toList();
          offerFrom = (raw['from'] as String?) ?? 'Other device';
          total = ((raw['total'] as num?) ?? 0).toInt();
          phase = Phase.offer;
        }
        break;
      case 'progress':
        if (_inTransfer) {
          phase = Phase.transferring;
          done = (raw['done'] as num).toInt();
          total = (raw['total'] as num).toInt();
          idx = (raw['idx'] as num).toInt();
          count = (raw['count'] as num).toInt();
          speed = (raw['speed'] as num).toDouble();
          curFile = (raw['file'] as String?) ?? '';
        }
        break;
      case 'done':
        if (_inTransfer) {
          if (raw['role'] == 'receive') {
            saved = (raw['files'] as List)
                .map((e) => FileInfo.fromMap(e as Map))
                .toList();
          } else {
            sentCount = ((raw['count'] as num?) ?? 0).toInt();
            sentBytes = ((raw['bytes'] as num?) ?? 0).toInt();
          }
          phase = Phase.done;
          _afterEnd();
        }
        break;
      case 'declined':
        if (_inTransfer) {
          phase = Phase.declined;
          _afterEnd();
        }
        break;
      case 'error':
        if (_inTransfer) {
          error = (raw['msg'] as String?) ?? 'Transfer failed.';
          phase = Phase.error;
          _afterEnd();
        }
        break;
    }
    _evaluate();
    _notify();
  }

  void _onPeer(Map<dynamic, dynamic> raw, DateTime now) {
    final id = raw['id'] as String;
    final rssi = (raw['rssi'] as num).toInt();
    final tapSeq = (raw['tapSeq'] as num).toInt();
    var peer = peers[id];
    if (peer == null) {
      peer = Peer(id);
      peer.lastTapSeq = tapSeq;
      peers[id] = peer;
      _addLog('Found device $id');
    } else if (peer.lastTapSeq != tapSeq) {
      peer.lastTapSeq = tapSeq;
      peer.tapObservedAt = now;
      _addLog('Other device tapped');
    }
    final role = (raw['role'] as num).toInt();
    peer.type = (raw['devType'] as num).toInt();
    peer.role = role & 0x03;
    peer.wantsConnect = (role & 0x80) != 0;
    peer.lastSeen = now;
    peer.addRssi(rssi, now);
  }

  // ---------------- Custom NFC decision ----------------

  List<Peer> nearby() {
    final now = DateTime.now();
    final want = sending ? 2 : 1;
    final l = peers.values
        .where((p) =>
            p.role == want &&
            now.difference(p.lastSeen) <= const Duration(seconds: 3))
        .toList();
    l.sort((a, b) => (b.avgRssi ?? -100).compareTo(a.avgRssi ?? -100));
    return l;
  }

  void _evaluate() {
    if (phase != Phase.touching) return;
    final now = DateTime.now();
    for (final p in nearby()) {
      final avg = p.avgRssi;
      if (avg == null || avg < threshold) continue;

      var tapSync = false;
      final mine = myTapAt;
      final theirs = p.tapObservedAt;
      if (mine != null && theirs != null) {
        tapSync = mine.difference(theirs).abs() <=
            const Duration(milliseconds: 1200);
      }
      var ultra = false;
      final u = ultraAt;
      if (useUltra && u != null) {
        ultra = now.difference(u) <= const Duration(milliseconds: 1500);
      }
      if (tapSync) {
        _trigger(p, 'Touch (tap sync)');
        return;
      }
      if (ultra) {
        _trigger(p, 'Touch (ultrasound)');
        return;
      }
      if (sending && p.wantsConnect) {
        _trigger(p, 'Receiver touched');
        return;
      }
    }
  }

  void _trigger(Peer p, String method) {
    if (phase != Phase.touching) return;
    phase = Phase.connecting;
    stageMsg = 'Connecting...';
    connectedWith = p.label;
    triggerMethod = method;
    _addLog('CUSTOM NFC TRIGGERED ($method)');
    HapticFeedback.heavyImpact();
    SystemSound.play(SystemSoundType.click);
    unawaited(_begin(p));
    _notify();
  }

  Future<void> _begin(Peer p) async {
    try {
      await _control.invokeMethod<bool>('keepScreenOn', {'on': true});
      if (sending) {
        await _control.invokeMethod<bool>('beginSend', {'id': myId});
      } else {
        await _control.invokeMethod<bool>('setConnect', {'on': true});
        await _control.invokeMethod<bool>('beginReceive', {'peerId': p.id});
      }
    } on PlatformException catch (e) {
      _fail(e.message ?? e.code);
    }
  }

  String distanceLabel(double a) {
    if (a >= -45) return 'touching';
    if (a >= -60) return 'very close';
    if (a >= -75) return 'near';
    return 'far';
  }
}
