import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gascheckerapp/emergency_service.dart';
import 'package:gascheckerapp/pages/emergency_call_sheet.dart';
import 'package:gascheckerapp/pages/emergency_settings_section.dart';
import 'package:gascheckerapp/theme_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('cleanPhone keeps digits and a leading plus', () {
    expect(EmergencyStore.cleanPhone(' 030 277-2446 '), '0302772446');
    expect(EmergencyStore.cleanPhone('+233 (24) 123 4567'), '+233241234567');
  });

  test('fire station map link centres on the detector', () {
    final uri = EmergencyActions.fireStationsMapUri(DetectorLocation(5.6037, -0.187, DateTime(2026)));
    expect(uri.toString(), 'https://www.google.com/maps/search/fire+station/@5.603700,-0.187000,14z');
    expect(EmergencyActions.fireStationsMapUri(null).toString(), contains('near+me'));
  });

  testWidgets('call sheet lists 112, 192, saved station and contact without overflow', (tester) async {
    SharedPreferences.setMockInitialValues({
      'detector_lat': 5.6037,
      'detector_lng': -0.187,
      'detector_location_saved_at': 0,
      'fire_station_name': 'Madina Fire Station',
      'fire_station_phone': '0302000000',
      'emergency_contact_name': 'Ama',
      'emergency_contact_phone': '0241234567',
    });
    tester.view.physicalSize = const Size(750, 1334); // small phone
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => Scaffold(
          body: Center(child: ElevatedButton(onPressed: () => showEmergencyCallSheet(ctx), child: const Text('open'))),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Call 112'), findsOneWidget);
    expect(find.text('Call 192'), findsOneWidget);
    expect(find.text('Call Madina Fire Station'), findsOneWidget);
    expect(find.text('Call Ama'), findsOneWidget);
    expect(find.text('Fire stations near the detector'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings section shows empty states', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(ChangeNotifierProvider(
      create: (_) => ThemeProvider(),
      child: const MaterialApp(home: Scaffold(body: SingleChildScrollView(child: EmergencySettingsSection()))),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Detector location'), findsOneWidget);
    expect(find.text('Set now'), findsOneWidget);
    expect(find.text('Nearest fire station'), findsOneWidget);
    expect(find.text('Emergency contact'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
