import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

/// Reads an MJPEG stream (multipart JPEG frames) and shows the newest frame.
/// [controller.latest] always holds the last complete JPEG, for saving or recording.
class MjpegController extends ChangeNotifier {
  Uint8List? latest;
  int frames = 0;
  String? error;
  bool connected = false;
  final _frameListeners = <void Function(Uint8List)>[];

  void addFrameListener(void Function(Uint8List) f) => _frameListeners.add(f);
  void removeFrameListener(void Function(Uint8List) f) => _frameListeners.remove(f);

  void _frame(Uint8List jpg) {
    latest = jpg;
    frames++;
    connected = true;
    error = null;
    for (final f in List.of(_frameListeners)) {
      f(jpg);
    }
    notifyListeners();
  }

  void _fail(String e) {
    connected = false;
    error = e;
    notifyListeners();
  }
}

class MjpegView extends StatefulWidget {
  final Uri uri;
  final MjpegController controller;
  final Widget? placeholder;
  const MjpegView({super.key, required this.uri, required this.controller, this.placeholder});

  @override
  State<MjpegView> createState() => _MjpegViewState();
}

class _MjpegViewState extends State<MjpegView> {
  HttpClient? _client;
  StreamSubscription<List<int>>? _sub;
  Timer? _retry;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _connect();
  }

  @override
  void didUpdateWidget(MjpegView old) {
    super.didUpdateWidget(old);
    if (old.uri != widget.uri) {
      _stop();
      _connect();
    }
  }

  Future<void> _connect() async {
    _retry?.cancel();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    _client = client;
    try {
      final req = await client.getUrl(widget.uri).timeout(const Duration(seconds: 6));
      final res = await req.close().timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) throw Exception('camera replied ${res.statusCode}');
      final buf = BytesBuilder(copy: false);
      _sub = res.listen(
        (chunk) {
          buf.add(chunk);
          // pull every complete JPEG (FF D8 ... FF D9) out of the buffer
          var data = buf.takeBytes();
          var start = _find(data, 0xD8, 0);
          while (start >= 0) {
            final end = _find(data, 0xD9, start + 2);
            if (end < 0) break;
            widget.controller._frame(Uint8List.sublistView(data, start, end + 2));
            data = Uint8List.sublistView(data, end + 2);
            start = _find(data, 0xD8, 0);
          }
          if (start > 0) {
            data = Uint8List.sublistView(data, start);
          } else if (start < 0 && data.isNotEmpty) {
            data = Uint8List.sublistView(data, data.length - 1); // may be the FF of a split marker
          }
          if (data.length > 4 * 1024 * 1024) data = Uint8List(0); // corrupt stream guard
          buf.add(data);
        },
        onError: (e) => _lost('$e'),
        onDone: () => _lost('stream ended'),
        cancelOnError: true,
      );
    } catch (e) {
      _lost('$e');
    }
  }

  static int _find(Uint8List d, int marker, int from) {
    for (var i = from; i < d.length - 1; i++) {
      if (d[i] == 0xFF && d[i + 1] == marker) return i;
    }
    return -1;
  }

  void _lost(String e) {
    if (_disposed) return;
    _stop();
    widget.controller._fail(e);
    _retry = Timer(const Duration(seconds: 4), _connect);
  }

  void _stop() {
    _sub?.cancel();
    _sub = null;
    _client?.close(force: true);
    _client = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _stop();
    widget.controller.connected = false;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final img = widget.controller.latest;
        if (img == null) return widget.placeholder ?? const SizedBox.shrink();
        return Image.memory(img, gaplessPlayback: true, fit: BoxFit.contain);
      },
    );
  }
}
