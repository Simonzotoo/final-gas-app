import 'dart:async';

import 'package:flutter/material.dart';

import '../ai_prediction.dart';
import 'AlertScreen.dart';
import 'ai_detection_card.dart';
import 'simulated_banner.dart';

/// Debug builds only: shows the leak alert screen with each AI result so the
/// detection card can be checked without a real leak or fake Firebase data.
class AiPreviewPage extends StatelessWidget {
  const AiPreviewPage({super.key});

  static const samples = [
    ('BOTH', 0.93, 'LPG pattern confirmed', 'Sensor limit and AI agree'),
    ('ML', 0.81, 'Early LPG warning', 'AI spots a leak before the limit'),
    ('RULE', 0.22, 'Possible non-LPG source', 'Limit hit, but it looks like smoke or spray'),
  ];

  void _open(BuildContext context, String trigger, double prob) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => EmergencyAlert(previewTrigger: trigger, previewLpgProb: prob)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('AI alert preview')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const SimulatedBanner(),
          const SizedBox(height: 12),
          const Text(
            'How alerts will look once the AI model is trained on recorded '
            'leak tests. Example values only. No alarm sound, no Firebase data.',
          ),
          const SizedBox(height: 16),
          for (final (trigger, prob, title, sub) in samples)
            Card(
              child: ListTile(
                title: Text(title),
                subtitle: Text('$sub · ${(prob * 100).round()}% LPG'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _open(context, trigger, prob),
              ),
            ),
        ],
      ),
    );
  }
}

/// Launched with --dart-define=AI_PREVIEW=cycle: steps through every sample
/// every few seconds (used to capture screenshots).
class AiPreviewCycle extends StatefulWidget {
  const AiPreviewCycle({super.key});

  @override
  State<AiPreviewCycle> createState() => _AiPreviewCycleState();
}

class _AiPreviewCycleState extends State<AiPreviewCycle> {
  int _i = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 6), (_) {
      setState(() => _i = (_i + 1) % AiPreviewPage.samples.length);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (trigger, prob, _, _) = AiPreviewPage.samples[_i];
    return EmergencyAlert(key: ValueKey(_i), previewTrigger: trigger, previewLpgProb: prob);
  }
}

/// Launched with --dart-define=AI_PREVIEW=dashboard: the home dashboard with
/// each AI state in turn (no model, clean, unusual, LPG).
class AiDashboardCycle extends StatefulWidget {
  const AiDashboardCycle({super.key});

  @override
  State<AiDashboardCycle> createState() => _AiDashboardCycleState();
}

class _AiDashboardCycleState extends State<AiDashboardCycle> {
  static const states = <(double, String, AiPrediction?)>[
    (8, 'SAFE', null),
    (8, 'SAFE', AiPrediction(prob: 0.04, trigger: 'NONE')),
    (31, 'SAFE', AiPrediction(prob: 0.38, trigger: 'NONE')),
    (64, 'SAFE', AiPrediction(prob: 0.88, trigger: 'ML')),
  ];
  int _i = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => setState(() => _i = (_i + 1) % states.length));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF2A2A2A),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          children: [
            const SimulatedBanner(),
            const SizedBox(height: 10),
            for (final (_, _, ai) in states) ...[
              AiDetectionCard(ai: ai),
              const SizedBox(height: 10),
            ],
          ],
        ),
      ),
    );
  }
}
