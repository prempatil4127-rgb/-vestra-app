import 'package:flutter/foundation.dart';
import 'package:vestra_core/vestra_core.dart';

/// One size/colour in the bag, with the product details needed to draw it.
class BagLine {
  BagLine({required this.product, required this.sku, required this.qty});
  final Json product;
  final Json sku;
  int qty;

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

  Json get settings => asJson(me?['settings'] ?? const {});
  bool get isDev => settings['env'] == 'dev';
  String? get storeId => address?['store_id'] as String?;
  bool get serviceable => address?['serviceable'] == true;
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
    appearanceMode.value = me?['appearance'] as String? ?? 'system';
    await Future.wait([loadAddresses(), loadStorefront(), loadWishlist(), loadWallet()]);
  }

  /// Money in the Vestra wallet (gift cards, referral rewards, refunds), in paise.
  int walletBalance = 0;

  Future<void> loadWallet() async {
    walletBalance = ((asJson(await api('my_wallet'))['balance'] as num?) ?? 0).toInt();
    notifyListeners();
  }

  /// 'system', 'light' or 'dark'. Its own notifier, so the whole app rebuilds only when this changes.
  final appearanceMode = ValueNotifier('system');
  String get appearance => appearanceMode.value;

  Future<void> setAppearance(String value) async {
    final before = appearance;
    appearanceMode.value = value;
    notifyListeners();
    try {
      await api('set_appearance', {'p_appearance': value});
    } catch (_) {
      appearanceMode.value = before;
      notifyListeners();
      rethrow;
    }
  }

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

  int qtyOf(String skuId) => bag[skuId]?.qty ?? 0;
  int productQty(String productId) => bag.values.where((l) => l.product['id'] == productId).fold(0, (n, l) => n + l.qty);

  void add(Json product, Json sku) {
    final line = bag[sku['id']];
    if (line != null) {
      line.qty = (line.qty + 1).clamp(1, 5);
    } else {
      bag[sku['id'] as String] = BagLine(product: product, sku: sku, qty: 1);
    }
    notifyListeners();
  }

  void setQty(String skuId, int qty) {
    if (qty <= 0) {
      bag.remove(skuId);
    } else {
      bag[skuId]?.qty = qty.clamp(1, 5);
    }
    notifyListeners();
  }

  void clearBag() {
    bag.clear();
    coupon = null;
    notifyListeners();
  }

  void reset() {
    me = null;
    addresses = [];
    address = null;
    bag.clear();
    storefront = const {};
    coupon = null;
  }
}

final app = AppState();
