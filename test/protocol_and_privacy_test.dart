import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taler/backend/taler_client.dart';
import 'package:taler/core/media/taler_media_cache.dart';
import 'package:taler/core/platform/taler_native_bridge.dart';
import 'package:taler/core/privacy/privacy_firewall.dart';
import 'package:taler/core/privacy/privacy_settings.dart';
import 'package:taler/core/privacy/spoof_profile.dart';
import 'package:taler/core/privacy/spoofing_service.dart';
import 'package:taler/core/protocol/lz4.dart';
import 'package:taler/core/protocol/msgpack.dart';
import 'package:taler/core/protocol/opcode.dart';
import 'package:taler/core/protocol/packet.dart';
import 'package:taler/core/storage/local_store.dart';
import 'package:taler/core/storage/taler_models.dart';
import 'package:taler/main.dart';
import 'package:taler/ui/theme/chat_tokens.dart';
import 'package:taler/ui/widgets/message_bubble.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TalerMsgpack', () {
    test('roundtrips maps, lists, integers, strings, floats, bools and binary',
        () {
      final original = <String, dynamic>{
        'nullVal': null,
        'boolTrue': true,
        'boolFalse': false,
        'smallPos': 42,
        'smallNeg': -17,
        'neg16': -12345,
        'pos64': 0x123456789ABCDEF0,
        'neg64': -9876543210123,
        'floatVal': 3.14159265,
        'cyrillic': 'Привет, Taler! Без телеметрии и слежки.',
        'list': <dynamic>[1, 'два', false, <String, dynamic>{'nested': 99}],
        'bytes': Uint8List.fromList(<int>[0, 1, 127, 128, 255]),
      };

      final encoded = TalerMsgpack.encode(original);
      final decoded = TalerMsgpack.decode(encoded) as Map;

      expect(decoded['nullVal'], isNull);
      expect(decoded['boolTrue'], isTrue);
      expect(decoded['boolFalse'], isFalse);
      expect(decoded['smallPos'], 42);
      expect(decoded['smallNeg'], -17);
      expect(decoded['neg16'], -12345);
      expect(decoded['pos64'], 0x123456789ABCDEF0);
      expect(decoded['neg64'], -9876543210123);
      expect(decoded['floatVal'], closeTo(3.14159265, 1e-7));
      expect(decoded['cyrillic'], 'Привет, Taler! Без телеметрии и слежки.');
      expect(decoded['list'], [
        1,
        'два',
        false,
        {'nested': 99},
      ]);
      expect(decoded['bytes'], orderedEquals(<int>[0, 1, 127, 128, 255]));
    });
  });

  group('TalerFraming', () {
    test('encodes 10-byte big-endian header and decodes payload accurately', () {
      final payload = <String, dynamic>{
        'chatId': 777001,
        'text': 'Сообщение без LOG и DEBUG',
      };

      final frame = TalerFraming.encode(
        cmd: CmdType.request,
        seq: 42,
        opcode: Opcode.msgSend,
        payload: payload,
      );

      expect(frame.length, greaterThan(TalerFraming.headerSize));
      expect(frame[0], TalerFraming.protocolVersion); // ver = 10
      expect(frame[1], CmdType.request); // cmd = 0
      expect((frame[2] << 8) | frame[3], 42); // seq = 42
      expect((frame[4] << 8) | frame[5], Opcode.msgSend); // opcode = 64
      expect(frame[6], 0); // compressionRatio = 0

      final declaredLen = (frame[7] << 16) | (frame[8] << 8) | frame[9];
      expect(declaredLen, frame.length - TalerFraming.headerSize);

      final decoded = TalerFraming.decode(frame);
      expect(decoded.ver, TalerFraming.protocolVersion);
      expect(decoded.cmd, CmdType.request);
      expect(decoded.seq, 42);
      expect(decoded.opcode, Opcode.msgSend);
      expect(decoded.payloadAsMap?['chatId'], 777001);
      expect(decoded.payloadAsMap?['text'], 'Сообщение без LOG и DEBUG');
    });

    test('TalerPacketReceiver reassembles concatenated and 2-byte fragmented frames', () {
      final f1 = TalerFraming.encode(
        cmd: CmdType.request,
        seq: 1,
        opcode: Opcode.ping,
        payload: const <String, dynamic>{'interactive': false},
      );
      final f2 = TalerFraming.encode(
        cmd: CmdType.ok,
        seq: 2,
        opcode: Opcode.sessionInit,
        payload: const <String, dynamic>{'callsSeed': 'seed123'},
      );

      final receiverConcat = TalerPacketReceiver();
      final combined = Uint8List.fromList([...f1, ...f2]);
      final outConcat = receiverConcat.feed(combined);
      expect(outConcat.length, 2);
      expect(outConcat[0].seq, 1);
      expect(outConcat[0].opcode, Opcode.ping);
      expect(outConcat[1].seq, 2);
      expect(outConcat[1].opcode, Opcode.sessionInit);
      expect(outConcat[1].payloadAsMap?['callsSeed'], 'seed123');

      final receiverFrag = TalerPacketReceiver();
      final reassembled = <TalerPacket>[];
      for (var i = 0; i < f2.length; i += 2) {
        final end = (i + 2 <= f2.length) ? i + 2 : f2.length;
        reassembled.addAll(receiverFrag.feed(f2.sublist(i, end)));
      }
      expect(reassembled.length, 1);
      expect(reassembled.first.seq, 2);
      expect(reassembled.first.payloadAsMap?['callsSeed'], 'seed123');
    });
  });

  group('Lz4Block', () {
    test('decompresses LZ4 block with overlapping matches and trailing literals',
        () {
      // Блок LZ4 для строки "ABCDABCDABCD!":
      // Токен 1: 0x44 -> 4 литерала ("ABCD"), затем совпадение offset=4, matchLen=4+4=8 ("ABCDABCD")
      // Токен 2: 0x10 -> 1 литерал ("!"), конец блока
      final compressed = Uint8List.fromList(<int>[
        0x44,
        0x41, 0x42, 0x43, 0x44,
        0x04, 0x00,
        0x10,
        0x21,
      ]);

      final decompressed = Lz4Block.decompress(compressed, 64);
      expect(utf8.decode(decompressed), 'ABCDABCDABCD!');
    });
  });

  group('PrivacyFirewall', () {
    test('hard-blocks telemetry/banners and enforces Ghost Mode toggles',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final settings = PrivacySettings();
      await settings.load();
      final auditLog = WireAuditLog();
      final firewall = PrivacyFirewall(settings: settings, auditLog: auditLog);

      expect(settings.blockTelemetry, isTrue);

      for (final op in <int>[
        Opcode.log,
        Opcode.debug,
        Opcode.msgGetStat,
        Opcode.bannersSync,
        Opcode.chatSuggest,
      ]) {
        final d = firewall.inspectOutgoing(op, <String, dynamic>{'x': 1});
        expect(d.allowed, isFalse);
        expect(d.verdict, AuditVerdict.blockedTelemetry);
      }

      expect(
        firewall.inspectIncoming(Opcode.notifBanners, <String, dynamic>{}),
        isFalse,
      );

      // Ghost Mode: скрытие набора текста
      await settings.setHideTyping(true);
      final typingBlocked = firewall.inspectOutgoing(
        Opcode.msgTyping,
        <String, dynamic>{'chatId': 1},
      );
      expect(typingBlocked.allowed, isFalse);
      expect(typingBlocked.verdict, AuditVerdict.blockedGhost);

      await settings.setHideTyping(false);
      final typingAllowed = firewall.inspectOutgoing(
        Opcode.msgTyping,
        <String, dynamic>{'chatId': 1},
      );
      expect(typingAllowed.allowed, isTrue);

      // Anti-Read: блокировка READ_MESSAGE
      await settings.setHideReadReceipts(true);
      final readBlocked = firewall.inspectOutgoing(
        Opcode.chatMark,
        <String, dynamic>{'type': 'READ_MESSAGE', 'chatId': 1},
      );
      expect(readBlocked.allowed, isFalse);
      expect(readBlocked.verdict, AuditVerdict.blockedGhost);

      // Обычное сообщение пропускается
      final sendAllowed = firewall.inspectOutgoing(
        Opcode.msgSend,
        <String, dynamic>{'chatId': 1, 'text': 'hello'},
      );
      expect(sendAllowed.allowed, isTrue);
      expect(sendAllowed.verdict, AuditVerdict.allowed);

      expect(settings.blockedPacketsCount, greaterThanOrEqualTo(7));
      expect(auditLog.entries, isNotEmpty);

      for (var i = 0; i < 65; i++) {
        firewall.inspectIncoming(
          Opcode.msgSend,
          <String, dynamic>{
            'chats': List<Map<String, dynamic>>.generate(
              20,
              (j) => <String, dynamic>{'id': j, 'title': 'chat-$j'},
            ),
          },
        );
      }
      expect(auditLog.entries.length, lessThanOrEqualTo(60));
    });
  });

  group('LocalStore Anti-Delete & Edit History', () {
    test('preserves deleted peer messages and tracks text revisions', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LocalStore();
      await store.init();

      const chatId = 505;
      const original = TalerMessage(
        id: 'm1',
        chatId: chatId,
        senderId: 99,
        text: 'Первая версия текста',
        time: 1000,
      );
      await store.upsertMessage(original);

      final edited = original.copyWith(text: 'Изменённая версия текста');
      await store.upsertMessage(edited, trackEditHistory: true);

      var messages = store.getMessages(chatId);
      expect(messages.length, 1);
      expect(messages.first.text, 'Изменённая версия текста');
      expect(messages.first.status, 'edited');
      expect(messages.first.editHistory.length, 1);
      expect(messages.first.editHistory.first.text, 'Первая версия текста');

      final affected = await store.markMessagesDeletedByPeer(
        chatId,
        const <String>['m1'],
        antiDeleteEnabled: true,
      );
      expect(affected, 1);

      messages = store.getMessages(chatId);
      expect(messages.length, 1);
      expect(messages.first.deletedByPeer, isTrue);
      expect(messages.first.deletedAt, isNotNull);
      expect(messages.first.text, 'Изменённая версия текста');

      // Проверка обычного удаления при выключенном Anti-Delete
      await store.upsertMessage(
        const TalerMessage(
          id: 'm2',
          chatId: chatId,
          senderId: 99,
          text: 'Временное сообщение',
          time: 2000,
        ),
      );
      await store.markMessagesDeletedByPeer(
        chatId,
        const <String>['m2'],
        antiDeleteEnabled: false,
      );
      await store.flush();
      expect(store.getMessages(chatId).any((m) => m.id == 'm2'), isFalse);
    });
  });

  group('SpoofProfile & PrivacySettings', () {
    test('toHandshakeUserAgent normalizes ANDROID/IOS presets and respects forceWeb', () {
      const androidProfile = SpoofProfile(
        presetId: 'pixel_9',
        label: 'Pixel 9 Pro',
        deviceType: 'ANDROID',
        pushDeviceType: 'GCM',
        deviceName: 'Google Pixel 9 Pro',
        osVersion: 'Android 15',
        screen: '1280x2856',
        timezone: 'Europe/Moscow',
        locale: 'ru',
        userAgent: 'Mozilla/5.0',
        appVersion: '25.8.0',
        buildNumber: 250800,
        arch: 'arm64-v8a',
        deviceId: 'dev-1',
        instanceId: 'inst-1',
        clientSessionId: 101,
      );

      final iosPreset = SpoofingService.presets.firstWhere(
        (p) => p.deviceType == 'IOS',
      );
      final iosProfile = SpoofProfile(
        presetId: iosPreset.id,
        label: iosPreset.label,
        deviceType: iosPreset.deviceType,
        pushDeviceType: iosPreset.pushDeviceType,
        deviceName: iosPreset.deviceName,
        osVersion: iosPreset.osVersion,
        screen: iosPreset.screen,
        timezone: iosPreset.timezone,
        locale: iosPreset.locale,
        userAgent: iosPreset.userAgent,
        appVersion: iosPreset.appVersion,
        buildNumber: iosPreset.buildNumber,
        arch: 'arm64',
        deviceId: 'dev-2',
        instanceId: 'inst-2',
        clientSessionId: 102,
      );

      for (final profile in [androidProfile, iosProfile]) {
        final ua = profile.toHandshakeUserAgent();
        expect(ua['deviceType'], 'ANDROID');
        expect(ua['pushDeviceType'], 'GCM');
        expect(ua.containsKey('headerUserAgent'), isFalse);
        expect(ua.containsKey('isPwa'), isFalse);
      }

      final webUa = androidProfile.toHandshakeUserAgent(forceWeb: true);
      expect(webUa['deviceType'], 'WEB');
      expect(webUa['pushDeviceType'], 'WEBPUSH');
      expect(webUa['headerUserAgent'], androidProfile.userAgent);
      expect(webUa['isPwa'], isTrue);

      final webPayload = androidProfile.toSessionInitPayload(forceWeb: true);
      expect((webPayload['userAgent'] as Map)['deviceType'], 'WEB');
      final nativePayload = iosProfile.toSessionInitPayload();
      expect((nativePayload['userAgent'] as Map)['deviceType'], 'ANDROID');
    });
  });

  testWidgets('TalerApp enters Demo Mode and displays chats and Privacy Shield',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    await tester.pumpWidget(const TalerApp());
    await tester.pumpAndSettle();

    expect(find.text('Маскировка устройства'), findsOneWidget);
    expect(find.text('Демо'), findsOneWidget);

    await tester.tap(find.text('Демо'));
    await tester.pumpAndSettle();

    expect(find.text('Открыть демо'), findsOneWidget);
    await tester.tap(find.text('Открыть демо'));
    await tester.pumpAndSettle();

    // Телефонная раскладка: список чатов и плавающее меню.
    expect(find.text('Чаты'), findsWidgets);
    expect(find.text('Елена Соколова'), findsOneWidget);
    expect(find.text('Защита'), findsOneWidget);

    await tester.tap(find.text('Защита'));
    await tester.pumpAndSettle();
    expect(find.text('Taler Shield'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
  });

  group('Messaging & Push Sync', () {
    Future<TalerClient> makeClient() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final settings = PrivacySettings();
      await settings.load();
      final client = TalerClient(
        privacySettings: settings,
        spoofingService: SpoofingService(),
        auditLog: WireAuditLog(),
        store: LocalStore(),
      );
      await client.store.init();
      client.session.rejectConnectForTest = true;
      await client.store.saveProfile(
        const TalerUserProfile(id: 10, firstName: 'Тест'),
      );
      await client.store.saveChats([
        const TalerChat(
          id: 700,
          type: 'DIALOG',
          title: 'Собеседник',
          peerId: 20,
        ),
      ]);
      return client;
    }

    test('failed sendMessage marks message as error instead of leaving it sending',
        () async {
      final client = await makeClient();
      addTearDown(client.dispose);

      await expectLater(
        () => client.sendMessage(700, 'Привет, проверим'),
        throwsA(isA<TalerPacketException>()),
      );

      final msgs = client.messagesForChat(700);
      expect(msgs.length, 1);
      expect(msgs.first.status, 'error');
      expect(client.sendErrorFor(msgs.first.id), isNotNull);
    });

    test('NOTIF_MESSAGE REMOVED & NOTIF_MSG_DELETE respect Anti-Delete toggle',
        () async {
      final client = await makeClient();
      addTearDown(client.dispose);

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 1,
          opcode: Opcode.notifMessage,
          payload: <String, dynamic>{
            'chatId': 700,
            'unread': 1,
            'message': <String, dynamic>{
              'id': 9001,
              'sender': 20,
              'text': 'Секретное сообщение',
              'time': 10000,
              'status': 'ACTIVE',
            },
          },
        ),
      );
      expect(client.messagesForChat(700).length, 1);
      expect(client.messagesForChat(700).first.deletedByPeer, isFalse);

      // Удаление собеседником приходит через NOTIF_MESSAGE со статусом REMOVED
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 2,
          opcode: Opcode.notifMessage,
          payload: <String, dynamic>{
            'chatId': 700,
            'unread': 0,
            'message': <String, dynamic>{
              'id': 9001,
              'sender': 20,
              'text': '',
              'time': 10000,
              'status': 'REMOVED',
            },
          },
        ),
      );

      final afterAntiDelete = client.messagesForChat(700).first;
      expect(afterAntiDelete.deletedByPeer, isTrue);
      expect(afterAntiDelete.text, 'Секретное сообщение');
      expect(client.store.chats[700]?.lastMessageDeletedByPeer, isTrue);

      // Когда Anti-Delete выключен — NOTIF_MSG_DELETE (включая chat: {id}) удаляет сообщение и обновляет превью
      await client.privacySettings.setAntiDelete(false);
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 3,
          opcode: Opcode.notifMsgDelete,
          payload: <String, dynamic>{
            'chat': <String, dynamic>{'id': 700},
            'messageIds': <int>[9001],
          },
        ),
      );
      expect(client.messagesForChat(700), isEmpty);
      expect(client.store.chats[700]?.lastMessageText, isNull);
    });

    test('NOTIF_MARK updates peerReadMark and NOTIF_MSG_REACTIONS_CHANGED updates reactions',
        () async {
      final client = await makeClient();
      addTearDown(client.dispose);

      await client.store.upsertMessage(
        const TalerMessage(
          id: '501',
          chatId: 700,
          senderId: 10,
          text: 'Моё сообщение',
          time: 20000,
          status: 'sent',
        ),
      );

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 4,
          opcode: Opcode.notifMark,
          payload: <String, dynamic>{
            'chatId': 700,
            'userId': 20,
            'mark': 25000,
          },
        ),
      );
      expect(client.store.chats[700]?.peerReadMark, 25000);

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 5,
          opcode: Opcode.notifMsgReactionsChanged,
          payload: <String, dynamic>{
            'chatId': 700,
            'messageId': '501',
            'yourReaction': '🔥',
            'counters': <Map<String, dynamic>>[
              <String, dynamic>{'reaction': '🔥', 'count': 2},
            ],
          },
        ),
      );
      final reactions = client.messagesForChat(700).first.reactions;
      expect(reactions.length, 1);
      expect(reactions.first.emoji, '🔥');
      expect(reactions.first.count, 2);
      expect(reactions.first.isMine, isTrue);
    });
  });

  group('v1.2.15 Telemetry Hardening, Notifications & Drafts', () {
    test('PrivacyFirewall blocks all telemetry vectors, sanitizes Ghost Mode & tracking URLs', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final settings = PrivacySettings();
      await settings.load();
      await settings.setGhostModeOnline(true);
      await settings.setHideReadReceipts(true);
      final firewall = PrivacyFirewall(settings: settings, auditLog: WireAuditLog());

      // Любой вариант chatMark на прочтение блокируется при Anti-Read.
      expect(
        firewall.inspectOutgoing(Opcode.chatMark, <String, dynamic>{'chatId': 1}).allowed,
        isFalse,
      );
      expect(
        firewall.inspectOutgoing(Opcode.chatMark, <String, dynamic>{'type': 'READ_REACTION', 'chatId': 1}).allowed,
        isFalse,
      );

      // Ghost Mode принудительно переписывает interactive: true -> false в PING и LOGIN.
      final sanitizedPing = firewall.sanitizeOutgoingPayload(
        Opcode.ping,
        <String, dynamic>{'interactive': true},
      ) as Map;
      expect(sanitizedPing['interactive'], isFalse);

      final sanitizedLogin = firewall.sanitizeOutgoingPayload(
        Opcode.login,
        <String, dynamic>{'token': 'abc', 'interactive': true},
      ) as Map;
      expect(sanitizedLogin['interactive'], isFalse);

      // SESSION_INIT очищается от любых аппаратных ключей.
      final sanitizedInit = firewall.sanitizeOutgoingPayload(
        Opcode.sessionInit,
        <String, dynamic>{
          'deviceId': 'virtual',
          'imei': '123456',
          'userAgent': <String, dynamic>{'deviceType': 'ANDROID', 'androidId': 'real_hw'},
        },
      ) as Map;
      expect(sanitizedInit.containsKey('imei'), isFalse);
      expect((sanitizedInit['userAgent'] as Map).containsKey('androidId'), isFalse);

      // Входящий LOGIN/CONFIG очищается от баннеров и аналитики.
      final cleanConfig = firewall.sanitizeIncomingPayload(
        Opcode.login,
        <String, dynamic>{
          'token': 'ok',
          'banners': ['ad1'],
          'analytics': {'url': 'https://stat.oneme.ru'},
          'config': <String, dynamic>{
            'chats': <String, dynamic>{},
            'mytracker': {'id': 42},
            'telemetry': true,
          },
        },
      ) as Map;
      expect(cleanConfig.containsKey('banners'), isFalse);
      expect(cleanConfig.containsKey('analytics'), isFalse);
      expect((cleanConfig['config'] as Map).containsKey('mytracker'), isFalse);
      expect((cleanConfig['config'] as Map).containsKey('telemetry'), isFalse);

      // URL-файрвол режет трекеры и пропускает обычный CDN.
      expect(PrivacyFirewall.isTrackingUrl(Uri.parse('https://top-fwz1.mail.ru/counter')), isTrue);
      expect(PrivacyFirewall.isTrackingUrl(Uri.parse('https://mc.yandex.ru/watch/123')), isTrue);
      expect(PrivacyFirewall.isTrackingUrl(Uri.parse('https://mytracker.my.com/track')), isTrue);
      expect(PrivacyFirewall.isTrackingUrl(Uri.parse('https://stat.oneme.ru/event')), isTrue);
      expect(PrivacyFirewall.isTrackingUrl(Uri.parse('https://vk.com/rtrg?p=1')), isTrue);
      expect(PrivacyFirewall.isTrackingUrl(Uri.parse('https://telemetry.example.org/log')), isTrue);
      expect(PrivacyFirewall.isTrackingUrl(Uri.parse('https://i.oneme.ru/photo/123.jpg')), isFalse);

      // Нейтральный User-Agent без утечки имени клиента и Dart runtime.
      expect(PrivacyFirewall.defaultHttpUserAgent, isNot(contains('Taler')));
      expect(PrivacyFirewall.defaultHttpUserAgent, isNot(contains('Dart')));
    });

    test('incoming push triggers notification respecting active chat, mute and preview setting', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LocalStore();
      await store.init();
      await store.saveProfile(const TalerUserProfile(id: 10, firstName: 'Я'));
      await store.saveChats([
        const TalerChat(id: 701, type: 'DIALOG', title: 'Иван', peerId: 20),
        const TalerChat(id: 702, type: 'DIALOG', title: 'Тихий чат', peerId: 21, isMuted: true),
      ]);

      final client = TalerClient(
        privacySettings: PrivacySettings(),
        spoofingService: SpoofingService(),
        auditLog: WireAuditLog(),
        store: store,
      );
      addTearDown(client.dispose);

      final fired = <({int chatId, String title, String body})>[];
      TalerNativeBridge.instance.testNotificationHandler = (id, title, body) {
        fired.add((chatId: id, title: title, body: body));
      };
      addTearDown(() => TalerNativeBridge.instance.testNotificationHandler = null);

      // Чат не открыт -> уведомление с текстом приходит.
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 1,
          opcode: Opcode.notifMessage,
          payload: <String, dynamic>{
            'chatId': 701,
            'message': <String, dynamic>{
              'id': '9001',
              'sender': 20,
              'text': 'Привет в фоне!',
              'time': 50000,
            },
          },
        ),
      );
      expect(fired.length, 1);
      expect(fired.first.chatId, 701);
      expect(fired.first.body, 'Привет в фоне!');

      // Отключаем превью -> текст скрыт.
      await client.appPreferences.setShowNotificationPreview(false);
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 2,
          opcode: Opcode.notifMessage,
          payload: <String, dynamic>{
            'chatId': 701,
            'message': <String, dynamic>{
              'id': '9002',
              'sender': 20,
              'text': 'Секретный код',
              'time': 51000,
            },
          },
        ),
      );
      expect(fired.length, 2);
      expect(fired.last.body, 'Новое сообщение');

      // Чат в муте -> уведомление не приходит.
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 3,
          opcode: Opcode.notifMessage,
          payload: <String, dynamic>{
            'chatId': 702,
            'message': <String, dynamic>{
              'id': '9003',
              'sender': 21,
              'text': 'Тишина',
              'time': 52000,
            },
          },
        ),
      );
      expect(fired.length, 2);

      // Открытый активный чат на переднем плане -> уведомление не дублируется.
      client.setActiveChat(701);
      client.setAppForeground(true);
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 4,
          opcode: Opcode.notifMessage,
          payload: <String, dynamic>{
            'chatId': 701,
            'message': <String, dynamic>{
              'id': '9004',
              'sender': 20,
              'text': 'Уже смотрю чат',
              'time': 53000,
            },
          },
        ),
      );
      expect(fired.length, 2);
    });

    test('drafts persist across LocalStore reload, handle notifDraft and clear on send', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LocalStore();
      await store.init();
      final client = TalerClient(
        privacySettings: PrivacySettings(),
        spoofingService: SpoofingService(),
        auditLog: WireAuditLog(),
        store: store,
      );
      await client.enterDemoMode();
      addTearDown(client.dispose);

      await client.saveDraft(5002, 'Недописанный черновик');
      expect(client.draftForChat(5002)?.text, 'Недописанный черновик');

      // Перезагружаем LocalStore из SharedPreferences -> черновик сохранился.
      final reloadedStore = LocalStore();
      await reloadedStore.init();
      expect(reloadedStore.draftFor(5002)?.text, 'Недописанный черновик');

      // Отправка сообщения автоматически очищает черновик.
      await client.sendMessage(5002, 'Готовое сообщение');
      expect(client.draftForChat(5002), isNull);

      // Входящий пуш notifDraft обновляет черновик, notifDraftDiscard очищает.
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 10,
          opcode: Opcode.notifDraft,
          payload: <String, dynamic>{
            'chatId': 5002,
            'draft': <String, dynamic>{'text': 'Синхронизирован с ПК'},
          },
        ),
      );
      expect(client.draftForChat(5002)?.text, 'Синхронизирован с ПК');

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 11,
          opcode: Opcode.notifDraftDiscard,
          payload: <String, dynamic>{'chatId': 5002},
        ),
      );
      expect(client.draftForChat(5002), isNull);
    });
  });

  group('v1.2.16 protocol, timestamps & voice regressions', () {
    test('normalizeEpochMs converts Unix seconds to ms and eliminates 21.01.70 lastSeen bug', () {
      expect(normalizeEpochMs(null), isNull);
      expect(normalizeEpochMs(0), isNull);
      expect(normalizeEpochMs(-5), isNull);

      // 10-digit Unix seconds (e.g. from MAX presence.seen) -> milliseconds.
      const unixSec = 1763544000;
      expect(normalizeEpochMs(unixSec), unixSec * 1000);
      expect(normalizeEpochMs(unixSec * 1000), unixSec * 1000);

      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final recentChat = TalerChat(
        id: 1,
        type: 'DIALOG',
        title: 'Анна',
        lastSeen: nowSec - 20, // raw seconds must still render as "только что"
      );
      expect(ChatTokens.chatStatus(recentChat), 'был(а) только что');

      final olderChat = TalerChat(
        id: 2,
        type: 'DIALOG',
        title: 'Иван',
        lastSeen: unixSec,
      );
      final olderStatus = ChatTokens.chatStatus(olderChat);
      expect(olderStatus, isNot(contains('70')));
      expect(olderStatus, startsWith('был(а) '));

      // Junk epoch values (< 2010) never show 1970.
      const junkChat = TalerChat(
        id: 3,
        type: 'DIALOG',
        title: 'Бот',
        lastSeen: 1000,
      );
      expect(ChatTokens.chatStatus(junkChat), 'был(а) недавно');
    });

    test('formatAudioDurationMs treats all inputs strictly as milliseconds (never 8:20 for 500ms)', () {
      expect(formatAudioDurationMs(null), '0:00');
      expect(formatAudioDurationMs(0), '0:00');
      expect(formatAudioDurationMs(500), '0:00');
      expect(formatAudioDurationMs(500, roundUpForTotal: true), '0:01');
      expect(formatAudioDurationMs(999), '0:00');
      expect(formatAudioDurationMs(999, roundUpForTotal: true), '0:01');
      expect(formatAudioDurationMs(1000), '0:01');
      expect(formatAudioDurationMs(1500), '0:01');
      expect(formatAudioDurationMs(1500, roundUpForTotal: true), '0:02');
      expect(formatAudioDurationMs(16000), '0:16');
      expect(formatAudioDurationMs(65000), '1:05');
    });

    test('parseWaveformData and buildMaxWaveformBytes handle MAX AUDIO wave payloads cleanly', () {
      final fromBytes = parseWaveformData(Uint8List.fromList([0, 12, 64, 127]));
      expect(fromBytes, [0, 12, 64, 127]);

      final fromIntList = parseWaveformData(<dynamic>[5, 40, 200]);
      expect(fromIntList, [5, 40, 200]);

      final attach = TalerAttachment.fromServerAttach(<String, dynamic>{
        '_type': 'AUDIO',
        'audioId': 998877,
        'duration': 12300,
        'wave': Uint8List.fromList([10, 45, 90, 120, 60]),
      });
      expect(attach.type, 'AUDIO');
      expect(attach.audioId, 998877);
      expect(attach.durationMs, 12300);
      expect(attach.waveform, [10, 45, 90, 120, 60]);

      final built = TalerClient.buildMaxWaveformBytes([0.0, 0.5, 1.0, 0.25]);
      expect(built.length, 80);
      for (final b in built) {
        expect(b, inInclusiveRange(4, 127));
      }
      expect(built.any((b) => b > 100), isTrue);
    });

    test('TalerMediaCache trusts MAX/Mincifry media CDN hosts and rejects arbitrary hosts', () {
      expect(TalerMediaCache.isTrustedMaxMediaHost('au.oneme.ru'), isTrue);
      expect(TalerMediaCache.isTrustedMaxMediaHost('cdn1.mycdn.me'), isTrue);
      expect(TalerMediaCache.isTrustedMaxMediaHost('max.ru'), isTrue);
      expect(TalerMediaCache.isTrustedMaxMediaHost('cs1.vkuseraudio.net'), isTrue);
      expect(TalerMediaCache.isTrustedMaxMediaHost('evil.example.com'), isFalse);
      expect(TalerMediaCache.isTrustedMaxMediaHost('notoneme.ru'), isFalse);
    });
  });

  group('v1.2.17 presence, avatars & chat state regressions', () {
    Future<TalerClient> makeClient(LocalStore store) async {
      final client = TalerClient(
        privacySettings: PrivacySettings(),
        spoofingService: SpoofingService(),
        auditLog: WireAuditLog(),
        store: store,
      );
      addTearDown(client.dispose);
      return client;
    }

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

    test('parsePresence understands every MAX presence shape', () {
      expect(parsePresence({'status': 1, 'seen': 1763544000}).online, isTrue);
      expect(parsePresence({'status': 1, 'seen': 1763544000}).seenMs, 1763544000000);
      expect(parsePresence({'on': 'ON'}).online, isTrue);
      expect(parsePresence({'online': true}).online, isTrue);
      expect(parsePresence({'seen': 1763544000}).online, isFalse);
      expect(parsePresence({'status': 0}).seenMs, isNull);
    });

    test('lastSeenLabel shows minutes for the last hour', () {
      final now = DateTime.now().millisecondsSinceEpoch;
      expect(ChatTokens.lastSeenLabel(online: true), 'в сети');
      expect(ChatTokens.lastSeenLabel(online: false, lastSeen: now - 5 * 60000), 'был(а) 5 минут назад');
      expect(ChatTokens.lastSeenLabel(online: false, lastSeen: now - 21 * 60000), 'был(а) 21 минуту назад');
      expect(ChatTokens.lastSeenLabel(online: false, lastSeen: now - 3 * 60000), 'был(а) 3 минуты назад');
      expect(ChatTokens.lastSeenLabel(online: false), 'был(а) недавно');
    });

    test('presence push flips dialog online/offline for peers without a contact record', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LocalStore();
      await store.init();
      await store.saveProfile(const TalerUserProfile(id: 10, firstName: 'Я'));
      await store.saveChats([
        const TalerChat(id: 801, type: 'DIALOG', title: 'Анна', peerId: 30),
      ]);
      final client = await makeClient(store);

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 1,
          opcode: Opcode.notifPresence,
          payload: <String, dynamic>{
            'userId': 30,
            'presence': <String, dynamic>{'status': 1, 'seen': 1763544000},
          },
        ),
      );
      await settle();
      expect(store.chats[801]!.isOnline, isTrue);

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 2,
          opcode: Opcode.notifPresence,
          payload: <String, dynamic>{
            'presence': <String, dynamic>{
              '30': <String, dynamic>{'seen': 1763545000},
            },
          },
        ),
      );
      await settle();
      expect(store.chats[801]!.isOnline, isFalse);
      expect(store.chats[801]!.lastSeen, 1763545000000);
    });

    test('contact push refreshes the dialog avatar and keeps presence', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LocalStore();
      await store.init();
      await store.saveProfile(const TalerUserProfile(id: 10, firstName: 'Я'));
      await store.saveContacts(const [
        TalerContact(
          id: 40,
          firstName: 'Олег',
          avatarUrl: 'https://i.oneme.ru/old.jpg',
          isOnline: true,
        ),
      ]);
      await store.saveChats([
        const TalerChat(
          id: 802,
          type: 'DIALOG',
          title: 'Олег',
          peerId: 40,
          avatarUrl: 'https://i.oneme.ru/old.jpg',
          isOnline: true,
        ),
      ]);
      final client = await makeClient(store);

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 3,
          opcode: Opcode.notifContact,
          payload: <String, dynamic>{
            'contact': <String, dynamic>{
              'id': 40,
              'baseUrl': 'https://i.oneme.ru/new.jpg',
              'names': [
                <String, dynamic>{'type': 'ONEME', 'firstName': 'Олег', 'lastName': 'Петров'},
              ],
            },
          },
        ),
      );
      await settle();

      final chat = store.chats[802]!;
      expect(chat.avatarUrl, 'https://i.oneme.ru/new.jpg');
      expect(client.avatarUrlForChat(chat), 'https://i.oneme.ru/new.jpg');
      expect(chat.title, 'Олег Петров');
      expect(store.contacts[40]!.isOnline, isTrue, reason: 'profile update must not reset presence');
    });

    test('chat push without config keeps pin, mute and presence', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LocalStore();
      await store.init();
      await store.saveProfile(const TalerUserProfile(id: 10, firstName: 'Я'));
      await store.saveChats([
        const TalerChat(
          id: 803,
          type: 'DIALOG',
          title: 'Мария',
          peerId: 50,
          favIndex: 2,
          isMuted: true,
          isOnline: true,
          unreadCount: 4,
        ),
      ]);
      final client = await makeClient(store);

      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 4,
          opcode: Opcode.notifChat,
          payload: <String, dynamic>{
            'chat': <String, dynamic>{
              'id': 803,
              'type': 'DIALOG',
              'participants': <String, dynamic>{'10': 0, '50': 0},
            },
          },
        ),
      );
      await settle();

      final chat = store.chats[803]!;
      expect(chat.favIndex, 2);
      expect(chat.isMuted, isTrue);
      expect(chat.isOnline, isTrue);
      expect(chat.unreadCount, 4);
      expect(chat.title, 'Мария');

      // Удалённый чат исчезает из списка.
      await client.debugHandlePush(
        const TalerPacket(
          cmd: CmdType.push,
          seq: 5,
          opcode: Opcode.notifChat,
          payload: <String, dynamic>{
            'chat': <String, dynamic>{'id': 803, 'type': 'DIALOG', 'status': 'REMOVED'},
          },
        ),
      );
      await settle();
      expect(store.chats[803], isNull);
    });

    test('openDialogWith reuses an existing dialog or derives id from XOR', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LocalStore();
      await store.init();
      await store.saveProfile(const TalerUserProfile(id: 10, firstName: 'Я'));
      await store.saveCredentials('token', 10);
      await store.saveChats([
        const TalerChat(id: 804, type: 'DIALOG', title: 'Иван', peerId: 60),
      ]);
      await store.saveContacts(const [
        TalerContact(id: 60, firstName: 'Иван'),
        TalerContact(id: 61, firstName: 'Пётр', isOnline: true),
        TalerContact(id: 62, firstName: 'Антон'),
      ]);
      final client = await makeClient(store);

      final existing = await client.openDialogWith(store.contacts[60]!);
      expect(existing.id, 804);

      final fresh = await client.openDialogWith(store.contacts[61]!);
      expect(fresh.id, 10 ^ 61);
      expect(fresh.peerId, 61);
      expect(store.chats[10 ^ 61], isNotNull);

      final people = client.contactsForNewChat;
      expect(people.first.id, 61, reason: 'online contacts come first');
      expect(people.any((c) => c.id == 10), isFalse);
    });
  });
}
