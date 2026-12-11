import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PingLog {
  final DateTime timestamp;
  final String url;
  final int statusCode;
  final int latencyMs;
  final bool isSuccess;

  const PingLog({
    required this.timestamp,
    required this.url,
    required this.statusCode,
    required this.latencyMs,
    required this.isSuccess,
  });
}

enum BoostStatus { idle, running, paused, error }

/// What the keep-alive does once the screen goes off.
enum ScreenOffMode {
  /// Stop pinging. Cheapest, and the right default when nothing is using the link.
  pause('pause'),

  /// Keep pinging at the chosen interval, but only while a hotspot or USB tether is
  /// actually up - there is a real client on the other side then.
  hotspot('hotspot'),

  /// Keep pinging no matter what, throttled to [PingService.alwaysMinInterval].
  always('always');

  const ScreenOffMode(this.wire);

  /// The value exchanged with the native service.
  final String wire;

  static ScreenOffMode fromWire(String? value) => ScreenOffMode.values.firstWhere(
        (ScreenOffMode mode) => mode.wire == value,
        orElse: () => ScreenOffMode.pause,
      );
}

/// Drives the keep-alive.
///
/// On Android the native foreground service owns the ping loop and this class is a
/// thin client: it pushes config down and mirrors the events coming back. That is
/// deliberate - having a Dart timer *and* a service timer meant every ping was sent
/// twice, and the UI-side timer died the moment the activity was destroyed.
///
/// Everywhere else (web, desktop, iOS) there is no service to talk to, so a local
/// timer runs while the app is in the foreground and the UI says so plainly.
class PingService extends ChangeNotifier {
  static const MethodChannel _channel =
      MethodChannel('com.hutch.hutch_boost/boost');
  static const EventChannel _events =
      EventChannel('com.hutch.hutch_boost/boost_events');

  static const String defaultUrl = 'https://oneapp.hutch.lk';
  static const int minInterval = 5;
  static const int maxInterval = 300;
  static const int defaultInterval = 30;

  /// Floor applied to [ScreenOffMode.always]. With nothing consuming the connection,
  /// waking the radio faster than this is pure battery burn.
  static const int alwaysMinInterval = 60;

  /// At or below this interval the service must hold a wakelock while the screen is
  /// off, because a dozing CPU would not fire the timer on time.
  static const int wakeLockThreshold = 60;

  static const int defaultSessionLimitMinutes = 120;

  /// Android 15+ stops a dataSync foreground service after 6 hours in any 24h
  /// window, so a longer session cannot be honoured anyway.
  static const int maxSessionLimitMinutes = 360;

  /// Selectable auto-stop durations, in minutes. 0 means no limit.
  static const List<int> sessionLimitChoices = <int>[30, 60, 120, 240, 360, 0];

  static const String _prefUrl = 'target_url';
  static const String _prefInterval = 'interval_seconds';
  static const String _prefScreenOffMode = 'screen_off_mode';
  static const String _prefSessionLimit = 'session_limit_minutes';

  /// True where a real background service exists. Elsewhere the boost only runs
  /// while the app is on screen.
  bool get supportsBackground => !kIsWeb && Platform.isAndroid;

  String _targetUrl = defaultUrl;
  int _intervalSeconds = defaultInterval;
  /// Defaults to [ScreenOffMode.hotspot]: it self-gates on a tether actually being
  /// up, so it costs nothing when there is no hotspot to keep alive.
  ScreenOffMode _screenOffMode = ScreenOffMode.hotspot;
  int _sessionLimitMinutes = defaultSessionLimitMinutes;

  BoostStatus _status = BoostStatus.idle;
  String _statusMessage = '';
  bool _hotspotActive = false;
  bool _screenOn = true;
  bool _holdingWakeLock = false;

  /// When the current session will auto-stop, or null when unlimited/idle. Held as a
  /// deadline rather than a countdown so the UI can tick without polling the service.
  DateTime? _sessionDeadline;

  int _totalPings = 0;
  int _successPings = 0;
  int _failedPings = 0;
  int _lastLatencyMs = 0;
  int _lastStatusCode = 0;

  final List<PingLog> _logs = <PingLog>[];
  static const int _maxLogs = 50;

  Timer? _timer;
  StreamSubscription<dynamic>? _eventSub;
  http.Client? _client;
  bool _pingInFlight = false;
  int _failStreak = 0;
  SharedPreferences? _prefs;
  bool _disposed = false;

  String get targetUrl => _targetUrl;
  int get intervalSeconds => _intervalSeconds;
  ScreenOffMode get screenOffMode => _screenOffMode;
  int get sessionLimitMinutes => _sessionLimitMinutes;

  BoostStatus get status => _status;
  String get statusMessage => _statusMessage;
  bool get hotspotActive => _hotspotActive;
  bool get screenOn => _screenOn;
  bool get holdingWakeLock => _holdingWakeLock;
  bool get isBoosting =>
      _status == BoostStatus.running || _status == BoostStatus.paused;

  int get totalPings => _totalPings;
  int get successPings => _successPings;
  int get failedPings => _failedPings;
  int get lastLatencyMs => _lastLatencyMs;
  int get lastStatusCode => _lastStatusCode;
  List<PingLog> get logs => List.unmodifiable(_logs);

  /// Time left before the session auto-stops, or null when there is no limit.
  Duration? get sessionRemaining {
    final DateTime? deadline = _sessionDeadline;
    if (deadline == null) return null;
    final Duration left = deadline.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  /// The interval that will actually be used once the screen goes off, after the
  /// mode's floor is applied.
  int get effectiveScreenOffInterval => switch (_screenOffMode) {
        ScreenOffMode.always =>
          _intervalSeconds < alwaysMinInterval ? alwaysMinInterval : _intervalSeconds,
        ScreenOffMode.hotspot => _intervalSeconds,
        ScreenOffMode.pause => 0,
      };

  /// Whether the current settings will make the service hold a wakelock while the
  /// screen is off. Worth surfacing, because that is the expensive part.
  bool get willHoldWakeLock =>
      _screenOffMode != ScreenOffMode.pause &&
      effectiveScreenOffInterval <= wakeLockThreshold;

  /// Loads saved settings and re-attaches to a service that may already be running
  /// from a previous launch. Must complete before the first [toggleBoost].
  Future<void> init() async {
    try {
      _prefs = await SharedPreferences.getInstance();
      _targetUrl = _prefs?.getString(_prefUrl) ?? defaultUrl;
      _intervalSeconds = (_prefs?.getInt(_prefInterval) ?? defaultInterval)
          .clamp(minInterval, maxInterval);
      final String? savedMode = _prefs?.getString(_prefScreenOffMode);
      if (savedMode != null) _screenOffMode = ScreenOffMode.fromWire(savedMode);
      _sessionLimitMinutes =
          (_prefs?.getInt(_prefSessionLimit) ?? defaultSessionLimitMinutes)
              .clamp(0, maxSessionLimitMinutes);
    } catch (e) {
      debugPrint('PingService: could not read preferences: $e');
    }

    if (supportsBackground) {
      _eventSub = _events.receiveBroadcastStream().listen(
            _onServiceEvent,
            onError: (Object e) => debugPrint('PingService: event stream: $e'),
          );
      await _syncFromService();
    }

    _notify();
  }

  // -------------------------------------------------------------- settings

  /// Normalises and stores a target. Returns an error message, or null on success.
  String? setTargetUrl(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return 'Enter a host to ping';

    final String candidate =
        trimmed.startsWith('http://') || trimmed.startsWith('https://')
            ? trimmed
            : 'https://$trimmed';

    final Uri? uri = Uri.tryParse(candidate);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return 'That does not look like a valid URL';
    }
    if (!uri.host.contains('.')) {
      return 'Enter a full host name, e.g. oneapp.hutch.lk';
    }

    if (_targetUrl == uri.toString()) return null;
    _targetUrl = uri.toString();
    _prefs?.setString(_prefUrl, _targetUrl);
    _pushConfig();
    _notify();
    return null;
  }

  void setIntervalSeconds(int seconds) {
    final int clamped = seconds.clamp(minInterval, maxInterval);
    if (clamped == _intervalSeconds) return;
    _intervalSeconds = clamped;
    _prefs?.setInt(_prefInterval, clamped);
    _pushConfig();
    if (!supportsBackground && _status == BoostStatus.running) _restartTimer();
    _notify();
  }

  void setScreenOffMode(ScreenOffMode mode) {
    if (mode == _screenOffMode) return;
    _screenOffMode = mode;
    _prefs?.setString(_prefScreenOffMode, mode.wire);
    _pushConfig();
    _notify();
  }

  void setSessionLimitMinutes(int minutes) {
    final int clamped = minutes.clamp(0, maxSessionLimitMinutes);
    if (clamped == _sessionLimitMinutes) return;
    _sessionLimitMinutes = clamped;
    _prefs?.setInt(_prefSessionLimit, clamped);
    _pushConfig();
    _notify();
  }

  // ----------------------------------------------------------- start / stop

  Future<void> toggleBoost() => isBoosting ? stopBoost() : startBoost();

  Future<void> startBoost() async {
    if (isBoosting) return;

    if (!supportsBackground) {
      _status = BoostStatus.running;
      _statusMessage = 'Foreground only on this platform';
      _failStreak = 0;
      _notify();
      _restartTimer();
      unawaited(_executeLocalPing());
      return;
    }

    // Android 13+ silently refuses to show the service notification without this,
    // and a foreground service with no notification is killed on the spot.
    final bool notificationsAllowed = await _ensureNotificationPermission();
    if (!notificationsAllowed) {
      _status = BoostStatus.error;
      _statusMessage =
          'Notification permission is required to run in the background';
      _notify();
      return;
    }

    try {
      await _channel.invokeMethod<bool>('start', <String, dynamic>{
        'url': _targetUrl,
        'intervalSeconds': _intervalSeconds,
        'screenOffMode': _screenOffMode.wire,
        'sessionLimitMinutes': _sessionLimitMinutes,
      });
      _status = BoostStatus.running;
      _statusMessage = '';
    } on PlatformException catch (e) {
      _status = BoostStatus.error;
      _statusMessage = 'Could not start the background service: ${e.message}';
    }
    _notify();
  }

  Future<void> stopBoost() async {
    _stopTimer();
    _status = BoostStatus.idle;
    _statusMessage = '';
    _failStreak = 0;
    _sessionDeadline = null;
    _holdingWakeLock = false;

    if (supportsBackground) {
      try {
        await _channel.invokeMethod<bool>('stop');
      } on PlatformException catch (e) {
        debugPrint('PingService: stop failed: ${e.message}');
      }
    }
    _notify();
  }

  /// Sends the app to the background without killing it, so the boost keeps running
  /// and the app stays in Recents. Returns false if the platform cannot do it.
  Future<bool> moveToBackground() async {
    if (!supportsBackground) return false;
    try {
      return await _channel.invokeMethod<bool>('moveToBackground') ?? false;
    } on PlatformException catch (e) {
      debugPrint('PingService: moveToBackground failed: ${e.message}');
      return false;
    }
  }

  /// Closes the app for real, clearing it from Recents. Only meaningful once the
  /// boost has been stopped - otherwise use [moveToBackground].
  Future<void> exitApp() async {
    if (!supportsBackground) {
      await SystemNavigator.pop();
      return;
    }
    try {
      await _channel.invokeMethod<bool>('exitApp');
    } on PlatformException catch (e) {
      debugPrint('PingService: exitApp failed: ${e.message}');
      await SystemNavigator.pop();
    }
  }

  void resetStats() {
    _totalPings = 0;
    _successPings = 0;
    _failedPings = 0;
    _lastLatencyMs = 0;
    _lastStatusCode = 0;
    _logs.clear();
    if (supportsBackground) {
      _channel.invokeMethod<bool>('resetStats').catchError((Object e) {
        debugPrint('PingService: resetStats failed: $e');
        return false;
      });
    }
    _notify();
  }

  // ------------------------------------------------- battery optimisation

  Future<bool> isBatteryOptimisationDisabled() async {
    if (!supportsBackground) return true;
    try {
      return await _channel
              .invokeMethod<bool>('isIgnoringBatteryOptimizations') ??
          true;
    } on PlatformException {
      return true;
    }
  }

  Future<void> openBatteryOptimisationSettings() async {
    if (!supportsBackground) return;
    try {
      await _channel.invokeMethod<void>('openBatteryOptimizationSettings');
    } on PlatformException catch (e) {
      debugPrint('PingService: battery settings failed: ${e.message}');
    }
  }

  // ------------------------------------------------------ native plumbing

  Future<bool> _ensureNotificationPermission() async {
    try {
      PermissionStatus status = await Permission.notification.status;
      if (status.isGranted) return true;
      if (status.isPermanentlyDenied) return false;
      status = await Permission.notification.request();
      return status.isGranted;
    } catch (e) {
      debugPrint('PingService: notification permission check failed: $e');
      // Pre-Android 13 has no runtime notification permission; do not block there.
      return true;
    }
  }

  void _pushConfig() {
    if (!supportsBackground || !isBoosting) return;
    _channel.invokeMethod<bool>('updateConfig', <String, dynamic>{
      'url': _targetUrl,
      'intervalSeconds': _intervalSeconds,
      'screenOffMode': _screenOffMode.wire,
      'sessionLimitMinutes': _sessionLimitMinutes,
    }).catchError((Object e) {
      debugPrint('PingService: updateConfig failed: $e');
      return false;
    });
  }

  Future<void> _syncFromService() async {
    try {
      final Map<Object?, Object?>? snapshot =
          await _channel.invokeMapMethod<Object?, Object?>('status');
      if (snapshot != null) _applySnapshot(snapshot);
    } on PlatformException catch (e) {
      debugPrint('PingService: status failed: ${e.message}');
    }
  }

  void _onServiceEvent(dynamic raw) {
    if (raw is! Map) return;
    final Map<Object?, Object?> event = raw.cast<Object?, Object?>();

    if (event['type'] == 'ping') {
      _lastLatencyMs = _asInt(event['latencyMs']);
      _lastStatusCode = _asInt(event['statusCode']);
      _totalPings = _asInt(event['totalPings']);
      _successPings = _asInt(event['successPings']);
      _failedPings = _asInt(event['failedPings']);
      _hotspotActive = event['hotspotActive'] == true;
      _applySessionRemaining(event['sessionRemainingMs']);
      _addLog(
        PingLog(
          timestamp: DateTime.fromMillisecondsSinceEpoch(
            _asInt(event['timestamp']),
          ),
          url: event['url'] as String? ?? _targetUrl,
          statusCode: _lastStatusCode,
          latencyMs: _lastLatencyMs,
          isSuccess: event['success'] == true,
        ),
      );
      _notify();
      return;
    }

    _applySnapshot(event);
    _notify();
  }

  void _applySnapshot(Map<Object?, Object?> s) {
    final bool running = s['running'] == true;
    final bool paused = s['paused'] == true;

    if (running) {
      _status = paused ? BoostStatus.paused : BoostStatus.running;
      _statusMessage = paused ? (s['pauseReason'] as String? ?? '') : '';
    } else if (_status != BoostStatus.error) {
      _status = BoostStatus.idle;
      _statusMessage = s['pauseReason'] as String? ?? '';
    }

    _targetUrl = s['targetUrl'] as String? ?? _targetUrl;
    _intervalSeconds = _asInt(s['intervalSeconds'], _intervalSeconds)
        .clamp(minInterval, maxInterval);
    _screenOffMode = ScreenOffMode.fromWire(s['screenOffMode'] as String?);
    _sessionLimitMinutes = _asInt(s['sessionLimitMinutes'], _sessionLimitMinutes)
        .clamp(0, maxSessionLimitMinutes);
    _hotspotActive = s['hotspotActive'] == true;
    _screenOn = s['screenOn'] != false;
    _holdingWakeLock = s['holdingWakeLock'] == true;
    _totalPings = _asInt(s['totalPings'], _totalPings);
    _successPings = _asInt(s['successPings'], _successPings);
    _failedPings = _asInt(s['failedPings'], _failedPings);
    _lastLatencyMs = _asInt(s['lastLatencyMs'], _lastLatencyMs);
    _lastStatusCode = _asInt(s['lastStatusCode'], _lastStatusCode);

    if (!running) {
      _sessionDeadline = null;
    } else {
      _applySessionRemaining(s['sessionRemainingMs']);
    }
  }

  void _applySessionRemaining(Object? value) {
    final int ms = _asInt(value, -1);
    _sessionDeadline =
        ms < 0 ? null : DateTime.now().add(Duration(milliseconds: ms));
  }

  static int _asInt(Object? value, [int fallback = 0]) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return fallback;
  }

  // ------------------------------------------- local (non-Android) fallback

  void _restartTimer() {
    _stopTimer();
    _timer = Timer.periodic(
      Duration(seconds: _intervalSeconds),
      (_) => unawaited(_executeLocalPing()),
    );
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _executeLocalPing() async {
    // A slow request must never let a second one pile up behind it.
    if (_pingInFlight || _status != BoostStatus.running) return;
    _pingInFlight = true;

    // One client for the whole session so the TCP/TLS connection is reused
    // instead of renegotiated on every single ping.
    _client ??= http.Client();

    final Stopwatch stopwatch = Stopwatch()..start();
    int statusCode = 0;
    bool isSuccess = false;

    try {
      final http.Response response = await _client!
          .head(Uri.parse(_targetUrl))
          .timeout(const Duration(seconds: 5));
      stopwatch.stop();
      statusCode = response.statusCode;
      isSuccess = statusCode < 400;
    } catch (e) {
      stopwatch.stop();
      // A failure is a failure on every platform. Web will fail here whenever the
      // target does not send CORS headers - reporting that honestly is the point.
      statusCode = 0;
      isSuccess = false;
      _client?.close();
      _client = null;
    } finally {
      _pingInFlight = false;
    }

    _failStreak = isSuccess ? 0 : (_failStreak + 1).clamp(0, 3);
    _lastLatencyMs = stopwatch.elapsedMilliseconds;
    _lastStatusCode = statusCode;
    _totalPings++;
    if (isSuccess) {
      _successPings++;
    } else {
      _failedPings++;
    }

    _addLog(
      PingLog(
        timestamp: DateTime.now(),
        url: _targetUrl,
        statusCode: statusCode,
        latencyMs: _lastLatencyMs,
        isSuccess: isSuccess,
      ),
    );

    _statusMessage = _failStreak >= 3
        ? 'Target unreachable - backing off'
        : (supportsBackground ? '' : 'Foreground only on this platform');
    _notify();
  }

  void _addLog(PingLog log) {
    _logs.insert(0, log);
    if (_logs.length > _maxLogs) _logs.removeLast();
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    // Both main() and the root widget can reach this; disposing twice must be safe.
    if (_disposed) return;
    _disposed = true;
    _stopTimer();
    _eventSub?.cancel();
    _eventSub = null;
    _client?.close();
    _client = null;
    super.dispose();
  }
}
