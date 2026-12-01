import 'type_adapter.dart';

class TypeRegistry {
  TypeRegistry();

  static const int _dynamicFallbackTypeId = 0xFFFF;

  final Map<int, TypeAdapter> _adapters = {};
  final Map<Type, int> _typeToId = {};

  void registerAdapter<T>(TypeAdapter<T> adapter) {
    if (adapter.typeId < 0 || adapter.typeId > 0xFFFF) {
      throw RangeError.range(adapter.typeId, 0, 0xFFFF, 'typeId');
    }
    if (T == dynamic || T == Object) {
      throw ArgumentError(
        'registerAdapter<T> requires a concrete type parameter T, not $T.',
      );
    }
    // 0x0100 (256), 0x0200 (512) collide with Map document magic prefixes;
    // 0xFFFF is reserved for unregistered dynamic fallback payloads.
    if (adapter.typeId == 0x0100 ||
        adapter.typeId == 0x0200 ||
        adapter.typeId == _dynamicFallbackTypeId) {
      throw ArgumentError(
        'typeId ${adapter.typeId} is reserved. Choose a different typeId.',
      );
    }
    if (_adapters.containsKey(adapter.typeId)) {
      final existing = _adapters[adapter.typeId]!;
      if (existing.runtimeType != adapter.runtimeType) {
        throw ArgumentError(
          'TypeAdapter conflict: typeId ${adapter.typeId} is already registered '
          'for ${existing.runtimeType}. Each adapter must have a unique typeId. '
          '${adapter.runtimeType} must use a different typeId.',
        );
      }
    }
    _adapters[adapter.typeId] = adapter;
    _typeToId[T] = adapter.typeId;
  }

  TypeAdapter? getAdapter(int typeId) => _adapters[typeId];

  int? getTypeId(Type type) => _typeToId[type];

  /// Entry point for serializing any registered type.
  void write<T>(BinaryWriter writer, T obj) {
    final typeId = getTypeId(obj.runtimeType) ?? getTypeId(T);
    if (typeId == null) {
      // Write reserved sentinel so read() can decode dynamic fallback safely.
      writer.writeUint16(_dynamicFallbackTypeId);
      writer.writeDynamic(obj);
      return;
    }

    writer.writeUint16(typeId);
    _adapters[typeId]!.write(writer, obj);
  }

  /// Entry point for deserializing any registered type.
  dynamic read(BinaryReader reader) {
    final typeId = reader.readUint16();
    if (typeId == _dynamicFallbackTypeId) {
      return reader.readDynamic();
    }
    final adapter = _adapters[typeId];
    if (adapter == null) {
      throw UnsupportedError('No adapter registered for type ID: $typeId');
    }
    return adapter.read(reader);
  }
}
