import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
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
  }) : _runProcess = runProcess ?? Process.run,
       _removeWindowsRegistration =
           removeWindowsRegistration ?? removeWindowsRegistryManifestIfOwned;

  final String? homeDirectory;
  final Set<LocalAppBridgeNativeHostBrowser> browsers;
  final LocalAppBridgeProcessRunner _runProcess;
  final bool Function(String registryKey, String manifestPath) _removeWindowsRegistration;

  Future<LocalAppBridgeNativeHostInstallResult> install({
    required LocalAppBridgeNativeHostManifest manifest,
    Directory? helperDirectory,
    File? stateFile,
  }) async {
    final executablePath = await _resolveExecutable(
      manifest: manifest,
      helperDirectory: helperDirectory,
      stateFile: stateFile,
    );
    final resolved = LocalAppBridgeNativeHostManifest(
      hostName: manifest.hostName,
      executablePath: executablePath,
      description: manifest.description,
      allowedChromeExtensionIds: manifest.allowedChromeExtensionIds,
      allowedFirefoxExtensionIds: manifest.allowedFirefoxExtensionIds,
    );
    final files = <File>[];
    final failedBrowsers = <LocalAppBridgeNativeHostBrowser>{};
    for (final browser in browsers) {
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
            await writeFileAtomically(file, encoded);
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

  Future<File> materializeUnixHelper({
    required Directory directory,
    required File stateFile,
  }) async {
    await directory.create(recursive: true);
    final file = File('${directory.path}/native-host');
    await file.writeAsString(buildUnixNativeHostHelperSource(stateFile.absolute.path));
    if (!Platform.isWindows) {
      await _runProcess('chmod', <String>['755', file.path]);
      clearMacQuarantineAttribute(file.path);
    }
    return file;
  }

  Future<String> _resolveExecutable({
    required LocalAppBridgeNativeHostManifest manifest,
    Directory? helperDirectory,
    File? stateFile,
  }) async {
    if (manifest.executablePath.trim().isNotEmpty) {
      final executable = File(manifest.executablePath).absolute;
      if (!await executable.exists()) {
        throw StateError('Native messaging executable is missing: ${executable.path}');
      }
      return executable.path;
    }
    if (Platform.isWindows) {
      throw StateError('A compiled native messaging executable is required on Windows.');
    }
    if (helperDirectory == null || stateFile == null) {
      throw StateError('Native messaging helper directory and state file are required.');
    }
    final helper = await materializeUnixHelper(directory: helperDirectory, stateFile: stateFile);
    return helper.absolute.path;
  }

  Future<void> _registerWindowsHost(
    LocalAppBridgeNativeHostBrowser browser,
    String hostName,
    File manifestFile,
  ) async {
    final result = await _runProcess('reg', <String>[
      'add',
      LocalAppBridgeNativeHostPaths.windowsRegistryKey(browser, hostName),
      '/ve',
      '/t',
      'REG_SZ',
      '/d',
      manifestFile.absolute.path,
      '/f',
    ]);
    if (result.exitCode != 0) {
      throw StateError('Native host registry update failed for ${browser.name}.');
    }
  }
}

String buildUnixNativeHostHelperSource(String stateFilePath) {
  final escaped = stateFilePath.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
  return '''
#!/usr/bin/env ruby
# Generated by local_app_extension_bridge_host. Do not edit.
require "json"
require "net/http"
require "uri"

STATE_FILE = '$escaped'

def read_message
  header = STDIN.read(4)
  return nil if header.nil? || header.bytesize < 4
  length = header.unpack1("L<")
  return nil if length.nil? || length <= 0 || length > 1024 * 1024
  body = STDIN.read(length)
  return nil if body.nil?
  JSON.parse(body)
end

def write_message(payload)
  json = JSON.generate(payload)
  STDOUT.write([json.bytesize].pack("L<"))
  STDOUT.write(json)
  STDOUT.flush
end

def server_info
  unless File.exist?(STATE_FILE)
    return { "success" => false, "error" => "app_not_running", "data" => {} }
  end
  state = JSON.parse(File.read(STATE_FILE))
  port = state["port"]
  unless state["running"] && port
    return { "success" => false, "error" => "app_not_running", "data" => {} }
  end
  uri = URI("http://127.0.0.1:#{port}/server-info")
  response = Net::HTTP.get_response(uri)
  data = JSON.parse(response.body)
  { "success" => true, "data" => data }
rescue
  { "success" => false, "error" => "server_info_unavailable", "data" => {} }
end

loop do
  message = read_message
  break if message.nil?
  type = message["type"].to_s
  reply = case type
          when "server_info", "SERVER_INFO"
            server_info
          when "ping"
            { "success" => true, "data" => { "status" => "ok" } }
          else
            { "success" => false, "error" => "unsupported_message", "data" => {} }
          end
  id = message["id"]
  reply["id"] = id unless id.nil? || id.to_s.empty?
  reply["timestamp"] = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
  write_message(reply)
end
''';
}

void clearMacQuarantineAttribute(String path) {
  if (!Platform.isMacOS) {
    return;
  }
  try {
    final library = DynamicLibrary.process();
    final removexattr = library
        .lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Int32),
          int Function(Pointer<Utf8>, Pointer<Utf8>, int)
        >('removexattr');
    final pathPointer = path.toNativeUtf8();
    final namePointer = 'com.apple.quarantine'.toNativeUtf8();
    try {
      removexattr(pathPointer, namePointer, 0);
    } finally {
      malloc.free(pathPointer);
      malloc.free(namePointer);
    }
  } catch (_) {}
}
