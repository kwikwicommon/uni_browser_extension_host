import 'dart:convert';
import 'dart:io';

import 'package:uni_browser_extension_host/src/native_messaging/state.dart';

enum LocalAppBridgeNativeHostBrowser {
  chrome,
  chromeCanary,
  chromium,
  edge,
  brave,
  vivaldi,
  opera,
  arc,
  firefox,
}

const defaultLocalAppBridgeNativeHostBrowsers = <LocalAppBridgeNativeHostBrowser>{
  LocalAppBridgeNativeHostBrowser.chrome,
  LocalAppBridgeNativeHostBrowser.edge,
  LocalAppBridgeNativeHostBrowser.chromium,
  LocalAppBridgeNativeHostBrowser.brave,
  LocalAppBridgeNativeHostBrowser.vivaldi,
  LocalAppBridgeNativeHostBrowser.opera,
  LocalAppBridgeNativeHostBrowser.arc,
  LocalAppBridgeNativeHostBrowser.firefox,
};

class LocalAppBridgeNativeHostManifest {
  const LocalAppBridgeNativeHostManifest({
    required this.hostName,
    required this.executablePath,
    this.description = 'Local app extension bridge',
    this.allowedChromeExtensionIds = const <String>{},
    this.allowedFirefoxExtensionIds = const <String>{},
  });

  final String hostName;
  final String executablePath;
  final String description;
  final Set<String> allowedChromeExtensionIds;
  final Set<String> allowedFirefoxExtensionIds;

  Map<String, Object?> toChromeJson() {
    return <String, Object?>{
      'name': hostName,
      'description': description,
      'path': executablePath,
      'type': 'stdio',
      'allowed_origins': (allowedChromeExtensionIds
              .map(normalizeChromeExtensionOrigin)
              .whereType<String>()
              .toList()
            ..sort()),
    };
  }

  Map<String, Object?> toFirefoxJson() {
    return <String, Object?>{
      'name': hostName,
      'description': description,
      'path': executablePath,
      'type': 'stdio',
      'allowed_extensions': (allowedFirefoxExtensionIds
              .map((id) => id.trim())
              .where((id) => id.isNotEmpty)
              .toList()
            ..sort()),
    };
  }
}

String? normalizeChromeExtensionOrigin(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  if (trimmed.startsWith('chrome-extension://')) {
    final uri = Uri.tryParse(trimmed.endsWith('/') ? trimmed : '$trimmed/');
    final host = uri?.host ?? '';
    if (host.isEmpty) {
      return null;
    }
    return 'chrome-extension://$host/';
  }
  if (RegExp(r'^[a-p]{32}$').hasMatch(trimmed)) {
    return 'chrome-extension://$trimmed/';
  }
  return null;
}

String? chromeExtensionIdFromOrigin(String? origin) {
  if (origin == null || origin.trim().isEmpty) {
    return null;
  }
  final uri = Uri.tryParse(origin);
  if (uri == null || uri.scheme != 'chrome-extension') {
    return null;
  }
  final host = uri.host.trim();
  return host.isEmpty ? null : host;
}

class LocalAppBridgeNativeHostPaths {
  static File manifestFile({
    required LocalAppBridgeNativeHostBrowser browser,
    required String hostName,
    String? home,
  }) {
    final resolvedHome = resolveUnsandboxedHome(home: home);
    final fileName = '$hostName.json';
    if (Platform.isWindows) {
      final localAppData = home == null ? Platform.environment['LOCALAPPDATA'] : null;
      return File('${_windowsManifestDirectory(browser, resolvedHome, localAppData)}$fileName');
    }
    return File('${_unixManifestDirectory(browser, resolvedHome)}/$fileName');
  }

  static String _unixManifestDirectory(
    LocalAppBridgeNativeHostBrowser browser,
    String home,
  ) {
    if (Platform.isMacOS) {
      switch (browser) {
        case LocalAppBridgeNativeHostBrowser.chrome:
          return '$home/Library/Application Support/Google/Chrome/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.chromeCanary:
          return '$home/Library/Application Support/Google/Chrome Canary/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.chromium:
          return '$home/Library/Application Support/Chromium/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.edge:
          return '$home/Library/Application Support/Microsoft Edge/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.brave:
          return '$home/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.vivaldi:
          return '$home/Library/Application Support/Vivaldi/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.opera:
          return '$home/Library/Application Support/com.operasoftware.Opera/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.arc:
          return '$home/Library/Application Support/Arc/User Data/NativeMessagingHosts';
        case LocalAppBridgeNativeHostBrowser.firefox:
          return '$home/Library/Application Support/Mozilla/NativeMessagingHosts';
      }
    }
    switch (browser) {
      case LocalAppBridgeNativeHostBrowser.chrome:
      case LocalAppBridgeNativeHostBrowser.arc: // Arc has no Linux release.
        return '$home/.config/google-chrome/NativeMessagingHosts';
      case LocalAppBridgeNativeHostBrowser.chromeCanary:
        return '$home/.config/google-chrome-unstable/NativeMessagingHosts';
      case LocalAppBridgeNativeHostBrowser.chromium:
        return '$home/.config/chromium/NativeMessagingHosts';
      case LocalAppBridgeNativeHostBrowser.edge:
        return '$home/.config/microsoft-edge/NativeMessagingHosts';
      case LocalAppBridgeNativeHostBrowser.brave:
        return '$home/.config/BraveSoftware/Brave-Browser/NativeMessagingHosts';
      case LocalAppBridgeNativeHostBrowser.vivaldi:
        return '$home/.config/vivaldi/NativeMessagingHosts';
      case LocalAppBridgeNativeHostBrowser.opera:
        return '$home/.config/opera/NativeMessagingHosts';
      case LocalAppBridgeNativeHostBrowser.firefox:
        return '$home/.mozilla/native-messaging-hosts';
    }
  }

  static String _windowsManifestDirectory(
    LocalAppBridgeNativeHostBrowser browser,
    String home,
    String? localAppData,
  ) {
    final dataDirectory = localAppData ?? '$home\\AppData\\Local';
    switch (browser) {
      case LocalAppBridgeNativeHostBrowser.firefox:
        return '$dataDirectory\\local-app-extension-bridge\\Mozilla\\NativeMessagingHosts\\';
      case LocalAppBridgeNativeHostBrowser.edge:
        return '$dataDirectory\\local-app-extension-bridge\\Edge\\NativeMessagingHosts\\';
      case LocalAppBridgeNativeHostBrowser.brave:
        return '$dataDirectory\\local-app-extension-bridge\\Brave\\NativeMessagingHosts\\';
      case LocalAppBridgeNativeHostBrowser.chrome:
      case LocalAppBridgeNativeHostBrowser.chromeCanary:
      case LocalAppBridgeNativeHostBrowser.chromium:
      case LocalAppBridgeNativeHostBrowser.vivaldi:
      case LocalAppBridgeNativeHostBrowser.opera:
      case LocalAppBridgeNativeHostBrowser.arc:
        return '$dataDirectory\\local-app-extension-bridge\\Chrome\\NativeMessagingHosts\\';
    }
  }

  static String windowsRegistryKey(LocalAppBridgeNativeHostBrowser browser, String hostName) {
    switch (browser) {
      case LocalAppBridgeNativeHostBrowser.firefox:
        return 'HKCU\\Software\\Mozilla\\NativeMessagingHosts\\$hostName';
      case LocalAppBridgeNativeHostBrowser.edge:
        return 'HKCU\\Software\\Microsoft\\Edge\\NativeMessagingHosts\\$hostName';
      case LocalAppBridgeNativeHostBrowser.brave:
        return 'HKCU\\Software\\BraveSoftware\\Brave\\NativeMessagingHosts\\$hostName';
      case LocalAppBridgeNativeHostBrowser.chromeCanary:
        return 'HKCU\\Software\\Google\\Chrome\\NativeMessagingHosts\\$hostName';
      case LocalAppBridgeNativeHostBrowser.chromium:
        return 'HKCU\\Software\\Chromium\\NativeMessagingHosts\\$hostName';
      // Upstream Chromium reads Chrome's key, so forks without their own key use it too.
      case LocalAppBridgeNativeHostBrowser.chrome:
      case LocalAppBridgeNativeHostBrowser.vivaldi:
      case LocalAppBridgeNativeHostBrowser.opera:
      case LocalAppBridgeNativeHostBrowser.arc:
        return 'HKCU\\Software\\Google\\Chrome\\NativeMessagingHosts\\$hostName';
    }
  }
}

String encodeLocalAppBridgeNativeHostManifest(Map<String, Object?> manifest) {
  return const JsonEncoder.withIndent('  ').convert(manifest);
}
