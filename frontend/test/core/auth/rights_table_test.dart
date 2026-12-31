// The table of who may do what, and its TypeScript and SQL copies.
// UPDATE_RIGHTS=1 writes the copies and the shared cases.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../support/rights_people.dart';

const _ts = '../backend/supabase/functions/pos-api/shared/rights_table.ts';
const _sql =
    '../backend/supabase/migrations/20270102000000_user_permissions.sql';
const _cases = '../backend/supabase/tests/rights_cases.json';
final _update = Platform.environment['UPDATE_RIGHTS'] == '1';

User _with(List<String> permissions) => User(
  id: 'u',
  username: 'u',
  passwordHash: '',
  salt: '',
  role: 'CASHIER',
  permissions: permissions,
);

void _copy(String path, String comment, List<String> lines) {
  final file = File(path);
  final text = file.readAsStringSync();
  final begin = '$comment rights-table begin\n';
  final from = text.indexOf(begin) + begin.length;
  final to = text.lastIndexOf('\n', text.indexOf('$comment rights-table end'));
  final want = lines.join('\n');
  if (_update) {
    file.writeAsStringSync(
      '${text.substring(0, from)}$want\n'
      '${text.substring(text.indexOf('\n', from > to ? from - 1 : to) + 1)}',
    );
  } else {
    expect(text.substring(from, to), want, reason: 'run with UPDATE_RIGHTS=1');
  }
}

/// Every case as [permissions, action, answer], shared with SQL and Deno.
List<List<Object>> _allCases() {
  final cases = <List<Object>>[];
  void add(List<String> held, String action) =>
      cases.add([held, action, may(_with(held), action).name]);
  final ticks = [for (final t in kFeatureOrder) t];
  for (final r in kRightRules) {
    add([], r.key);
    for (final t in ticks) {
      add([t], r.key);
    }
    if (kWarehouseTicks.contains(r.key)) continue;
    final page = kRightPages[r.page]!;
    for (final value in ['yes', 'no', if (r.canAsk) 'ask']) {
      final entry = '${r.key}:$value';
      final on = r.page == 'customers' ? ['customers:yes'] : page.take(1);
      final off = r.page == 'customers' ? ['customers:no'] : <String>[];
      add({...on, entry}.toList(), r.key);
      add({...off, entry}.toList(), r.key);
    }
  }
  for (final held in [
    ['pos'],
    ['pos', 'customers:no'],
    ['customers:yes'],
    <String>[],
  ]) {
    add(held, 'customers');
    add(held, 'customer_save');
  }
  return cases;
}

void main() {
  test('59 rows, 58 actions, 9 can ask', () {
    expect(kRightRules, hasLength(59));
    expect(kRightRulesByKey, hasLength(59));
    expect(kRightRules.where((r) => r.canAsk), hasLength(9));
  });

  test('no entry: the Today column, with and without each tick', () {
    for (final r in kRightRules) {
      expect(may(_with([]), r.key), Right.no, reason: r.key);
      for (final tick in kFeatureOrder) {
        final want = r.todayTicks.contains(tick) ? r.today : Right.no;
        expect(may(_with([tick]), r.key), want, reason: '${r.key} $tick');
      }
    }
  });

  test('yes, no and ask count only while the page is on', () {
    for (final r in kRightRules) {
      if (kWarehouseTicks.contains(r.key)) continue;
      final customers = r.page == 'customers';
      final settings = r.page == 'settings';
      for (final value in [Right.yes, Right.no, if (r.canAsk) Right.ask]) {
        final entry = '${r.key}:${value.name}';
        final on = customers
            ? ['customers:yes']
            : kRightPages[r.page]!.take(1).toList();
        if (r.key != 'customers') {
          expect(may(_with([...on, entry]), r.key), value, reason: entry);
        } else {
          expect(may(_with([entry]), r.key), value, reason: entry);
        }
        if (settings || r.key == 'customers') continue;
        final off = customers ? ['customers:no'] : <String>[];
        expect(may(_with([...off, entry]), r.key), Right.no, reason: entry);
      }
    }
  });

  test('the Customers page', () {
    String show(List<String> held) =>
        '${_with(held).mayDo('customers')} '
        '${_with(held).mayDo('customer_save')}';
    expect(show(['pos']), 'true true');
    expect(show(['pos', 'customers:no']), 'false false');
    expect(show(['customers:yes']), 'true false');
    expect(show([]), 'false false');
    expect(mayAddCustomer(_with(['pos', 'customers:no'])), isTrue);
    expect(mayAddCustomer(_with(['customers:yes'])), isFalse);
  });

  test('the made-up people', () {
    expect(may(abel, 'sale_void'), Right.ask);
    expect(may(dawit, 'sale_return'), Right.ask);
    expect(may(dawit, 'giveaway'), Right.no);
    expect(may(musa, 'stock_lower'), Right.ask);
    expect(may(musa, 'item_price'), Right.no);
    expect(may(hana, 'customer_delete'), Right.yes);
    expect(may(hana, 'price_change'), Right.no);
    expect(kRightRules.map((r) => may(sami, r.key)).toSet(), {Right.yes});
    expect(sami.permissions.where((p) => p.endsWith(':yes')), hasLength(56));
    for (final p in [abel, dawit, musa, hana, sami]) {
      expect(normalizeFeatureKeys(p.permissions).toSet(), {...p.permissions});
    }
  });

  test('bad entries are refused', () {
    for (final bad in ['sale_edit:ask', 'foo:yes', 'giveaway:maybe']) {
      expect(
        () => normalizeFeatureKeys(['pos', bad]),
        throwsA(
          predicate((e) => e.toString().contains('Unknown right: $bad.')),
        ),
      );
    }
  });

  test('the TypeScript copy is the same table', () {
    String s(String v) => jsonEncode(v);
    _copy(_ts, '  //', [
      for (final r in kRightRules)
        '  [${s(r.key)}, ${s(r.page)}, ${s(r.label)}, ${s(r.today.name)}, '
            '[${r.todayTicks.map(s).join(', ')}], ${r.canAsk}],',
    ]);
  });

  test('the SQL copy is the same table', () {
    String s(String v) => "'${v.replaceAll("'", "''")}'";
    _copy(_sql, '  --', [
      for (final (i, r) in kRightRules.indexed)
        '  (${s(r.key)}, ${s(r.page)}, ${s(r.label)}, ${s(r.today.name)}, '
            'ARRAY[${r.todayTicks.map(s).join(', ')}]::text[], ${r.canAsk})'
            '${i == kRightRules.length - 1 ? '' : ','}',
    ]);
  });

  test('the shared cases are current', () {
    final want = '${_allCases().map(jsonEncode).join(',\n')}\n';
    final file = File(_cases);
    if (_update) file.writeAsStringSync('[\n$want]\n');
    expect(file.readAsStringSync(), '[\n$want]\n');
  });
}
