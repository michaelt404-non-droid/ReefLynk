import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// One stored tank camera snapshot in Supabase Storage.
class TankSnapshot {
  final String path; // e.g. <uid>/hourly/14.jpg
  final DateTime? takenAt;
  final String url; // signed URL, valid for an hour
  const TankSnapshot(this.path, this.takenAt, this.url);
}

/// The ReefLynk tank camera (ESP32-CAM):
/// - live MJPEG at http://<host>:81/stream on the home network
/// - snapshots the camera uploads to the private `tank-snapshots` bucket every ~10 min:
///   <uid>/latest.jpg plus <uid>/hourly/HH.jpg for the last 24 hours.
class TankCamService {
  static const bucket = 'tank-snapshots';
  static const defaultHost = 'reef-cam.local';
  static const _kHost = 'tank_cam_host';

  final SupabaseClient _supabase = Supabase.instance.client;

  static Future<String> loadHost() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final h = prefs.getString(_kHost);
      return (h == null || h.trim().isEmpty) ? defaultHost : h.trim();
    } catch (_) {
      return defaultHost;
    }
  }

  static Future<void> saveHost(String host) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kHost, host.trim());
    } catch (_) {}
  }

  static Uri streamUri(String host) => Uri.parse('http://$host:81/stream');
  static Uri captureUri(String host) => Uri.parse('http://$host/capture');

  /// A full-size photo straight from the camera (home network only).
  static Future<Uint8List> capture(String host) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(captureUri(host)).timeout(const Duration(seconds: 5));
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) throw Exception('camera replied ${res.statusCode}');
      final b = BytesBuilder(copy: false);
      await for (final chunk in res) {
        b.add(chunk);
      }
      return b.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  /// Asks the camera to reboot (it comes back on WiFi in ~15 s).
  static Future<void> restart(String host) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(Uri.parse('http://$host/restart')).timeout(const Duration(seconds: 5));
      final res = await req.close().timeout(const Duration(seconds: 5));
      await res.drain<void>();
      if (res.statusCode != 200) throw Exception('camera replied ${res.statusCode}');
    } finally {
      client.close(force: true);
    }
  }

  String? get _uid => _supabase.auth.currentUser?.id;

  /// Latest snapshot first, then the hourly ones newest first.
  Future<List<TankSnapshot>> snapshots() async {
    final uid = _uid;
    if (uid == null) return [];
    final store = _supabase.storage.from(bucket);
    final entries = <(String, DateTime?)>[];

    final top = await store.list(path: uid);
    for (final f in top) {
      if (f.name == 'latest.jpg') entries.add(('$uid/latest.jpg', _time(f)));
    }
    final hourly = await store.list(path: '$uid/hourly');
    final h = hourly.where((f) => f.name.endsWith('.jpg')).map((f) => ('$uid/hourly/${f.name}', _time(f))).toList()
      ..sort((a, b) => (b.$2 ?? DateTime(0)).compareTo(a.$2 ?? DateTime(0)));
    entries.addAll(h);
    if (entries.isEmpty) return [];

    final signed = await store.createSignedUrls(entries.map((e) => e.$1).toList(), 3600);
    final urls = {for (final s in signed) s.path: s.signedUrl};
    return [
      for (final e in entries)
        if (urls[e.$1] != null) TankSnapshot(e.$1, e.$2, urls[e.$1]!),
    ];
  }

  Future<Uint8List> download(TankSnapshot s) => _supabase.storage.from(bucket).download(s.path);

  /// Permanently deletes several snapshots; returns how many were removed.
  Future<int> deleteMany(Iterable<TankSnapshot> list) async {
    final paths = list.map((s) => s.path).toList();
    if (paths.isEmpty) return 0;
    final removed = await _supabase.storage.from(bucket).remove(paths);
    return removed.length;
  }

  /// Permanently deletes a snapshot from Supabase Storage.
  Future<void> delete(TankSnapshot s) async {
    final removed = await _supabase.storage.from(bucket).remove([s.path]);
    if (removed.isEmpty) throw Exception('not deleted (no permission or already gone)');
  }

  static DateTime? _time(FileObject f) {
    final t = f.updatedAt ?? f.createdAt;
    return t == null ? null : DateTime.tryParse(t)?.toLocal();
  }
}

/// Records the live view to an MP4 on iOS (native AVAssetWriter, see AppDelegate.swift).
class TankCamRecorder {
  static const _ch = MethodChannel('reeflynk/video_writer');

  static bool get supported => Platform.isIOS;

  /// Starts a recording; frames are JPEG bytes, all the same size.
  static Future<void> start(String path, int width, int height) =>
      _ch.invokeMethod('start', {'path': path, 'width': width, 'height': height});

  static Future<void> addFrame(Uint8List jpeg) => _ch.invokeMethod('frame', jpeg);

  /// Finishes the file and returns its path.
  static Future<String> finish() async => (await _ch.invokeMethod<String>('finish'))!;

  static Future<void> cancel() => _ch.invokeMethod('cancel');
}
