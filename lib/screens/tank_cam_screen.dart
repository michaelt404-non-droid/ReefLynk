import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:reeflynk/services/tank_cam_service.dart';
import 'package:reeflynk/theme/app_theme.dart';
import 'package:reeflynk/widgets/mjpeg_view.dart';

/// Tank camera. The tab shows the camera's uploaded snapshots (no load on the camera). "Watch live"
/// opens the live view as its own page, which is the only place the camera streams: the stream
/// starts when the page opens and stops when it closes, the app goes to the background, or after
/// [LiveViewPage.autoPause] (streaming nonstop heats the ESP32-CAM and its WiFi gets flaky).
class TankCamScreen extends StatefulWidget {
  const TankCamScreen({super.key});

  @override
  State<TankCamScreen> createState() => _TankCamScreenState();
}

class _TankCamScreenState extends State<TankCamScreen> {
  final _service = TankCamService();
  String? _host;

  // snapshots
  Future<List<TankSnapshot>>? _snaps;
  bool _selecting = false;
  final Set<String> _selected = {}; // snapshot paths
  bool _bulkBusy = false;

  @override
  void initState() {
    super.initState();
    TankCamService.loadHost().then((h) {
      if (mounted) setState(() => _host = h);
    });
    _snaps = _service.snapshots();
  }

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: error ? AppColors.destructive : null,
    ));
  }

  Future<bool> _photosAccess() async {
    try {
      if (await Gal.hasAccess()) return true;
      if (await Gal.requestAccess()) return true;
    } catch (_) {}
    _toast('ReefLynk needs permission to add to Photos (Settings → ReefLynk → Photos).', error: true);
    return false;
  }

  String _stamp() => DateFormat('yyyy-MM-dd_HH-mm-ss').format(DateTime.now());

  Future<void> _saveSnapshot(TankSnapshot s) async {
    if (!await _photosAccess()) return;
    try {
      final bytes = await _service.download(s);
      final t = s.takenAt == null ? _stamp() : DateFormat('yyyy-MM-dd_HH-mm').format(s.takenAt!);
      await Gal.putImageBytes(bytes, name: 'reeflynk_tank_$t');
      _toast('Snapshot saved to Photos');
    } catch (e) {
      _toast('Could not save the snapshot: $e', error: true);
    }
  }

  /// Asks, then permanently deletes the snapshot from Supabase. Returns true if deleted.
  Future<bool> _deleteSnapshot(TankSnapshot s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete snapshot?'),
        content: Text('The ${_when(s)} snapshot is deleted from ReefLynk\'s cloud storage for good. '
            'Photos you already saved to your phone are not affected.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.destructive),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return false;
    try {
      await _service.delete(s);
      _toast('Snapshot deleted');
      if (mounted) setState(() => _snaps = _service.snapshots());
      return true;
    } catch (e) {
      _toast('Could not delete: $e', error: true);
      return false;
    }
  }

  void _refreshSnaps() => setState(() => _snaps = _service.snapshots());

  void _toggle(TankSnapshot s) => setState(() {
        if (!_selected.remove(s.path)) _selected.add(s.path);
      });

  void _endSelecting() => setState(() {
        _selecting = false;
        _selected.clear();
      });

  Future<void> _deleteSelected(List<TankSnapshot> all) async {
    final chosen = all.where((s) => _selected.contains(s.path)).toList();
    if (chosen.isEmpty) return;
    final n = chosen.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete $n snapshot${n == 1 ? '' : 's'}?'),
        content: const Text("They're deleted from ReefLynk's cloud storage for good. "
            'Photos you already saved to your phone are not affected.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.destructive),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _bulkBusy = true);
    try {
      final removed = await _service.deleteMany(chosen);
      _toast(removed == n ? 'Deleted $n snapshot${n == 1 ? '' : 's'}' : 'Deleted $removed of $n',
          error: removed != n);
      if (mounted) {
        setState(() {
          _selecting = false;
          _selected.clear();
          _snaps = _service.snapshots();
        });
      }
    } catch (e) {
      _toast('Could not delete: $e', error: true);
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _saveSelected(List<TankSnapshot> all) async {
    final chosen = all.where((s) => _selected.contains(s.path)).toList();
    if (chosen.isEmpty || !await _photosAccess()) return;
    setState(() => _bulkBusy = true);
    var saved = 0;
    for (final s in chosen) {
      try {
        final bytes = await _service.download(s);
        final t = s.takenAt == null ? '${_stamp()}_$saved' : DateFormat('yyyy-MM-dd_HH-mm').format(s.takenAt!);
        await Gal.putImageBytes(bytes, name: 'reeflynk_tank_$t');
        saved++;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() => _bulkBusy = false);
    _toast(saved == chosen.length ? 'Saved $saved to Photos' : 'Saved $saved of ${chosen.length} to Photos',
        error: saved != chosen.length);
    if (saved == chosen.length) _endSelecting();
  }

  // ---------------------------------------------------------------- camera address
  Future<void> _editHost() async {
    final c = TextEditingController(text: _host);
    final h = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Camera address'),
        content: TextField(
          controller: c,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Name or IP',
            hintText: TankCamService.defaultHost,
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (h == null) return;
    final host = h.isEmpty ? TankCamService.defaultHost : h;
    await TankCamService.saveHost(host);
    setState(() => _host = host);
  }

  void _watchLive() {
    final host = _host;
    if (host == null) return;
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => LiveViewPage(host: host)));
  }

  // ---------------------------------------------------------------- UI
  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            // live view only works on the home network, and not from the web app (http vs https)
            if (!kIsWeb)
              Expanded(
                child: FilledButton.icon(
                  onPressed: _host == null ? null : _watchLive,
                  icon: const Icon(Icons.videocam),
                  label: const Text('Watch live'),
                ),
              )
            else
              const Spacer(),
            IconButton(
              tooltip: 'Camera address',
              onPressed: _editHost,
              icon: const Icon(Icons.settings_ethernet),
            ),
          ],
        ),
        if (!kIsWeb)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Live view works on your home WiFi. Snapshots below work anywhere.',
                style: Theme.of(context).textTheme.bodySmall, textAlign: TextAlign.center),
          ),
        const SizedBox(height: 16),
        _snapshotView(),
      ],
    );
  }

  Widget _snapshotView() {
    final theme = Theme.of(context);
    return FutureBuilder<List<TankSnapshot>>(
      future: _snaps,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Padding(
            padding: EdgeInsets.all(40),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (snap.hasError) {
          return _message('Could not load snapshots: ${snap.error}', retry: true);
        }
        final list = snap.data ?? [];
        if (list.isEmpty) {
          return _message('No snapshots yet. The camera uploads one every 10 minutes once it is online.',
              retry: true);
        }
        final latest = list.first;
        final hourly = list.skip(1).toList();
        final n = _selected.length;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_selecting)
              Card(
                margin: const EdgeInsets.only(bottom: 12),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(child: Text('$n selected', style: theme.textTheme.titleSmall)),
                          TextButton(
                            onPressed: _bulkBusy
                                ? null
                                : () => setState(() {
                                      if (n == list.length) {
                                        _selected.clear();
                                      } else {
                                        _selected.addAll(list.map((s) => s.path));
                                      }
                                    }),
                            child: Text(n == list.length ? 'Select none' : 'Select all'),
                          ),
                          TextButton(onPressed: _bulkBusy ? null : _endSelecting, child: const Text('Done')),
                        ],
                      ),
                      Row(
                        children: [
                          if (!kIsWeb) ...[
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: n == 0 || _bulkBusy ? null : () => _saveSelected(list),
                                icon: const Icon(Icons.download),
                                label: const Text('Save'),
                              ),
                            ),
                            const SizedBox(width: 8),
                          ],
                          Expanded(
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(backgroundColor: AppColors.destructive),
                              onPressed: n == 0 || _bulkBusy ? null : () => _deleteSelected(list),
                              icon: _bulkBusy
                                  ? const SizedBox(
                                      width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                                  : const Icon(Icons.delete_outline),
                              label: Text(n == 0 ? 'Delete' : 'Delete ($n)'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            Row(
              children: [
                Expanded(child: Text('Latest', style: theme.textTheme.titleMedium)),
                if (!_selecting)
                  TextButton.icon(
                    onPressed: () => setState(() => _selecting = true),
                    icon: const Icon(Icons.check_circle_outline),
                    label: const Text('Select'),
                  ),
                IconButton(
                  tooltip: 'Refresh',
                  onPressed: _bulkBusy ? null : _refreshSnaps,
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            _snapshotTile(latest, big: true),
            if (hourly.isNotEmpty) ...[
              const SizedBox(height: 20),
              Text('Last 24 hours', style: theme.textTheme.titleMedium),
              Text(_selecting ? 'Tap photos to select them' : 'Tap to view, press and hold to select',
                  style: theme.textTheme.bodySmall),
              const SizedBox(height: 8),
              GridView.count(
                crossAxisCount: 3,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 6,
                crossAxisSpacing: 6,
                childAspectRatio: 4 / 3,
                children: [for (final s in hourly) _snapshotTile(s)],
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _message(String text, {bool retry = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Column(
        children: [
          Text(text, textAlign: TextAlign.center),
          if (retry)
            TextButton(
              onPressed: () => setState(() => _snaps = _service.snapshots()),
              child: const Text('Try again'),
            ),
        ],
      ),
    );
  }

  String _when(TankSnapshot s) =>
      s.takenAt == null ? '' : DateFormat('MMM d, h:mm a').format(s.takenAt!);

  Widget _selectBadge(TankSnapshot s) {
    final on = _selected.contains(s.path);
    return Positioned(
      top: 6,
      right: 6,
      child: Icon(
        on ? Icons.check_circle : Icons.radio_button_unchecked,
        color: on ? AppColors.primary : Colors.white,
        shadows: const [Shadow(blurRadius: 4, color: Colors.black)],
      ),
    );
  }

  void _tapTile(TankSnapshot s) => _selecting ? _toggle(s) : _openSnapshot(s);

  void _holdTile(TankSnapshot s) => setState(() {
        _selecting = true;
        _selected.add(s.path);
      });

  Widget _snapshotTile(TankSnapshot s, {bool big = false}) {
    final selected = _selecting && _selected.contains(s.path);
    final image = ClipRRect(
      borderRadius: BorderRadius.circular(big ? 12 : 8),
      child: AspectRatio(
        aspectRatio: 4 / 3,
        child: Image.network(
          s.url,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Container(color: Colors.black26, child: const Icon(Icons.broken_image)),
          loadingBuilder: (_, child, p) =>
              p == null ? child : Container(color: Colors.black26, child: const Center(child: CircularProgressIndicator())),
        ),
      ),
    );
    if (big) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GestureDetector(
            onTap: () => _tapTile(s),
            onLongPress: () => _holdTile(s),
            child: Stack(
              children: [
                Opacity(opacity: selected ? 0.6 : 1, child: image),
                if (_selecting) _selectBadge(s),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: Text(_when(s), style: Theme.of(context).textTheme.bodySmall)),
              if (!kIsWeb && !_selecting)
                OutlinedButton.icon(
                  onPressed: () => _saveSnapshot(s),
                  icon: const Icon(Icons.download),
                  label: const Text('Save'),
                ),
            ],
          ),
        ],
      );
    }
    return GestureDetector(
      onTap: () => _tapTile(s),
      onLongPress: () => _holdTile(s),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Opacity(opacity: selected ? 0.6 : 1, child: image),
          if (_selecting) _selectBadge(s),
          Positioned(
            left: 4,
            bottom: 4,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              color: Colors.black54,
              child: Text(
                s.takenAt == null ? '' : DateFormat('h a').format(s.takenAt!),
                style: const TextStyle(fontSize: 11, color: Colors.white),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _openSnapshot(TankSnapshot s) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (ctx) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          title: Text(_when(s)),
          actions: [
            IconButton(
              tooltip: 'Delete',
              onPressed: () async {
                if (await _deleteSnapshot(s) && ctx.mounted) Navigator.of(ctx).pop();
              },
              icon: const Icon(Icons.delete_outline),
            ),
            if (!kIsWeb)
              IconButton(
                tooltip: 'Save to Photos',
                onPressed: () => _saveSnapshot(s),
                icon: const Icon(Icons.download),
              ),
          ],
        ),
        body: InteractiveViewer(
          maxScale: 5,
          child: Center(child: Image.network(s.url, fit: BoxFit.contain)),
        ),
      ),
    ));
  }
}

/// Full-screen live view. Streams only while this page is open and the app is in the foreground.
class LiveViewPage extends StatefulWidget {
  final String host;
  const LiveViewPage({super.key, required this.host});

  static const autoPause = Duration(minutes: 10);

  @override
  State<LiveViewPage> createState() => _LiveViewPageState();
}

class _LiveViewPageState extends State<LiveViewPage> with WidgetsBindingObserver {
  static const maxRecording = Duration(minutes: 5);

  final _live = MjpegController();
  bool _liveOn = true; // false while paused (app in background, or auto-pause)
  bool _autoPaused = false;
  int _streamGen = 0; // bump to drop the stream and connect again
  bool _restarting = false;
  Timer? _pauseTimer;

  // recording
  bool _recording = false;
  bool _finishing = false;
  DateTime? _recStart;
  Timer? _recTimer;
  int _recFrames = 0;
  int _recW = 0, _recH = 0;
  bool _recBusy = false;

  String? get _host => widget.host;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _live.addListener(_onLive);
    _armAutoPause();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pauseTimer?.cancel();
    _live.removeListener(_onLive);
    _recTimer?.cancel();
    if (_recording) TankCamRecorder.cancel();
    _live.removeFrameListener(_onRecordFrame);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // stop streaming when the app leaves the screen; pick up again when it comes back
    final fg = state == AppLifecycleState.resumed;
    if (!fg && _recording) _stopRecording();
    if (fg && !_autoPaused) _armAutoPause();
    setState(() => _liveOn = fg && !_autoPaused);
  }

  void _armAutoPause() {
    _pauseTimer?.cancel();
    _pauseTimer = Timer(LiveViewPage.autoPause, () {
      if (!mounted) return;
      if (_recording) {          // don't cut a recording short; check again after it
        _armAutoPause();
        return;
      }
      setState(() {
        _autoPaused = true;
        _liveOn = false;
      });
    });
  }

  void _resume() {
    setState(() {
      _autoPaused = false;
      _liveOn = true;
      _streamGen++;
    });
    _armAutoPause();
  }

  void _onLive() {
    if (mounted) setState(() {});
  }

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: error ? AppColors.destructive : null,
    ));
  }

  Future<bool> _photosAccess() async {
    try {
      if (await Gal.hasAccess()) return true;
      if (await Gal.requestAccess()) return true;
    } catch (_) {}
    _toast('ReefLynk needs permission to add to Photos (Settings → ReefLynk → Photos).', error: true);
    return false;
  }

  String _stamp() => DateFormat('yyyy-MM-dd_HH-mm-ss').format(DateTime.now());

  // ---------------------------------------------------------------- photo
  Future<void> _savePhoto() async {
    if (!await _photosAccess()) return;
    try {
      Uint8List bytes;
      try {
        bytes = await TankCamService.capture(_host!); // full-size fresh photo
      } catch (_) {
        final last = _live.latest;
        if (last == null) rethrow;
        bytes = last; // fall back to the frame on screen
      }
      await Gal.putImageBytes(bytes, name: 'reeflynk_tank_${_stamp()}');
      _toast('Photo saved to Photos');
    } catch (e) {
      _toast('Could not save the photo: $e', error: true);
    }
  }

  // ---------------------------------------------------------------- video
  Future<void> _startRecording() async {
    final first = _live.latest;
    if (first == null) {
      _toast('Wait for the live view to start first.', error: true);
      return;
    }
    if (!await _photosAccess()) return;
    try {
      final codec = await ui.instantiateImageCodec(first);
      final frame = (await codec.getNextFrame()).image;
      _recW = frame.width;
      _recH = frame.height;
      frame.dispose();
      final dir = await getTemporaryDirectory();
      final path = '${dir.path}/reeflynk_tank_${_stamp()}.mp4';
      await TankCamRecorder.start(path, _recW, _recH);
      _recFrames = 0;
      _recStart = DateTime.now();
      _live.addFrameListener(_onRecordFrame);
      _recTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        if (DateTime.now().difference(_recStart!) >= maxRecording) {
          _stopRecording();
        } else {
          setState(() {});
        }
      });
      setState(() => _recording = true);
    } catch (e) {
      _toast('Could not start recording: $e', error: true);
    }
  }

  void _onRecordFrame(Uint8List jpg) {
    if (!_recording || _recBusy) return; // drop a frame rather than queue up
    _recBusy = true;
    _addRecordFrame(jpg);
  }

  Future<void> _addRecordFrame(Uint8List jpg) async {
    try {
      await TankCamRecorder.addFrame(jpg);
      _recFrames++;
    } catch (_) {
      // a dropped frame just makes the video slightly choppier
    } finally {
      _recBusy = false;
    }
  }

  Future<void> _stopRecording() async {
    if (!_recording || _finishing) return;
    _recTimer?.cancel();
    _live.removeFrameListener(_onRecordFrame);
    setState(() {
      _recording = false;
      _finishing = true;
    });
    try {
      if (_recFrames < 2) {
        await TankCamRecorder.cancel();
        _toast('Recording too short, nothing saved.', error: true);
      } else {
        final path = await TankCamRecorder.finish();
        await Gal.putVideo(path);
        try {
          await File(path).delete();
        } catch (_) {}
        _toast('Video saved to Photos');
      }
    } catch (e) {
      _toast('Could not save the video: $e', error: true);
    } finally {
      if (mounted) setState(() => _finishing = false);
    }
  }

  // ---------------------------------------------------------------- reconnect / restart
  void _reconnect() {
    setState(() {
      _live.connected = false;
      _live.error = null;
      _streamGen++;
    });
  }

  Future<void> _restartCamera() async {
    setState(() => _restarting = true);
    try {
      await TankCamService.restart(_host!);
      _toast('Camera restarting, live view is back in about 15 seconds');
      await Future.delayed(const Duration(seconds: 12));
      if (mounted) _reconnect();
    } catch (e) {
      _toast("Couldn't reach the camera to restart it. Unplug it for a few seconds instead.", error: true);
    } finally {
      if (mounted) setState(() => _restarting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Tank Cam - Live')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [_liveView()],
      ),
    );
  }

  Widget _liveView() {
    final host = _host;
    final theme = Theme.of(context);
    final status = _autoPaused
        ? 'Paused after ${LiveViewPage.autoPause.inMinutes} minutes'
        : _live.connected
        ? 'Live from $host'
        : (_live.error != null ? 'Can\'t reach $host - live view works on your home WiFi.' : 'Connecting to $host…');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: AspectRatio(
            aspectRatio: 4 / 3,
            child: Container(
              color: Colors.black,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (_autoPaused)
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Padding(
                            padding: EdgeInsets.all(12),
                            child: Text('Live view paused to keep the camera cool',
                                style: TextStyle(color: Colors.white70), textAlign: TextAlign.center),
                          ),
                          FilledButton.icon(onPressed: _resume, icon: const Icon(Icons.play_arrow), label: const Text('Resume')),
                        ],
                      ),
                    ),
                  if (host != null && _liveOn)
                    MjpegView(
                      key: ValueKey(_streamGen),
                      uri: TankCamService.streamUri(host),
                      controller: _live,
                      placeholder: const Center(child: CircularProgressIndicator()),
                    ),
                  if (_recording)
                    Positioned(
                      top: 10,
                      left: 10,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: AppColors.destructive,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'REC ${_fmt(DateTime.now().difference(_recStart!))} / ${_fmt(maxRecording)}',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(status, style: theme.textTheme.bodySmall, textAlign: TextAlign.center),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _live.connected && !_finishing ? _savePhoto : null,
                icon: const Icon(Icons.photo_camera),
                label: const Text('Save photo'),
              ),
            ),
            const SizedBox(width: 12),
            if (TankCamRecorder.supported)
              Expanded(
                child: FilledButton.icon(
                  style: _recording ? FilledButton.styleFrom(backgroundColor: AppColors.destructive) : null,
                  onPressed: _finishing
                      ? null
                      : _recording
                          ? _stopRecording
                          : (_live.connected ? _startRecording : null),
                  icon: _finishing
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(_recording ? Icons.stop : Icons.fiber_manual_record),
                  label: Text(_finishing ? 'Saving…' : (_recording ? 'Stop & save' : 'Record video')),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            TextButton.icon(
              onPressed: _recording || _autoPaused ? null : _reconnect,
              icon: const Icon(Icons.refresh),
              label: const Text('Reconnect'),
            ),
            const SizedBox(width: 8),
            TextButton.icon(
              onPressed: _recording || _restarting ? null : _restartCamera,
              icon: _restarting
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.restart_alt),
              label: Text(_restarting ? 'Restarting…' : 'Restart camera'),
            ),
          ],
        ),
        if (!_live.connected && _live.error != null) ...[
          const SizedBox(height: 12),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Away from home? See the latest snapshots'),
          ),
        ],
      ],
    );
  }

  static String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
}
