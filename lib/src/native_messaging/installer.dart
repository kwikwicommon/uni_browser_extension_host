import 'dart:convert';
import 'dart:io';

import 'package:uni_browser_extension_host/src/native_messaging/atomic_file.dart';
import 'package:uni_browser_extension_host/src/native_messaging/manifest.dart';
import 'package:uni_browser_extension_host/src/native_messaging/windows_registry.dart';

typedef LocalAppBridgeProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

class LocalAppBridgeNativeHostInstallResult {
  const LocalAppBridgeNativeHostInstallResult({
    required this.executablePath,
    required this.manifestFiles,
    this.failedBrowsers = const <LocalAppBridgeNativeHostBrowser>{},
  });

  final String executablePath;
  final List<File> manifestFiles;
  final Set<LocalAppBridgeNativeHostBrowser> failedBrowsers;
}

class LocalAppBridgeNativeHostInstaller {
  LocalAppBridgeNativeHostInstaller({
    this.homeDirectory,
    this.browsers = defaultLocalAppBridgeNativeHostBrowsers,
    LocalAppBridgeProcessRunner? runProcess,
    bool Function(String registryKey, String manifestPath)? removeWindowsRegistration,
  }) : _runProcess = runProcess,
       _removeWindowsRegistration =
           removeWindowsRegistration ?? removeWindowsRegistryManifestIfOwned;

  final String? homeDirectory;
  final Set<LocalAppBridgeNativeHostBrowser> browsers;
  final LocalAppBridgeProcessRunner? _runProcess;
  final bool Function(String registryKey, String manifestPath) _removeWindowsRegistration;

  Future<LocalAppBridgeNativeHostInstallResult> install({
    required LocalAppBridgeNativeHostManifest manifest,
  }) async {
    final executablePath = await _resolveExecutable(manifest: manifest);
    final resolved = LocalAppBridgeNativeHostManifest(
      hostName: manifest.hostName,
      executablePath: executablePath,
      description: manifest.description,
      allowedChromeExtensionIds: manifest.allowedChromeExtensionIds,
      allowedFirefoxExtensionIds: manifest.allowedFirefoxExtensionIds,
    );
    final files = <File>[];
    final failedBrowsers = <LocalAppBridgeNativeHostBrowser>{};
    final windowsKeys = <String>{};
    for (final browser in browsers) {
      if (Platform.isWindows &&
          !windowsKeys.add(
            LocalAppBridgeNativeHostPaths.windowsRegistryKey(browser, resolved.hostName),
          )) {
        continue;
      }
      try {
        final file = LocalAppBridgeNativeHostPaths.manifestFile(
          browser: browser,
          hostName: resolved.hostName,
          home: homeDirectory,
        );
        await file.parent.create(recursive: true);
        final payload = browser == LocalAppBridgeNativeHostBrowser.firefox
            ? resolved.toFirefoxJson()
            : resolved.toChromeJson();
        final encoded = encodeLocalAppBridgeNativeHostManifest(payload);
        if (Platform.isWindows || Platform.isMacOS) {
          await _withManifestLock(file, () async {
            if (!Platform.isWindows ||
                !await _windowsManifestMatches(file, encoded)) {
              await writeFileAtomically(file, encoded);
            }
            if (Platform.isWindows) {
              await _registerWindowsHost(browser, resolved.hostName, file);
            }
          });
        } else {
          await writeFileAtomically(file, encoded);
        }
        files.add(file);
      } catch (_) {
        failedBrowsers.add(browser);
      }
    }
    return LocalAppBridgeNativeHostInstallResult(
      executablePath: executablePath,
      manifestFiles: files,
      failedBrowsers: failedBrowsers,
    );
  }

  Future<void> uninstall({required String hostName}) async {
    for (final browser in browsers) {
      final file = LocalAppBridgeNativeHostPaths.manifestFile(
        browser: browser,
        hostName: hostName,
        home: homeDirectory,
      );
      if (file.existsSync()) {
        await file.delete();
      }
    }
  }

  /// Removes only registrations that still point at the named installation.
  /// The per-browser lock also covers registrations written during app startup.
  Future<void> uninstallOwnedWindowsRegistration({
    required String hostName,
    required String executablePath,
  }) async {
    if (!Platform.isWindows) return;
    final owner = normalizeWindowsManifestPath(File(executablePath).absolute.path);
    for (final browser in browsers) {
      final file = LocalAppBridgeNativeHostPaths.manifestFile(
        browser: browser,
        hostName: hostName,
        home: homeDirectory,
      ).absolute;
      if (!await file.exists()) continue;
      try {
        await _withManifestLock(file, () async {
          final decoded = jsonDecode(await file.readAsString());
          final path = decoded is Map && decoded['name'] == hostName
              ? decoded['path']
              : null;
          if (path is! String || normalizeWindowsManifestPath(path) != owner) {
            return;
          }
          if (_removeWindowsRegistration(
            LocalAppBridgeNativeHostPaths.windowsRegistryKey(browser, hostName),
            file.path,
          )) {
            await file.delete();
          }
        });
      } on FormatException {
        // An unreadable manifest cannot establish ownership.
      } on FileSystemException {
        // Leave registrations untouched when the manifest cannot be inspected.
      }
    }
  }

  /// Removes user manifests owned by this exact macOS installation path.
  Future<Set<LocalAppBridgeNativeHostBrowser>> uninstallOwnedMacOSRegistration({
    required String hostName,
    required String executablePath,
  }) async {
    final failedBrowsers = <LocalAppBridgeNativeHostBrowser>{};
    if (!Platform.isMacOS) return failedBrowsers;
    if (!executablePath.startsWith('/')) {
      throw ArgumentError.value(
        executablePath,
        'executablePath',
        'Expected an absolute path.',
      );
    }
    for (final browser in browsers) {
      final file = LocalAppBridgeNativeHostPaths.manifestFile(
        browser: browser,
        hostName: hostName,
        home: homeDirectory,
      ).absolute;
      try {
        if (!await file.parent.exists()) continue;
        await _withManifestLock(file, () async {
          final type = await FileSystemEntity.type(file.path, followLinks: false);
          if (type != FileSystemEntityType.file) return;
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map &&
              decoded['name'] == hostName &&
              decoded['path'] == executablePath) {
            await file.delete();
          }
        });
      } on FormatException {
        // An invalid manifest cannot establish ownership.
      } on FileSystemException {
        failedBrowsers.add(browser);
      }
    }
    return failedBrowsers;
  }

  Future<T> _withManifestLock<T>(
    File file,
    Future<T> Function() action,
  ) async {
    final lock = await File('${file.path}.lock').open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive, 0, 1);
      return await action();
    } finally {
      await lock.close();
    }
  }

  Future<String> _resolveExecutable({
    required LocalAppBridgeNativeHostManifest manifest,
  }) async {
    if (manifest.executablePath.trim().isEmpty) {
      throw StateError('A compiled native messaging executable is required.');
    }
    final executable = File(manifest.executablePath).absolute;
    if (!await executable.exists()) {
      throw StateError('Native messaging executable is missing: ${executable.path}');
    }
    return executable.path;
  }

  Future<bool> _windowsManifestMatches(File file, String encoded) async {
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) return false;
      final expected = utf8.encode(encoded);
      final handle = await file.open();
      try {
        if (await handle.length() != expected.length) return false;
        // Bound the read even if another writer grows the file after the check.
        final bytes = await handle.read(expected.length + 1);
        if (bytes.length != expected.length) return false;
        for (var i = 0; i < expected.length; i++) {
          if (bytes[i] != expected[i]) return false;
        }
        return true;
      } finally {
        await handle.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _registerWindowsHost(
    LocalAppBridgeNativeHostBrowser browser,
    String hostName,
    File manifestFile,
  ) async {
    final key = LocalAppBridgeNativeHostPaths.windowsRegistryKey(browser, hostName);
    final path = manifestFile.absolute.path;
    // Keep injected runners independent of the current user's registry.
    if (_runProcess == null && windowsRegistryManifestMatches(key, path)) {
      return;
    }
    final LocalAppBridgeProcessRunner run = _runProcess ?? Process.run;
    final result = await run('reg', <String>[
      'add',
      key,
      '/ve',
      '/t',
      'REG_SZ',
      '/d',
      path,
      '/f',
    ]);
    if (result.exitCode != 0) {
      throw StateError('Native host registry update failed for ${browser.name}.');
    }
  }
}
