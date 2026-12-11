import 'package:flutter/material.dart';

import 'screens/home_screen.dart';
import 'services/ping_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final PingService pingService = PingService();
  // Settings and any already-running background service are restored before the
  // first frame, so the UI never shows a stale "Idle" over a live boost.
  await pingService.init();
  runApp(HutchBoostApp(pingService: pingService));
}

class HutchBoostApp extends StatefulWidget {
  final PingService pingService;

  const HutchBoostApp({super.key, required this.pingService});

  @override
  State<HutchBoostApp> createState() => _HutchBoostAppState();
}

class _HutchBoostAppState extends State<HutchBoostApp> {
  @override
  void dispose() {
    // Only tears down the UI-side listeners. On Android the boost itself lives in
    // the foreground service and deliberately outlives this widget.
    widget.pingService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Hutch Speed Booster',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0D1117),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFF6600),
          secondary: Color(0xFF00E5FF),
          surface: Color(0xFF161B22),
        ),
      ),
      home: HomeScreen(pingService: widget.pingService),
    );
  }
}
