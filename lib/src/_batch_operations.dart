part of 'fastdb.dart';

/// Manages Batch and Transaction operations for FastDB.
class _BatchOperations {
  final FastDB _db;

  _BatchOperations(this._db);

  /// Executes bulk insert of multiple documents with memory-efficient chunking.
  Future<List<int>> insertAllImpl(List<dynamic> docs) async {
    if (docs.isEmpty) return [];

    // Chunk size: 5000 docs per block to limit RAM peak
    const chunkSize = 5000;
    final inTx = _db._inTransaction;

    if (!inTx) {
      _db._enableWriteBehind();
      // Checkpoint pre-existing dirty pages BEFORE the batch (and its WAL tx):
      // the failure path discards dirty pages, which must contain ONLY batch
      // writes, never earlier committed state.
      await _db._pageManager.flushDirty();
      _db._batchMode = true;
    }
    _db._batchEntries.clear();

    final savedNextId = _db._nextId;
    final savedDataOffset = _db._dataOffset;
    final ids = List<int>.generate(docs.length, (i) => _db._nextId++);

    // Save B-Tree state so a failed batch can be rolled back in memory too
    // (the WAL rollback only discards the on-disk writes).
    final savedRoot = _db._primaryIndex.rootPage;
    // bulkLoad() frees the replaced tree's pages — on rollback that tree is
    // live again, so its pages must leave the free list.
    final savedFreeList = _db._pageManager.snapshotFreeList();

    bool walStarted = false;
    bool secondaryMutated = false;

    try {
      if (!inTx && _db._wal != null) {
        await _db._wal!.beginTransaction();
        walStarted = true;
      }

      final targetStorage = _db.dataStorage ?? _db.storage;

      // Process in chunks to keep memory usage low
      for (int i = 0; i < docs.length; i += chunkSize) {
        final end = (i + chunkSize < docs.length) ? i + chunkSize : docs.length;

        // 1. Serialize the chunk's documents back to back and write them
        //    with ONE call (was one write per document — every storage pays
        //    per-call overhead, and EncryptedStorageStrategy re-sealed each
        //    shared sector once per document).
        final chunkStart = _db._dataOffset;
        final buffer = BytesBuilder(copy: false);
        for (int j = i; j < end; j++) {
          final data = _db._serialize(docs[j], id: ids[j]);
          _db._batchEntries.add(MapEntry(ids[j], _db._dataOffset));
          _db._dataOffset += data.length;
          buffer.add(data);
        }
        final chunkBytes = buffer.takeBytes();
        if (!targetStorage.writeSync(chunkStart, chunkBytes)) {
          await targetStorage.write(chunkStart, chunkBytes);
        }

        // 2. Load chunk into primary index
        await _db._primaryIndex.bulkLoad(_db._batchEntries);
        _db._batchEntries.clear();

        // 3. Index chunk into secondary indexes — batched (see
        // indexDocumentsBatch: one add() per document is O(n) per call for
        // SortedIndex, making a large chunk O(n^2) in its own size).
        final chunkDocs = <MapEntry<int, Map<String, dynamic>>>[];
        for (int j = i; j < end; j++) {
          if (docs[j] is Map) {
            chunkDocs.add(MapEntry(ids[j], Map<String, dynamic>.from(docs[j])));
          }
        }
        if (chunkDocs.isNotEmpty) {
          _db._indexMgr.indexDocumentsBatch(chunkDocs);
          secondaryMutated = true;
        }

        // 4. Checkpoint header to ensure _nextId recovery works if crash occurs
        // This is crucial for Duplicate ID prevention.
        if (!inTx) {
          await _db._saveHeader();
        }

        // 5. Update _dataOffset to account for any B-Tree pages allocated during bulkLoad
        await _db._syncDataOffset(0);

        // Yield to event loop to prevent blocking and allow GC
        if (_runningOnWeb && !inTx) {
          await targetStorage.flush();
          if (_db.dataStorage != null) await _db.storage.flush();
        }
        await Future.delayed(Duration.zero);
      }

      _db._queryCache.clear();
      _db._adjustLiveCount(docs.length);

      if (!inTx) {
        final wal = _db._wal;
        _db._batchMode = false;
        await _db._pageManager.flushDirty();
        await _db._saveIndexes();
        await _db._saveHeader();
        await _db.dataStorage?.flush();
        await _db.storage.flush();
        _db._disableWriteBehind();

        if (walStarted) await wal!.commit();

        await _db._syncDataOffset(0);

        // Notify watchers ONCE at the end of the entire batch
        _db._notifyWatchersBatch();
      }
    } catch (e) {
      _db._batchEntries.clear();
      if (!inTx) {
        _db._batchMode = false;
        _db._disableWriteBehind();
        // Roll back in-memory state: discard dirty pages from the failed batch
        // (they would bypass the WAL rollback on the next flushDirty) and
        // restore the B-Tree root so stale nodes are not reachable.
        _db._pageManager.clearDirtyPages();
        _db._pageManager.clearLruCache();
        _db._primaryIndex.rootPage = savedRoot;
        _db._pageManager.restoreFreeList(savedFreeList);
        _db._primaryIndex.clearNodeCache();
        _db._nextId = savedNextId;
        _db._dataOffset = savedDataOffset;
        _db._queryCache.clear();
        if (walStarted) {
          await _db._wal!.rollback();
          await _db._reloadEncryptedWrappers();
        }
        if (secondaryMutated && _db._secondaryIndexes.isNotEmpty) {
          await _db._indexMgr.rebuildSecondaryIndexes();
        }
      }
      rethrow;
    }
    return ids;
  }
}
