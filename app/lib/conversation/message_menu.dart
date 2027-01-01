import 'dart:math' as math;

import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:flutter/material.dart';

import '../theme/app_palette.dart';

/// Quick-tap reactions in the long-press bar, Telegram style. The first is the
/// double-tap default.
const quickReactions = ['❤️', '👍', '😂', '😮', '😢', '🙏'];

/// Full-screen overlay holding the floating quick-reaction bar. A transparent
/// layer behind it dismisses on tap-outside; the bar scales + fades in from the
/// anchored bubble, Telegram style.
class MessageMenu extends StatefulWidget {
  const MessageMenu({
    super.key,
    required this.anchor,
    required this.timestamp,
    required this.selected,
    required this.showReactions,
    required this.onPick,
    required this.onMore,
    this.onReply,
    this.onCopy,
    this.onEdit,
    this.onDelete,
    this.deleteLabel = 'Delete',
    this.onDeleteForMe,
    this.onSaveMedia,
    this.saveLabel = 'Save to Photos',
    required this.onDismiss,
  });
  final Offset anchor;

  /// The message's full date + time, shown as the actions panel's header (the
  /// in-bubble stamp is hh:mm only).
  final String timestamp;
  final String? selected;
  final bool showReactions;
  final void Function(String emoji) onPick;
  final VoidCallback onMore;
  final VoidCallback? onReply;
  final VoidCallback? onCopy;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  /// "Unsend" when [onDelete] removes a confirmed message for both of us,
  /// "Delete" when it cancels a send that never left this phone.
  final String deleteLabel;
  final VoidCallback? onDeleteForMe;
  final VoidCallback? onSaveMedia;
  final String saveLabel;
  final VoidCallback onDismiss;

  @override
  State<MessageMenu> createState() => _MessageMenuState();
}

class _MessageMenuState extends State<MessageMenu>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
  )..forward();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    const menuWidth = 296.0;
    const reactionRow = 48.0 + 8.0; // bar + gap below it
    final actionCount = _actionCount;
    // The panel always shows (the timestamp header is always there).
    final actionsHeight =
        _timestampHeight +
        (actionCount == 0 ? 0.0 : 1.0) +
        actionCount * 44.0 +
        8.0;
    final totalHeight =
        (widget.showReactions ? reactionRow : 0.0) + actionsHeight;
    final left = (widget.anchor.dx - menuWidth / 2).clamp(
      8.0,
      size.width - menuWidth - 8.0,
    );
    // Prefer sitting just above the press point; if that would clip the top,
    // flip below it. Then clamp so a tall menu never runs off either edge.
    var top = widget.anchor.dy - totalHeight - 12;
    if (top < padding.top + 8) top = widget.anchor.dy + 12;
    top = top.clamp(
      padding.top + 8,
      (size.height - totalHeight - padding.bottom - 8).clamp(
        padding.top + 8,
        double.infinity,
      ),
    );
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onDismiss,
          ),
        ),
        Positioned(
          left: left,
          top: top,
          child: ScaleTransition(
            scale: CurvedAnimation(parent: _c, curve: Curves.easeOutBack),
            alignment: Alignment.topCenter,
            child: FadeTransition(
              opacity: _c,
              child: SizedBox(
                width: menuWidth,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (widget.showReactions) ...[
                      _bar(),
                      const SizedBox(height: 8),
                    ],
                    _actions(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _bar() {
    return Material(
      key: const Key('reaction-bar'),
      elevation: 8,
      borderRadius: BorderRadius.circular(26),
      color: context.palette.bgSurface,
      surfaceTintColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final e in quickReactions) _emojiButton(e),
            _moreButton(),
          ],
        ),
      ),
    );
  }

  Widget _actions() {
    return Material(
      key: const Key('message-actions'),
      elevation: 8,
      borderRadius: BorderRadius.circular(14),
      color: context.palette.bgSurface,
      surfaceTintColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _timestampHeader(),
            if (_actionCount > 0)
              Divider(
                height: 1,
                color: context.palette.textMuted.withValues(alpha: 0.2),
              ),
            if (widget.onReply != null)
              _actionItem(
                key: 'action-reply',
                icon: Icons.reply,
                label: 'Reply',
                onTap: widget.onReply!,
              ),
            if (widget.onCopy != null)
              _actionItem(
                key: 'action-copy',
                icon: Icons.copy_outlined,
                label: 'Copy',
                onTap: widget.onCopy!,
              ),
            if (widget.onEdit != null)
              _actionItem(
                key: 'action-edit',
                icon: Icons.edit_outlined,
                label: 'Edit',
                onTap: widget.onEdit!,
              ),
            if (widget.onSaveMedia != null)
              _actionItem(
                key: 'action-save-media',
                icon: Icons.download_rounded,
                label: widget.saveLabel,
                onTap: widget.onSaveMedia!,
              ),
            if (widget.onDelete != null)
              _actionItem(
                key: 'action-delete',
                icon: Icons.delete_outline,
                label: widget.deleteLabel,
                color: context.palette.warningTone,
                onTap: widget.onDelete!,
              ),
            if (widget.onDeleteForMe != null)
              _actionItem(
                key: 'action-delete-for-me',
                icon: Icons.delete_sweep_outlined,
                label: 'Delete for Me',
                color: context.palette.warningTone,
                onTap: widget.onDeleteForMe!,
              ),
          ],
        ),
      ),
    );
  }

  /// The timestamp row's text style, spelled out in full (not inherited) so
  /// [_timestampHeight] can measure exactly what the row renders.
  TextStyle get _timestampStyle => Theme.of(context).textTheme.bodyMedium!
      .copyWith(fontSize: 12, color: context.palette.textMuted);

  /// The timestamp row's height: its text measured at the system text size,
  /// plus padding, never below the 30px it is at the default size. Shared by
  /// the row and the menu's placement math, so large Dynamic Type neither
  /// spills the row into the actions nor pushes the menu off screen.
  double get _timestampHeight {
    final painter = TextPainter(
      text: TextSpan(text: widget.timestamp, style: _timestampStyle),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final height = painter.height + 16;
    painter.dispose();
    return math.max(30, height);
  }

  /// How many action rows the panel shows under the timestamp. The single
  /// source for both the layout height and the divider.
  int get _actionCount =>
      (widget.onReply != null ? 1 : 0) +
      (widget.onCopy != null ? 1 : 0) +
      (widget.onEdit != null ? 1 : 0) +
      (widget.onSaveMedia != null ? 1 : 0) +
      (widget.onDelete != null ? 1 : 0) +
      (widget.onDeleteForMe != null ? 1 : 0);

  /// Non-interactive first row of the actions panel: when the message was sent.
  Widget _timestampHeader() {
    return Container(
      key: const Key('message-timestamp'),
      height: _timestampHeight,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      alignment: Alignment.centerLeft,
      child: Text(
        widget.timestamp,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: _timestampStyle,
      ),
    );
  }

  Widget _actionItem({
    required String key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color? color,
  }) {
    final c = color ?? context.palette.textPrimary;
    return InkWell(
      key: Key(key),
      onTap: onTap,
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            Expanded(
              child: Text(label, style: TextStyle(fontSize: 16, color: c)),
            ),
            Icon(icon, size: 20, color: c),
          ],
        ),
      ),
    );
  }

  Widget _emojiButton(String emoji) {
    final isSelected = emoji == widget.selected;
    return GestureDetector(
      onTap: () => widget.onPick(emoji),
      child: Container(
        width: 40,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: isSelected
              ? context.palette.accentUser.withValues(alpha: 0.18)
              : Colors.transparent,
          shape: BoxShape.circle,
        ),
        child: Text(
          emoji,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 24,
            height: 1.0,
            leadingDistribution: TextLeadingDistribution.even,
          ),
        ),
      ),
    );
  }

  Widget _moreButton() {
    return GestureDetector(
      onTap: widget.onMore,
      child: Container(
        width: 40,
        height: 40,
        alignment: Alignment.center,
        child: Icon(Icons.add, color: context.palette.textMuted),
      ),
    );
  }
}

/// Any emoji, from a sheet. Null when it is dismissed.
Future<String?> pickEmoji(BuildContext context) => showModalBottomSheet<String>(
  context: context,
  backgroundColor: context.palette.bgSurface,
  builder: (ctx) => SizedBox(
    height: 320,
    child: EmojiPicker(
      onEmojiSelected: (_, emoji) => Navigator.pop(ctx, emoji.emoji),
      config: Config(
        height: 320,
        emojiViewConfig: EmojiViewConfig(
          backgroundColor: context.palette.bgSurface,
          columns: 7,
          emojiSizeMax: 32,
        ),
        categoryViewConfig: CategoryViewConfig(
          backgroundColor: context.palette.bgSurface,
          indicatorColor: context.palette.accentUser,
          iconColor: context.palette.textMuted,
          iconColorSelected: context.palette.accentUser,
        ),
        bottomActionBarConfig: BottomActionBarConfig(
          backgroundColor: context.palette.bgSurface,
          buttonColor: context.palette.bgSurfaceAlt,
          buttonIconColor: context.palette.accentUser,
        ),
        searchViewConfig: SearchViewConfig(
          backgroundColor: context.palette.bgSurface,
          buttonIconColor: context.palette.accentUser,
        ),
      ),
    ),
  ),
);
