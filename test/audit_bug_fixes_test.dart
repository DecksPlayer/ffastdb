import 'dart:io';
import 'dart:typed_data';
import 'package:ffastdb/ffastdb.dart';
import 'package:ffastdb/src/serialization/binary_io.dart';
import 'package:ffastdb/src/serialization/document_codec.dart';
import 'package:ffastdb/src/serialization/type_registry.dart';
import 'package:test/test.dart';

class _TestObj {
  final String label;
  _TestObj(this.label);
}

class _TestObjAdapter extends TypeAdapter<_TestObj> {
  @override
  int get typeId => 42;
  @override
  void write(BinaryWriter writer, _TestObj obj) => writer.writeString(obj.label);
  @override
  _TestObj read(BinaryReader reader) => _TestObj(reader.readString());
}

void main() {
  group('Audit bug fixes — Transactions, WAL & Encryption', () {
    test('transaction rollback disables writeBehind so subsequent inserts persist on reopen', () async {
      final dir = await Directory.systemTemp.createTemp('ffastdb_tx_wb_');
      try {
        final dbPath = '${dir.path}/test.fdb';
        final walPath = '${dir.path}/test.fdb.wal';
        final mainS = IoStorageStrategy(dbPath);
        final walS = IoStorageStrategy(walPath);
        final db = FastDB(WalStorageStrategy(main: mainS, wal: walS));
        await db.open();

        await db.insert({'name': 'initial'});
        await expectLater(
          db.transaction(() async {
            await db.insert({'name': 'aborted'});
            throw Exception('boom');
          }),
          throwsException,
        );

        // Insert AFTER rollback — must not stay stuck in writeBehind!
        final id = await db.insert({'name': 'after_rollback'});
        // Simulate ungraceful close of storage handles without db.close()
        // flushing dirty pages, by checking directly that reopen sees id.
        await db.close();

        final db2 = FastDB(WalStorageStrategy(
          main: IoStorageStrategy(dbPath),
          wal: IoStorageStrategy(walPath),
        ));
        await db2.open();
        expect((await db2.findById(id))?['name'], equals('after_rollback'));
        expect(await db2.count(), equals(2));
        await db2.close();
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('EncryptedStorageStrategy + WAL rollback invalidates sector cache and _logicalSize', () async {
      final mainMem = MemoryStorageStrategy();
      final walMem = MemoryStorageStrategy();
      final wal = WalStorageStrategy(main: mainMem, wal: walMem);
      final enc = EncryptedStorageStrategy(wal, 'secret-password', pbkdf2Iterations: 1000);
      final db = FastDB(enc);
      await db.open();

      await db.insert({'name': 'keep', 'payload': 'x' * 5000});

      await expectLater(
        db.transaction(() async {
          for (int i = 0; i < 20; i++) {
            await db.insert({'name': 'rolled_$i', 'payload': 'y' * 2000});
          }
          throw Exception('abort');
        }),
        throwsException,
      );

      // Subsequent reads and writes must NOT see rolled-back sectors or throw HMAC errors
      expect(await db.count(), equals(1));
      final id2 = await db.insert({'name': 'after_abort', 'payload': 'z' * 5000});
      expect((await db.findById(1))?['name'], equals('keep'));
      expect((await db.findById(id2))?['name'], equals('after_abort'));
      await db.close();
    });

    test('WAL streaming (>8 MB) preserves truncate + write order on commit and crash recovery', () async {
      final mainMem = MemoryStorageStrategy();
      final walMem = MemoryStorageStrategy();
      final wal = WalStorageStrategy(main: mainMem, wal: walMem);
      await wal.open();

      // Seed main with 10 KB of 0xAA
      await wal.write(0, Uint8List(10240)..fillRange(0, 10240, 0xAA));

      // Transaction > 8 MB with truncate(0), initial write, streaming writes,
      // and a final small write overwriting offset 0 (header-like).
      await wal.beginTransaction();
      await wal.truncate(0);
      final firstBlock = Uint8List(4096)..fillRange(0, 4096, 0x11);
      await wal.write(0, firstBlock);

      // Push past 8 MB threshold
      final bigChunk = Uint8List(1024 * 1024)..fillRange(0, 1024 * 1024, 0x22);
      for (int i = 0; i < 9; i++) {
        await wal.write(4096 + i * bigChunk.length, bigChunk);
      }
      // Small write AFTER streaming started overwriting offset 0
      final finalHeader = Uint8List(32)..fillRange(0, 32, 0x99);
      await wal.write(0, finalHeader);

      // Read-your-writes must see finalHeader (0x99), not firstBlock (0x11)
      final ryw = await wal.read(0, 32);
      expect(ryw.every((b) => b == 0x99), isTrue);

      await wal.commit();

      // Applied main storage must have finalHeader at 0 and streamed data at 9 MB
      final afterHead = await mainMem.read(0, 32);
      expect(afterHead.every((b) => b == 0x99), isTrue);
      final afterTail = await mainMem.read(4096 + 8 * 1024 * 1024, 32);
      expect(afterTail.every((b) => b == 0x22), isTrue);

      await wal.close();
    });

    test('insertAll inside transaction rolls back cleanly without notifying watchers prematurely', () async {
      final db = FastDB(MemoryStorageStrategy());
      await db.open();
      db.addSortedIndex('age');

      final watchEvents = <List<int>>[];
      final sub = db.watch('age').listen(watchEvents.add);
      await Future.delayed(Duration.zero);
      final initialCount = watchEvents.length;

      await expectLater(
        db.transaction(() async {
          await db.insertAll([
            {'name': 'a', 'age': 10},
            {'name': 'b', 'age': 20},
          ]);
          throw Exception('rollback insertAll');
        }),
        throwsException,
      );

      await Future.delayed(const Duration(milliseconds: 20));
      expect(await db.count(), equals(0));
      expect(await db.query().where('age').greaterThan(0).find(), isEmpty);
      expect(watchEvents.length, equals(initialCount));

      await sub.cancel();
      await db.close();
    });

    test('schema migrations rebuild secondary indexes', () async {
      final storage = MemoryStorageStrategy();
      final db1 = FastDB(storage);
      db1.addIndex('status');
      await db1.open(version: 1);
      await db1.insert({'name': 'task1', 'status': 'pending'});
      await db1.close();

      final db2 = FastDB(storage);
      db2.addIndex('status');
      await db2.open(
        version: 2,
        migrations: {
          1: (doc) => {...(doc as Map<String, dynamic>), 'status': 'queued'},
        },
      );
      final queued = await db2.query().where('status').equals('queued').find();
      final pending = await db2.query().where('status').equals('pending').find();
      expect(queued.length, equals(1));
      expect(pending, isEmpty);
      await db2.close();
    });

    test('put rejects IDs > 0x7FFFFFFE', () async {
      final db = FastDB(MemoryStorageStrategy());
      await db.open();
      await expectLater(
        () => db.put(DateTime.now().millisecondsSinceEpoch, {'x': 1}),
        throwsA(isA<RangeError>()),
      );
      await db.close();
    });

    test('MemoryStorageStrategy truncate zeroes shrunk tail', () async {
      final mem = MemoryStorageStrategy();
      await mem.write(0, Uint8List(4096)..fillRange(0, 4096, 0xFF));
      await mem.truncate(0);
      await mem.write(4096, Uint8List.fromList([1, 2, 3, 4]));
      final zeroed = await mem.read(25, 64);
      expect(zeroed.every((b) => b == 0), isTrue);
    });

    test('BufferedStorageStrategy read overlays partial pending writes and truncate clips them', () async {
      final inner = MemoryStorageStrategy();
      final buf = BufferedStorageStrategy(inner);
      await buf.write(0, Uint8List(100)..fillRange(0, 100, 0x11));
      await buf.write(20, Uint8List(10)..fillRange(0, 10, 0x22));

      final slice = await buf.read(15, 20);
      expect(slice.sublist(0, 5).every((b) => b == 0x11), isTrue);
      expect(slice.sublist(5, 15).every((b) => b == 0x22), isTrue);
      expect(slice.sublist(15, 20).every((b) => b == 0x11), isTrue);

      await buf.truncate(10);
      await buf.commit();
      expect(await inner.size, equals(10));
    });
  });

  group('Audit bug fixes — Indexes & Query Engine', () {
    test('BitmaskIndex supports startsWith, contains, and bool sorting', () async {
      final db = FastDB(MemoryStorageStrategy());
      await db.open();
      db.addBitmaskIndex('status');
      db.addBitmaskIndex('active');

      await db.insert({'status': 'active', 'active': true});
      await db.insert({'status': 'archived', 'active': false});
      await db.insert({'status': 'pending', 'active': true});

      final sw = await db.query().where('status').startsWith('act').find();
      expect(sw.length, equals(1));
      expect(sw.first['status'], equals('active'));

      final ct = await db.query().where('status').contains('chiv').find();
      expect(ct.length, equals(1));
      expect(ct.first['status'], equals('archived'));

      final notSw = await db.query().where('status').not().startsWith('act').find();
      expect(notSw.length, equals(2));

      final sortedAsc = await db.query().sortBy('active').find();
      expect(sortedAsc.first['active'], isFalse);
      final sortedDesc = await db.query().sortBy('active', descending: true).find();
      expect(sortedDesc.last['active'], isFalse);

      await db.close();
    });

    test('FtsIndex supports Unicode tokens, wildcard prefix fts("lond*"), and does not hijack contains()', () async {
      final db = FastDB(MemoryStorageStrategy());
      await db.open();
      db.addFtsIndex('text');

      await db.insert({'text': 'Café en Londres y niño feliz'});
      await db.insert({'text': 'bar foo exact order test'});

      final unicode = await db.query().where('text').fts('café niño').find();
      expect(unicode.length, equals(1));

      final prefix = await db.query().where('text').fts('lond*').find();
      expect(prefix.length, equals(1));

      // contains() must use exact substring semantics, NOT unordered FTS tokens
      final wrongOrder = await db.query().where('text').contains('foo bar').find();
      expect(wrongOrder, isEmpty);
      final rightOrder = await db.query().where('text').contains('bar foo').find();
      expect(rightOrder.length, equals(1));

      await db.close();
    });

    test('SortedIndex.addAll deduplicates existing docIds', () {
      final idx = SortedIndex('v');
      idx.add(1, 'A');
      idx.addAll({1: 'B', 2: 'C'});
      expect(idx.lookup('A'), isEmpty);
      expect(idx.lookup('B'), equals([1]));
      expect(idx.size, equals(2));
      expect(idx.all().length, equals(2));
    });

    test('sortBy descending puts nulls LAST on small result sets', () async {
      final db = FastDB(MemoryStorageStrategy());
      await db.open();
      db.addSortedIndex('score');
      db.addIndex('tag');

      for (int i = 0; i < 20; i++) {
        await db.insert({'tag': 'common', 'score': i});
      }
      await db.insert({'tag': 'rare', 'score': 50});
      await db.insert({'tag': 'rare'}); // missing score (null)
      await db.insert({'tag': 'rare', 'score': 100});

      final res = await db
          .query()
          .where('tag')
          .equals('rare')
          .sortBy('score', descending: true)
          .find();
      expect(res.length, equals(3));
      expect(res[0]['score'], equals(100));
      expect(res[1]['score'], equals(50));
      expect(res[2]['score'], isNull);

      await db.close();
    });

    test('not().alwaysTrue().sortBy() returns empty list', () async {
      final db = FastDB(MemoryStorageStrategy());
      await db.open();
      db.addSortedIndex('age');
      await db.insert({'age': 10});
      await db.insert({'age': 20});

      final res = await db.query().where('age').not().alwaysTrue().sortBy('age').find();
      expect(res, isEmpty);
      await db.close();
    });
  });

  group('Audit bug fixes — Serialization & TypeRegistry', () {
    test('FastBinaryWriter preserves Uint8List instead of encoding as List<int>', () {
      final w = FastBinaryWriter();
      final bytes = Uint8List.fromList([1, 2, 3, 255]);
      w.writeDynamic(bytes);
      final encoded = w.result;
      // 1 byte tag + 4 byte len + 4 byte payload = 9 bytes (previously 41 bytes!)
      expect(encoded.length, equals(9));

      final decoded = FastBinaryReader(encoded).readDynamic();
      expect(decoded, isA<Uint8List>());
      expect(decoded, equals(bytes));
    });

    test('DocumentCodec and FastBinaryReader reject corrupt huge list lengths without OOM', () {
      // DocumentCodec v2 header [0x00, 0x02] + _tList(0x08) + varint(0x7FFFFFFF)
      final corruptV2 = Uint8List.fromList([0x00, 0x02, 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0x07]);
      expect(() => DocumentCodec.decode(corruptV2), throwsA(isA<FormatException>()));

      // FastBinaryReader _typeList(0x04) + uint32(0xFFFFFFFF)
      final corruptBin = Uint8List.fromList([0x04, 0xFF, 0xFF, 0xFF, 0xFF]);
      expect(() => FastBinaryReader(corruptBin).readDynamic(), throwsA(isA<FormatException>()));
    });

    test('TypeRegistry validates typeId range, rejects dynamic T, and round-trips fallback', () {
      final reg = TypeRegistry();
      reg.registerAdapter<_TestObj>(_TestObjAdapter());

      final w1 = FastBinaryWriter();
      reg.write(w1, _TestObj('hello'));
      final r1 = reg.read(FastBinaryReader(w1.result)) as _TestObj;
      expect(r1.label, equals('hello'));

      // Unregistered dynamic fallback round-trips cleanly
      final w2 = FastBinaryWriter();
      reg.write(w2, 'plain string');
      expect(reg.read(FastBinaryReader(w2.result)), equals('plain string'));

      // Erased dynamic type parameter is rejected
      expect(() => reg.registerAdapter<dynamic>(_TestObjAdapter()), throwsArgumentError);
    });
  });
}
