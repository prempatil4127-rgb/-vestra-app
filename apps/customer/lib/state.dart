import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:vestra_core/vestra_core.dart';

/// Where the phone keeps the last look it saw.
const seasonKey = 'store_theme';

/// One size/colour in the bag, with the product details needed to draw it.
class BagLine {
  BagLine({required this.product, required this.sku, required this.qty});
  final Json product;
  Json sku;
  int qty;

  /// The price when it was added, once the store's price has changed since (see AppState.repriceBag).
  int? was;

  String get skuId => sku['id'] as String;
  int get price => (sku['price'] as num).toInt();
}

/// The signed-in customer, their addresses and their bag. Prices in the bag are only an estimate;
/// the server prices everything again in quote_order and place_order.
class AppState extends ChangeNotifier {
  Json? me;
  List<Json> addresses = [];
  Json? address;
  final Map<String, BagLine> bag = {};

  /// Banners, coupons and the section/category tree (see storefront()).
  Json storefront = const {};

  /// Coupon picked from an offer; the bag applies it.
  String? coupon;

  /// Products the shopper hearted, newest first.
  List<String> wished = [];
  bool isWished(String product) => wished.contains(product);

  Future<void> loadWishlist() async {
    wished = [for (final id in (await api('my_wishlist_ids') as List? ?? const [])) '$id'];
    notifyListeners();
  }

  /// Hearts at once and lets the server confirm; puts it back if the server says no.
  Future<void> toggleWish(String product) async {
    final before = [...wished];
    wished = isWished(product) ? [...wished.where((id) => id != product)] : [product, ...wished];
    notifyListeners();
    try {
      await api('wishlist_toggle', {'p_product': product});
    } catch (_) {
      wished = before;
      notifyListeners();
      rethrow;
    }
  }

  /// Named boards of saved pieces, newest first, each with its product ids.
  List<Json> collections = [];

  Future<void> loadCollections() => _setCollections(api('my_collections'));
  Future<void> createCollection(String name, {String? product}) =>
      _setCollections(api('collection_create', {'p_name': name, 'p_product': product}));
  Future<void> renameCollection(String id, String name) =>
      _setCollections(api('collection_rename', {'p_collection': id, 'p_name': name}));
  Future<void> deleteCollection(String id) => _setCollections(api('collection_delete', {'p_collection': id}));
  Future<void> toggleInCollection(String id, String product) async {
    await api('collection_toggle', {'p_collection': id, 'p_product': product});
    await loadCollections();
  }

  bool inACollection(String product) => collections.any((c) => (c['product_ids'] as List).contains(product));

  Future<void> _setCollections(Future<Object?> call) async {
    collections = asList(await call);
    notifyListeners();
  }

  /// This app's build number (the +N in pubspec), compared with min_app_build in settings.
  int build = 0;

  /// Alerts the shopper switched off (set_alert).
  List<String> get mutedAlerts => [for (final k in me?['muted_alerts'] as List? ?? const []) '$k'];

  Future<void> setAlert(String kind, bool on) async {
    me = {...?me, 'muted_alerts': await api('set_alert', {'p_kind': kind, 'p_on': on})};
    notifyListeners();
  }

  /// The style quiz: who they shop for ('women', 'men', 'all') and the vibes they like.
  Future<void> setStyle(String shopFor, List<String> vibes) async {
    me = asJson(await api('set_style', {'p_shop_for': shopFor, 'p_vibes': vibes}));
    notifyListeners();
  }

  Json get settings => asJson(me?['settings'] ?? const {});
  bool get isDev => settings['env'] == 'dev';
  String? get storeId => address?['store_id'] as String?;
  bool get serviceable => address?['serviceable'] == true;

  /// While the store is outside its hours, when it opens: "8 AM" or "tomorrow, 8 AM". Null while it's open.
  String? get opensAt {
    final t = parseTime(address?['next_open_at']);
    if (t == null || !t.isAfter(DateTime.now())) return null;
    final time = clock(t).replaceAll(':00', '');
    return t.day == DateTime.now().day ? time : 'tomorrow, $time';
  }

  /// Within its hours but not taking orders for a few minutes (too busy, or paused by staff).
  bool get storeBusy => address?['store_open'] == false && opensAt == null;

  /// The store is paused because no rider is online: home says "Closed now" until one is back.
  bool get noRiders => storeBusy && address?['no_riders'] == true;
  int get bagCount => bag.values.fold(0, (n, l) => n + l.qty);
  int get bagEstimate => bag.values.fold(0, (n, l) => n + l.price * l.qty);
  List<Json> get bagItems => [for (final l in bag.values) {'sku_id': l.skuId, 'qty': l.qty}];
  List<Json> get offers => asList(storefront['offers']);
  List<Json> get coupons => asList(storefront['coupons']);
  List<Json> get sections => asList(storefront['categories']);

  /// A word list ops edit in Console → Settings (search_hints, popular_searches); [fallback] until the backend has it.
  List<String> words(String key, List<String> fallback) {
    final v = settings[key];
    return v is List && v.isNotEmpty ? [for (final w in v) '$w'] : fallback;
  }

  Future<void> load() async {
    me = await loadMe();
    // Android APKs split per ABI report 1000 × ABI + build (arm64 build 3 is 2003); keep the pubspec +N ops type in.
    build = (int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ?? 0) % 1000;
    if (me != null) {
      seasonMode.value = settings['store_theme'] == 'diwali' ? 'diwali' : 'default';
      await (await SharedPreferences.getInstance()).setString(seasonKey, seasonMode.value);
    }
    await Future.wait([loadAddresses(), loadStorefront(), loadWishlist(), loadWallet(), loadCollections(), _loadBag(), loadPass()]);
  }

  /// Money in the Vestra wallet (gift cards, referral rewards, refunds), in paise.
  int walletBalance = 0;

  Future<void> loadWallet() async {
    walletBalance = ((asJson(await api('my_wallet'))['balance'] as num?) ?? 0).toInt();
    notifyListeners();
  }

  /// The shopper's Vestra Pass (my_pass): {active, ends_at, price, days, enabled, benefits, saved_total}. Null until
  /// it loads, or when it can't.
  Json? pass;
  bool get passActive => pass?['active'] == true;

  Future<void> loadPass() async {
    try {
      pass = asJson(await api('my_pass'));
    } catch (e) {
      debugPrint('my_pass: $e'); // the Pass is extra: the app works without it
    }
    notifyListeners();
  }

  /// The store's look, from Console > Settings: 'diwali' or 'default'. Kept on the phone for the next launch.
  final seasonMode = ValueNotifier('default');

  Future<void> loadStorefront() async {
    storefront = asJson(await api('storefront'));
    notifyListeners();
  }

  void useCoupon(String? code) {
    coupon = code;
    notifyListeners();
  }

  Future<void> loadAddresses() async {
    addresses = asList(await api('my_addresses'));
    final keep = addresses.where((a) => a['id'] == address?['id']);
    address = keep.isNotEmpty
        ? keep.first
        : addresses.where((a) => a['is_default'] == true).firstOrNull ?? addresses.firstOrNull;
    notifyListeners();
  }

  void useAddress(Json a) {
    address = a;
    notifyListeners();
  }

  Future<void> updateProfile(String name, String language) async {
    me = asJson(await api('update_profile', {'p_full_name': name, 'p_language': language}));
    notifyListeners();
  }

  /// The bag saved to the account, so it follows the shopper to another phone. The phone's own bag wins.
  Future<void> _loadBag() async {
    if (bag.isNotEmpty) return _saveBag();
    for (final l in asList(await api('my_bag'))) {
      final sku = asJson(l['sku']);
      bag[sku['id'] as String] = BagLine(product: asJson(l['product']), sku: sku, qty: (l['qty'] as num).toInt());
    }
    notifyListeners();
  }

  Timer? _bagSave;

  // Saved a moment after the last change, so tapping + five times sends one save.
  void _saveBag() {
    _bagSave?.cancel();
    _bagSave = Timer(const Duration(milliseconds: 700), () {
      api('save_bag', {'p_items': bagItems}).catchError((_) => null); // shortcut: a failed save is retried on the next change
    });
  }

  /// Takes today's prices from a quote, so the bag bar and totals follow; each line remembers what it was.
  void repriceBag(List<Json> quoted) {
    var changed = false;
    for (final q in quoted) {
      final line = bag[q['sku_id']];
      final now = (q['price'] as num?)?.toInt();
      if (line == null || now == null || now == line.price) continue;
      line.was ??= line.price;
      line.sku = {...line.sku, 'price': now};
      changed = true;
    }
    if (changed) {
      _saveBag();
      notifyListeners();
    }
  }

  int qtyOf(String skuId) => bag[skuId]?.qty ?? 0;
  int productQty(String productId) => bag.values.where((l) => l.product['id'] == productId).fold(0, (n, l) => n + l.qty);

  void add(Json product, Json sku) {
    final line = bag[sku['id']];
    if (line != null) {
      line.qty = (line.qty + 1).clamp(1, 5);
    } else {
      bag[sku['id'] as String] = BagLine(product: product, sku: sku, qty: 1);
    }
    _saveBag();
    notifyListeners();
  }

  /// The sale drop whose pieces are in the bag (their SKUs in [dropSkus]): quote_order and place_order get it as
  /// p_drop, so they're priced at the drop price while the shopper's turn lasts.
  String? _drop;
  final dropSkus = <String>{};
  String? get bagDrop => _drop != null && bag.keys.any(dropSkus.contains) ? _drop : null;

  /// Adds a drop piece (from drops_live) at its drop price. Pieces of another drop leave the bag.
  void addDropPiece(String drop, Json item) {
    if (_drop != drop) {
      bag.removeWhere((sku, _) => dropSkus.contains(sku));
      dropSkus.clear();
      _drop = drop;
    }
    dropSkus.add(item['sku_id'] as String);
    add({'id': item['product_id'], 'title': item['title'], 'brand': item['brand'], 'image': item['image']},
        {'id': item['sku_id'], 'size': item['size'], 'colour': item['colour'], 'colour_hex': item['colour_hex'], 'price': item['drop_price']});
  }

  void setQty(String skuId, int qty) {
    if (qty <= 0) {
      bag.remove(skuId);
    } else {
      bag[skuId]?.qty = qty.clamp(1, 5);
    }
    _saveBag();
    notifyListeners();
  }

  void clearBag() {
    bag.clear();
    dropSkus.clear();
    _drop = null;
    coupon = null;
    _saveBag();
    notifyListeners();
  }

  void reset() {
    _bagSave?.cancel();
    me = null;
    addresses = [];
    address = null;
    bag.clear();
    dropSkus.clear();
    _drop = null;
    storefront = const {};
    coupon = null;
    collections = [];
  }
}

final app = AppState();
