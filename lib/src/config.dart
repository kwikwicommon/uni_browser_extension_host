import 'package:uni_browser_extension_host/src/native_messaging/manifest.dart';

class LocalAppBridgeHostConfig {
  const LocalAppBridgeHostConfig({
    required this.appId,
    required this.serverName,
    this.protocolVersion = '2.2',
    this.portStart = 13555,
    this.portEnd = 13666,
    this.supportedFeatures = const <String>[
      'ping',
      'status',
      'websocket',
      'control_plane_v2',
    ],
    this.trustedExtensionIds = const <String>{},
    this.trustedContentFingerprints = const <String>{},
    this.defaultExtensionName = 'Extension',
    this.pairingPrefix = 'extension_pairing:v1:',
    this.identityPrefix = 'extension_identity:v1:',
    this.automaticPairingEnabled = false,
    this.pairingAuthorizationTtl = const Duration(minutes: 10),
    this.allowedExtensionOriginSchemes = const <String>{
      'chrome-extension',
      'moz-extension',
      'safari-web-extension',
    },
    this.restrictChromeExtensionOrigins = false,
    this.nativeMessagingEnabled = false,
    this.installNativeHost = false,
    this.nativeHostName,
    this.nativeHostStateFile,
    this.nativeHostExecutablePath,
    this.nativeHostHomeDirectory,
    this.nativeHostBrowsers = defaultLocalAppBridgeNativeHostBrowsers,
    this.allowedChromeExtensionIds = const <String>{},
    this.allowedFirefoxExtensionIds = const <String>{},
  });

  final String appId;
  final String serverName;
  final String protocolVersion;
  final int portStart;
  final int portEnd;
  final List<String> supportedFeatures;
  final Set<String> trustedExtensionIds;
  final Set<String> trustedContentFingerprints;
  final String defaultExtensionName;
  final String pairingPrefix;
  final String identityPrefix;

  /// Allows first registration from a browser extension with a matching Origin.
  final bool automaticPairingEnabled;

  /// Time allowed for the next first registration after explicit approval.
  final Duration pairingAuthorizationTtl;

  /// Extension Origin schemes accepted for WebSocket upgrades and CORS.
  final Set<String> allowedExtensionOriginSchemes;

  /// Accepts only configured Chromium IDs and ignores learned origins.
  final bool restrictChromeExtensionOrigins;
  final bool nativeMessagingEnabled;
  final bool installNativeHost;
  final String? nativeHostName;
  final String? nativeHostStateFile;
  final String? nativeHostExecutablePath;
  final String? nativeHostHomeDirectory;
  final Set<LocalAppBridgeNativeHostBrowser> nativeHostBrowsers;
  final Set<String> allowedChromeExtensionIds;
  final Set<String> allowedFirefoxExtensionIds;
}
