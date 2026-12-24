import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uni_browser_extension_host/local_app_extension_bridge_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late MemoryLocalAppBridgeStorage storage;
  late LocalAppBridgeHost host;
  late DateTime now;

  LocalAppBridgeHostConfig testConfig({
    Set<String> trustedIds = const <String>{'transli-webex'},
  }) {
    return LocalAppBridgeHostConfig(
      appId: 'transli',
      serverName: 'Transli Desktop',
      portStart: 14555,
      portEnd: 14570,
      pairingAuthorizationTtl: const Duration(minutes: 2),
      trustedExtensionIds: trustedIds,
      supportedFeatures: const <String>[
        kLocalAppBridgeFeaturePing,
        kLocalAppBridgeFeatureStatus,
        kLocalAppBridgeFeatureWebsocket,
        kLocalAppBridgeFeatureControlPlaneV2,
        kLocalAppBridgeFeatureAppleOcr,
        kLocalAppBridgeFeatureImageOcr,
      ],
    );
  }

  setUp(() {
    storage = MemoryLocalAppBridgeStorage();
    now = DateTime.utc(2026, 12, 1);
    host = LocalAppBridgeHost(
      config: testConfig(),
      storage: storage,
      now: () => now,
    );
  });

  tearDown(() async {
    await host.resetForTesting();
    host.dispose();
  });

  test('discovers server info on the first free loopback port', () async {
    await host.start();

    expect(host.isInitialized, isTrue);
    expect(host.serverPort, isNotNull);
    expect(host.supportedFeatures, contains(kLocalAppBridgeFeatureAppleOcr));

    final response = await HttpClient().getUrl(
      Uri.parse('http://127.0.0.1:${host.serverPort}/server-info'),
    );
    final httpResponse = await response.close();
    final body = jsonDecode(
      await utf8.decodeStream(httpResponse),
    ) as Map<String, dynamic>;

    expect(httpResponse.statusCode, HttpStatus.ok);
    expect(body['app_id'], 'transli');
    expect(body['server_name'], 'Transli Desktop');
    expect(body['ws_url'], 'ws://127.0.0.1:${host.serverPort}/ws');
    expect(body['auth_challenge'], isA<String>());
    expect(
      (body['supported_features'] as List<dynamic>),
      contains('apple_ocr'),
    );
  });

  test('separates authenticated transport identity from RPC data', () async {
    const uuid = '11111111-2222-4333-8444-555555555555';
    final received = <Map<String, dynamic>>[];
    host.registerHandler('config_report', (request) async {
      expect(request.extension?.extensionUuid, uuid);
      received.add(request.data);
      return LocalAppBridgeReply.ok();
    });
    host.authorizeNextPairing();
    await host.start();
    final info = await _readServerInfo(host.serverPort!);
    final socket = await _connectExtension(info);
    final replies = _replyQueue(socket);
    addTearDown(() async {
      await replies.close();
      await socket.close();
    });
    final metadata = <String, Object?>{
      'extension_id': 'transli-webex',
      'extension_uuid': uuid,
      'timestamp': now.millisecondsSinceEpoch,
    };
    Future<Map<String, dynamic>> report(String id, Map<String, Object?> data) =>
        _roundTrip(socket, replies, {
          'id': id,
          'type': 'config_report',
          'data': data,
        });
    final guest = await report('guest', {...metadata, 'version': 1});
    expect(guest['error'], 'unauthenticated');
    final auth = await _authenticate(host, socket, replies, uuid: uuid);
    expect(auth['success'], isTrue);
    final accepted = await report('accepted', {...metadata, 'version': 1});
    expect(accepted['success'], isTrue);
    expect(received.single, {'version': 1});
    final invalid = [
      {...metadata, 'extension_id': 'another-extension'},
      {...metadata, 'extension_uuid': 'another-instance'},
      {...metadata, 'timestamp': -1},
      {...metadata, 'timestamp': 'invalid'},
    ];
    for (var index = 0; index < invalid.length; index++) {
      final rejected = await report('invalid-$index', invalid[index]);
      expect(rejected['error'], 'invalid_request');
    }
    expect(received.length, 1);
    final bare = await report('bare', {'version': 2, 'timestamp': 7});
    expect(bare['success'], isTrue);
    expect(received.last, {'version': 2, 'timestamp': 7});
  });

  test('allows chrome-extension CORS on server-info', () async {
    await host.start();
    const origin = 'chrome-extension://abcdefghijklmnopqrstuvwxyzabcdef';
    final request = await HttpClient().getUrl(
      Uri.parse('http://127.0.0.1:${host.serverPort}/server-info'),
    );
    request.headers.set('origin', origin);
    final httpResponse = await request.close();
    await httpResponse.drain<void>();
    expect(httpResponse.statusCode, HttpStatus.ok);
    expect(httpResponse.headers.value('access-control-allow-origin'), origin);
  });

  test('authenticates a registered extension and routes image_ocr', () async {
    host.registerHandler(kLocalAppBridgeMessageImageOcr, (request) async {
      expect(request.data['image_data_url'], 'data:image/png;base64,abc');
      return LocalAppBridgeReply.ok(<String, Object?>{
        'regions': <Map<String, Object?>>[
          <String, Object?>{
            'text': 'Hello',
            'box': <List<int>>[
              <int>[0, 0],
              <int>[10, 0],
              <int>[10, 8],
              <int>[0, 8],
            ],
            'confidence': 0.9,
          },
        ],
      });
    });
    host.authorizeNextPairing();
    await host.start();

    final info = await _readServerInfo(host.serverPort!);
    final socket = await _connectExtension(info);
    final replies = _replyQueue(socket);
    addTearDown(() async {
      await replies.close();
      await socket.close();
    });

    final token = 'token-one-token-two';
    final extensionId = 'transli-webex';
    final extensionUuid = '11111111-2222-4333-8444-555555555555';
    final challenge = info['auth_challenge'] as String;
    final hmac = Hmac(sha256, utf8.encode(token));
    final response = hmac
        .convert(utf8.encode('$challenge:$extensionUuid:$extensionId'))
        .toString();

    final auth = await _roundTrip(socket, replies, <String, Object?>{
      'id': 'auth-1',
      'type': 'auth',
      'data': <String, Object?>{
        'extension_id': extensionId,
        'extension_uuid': extensionUuid,
        'auth_mode': 'register',
        'token': token,
        'response': response,
        'browser_name': 'chrome',
        'name': 'TransliWebEx',
        'version': '1.0.0',
      },
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
    expect(auth['success'], isTrue);
    expect((auth['data'] as Map<String, dynamic>)['authenticated'], isTrue);
    expect(host.isConnected, isTrue);

    final ocr = await _roundTrip(socket, replies, <String, Object?>{
      'id': 'ocr-1',
      'type': 'image_ocr',
      'data': <String, Object?>{'image_data_url': 'data:image/png;base64,abc'},
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
    expect(ocr['success'], isTrue);
    final regions =
        ((ocr['data'] as Map<String, dynamic>)['regions'] as List<dynamic>);
    expect(regions, isNotEmpty);
    expect((regions.first as Map<String, dynamic>)['text'], 'Hello');
  });

  test('broadcasts events to authenticated clients only', () async {
    host.authorizeNextPairing();
    await host.start();
    final info = await _readServerInfo(host.serverPort!);
    final authenticated = await _connectExtension(info);
    final unauthenticated = await _connectExtension(info);
    final authReplies = _replyQueue(authenticated);
    final guestReplies = _replyQueue(unauthenticated);
    addTearDown(() async {
      await authReplies.close();
      await guestReplies.close();
      await authenticated.close();
      await unauthenticated.close();
    });

    final token = 'token-one-token-two';
    const extensionId = 'transli-webex';
    const extensionUuid = '11111111-2222-4333-8444-555555555555';
    final hmac = Hmac(sha256, utf8.encode(token));
    final response = hmac
        .convert(
          utf8.encode('${info['auth_challenge']}:$extensionUuid:$extensionId'),
        )
        .toString();
    final auth = await _roundTrip(authenticated, authReplies, <String, Object?>{
      'id': 'auth-broadcast',
      'type': 'auth',
      'data': <String, Object?>{
        'extension_id': extensionId,
        'extension_uuid': extensionUuid,
        'auth_mode': 'register',
        'token': token,
        'response': response,
        'browser_name': 'chrome',
      },
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
    expect(auth['success'], isTrue);

    expect(
      host.broadcastToAuthenticatedClients(<String, Object?>{
        'type': 'SYNC_INTERCEPT_CONFIG',
        'id': 'push-1',
        'data': <String, Object?>{'enabled': true},
      }),
      1,
    );
    final pushed = await authReplies.next().timeout(const Duration(seconds: 3));
    expect(pushed['type'], 'SYNC_INTERCEPT_CONFIG');
    await expectLater(
      guestReplies.next().timeout(const Duration(milliseconds: 200)),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('rejects first registration until pairing is authorized', () async {
    await host.start();
    final info = await _readServerInfo(host.serverPort!);
    final socket = await _connectExtension(info);
    final replies = _replyQueue(socket);
    addTearDown(() async {
      await replies.close();
      await socket.close();
    });

    final token = 'token-one-token-two';
    final extensionId = 'transli-webex';
    final extensionUuid = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
    final challenge = info['auth_challenge'] as String;
    final hmac = Hmac(sha256, utf8.encode(token));
    final response = hmac
        .convert(utf8.encode('$challenge:$extensionUuid:$extensionId'))
        .toString();

    final auth = await _roundTrip(socket, replies, <String, Object?>{
      'id': 'auth-2',
      'type': 'auth',
      'data': <String, Object?>{
        'extension_id': extensionId,
        'extension_uuid': extensionUuid,
        'auth_mode': 'register',
        'token': token,
        'response': response,
      },
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
    expect(auth['success'], isFalse);
    expect(auth['error'], 'pairing_authorization_required');
    expect(host.isConnected, isFalse);
  });

  test('supports explicit code-less approval for existing callers', () async {
    host.authorizeNextPairing();
    await host.start();
    final info = await _readServerInfo(host.serverPort!);
    final socket = await _connectExtension(info);
    final replies = _replyQueue(socket);
    addTearDown(() async {
      await replies.close();
      await socket.close();
    });

    const token = 'token-one-token-two';
    const extensionId = 'transli-webex';
    const extensionUuid = 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff';
    final challenge = info['auth_challenge'] as String;
    final hmac = Hmac(sha256, utf8.encode(token));
    final response = hmac
        .convert(utf8.encode('$challenge:$extensionUuid:$extensionId'))
        .toString();

    final auth = await _roundTrip(socket, replies, <String, Object?>{
      'id': 'auth-open',
      'type': 'auth',
      'data': <String, Object?>{
        'extension_id': extensionId,
        'extension_uuid': extensionUuid,
        'auth_mode': 'register',
        'token': token,
        'response': response,
      },
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    });
    expect(auth['success'], isTrue);
    expect((auth['data'] as Map<String, dynamic>)['authenticated'], isTrue);
  });

  test('keeps the registration code private and consumes it once', () async {
    await host.start();
    final code = host.issuePairingCode();
    final info = await _readServerInfo(host.serverPort!);
    final socket = await _connectExtension(info);
    final replies = _replyQueue(socket);
    addTearDown(socket.close);

    expect(host.activeRegistrationCode, code);
    expect(info['pairing_code'], host.pairingCode);
    expect(jsonEncode(info), isNot(contains(code)));

    final denied = await _authenticate(
      host,
      socket,
      replies,
      uuid: 'first-extension',
      pairingCode: 'incorrect-code',
    );
    expect(denied['error'], 'pairing_authorization_required');
    expect(host.activeRegistrationCode, code);

    var handlerCalls = 0;
    host.registerHandler(kLocalAppBridgeMessageImageOcr, (_) async {
      handlerCalls += 1;
      return LocalAppBridgeReply.ok(const {});
    });
    for (final type in ['ping', 'status', 'image_ocr']) {
      final response = await _roundTrip(socket, replies, {
        'id': type,
        'type': type,
      });
      expect(response['error'], 'unauthenticated');
    }
    expect(handlerCalls, 0);

    final registered = await _authenticate(
      host,
      socket,
      replies,
      uuid: 'first-extension',
      pairingCode: code,
    );
    expect(registered['success'], isTrue);
    expect(host.activeRegistrationCode, isNull);

    final secondSocket = await _connectExtension(info);
    final secondReplies = _replyQueue(secondSocket);
    addTearDown(secondSocket.close);
    final replay = await _authenticate(
      host,
      secondSocket,
      secondReplies,
      uuid: 'second-extension',
      pairingCode: code,
    );
    expect(replay['error'], 'pairing_authorization_required');

    final reconnected = await _authenticate(
      host,
      secondSocket,
      secondReplies,
      uuid: 'first-extension',
      mode: 'reconnect',
    );
    expect(reconnected['success'], isTrue);
    expect(reconnected['data'], {'authenticated': true});
    final ocr = await _roundTrip(secondSocket, secondReplies, {
      'id': 'ocr-reconnect',
      'type': 'image_ocr',
    });
    expect(ocr['success'], isTrue);
    expect(handlerCalls, 1);
  });

  test(
    'signs an authenticated reconnect with the actual listening port',
    () async {
      const uuid = 'reconnect-proof-installation';
      const extensionId = 'transli-webex';
      final nonce = '0123456789abcdef' * 4;
      final proofHost = LocalAppBridgeHost(
        config: const LocalAppBridgeHostConfig(
          appId: 'transli',
          serverName: 'Transli Desktop',
          portStart: 0,
          portEnd: 0,
        ),
        storage: storage,
      );
      addTearDown(() async {
        await proofHost.stop();
        proofHost.dispose();
      });
      await proofHost.start();
      final port = proofHost.serverPort!;
      final info = await _readServerInfo(port);
      final registrationSocket = await _connectExtension(info);
      addTearDown(registrationSocket.close);

      final registration = await _authenticate(
        proofHost,
        registrationSocket,
        _replyQueue(registrationSocket),
        uuid: uuid,
        pairingCode: proofHost.issuePairingCode(),
        extraData: {'server_proof_nonce': nonce},
      );
      expect(registration['success'], isTrue);
      expect(registration['data'], {'authenticated': true});

      final socket = await _connectExtension(info);
      final replies = _replyQueue(socket);
      addTearDown(socket.close);
      final rejected = await _authenticate(
        proofHost,
        socket,
        replies,
        uuid: uuid,
        mode: 'reconnect',
        extraData: {'server_proof_nonce': nonce, 'response': 'invalid'},
      );
      expect(rejected['error'], 'auth_rejected');
      expect(rejected['data'], {
        'authenticated': false,
        'reason': 'auth_rejected',
      });

      final reconnectInfo = await _readServerInfo(port);
      final reconnected = await _authenticate(
        proofHost,
        socket,
        replies,
        uuid: uuid,
        mode: 'reconnect',
        serverInfo: reconnectInfo,
        extraData: {
          'server_proof_nonce': nonce,
          'token': 'ignored-request-token',
          'app_id': 'unverified-app-id',
          'server_id': 'unverified-server-id',
          'public_key_fingerprint': 'unverified-fingerprint',
          'port': 0,
        },
      );
      final proofMessage = jsonEncode(<Object?>[
        'local-app-bridge/reconnect-server/v1',
        reconnectInfo['auth_challenge'],
        nonce,
        uuid,
        extensionId,
        reconnectInfo['app_id'],
        reconnectInfo['server_id'],
        reconnectInfo['public_key_fingerprint'],
        port,
      ]);
      final expectedProof = Hmac(
        sha256,
        utf8.encode('test-token'),
      ).convert(utf8.encode(proofMessage)).toString();
      expect(reconnected['success'], isTrue);
      expect(reconnected['data'], {
        'authenticated': true,
        'server_proof': expectedProof,
      });
    },
  );

  test('rejects explicitly malformed reconnect proof nonces', () async {
    await host.start();
    final socket = await _connectExtension(
      await _readServerInfo(host.serverPort!),
    );
    final replies = _replyQueue(socket);
    addTearDown(socket.close);

    for (final nonce in <Object?>[
      null,
      123,
      'a' * 63,
      'A' * 64,
      'g' * 64,
      'a' * 64 + '\n',
    ]) {
      final rejected = await _authenticate(
        host,
        socket,
        replies,
        uuid: 'invalid-reconnect-proof-nonce',
        mode: 'reconnect',
        extraData: {'server_proof_nonce': nonce},
      );
      expect(rejected['error'], 'invalid_auth');
      expect(rejected['data'], {
        'authenticated': false,
        'reason': 'invalid_auth',
      });
    }
  });

  test('expires the one-time code at the two-minute boundary', () async {
    await host.start();
    final code = host.issuePairingCode();
    now = now.add(const Duration(minutes: 2));
    final socket = await _connectExtension(
      await _readServerInfo(host.serverPort!),
    );
    final replies = _replyQueue(socket);
    addTearDown(socket.close);

    expect(host.activeRegistrationCode, isNull);
    final denied = await _authenticate(
      host,
      socket,
      replies,
      uuid: 'expired-extension',
      pairingCode: code,
    );
    expect(denied['error'], 'pairing_authorization_required');
  });

  test(
    'authenticates after server-info is fetched with a chrome-extension Origin',
    () async {
      host.authorizeNextPairing();
      await host.start();

      final request = await HttpClient().getUrl(
        Uri.parse('http://127.0.0.1:${host.serverPort}/server-info'),
      );
      request.headers.set(
        'origin',
        'chrome-extension://abcdefghijklmnopqrstuvwxyzabcdef',
      );
      final httpResponse = await request.close();
      final info = jsonDecode(
        await utf8.decodeStream(httpResponse),
      ) as Map<String, dynamic>;

      final socket = await WebSocket.connect(
        info['ws_url'] as String,
        headers: <String, dynamic>{
          'Origin': 'chrome-extension://abcdefghijklmnopqrstuvwxyzabcdef',
        },
      );
      final replies = _replyQueue(socket);
      addTearDown(() async {
        await replies.close();
        await socket.close();
      });

      const token = 'token-one-token-two';
      const extensionId = 'abcdefghijklmnopqrstuvwxyzabcdef';
      const extensionUuid = '11111111-2222-4333-8444-555555555555';
      final challenge = info['auth_challenge'] as String;
      final hmac = Hmac(sha256, utf8.encode(token));
      final response = hmac
          .convert(utf8.encode('$challenge:$extensionUuid:$extensionId'))
          .toString();

      final auth = await _roundTrip(socket, replies, <String, Object?>{
        'id': 'auth-origin',
        'type': 'auth',
        'data': <String, Object?>{
          'extension_id': extensionId,
          'extension_uuid': extensionUuid,
          'auth_mode': 'register',
          'token': token,
          'response': response,
          'browser_name': 'chrome',
          'name': 'TransliWebEx',
          'version': '1.0.0',
        },
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      expect(auth['success'], isTrue);
      expect((auth['data'] as Map<String, dynamic>)['authenticated'], isTrue);
    },
  );

  test('requires a valid extension origin to open the socket', () async {
    host.authorizeNextPairing();
    await host.start();
    final info = await _readServerInfo(host.serverPort!);
    final wsUrl = info['ws_url'] as String;
    const chromeOrigin = 'chrome-extension://abcdefghijklmnopqrstuvwxyzabcdef';

    final accepted = await WebSocket.connect(
      wsUrl,
      headers: <String, dynamic>{'Origin': chromeOrigin},
    );
    addTearDown(accepted.close);
    expect(accepted.readyState, WebSocket.open);

    await expectLater(
      WebSocket.connect(wsUrl),
      throwsA(isA<WebSocketException>()),
    );
    await expectLater(
      WebSocket.connect(
        wsUrl,
        headers: <String, dynamic>{'Origin': 'https://evil.example'},
      ),
      throwsA(isA<Object>()),
    );
    await expectLater(
      WebSocket.connect(wsUrl, headers: {'Origin': 'chrome-extension://'}),
      throwsA(isA<WebSocketException>()),
    );
  });

  test('a Chromium-only host rejects Firefox and Safari origins', () async {
    final chromiumHost = LocalAppBridgeHost(
      config: const LocalAppBridgeHostConfig(
        appId: 'transli',
        serverName: 'Transli Desktop',
        portStart: 0,
        portEnd: 0,
        allowedExtensionOriginSchemes: {'chrome-extension'},
      ),
      storage: MemoryLocalAppBridgeStorage(),
    );
    addTearDown(() async {
      await chromiumHost.stop();
      chromiumHost.dispose();
    });
    await chromiumHost.start();
    final info = await _readServerInfo(chromiumHost.serverPort!);
    final url = info['ws_url'] as String;

    final socket = await WebSocket.connect(
      url,
      headers: {
        'Origin': 'chrome-extension://abcdefghijklmnopabcdefghijklmnop',
      },
    );
    addTearDown(socket.close);
    expect(socket.readyState, WebSocket.open);
    for (final scheme in ['moz-extension', 'safari-web-extension']) {
      await expectLater(
        WebSocket.connect(url, headers: {'Origin': '$scheme://extension-id'}),
        throwsA(isA<WebSocketException>()),
      );
    }
  });

  test(
    'Firefox registration and reconnect bind the internal browser origin',
    () async {
      const extensionId = 'example@example.org';
      const uuid = 'firefox-installation';
      const origin = 'moz-extension://6da491ff-8aaa-42d5-9d0b-79889ee2f5cc';
      await host.start();
      final info = await _readServerInfo(host.serverPort!);
      final socket = await _connectExtension(info, origin: origin);
      final replies = _replyQueue(socket);
      addTearDown(() async {
        await replies.close();
        await socket.close();
      });

      final registration = await _authenticate(
        host,
        socket,
        replies,
        uuid: uuid,
        extensionId: extensionId,
        pairingCode: host.issuePairingCode(),
      );
      expect(registration['success'], isTrue);

      final reconnectSocket = await _connectExtension(info, origin: origin);
      final reconnectReplies = _replyQueue(reconnectSocket);
      addTearDown(() async {
        await reconnectReplies.close();
        await reconnectSocket.close();
      });
      final reconnect = await _authenticate(
        host,
        reconnectSocket,
        reconnectReplies,
        uuid: uuid,
        extensionId: extensionId,
        mode: 'reconnect',
      );
      expect(reconnect['success'], isTrue);

      final otherSocket = await _connectExtension(
        info,
        origin: 'moz-extension://3adc01ef-22cd-4910-a52a-79410812d199',
      );
      final otherReplies = _replyQueue(otherSocket);
      addTearDown(() async {
        await otherReplies.close();
        await otherSocket.close();
      });
      final otherOrigin = await _authenticate(
        host,
        otherSocket,
        otherReplies,
        uuid: uuid,
        extensionId: extensionId,
        mode: 'reconnect',
      );
      expect(otherOrigin['error'], 'origin_rejected');
    },
  );

  test(
    'legacy Firefox credentials record the origin on authenticated reconnect',
    () async {
      const extensionId = 'legacy@example.org';
      const uuid = 'existing-firefox-installation';
      const origin = 'moz-extension://5d37aaf7-d726-4622-986f-4211bc83f886';
      final key = '${testConfig().pairingPrefix}$uuid';
      await storage.write(
        key,
        jsonEncode({'extensionId': extensionId, 'token': 'test-token'}),
      );
      await host.start();
      final info = await _readServerInfo(host.serverPort!);
      final socket = await _connectExtension(info, origin: origin);
      final replies = _replyQueue(socket);
      addTearDown(() async {
        await replies.close();
        await socket.close();
      });

      final reconnect = await _authenticate(
        host,
        socket,
        replies,
        uuid: uuid,
        extensionId: extensionId,
        mode: 'reconnect',
      );
      expect(reconnect['success'], isTrue);
      final record =
          jsonDecode((await storage.read(key))!) as Map<String, dynamic>;
      expect(record['origin'], origin);
    },
  );

  test(
    'a restricted host accepts only its configured Chromium origins',
    () async {
      const allowedId = 'abcdefghijklmnopabcdefghijklmnop';
      final restrictedHost = LocalAppBridgeHost(
        config: const LocalAppBridgeHostConfig(
          appId: 'transli',
          serverName: 'Transli Desktop',
          portStart: 0,
          portEnd: 0,
          allowedExtensionOriginSchemes: {'chrome-extension'},
          restrictChromeExtensionOrigins: true,
          allowedChromeExtensionIds: {allowedId},
        ),
        storage: MemoryLocalAppBridgeStorage(),
      );
      addTearDown(() async {
        await restrictedHost.stop();
        restrictedHost.dispose();
      });
      await restrictedHost.start();
      final info = await _readServerInfo(restrictedHost.serverPort!);
      final url = info['ws_url'] as String;

      final socket = await WebSocket.connect(
        url,
        headers: {'Origin': 'chrome-extension://$allowedId'},
      );
      addTearDown(socket.close);
      expect(socket.readyState, WebSocket.open);
      await expectLater(
        WebSocket.connect(
          url,
          headers: {
            'Origin': 'chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          },
        ),
        throwsA(isA<WebSocketException>()),
      );
    },
  );

  test(
    'automatic pairing rejects untrusted fingerprints and accepts trusted ones',
    () async {
      final autoHost = LocalAppBridgeHost(
        config: const LocalAppBridgeHostConfig(
          appId: 'transli',
          serverName: 'Transli Desktop',
          portStart: 14571,
          portEnd: 14585,
          trustedExtensionIds: <String>{'transli-webex'},
          trustedContentFingerprints: <String>{},
          automaticPairingEnabled: true,
        ),
        storage: MemoryLocalAppBridgeStorage(),
      );
      autoHost.setTrustedContentFingerprints(<String>{'b' * 64});
      await autoHost.start();
      addTearDown(() async {
        await autoHost.resetForTesting();
        autoHost.dispose();
      });

      final info = await _readServerInfo(autoHost.serverPort!);
      const extensionId = 'abcdefghijklmnopqrstuvwxyzabcdef';
      const origin = 'chrome-extension://$extensionId';
      final socket = await WebSocket.connect(
        info['ws_url'] as String,
        headers: <String, dynamic>{'Origin': origin},
      );
      final replies = _replyQueue(socket);
      addTearDown(() async {
        await replies.close();
        await socket.close();
      });

      const token = 'token-one-token-two';
      const uuid = '33333333-4444-4555-8666-777777777777';
      final response = Hmac(sha256, utf8.encode(token))
          .convert(utf8.encode('${info['auth_challenge']}:$uuid:$extensionId'))
          .toString();

      final rejected = await _roundTrip(socket, replies, <String, Object?>{
        'id': 'auto-reject',
        'type': 'auth',
        'data': <String, Object?>{
          'extension_id': extensionId,
          'extension_uuid': uuid,
          'auth_mode': 'register',
          'token': token,
          'response': response,
          'manifest_fingerprint': 'a' * 64,
          'content_fingerprint': 'f' * 64,
        },
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      expect(rejected['success'], isFalse);
      expect(rejected['error'], 'pairing_authorization_required');

      final secondInfo = await _readServerInfo(autoHost.serverPort!);
      final secondResponse = Hmac(sha256, utf8.encode(token))
          .convert(
            utf8.encode('${secondInfo['auth_challenge']}:$uuid:$extensionId'),
          )
          .toString();

      final accepted = await _roundTrip(socket, replies, <String, Object?>{
        'id': 'auto-accept',
        'type': 'auth',
        'data': <String, Object?>{
          'extension_id': extensionId,
          'extension_uuid': uuid,
          'auth_mode': 'register',
          'token': token,
          'response': secondResponse,
          'manifest_fingerprint': 'a' * 64,
          'content_fingerprint': 'b' * 64,
        },
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      expect(accepted['success'], isTrue);
    },
  );

  test(
    'setTrustedExtensionIds permits automatic pairing across content changes',
    () async {
      const trustedId = 'abcdefghijklmnopqrstuvwxyzabcdef';
      const untrustedId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      final autoHost = LocalAppBridgeHost(
        config: const LocalAppBridgeHostConfig(
          appId: 'vget',
          serverName: 'VGet Desktop',
          portStart: 14586,
          portEnd: 14600,
          trustedExtensionIds: <String>{},
          trustedContentFingerprints: <String>{},
          automaticPairingEnabled: true,
        ),
        storage: MemoryLocalAppBridgeStorage(),
      );
      autoHost.setTrustedExtensionIds(<String>{trustedId});
      await autoHost.start();
      addTearDown(() async {
        await autoHost.resetForTesting();
        autoHost.dispose();
      });

      final info = await _readServerInfo(autoHost.serverPort!);
      const token = 'token-one-token-two';
      const uuid = '44444444-5555-4666-8777-888888888888';

      final untrustedSocket = await WebSocket.connect(
        info['ws_url'] as String,
        headers: const <String, dynamic>{'Origin': 'chrome-extension://$untrustedId'},
      );
      final untrustedReplies = _replyQueue(untrustedSocket);
      addTearDown(() async {
        await untrustedReplies.close();
        await untrustedSocket.close();
      });
      final untrustedResponse = Hmac(sha256, utf8.encode(token))
          .convert(utf8.encode('${info['auth_challenge']}:$uuid:$untrustedId'))
          .toString();
      final rejected = await _roundTrip(untrustedSocket, untrustedReplies, <String, Object?>{
        'id': 'untrusted-id',
        'type': 'auth',
        'data': <String, Object?>{
          'extension_id': untrustedId,
          'extension_uuid': uuid,
          'auth_mode': 'register',
          'token': token,
          'response': untrustedResponse,
          'manifest_fingerprint': 'a' * 64,
          'content_fingerprint': 'f' * 64,
        },
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      expect(rejected['success'], isFalse);
      expect(rejected['error'], 'pairing_authorization_required');

      final trustedSocket = await WebSocket.connect(
        info['ws_url'] as String,
        headers: const <String, dynamic>{'Origin': 'chrome-extension://$trustedId'},
      );
      final trustedReplies = _replyQueue(trustedSocket);
      addTearDown(() async {
        await trustedReplies.close();
        await trustedSocket.close();
      });
      final secondInfo = await _readServerInfo(autoHost.serverPort!);
      final trustedResponse = Hmac(sha256, utf8.encode(token))
          .convert(
            utf8.encode('${secondInfo['auth_challenge']}:$uuid:$trustedId'),
          )
          .toString();
      final accepted = await _roundTrip(trustedSocket, trustedReplies, <String, Object?>{
        'id': 'trusted-id',
        'type': 'auth',
        'data': <String, Object?>{
          'extension_id': trustedId,
          'extension_uuid': uuid,
          'auth_mode': 'register',
          'token': token,
          'response': trustedResponse,
          'manifest_fingerprint': 'a' * 64,
          'content_fingerprint': 'f' * 64,
        },
        'timestamp': DateTime.now().toUtc().toIso8601String(),
      });
      expect(accepted['success'], isTrue);
    },
  );

  test(
    'transient storage read failure does not overwrite persisted server identity',
    () async {
      final flakyStorage = _FlakyReadStorage(
        initialValues: const <String, String>{
          'extension_identity:v1:server_id': 'persisted-server-id',
          'extension_identity:v1:public_key_fingerprint': 'persisted-pubkey',
        },
      );
      final resilientHost = LocalAppBridgeHost(
        config: const LocalAppBridgeHostConfig(
          appId: 'vget',
          serverName: 'VGet Desktop',
          portStart: 14601,
          portEnd: 14615,
        ),
        storage: flakyStorage,
      );
      addTearDown(() async {
        await resilientHost.resetForTesting();
        resilientHost.dispose();
      });

      flakyStorage.throwOnRead = true;
      await resilientHost.start();
      expect(resilientHost.isInitialized, isTrue);
      expect(flakyStorage.writes, 0);
      expect(
        flakyStorage.snapshot['extension_identity:v1:server_id'],
        'persisted-server-id',
      );
      expect(
        flakyStorage.snapshot['extension_identity:v1:public_key_fingerprint'],
        'persisted-pubkey',
      );

      await resilientHost.stop();
      flakyStorage.throwOnRead = false;
      await resilientHost.start();
      final info = await _readServerInfo(resilientHost.serverPort!);
      expect(info['server_id'], 'persisted-server-id');
      expect(info['public_key_fingerprint'], 'persisted-pubkey');
    },
  );
}

class _FlakyReadStorage extends MemoryLocalAppBridgeStorage {
  _FlakyReadStorage({super.initialValues});

  bool throwOnRead = false;
  int writes = 0;

  @override
  Future<String?> read(String key) async {
    if (throwOnRead) {
      throw StateError('transient storage failure');
    }
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    writes += 1;
    await super.write(key, value);
  }
}

Future<WebSocket> _connectExtension(
  Map<String, dynamic> info, {
  String origin = 'chrome-extension://transli-webex',
}) {
  return WebSocket.connect(
    info['ws_url'] as String,
    headers: {'Origin': origin},
  );
}

Future<Map<String, dynamic>> _authenticate(
  LocalAppBridgeHost host,
  WebSocket socket,
  _ReplyQueue replies, {
  required String uuid,
  String extensionId = 'transli-webex',
  String? pairingCode,
  String mode = 'register',
  Map<String, dynamic>? serverInfo,
  Map<String, Object?> extraData = const {},
}) async {
  final info = serverInfo ?? await _readServerInfo(host.serverPort!);
  const token = 'test-token';
  final signature = Hmac(sha256, utf8.encode(token))
      .convert(utf8.encode('${info['auth_challenge']}:$uuid:$extensionId'))
      .toString();
  return _roundTrip(socket, replies, {
    'id': '$mode-$uuid',
    'type': 'auth',
    'data': <String, Object?>{
      'extension_id': extensionId,
      'extension_uuid': uuid,
      'auth_mode': mode,
      'response': signature,
      if (mode == 'register') 'token': token,
      if (pairingCode != null) 'pairing_code': pairingCode,
      ...extraData,
    },
  });
}

Future<Map<String, dynamic>> _readServerInfo(int port) async {
  final request = await HttpClient().getUrl(
    Uri.parse('http://127.0.0.1:$port/server-info'),
  );
  final response = await request.close();
  return jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;
}

class _ReplyQueue {
  _ReplyQueue(WebSocket socket) {
    socket.listen((raw) {
      final text = raw is String ? raw : utf8.decode(raw as List<int>);
      add(jsonDecode(text) as Map<String, dynamic>);
    });
  }

  final List<Map<String, dynamic>> _buffer = <Map<String, dynamic>>[];
  final List<Completer<Map<String, dynamic>>> _waiters =
      <Completer<Map<String, dynamic>>>[];

  void add(Map<String, dynamic> value) {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete(value);
      return;
    }
    _buffer.add(value);
  }

  Future<Map<String, dynamic>> next() {
    if (_buffer.isNotEmpty) {
      return Future<Map<String, dynamic>>.value(_buffer.removeAt(0));
    }
    final completer = Completer<Map<String, dynamic>>();
    _waiters.add(completer);
    return completer.future;
  }

  Future<void> close() async {}
}

_ReplyQueue _replyQueue(WebSocket socket) => _ReplyQueue(socket);

Future<Map<String, dynamic>> _roundTrip(
  WebSocket socket,
  _ReplyQueue replies,
  Map<String, Object?> message,
) async {
  socket.add(jsonEncode(message));
  return replies.next().timeout(const Duration(seconds: 3));
}
