import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../attachment/attachment_descriptor.dart';
import '../theme/app_palette.dart';
import '../wire/message.dart';
import 'chat_info_chrome.dart';
import 'message_menu.dart';
import 'message_store.dart';
import 'photo_tile.dart';
import 'reaction_badge.dart';
import 'save_media.dart';
import 'shared_media_page.dart';
import 'time_format.dart';

/// Every photo of one group in two columns, opened from its "7 Photos" label
/// (#124). The place to react to, reply to or save single photos of a stack.
///
/// Pops with the photo to reply to, or null.
class PhotoGridPage extends ConsumerStatefulWidget {
  const PhotoGridPage({
    super.key,
    required this.roomId,
    required this.msg,
    required this.selfUsername,
    required this.onOpen,
    this.onReact,
    this.onRetry,
  });

  final String roomId;

  /// The group as it was when the page opened. What is shown follows the live
  /// message, and the page closes if that is unsent.
  final Msg msg;
  final String selfUsername;
  final OpenMediaCallback onOpen;

  /// Sets or takes back my reaction on a photo. Null hides reactions.
  final void Function(Msg msg, int photo, String emoji)? onReact;

  /// Sends a failed group again, by its local id. Null opens the photo instead.
  final void Function(String clientMsgId)? onRetry;

  static Route<int> route({
    required String roomId,
    required Msg msg,
    required String selfUsername,
    required OpenMediaCallback onOpen,
    void Function(Msg msg, int photo, String emoji)? onReact,
    void Function(String clientMsgId)? onRetry,
  }) => MaterialPageRoute<int>(
    builder: (_) => PhotoGridPage(
      roomId: roomId,
      msg: msg,
      selfUsername: selfUsername,
      onOpen: onOpen,
      onReact: onReact,
      onRetry: onRetry,
    ),
  );

  @override
  ConsumerState<PhotoGridPage> createState() => _PhotoGridPageState();
}

class _PhotoGridPageState extends ConsumerState<PhotoGridPage> {
  /// Null when not selecting.
  Set<int>? _selected;
  var _saving = false;
  OverlayEntry? _menu;

  @override
  void dispose() {
    _closeMenu();
    super.dispose();
  }

  void _closeMenu() {
    _menu?.remove();
    _menu?.dispose();
    _menu = null;
  }

  void _toggle(int i) {
    HapticFeedback.selectionClick();
    setState(() => _selected!.remove(i) || _selected!.add(i));
  }

  /// Save these photos. If it stops partway, the rest stay selected, so
  /// trying again doesn't save the first ones twice.
  Future<void> _save(List<int> which) async {
    setState(() => _saving = true);
    // Not `ref`: the save carries on when this page is closed.
    final container = ProviderScope.containerOf(context, listen: false);
    final PhotoGridPage(:msg, :roomId) = widget;
    final saved = await saveMedia(
      context,
      ref.read(mediaSaverProvider),
      which.length,
      (n) => msg
          .liveIn(container.read(messageStoreProvider(roomId)))
          ?.media
          .elementAtOrNull(which[n]),
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (saved == which.length) {
        _selected = null;
      } else if (saved > 0 || _selected != null) {
        _selected = which.skip(saved).toSet();
      }
    });
  }

  void _open(Msg m, int i) {
    final onRetry = widget.onRetry;
    if (onRetry != null &&
        m.sendStatus == SendStatus.failed &&
        m.media[i].isLocal) {
      onRetry(m.clientMsgId ?? m.id);
    } else {
      widget.onOpen(m, i);
    }
  }

  void _reply(int photo) => Navigator.of(context).pop(photo);

  void _showMenu(Offset at, Msg m, int i) {
    HapticFeedback.mediumImpact();
    final onReact = widget.onReact;
    final ts = m.ts.toLocal();
    final entry = OverlayEntry(
      builder: (_) => MessageMenu(
        anchor: at,
        timestamp: _when(ts),
        selected: m.reactionsOn(i)[widget.selfUsername],
        showReactions: onReact != null && m.isConfirmed,
        onPick: (emoji) {
          _closeMenu();
          onReact?.call(m, i, emoji);
        },
        onMore: () async {
          _closeMenu();
          final emoji = await pickEmoji(context);
          if (emoji != null && mounted) onReact?.call(m, i, emoji);
        },
        onReply: m.isConfirmed
            ? () {
                _closeMenu();
                _reply(i);
              }
            : null,
        onSaveMedia: () {
          _closeMenu();
          unawaited(_save([i]));
        },
        onDismiss: _closeMenu,
      ),
    );
    _closeMenu();
    _menu = entry;
    Overlay.of(context).insert(entry);
  }

  String _when(DateTime ts) =>
      '${dayLabel(ts, now: DateTime.now())} '
      '${clockTime(ts, use24h: MediaQuery.alwaysUse24HourFormatOf(context))}';

  @override
  Widget build(BuildContext context) {
    final provider = messageStoreProvider(widget.roomId);
    ref.listen(provider, (_, messages) {
      if (widget.msg.liveIn(messages) != null) return;
      _closeMenu();
      closeRoute(context);
    });
    final m = widget.msg.liveIn(ref.watch(provider)) ?? widget.msg;
    final items = m.media;
    final selected = _selected;
    final picked = selected ?? const <int>{};
    return InfoScaffold(
      title: mediaCountLabel(items, title: true),
      action: TextButton(
        onPressed: () =>
            setState(() => _selected = selected == null ? {} : null),
        child: Text(
          selected == null ? 'Select' : 'Cancel',
          style: TextStyle(
            color: context.palette.textPrimary,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      body: Stack(
        children: [
          GridView.builder(
            padding: EdgeInsets.fromLTRB(
              16,
              16,
              16,
              // Clear of the buttons that float over the end of the list.
              88 + MediaQuery.paddingOf(context).bottom,
            ),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 16,
              crossAxisSpacing: 16,
              childAspectRatio: 0.75,
            ),
            itemCount: items.length,
            itemBuilder: (_, i) => _GridPhoto(
              key: Key('grid-photo-$i'),
              item: items[i],
              label: mediaLabel(items, i),
              sendStatus: m.sendStatus,
              badge: _badge(m, i),
              selected: selected?.contains(i),
              onTap: selected == null ? () => _open(m, i) : () => _toggle(i),
              onHold: selected == null ? (at) => _showMenu(at, m, i) : null,
            ),
          ),
          Positioned(
            left: 16,
            right: 16,
            bottom: 12 + MediaQuery.paddingOf(context).bottom,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              spacing: 12,
              children: [
                Flexible(
                  child: _PillButton(
                    key: const Key('grid-reply'),
                    icon: Icons.reply,
                    label: 'Reply',
                    // A reply quotes one photo, or the group.
                    onTap: picked.length > 1 || !m.isConfirmed
                        ? null
                        : () => _reply(picked.firstOrNull ?? 0),
                  ),
                ),
                Flexible(
                  child: _PillButton(
                    key: const Key('grid-save'),
                    icon: Icons.download_rounded,
                    label: selected == null
                        ? 'Save all'
                        : picked.isEmpty
                        ? 'Save'
                        : 'Save ${picked.length}',
                    busy: _saving,
                    onTap: _saving || (selected != null && picked.isEmpty)
                        ? null
                        : () => unawaited(
                            _save([
                              for (var i = 0; i < items.length; i++)
                                if (selected == null || picked.contains(i)) i,
                            ]),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget? _badge(Msg m, int i) {
    final reactions = m.reactionsOn(i);
    if (reactions.isEmpty) return null;
    final mine = reactions[widget.selfUsername];
    final theirs = [
      for (final MapEntry(:key, :value) in reactions.entries)
        if (key != widget.selfUsername) value,
    ];
    return ReactionBadge(
      emojis: [...theirs, ?mine],
      hasMine: mine != null,
      onTap: () => widget.onReact?.call(m, i, mine ?? theirs.first),
    );
  }
}

/// Take the page [context] is on away, even when another covers it (the
/// viewer over the grid).
void closeRoute(BuildContext context) {
  final route = ModalRoute.of(context);
  if (route == null || !route.isActive) return;
  final navigator = Navigator.of(context);
  route.isCurrent ? navigator.pop() : navigator.removeRoute(route);
}

class _GridPhoto extends StatelessWidget {
  const _GridPhoto({
    super.key,
    required this.item,
    required this.label,
    required this.sendStatus,
    required this.badge,
    required this.selected,
    required this.onTap,
    required this.onHold,
  });

  final AttachmentDescriptor item;
  final String label;
  final SendStatus sendStatus;
  final Widget? badge;

  /// Null when not selecting.
  final bool? selected;
  final VoidCallback onTap;
  final void Function(Offset at)? onHold;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return GestureDetector(
      onTap: onTap,
      onLongPressStart: onHold == null
          ? null
          : (d) => onHold!(d.globalPosition),
      child: LayoutBuilder(
        builder: (_, box) => Center(
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Semantics(
                selected: selected,
                child: PhotoTile(
                  item: item,
                  label: label,
                  sendStatus: sendStatus,
                  size: PhotoTile.sizeOf(
                    item,
                    maxWidth: box.maxWidth,
                    maxHeight: box.maxHeight,
                  ),
                ),
              ),
              if (selected case final on?)
                Positioned(
                  right: 8,
                  bottom: 8,
                  child: Container(
                    width: 26,
                    height: 26,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: on ? p.accentUser : Colors.black38,
                      border: Border.all(color: Colors.white, width: 1.5),
                    ),
                    child: on
                        ? const Icon(Icons.check, size: 16, color: Colors.white)
                        : null,
                  ),
                ),
              if (badge != null) Positioned(top: -8, right: -6, child: badge!),
            ],
          ),
        ),
      ),
    );
  }
}

class _PillButton extends StatelessWidget {
  const _PillButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.busy = false,
  });

  final IconData icon;
  final String label;

  /// Null draws it switched off.
  final VoidCallback? onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final color = p.textPrimary.withValues(alpha: onTap == null ? 0.4 : 1);
    return Material(
      color: p.bgSurface,
      elevation: 3,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 46),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                busy
                    ? SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: color,
                        ),
                      )
                    : Icon(icon, size: 20, color: color),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: color,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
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
}
