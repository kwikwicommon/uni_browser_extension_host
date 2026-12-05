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
      final helperDir = Directory('${root.path}/helper');
      final stateFile = File('${root.path}/state.json');
      await stateFile.writeAsString('{"running":false}');
      final executable = Platform.isWindows
          ? await File('${root.path}/native-host.exe').writeAsString('fixture')
          : null;

      final installer = LocalAppBridgeNativeHostInstaller(
        homeDirectory: root.path,
        browsers: const <LocalAppBridgeNativeHostBrowser>{
          LocalAppBridgeNativeHostBrowser.chrome,
          LocalAppBridgeNativeHostBrowser.firefox,
        },
        runProcess: (executable, arguments) async {
          expect(
            executable,
            Platform.isWindows ? 'reg' : anyOf('chmod', 'xattr'),
          );
          return ProcessResult(0, 0, '', '');
        },
      );
      final result = await installer.install(
        manifest: LocalAppBridgeNativeHostManifest(
          hostName: 'com.transli.bridge',
          executablePath: executable?.path ?? '',
          allowedChromeExtensionIds: const <String>{
            'abcdefghijklmnopabcdefghijklmnop',
          },
          allowedFirefoxExtensionIds: const <String>{'transli@kwikwi'},
        ),
        helperDirectory: helperDir,
        stateFile: stateFile,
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
      if (!Platform.isWindows) {
        expect(
          File(result.executablePath).readAsStringSync(),
          contains(stateFile.absolute.path),
        );
      }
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
    'stdio host returns live server-info from the running websocket host',
    () async {
      final root = Directory.systemTemp.createTempSync('bridge-nm-stdio-');
      addTearDown(() => root.deleteSync(recursive: true));
      final stateFile = File('${root.path}/native-host-state.json');
      final storage = MemoryLocalAppBridgeStorage();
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
        storage: storage,
      );
      addTearDown(() async {
        await host.resetForTesting();
        host.dispose();
      });

      await host.start();
      expect(
        host.supportedFeatures,
        contains(kLocalAppBridgeFeatureNativeMessaging),
      );
      final state = await readLocalAppBridgeNativeHostState(stateFile);
      expect(state?.running, isTrue);
      expect(state?.port, host.serverPort);

      final info = await _readServerInfo(host.serverPort!);
      final stdio = LocalAppBridgeNativeMessagingStdioHost(
        stateFile: stateFile,
        fetchServerInfo: (port) async {
          expect(port, host.serverPort);
          return info;
        },
        clock: () => DateTime.utc(2026, 1, 2, 3, 4, 5),
      );
      final reply = await stdio.handle(<String, dynamic>{
        'id': 'nm-1',
        'type': kLocalAppBridgeMessageServerInfo,
        'data': <String, dynamic>{},
      });
      expect(reply['success'], isTrue);
      expect(reply['id'], 'nm-1');
      expect(
        (reply['data'] as Map<String, Object?>)['ws_url'],
        'ws://127.0.0.1:${host.serverPort}/ws',
      );
      expect(
        (reply['data'] as Map<String, Object?>)['native_host_name'],
        'com.transli.bridge',
      );
    },
  );

  test(
    'stdio host rejects discovery from a different app at a stale port',
    () async {
      final local = Directory('.local')..createSync(recursive: true);
      final root = local.createTempSync('bridge-nm-stale-');
      addTearDown(() => root.deleteSync(recursive: true));
      final stateFile = File('${root.path}/native-host-state.json');
      await writeLocalAppBridgeNativeHostState(
        stateFile,
        const LocalAppBridgeNativeHostState(
          running: true,
          appId: 'transli',
          serverName: 'Transli Desktop',
          protocolVersion: kLocalAppBridgeProtocolVersion,
          port: 14755,
        ),
      );
      final stdio = LocalAppBridgeNativeMessagingStdioHost(
        stateFile: stateFile,
        fetchServerInfo: (_) async => {'app_id': 'other-app'},
      );
      final reply = await stdio.handle(const {
        'type': kLocalAppBridgeMessageServerInfo,
      });
      expect(reply['success'], isFalse);
      expect(reply['error'], 'server_info_unavailable');
    },
  );

  test(
    'stdio host reports app_not_running when the state file is idle',
    () async {
      final root = Directory.systemTemp.createTempSync('bridge-nm-idle-');
      addTearDown(() => root.deleteSync(recursive: true));
      final stateFile = File('${root.path}/native-host-state.json');
      await writeLocalAppBridgeNativeHostState(
        stateFile,
        const LocalAppBridgeNativeHostState(
          running: false,
          appId: 'transli',
          serverName: 'Transli Desktop',
          protocolVersion: kLocalAppBridgeProtocolVersion,
        ),
      );
      final stdio = LocalAppBridgeNativeMessagingStdioHost(
        stateFile: stateFile,
      );
      final reply = await stdio.handle(const <String, dynamic>{
        'id': 'nm-2',
        'type': kLocalAppBridgeMessageServerInfo,
      });
      expect(reply['success'], isFalse);
      expect(reply['error'], 'app_not_running');
    },
  );
}

Future<Map<String, Object?>> _readServerInfo(int port) async {
  final request = await HttpClient().getUrl(
    Uri.parse('http://127.0.0.1:$port/server-info'),
  );
  final response = await request.close();
  return Map<String, Object?>.from(
    jsonDecode(await utf8.decodeStream(response)) as Map<dynamic, dynamic>,
  );
}
