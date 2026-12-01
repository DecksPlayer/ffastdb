import 'dart:math';

import 'package:ffastdb/ffastdb.dart';
import 'package:test/test.dart';

/// Planner / execution-strategy tests: candidate probing, selectivity
/// estimates, negation as subtraction and early-terminating sort + limit.
void main() {
  late FastDB db;

  setUp(() async => db = await _openDb());

  tearDown(() => db.close());

  test('filter matching nothing + sortBy returns nothing (not every doc)',
      () async {
    await db.insertAll([
      for (int i = 0; i < 20; i++) {'status': 'active', 'age': i},
    ]);
    final ids = await db
        .query()
        .where('status')
        .equals('missing')
        .sortBy('age')
        .findIds();
    expect(ids, isEmpty);
  });

  test('sortBy keeps matching docs that lack the sort field, last', () async {
    // 10 of 12 docs match: large enough to take the SortedIndex walk path,
    // which used to drop the two docs without 'amount'.
    final ids = await db.insertAll([
      for (int i = 0; i < 10; i++)
        {'status': 'a', if (i % 5 != 0) 'amount': 100 - i},
      {'status': 'b', 'amount': 1},
      {'status': 'b', 'amount': 2},
    ]);
    final sorted =
        await db.query().where('status').equals('a').sortBy('amount').findIds();
    expect(sorted.length, 10);
    expect(sorted.sublist(8).toSet(), {ids[0], ids[5]});
    expect(sorted.sublist(0, 8), [
      ids[9], ids[8], ids[7], ids[6], ids[4], ids[3], ids[2], ids[1], //
    ]);
  });

  test('AND result equals the intersection of each condition alone', () async {
    for (int seed = 0; seed < 12; seed++) {
      final r = Random(seed);
      await db.close();
      db = await _openDb();
      final docs = [for (int i = 0; i < 300; i++) _randomDoc(r, i)];
      final ids = await db.insertAll(docs);
      // Updates and deletes so the indexes are not just insert-ordered.
      for (int i = 0; i < 30; i++) {
        await db.update(ids[r.nextInt(ids.length)], _randomDoc(r, 1000 + i));
      }
      for (int i = 0; i < 15; i++) {
        await db.delete(ids[r.nextInt(ids.length)]);
      }

      for (int q = 0; q < 150; q++) {
        final conds = [
          for (int k = 0; k < 2 + r.nextInt(2); k++) _randomCond(r),
        ];
        Set<int>? expected;
        for (final c in conds) {
          final alone = (await c.apply(db.query()).findIds()).toSet();
          expected = expected == null ? alone : expected.intersection(alone);
        }
        var qb = db.query();
        for (final c in conds) {
          qb = c.apply(qb);
        }
        final actual = (await qb.findIds()).toSet();
        expect(actual, expected, reason: 'seed=$seed q=$q $conds');

        // Same conditions split into two OR groups → union of the groups.
        final left = conds.take(1).toList(), right = conds.skip(1).toList();
        var orQ = db.query();
        for (final c in left) {
          orQ = c.apply(orQ);
        }
        orQ = orQ.or();
        for (final c in right) {
          orQ = c.apply(orQ);
        }
        var rightQ = db.query();
        for (final c in right) {
          rightQ = c.apply(rightQ);
        }
        final union = (await left.first.apply(db.query()).findIds()).toSet()
          ..addAll(await rightQ.findIds());
        expect((await orQ.findIds()).toSet(), union,
            reason: 'seed=$seed q=$q OR $conds');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('sortBy + limit/skip is the matching page of the full sorted result',
      () async {
    final r = Random(7);
    await db.insertAll([for (int i = 0; i < 400; i++) _randomDoc(r, i)]);
    for (int q = 0; q < 200; q++) {
      final c = _randomCond(r);
      final field = r.nextBool() ? 'amount' : 'age';
      final desc = r.nextBool();
      final full = await c
          .apply(db.query())
          .sortBy(field, descending: desc)
          .findIds();
      expect(full.toSet(), (await c.apply(db.query()).findIds()).toSet(),
          reason: 'q=$q $c sorted result lost or added docs');

      final skip = r.nextInt(30);
      final limit = 1 + r.nextInt(25);
      final page = await c
          .apply(db.query())
          .sortBy(field, descending: desc)
          .skip(skip)
          .limit(limit)
          .findIds();
      final from = min(skip, full.length);
      expect(page, full.sublist(from, min(from + limit, full.length)),
          reason: 'q=$q $c sortBy $field desc=$desc skip=$skip limit=$limit');
    }
  });

  test('explain() orders a rare equals before a broad range', () async {
    await db.insertAll([
      for (int i = 0; i < 500; i++)
        {'status': i == 0 ? 'rare' : 'common', 'age': i % 90},
    ]);
    final plan = db
        .query()
        .where('age')
        .between(0, 80)
        .where('status')
        .equals('rare')
        .explain();
    expect(plan, contains('~1 docs'));
    // Range estimate is now exact (binary search), not the index size.
    final rangeCount =
        (await db.query().where('age').between(0, 80).findIds()).length;
    expect(plan, contains('~$rangeCount docs'));
  });
}

Future<FastDB> _openDb() async {
  final db = FastDB.forTesting(MemoryStorageStrategy());
  db.addIndex('status');
  db.addIndex('tag');
  db.addSortedIndex('age');
  db.addSortedIndex('name');
  db.addSortedIndex('amount');
  await db.open();
  return db;
}

// ── Random data: mixed types, nulls and missing fields on purpose ──

Map<String, dynamic> _randomDoc(Random r, int seq) {
  const statuses = ['active', 'inactive', 'pending', 'banned'];
  const names = ['alice', 'alfred', 'bob', 'bobby', 'carol', 'Al', 'b'];
  final doc = <String, dynamic>{'seq': seq};
  switch (r.nextInt(10)) {
    case 0:
      break; // missing
    case 1:
      doc['status'] = r.nextInt(3); // int among strings
    case 2:
      doc['status'] = 1.0; // equals 1 numerically
    case 3:
      doc['status'] = r.nextBool();
    default:
      doc['status'] = statuses[r.nextInt(statuses.length)];
  }
  if (r.nextInt(6) > 0) {
    doc['tag'] = '${names[r.nextInt(names.length)]}-${r.nextInt(5)}';
  }
  switch (r.nextInt(10)) {
    case 0:
      break;
    case 1:
      doc['age'] = 'n/a'; // string among nums
    case 2:
      doc['age'] = r.nextInt(100) + 0.5;
    case 3:
      doc['age'] = r.nextBool();
    default:
      doc['age'] = r.nextInt(100);
  }
  if (r.nextInt(5) > 0) doc['name'] = names[r.nextInt(names.length)];
  if (r.nextInt(5) > 0) doc['amount'] = r.nextInt(1000) / 4;
  return doc;
}

class _Q {
  _Q(this.desc, this.apply);
  final String desc;
  final QueryBuilder Function(QueryBuilder) apply;
  @override
  String toString() => desc;
}

_Q _randomCond(Random r) {
  final neg = r.nextInt(4) == 0;
  FieldCondition w(QueryBuilder q, String f) =>
      neg ? q.where(f).not() : q.where(f);
  final n = neg ? 'NOT ' : '';
  final a = r.nextInt(100);
  final b = a + r.nextInt(60);
  switch (r.nextInt(14)) {
    case 0:
      const vals = ['active', 'banned', 1, 0, true, 'nope'];
      final v = vals[r.nextInt(vals.length)];
      return _Q('${n}status == $v', (q) => w(q, 'status').equals(v));
    case 1:
      return _Q('${n}status in [active, 1, false]',
          (q) => w(q, 'status').isIn(['active', 1, false]));
    case 2:
      return _Q('${n}age between $a $b', (q) => w(q, 'age').between(a, b));
    case 3:
      return _Q('${n}age > $a', (q) => w(q, 'age').greaterThan(a));
    case 4:
      return _Q('${n}age >= $a', (q) => w(q, 'age').greaterOrEqualTo(a));
    case 5:
      return _Q('${n}age < $b', (q) => w(q, 'age').lessThan(b));
    case 6:
      return _Q('${n}age <= $b', (q) => w(q, 'age').lessThanOrEqualTo(b));
    case 7:
      // Mixed-type bounds: num low, String high spans types in index order.
      return _Q('${n}age between $a and "z"',
          (q) => w(q, 'age').between(a, 'z'));
    case 8:
      const prefixes = ['al', 'bob', 'A', ''];
      final p = prefixes[r.nextInt(prefixes.length)];
      final f = r.nextBool() ? 'name' : 'tag';
      return _Q('$n$f startsWith "$p"', (q) => w(q, f).startsWith(p));
    case 9:
      const subs = ['ob', '-3', 'l', ''];
      final s = subs[r.nextInt(subs.length)];
      final f = r.nextBool() ? 'name' : 'tag';
      return _Q('$n$f contains "$s"', (q) => w(q, f).contains(s));
    case 10:
      final f = ['status', 'age', 'name'][r.nextInt(3)];
      return r.nextBool()
          ? _Q('$f isNull', (q) => q.where(f).isNull())
          : _Q('$f isNotNull', (q) => q.where(f).isNotNull());
    case 11:
      final f = ['status', 'age', 'amount'][r.nextInt(3)];
      return _Q('$n$f alwaysTrue', (q) => w(q, f).alwaysTrue());
    case 12:
      final x = r.nextInt(1000) / 4;
      return _Q('${n}amount <= $x', (q) => w(q, 'amount').lessThanOrEqualTo(x));
    default:
      return _Q('${n}name == alice', (q) => w(q, 'name').equals('alice'));
  }
}
