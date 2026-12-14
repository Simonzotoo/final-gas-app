import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../ai_prediction.dart';
import '../theme_provider.dart';

/// Dashboard card with the detector's latest AI result, or a note that the
/// model is not active yet.
class AiDetectionCard extends StatelessWidget {
  const AiDetectionCard({super.key, this.ai});
  final AiPrediction? ai;

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);
    final accent = ai?.color ?? themeProvider.textSecondaryColor;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      decoration: BoxDecoration(
        color: themeProvider.cardBackgroundColor,
        borderRadius: BorderRadius.circular(20),
        border: ai != null && ai!.level != AiLevel.clean
            ? Border.all(color: accent.withOpacity(0.7), width: 1.5)
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome, color: themeProvider.accentColor, size: 36),
              const Spacer(),
              if (ai != null)
                Text(
                  '${ai!.percent}%',
                  style: TextStyle(color: accent, fontSize: 28, fontWeight: FontWeight.bold),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            'AI Detection',
            style: TextStyle(
              color: themeProvider.textPrimaryColor,
              fontSize: 20,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          if (ai == null)
            Text(
              'AI model not active on this detector yet. Alerts use the sensor '
              'limits only. Train the model on real readings to turn it on.',
              style: TextStyle(color: themeProvider.textSecondaryColor, fontSize: 15, height: 1.35),
            )
          else ...[
            Row(
              children: [
                Icon(ai!.icon, color: accent, size: 18),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    ai!.label,
                    style: TextStyle(color: accent, fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              ai!.detail,
              style: TextStyle(color: themeProvider.textSecondaryColor, fontSize: 14, height: 1.35),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Text('LPG likelihood',
                    style: TextStyle(color: themeProvider.textSecondaryColor, fontSize: 13)),
                const Spacer(),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: ai!.prob,
                minHeight: 8,
                backgroundColor: themeProvider.progressBackgroundColor,
                valueColor: AlwaysStoppedAnimation<Color>(accent),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
