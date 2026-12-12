import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../backend/taler_client.dart';
import '../../core/platform/taler_native_bridge.dart';
import '../../core/storage/taler_models.dart';
import '../icons/taler_icon.dart';
import '../theme/chat_tokens.dart';
import '../theme/taler_theme.dart';
import '../widgets/chat_info_panel.dart';
import '../widgets/chat_search.dart';
import '../widgets/message_actions_overlay.dart';
import '../widgets/message_bubble.dart';
import '../widgets/message_timeline.dart';
import '../widgets/photo_viewer_page.dart';
import '../widgets/settings_components.dart';
import '../widgets/video_player_page.dart';

/// Открытый диалог, группа или канал. На широком экране справа — профиль.
class ChatScreen extends StatefulWidget {
  final TalerClient client;
  final TalerChat chat;
  final bool showBackButton;
  final VoidCallback? onBack;

  const ChatScreen({
    super.key,
    required this.client,
    required this.chat,
    this.showBackButton = false,
    this.onBack,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

/// Элемент ленты: разделитель дня или сообщение с признаками склейки.
class _Entry {
  final TalerMessage? message;
  final int? day;
  final bool first;
  final bool last;

  const _Entry.day(this.day)
      : message = null,
        first = false,
        last = false;

  const _Entry.message(this.message, {required this.first, required this.last}) : day = null;
}

class _ChatScreenState extends State<ChatScreen> {
  final _inputCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  final _inputFocus = FocusNode();
  final _searchFocus = FocusNode();
  final _bottomBarKey = GlobalKey();

  TalerMessage? _replyingTo;
  TalerMessage? _editingMessage;
  final Set<String> _selectedIds = <String>{};
  bool _showInfo = true;
  bool _showSearch = false;
  bool _wasReady = false;
  bool _isRecordingVoice = false;
  int _voiceRecordMs = 0;
  final Stopwatch _voiceStopwatch = Stopwatch();
  final List<double> _voiceSamples = <double>[];
  Timer? _voiceTimer;
  ChatSearch? _search;
  String? _selectedHitId;
  String? _quoteId;
  Timer? _quoteTimer;
  int _jumpRequest = 0;
  bool _awayFromBottom = false;
  bool _initialLoading = false;
  bool _initialFailed = false;
  bool _loadingOlder = false;
  bool _olderFailed = false;
  int _historyRequest = 0;
  double? _measuredBottomHeight;
  DateTime _lastTypingSent = DateTime.fromMillisecondsSinceEpoch(0);

  bool get _mobile => widget.showBackButton;
  bool get _selectionMode => _selectedIds.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _wasReady = widget.client.isSessionReady;
    widget.client.setActiveChat(widget.chat.id);
    widget.client.addListener(_onClientChanged);
    _scrollCtrl.addListener(_onScroll);
    _restoreDraft(widget.chat.id);
    _loadChatData();
  }

  void _restoreDraft(int chatId) {
    final draft = widget.client.draftForChat(chatId);
    if (draft == null || draft.isEmpty) {
      _inputCtrl.clear();
      _replyingTo = null;
      return;
    }
    _inputCtrl.text = draft.text;
    _inputCtrl.selection = TextSelection.collapsed(offset: draft.text.length);
    if (draft.replyToMessageId != null) {
      final msgs = widget.client.messagesForChat(chatId);
      _replyingTo = msgs
          .where((m) => m.id == draft.replyToMessageId)
          .firstOrNull;
    }
  }

  void _persistCurrentDraft(int chatId) {
    if (_editingMessage != null) return;
    unawaited(
      widget.client.saveDraft(
        chatId,
        _inputCtrl.text,
        replyToMessageId: _replyingTo?.id,
      ),
    );
  }

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chat.id != widget.chat.id) {
      _persistCurrentDraft(oldWidget.chat.id);
      if (_isRecordingVoice) {
        unawaited(_cancelVoiceRecord());
      }
      _selectedIds.clear();
      _replyingTo = null;
      _editingMessage = null;
      _clearSearch();
      _quoteTimer?.cancel();
      _quoteId = null;
      _loadingOlder = _olderFailed = _awayFromBottom = false;
      if (_scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
      widget.client.setActiveChat(widget.chat.id);
      _restoreDraft(widget.chat.id);
      _loadChatData();
    }
  }

  void _onClientChanged() {
    final ready = widget.client.isSessionReady;
    if (!_wasReady && ready) {
      _wasReady = true;
      _loadChatData();
    } else if (_wasReady && !ready) {
      _wasReady = false;
    }
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final away = pos.pixels > 160;
    if (away != _awayFromBottom) setState(() => _awayFromBottom = away);
    if (!_showSearch && _quoteId == null && !_olderFailed &&
        pos.pixels > 0 && pos.pixels >= pos.maxScrollExtent - 240) {
      unawaited(_loadOlder());
    }
  }

  bool get _canLoadOlder =>
      !widget.client.isDemoMode &&
      widget.client.isSessionReady &&
      widget.client.canLoadMoreHistory(widget.chat.id) &&
      !_initialLoading;

  Future<void> _loadOlder() async {
    final id = widget.chat.id;
    if (!_canLoadOlder || _loadingOlder || widget.client.isLoadingMoreHistory(id)) return;
    setState(() {
      _loadingOlder = true;
      _olderFailed = false;
    });
    try {
      final count = await widget.client.loadMoreHistory(id);
      // The client also returns 0 on failure; an exhausted page is not an error.
      if (mounted && widget.chat.id == id) {
        _olderFailed = count <= 0 && widget.client.canLoadMoreHistory(id);
      }
    } catch (_) {
      if (mounted && widget.chat.id == id) _olderFailed = true;
    } finally {
      if (mounted && widget.chat.id == id) setState(() => _loadingOlder = false);
    }
  }

  void _loadChatData() {
    final id = widget.chat.id;
    final request = ++_historyRequest;
    setState(() {
      _initialLoading = true;
      _initialFailed = false;
    });
    widget.client.loadHistory(id).then<void>(
      (_) {
        if (!mounted || request != _historyRequest) return;
        setState(() => _initialLoading = false);
        widget.client.resolveChatMembers(id);
      },
      onError: (Object _) {
        if (!mounted || request != _historyRequest) return;
        setState(() {
          _initialLoading = false;
          _initialFailed = true;
        });
      },
    );
    widget.client.markChatRead(id);
  }

  @override
  void dispose() {
    _persistCurrentDraft(widget.chat.id);
    _quoteTimer?.cancel();
    _voiceTimer?.cancel();
    if (_isRecordingVoice) {
      unawaited(TalerNativeBridge.instance.cancelAudioRecord());
    }
    widget.client.removeListener(_onClientChanged);
    _scrollCtrl.removeListener(_onScroll);
    widget.client.clearActiveChat(widget.chat.id);
    _inputCtrl.dispose();
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    _inputFocus.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _showErrorSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _send() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    final editing = _editingMessage;
    final reply = _replyingTo;
    _inputCtrl.clear();
    setState(() {
      _editingMessage = null;
      _replyingTo = null;
    });
    if (editing != null) {
      try {
        await widget.client.editMessage(widget.chat.id, editing.id, text);
      } catch (e) {
        if (mounted) {
          _inputCtrl.text = text;
        }
        _showErrorSnack('Не удалось изменить сообщение: $e');
        return;
      }
    } else {
      _scrollToBottom();
      try {
        await widget.client.sendMessage(widget.chat.id, text, replyTo: reply);
      } catch (e) {
        _showErrorSnack('Сообщение не отправлено: $e');
        return;
      }
    }
    _scrollToBottom();
  }

  Future<void> _retryMessage(TalerMessage msg) async {
    try {
      await widget.client.retrySendMessage(widget.chat.id, msg.id);
    } catch (e) {
      _showErrorSnack('Не удалось отправить повторно: $e');
    }
  }

  Future<void> _deleteMessage(TalerMessage msg, {bool forEveryone = false}) async {
    try {
      await widget.client.deleteMessage(
        widget.chat.id,
        msg.id,
        forEveryone: forEveryone,
      );
    } catch (e) {
      _showErrorSnack('Не удалось удалить сообщение: $e');
    }
  }

  Future<void> _toggleReaction(TalerMessage msg, String emoji) async {
    try {
      await widget.client.toggleReaction(widget.chat.id, msg.id, emoji);
    } catch (e) {
      _showErrorSnack('Не удалось обновить реакцию: $e');
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      if (widget.client.appPreferences.powerSavingMode || MediaQuery.disableAnimationsOf(context)) {
        _scrollCtrl.jumpTo(0);
      } else {
        _scrollCtrl.animateTo(0, duration: const Duration(milliseconds: 200), curve: TalerTheme.easeOutCurve);
      }
    });
  }

  Future<void> _pickAttachment() async {
    final result = await FilePicker.platform.pickFiles();
    if (result == null || result.files.isEmpty) return;
    final file = result.files.first;
    final path = file.path;
    if (path == null) return;
    final ext = (file.extension ?? '').toLowerCase();
    final isImage = {'png', 'jpg', 'jpeg', 'webp', 'gif', 'heic'}.contains(ext);
    final isVideo = {'mp4', 'mov', 'mkv', 'webm', 'm4v', '3gp', 'avi'}.contains(ext);
    try {
      if (isVideo) {
        await widget.client.sendVideoAttachment(
          widget.chat.id,
          filePath: path,
          fileName: file.name,
        );
      } else {
        await widget.client.sendFileAttachment(
          widget.chat.id,
          filePath: path,
          fileName: file.name,
          isImage: isImage,
        );
      }
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не удалось отправить файл: $e')),
      );
    }
  }

  void _onTextChanged(String value) {
    if (_editingMessage == null) {
      unawaited(
        widget.client.saveDraft(
          widget.chat.id,
          value,
          replyToMessageId: _replyingTo?.id,
        ),
      );
    }
    if (value.trim().isEmpty) return;
    final now = DateTime.now();
    if (now.difference(_lastTypingSent) > const Duration(seconds: 4)) {
      _lastTypingSent = now;
      widget.client.sendTyping(widget.chat.id);
    }
  }

  void _startReply(TalerMessage msg) {
    setState(() {
      _editingMessage = null;
      _replyingTo = msg;
    });
    _persistCurrentDraft(widget.chat.id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inputFocus.requestFocus();
    });
  }

  void _toggleSelect(String messageId) {
    setState(() {
      if (_selectedIds.contains(messageId)) {
        _selectedIds.remove(messageId);
      } else {
        _selectedIds.add(messageId);
      }
    });
  }

  void _clearSelection() {
    if (_selectedIds.isEmpty) return;
    setState(() => _selectedIds.clear());
  }

  Future<void> _openLinkUrl(String url) async {
    final opened = await TalerNativeBridge.instance.openUrl(url);
    if (!opened && mounted) {
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Ссылка скопирована')),
      );
    }
  }

  Future<void> _downloadAndOpenFile(
    int chatId,
    TalerMessage msg,
    TalerAttachment file,
  ) async {
    try {
      final downloaded = await widget.client.downloadAndOpenFile(chatId, msg, file);
      if (downloaded == null && mounted) {
        _showErrorSnack('Не удалось скачать файл');
      }
    } catch (e) {
      _showErrorSnack('Ошибка загрузки файла: $e');
    }
  }

  Future<void> _openVideoPlayer(
    int chatId,
    TalerMessage msg,
    TalerAttachment video,
  ) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final source = await widget.client.resolveVideoPlayUrl(chatId, msg, video);
    if (!mounted) return;
    if (source == null || source.isEmpty) {
      _showErrorSnack('Не удалось получить ссылку на видео');
      return;
    }
    await showTalerVideoPlayer(
      context,
      source: source,
      title: video.previewText ?? video.fileName,
      senderName: widget.client.senderDisplayName(msg.senderId, chatId: chatId),
      userAgent: widget.client.session.effectiveProfile.userAgent,
    );
  }

  Future<void> _startVoiceRecord() async {
    if (_isRecordingVoice) return;
    if (!TalerNativeBridge.instance.supportsVoiceRecording) {
      _showErrorSnack('Запись голосовых доступна на Android');
      return;
    }
    unawaited(TalerAudioController.instance.stop());
    final path = await TalerNativeBridge.instance.startAudioRecord();
    if (!mounted) return;
    if (path == null) {
      _showErrorSnack('Нет доступа к микрофону');
      return;
    }
    unawaited(HapticFeedback.mediumImpact());
    _voiceSamples.clear();
    _voiceStopwatch
      ..reset()
      ..start();
    setState(() {
      _isRecordingVoice = true;
      _voiceRecordMs = 0;
    });
    _voiceTimer?.cancel();
    _voiceTimer = Timer.periodic(const Duration(milliseconds: 100), (_) async {
      final rawAmp = await TalerNativeBridge.instance.getAudioAmplitude();
      if (!mounted || !_isRecordingVoice) return;
      // Нелинейное усиление тихого голоса (sqrt) для живой, честной осциллограммы.
      final visualAmp = math.sqrt(rawAmp.clamp(0.0, 1.0)).clamp(0.08, 1.0);
      setState(() {
        _voiceSamples.add(visualAmp);
        if (_voiceSamples.length > 600) {
          _voiceSamples.removeAt(0);
        }
        _voiceRecordMs = _voiceStopwatch.elapsedMilliseconds;
      });
    });
  }

  Future<void> _stopAndSendVoiceRecord() async {
    if (!_isRecordingVoice) return;
    _voiceTimer?.cancel();
    _voiceTimer = null;
    _voiceStopwatch.stop();
    final collectedSamples = List<double>.from(_voiceSamples);
    final fallbackMs = _voiceStopwatch.elapsedMilliseconds;
    _voiceSamples.clear();
    setState(() => _isRecordingVoice = false);
    final recorded = await TalerNativeBridge.instance.stopAudioRecord();
    final durationMs =
        (recorded != null && recorded.durationMs > 0) ? recorded.durationMs : fallbackMs;
    if (recorded == null || durationMs < 350) {
      if (mounted) {
        _showErrorSnack('Слишком короткое голосовое сообщение');
      }
      return;
    }
    try {
      await widget.client.sendVoiceAttachment(
        widget.chat.id,
        filePath: recorded.path,
        durationMs: durationMs,
        waveformSamples: collectedSamples,
      );
      _scrollToBottom();
    } catch (e) {
      _showErrorSnack('Не удалось отправить голосовое: $e');
    }
  }

  Future<void> _cancelVoiceRecord() async {
    _voiceTimer?.cancel();
    _voiceTimer = null;
    _voiceStopwatch.stop();
    _voiceSamples.clear();
    if (_isRecordingVoice && mounted) {
      setState(() => _isRecordingVoice = false);
    } else {
      _isRecordingVoice = false;
    }
    await TalerNativeBridge.instance.cancelAudioRecord();
  }

  Future<void> _copySelectedMessages(List<TalerMessage> all) async {
    final selected = all
        .where((m) => _selectedIds.contains(m.id) && m.text.trim().isNotEmpty)
        .toList();
    if (selected.isEmpty) {
      _showErrorSnack('В выбранных сообщениях нет текста');
      return;
    }
    final combined = selected.map((m) => m.text).join('\n\n');
    await Clipboard.setData(ClipboardData(text: combined));
    if (!mounted) return;
    _clearSelection();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Скопировано сообщений: ${selected.length}')),
    );
  }

  Future<void> _deleteSelectedMessages() async {
    final ids = _selectedIds.toList();
    if (ids.isEmpty) return;
    final confirmed = await showTalerConfirmSheet(
      context,
      icon: TalerIcons.trash,
      title: 'Удалить сообщения (${ids.length})?',
      message: 'Выбранные сообщения будут удалены из этого чата.',
      confirmLabel: 'Удалить',
    );
    if (!confirmed || !mounted) return;
    _clearSelection();
    try {
      await widget.client.deleteMessagesBatch(widget.chat.id, ids);
    } catch (e) {
      _showErrorSnack('Не удалось удалить сообщения: $e');
    }
  }

  Future<void> _openForwardSheet(List<TalerMessage> targets) async {
    if (targets.isEmpty) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final chats = widget.client.chats;
    final selectedChat = await showModalBottomSheet<TalerChat>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _ForwardChatPickerSheet(
        chats: chats,
        client: widget.client,
        count: targets.length,
      ),
    );
    if (selectedChat == null || !mounted) return;
    _clearSelection();
    try {
      await widget.client.forwardMessages(
        fromChatId: widget.chat.id,
        toChatId: selectedChat.id,
        messages: targets,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Переслано в ${selectedChat.title}')),
      );
    } catch (e) {
      _showErrorSnack('Не удалось переслать: $e');
    }
  }

  void _clearSearch() {
    _showSearch = false;
    _search = null;
    _selectedHitId = null;
    _searchCtrl.clear();
    _searchFocus.unfocus();
  }

  void _toggleSearch() {
    if (_showSearch) {
      setState(_clearSearch);
      if (!_mobile) _inputFocus.requestFocus();
    } else {
      _openSearch();
    }
  }

  void _openSearch() {
    if (_selectionMode || _isRecordingVoice) return;
    if (_showSearch) {
      _searchFocus.requestFocus();
      _searchCtrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _searchCtrl.text.length,
      );
    } else {
      setState(() {
        _quoteId = null;
        _showSearch = true;
      });
    }
  }

  void _changeQuery(String value) {
    final query = value.trim();
    final search = query.isEmpty ? null : ChatSearch(query);
    setState(() {
      _search = search;
      _selectedHitId = search == null
          ? null
          : widget.client.messagesForChat(widget.chat.id).reversed
              .where(search.matches).firstOrNull?.id;
      _jumpRequest++;
    });
  }

  void _openReply(String id) {
    if (!widget.client.messagesForChat(widget.chat.id).any((m) => m.id == id)) {
      _showErrorSnack('Исходного сообщения нет в загруженной истории');
      return;
    }
    _quoteTimer?.cancel();
    setState(() {
      if (_showSearch) _clearSearch();
      _quoteId = id;
      _jumpRequest++;
    });
    _quoteTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _quoteId = null);
    });
  }

  Future<void> _showChatMenu(
    BuildContext buttonCtx,
    TalerChat chat,
    bool canDock,
    List<TalerMessage> allMessages,
  ) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final box = buttonCtx.findRenderObject() as RenderBox?;
    final anchorRect = (box != null && box.hasSize)
        ? (box.localToGlobal(Offset.zero) & box.size)
        : null;
    final powerSaving = widget.client.appPreferences.powerSavingMode;

    final action = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Меню чата',
      barrierColor: Colors.black.withValues(alpha: 0.24),
      transitionDuration: Duration(milliseconds: powerSaving ? 80 : 170),
      pageBuilder: (ctx, _, _) {
        final p = TalerTheme.paletteOf(ctx);
        final size = MediaQuery.sizeOf(ctx);
        final pad = MediaQuery.paddingOf(ctx);
        final top = anchorRect != null
            ? (anchorRect.bottom + 8).clamp(pad.top + 12, size.height - 280)
            : pad.top + 60;
        final right = anchorRect != null
            ? (size.width - anchorRect.right).clamp(12.0, size.width - 232)
            : 12.0;

        Widget item({
          required String id,
          required TalerIconData icon,
          required String label,
          bool destructive = false,
        }) {
          final color = destructive ? p.danger : p.fg;
          return Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: () => Navigator.of(ctx).pop(id),
              splashFactory: NoSplash.splashFactory,
              highlightColor: p.fg.withValues(alpha: 0.07),
              child: SizedBox(
                height: 44,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Row(
                    children: [
                      TalerIcon(icon, size: 18, color: color, morph: false),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w500,
                            color: color,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        final surfaceBg = p.isDark
            ? Color(powerSaving ? 0xF515171F : 0xE615171F)
            : Color(powerSaving ? 0xFAFFFFFF : 0xEBFFFFFF);

        final menuCard = Container(
          width: 236,
          decoration: BoxDecoration(
            color: surfaceBg,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: (p.isDark ? Colors.white : Colors.black).withValues(alpha: 0.09),
            ),
            boxShadow: const [
              BoxShadow(
                color: Color(0x55000000),
                blurRadius: 28,
                offset: Offset(0, 12),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              item(
                id: 'profile',
                icon: TalerIcons.user,
                label: chat.isDialog ? 'Профиль' : 'Информация о чате',
              ),
              item(
                id: 'search',
                icon: TalerIcons.search,
                label: 'Поиск по сообщениям',
              ),
              item(
                id: 'mute',
                icon: chat.isMuted ? TalerIcons.bell : TalerIcons.bellOff,
                label: chat.isMuted ? 'Включить звук' : 'Выключить звук',
              ),
              if (allMessages.isNotEmpty)
                item(
                  id: 'select',
                  icon: TalerIcons.checkCheck,
                  label: 'Выбрать сообщения',
                ),
              item(
                id: 'refresh',
                icon: TalerIcons.refresh,
                label: 'Обновить историю',
              ),
              Container(
                height: 4,
                color: (p.isDark ? Colors.white : Colors.black).withValues(alpha: 0.05),
              ),
              item(
                id: 'clear',
                icon: TalerIcons.trash,
                label: 'Очистить историю',
                destructive: true,
              ),
              item(
                id: 'delete_or_leave',
                icon: TalerIcons.logOut,
                label: (chat.isGroup || chat.isChannel)
                    ? 'Покинуть чат'
                    : 'Удалить чат',
                destructive: true,
              ),
            ],
          ),
        );

        return Stack(
          children: [
            Positioned(
              top: top,
              right: right,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: powerSaving
                    ? menuCard
                    : BackdropFilter(
                        filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                        child: menuCard,
                      ),
              ),
            ),
          ],
        );
      },
      transitionBuilder: (ctx, anim, _, child) {
        final curved = Curves.easeOutCubic.transform(anim.value);
        return FadeTransition(
          opacity: AlwaysStoppedAnimation(curved),
          child: Transform.scale(
            scale: 0.92 + 0.08 * curved,
            alignment: Alignment.topRight,
            child: child,
          ),
        );
      },
    );

    if (action == null || !mounted) return;
    switch (action) {
      case 'profile':
        _toggleInfo(canDock, chat);
      case 'search':
        _openSearch();
      case 'mute':
        final willMute = !chat.isMuted;
        await widget.client.toggleChatMute(chat.id);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              willMute ? 'Уведомления чата отключены' : 'Уведомления чата включены',
            ),
          ),
        );
      case 'select':
        final lastNonControl = allMessages.lastWhere(
          (m) => !m.isControl,
          orElse: () => allMessages.last,
        );
        _toggleSelect(lastNonControl.id);
      case 'refresh':
        _loadChatData();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('История обновлена')),
        );
      case 'clear':
        final confirmed = await showTalerConfirmSheet(
          context,
          icon: TalerIcons.trash,
          title: 'Очистить историю?',
          message: 'Все сообщения в «${chat.title}» будут удалены у вас.',
          confirmLabel: 'Очистить',
        );
        if (!confirmed || !mounted) return;
        try {
          await widget.client.clearChatHistory(chat.id);
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('История чата очищена')),
          );
        } catch (e) {
          _showErrorSnack('Не удалось очистить историю: $e');
        }
      case 'delete_or_leave':
        final isGroupOrChannel = chat.isGroup || chat.isChannel;
        final confirmed = await showTalerConfirmSheet(
          context,
          icon: TalerIcons.logOut,
          title: isGroupOrChannel ? 'Покинуть чат?' : 'Удалить чат?',
          message: isGroupOrChannel
              ? 'Вы выйдете из «${chat.title}» и он исчезнет из списка.'
              : 'Чат «${chat.title}» и переписка в нём будут удалены.',
          confirmLabel: isGroupOrChannel ? 'Покинуть' : 'Удалить',
        );
        if (!confirmed || !mounted) return;
        try {
          await widget.client.deleteOrLeaveChat(chat);
          if (!mounted) return;
          if (_mobile) {
            (widget.onBack ?? () => Navigator.of(context).maybePop())();
          }
        } catch (e) {
          _showErrorSnack('Не удалось выполнить действие: $e');
        }
    }
  }

  void _toggleInfo(bool canDock, TalerChat chat) {
    if (canDock) {
      setState(() => _showInfo = !_showInfo);
    } else {
      _openInfoPage(chat);
    }
  }

  void _openInfoPage(TalerChat chat) {
    FocusManager.instance.primaryFocus?.unfocus();
    final client = widget.client;
    Navigator.of(context)
        .push(
          MaterialPageRoute<void>(
            builder: (ctx) {
              final p = TalerTheme.paletteOf(ctx);
              final padTop = MediaQuery.paddingOf(ctx).top;
              return Scaffold(
                backgroundColor: p.settingsBg,
                body: Stack(
                  children: [
                    Positioned.fill(
                      child: ListenableBuilder(
                        listenable: Listenable.merge([
                          client,
                          client.privacySettings,
                          client.appPreferences,
                        ]),
                        builder: (ctx, _) => ChatInfoPanel(
                          client: client,
                          chat: client.store.chats[chat.id] ?? chat,
                          messages: client.messagesForChat(chat.id),
                          fullScreen: true,
                          onSearch: () {
                            Navigator.of(ctx).pop();
                            _openSearch();
                          },
                        ),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: TalerTopFadeOverlay(
                        height: padTop + 50,
                        backgroundColor: p.settingsBg,
                        factor: 0.9,
                        powerSaving: client.appPreferences.powerSavingMode,
                      ),
                    ),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: SafeArea(
                        bottom: false,
                        child: SizedBox(
                          height: 48,
                          child: Row(
                            children: [
                              const SizedBox(width: 4),
                              TalerIconButton(
                                icon: TalerIcons.arrowLeft,
                                tooltip: 'Назад',
                                iconSize: 22,
                                color: p.fg,
                                onPressed: () => Navigator.of(ctx).pop(),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        )
        .whenComplete(() {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_showSearch) {
              FocusManager.instance.primaryFocus?.unfocus();
            }
          });
        });
  }

  void _syncBottomHeight() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = _bottomBarKey.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      final h = box.size.height;
      if (_measuredBottomHeight == null || (h - _measuredBottomHeight!).abs() > 1.0) {
        setState(() => _measuredBottomHeight = h);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = TalerTheme.paletteOf(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.client,
        widget.client.privacySettings,
        widget.client.appPreferences,
      ]),
      builder: (context, _) {
        final prefs = widget.client.appPreferences;
        final chat = widget.client.store.chats[widget.chat.id] ?? widget.chat;
        final all = widget.client.messagesForChat(widget.chat.id);
        final search = _search;
        final hits = search == null
            ? const <TalerMessage>[]
            : all.reversed.where(search.matches).toList(growable: false);
        final current = math.max(0, hits.indexWhere((m) => m.id == _selectedHitId));
        final target = hits.isEmpty ? _quoteId : hits[current].id;
        void move(int delta) {
          if (hits.isEmpty) return;
          setState(() {
            _selectedHitId = hits[(current + delta) % hits.length].id;
            _jumpRequest++;
          });
        }

        final searchBar = _showSearch ? _searchBar(p, hits.length, current, move) : null;
        final noResults = search != null && hits.isEmpty;
        final atOldestHit = search != null && current == hits.length - 1;
        final showStatus = all.isNotEmpty && !_selectionMode &&
            (noResults || _initialFailed || _olderFailed || _loadingOlder ||
                atOldestHit && _canLoadOlder);
        final canDock = !_mobile && MediaQuery.sizeOf(context).width >= 1100;
        final mediaPad = MediaQuery.paddingOf(context);
        final topInset = _mobile
            ? (mediaPad.top + 60.0 + (_showSearch ? 50.0 : 0.0))
            : (60.0 + (_showSearch ? 53.0 : 0.0));
        final fallbackBottom = (_mobile ? 62.0 + mediaPad.bottom : 74.0) +
            ((_replyingTo != null || _editingMessage != null) ? 54.0 : 0.0);
        final bottomInset = _measuredBottomHeight ?? fallbackBottom;
        final glassBg = p.bg2.withValues(
          alpha: prefs.powerSavingMode ? 0.96 : (p.isDark ? 0.78 : 0.84),
        );
        final bottomGlassBg = ChatTokens.chatBackground(p).withValues(
          alpha: prefs.powerSavingMode ? 0.96 : (p.isDark ? 0.78 : 0.86),
        );

        _syncBottomHeight();

        final Widget desktopTopBar = _selectionMode
            ? _selectionHeader(p, all)
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _header(p, chat, canDock, all),
                  ?searchBar,
                ],
              );

        final Widget topOverlay = _mobile
            ? Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      ChatTokens.chatBackground(p).withValues(alpha: 0.72),
                      ChatTokens.chatBackground(p).withValues(alpha: 0.0),
                    ],
                  ),
                ),
                child: _selectionMode
                    ? _mobileSelectionHeader(p, all)
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _mobileFloatingHeader(p, chat, canDock, all),
                          ?searchBar,
                        ],
                      ),
              )
            : prefs.powerSavingMode
                ? ColoredBox(color: glassBg, child: desktopTopBar)
                : ClipRect(
                    child: BackdropFilter(
                      filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                      child: ColoredBox(color: glassBg, child: desktopTopBar),
                    ),
                  );

        final Widget desktopBottomBar = _selectionMode
            ? _selectionActionBar(p, all, mobile: false)
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_replyingTo != null || _editingMessage != null) _replyBar(p, chat),
                  _composer(p),
                ],
              );

        final Widget bottomOverlay = _mobile
            ? Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [
                      ChatTokens.chatBackground(p).withValues(alpha: 0.88),
                      ChatTokens.chatBackground(p).withValues(alpha: 0.0),
                    ],
                  ),
                ),
                child: SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                    child: _selectionMode
                        ? _selectionActionBar(p, all, mobile: true)
                        : _isRecordingVoice
                            ? _voiceRecordingBar(p)
                            : Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_replyingTo != null || _editingMessage != null) ...[
                                    _mobileReplyBar(p, chat),
                                    const SizedBox(height: 6),
                                  ],
                                  _mobileComposer(p),
                                ],
                              ),
                  ),
                ),
              )
            : prefs.powerSavingMode
                ? ColoredBox(color: bottomGlassBg, child: desktopBottomBar)
                : ClipRect(
                    child: BackdropFilter(
                      filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                      child: ColoredBox(color: bottomGlassBg, child: desktopBottomBar),
                    ),
                  );

        final stack = Stack(
          children: [
            Positioned.fill(
              child: _messageList(
                p,
                chat,
                all,
                targetId: target,
                topInset: topInset + (showStatus ? 56.0 : 0.0),
                bottomInset: bottomInset,
              ),
            ),
            if (showStatus)
              Positioned(
                top: topInset + 4,
                left: 12,
                right: 12,
                child: Center(child: _historyStatus(p, noResults: noResults)),
              ),
            if (_awayFromBottom && all.isNotEmpty && !_selectionMode)
              Positioned(
                right: 14,
                bottom: bottomInset + 8,
                child: TalerIconButton(
                  icon: TalerIcons.chevronDown,
                  tooltip: 'К последним сообщениям',
                  backgroundColor: p.surface,
                  color: p.fg,
                  size: 44,
                  onPressed: _scrollToBottom,
                ),
              ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: topOverlay,
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: KeyedSubtree(
                key: _bottomBarKey,
                child: bottomOverlay,
              ),
            ),
          ],
        );

        final center = CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyF, control: true): _openSearch,
            const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _openSearch,
            if (_showSearch && !_selectionMode) ...{
              const SingleActivator(LogicalKeyboardKey.escape): _toggleSearch,
              const SingleActivator(LogicalKeyboardKey.f3): () => move(1),
              const SingleActivator(LogicalKeyboardKey.f3, shift: true): () => move(-1),
            },
          },
          child: Focus(
            autofocus: !_mobile,
            skipTraversal: true,
            child: TelegramChatBackground(
              baseColor: ChatTokens.chatBackground(p),
              showPattern: prefs.showChatWallpaper && !prefs.powerSavingMode,
              child: stack,
            ),
          ),
        );
        final hasInlineState = _selectionMode ||
            _isRecordingVoice ||
            _showSearch ||
            _replyingTo != null ||
            _editingMessage != null;
        final wrapped = _mobile
            ? PopScope(
                canPop: !hasInlineState,
                onPopInvokedWithResult: (didPop, _) {
                  if (didPop) {
                    FocusManager.instance.primaryFocus?.unfocus();
                    return;
                  }
                  if (_selectionMode) {
                    _clearSelection();
                    return;
                  }
                  if (_isRecordingVoice) {
                    unawaited(_cancelVoiceRecord());
                    return;
                  }
                  if (_showSearch) {
                    _toggleSearch();
                    return;
                  }
                  if (_replyingTo != null || _editingMessage != null) {
                    setState(() {
                      if (_editingMessage != null) _inputCtrl.clear();
                      _replyingTo = null;
                      _editingMessage = null;
                    });
                    _persistCurrentDraft(widget.chat.id);
                  }
                },
                child: center,
              )
            : center;
        if (!(canDock && _showInfo)) return wrapped;
        return Row(
          children: [
            Expanded(child: wrapped),
            SizedBox(
              width: 340,
              child: ChatInfoPanel(
                key: ValueKey('info_${chat.id}'),
                client: widget.client,
                chat: chat,
                messages: all,
                onClose: () => setState(() => _showInfo = false),
                onSearch: _openSearch,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _glassPill(
    TalerPalette p, {
    required Widget child,
    double radius = 999,
  }) {
    final bg = p.isDark
        ? const Color(0xCC181A22)
        : const Color(0xDCFFFFFF);
    final border = (p.isDark ? Colors.white : Colors.black).withValues(alpha: 0.08);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: Container(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: border),
          ),
          child: child,
        ),
      ),
    );
  }

  Widget _mobileFloatingHeader(
    TalerPalette p,
    TalerChat chat,
    bool canDock,
    List<TalerMessage> allMessages,
  ) {
    final peer = chat.peerId != null ? widget.client.contactById(chat.peerId!) : null;
    final offline = !widget.client.isDemoMode && !widget.client.isSessionReady;
    final live = !offline && (chat.isOnline || (chat.typingLabel?.isNotEmpty ?? false));
    final subtitle = offline ? 'Подключение…' : ChatTokens.chatStatus(chat);

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(
          children: [
            _glassPill(
              p,
              child: TalerIconButton(
                icon: TalerIcons.arrowLeft,
                tooltip: 'Назад',
                size: 44,
                iconSize: 20,
                color: p.fg,
                onPressed: () {
                  FocusManager.instance.primaryFocus?.unfocus();
                  (widget.onBack ?? () => Navigator.of(context).maybePop())();
                },
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Align(
                alignment: Alignment.center,
                child: _glassPill(
                  p,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => _toggleInfo(canDock, chat),
                    child: SizedBox(
                      height: 44,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(6, 0, 14, 0),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TalerAvatar(
                              seedId: chat.peerId ?? chat.id,
                              initials: chat.initials,
                              imageUrl: chat.avatarUrl ?? peer?.avatarUrl,
                              size: 32,
                              onlineBorderColor: p.surface,
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          chat.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 14.5,
                                            fontWeight: FontWeight.w600,
                                            color: p.fg,
                                          ),
                                        ),
                                      ),
                                      if (chat.isOfficial) ...[
                                        const SizedBox(width: 4),
                                        TalerIcon(
                                          TalerIcons.badgeCheck,
                                          size: 14,
                                          color: p.accent,
                                          strokeWidth: 2.1,
                                          duotone: true,
                                        ),
                                      ],
                                    ],
                                  ),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: live ? p.accent : p.fg2,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            _glassPill(
              p,
              child: SizedBox(
                height: 44,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TalerIconButton(
                        icon: TalerIcons.search,
                        tooltip: 'Поиск в чате',
                        size: 40,
                        iconSize: 19,
                        color: _showSearch ? p.accent : p.fg,
                        onPressed: _toggleSearch,
                      ),
                      Builder(
                        builder: (menuBtnCtx) => TalerIconButton(
                          icon: TalerIcons.more,
                          tooltip: 'Меню чата',
                          size: 40,
                          iconSize: 19,
                          color: p.fg,
                          onPressed: () => unawaited(
                            _showChatMenu(menuBtnCtx, chat, canDock, allMessages),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _mobileReplyBar(TalerPalette p, TalerChat chat) {
    final editing = _editingMessage;
    final target = editing ?? _replyingTo!;
    final title = editing != null
        ? 'Изменение сообщения'
        : 'Ответ ${widget.client.senderDisplayName(target.senderId, chatId: chat.id)}';
    return _glassPill(
      p,
      radius: 18,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
        child: Row(
          children: [
            TalerIcon(editing != null ? TalerIcons.pencil : TalerIcons.reply, size: 17, color: p.accent),
            const SizedBox(width: 10),
            Container(
              width: 3,
              height: 30,
              decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(2)),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: p.accent),
                  ),
                  Text(
                    target.text.isEmpty ? 'Вложение' : target.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: p.fg2),
                  ),
                ],
              ),
            ),
            TalerIconButton(
              icon: TalerIcons.close,
              tooltip: 'Отменить',
              size: 32,
              iconSize: 16,
              color: p.fg3,
              onPressed: () => setState(() {
                if (_editingMessage != null) _inputCtrl.clear();
                _replyingTo = null;
                _editingMessage = null;
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _mobileComposer(TalerPalette p) {
    final fontSize = widget.client.appPreferences.messageFontSize;
    final textField = TextField(
      controller: _inputCtrl,
      focusNode: _inputFocus,
      onChanged: _onTextChanged,
      minLines: 1,
      maxLines: 6,
      textCapitalization: TextCapitalization.sentences,
      keyboardType: TextInputType.multiline,
      style: TextStyle(fontSize: fontSize, height: 1.32, color: p.fg),
      decoration: InputDecoration(
        hintText: 'Сообщение',
        hintStyle: TextStyle(fontSize: fontSize, height: 1.32, color: p.fg3),
        isDense: true,
        filled: false,
        contentPadding: const EdgeInsets.symmetric(vertical: 11),
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
      ),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: _glassPill(
            p,
            radius: 23,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 4, 0),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 44),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: textField,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    if (_editingMessage == null &&
                        TalerNativeBridge.instance.supportsVoiceRecording)
                      SizedBox(
                        height: 44,
                        child: Center(
                          child: TalerIconButton(
                            icon: TalerIcons.mic,
                            tooltip: 'Голосовое сообщение',
                            size: 36,
                            iconSize: 19,
                            color: p.fg2,
                            onPressed: () => unawaited(_startVoiceRecord()),
                          ),
                        ),
                      ),
                    SizedBox(
                      height: 44,
                      child: Center(
                        child: TalerIconButton(
                          icon: TalerIcons.paperclip,
                          tooltip: 'Прикрепить файл',
                          size: 36,
                          iconSize: 19,
                          color: p.fg2,
                          onPressed: _pickAttachment,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        TalerIconButton(
          icon: _editingMessage != null ? TalerIcons.check : TalerIcons.send,
          tooltip: _editingMessage != null ? 'Сохранить' : 'Отправить',
          circle: true,
          size: 46,
          iconSize: 19,
          color: Colors.white,
          backgroundColor: p.accent,
          onPressed: _send,
        ),
      ],
    );
  }

  Widget _header(
    TalerPalette p,
    TalerChat chat,
    bool canDock,
    List<TalerMessage> allMessages,
  ) {
    final peer = chat.peerId != null ? widget.client.contactById(chat.peerId!) : null;
    final offline = !widget.client.isDemoMode && !widget.client.isSessionReady;
    final live = !offline && (chat.isOnline || (chat.typingLabel?.isNotEmpty ?? false));
    final subtitle = offline ? 'Подключение…' : ChatTokens.chatStatus(chat);
    return SafeArea(
      bottom: false,
      top: _mobile,
      child: Container(
        height: _mobile ? 56 : 60,
        padding: EdgeInsets.only(left: _mobile ? 8 : 20, right: 16),
        decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
          child: Row(
            children: [
              if (_mobile) ...[
                TalerIconButton(
                  icon: TalerIcons.arrowLeft,
                  tooltip: 'Назад',
                  iconSize: 22,
                  color: p.accent,
                  onPressed: () {
                    FocusManager.instance.primaryFocus?.unfocus();
                    (widget.onBack ?? () => Navigator.of(context).maybePop())();
                  },
                ),
                const SizedBox(width: 2),
              ],
              TalerAvatar(
                seedId: chat.peerId ?? chat.id,
                initials: chat.initials,
                imageUrl: chat.avatarUrl ?? peer?.avatarUrl,
                size: _mobile ? 36 : 40,
                onlineBorderColor: p.bg2,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _toggleInfo(canDock, chat),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              chat.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: p.fg),
                            ),
                          ),
                          if (chat.isOfficial) ...[
                            const SizedBox(width: 4),
                            TalerIcon(TalerIcons.badgeCheck, size: 15, color: p.accent, strokeWidth: 2),
                          ],
                        ],
                      ),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: live ? p.accent : p.fg3),
                      ),
                    ],
                  ),
                ),
              ),
              TalerIconButton(
                icon: TalerIcons.search,
                tooltip: 'Поиск в чате',
                iconSize: 18,
                color: _showSearch ? p.fg : p.fg2,
                onPressed: _toggleSearch,
              ),
              if (!_mobile) ...[
                TalerIconButton(
                  icon: TalerIcons.panelLeft,
                  tooltip: _showInfo && canDock ? 'Скрыть профиль' : 'Показать профиль',
                  iconSize: 18,
                  color: canDock && _showInfo ? p.fg : p.fg2,
                  onPressed: () => _toggleInfo(canDock, chat),
                ),
                Builder(
                  builder: (menuBtnCtx) => TalerIconButton(
                    icon: TalerIcons.more,
                    tooltip: 'Меню чата',
                    iconSize: 18,
                    color: p.fg2,
                    onPressed: () => unawaited(
                      _showChatMenu(menuBtnCtx, chat, canDock, allMessages),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
    );
  }

  Widget _searchBar(TalerPalette p, int count, int current, ValueChanged<int> move) {
    final size = _mobile ? 42.0 : 36.0;
    final field = SizedBox(
      height: size,
      child: Padding(
        padding: const EdgeInsets.only(left: 12, right: 2),
        child: Row(
          children: [
            if (_search == null) ...[
              TalerIcon(TalerIcons.search, size: 16, color: p.fg3),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: TextField(
                controller: _searchCtrl,
                focusNode: _searchFocus,
                autofocus: true,
                textInputAction: TextInputAction.search,
                onChanged: _changeQuery,
                onEditingComplete: () {},
                onSubmitted: (_) => _mobile ? _searchFocus.unfocus() : move(1),
                style: TextStyle(fontSize: 14, color: p.fg),
                decoration: InputDecoration(
                  hintText: 'Поиск по переписке',
                  hintStyle: TextStyle(fontSize: 14, color: p.fg3),
                  isDense: true,
                  filled: false,
                  contentPadding: EdgeInsets.zero,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                ),
              ),
            ),
            if (_search != null)
              Semantics(
                liveRegion: true,
                label: count == 0 ? 'Нет совпадений' : 'Сообщение ${current + 1} из $count',
                excludeSemantics: true,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 76),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      count == 0 ? '0' : '${current + 1}/$count',
                      style: TalerTheme.tabularStyle(size: 12, color: p.fg2),
                    ),
                  ),
                ),
              ),
            if (count > 0) ...[
              TalerIconButton(
                icon: TalerIcons.chevronUp,
                tooltip: 'К более раннему совпадению',
                size: size,
                color: p.accent,
                onPressed: () => move(1),
              ),
              TalerIconButton(
                icon: TalerIcons.chevronDown,
                tooltip: 'К более позднему совпадению',
                size: size,
                color: p.accent,
                onPressed: () => move(-1),
              ),
            ],
            TalerIconButton(
              icon: TalerIcons.close,
              tooltip: 'Закрыть поиск',
              size: size,
              iconSize: 16,
              color: p.fg2,
              onPressed: _toggleSearch,
            ),
          ],
        ),
      ),
    );
    if (_mobile) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: _glassPill(p, child: field),
      );
    }
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
      child: DecoratedBox(
        decoration: BoxDecoration(color: p.bg3, borderRadius: BorderRadius.circular(10)),
        child: field,
      ),
    );
  }

  Widget _historyStatus(TalerPalette p, {required bool noResults, bool empty = false}) {
    final loading = _initialLoading || _loadingOlder;
    final offline = !widget.client.isSessionReady;
    String? statusLabel() {
      if (loading) return 'Загрузка сообщений…';
      if (offline && (empty || _initialFailed || _olderFailed)) return 'Нет подключения к сети';
      if (_initialFailed) return 'Не удалось загрузить историю';
      if (_olderFailed) return 'История не обновилась';
      if (noResults) return 'В загруженных сообщениях ничего не найдено';
      if (empty) return 'Сообщений пока нет';
      return null;
    }

    final label = statusLabel();
    final showAction = !loading && !offline && (_initialFailed || !empty && _canLoadOlder);
    return Material(
      color: p.surface,
      borderRadius: BorderRadius.circular(18),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            if (loading)
              SizedBox.square(
                dimension: 14,
                child: CircularProgressIndicator(strokeWidth: 2, color: p.accent),
              ),
            if (label != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Text(label, textAlign: TextAlign.center, style: TextStyle(color: p.fg2, fontSize: 13)),
              ),
            if (showAction)
              TextButton(
                onPressed: _initialFailed ? _loadChatData : _loadOlder,
                child: Text(_initialFailed || _olderFailed ? 'Повторить' : 'Загрузить более ранние'),
              ),
          ],
        ),
      ),
    );
  }

  List<_Entry> _entries(List<TalerMessage> messages) {
    final out = <_Entry>[];
    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      final prev = i > 0 ? messages[i - 1] : null;
      final next = i + 1 < messages.length ? messages[i + 1] : null;
      final newDay = prev == null || !ChatTokens.sameDay(prev.time, m.time);
      final nextNewDay = next == null || !ChatTokens.sameDay(m.time, next.time);
      if (newDay) out.add(_Entry.day(m.time));
      final first = prev == null || newDay || prev.senderId != m.senderId || prev.isControl;
      final last = next == null || nextNewDay || next.senderId != m.senderId || next.isControl;
      out.add(_Entry.message(m, first: first, last: last));
    }
    return out;
  }

  Widget _messageList(
    TalerPalette p,
    TalerChat chat,
    List<TalerMessage> messages, {
    required String? targetId,
    required double topInset,
    required double bottomInset,
  }) {
    if (messages.isEmpty) {
      return Padding(
        padding: EdgeInsets.only(top: topInset, bottom: bottomInset),
        child: Center(child: _historyStatus(p, noResults: false, empty: true)),
      );
    }
    final myId = widget.client.currentUser?.id ?? 1;
    final prefs = widget.client.appPreferences;
    final entries = _entries(messages);
    final target = targetId == null ? -1 : entries.indexWhere((e) => e.message?.id == targetId);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final side = _mobile ? 12.0 : math.max(20.0, (width - 760) / 2);
        final content = width - side * 2;
        final maxBubble = content * (_mobile ? 0.82 : 0.68);
        return MessageTimeline(
          controller: _scrollCtrl,
          targetIndex: target < 0 ? null : entries.length - 1 - target,
          jumpRequest: _jumpRequest,
          padding: EdgeInsets.fromLTRB(side, topInset + 10, side, bottomInset + 10),
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final e = entries[entries.length - 1 - index];
            final day = e.day;
            if (day != null) return ChatDayChip(label: ChatTokens.dayLabel(day));
            final m = e.message!;
            final isMine = m.senderId == myId;
            final group = chat.isGroup;
            final senderName = widget.client.senderDisplayName(m.senderId, chatId: chat.id);
            final rowMaxBubble = math.max(
              120.0,
              group && !isMine ? maxBubble - 44 : maxBubble,
            );
            final replyId = m.replyTo?.messageId;
            final row = MessageRow(
              search: _search,
              onOpenReply: replyId == null || replyId.isEmpty ? null : () => _openReply(replyId),
              message: m,
              isMine: isMine,
              firstInRun: e.first,
              lastInRun: e.last,
              showSender: group && !isMine,
              senderName: senderName,
              senderAvatarUrl: widget.client.contactById(m.senderId)?.avatarUrl,
              maxBubbleWidth: rowMaxBubble,
              peerReadMark: chat.peerReadMark,
              messageFontSize: prefs.messageFontSize,
              bubbleRadius: prefs.bubbleRadius,
              selectionMode: _selectionMode,
              isSelected: _selectedIds.contains(m.id),
              onToggleSelect: () => _toggleSelect(m.id),
              onSwipeReply: () => _startReply(m),
              onDoubleTapQuickReaction: () {
                unawaited(HapticFeedback.selectionClick());
                unawaited(_toggleReaction(m, '❤️'));
              },
              onBubbleActions: (rect) => _showMessageActions(
                m,
                isMine,
                anchorRect: rect,
                firstInRun: e.first,
                showName: group && !isMine,
                senderName: senderName,
                maxBubbleWidth: rowMaxBubble,
                peerReadMark: chat.peerReadMark,
              ),
              onShowHistory: m.isEdited ? () => _showEditHistory(m) : null,
              onRetry: m.status == 'error' ? () => _retryMessage(m) : null,
              onOpenPhoto: (photo) => _openPhotoViewer(messages, chat.id, m, photo),
              onOpenVideo: (video) => unawaited(_openVideoPlayer(chat.id, m, video)),
              onOpenFile: (file) => unawaited(_downloadAndOpenFile(chat.id, m, file)),
              fileProgressOf: (file) => widget.client.downloadProgressFor(
                TalerClient.attachmentKey(m.id, file),
              ),
              onResolveAudio: (audio) =>
                  widget.client.resolveAudioPlaySource(chat.id, m, audio),
              onOpenLink: (url) => unawaited(_openLinkUrl(url)),
              onToggleReaction: (emoji) => _toggleReaction(m, emoji),
            );
            final highlighted = !_selectionMode && m.id == targetId;
            return DecoratedBox(
              key: ValueKey(m.id),
              decoration: BoxDecoration(
                color: highlighted ? p.accentMuted : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
              ),
              child: row,
            );
          },
        );
      },
    );
  }

  Widget _replyBar(TalerPalette p, TalerChat chat) {
    final editing = _editingMessage;
    final target = editing ?? _replyingTo!;
    final title = editing != null
        ? 'Изменение сообщения'
        : 'Ответ ${widget.client.senderDisplayName(target.senderId, chatId: chat.id)}';
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: p.line))),
      child: Row(
        children: [
          TalerIcon(editing != null ? TalerIcons.pencil : TalerIcons.reply, size: 18, color: p.accent),
          const SizedBox(width: 12),
          Container(
            width: 3,
            height: 32,
            decoration: BoxDecoration(color: p.accent, borderRadius: BorderRadius.circular(2)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: p.accent),
                ),
                Text(
                  target.text.isEmpty ? 'Вложение' : target.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: p.fg2),
                ),
              ],
            ),
          ),
          TalerIconButton(
            icon: TalerIcons.close,
            tooltip: 'Отменить',
            size: 32,
            iconSize: 16,
            color: p.fg3,
            onPressed: () => setState(() {
              if (_editingMessage != null) _inputCtrl.clear();
              _replyingTo = null;
              _editingMessage = null;
            }),
          ),
        ],
      ),
    );
  }

  Widget _composer(TalerPalette p) {
    final textField = TextField(
      controller: _inputCtrl,
      focusNode: _inputFocus,
      onChanged: _onTextChanged,
      minLines: 1,
      maxLines: 6,
      textCapitalization: TextCapitalization.sentences,
      keyboardType: TextInputType.multiline,
      style: TextStyle(fontSize: 15, color: p.fg),
      decoration: InputDecoration(
        hintText: 'Сообщение',
        hintStyle: TextStyle(fontSize: 15, color: p.fg3),
        isDense: true,
        filled: false,
        contentPadding: const EdgeInsets.symmetric(vertical: 9),
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
      ),
    );
    final field = _mobile
        ? textField
        : CallbackShortcuts(
            bindings: <ShortcutActivator, VoidCallback>{
              const SingleActivator(LogicalKeyboardKey.enter): _send,
            },
            child: textField,
          );
    final box = Container(
      padding: EdgeInsets.all(_mobile ? 4 : 6),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(_mobile ? 22 : 16),
        border: Border.all(color: p.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          TalerIconButton(
            icon: TalerIcons.paperclip,
            tooltip: 'Прикрепить файл',
            iconSize: 20,
            color: p.fg3,
            onPressed: _pickAttachment,
          ),
          const SizedBox(width: 2),
          Expanded(child: field),
          const SizedBox(width: 4),
          TalerIconButton(
            icon: _editingMessage != null ? TalerIcons.check : TalerIcons.send,
            tooltip: _editingMessage != null ? 'Сохранить' : 'Отправить',
            circle: true,
            iconSize: 17,
            color: Colors.white,
            backgroundColor: p.accent,
            onPressed: _send,
          ),
        ],
      ),
    );
    return Container(
      decoration: _mobile ? BoxDecoration(border: Border(top: BorderSide(color: p.line))) : null,
      padding: _mobile ? const EdgeInsets.fromLTRB(12, 6, 12, 8) : const EdgeInsets.fromLTRB(20, 4, 20, 16),
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: _mobile ? double.infinity : 760),
            child: box,
          ),
        ),
      ),
    );
  }

  void _showMessageActions(
    TalerMessage msg,
    bool isMine, {
    Rect? anchorRect,
    required bool firstInRun,
    required bool showName,
    required String senderName,
    required double maxBubbleWidth,
    int? peerReadMark,
  }) {
    HapticFeedback.mediumImpact();
    final p = TalerTheme.paletteOf(context);
    final prefs = widget.client.appPreferences;

    final actions = <TalerMessageAction>[
      if (isMine && msg.status == 'error')
        TalerMessageAction(
          icon: TalerIcons.refresh,
          label: 'Повторить отправку',
          color: p.accent,
          onTap: () => _retryMessage(msg),
        ),
      TalerMessageAction(
        icon: TalerIcons.reply,
        label: 'Ответить',
        onTap: () => _startReply(msg),
      ),
      TalerMessageAction(
        icon: TalerIcons.arrowUpRight,
        label: 'Переслать',
        onTap: () => unawaited(_openForwardSheet([msg])),
      ),
      TalerMessageAction(
        icon: TalerIcons.checkCheck,
        label: 'Выбрать',
        onTap: () => _toggleSelect(msg.id),
      ),
      if (msg.text.isNotEmpty)
        TalerMessageAction(
          icon: TalerIcons.copy,
          label: 'Копировать текст',
          onTap: () {
            Clipboard.setData(ClipboardData(text: msg.text));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Текст скопирован')),
            );
          },
        ),
      if (isMine && !msg.deletedByPeer && msg.status != 'error' && !msg.id.startsWith('temp_'))
        TalerMessageAction(
          icon: TalerIcons.pencil,
          label: 'Изменить',
          onTap: () {
            setState(() {
              _replyingTo = null;
              _editingMessage = msg;
              _inputCtrl.text = msg.text;
              _inputCtrl.selection = TextSelection.collapsed(
                offset: _inputCtrl.text.length,
              );
            });
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _inputFocus.requestFocus();
            });
          },
        ),
      if (msg.isEdited)
        TalerMessageAction(
          icon: TalerIcons.history,
          label: 'История правок',
          onTap: () => _showEditHistory(msg),
        ),
      if (widget.client.isDemoMode && !msg.deletedByPeer)
        TalerMessageAction(
          icon: TalerIcons.shield,
          label: 'Симулировать удаление',
          color: p.warning,
          onTap: () => widget.client.simulatePeerDeleteInDemo(widget.chat.id, msg.id),
        ),
      if (isMine && !msg.deletedByPeer && msg.status != 'error' && !msg.id.startsWith('temp_'))
        TalerMessageAction(
          icon: TalerIcons.trash,
          label: 'Удалить у всех',
          destructive: true,
          onTap: () => _deleteMessage(msg, forEveryone: true),
        ),
      TalerMessageAction(
        icon: TalerIcons.trash,
        label: 'Удалить у себя',
        destructive: true,
        onTap: () => _deleteMessage(msg, forEveryone: false),
      ),
    ];

    showTalerMessageActionsOverlay(
      context: context,
      message: msg,
      isMine: isMine,
      firstInRun: firstInRun,
      showName: showName,
      senderName: senderName,
      maxBubbleWidth: maxBubbleWidth,
      fontSize: prefs.messageFontSize,
      cornerRadius: prefs.bubbleRadius,
      peerReadMark: peerReadMark,
      anchorRect: anchorRect,
      powerSaving: prefs.powerSavingMode,
      actions: actions,
      onToggleReaction: (emoji) => _toggleReaction(msg, emoji),
      onShowHistory: msg.isEdited ? () => _showEditHistory(msg) : null,
      onRetry: msg.status == 'error' ? () => _retryMessage(msg) : null,
    );
  }

  void _openPhotoViewer(
    List<TalerMessage> allMessages,
    int chatId,
    TalerMessage targetMessage,
    TalerAttachment targetPhoto,
  ) {
    FocusManager.instance.primaryFocus?.unfocus();
    final items = <TalerPhotoViewerItem>[];
    var initialIndex = 0;
    for (final msg in allMessages) {
      final sender = widget.client.senderDisplayName(msg.senderId, chatId: chatId);
      for (final a in msg.attachments) {
        if (a.type == 'PHOTO' && a.url != null) {
          if (msg.id == targetMessage.id &&
              (identical(a, targetPhoto) || a.url == targetPhoto.url)) {
            initialIndex = items.length;
          }
          items.add(
            TalerPhotoViewerItem(
              attachment: a,
              senderName: sender,
              timestamp: msg.time,
              caption: msg.text,
            ),
          );
        }
      }
    }
    if (items.isEmpty && targetPhoto.url != null) {
      items.add(
        TalerPhotoViewerItem(
          attachment: targetPhoto,
          senderName: widget.client.senderDisplayName(
            targetMessage.senderId,
            chatId: chatId,
          ),
          timestamp: targetMessage.time,
          caption: targetMessage.text,
        ),
      );
    }
    unawaited(
      showTalerPhotoViewer(context, items: items, initialIndex: initialIndex),
    );
  }

  void _showEditHistory(TalerMessage msg) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final p = TalerTheme.paletteOf(ctx);
        final bottom = MediaQuery.paddingOf(ctx).bottom;
        Widget entry(String label, String text) => Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TalerTheme.tabularStyle(size: 12, color: p.accent),
                  ),
                  const SizedBox(height: 4),
                  SelectableText(
                    text,
                    style: TextStyle(fontSize: 14.5, height: 1.4, color: p.fg),
                  ),
                ],
              ),
            );
        return Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.72,
          ),
          decoration: BoxDecoration(
            color: p.settingsBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
            border: Border(top: BorderSide(color: p.line2)),
          ),
          padding: EdgeInsets.fromLTRB(16, 12, 16, bottom + 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    color: p.fg.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Row(
                children: [
                  const TalerSettingsBadge(
                    icon: TalerIcons.history,
                    size: 34,
                    iconSize: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'История правок',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: p.fg,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: TalerSettingsGroup(
                    children: [
                      entry('Текущая версия', msg.text),
                      for (final rev in msg.editHistory.reversed)
                        entry(
                          DateFormat('dd.MM.yyyy • HH:mm').format(
                            DateTime.fromMillisecondsSinceEpoch(rev.timestamp),
                          ),
                          rev.text,
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                height: 46,
                child: FilledButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  style: FilledButton.styleFrom(
                    backgroundColor: p.accent,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  child: const Text('Закрыть'),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _mobileSelectionHeader(TalerPalette p, List<TalerMessage> all) {
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(
          children: [
            _glassPill(
              p,
              child: TalerIconButton(
                icon: TalerIcons.close,
                tooltip: 'Отменить выбор',
                size: 44,
                iconSize: 19,
                color: p.fg,
                onPressed: _clearSelection,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Align(
                alignment: Alignment.center,
                child: _glassPill(
                  p,
                  child: SizedBox(
                    height: 44,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: Center(
                        widthFactor: 1.0,
                        child: Text(
                          'Выбрано: ${_selectedIds.length}',
                          style: TalerTheme.tabularStyle(
                            size: 15,
                            weight: FontWeight.w600,
                            color: p.fg,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            _glassPill(
              p,
              child: TalerIconButton(
                icon: TalerIcons.trash,
                tooltip: 'Удалить выбранные',
                size: 44,
                iconSize: 19,
                color: p.danger,
                onPressed: () => unawaited(_deleteSelectedMessages()),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _selectionHeader(TalerPalette p, List<TalerMessage> all) {
    return Container(
      height: 60,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: p.line))),
      child: Row(
        children: [
          TalerIconButton(
            icon: TalerIcons.close,
            tooltip: 'Отменить выбор',
            iconSize: 18,
            color: p.fg,
            onPressed: _clearSelection,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Выбрано: ${_selectedIds.length}',
              style: TalerTheme.tabularStyle(
                size: 16,
                weight: FontWeight.w600,
                color: p.fg,
              ),
            ),
          ),
          TalerIconButton(
            icon: TalerIcons.trash,
            tooltip: 'Удалить выбранные',
            iconSize: 18,
            color: p.danger,
            onPressed: () => unawaited(_deleteSelectedMessages()),
          ),
        ],
      ),
    );
  }

  Widget _selectionActionBar(
    TalerPalette p,
    List<TalerMessage> all, {
    required bool mobile,
  }) {
    final selected =
        all.where((m) => _selectedIds.contains(m.id)).toList();

    Widget actionBtn({
      required TalerIconData icon,
      required String label,
      required Color color,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(14),
            splashFactory: NoSplash.splashFactory,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  TalerIcon(icon, size: 17, color: color, morph: false),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: color,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final bar = Row(
      children: [
        actionBtn(
          icon: TalerIcons.arrowUpRight,
          label: 'Переслать',
          color: p.accent,
          onTap: () => unawaited(_openForwardSheet(selected)),
        ),
        actionBtn(
          icon: TalerIcons.copy,
          label: 'Копировать',
          color: p.fg,
          onTap: () => unawaited(_copySelectedMessages(all)),
        ),
        actionBtn(
          icon: TalerIcons.trash,
          label: 'Удалить',
          color: p.danger,
          onTap: () => unawaited(_deleteSelectedMessages()),
        ),
      ],
    );

    if (mobile) {
      return _glassPill(
        p,
        radius: 22,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: bar,
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: p.line))),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: bar,
        ),
      ),
    );
  }

  Widget _voiceRecordingBar(TalerPalette p) {
    final totalSecs = _voiceRecordMs ~/ 1000;
    final mins = totalSecs ~/ 60;
    final secs = (totalSecs % 60).toString().padLeft(2, '0');
    final tenths = (_voiceRecordMs % 1000) ~/ 100;
    final pulse = ((_voiceRecordMs ~/ 450) % 2) == 0;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: _glassPill(
            p,
            radius: 23,
            child: SizedBox(
              height: 44,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 4, 0),
                child: Row(
                  children: [
                    AnimatedOpacity(
                      opacity: pulse ? 1.0 : 0.35,
                      duration: const Duration(milliseconds: 220),
                      child: Container(
                        width: 9,
                        height: 9,
                        decoration: BoxDecoration(
                          color: p.danger,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '$mins:$secs.$tenths',
                      style: TalerTheme.tabularStyle(
                        size: 14,
                        weight: FontWeight.w600,
                        color: p.fg,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: SizedBox(
                        height: 24,
                        child: CustomPaint(
                          painter: _LiveRecordingWaveformPainter(
                            samples: _voiceSamples,
                            color: p.accent,
                            idleColor: p.fg.withValues(alpha: 0.16),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    TalerIconButton(
                      icon: TalerIcons.trash,
                      tooltip: 'Отменить запись',
                      size: 36,
                      iconSize: 17,
                      color: p.danger,
                      onPressed: () => unawaited(_cancelVoiceRecord()),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        TalerIconButton(
          icon: TalerIcons.send,
          tooltip: 'Отправить голосовое',
          circle: true,
          size: 46,
          iconSize: 19,
          color: Colors.white,
          backgroundColor: p.accent,
          onPressed: () => unawaited(_stopAndSendVoiceRecord()),
        ),
      ],
    );
  }
}

class _LiveRecordingWaveformPainter extends CustomPainter {
  final List<double> samples;
  final Color color;
  final Color idleColor;

  const _LiveRecordingWaveformPainter({
    required this.samples,
    required this.color,
    required this.idleColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    const barW = 2.6;
    const gap = 2.8;
    final count = ((size.width + gap) / (barW + gap)).floor().clamp(8, 36);
    final totalW = count * barW + (count - 1) * gap;
    final startX = (size.width - totalW) / 2;
    final activePaint = Paint()..color = color;
    final idlePaint = Paint()..color = idleColor;

    for (var i = 0; i < count; i++) {
      final sampleIdx = samples.length - count + i;
      final hasSample = sampleIdx >= 0 && sampleIdx < samples.length;
      final amp = hasSample ? samples[sampleIdx].clamp(0.08, 1.0) : 0.12;
      final h = (amp * size.height).clamp(3.0, size.height);
      final x = startX + i * (barW + gap);
      final y = (size.height - h) / 2;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, y, barW, h),
          const Radius.circular(barW / 2),
        ),
        hasSample ? activePaint : idlePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LiveRecordingWaveformPainter old) => true;
}

class _ForwardChatPickerSheet extends StatefulWidget {
  final List<TalerChat> chats;
  final TalerClient client;
  final int count;

  const _ForwardChatPickerSheet({
    required this.chats,
    required this.client,
    required this.count,
  });

  @override
  State<_ForwardChatPickerSheet> createState() => _ForwardChatPickerSheetState();
}

class _ForwardChatPickerSheetState extends State<_ForwardChatPickerSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = TalerTheme.paletteOf(context);
    final bottom =
        MediaQuery.viewInsetsOf(context).bottom + MediaQuery.paddingOf(context).bottom;
    final q = _query.toLowerCase();
    final filtered = q.isEmpty
        ? widget.chats
        : widget.chats.where((c) => c.title.toLowerCase().contains(q)).toList();

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.72,
      ),
      decoration: BoxDecoration(
        color: p.settingsBg,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
        border: Border(top: BorderSide(color: p.line2)),
      ),
      padding: EdgeInsets.fromLTRB(16, 12, 16, bottom + 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: p.fg.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          Row(
            children: [
              const TalerSettingsBadge(
                icon: TalerIcons.arrowUpRight,
                size: 34,
                iconSize: 20,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  widget.count > 1
                      ? 'Переслать (${widget.count})'
                      : 'Переслать сообщение',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: p.fg,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: p.isDark ? const Color(0xFF121215) : p.bg3,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              children: [
                TalerIcon(TalerIcons.search, size: 16, color: p.fg3),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (v) => setState(() => _query = v.trim()),
                    style: TextStyle(fontSize: 14.5, color: p.fg),
                    decoration: InputDecoration(
                      hintText: 'Поиск чата…',
                      hintStyle: TextStyle(fontSize: 14.5, color: p.fg3),
                      isDense: true,
                      filled: false,
                      contentPadding: EdgeInsets.zero,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Flexible(
            child: filtered.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    child: Text(
                      'Чаты не найдены',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 14, color: p.fg3),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: filtered.length,
                    itemBuilder: (ctx, i) {
                      final chat = filtered[i];
                      final peer = chat.peerId != null
                          ? widget.client.contactById(chat.peerId!)
                          : null;
                      return Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => Navigator.of(context).pop(chat),
                          borderRadius: BorderRadius.circular(14),
                          splashFactory: NoSplash.splashFactory,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                TalerAvatar(
                                  seedId: chat.peerId ?? chat.id,
                                  initials: chat.initials,
                                  imageUrl: chat.avatarUrl ?? peer?.avatarUrl,
                                  size: 42,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    chat.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w500,
                                      color: p.fg,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
