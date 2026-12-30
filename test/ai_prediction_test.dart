import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gascheckerapp/ai_prediction.dart';
import 'package:gascheckerapp/pages/homedashboard_screen.dart';
import 'package:gascheckerapp/theme_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('AiPrediction.fromRecord', () {
    test('null when the detector has no model', () {
      expect(AiPrediction.fromRecord({'Gas1': 10, 'Gas2': 300, 'Status': 'SAFE', 'Trigger': 'NONE'}), isNull);
    });
    test('clean, unusual and LPG levels', () {
      expect(AiPrediction.fromRecord({'LpgProb': 0.04, 'Trigger': 'NONE'})!.level, AiLevel.clean);
      expect(AiPrediction.fromRecord({'LpgProb': 0.4, 'Trigger': 'NONE'})!.level, AiLevel.unusual);
      expect(AiPrediction.fromRecord({'LpgProb': 0.2, 'Trigger': 'RULE'})!.level, AiLevel.clean);
      // The detector's own decision wins over the app's display cut-off.
      expect(AiPrediction.fromRecord({'LpgProb': 0.45, 'Trigger': 'ML'})!.level, AiLevel.lpg);
      expect(AiPrediction.fromRecord({'LpgProb': 0.9, 'Trigger': 'both'})!.level, AiLevel.lpg);
    });
    test('clamps and rounds', () {
      expect(AiPrediction.fromRecord({'LpgProb': 1.7})!.percent, 100);
      expect(AiPrediction.fromRecord({'LpgProb': 0.126})!.percent, 13);
    });
  });

  Future<void> pumpDashboard(WidgetTester tester, AiPrediction? ai,
      {String scrollTo = 'AI Detection', DateTime? lastReadingAt}) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(750, 1334);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ChangeNotifierProvider(
      create: (_) => ThemeProvider(),
      child: MaterialApp(
        home: HomeDashboard(lpgLevel: 12, isConnected: true, isConnecting: false, safetyStatus: 'SAFE', ai: ai, lastReadingAt: lastReadingAt),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.textContaining(scrollTo), 200, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
  }

  testWidgets('dashboard hides the AI card when no model runs', (tester) async {
    await pumpDashboard(tester, null, scrollTo: 'does not replace, a certified gas');
    expect(find.text('AI Detection'), findsNothing);
    expect(find.textContaining('does not replace, a certified gas'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dashboard flags an offline detector', (tester) async {
    await pumpDashboard(tester, null,
        scrollTo: 'Offline', lastReadingAt: DateTime.now().subtract(const Duration(minutes: 16)));
    expect(find.text('Offline · last reading 16 min ago'), findsOneWidget);
    expect(find.text('SAFE (last known)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dashboard shows an LPG pattern', (tester) async {
    await pumpDashboard(tester, const AiPrediction(prob: 0.87, trigger: 'ML'));
    expect(find.text('LPG leak pattern'), findsOneWidget);
    expect(find.text('87%'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('history chip renders', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: AiChip(AiPrediction(prob: 0.03, trigger: 'NONE')))),
    ));
    expect(find.text('AI 3% LPG'), findsOneWidget);
  });
}
