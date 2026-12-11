import 'package:flutter_test/flutter_test.dart';
import 'package:hutch_boost/main.dart';
import 'package:hutch_boost/services/ping_service.dart';

void main() {
  testWidgets('renders the idle boost screen', (WidgetTester tester) async {
    final PingService service = PingService();
    addTearDown(service.dispose);

    await tester.pumpWidget(HutchBoostApp(pingService: service));
    await tester.pump();

    expect(find.text('HUTCH BOOST'), findsOneWidget);
    expect(find.text('START'), findsOneWidget);
    expect(find.text('Idle'), findsOneWidget);
    expect(service.isBoosting, isFalse);
  });

  test('setTargetUrl normalises and validates input', () {
    final PingService service = PingService();
    addTearDown(service.dispose);

    expect(service.setTargetUrl('oneapp.hutch.lk'), isNull);
    expect(service.targetUrl, 'https://oneapp.hutch.lk');

    expect(service.setTargetUrl('  '), isNotNull);
    expect(service.setTargetUrl('localhost'), isNotNull);
    // A rejected value must leave the previous target untouched.
    expect(service.targetUrl, 'https://oneapp.hutch.lk');
  });

  test('screen-off mode round-trips through its wire value', () {
    expect(ScreenOffMode.fromWire('hotspot'), ScreenOffMode.hotspot);
    expect(ScreenOffMode.fromWire('always'), ScreenOffMode.always);
    // Anything unrecognised must fall back to the battery-safe default.
    expect(ScreenOffMode.fromWire('nonsense'), ScreenOffMode.pause);
    expect(ScreenOffMode.fromWire(null), ScreenOffMode.pause);
  });

  test('always mode floors the screen-off interval, hotspot mode does not', () {
    final PingService service = PingService();
    addTearDown(service.dispose);

    service.setIntervalSeconds(15);

    service.setScreenOffMode(ScreenOffMode.always);
    expect(service.effectiveScreenOffInterval, PingService.alwaysMinInterval);

    // A tethered client benefits from the shorter interval, so it is honoured.
    service.setScreenOffMode(ScreenOffMode.hotspot);
    expect(service.effectiveScreenOffInterval, 15);
    expect(service.willHoldWakeLock, isTrue);

    // Long intervals let the CPU sleep between pings.
    service.setIntervalSeconds(120);
    expect(service.willHoldWakeLock, isFalse);

    service.setScreenOffMode(ScreenOffMode.pause);
    expect(service.willHoldWakeLock, isFalse);
  });

  test('defaults are the hotspot-gated mode and a 2h auto-stop', () {
    final PingService service = PingService();
    addTearDown(service.dispose);

    // Hotspot mode is safe as a default: it only pings with the screen off while
    // a tether is actually up.
    expect(service.screenOffMode, ScreenOffMode.hotspot);
    expect(service.sessionLimitMinutes, 120);
  });

  test('session limit is clamped to what Android can honour', () {
    final PingService service = PingService();
    addTearDown(service.dispose);

    expect(service.sessionLimitMinutes, PingService.defaultSessionLimitMinutes);

    service.setSessionLimitMinutes(9999);
    expect(service.sessionLimitMinutes, PingService.maxSessionLimitMinutes);

    service.setSessionLimitMinutes(0);
    expect(service.sessionLimitMinutes, 0);
    expect(service.sessionRemaining, isNull);
  });

  test('interval is clamped to the supported range', () {
    final PingService service = PingService();
    addTearDown(service.dispose);

    service.setIntervalSeconds(1);
    expect(service.intervalSeconds, PingService.minInterval);

    service.setIntervalSeconds(9999);
    expect(service.intervalSeconds, PingService.maxInterval);
  });
}
