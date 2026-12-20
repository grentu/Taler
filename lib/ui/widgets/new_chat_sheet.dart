import 'package:material_ui/material_ui.dart';

import '../../backend/taler_client.dart';
import '../../core/storage/taler_models.dart';
import '../icons/taler_icon.dart';
import '../theme/chat_tokens.dart';
import '../theme/taler_theme.dart';
import 'settings_components.dart';

/// Открывает выбор собеседника и возвращает контакт, с которым начать диалог.
Future<TalerContact?> showNewChatSheet(BuildContext context, TalerClient client) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<TalerContact>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => NewChatSheet(client: client),
  );
}

/// «Новый чат»: контакты (сначала те, кто в сети) и поиск человека по номеру.
class NewChatSheet extends StatefulWidget {
  final TalerClient client;

  const NewChatSheet({super.key, required this.client});

  @override
  State<NewChatSheet> createState() => _NewChatSheetState();
}

class _NewChatSheetState extends State<NewChatSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  bool _lookingUp = false;
  String? _lookupError;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String get _digits => _query.replaceAll(RegExp(r'\D'), '');

  bool get _looksLikePhone =>
      _digits.length >= 10 && RegExp(r'^[\d\s()+\-]+$').hasMatch(_query);

  Future<void> _lookupByPhone() async {
    if (_lookingUp) return;
    setState(() {
      _lookingUp = true;
      _lookupError = null;
    });
    try {
      final contact = await widget.client.findContactByPhone(_query);
      if (!mounted) return;
      if (contact == null) {
        setState(() => _lookupError = 'Пользователь MAX с таким номером не найден');
      } else {
        Navigator.of(context).pop(contact);
      }
    } catch (e) {
      if (mounted) setState(() => _lookupError = 'Не удалось найти: $e');
    } finally {
      if (mounted) setState(() => _lookingUp = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = TalerTheme.paletteOf(context);
    final bottom =
        MediaQuery.viewInsetsOf(context).bottom + MediaQuery.paddingOf(context).bottom;

    return ListenableBuilder(
      listenable: widget.client,
      builder: (context, _) {
        final all = widget.client.contactsForNewChat;
        final onlineCount = all.where((c) => c.isOnline).length;
        final q = _query.toLowerCase();
        final digits = _digits;
        final filtered = q.isEmpty
            ? all
            : all.where((c) {
                if (c.displayName.toLowerCase().contains(q)) return true;
                return digits.length >= 3 && (c.phone?.toString().contains(digits) ?? false);
              }).toList();

        return Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.8,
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
                    icon: TalerIcons.pencil,
                    size: 34,
                    iconSize: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Новый чат',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            color: p.fg,
                          ),
                        ),
                        if (all.isNotEmpty)
                          Text(
                            onlineCount > 0
                                ? '${all.length} контактов · $onlineCount в сети'
                                : '${all.length} контактов',
                            style: TextStyle(fontSize: 12.5, color: p.fg3),
                          ),
                      ],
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
                        autofocus: false,
                        keyboardType: TextInputType.text,
                        textInputAction: TextInputAction.search,
                        onChanged: (v) => setState(() {
                          _query = v.trim();
                          _lookupError = null;
                        }),
                        onSubmitted: (_) {
                          if (_looksLikePhone) _lookupByPhone();
                        },
                        style: TextStyle(fontSize: 14.5, color: p.fg),
                        decoration: InputDecoration(
                          hintText: 'Имя или номер телефона',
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
              const SizedBox(height: 8),
              if (_looksLikePhone)
                _ActionRow(
                  icon: TalerIcons.phone,
                  title: _lookingUp ? 'Ищем…' : 'Найти по номеру',
                  subtitle: _lookupError ?? '+$digits',
                  subtitleIsError: _lookupError != null,
                  busy: _lookingUp,
                  onTap: _lookupByPhone,
                ),
              Flexible(
                child: filtered.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 28),
                        child: Text(
                          all.isEmpty
                              ? 'Контакты появятся после синхронизации.\nВведите номер телефона, чтобы найти человека.'
                              : (_looksLikePhone
                                  ? 'Среди контактов нет — попробуйте поиск по номеру'
                                  : 'Контакты не найдены'),
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 14, color: p.fg3, height: 1.35),
                        ),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        itemCount: filtered.length,
                        itemBuilder: (ctx, i) => _ContactRow(
                          contact: filtered[i],
                          onTap: () => Navigator.of(context).pop(filtered[i]),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ContactRow extends StatelessWidget {
  final TalerContact contact;
  final VoidCallback onTap;

  const _ContactRow({required this.contact, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final p = TalerTheme.paletteOf(context);
    final status = contact.isOfficial
        ? 'официальный аккаунт'
        : ChatTokens.lastSeenLabel(online: contact.isOnline, lastSeen: contact.lastSeen);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        splashFactory: NoSplash.splashFactory,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
          child: Row(
            children: [
              TalerAvatar(
                seedId: contact.id,
                initials: contact.initials,
                imageUrl: contact.avatarUrl,
                size: 44,
                isOnline: contact.isOnline,
                onlineBorderColor: p.settingsBg,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      contact.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                        color: p.fg,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: contact.isOnline ? p.accent : p.fg3,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActionRow extends StatelessWidget {
  final TalerIconData icon;
  final String title;
  final String subtitle;
  final bool subtitleIsError;
  final bool busy;
  final VoidCallback onTap;

  const _ActionRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.subtitleIsError = false,
    this.busy = false,
  });

  @override
  Widget build(BuildContext context) {
    final p = TalerTheme.paletteOf(context);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: busy ? null : onTap,
        borderRadius: BorderRadius.circular(14),
        splashFactory: NoSplash.splashFactory,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
          child: Row(
            children: [
              SizedBox(
                width: 44,
                height: 44,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: p.accent.withValues(alpha: 0.14),
                  ),
                  child: Center(
                    child: busy
                        ? SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: p.accent,
                            ),
                          )
                        : TalerIcon(icon, size: 20, color: p.accent),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                        color: p.accent,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: subtitleIsError ? p.danger : p.fg3,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
