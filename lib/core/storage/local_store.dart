import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'taler_models.dart';

/// Снимок объёма локального кэша.
class CacheStats {
  final int chatsCount;
  final int contactsCount;
  final int messagesCount;
  final int approxBytes;

  const CacheStats({
    required this.chatsCount,
    required this.contactsCount,
    required this.messagesCount,
    required this.approxBytes,
  });
}

/// Локальное хранилище аккаунта, кэша чатов/сообщений, Anti-Delete и истории правок.
class LocalStore {
  static const _kAuthToken = 'taler_auth_token';
  static const _kAccountId = 'taler_account_id';
  static const _kProfile = 'taler_profile_v1';
  static const _kChats = 'taler_chats_v1';
  static const _kContacts = 'taler_contacts_v1';
  static const _kFolders = 'taler_folders_v1';
  static const _kDrafts = 'taler_drafts_v1';
  static String _msgKey(int chatId) => 'taler_messages_${chatId}_v1';
  static final _msgKeyPattern = RegExp(r'^taler_messages_(-?[0-9]+)_v1$');

  SharedPreferences? _prefs;

  String? _authToken;
  int? _accountId;
  TalerUserProfile? _profile;
  final Map<int, TalerChat> _chats = {};
  final Map<int, TalerContact> _contacts = {};
  final List<TalerFolder> _folders = [];
  final Map<int, List<TalerMessage>> _messages = {};
  // Для экрана «Данные и память» не держим в памяти историю неоткрытых чатов.
  final Map<int, int> _coldMessageCounts = {};
  final Map<int, TalerDraft> _drafts = {};

  Timer? _chatsSaveTimer;
  Timer? _contactsSaveTimer;
  final Map<int, Timer> _msgSaveTimers = {};

  String? get authToken => _authToken;
  int? get accountId => _accountId;
  TalerUserProfile? get profile => _profile;
  Map<int, TalerChat> get chats => Map.unmodifiable(_chats);
  Map<int, TalerContact> get contacts => Map.unmodifiable(_contacts);
  List<TalerFolder> get folders => List.unmodifiable(_folders);
  Map<int, TalerDraft> get drafts => Map.unmodifiable(_drafts);

  TalerDraft? draftFor(int chatId) => _drafts[chatId];

  Future<void> saveDraft(int chatId, TalerDraft? draft) async {
    if (draft == null || draft.isEmpty) {
      if (_drafts.remove(chatId) == null) return;
    } else {
      _drafts[chatId] = draft;
    }
    await _persistDraftsNow();
  }

  Future<void> _persistDraftsNow() async {
    final encoded = <String, dynamic>{
      for (final entry in _drafts.entries) '${entry.key}': entry.value.toJson(),
    };
    await _prefs?.setString(_kDrafts, jsonEncode(encoded));
  }

  String? _cacheString(String key) {
    final value = _prefs?.get(key);
    return value is String ? value : null;
  }

  static Object? _decodeCache(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  // Ошибка типа в одной записи не должна обрывать разбор всего снимка.
  static T? _decodeEntry<T>(
    Map<String, dynamic> row,
    T Function(Map<String, dynamic>) fromJson,
  ) {
    try {
      return fromJson(row);
    } on TypeError {
      return null;
    } on UnsupportedError {
      // Преобразование слишком большого JSON-числа (например, 1e500) в int.
      return null;
    } on FormatException {
      return null;
    }
  }

  static Iterable<T> _decodeRows<T>(
    String? raw,
    T Function(Map<String, dynamic>) fromJson,
  ) sync* {
    final rows = _decodeCache(raw);
    if (rows is! List) return;
    for (final row in rows.whereType<Map<String, dynamic>>()) {
      final id = row['id'];
      if (id is! int && (id is! String || id.trim().isEmpty)) continue;
      final item = _decodeEntry(row, fromJson);
      if (item != null) yield item;
    }
  }

  Future<void> init([SharedPreferences? prefs]) async {
    _prefs = prefs ?? await SharedPreferences.getInstance();
    _coldMessageCounts.clear();
    _authToken = _prefs?.getString(_kAuthToken);
    _accountId = _prefs?.getInt(_kAccountId);

    final rawProfile = _prefs?.getString(_kProfile);
    if (rawProfile != null && rawProfile.isNotEmpty) {
      try {
        _profile = TalerUserProfile.fromJson(
          jsonDecode(rawProfile) as Map<String, dynamic>,
        );
      } catch (_) {}
    }

    for (final chat in _decodeRows(_cacheString(_kChats), TalerChat.fromJson)) {
      _chats[chat.id] = chat;
    }

    final contacts = _decodeRows(
      _cacheString(_kContacts),
      TalerContact.fromJson,
    );
    for (final contact in contacts) {
      _contacts[contact.id] = contact;
    }

    _folders.addAll(_decodeRows(_cacheString(_kFolders), TalerFolder.fromJson));

    final drafts = _decodeCache(_cacheString(_kDrafts));
    if (drafts is Map<String, dynamic>) {
      for (final entry in drafts.entries) {
        final chatId = int.tryParse(entry.key, radix: 10);
        final row = entry.value;
        if (chatId == null || row is! Map<String, dynamic>) continue;
        final draft = _decodeEntry(row, TalerDraft.fromJson);
        if (draft != null && !draft.isEmpty) _drafts[chatId] = draft;
      }
    }
  }

  Future<void> saveCredentials(String token, int accountId) async {
    _authToken = token;
    _accountId = accountId;
    await _prefs?.setString(_kAuthToken, token);
    await _prefs?.setInt(_kAccountId, accountId);
  }

  Future<void> saveProfile(TalerUserProfile profile) async {
    _profile = profile;
    _accountId = profile.id;
    await _prefs?.setInt(_kAccountId, profile.id);
    await _prefs?.setString(_kProfile, jsonEncode(profile.toJson()));
  }

  Future<void> saveChats(Iterable<TalerChat> items) async {
    for (final c in items) {
      _chats[c.id] = c;
    }
    await _persistChats();
  }

  Future<void> removeChat(int chatId) async {
    _chats.remove(chatId);
    _discardHistory(chatId);
    _drafts.remove(chatId);
    await _prefs?.remove(_msgKey(chatId));
    await _persistChats();
    await _persistDraftsNow();
  }

  Future<void> clearChatMessages(int chatId) async {
    _discardHistory(chatId);
    await _prefs?.remove(_msgKey(chatId));
  }

  void _discardHistory(int chatId) {
    _msgSaveTimers.remove(chatId)?.cancel();
    _coldMessageCounts.remove(chatId);
    _messages.remove(chatId);
  }

  Future<void> saveContacts(Iterable<TalerContact> items) async {
    for (final c in items) {
      _contacts[c.id] = c;
    }
    _scheduleContactsPersist();
  }

  Future<void> saveFolders(List<TalerFolder> folders) async {
    _folders
      ..clear()
      ..addAll(folders);
    await _prefs?.setString(
      _kFolders,
      jsonEncode(_folders.map((f) => f.toJson()).toList()),
    );
  }

  static void _sortMessages(List<TalerMessage> list) {
    list.sort((a, b) {
      final byTime = a.time.compareTo(b.time);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
  }

  Iterable<TalerMessage> _readMessages(int chatId) {
    final raw = _cacheString(_msgKey(chatId));
    return _decodeRows(
      raw,
      TalerMessage.fromJson,
    ).where((m) => m.chatId == chatId);
  }

  List<TalerMessage> getMessages(int chatId) {
    final cached = _messages[chatId];
    if (cached != null) return List.unmodifiable(cached);

    _coldMessageCounts.remove(chatId);
    final parsed = _readMessages(chatId)
        .map(
          (m) => (m.status == 'sending' || m.status == 'pending')
              ? m.copyWith(status: 'error')
              : m,
        )
        .toList();
    if (parsed.isEmpty) return const [];
    _sortMessages(parsed);
    _messages[chatId] = parsed;
    return List.unmodifiable(parsed);
  }

  Future<void> saveMessagesBatch(
    int chatId,
    List<TalerMessage> incoming, {
    bool trackEditHistory = true,
  }) async {
    if (incoming.isEmpty) return;
    getMessages(chatId); // подгрузить с диска если ещё не в памяти
    final list = _messages.putIfAbsent(chatId, () => <TalerMessage>[]);
    for (final msg in incoming) {
      _upsertIntoList(list, msg, trackEditHistory: trackEditHistory);
    }
    _sortMessages(list);
    await _persistMessages(chatId);
  }

  /// Добавляет или обновляет сообщение. Если текст изменился — сохраняет старую
  /// версию в `editHistory`.
  Future<TalerMessage> upsertMessage(
    TalerMessage incoming, {
    bool trackEditHistory = true,
  }) async {
    getMessages(incoming.chatId);
    final list = _messages.putIfAbsent(incoming.chatId, () => <TalerMessage>[]);
    final result = _upsertIntoList(
      list,
      incoming,
      trackEditHistory: trackEditHistory,
    );
    _sortMessages(list);
    await _persistMessages(incoming.chatId);
    return result;
  }

  TalerMessage _upsertIntoList(
    List<TalerMessage> list,
    TalerMessage incoming, {
    required bool trackEditHistory,
  }) {
    var idx = list.indexWhere((m) => m.id == incoming.id);
    if (idx < 0 && incoming.cid != null) {
      idx = list.indexWhere((m) => m.cid != null && m.cid == incoming.cid);
    }
    if (idx < 0) {
      list.add(incoming);
      return incoming;
    }

    final existing = list[idx];
    var nextHistory = List<TalerEditRevision>.from(existing.editHistory);
    var nextStatus = incoming.status;
    if (existing.status == 'read' && nextStatus == 'sent') {
      nextStatus = 'read';
    }

    if (trackEditHistory &&
        existing.text != incoming.text &&
        existing.text.isNotEmpty) {
      final lastSaved = nextHistory.isNotEmpty ? nextHistory.last.text : null;
      if (lastSaved != existing.text) {
        nextHistory.add(
          TalerEditRevision(
            text: existing.text,
            timestamp: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }
      if (nextStatus != 'read') {
        nextStatus = 'edited';
      }
    }

    final merged = incoming.copyWith(
      editHistory: nextHistory.isNotEmpty ? nextHistory : incoming.editHistory,
      status: nextStatus,
      deletedByPeer: existing.deletedByPeer || incoming.deletedByPeer,
      deletedAt: existing.deletedAt ?? incoming.deletedAt,
      reactions:
          (incoming.reactions.isEmpty &&
              existing.reactions.isNotEmpty &&
              incoming.status == 'edited')
          ? existing.reactions
          : incoming.reactions,
      replyTo: incoming.replyTo ?? existing.replyTo,
      cid: incoming.cid ?? existing.cid,
    );
    list[idx] = merged;
    return merged;
  }

  /// Заменяет временное сообщение ([tempId]) подтверждённым серверным сообщением.
  Future<void> replaceTempMessage(
    int chatId,
    String tempId,
    TalerMessage confirmed,
  ) async {
    getMessages(chatId);
    final list = _messages.putIfAbsent(chatId, () => <TalerMessage>[]);
    list.removeWhere(
      (m) =>
          m.id == tempId ||
          m.id == confirmed.id ||
          (confirmed.cid != null && m.cid == confirmed.cid),
    );
    list.add(confirmed);
    _sortMessages(list);
    await _persistMessages(chatId);
  }

  /// Удаляет конкретное локальное сообщение (например, неудачную отправку).
  Future<bool> removeMessage(int chatId, String messageId) async {
    getMessages(chatId);
    final list = _messages[chatId];
    if (list == null || list.isEmpty) return false;
    final before = list.length;
    final wasLast = list.last.id == messageId;
    list.removeWhere((m) => m.id == messageId);
    if (list.length == before) return false;
    await _persistMessages(chatId);
    if (wasLast && _chats.containsKey(chatId)) {
      _refreshChatPreviewAfterRemove(chatId, list);
      await _persistChats();
    }
    return true;
  }

  /// Anti-Delete: вместо удаления сообщений собеседника помечает их
  /// флагом `deletedByPeer = true`, сохраняя весь текст и вложения локально.
  Future<int> markMessagesDeletedByPeer(
    int chatId,
    List<String> messageIds, {
    bool antiDeleteEnabled = true,
  }) async {
    if (messageIds.isEmpty) return 0;
    getMessages(chatId);
    final list = _messages[chatId];
    if (list == null || list.isEmpty) return 0;

    final idSet = messageIds.toSet();
    final now = DateTime.now().millisecondsSinceEpoch;
    var affected = 0;
    final wasLastAffected = list.isNotEmpty && idSet.contains(list.last.id);

    if (!antiDeleteEnabled) {
      final before = list.length;
      list.removeWhere((m) => idSet.contains(m.id));
      affected = before - list.length;
    } else {
      for (var i = 0; i < list.length; i++) {
        final msg = list[i];
        if (idSet.contains(msg.id)) {
          if (!msg.deletedByPeer) {
            list[i] = msg.copyWith(
              deletedByPeer: true,
              deletedAt: msg.deletedAt ?? now,
            );
            affected++;
          }
        }
      }
    }

    if (affected > 0) {
      await _persistMessages(chatId);
      final chat = _chats[chatId];
      if (chat != null) {
        if (antiDeleteEnabled) {
          if (wasLastAffected) {
            _chats[chatId] = chat.copyWith(lastMessageDeletedByPeer: true);
            await _persistChats();
          }
        } else if (wasLastAffected) {
          _refreshChatPreviewAfterRemove(chatId, list);
          await _persistChats();
        }
      }
    }
    return affected;
  }

  /// Помечает/удаляет сообщения в диапазоне времени (`Opcode.notifMsgDeleteRange`).
  Future<int> markMessagesDeletedByTimeRange(
    int chatId, {
    required int startTime,
    required int endTime,
    bool antiDeleteEnabled = true,
  }) async {
    getMessages(chatId);
    final list = _messages[chatId];
    if (list == null || list.isEmpty) return 0;
    final ids = <String>[
      for (final m in list)
        if (!m.id.startsWith('temp_') &&
            m.status != 'sending' &&
            m.status != 'error' &&
            m.time >= startTime &&
            m.time <= endTime)
          m.id,
    ];
    return markMessagesDeletedByPeer(
      chatId,
      ids,
      antiDeleteEnabled: antiDeleteEnabled,
    );
  }

  void _refreshChatPreviewAfterRemove(int chatId, List<TalerMessage> list) {
    final chat = _chats[chatId];
    if (chat == null) return;
    if (list.isEmpty) {
      _chats[chatId] = TalerChat(
        id: chat.id,
        type: chat.type,
        title: chat.title,
        avatarUrl: chat.avatarUrl,
        peerId: chat.peerId,
        unreadCount: chat.unreadCount,
        isOnline: chat.isOnline,
        lastSeen: chat.lastSeen,
        favIndex: chat.favIndex,
        isMuted: chat.isMuted,
        participantsCount: chat.participantsCount,
        isOfficial: chat.isOfficial,
        typingLabel: chat.typingLabel,
        peerReadMark: chat.peerReadMark,
      );
    } else {
      final last = list.last;
      final preview = last.text.isNotEmpty
          ? last.text
          : (last.attachments.isNotEmpty ? '[Вложение]' : '');
      _chats[chatId] = chat.copyWith(
        lastMessageText: preview,
        lastMessageTime: last.time,
        lastMessageSenderId: last.senderId,
        lastMessageDeletedByPeer: last.deletedByPeer,
      );
    }
  }

  Future<void> clearAccountData() async {
    _chatsSaveTimer?.cancel();
    _chatsSaveTimer = null;
    _contactsSaveTimer?.cancel();
    _contactsSaveTimer = null;
    for (final t in _msgSaveTimers.values) {
      t.cancel();
    }
    _msgSaveTimers.clear();

    final chatIds = _chats.keys.toList();
    _authToken = null;
    _accountId = null;
    _profile = null;
    _chats.clear();
    _contacts.clear();
    _folders.clear();
    _messages.clear();
    _coldMessageCounts.clear();
    _drafts.clear();

    await _prefs?.remove(_kAuthToken);
    await _prefs?.remove(_kAccountId);
    await _prefs?.remove(_kProfile);
    await _prefs?.remove(_kChats);
    await _prefs?.remove(_kContacts);
    await _prefs?.remove(_kFolders);
    await _prefs?.remove(_kDrafts);
    for (final id in chatIds) {
      await _prefs?.remove(_msgKey(id));
    }
  }

  Set<int> _chatIdsWithStoredMessages() {
    final ids = <int>{};
    for (final key in _prefs?.getKeys() ?? const <String>{}) {
      final match = _msgKeyPattern.firstMatch(key);
      if (match == null) continue;
      final id = int.tryParse(match[1]!);
      if (id != null && _msgKey(id) == key) ids.add(id);
    }
    return ids;
  }

  int _messageCount(Set<int> diskIds) {
    var count = 0;
    for (final list in _messages.values) {
      count += list.length;
    }
    // В памяти могут быть более новые данные, ещё ожидающие записи на диск.
    for (final id in diskIds) {
      if (_messages.containsKey(id)) continue;
      count += _coldMessageCounts.putIfAbsent(
        id,
        () => _readMessages(id).length,
      );
    }
    return count;
  }

  /// Оценивает размер локально сохранённого кэша чатов, контактов и сообщений.
  CacheStats estimateCacheStats() {
    var bytes = 0;

    final chatsJson = _cacheString(_kChats);
    if (chatsJson != null) {
      bytes += chatsJson.length * 2;
    } else if (_chats.isNotEmpty) {
      bytes += _chats.length * 320;
    }

    final contactsJson = _cacheString(_kContacts);
    if (contactsJson != null) {
      bytes += contactsJson.length * 2;
    } else if (_contacts.isNotEmpty) {
      bytes += _contacts.length * 240;
    }

    final diskIds = _chatIdsWithStoredMessages();
    for (final id in diskIds) {
      bytes += (_cacheString(_msgKey(id))?.length ?? 0) * 2;
    }
    for (final entry in _messages.entries) {
      if (!diskIds.contains(entry.key)) {
        bytes += entry.value.length * 280;
      }
    }

    return CacheStats(
      chatsCount: _chats.length,
      contactsCount: _contacts.length,
      messagesCount: _messageCount(diskIds),
      approxBytes: bytes,
    );
  }

  /// Очищает кэш сообщений с диска и из памяти, сохраняя токен входа, профиль и список чатов.
  Future<int> clearMessageCache() async {
    for (final t in _msgSaveTimers.values) {
      t.cancel();
    }
    _msgSaveTimers.clear();

    final diskIds = _chatIdsWithStoredMessages();
    final removedMessages = _messageCount(diskIds);
    _messages.clear();
    _coldMessageCounts.clear();

    // Удаление ключей асинхронно: пока оно идёт, чтение не должно вернуть
    // старую историю с диска в память. Новые сообщения сохраняем отдельно.
    for (final id in diskIds) {
      _messages[id] = [];
    }
    for (final id in diskIds) {
      if (_messages[id]?.isNotEmpty == true) {
        await _writeMessagesNow(id);
      } else {
        _messages.remove(id);
        await _prefs?.remove(_msgKey(id));
      }
    }
    return removedMessages;
  }

  /// Немедленно сбрасывает отложенные буферы чатов, контактов и сообщений на диск.
  Future<void> flush() async {
    final saveChats = _chatsSaveTimer != null;
    final saveContacts = _contactsSaveTimer != null;
    _chatsSaveTimer?.cancel();
    _chatsSaveTimer = null;
    _contactsSaveTimer?.cancel();
    _contactsSaveTimer = null;
    final pendingChatIds = _msgSaveTimers.keys.toList();
    for (final t in _msgSaveTimers.values) {
      t.cancel();
    }
    _msgSaveTimers.clear();

    if (saveChats) await _writeChatsNow();
    if (saveContacts) await _writeContactsNow();
    for (final id in pendingChatIds) {
      await _writeMessagesNow(id);
    }
  }

  Future<void> _persistChats() async {
    if (_prefs == null) return;
    _chatsSaveTimer?.cancel();
    _chatsSaveTimer = Timer(const Duration(milliseconds: 350), () {
      _chatsSaveTimer = null;
      _writeChatsNow();
    });
  }

  void _scheduleContactsPersist() {
    if (_prefs == null) return;
    _contactsSaveTimer?.cancel();
    _contactsSaveTimer = Timer(const Duration(milliseconds: 350), () {
      _contactsSaveTimer = null;
      _writeContactsNow();
    });
  }

  Future<void> _persistMessages(int chatId) async {
    if (_prefs == null) return;
    _msgSaveTimers[chatId]?.cancel();
    _msgSaveTimers[chatId] = Timer(const Duration(milliseconds: 350), () {
      _msgSaveTimers.remove(chatId);
      _writeMessagesNow(chatId);
    });
  }

  Future<void> _writeChatsNow() async {
    await _prefs?.setString(
      _kChats,
      jsonEncode(_chats.values.map((c) => c.toJson()).toList()),
    );
  }

  Future<void> _writeContactsNow() async {
    await _prefs?.setString(
      _kContacts,
      jsonEncode(_contacts.values.map((c) => c.toJson()).toList()),
    );
  }

  Future<void> _writeMessagesNow(int chatId) async {
    final list = _messages[chatId];
    if (list == null) return;
    final trimmed = list.length > 500 ? list.sublist(list.length - 500) : list;
    await _prefs?.setString(
      _msgKey(chatId),
      jsonEncode(trimmed.map((m) => m.toJson()).toList()),
    );
  }
}
