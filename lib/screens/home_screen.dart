import 'dart:async';

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';

import '../services/ping_service.dart';

const Color _kBackground = Color(0xFF0D1117);
const Color _kSurface = Color(0xFF161B22);
const Color _kOrange = Color(0xFFFF6600);
const Color _kCyan = Color(0xFF00E5FF);
const Color _kGreen = Color(0xFF00E676);
const Color _kAmber = Color(0xFFFFB300);

class HomeScreen extends StatefulWidget {
  final PingService pingService;

  const HomeScreen({super.key, required this.pingService});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnimation;
  late final TextEditingController _urlController;
  final FocusNode _urlFocus = FocusNode();

  bool _batteryOptimised = false;
  Timer? _countdownTicker;

  PingService get _service => widget.pingService;

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController(text: _service.targetUrl);

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    );

    _pulseAnimation = Tween<double>(begin: 1.0, end: 1.12).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );

    _service.addListener(_onServiceChanged);
    _syncPulse();
    _syncCountdownTicker();
    _checkBatteryOptimisation();
  }

  @override
  void dispose() {
    _service.removeListener(_onServiceChanged);
    _countdownTicker?.cancel();
    _pulseController.dispose();
    _urlController.dispose();
    _urlFocus.dispose();
    super.dispose();
  }

  void _onServiceChanged() {
    if (!mounted) return;
    _syncPulse();
    _syncCountdownTicker();
    if (_urlController.text.trim() != _service.targetUrl &&
        !_urlFocus.hasFocus) {
      _urlController.text = _service.targetUrl;
    }
  }

  /// The animation only runs while pings are actually going out. Leaving it
  /// repeating forever kept the whole app rendering at 60fps while idle.
  void _syncPulse() {
    final bool shouldPulse = _service.status == BoostStatus.running;
    if (shouldPulse && !_pulseController.isAnimating) {
      _pulseController.repeat(reverse: true);
    } else if (!shouldPulse && _pulseController.isAnimating) {
      _pulseController.stop();
      _pulseController.value = 0;
    }
  }

  /// While paused there are no pings to carry a fresh countdown, so drive the
  /// remaining-time label from a local tick instead.
  void _syncCountdownTicker() {
    final bool needed = _service.isBoosting && _service.sessionRemaining != null;
    if (needed && _countdownTicker == null) {
      _countdownTicker = Timer.periodic(
        const Duration(seconds: 30),
        (_) {
          if (mounted) setState(() {});
        },
      );
    } else if (!needed && _countdownTicker != null) {
      _countdownTicker!.cancel();
      _countdownTicker = null;
    }
  }

  static String _formatDuration(Duration d) {
    final int hours = d.inHours;
    final int minutes = d.inMinutes.remainder(60);
    if (hours > 0) return '${hours}h ${minutes}m';
    if (d.inMinutes > 0) return '${d.inMinutes}m';
    return 'under a minute';
  }

  Future<void> _checkBatteryOptimisation() async {
    final bool disabled = await _service.isBatteryOptimisationDisabled();
    if (!mounted) return;
    setState(() => _batteryOptimised = !disabled);
  }

  void _toast(String message, {Color? color}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 3),
          backgroundColor: color ?? _kSurface,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  Future<void> _minimise() async {
    final bool moved = await _service.moveToBackground();
    if (!moved) {
      _toast('This platform cannot run the boost in the background.');
    }
  }

  Future<void> _handleBack() async {
    if (_service.isBoosting) {
      await _minimise();
    } else {
      await _showExitDialog();
    }
  }

  Future<void> _showExitDialog() async {
    final bool boosting = _service.isBoosting;
    final bool? stop = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: _kSurface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: <Widget>[
            const Icon(Icons.power_settings_new, color: _kOrange),
            const SizedBox(width: 10),
            Text(
              'Exit',
              style: GoogleFonts.outfit(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        content: Text(
          boosting
              ? 'Minimise to keep the keep-alive running in the background, or '
                  'stop it and close the app.'
              : 'Close the app?',
          style: GoogleFonts.outfit(color: Colors.white70, fontSize: 14),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(null),
            child: const Text('Cancel',
                style: TextStyle(color: Colors.white54)),
          ),
          if (boosting)
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Minimise', style: TextStyle(color: _kCyan)),
            ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              shape:
                  RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              boosting ? 'Stop & Exit' : 'Exit',
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );

    if (stop == null) return;
    if (stop) {
      // Stop the service first so nothing survives the activity going away.
      await _service.stopBoost();
      await _service.exitApp();
    } else {
      await _minimise();
    }
  }

  void _saveUrl() {
    _urlFocus.unfocus();
    final String? error = _service.setTargetUrl(_urlController.text);
    if (error != null) {
      _toast(error, color: Colors.redAccent);
      return;
    }
    _urlController.text = _service.targetUrl;
    _toast('Target saved: ${_service.targetUrl}', color: _kGreen);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
        backgroundColor: _kBackground,
        appBar: _buildAppBar(),
        body: SafeArea(
          child: ListenableBuilder(
            listenable: _service,
            builder: (BuildContext context, Widget? child) => _buildBody(),
          ),
        ),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar() {
    return AppBar(
      backgroundColor: Colors.transparent,
      elevation: 0,
      title: Row(
        children: <Widget>[
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: _kOrange.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(12),
            ),
            child: const Icon(Icons.bolt, color: _kOrange, size: 22),
          ),
          const SizedBox(width: 8),
          Text(
            'HUTCH BOOST',
            style: GoogleFonts.outfit(
              fontWeight: FontWeight.bold,
              letterSpacing: 1.1,
              fontSize: 18,
              color: Colors.white,
            ),
          ),
        ],
      ),
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.refresh, color: Colors.white54),
          tooltip: 'Reset stats',
          onPressed: _service.resetStats,
        ),
        IconButton(
          icon: const Icon(Icons.close_rounded, color: Colors.redAccent),
          tooltip: 'Exit',
          onPressed: _showExitDialog,
        ),
      ],
    );
  }

  Widget _buildBody() {
    final PingService service = _service;
    final BoostStatus status = service.status;

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Column(
        children: <Widget>[
          if (!service.supportsBackground) _buildNotice(
            icon: Icons.info_outline,
            color: _kAmber,
            text: 'Background running is only available on Android. Here the '
                'keep-alive stops when the app leaves the screen.',
          ),
          if (_batteryOptimised && service.supportsBackground) _buildNotice(
            icon: Icons.battery_alert,
            color: _kAmber,
            text: 'Android battery optimisation may stop the keep-alive. Tap '
                'to exempt Hutch Boost.',
            onTap: () async {
              await service.openBatteryOptimisationSettings();
              await _checkBatteryOptimisation();
            },
          ),
          if (service.supportsBackground &&
              service.screenOffMode == ScreenOffMode.hotspot &&
              service.isBoosting)
            _buildNotice(
              icon: service.hotspotActive
                  ? Icons.wifi_tethering
                  : Icons.wifi_tethering_off,
              color: service.hotspotActive ? _kGreen : _kAmber,
              text: service.hotspotActive
                  ? 'Hotspot detected - the keep-alive carries on with the '
                      'screen locked.'
                  : 'No hotspot detected. If yours is on and this still says '
                      'no, your ROM hides the tether interface - use "Always '
                      'keep alive" instead.',
            ),
          if (status == BoostStatus.error) _buildNotice(
            icon: Icons.error_outline,
            color: Colors.redAccent,
            text: service.statusMessage,
          ),

          const SizedBox(height: 6),
          _buildTargetBadge(service, status),
          const SizedBox(height: 30),
          _buildBoostButton(service, status),
          const SizedBox(height: 14),
          _buildStatusLine(service, status),
          const SizedBox(height: 24),
          _buildStatsRow(service),
          const SizedBox(height: 22),
          _buildSettingsCard(service),
          const SizedBox(height: 22),
          _buildLogs(service),
          const SizedBox(height: 16),
        ],
      ),
    );
  }

  Widget _buildNotice({
    required IconData icon,
    required Color color,
    required String text,
    VoidCallback? onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.withValues(alpha: 0.4)),
          ),
          child: Row(
            children: <Widget>[
              Icon(icon, color: color, size: 18),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  text,
                  style: GoogleFonts.outfit(color: Colors.white70, fontSize: 12.5),
                ),
              ),
              if (onTap != null)
                const Icon(Icons.chevron_right, color: Colors.white38, size: 18),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTargetBadge(PingService service, BoostStatus status) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: _kSurface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.cell_tower,
            size: 16,
            color: _statusColour(status),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              service.targetUrl,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.firaCode(color: Colors.white70, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBoostButton(PingService service, BoostStatus status) {
    final bool boosting = service.isBoosting;
    final Color colour = _statusColour(status);

    return GestureDetector(
      onTap: service.toggleBoost,
      child: AnimatedBuilder(
        animation: _pulseAnimation,
        builder: (BuildContext context, Widget? child) => Transform.scale(
          scale: status == BoostStatus.running ? _pulseAnimation.value : 1.0,
          child: child,
        ),
        child: Container(
          width: 180,
          height: 180,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: <Color>[colour, Color.lerp(colour, Colors.black, 0.35)!],
            ),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: colour.withValues(alpha: boosting ? 0.5 : 0.3),
                blurRadius: boosting ? 30 : 18,
                spreadRadius: boosting ? 6 : 2,
              ),
            ],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(
                boosting
                    ? Icons.power_settings_new
                    : Icons.play_arrow_rounded,
                size: 60,
                color: Colors.white,
              ),
              const SizedBox(height: 4),
              Text(
                boosting ? 'STOP' : 'START',
                style: GoogleFonts.outfit(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.5,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStatusLine(PingService service, BoostStatus status) {
    final String label;
    switch (status) {
      case BoostStatus.running:
        label = 'Keep-alive active - every ${service.intervalSeconds}s';
      case BoostStatus.paused:
        label = service.statusMessage.isEmpty ? 'Paused' : service.statusMessage;
      case BoostStatus.error:
        label = service.statusMessage;
      case BoostStatus.idle:
        label = 'Idle';
    }

    final Duration? remaining = service.sessionRemaining;
    return Column(
      children: <Widget>[
        Text(
          label,
          textAlign: TextAlign.center,
          style: GoogleFonts.outfit(color: _statusColour(status), fontSize: 13.5),
        ),
        if (service.isBoosting && remaining != null) ...<Widget>[
          const SizedBox(height: 4),
          Text(
            'Auto-stops in ${_formatDuration(remaining)}',
            textAlign: TextAlign.center,
            style: GoogleFonts.outfit(color: Colors.white38, fontSize: 12),
          ),
        ],
      ],
    );
  }

  Color _statusColour(BoostStatus status) {
    switch (status) {
      case BoostStatus.running:
        return _kGreen;
      case BoostStatus.paused:
        return _kAmber;
      case BoostStatus.error:
        return Colors.redAccent;
      case BoostStatus.idle:
        return _kOrange;
    }
  }

  Widget _buildStatsRow(PingService service) {
    return Row(
      children: <Widget>[
        Expanded(
          child: _StatCard(
            title: 'LATENCY',
            value: service.lastLatencyMs > 0
                ? '${service.lastLatencyMs} ms'
                : '--',
            icon: Icons.speed,
            colour: _kCyan,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _StatCard(
            title: 'PINGS',
            value: '${service.totalPings}',
            icon: Icons.swap_vert_rounded,
            colour: const Color(0xFFFFD600),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _StatCard(
            title: 'FAILED',
            value: '${service.failedPings}',
            icon: service.failedPings == 0
                ? Icons.check_circle_outline
                : Icons.error_outline,
            colour: service.failedPings == 0 ? _kGreen : Colors.redAccent,
          ),
        ),
      ],
    );
  }

  Widget _buildSettingsCard(PingService service) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: _kSurface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            'Ping interval: ${service.intervalSeconds}s',
            style: GoogleFonts.outfit(
              color: Colors.white,
              fontWeight: FontWeight.w600,
              fontSize: 15,
            ),
          ),
          Slider(
            value: service.intervalSeconds
                .clamp(PingService.minInterval, PingService.maxInterval)
                .toDouble(),
            min: PingService.minInterval.toDouble(),
            max: PingService.maxInterval.toDouble(),
            divisions:
                (PingService.maxInterval - PingService.minInterval) ~/ 5,
            label: '${service.intervalSeconds}s',
            activeColor: _kOrange,
            inactiveColor: Colors.white10,
            onChanged: (double value) =>
                service.setIntervalSeconds(value.round()),
          ),
          Text(
            'Below ~20s the extra pings cost battery without holding the radio '
            'any warmer.',
            style: GoogleFonts.outfit(color: Colors.white38, fontSize: 11.5),
          ),
          const Divider(color: Colors.white10, height: 26),
          if (service.supportsBackground) ...<Widget>[
            _buildScreenOffModes(service),
            const Divider(color: Colors.white10, height: 26),
            _buildSessionLimit(service),
            const Divider(color: Colors.white10, height: 26),
          ],
          Text(
            'Target host',
            style: GoogleFonts.outfit(color: Colors.white70, fontSize: 13),
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  controller: _urlController,
                  focusNode: _urlFocus,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  onSubmitted: (_) => _saveUrl(),
                  style: GoogleFonts.firaCode(color: Colors.white, fontSize: 13),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: _kBackground,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: const BorderSide(color: Colors.white24),
                    ),
                    hintText: PingService.defaultUrl,
                    hintStyle: const TextStyle(color: Colors.white24),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: _kOrange,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: _saveUrl,
                child: const Text('Save',
                    style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildScreenOffModes(PingService service) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          'When the screen is off',
          style: GoogleFonts.outfit(
            color: Colors.white,
            fontWeight: FontWeight.w600,
            fontSize: 15,
          ),
        ),
        const SizedBox(height: 4),
        for (final ScreenOffMode mode in ScreenOffMode.values)
          _ModeOption(
            mode: mode,
            selected: service.screenOffMode == mode,
            title: _modeTitle(mode),
            subtitle: _modeSubtitle(mode, service),
            onTap: () => service.setScreenOffMode(mode),
          ),
        if (service.willHoldWakeLock)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'At ${service.effectiveScreenOffInterval}s the app has to keep the '
              'CPU awake between pings. That is the expensive setting - the '
              'auto-stop below is what keeps it from running all night.',
              style: GoogleFonts.outfit(color: _kAmber, fontSize: 11.5),
            ),
          ),
      ],
    );
  }

  String _modeTitle(ScreenOffMode mode) => switch (mode) {
        ScreenOffMode.pause => 'Pause (best battery)',
        ScreenOffMode.hotspot => 'Keep alive while hotspot is on',
        ScreenOffMode.always => 'Always keep alive',
      };

  String _modeSubtitle(ScreenOffMode mode, PingService service) =>
      switch (mode) {
        ScreenOffMode.pause => 'Stops pinging until you wake the phone.',
        ScreenOffMode.hotspot => service.hotspotActive
            ? 'Hotspot or tether detected. Pings continue at '
                '${service.intervalSeconds}s while it stays up.'
            : 'No hotspot detected right now. Pings resume automatically when '
                'you turn one on.',
        ScreenOffMode.always =>
          'Pings no matter what, at a minimum of '
              '${PingService.alwaysMinInterval}s.',
      };

  Widget _buildSessionLimit(PingService service) {
    return Row(
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                'Auto-stop after',
                style: GoogleFonts.outfit(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                  fontSize: 15,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                service.sessionLimitMinutes == 0
                    ? 'No limit. Android still cuts the service off after 6h.'
                    : 'A forgotten boost cannot drain the battery past this.',
                style: GoogleFonts.outfit(color: Colors.white38, fontSize: 11.5),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        DropdownButton<int>(
          value: service.sessionLimitMinutes,
          dropdownColor: _kSurface,
          underline: const SizedBox.shrink(),
          style: GoogleFonts.outfit(color: Colors.white, fontSize: 14),
          items: <DropdownMenuItem<int>>[
            for (final int minutes in PingService.sessionLimitChoices)
              DropdownMenuItem<int>(
                value: minutes,
                child: Text(_sessionLimitLabel(minutes)),
              ),
          ],
          onChanged: (int? value) {
            if (value != null) service.setSessionLimitMinutes(value);
          },
        ),
      ],
    );
  }

  static String _sessionLimitLabel(int minutes) {
    if (minutes == 0) return 'Never';
    if (minutes < 60) return '${minutes}m';
    return '${minutes ~/ 60}h';
  }

  Widget _buildLogs(PingService service) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          'RECENT PINGS',
          style: GoogleFonts.outfit(
            color: Colors.white54,
            fontSize: 13,
            fontWeight: FontWeight.bold,
            letterSpacing: 1.1,
          ),
        ),
        const SizedBox(height: 10),
        Container(
          height: 180,
          decoration: BoxDecoration(
            color: const Color(0xFF090C10),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white10),
          ),
          child: service.logs.isEmpty
              ? Center(
                  child: Text(
                    'Press START to begin the keep-alive',
                    style: GoogleFonts.outfit(
                        color: Colors.white30, fontSize: 13),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(10),
                  itemCount: service.logs.length,
                  separatorBuilder: (BuildContext context, int index) =>
                      const Divider(color: Colors.white10, height: 8),
                  itemBuilder: (BuildContext context, int index) {
                    final PingLog log = service.logs[index];
                    return _LogRow(log: log);
                  },
                ),
        ),
      ],
    );
  }
}

class _LogRow extends StatelessWidget {
  final PingLog log;

  const _LogRow({required this.log});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Text(
          '[${DateFormat('HH:mm:ss').format(log.timestamp)}]',
          style: GoogleFonts.firaCode(color: Colors.white38, fontSize: 11),
        ),
        const SizedBox(width: 8),
        Icon(
          log.isSuccess ? Icons.check_circle : Icons.error_outline,
          size: 14,
          color: log.isSuccess ? _kGreen : Colors.redAccent,
        ),
        const SizedBox(width: 8),
        Text(
          log.statusCode > 0 ? '${log.statusCode}' : 'ERR',
          style: GoogleFonts.firaCode(
            color: log.isSuccess ? Colors.white70 : Colors.redAccent,
            fontSize: 11,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            log.url,
            overflow: TextOverflow.ellipsis,
            style: GoogleFonts.firaCode(color: Colors.white54, fontSize: 11),
          ),
        ),
        Text(
          '${log.latencyMs}ms',
          style: GoogleFonts.firaCode(color: _kCyan, fontSize: 11),
        ),
      ],
    );
  }
}

class _StatCard extends StatelessWidget {
  final String title;
  final String value;
  final IconData icon;
  final Color colour;

  const _StatCard({
    required this.title,
    required this.value,
    required this.icon,
    required this.colour,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 10),
      decoration: BoxDecoration(
        color: _kSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white10),
      ),
      child: Column(
        children: <Widget>[
          Icon(icon, color: colour, size: 20),
          const SizedBox(height: 6),
          FittedBox(
            child: Text(
              value,
              style: GoogleFonts.outfit(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 16,
              ),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            title,
            style: GoogleFonts.outfit(
              color: Colors.white38,
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.8,
            ),
          ),
        ],
      ),
    );
  }
}

class _ModeOption extends StatelessWidget {
  final ScreenOffMode mode;
  final bool selected;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _ModeOption({
    required this.mode,
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              selected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              size: 18,
              color: selected ? _kOrange : Colors.white38,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: GoogleFonts.outfit(
                      color: Colors.white,
                      fontSize: 13.5,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: GoogleFonts.outfit(
                      color: Colors.white38,
                      fontSize: 11.5,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
