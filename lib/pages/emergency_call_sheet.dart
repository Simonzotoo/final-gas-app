import 'package:flutter/material.dart';

import '../emergency_service.dart';

/// Bottom sheet shown from the leak alert: every way to get help, biggest first.
Future<void> showEmergencyCallSheet(BuildContext context) async {
  final results = await Future.wait([
    EmergencyStore.loadLocation(),
    EmergencyStore.loadStation(),
    EmergencyStore.loadContact(),
  ]);
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF16192C),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => _EmergencyCallSheet(
      location: results[0] as DetectorLocation?,
      station: results[1] as SavedNumber?,
      contact: results[2] as SavedNumber?,
    ),
  );
}

class _EmergencyCallSheet extends StatelessWidget {
  const _EmergencyCallSheet({this.location, this.station, this.contact});

  final DetectorLocation? location;
  final SavedNumber? station;
  final SavedNumber? contact;

  Future<void> _call(BuildContext context, String number) async {
    final ok = await EmergencyActions.call(number);
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('This device cannot place calls. Dial $number from a phone.'),
      ));
    }
  }

  Future<void> _openStations(BuildContext context) async {
    final ok = await EmergencyActions.openMap(EmergencyActions.fireStationsMapUri(location));
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Could not open Google Maps.'),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 44,
                height: 5,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
            const SizedBox(height: 18),
            const Text(
              'Get help now',
              style: TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            const Text(
              'Leave the building first, then call from outside.',
              style: TextStyle(color: Colors.white70, fontSize: 15),
            ),
            const SizedBox(height: 20),
            _CallTile(
              icon: Icons.sos,
              color: const Color(0xFFE53935),
              title: 'Call 112',
              subtitle: 'National emergency line: fire, police, ambulance',
              onTap: () => _call(context, EmergencyNumbers.national),
              big: true,
            ),
            const SizedBox(height: 12),
            _CallTile(
              icon: Icons.local_fire_department,
              color: const Color(0xFFFF7043),
              title: 'Call 192',
              subtitle: 'Ghana National Fire Service',
              onTap: () => _call(context, EmergencyNumbers.fireService),
            ),
            const SizedBox(height: 12),
            if (station != null) ...[
              _CallTile(
                icon: Icons.fire_truck,
                color: const Color(0xFFFF7043),
                title: station!.name.isEmpty ? 'Call local fire station' : 'Call ${station!.name}',
                subtitle: '${station!.phone} · your nearest station',
                onTap: () => _call(context, station!.phone),
              ),
              const SizedBox(height: 12),
            ],
            _CallTile(
              icon: Icons.support_agent,
              color: const Color(0xFFFDB913),
              title: 'GNFS hotline',
              subtitle: '0302 772 446',
              onTap: () => _call(context, EmergencyNumbers.fireServiceHotline),
            ),
            if (contact != null) ...[
              const SizedBox(height: 12),
              _CallTile(
                icon: Icons.person,
                color: const Color(0xFF4A9B8E),
                title: contact!.name.isEmpty ? 'Call emergency contact' : 'Call ${contact!.name}',
                subtitle: contact!.phone,
                onTap: () => _call(context, contact!.phone),
              ),
            ],
            const SizedBox(height: 12),
            _CallTile(
              icon: Icons.map,
              color: const Color(0xFF3D8BFF),
              title: 'Fire stations near the detector',
              subtitle: location != null
                  ? 'Opens Google Maps around where the detector is installed'
                  : 'No detector location saved, so this searches near you. '
                      'Set it in Settings.',
              onTap: () => _openStations(context),
              trailing: Icons.open_in_new,
            ),
          ],
        ),
      ),
    );
  }
}

class _CallTile extends StatelessWidget {
  const _CallTile({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.big = false,
    this.trailing = Icons.phone,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool big;
  final IconData trailing;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: big ? color : const Color(0xFF232741),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 18, vertical: big ? 20 : 16),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: big ? Colors.white.withOpacity(.18) : color.withOpacity(.16),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(icon, color: big ? Colors.white : color, size: 26),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: big ? 20 : 17,
                            fontWeight: FontWeight.bold)),
                    const SizedBox(height: 3),
                    Text(subtitle,
                        style: TextStyle(
                            color: big ? Colors.white.withOpacity(.9) : Colors.white60,
                            fontSize: 13.5)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(trailing, color: big ? Colors.white : Colors.white54),
            ],
          ),
        ),
      ),
    );
  }
}
