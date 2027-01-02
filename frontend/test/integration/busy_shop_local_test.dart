import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:uuid/uuid.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';

import 'local_shop.dart';

/// A busy shop: computers, phones and browsers press every action of the app
/// in random order and with random amounts, some of them without a connection.
/// Then everybody syncs and every number must be the same everywhere.
/// `SEED=7 backend/supabase/tests/two_devices/run.sh`; skipped without.
void main() {
  final env = Platform.environment;
  final info = env['BUSY_SHOP'];

  test('a busy shop ends with one truth', () async {
    final shop = jsonDecode(File(info!).readAsStringSync()) as Map;
    expect(Uri.parse(shop['url'] as String).host, '127.0.0.1');
    final day = _BusyShop(shop, int.parse(env['SEED']!));
    await day.open(
      webs: int.tryParse(env['WEBS'] ?? ''),
      phones: int.tryParse(env['PHONES'] ?? ''),
      pcs: int.tryParse(env['PCS'] ?? ''),
    );
    final steps = int.tryParse(env['STEPS'] ?? '') ?? 400;
    for (var i = 1; i <= steps; i++) {
      await day.step();
      if (i % 100 == 0 || i == steps) await day.compare('after $i steps');
    }
    day.report();
    expect(day.problems.join('\n'), '');
  },
      skip: info == null ? 'needs two_devices/run.sh with SEED' : false,
      timeout: const Timeout(Duration(minutes: 30)));
}

const _people = {
  'owner-1': 'owner',
  'seller-1': 'sara',
  'helper-1': 'abel',
};

/// One till: a computer or a phone (own database), or a browser.
class _Till {
  final String name;
  final AppBackend app;
  final BadLine line;
  final LocalDevice? native;
  final CloudApiClient? api;
  final Map<String, String> tokens;
  String user = 'owner-1';
  bool offline = false;
  _Till(
    this.name,
    this.app,
    this.line, {
    this.native,
    this.api,
    this.tokens = const {},
  });

  void signIn(String id) {
    user = id;
    native?.grants.currentUserId = id;
    api?.token = tokens[id];
  }
}

/// The browser's repositories, without the browser (CloudBackend needs one).
class _WebApp extends AppBackend {
  final CloudApiClient api;
  _WebApp(this.api);
  @override
  late final products = CloudProductRepository(api);
  @override
  late final productImages = CloudProductImageRepository(api);
  @override
  late final sales = CloudSaleRepository(api);
  @override
  late final pickups = CloudPickupRepository(api);
  @override
  late final bulkOrders = CloudBulkOrderRepository(api);
  @override
  late final shopProfile = CloudShopProfileRepository(api);
  @override
  late final reporting = CloudReportingRepository(api);
  @override
  late final users = CloudUserRepository(api);
  @override
  late final shifts = CloudShiftRepository(api);
  @override
  late final picklists = CloudPicklistRepository(api);
  @override
  InventoryRepository get inventory => _inventory;
  late final _inventory = CloudInventoryRepository(api);
  @override
  PosInventoryRepository get posInventory => _inventory;
  @override
  late final stockOperations = CloudStockOperationsRepository(api);
  @override
  late final directPurchases = CloudDirectPurchaseRepository(api);
  @override
  late final credit = CloudCreditRepository(api);
  @override
  late final workersPay = CloudWorkersPayRepository(api);
  @override
  late final salesman = CloudSalesmanRepository(api);
  @override
  String get deviceId => api.deviceId;
  @override
  SessionStore get session => throw UnimplementedError();
  @override
  Future<String?> getSetting(String key) async => null;
  @override
  Future<void> setSetting(String key, String value) async {}
}

class _BusyShop {
  final Map shop;
  final int seed;
  final Random random;
  final tills = <_Till>[];
  final problems = <String>[];
  final done = <String, int>{};
  final refused = <String, int>{};
  final conflicts = <String, int>{};
  final history = <String>[];
  static const _uuid = Uuid();
  _BusyShop(this.shop, this.seed) : random = Random(seed);

  int n(int max) => max <= 1 << 32
      ? random.nextInt(max)
      : (random.nextDouble() * max).floor();
  bool chance(int percent) => n(100) < percent;
  T? any<T>(Iterable<T> from) {
    final list = from.toList();
    return list.isEmpty ? null : list[n(list.length)];
  }

  /// Birr with some cents now and then. In every third shop thousands of birr:
  /// a wholesaler's sales run into the millions.
  late final int scale = seed % 3 == 0 ? 5000 : 1;
  int money(int maxBirr) =>
      ((1 + n(maxBirr)) * 100 + (chance(20) ? n(100) : 0)) * scale;

  /// Up to max of a unit, now and then with any part of one.
  int amount(int max) =>
      n(max) * 1000 +
      (chance(70) ? 1000 : any(const [1, 125, 250, 333, 500, 750, 999])!);

  // ---------------------------------------------------------------- opening

  Future<void> open({int? webs, int? phones, int? pcs}) async {
    webs ??= 1 + n(4);
    phones ??= 1 + n(5);
    pcs ??= 1 + n(6);
    final url = shop['url'] as String;
    var card = 0;
    for (var i = 1; i <= pcs + phones; i++) {
      final line = BadLine(seed + i)..bad = i.isEven;
      final device = await LocalDevice.open(
        url,
        shop['devices'][card++] as Map,
        line,
      );
      final name = i <= pcs ? 'PC $i' : 'Android ${i - pcs}';
      await device.db.insert('devices', {
        'id': name,
        'name': name,
        'platform': i <= pcs ? 'Windows' : 'Android',
      });
      tills.add(
        _Till(
          name,
          NativeBackend(db: device.db, deviceId: name),
          line,
          native: device,
        ),
      );
    }
    for (var i = 1; i <= webs; i++) {
      final line = BadLine(seed + 100 + i)..bad = false;
      final api = CloudApiClient(
        url: '$url/pos-api',
        client: line,
        activationCode: shop['code'] as String,
        deviceId: 'Web $i',
      );
      final tokens = <String, String>{};
      for (final MapEntry(key: id, value: login) in _people.entries) {
        final json = await api.call('login', {
          'activation_code': shop['code'],
          'username': login,
          'password': shop['password'],
        });
        tokens[id] = json['token'] as String;
      }
      line.bad = i.isEven;
      tills.add(_Till('Web $i', _WebApp(api), line, api: api, tokens: tokens));
    }
    final owner = CloudApiClient(
      url: '$url/pos-api',
      activationCode: shop['code'] as String,
      deviceId: 'PC 1',
    );
    owner.token =
        (await owner.call('login', {
              'activation_code': shop['code'],
              'username': _people['owner-1'],
              'password': shop['password'],
            }))['token']
            as String;
    _review = CloudInventoryRepository(owner);
    // ignore: avoid_print
    print('seed $seed: $webs web, $phones Android, $pcs PC');
    for (final t in tills) {
      t.signIn('owner-1');
    }

    // A new device brings the people in first.
    for (final t in tills) {
      await t.native?.sync();
    }
    // The first computer opens the shop.
    final first = tills.first;
    final app = first.app;
    final inv = app.inventory!;
    for (final name in ['Main', 'Second', 'Depot']) {
      await inv.createStore(name);
    }
    final stores = await inv.getStores();
    final flags = inv as StorePosConfigurationRepository;
    for (final s in stores) {
      if (s.name == 'Second') continue;
      await flags.setStorePosDirectDeductionAsOwner(
        s.id,
        true,
        userId: 'owner-1',
      );
      if (s.name == 'Depot') {
        await flags.setStoreAutoPicklistAsOwner(s.id, true, userId: 'owner-1');
      }
    }
    for (var i = 0; i < 6; i++) {
      await _newProduct(first);
    }
    for (final name in ['Aymen', 'Fatuma', 'Omer']) {
      await _newCustomer(first, name);
    }
    final city = await app.bulkOrders!.saveCity(
      name: 'Jigjiga',
      userId: 'owner-1',
    );
    for (final c in await app.credit!.listCustomers()) {
      if (c.id == 'walk-in' || c.id == 'giveaway') continue;
      await app.bulkOrders!.addBulkCustomer(
        c.id,
        cityId: city.id,
        userId: 'owner-1',
      );
    }
    await compare('after opening');
  }

  // ---------------------------------------------------------------- one step

  Future<void> step() async {
    final till = any(tills)!;
    // People come and go, and so does the connection.
    if (chance(10)) till.signIn(any(['owner-1', 'owner-1', 'seller-1', 'helper-1'])!);
    if (till.native != null) {
      if (chance(12)) till.offline = !till.offline;
      if (!till.offline && chance(40)) {
        await till.native!.db.update('sync_outbox', {'next_attempt_at': null});
        await till.native!.service.syncNow(forcePull: true);
      }
    }
    final total = _actions.values.fold(0, (a, b) => a + b.$1);
    var at = n(total);
    for (final MapEntry(key: name, value: (weight, action)) in _actions.entries) {
      at -= weight;
      if (at >= 0) continue;
      await _press(till, name, action);
      return;
    }
  }

  /// What the app does not show to these two (the browser refuses it).
  static const _noPage = {
    'seller-1': {
      'give ቀሪ እቃ', 'send to warehouse', 'refund ቀሪ እቃ', 'swap', //
      'give list', 'edit list entry', 'delete list entry', 'delete list',
    },
    'helper-1': {
      'sell', 'new item', 'edit item', 'hide or show item', 'item photo', //
      'new customer', 'edit customer',
    },
  };

  Future<void> _press(
    _Till till,
    String name,
    Future<Object?> Function(_Till) action,
  ) async {
    if (_noPage[till.user]?.contains(name) ?? false) return;
    final kind = till.native == null ? 'web' : 'app';
    // Salesman is a chain (sale, release, give, undo): only the owner may
    // do all of it, so it is pressed as the owner to get to the end of it.
    final was = till.user;
    if (name.startsWith('salesman')) till.user = 'owner-1';
    // Who is signed in is one variable per app, and here all apps share it.
    till.signIn(till.user);
    try {
      final what = await action(till);
      if (what == null) return;
      done['$name ($kind)'] = (done['$name ($kind)'] ?? 0) + 1;
      history.add('${till.name} ${till.user} $name $what');
    } on CloudApiTimeoutException {
      history.add('${till.name} ${till.user} $name: no answer');
    } catch (e, stack) {
      final text = _shown(e);
      history.add('${till.name} ${till.user} $name refused: $text');
      final key = '$name ($kind): ${text.replaceAll(RegExp(r'\d[\d,.]*'), '#')}';
      refused[key] = (refused[key] ?? 0) + 1;
      if (e is Error || _broken.hasMatch(text)) {
        problems.add(
          '${till.name} $name broke: $text\n'
          '${stack.toString().split('\n').where((l) => l.contains('pos_') || l.contains('integration')).take(6).join('\n')}',
        );
      }
    } finally {
      till.user = was;
    }
  }

  /// Words that no cashier should ever read.
  static final _broken = RegExp(
    r"DatabaseException|SqliteException|SQLITE|type '|Null check|RangeError|"
    r'Internal error|Unexpected response|violates|constraint|PGRST|'
    r'does not exist|FormatException|StateError|No element',
    caseSensitive: false,
  );
  static String _shown(Object e) =>
      '$e'.replaceFirst(RegExp(r'^Exception: '), '');

  // ---------------------------------------------------------------- actions

  late final Map<String, (int, Future<Object?> Function(_Till))> _actions = {
    'sell': (22, _sell),
    'edit sale': (6, _editSale),
    'return items': (5, _returnItems),
    'edit payments': (4, _editPayments),
    'void sale': (3, _voidSale),
    'ask void': (3, _askVoid),
    'decide void': (3, _decideVoid),
    'give ቀሪ እቃ': (6, _pickup),
    'send to warehouse': (4, _sendToWarehouse),
    'refund ቀሪ እቃ': (3, _refundRest),
    'swap': (3, _swap),
    'undo ቀሪ እቃ': (3, _undoPickup),
    'undo give list': (6, _undoGiveList),
    'salesman undo give': (4, _loadUndoGive),
    'salesman undo pay': (4, _loadUndoPay),
    'salesman return': (4, _loadReturn),
    'give list': (7, _giveList),
    'delete list entry': (2, _deleteEntry),
    'delete list': (2, _deleteList),
    'new faktur': (9, _newFaktur),
    'edit faktur': (5, _editFaktur),
    'pay faktur': (7, _payFaktur),
    'undo faktur payment': (3, _undoFakturPayment),
    'release faktur': (6, _releaseFaktur),
    'undo release': (2, _unrelease),
    'give faktur goods': (8, _take),
    'take back faktur goods': (3, _untake),
    'faktur to ቀሪ እቃ': (3, _leave),
    'cancel faktur goods': (4, _cancelLines),
    'archive faktur': (2, _archiveFaktur),
    'rest moved': (2, _restMoved),
    'city': (2, _city),
    'faktur customer': (2, _bulkCustomer),
    'load': (5, (t) => _load(t)),
    'load adjust': (1, _loadAdjust),
    'salesman sale': (9, _loadSale),
    'salesman edit': (2, _loadEdit),
    'salesman release': (7, _loadRelease),
    'salesman give': (7, _loadGive),
    'salesman pay': (6, _loadPay),
    'salesman decide': (4, _loadDecide),
    'salesman cancel': (1, _loadCancel),
    'cash in or out': (4, _cash),
    'ask cash void': (2, _askCashVoid),
    'decide cash void': (2, _decideCashVoid),
    'pay workers': (3, _payWorkers),
    'purchase': (8, _buy),
    'edit purchase': (3, _editPurchase),
    'ask purchase void': (2, _askPurchaseVoid),
    'void purchase': (2, _voidPurchase),
    'decide purchase void': (2, _decidePurchaseVoid),
    'new item': (2, _newProduct),
    'edit item': (3, _editProduct),
    'hide or show item': (1, _toggleProduct),
    'item photo': (1, _photo),
    'adjust stock': (3, _adjust),
    'move stock': (3, _transfer),
    'count stock': (2, _count),
    'finish count': (3, _finishCount),
    'store': (2, _store),
    'delete store': (1, _deleteStore),
    'new customer': (2, (t) => _newCustomer(t, null)),
    'edit customer': (1, _editCustomer),
    'delete customer': (1, _deleteCustomer),
    'new user': (1, _newUser),
    'edit user': (2, _editUser),
    'shop details': (1, _shopDetails),
  };

  Future<List<Sale>> _salesOf(_Till t) =>
      t.app.sales.getSales(userId: t.user, limit: 60);
  Future<Sale?> _anySale(_Till t) async => any(
    (await _salesOf(t)).where((s) => s.status == 'COMPLETED' || chance(5)),
  );

  /// Like the New sale page.
  Future<Object?> _sell(_Till t) async {
    final sale = await _draft(t);
    if (sale == null) return null;
    try {
      await t.app.sales.saveSale(sale);
    } on CloudApiTimeoutException {
      // The page keeps the draft; the cashier presses the button again.
      t.line.bad = false;
      await t.app.sales.saveSale(sale);
    }
    return _saleText(sale);
  }

  String _saleText(Sale s) =>
      '${s.id} ${s.customerId} later=${s.collectLater} total ${s.totalMinorUnits} '
      '${[for (final p in s.payments) '${p.method} ${p.amountMinorUnits}']} '
      '${[for (final i in s.items) '${i.productNameSnapshot} ${i.quantityText} f${i.unitFactorMilliunits} take ${i.takeNowBillingMilliunits}']}';

  Future<Sale?> _draft(
    _Till t, {
    String? customerId,
    String? customerName,
    int? money,
  }) async {
    final app = t.app;
    final store = any(await app.posInventory!.getSellableStores());
    if (store == null) return null;
    final found = (await app.posInventory!.searchProducts(
      storeId: store.id,
      query: '',
      limit: 50,
    )).where((m) => m.onHandMilliunits > 0).toList()..shuffle(random);
    if (found.isEmpty) return null;
    final customers = await app.credit!.listCustomers();
    final pick = any(customers)!;
    final customer = customerId ?? (chance(30) ? 'walk-in' : pick.id);
    final name =
        customerName ?? customers.firstWhere((c) => c.id == customer).name;
    final later = customer != 'giveaway' && (money != null || chance(35));
    final id = _uuid.v4();
    final items = <SaleItem>[];
    for (final m in found.take(1 + n(3))) {
      final unit = n(m.product.unitOptionCount);
      final factor = m.product.unitFactorMilliunitsAt(unit);
      var qty = amount(5);
      if (qty * factor ~/ 1000 > m.onHandMilliunits) {
        qty = m.onHandMilliunits * 1000 ~/ factor;
      }
      if (qty <= 0) continue;
      final price = customer == 'giveaway'
          ? 0
          : m.product.priceForUnitIndex(unit) + (chance(20) ? this.money(3) : 0);
      items.add(
        SaleItem(
          id: _uuid.v4(),
          saleId: id,
          productId: m.product.id,
          stockStoreId: store.id,
          productNameSnapshot: m.product.name,
          unitPriceSnapshotMinorUnits: price,
          quantityText:
              '${MoneyUtils.milliunitsToString(qty)} ${m.product.unitLabelAt(unit)}',
          billingQuantityMilliunits: qty,
          unitFactorMilliunits: factor,
          takeNowBillingMilliunits: later ? any([0, 0, qty ~/ 2, qty]) : null,
          lineTotalMinorUnits: MoneyUtils.tryLineTotalMinorUnits(price, qty)!,
          notes: items.isEmpty && customer == 'giveaway' ? 'home' : null,
        ),
      );
    }
    if (items.isEmpty) return null;
    // Free goods, and sometimes something is paid on top of them.
    if (customer == 'giveaway' && chance(50)) {
      final shares = GiveawayMath.spread(this.money(4000), [
        for (final i in items)
          (
            quantityMilliunits: i.billingQuantityMilliunits!,
            normalMinor: chance(80) ? 1 + n(900000) : 0,
          ),
      ]);
      for (final (i, s) in shares.indexed) {
        items[i] = SaleItem(
          id: items[i].id,
          saleId: id,
          productId: items[i].productId,
          stockStoreId: items[i].stockStoreId,
          productNameSnapshot: items[i].productNameSnapshot,
          unitPriceSnapshotMinorUnits: s.unitPrice,
          quantityText: items[i].quantityText,
          billingQuantityMilliunits: items[i].billingQuantityMilliunits,
          unitFactorMilliunits: items[i].unitFactorMilliunits,
          lineDiscountMinorUnits: s.discount,
          lineTotalMinorUnits: s.total,
          notes: items[i].notes,
        );
      }
    }
    final total = items.fold(0, (a, i) => a + i.lineTotalMinorUnits);
    final loanOk = customer != 'walk-in' && customer != 'giveaway';
    var cash = any([total, total, 0, n(total + 1)])!;
    var bank = any([total - cash, total - cash, n(total - cash + 1)])!;
    if (!loanOk && money == null) bank = total - cash;
    if (money != null) {
      cash = min(cash, total);
      bank = min(bank, total - cash);
    }
    final loan = total - cash - bank;
    final now = DateTime.now();
    // Sometimes the bank money is in two banks.
    final second = bank > 1 && chance(30) ? 1 + n(bank - 1) : 0;
    final payments = [
      for (final (method, sum, name) in [
        ('CASH', cash, null),
        ('BANK', bank - second, second > 0 ? 'CBE' : _bank()),
        ('BANK', second, 'Awash'),
        ('LOAN', loan, null),
      ])
        if (sum > 0)
          SalePayment(
            id: _uuid.v4(),
            saleId: id,
            method: method,
            amountMinorUnits: sum,
            bankName: name,
            createdAt: now,
          ),
    ];
    final methods = {for (final p in payments) p.method};
    final method = methods.isEmpty
        ? 'CASH'
        : methods.length > 1
        ? 'MIXED'
        : methods.single;
    final shift = await app.shifts.ensureActiveShift(t.user, userId: t.user);
    return Sale(
      id: id,
      receiptNumber: await app.sales.nextReceiptNumber(userId: t.user),
      cashierId: t.user,
      deviceId: app.deviceId,
      shiftId: shift.id,
      customerName: name,
      customerId: customer,
      paymentMethod: method,
      collectLater: later,
      subtotalMinorUnits: total,
      discountMinorUnits: 0,
      totalMinorUnits: total,
      amountPaidMinorUnits: method == 'MIXED' ? cash + bank : total,
      changeMinorUnits: 0,
      createdAt: now,
      items: items,
      payments: payments,
    );
  }

  /// Like sale_edit_flows.dart: the lines as they are now.
  Future<List<SaleEditLine>?> _linesOf(_Till t, Sale sale) async {
    final lines = <SaleEditLine>[];
    for (final item in sale.items) {
      final product = await t.app.products.getById(item.productId);
      if (product == null) return null;
      var unit = -1;
      for (var i = 0; i < product.unitOptionCount; i++) {
        if (product.unitFactorMilliunitsAt(i) == item.unitFactorMilliunits) {
          unit = i;
          break;
        }
      }
      if (unit < 0) return null;
      lines.add(
        SaleEditLine(
          productId: item.productId,
          unitIndex: unit,
          quantityMilliunits: item.billingQuantityMilliunits ?? 0,
          unitPriceMinorUnits: item.unitPriceSnapshotMinorUnits,
        ),
      );
    }
    return lines;
  }

  /// The bank the money went into, as the payment windows ask.
  String? _bank() => any<String?>([null, 'CBE', 'Awash', 'አቢሲንያ']);

  SalePaymentSplit _split(Sale s) {
    int by(String m) => s.payments
        .where((p) => p.method == m)
        .fold(0, (a, p) => a + p.amountMinorUnits);
    return SalePaymentSplit(cash: by('CASH'), bank: by('BANK'), loan: by('LOAN'));
  }

  int _totalOf(List<SaleEditLine> lines) => lines.fold(
    0,
    (a, l) =>
        a +
        MoneyUtils.tryLineTotalMinorUnits(
          l.unitPriceMinorUnits,
          l.quantityMilliunits,
        )!,
  );

  SalePaymentSplit _moveTo(SalePaymentSplit old, int total) {
    final diff = total - old.total;
    if (diff >= 0) {
      return SalePaymentSplit(
        cash: old.cash + diff,
        bank: old.bank,
        loan: old.loan,
      );
    }
    var less = -diff;
    final cash = max(0, old.cash - less);
    less -= old.cash - cash;
    final bank = max(0, old.bank - less);
    less -= old.bank - bank;
    return SalePaymentSplit(cash: cash, bank: bank, loan: max(0, old.loan - less));
  }

  Future<Object?> _saveEdit(
    _Till t,
    Sale sale,
    List<SaleEditLine> lines,
    SalePaymentSplit pay,
    String kind, [
    RefundWay? refund,
  ]) async {
    await t.app.sales.editSale(
      SaleEdit(
        saleId: sale.id,
        expectedRevision: sale.editCount,
        newLines: lines,
        newPayments: pay,
        kind: kind,
        refund: refund,
      ),
      userId: t.user,
    );
    return '${sale.id} ${refund?.toJson()} v${sale.editCount} '
        '${[for (final l in lines) '${l.quantityMilliunits}@${l.unitPriceMinorUnits}']} '
        'cash ${pay.cash} bank ${pay.bank} loan ${pay.loan}';
  }

  Future<Object?> _editSale(_Till t) async {
    final sale = await _anySale(t);
    final lines = sale == null ? null : await _linesOf(t, sale);
    if (sale == null || lines == null || lines.isEmpty) return null;
    final i = n(lines.length);
    final old = lines[i];
    lines[i] = SaleEditLine(
      productId: old.productId,
      unitIndex: old.unitIndex,
      quantityMilliunits: amount(6),
      unitPriceMinorUnits: sale.customerId == 'giveaway'
          ? 0
          : chance(70)
          ? old.unitPriceMinorUnits
          : money(300),
    );
    if (chance(25)) {
      final other = any(await t.app.products.getAllActive());
      if (other != null && !lines.any((l) => l.productId == other.id)) {
        final unit = n(other.unitOptionCount);
        lines.add(
          SaleEditLine(
            productId: other.id,
            unitIndex: unit,
            quantityMilliunits: amount(3),
            unitPriceMinorUnits: sale.customerId == 'giveaway'
                ? 0
                : other.priceForUnitIndex(unit),
          ),
        );
      }
    } else if (lines.length > 1 && chance(25)) {
      lines.removeAt(n(lines.length));
    }
    return _saveEdit(
      t,
      sale,
      lines,
      _moveTo(_split(sale), _totalOf(lines)),
      'ITEMS',
    );
  }

  Future<Object?> _returnItems(_Till t) async {
    final sale = await _anySale(t);
    final lines = sale == null ? null : await _linesOf(t, sale);
    if (sale == null || lines == null) return null;
    final split = _split(sale);
    final kept = <SaleEditLine>[];
    for (final l in lines) {
      final back = any([0, 1000, l.quantityMilliunits])!;
      if (l.quantityMilliunits - back <= 0) continue;
      kept.add(
        SaleEditLine(
          productId: l.productId,
          unitIndex: l.unitIndex,
          quantityMilliunits: l.quantityMilliunits - back,
          unitPriceMinorUnits: l.unitPriceMinorUnits,
        ),
      );
    }
    if (kept.isEmpty) return null;
    final refund = sale.totalMinorUnits - _totalOf(kept);
    if (refund < 0) return null;
    return _saveEdit(
      t,
      sale,
      kept,
      split,
      'RETURN',
      split.loan >= refund && chance(50) ? RefundWay.offLoan : _way(refund),
    );
  }

  /// Also how a loan is paid back.
  Future<Object?> _editPayments(_Till t) async {
    final sale = await _anySale(t);
    final lines = sale == null ? null : await _linesOf(t, sale);
    if (sale == null || lines == null) return null;
    final total = sale.totalMinorUnits;
    final cash = n(total + 1);
    final named = sale.customerId != 'walk-in' && sale.customerId != 'giveaway';
    final bank = named ? n(total - cash + 1) : total - cash;
    return _saveEdit(
      t,
      sale,
      lines,
      SalePaymentSplit(
        cash: cash,
        bank: bank,
        loan: total - cash - bank,
        bankName: _bank(),
      ),
      'PAYMENTS',
    );
  }

  Future<Object?> _voidSale(_Till t) async {
    final sale = await _anySale(t);
    if (sale == null) return null;
    final way = await _refundWay(t, sale.id);
    await t.app.sales.voidSale(sale.id, t.user, 'wrong', refund: way);
    return '${sale.id} ${way?.toJson()}';
  }

  /// As the window asks it: null when no money goes back.
  Future<RefundWay?> _refundWay(_Till t, String saleOrRequestId) async {
    final total = await t.app.sales.voidRefundAmount(
      saleOrRequestId,
      userId: t.user,
    );
    return total <= 0 ? null : _way(total);
  }

  /// Cash, bank or part of each.
  RefundWay _way(int total) => switch (n(3)) {
    0 => RefundWay.cash,
    1 => RefundWay('BANK', bankName: _bank()),
    _ => RefundWay('BOTH', cashMinor: n(total + 1), bankName: _bank()),
  };

  Future<Object?> _askVoid(_Till t) async {
    final sale = await _anySale(t);
    if (sale == null) return null;
    await t.app.sales.requestVoid(sale.id, t.user, 'customer left');
    return sale.id;
  }

  Future<Object?> _decideVoid(_Till t) async {
    final r = any(await t.app.sales.getPendingVoidRequests(userId: t.user));
    if (r == null) return null;
    final yes = chance(60);
    if (yes) {
      await t.app.sales.approveVoidRequest(
        r.id,
        t.user,
        refund: await _refundWay(t, r.id),
      );
    } else {
      await t.app.sales.rejectVoidRequest(r.id, t.user);
    }
    return '${r.saleId} $yes';
  }

  Map<String, int> _some(
    WaitingPickupOrder o,
    int Function(WaitingPickupLine) of,
  ) => {
    for (final l in o.lines)
      if (of(l) > 0 && chance(75))
        l.saleItemId: chance(60) ? of(l) : max(1, of(l) ~/ 2),
  };

  Future<Object?> _pickup(_Till t) async {
    final o = any(await t.app.pickups!.listWaiting());
    final what = o == null ? null : _some(o, (l) => l.freeMilliunits);
    if (what == null || what.isEmpty) return null;
    await t.app.pickups!.recordPickup(
      saleId: o!.saleId,
      quantitiesMilliunits: what,
      userId: t.user,
    );
    return '${o.saleId} $what';
  }

  Future<Object?> _sendToWarehouse(_Till t) async {
    final o = any(await t.app.pickups!.listWaiting());
    final store = any(await t.app.pickups!.listWarehouseStores());
    final what = o == null ? null : _some(o, (l) => l.freeMilliunits);
    if (what == null || what.isEmpty || store == null) return null;
    await t.app.pickups!.sendToWarehouse(
      saleId: o!.saleId,
      quantitiesMilliunits: what,
      warehouseStoreId: store.id,
      userId: t.user,
    );
    return '${o.saleId} $what ${store.name}';
  }

  Future<Object?> _refundRest(_Till t) async {
    final o = any(await t.app.pickups!.listWaiting());
    final what = o == null ? null : _some(o, (l) => l.waitingMilliunits);
    if (what == null || what.isEmpty) return null;
    final method = any(['CASH', 'BANK', 'BOTH', if (o!.loanAvailableMinorUnits > 0) 'LOAN'])!;
    await t.app.pickups!.cancelRemainder(
      saleId: o.saleId,
      cancelMilliunits: what,
      refundMethod: method,
      refundCashMinor: n(200000),
      bankName: method == 'BANK' || method == 'BOTH' ? _bank() : null,
      userId: t.user,
    );
    return '${o.saleId} $what $method';
  }

  Future<Object?> _swap(_Till t) async {
    final o = any(await t.app.pickups!.listWaiting());
    final what = o == null ? null : _some(o, (l) => l.waitingMilliunits);
    if (what == null || what.isEmpty) return null;
    final sale = await _draft(
      t,
      customerId: o!.customerId,
      customerName: o.customerName,
      money: 0,
    );
    if (sale == null) return null;
    await t.app.pickups!.swap(
      saleId: o.saleId,
      cancelMilliunits: what,
      newSale: sale,
      userId: t.user,
    );
    return '${o.saleId} $what for ${_saleText(sale)}';
  }

  Future<(Picklist, List<PicklistItem>)?> _list(_Till t) async {
    final list = any(
      (await t.app.picklists!.getPicklists()).where(
        (l) => !l.isCompleted || chance(15),
      ),
    );
    if (list == null) return null;
    return (list, await t.app.picklists!.getItems(list.id));
  }

  Future<Object?> _giveList(_Till t) async {
    final found = await _list(t);
    if (found == null) return null;
    final (list, items) = found;
    final open = items.where((i) => !i.isFulfilled).toList();
    if (open.isEmpty) return null;
    final now = DateTime.now();
    final all = chance(50);
    final one = any(open)!;
    await t.app.picklists!.updateItemQuantities(list.id, [
      if (all)
        for (final i in open) i.copyWith(takenQty: i.requestedQty, updatedAt: now)
      else
        one.copyWith(
          takenQty: one.takenQty + 1 + n(one.requestedQty - one.takenQty),
          updatedAt: now,
        ),
    ], userId: t.user);
    return '${list.id} all=$all';
  }

  Future<Object?> _undoGiveList(_Till t) async {
    final found = await _list(t);
    final i = found == null ? null : any(found.$2.where((i) => i.takenQty > 0));
    if (i == null) return null;
    final qty = 1 + n(i.takenQty);
    await t.app.picklists!.undoGive(i.picklistId, i.id, qty, userId: t.user);
    return '${i.id} $qty';
  }

  Future<Object?> _undoPickup(_Till t) async {
    final o = any([
      ...await t.app.pickups!.listWaiting(),
      ...await t.app.pickups!.listDone(),
    ].where((o) => o.lines.any((l) => l.collectedMilliunits > 0)));
    if (o == null) return null;
    final l = any(o.lines.where((l) => l.collectedMilliunits > 0))!;
    final qty = chance(60)
        ? l.collectedMilliunits
        : 1 + n(l.collectedMilliunits);
    await t.app.pickups!.undoPickup(
      saleId: o.saleId,
      saleItemId: l.saleItemId,
      quantityMilliunits: qty,
      userId: t.user,
    );
    return '${o.saleId} ${l.saleItemId} $qty';
  }

  Future<Object?> _deleteEntry(_Till t) async {
    final found = await _list(t);
    final i = found == null ? null : any(found.$2);
    if (i == null) return null;
    await t.app.picklists!.deletePicklistItem(i.picklistId, i.id);
    return i.id;
  }

  Future<Object?> _deleteList(_Till t) async {
    final found = await _list(t);
    if (found == null) return null;
    await t.app.picklists!.deletePicklist(found.$1.id);
    return found.$1.id;
  }

  // -- faktur

  Future<BulkOrder?> _faktur(_Till t, bool Function(BulkOrder) where) async {
    final o = any((await t.app.bulkOrders!.list()).where(where));
    return o == null ? null : t.app.bulkOrders!.get(o.id);
  }

  Future<BulkOrderLine?> _fakturLine(
    _Till t,
    String id,
    String storeId,
    int no,
  ) async {
    final item = any(
      (await t.app.inventory!.getInventory(
        storeId: storeId,
      )).where((i) => i.product.isActive),
    );
    if (item == null) return null;
    final p = item.product;
    final unit = n(p.unitOptionCount);
    final now = DateTime.now();
    return BulkOrderLine(
      id: _uuid.v4(),
      orderId: id,
      lineNo: no,
      productId: p.id,
      productNameSnapshot: p.name,
      unitLabel: p.unitLabelAt(unit),
      unitFactorMilliunits: p.unitFactorMilliunitsAt(unit),
      quantityMilliunits: amount(8),
      listPriceMinorUnits: p.priceForUnitIndex(unit),
      unitPriceMinorUnits: p.priceForUnitIndex(unit),
      workersPriceMinorUnits: p.workersPriceForUnitIndex(unit),
      createdAt: now,
      updatedAt: now,
    );
  }

  Future<Object?> _newFaktur(_Till t) async {
    final customer = any(await t.app.bulkOrders!.listBulkCustomers());
    final store = any(await t.app.inventory!.getStores());
    if (customer == null || store == null) return null;
    final id = _uuid.v4();
    final lines = <BulkOrderLine>[];
    for (var i = 0; i < 1 + n(3); i++) {
      final l = await _fakturLine(t, id, store.id, i + 1);
      if (l != null && !lines.any((x) => x.productId == l.productId)) {
        lines.add(l);
      }
    }
    if (lines.isEmpty) return null;
    final now = DateTime.now();
    await t.app.bulkOrders!.save(
      order: BulkOrder(
        id: id,
        customerId: customer.customer.id,
        customerName: customer.customer.name,
        storeId: store.id,
        frontBalance: chance(30) ? money(500) : 0,
        createdBy: t.user,
        createdAt: now,
        updatedAt: now,
        lines: lines,
      ),
      userId: t.user,
    );
    return '$id ${[for (final l in lines) '${l.productNameSnapshot} ${l.quantityMilliunits}']}';
  }

  Future<Object?> _editFaktur(_Till t) async {
    final o = await _faktur(t, (o) => o.isOpen);
    if (o == null) return null;
    final live = o.lines.where((l) => !l.isDeleted).toList();
    final target = any(live);
    final now = DateTime.now();
    final drop = live.length > 1 && chance(20);
    final lines = [
      for (final l in o.lines)
        if (l.id != target?.id)
          l
        else
          BulkOrderLine.fromMap({
            ...l.toMap(),
            'quantity_milliunits': drop
                ? l.quantityMilliunits
                : amount(8) + l.cancelledMilliunits,
            if (chance(30)) 'unit_price_minor_units': money(800),
            'updated_at': now.toIso8601String(),
            if (drop) 'deleted_at': now.toIso8601String(),
          }),
    ];
    if (chance(20)) {
      final extra = await _fakturLine(t, o.id, o.storeId, lines.length + 1);
      if (extra != null && !lines.any((l) => l.productId == extra.productId)) {
        lines.add(extra);
      }
    }
    final order = BulkOrder(
      id: o.id,
      orderNo: o.orderNo,
      customerId: o.customerId,
      storeId: o.storeId,
      status: o.status,
      frontBalance: chance(20) ? money(400) : o.frontBalance,
      discountOn: o.discountOn,
      archivedAt: o.archivedAt,
      archivedBy: o.archivedBy,
      restMovedAt: o.restMovedAt,
      restMovedBy: o.restMovedBy,
      createdBy: o.createdBy,
      createdAt: o.createdAt,
      updatedAt: now,
      releasedAt: o.releasedAt,
      releasedBy: o.releasedBy,
      paidStepAt: o.paidStepAt,
      paidStepBy: o.paidStepBy,
      checkedAt: o.checkedAt,
      checkedBy: o.checkedBy,
      customerName: o.customerName,
      lines: lines,
      takes: o.takes,
      payments: o.payments,
    );
    try {
      await t.app.bulkOrders!.save(order: order, userId: t.user);
    } catch (e) {
      if (!'$e'.contains('Refund needed')) rethrow;
      await t.app.bulkOrders!.save(
        order: order,
        userId: t.user,
        refundMethod: any(['CASH', 'BANK', 'BOTH']),
        refundCashMinor: n(200000),
        bankName: _bank(),
      );
    }
    return '${o.id} ${[for (final l in lines) '${l.productNameSnapshot} ${l.quantityMilliunits} ${l.unitPriceMinorUnits} ${l.isDeleted}']}';
  }

  Future<Object?> _undoFakturPayment(_Till t) async {
    final o = await _faktur(t, (o) => o.payments.any((p) => p.isPayment));
    if (o == null) return null;
    final p = any([for (final p in o.payments) if (p.isPayment) p])!;
    await t.app.bulkOrders!.undoPayment(p.id, userId: t.user);
    return '${o.id} ${p.id} ${p.amountMinorUnits}';
  }

  Future<Object?> _payFaktur(_Till t) async {
    final o = await _faktur(t, (o) => !o.isCancelled && o.archivedAt == null && o.balance > 0);
    if (o == null) return null;
    final full = chance(40);
    final sum = full ? o.balance : 1 + n(o.balance);
    final cash = any([sum, 0, n(sum + 1)])!;
    await t.app.bulkOrders!.payFaktur(
      orderId: o.id,
      cashMinor: cash,
      bankMinor: sum - cash,
      bankName: _bank(),
      full: full,
      userId: t.user,
    );
    return '${o.id} cash $cash bank ${sum - cash}';
  }

  Future<Object?> _releaseFaktur(_Till t) async {
    final o = await _faktur(t, (o) => o.isOpen && !o.isReleased);
    if (o == null) return null;
    await t.app.bulkOrders!.release(o.id, userId: t.user);
    return o.id;
  }

  Future<Object?> _unrelease(_Till t) async {
    final o = await _faktur(t, (o) => o.isReleased);
    if (o == null) return null;
    await t.app.bulkOrders!.unrelease(o.id, userId: t.user);
    return o.id;
  }

  Future<Object?> _take(_Till t) async {
    final o = await _faktur(t, (o) => o.isReleased && !o.isCancelled);
    final l = o == null
        ? null
        : any(
            o.lines.where(
              (l) => !l.isDeleted && BulkOrderMath.untaken(l, o.takes) > 0,
            ),
          );
    if (l == null) return null;
    final left = BulkOrderMath.untaken(l, o!.takes);
    final qty = chance(60) ? left : 1 + n(left);
    await t.app.bulkOrders!.take(
      lineId: l.id,
      quantityMilliunits: qty,
      userId: t.user,
    );
    return '${o.id} ${l.id} $qty';
  }

  Future<Object?> _untake(_Till t) async {
    final o = await _faktur(t, (o) => o.takes.isNotEmpty || o.isReleased);
    final l = o == null
        ? null
        : any(o.lines.where((l) => BulkOrderMath.taken(l, o.takes) > 0));
    if (l == null) return null;
    final qty = 1 + n(BulkOrderMath.taken(l, o!.takes));
    await t.app.bulkOrders!.untake(
      lineId: l.id,
      quantityMilliunits: qty,
      userId: t.user,
    );
    return '${o.id} ${l.id} $qty';
  }

  Future<Object?> _leave(_Till t) async {
    final o = await _faktur(t, (o) => o.isReleased && !o.isCancelled);
    if (o == null) return null;
    await t.app.bulkOrders!.leaveForPickup(orderId: o.id, userId: t.user);
    return o.id;
  }

  Future<Object?> _cancelLines(_Till t) async {
    final o = await _faktur(t, (o) => !o.isCancelled);
    if (o == null) return null;
    final whole = chance(30);
    final what = {
      for (final l in o.lines)
        if (!l.isDeleted && BulkOrderMath.untaken(l, o.takes) > 0 && chance(60))
          l.id: 1 + n(BulkOrderMath.untaken(l, o.takes)),
    };
    if (!whole && what.isEmpty) return null;
    Future<void> go(String? method) => t.app.bulkOrders!.cancelLines(
      orderId: o.id,
      quantitiesMilliunits: whole ? null : what,
      refundMethod: method,
      refundCashMinor: n(200000),
      bankName: _bank(),
      userId: t.user,
    );
    try {
      await go(null);
    } catch (e) {
      if (!'$e'.contains('Choose how to give the money back')) rethrow;
      await go(any(['CASH', 'BANK', 'REST']));
    }
    return '${o.id} ${whole ? 'all' : what}';
  }

  Future<Object?> _archiveFaktur(_Till t) async {
    final o = await _faktur(t, (o) => o.archivedAt == null);
    if (o == null) return null;
    await t.app.bulkOrders!.archive(o.id, userId: t.user);
    return o.id;
  }

  Future<Object?> _restMoved(_Till t) async {
    final o = await _faktur(t, (o) => o.balance > 0);
    if (o == null) return null;
    await t.app.bulkOrders!.setRestMoved(
      o.id,
      o.restMovedAt == null,
      userId: t.user,
    );
    return o.id;
  }

  Future<Object?> _city(_Till t) async {
    final cities = await t.app.bulkOrders!.listCities();
    final old = any(cities);
    if (old != null && chance(25)) {
      await t.app.bulkOrders!.deleteCity(old.id, userId: t.user);
      return 'deleted ${old.id}';
    }
    final c = await t.app.bulkOrders!.saveCity(
      id: chance(40) ? old?.id : null,
      name: 'City ${n(100000)}',
      userId: t.user,
    );
    return c.id;
  }

  Future<Object?> _bulkCustomer(_Till t) async {
    final city = any(await t.app.bulkOrders!.listCities());
    final known = await t.app.bulkOrders!.listBulkCustomers();
    final one = any(known);
    if (one != null && chance(25)) {
      await t.app.bulkOrders!.removeBulkCustomer(
        one.customer.id,
        userId: t.user,
      );
      return 'removed ${one.customer.id}';
    }
    if (city == null) return null;
    if (one != null && chance(40)) {
      await t.app.bulkOrders!.moveBulkCustomer(
        one.customer.id,
        cityId: city.id,
        userId: t.user,
      );
      return 'moved ${one.customer.id}';
    }
    final fresh = any(
      (await t.app.credit!.listCustomers()).where(
        (c) =>
            c.id != 'walk-in' &&
            c.id != 'giveaway' &&
            !known.any((k) => k.customer.id == c.id),
      ),
    );
    if (fresh == null) return null;
    await t.app.bulkOrders!.addBulkCustomer(
      fresh.id,
      cityId: city.id,
      userId: t.user,
    );
    return 'added ${fresh.id}';
  }

  // -- salesman

  Future<SalesmanBook> _book(_Till t) =>
      t.app.salesman!.book(userId: t.user);

  Future<Object?> _load(_Till t) async {
    final old = chance(30) ? any((await _book(t)).items) : null;
    return t.app.salesman!.saveItem(
      id: old?.id,
      name: old?.baseName ?? any(['Sosi', 'Indomie', 'Oil'])!,
      unit: 'carton',
      boughtPriceMinorUnits: t.user == 'owner-1' ? money(900) : null,
      sellingPriceMinorUnits: money(1200),
      quantityMilliunits: amount(200),
      userId: t.user,
    );
  }

  Future<Object?> _loadAdjust(_Till t) async {
    final i = any((await _book(t)).items);
    if (i == null) return null;
    final delta = amount(5) * (chance(50) ? 1 : -1);
    await t.app.salesman!.adjustItem(
      itemId: i.id,
      deltaMilliunits: delta,
      reason: 'count',
      userId: t.user,
    );
    return '${i.id} $delta';
  }

  Future<Object?> _loadSale(_Till t) async {
    final i = any((await _book(t)).items);
    if (i == null) return null;
    return t.app.salesman!.saveSale(
      itemId: i.id,
      customerName: any(['Omer', 'Hodan', 'Ali'])!,
      quantityMilliunits: amount(20),
      unitPriceMinorUnits: i.sellingPriceMinorUnits,
      userId: t.user,
    );
  }

  Future<SalesmanSale?> _loadOf(
    _Till t,
    bool Function(SalesmanSale) where,
  ) async => any((await _book(t)).sales.where((s) => where(s) || chance(3)));

  Future<Object?> _loadEdit(_Till t) async {
    final s = await _loadOf(t, (s) => s.canEdit);
    if (s == null) return null;
    return t.app.salesman!.saveSale(
      saleId: s.id,
      itemId: s.itemId,
      customerName: s.customerName,
      quantityMilliunits: amount(20),
      unitPriceMinorUnits: money(1200),
      userId: t.user,
    );
  }

  Future<Object?> _loadRelease(_Till t) async {
    final s = await _loadOf(t, (s) => s.canRelease);
    if (s == null) return null;
    await t.app.salesman!.release(s.id, userId: t.user);
    return s.id;
  }

  Future<Object?> _loadGive(_Till t) async {
    final s = any(await t.app.salesman!.toGive(userId: t.user));
    if (s == null) return null;
    await t.app.salesman!.give(s.id, userId: t.user);
    return s.id;
  }

  Future<Object?> _loadPay(_Till t) async {
    final s = await _loadOf(t, (s) => s.canPay);
    if (s == null || s.remaining <= 0) return null;
    final sum = chance(50) ? s.remaining : 1 + n(s.remaining);
    final cash = n(sum + 1);
    await t.app.salesman!.pay(
      s.id,
      cashMinor: cash,
      bankMinor: sum - cash,
      bankName: _bank(),
      userId: t.user,
    );
    return '${s.id} $cash ${sum - cash}';
  }

  Future<Object?> _loadDecide(_Till t) async {
    final s = await _loadOf(t, (s) => s.waiting > 0);
    final p = any(s?.waitingPayments ?? const <SalesmanPayment>[]);
    if (p == null) return null;
    final yes = chance(70);
    await (yes
        ? t.app.salesman!.approvePayment(p, userId: t.user)
        : t.app.salesman!.rejectPayment(p, userId: t.user));
    return '${p.id} $yes';
  }

  Future<Object?> _loadCancel(_Till t) async {
    final s = await _loadOf(t, (s) => s.canCancel);
    if (s == null) return null;
    await t.app.salesman!.cancel(s.id, userId: t.user);
    return s.id;
  }

  Future<Object?> _loadUndoGive(_Till t) async {
    final s = await _loadOf(t, (s) => s.givenAt != null);
    if (s == null) return null;
    await t.app.salesman!.undoGive(s.id, userId: t.user);
    return s.id;
  }

  Future<Object?> _loadUndoPay(_Till t) async {
    final s = await _loadOf(t, (s) => s.payments.isNotEmpty);
    final p = any(s?.payments ?? const <SalesmanPayment>[]);
    if (p == null) return null;
    await t.app.salesman!.undoPayment(p, userId: t.user);
    return p.id;
  }

  Future<Object?> _loadReturn(_Till t) async {
    final s = await _loadOf(t, (s) => s.givenAt != null);
    if (s == null) return null;
    final qty = chance(50)
        ? s.quantityMilliunits
        : 1 + n(s.quantityMilliunits);
    await t.app.salesman!.returnGoods(
      s.id,
      quantityMilliunits: qty,
      reason: 'back',
      refund: chance(70) ? RefundWay.cash : null,
      userId: t.user,
    );
    return '${s.id} $qty';
  }

  // -- register

  DateRange get _today {
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day);
    return DateRange(
      start: start,
      end: start.add(const Duration(days: 1)),
    );
  }

  Future<Object?> _cash(_Till t) async {
    final shift = await t.app.shifts.ensureActiveShift(t.user, userId: t.user);
    final kind = any(['DEPOSIT', 'WITHDRAWAL'])!;
    final sum = money(800);
    final why = 'tea ${n(1 << 30)}';
    Future<void> press() => t.app.shifts.addCashMovement(
      shift.id,
      kind,
      sum,
      why,
      userId: t.user,
    );
    try {
      await press();
    } on CloudApiTimeoutException {
      // No answer: they press again, and it must count once.
      t.line.bad = false;
      await press();
      final written = await t.app.shifts.getCashMovements(
        userId: 'owner-1',
        shiftId: shift.id,
      );
      final times = written.where((m) => m.reason == why).length;
      if (times != 1) problems.add('cash $why was written $times times');
    }
    return '$kind $sum';
  }

  Future<Object?> _askCashVoid(_Till t) async {
    final m = any(
      await t.app.shifts.getCashMovements(userId: t.user, period: _today),
    );
    if (m == null) return null;
    await t.app.shifts.requestCashMovementVoid(m.id, 'wrong', userId: t.user);
    return m.id;
  }

  Future<Object?> _decideCashVoid(_Till t) async {
    final m = any(
      await t.app.shifts.getPendingCashMovementVoids(userId: t.user),
    );
    if (m == null) return null;
    final yes = chance(60);
    await (yes
        ? t.app.shifts.approveCashMovementVoid(m.id, userId: t.user)
        : t.app.shifts.rejectCashMovementVoid(m.id, userId: t.user));
    return '${m.id} $yes';
  }

  Future<Object?> _payWorkers(_Till t) async {
    final owed = await t.app.workersPay!.balance();
    if (owed <= 0) return null;
    final sum = chance(40) ? owed : 1 + n(owed);
    await t.app.workersPay!.payWorkers(amountMinor: sum, userId: t.user);
    return sum;
  }

  // -- purchases

  Future<List<DirectPurchaseLineInput>> _buyLines(_Till t) async {
    final items = (await t.app.products.getAllActive())..shuffle(random);
    return [
      for (final p in items.take(1 + n(3)))
        () {
          final unit = n(p.unitOptionCount);
          return DirectPurchaseLineInput(
            productId: p.id,
            quantityMilliunits: amount(60),
            unitCostMinorUnits: max(1, p.priceForUnitIndex(unit) * (50 + n(50)) ~/ 100),
            unitFactorMilliunits: p.unitFactorMilliunitsAt(unit),
          );
        }(),
    ];
  }

  Future<Object?> _buy(_Till t) async {
    final store = any(await t.app.inventory!.getStores());
    final lines = await _buyLines(t);
    if (store == null || lines.isEmpty) return null;
    // The page makes the id, so a second press is the same purchase.
    final id = _uuid.v4();
    Future<DirectPurchase> go() => t.app.directPurchases!.createPurchase(
      storeId: store.id,
      paymentMethod: any(['CASH', 'BANK'])!,
      lines: lines,
      purchaseId: id,
      userId: t.user,
    );
    await go();
    return '$id ${[for (final l in lines) '${l.quantityMilliunits} f${l.unitFactorMilliunits} @${l.unitCostMinorUnits}']}';
  }

  Future<DirectPurchase?> _purchase(_Till t) async => any(
    (await t.app.directPurchases!.getPurchases()).where(
      (p) => !p.isVoided || chance(5),
    ),
  );

  Future<Object?> _editPurchase(_Till t) async {
    final p = await _purchase(t);
    if (p == null) return null;
    await t.app.directPurchases!.editPurchase(
      purchaseId: p.id,
      lines: await _buyLines(t),
      storeId: chance(20) ? any(await t.app.inventory!.getStores())?.id : null,
      expectedEditCount: p.editCount,
      userId: t.user,
    );
    return p.id;
  }

  Future<Object?> _askPurchaseVoid(_Till t) async {
    final p = await _purchase(t);
    if (p == null) return null;
    await t.app.directPurchases!.purchaseVoidCheck(p.id);
    await t.app.directPurchases!.requestPurchaseVoid(
      p.id,
      reason: 'twice',
      userId: t.user,
    );
    return p.id;
  }

  Future<Object?> _voidPurchase(_Till t) async {
    final p = await _purchase(t);
    if (p == null) return null;
    await t.app.directPurchases!.voidPurchase(
      p.id,
      reason: 'wrong',
      userId: t.user,
    );
    return p.id;
  }

  Future<Object?> _decidePurchaseVoid(_Till t) async {
    final p = any(await t.app.directPurchases!.pendingPurchaseVoids());
    if (p?.voidRequestId == null) return null;
    final yes = chance(60);
    await (yes
        ? t.app.directPurchases!.approvePurchaseVoid(
            p!.voidRequestId!,
            userId: t.user,
          )
        : t.app.directPurchases!.rejectPurchaseVoid(
            p!.voidRequestId!,
            userId: t.user,
          ));
    return '${p.id} $yes';
  }

  // -- inventory

  var _products = 0;
  final _opened = <String, int>{};

  /// What a PC or a phone uses too: the owner signs in to the cloud there.
  late final CloudInventoryRepository _review;
  final _counted = <String>{};
  Future<Object?> _newProduct(_Till t) async {
    if (t.user == 'helper-1') return null; // no such page
    final id = _uuid.v4();
    final now = DateTime.now();
    final no = ++_products;
    final packs = switch (no % 3) {
      0 => const <ProductPackUnit>[],
      1 => [const ProductPackUnit(unit: 'kg', factorMilliunits: 50000)],
      _ => [
        const ProductPackUnit(unit: 'box', factorMilliunits: 12000),
        const ProductPackUnit(
          unit: 'piece',
          factorMilliunits: 7000,
          priceMinorUnits: 1500,
        ),
      ],
    };
    final price = money(3000) + 50000;
    final product = Product(
      id: id,
      name: 'Item $no',
      code: 'I-$no-${n(100000)}',
      category: any<String?>(['Food', 'Drink', null]),
      unit: packs.isEmpty ? 'kuntal' : 'carton',
      packUnits: packs,
      sellingPriceMinorUnits: price,
      discountPriceMinorUnits: chance(30) ? price - 1000 : null,
      boughtPriceMinorUnits: t.user == 'owner-1' ? price * 7 ~/ 10 : 0,
      workersPriceMinorUnits: chance(70) ? money(30) : 0,
      createdAt: now,
      updatedAt: now,
    );
    final big = product.unitFactorMilliunitsAt(0);
    final shelves = [
      for (final s in await t.app.inventory!.getStores())
        if (chance(80))
          MultiStoreStock(
            storeId: s.id,
            onHandMilliunits: (20 + n(200)) * big,
            reorderMilliunits: chance(50) ? 5 * big : 0,
          ),
    ];
    for (final s in shelves) {
      _opened['$id/${s.storeId}'] = s.onHandMilliunits;
    }
    await t.app.inventory!.createProductWithStockMulti(
      product: product,
      storeStocks: shelves,
    );
    return '$id ${product.name}';
  }

  Future<Object?> _editProduct(_Till t) async {
    if (t.user == 'helper-1') return null; // no such page
    final p = any(await t.app.products.getAllActive());
    if (p == null) return null;
    // A carton may now hold another number of pieces.
    final packs = p.packUnits.isNotEmpty && chance(25)
        ? [
            ProductPackUnit(
              unit: p.packUnits.first.unit,
              factorMilliunits: 1000 * (2 + n(60)),
              priceMinorUnits: p.packUnits.first.priceMinorUnits,
            ),
            ...p.packUnits.skip(1),
          ]
        : null;
    try {
    await t.app.products.update(
      p.copyWith(
        packUnits: packs,
        name: chance(20) ? 'Item r${n(100000)}' : null,
        sellingPriceMinorUnits: money(3000) + 50000,
        workersPriceMinorUnits: money(30),
        updatedAt: DateTime.now(),
      ),
      actorUserId: t.user,
    );
    } on StateError catch (e) {
      // The page shows this one; it is not a broken app.
      if (!e.message.contains('open stocktake')) rethrow;
      return null;
    }
    return p.id;
  }

  Future<Object?> _toggleProduct(_Till t) async {
    if (t.user == 'helper-1') return null; // no such page
    final hidden = any(await t.app.products.getAllInactive());
    if (hidden != null && chance(70)) {
      await t.app.products.reactivate(hidden.id);
      return 'show ${hidden.id}';
    }
    final p = any(await t.app.products.getAllActive());
    if (p == null) return null;
    await t.app.products.deactivate(p.id);
    return 'hide ${p.id}';
  }

  Future<Object?> _photo(_Till t) async {
    final p = any(await t.app.products.getAllActive());
    if (p == null) return null;
    await t.app.productImages!.replaceImages(
      productId: p.id,
      images: [
        for (var i = 0; i < n(3); i++)
          ProductImage(
            productId: p.id,
            imageId: 'img-$i',
            sortOrder: i,
            createdAt: DateTime.now().toIso8601String(),
            imageData: 'iVBORw0KGgo=',
          ),
      ],
    );
    return p.id;
  }

  Future<(Store, InventoryItem)?> _shelf(_Till t) async {
    final store = any(await t.app.inventory!.getStores());
    if (store == null) return null;
    final item = any(await t.app.inventory!.getInventory(storeId: store.id));
    return item == null ? null : (store, item);
  }

  Future<Object?> _adjust(_Till t) async {
    final at = await _shelf(t);
    if (at == null) return null;
    final delta = amount(20) * (chance(50) ? 1 : -1);
    await t.app.stockOperations!.postAdjustment(
      storeId: at.$1.id,
      productId: at.$2.product.id,
      deltaMilliunits: delta,
      reason: any(['broken', 'found', 'lost']),
      userId: t.user,
    );
    return '${at.$1.name} ${at.$2.product.name} $delta';
  }

  Future<Object?> _transfer(_Till t) async {
    final at = await _shelf(t);
    final to = any(await t.app.inventory!.getStores());
    if (at == null || to == null || to.id == at.$1.id) return null;
    final qty = amount(30);
    await t.app.stockOperations!.transfer(
      fromStoreId: at.$1.id,
      toStoreId: to.id,
      productId: at.$2.product.id,
      quantityMilliunits: qty,
      userId: t.user,
    );
    return '${at.$1.name} to ${to.name} ${at.$2.product.name} $qty';
  }

  Future<Object?> _count(_Till t) async {
    final at = await _shelf(t);
    if (at == null) return null;
    final op = await t.app.stockOperations!.startStocktake(
      storeId: at.$1.id,
      countedMilliunits: {at.$2.product.id: amount(300)},
      userId: t.user,
    );
    return '${op.id} ${at.$1.name} ${at.$2.product.name}';
  }

  Future<Object?> _finishCount(_Till t) async {
    final op = any(
      (await t.app.stockOperations!.getOperations()).where(
        (o) =>
            o.kind == StockOperationKind.stocktake &&
            o.status == StockOperationStatus.draft,
      ),
    );
    if (op == null) return null;
    if (chance(70)) {
      await t.app.stockOperations!.confirmStocktake(
        operationId: op.id,
        userId: t.user,
      );
      return '${op.id} confirmed';
    }
    await t.app.stockOperations!.cancelStocktake(
      operationId: op.id,
      userId: t.user,
    );
    return '${op.id} cancelled';
  }

  Future<Object?> _store(_Till t) async {
    // The screen has no store buttons for a helper.
    if (t.user == 'helper-1') return null;
    final inv = t.app.inventory!;
    final s = any(await inv.getStores());
    if (s == null || chance(25)) {
      final name = 'Store ${n(100000)}';
      await inv.createStore(name);
      return 'new $name';
    }
    if (chance(40)) {
      await inv.renameStore(s.id, 'Store ${n(100000)}');
      return 'renamed ${s.id}';
    }
    final flags = inv as StorePosConfigurationRepository;
    if (chance(50)) {
      await flags.setStoreAutoPicklistAsOwner(
        s.id,
        !s.autoPicklist,
        userId: t.user,
      );
    } else {
      await flags.setStorePosDirectDeductionAsOwner(
        s.id,
        !s.posDirectDeduction,
        userId: t.user,
      );
    }
    return 'switched ${s.id}';
  }

  Future<Object?> _deleteStore(_Till t) async {
    final s = any(await t.app.inventory!.getStores());
    if (s == null) return null;
    await t.app.inventory!.deleteStore(s.id);
    return s.id;
  }

  // -- people

  Future<Object?> _newCustomer(_Till t, String? name) async {
    final now = DateTime.now();
    final id = _uuid.v4();
    await t.app.credit!.saveCustomer(
      PosCustomer(
        id: id,
        name: name ?? 'Customer ${n(100000)}',
        phone: chance(50) ? '09${10000000 + n(89999999)}' : null,
        createdAt: now,
        updatedAt: now,
      ),
    );
    return id;
  }

  Future<PosCustomer?> _customer(_Till t) async => any(
    (await t.app.credit!.listCustomers()).where(
      (c) => c.id != 'walk-in' && c.id != 'giveaway' || chance(5),
    ),
  );

  Future<Object?> _editCustomer(_Till t) async {
    final c = await _customer(t);
    if (c == null) return null;
    await t.app.credit!.saveCustomer(
      PosCustomer(
        id: c.id,
        name: c.name,
        phone: '09${10000000 + n(89999999)}',
        notes: 'note ${n(100)}',
        customerNo: c.customerNo,
        createdAt: c.createdAt,
        updatedAt: DateTime.now(),
      ),
    );
    return c.id;
  }

  Future<Object?> _deleteCustomer(_Till t) async {
    final c = await _customer(t);
    if (c == null) return null;
    await t.app.credit!.deleteCustomer(c.id, actorUserId: t.user);
    return c.id;
  }

  Future<Object?> _newUser(_Till t) async {
    if (t.user != 'owner-1') return null;
    final phone = '09${10000000 + n(89999999)}';
    await t.app.users.createUser(
      phone,
      'secret-${n(100000)}xx',
      'CASHIER',
      permissions: ['pos', if (chance(50)) 'warehouse'],
    );
    return phone;
  }

  Future<Object?> _editUser(_Till t) async {
    if (t.user != 'owner-1') return null;
    final u = any(
      (await t.app.users.getAllUsers()).where(
        (u) => !_people.containsKey(u.id) && !u.isDemo,
      ),
    );
    if (u == null) return null;
    final what = n(5);
    switch (what) {
      case 0:
        await t.app.users.setUserPermissions(u.id, ['pos', 'register']);
      case 1:
        await t.app.users.setUserPhone(
          userId: u.id,
          phone: '09${10000000 + n(89999999)}',
          actingUserId: t.user,
        );
      case 2:
        await t.app.users.resetPassword(
          targetUserId: u.id,
          newPassword: 'changed-${n(100000)}xx',
          actingUserId: t.user,
        );
      case 3:
        await t.app.users.setUserActive(
          targetUserId: u.id,
          active: !u.isActive,
          actingUserId: t.user,
        );
      case 4:
        await t.app.users.deleteUser(targetUserId: u.id, actingUserId: t.user);
    }
    return '${u.id} $what';
  }

  Future<Object?> _shopDetails(_Till t) async {
    await t.app.shopProfile!.save(
      ShopProfile(
        name: 'Megazen ${n(100)}',
        phone: '0912345678',
        banks: [for (final b in ['CBE', 'Awash', 'አቢሲንያ']) if (chance(70)) b],
        updatedAt: DateTime.now(),
      ),
      userId: t.user,
    );
    return 'saved';
  }

  // ---------------------------------------------------------------- the truth

  /// Everybody comes online and syncs; then every number must agree.
  Future<void> compare(String when) async {
    final native = [for (final t in tills) if (t.native != null) t];
    final before = {for (final t in tills) t: (t.user, t.line.bad)};
    for (final t in tills) {
      t.offline = false;
      t.signIn('owner-1');
    }
    // "Check the numbers" is right also before a device has synced.
    for (final t in native) {
      for (final w in await t.app.reporting!.wrongNumbers(userId: 'owner-1')) {
        problems.add('$when, ${t.name} not synced: $w');
      }
    }
    // Two rounds on a bad line and two on a good one: the last brings
    // everybody what the later ones sent. Then the owner counts the goods that
    // were sold twice, as the app asks, and everybody hears of it.
    for (var round = 0; round < 6; round++) {
      if (round == 4) {
        final open = await _review.listConflicts();
        if (open.isEmpty) break;
        for (final c in open) {
          await _review.resolveConflict(
            conflictId: c.id,
            countedOnHandMilliunits: n(20) * 500,
            note: 'counted',
          );
          _counted.add('${c.productId}/${c.storeId}');
          done['count after selling twice'] =
              (done['count after selling twice'] ?? 0) + 1;
        }
      }
      for (final t in native) {
        if (round == 2) t.line.bad = false;
        for (var i = 0; i < 60; i++) {
          await t.native!.db.update('sync_outbox', {'next_attempt_at': null});
          await t.native!.service.syncNow(forcePull: true);
          if (t.native!.service.status.value.error == null &&
              (await t.native!.outbox.pending()).isEmpty) {
            break;
          }
        }
        final error = t.native!.service.status.value.error;
        if (error != null) problems.add('$when: ${t.name} can not sync: $error');
      }
    }
    for (final t in native) {
      for (final r in await t.native!.db.query(
        'sync_outbox',
        where: 'synced_at IS NULL',
      )) {
        final key =
            '${r['entity_type']} ${r['status']}: '
            '${'${r['last_error']}'.replaceAll(RegExp(r'[0-9a-f]{8}-[0-9a-f-]{27}'), 'ID').replaceAll(RegExp(r'\d+'), '#')}';
        final first = !conflicts.containsKey(key);
        conflicts[key] = (conflicts[key] ?? 0) + 1;
        if (first) {
          history.add('CONFLICT ${t.name} $key ${r['entity_id']}');
        }
      }
    }
    // A computer bought today gets the whole shop.
    final line = BadLine(seed);
    final newcomer = await LocalDevice.open(
      shop['url'] as String,
      (shop['devices'] as List).last as Map,
      line,
    );
    final fresh = _Till(
      'New PC',
      NativeBackend(db: newcomer.db, deviceId: 'New PC'),
      line,
      native: newcomer,
    )..signIn('owner-1');
    line.bad = false;
    for (var i = 0; i < 4; i++) {
      await newcomer.service.syncNow(forcePull: true);
    }
    final error = newcomer.service.status.value.error;
    if (error != null) problems.add('$when: New PC can not sync: $error');
    final a = native.first;
    for (final b in [...native.skip(1), fresh]) {
      final d = await shopDifferences(a.native!, b.native!);
      if (d.isNotEmpty) {
        problems.add(
          '$when: ${a.name} (A) and ${b.name} (B), ${d.length} differences:\n'
          '${d.take(25).join('\n')}',
        );
      }
    }
    final truth = await _numbers(a);
    for (final t in [...tills.skip(1), fresh]) {
      t.line.bad = false;
      final own = await _numbers(t);
      for (final w in await t.app.reporting!.wrongNumbers(userId: 'owner-1')) {
        problems.add('$when, ${t.name}: $w');
      }
      for (final k in truth.keys) {
        if ('${truth[k]}' != '${own[k]}') {
          problems.add(
            '$when: "$k" is ${_near(truth[k], own[k])} on ${a.name} and '
            '${_near(own[k], truth[k])} on ${t.name}',
          );
        }
      }
    }
    problems.addAll([for (final p in await _sums(a)) '$when: $p']);
    await newcomer.db.close();
    for (final MapEntry(key: t, value: (user, bad)) in before.entries) {
      t.signIn(user);
      t.line.bad = bad;
    }
    // ignore: avoid_print
    print('$when: ${problems.length} problems');
    if (problems.isNotEmpty) {
      report();
      fail(problems.join('\n'));
    }
  }

  /// Only the words of a long text that differ.
  String _near(Object? x, Object? y) {
    final split = RegExp(r', |\n');
    final (a, b) = ('$x'.split(split), '$y'.split(split));
    final other = b.toSet();
    return a.where((w) => !other.contains(w)).take(12).join(', ');
  }

  /// Every number that a page shows.
  Future<Map<String, Object?>> _numbers(_Till t) async {
    final app = t.app;
    const me = 'owner-1';
    final (from, to) = (_today.start, _today.end);
    final now = DateTime.now();
    final day = await app.shifts.getRegisterDay(
      DateTime(now.year, now.month, now.day),
      userId: me,
    );
    String sorted(Iterable<String> x) => (x.toList()..sort()).join('\n');
    final names = {
      for (final s in await app.inventory!.getStores()) s.id: s.name,
    };
    final book = await app.salesman!.book(userId: me);
    final fakturs = [
      for (final o in await app.bulkOrders!.list())
        await app.bulkOrders!.get(o.id),
    ];
    final report = await app.bulkOrders!.report(from: from, to: to);
    final profit = await app.reporting!.profitSummary(
      from: from,
      to: to,
      userId: me,
    );
    final value = await app.reporting!.inventoryValue(userId: me);
    return {
      'stock': sorted([
        for (final i in await app.inventory!.getInventory())
          '${i.product.name} ${i.product.sellingPriceMinorUnits} '
              '${sorted([for (final s in i.stocks) '${names[s.storeId]} ${s.onHandMilliunits}'])}',
      ]),
      'stores': sorted([
        for (final s in await app.inventory!.getStores())
          '${s.name} ${s.posDirectDeduction} ${s.autoPicklist}',
      ]),
      'low stock': sorted([
        for (final i in await app.stockOperations!.getLowStock())
          i.product.name,
      ]),
      'register': '${day.toMap()}',
      'register adds up': day.reconciles,
      'sales': sorted([
        for (final s in await app.sales.getSales(userId: me))
          '${s.id} ${s.status} ${s.totalMinorUnits} '
              '${sorted([for (final p in s.payments) '${p.method} ${p.amountMinorUnits} ${p.bankName}'])} '
              '${sorted([for (final r in s.refundsByMethodMinorUnits.entries) '${r.key} ${r.value}'])} v${s.editCount} '
              'void ${s.refundCashMinorUnits} ${s.refundBankMinorUnits} ${s.refundBankName} '
              '${s.editCount == 0 ? '' : [for (final r in await app.sales.getSaleRevisions(s.id, userId: me)) 'back ${r.refundCashMinorUnits} ${r.refundBankMinorUnits} ${r.refundBankName}']} '
              '${sorted([for (final i in s.items) '${i.productNameSnapshot} ${i.billingQuantityMilliunits} ${i.cancelledQuantityMilliunits}'])}',
      ]),
      'void requests': sorted([
        for (final r in await app.sales.getPendingVoidRequests(userId: me))
          r.saleId,
      ]),
      'waiting goods': sorted([
        for (final o in await app.pickups!.listWaiting())
          '${o.saleId} ${o.loanMinorUnits} ${o.loanAvailableMinorUnits} '
              '${sorted([for (final l in o.lines) '${l.saleItemId} ${l.waitingMilliunits} ${l.atWarehouseMilliunits} ${l.collectedMilliunits} ${l.cancelledMilliunits}'])}',
      ]),
      'given goods': sorted([
        for (final o in await app.pickups!.listDone()) o.saleId,
      ]),
      'warehouse lists': sorted([
        for (final l in await app.picklists!.getPicklists())
          '${l.id} ${l.status} '
              '${sorted([for (final i in await app.picklists!.getItems(l.id)) '${i.productName} ${i.requestedQty} ${i.takenQty} ${i.pickupMilliunits}'])}',
      ]),
      'fakturs': sorted([
        for (final o in fakturs)
          '${o.id} ${o.numberLabel} ${o.status} ${o.step.name} '
              '${o.grandTotal} ${o.itemsPaid} ${o.workersPaid} ${o.balance} '
              '${o.archivedAt != null} ${o.restMovedAt != null} '
              '${sorted([for (final p in o.payments) '${p.kind} ${p.method} ${p.amountMinorUnits} ${p.bankName}'])} '
              '${sorted([for (final l in o.lines) '${l.productId} ${l.quantityMilliunits} ${BulkOrderMath.taken(l, o.takes)} ${BulkOrderMath.leftForPickup(l, o.takes)} ${l.cancelledMilliunits} ${l.isDeleted}'])}',
      ]),
      'faktur report':
          '${report.orderCount} ${report.itemsTotalMinorUnits} '
          '${report.workersPaidMinorUnits} ${report.unpaidBalanceMinorUnits}',
      'faktur customers': sorted([
        for (final c in await app.bulkOrders!.listBulkCustomers())
          '${c.customer.id} ${c.cityId} ${c.openOrders}',
      ]),
      'cities': sorted([
        for (final c in await app.bulkOrders!.listCities()) c.name,
      ]),
      'workers': await app.workersPay!.balance(),
      'workers entries': sorted([
        for (final e in await app.workersPay!.entries())
          '${e.kind} ${e.amountMinorUnits}',
      ]),
      'salesman': sorted([
        for (final i in book.items)
          () {
            final s = book.totalsOf(i);
            return '${i.name} ${s.cameMilliunits} ${s.leftMilliunits} ${s.profitMinor}';
          }(),
        for (final s in book.sales)
          '${s.id} ${s.quantityMilliunits} ${s.unitPriceMinorUnits} ${s.remaining} '
              '${s.releasedAt != null} ${s.givenAt != null} ${s.isCancelled} ${s.isHistory} '
              '${sorted([for (final p in s.payments) '${p.method} ${p.amountMinorUnits} ${p.bankName}'])}',
        'cash ${book.received('CASH')} bank ${book.received('BANK')}',
      ]),
      'purchases': sorted([
        for (final p in await app.directPurchases!.getPurchases())
          '${p.id} ${p.status} ${p.voidStatus} ${p.editCount} '
              '${sorted([for (final l in await app.directPurchases!.getPurchaseLines(p.id)) '${l.productId} ${l.quantityMilliunits} ${l.lineTotalMinorUnits}'])}',
      ]),
      'cash movements': sorted([
        for (final m in await app.shifts.getCashMovements(
          userId: me,
          period: _today,
        ))
          '${m.type} ${m.amountMinorUnits} ${m.voidStatus}',
      ]),
      'customers': sorted([
        for (final c in await app.credit!.listCustomers())
          '${c.id} ${c.name} ${c.phone} ${c.numberLabel}',
      ]),
      'dashboard':
          sorted([
            for (final MapEntry(:key, :value)
                in (await app.sales.getDashboardStats(
                  userId: me,
                  period: _today,
                )).entries)
              '$key $value',
          ]),
      'profit':
          'revenue ${profit.revenueMinor} cost ${profit.costMinor} '
          'given ${profit.giveawayCostMinor} lost ${profit.stockLossMinor} '
          'net ${profit.netProfitMinor} sales ${profit.salesCount}',
      'profit per item': sorted([
        for (final i in await app.reporting!.itemProfit(
          from: from,
          to: to,
          limit: 100,
          sort: ItemProfitSort.profit,
          userId: me,
        ))
          '${i.productId} ${i.qtyMilliunits} ${i.revenueMinor} ${i.profitMinor}',
      ]),
      'stock value': '${value.totalValueMinor} ${value.itemCount}',
      'stock losses': sorted([
        for (final l in await app.reporting!.stockLosses(
          from: from,
          to: to,
          userId: me,
        ))
          '${l.productId} ${l.qtyMilliunits} ${l.lossMinor}',
      ]),
      'cashiers': sorted([
        for (final r in await app.reporting!.getCashierPerformance(
          userId: me,
          period: _today,
        ))
          '${r['cashier_name'] ?? r['username']} ${r['sale_count'] ?? r['count']} ${r['total'] ?? r['revenue']}',
      ]),
      'users': sorted([
        for (final u in await app.users.getAllUsers())
          '${u.username} ${u.role} ${sorted(u.permissions)} ${u.isActive}',
      ]),
      'shop': '${(await app.shopProfile!.get())?.toMap()['name']} '
          '${(await app.shopProfile!.get())?.banks}',
    };
  }

  /// The same facts counted another way, straight from the records.
  Future<List<String>> _sums(_Till t) async {
    final db = t.native!.db;
    final wrong = <String>[];
    Future<void> none(String what, String sql) async {
      final rows = await db.rawQuery(sql);
      if (rows.isNotEmpty) wrong.add('$what: ${rows.take(5).join('\n')}');
    }

    for (final r in await db.rawQuery('''
      SELECT i.product_id, i.store_id, i.on_hand_milliunits AS now,
             (SELECT COALESCE(SUM(CASE WHEN m.kind IN ('VOID_RESTORATION',
                'ADJUSTMENT_IN', 'TRANSFER_IN', 'STOCKTAKE_IN',
                'PURCHASE_RECEIPT', 'SALE_RETURN') THEN 1 ELSE -1 END
                * m.quantity_milliunits), 0)
                FROM stock_movements m
               WHERE m.product_id = i.product_id AND m.store_id = i.store_id
                 AND m.status <> 'REJECTED') AS moved
        FROM store_inventory i''')) {
      final pair = '${r['product_id']}/${r['store_id']}';
      // The owner's count is a new start, not a movement.
      if (_counted.remove(pair)) {
        _opened[pair] = (r['now'] as int) - (r['moved'] as int);
      }
      final opened = _opened[pair] ?? 0;
      if (r['now'] != opened + (r['moved'] as int)) {
        wrong.add('stock: ${r['product_id']} in ${r['store_id']} is '
            '${r['now']}, opened $opened, moved ${r['moved']}');
      }
    }
    await none('a sale is not paid by its payments', '''
      SELECT s.id, s.total_minor_units, SUM(p.amount_minor_units) AS paid
        FROM sales s JOIN sale_payments p ON p.sale_id = s.id
       GROUP BY s.id HAVING paid <> s.total_minor_units''');
    await none('a sale is not the sum of its lines', '''
      SELECT s.id, s.total_minor_units, SUM(i.line_total_minor_units) AS lines
        FROM sales s JOIN sale_items i ON i.sale_id = s.id
       GROUP BY s.id HAVING lines <> s.total_minor_units''');
    await none('a faktur holds other goods than its lines say', '''
      SELECT o.id, x.product_id, SUM(x.qty) AS too_many
        FROM bulk_orders o
        JOIN (SELECT order_id, product_id, -unit_factor_milliunits
                     * (quantity_milliunits - cancelled_milliunits) / 1000
                     AS qty
                FROM bulk_order_lines l
               WHERE deleted_at IS NULL AND (SELECT status FROM bulk_orders
                     WHERE id = l.order_id) <> 'CANCELLED'
              UNION ALL
              SELECT so.source_id, m.product_id,
                     CASE m.kind WHEN 'ADJUSTMENT_OUT' THEN 1 ELSE -1 END
                     * m.quantity_milliunits
                FROM stock_operations so
                JOIN stock_movements m ON m.operation_id = so.id
               WHERE so.source_kind = 'BULK_ORDER_RESERVE'
                 AND m.status <> 'REJECTED') x ON x.order_id = o.id
       GROUP BY o.id, x.product_id
       HAVING too_many > 1 OR too_many < -1 AND
              -- Sold twice while apart: it holds what there was.
              (SELECT on_hand_milliunits FROM store_inventory i
                WHERE i.store_id = o.store_id AND i.product_id = x.product_id
                  AND i.deleted_at IS NULL) > 0''');
    // What a page lets people change must change everything that follows it.
    await none('a warehouse list asks for other goods than its sale', '''
      SELECT receipt_number, product_name_snapshot, quantity_text, sold,
             SUM(requested_qty * in_small / qty_scale) AS asked,
             SUM(taken_qty * in_small / qty_scale) AS given
        FROM (SELECT s.receipt_number, i.*, p.requested_qty, p.taken_qty,
                     p.qty_scale,
                     (i.billing_quantity_milliunits
                       * COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000
                     AS sold,
                     CASE WHEN p.unit = SUBSTR(i.quantity_text,
                               INSTR(i.quantity_text, ' ') + 1)
                          THEN COALESCE(i.unit_factor_milliunits, 1000)
                          ELSE 1000 END AS in_small
                FROM picklist_items p
                JOIN picklists l ON l.id = p.picklist_id
                JOIN sales s ON s.id = l.sale_id
                JOIN sale_items i ON i.sale_id = s.id
                     AND i.id IN (p.sale_item_id, REPLACE(p.id, 'auto:', ''))
               WHERE p.deleted_at IS NULL AND l.deleted_at IS NULL
                 AND s.status <> 'VOIDED' AND s.collect_later = 0) x
       GROUP BY id
       HAVING asked <> sold
          AND NOT (given = asked AND (asked > sold
              -- The store stopped selling or using lists before the sale grew.
              OR (SELECT auto_picklist AND pos_direct_deduction FROM stores
                   WHERE id = stock_store_id) = 0))''');
    await none('goods given from a list still wait in ቀሪ እቃ', '''
      SELECT s.receipt_number, p.sale_item_id,
             SUM(p.pickup_milliunits * p.taken_qty / p.requested_qty) AS given,
             (SELECT COALESCE(SUM(CASE WHEN k.kind = 'UNDO_PICKUP' THEN -k.quantity_milliunits ELSE k.quantity_milliunits END), 0) FROM sale_pickups k
               WHERE k.sale_item_id = p.sale_item_id
                 AND k.kind IN ('PICKUP', 'UNDO_PICKUP'))
             AS handed_over
        FROM picklist_items p
        JOIN picklists l ON l.id = p.picklist_id
        JOIN sales s ON s.id = l.sale_id
       WHERE p.deleted_at IS NULL AND p.pickup_milliunits > 0
         AND s.collect_later = 1
       GROUP BY p.sale_item_id HAVING given > handed_over''');
    await none('a warehouse list asks for goods that do not wait any more', '''
      SELECT s.receipt_number, i.id, SUM(p.pickup_milliunits
               - p.pickup_milliunits * p.taken_qty / p.requested_qty) AS asked,
             (i.billing_quantity_milliunits
               * COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000
             - (SELECT COALESCE(SUM(CASE WHEN k.kind = 'UNDO_PICKUP' THEN -k.quantity_milliunits ELSE k.quantity_milliunits END), 0) FROM sale_pickups k
                 WHERE k.sale_item_id = i.id) AS waiting
        FROM picklist_items p
        JOIN picklists l ON l.id = p.picklist_id
        JOIN sale_items i ON i.id = p.sale_item_id
        JOIN sales s ON s.id = i.sale_id
       WHERE p.deleted_at IS NULL AND l.deleted_at IS NULL
         AND p.pickup_milliunits > 0 AND s.collect_later = 1
         AND s.status <> 'VOIDED'
       GROUP BY i.id HAVING asked > waiting''');
    await none('a warehouse list asks for an item that left its sale', '''
      SELECT s.receipt_number, p.id, p.requested_qty, p.taken_qty
        FROM picklist_items p
        JOIN picklists l ON l.id = p.picklist_id
        JOIN sales s ON s.id = l.sale_id
       WHERE p.deleted_at IS NULL AND l.deleted_at IS NULL
         AND s.status <> 'VOIDED' AND p.taken_qty < p.requested_qty
         AND NOT EXISTS (SELECT 1 FROM sale_items i WHERE i.sale_id = s.id
           AND i.id IN (p.sale_item_id, REPLACE(p.id, 'auto:', '')))''');
    await none('a warehouse list without goods', '''
      SELECT l.id, l.customer_name FROM picklists l
       WHERE l.deleted_at IS NULL AND NOT EXISTS (
         SELECT 1 FROM picklist_items p
          WHERE p.picklist_id = l.id AND p.deleted_at IS NULL)''');
    await none('more was handed over or refunded than was sold', '''
      SELECT s.receipt_number, i.id, i.billing_quantity_milliunits,
             SUM(CASE WHEN k.kind = 'UNDO_PICKUP' THEN -k.quantity_milliunits ELSE k.quantity_milliunits END) AS out
        FROM sale_items i JOIN sales s ON s.id = i.sale_id
        JOIN sale_pickups k ON k.sale_item_id = i.id
       GROUP BY i.id
       HAVING out > (i.billing_quantity_milliunits
                     * COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000''');
    await none('more of a faktur was given than it holds', '''
      SELECT l.order_id, l.id, l.quantity_milliunits - l.cancelled_milliunits
             AS bought,
             SUM(CASE t.kind WHEN 'TAKE' THEN 1 WHEN 'RETURN' THEN -1 ELSE 0 END
                 * t.quantity_milliunits) AS given
        FROM bulk_order_lines l JOIN bulk_order_takes t ON t.line_id = l.id
       GROUP BY l.id HAVING given > bought''');
    await none('a sale took other goods from the stock than it sold', '''
      SELECT x.sale_id, x.product_id, SUM(x.qty) AS too_many
        FROM (SELECT i.sale_id, i.product_id,
                     -(i.billing_quantity_milliunits
                       * COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000
                     AS qty
                FROM sale_items i JOIN sales s ON s.id = i.sale_id
               WHERE s.status <> 'VOIDED'
              UNION ALL
              SELECT k.sale_id, i.product_id, k.quantity_milliunits
                FROM sale_pickups k JOIN sale_items i ON i.id = k.sale_item_id
                JOIN sales s ON s.id = k.sale_id
               WHERE k.kind = 'CANCEL' AND s.status <> 'VOIDED'
              UNION ALL
              SELECT m.sale_id, m.product_id,
                     CASE WHEN m.kind IN ('ADJUSTMENT_OUT', 'SALE_DEDUCTION')
                          THEN 1 ELSE -1 END * m.quantity_milliunits
                FROM stock_movements m
               WHERE m.sale_id IS NOT NULL AND m.status <> 'REJECTED'
              UNION ALL
              SELECT f.sale_id, m.product_id,
                     CASE WHEN m.kind IN ('ADJUSTMENT_OUT', 'SALE_DEDUCTION')
                          THEN 1 ELSE -1 END * m.quantity_milliunits
                FROM (SELECT id, sale_id FROM sale_pickups
                      UNION SELECT id, sale_id FROM sale_revisions
                      UNION SELECT 'void-edit:' || id, id FROM sales) f
                JOIN stock_operations o ON o.source_id = f.id
                JOIN stock_movements m ON m.operation_id = o.id
               WHERE m.sale_id IS NULL AND m.status <> 'REJECTED') x
       WHERE x.sale_id NOT IN (SELECT sale_id FROM inventory_sync_conflicts)
         -- Goods of an old carton size come back in the size of today.
         AND NOT (x.sale_id IN (SELECT sale_id FROM sale_pickups
                                 WHERE kind = 'CANCEL'
                                UNION SELECT sale_id FROM sale_revisions)
              AND x.product_id IN (SELECT m.product_id FROM stock_movements m
                  JOIN stock_operations o ON o.id = m.operation_id
                 WHERE o.notes LIKE 'Unit size change%'))
       GROUP BY x.sale_id, x.product_id
       HAVING too_many > 1 OR too_many < -1''');
    await none('a purchase brought other goods than its lines say', '''
      SELECT x.id, x.product_id, SUM(x.qty) AS too_many
        FROM (SELECT p.id, l.product_id,
                     -(l.quantity_milliunits
                       * COALESCE(l.unit_factor_milliunits, 1000) + 500) / 1000
                     AS qty
                FROM direct_purchase_lines l
                JOIN direct_purchases p ON p.id = l.purchase_id
               WHERE p.status <> 'VOIDED'
              UNION ALL
              SELECT CASE WHEN o.id LIKE 'dp-%' THEN SUBSTR(o.id, 4)
                     ELSE COALESCE((SELECT purchase_id FROM purchase_revisions
                                     WHERE id = o.source_id), o.source_id)
                     END, m.product_id,
                     CASE WHEN m.kind IN ('PURCHASE_RECEIPT', 'ADJUSTMENT_IN')
                          THEN 1 ELSE -1 END * m.quantity_milliunits
                FROM stock_operations o
                JOIN stock_movements m ON m.operation_id = o.id
               WHERE m.status <> 'REJECTED' AND (o.id LIKE 'dp-%'
                     OR o.source_kind IN ('PURCHASE_EDIT', 'PURCHASE_VOID'))) x
       GROUP BY x.id, x.product_id
       HAVING too_many > 1 OR too_many < -1''');
    return wrong;
  }

  void report() {
    final dir = Platform.environment['BUSY_LOG'];
    final text = StringBuffer()
      ..writeln('seed $seed')
      ..writeln('DONE ${done.values.fold(0, (a, b) => a + b)}');
    for (final k in done.keys.toList()..sort()) {
      text.writeln('  $k: ${done[k]}');
    }
    text.writeln('REFUSED ${refused.values.fold(0, (a, b) => a + b)}');
    for (final k in refused.keys.toList()..sort()) {
      text.writeln('  $k: ${refused[k]}');
    }
    text.writeln('CONFLICTS');
    for (final k in conflicts.keys.toList()..sort()) {
      text.writeln('  $k: ${conflicts[k]}');
    }
    text
      ..writeln('NEVER DONE')
      ..writeln(
        '  ${_actions.keys.where((k) => !done.keys.any((d) => d.startsWith('$k ('))).join(', ')}',
      );
    if (dir == null) return;
    File('$dir/busy-$seed.txt').writeAsStringSync(
      '$text\nHISTORY\n${history.join('\n')}\n',
    );
  }
}
