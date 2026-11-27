import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vestra_core/vestra_core.dart';

import '../state.dart';

const _baner = LatLng(18.5620, 73.7900);

String addressLine(Json a) => [
      if (a['tower'] != null) 'Tower ${a['tower']}',
      a['flat'],
      a['society'],
      a['landmark'],
    ].whereType<String>().where((s) => s.isNotEmpty).join(', ');

/// Drop a pin, see straight away whether we deliver there (and whether a drone can), then add flat details.
class AddressPicker extends StatefulWidget {
  const AddressPicker({super.key, this.first = false, this.existing});
  final bool first;
  final Json? existing;

  @override
  State<AddressPicker> createState() => _AddressPickerState();
}

class _AddressPickerState extends State<AddressPicker> {
  final _map = MapController();
  final _tiles = const MapTiles(app: 'in.vestra.customer');
  late LatLng _center;
  Json? _service;
  bool _checking = false;
  bool _locating = false;
  Timer? _debounce;
  late final _society = TextEditingController(text: widget.existing?['society']);
  late final _tower = TextEditingController(text: widget.existing?['tower']);
  late final _flat = TextEditingController(text: widget.existing?['flat']);
  late final _floor = TextEditingController(text: widget.existing?['floor']);
  late final _landmark = TextEditingController(text: widget.existing?['landmark']);
  late String _label = widget.existing?['label'] as String? ?? 'Home';
  String? _flatError;
  // The approved society around the pin (society_at): its outline, gates and towers. Null outside one.
  Json? _soc;
  late String? _towerId = widget.existing?['tower_id'] as String?;
  // A saved address starts confirmed; moving the map asks again ("This is my building").
  late bool _confirmed = widget.existing != null;
  String? _farNote; // when the phone's location is far from the pin
  // Where Vestra delivers around the pin (service_area), drawn lightly on the map.
  List<List<LatLng>> _areas = const [];
  bool? _covered; // service_area: the pin is inside an area, open or not; null while unknown

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _center = e == null ? _baner : LatLng((e['lat'] as num).toDouble(), (e['lng'] as num).toDouble());
    _check();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    for (final c in [_society, _tower, _flat, _floor, _landmark]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    final at = _center;
    try {
      final (s, soc, area) = await (
        api('serviceability', {'p_lat': at.latitude, 'p_lng': at.longitude}).then(asJson),
        api('society_at', {'p_lat': at.latitude, 'p_lng': at.longitude}).then((v) => v == null ? null : asJson(v)),
        // The delivery area is a nice-to-have: the check above still answers without it.
        api('service_area', {'p_lat': at.latitude, 'p_lng': at.longitude}).then((v) => v == null ? null : asJson(v)).catchError((_) => null),
      ).wait;
      if (mounted && at == _center) {
        setState(() {
          _service = s;
          if (area != null) _areas = [for (final a in asList(area['areas'])) ...outerRings(asJson(a['area'] ?? {}))];
          _covered = area?['covered'] as bool?;
          final was = _soc;
          _soc = soc;
          // Fill the society's name while the field is empty or still holds the last one we filled in.
          if (soc != null && (_society.text.trim().isEmpty || _society.text == was?['name'])) _society.text = '${soc['name']}';
          if (soc?['id'] != was?['id'] && was != null) _towerId = null;
        });
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  void _moved(MapCamera camera, bool byHand) {
    _center = camera.center;
    if (byHand && _confirmed) {
      setState(() {
        _confirmed = false;
        _farNote = null;
      });
    }
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 450), _check);
  }

  void _goTo(LatLng p) {
    _map.move(p, 17);
    _center = p;
    _confirmed = false;
    _check();
  }

  Future<void> _locate() async {
    setState(() => _locating = true);
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
        if (mounted) showNote(context, 'Location is off. Move the map to your building instead.');
        return;
      }
      final p = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 12)));
      _goTo(LatLng(p.latitude, p.longitude));
    } catch (_) {
      if (mounted) showNote(context, 'We couldn\'t find your location. Move the map to your building instead.');
    } finally {
      if (mounted) setState(() => _locating = false);
    }
  }

  /// "This is my building": the shopper confirms the pin. When the phone already allows location and it's more than
  /// 300 m from the pin, say so (they may be setting up an address elsewhere, so it only warns).
  Future<void> _confirm() async {
    setState(() {
      _confirmed = true;
      _farNote = null;
    });
    try {
      final permission = await Geolocator.checkPermission();
      if (permission != LocationPermission.whileInUse && permission != LocationPermission.always) return;
      final p = await Geolocator.getCurrentPosition(locationSettings: const LocationSettings(timeLimit: Duration(seconds: 6)));
      final m = const Distance().as(LengthUnit.Meter, LatLng(p.latitude, p.longitude), _center);
      if (m > 300 && mounted) {
        setState(() => _farNote = 'Your phone is about ${m >= 1000 ? '${(m / 1000).toStringAsFixed(1)} km' : '${(m / 10).round() * 10} m'} '
            'from this pin. If you\'re at home, move the pin onto your building.');
      }
    } catch (_) {
      // No location: nothing to compare with.
    }
  }

  Future<void> _save() async {
    if (!_confirmed) {
      showNote(context, 'Check the pin is on your building, then tap "This is my building".');
      return;
    }
    if (_flat.text.trim().isEmpty) {
      setState(() => _flatError = 'Add your flat or house number.');
      return;
    }
    setState(() => _flatError = null);
    final saved = asJson(await api('save_address', {
      'p': {
        'id': widget.existing?['id'],
        'lat': _center.latitude,
        'lng': _center.longitude,
        'label': _label,
        'society': _society.text,
        'tower': _tower.text,
        'flat': _flat.text,
        'floor': _floor.text,
        'landmark': _landmark.text,
        'is_default': widget.first,
      },
      'p_tower_id': _towerId,
    }));
    await app.loadAddresses();
    app.useAddress(app.addresses.firstWhere((a) => a['id'] == saved['id'], orElse: () => saved));
    if (mounted && !widget.first) Navigator.pop(context, saved);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = _service;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !widget.first,
        title: Text(widget.first ? 'Where should we deliver?' : 'Delivery address'),
      ),
      body: ListView(padding: EdgeInsets.zero, children: [
        Container(
          height: 300,
          margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          clipBehavior: Clip.antiAlias, // the map's rounded corners, like the other Vestra maps
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(24)),
          child: Stack(children: [
            FlutterMap(
              mapController: _map,
              options: MapOptions(
                initialCenter: _center,
                initialZoom: 16,
                minZoom: 11,
                maxZoom: 19,
                onPositionChanged: _moved,
                interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
              ),
              children: [
                _tiles,
                PolygonLayer(polygons: [
                  for (final ring in _areas)
                    Polygon(points: ring, color: c.ok.withValues(alpha: 0.08), borderColor: c.ok.withValues(alpha: 0.5), borderStrokeWidth: 1.5),
                ]),
                // The society around the pin, and its main gate (the gates come main gate first).
                if (_soc case final soc?) ...[
                  PolygonLayer(polygons: [
                    for (final ring in outerRings(asJson(soc['area'] ?? {})))
                      Polygon(points: ring, color: c.accent.withValues(alpha: 0.08), borderColor: c.accent, borderStrokeWidth: 2),
                  ]),
                  if (asList(soc['gates']).firstOrNull case final g?)
                    MarkerLayer(markers: [
                      Marker(
                        point: LatLng((g['lat'] as num).toDouble(), (g['lng'] as num).toDouble()),
                        width: 30,
                        height: 30,
                        child: Tooltip(
                          message: '${g['name']}',
                          child: Container(
                            decoration: BoxDecoration(color: c.ink, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 2)),
                            child: Icon(Icons.door_front_door_rounded, size: 16, color: c.bg),
                          ),
                        ),
                      ),
                    ]),
                ],
                // Bottom left, clear of the "use my location" button.
                const MapCredit(),
              ],
            ),
            // The society outline came from OpenStreetMap: its licence asks for the credit.
            if (_soc?['credit'] case final String credit)
              Positioned(
                left: 36,
                bottom: 10,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(99)),
                  child: Text(credit, style: const TextStyle(fontSize: 10, color: Colors.white)),
                ),
              ),
            IgnorePointer(
              child: Center(
                child: Transform.translate(
                  offset: const Offset(0, -20),
                  child: Icon(Icons.location_on_rounded, size: 44, color: c.accent),
                ),
              ),
            ),
            Positioned(
              right: 12,
              bottom: 36,
              child: FloatingActionButton.small(
                heroTag: 'locate',
                tooltip: 'Use my location',
                backgroundColor: c.surface,
                foregroundColor: c.ink,
                onPressed: _locating ? null : _locate,
                child: _locating
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.my_location_rounded),
              ),
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: _confirmed
              ? Row(children: [
                  Icon(Icons.check_circle_rounded, color: c.ok, size: 20),
                  const SizedBox(width: 8),
                  Expanded(child: Text('Pin confirmed. Move the map to change it.', style: context.text.bodySmall)),
                ])
              : OutlinedButton.icon(
                  icon: const Icon(Icons.home_work_outlined),
                  label: const Text('This is my building'),
                  onPressed: _confirm,
                ),
        ),
        if (_farNote != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: Text(_farNote!, style: context.text.bodySmall?.copyWith(color: c.warn)),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
          child: _ServiceBanner(service: s, checking: _checking),
        ),
        // Outside every delivery area (not just closed for now): ask to be told when Vestra comes here.
        if (s != null && s['serviceable'] != true && _covered == false)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: BusyButton(
              outlined: true,
              onPressed: () async {
                final r = await attempt(context, () => api('join_waitlist', {'p_lat': _center.latitude, 'p_lng': _center.longitude}));
                if (r == null || !context.mounted) return;
                showNote(context, asJson(r)['already'] == true ? "You're already on the list." : "We'll tell you when Vestra comes here.");
              },
              child: const Text('Notify me when Vestra comes here'),
            ),
          ),
        // Shortcuts for testing other zones. Hidden unless built with --dart-define=TEST_SPOTS=true, so a demo never shows them.
        if (const bool.fromEnvironment('TEST_SPOTS'))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Wrap(spacing: 8, runSpacing: 8, children: [
              Text('Test spots:', style: context.text.bodySmall),
              ActionChip(label: const Text('Baner'), onPressed: () => _goTo(_baner)),
              ActionChip(label: const Text('Megapolis (drone)'), onPressed: () => _goTo(const LatLng(18.5802, 73.6932))),
              ActionChip(label: const Text('Koregaon Park'), onPressed: () => _goTo(const LatLng(18.5362, 73.8940))),
            ]),
          ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Wrap(spacing: 8, children: [
              for (final l in ['Home', 'Work', 'Other'])
                ChoiceChip(label: Text(l), selected: _label == l, onSelected: (_) => setState(() => _label = l)),
            ]),
            const SizedBox(height: 14),
            TextField(
              key: const Key('flat'),
              controller: _flat,
              decoration: InputDecoration(labelText: 'Flat / house number', errorText: _flatError),
            ),
            const SizedBox(height: 10),
            Row(children: [
              // Inside a society with towers on record, pick one; otherwise type it.
              Expanded(
                child: asList(_soc?['towers']).isEmpty
                    ? TextField(controller: _tower, decoration: const InputDecoration(labelText: 'Tower / wing'))
                    : DropdownButtonFormField<String?>(
                        key: ValueKey(_soc?['id']),
                        initialValue: asList(_soc?['towers']).any((t) => t['id'] == _towerId) ? _towerId : null,
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: 'Tower / wing'),
                        items: [
                          for (final t in asList(_soc?['towers']))
                            DropdownMenuItem(value: t['id'] as String, child: Text('${t['name']}', overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: (v) => setState(() {
                          _towerId = v;
                          _tower.text = '${asList(_soc?['towers']).firstWhere((t) => t['id'] == v)['name']}';
                        }),
                      ),
              ),
              const SizedBox(width: 10),
              Expanded(child: TextField(controller: _floor, decoration: const InputDecoration(labelText: 'Floor'))),
            ]),
            const SizedBox(height: 10),
            TextField(controller: _society, decoration: const InputDecoration(labelText: 'Society or building')),
            const SizedBox(height: 10),
            TextField(controller: _landmark, decoration: const InputDecoration(labelText: 'Landmark (helps the rider)')),
            const SizedBox(height: 20),
            BusyButton(
              // A spot closed only for now (rain, night, a busy edge, an event) can still be saved.
              onPressed: s?['serviceable'] == true || closedForNow(s) || !widget.first ? _save : null,
              child: Text(s?['serviceable'] == true || closedForNow(s) || !widget.first ? 'Save address' : 'Move the pin to a delivery area'),
            ),
          ]),
        ),
      ]),
    );
  }
}

/// Not served right now for a reason that passes (rain, night, a busy edge or an event closure), unlike a spot outside
/// every zone or a no-delivery area.
bool closedForNow(Json? s) => s?['serviceable'] != true && const {'rain', 'night', 'busy_edge', 'closed_area'}.contains(s?['area_reason']);

class _ServiceBanner extends StatelessWidget {
  const _ServiceBanner({required this.service, required this.checking});
  final Json? service;
  final bool checking;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = service;
    final (icon, color, title, body) = switch (s) {
      null => (Icons.search_rounded, c.muted, 'Checking this spot…', ''),
      _ when closedForNow(s) => (
          Icons.schedule_rounded,
          c.warn,
          'Closed here for now',
          s['area_msg'] as String? ?? 'We deliver here, just not right now. You can still save this address.',
        ),
      _ when s['serviceable'] != true => (
          Icons.location_off_rounded,
          c.warn,
          'Not here yet',
          s['area_msg'] as String? ?? 'Vestra is in Baner, Balewadi, Hinjewadi and Wakad for now. More of Pune soon.',
        ),
      _ => (
          Icons.bolt_rounded,
          c.ok,
          '${s['store_name']} delivers here in ${busyEta(s) ?? '${s['eta_min']} min'}',
          s['drone_reason'] == 'no_fly'
              ? "Drones can't fly here. A rider brings it."
              : s['drone_available'] == true
              ? 'Drone delivery available at ${s['pad_society']} (${s['drone_eta_min']} min).'
              : 'Free delivery on orders above ${rupees(s['free_delivery_above'])}.',
        ),
    };
    return AnimatedOpacity(
      opacity: checking ? 0.6 : 1,
      duration: const Duration(milliseconds: 150),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(14)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: context.text.titleSmall),
              if (body.isNotEmpty) Text(body, style: context.text.bodySmall),
            ]),
          ),
        ]),
      ),
    );
  }
}

bool _askedForLocation = false;

/// Once per app launch, until they choose to pick places themselves: if the phone's location is off, or Vestra may not
/// use it, explain why it helps and offer to turn it on, or to pick a saved address instead.
Future<void> checkLocationAccess(BuildContext context) async {
  if (kIsWeb || _askedForLocation) return; // shortcut: browsers ask for location themselves when the map needs it
  _askedForLocation = true;
  const manualKey = 'location_manual';
  final bool serviceOn;
  final LocationPermission permission;
  final SharedPreferences prefs;
  try {
    prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(manualKey) == true) return; // they chose to pick places on the map; don't ask on every launch
    serviceOn = await Geolocator.isLocationServiceEnabled();
    permission = await Geolocator.checkPermission();
  } catch (_) {
    return; // no location support on this device
  }
  final allowed = permission == LocationPermission.always || permission == LocationPermission.whileInUse;
  if ((serviceOn && allowed) || !context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (_) => _LocationDialog(
      serviceOn: serviceOn,
      permission: permission,
      onManual: () {
        prefs.setBool(manualKey, true);
        showAddressSheet(context);
      },
    ),
  );
}

class _LocationDialog extends StatelessWidget {
  const _LocationDialog({required this.serviceOn, required this.permission, required this.onManual});
  final bool serviceOn;
  final LocationPermission permission;
  final VoidCallback onManual;

  Future<void> _enable(BuildContext context) async {
    Navigator.pop(context);
    if (!serviceOn) {
      await Geolocator.openLocationSettings();
    } else if (permission == LocationPermission.deniedForever) {
      await Geolocator.openAppSettings(); // Android won't ask again; the switch is in the app's settings
    } else {
      await Geolocator.requestPermission();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Dialog(
      backgroundColor: c.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      clipBehavior: Clip.antiAlias,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 22),
          child: Column(children: [
            const _LocationOffIcon(),
            const SizedBox(height: 18),
            Text(serviceOn ? 'Location permission not enabled' : 'Device location is off',
                textAlign: TextAlign.center, style: context.text.titleLarge),
            const SizedBox(height: 8),
            Text(
              serviceOn
                  ? 'Please enable location permission for a better delivery experience'
                  : 'Please turn on device location for a better delivery experience',
              textAlign: TextAlign.center,
              style: context.text.bodyMedium?.copyWith(color: c.muted),
            ),
          ]),
        ),
        Divider(height: 1, color: c.line),
        _DialogAction(label: 'Enable device location', colour: c.ok, onTap: () => _enable(context)),
        Divider(height: 1, color: c.line),
        _DialogAction(
          label: 'Select location manually',
          colour: c.ink,
          onTap: () {
            Navigator.pop(context);
            onManual();
          },
        ),
      ]),
    );
  }
}

/// A location pin struck through in red, popping in when the dialog opens.
class _LocationOffIcon extends StatelessWidget {
  const _LocationOffIcon();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.6, end: 1),
      duration: const Duration(milliseconds: 600),
      curve: Curves.elasticOut,
      builder: (_, scale, child) => Transform.scale(scale: scale, child: child),
      child: Container(
        width: 104,
        height: 104,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: c.danger.withValues(alpha: 0.08),
          boxShadow: [BoxShadow(color: c.danger.withValues(alpha: 0.18), blurRadius: 24)],
        ),
        child: Stack(alignment: Alignment.center, children: [
          Icon(Icons.location_on_outlined, size: 64, color: c.ink),
          Transform.rotate(
            angle: -0.785, // 45° from top right to bottom left
            child: Container(
              width: 11,
              height: 86,
              decoration: BoxDecoration(
                color: c.danger,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: c.surface, width: 2.5), // cuts the pin cleanly where they cross
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _DialogAction extends StatelessWidget {
  const _DialogAction({required this.label, required this.colour, required this.onTap});
  final String label;
  final Color colour;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
          child: Center(child: Text(label, style: context.text.titleSmall?.copyWith(color: colour))),
        ),
      );
}

/// Saved addresses, to switch where the order goes.
Future<void> showAddressSheet(BuildContext context) => showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (context) => ListenableBuilder(
        listenable: app,
        builder: (context, _) => SafeArea(
          child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
            Text('Deliver to', style: context.text.titleLarge),
            const SizedBox(height: 10),
            for (final a in app.addresses)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(
                      color: a['id'] == app.address?['id'] ? context.colors.accent : context.colors.line, width: 1.5),
                ),
                child: ListTile(
                  leading: Icon(a['label'] == 'Work' ? Icons.work_outline_rounded : Icons.home_outlined),
                  title: Text(a['label'] as String),
                  subtitle: Text(addressLine(a), maxLines: 2, overflow: TextOverflow.ellipsis),
                  trailing: a['serviceable'] != true
                      ? StatusPill(closedForNow(a) ? 'Closed for now' : 'Not served', color: context.colors.warn)
                      : a['no_riders'] == true && a['store_open'] == false
                          ? StatusPill('Closed', color: context.colors.warn)
                          : StatusPill(busyEta(a) ?? '${a['eta_min']} min', color: context.colors.ok),
                  onTap: () {
                    app.useAddress(a);
                    Navigator.pop(context);
                  },
                ),
              ),
            const SizedBox(height: 4),
            OutlinedButton.icon(
              icon: const Icon(Icons.add_location_alt_outlined),
              label: const Text('Add a new address'),
              onPressed: () {
                final nav = Navigator.of(context)..pop();
                nav.push(MaterialPageRoute(builder: (_) => const AddressPicker()));
              },
            ),
          ]),
        ),
      ),
    );

/// The outside rings of a GeoJSON Polygon or MultiPolygon, as map points.
List<List<LatLng>> outerRings(Json area) {
  List<LatLng> ring(dynamic r) => [for (final p in r as List) LatLng(((p as List)[1] as num).toDouble(), (p[0] as num).toDouble())];
  final c = area['coordinates'] as List? ?? const [];
  return switch (area['type']) {
    'Polygon' => [if (c.isNotEmpty) ring(c.first)],
    'MultiPolygon' => [for (final poly in c) if ((poly as List).isNotEmpty) ring(poly.first)],
    _ => const [],
  };
}

/// For an address whose riders keep finishing a little away from its pin (`pin_hint`): offers to move the pin to where
/// they actually deliver, with a small map of both spots.
class PinHintCard extends StatelessWidget {
  const PinHintCard({super.key, required this.address});
  final Json address;

  Future<void> _open(BuildContext context) async {
    final hint = await attempt(context, () => api('pin_suggestion', {'p_address': address['id']}));
    if (!context.mounted) return;
    if (hint == null) {
      showNote(context, 'Your pin looks right now. Nothing to move.');
      await app.loadAddresses();
      return;
    }
    final h = asJson(hint);
    final now = LatLng((address['lat'] as num).toDouble(), (address['lng'] as num).toDouble());
    final better = LatLng((h['lat'] as num).toDouble(), (h['lng'] as num).toDouble());
    final c = context.colors;
    Marker dot(LatLng p, Color colour, String tip) => Marker(
          point: p,
          width: 22,
          height: 22,
          child: Tooltip(
            message: tip,
            child: Container(decoration: BoxDecoration(color: colour, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 3))),
          ),
        );
    final move = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Move your pin?', style: context.text.titleLarge),
            const SizedBox(height: 4),
            Text('Your last ${h['deliveries']} deliveries were handed over at the green spot. Your pin is the pink one.',
                style: context.text.bodyMedium),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: SizedBox(
                height: 200,
                child: FlutterMap(
                  options: MapOptions(
                    initialCameraFit: CameraFit.coordinates(coordinates: [now, better], padding: const EdgeInsets.all(48), maxZoom: 18),
                    interactionOptions: const InteractionOptions(flags: InteractiveFlag.none),
                  ),
                  children: [
                    const MapTiles(app: 'in.vestra.customer'),
                    MarkerLayer(markers: [dot(now, c.accent, 'Your pin'), dot(better, c.ok, 'Where riders deliver')]),
                    const MapCredit(),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            BusyButton(onPressed: () async => Navigator.pop(context, true), child: const Text('Move my pin there')),
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Keep my pin')),
          ]),
        ),
      ),
    );
    if (move != true || !context.mounted) return;
    final ok = await attempt(context, () => api('accept_pin_suggestion', {'p_address': address['id']}));
    if (ok == null || !context.mounted) return;
    await app.loadAddresses();
    if (context.mounted) showNote(context, 'Pin moved. Riders will find you more easily.');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: c.surface,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _open(context),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            Icon(Icons.wrong_location_outlined, color: c.accent),
            const SizedBox(width: 12),
            Expanded(
              child: Text('Riders often find you a little away from your pin. Move it?',
                  style: context.text.bodyMedium?.copyWith(fontWeight: FontWeight.w600)),
            ),
            const Icon(Icons.chevron_right_rounded),
          ]),
        ),
      ),
    );
  }
}
