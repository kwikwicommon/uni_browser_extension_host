import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:uni_browser_extension_host/local_app_extension_bridge_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('native host name is derived from the app id', () {
    expect(
      defaultLocalAppBridgeNativeHostName('transli'),
      'com.transli.bridge',
    );
    expect(
      defaultLocalAppBridgeNativeHostName('VGet Desktop'),
      'com.vget.desktop.bridge',
    );
  });

  test('unsandboxed home strips the macOS container prefix', () {
    expect(
      resolveUnsandboxedHome(
        home: '/Users/chaoren/Library/Containers/net.kwikwi.transli/Data',
      ),
      '/Users/chaoren',
    );
    expect(resolveUnsandboxedHome(home: '/Users/chaoren'), '/Users/chaoren');
  });

  test('codec frames and restores a control-plane message', () {
    const message = <String, Object?>{
      'id': 'req-1',
      'type': kLocalAppBridgeMessageServerInfo,
      'data': <String, Object?>{},
    };
    final framed = LocalAppBridgeNativeMessagingCodec.encode(message);
    expect(framed.length, greaterThan(4));
    final length = ByteData.sublistView(
      framed,
      0,
      4,
    ).getUint32(0, Endian.little);
    expect(length, framed.length - 4);

    final reader = LocalAppBridgeNativeMessagingReader();
    final decoded = reader.add(framed).toList(growable: false);
    expect(decoded, hasLength(1));
    expect(decoded.single['id'], 'req-1');
    expect(decoded.single['type'], kLocalAppBridgeMessageServerInfo);
  });

  test('codec reader reassembles split frames', () {
    final framed = LocalAppBridgeNativeMessagingCodec.encode(
      const <String, Object?>{'type': kLocalAppBridgeMessagePing},
    );
    final reader = LocalAppBridgeNativeMessagingReader();
    expect(reader.add(framed.sublist(0, 2)).toList(), isEmpty);
    expect(reader.add(framed.sublist(2, 6)).toList(), isEmpty);
    final decoded = reader.add(framed.sublist(6)).toList(growable: false);
    expect(decoded, hasLength(1));
    expect(decoded.single['type'], kLocalAppBridgeMessagePing);
  });

  test('chrome native host manifest uses allowed_origins', () {
    const manifest = LocalAppBridgeNativeHostManifest(
      hostName: 'com.transli.bridge',
      executablePath: '/tmp/native-host',
      allowedChromeExtensionIds: <String>{
        'abcdefghijklmnopabcdefghijklmnop',
        'chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/',
      },
    );
    expect(manifest.toChromeJson(), <String, Object?>{
      'name': 'com.transli.bridge',
      'description': 'Local app extension bridge',
      'path': '/tmp/native-host',
      'type': 'stdio',
      'allowed_origins': <String>[
        'chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/',
        'chrome-extension://abcdefghijklmnopabcdefghijklmnop/',
      ],
    });
  });

  test('firefox native host manifest uses allowed_extensions', () {
    const manifest = LocalAppBridgeNativeHostManifest(
      hostName: 'com.transli.bridge',
      executablePath: '/tmp/native-host',
      allowedFirefoxExtensionIds: <String>{'transli@kwikwi'},
    );
    expect(manifest.toFirefoxJson()['allowed_extensions'], <String>[
      'transli@kwikwi',
    ]);
  });

  test(
    'installer writes chrome and firefox manifests under a fake home',
    () async {
      final root = Directory.systemTemp.createTempSync('bridge-nm-install-');
      addTearDown(() => root.deleteSync(recursive: true));
      final executable = await File(
        '${root.path}/${Platform.isWindows ? 'native-host.exe' : 'native-host'}',
      ).writeAsString('fixture');

      final installer = LocalAppBridgeNativeHostInstaller(
        homeDirectory: root.path,
        browsers: const <LocalAppBridgeNativeHostBrowser>{
          LocalAppBridgeNativeHostBrowser.chrome,
          LocalAppBridgeNativeHostBrowser.firefox,
        },
      );
      final result = await installer.install(
        manifest: LocalAppBridgeNativeHostManifest(
          hostName: 'com.transli.bridge',
          executablePath: executable.path,
          allowedChromeExtensionIds: const <String>{
            'abcdefghijklmnopabcdefghijklmnop',
          },
          allowedFirefoxExtensionIds: const <String>{'transli@kwikwi'},
        ),
      );

      expect(result.manifestFiles, hasLength(2));
      final manifests = result.manifestFiles
          .map(
            (file) =>
                jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
          )
          .toList(growable: false);
      final chrome = manifests.firstWhere(
        (item) => item.containsKey('allowed_origins'),
      );
      expect(chrome['path'], result.executablePath);
      expect(chrome['allowed_origins'], <String>[
        'chrome-extension://abcdefghijklmnopabcdefghijklmnop/',
      ]);
      expect(result.failedBrowsers, isEmpty);
    },
  );

  test(
    'reinstalling a manifest preserves the contents seen by an open reader',
    () async {
      final local = Directory('.local')..createSync(recursive: true);
      final root = local.createTempSync('bridge-nm-reinstall-').absolute;
      addTearDown(() => root.deleteSync(recursive: true));
      final executable = await File(
        '${root.path}/native-host',
      ).writeAsString('fixture');
      final installer = LocalAppBridgeNativeHostInstaller(
        homeDirectory: root.path,
        browsers: const {LocalAppBridgeNativeHostBrowser.chrome},
      );
      const hostName = 'com.transli.bridge';
      final original = await installer.install(
        manifest: LocalAppBridgeNativeHostManifest(
          hostName: hostName,
          executablePath: executable.path,
          description: 'Original manifest',
        ),
      );
      expect(original.failedBrowsers, isEmpty);
      final manifestFile = original.manifestFiles.single;
      final originalContents = await manifestFile.readAsString();
      final openManifest = await manifestFile.open();
      try {
        final updated = await installer.install(
          manifest: LocalAppBridgeNativeHostManifest(
            hostName: hostName,
            executablePath: executable.path,
            description: 'Updated manifest',
          ),
        );
        expect(updated.failedBrowsers, isEmpty);
        expect(updated.manifestFiles.single.path, manifestFile.path);
        final updatedContents =
            jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
        expect(updatedContents['description'], 'Updated manifest');
        final openContents = await openManifest.read(await openManifest.length());
        expect(utf8.decode(openContents), originalContents);
      } finally {
        await openManifest.close();
      }
    },
    skip: Platform.isWindows,
  );

  test(
    'Windows installer reports failed registry writes per browser',
    () async {
      final local = Directory('.local')..createSync(recursive: true);
      final root = local.createTempSync('bridge-nm-registry-');
      addTearDown(() => root.deleteSync(recursive: true));
      final executable = await File(
        '${root.path}/native-host.exe',
      ).writeAsString('fixture');
      final installer = LocalAppBridgeNativeHostInstaller(
        homeDirectory: root.absolute.path,
        browsers: const {
          LocalAppBridgeNativeHostBrowser.chrome,
          LocalAppBridgeNativeHostBrowser.edge,
        },
        runProcess: (command, arguments) async {
          expect(command, 'reg');
          expect(arguments.first, 'add');
          return ProcessResult(
            0,
            arguments[1].contains('Microsoft') ? 1 : 0,
            '',
            '',
          );
        },
      );
      final result = await installer.install(
        manifest: LocalAppBridgeNativeHostManifest(
          hostName: 'com.transli.bridge',
          executablePath: executable.path,
        ),
      );
      expect(result.manifestFiles, hasLength(1));
      expect(result.manifestFiles.single.path, startsWith(root.absolute.path));
      expect(result.failedBrowsers, {LocalAppBridgeNativeHostBrowser.edge});
    },
    skip: !Platform.isWindows,
  );

  test(
    'Windows cleanup only removes manifests and registry values it owns',
    () async {
      final local = Directory('.local')..createSync(recursive: true);
      final root = local.createTempSync('bridge-nm-remove-').absolute;
      addTearDown(() => root.deleteSync(recursive: true));
      const name = 'com.transli.bridge';
      const chrome = LocalAppBridgeNativeHostBrowser.chrome;
      const edge = LocalAppBridgeNativeHostBrowser.edge;
      final current = File(
        '${root.path}/direct/transli-native-host.exe',
      ).absolute.path;
      final other = File(
        '${root.path}/store/transli-native-host.exe',
      ).absolute.path;
      final files = <LocalAppBridgeNativeHostBrowser, File>{
        for (final browser in [chrome, edge])
          browser: LocalAppBridgeNativeHostPaths.manifestFile(
            browser: browser,
            hostName: name,
            home: root.path,
          ).absolute,
      };

      Future<void> writeManifest(
        LocalAppBridgeNativeHostBrowser browser,
        String executable,
      ) async {
        final file = files[browser]!;
        await file.parent.create(recursive: true);
        await file.writeAsString(
          jsonEncode({'name': name, 'path': executable}),
        );
      }

      await writeManifest(chrome, current);
      await writeManifest(edge, other);
      final attempted = <String>[];
      final installer = LocalAppBridgeNativeHostInstaller(
        homeDirectory: root.path,
        browsers: const {chrome, edge},
        runProcess: (_, _) async =>
            throw StateError('Unexpected registry process'),
        removeWindowsRegistration: (key, manifest) {
          attempted.add(key);
          if (key ==
              LocalAppBridgeNativeHostPaths.windowsRegistryKey(chrome, name)) {
            expect(manifest, files[chrome]!.path);
            return true;
          }
          return false;
        },
      );

      await installer.uninstallOwnedWindowsRegistration(
        hostName: name,
        executablePath: current,
      );
      expect(attempted, [
        LocalAppBridgeNativeHostPaths.windowsRegistryKey(chrome, name),
      ]);
      expect(files[chrome]!.existsSync(), isFalse);
      expect(files[edge]!.existsSync(), isTrue);

      await writeManifest(edge, current);
      await installer.uninstallOwnedWindowsRegistration(
        hostName: name,
        executablePath: current,
      );
      expect(
        attempted.last,
        LocalAppBridgeNativeHostPaths.windowsRegistryKey(edge, name),
      );
      expect(files[edge]!.existsSync(), isTrue);
    },
    skip: !Platform.isWindows,
  );

  test('macOS cleanup only removes a manifest owned by this installation', () async {
    final local = Directory('.local')..createSync(recursive: true);
    final root = local.createTempSync('bridge-nm-macos-remove-').absolute;
    addTearDown(() => root.deleteSync(recursive: true));
    const name = 'com.transli.bridge';
    const chrome = LocalAppBridgeNativeHostBrowser.chrome;
    const edge = LocalAppBridgeNativeHostBrowser.edge;
    final current = '${root.path}/Transli.app/Contents/MacOS/transli-native-host';
    final other = '${root.path}/Other.app/Contents/MacOS/transli-native-host';

    Future<File> writeManifest(
      LocalAppBridgeNativeHostBrowser browser,
      String executable,
    ) async {
      final file = LocalAppBridgeNativeHostPaths.manifestFile(
        browser: browser,
        hostName: name,
        home: root.path,
      );
      await file.parent.create(recursive: true);
      return file.writeAsString(jsonEncode({'name': name, 'path': executable}));
    }

    final ownFile = await writeManifest(chrome, current);
    final otherFile = await writeManifest(edge, other);
    final installer = LocalAppBridgeNativeHostInstaller(
      homeDirectory: root.path,
      browsers: const {chrome, edge},
    );
    expect(
      await installer.uninstallOwnedMacOSRegistration(
        hostName: name,
        executablePath: current,
      ),
      isEmpty,
    );
    expect(await ownFile.exists(), isFalse);
    expect(await otherFile.exists(), isTrue);
  }, skip: !Platform.isMacOS);

  test(
    'installer preserves registration when the bundled helper is missing',
    () async {
      final root = Directory.systemTemp.createTempSync('bridge-nm-missing-');
      addTearDown(() => root.deleteSync(recursive: true));
      final manifestFile = LocalAppBridgeNativeHostPaths.manifestFile(
        browser: LocalAppBridgeNativeHostBrowser.chrome,
        hostName: 'com.transli.bridge',
        home: root.path,
      );
      await manifestFile.parent.create(recursive: true);
      const existingRegistration = '{"path":"/existing/native-host"}';
      await manifestFile.writeAsString(existingRegistration);
      final installer = LocalAppBridgeNativeHostInstaller(
        homeDirectory: root.path,
        browsers: const <LocalAppBridgeNativeHostBrowser>{
          LocalAppBridgeNativeHostBrowser.chrome,
        },
      );
      await expectLater(
        installer.install(
          manifest: LocalAppBridgeNativeHostManifest(
            hostName: 'com.transli.bridge',
            executablePath: '${root.path}/missing-native-host',
          ),
        ),
        throwsStateError,
      );
      expect(await manifestFile.readAsString(), existingRegistration);
    },
  );

  test('host startup reports missing native registration separately', () async {
    final local = await Directory('.local').create(recursive: true);
    final root = await local.createTemp('bridge-nm-missing-host-');
    final host = LocalAppBridgeHost(
      config: LocalAppBridgeHostConfig(
        appId: 'transli',
        serverName: 'Transli Desktop',
        portStart: 0,
        portEnd: 0,
        nativeMessagingEnabled: true,
        installNativeHost: true,
        nativeHostStateFile: '${root.path}/native-host-state.json',
        nativeHostExecutablePath: '${root.path}/missing-native-host',
        nativeHostHomeDirectory: root.path,
        nativeHostBrowsers: const {LocalAppBridgeNativeHostBrowser.chrome},
      ),
      storage: MemoryLocalAppBridgeStorage(),
    );
    addTearDown(() async {
      await host.stop();
      host.dispose();
      await root.delete(recursive: true);
    });

    await host.start();

    expect(host.isInitialized, isTrue);
    expect(host.status.errorMessage, isNull);
    expect(host.status.nativeMessagingError, 'native_host_registration_failed');
    expect(host.status.nativeMessagingFailedBrowsers, {
      LocalAppBridgeNativeHostBrowser.chrome,
    });
  });

  test(
    'compiled native host pushes server_ready and server_unavailable over stdio',
    () async {
      final local = await Directory('.local').create(recursive: true);
      final root = await local.createTemp('bridge-nm-native-bin-');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final binaryName = Platform.isWindows ? 'native-host.exe' : 'native-host';
      final binaryPath = '${root.absolute.path}/$binaryName';
      final buildResult = await Process.run(_resolveDartExecutable(), [
        'tool/build_native_host.dart',
        '--app-id=transli',
        '--output=$binaryPath',
      ]);
      expect(
        buildResult.exitCode,
        0,
        reason: 'build failed: ${buildResult.stdout}\n${buildResult.stderr}',
      );
      final binaryFile = File(binaryPath);
      expect(binaryFile.existsSync(), isTrue);
      expect(binaryFile.lengthSync(), lessThan(2 * 1024 * 1024));

      final stateFile = File(
        '${root.absolute.path}/nested/state/native-host-state.json',
      );
      final process = await Process.start(
        binaryPath,
        const <String>['chrome-extension://abcdefghijklmnopabcdefghijklmnop/'],
        environment: <String, String>{
          'LOCAL_APP_BRIDGE_STATE': stateFile.path,
        },
      );
      var processExited = false;
      unawaited(process.exitCode.then((_) => processExited = true));
      addTearDown(() async {
        if (!processExited) {
          process.kill();
        }
      });

      final queue = _NativeMessageQueue(process.stdout);
      addTearDown(() async {
        await queue.dispose();
      });

      void sendFrame(Map<String, Object?> payload) {
        process.stdin.add(LocalAppBridgeNativeMessagingCodec.encode(payload));
      }

      sendFrame(const <String, Object?>{
        'id': 'ping-1',
        'type': kLocalAppBridgeMessagePing,
        'data': <String, Object?>{},
      });
      final pingReply = await queue.next.timeout(const Duration(seconds: 2));
      expect(pingReply['id'], 'ping-1');
      expect(pingReply['success'], isTrue);
      expect((pingReply['data'] as Map<String, dynamic>)['status'], 'ok');

      sendFrame(const <String, Object?>{
        'id': 'sub-1',
        'type': kLocalAppBridgeMessageSubscribe,
        'data': <String, Object?>{},
      });
      final subAck = await queue.next.timeout(const Duration(seconds: 2));
      expect(subAck['id'], 'sub-1');
      expect(subAck['success'], isTrue);
      expect((subAck['data'] as Map<String, dynamic>)['subscribed'], isTrue);

      final initialUnavailable = await queue.next.timeout(
        const Duration(seconds: 2),
      );
      expect(initialUnavailable['type'], kLocalAppBridgeEventServerUnavailable);

      final host = LocalAppBridgeHost(
        config: LocalAppBridgeHostConfig(
          appId: 'transli',
          serverName: 'Transli Desktop',
          portStart: 14755,
          portEnd: 14770,
          nativeMessagingEnabled: true,
          nativeHostStateFile: stateFile.path,
          nativeHostHomeDirectory: root.path,
          supportedFeatures: const <String>[
            kLocalAppBridgeFeaturePing,
            kLocalAppBridgeFeatureStatus,
            kLocalAppBridgeFeatureWebsocket,
            kLocalAppBridgeFeatureControlPlaneV2,
          ],
        ),
        storage: MemoryLocalAppBridgeStorage(),
      );
      addTearDown(() async {
        await host.resetForTesting();
        host.dispose();
      });

      await host.start();
      final ready1 = await queue.next.timeout(const Duration(seconds: 2));
      expect(ready1['type'], kLocalAppBridgeEventServerReady);
      final readyData1 = ready1['data'] as Map<String, dynamic>;
      expect(readyData1['app_id'], 'transli');
      expect(readyData1['port'], host.serverPort);
      expect(readyData1['ws_url'], 'ws://127.0.0.1:${host.serverPort}/ws');
      expect(readyData1['auth_challenge'], isNotEmpty);
      expect(readyData1['public_key_fingerprint'], isNotEmpty);

      sendFrame(const <String, Object?>{
        'id': 'info-1',
        'type': kLocalAppBridgeMessageServerInfo,
        'data': <String, Object?>{},
      });
      final infoReply = await queue.next.timeout(const Duration(seconds: 2));
      expect(infoReply['id'], 'info-1');
      expect(infoReply['success'], isTrue);
      expect(
        (infoReply['data'] as Map<String, dynamic>)['port'],
        host.serverPort,
      );

      await host.stop();
      final unavailableAfterStop = await queue.next.timeout(
        const Duration(seconds: 2),
      );
      expect(
        unavailableAfterStop['type'],
        kLocalAppBridgeEventServerUnavailable,
      );

      await host.start();
      final ready2 = await queue.next.timeout(const Duration(seconds: 2));
      expect(ready2['type'], kLocalAppBridgeEventServerReady);
      expect(
        (ready2['data'] as Map<String, dynamic>)['port'],
        host.serverPort,
      );

      await process.stdin.close();
      final exitCode = await process.exitCode.timeout(
        const Duration(seconds: 2),
      );
      expect(exitCode, 0);
    },
  );

  test(
    'compiled native host rejects discovery from a different app at a stale port',
    () async {
      final local = await Directory('.local').create(recursive: true);
      final root = await local.createTemp('bridge-nm-mismatch-');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final binaryName = Platform.isWindows ? 'native-host.exe' : 'native-host';
      final binaryPath = '${root.absolute.path}/$binaryName';
      final buildResult = await Process.run(_resolveDartExecutable(), [
        'tool/build_native_host.dart',
        '--app-id=transli',
        '--output=$binaryPath',
      ]);
      expect(buildResult.exitCode, 0);

      final fakeServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fakeServer.close(force: true));
      fakeServer.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'app_id': 'other-app'}));
        await request.response.close();
      });

      final stateFile = File('${root.absolute.path}/native-host-state.json');
      await writeLocalAppBridgeNativeHostState(
        stateFile,
        LocalAppBridgeNativeHostState(
          running: true,
          appId: 'transli',
          serverName: 'Transli Desktop',
          protocolVersion: kLocalAppBridgeProtocolVersion,
          port: fakeServer.port,
        ),
      );

      final process = await Process.start(binaryPath, <String>[stateFile.path]);
      addTearDown(() => process.kill());
      final queue = _NativeMessageQueue(process.stdout);
      addTearDown(() async {
        await queue.dispose();
      });

      process.stdin.add(
        LocalAppBridgeNativeMessagingCodec.encode(const <String, Object?>{
          'id': 'info-mismatch',
          'type': kLocalAppBridgeMessageServerInfo,
          'data': <String, Object?>{},
        }),
      );
      final reply = await queue.next.timeout(const Duration(seconds: 2));
      expect(reply['id'], 'info-mismatch');
      expect(reply['success'], isFalse);
      expect(reply['error'], 'server_info_unavailable');

      await process.stdin.close();
      expect(
        await process.exitCode.timeout(const Duration(seconds: 2)),
        0,
      );
    },
  );

  test(
    'compiled macOS native host --unregister-owned-installation removes only owned manifests',
    () async {
      final local = await Directory('.local').create(recursive: true);
      final root = await local.createTemp('bridge-nm-macos-unregister-');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final binaryPath = '${root.absolute.path}/native-host';
      final buildResult = await Process.run(_resolveDartExecutable(), [
        'tool/build_native_host.dart',
        '--app-id=transli',
        '--output=$binaryPath',
        '--macos-app-group-key=TransliNativeHostAppGroup',
        '--macos-sandbox-key=TransliAppSandbox',
      ]);
      expect(
        buildResult.exitCode,
        0,
        reason: 'build failed: ${buildResult.stdout}\n${buildResult.stderr}',
      );
      expect(File(binaryPath).lengthSync(), lessThan(2 * 1024 * 1024));

      const hostName = 'com.transli.bridge';
      final manifests = {
        for (final browser in defaultLocalAppBridgeNativeHostBrowsers)
          browser: LocalAppBridgeNativeHostPaths.manifestFile(
            browser: browser,
            hostName: hostName,
            home: root.absolute.path,
          ),
      };
      final ownPath = File(binaryPath).resolveSymbolicLinksSync();
      for (final MapEntry(key: browser, value: file) in manifests.entries) {
        await file.parent.create(recursive: true);
        await file.writeAsString(
          jsonEncode({
            'name': hostName,
            'path': browser == LocalAppBridgeNativeHostBrowser.edge
                ? '/Applications/Other.app/Contents/MacOS/native-host'
                : ownPath,
          }),
        );
      }

      final result = await Process.run(
        binaryPath,
        const <String>['--unregister-owned-installation'],
        environment: <String, String>{'HOME': root.absolute.path},
      );
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(
        manifests.keys.where((browser) => manifests[browser]!.existsSync()),
        [LocalAppBridgeNativeHostBrowser.edge],
      );
    },
    skip: !Platform.isMacOS,
  );
}

class _NativeMessageQueue {
  _NativeMessageQueue(Stream<List<int>> stdoutStream) {
    final reader = LocalAppBridgeNativeMessagingReader();
    _subscription = stdoutStream.listen(
      (chunk) {
        for (final message in reader.add(chunk)) {
          if (_waiters.isNotEmpty) {
            _waiters.removeFirst().complete(message);
          } else {
            _buffered.addLast(message);
          }
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        while (_waiters.isNotEmpty) {
          _waiters.removeFirst().completeError(error, stackTrace);
        }
      },
      onDone: () {
        while (_waiters.isNotEmpty) {
          _waiters.removeFirst().completeError(
            StateError('Native host stdout closed before receiving message.'),
          );
        }
      },
    );
  }

  late final StreamSubscription<List<int>> _subscription;
  final Queue<Map<String, dynamic>> _buffered = Queue<Map<String, dynamic>>();
  final Queue<Completer<Map<String, dynamic>>> _waiters =
      Queue<Completer<Map<String, dynamic>>>();

  Future<Map<String, dynamic>> get next {
    if (_buffered.isNotEmpty) {
      return Future<Map<String, dynamic>>.value(_buffered.removeFirst());
    }
    final completer = Completer<Map<String, dynamic>>();
    _waiters.addLast(completer);
    return completer.future;
  }

  Future<void> dispose() => _subscription.cancel();
}

String _resolveDartExecutable() {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null && flutterRoot.isNotEmpty) {
    final exeName = Platform.isWindows ? 'dart.exe' : 'dart';
    final candidate = File('$flutterRoot/bin/cache/dart-sdk/bin/$exeName');
    if (candidate.existsSync()) {
      return candidate.path;
    }
  }
  final resolvedName = File(Platform.resolvedExecutable).uri.pathSegments.last;
  if (resolvedName == 'dart' || resolvedName == 'dart.exe') {
    return Platform.resolvedExecutable;
  }
  return 'dart';
}
