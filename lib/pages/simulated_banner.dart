import 'package:flutter/material.dart';

/// Marks a screen as a simulated preview of the planned AI feature, so a
/// screenshot can't be mistaken for output from a trained model.
class SimulatedBanner extends StatelessWidget {
  const SimulatedBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF3949AB),
        borderRadius: BorderRadius.circular(12),
      ),
      child: const Row(
        children: [
          Icon(Icons.science_outlined, color: Colors.white, size: 20),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'SIMULATED PREVIEW: planned AI design. '
              'Example values; model not trained yet.',
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
