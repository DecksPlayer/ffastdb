// ignore_for_file: avoid_print
import 'package:ffastdb/ffastdb.dart';

/// Multi-condition query benchmark (AND / OR / NOT / sort + limit).
///
/// Every query uses unique parameters so the query cache never answers —
/// this measures the planner and the execution engine, not the cache.
///
///   dart run benchmark/complex_query_benchmark.dart
Future<void> main() async {
  const n = 200000;
  const statuses = ['active', 'inactive', 'pending', 'banned'];
  const cities = ['London', 'Paris', 'Tokyo', 'NYC', 'Berlin'];

  final db = FastDB(MemoryStorageStrategy());
  db.addIndex('status');
  db.addIndex('city');
  db.addSortedIndex('age');
  db.addSortedIndex('amount');
  db.addSortedIndex('createdAt');
  await db.open();

  final docs = <Map<String, dynamic>>[];
  for (int i = 0; i < n; i++) {
    docs.add({
      // 'banned' is rare (~0.1%) — the planner must evaluate it first.
      'status': i % 1000 == 0 ? 'banned' : statuses[i % 3],
      'city': cities[i % 5],
      'age': (i * 7) % 100,
      'amount': (i * 7919) % 100000 / 10.0,
      'createdAt': 1700000000 + i * 60,
    });
  }
  final sw = Stopwatch()..start();
  await db.insertAll(docs);
  print('Inserted $n docs in ${sw.elapsedMilliseconds} ms\n');

  Future<void> bench(
    String name,
    int runs,
    Future<List<int>> Function(int i) query,
  ) async {
    for (int i = 0; i < 5; i++) {
      await query(runs + i); // warm-up (distinct params)
    }
    int total = 0;
    final sw = Stopwatch()..start();
    for (int i = 0; i < runs; i++) {
      total += (await query(i)).length;
    }
    final us = sw.elapsedMicroseconds / runs;
    print(
      '${name.padRight(58)} │ ${(us / 1000).toStringAsFixed(3).padLeft(9)} ms/query'
      ' │ avg ${(total / runs).toStringAsFixed(0).padLeft(6)} hits',
    );
  }

  await bench(
    'rare equals AND broad range',
    200,
    (i) => db
        .query()
        .where('age')
        .between(0, 80 + i % 10 + i / 1000)
        .where('status')
        .equals('banned')
        .findIds(),
  );

  await bench(
    'equals AND narrow range AND range (3 conditions)',
    200,
    (i) => db
        .query()
        .where('city')
        .equals(cities[i % 5])
        .where('age')
        .between(20, 22 + i / 1000)
        .where('amount')
        .greaterThan(5000.0 + i)
        .findIds(),
  );

  await bench(
    'narrow range AND equals AND equals',
    200,
    (i) => db
        .query()
        .where('createdAt')
        .between(1700000000 + i * 3000, 1700000000 + i * 3000 + 60000)
        .where('status')
        .equals(statuses[i % 3])
        .where('city')
        .equals(cities[i % 5])
        .findIds(),
  );

  await bench(
    'equals (large) sortBy desc limit 20',
    200,
    (i) => db
        .query()
        .where('status')
        .equals(statuses[i % 3])
        .where('age')
        .greaterOrEqualTo(i % 50 / 7)
        .sortBy('amount', descending: true)
        .limit(20)
        .findIds(),
  );

  await bench(
    'NOT equals AND narrow range',
    200,
    (i) => db
        .query()
        .where('status')
        .not()
        .equals(statuses[i % 3])
        .where('createdAt')
        .between(1700000000 + i * 3000, 1700000000 + i * 3000 + 60000)
        .findIds(),
  );

  await bench(
    '(rare AND range) OR (equals AND narrow range)',
    200,
    (i) => db
        .query()
        .where('status')
        .equals('banned')
        .where('amount')
        .lessThan(5000.0 + i)
        .or()
        .where('city')
        .equals(cities[i % 5])
        .where('createdAt')
        .between(1700000000 + i * 3000, 1700000000 + i * 3000 + 60000)
        .findIds(),
  );

  await bench(
    'isIn AND narrow range',
    200,
    (i) => db
        .query()
        .where('city')
        .isIn(['London', 'Paris', cities[i % 5]])
        .where('age')
        .between(40, 41 + i / 1000)
        .findIds(),
  );

  await db.close();
}
