import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:taler/core/storage/local_store.dart';
import 'package:taler/core/storage/taler_models.dart';

String _historyKey(int chatId) => 'taler_messages_${chatId}_v1';

TalerMessage _message(int chatId, int id, {String status = 'sent'}) {
  return TalerMessage(
    id: 'm$id',
    chatId: chatId,
    senderId: 7,
    text: 'Текст $id',
    time: id * 1000,
    status: status,
  );
}

String _history(int chatId, int count) =>
    jsonEncode(List.generate(count, (i) => _message(chatId, i)));

Future<LocalStore> _open([Map<String, Object>? initial]) async {
  if (initial != null) SharedPreferences.setMockInitialValues(initial);
  final store = LocalStore();
  await store.init();
  return store;
}

void main() {
  group('LocalStore offline recovery', () {
    test(
      'a broken entry never hides later chats, contacts, folders or drafts',
      () async {
        final store = await _open({
          'taler_chats_v1': '[{"id":1},{"id":2,"title":false},{},{"id":-3}]',
          'taler_contacts_v1': '[{"id":1},{"id":2,"phone":[]},{"id":3}]',
          'taler_folders_v1':
              '[{"id":"a"},{"id":"b","chatIds":[null]},{"id":"c"}]',
          'taler_drafts_v1': jsonEncode({
            '1': {'text': 'Первый'},
            '2': {'text': 42},
            'invalid': {'text': 'Нет чата'},
            '4': {'text': ' '},
            '-3': {'text': 'Ответ', 'replyToMessageId': 'm1', 'updatedAt': 30},
          }),
        });

        expect(store.chats.keys, [1, -3]);
        expect(store.contacts.keys, [1, 3]);
        expect(store.folders.map((f) => f.id), ['a', 'c']);
        expect(store.drafts.keys, [1, -3]);
        await store.saveDraft(1, null);
        final reopened = await _open();
        expect(reopened.draftFor(1), isNull);
        expect(reopened.draftFor(-3)?.text, 'Ответ');
        expect(reopened.draftFor(-3)?.replyToMessageId, 'm1');
        expect(reopened.draftFor(-3)?.updatedAt, 30);
      },
    );

    test(
      'valid messages survive damaged neighbours and a later save',
      () async {
        final store = await _open({
          _historyKey(-3): jsonEncode([
            _message(-3, 5, status: 'pending'),
            null,
            {
              'id': 'bad',
              'chatId': -3,
              'attachments': [
                {'width': 'bad'},
              ],
            },
            {'id': '', 'chatId': -3},
            _message(99, 2),
            _message(-3, 3, status: 'sending'),
            _message(-3, 1, status: 'read'),
          ]),
        });

        expect(store.estimateCacheStats().messagesCount, 3);
        final history = store.getMessages(-3);
        expect(history.map((m) => m.id), ['m1', 'm3', 'm5']);
        expect(history.map((m) => m.status), ['read', 'error', 'error']);
        expect(() => history.clear(), throwsUnsupportedError);
        await store.upsertMessage(_message(-3, 4));
        await store.flush();
        final reopened = await _open();
        expect(reopened.getMessages(-3).map((m) => m.id), [
          'm1',
          'm3',
          'm4',
          'm5',
        ]);
      },
    );

    test('invalid JSON or wrong preference type is isolated and not rewritten '
        'by an idle flush', () async {
      final store = await _open({
        'taler_chats_v1': '[{"id":',
        'taler_contacts_v1': 42,
        'taler_folders_v1': '{}',
        'taler_drafts_v1': false,
        _historyKey(1): true,
        _historyKey(2): '{',
        _historyKey(3):
            '[{"id":"m1","chatId":3,"time":1e500},'
            '{"id":"m2","chatId":3}]',
      });
      expect(store.chats, isEmpty);
      expect(store.contacts, isEmpty);
      expect(store.folders, isEmpty);
      expect(store.drafts, isEmpty);
      expect(store.getMessages(1), isEmpty);
      expect(store.getMessages(2), isEmpty);
      expect(store.estimateCacheStats().messagesCount, 1);
      await store.flush();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get('taler_chats_v1'), '[{"id":');
      expect(prefs.get('taler_contacts_v1'), 42);
      expect(await store.clearMessageCache(), 1);
    });

    test(
      'removing the last message persists the previous chat preview',
      () async {
        final store = await _open({});
        await store.saveChats([
          const TalerChat(
            id: 1,
            type: 'DIALOG',
            title: 'Чат',
            lastMessageText: 'Текст 2',
          ),
        ]);
        await store.saveMessagesBatch(1, [_message(1, 1), _message(1, 2)]);
        await store.flush();
        expect(await store.removeMessage(1, 'm2'), isTrue);
        await store.flush();
        final reopened = await _open();
        expect(reopened.chats[1]?.lastMessageText, 'Текст 1');
        expect(reopened.getMessages(1).single.id, 'm1');
      },
    );
  });

  group('LocalStore cache accounting', () {
    test('a read during cleanup cannot bring old history back', () async {
      final store = await _open({
        _historyKey(1): _history(1, 2),
        _historyKey(2): _history(2, 3),
      });
      final clearing = store.clearMessageCache();
      expect(store.getMessages(1), isEmpty);
      expect(store.getMessages(2), isEmpty);
      final incoming = store.upsertMessage(_message(2, 10));
      expect(await clearing, 5);
      await incoming;
      await store.flush();
      final reopened = await _open();
      expect(reopened.getMessages(1), isEmpty);
      expect(reopened.getMessages(2).single.id, 'm10');
    });

    test(
      'clear counts every cold chat before any stats read and preserves drafts',
      () async {
        final store = await _open({
          _historyKey(1): _history(1, 2),
          _historyKey(-2): _history(-2, 3),
          'taler_messages_other_v1': 'unrelated',
          'taler_drafts_v1': '{"1":{"text":"Не потерять"}}',
        });
        expect(await store.clearMessageCache(), 5);
        expect(await store.clearMessageCache(), 0);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.get('taler_messages_other_v1'), 'unrelated');
        final reopened = await _open();
        expect(reopened.estimateCacheStats().messagesCount, 0);
        expect(reopened.draftFor(1)?.text, 'Не потерять');
      },
    );

    test(
      'clear counts mixed disk and unflushed messages exactly once',
      () async {
        final store = await _open({
          _historyKey(1): _history(1, 2),
          _historyKey(2): _history(2, 3),
        });
        await store.upsertMessage(_message(1, 2));
        await store.upsertMessage(_message(3, 0));
        expect(await store.clearMessageCache(), 7);
        await store.flush();
        expect((await _open()).estimateCacheStats().messagesCount, 0);
      },
    );

    test(
      'viewing stats does not load a stale history into the open chats',
      () async {
        final store = await _open({_historyKey(1): _history(1, 2)});
        expect(store.estimateCacheStats().messagesCount, 2);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_historyKey(1), _history(1, 3));
        expect(store.getMessages(1), hasLength(3));
        await store.upsertMessage(_message(1, 3));
        expect(store.estimateCacheStats().messagesCount, 4);
        await store.clearChatMessages(1);
        await store.flush();
        expect(prefs.containsKey(_historyKey(1)), isFalse);
        expect(store.estimateCacheStats().messagesCount, 0);
      },
    );

    test('cache and account resets invalidate even unopened counts', () async {
      final store = await _open({
        'taler_chats_v1': '[{"id":1}]',
        _historyKey(1): _history(1, 2),
      });
      final prefs = await SharedPreferences.getInstance();
      expect(store.estimateCacheStats().messagesCount, 2);
      expect(await store.clearMessageCache(), 2);
      await prefs.setString(_historyKey(1), _history(1, 3));
      expect(store.estimateCacheStats().messagesCount, 3);
      await store.clearAccountData();
      expect(store.estimateCacheStats().messagesCount, 0);
      await prefs.setString(_historyKey(1), _history(1, 1));
      expect(store.estimateCacheStats().messagesCount, 1);
    });
  });
}
