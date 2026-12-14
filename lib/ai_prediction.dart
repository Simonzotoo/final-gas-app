import 'package:flutter/material.dart';

/// The detector's on-device AI result attached to one GasHistory record.
///
/// Firmware with a trained model uploads `LpgProb` (0..1) and `Trigger`
/// (NONE, RULE, ML or BOTH). Records without `LpgProb` come from a detector
/// that has no model yet, so [fromRecord] returns null for them.
class AiPrediction {
  const AiPrediction({required this.prob, required this.trigger});

  final double prob;
  final String trigger;

  static AiPrediction? fromRecord(Map<dynamic, dynamic> record) {
    final p = record['LpgProb'];
    if (p is! num) return null;
    return AiPrediction(
      prob: p.toDouble().clamp(0.0, 1.0),
      trigger: (record['Trigger']?.toString() ?? 'NONE').toUpperCase(),
    );
  }

  int get percent => (prob * 100).round();

  /// The model itself decided "LPG" (its trained threshold lives on the
  /// detector, so we trust the Trigger field rather than guess a cut-off).
  bool get modelFlagged => trigger == 'ML' || trigger == 'BOTH';

  AiLevel get level {
    if (modelFlagged) return AiLevel.lpg;
    if (prob >= 0.25) return AiLevel.unusual;
    return AiLevel.clean;
  }

  String get label => switch (level) {
        AiLevel.lpg => 'LPG leak pattern',
        AiLevel.unusual => 'Unusual reading, watching',
        AiLevel.clean => 'Air looks normal',
      };

  /// One-line explanation for the dashboard.
  String get detail => switch (level) {
        AiLevel.lpg => trigger == 'BOTH'
            ? 'The AI and the sensor limit both point to an LPG leak.'
            : 'The AI sees an LPG pattern before the sensor limit is reached.',
        AiLevel.unusual => trigger == 'RULE'
            ? 'The sensor limit was crossed, but the pattern looks less like LPG.'
            : 'Something changed in the air, but it does not look like LPG yet.',
        AiLevel.clean => 'No LPG pattern in the latest readings.',
      };

  Color get color => switch (level) {
        AiLevel.lpg => const Color(0xFFE53935),
        AiLevel.unusual => const Color(0xFFFDB913),
        AiLevel.clean => const Color(0xFF00C853),
      };

  IconData get icon => switch (level) {
        AiLevel.lpg => Icons.warning_amber_rounded,
        AiLevel.unusual => Icons.visibility,
        AiLevel.clean => Icons.check_circle,
      };
}

enum AiLevel { clean, unusual, lpg }

/// Small pill used in history rows: "AI 12%".
class AiChip extends StatelessWidget {
  const AiChip(this.ai, {super.key});
  final AiPrediction ai;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: ai.color.withOpacity(0.15),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: ai.color.withOpacity(0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.auto_awesome, size: 13, color: ai.color),
          const SizedBox(width: 4),
          Text(
            'AI ${ai.percent}% LPG',
            style: TextStyle(color: ai.color, fontSize: 12, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}
