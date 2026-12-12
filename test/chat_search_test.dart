import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taler/backend/taler_client.dart';
import 'package:taler/core/privacy/privacy_firewall.dart';
import 'package:taler/core/privacy/privacy_settings.dart';
import 'package:taler/core/privacy/spoofing_service.dart';
import 'package:taler/core/storage/local_store.dart';
import 'package:taler/core/storage/taler_models.dart';
import 'package:taler/main.dart';
import 'package:taler/ui/screens/chat_screen.dart';
import 'package:taler/ui/screens/home_screen.dart';
import 'package:taler/ui/widgets/chat_search.dart';
import 'package:taler/ui/widgets/message_bubble.dart';

Future<TalerClient> _demo(WidgetTester tester, {double width = 360}) async {
  tester.view.physicalSize = Size(width, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({
    'taler_pref_auto_check_updates': false,
  });
  await tester.pumpWidget(const TalerApp());
  await tester.pumpAndSettle();
  await tester.tap(find.text('Демо'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Открыть демо'));
  await tester.pumpAndSettle();
  return tester.widget<HomeScreen>(find.byType(HomeScreen)).client;
}

Finder _field(String hint) => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.decoration?.hintText == hint,
);

Future<void> _typeQuery(WidgetTester tester, String query) async {
  await tester.enterText(_field('Поиск по переписке'), query);
  await tester.pumpAndSettle();
}

class _HistoryClient extends TalerClient {
  _HistoryClient()
    : super(
        privacySettings: PrivacySettings(),
        spoofingService: SpoofingService(),
        auditLog: WireAuditLog(),
        store: LocalStore(),
      );

  final first = Completer<List<TalerMessage>>();
  int requests = 0;
  int pages = 0;

  // Keep the underlying demo account offline. Only the UI sees pagination.
  @override
  bool get isDemoMode => false;

  @override
  Future<List<TalerMessage>> loadHistory(int chatId, {int count = 50}) async {
    if (++requests == 1) return first.future;
    await store.saveMessagesBatch(chatId, [
      TalerMessage(
        id: 'a',
        chatId: chatId,
        senderId: 7,
        text: 'Сегодня',
        time: 2000,
      ),
    ]);
    return messagesForChat(chatId);
  }

  @override
  bool canLoadMoreHistory(int chatId) => pages < 2;

  @override
  Future<int> loadMoreHistory(int chatId, {int count = 50}) async {
    if (++pages == 1) return 0;
    await store.saveMessagesBatch(chatId, [
      TalerMessage(
        id: 'b',
        chatId: chatId,
        senderId: 7,
        text: 'Вчера',
        time: 1000,
      ),
    ]);
    return 1;
  }
}

void main() {
  test('search is literal and highlights across links without losing taps', () {
    final search = ChatSearch('  ЕЖ.[1]  ');
    const text = '😀 ёж.[1] / ЕЖ.[1]';
    final recognizer = TapGestureRecognizer();
    addTearDown(recognizer.dispose);
    final spans = search.highlight(text, [
      const TextSpan(text: '😀 ё'),
      TextSpan(text: 'ж.[1] / ЕЖ.[1]', recognizer: recognizer),
    ], Colors.blue).cast<TextSpan>();
    expect(spans.map((s) => s.text).join(), text);
    expect(
      spans
          .where((s) => s.style?.backgroundColor != null)
          .map((s) => s.text)
          .join(),
      'ёж.[1]ЕЖ.[1]',
    );
    expect(spans.last.recognizer, same(recognizer));
    expect(search.pattern.hasMatch('ЁжX1'), isFalse);
    expect(
      search.matches(
        const TalerMessage(
          id: 'm',
          chatId: 1,
          senderId: 8,
          time: 0,
          text: '',
          attachments: [TalerAttachment(type: 'FILE', fileName: 'Ёж.[1].pdf')],
        ),
      ),
      isTrue,
    );
  });

  testWidgets('phone: search keeps context and draft; Android back closes it', (
    tester,
  ) async {
    await _demo(tester);
    await tester.tap(find.text('Елена Соколова'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(320, 680);
    await tester.pumpAndSettle();
    await tester.enterText(_field('Сообщение'), 'Неотправленный черновик');
    await tester.tap(find.byTooltip('Поиск в чате'));
    await tester.pumpAndSettle();
    await _typeQuery(tester, '   приВЕТ ');
    expect(find.text('1/1'), findsOneWidget);
    expect(find.byType(MessageRow), findsNWidgets(3));
    await _typeQuery(tester, 'отсутствует');
    expect(
      find.text('В загруженных сообщениях ничего не найдено'),
      findsOneWidget,
    );
    expect(find.byType(MessageRow), findsNWidgets(3));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_field('Поиск по переписке'), findsNothing);
    expect(find.text('Неотправленный черновик'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('desktop: Ctrl+F, F3, Shift+F3 and Escape work in an open chat', (
    tester,
  ) async {
    await _demo(tester, width: 1440);
    await tester.tap(find.text('Елена Соколова').first);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    await _typeQuery(tester, 'и');
    expect(find.text('1/3'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.f3);
    await tester.pumpAndSettle();
    expect(find.text('2/3'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.f3);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_field('Поиск по переписке'), findsNothing);
    expect(find.byType(MessageRow), findsNWidgets(3));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(_field('Поиск по переписке'), findsOneWidget);
    await tester.tap(find.text('Дмитрий Dev').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Поиск в чате').first);
    await tester.pumpAndSettle();
    await _typeQuery(tester, 'SPEC.PDF');
    expect(find.text('1/1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a quote outside the local history is not a silent dead end', (
    tester,
  ) async {
    final client = await _demo(tester);
    await client.store.saveMessagesBatch(5002, [
      TalerMessage(
        id: 'outside',
        chatId: 5002,
        senderId: 2001,
        text: 'Текст ответа',
        time: DateTime.now().millisecondsSinceEpoch,
        replyTo: const TalerReplyPreview(
          messageId: 'missing',
          senderId: 2001,
          text: 'Нет оригинала',
        ),
      ),
    ]);
    await tester.tap(find.text('Елена Соколова'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Нет оригинала'));
    await tester.pumpAndSettle();
    expect(
      find.text('Исходного сообщения нет в загруженной истории'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('outside')).hitTestable(), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'long chat: quote and search reach offscreen rows of uneven height',
    (tester) async {
      final client = await _demo(tester);
      final now = DateTime.now().millisecondsSinceEpoch;
      const chat = 5002;
      await client.store.saveMessagesBatch(chat, [
        for (var i = 0; i < 180; i++)
          TalerMessage(
            id: 'row$i',
            chatId: chat,
            senderId: 2001,
            text: i == 30 || i == 135
                ? 'Якорь $i'
                : "Строка $i ${'слово ' * (i % 13)}",
            time: now + i,
            replyTo: i == 179
                ? const TalerReplyPreview(
                    messageId: 'row80',
                    senderId: 2001,
                    text: 'Цитата',
                  )
                : null,
          ),
      ]);
      await tester.tap(find.text('Елена Соколова'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('row80')), findsNothing);
      await tester.tap(find.text('Цитата'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('row80')).hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('Поиск в чате'));
      await tester.pumpAndSettle();
      await _typeQuery(tester, 'якорь');
      expect(find.text('1/2'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('row135')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('К более раннему совпадению'));
      await tester.pumpAndSettle();
      expect(find.text('2/2'), findsOneWidget);
      expect(find.byKey(const ValueKey('row30')).hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('К более позднему совпадению'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('row135')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Закрыть поиск'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('row135')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('К последним сообщениям'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('row179')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('initial error and older page failure are both recoverable', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final client = _HistoryClient();
    await client.store.init();
    await client.enterDemoMode();
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatScreen(
            client: client,
            showBackButton: true,
            chat: const TalerChat(id: 905, type: 'DIALOG', title: 'История'),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Загрузка сообщений…'), findsOneWidget);
    client.first.completeError(Exception('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Не удалось загрузить историю'), findsOneWidget);
    await tester.tap(find.text('Повторить'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Поиск в чате'));
    await tester.pumpAndSettle();
    await _typeQuery(tester, 'вчера');
    expect(client.pages, 0);
    await tester.tap(find.text('Загрузить более ранние'));
    await tester.pumpAndSettle();
    expect(find.text('История не обновилась'), findsOneWidget);
    await tester.tap(find.text('Повторить'));
    await tester.pumpAndSettle();
    expect(client.pages, 2);
    expect(find.text('1/1'), findsOneWidget);
    expect(find.text('Загрузить более ранние'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
