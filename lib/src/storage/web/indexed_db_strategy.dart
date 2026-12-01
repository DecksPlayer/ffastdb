import 'dart:async';
import 'dart:collection';
import 'dart:js_interop';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:web/web.dart' as web;
import '../storage_strategy.dart';

/// [StorageStrategy] for Web that uses `IndexedDB` for persistence.
///
/// Data is stored as fixed-size **chunks** (64 KB each). Chunks are loaded
/// **lazily** from IndexedDB on first access rather than all at once at
/// [open] time, keeping RAM usage proportional to the *working set* rather
/// than the full database size.
///
/// A bounded LRU cache of at most [_maxCachedChunks] chunks (2048 × 64 KB =
/// up to 128 MB) is maintained in RAM. Clean chunks are evicted when the cache is
/// full; dirty (not-yet-flushed) chunks are never evicted.
///
/// ## Format in IndexedDB (objectStore `"ffastdb_store"`)
///   - `<name>_meta`  → usedSize (JSUint8Array, 4 bytes LE)
///   - `<name>_c<i>`  → chunk *i* (JSUint8Array, up to [_chunkSize] bytes)
///
/// ## Backward compatibility
/// If the legacy single-key format (`<name>_buffer`) is detected on [open],
/// the bytes are loaded into the chunk cache and migrated to the chunked
/// format on the next [flush].
class IndexedDbStorageStrategy implements StorageStrategy {
  /// Chunk size in bytes — 64 KB gives good granularity vs. IDB overhead.
  static const int _chunkSize = 65536;

  /// Maximum number of chunks kept in the in-memory LRU cache:
  /// 2048 × 64 KB = up to 128 MB of RAM.
  static const int _maxCachedChunks = 2048;

  final String _dbName;
  final String _storeName = 'ffastdb_store';
  final String _dataKey;

  web.IDBDatabase? _database;

  // ── Sparse chunk cache ───────────────────────────────────────────────────
  // Only chunks that have been accessed (read or written) since open() are
  // held in RAM. The map is bounded by _maxCachedChunks via LRU eviction.
  // Insertion order doubles as LRU order: front = oldest, back = most
  // recently used (a touch removes and re-inserts the key — O(1); the old
  // separate List paid an O(n) List.remove() per touch, n up to 2048).
  final LinkedHashMap<int, Uint8List> _chunks = LinkedHashMap();

  int _usedSize = 0;

  /// Chunk indices modified since the last [flush].
  /// Dirty chunks are never evicted from [_chunks] until after flush commits.
  final Set<int> _dirtyChunks = {};

  /// Per-chunk write generation counter so [flush] never clears a dirty
  /// marker for a chunk that was modified again while a flush was in-flight.
  final Map<int, int> _chunkGen = {};
  int _genCounter = 0;

  /// True when [_usedSize] changed (e.g. via [truncate]) even if [_dirtyChunks]
  /// is empty, ensuring [flush] still updates `_meta` and deletes orphan chunks.
  bool _metaDirty = false;

  /// Number of chunk keys persisted in IndexedDB after the last flush.
  /// Used to delete orphan chunks after [truncate] / compact.
  int _persistedChunkCount = 0;

  /// `true` when the legacy single-key format was loaded and needs migration
  /// to the chunked format on the next [flush].
  bool _migrateLegacy = false;

  IndexedDbStorageStrategy(this._dbName) : _dataKey = _dbName;

  // ── Open ─────────────────────────────────────────────────────────────────

  @override
  Future<void> open() async {
    final completer = Completer<void>();
    final request = web.window.indexedDB.open(_dbName, 1);

    request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
      final db = request.result as web.IDBDatabase;
      db.createObjectStore(_storeName);
    }.toJS;

    request.onsuccess = (web.Event event) {
      _database = request.result as web.IDBDatabase;
      _loadMetadata().then((_) => completer.complete()).catchError((e) {
        // FAIL-CLOSED: a metadata load failure must not silently start fresh
        // because the next flush() would overwrite persisted data.
        completer.completeError(
            'IndexedDbStorageStrategy: failed to load metadata: $e');
      });
    }.toJS;

    request.onerror = (web.Event event) {
      completer.completeError('Failed to open IndexedDB');
    }.toJS;

    return completer.future;
  }

  /// Reads only the `_meta` key to learn [_usedSize] and [_persistedChunkCount].
  /// Chunk data is NOT loaded here — it is fetched lazily on first [read].
  Future<void> _loadMetadata() async {
    // 1. Chunked format: read metadata only.
    final meta = await _idbGet('${_dataKey}_meta');
    if (meta != null) {
      final metaBytes = (meta as JSUint8Array).toDart;
      if (metaBytes.length >= 4) {
        _usedSize = _readUint32(metaBytes, 0);
        _persistedChunkCount = _usedSize == 0
            ? 0
            : (_usedSize + _chunkSize - 1) ~/ _chunkSize;
      }
      return;
    }

    // 2. Legacy single-key format (`<name>_buffer`): load all bytes and split
    //    into chunks so the next flush() migrates to the chunked format.
    final legacy = await _idbGet('${_dataKey}_buffer');
    if (legacy != null) {
      final bytes = (legacy as JSUint8Array).toDart;
      _writeInternal(0, bytes); // populates _chunks and marks them dirty
      _migrateLegacy = true;
    }
  }

  // ── Read ─────────────────────────────────────────────────────────────────

  @override
  Future<Uint8List> read(int offset, int size) async {
    if (offset >= _usedSize) return Uint8List(size);

    // Fast path: every required chunk is already in the cache.
    final cached = readSync(offset, size);
    if (cached != null) return cached;

    // Slow path: load missing chunks from IndexedDB, then serve from cache.
    final end = min(offset + size, _usedSize);
    final firstChunk = offset ~/ _chunkSize;
    final lastChunk = (end - 1) ~/ _chunkSize;
    await _loadChunksFromIdb(firstChunk, lastChunk);

    return readSync(offset, size) ?? Uint8List(size);
  }

  // ── Write ────────────────────────────────────────────────────────────────

  /// Returns true if writing [data] at [offset] requires loading at least one
  /// existing persisted chunk from IndexedDB before modifying it (partial write
  /// to an unloaded/evicted chunk — otherwise `_getOrCreateChunk` would zero it).
  (int, int)? _missingPartialChunks(int offset, int length) {
    if (length == 0 || _persistedChunkCount == 0) return null;
    final firstChunk = offset ~/ _chunkSize;
    final lastChunk = (offset + length - 1) ~/ _chunkSize;
    int? minMissing;
    int? maxMissing;
    for (int ci = firstChunk; ci <= lastChunk && ci < _persistedChunkCount; ci++) {
      if (_chunks.containsKey(ci)) continue;
      final chunkStart = ci * _chunkSize;
      final chunkEnd = chunkStart + _chunkSize;
      final fullyOverwritten = offset <= chunkStart && (offset + length) >= chunkEnd;
      if (!fullyOverwritten) {
        minMissing ??= ci;
        maxMissing = ci;
      }
    }
    return minMissing != null ? (minMissing, maxMissing!) : null;
  }

  @override
  Future<void> write(int offset, Uint8List data) async {
    if (data.isEmpty) return;
    final missing = _missingPartialChunks(offset, data.length);
    if (missing != null && _database != null) {
      await _loadChunksFromIdb(missing.$1, missing.$2);
    }
    _writeInternal(offset, data);
  }

  /// Writes [data] starting at [offset], splitting across chunk boundaries.
  /// All affected chunks are allocated in [_chunks] and marked dirty.
  void _writeInternal(int offset, Uint8List data) {
    if (data.isEmpty) return;
    final required = offset + data.length;
    if (required > _usedSize) _usedSize = required;

    int remaining = data.length;
    int dataOff = 0;
    int cur = offset;

    while (remaining > 0) {
      final ci = cur ~/ _chunkSize;
      final chunkOff = cur % _chunkSize;
      final n = min(_chunkSize - chunkOff, remaining);

      final chunk = _getOrCreateChunk(ci);
      chunk.setRange(chunkOff, chunkOff + n, data, dataOff);
      _dirtyChunks.add(ci);
      _chunkGen[ci] = ++_genCounter;

      cur += n;
      dataOff += n;
      remaining -= n;
    }
  }

  // ── Flush ────────────────────────────────────────────────────────────────

  @override
  Future<void> flush() async {
    if (_database == null) return;
    if (_dirtyChunks.isEmpty && !_metaDirty && !_migrateLegacy) return;

    final completer = Completer<void>();
    final txn = _database!.transaction(_storeName.toJS, 'readwrite');
    final store = txn.objectStore(_storeName);

    // Snapshot dirty chunks and their write generation for this transaction.
    // Chunks modified while the IDB transaction is in-flight will have a newer
    // generation and will survive for the next flush.
    final snappedGens = <int, int>{
      for (final ci in _dirtyChunks) ci: _chunkGen[ci] ?? 0,
    };
    final snappedUsedSize = _usedSize;

    for (final ci in snappedGens.keys) {
      final chunk = _chunks[ci];
      if (chunk == null) continue;

      final start = ci * _chunkSize;
      if (start >= snappedUsedSize) continue;
      final end = min(start + _chunkSize, snappedUsedSize);

      // Write only the used portion of this chunk.
      final slice = (end - start) < chunk.length
          ? Uint8List.sublistView(chunk, 0, end - start)
          : chunk;
      store.put(slice.toJS as JSAny, '${_dataKey}_c$ci'.toJS);
    }

    // Delete orphan chunks beyond the current usedSize (after truncate/compact).
    final currentChunkCount =
        snappedUsedSize == 0 ? 0 : (snappedUsedSize + _chunkSize - 1) ~/ _chunkSize;
    for (int i = currentChunkCount; i < _persistedChunkCount; i++) {
      store.delete('${_dataKey}_c$i'.toJS);
    }

    // Persist metadata (usedSize as 4-byte LE).
    final metaBytes = Uint8List(4);
    _writeUint32(metaBytes, 0, snappedUsedSize);
    store.put(metaBytes.toJS as JSAny, '${_dataKey}_meta'.toJS);

    // Delete legacy key on first migration flush.
    if (_migrateLegacy) {
      store.delete('${_dataKey}_buffer'.toJS);
      _migrateLegacy = false;
    }

    txn.oncomplete = ((web.Event e) {
      for (final entry in snappedGens.entries) {
        if (_chunkGen[entry.key] == entry.value) {
          _dirtyChunks.remove(entry.key);
        }
      }
      if (_usedSize == snappedUsedSize) {
        _metaDirty = false;
      }
      _persistedChunkCount = currentChunkCount;
      if (!completer.isCompleted) completer.complete();
    }).toJS;
    txn.onerror = ((web.Event e) {
      if (!completer.isCompleted) {
        completer.completeError('Failed to flush chunks to IndexedDB');
      }
    }).toJS;
    txn.onabort = ((web.Event e) {
      if (!completer.isCompleted) {
        completer.completeError('IndexedDB flush transaction aborted');
      }
    }).toJS;

    return completer.future;
  }

  // ── Truncate ─────────────────────────────────────────────────────────────

  @override
  Future<void> truncate(int size) async {
    if (size < 0) size = 0;
    if (size >= _usedSize) return;
    _usedSize = size;
    _metaDirty = true;

    // Remove chunks entirely beyond the new size from both cache and dirty set.
    final maxChunk = size == 0 ? -1 : (size - 1) ~/ _chunkSize;
    _dirtyChunks.removeWhere((c) => c > maxChunk);
    final toEvict = _chunks.keys.where((c) => c > maxChunk).toList();
    for (final c in toEvict) {
      _chunks.remove(c);
      _chunkGen.remove(c);
    }
    // Zero any trailing bytes inside the last kept chunk so subsequent growth
    // cannot resurrect stale data.
    if (maxChunk >= 0 && size % _chunkSize != 0) {
      final last = _chunks[maxChunk];
      if (last != null) {
        last.fillRange(size % _chunkSize, _chunkSize, 0);
        _dirtyChunks.add(maxChunk);
        _chunkGen[maxChunk] = ++_genCounter;
      }
    }
    // Orphan chunk deletion in IndexedDB happens in flush().
  }

  @override
  Future<void> close() async {
    await flush();
    _database?.close();
    _database = null;
  }

  @override
  Future<int> get size async => _usedSize;

  // ── Synchronous fast paths ────────────────────────────────────────────────

  @override
  StorageStrategy? get innerStorage => null;

  @override
  int? get sizeSync => _usedSize;

  @override
  bool get needsExplicitFlush => true;

  @override
  bool writeSync(int offset, Uint8List data) {
    // If any target chunk is persisted in IDB, not cached in RAM, and only
    // partially overwritten, fall back to async write() so it loads first.
    if (_missingPartialChunks(offset, data.length) != null) return false;
    _writeInternal(offset, data);
    return true;
  }

  /// Returns data if every required chunk is in the cache, or `null` on a
  /// cache miss so FastDB can fall back to the async [read] path.
  @override
  Uint8List? readSync(int offset, int size) {
    if (offset >= _usedSize) return Uint8List(size);

    final end = min(offset + size, _usedSize);
    final result = Uint8List(size);
    int cur = offset;
    int resultOff = 0;

    while (cur < end) {
      final ci = cur ~/ _chunkSize;
      final chunkOff = cur % _chunkSize;
      final n = min(_chunkSize - chunkOff, end - cur);

      final chunk = _chunks[ci];
      if (chunk == null) return null; // Cache miss → caller uses async read()

      _touchLru(ci);
      result.setRange(resultOff, resultOff + n, chunk, chunkOff);
      cur += n;
      resultOff += n;
    }

    return result;
  }

  // ── LRU cache helpers ────────────────────────────────────────────────────

  /// Returns the chunk at [ci], allocating a zeroed one if absent.
  /// Marks it as most-recently-used and evicts stale clean chunks if needed.
  Uint8List _getOrCreateChunk(int ci) {
    var chunk = _chunks[ci];
    if (chunk == null) {
      chunk = Uint8List(_chunkSize);
      _chunks[ci] = chunk;
    }
    _touchLru(ci);
    return chunk;
  }

  /// Marks [ci] as most recently used and evicts
  /// the oldest clean chunk(s) when the cache exceeds [_maxCachedChunks].
  void _touchLru(int ci) {
    final chunk = _chunks.remove(ci);
    if (chunk != null) _chunks[ci] = chunk;
    _evictCleanChunks();
  }

  /// Evicts the oldest clean (non-dirty) chunks until [_chunks] fits within
  /// [_maxCachedChunks]. Dirty chunks are skipped — they must stay in RAM
  /// until [flush] persists them.
  void _evictCleanChunks() {
    var excess = _chunks.length - _maxCachedChunks;
    if (excess <= 0) return;
    final victims = <int>[];
    for (final ci in _chunks.keys) {
      if (excess == 0) break;
      if (!_dirtyChunks.contains(ci)) {
        victims.add(ci);
        excess--;
      }
    }
    victims.forEach(_chunks.remove);
  }

  // ── IDB helpers ──────────────────────────────────────────────────────────

  /// Fetches chunks [firstChunk]..[lastChunk] (inclusive) that are not
  /// already in [_chunks] using a single readonly IDB transaction, then
  /// adds them to the cache and runs one eviction pass.
  Future<void> _loadChunksFromIdb(int firstChunk, int lastChunk) async {
    final toLoad = <int>[
      for (int i = firstChunk; i <= lastChunk; i++)
        if (!_chunks.containsKey(i)) i,
    ];
    if (toLoad.isEmpty) return;

    final completer = Completer<void>();
    final txn = _database!.transaction(_storeName.toJS, 'readonly');
    final store = txn.objectStore(_storeName);

    for (final idx in toLoad) {
      final req = store.get('${_dataKey}_c$idx'.toJS);
      req.onsuccess = ((web.Event e) {
        // Do not clobber a chunk that was written concurrently while this
        // readonly IDB fetch was in-flight.
        if (_chunks.containsKey(idx)) return;
        final r = req.result;
        final chunk = Uint8List(_chunkSize);
        if (r != null) {
          final bytes = (r as JSUint8Array).toDart;
          chunk.setRange(0, bytes.length, bytes);
        }
        // Add as most recently used, without triggering eviction yet — all
        // loaded chunks must survive until the transaction completes.
        _chunks[idx] = chunk;
      }).toJS;
    }

    txn.oncomplete = ((web.Event e) {
      // Single eviction pass after all chunks are loaded.
      _evictCleanChunks();
      if (!completer.isCompleted) completer.complete();
    }).toJS;
    txn.onerror = ((web.Event e) {
      if (!completer.isCompleted) {
        completer.completeError(
            StateError('IndexedDbStorageStrategy: failed to load chunks $toLoad'));
      }
    }).toJS;
    txn.onabort = ((web.Event e) {
      if (!completer.isCompleted) {
        completer.completeError(
            StateError('IndexedDbStorageStrategy: aborted loading chunks $toLoad'));
      }
    }).toJS;

    return completer.future;
  }

  /// Reads a single value from IndexedDB by [key].
  Future<JSAny?> _idbGet(String key) {
    final completer = Completer<JSAny?>();
    final txn = _database!.transaction(_storeName.toJS, 'readonly');
    final store = txn.objectStore(_storeName);
    final req = store.get(key.toJS);
    req.onsuccess = ((web.Event e) => completer.complete(req.result)).toJS;
    req.onerror = ((web.Event e) => completer.complete(null)).toJS;
    return completer.future;
  }

  // ── Byte helpers ──────────────────────────────────────────────────────────

  static int _readUint32(Uint8List b, int off) =>
      (b[off] & 0xFF) |
      ((b[off + 1] & 0xFF) << 8) |
      ((b[off + 2] & 0xFF) << 16) |
      ((b[off + 3] & 0xFF) << 24);

  static void _writeUint32(Uint8List b, int off, int v) {
    b[off] = v & 0xFF;
    b[off + 1] = (v >> 8) & 0xFF;
    b[off + 2] = (v >> 16) & 0xFF;
    b[off + 3] = (v >> 24) & 0xFF;
  }
}
