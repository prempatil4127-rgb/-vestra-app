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

/// The outline of the building or society under the pin, blue like the big delivery apps draw it.
const _outline = Color(0xFF2F7BF6);

/// The labels offered for an address; "Other" lets the shopper type their own name for the place.
const addressLabels = ['Home', 'Work', 'Club', 'Other'];

/// The icon for an address [label]. A name the shopper typed (or none) gets the Other pin.
IconData labelIcon(Object? label) => switch (label) {
      'Home' => Icons.home_rounded,
      'Work' => Icons.work_rounded,
      'Club' => Icons.groups_rounded,
      _ => Icons.place_rounded,
    };

String addressLine(Json a) => [
      if (a['tower'] != null) 'Tower ${a['tower']}',
      a['flat'],
      a['society'],
      a['landmark'],
    ].whereType<String>().where((s) => s.isNotEmpty).join(', ');

/// Step 1 of adding an address: a full-screen map with a fixed pin. The shopper moves the map (or searches, or uses
/// their location) until the pin sits on their building, sees straight away whether we deliver there, and confirms.
/// Step 2 ([_AddressDetails]) takes the flat details.
class AddressPicker extends StatefulWidget {
  const AddressPicker({super.key, this.first = false, this.existing});
  final bool first;
  final Json? existing;

  @override
  State<AddressPicker> createState() => _AddressPickerState();
}

class _AddressPickerState extends State<AddressPicker> {
  final _map = MapController();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  late LatLng _center;
  Json? _service;
  bool? _covered; // service_area: the pin is inside an area, open or not; null while unknown
  Json? _building; // building_at: the building or society under the pin {name, area, source, credit}
  MapPlace? _place; // Mapbox's name for the spot
  LatLng? _placeAt; // where _place was looked up
  bool _checking = true;
  bool _locating = false;
  Timer? _debounce, _searchDebounce;
  int _asked = 0; // the latest search; older answers are dropped
  String _searched = ''; // the words the results below are for
  List<MapPlace> _societies = const [], _places = const [];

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
    _searchDebounce?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final at = _center;
    if (!_checking) setState(() => _checking = true);
    unawaited(_lookUp(at));
    final here = {'p_lat': at.latitude, 'p_lng': at.longitude};
    try {
      final (s, area, building) = await (
        api('serviceability', here).then(asJson),
        // Only `covered` is used (for the waitlist button); delivery areas are never drawn for shoppers.
        api('service_area', here).then((v) => v == null ? null : asJson(v)).catchError((_) => null),
        // The outline is a nice-to-have: the check above still answers without it.
        api('building_at', here).then((v) => v == null ? null : asJson(v)).catchError((_) => null),
      ).wait;
      if (mounted && at == _center) {
        setState(() {
          _service = s;
          _covered = area?['covered'] as bool?;
          _building = building;
        });
      }
    } catch (e) {
      if (mounted && at == _center) showError(context, e);
    } finally {
      if (mounted && at == _center) setState(() => _checking = false);
    }
  }

  /// Mapbox's name for the spot, for the card. Skipped for a nudge of a few metres: same name, and it saves allowance.
  Future<void> _lookUp(LatLng at) async {
    if (_placeAt case final last? when const Distance().distance(last, at) < 25) return;
    final place = await placeAt(at);
    if (!mounted || at != _center) return;
    setState(() {
      _place = place;
      _placeAt = place == null ? null : at;
    });
  }

  void _moved(MapCamera camera, bool byHand) {
    if (camera.center == _center) return; // a resize (the keyboard opening) or a zoom on the pin: same spot
    _center = camera.center;
    // Confirm waits for the answer about the new spot. Only a drag sets state here: other moves can come mid-build.
    if (byHand && !_checking) setState(() => _checking = true);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 600), _check);
  }

  void _goTo(LatLng p) {
    setState(() => _checking = true);
    _map.move(p, 18); // the map then reports the move, which checks the new spot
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

  void _typed(String q) {
    _searchDebounce?.cancel();
    final words = q.trim();
    setState(() {
      if (words.length >= 3) return;
      _asked++; // too short to search: drop any answer still on its way
      _searched = '';
      _societies = _places = const [];
    });
    if (words.length >= 3) _searchDebounce = Timer(const Duration(milliseconds: 400), () => _find(words));
  }

  /// Our own societies first (they have gates and towers on record), then Mapbox's places.
  Future<void> _find(String q) async {
    final ask = ++_asked;
    final near = _center;
    var societies = const <MapPlace>[];
    try {
      societies = [
        for (final s in asList(await api('society_search', {'p_q': q, 'p_lat': near.latitude, 'p_lng': near.longitude})))
          (
            name: '${s['name']}',
            area: s['area'] is String ? s['area'] as String : '',
            at: LatLng((s['lat'] as num).toDouble(), (s['lng'] as num).toDouble()),
          ),
      ];
    } catch (e) {
      if (mounted && ask == _asked) showError(context, e);
    }
    if (!mounted || ask != _asked) return;
    setState(() => _societies = societies);
    final places = await searchPlaces(q, near);
    if (!mounted || ask != _asked) return;
    setState(() {
      _places = places;
      _searched = q;
    });
  }

  void _pick(MapPlace p) {
    _asked++;
    _search.clear();
    _searchFocus.unfocus();
    setState(() {
      _searched = '';
      _societies = _places = const [];
    });
    _goTo(p.at);
  }

  String get _title => _building?['name'] as String? ?? _place?.name ?? 'Pinned location';

  String get _area => switch (_place?.area) {
        final String a when a.isNotEmpty => a,
        _ => '${_center.latitude.toStringAsFixed(5)}, ${_center.longitude.toStringAsFixed(5)}',
      };

  Future<void> _next() async {
    final saved = await Navigator.of(context).push<Json>(MaterialPageRoute(
      builder: (_) => _AddressDetails(
        at: _center,
        title: _title,
        area: _area,
        building: _building,
        first: widget.first,
        existing: widget.existing,
      ),
    ));
    if (saved != null && mounted && !widget.first) Navigator.pop(context, saved);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = _service;
    // A spot closed only for now (rain, night, a busy edge, an event) can still be saved.
    final allowed = s?['serviceable'] == true || closedForNow(s) || !widget.first;
    final searching = _search.text.trim().length >= 3;
    return Scaffold(
      body: Column(children: [
        Expanded(
          child: Stack(children: [
            FlutterMap(
              mapController: _map,
              options: MapOptions(
                initialCenter: _center,
                initialZoom: 17,
                minZoom: 11,
                maxZoom: 19,
                onPositionChanged: _moved,
                onTap: (_, _) => _searchFocus.unfocus(),
                interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
              ),
              children: [
                const MapTiles(app: 'in.vestra.customer', detail: true),
                if (_building case final b?)
                  PolygonLayer(polygons: [
                    for (final ring in outerRings(asJson(b['area'] ?? {})))
                      Polygon(points: ring, color: _outline.withValues(alpha: 0.12), borderColor: _outline, borderStrokeWidth: 2.5),
                  ]),
                // Mapbox's credit (its Geocoding and map terms require it), bottom left.
                const MapCredit(),
              ],
            ),
            // The outline's source asks for its credit (e.g. OpenStreetMap's licence).
            if (_building?['credit'] case final String credit)
              Positioned(
                left: 36,
                bottom: 10,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(99)),
                  child: Text(credit, style: const TextStyle(fontSize: 10, color: Colors.white)),
                ),
              ),
            // The pin's tip marks the map's centre; the bubble sits just above it.
            IgnorePointer(
              child: Center(
                child: Transform.translate(
                  offset: const Offset(0, -20),
                  child: Icon(Icons.location_on_rounded, size: 44, color: c.accent),
                ),
              ),
            ),
            IgnorePointer(
              child: Center(
                child: Transform.translate(
                  offset: const Offset(0, -46),
                  child: const FractionalTranslation(translation: Offset(0, -0.5), child: _PinBubble()),
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 44, // above the map credits in the bottom-left corner
              child: Center(
                child: Material(
                  color: c.surface,
                  elevation: 3,
                  shape: StadiumBorder(side: BorderSide(color: c.accent.withValues(alpha: 0.5))),
                  child: InkWell(
                    customBorder: const StadiumBorder(),
                    onTap: _locating ? null : _locate,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        _locating
                            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                            : Icon(Icons.my_location_rounded, size: 18, color: c.accent),
                        const SizedBox(width: 8),
                        Text('Use current location', style: context.text.titleSmall?.copyWith(color: c.accent)),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Column(children: [
                  Row(children: [
                    if (!widget.first) ...[
                      Material(
                        color: c.surface,
                        shape: const CircleBorder(),
                        elevation: 2,
                        child: IconButton(
                          tooltip: 'Back',
                          icon: const Icon(Icons.arrow_back_rounded),
                          onPressed: () => Navigator.maybePop(context),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Material(
                        color: c.surface,
                        elevation: 2,
                        borderRadius: BorderRadius.circular(14),
                        child: TextField(
                          controller: _search,
                          focusNode: _searchFocus,
                          onChanged: _typed,
                          textInputAction: TextInputAction.search,
                          decoration: InputDecoration(
                            hintText: 'Search for your society, area or street',
                            prefixIcon: const Icon(Icons.search_rounded),
                            suffixIcon: _search.text.isEmpty
                                ? null
                                : IconButton(
                                    tooltip: 'Clear',
                                    icon: const Icon(Icons.close_rounded),
                                    onPressed: () {
                                      _search.clear();
                                      _typed('');
                                    },
                                  ),
                            filled: false,
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            contentPadding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                        ),
                      ),
                    ),
                  ]),
                  if (searching && (_societies.isNotEmpty || _places.isNotEmpty || _searched.isNotEmpty))
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Material(
                        color: c.surface,
                        elevation: 3,
                        borderRadius: BorderRadius.circular(14),
                        clipBehavior: Clip.antiAlias,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 320),
                          child: ListView(shrinkWrap: true, padding: const EdgeInsets.symmetric(vertical: 4), children: [
                            for (final p in _societies) _Hit(place: p, icon: Icons.apartment_rounded, onTap: () => _pick(p)),
                            for (final p in _places) _Hit(place: p, icon: Icons.place_outlined, onTap: () => _pick(p)),
                            if (_societies.isEmpty && _places.isEmpty)
                              Padding(
                                padding: const EdgeInsets.all(16),
                                child: Text('No matches. Try your society or area name, or move the map.',
                                    style: context.text.bodySmall),
                              ),
                          ]),
                        ),
                      ),
                    ),
                ]),
              ),
            ),
          ]),
        ),
        Container(
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.18), blurRadius: 16)],
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text('Delivering your order to', style: context.text.bodySmall?.copyWith(color: c.muted)),
                const SizedBox(height: 8),
                AnimatedOpacity(
                  opacity: _checking ? 0.6 : 1,
                  duration: const Duration(milliseconds: 150),
                  child: Row(children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(color: c.accent.withValues(alpha: 0.12), shape: BoxShape.circle),
                      child: Icon(Icons.location_on_rounded, size: 20, color: c.accent),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(_title, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleMedium),
                        Text(_area, maxLines: 2, overflow: TextOverflow.ellipsis, style: context.text.bodySmall),
                      ]),
                    ),
                    TextButton(onPressed: _searchFocus.requestFocus, child: const Text('Change')),
                  ]),
                ),
                const SizedBox(height: 12),
                _ServiceBanner(service: s, checking: _checking),
                // Outside every delivery area (not just closed for now): ask to be told when Vestra comes here.
                if (s != null && s['serviceable'] != true && _covered == false)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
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
                    padding: const EdgeInsets.only(top: 10),
                    child: Wrap(spacing: 8, runSpacing: 8, children: [
                      Text('Test spots:', style: context.text.bodySmall),
                      ActionChip(label: const Text('Baner'), onPressed: () => _goTo(_baner)),
                      ActionChip(label: const Text('Megapolis (drone)'), onPressed: () => _goTo(const LatLng(18.5802, 73.6932))),
                      ActionChip(label: const Text('Koregaon Park'), onPressed: () => _goTo(const LatLng(18.5362, 73.8940))),
                    ]),
                  ),
                const SizedBox(height: 12),
                BusyButton(
                  onPressed: _checking || !allowed ? null : _next,
                  child: Text(allowed || _checking ? 'Confirm location' : 'Move the pin to a delivery area'),
                ),
              ]),
            ),
          ),
        ),
      ]),
    );
  }
}

/// "Your order will be delivered here", in a dark bubble pointing down at the pin.
class _PinBubble extends StatelessWidget {
  const _PinBubble();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(color: c.ink, borderRadius: BorderRadius.circular(12)),
        child: Column(children: [
          Text('Your order will be delivered here', style: context.text.titleSmall?.copyWith(color: c.bg)),
          Text('Move the pin to your exact building', style: context.text.bodySmall?.copyWith(color: c.bg.withValues(alpha: 0.75))),
        ]),
      ),
      Transform.translate(
        offset: const Offset(0, -5),
        child: Transform.rotate(angle: 0.785, child: Container(width: 10, height: 10, color: c.ink)),
      ),
    ]);
  }
}

/// One search result: a society of ours or a Mapbox place.
class _Hit extends StatelessWidget {
  const _Hit({required this.place, required this.icon, required this.onTap});
  final MapPlace place;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListTile(
        dense: true,
        leading: Icon(icon, color: context.colors.muted),
        title: Text(place.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: place.area.isEmpty ? null : Text(place.area, maxLines: 1, overflow: TextOverflow.ellipsis),
        onTap: onTap,
      );
}

/// Step 2 of adding an address: flat, tower and floor for the confirmed pin. Pops with the saved address.
class _AddressDetails extends StatefulWidget {
  const _AddressDetails({
    required this.at,
    required this.title,
    required this.area,
    required this.building,
    required this.first,
    required this.existing,
  });
  final LatLng at;
  final String title, area;
  final Json? building, existing;
  final bool first;

  @override
  State<_AddressDetails> createState() => _AddressDetailsState();
}

class _AddressDetailsState extends State<_AddressDetails> {
  late final _society = TextEditingController(text: widget.existing?['society'] ?? widget.building?['name']);
  late final _tower = TextEditingController(text: widget.existing?['tower']);
  late final _flat = TextEditingController(text: widget.existing?['flat']);
  late final _floor = TextEditingController(text: widget.existing?['floor']);
  late final _landmark = TextEditingController(text: widget.existing?['landmark']);
  // One of addressLabels; a saved name that isn't one of them comes back as Other with that name typed in.
  late String _label = switch (widget.existing?['label']) {
    null => 'Home',
    final String l when addressLabels.contains(l) => l,
    _ => 'Other',
  };
  late final _otherName =
      TextEditingController(text: _label == 'Other' && widget.existing?['label'] != 'Other' ? (widget.existing?['label'] as String?) : null);
  String? _flatError;
  // The approved society around the pin (society_at): its towers, and the name to fill in. Null outside one.
  Json? _soc;
  late String? _towerId = widget.existing?['tower_id'] as String?;
  String? _farNote; // when the phone's location is far from the pin

  @override
  void initState() {
    super.initState();
    _loadSociety();
    _farCheck();
  }

  @override
  void dispose() {
    for (final c in [_society, _tower, _flat, _floor, _landmark, _otherName]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadSociety() async {
    try {
      final soc = await api('society_at', {'p_lat': widget.at.latitude, 'p_lng': widget.at.longitude});
      if (soc == null || !mounted) return;
      final s = asJson(soc);
      setState(() {
        _soc = s;
        // Our society's name wins over the map's, unless the shopper already typed their own.
        final typed = _society.text.trim();
        if (typed.isEmpty || typed == widget.building?['name']) _society.text = '${s['name']}';
        if (!asList(s['towers']).any((t) => t['id'] == _towerId)) _towerId = null;
      });
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  /// When the phone already allows location and it's more than 300 m from the pin, say so. They may be setting up an
  /// address elsewhere, so it only warns.
  Future<void> _farCheck() async {
    try {
      final permission = await Geolocator.checkPermission();
      if (permission != LocationPermission.whileInUse && permission != LocationPermission.always) return;
      final p = await Geolocator.getCurrentPosition(locationSettings: const LocationSettings(timeLimit: Duration(seconds: 6)));
      final m = const Distance().as(LengthUnit.Meter, LatLng(p.latitude, p.longitude), widget.at);
      if (m > 300 && mounted) {
        setState(() => _farNote = 'Your phone is about ${m >= 1000 ? '${(m / 1000).toStringAsFixed(1)} km' : '${(m / 10).round() * 10} m'} '
            'from this pin. If you\'re at home, tap Change and move the pin onto your building.');
      }
    } catch (_) {
      // No location: nothing to compare with.
    }
  }

  Future<void> _save() async {
    if (_flat.text.trim().isEmpty) {
      setState(() => _flatError = 'Add your flat or house number.');
      return;
    }
    setState(() => _flatError = null);
    final saved = asJson(await api('save_address', {
      'p': {
        'id': widget.existing?['id'],
        'lat': widget.at.latitude,
        'lng': widget.at.longitude,
        'label': _label == 'Other' && _otherName.text.trim().isNotEmpty ? _otherName.text.trim() : _label,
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
    if (mounted) Navigator.pop(context, saved);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final towers = asList(_soc?['towers']);
    return Scaffold(
      appBar: AppBar(title: const Text('Add address details')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        // A small, still picture of the confirmed pin.
        ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: SizedBox(
            height: 140,
            child: FlutterMap(
              options: MapOptions(
                initialCenter: widget.at,
                initialZoom: 17,
                interactionOptions: const InteractionOptions(flags: InteractiveFlag.none),
              ),
              children: [
                const MapTiles(app: 'in.vestra.customer', detail: true),
                PolygonLayer(polygons: [
                  for (final ring in outerRings(asJson(widget.building?['area'] ?? {})))
                    Polygon(points: ring, color: _outline.withValues(alpha: 0.12), borderColor: _outline, borderStrokeWidth: 2),
                ]),
                MarkerLayer(markers: [
                  Marker(
                    point: widget.at,
                    width: 36,
                    height: 36,
                    alignment: Alignment.topCenter, // the pin's tip on the spot
                    child: Icon(Icons.location_on_rounded, size: 36, color: c.accent),
                  ),
                ]),
                const MapCredit(),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleMedium),
              Text(widget.area, maxLines: 2, overflow: TextOverflow.ellipsis, style: context.text.bodySmall),
            ]),
          ),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Change')),
        ]),
        if (_farNote != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_farNote!, style: context.text.bodySmall?.copyWith(color: c.warn)),
          ),
        const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final l in addressLabels)
            ChoiceChip(
              avatar: Icon(labelIcon(l), size: 18, color: _label == l ? c.bg : c.ink),
              label: Text(l),
              showCheckmark: false,
              selected: _label == l,
              labelStyle: TextStyle(color: _label == l ? c.bg : c.ink, fontWeight: FontWeight.w700),
              onSelected: (_) => setState(() => _label = l),
            ),
        ]),
        if (_label == 'Other') ...[
          const SizedBox(height: 10),
          TextField(
            controller: _otherName,
            maxLength: 30,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(labelText: 'Name this place', hintText: "e.g. Mom's house, Gym"),
          ),
        ],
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
            child: towers.isEmpty
                ? TextField(controller: _tower, decoration: const InputDecoration(labelText: 'Tower / wing'))
                : DropdownButtonFormField<String?>(
                    key: ValueKey(_soc?['id']),
                    initialValue: _towerId,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Tower / wing'),
                    items: [
                      for (final t in towers)
                        DropdownMenuItem(value: t['id'] as String, child: Text('${t['name']}', overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: (v) => setState(() {
                      _towerId = v;
                      _tower.text = '${towers.firstWhere((t) => t['id'] == v)['name']}';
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
        BusyButton(onPressed: _save, child: const Text('Save address')),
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
                  leading: Icon(labelIcon(a['label'])),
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
