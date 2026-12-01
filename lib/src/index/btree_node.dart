import 'dart:typed_data';

/// Maximum keys per B-Tree node. Order = T means max 2T-1 keys per node.
/// With 4096 page size: header(5) + maxKeys*4 + maxVals*8 <= 4096
/// Optimized for Isar-level performance with higher branching factor:
/// Using order 128: 255 keys * 4 + 256 vals * 8 = 1020 + 2048 = 3068 bytes  
/// Higher branching = fewer levels = faster lookups (O(log_256 N) vs O(log_200 N))
const int kBTreeOrder = 128;
const int kMaxKeys = 2 * kBTreeOrder - 1; // 255
const int kMinKeys = kBTreeOrder - 1; // 127

/// Represents a node in the B-Tree.
/// Layout in 4096-byte page:
///   [0]         isLeaf (1 byte)
///   [1..4]      numKeys (4 bytes, LE)
///   [5..N]      keys: numKeys * 4 bytes (uint32 LE)
///   [N+1..M]    values: (numKeys + (isLeaf ? 0 : 1)) * 8 bytes (uint64 LE)
class BTreeNode {
  final int pageIndex;
  bool isLeaf;
  final List<int> keys;
  final List<int> values; // Leaf: physical offsets. Internal: child page indexes.

  BTreeNode({
    required this.pageIndex,
    required this.isLeaf,
    required this.keys,
    required this.values,
  });

  bool get isFull => keys.length >= kMaxKeys;
  bool get isDeficient => keys.length < kMinKeys;

  /// Serializes the node into a provided buffer or a new 4096-byte page.
  Uint8List serialize({Uint8List? buffer}) {
    final data = buffer ?? Uint8List(4096);
    final bd = ByteData.view(data.buffer, data.offsetInBytes, data.lengthInBytes);

    bd.setUint8(0, isLeaf ? 1 : 0);
    bd.setUint32(1, keys.length, Endian.little);

    int off = 5;
    for (final k in keys) {
      bd.setUint32(off, k, Endian.little);
      off += 4;
    }

    // Internal nodes have numKeys+1 children; leaves have numKeys values
    for (final v in values) {
      // Store as two 32-bit halves without >> 32 (unsafe on dart2js/Web)
      final lo = v & 0xFFFFFFFF;
      final hi = (v - lo) ~/ 0x100000000;
      bd.setUint32(off, lo, Endian.little);
      bd.setUint32(off + 4, hi, Endian.little);
      off += 8;
    }

    return data;
  }

  factory BTreeNode.deserialize(int pageIndex, Uint8List data) {
    // Use data.offsetInBytes so the view is correct even for non-zero-base slices.
    final bd = ByteData.view(data.buffer, data.offsetInBytes, data.lengthInBytes);
    final isLeaf = bd.getUint8(0) == 1;
    final count = bd.getUint32(1, Endian.little);

    // Corruption guards: a page can never hold more than kMaxKeys keys, and
    // the buffer must contain all declared keys/values. A corrupt count
    // previously caused a massive allocation (OOM) or silently zero-filled
    // keys/values, masking the corruption.
    if (count > kMaxKeys) {
      throw StateError(
          'BTreeNode: corrupt page $pageIndex (numKeys=$count > $kMaxKeys)');
    }
    final valCount = isLeaf ? count : count + 1;
    final needed = 5 + count * 4 + valCount * 8;
    if (data.length < needed) {
      throw StateError(
          'BTreeNode: truncated page $pageIndex (needs $needed bytes, got ${data.length})');
    }

    // Pre-allocate with the known count to avoid repeated List growths.
    final keys = List<int>.filled(count, 0, growable: true);
    final values = List<int>.filled(valCount, 0, growable: true);

    int off = 5;
    for (int i = 0; i < count; i++) {
      keys[i] = bd.getUint32(off, Endian.little);
      off += 4;
    }

    for (int i = 0; i < valCount; i++) {
      final lo = bd.getUint32(off, Endian.little);
      final hi = bd.getUint32(off + 4, Endian.little);
      values[i] = hi * 0x100000000 + lo;
      off += 8;
    }

    return BTreeNode(
      pageIndex: pageIndex,
      isLeaf: isLeaf,
      keys: keys,
      values: values,
    );
  }
}
