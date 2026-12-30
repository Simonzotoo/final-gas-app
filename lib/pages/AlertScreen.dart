import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/material.dart';
import '../notification_service.dart';
import 'emergency_call_sheet.dart';
import 'simulated_banner.dart';
import '../reading_age.dart';

class EmergencyAlert extends StatefulWidget {
  const EmergencyAlert({super.key, this.previewTrigger, this.previewLpgProb});

  /// Debug preview only: show the AI detection card with these values, with no
  /// alarm sound and no Firebase connection. Null in normal use.
  final String? previewTrigger;
  final double? previewLpgProb;

  bool get isPreview => previewTrigger != null;

  /// True while an [EmergencyAlert] route is on the stack (prevents duplicate pushes).
  static bool isRouteActive = false;

  @override
  State<EmergencyAlert> createState() => _EmergencyAlertState();
}

class _EmergencyAlertState extends State<EmergencyAlert> {
  late final AudioPlayer _audioPlayer;
  StreamSubscription<DatabaseEvent>? _gasSub;

  bool _isPlaying = false;
  bool _playerReleased = false;
  /// Latest snapshot says concentration / status are no longer in emergency range.
  bool _readingsSafe = false;
  /// User turned alarm off manually — do not auto-restart if danger returns.
  bool _userSilencedAlarm = false;

  /// What raised the alarm on the device: RULE, ML, BOTH or NONE.
  /// Null for records from firmware without these fields.
  String? _trigger;
  /// On-device model's LPG likelihood, 0..1. Null when no model is running.
  double? _lpgProb;
  /// When the detector took the latest reading; null if unknown.
  DateTime? _readingAt;

  @override
  void initState() {
    super.initState();
    if (widget.isPreview) {
      _trigger = widget.previewTrigger;
      _lpgProb = widget.previewLpgProb;
      _audioPlayer = AudioPlayer();
      unawaited(_audioPlayer.dispose());
      _playerReleased = true;
      return;
    }
    EmergencyAlert.isRouteActive = true;
    // The dashboard shows a red "GAS LEAK DETECTED" banner just before opening
    // this screen. This screen already says it, and the banner would sit on top
    // of the Call Emergency Services button, so clear it once we are visible.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ScaffoldMessenger.of(context).clearSnackBars();
    });
    _audioPlayer = AudioPlayer();
    _playAlarmSound();
    _subscribeGasHistory();
  }

  void _subscribeGasHistory() {
    _gasSub = FirebaseDatabase.instance.ref('GasHistory').onValue.listen(
      (event) {
        final data = event.snapshot.value;
        if (data == null || data is! Map) return;

        final entries = data.entries.toList();
        if (entries.isEmpty) return;
        entries.sort((a, b) => a.key.compareTo(b.key));
        final latest = entries.last.value;
        if (latest is! Map) return;

        final gas2 = latest['Gas2'];
        final statusField = latest['Status']?.toString() ?? 'Unknown';
        if (gas2 is! num) return;

        final pct = (gas2.toDouble() / 2750.0).clamp(0.0, 1.0) * 100.0;
        final dangerous =
            pct >= 100.0 || statusField.toUpperCase() == 'LEAKAGE';

        if (!mounted) return;

        final trigger = latest['Trigger']?.toString().toUpperCase();
        final prob = latest['LpgProb'];
        final lpgProb = prob is num ? prob.toDouble().clamp(0.0, 1.0) : null;
        final readingAt = ReadingAge.parse(latest['DateTime']);
        if (trigger != _trigger || lpgProb != _lpgProb || readingAt != _readingAt) {
          setState(() {
            _trigger = trigger;
            _lpgProb = lpgProb;
            _readingAt = readingAt;
          });
        }

        if (!dangerous) {
          _onReadingsNoLongerDangerous(pct, statusField);
        } else {
          _onReadingsDangerousAgain();
        }
      },
      onError: (_) {},
    );
  }

  void _onReadingsNoLongerDangerous(double pct, String statusField) {
    final u = statusField.toUpperCase();
    if (pct < 100.0 && u != 'LEAKAGE') {
      unawaited(NotificationService().resetGasAlertSoundCooldown());
    }
    if (_readingsSafe) return;
    unawaited(_stopPlaybackOnly());
    if (!mounted) return;
    setState(() {
      _readingsSafe = true;
      _isPlaying = false;
    });
  }

  void _onReadingsDangerousAgain() {
    if (_userSilencedAlarm || _playerReleased || !mounted) return;
    if (!_readingsSafe) return;
    setState(() => _readingsSafe = false);
    _playAlarmSound();
  }

  Future<void> _releasePlayer() async {
    if (_playerReleased) return;
    _playerReleased = true;
    try {
      await _audioPlayer.stop();
    } catch (_) {}
    try {
      await _audioPlayer.dispose();
    } catch (_) {}
  }

  @override
  void dispose() {
    if (!widget.isPreview) EmergencyAlert.isRouteActive = false;
    _gasSub?.cancel();
    unawaited(_releasePlayer());
    super.dispose();
  }

  Future<void> _playAlarmSound() async {
    if (_playerReleased || !mounted || _readingsSafe) return;
    try {
      if (Platform.isIOS || Platform.isMacOS) {
        await _audioPlayer.setAudioContext(
          AudioContext(
            iOS: AudioContextIOS(
              category: AVAudioSessionCategory.playback,
              options: const {AVAudioSessionOptions.mixWithOthers},
            ),
          ),
        );
      } else if (Platform.isAndroid) {
        await _audioPlayer.setAudioContext(
          AudioContext(
            android: const AudioContextAndroid(
              isSpeakerphoneOn: true,
              stayAwake: true,
              contentType: AndroidContentType.sonification,
              usageType: AndroidUsageType.alarm,
              audioFocus: AndroidAudioFocus.gainTransientMayDuck,
            ),
          ),
        );
      }
      await _audioPlayer.setReleaseMode(ReleaseMode.loop);
      await _audioPlayer.setVolume(1.0);
      await _audioPlayer.play(AssetSource('sounds/alarm.wav'));
      if (mounted) {
        setState(() => _isPlaying = true);
      }
    } catch (e) {
      debugPrint('Alarm sound error: $e');
    }
  }

  Future<void> _stopPlaybackOnly() async {
    if (_playerReleased || !mounted) return;
    try {
      await _audioPlayer.stop();
    } catch (_) {}
  }

  Future<void> _leaveScreen() async {
    await _releasePlayer();
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Pop only — do not pushReplacement(MainScreen): that stacks a second MainScreen
      // and Firebase listeners, which re-opens EmergencyAlert and doubles alarm audio.
      Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) {
          unawaited(_releasePlayer());
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF1A1A1A),
        appBar: AppBar(
          backgroundColor: const Color(0xFF1A1A1A),
          elevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back, color: Colors.white, size: 28),
            onPressed: _leaveScreen,
          ),
          title: Text(
            _readingsSafe ? 'STATUS UPDATE' : 'EMERGENCY',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.bold,
              letterSpacing: 2,
            ),
          ),
          centerTitle: true,
          actions: [
            IconButton(
              icon: Icon(
                _isPlaying ? Icons.volume_up : Icons.volume_off,
                color: Colors.white,
                size: 32,
              ),
              onPressed: () async {
                if (_playerReleased) return;
                if (_isPlaying) {
                  await _stopPlaybackOnly();
                  if (mounted) {
                    setState(() {
                      _isPlaying = false;
                      _userSilencedAlarm = true;
                    });
                  }
                } else {
                  _userSilencedAlarm = false;
                  if (!_readingsSafe) {
                    await _playAlarmSound();
                  }
                }
              },
            ),
          ],
        ),
        body: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              children: [
                if (widget.isPreview) const SimulatedBanner(),
                const SizedBox(height: 20),
                Text(
                  _readingsSafe
                      ? 'Readings back in\nsafe range'
                      : 'DANGER: Gas Leak\nDetected',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: _readingsSafe
                        ? const Color(0xFF81C784)
                        : Colors.white,
                    fontSize: 32,
                    fontWeight: FontWeight.bold,
                    height: 1.2,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  _readingsSafe
                      ? 'The alarm has been silenced. You can return to the dashboard when ready.'
                      : 'Act Immediately! Your safety is at risk.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.8),
                    fontSize: 16,
                  ),
                ),
                if (!widget.isPreview && ReadingAge.isStale(_readingAt)) ...[
                  const SizedBox(height: 16),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF4E342E),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      'This reading is from ${ReadingAge.describe(_readingAt!)}. '
                      'The detector has stopped sending updates, so the leak may '
                      'still be there. Treat it as real until you have checked safely.',
                      style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.35),
                    ),
                  ),
                ],
                if (!_readingsSafe) ..._buildDetectionCard(),
                const SizedBox(height: 30),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: _readingsSafe
                        ? const Color(0xFF1B3D2F)
                        : const Color(0xFF2D4A43),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _readingsSafe ? 'Next steps' : 'Safety Instructions',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 20),
                      if (_readingsSafe) ...[
                        _buildInstruction(
                          icon: Icons.info_outline,
                          text:
                              'Stay alert until you are sure the area is fully safe.',
                        ),
                        const SizedBox(height: 16),
                        _buildInstruction(
                          icon: Icons.home,
                          text:
                              'Use the back button to return to the home dashboard.',
                        ),
                      ] else ...[
                        _buildInstruction(
                          icon: Icons.power_settings_new,
                          text:
                              'Do NOT use electronics or light switches.',
                        ),
                        const SizedBox(height: 16),
                        _buildInstruction(
                          icon: Icons.local_fire_department,
                          text:
                              'Extinguish all open flames immediately.',
                        ),
                        const SizedBox(height: 16),
                        _buildInstruction(
                          icon: Icons.window,
                          text:
                              'Open all windows and doors for ventilation.',
                        ),
                        const SizedBox(height: 16),
                        _buildInstruction(
                          icon: Icons.directions_run,
                          text: 'Evacuate the premises immediately.',
                        ),
                        const SizedBox(height: 16),
                        _buildInstruction(
                          icon: Icons.gas_meter,
                          text:
                              'Turn off the gas supply IF safe to do so.',
                        ),
                      ],
                    ],
                  ),
                ),
                if (!_readingsSafe) ...[
                  const SizedBox(height: 30),
                  SizedBox(
                    width: double.infinity,
                    height: 60,
                    child: ElevatedButton(
                      onPressed: () => showEmergencyCallSheet(context),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFF5F5DC),
                        foregroundColor: const Color(0xFFE53935),
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.phone, size: 24),
                          SizedBox(width: 12),
                          Text(
                            'Call Emergency Services',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 20),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Explains which detector raised the alarm. Shown only when the device runs
  /// the on-device model (LpgProb present). It never downgrades the alarm:
  /// the safety instructions below stay the same in every case.
  List<Widget> _buildDetectionCard() {
    final prob = _lpgProb;
    final trigger = _trigger;
    if (prob == null || trigger == null) return const [];

    final pct = (prob * 100).round();
    final String title;
    final String body;
    final Color accent;
    final IconData icon;
    switch (trigger) {
      case 'BOTH':
        title = 'LPG pattern confirmed';
        body = 'The sensor limit was exceeded and the AI model recognises '
            'an LPG leak pattern.';
        accent = const Color(0xFFE53935);
        icon = Icons.verified;
      case 'ML':
        title = 'Early LPG warning';
        body = 'Readings have not reached the alarm limit yet, but the AI '
            'model recognises an LPG leak pattern. Act now.';
        accent = const Color(0xFFFF7043);
        icon = Icons.trending_up;
      case 'RULE':
        title = 'Possible non-LPG source';
        body = 'The sensor limit was exceeded, but the pattern looks less '
            'like LPG. It may be cooking smoke or a spray. Treat it as a '
            'real leak until you have checked safely.';
        accent = const Color(0xFFFDB913);
        icon = Icons.help_outline;
      default:
        return const [];
    }

    return [
      const SizedBox(height: 24),
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: const Color(0xFF262626),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: accent.withOpacity(0.7), width: 1.5),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: accent, size: 26),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      color: accent,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              body,
              style: TextStyle(
                color: Colors.white.withOpacity(0.9),
                fontSize: 15,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Text(
                  'LPG likelihood',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.7),
                    fontSize: 14,
                  ),
                ),
                const Spacer(),
                Text(
                  '$pct%',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: prob,
                minHeight: 8,
                backgroundColor: Colors.white.withOpacity(0.12),
                valueColor: AlwaysStoppedAnimation<Color>(accent),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Source: ${switch (trigger) {
                'BOTH' => 'sensor limit + AI model',
                'ML' => 'AI model',
                _ => 'sensor limit',
              }}',
              style: TextStyle(
                color: Colors.white.withOpacity(0.55),
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    ];
  }

  Widget _buildInstruction({required IconData icon, required String text}) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          icon,
          color: const Color(0xFFE8F447),
          size: 28,
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              height: 1.4,
            ),
          ),
        ),
      ],
    );
  }
}
