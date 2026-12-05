import 'dart:ffi';

import 'package:ffi/ffi.dart';

const _currentUser = -2147483647;
const _queryValue = 0x0001;
const _setValue = 0x0002;
const _stringValue = 1;

String normalizeWindowsManifestPath(String path) =>
    path.replaceAll('/', r'\').toLowerCase();

bool removeWindowsRegistryManifestIfOwned(
  String registryKey,
  String manifestPath,
) {
  const root = 'HKCU\\';
  if (!registryKey.startsWith(root)) return false;
  final registry = DynamicLibrary.open('advapi32.dll');
  final openKey = registry
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<IntPtr>),
        int Function(int, Pointer<Utf16>, int, int, Pointer<IntPtr>)
      >('RegOpenKeyExW');
  final queryValue = registry
      .lookupFunction<
        Int32 Function(
          IntPtr,
          Pointer<Utf16>,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
        ),
        int Function(
          int,
          Pointer<Utf16>,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
        )
      >('RegQueryValueExW');
  final deleteValue = registry
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Utf16>),
        int Function(int, Pointer<Utf16>)
      >('RegDeleteValueW');
  final closeKey = registry
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('RegCloseKey');

  return using((arena) {
    final key = arena<IntPtr>();
    final subKey = registryKey
        .substring(root.length)
        .toNativeUtf16(allocator: arena);
    if (openKey(_currentUser, subKey, 0, _queryValue | _setValue, key) != 0) {
      return false;
    }
    try {
      const maximumBytes = 65536;
      final type = arena<Uint32>();
      final length = arena<Uint32>()..value = maximumBytes;
      final bytes = arena<Uint8>(maximumBytes);
      if (queryValue(key.value, nullptr, nullptr, type, bytes, length) != 0 ||
          type.value != _stringValue ||
          length.value < 2 ||
          length.value > maximumBytes ||
          length.value.isOdd) {
        return false;
      }
      final count = length.value ~/ 2;
      final characters = bytes.cast<Uint16>();
      final value = characters.cast<Utf16>().toDartString(
        length: characters[count - 1] == 0 ? count - 1 : count,
      );
      if (normalizeWindowsManifestPath(value) !=
          normalizeWindowsManifestPath(manifestPath)) {
        return false;
      }
      return deleteValue(key.value, nullptr) == 0;
    } finally {
      closeKey(key.value);
    }
  });
}
