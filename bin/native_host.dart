import 'dart:io';

import 'package:uni_browser_extension_host/src/native_messaging/installer.dart';
import 'package:uni_browser_extension_host/src/native_messaging/manifest.dart';
import 'package:uni_browser_extension_host/src/native_messaging/state.dart';
import 'package:uni_browser_extension_host/src/protocol.dart';
import 'package:uni_browser_extension_host/src/native_messaging/stdio_host.dart';

Future<void> main(List<String> args) async {
  const bundledAppId = String.fromEnvironment(
    'LOCAL_APP_BRIDGE_APP_ID',
    defaultValue: 'localapp',
  );
  if (Platform.isWindows &&
      args.length == 1 &&
      args.single == '--unregister-owned-installation') {
    await LocalAppBridgeNativeHostInstaller(
      browsers: const {
        LocalAppBridgeNativeHostBrowser.chrome,
        LocalAppBridgeNativeHostBrowser.edge,
      },
    ).uninstallOwnedWindowsRegistration(
      hostName: defaultLocalAppBridgeNativeHostName(bundledAppId),
      executablePath: Platform.resolvedExecutable,
    );
    return;
  }
  final appId = Platform.environment['LOCAL_APP_BRIDGE_APP_ID'] ?? bundledAppId;
  final firstArgument = args.firstOrNull;
  final scheme = firstArgument == null
      ? null
      : Uri.tryParse(firstArgument)?.scheme;
  // Native Messaging passes the extension origin as argv[1].
  final explicitStatePath =
      const {
        'chrome-extension',
        'moz-extension',
        'safari-web-extension',
      }.contains(scheme)
      ? null
      : firstArgument;
  final statePath =
      Platform.environment['LOCAL_APP_BRIDGE_STATE'] ??
      explicitStatePath ??
      defaultLocalAppBridgeNativeHostStatePath(appId);
  await LocalAppBridgeNativeMessagingStdioHost(
    stateFile: File(statePath),
  ).run();
}
