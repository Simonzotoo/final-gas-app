import 'package:flutter/material.dart';
import 'package:flutter_native_contact_picker/flutter_native_contact_picker.dart';
import 'package:geolocator/geolocator.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../emergency_service.dart';
import '../theme_provider.dart';

/// Settings block: where the detector is, the nearest fire station's own
/// number, and a person to call. All three feed the leak alert's call sheet.
class EmergencySettingsSection extends StatefulWidget {
  const EmergencySettingsSection({super.key});

  @override
  State<EmergencySettingsSection> createState() => _EmergencySettingsSectionState();
}

class _EmergencySettingsSectionState extends State<EmergencySettingsSection> {
  DetectorLocation? _location;
  SavedNumber? _station;
  SavedNumber? _contact;
  bool _locating = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loc = await EmergencyStore.loadLocation();
    final st = await EmergencyStore.loadStation();
    final ct = await EmergencyStore.loadContact();
    if (!mounted) return;
    setState(() {
      _location = loc;
      _station = st;
      _contact = ct;
    });
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _setLocation() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Stand next to the detector'),
        content: const Text(
          'The detector has no GPS, so the app saves this phone\'s location as the '
          'detector\'s. Do this while you are in the same room as the detector.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Use my location')),
        ],
      ),
    );
    if (go != true) return;
    setState(() => _locating = true);
    final (result, pos) = await EmergencyActions.currentPosition();
    if (!mounted) return;
    setState(() => _locating = false);
    switch (result) {
      case LocationResult.ok:
        await EmergencyStore.saveLocation(pos!.latitude, pos.longitude);
        await _load();
        _toast('Detector location saved.');
      case LocationResult.serviceOff:
        _toast('Turn on Location Services, then try again.');
        await Geolocator.openLocationSettings();
      case LocationResult.denied:
        _toast('Location permission is needed to save the detector location.');
      case LocationResult.deniedForever:
        _toast('Allow location for this app in Settings, then try again.');
        await Geolocator.openAppSettings();
      case LocationResult.failed:
        _toast('Could not get a location fix. Move near a window and try again.');
    }
  }

  Future<void> _editStation() async {
    final saved = await _numberDialog(
      title: 'Nearest fire station',
      hint: 'The Fire Service asks people to save their local station\'s number. '
          'Find it on Google Maps, then enter it here.',
      initialName: _station?.name ?? '',
      initialPhone: _station?.phone ?? '',
      nameLabel: 'Station name (e.g. Madina Fire Station)',
      showFindButton: true,
    );
    if (saved == null) return;
    if (saved.phone.isEmpty) {
      await EmergencyStore.clearStation();
    } else {
      await EmergencyStore.saveStation(saved.name, saved.phone);
    }
    await _load();
  }

  Future<void> _pickContact() async {
    try {
      final c = await FlutterNativeContactPicker().selectPhoneNumber();
      if (c == null) return;
      final phone = c.selectedPhoneNumber ?? (c.phoneNumbers?.isNotEmpty == true ? c.phoneNumbers!.first : '');
      if (phone.isEmpty) {
        _toast('That contact has no phone number.');
        return;
      }
      await EmergencyStore.saveContact(c.fullName ?? '', phone);
      await _load();
    } catch (_) {
      // Picker unavailable: let the owner type it.
      final saved = await _numberDialog(
        title: 'Emergency contact',
        hint: 'Someone to call during a leak.',
        initialName: _contact?.name ?? '',
        initialPhone: _contact?.phone ?? '',
        nameLabel: 'Name',
      );
      if (saved == null) return;
      if (saved.phone.isEmpty) {
        await EmergencyStore.clearContact();
      } else {
        await EmergencyStore.saveContact(saved.name, saved.phone);
      }
      await _load();
    }
  }

  Future<SavedNumber?> _numberDialog({
    required String title,
    required String hint,
    required String initialName,
    required String initialPhone,
    required String nameLabel,
    bool showFindButton = false,
  }) {
    final nameCtl = TextEditingController(text: initialName);
    final phoneCtl = TextEditingController(text: initialPhone);
    return showDialog<SavedNumber>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(hint),
              if (showFindButton) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: const Icon(Icons.map),
                    label: const Text('Find stations on Google Maps'),
                    onPressed: () => EmergencyActions.openMap(EmergencyActions.fireStationsMapUri(_location)),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              TextField(controller: nameCtl, decoration: InputDecoration(labelText: nameLabel)),
              TextField(
                controller: phoneCtl,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(labelText: 'Phone number'),
              ),
            ],
          ),
        ),
        actions: [
          if (initialPhone.isNotEmpty)
            TextButton(
              onPressed: () => Navigator.pop(c, const SavedNumber('', '')),
              child: const Text('Remove'),
            ),
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              final phone = EmergencyStore.cleanPhone(phoneCtl.text);
              if (phone.replaceAll('+', '').length < 3) return;
              Navigator.pop(c, SavedNumber(nameCtl.text.trim(), phone));
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Provider.of<ThemeProvider>(context);
    final loc = _location;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Emergency',
          style: TextStyle(color: theme.textPrimaryColor, fontSize: 24, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Text(
          'Used by the Call Emergency Services button during a leak. '
          '112 and 192 are always included.',
          style: TextStyle(color: theme.textSecondaryColor, fontSize: 14),
        ),
        const SizedBox(height: 20),
        _tile(
          theme,
          icon: Icons.location_on,
          title: 'Detector location',
          subtitle: loc == null
              ? 'Not set. Needed to find fire stations near the detector.'
              : '${loc.lat.toStringAsFixed(5)}, ${loc.lng.toStringAsFixed(5)}\n'
                  'Saved ${DateFormat('d MMM y, HH:mm').format(loc.savedAt)}',
          actions: [
            _locating
                ? const Padding(
                    padding: EdgeInsets.all(8),
                    child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
                  )
                : TextButton(onPressed: _setLocation, child: Text(loc == null ? 'Set now' : 'Update')),
            if (loc != null)
              TextButton(
                onPressed: () => EmergencyActions.openMap(EmergencyActions.pinUri(loc)),
                child: const Text('View on map'),
              ),
          ],
        ),
        const SizedBox(height: 16),
        _tile(
          theme,
          icon: Icons.fire_truck,
          title: 'Nearest fire station',
          subtitle: _station == null
              ? 'Not set. Calls to 192 go through headquarters, so a local number is faster.'
              : '${_station!.name.isEmpty ? 'Local station' : _station!.name}\n${_station!.phone}',
          actions: [TextButton(onPressed: _editStation, child: Text(_station == null ? 'Add' : 'Edit'))],
        ),
        const SizedBox(height: 16),
        _tile(
          theme,
          icon: Icons.person,
          title: 'Emergency contact',
          subtitle: _contact == null
              ? 'Not set. Someone to call during a leak.'
              : '${_contact!.name.isEmpty ? 'Contact' : _contact!.name}\n${_contact!.phone}',
          actions: [
            TextButton(onPressed: _pickContact, child: Text(_contact == null ? 'Choose' : 'Change')),
            if (_contact != null)
              TextButton(
                onPressed: () async {
                  await EmergencyStore.clearContact();
                  await _load();
                },
                child: const Text('Remove'),
              ),
          ],
        ),
        const SizedBox(height: 40),
      ],
    );
  }

  Widget _tile(ThemeProvider theme,
      {required IconData icon, required String title, required String subtitle, required List<Widget> actions}) {
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 20, 12, 10),
      decoration: BoxDecoration(color: theme.cardBackgroundColor, borderRadius: BorderRadius.circular(16)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: theme.accentColor, size: 32),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(color: theme.textPrimaryColor, fontSize: 18, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(subtitle, style: TextStyle(color: theme.textSecondaryColor, fontSize: 14, height: 1.35)),
                Wrap(spacing: 4, children: actions),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
