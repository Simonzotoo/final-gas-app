import 'dart:async';

import 'package:firebase_database/firebase_database.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

/// Ghana emergency numbers, checked December 2026.
///
/// 112 is the national line for police, fire and ambulance (since 2020).
/// 192 still reaches the Ghana National Fire Service but is routed through
/// headquarters, so GNFS asks people to also save their nearest station's
/// own number (see [EmergencyStore.saveStation]).
class EmergencyNumbers {
  static const national = '112';
  static const fireService = '192';
  static const fireServiceHotline = '0302772446';
}

/// A name and phone number the owner saved (local fire station or a person).
class SavedNumber {
  const SavedNumber(this.name, this.phone);
  final String name;
  final String phone;
}

/// Where the detector is installed. The detector has no GPS, so the owner
/// records it once from Settings while standing next to it.
class DetectorLocation {
  const DetectorLocation(this.lat, this.lng, this.savedAt);
  final double lat;
  final double lng;
  final DateTime savedAt;
}

class EmergencyStore {
  static const _kLat = 'detector_lat';
  static const _kLng = 'detector_lng';
  static const _kSavedAt = 'detector_location_saved_at';
  static const _kStationName = 'fire_station_name';
  static const _kStationPhone = 'fire_station_phone';
  static const _kContactName = 'emergency_contact_name';
  static const _kContactPhone = 'emergency_contact_phone';
  static const _firebasePath = 'DetectorLocation';

  /// Saved detector location. Falls back to the copy in Firebase (so it
  /// survives a reinstall) and caches it locally when found there.
  static Future<DetectorLocation?> loadLocation() async {
    final prefs = await SharedPreferences.getInstance();
    final lat = prefs.getDouble(_kLat);
    final lng = prefs.getDouble(_kLng);
    if (lat != null && lng != null) {
      final ms = prefs.getInt(_kSavedAt) ?? 0;
      return DetectorLocation(lat, lng, DateTime.fromMillisecondsSinceEpoch(ms));
    }
    try {
      final snap = await FirebaseDatabase.instance
          .ref(_firebasePath)
          .get()
          .timeout(const Duration(seconds: 4));
      final v = snap.value;
      if (v is Map && v['lat'] is num && v['lng'] is num) {
        final loc = DetectorLocation(
          (v['lat'] as num).toDouble(),
          (v['lng'] as num).toDouble(),
          DateTime.fromMillisecondsSinceEpoch((v['savedAt'] as num?)?.toInt() ?? 0),
        );
        await _cacheLocation(prefs, loc);
        return loc;
      }
    } catch (_) {
      // Offline or no permission: the caller falls back to "near me".
    }
    return null;
  }

  static Future<void> _cacheLocation(SharedPreferences prefs, DetectorLocation loc) async {
    await prefs.setDouble(_kLat, loc.lat);
    await prefs.setDouble(_kLng, loc.lng);
    await prefs.setInt(_kSavedAt, loc.savedAt.millisecondsSinceEpoch);
  }

  static Future<void> saveLocation(double lat, double lng) async {
    final loc = DetectorLocation(lat, lng, DateTime.now());
    final prefs = await SharedPreferences.getInstance();
    await _cacheLocation(prefs, loc);
    try {
      await FirebaseDatabase.instance.ref(_firebasePath).set({
        'lat': lat,
        'lng': lng,
        'savedAt': loc.savedAt.millisecondsSinceEpoch,
      }).timeout(const Duration(seconds: 6));
    } catch (_) {
      // Saved on this phone at least; Firebase copy is a convenience.
    }
  }

  static Future<void> clearLocation() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kLat);
    await prefs.remove(_kLng);
    await prefs.remove(_kSavedAt);
    try {
      await FirebaseDatabase.instance.ref(_firebasePath).remove().timeout(const Duration(seconds: 6));
    } catch (_) {}
  }

  static Future<SavedNumber?> loadStation() => _loadNumber(_kStationName, _kStationPhone);
  static Future<void> saveStation(String name, String phone) => _saveNumber(_kStationName, _kStationPhone, name, phone);
  static Future<void> clearStation() => _clear(_kStationName, _kStationPhone);

  static Future<SavedNumber?> loadContact() => _loadNumber(_kContactName, _kContactPhone);
  static Future<void> saveContact(String name, String phone) => _saveNumber(_kContactName, _kContactPhone, name, phone);
  static Future<void> clearContact() => _clear(_kContactName, _kContactPhone);

  static Future<SavedNumber?> _loadNumber(String kName, String kPhone) async {
    final prefs = await SharedPreferences.getInstance();
    final phone = prefs.getString(kPhone);
    if (phone == null || phone.isEmpty) return null;
    return SavedNumber(prefs.getString(kName) ?? '', phone);
  }

  static Future<void> _saveNumber(String kName, String kPhone, String name, String phone) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kName, name.trim());
    await prefs.setString(kPhone, cleanPhone(phone));
  }

  static Future<void> _clear(String kName, String kPhone) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(kName);
    await prefs.remove(kPhone);
  }

  /// Keeps digits and a leading +, drops spaces, dashes and brackets.
  static String cleanPhone(String raw) {
    final t = raw.trim();
    final digits = t.replaceAll(RegExp(r'[^0-9]'), '');
    return t.startsWith('+') ? '+$digits' : digits;
  }
}

enum LocationResult { ok, serviceOff, denied, deniedForever, failed }

class EmergencyActions {
  /// Opens the phone dialer with [number]. Returns false if the device
  /// cannot place calls (for example the iOS Simulator or a Wi-Fi tablet).
  static Future<bool> call(String number) async {
    final uri = Uri(scheme: 'tel', path: EmergencyStore.cleanPhone(number));
    try {
      return await launchUrl(uri);
    } catch (_) {
      return false;
    }
  }

  /// Google Maps search for fire stations around [loc], or around the
  /// phone when no detector location is saved. Works without an API key:
  /// opens the Google Maps app if installed, otherwise the browser.
  static Uri fireStationsMapUri(DetectorLocation? loc) {
    if (loc == null) {
      return Uri.parse('https://www.google.com/maps/search/fire+station+near+me');
    }
    final lat = loc.lat.toStringAsFixed(6);
    final lng = loc.lng.toStringAsFixed(6);
    return Uri.parse('https://www.google.com/maps/search/fire+station/@$lat,$lng,14z');
  }

  static Uri pinUri(DetectorLocation loc) => Uri.parse(
      'https://www.google.com/maps/search/?api=1&query=${loc.lat.toStringAsFixed(6)},${loc.lng.toStringAsFixed(6)}');

  static Future<bool> openMap(Uri uri) async {
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  /// Reads this phone's position, asking for permission if needed.
  static Future<(LocationResult, Position?)> currentPosition() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      return (LocationResult.serviceOff, null);
    }
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied) return (LocationResult.denied, null);
    if (perm == LocationPermission.deniedForever) return (LocationResult.deniedForever, null);
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      ).timeout(const Duration(seconds: 20));
      return (LocationResult.ok, pos);
    } catch (_) {
      return (LocationResult.failed, null);
    }
  }
}
