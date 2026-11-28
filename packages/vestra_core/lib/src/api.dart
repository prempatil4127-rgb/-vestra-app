import 'dart:math' as math;
import 'dart:typed_data';

import 'package:supabase_flutter/supabase_flutter.dart';

import 'live.dart';
import 'push.dart';

/// Backend address. Defaults to the local dev backend (`npm run dev:api`); release builds pass
/// `--dart-define=SUPABASE_URL=... --dart-define=SUPABASE_KEY=...` with the real project's values.
const supabaseUrl = String.fromEnvironment('SUPABASE_URL', defaultValue: 'http://localhost:54321');
const supabaseKey = String.fromEnvironment('SUPABASE_KEY', defaultValue: 'local-dev-key');

/// Whether this build talks to the local dev backend (on this computer, or the Android emulator's view of it).
bool get localBackend => supabaseUrl.contains('localhost') || supabaseUrl.contains('10.0.2.2');

typedef Json = Map<String, dynamic>;

/// A backend error. [code] is stable (e.g. OUT_OF_STOCK) for app logic; [message] is safe to show people.
class ApiException implements Exception {
  ApiException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => message;
}

Future<void> initBackend() async {
  await Supabase.initialize(url: supabaseUrl, publishableKey: supabaseKey);
  _db.auth.onAuthStateChange.listen((_) => _privateFiles.clear());
  startLive();
}

SupabaseClient get _db => Supabase.instance.client;

/// Calls a backend function. Every Vestra function returns JSON (or nothing).
Future<T> api<T>(String fn, [Json? args]) async {
  try {
    final result = await _db.rpc(fn, params: args ?? const {});
    return result as T;
  } on PostgrestException catch (e) {
    // Account gone or login expired: sign out, and the app's root shows the login screen.
    if (e.message == 'NOT_SIGNED_IN' || e.code == 'PGRST301' || e.code == 'PGRST303') {
      signOut().ignore();
      throw ApiException('NOT_SIGNED_IN', 'Please sign in again.');
    }
    throw ApiException(e.message, e.hint ?? _fallback(e));
  } on AuthException catch (e) {
    throw ApiException('AUTH', e.message);
  } catch (e) {
    if (e is ApiException) rethrow;
    throw ApiException('NETWORK', 'Can\'t reach Vestra. Check your internet and try again.');
  }
}

String _fallback(PostgrestException e) => switch (e.code) {
      '42501' => 'Your account can\'t do this.',
      'PGRST202' => 'This app needs an update.',
      _ => 'Something went wrong. Please try again.',
    };

Json asJson(dynamic v) => (v as Map).cast<String, dynamic>();
List<Json> asList(dynamic v) => [for (final x in (v as List? ?? const [])) asJson(x)];

bool get signedIn => _db.auth.currentSession != null;
Stream<AuthState> get authChanges => _db.auth.onAuthStateChange;

Future<void> sendOtp(String phone) async {
  try {
    await _db.auth.signInWithOtp(phone: phone);
  } on AuthException catch (e) {
    // A 429 carries the wait ("Too many codes. Try again in 40 minutes."), from the send-sms hook or the dev API.
    throw ApiException('AUTH', e.statusCode == '429' && e.message.isEmpty ? 'Too many tries. Wait a minute and try again.' : e.message);
  } catch (_) {
    throw ApiException('NETWORK', 'Can\'t reach Vestra. Check your internet and try again.');
  }
}

Future<void> verifyOtp(String phone, String code) async {
  try {
    await _db.auth.verifyOTP(phone: phone, token: code, type: OtpType.sms);
  } on AuthException catch (e) {
    // Too many wrong codes (per number on the dev API, per network on hosted Supabase): fixed words, as hosted text is technical.
    if (e.statusCode == '429') throw ApiException('AUTH', 'Too many tries. Wait a few minutes, then ask for a new code.');
    throw ApiException('BAD_OTP', 'That code didn\'t work. Check it or send a new one.');
  } catch (_) {
    throw ApiException('NETWORK', 'Can\'t reach Vestra. Check your internet and try again.');
  }
}

Future<void> signOut() async {
  _privateFiles.clear();
  await forgetPush();
  await _db.auth.signOut();
}

/// Public URL of a photo: a path in Supabase Storage, or a full https link used as is.
String imageUrl(String path) =>
    path.startsWith('https://') ? path : '$supabaseUrl/storage/v1/object/public/product-images/$path';

/// Uploads a photo to the public product-images bucket under [folder] (a brand id, or "vestra" for ops)
/// and returns its storage path.
Future<String> uploadImage(String folder, Uint8List bytes, String extension) =>
    _upload('product-images', folder, bytes, extension);

/// Uploads a private photo (a KYC document or a complaint photo) into the signed-in person's own folder of
/// [bucket]. Only they and Vestra ops can open it.
Future<String> uploadPrivate(String bucket, Uint8List bytes, String extension) =>
    _upload(bucket, _db.auth.currentUser!.id, bytes, extension);

/// Deletes files from the signed-in person's own folder of [bucket].
Future<void> removePrivate(String bucket, List<String> paths) async {
  if (paths.isEmpty) return;
  await _db.storage.from(bucket).remove(paths);
  for (final p in paths) {
    _privateFiles.remove('${_db.auth.currentUser?.id}/$bucket/$p');
  }
}

Future<String> _upload(String bucket, String folder, Uint8List bytes, String extension) async {
  final ext = extension.toLowerCase() == 'jpg' ? 'jpeg' : extension.toLowerCase();
  final path = '$folder/${DateTime.now().millisecondsSinceEpoch}.$ext';
  try {
    await _db.storage.from(bucket).uploadBinary(path, bytes, fileOptions: FileOptions(contentType: ext == 'mp4' ? 'video/mp4' : 'image/$ext'));
    return path;
  } on StorageException catch (e) {
    throw ApiException('UPLOAD', switch (e.statusCode) {
      '413' when ext == 'mp4' => 'That video is too big. Use one under 25 MB.',
      '413' => 'That photo is too big. Use one under 5 MB.',
      _ => e.message,
    });
  } catch (_) {
    throw ApiException('NETWORK', 'Can\'t reach Vestra. Check your internet and try again.');
  }
}

final _privateFiles = <String, Future<Uint8List>>{};

/// Downloads a private photo with the signed-in person's access. Kept for the session so screens that
/// refresh don't download it again; a failed download is retried next time.
Future<Uint8List> privateFile(String bucket, String path) {
  final user = _db.auth.currentUser;
  if (user == null) return Future.error(ApiException('NOT_SIGNED_IN', 'Please sign in again.'));
  final key = '${user.id}/$bucket/$path';
  return _privateFiles[key] ??= _db.storage.from(bucket).download(path).catchError((Object e) {
    _privateFiles.remove(key);
    throw e;
  });
}

// Vestra's map styles on Mapbox (prem4127 account; style files in `docs/design/`). Edit a look in Mapbox Studio and
// publish; the apps pick it up with no release. The Mapbox token is not in the source: builds pass it with
// `--dart-define-from-file=dart_defines.json` (git-ignored; see dart_defines.example.json). It is a public (pk.) token,
// readable from any shipped app, so its protection is its scopes and restrictions at Mapbox. Without it, maps use
// OpenStreetMap's own tiles (development only). `--dart-define=MAP_TILES=<tile url>` overrides every map (e.g. offline).
const _mapOverride = String.fromEnvironment('MAP_TILES');
const _mapToken = String.fromEnvironment('MAPBOX_TOKEN');
String _tiles(String style) => _mapOverride.isNotEmpty ? _mapOverride : mapboxTiles(style, _mapToken);

/// The tile address for a Mapbox [style] (Vestra's own, or Mapbox's ready-made ones with [account] 'mapbox'), or
/// OpenStreetMap's tiles when there's no [token].
String mapboxTiles(String style, String token, {String account = 'prem4127'}) => token.isEmpty
    ? 'https://tile.openstreetmap.org/{z}/{x}/{y}.png'
    : 'https://api.mapbox.com/styles/v1/$account/$style/tiles/256/{z}/{x}/{y}@2x?access_token=$token';

/// Map tiles for the customer and rider apps: Vestra Day from sunrise to sunset in Pune, Vestra Night after.
// shortcut: a map picks its style when its screen opens, not at the sunset minute; fine for a sub-hour screen.
String get mapTiles => _tiles(isPuneDaytime() ? 'cmwfbdxn7005b01sd2ys21mol' : 'cmwfbflhg00g801r5ed3g240e');

/// Mapbox's own Traffic Day / Night styles (live road traffic), same token and clock. Null without a Mapbox token.
String? get trafficTiles => _mapToken.isEmpty || _mapOverride.isNotEmpty
    ? null
    : 'https://api.mapbox.com/styles/v1/mapbox/${isPuneDaytime() ? 'traffic-day-v2' : 'traffic-night-v2'}/tiles/256/{z}/{x}/{y}@2x'
        '?access_token=$_mapToken';

/// Mapbox's detailed Streets (day) / Navigation Night styles, with shop, society and house-number labels: for placing
/// an address pin exactly. Same token and clock.
String get detailMapTiles => _mapOverride.isNotEmpty
    ? _mapOverride
    : mapboxTiles(isPuneDaytime() ? 'streets-v12' : 'navigation-night-v1', _mapToken, account: 'mapbox');

/// Map tiles for Vestra Console and Store Console: the calmer Ops Day / Ops Night styles, same clock.
String get opsMapTiles => _tiles(isPuneDaytime() ? 'cmwfbh6vu00k601s89xpu7lta' : 'cmwfbioim00gc01r596bx8z4j');

/// Whether the sun is up in Pune at [now] (default: this moment). Sunrise and sunset come from the date and Pune's
/// position (NOAA's short formula, within a few minutes), in India time, whatever the device's own time zone.
bool isPuneDaytime([DateTime? now]) {
  final ist = (now ?? DateTime.now()).toUtc().add(const Duration(hours: 5, minutes: 30));
  final (rise, set) = puneSunMinutes(ist);
  final minute = ist.hour * 60 + ist.minute;
  return minute >= rise && minute < set;
}

/// Pune's sunrise and sunset as minutes after midnight, India time, on [istDate]'s day.
(int, int) puneSunMinutes(DateTime istDate) {
  const lat = 18.52, lng = 73.86, rad = math.pi / 180;
  final day = istDate.difference(DateTime.utc(istDate.year)).inDays + 1;
  final b = 2 * math.pi * (day - 81) / 364;
  final eot = 9.87 * math.sin(2 * b) - 7.53 * math.cos(b) - 1.5 * math.sin(b); // equation of time, minutes
  final decl = -23.44 * math.cos(2 * math.pi * (day + 10) / 365) * rad;
  final hour = math.acos((math.sin(-0.833 * rad) - math.sin(lat * rad) * math.sin(decl)) / (math.cos(lat * rad) * math.cos(decl))) / rad;
  final noon = 720 - 4 * (lng - 82.5) - eot; // India time runs on 82.5 E
  return ((noon - 4 * hour).round(), (noon + 4 * hour).round());
}

/// Who the map comes from, shown on every map. Mapbox's terms require its name whenever its tiles are used.
// shortcut: text credit only, no Mapbox wordmark image; add the wordmark before a public launch on Mapbox tiles.
String get mapCredit => mapTiles.contains('api.mapbox.com') ? '© Mapbox © OpenStreetMap' : 'OpenStreetMap contributors';

/// The signed-in person's profile. (A gone account signs out inside api().)
Future<Json> loadMe() async {
  final me = asJson(await api('me'));
  setupPush(); // Not awaited: sign-in shouldn't wait on the push service.
  return me;
}

/// Asks Vestra's stylist (the stylist Edge Function): a message, earlier turns and maybe a photo in; a reply, style
/// ideas made of pieces in stock, and follow-up chips out.
Future<Json> askStylist(Json body) async {
  try {
    return asJson((await _db.functions.invoke('stylist', body: body)).data);
  } on FunctionException catch (e) {
    final d = e.details;
    throw ApiException('STYLIST', d is Map && d['message'] is String ? d['message'] as String : 'The stylist is busy. Try again.');
  } catch (_) {
    throw ApiException('NETWORK', 'Can\'t reach Vestra. Check your internet and try again.');
  }
}

/// Asks Exotel to ring this person, then connect them to the other side of the order (customer <-> rider).
/// Neither sees the other's real number. Returns the message to show.
Future<String> connectCall(String orderId) async {
  try {
    final r = await _db.functions.invoke('connect-call', body: {'order_id': orderId});
    return asJson(r.data)['message'] as String;
  } on FunctionException catch (e) {
    final d = e.details;
    throw ApiException('CALL', d is Map ? (d['hint'] ?? d['message']) as String : 'Couldn\'t start the call. Try again.');
  } on ApiException {
    rethrow;
  } catch (_) {
    throw ApiException('NETWORK', 'Can\'t reach Vestra. Check your internet and try again.');
  }
}
