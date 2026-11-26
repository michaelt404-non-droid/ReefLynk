import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Local-network link to the reef controller (http://<ip>/data).
/// The address and the "connect manually" switch are saved on the device, and the
/// connection is rechecked every 30 s so the status icon follows the controller.
class ReefControllerProvider with ChangeNotifier {
  static const _kIp = 'controller_ip';
  static const _kManual = 'controller_manual';
  static const _recheck = Duration(seconds: 30);

  String? _manualIpAddress;
  String? _activeIpAddress;
  bool _isManuallyConnected = false;
  bool _isConnected = false;
  Timer? _timer;

  ReefControllerProvider() {
    _load();
  }

  String? get manualIpAddress => _manualIpAddress;
  String? get activeIpAddress => _activeIpAddress;
  bool get isManuallyConnected => _isManuallyConnected;
  bool get isConnected => _isConnected;

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _manualIpAddress = prefs.getString(_kIp);
      _isManuallyConnected = prefs.getBool(_kManual) ?? false;
    } catch (_) {
      // no saved settings; start disconnected
    }
    notifyListeners();
    startDiscovery();
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_manualIpAddress == null || _manualIpAddress!.isEmpty) {
        await prefs.remove(_kIp);
      } else {
        await prefs.setString(_kIp, _manualIpAddress!);
      }
      await prefs.setBool(_kManual, _isManuallyConnected);
    } catch (_) {}
  }

  void setManualIpAddress(String? ip) {
    _manualIpAddress = ip;
    _save();
    startDiscovery();
    notifyListeners();
  }

  void setActiveIpAddress(String? ip) {
    _activeIpAddress = ip;
    notifyListeners();
  }

  void setManuallyConnected(bool value) {
    _isManuallyConnected = value;
    _save();
    startDiscovery();
    notifyListeners();
  }

  void setIsConnected(bool value) {
    _isConnected = value;
    notifyListeners();
  }

  Future<void> startDiscovery() async {
    _timer?.cancel();
    if (_isManuallyConnected && _manualIpAddress != null && _manualIpAddress!.isNotEmpty) {
      await _checkManualIp(_manualIpAddress!);
      _timer = Timer.periodic(_recheck, (_) {
        final ip = _manualIpAddress;
        if (ip != null && ip.isNotEmpty) _checkManualIp(ip);
      });
    } else {
      setActiveIpAddress(null);
      setIsConnected(false);
    }
  }

  Future<void> _checkManualIp(String ip) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client
          .getUrl(Uri.parse('http://$ip:80/data'))
          .timeout(const Duration(seconds: 5));
      final response = await request.close().timeout(const Duration(seconds: 5));
      await response.drain<void>();
      final ok = response.statusCode == 200;
      if (_activeIpAddress != (ok ? ip : null)) setActiveIpAddress(ok ? ip : null);
      if (_isConnected != ok) setIsConnected(ok);
    } catch (e) {
      if (_activeIpAddress != null) setActiveIpAddress(null);
      if (_isConnected) setIsConnected(false);
    } finally {
      client.close(force: true);
    }
  }

  void stopDiscovery() {
    _timer?.cancel();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
