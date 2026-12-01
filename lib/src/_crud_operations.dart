part of 'fastdb.dart';

/// Manages Create, Read, Update, Delete operations for FastDB.
class _CrudOperations {
  final FastDB _db;

  _CrudOperations(this._db);

  Future<int> insertImpl(dynamic doc) async {
    final wal = _db._wal;
    final hasWal = !_db._inTransaction && !_db._batchMode && wal != null;
    final savedNextId = _db._nextId;
    final id = _db._nextId;
    // Serialize BEFORE mutating any state or opening WAL so serialization
    // failures leave DB state untouched.
    final data = _db._serialize(doc, id: id);

    final savedRoot = _db._primaryIndex.rootPage;
    final savedDataOffset = _db._dataOffset;
    final savedFreeList = hasWal ? _db._pageManager.snapshotFreeList() : null;

    _db._nextId = id + 1;
    if (hasWal) await wal.beginTransaction();

    try {
      final targetStorage = _db.dataStorage ?? _db.storage;
      final offset = _db._dataOffset;

      if (!targetStorage.writeSync(offset, data)) {
        await targetStorage.write(offset, data);
      }

      // Straight into the B-Tree, also in batch/transaction mode (dirty
      // pages under write-behind — cheap, and discarded on rollback).
      await _db._primaryIndex.insert(id, offset);
      await _db._syncDataOffset(data.length);

      if (!_db._batchMode) {
        await _db._saveHeader();
        if (!hasWal && targetStorage.needsExplicitFlush) {
          await targetStorage.flush();
          if (_db.dataStorage != null) await _db.storage.flush();
        }
      }

      if (hasWal) await wal.commit();
      if (doc is Map) _db._indexDocument(id, Map<String, dynamic>.from(doc));
      _db._queryCache.clear();
      if (!_db._batchMode) _db._notifyWatchers(doc);
      _db._adjustLiveCount(1);
      return id;
    } catch (e) {
      if (hasWal) {
        _db._nextId = savedNextId;
        _db._primaryIndex.rootPage = savedRoot;
        _db._dataOffset = savedDataOffset;
        await wal.rollback();
        await _db._reloadEncryptedWrappers();
        _db._pageManager.clearDirtyPages();
        _db._pageManager.clearLruCache();
        if (savedFreeList != null) _db._pageManager.restoreFreeList(savedFreeList);
        _db._primaryIndex.clearNodeCache();
        _db._queryCache.clear();
      }
      rethrow;
    }
  }

  /// Encapsulates the logic for put() with manual key.
  Future<void> putImpl(int id, dynamic value) async {
    // ids <= 0 would be persisted but NEVER reachable by queries;
    // ids > 0x7FFFFFFE overflow 32-bit B-Tree keys and _nextId header field.
    if (id < 1 || id > 0x7FFFFFFE) {
      throw RangeError.range(
        id,
        1,
        0x7FFFFFFE,
        'id',
        'FastDB ids must be between 1 and 2147483646 (0x7FFFFFFE)',
      );
    }
    // Serialize BEFORE mutating any state or opening WAL.
    final data = _db._serialize(value, id: id);

    final oldOffset = await _db._primaryIndex.search(id);
    final existed = oldOffset != null;
    final existing = existed ? await _db._readAt(oldOffset) : null;

    final wal = _db._wal;
    final hasWal = !_db._inTransaction && !_db._batchMode && wal != null;
    final savedNextId = _db._nextId;
    final savedRoot = _db._primaryIndex.rootPage;
    final savedDataOffset = _db._dataOffset;
    final savedDeletedCount = _db._deletedCount;
    final savedFreeList = hasWal ? _db._pageManager.snapshotFreeList() : null;

    if (hasWal) await wal.beginTransaction();

    try {
      if (existed) _db._deletedCount++;

      final targetStorage = _db.dataStorage ?? _db.storage;
      final offset = _db._dataOffset;
      if (!targetStorage.writeSync(offset, data)) {
        await targetStorage.write(offset, data);
      }
      await _db._primaryIndex.insert(id, offset);
      await _db._syncDataOffset(data.length);
      if (id >= _db._nextId) _db._nextId = id + 1;
      if (!_db._batchMode) {
        await _db._saveHeader();
        if (!hasWal && _db.storage.needsExplicitFlush) {
          await targetStorage.flush();
          if (_db.dataStorage != null) await _db.storage.flush();
        }
      }
      if (hasWal) await wal.commit();

      if (existed) {
        if (existing is Map) {
          _db._removeDocument(id, Map<String, dynamic>.from(existing));
        } else {
          for (final idx in _db._secondaryIndexes.values) {
            idx.removeById(id);
          }
        }
      }
      if (value is Map) _db._indexDocument(id, Map<String, dynamic>.from(value));
      _db._queryCache.clear();
      if (!_db._batchMode) {
        if (existed && existing is Map) _db._notifyWatchers(existing);
        _db._notifyWatchers(value);
      }
      if (!existed) _db._adjustLiveCount(1);
    } catch (e) {
      if (hasWal) {
        _db._nextId = savedNextId;
        _db._primaryIndex.rootPage = savedRoot;
        _db._dataOffset = savedDataOffset;
        _db._deletedCount = savedDeletedCount;
        await wal.rollback();
        await _db._reloadEncryptedWrappers();
        _db._pageManager.clearDirtyPages();
        _db._pageManager.clearLruCache();
        if (savedFreeList != null) _db._pageManager.restoreFreeList(savedFreeList);
        _db._primaryIndex.clearNodeCache();
        _db._queryCache.clear();
      }
      rethrow;
    }
  }

  /// Encapsulates the logic for update() with field merging.
  Future<bool> updateImpl(int id, Map<String, dynamic> fields) async {
    final existing = await _db._findById(id);
    if (existing == null) return false;
    if (existing is! Map) {
      throw UnsupportedError(
          'update() requires a Map document. TypeAdapter objects must be '
          'replaced via put() or insert().');
    }
    final oldOffset = await _db._primaryIndex.search(id);
    final merged = Map<String, dynamic>.from(existing as Map<String, dynamic>)..addAll(fields);
    // Serialize BEFORE mutating any state or opening WAL.
    final data = _db._serialize(merged, id: id);

    final wal = _db._wal;
    final hasWal = !_db._inTransaction && !_db._batchMode && wal != null;
    final savedRoot = _db._primaryIndex.rootPage;
    final savedDataOffset = _db._dataOffset;
    final savedDeletedCount = _db._deletedCount;
    final savedFreeList = hasWal ? _db._pageManager.snapshotFreeList() : null;

    if (hasWal) await wal.beginTransaction();
    try {
      if (oldOffset != null) _db._deletedCount++;

      final targetStorage = _db.dataStorage ?? _db.storage;
      final offset = _db._dataOffset;

      if (!targetStorage.writeSync(offset, data)) {
        await targetStorage.write(offset, data);
      }

      await _db._primaryIndex.insert(id, offset);
      await _db._syncDataOffset(data.length);

      if (!_db._batchMode) {
        await _db._saveHeader();
        if (!hasWal && targetStorage.needsExplicitFlush) {
          await targetStorage.flush();
          if (_db.dataStorage != null) await _db.storage.flush();
        }
      }
      if (hasWal) await wal.commit();

      _db._removeDocument(id, Map<String, dynamic>.from(existing));
      _db._indexDocument(id, Map<String, dynamic>.from(merged));
      _db._queryCache.clear();
      if (!_db._batchMode) _db._notifyWatchers(merged);
      return true;
    } catch (e) {
      if (hasWal) {
        _db._primaryIndex.rootPage = savedRoot;
        _db._dataOffset = savedDataOffset;
        _db._deletedCount = savedDeletedCount;
        await wal.rollback();
        await _db._reloadEncryptedWrappers();
        _db._pageManager.clearDirtyPages();
        _db._pageManager.clearLruCache();
        if (savedFreeList != null) _db._pageManager.restoreFreeList(savedFreeList);
        _db._primaryIndex.clearNodeCache();
        _db._queryCache.clear();
      }
      rethrow;
    }
  }

  /// Encapsulates the logic for delete() operations.
  Future<bool> deleteImpl(int id) async {
    final offset = await _db._primaryIndex.search(id);
    if (offset == null) return false;
    if (_db.dataStorage == null && offset < PageManager.pageSize) return false;
    final doc = await _db._readAt(offset);

    final wal = _db._wal;
    final hasWal = !_db._inTransaction && !_db._batchMode && wal != null;
    final savedRoot = _db._primaryIndex.rootPage;
    final savedDataOffset = _db._dataOffset;
    final savedDeletedCount = _db._deletedCount;
    final savedFreeList = hasWal ? _db._pageManager.snapshotFreeList() : null;

    if (hasWal) await wal.beginTransaction();
    try {
      await _db._primaryIndex.delete(id);
      await _db._syncDataOffset(0);
      _db._deletedCount++;
      if (!_db._batchMode) {
        await _db._saveHeader();
        final targetStorage = _db.dataStorage ?? _db.storage;
        if (!hasWal && targetStorage.needsExplicitFlush) {
          await targetStorage.flush();
          if (_db.dataStorage != null) await _db.storage.flush();
        }
      }
      if (hasWal) await wal.commit();

      if (doc is Map) {
        _db._removeDocument(id, Map<String, dynamic>.from(doc));
      } else {
        for (final idx in _db._secondaryIndexes.values) {
          idx.removeById(id);
        }
      }
      _db._queryCache.clear();
      if (!_db._batchMode) _db._notifyWatchers(doc);
      _db._adjustLiveCount(-1);
      if (_db._autoCompactThreshold > 0 && !_db._inTransaction && !_db._batchMode) {
        await _db._maybeAutoCompact();
      }
      return true;
    } catch (e) {
      if (hasWal) {
        _db._primaryIndex.rootPage = savedRoot;
        _db._dataOffset = savedDataOffset;
        _db._deletedCount = savedDeletedCount;
        await wal.rollback();
        await _db._reloadEncryptedWrappers();
        _db._pageManager.clearDirtyPages();
        _db._pageManager.clearLruCache();
        if (savedFreeList != null) _db._pageManager.restoreFreeList(savedFreeList);
        _db._primaryIndex.clearNodeCache();
        _db._queryCache.clear();
      }
      rethrow;
    }
  }

  Future<int> upsertImpl(int id, Map<String, dynamic> fields) async {
    final existing = await _db._findById(id);
    if (existing != null) {
      await updateImpl(id, fields);
      return id;
    } else {
      // Honor the manual id: put() writes with the given key (and bumps
      // _nextId), unlike insert() which always auto-increments.
      final doc = Map<String, dynamic>.from(fields)..['ffdbID'] = id;
      await putImpl(id, doc);
      return id;
    }
  }

  Future<int> upsertWhereImpl(
    String uniqueField,
    dynamic value,
    Map<String, dynamic> fields,
  ) async {
    final q = QueryBuilder(_db._secondaryIndexes, _db._findById, _db._rangeSearch, _db.watch, _db._queryCache)
        .where(uniqueField)
        .equals(value);
    final ids = await q.findIds();
    if (ids.isNotEmpty) {
      final id = ids.first;
      await updateImpl(id, fields);
      return id;
    } else {
      final doc = Map<String, dynamic>.from(fields);
      doc[uniqueField] = value;
      return insertImpl(doc);
    }
  }
}
