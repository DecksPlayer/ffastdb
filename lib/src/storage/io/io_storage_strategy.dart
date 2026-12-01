import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import '../storage_strategy.dart';

// dart:io exposes the current PID via `pid` (top-level in dart:io).
final int pid_ = pid;

/// Mobile/Desktop storage implementation using RandomAccessFile.
/// 
/// Features:
/// - **File locking**: Prevents multiple processes from opening the same DB file.
///   Uses OS-level exclusive lock on open; released on close.
/// - **Async-safe writes**: Flushes are only triggered explicitly or on close.
/// - **Size tracking**: Tracks the logical end-of-file for append operations.
class IoStorageStrategy implements StorageStrategy {
  /// In-process lock registry: on POSIX fcntl(F_SETLK) locks are per-process,
  /// not per-handle, so a second handle in the same process would otherwise
  /// succeed and closing it would silently release the first handle's lock.
  static final Set<String> _processLocks = <String>{};

  final String path;
  RandomAccessFile? _file;
  RandomAccessFile? _lockFile;
  int _cachedSize = 0;
  bool _holdsProcessLock = false;

  /// Serializes all operations on [_file].
  ///
  /// A [RandomAccessFile] handle does not allow concurrent async operations
  /// ("An async operation is currently pending"), and `setPosition` + read/
  /// write is not atomic across interleaved calls — concurrent readers would
  /// corrupt each other's offsets. Every handle operation goes through this
  /// chain so they execute one at a time, in issue order.
  Future<void> _opQueue = Future.value();

  Future<T> _locked<T>(Future<T> Function() op) {
    final prev = _opQueue;
    final completer = Completer<void>();
    _opQueue = completer.future;
    return prev.then((_) => op()).whenComplete(completer.complete);
  }

  IoStorageStrategy(this.path);

  // ─── Open / Close ─────────────────────────────────────────────────────────

  @override
  Future<void> open() async {
    final dbFile = File(path);
    if (!await dbFile.exists()) {
      await dbFile.create(recursive: true);
    }
    // Acquire the exclusive lock FIRST (before stat/open) so _cachedSize
    // cannot be read stale while another writer is still finishing, and so
    // a lock failure never leaks an open _file handle.
    await _acquireFileLock();
    try {
      final preOpenSize = await dbFile.length();
      _file = await dbFile.open(mode: FileMode.append);
      await _file!.setPosition(0);
      _cachedSize = preOpenSize;
    } catch (_) {
      await _releaseFileLock();
      rethrow;
    }
  }

  Future<void> _releaseFileLock() async {
    try {
      await _lockFile?.unlock();
      await _lockFile?.close();
    } catch (_) {}
    _lockFile = null;
    if (_holdsProcessLock) {
      _processLocks.remove(File(path).absolute.path);
      _holdsProcessLock = false;
    }
    // Only delete the sidecar .lock file on Windows (on POSIX, unlinking a
    // lock file after unlock races with another process locking the old inode).
    if (Platform.isWindows) {
      try {
        final lockFile = File('$path.lock');
        if (await lockFile.exists()) await lockFile.delete();
      } catch (_) {}
    }
  }

  /// Acquires an OS-level exclusive lock on a `.lock` sidecar file.
  /// Throws [StateError] if another process already holds the lock.
  Future<void> _acquireFileLock() async {
    final absPath = File(path).absolute.path;
    if (_processLocks.contains(absPath)) {
      throw StateError(
          'FastDB: Cannot open "$path" — already open in this process. '
          'Close the existing instance first.');
    }
    final lockPath = '$path.lock';
    final lockFile = File(lockPath);

    const maxAttempts = 20;
    Object? lastError;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        // Use FileMode.append (never FileMode.write / O_TRUNC) so we do not
        // truncate a live owner's lock file before acquiring the OS lock.
        _lockFile = await lockFile.open(mode: FileMode.append);
        await _lockFile!.lock(FileLock.exclusive);

        // Write our PID so the lock is inspectable
        final pid = pid_;
        final pidBytes = Uint8List(4);
        pidBytes[0] = pid & 0xFF;
        pidBytes[1] = (pid >> 8) & 0xFF;
        pidBytes[2] = (pid >> 16) & 0xFF;
        pidBytes[3] = (pid >> 24) & 0xFF;
        await _lockFile!.setPosition(0);
        await _lockFile!.writeFrom(pidBytes);
        _processLocks.add(absPath);
        _holdsProcessLock = true;
        return;
      } catch (e) {
        lastError = e;
        try {
          await _lockFile?.close();
        } catch (_) {}
        _lockFile = null;
        if (attempt < maxAttempts) {
          await Future.delayed(const Duration(milliseconds: 100));
        }
      }
    }
    throw StateError(
        'FastDB: Cannot open "$path" — another process has it locked. '
        'Close all other instances first. (Original error: $lastError)');
  }

  @override
  Future<void> close() async {
    // Flush/close errors must be reported, but the lock must ALWAYS be
    // released — otherwise a single failed flush (e.g. ENOSPC) keeps the
    // database file locked until the process exits, and even THIS process
    // cannot reopen it.
    Object? flushError;
    await _locked(() async {
      final f = _file;
      if (f != null) {
        try {
          await f.flush();
        } catch (e) {
          flushError = e;
        }
        try {
          await f.close();
        } catch (_) {}
        _file = null;
      }
    });

    await _releaseFileLock();

    final err = flushError;
    if (err != null) throw err;
  }

  // ─── Read / Write ─────────────────────────────────────────────────────────

  @override
  Future<Uint8List> read(int offset, int size) {
    if (_file == null) throw StateError('Storage not open');
    if (size <= 0) return Future.value(Uint8List(0));

    return _locked(() async {
      final f = _file;
      if (f == null) throw StateError('Storage not open');
      await f.setPosition(offset);
      final buf = Uint8List(size);
      // Use the tracked size — _file.length() is an fstat(2) syscall per read.
      final available = _cachedSize - offset;
      if (available <= 0) return buf;

      final toRead = available < size ? available : size;
      await f.readInto(buf, 0, toRead);
      return buf;
    });
  }

  @override
  Future<void> write(int offset, Uint8List data) {
    if (_file == null) throw StateError('Storage not open');
    return _locked(() async {
      final f = _file;
      if (f == null) throw StateError('Storage not open');
      await f.setPosition(offset);
      await f.writeFrom(data);
      final end = offset + data.length;
      if (end > _cachedSize) _cachedSize = end;
    });
  }

  @override
  Future<void> flush() {
    // RandomAccessFile.flush() already issues fsync(2) on POSIX and
    // FlushFileBuffers() on Windows (verified in the Dart SDK: File::Flush),
    // so data reaches the storage device. The old extra flushSync() caused a
    // SECOND fsync per call AND blocked the isolate — removed.
    return _locked(() async {
      final f = _file;
      if (f != null) {
        await f.flush();
      }
    });
  }

  @override
  Future<int> get size async => _cachedSize;

  @override
  Future<void> truncate(int size) {
    if (_file == null) throw StateError('Storage not open');
    return _locked(() async {
      final f = _file;
      if (f == null) throw StateError('Storage not open');
      await f.truncate(size);
      _cachedSize = size;
    });
  }

  @override
  StorageStrategy? get innerStorage => null; // not a wrapper

  // Disk-backed: no synchronous fast paths.
  @override int? get sizeSync => null;
  @override Uint8List? readSync(int offset, int size) => null;
  @override bool get needsExplicitFlush => true;
  @override bool writeSync(int offset, Uint8List data) => false;
}
