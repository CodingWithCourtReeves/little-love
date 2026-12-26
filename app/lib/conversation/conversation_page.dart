import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:linkify/linkify.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:url_launcher/url_launcher.dart';

import '../attachment/attachment_descriptor.dart';
import '../attachment/attachment_download.dart';
import '../attachment/media_actions.dart';
import '../attachment/staged_attachment.dart';
import '../attachment/thumbnail.dart';
import '../diagnostics/crash_reporting.dart';
import '../audio/message_feedback.dart';
import '../audio/playback_provider.dart';
import '../audio/recorder_controller.dart';
import '../audio/waveform.dart';
import '../identity/providers.dart';
import '../inbox/active_room_provider.dart';
import '../inbox/channel_deletion.dart';
import '../inbox/inbox_state.dart';
import '../inbox/read_state_provider.dart';
import '../inbox/room.dart';
import '../inbox/select_room.dart';
import '../profile/avatar.dart';
import '../channel/channel_line.dart';
import '../channel/channel_picture.dart';
import '../channel/channel_tile.dart';
import '../channel/channel_line_view.dart';
import '../profile/profile_store.dart';
import '../theme/app_palette.dart';
import '../theme/love_toast.dart';
import '../wallpaper/wallpaper_background.dart';
import '../wallpaper/wallpaper_controller.dart';
import '../wire/live_connection.dart';
import '../wire/message.dart';
import 'audio_bubble.dart';
import 'bubble_background.dart';
import 'bubble_run.dart';
import 'chat_separator.dart';
import 'chat_info_page.dart';
import 'chat_search_field.dart';
import 'composer_draft.dart';
import 'draft_autosave.dart';
import 'draft_preview_state.dart';
import 'link_preview.dart';
import 'love_tap.dart';
import 'love_tap_button.dart';
import 'message_db.dart';
import 'message_search.dart';
import 'message_search_page.dart';
import 'message_store.dart';
import 'partner_status_line.dart';
import 'reaction_badge.dart';
import 'reaction_burst.dart';
import 'recording_overlay.dart';
import 'reply_quote.dart';
import 'reply_ref.dart';
import 'search_match_bar.dart';
import 'search_terms.dart';
import 'send_issue_caption.dart';
import 'staged_media_store.dart';
import 'status_marker.dart';
import 'time_format.dart';
import 'typing_state.dart';

typedef SendCallback = void Function(String text, ReplyRef? replyTo);
typedef RenameCallback = void Function(String newName);
typedef RetryCallback = void Function(String clientMsgId);
typedef OpenAttachmentCallback = void Function(AttachmentDescriptor descriptor);
typedef ReactCallback = void Function(String targetMessageId, String emoji);

/// Quick-tap reactions in the long-press bar, Telegram style. The first is the
/// double-tap default.
const _quickReactions = ['❤️', '👍', '😂', '😮', '😢', '🙏'];

class _SendIntent extends Intent {
  const _SendIntent();
}

sealed class _Item {
  const _Item();
}

class _BubbleItem extends _Item {
  const _BubbleItem(
    this.msg, {
    required this.position,
    required this.afterSeparator,
  });
  final Msg msg;

  /// Where the bubble sits in its run of same-sender messages (#84).
  final RunPosition position;

  /// Whether a day separator or gap header sits directly above this row.
  final bool afterSeparator;
}

/// The start of a calendar day. [time] is the day's first message (local), so
/// the separator can read "Today 6:12 PM"; the row is keyed by [day].
class _DayItem extends _Item {
  const _DayItem(this.time);
  final DateTime time;
  DateTime get day => dateOnly(time);
}

/// A channel change (rename or picture) drawn as a centred line, not a bubble.
class _ChannelLineItem extends _Item {
  const _ChannelLineItem(this.msg);
  final Msg msg;
}

class _GapItem extends _Item {
  const _GapItem(this.time);
  final DateTime time;
}

/// Status marker drawn inside the last bubble of each run of mine (#86),
/// iMessage style: a heart once the server acks (sent), a double heart once the
/// partner opens the chat (read), a clock while still in flight (sending).
/// Failed sends are not in-bubble — they collapse to a caption below the run.
enum _Marker { sent, sending, read }

/// A run's send problem: a failed send, or one stuck in flight past
/// [stuckSendAfter]. Only failed sends are retried ([retryIds]); a stuck one
/// is still queued, and re-sending it could deliver it twice (see
/// [SendIssueCaption]).
class _RunIssue {
  const _RunIssue(this.retryIds);

  /// clientMsgIds of the run's failed sends. Empty when the run is only stuck.
  final List<String> retryIds;

  bool get failed => retryIds.isNotEmpty;
}

/// A queued [ReactionBurst]: which [emoji] flies, and an [id] unique for the
/// page's lifetime so a newer burst on the same row restarts the animation and
/// a stale one's `onDone` can't drop its replacement.
class _Burst {
  const _Burst(this.id, this.emoji);
  final int id;
  final String emoji;
}

class _StatusModel {
  const _StatusModel(this.inBubble, this.issueRun);

  /// The one marker each run of mine shows, keyed by the id of the run's last
  /// non-failed message (whose own status it is).
  final Map<String, _Marker> inBubble;

  /// For every run with a failed or stuck send, the id of the message the
  /// caption hangs under (the run's last failed send, else its last stuck one)
  /// maps to the run's [_RunIssue], so one caption (and one tap) covers the
  /// whole stack.
  final Map<String, _RunIssue> issueRun;
}

/// How much larger inline emoji render than the surrounding text. iMessage
/// shows emoji noticeably bigger than the words around them; this is the knob
/// to tune that against it.
const double _inlineEmojiScale = 1.3;

/// True when rune [r] is in an emoji-ish codepoint range, or is a ZWJ /
/// variation-selector / skin-tone modifier that only appears inside an emoji.
bool _runeIsEmoji(int r) =>
    (r >= 0x2600 && r <= 0x27BF) ||
    (r >= 0x1F300 && r <= 0x1F6FF) ||
    (r >= 0x1F900 && r <= 0x1F9FF) ||
    (r >= 0x1FA70 && r <= 0x1FAFF) ||
    (r >= 0x1F1E6 && r <= 0x1F1FF) ||
    (r >= 0x1F3FB && r <= 0x1F3FF) ||
    r == 0x200D ||
    r == 0xFE0F;

/// True when grapheme cluster [g] renders as an emoji (any constituent rune is
/// emoji-ish), so it should be sized up inline.
bool _graphemeIsEmoji(String g) => g.runes.any(_runeIsEmoji);

/// Split [text] into spans, rendering runs of emoji [_inlineEmojiScale]× larger
/// than the surrounding words. Consecutive emoji/text are grouped so we emit as
/// few spans as possible. Shared by the bubble body and the live composer so
/// what you type matches what you send.
List<InlineSpan> _emojiAwareSpans(String text, TextStyle base) {
  final spans = <InlineSpan>[];
  final emojiStyle = base.copyWith(
    fontSize: (base.fontSize ?? 14) * _inlineEmojiScale,
  );
  final run = StringBuffer();
  bool? runIsEmoji;
  void flush() {
    if (run.isEmpty) return;
    spans.add(
      TextSpan(text: run.toString(), style: runIsEmoji! ? emojiStyle : base),
    );
    run.clear();
  }

  for (final g in text.characters) {
    final isEmoji = _graphemeIsEmoji(g);
    if (runIsEmoji != null && isEmoji != runIsEmoji) flush();
    runIsEmoji = isEmoji;
    run.write(g);
  }
  flush();
  return spans;
}

/// Composer controller that renders emoji larger than the surrounding text as
/// you type, mirroring the sent bubble (and iMessage). Overriding
/// [buildTextSpan] is the supported hook for styled runs inside a [TextField].
class _EmojiComposerController extends TextEditingController {
  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final base = style ?? const TextStyle();
    return TextSpan(style: base, children: _emojiAwareSpans(text, base));
  }
}

/// A message bubble's text: linkified (tappable URLs) with emoji runs sized up
/// inline, the way iMessage shows emoji bigger than the words around them, and
/// in-chat search matches marked (#96).
///
/// Stateful because each link needs a [TapGestureRecognizer], which must be
/// disposed; building the spans once and rebuilding only when the body/styles
/// change keeps recognizers from leaking on every parent rebuild.
class _MessageBody extends StatefulWidget {
  const _MessageBody({
    required this.body,
    required this.baseStyle,
    required this.linkStyle,
    required this.onOpenUrl,
    this.highlightQuery = '',
    this.highlightStyle,
  });

  final String body;
  final TextStyle baseStyle;
  final TextStyle linkStyle;
  final void Function(String url) onOpenUrl;

  /// The in-chat search query whose matches ([searchMatchRanges]) are drawn
  /// with [highlightStyle] merged over the text's own style. Empty outside
  /// search, or when this message isn't a hit.
  final String highlightQuery;
  final TextStyle? highlightStyle;

  @override
  State<_MessageBody> createState() => _MessageBodyState();
}

class _MessageBodyState extends State<_MessageBody> {
  final _recognizers = <TapGestureRecognizer>[];
  late TextSpan _span;

  @override
  void initState() {
    super.initState();
    _span = _build();
  }

  @override
  void didUpdateWidget(_MessageBody old) {
    super.didUpdateWidget(old);
    if (old.body != widget.body ||
        old.baseStyle != widget.baseStyle ||
        old.linkStyle != widget.linkStyle ||
        old.highlightQuery != widget.highlightQuery ||
        old.highlightStyle != widget.highlightStyle) {
      _disposeRecognizers();
      _span = _build();
    }
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  TextSpan _build() {
    final elements = linkify(
      widget.body,
      options: const LinkifyOptions(humanize: false, looseUrl: true),
    );
    // Matches are found in each element's own text, as shown: linkify rewrites
    // a bare "www.…" link to "http://www.…", so offsets into the body would
    // land on the wrong letters.
    final highlightStyle = widget.highlightStyle;
    final query = highlightStyle == null ? '' : widget.highlightQuery;
    final children = <InlineSpan>[];
    for (final el in elements) {
      final pieces = splitByRanges(
        el.text,
        0,
        searchMatchRanges(el.text, query),
      );
      if (el is LinkableElement) {
        final recognizer = TapGestureRecognizer()
          ..onTap = () => widget.onOpenUrl(el.url);
        _recognizers.add(recognizer);
        for (final piece in pieces) {
          children.add(
            TextSpan(
              text: piece.text,
              style: piece.marked
                  ? widget.linkStyle.merge(highlightStyle)
                  : widget.linkStyle,
              recognizer: recognizer,
            ),
          );
        }
      } else {
        for (final piece in pieces) {
          children.addAll(
            _emojiAwareSpans(
              piece.text,
              piece.marked
                  ? widget.baseStyle.merge(highlightStyle)
                  : widget.baseStyle,
            ),
          );
        }
      }
    }
    return TextSpan(children: children);
  }

  /// The forced strut gives every line the plain text's height. Without it, a
  /// line grows to fit its enlarged emoji ([_inlineEmojiScale]) and a paragraph
  /// ends up unevenly spaced. The composer needs no strut of its own: a
  /// [TextField] forces one by default.
  @override
  Widget build(BuildContext context) => Text.rich(
    _span,
    strutStyle: StrutStyle.fromTextStyle(
      DefaultTextStyle.of(context).style.merge(widget.baseStyle),
      forceStrutHeight: true,
    ),
  );
}

/// Conversation detail pane for a single room. Reads messages from
/// `messageStoreProvider(roomId)` and the signed-in username from
/// `accountProvider`. `onSend` is provided by the caller (inbox_shell) so
/// the integration session can plug the real WSS send path here without
/// re-touching the page.
class ConversationPage extends ConsumerStatefulWidget {
  const ConversationPage({
    super.key,
    required this.room,
    required this.selfUsername,
    required this.onSend,
    this.onRename,
    this.onChannelPicture,
    this.onRetry,
    this.onPickMedia,
    this.onSendMedia,
    this.onReact,
    this.onDelete,
    this.onEdit,
    this.onCancelSend,
    this.onDeleteForMe,
    this.onDeleteChannel,
    this.onTyping,
    this.onOpenAttachment,
    this.onSendVoice,
    this.focusMessageId,
  });

  final Room room;
  final String selfUsername;

  /// When set (opened from global search), scroll to and highlight this message
  /// once the conversation loads.
  final String? focusMessageId;
  final SendCallback onSend;
  final RenameCallback? onRename;

  /// Applies a channel picture change picked on the chat-info page. Null hides
  /// the picture controls there (the partner chat has no channel picture).
  final Future<void> Function(ChannelPictureChoice choice)? onChannelPicture;
  final RetryCallback? onRetry;

  /// Tapped the composer's attach (+) button: pick media to stage on the
  /// composer (not send yet). Returns the picked items. Null disables the
  /// affordance.
  final Future<List<StagedAttachment>> Function()? onPickMedia;

  /// Send the staged media. The caption (composer text, may be empty) attaches
  /// to the last item so a multi-pick reads as one captioned run. [replyTo],
  /// when set, quotes an earlier message and attaches to the first item.
  final Future<void> Function(
    List<StagedAttachment> items,
    String caption,
    ReplyRef? replyTo,
  )?
  onSendMedia;

  /// React to a message (empty emoji = remove my reaction). Null disables the
  /// long-press bar, double-tap, and reaction pills.
  final ReactCallback? onReact;

  /// Unsend a confirmed message for everyone, by message id. Null hides the
  /// Delete action on confirmed messages.
  final void Function(String targetId)? onDelete;

  /// Edit a confirmed text message for everyone: (target id, new text). Null
  /// hides the Edit action. Only offered on my own confirmed text messages.
  final void Function(String targetId, String newText)? onEdit;

  /// Cancel an unconfirmed (still sending / failed) outgoing send, by its
  /// clientMsgId: drops the optimistic bubble and its outbox row. Null hides
  /// the Delete action on unconfirmed messages.
  final void Function(String clientMsgId)? onCancelSend;

  /// Delete a confirmed message from this device only, by message id; the
  /// partner keeps theirs. Offered on either partner's messages. Null hides the
  /// Delete for Me action.
  final void Function(String targetId)? onDeleteForMe;

  /// Deletes this channel for both partners, passed through to the chat-info
  /// page's "Delete channel" row. Null hides the row (the partner chat).
  final Future<DeleteChannelOutcome> Function()? onDeleteChannel;

  /// Relay my typing presence (true while composing, false when stopped). Null
  /// disables sending typing frames.
  final void Function(bool typing)? onTyping;

  /// Tapped a received/sent media tile to open it full-screen.
  final OpenAttachmentCallback? onOpenAttachment;

  /// Send a recorded voice memo (encrypt + upload + fan out as kind:"audio").
  /// Null disables the composer mic's record gesture. [replyTo], when set,
  /// quotes an earlier message.
  final Future<void> Function(VoiceRecording rec, ReplyRef? replyTo)?
  onSendVoice;

  String get roomId => room.roomId;

  @override
  ConsumerState<ConversationPage> createState() => _ConversationPageState();
}

class _ConversationPageState extends ConsumerState<ConversationPage>
    with WidgetsBindingObserver {
  final _controller = _EmojiComposerController();
  final _composerFocus = FocusNode();
  final _scrollController = ScrollController();

  /// Message id to briefly highlight after a jump-to-message (from search).
  String? _highlightedId;

  /// Bumped by each [_focusMessage], so only the latest jump keeps scrolling
  /// and clears the highlight.
  int _focusToken = 0;

  // In-chat search (#96). While [_searching], the title pill is a search
  // field, the composer is a [SearchMatchBar], and matches are marked in their
  // bubbles. Entering and leaving MUST NOT touch the composer's controller,
  // draft or [_replyDraft]: the composer is only swapped out, so Cancel brings
  // it back exactly as it was.
  bool _searching = false;
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  Timer? _searchDebounce;

  /// The query [_searchHits] answer (trimmed), so bubble marks match them.
  String _searchQuery = '';

  /// Hits for [_searchQuery], newest first; [_searchIndex] is the current one.
  List<SearchHit> _searchHits = const [];
  Set<String> _searchHitIds = const {};
  int _searchIndex = 0;

  /// Bumped per query, so a slow search that returns after a newer one (or
  /// after Cancel) is dropped instead of overwriting it.
  int _searchSeq = 0;

  /// Per-message keys so [Scrollable.ensureVisible] can land precisely on a
  /// jump target once its row is built. Created lazily as bubbles render.
  final Map<String, GlobalKey> _bubbleKeys = {};

  /// The row's key, made under `clientMsgId ?? id` so it **survives the
  /// optimistic → server-id reconcile**: with a stable GlobalKey Flutter keeps
  /// the row's subtree (and any [ReactionBurst] playing in it) across the swap
  /// instead of rebuilding it, which restarted my own love tap's hearts when
  /// the echo landed mid-burst. Also filed under the current [Msg.id], so a
  /// search jump (which knows only the server id) still finds it.
  GlobalKey _bubbleKeyFor(Msg m) {
    final key = _bubbleKeys.putIfAbsent(m.clientMsgId ?? m.id, GlobalKey.new);
    _bubbleKeys[m.id] = key;
    return key;
  }

  /// Saturation ×1.3 color matrix (luma-weighted rows). Composed over the
  /// composer's backdrop blur to mimic Apple's blur *material*: a plain
  /// gaussian blur goes muddy, so we lift saturation back up to keep the
  /// messages reading luminous through the glass.
  static const _glassSaturation = <double>[
    1.2361, -0.2145, -0.0216, 0, 0, //
    -0.0639, 1.0855, -0.0216, 0, 0, //
    -0.0639, -0.2145, 1.2784, 0, 0, //
    0, 0, 0, 1, 0, //
  ];

  /// Distance (in logical px) from the bottom that still counts as "at bottom".
  static const _stickThreshold = 120.0;
  bool _atBottom = true;
  int _prevMessageCount = 0;

  /// Message keys already on screen / already popped-in, so opening a room does
  /// not animate the whole history and the optimistic→server-id reconcile does
  /// not re-pop a sent message. Keyed off `clientMsgId ?? id` so the swap maps
  /// the reconciled row back to the entry the optimistic row already added.
  final Set<String> _animatedIds = {};
  bool _seededAnimics = false;

  /// Each row's reactions as last built, keyed like [_animatedIds]. A reaction
  /// bursts (#77) only when it *changes* on a row this page has already seen,
  /// i.e. it landed while the room is open (mine on tap, the partner's live).
  /// A row's first sighting (history, hydrate, a new message) just records it,
  /// so opening a room never replays old reactions.
  final Map<String, Map<String, String>> _seenReactions = {};

  /// Bursts waiting to play or playing, keyed like [_animatedIds]: reactions
  /// that just landed, and love taps that just arrived. An entry is dropped
  /// when its [ReactionBurst] finishes or is disposed, so each plays once.
  final Map<String, _Burst> _reactionBursts = {};
  final Map<String, _Burst> _loveTapBursts = {};
  int _burstSeq = 0;

  /// Guards against stacking multiple post-frame scroll callbacks when a send
  /// triggers several rebuilds in quick succession (optimistic add → echo
  /// reconcile), which is what made the auto-scroll stutter.
  bool _scrollScheduled = false;

  /// Media picked but not yet sent, shown as a tray above the composer. Send
  /// flushes these (with the composer text as the last item's caption). Held in
  /// [stagedMediaProvider] rather than here, so the tray survives leaving the
  /// room. [build] watches it and passes it down; handlers read it here.
  List<StagedAttachment> get _staged =>
      ref.read(stagedMediaProvider(widget.roomId));
  StagedMediaStore get _stagedTray =>
      ref.read(stagedMediaProvider(widget.roomId).notifier);

  /// Persists the composer text + reply chip for this room (see [_currentDraft]).
  /// Created in [initState] so [dispose] can still flush it.
  late final DraftAutosave _drafts;

  /// False until the saved draft has been loaded ([_restoreDraft]) or the user
  /// has changed the composer. Until then the composer's emptiness means
  /// nothing, and flushing it would delete the saved draft (saving an empty
  /// draft is a delete), e.g. leaving or backgrounding during a slow db open.
  bool _draftSettled = false;

  /// Drives the hold-to-record voice memo flow. A [ListenableBuilder] in the
  /// composer listens to this, so its frequent (timer + amplitude) ticks rebuild
  /// only the composer rather than the whole page. [_cancelArmed] tracks whether
  /// the current drag has crossed the slide-to-cancel threshold; [_startFuture]
  /// is the in-flight start() so a quick release can't race it.
  late final VoiceRecorderController _recorder = VoiceRecorderController(
    // Hitting the 5-minute cap sends the memo rather than dropping it.
    onMaxDuration: (rec) => _sendVoiceMemo(rec),
  );
  bool _cancelArmed = false;
  Future<bool>? _startFuture;

  /// Sends of mine (keyed `clientMsgId ?? id`) seen in flight this session, each
  /// with a timer that marks it stuck after [stuckSendAfter]. Timed from when
  /// this page first saw the row sending, not from `Msg.ts`: a retry keeps the
  /// original timestamp and would otherwise read as stuck immediately. See
  /// [_trackSendingAge].
  final Map<String, Timer> _stuckTimers = {};
  final Set<String> _stuck = {};

  /// The live long-press reaction/actions overlay, if one is showing. Tracked
  /// so it can be torn down in [dispose] — otherwise popping the page mid-
  /// display (back-swipe, room switch) leaves the entry mounted against a
  /// disposed state, with its animation controller still ticking.
  OverlayEntry? _reactionEntry;

  /// The id of the message currently being edited, or null in normal compose.
  /// While set, the composer shows the editing banner, the send button sends an
  /// edit (see [_handleSubmit]), and [_editingOriginal] is shown in the banner.
  String? _editingId;
  String _editingOriginal = '';

  /// The composer text from before edit mode prefilled it with the message
  /// being edited. Restored when the edit ends, and saved as the draft while
  /// editing, so an edit never clobbers what the user was typing.
  String _textBeforeEdit = '';

  /// The message being quoted by the next send, or null when not replying. Set
  /// by swipe-to-reply or the long-press "Reply" action; shown as a chip above
  /// the composer; attached to the next text/media/voice send then cleared.
  ReplyRef? _replyDraft;

  void _startReply(Msg m) {
    HapticFeedback.lightImpact();
    setState(() => _replyDraft = _replyRefFor(m));
    _saveDraftSoon();
    _composerFocus.requestFocus();
  }

  void _cancelReply() {
    if (_replyDraft == null) return;
    setState(() => _replyDraft = null);
    _saveDraftSoon();
  }

  /// What the composer holds right now, as a persistable draft. While editing,
  /// the composer shows the message being edited, so the draft is the text
  /// that was there before the edit started.
  ComposerDraft _currentDraft() => ComposerDraft(
    text: _editingId != null ? _textBeforeEdit : _controller.text,
    replyTo: _replyDraft,
  );

  void _saveDraftSoon() {
    _draftSettled = true;
    _drafts.schedule(_currentDraft);
  }

  /// Write the draft now (backgrounding, leaving the room, entering an edit),
  /// unless it hasn't settled yet (see [_draftSettled]).
  void _flushDraft() {
    if (!_draftSettled) return;
    unawaited(_drafts.flush(_currentDraft()));
  }

  /// Put this room's saved draft back in the composer. Skipped if the user
  /// already started typing (or editing) before the load landed.
  Future<void> _restoreDraft() async {
    final draft = await _drafts.load();
    _draftSettled = true;
    if (!mounted || draft == null) return;
    if (_editingId != null) {
      // An edit started before the load landed: the composer is showing the
      // message being edited, so the draft goes where cancelling the edit will
      // put it back (and where [_currentDraft] reads it from meanwhile).
      if (_textBeforeEdit.isEmpty) _textBeforeEdit = draft.text;
    } else if (_controller.text.isEmpty) {
      _controller.text = draft.text;
      _controller.selection = TextSelection.collapsed(
        offset: draft.text.length,
      );
    }
    if (_replyDraft == null && draft.replyTo != null) {
      setState(() => _replyDraft = draft.replyTo);
    }
  }

  /// Flush a recorded voice memo, attaching (and then clearing) any active
  /// reply draft. Shared by the mic gestures and the max-duration auto-send.
  Future<void> _sendVoiceMemo(VoiceRecording rec) async {
    final reply = _replyDraft;
    if (reply != null) {
      setState(() => _replyDraft = null);
      _saveDraftSoon();
    }
    await widget.onSendVoice?.call(rec, reply);
  }

  /// Build a [ReplyRef] snippet from a live message: kind from its attachment
  /// mime (image→photo, video→video, audio→voice, else file), or text; the
  /// excerpt is the body truncated to 140 chars for text messages.
  ReplyRef _replyRefFor(Msg m) {
    final att = m.attachment;
    final String kind;
    if (att == null) {
      kind = 'text';
    } else if (att.isVideo) {
      kind = 'video';
    } else if (att.isAudio) {
      kind = 'voice';
    } else if (att.mime.startsWith('image/')) {
      kind = 'photo';
    } else {
      kind = 'file';
    }
    // The body doubles as a media caption, so carry the excerpt for any kind
    // (a captioned photo quotes its caption; a bare photo quotes just "Photo").
    final body = m.body.trim();
    final excerpt = body.isEmpty
        ? null
        : (body.length > 140 ? body.substring(0, 140) : body);
    return ReplyRef(id: m.id, author: m.from, kind: kind, text: excerpt);
  }

  /// Whether the message can be quoted in a reply. Real timeline bubbles
  /// (text/media) are reply-able; call-log rows are not.
  bool _canReply(Msg m) => !m.isTimelineEvent;

  /// Whether [m] carries an image/video attachment that can be saved to Photos
  /// or shared (voice memos and text are excluded).
  bool _isSaveableMedia(Msg m) {
    final a = m.attachment;
    return a != null && (a.mime.startsWith('image/') || a.isVideo);
  }

  /// Decrypt the attachment to a local file (cached after the first fetch),
  /// then save it to the camera roll. Toasts on success/failure.
  Future<void> _saveAttachment(AttachmentDescriptor att) async {
    final conn = ref.read(liveConnectionProvider).asData?.value;
    if (conn == null) return;
    try {
      final file = await fetchAndDecrypt(conn: conn, descriptor: att);
      await saveToGallery(file, att);
      if (mounted) showLoveToast(context, 'Saved to Photos', icon: Icons.check);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("Couldn't save: $e")));
      }
    }
  }

  /// The live message with [id] from the current buffer, or null if it isn't
  /// loaded (scrolled out of history, or since unsent).
  Msg? _lookupMessage(String id) {
    for (final x in ref.read(messageStoreProvider(widget.roomId))) {
      if (x.id == id) return x;
    }
    return null;
  }

  /// Attribution label for a reply quote: "You" for my own message, else the
  /// author's username.
  String _replyAuthorLabel(String author) =>
      author == widget.selfUsername ? 'You' : author;

  /// One-line preview text for a quote: the excerpt for text, a kind label
  /// ("Photo" / "Voice message") for bare media, or "label · caption" when a
  /// captioned attachment is quoted.
  String _replyPreviewText(ReplyRef r) {
    final label = switch (r.kind) {
      'photo' => 'Photo',
      'video' => 'Video',
      'voice' => 'Voice message',
      'file' => 'File',
      _ => null,
    };
    final text = r.text?.trim();
    if (label == null) return text ?? '';
    return (text == null || text.isEmpty) ? label : '$label · $text';
  }

  /// Small leading glyph for a media quote (null for plain text).
  IconData? _replyKindIcon(String kind) => switch (kind) {
    'photo' => Icons.photo_outlined,
    'video' => Icons.videocam_outlined,
    'voice' => Icons.mic_none,
    'file' => Icons.insert_drive_file_outlined,
    _ => null,
  };

  /// The reply quote at the top *inside* a reply's bubble ([ReplyQuote]).
  /// Resolves the live target when present (so it reflects later edits), else
  /// the cached [ReplyRef] snippet. [onUserBubble] is true inside my own
  /// bubble. Tapping it jumps to the original.
  Widget _replyQuoteBanner(Msg m, {required bool onUserBubble}) {
    final live = _lookupMessage(m.replyTo!.id);
    final r = live != null ? _replyRefFor(live) : m.replyTo!;
    return ReplyQuote(
      key: Key('reply-quote-${m.id}'),
      author: _replyAuthorLabel(r.author),
      preview: _replyPreviewText(r),
      icon: _replyKindIcon(r.kind),
      onUserBubble: onUserBubble,
      onTap: () => _focusMessage(r.id),
    );
  }

  /// Whether we've sent `typing:true` and not yet sent the matching `false`.
  bool _typingActive = false;
  Timer? _typingStop;
  Timer? _typingHeartbeat;

  /// How long after the last keystroke we declare typing stopped.
  static const _typingStopDelay = Duration(seconds: 4);

  /// How often we re-assert `typing:true` while composing. Must stay under the
  /// receiver's safety timeout (see [TypingNotifier]) so the partner's bubble
  /// never expires mid-typing, and so a dropped frame / reconnect self-heals.
  static const _typingHeartbeatInterval = Duration(seconds: 3);

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    WidgetsBinding.instance.addObserver(this);
    _drafts = DraftAutosave(
      // An unopenable db resolves to null (drafts just don't persist) instead
      // of surfacing as an unhandled async error; the router reports db faults.
      db: ref
          .read(messageDbProvider.future)
          .then<MessageDb?>((db) => db, onError: (Object _) => null),
      roomId: widget.roomId,
      // Captured now, not read per write: the teardown flush in dispose()
      // completes after this widget is unmounted, when `ref` is unusable.
      onWritten: ref.read(draftPreviewProvider(widget.roomId).notifier).set,
    );
    unawaited(_restoreDraft());
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _jumpToBottom();
      // This chat is now on screen: it owns the read-receipt signal, and
      // opening it marks everything read. Done post-frame to avoid mutating a
      // provider during the first build. We capture the controller here because
      // `ref` is unusable in dispose (the element is already gone by then).
      if (!mounted) return;
      _activeRoom = ref.read(activeRoomProvider.notifier);
      _activeRoom!.state = widget.roomId;
      markRoomRead(ref, widget.roomId);
      // Opened from global search: jump to + highlight the target message.
      final focusId = widget.focusMessageId;
      if (focusId != null) _focusMessage(focusId);
    });
  }

  /// The active-room controller, captured on mount so [dispose] can clear it
  /// without touching the (by-then disposed) [ref].
  StateController<String?>? _activeRoom;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Backgrounding drops the socket and freezes timers; clear typing so a
    // stale `_typingActive` flag can't suppress the next `true` on resume. An
    // in-progress edit is transient — drop it too, so resuming starts fresh.
    if (state != AppLifecycleState.resumed) {
      _stopTyping();
      if (_editingId != null) _cancelEdit();
      // The app may be killed from the background: save the draft now rather
      // than waiting out the debounce.
      _flushDraft();
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final atBottom = pos.pixels < _stickThreshold;
    if (atBottom != _atBottom) {
      setState(() => _atBottom = atBottom);
    }
  }

  void _jumpToBottom() {
    if (!_scrollController.hasClients) return;
    _scrollController.jumpTo(0);
  }

  /// Scroll to [messageId] (from a search result) and pulse a highlight on it.
  /// Hydrates the full room history from the local store first if the target
  /// predates what's loaded in memory. In the lazy reverse list the row may not
  /// be built yet, so jump toward its proportional offset until its element
  /// exists, then [Scrollable.ensureVisible] aligns it precisely.
  Future<void> _focusMessage(String messageId) async {
    // A newer jump (stepping through search matches quickly) supersedes this
    // one: it stops after its next await, and leaves the highlight alone.
    final token = ++_focusToken;
    bool superseded() => !mounted || token != _focusToken;
    final store = ref.read(messageStoreProvider(widget.roomId).notifier);
    bool present() => ref
        .read(messageStoreProvider(widget.roomId))
        .any((m) => m.id == messageId);
    if (!present()) {
      final db = await ref.read(messageDbProvider.future);
      final history = await db.messagesFor(widget.roomId);
      // This is old history, not new arrivals: mark it seen before it builds,
      // or every older row would pop in and an old love tap would burst.
      for (final m in history) {
        _animatedIds.add(m.clientMsgId ?? m.id);
      }
      if (superseded()) return;
      // Hidden rows (unsupported kinds) stay out of the timeline, as in the
      // router's `_hydrate`.
      store.setAll(history.where((m) => !m.isHidden).toList());
      await WidgetsBinding.instance.endOfFrame;
      if (!present()) return; // not in full history (e.g. since unsent)
    }
    if (superseded()) return;
    setState(() => _highlightedId = messageId);

    // The message set is stable during the focus op, so compute the target's
    // index in the reversed list once (not per retry frame).
    final sorted = [...ref.read(messageStoreProvider(widget.roomId))]
      ..sort((a, b) => a.ts.compareTo(b.ts));
    final items = _itemize(sorted).reversed.toList();
    final idx = items.indexWhere(
      (it) => it is _BubbleItem && it.msg.id == messageId,
    );

    for (var attempt = 0; attempt < 18; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (superseded() || !_scrollController.hasClients) return;
      final ctx = _bubbleKeys[messageId]?.currentContext;
      if (ctx != null && ctx.mounted) {
        // The row is laid out (often already, thanks to the list's cacheExtent):
        // one eased scroll aligns it, no teleport.
        await Scrollable.ensureVisible(
          ctx,
          alignment: 0.3,
          duration: const Duration(milliseconds: 340),
          curve: Curves.easeInOutCubic,
        );
        break;
      }
      if (idx < 0) break;
      // Target still not built: jump toward its proportional offset to pull its
      // region into the build window. Re-estimate only every few frames, not
      // every frame — variable-height rows (a tall bubble) make the estimate
      // shift as they lazily lay out, and jumping each frame reads as a bounce.
      if (attempt.isEven) {
        final pos = _scrollController.position;
        final frac = items.length <= 1 ? 0.0 : idx / (items.length - 1);
        _scrollController.jumpTo(
          (pos.maxScrollExtent * frac).clamp(0.0, pos.maxScrollExtent),
        );
      }
    }

    await Future<void>.delayed(const Duration(milliseconds: 1600));
    if (!superseded()) setState(() => _highlightedId = null);
  }

  /// The chat-info page, from the title pill or the avatar. Its Search tile
  /// comes back here in search mode.
  Future<void> _openChatInfo() async {
    final result = await Navigator.of(context).push(
      ChatInfoPage.route(
        room: widget.room,
        selfUsername: widget.selfUsername,
        onRename: widget.onRename,
        onChannelPicture: widget.onChannelPicture,
        onOpenAttachment: widget.onOpenAttachment,
        onDeleteChannel: widget.onDeleteChannel,
      ),
    );
    if (!mounted) return;
    if (result == ChatInfoResult.searchInChat) _startSearch();
  }

  void _startSearch() {
    if (_searching) return;
    _composerFocus.unfocus();
    setState(() => _searching = true);
    _searchFocus.requestFocus();
  }

  /// Cancel: drop the field, the marks and the match bar. The composer comes
  /// back with its draft and pending reply as they were (see [_searching]).
  void _exitSearch() {
    _searchDebounce?.cancel();
    _searchSeq++;
    _searchFocus.unfocus();
    _searchController.clear();
    setState(() {
      _searching = false;
      _searchQuery = '';
      _searchHits = const [];
      _searchHitIds = const {};
      _searchIndex = 0;
    });
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 150),
      () => unawaited(_runSearch(value)),
    );
  }

  /// Search for [query] and land on a match: [focusId] when it's among the
  /// hits (picked from the List), else the newest. Matches come from the
  /// local store only.
  Future<void> _runSearch(String query, {String? focusId}) async {
    final seq = ++_searchSeq;
    final q = query.trim();
    var hits = const <SearchHit>[];
    try {
      final db = await ref.read(messageDbProvider.future);
      hits = await searchChannel(db, roomId: widget.roomId, query: q);
    } catch (e, st) {
      reportFault(e, st, context: 'chat_search');
    }
    if (!mounted || !_searching || seq != _searchSeq) return;
    final picked = focusId == null
        ? -1
        : hits.indexWhere((h) => h.messageId == focusId);
    setState(() {
      _searchQuery = q;
      _searchHits = hits;
      _searchHitIds = {for (final h in hits) h.messageId};
      _searchIndex = picked < 0 ? 0 : picked;
    });
    final target = focusId ?? (hits.isEmpty ? null : hits.first.messageId);
    if (target != null) await _focusMatch(target);
  }

  /// [_focusMessage] for a search match. A hit found while its row was still
  /// optimistic carries the `clientMsgId`; once the echo reconciles the row,
  /// the store knows it by its server id, so jump to that. It can load history
  /// from the DB, so a failure is reported here rather than escaping from a
  /// fire-and-forget tap or debounce.
  Future<void> _focusMatch(String hitId) =>
      _focusMessage(_rowIdFor(hitId)).catchError(
        (Object e, StackTrace st) =>
            reportFault(e, st, context: 'chat_search_focus'),
      );

  /// Step to the older (+1) or newer (-1) match. Drops the keyboard so the
  /// matches stay in view.
  void _stepSearch(int delta) {
    final next = _searchIndex + delta;
    if (next < 0 || next >= _searchHits.length) return;
    _searchFocus.unfocus();
    setState(() => _searchIndex = next);
    unawaited(_focusMatch(_searchHits[next].messageId));
  }

  /// The results as a list (#94). Picking a row comes back to search mode at
  /// that match, with whatever query the list ended on.
  Future<void> _openSearchList() async {
    _searchFocus.unfocus();
    final pick = await Navigator.of(context).push(
      MessageSearchPage.route(
        room: widget.room,
        selfUsername: widget.selfUsername,
        initialQuery: _searchController.text.trim(),
        onOpenAttachment: widget.onOpenAttachment,
      ),
    );
    if (!mounted || pick == null || !_searching) return;
    _searchDebounce?.cancel();
    _searchController.text = pick.query;
    await _runSearch(pick.query, focusId: pick.messageId);
  }

  /// The match bar's counter.
  String _searchLabel() {
    if (_searchQuery.isEmpty) return '';
    if (_searchHits.isEmpty) return 'No matches';
    // At the cap there may be older matches the search didn't return.
    final more = _searchHits.length >= channelSearchLimit ? '+' : '';
    return '${_searchIndex + 1} of ${_searchHits.length}$more';
  }

  /// The store's current id for the row a search hit names: the hit's own id,
  /// or the server id its optimistic row was reconciled to since.
  String _rowIdFor(String hitId) {
    for (final m in ref.read(messageStoreProvider(widget.roomId))) {
      if (_isHit(m, hitId)) return m.id;
    }
    return hitId;
  }

  /// Whether a search hit with [hitId] is [m]. A hit keeps the id the row had
  /// when it was found, which is its `clientMsgId` if it was still optimistic.
  static bool _isHit(Msg m, String hitId) =>
      m.id == hitId || m.clientMsgId == hitId;

  /// The query to mark in [m]: the search's, when [m] is one of its hits;
  /// '' outside search mode or for any other message.
  String _searchQueryFor(Msg m) {
    if (!_searching) return '';
    final cid = m.clientMsgId;
    final hit =
        _searchHitIds.contains(m.id) ||
        (cid != null && _searchHitIds.contains(cid));
    return hit ? _searchQuery : '';
  }

  /// How [m]'s matches are drawn: a solid mark on the current match, a tint
  /// on the rest.
  TextStyle _searchMarkFor(Msg m) {
    final p = context.palette;
    final current =
        _searchHits.isNotEmpty &&
        _isHit(m, _searchHits[_searchIndex].messageId);
    return current
        ? TextStyle(
            backgroundColor: p.searchMatchCurrent,
            color: p.searchMatchCurrentText,
          )
        : TextStyle(backgroundColor: p.searchMatch);
  }

  void _animateToBottom() {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  /// Stick to the newest message after a rebuild adds one. Coalesced to a
  /// single post-frame callback. When already pinned to the bottom, the
  /// reverse list reveals the new bubble on its own — replaying an animation
  /// over it is exactly what felt choppy — so only animate when we were
  /// genuinely scrolled away from the bottom.
  void _scheduleStickToBottom() {
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (!_scrollController.hasClients) return;
      if (_scrollController.position.pixels <= 4) return;
      _animateToBottom();
    });
  }

  @override
  void dispose() {
    // Leaving the chat: drop the read-receipt signal. Riverpod forbids
    // mutating a provider inside dispose, so defer to a microtask. Clear only
    // if it still points at us — a faster push of another room may have claimed
    // it by the time this runs.
    final activeRoom = _activeRoom;
    final roomId = widget.roomId;
    if (activeRoom != null) {
      Future.microtask(() {
        if (activeRoom.state == roomId) activeRoom.state = null;
      });
    }
    _dismissReactionBar();
    // Leaving the room mid-compose: save the draft now (the debounce may still
    // be pending). Must run before the controller is disposed.
    _flushDraft();
    _drafts.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _controller.dispose();
    _composerFocus.dispose();
    _searchDebounce?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    _recorder.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _typingStop?.cancel();
    _typingHeartbeat?.cancel();
    for (final t in _stuckTimers.values) {
      t.cancel();
    }
    // Leaving the room while composing: tell the partner we stopped.
    if (_typingActive) widget.onTyping?.call(false);
    super.dispose();
  }

  void _handleSubmit(String value) {
    final text = value.trim();
    // In edit mode the send button commits an edit instead of a new message.
    // Checked before staged media: an open edit MUST NOT go out as a caption
    // (and clear the saved draft); the tray just waits for the next send. An
    // empty edit is a no-op cancel (never a delete); an unchanged edit just
    // exits edit mode without sending a redundant frame.
    final editingId = _editingId;
    if (editingId != null) {
      if (text.isNotEmpty && text != _editingOriginal.trim()) {
        HapticFeedback.lightImpact();
        widget.onEdit?.call(editingId, text);
        ref.read(wallpaperDriftProvider.notifier).bump();
      }
      _cancelEdit();
      _stopTyping();
      return;
    }
    // Staged media takes the composer text as a caption (on the last item) and
    // flushes through onSendMedia. An empty caption is fine — just send the
    // media. Text-only sends fall through to onSend below.
    if (_staged.isNotEmpty) {
      // Media uploads before it can be queued, so unlike text it can't wait in
      // the outbox: sending it offline would clear the tray and caption and
      // then fail. Keep everything staged and say why.
      if (!ref.read(connectionUpProvider)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            key: Key('offline-media-snackbar'),
            content: Text(
              "You're offline. Your photos and videos will wait here.",
            ),
          ),
        );
        return;
      }
      HapticFeedback.lightImpact();
      final items = List<StagedAttachment>.of(_staged);
      widget.onSendMedia?.call(items, text, _replyDraft);
      ref.read(wallpaperDriftProvider.notifier).bump();
      _stagedTray.clear();
      setState(() => _replyDraft = null);
      _controller.clear();
      unawaited(_drafts.clear());
      _stopTyping();
      return;
    }
    if (text.isEmpty) return;
    HapticFeedback.lightImpact();
    widget.onSend(text, _replyDraft);
    ref.read(wallpaperDriftProvider.notifier).bump();
    if (_replyDraft != null) setState(() => _replyDraft = null);
    _controller.clear();
    unawaited(_drafts.clear());
    _stopTyping();
  }

  /// Enter edit mode for [m]: prefill the composer with its text (cursor at the
  /// end) and raise the editing banner. The send button now commits the edit.
  void _enterEditMode(Msg m) {
    // Save what was being typed before the composer is taken over by the edit.
    // Only on the first edit: switching straight to editing another message
    // would otherwise capture the first edit's text as the "draft".
    if (_editingId == null) _textBeforeEdit = _controller.text;
    _flushDraft();
    setState(() {
      _editingId = m.id;
      _editingOriginal = m.body;
    });
    _controller.text = m.body;
    _controller.selection = TextSelection.collapsed(offset: m.body.length);
    _composerFocus.requestFocus();
  }

  /// Leave edit mode and put back what was in the composer before the edit.
  /// Transient: also triggered by backgrounding the app (see
  /// [didChangeAppLifecycleState]).
  void _cancelEdit() {
    if (_editingId == null) return;
    setState(() {
      _editingId = null;
      _editingOriginal = '';
    });
    _controller.text = _textBeforeEdit;
    _controller.selection = TextSelection.collapsed(
      offset: _textBeforeEdit.length,
    );
    _textBeforeEdit = '';
  }

  /// Debounced typing presence: the first keystroke after idle emits
  /// `typing:true`; each subsequent keystroke pushes back a stop timer that
  /// emits `typing:false` once composing pauses (or the field empties).
  void _onComposerChanged(String value) {
    if (_editingId == null) _saveDraftSoon();
    if (widget.onTyping == null) return;
    if (value.trim().isEmpty) {
      _stopTyping();
      return;
    }
    if (!_typingActive) {
      _typingActive = true;
      widget.onTyping!(true);
      // Re-assert `true` on a heartbeat so the partner's bubble doesn't expire
      // while we keep typing, and so a dropped frame / reconnect re-syncs.
      _typingHeartbeat = Timer.periodic(_typingHeartbeatInterval, (_) {
        if (_typingActive) widget.onTyping?.call(true);
      });
    }
    _typingStop?.cancel();
    _typingStop = Timer(_typingStopDelay, _stopTyping);
  }

  void _stopTyping() {
    _typingStop?.cancel();
    _typingHeartbeat?.cancel();
    _typingHeartbeat = null;
    if (_typingActive) {
      _typingActive = false;
      widget.onTyping?.call(false);
    }
  }

  Future<void> _pickMedia() async {
    final picked = await widget.onPickMedia?.call();
    if (picked == null || picked.isEmpty || !mounted) return;
    _stagedTray.addAll(picked);
  }

  void _removeStaged(int index) => _stagedTray.removeAt(index);

  /// Toggle/replace my reaction on [m]: tapping the one I already picked clears
  /// it; any other emoji replaces it (each person has at most one reaction,
  /// Telegram style).
  void _react(Msg m, String emoji) {
    final onReact = widget.onReact;
    if (onReact == null) return;
    final removing = m.reactions[widget.selfUsername] == emoji;
    // A light tap as the reaction lands; a softer tick for taking it back.
    if (removing) {
      HapticFeedback.selectionClick();
    } else {
      HapticFeedback.lightImpact();
    }
    onReact(m.id, removing ? '' : emoji);
  }

  /// Record each row's reactions and queue a burst on any row where one just
  /// landed (see [_seenReactions]). Rows are compared by map identity first:
  /// the store only replaces a row's reactions map when they change.
  void _noteReactionChanges(List<Msg> messages, {required bool animate}) {
    for (final m in messages) {
      final key = m.clientMsgId ?? m.id;
      final prev = _seenReactions[key];
      _seenReactions[key] = m.reactions;
      if (prev == null || identical(prev, m.reactions) || !animate) continue;
      String? landed;
      for (final MapEntry(key: user, value: emoji) in m.reactions.entries) {
        if (emoji.isNotEmpty && prev[user] != emoji) landed = emoji;
      }
      if (landed != null) _reactionBursts[key] = _Burst(++_burstSeq, landed);
    }
  }

  /// Drop a finished burst, unless a newer one has already replaced it.
  void _endBurst(Map<String, _Burst> bursts, String key, _Burst burst) {
    if (bursts[key]?.id == burst.id) bursts.remove(key);
  }

  /// The composer heart (#76): send a love tap with its heartbeat haptic. It
  /// only shows while the composer is empty, so there's no text to clear; a
  /// reply chip, if any, is sent with it like any other send.
  void _sendLoveTap() {
    ref.read(messageFeedbackProvider).heartbeat();
    widget.onSend(loveTapBody, _replyDraft);
    ref.read(wallpaperDriftProvider.notifier).bump();
    if (_replyDraft != null) setState(() => _replyDraft = null);
    unawaited(_drafts.clear());
  }

  /// A message carries copyable text when its body is non-empty (plain text,
  /// or a media caption).
  bool _canCopy(Msg m) => m.body.trim().isNotEmpty;

  /// The Delete action for [m], or null if it can't be deleted. Two behaviors,
  /// both only on my own messages, keyed on send state (not clientMsgId, which
  /// a reconciled row now retains for stable list keys):
  ///  - confirmed (sent/read, so a server id both sides know): unsend for
  ///    everyone via [onDelete];
  ///  - still in-flight or failed (no shared server id): cancel the send
  ///    locally via [onCancelSend] — discards the bubble and drops the outbox
  ///    row. This is what clears a stuck "sending" bubble.
  VoidCallback? _deleteAction(Msg m, bool mine) {
    if (!mine) return null;
    switch (m.sendStatus) {
      case SendStatus.sent:
      case SendStatus.read:
        return widget.onDelete == null ? null : () => widget.onDelete!(m.id);
      case SendStatus.sending:
      case SendStatus.failed:
        final cid = m.clientMsgId;
        return (widget.onCancelSend == null || cid == null)
            ? null
            : () => widget.onCancelSend!(cid);
    }
  }

  /// The Delete for Me action for [m], or null. Any author's message, but only
  /// once confirmed: the hidden id is the server id, and an in-flight send of
  /// mine already has its own Delete that cancels it.
  VoidCallback? _deleteForMeAction(Msg m) {
    final onDeleteForMe = widget.onDeleteForMe;
    if (onDeleteForMe == null) return null;
    switch (m.sendStatus) {
      case SendStatus.sent:
      case SendStatus.read:
        return () => onDeleteForMe(m.id);
      case SendStatus.sending:
      case SendStatus.failed:
        return null;
    }
  }

  void _copy(Msg m) {
    Clipboard.setData(ClipboardData(text: m.body));
    if (!mounted) return;
    showLoveToast(context, 'Copied', icon: Icons.check);
  }

  /// The Edit action for [m], or null if it can't be edited. Only my own
  /// confirmed (sent/read, so a shared server id) *text* messages are editable —
  /// not media/voice/call rows, and not still-sending ones (nothing remote to
  /// edit yet; cancel + retype instead, like [_deleteAction]).
  VoidCallback? _editAction(Msg m, bool mine) {
    if (!mine || widget.onEdit == null) return null;
    if (m.attachment != null || m.isTimelineEvent) return null;
    switch (m.sendStatus) {
      case SendStatus.sent:
      case SendStatus.read:
        return () => _enterEditMode(m);
      case SendStatus.sending:
      case SendStatus.failed:
        return null;
    }
  }

  /// Long-press a bubble → floating context menu anchored at the press: a
  /// quick-reaction bar (when reactions are enabled) plus Copy/Delete actions.
  void _showReactionBar(Offset globalPos, Msg m) {
    final mine = m.from == widget.selfUsername;
    final canCopy = _canCopy(m);
    final canReply = _canReply(m);
    final isMedia = _isSaveableMedia(m);
    final edit = _editAction(m, mine);
    final delete = _deleteAction(m, mine);
    final deleteForMe = _deleteForMeAction(m);
    if (widget.onReact == null &&
        !canReply &&
        !canCopy &&
        !isMedia &&
        edit == null &&
        delete == null &&
        deleteForMe == null) {
      return;
    }
    // On a confirmed message of mine, Delete reaches the partner's phone too;
    // say so now that Delete for Me sits next to it.
    final unsends =
        m.sendStatus == SendStatus.sent || m.sendStatus == SendStatus.read;
    HapticFeedback.mediumImpact();
    final overlay = Overlay.of(context);
    final entry = OverlayEntry(
      builder: (_) => _ReactionBarOverlay(
        anchor: globalPos,
        timestamp: _formatFull(m.ts.toLocal(), use24h: _use24h),
        selected: m.reactions[widget.selfUsername],
        showReactions: widget.onReact != null,
        onPick: (emoji) {
          _dismissReactionBar();
          _react(m, emoji);
        },
        onMore: () {
          _dismissReactionBar();
          _openReactionPicker(m);
        },
        onReply: canReply
            ? () {
                _dismissReactionBar();
                _startReply(m);
              }
            : null,
        onCopy: canCopy
            ? () {
                _dismissReactionBar();
                _copy(m);
              }
            : null,
        onEdit: edit == null
            ? null
            : () {
                _dismissReactionBar();
                edit();
              },
        onSaveMedia: isMedia
            ? () {
                _dismissReactionBar();
                _saveAttachment(m.attachment!);
              }
            : null,
        // Deletes get a firmer buzz than the light tap on reply/react: they
        // remove something, and you should feel that it happened.
        onDelete: delete == null
            ? null
            : () {
                _dismissReactionBar();
                HapticFeedback.mediumImpact();
                delete();
              },
        deleteLabel: unsends ? 'Unsend' : 'Delete',
        onDeleteForMe: deleteForMe == null
            ? null
            : () {
                _dismissReactionBar();
                HapticFeedback.mediumImpact();
                // Don't keep quoting what I just deleted.
                if (_replyDraft?.id == m.id) {
                  setState(() => _replyDraft = null);
                  _saveDraftSoon();
                }
                deleteForMe();
              },
        onDismiss: _dismissReactionBar,
      ),
    );
    _reactionEntry = entry;
    overlay.insert(entry);
  }

  /// Tear down the long-press overlay if one is up. Safe to call repeatedly and
  /// from [dispose].
  void _dismissReactionBar() {
    _reactionEntry?.remove();
    _reactionEntry = null;
  }

  Future<void> _openReactionPicker(Msg m) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.palette.bgSurface,
      builder: (ctx) => SizedBox(
        height: 320,
        child: EmojiPicker(
          onEmojiSelected: (category, emoji) {
            Navigator.pop(ctx);
            _react(m, emoji.emoji);
          },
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
  }

  void _submitFromIntent() {
    _handleSubmit(_controller.text);
  }

  /// Stable identity string for a list row, used for both its [ValueKey] and
  /// [SliverChildBuilderDelegate.findChildIndexCallback]. The latter is what
  /// lets the builder relocate an existing keyed element when a new message
  /// shifts every index — without it the delegate rebuilds the visible
  /// children on each insert (the whole list flashes on receive).
  static String _rowKey(_Item item) => switch (item) {
    _BubbleItem(:final msg) => 'msg-${msg.clientMsgId ?? msg.id}',
    _DayItem(:final day) => 'day-${day.toIso8601String()}',
    _GapItem(:final time) => 'gap-${time.toIso8601String()}',
    _ChannelLineItem(:final msg) => 'msg-${msg.clientMsgId ?? msg.id}',
  };

  /// The partner's username — the room's one other member — or null for a solo
  /// room (no partner yet). Drives the presence line in the title pill.
  String? _partnerUsername() {
    for (final m in widget.room.members) {
      if (m.username != widget.selfUsername) return m.username;
    }
    return null;
  }

  Color _senderColor(String username) {
    if (username == widget.selfUsername) return context.palette.accentUser;
    // Stable hash → one of three accents per spec §7.5 (sage / mauve / wine).
    const palette = <Color>[
      Color(0xFF4F7A5E), // sage
      Color(0xFF9C7E94), // mauve
      Color(0xFF8A3E5A), // wine
    ];
    var h = 0;
    for (final c in username.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return palette[h % palette.length];
  }

  @override
  Widget build(BuildContext context) {
    // The room left the inbox (its channel was deleted): stop saving its
    // draft, so the flush on leaving can't write one back after the purge.
    // HomeScreen closes this page; an empty list isn't a deletion.
    ref.listen<InboxState>(inboxStateProvider, (_, next) {
      if (next.rooms.isEmpty) return;
      if (next.rooms.any((r) => r.roomId == widget.roomId)) return;
      _drafts.close();
    });
    final messages = ref.watch(messageStoreProvider(widget.roomId));
    final staged = ref.watch(stagedMediaProvider(widget.roomId));
    final me = ref.watch(accountProvider).valueOrNull?.username ?? '';

    // Seed the pop-in set once the store first has messages, so the existing
    // history renders without animating. Crucially we wait for a *non-empty*
    // build: the store hydrates from the local DB asynchronously (see
    // RoomMessageRouter._subscribe → setAll), which routinely lands *after* this
    // page's first build. Seeding on an empty first build would mark nothing,
    // then pop the entire history in when it hydrates. A brand-new empty room
    // stays unseeded until its first real message, which then correctly pops.
    if (!_seededAnimics && messages.isNotEmpty) {
      for (final m in messages) {
        _animatedIds.add(m.clientMsgId ?? m.id);
      }
      _seededAnimics = true;
    }
    _noteReactionChanges(
      messages,
      animate: !MediaQuery.disableAnimationsOf(context),
    );

    // Partner profile drives the header name + avatar (and the room list).
    final profiles = ref.watch(profileStoreProvider);
    String? nameFor(String u) => profiles.forUsername(u)?.displayName;
    final partner = _partnerUsername();
    final partnerProfile = partner != null
        ? profiles.forUsername(partner)
        : null;
    final partnerAvatar = partner != null
        ? profiles.avatarFileFor(partner)
        : null;
    final partnerSeed = (partnerProfile?.displayName?.isNotEmpty ?? false)
        ? partnerProfile!.displayName!
        : (partner ?? widget.room.displayName(widget.selfUsername));

    // The reverse list keeps the newest message pinned on its own whenever
    // we're already at the bottom, so the only case that needs a programmatic
    // scroll is sending a message while scrolled away from the bottom (jump
    // down to it). Forcing a scroll while already at the bottom is what caused
    // the pull-up-then-jump-down on send — the post-send composer reflow makes
    // the position read as briefly off, triggering a needless animate.
    if (messages.length > _prevMessageCount) {
      final newest = messages.fold<Msg?>(
        null,
        (acc, m) => acc == null || m.ts.isAfter(acc.ts) ? m : acc,
      );
      final mine = newest?.from == me;
      if (mine && !_atBottom) {
        _scheduleStickToBottom();
      }
    }
    _prevMessageCount = messages.length;

    final sorted = [...messages]..sort((a, b) => a.ts.compareTo(b.ts));
    _trackSendingAge(sorted, me);
    final chronological = _itemize(sorted);
    final status = _statusModel(chronological, me, _stuck);
    // Reversed, so index 0 is the visual bottom — i.e. the newest message is
    // the true leading edge, which is what lets a reverse list pin to the
    // bottom on its own. The partner's "typing…" indicator deliberately lives
    // in the app bar (not as a bottom row) so it never reflows this list.
    final items = chronological.reversed.toList();
    // Keyboard height. We keep the wallpaper full-bleed behind the keyboard
    // (Telegram-style) by turning off Scaffold's auto-resize and instead
    // lifting the composer + the list's reserved bottom by this inset
    // ourselves — otherwise the resized body leaves a black band where the
    // transparent scaffold shows through as the keyboard slides.
    final keyboardInset = MediaQuery.of(context).viewInsets.bottom;
    // Unread waiting in the user's *other* threads — badged on the back button
    // so partner activity elsewhere isn't invisible while you're in this chat.
    final unreadElsewhere = ref.watch(
      unreadElsewhereCountProvider((
        me: widget.selfUsername,
        roomId: widget.room.roomId,
      )),
    );
    // In search mode, back (the edge swipe) leaves search first, like Cancel.
    return PopScope(
      canPop: !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _searching) _exitSearch();
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        resizeToAvoidBottomInset: false,
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          surfaceTintColor: Colors.transparent,
          // White status-bar icons — they sit over the dark top scrim (painted
          // in the body so it's taller/stronger than an app-bar-only gradient).
          systemOverlayStyle: SystemUiOverlayStyle.light,
          // Back arrow in a pill, matching the ⋯ menu, when this chat was pushed
          // onto a route (home → chat). Null in tests that mount it directly,
          // and in search mode, where the field's Cancel takes its place.
          automaticallyImplyLeading: false,
          leading: !_searching && Navigator.of(context).canPop()
              ? IconButton(
                  key: const Key('room-back-button'),
                  tooltip: 'Back',
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        width: 34,
                        height: 34,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: context.palette.bgSurface.withValues(
                            alpha: 0.7,
                          ),
                        ),
                        child: Icon(
                          Icons.arrow_back_ios_new,
                          color: context.palette.textPrimary,
                          size: 18,
                        ),
                      ),
                      if (unreadElsewhere > 0)
                        Positioned(
                          top: -3,
                          right: -3,
                          child: _unreadBadge(unreadElsewhere),
                        ),
                    ],
                  ),
                )
              : null,
          centerTitle: true,
          titleSpacing: _searching ? 12 : null,
          // The room name as a centered pill; tapping it opens the chat-info
          // page (Telegram-style: call/video/search + media/voice/links). In
          // search mode (#96) it's the search field and Cancel instead.
          title: _searching
              ? ChatSearchField(
                  controller: _searchController,
                  focusNode: _searchFocus,
                  autofocus: true,
                  onChanged: _onSearchChanged,
                  onCancel: _exitSearch,
                  fieldKey: const Key('chat-search-field'),
                  cancelKey: const Key('chat-search-cancel'),
                )
              : GestureDetector(
                  key: const Key('room-title-pill'),
                  behavior: HitTestBehavior.opaque,
                  onTap: _openChatInfo,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: context.palette.bgSurface.withValues(alpha: 0.7),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.room.displayName(
                            widget.selfUsername,
                            nameFor: nameFor,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'Inter',
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            height: 1.1,
                            color: context.palette.textPrimary,
                          ),
                        ),
                        PartnerStatusLine(
                          roomId: widget.roomId,
                          partner: _partnerUsername(),
                        ),
                      ],
                    ),
                  ),
                ),
          // Just the partner's avatar. Voice/video call buttons used to sit here
          // too, but they squeezed the title pill until the "last seen …" line
          // overflowed it; calls start from the chat-info page instead.
          actions: _searching
              ? null
              : [
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: GestureDetector(
                      key: const Key('room-header-avatar'),
                      behavior: HitTestBehavior.opaque,
                      onTap: _openChatInfo,
                      child:
                          widget.room.shape(widget.selfUsername) ==
                              RoomShape.chat
                          ? ChannelTile(
                              room: widget.room,
                              selfUsername: widget.selfUsername,
                              size: 34,
                            )
                          : Avatar(
                              seedText: partnerSeed,
                              imageFile: partnerAvatar,
                              radius: 17,
                            ),
                    ),
                  ),
                ],
        ),
        body: WallpaperBackground(
          // Column push-down: the message list lives in an Expanded above the
          // composer, so when the composer grows a line Flutter shrinks the list
          // in the *same* layout pass — messages push up instantly instead of
          // being briefly covered by the bar (the old floating-Stack + measured-
          // padding approach lagged the growth by a frame). The composer keeps
          // its bottom:keyboardInset padding to ride above the keyboard, so the
          // Expanded list sizes around composer + keyboard naturally (auto-resize
          // stays off — see keyboardInset above).
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      // Tap the chat to dismiss the keyboard (Telegram-style). A
                      // real onTap — not a TapRegion — only fires on a tap that
                      // isn't a drag: the list's vertical-drag recognizer wins the
                      // gesture arena during a scroll, so scrolling up keeps the
                      // keyboard up. Opaque so taps land on the wallpaper gutters
                      // and empty space too, not just on message bubbles.
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () =>
                            FocusManager.instance.primaryFocus?.unfocus(),
                        child: ListView.builder(
                          controller: _scrollController,
                          reverse: true,
                          // Pre-build ~2 screens of off-screen rows each way so a
                          // tapped reply-quote target a short way up is already
                          // laid out: _focusMessage aligns it with one smooth
                          // ensureVisible instead of teleport-jumping through
                          // unbuilt rows (which froze, then snapped). The
                          // ScrollCacheExtent replacement isn't exported in this
                          // SDK yet, so the still-functional cacheExtent is used.
                          // ignore: deprecated_member_use
                          cacheExtent: 2000,
                          padding: EdgeInsets.only(
                            left: 16,
                            right: 16,
                            top:
                                4 +
                                MediaQuery.of(context).padding.top +
                                kToolbarHeight,
                            // The newest bubble has no margin of its own now
                            // (run spacing sits above each row), so this is the
                            // whole gap above the composer.
                            bottom: 16,
                          ),
                          itemCount: items.length,
                          // Relocate existing keyed rows by identity when an
                          // insert shifts indices, so the delegate reuses them
                          // instead of rebuilding the visible list (the
                          // receive-time flash).
                          findChildIndexCallback: (key) {
                            final value = (key as ValueKey<String>).value;
                            final idx = items.indexWhere(
                              (it) => _rowKey(it) == value,
                            );
                            return idx < 0 ? null : idx;
                          },
                          itemBuilder: (_, i) {
                            final item = items[i];
                            final child = switch (item) {
                              _BubbleItem(
                                :final msg,
                                :final position,
                                :final afterSeparator,
                              ) =>
                                Padding(
                                  padding: EdgeInsets.only(
                                    top: runGapAbove(
                                      position,
                                      afterSeparator: afterSeparator,
                                    ),
                                  ),
                                  child: _bubbleRow(
                                    msg,
                                    me,
                                    position,
                                    status.inBubble[msg.id],
                                    status.issueRun[msg.id],
                                  ),
                                ),
                              _DayItem(:final time) => _daySeparator(time),
                              _GapItem(:final time) => _gapHeader(time),
                              _ChannelLineItem(:final msg) => _channelLine(msg),
                            };
                            return KeyedSubtree(
                              key: ValueKey(_rowKey(item)),
                              child: child,
                            );
                          },
                        ),
                      ),
                    ),
                    // Frosted, darkened scrim behind the status bar + app-bar
                    // pills so the OS clock/battery and the title stay legible
                    // over the wallpaper, Telegram-style. Messages scroll under
                    // it and blur.
                    _topScrim(context),
                    Positioned(
                      right: 16,
                      bottom: 16,
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 150),
                        opacity: _atBottom ? 0 : 1,
                        child: IgnorePointer(
                          ignoring: _atBottom,
                          child: FloatingActionButton.small(
                            key: const Key('jump-to-bottom'),
                            backgroundColor: context.palette.bgSurface,
                            foregroundColor: context.palette.accentUser,
                            elevation: 4,
                            onPressed: _animateToBottom,
                            tooltip: 'Jump to latest',
                            child: const Icon(Icons.arrow_downward),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.only(bottom: keyboardInset),
                child: _searching
                    ? SearchMatchBar(
                        label: _searchLabel(),
                        onList: _openSearchList,
                        onOlder: _searchIndex + 1 < _searchHits.length
                            ? () => _stepSearch(1)
                            : null,
                        onNewer: _searchIndex > 0
                            ? () => _stepSearch(-1)
                            : null,
                      )
                    : _composer(staged),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Small red count badge for the back button — unread waiting in other
  /// threads. iOS system red, white count, capped at "9+".
  static Widget _unreadBadge(int count) {
    final label = count > 9 ? '9+' : '$count';
    return Container(
      key: const Key('back-unread-badge'),
      constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: const BoxDecoration(
        color: Color(0xFFFF3B30),
        borderRadius: BorderRadius.all(Radius.circular(999)),
      ),
      alignment: Alignment.center,
      child: Text(
        label,
        textAlign: TextAlign.center,
        style: const TextStyle(
          fontFamily: 'Inter',
          color: Colors.white,
          fontSize: 10,
          height: 1.0,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  /// Wraps [_bubble] for the message list, popping in rows that arrived after
  /// the room opened (sent and received). [Set.add] returns true only the first
  /// time a key is seen; seeded history and reconciled rows are already present,
  /// so they render without the animation.
  Widget _bubbleRow(
    Msg m,
    String me,
    RunPosition position,
    _Marker? marker,
    _RunIssue? issue,
  ) {
    final animKey = m.clientMsgId ?? m.id;
    final firstAppearance = _animatedIds.add(animKey);
    // A love tap that just arrived (sent or received) bursts hearts from its
    // jumbomoji (#76). Queued before building the bubble, which reads it.
    if (firstAppearance &&
        _isJumboLoveTap(m) &&
        !MediaQuery.disableAnimationsOf(context)) {
      _loveTapBursts[animKey] = _Burst(++_burstSeq, loveTapBody);
    }
    final bubble = _bubble(m, me, position, marker, issue);
    if (!firstAppearance) return bubble;
    return _PopIn(
      key: Key('popin-${m.id}'),
      alignEnd: m.from == me,
      child: bubble,
    );
  }

  Widget _bubble(
    Msg m,
    String me,
    RunPosition position,
    _Marker? marker,
    _RunIssue? issue,
  ) {
    final mine = m.from == me;
    // The sent/sending marker (if any) is drawn inside the bubble itself; the
    // reply quote (if any) is a banner inside the bubble's top edge, built by
    // _bubbleContent — see _replyQuoteBanner. The long-press / double-tap
    // gestures and the reaction badge are attached by [_side].
    final content = _bubbleContent(m, me, position, marker);

    // A run with a failed or stuck send collapses one caption under one bubble;
    // when the run has failures, tapping that bubble retries all of them.
    Widget result;
    if (issue == null) {
      result = content;
    } else {
      final tappable = widget.onRetry != null && issue.failed
          ? GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                for (final id in issue.retryIds) {
                  widget.onRetry!(id);
                }
              },
              child: content,
            )
          : content;
      result = Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          tappable,
          SendIssueCaption(failed: issue.failed),
        ],
      );
    }

    // Keyed so a jump-to-message (search) can ensureVisible it; pulses a tint
    // while it's the highlighted target.
    final highlighted = m.id == _highlightedId;
    final container = AnimatedContainer(
      key: _bubbleKeyFor(m),
      duration: const Duration(milliseconds: 300),
      decoration: BoxDecoration(
        color: highlighted
            ? context.palette.accentUser.withValues(alpha: 0.18)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
      ),
      child: result,
    );
    // Swipe a real bubble toward center (own → left, partner's → right) to
    // reply; call-log rows aren't reply-able.
    if (!_canReply(m)) return container;
    return _SwipeToReply(
      mine: mine,
      onReply: () => _startReply(m),
      child: container,
    );
  }

  /// How far a reacted bubble is pushed down, and in from the middle of the
  /// screen, to make room for its [ReactionBadge]: the badge overlaps the
  /// bubble's corner by the rest of its size. Reserving the room (rather than
  /// letting the badge hang outside) keeps it off the message above and
  /// inside the row's hit area, so it stays tappable.
  static const _badgeLift = ReactionBadge.height / 2;
  static const _badgeInset = 12.0;

  /// Puts a bubble on its side of the row: mine right, the partner's left.
  /// Every bubble kind ends here, so this is where the bubble picks up its
  /// gestures and, once someone has reacted, the reaction badge (#79) on its
  /// top corner toward the middle of the screen.
  Widget _side(Msg m, bool mine, {required Widget child}) {
    final alignment = mine ? Alignment.centerRight : Alignment.centerLeft;
    final bubble = _bubbleGestures(m, mine, child);
    if (m.reactions.isEmpty) return Align(alignment: alignment, child: bubble);
    return Align(
      alignment: alignment,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Padding(
            padding: EdgeInsets.only(
              top: _badgeLift,
              left: mine ? _badgeInset : 0,
              right: mine ? 0 : _badgeInset,
            ),
            child: bubble,
          ),
          Positioned(
            top: 0,
            left: mine ? 0 : null,
            right: mine ? null : 0,
            child: _burstingBadge(m),
          ),
        ],
      ),
    );
  }

  /// Long-press → context menu (reactions + Copy/Delete); double-tap → the
  /// default reaction. Wraps just the bubble, not its reaction badge: a tap on
  /// the badge must not wait out the double-tap timeout. A media bubble's own
  /// tap-to-open still wins for a plain tap (deferToChild).
  Widget _bubbleGestures(Msg m, bool mine, Widget bubble) {
    final canLongPress =
        widget.onReact != null ||
        _canReply(m) ||
        _canCopy(m) ||
        _editAction(m, mine) != null ||
        _deleteAction(m, mine) != null ||
        _deleteForMeAction(m) != null;
    if (!canLongPress) return bubble;
    return GestureDetector(
      behavior: HitTestBehavior.deferToChild,
      onLongPressStart: (d) => _showReactionBar(d.globalPosition, m),
      onDoubleTap: widget.onReact != null
          ? () => _react(m, _quickReactions.first)
          : null,
      child: bubble,
    );
  }

  /// The [ReactionBadge] for [m], popping in with a burst when a reaction just
  /// landed on it.
  Widget _burstingBadge(Msg m) {
    final me = widget.selfUsername;
    final theirs = m.reactions.entries
        .where((e) => e.key != me && e.value.isNotEmpty)
        .map((e) => e.value);
    final mineEmoji = m.reactions[me];
    final key = m.clientMsgId ?? m.id;
    final badge = ReactionBadge(
      key: Key('reaction-badge-$key'),
      emojis: [...theirs, ?mineEmoji],
      hasMine: mineEmoji != null,
      // Take mine back, or (only theirs there) match it.
      onTap: () => _react(m, mineEmoji ?? theirs.first),
    );
    final burst = _reactionBursts[key];
    if (burst == null) return badge;
    return ReactionBurst(
      key: ValueKey('reaction-burst-${burst.id}'),
      emoji: burst.emoji,
      onDone: () => _endBurst(_reactionBursts, key, burst),
      child: badge,
    );
  }

  /// A love tap shown as the jumbomoji heart: not a reply (that keeps a
  /// bubble), not media, not a call log.
  bool _isJumboLoveTap(Msg m) =>
      isLoveTap(m.body) &&
      m.replyTo == null &&
      m.attachment == null &&
      !m.isTimelineEvent;

  /// Heart (sent), double heart (read) or clock (sending) tucked into a
  /// bubble's bottom-right corner, Telegram style.
  static Widget _markerWidget(_Marker marker) => StatusMarker(switch (marker) {
    _Marker.sending => StatusMark.sending,
    _Marker.sent => StatusMark.sent,
    _Marker.read => StatusMark.read,
  });

  Widget _bubbleContent(
    Msg m,
    String me,
    RunPosition position,
    _Marker? marker,
  ) {
    final mine = m.from == me;
    // A call-log entry: a side-aligned pill (outgoing → right, incoming → left,
    // Telegram-style) keeping our phone glyphs. Missed/declined show red.
    if (m.callOutcome != null) {
      final missed = m.callOutcome == 'missed' || m.callOutcome == 'declined';
      final accent = missed
          ? const Color(0xFFC0455B)
          : context.palette.accentSage;
      // The call type is carried by the body's leading glyph (📹 video / 📞
      // audio), set in call_log.dart. Use our own branded SVG for each.
      final isVideo = m.body.startsWith('📹');
      final icon = isVideo
          ? 'assets/icons/call-video.svg'
          : 'assets/icons/call-audio.svg';
      final label = m.body.replaceFirst(RegExp(r'^(📞|📹)\s*'), '');
      return _side(
        m,
        mine,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: context.palette.bgSurface.withValues(alpha: 0.65),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SvgPicture.asset(
                icon,
                height: 15,
                colorFilter: ColorFilter.mode(accent, BlendMode.srcIn),
              ),
              const SizedBox(width: 7),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: missed ? accent : context.palette.textMuted,
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (m.attachment != null) {
      final att = m.attachment!;
      // Voice memos read as a chat bubble (same background + tail as text),
      // with the player inside; images keep their edge-to-edge media tile.
      if (att.isAudio) return _audioBubble(m, mine, position, marker, att);
      return _side(
        m,
        mine,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: _MediaBubble(
            msg: m,
            isMe: mine,
            marker: marker,
            captionHighlights: searchMatchRanges(m.body, _searchQueryFor(m)),
            captionHighlightStyle: _searchMarkFor(m),
            onOpen: () => widget.onOpenAttachment?.call(att),
            replyBanner: m.replyTo == null
                ? null
                : _replyQuoteBanner(m, onUserBubble: mine),
          ),
        ),
      );
    }
    // Cap the bubble so there's always a gutter on the opposite side, like
    // iMessage/Telegram. A fixed 480 never bites on a phone, so fall back to a
    // fraction of the viewport; the 480 ceiling keeps desktop bubbles sane.
    final viewportFraction = MediaQuery.sizeOf(context).width * 0.78;
    final maxBubbleWidth = viewportFraction < 480 ? viewportFraction : 480.0;
    final showSenderLabel = !mine && widget.room.members.length >= 3;
    // iMessage-style "jumbomoji": a message of just 1–3 emoji renders large and
    // bubble-less, with a single emoji biggest and shrinking toward three. 4+
    // emoji fall through to a normal text bubble. Sizes are starting points to
    // tune on-device against iMessage.
    // A reply keeps its quote banner, so it always needs a real bubble — skip
    // the bubble-less jumbomoji treatment when replying.
    final emojiCount = _emojiOnlyCount(m.body);
    if (m.replyTo == null && emojiCount >= 1 && emojiCount <= 3) {
      final emojiSize = switch (emojiCount) {
        1 => 64.0,
        2 => 52.0,
        _ => 44.0,
      };
      Widget jumbo = Text(
        m.body.trim(),
        style: TextStyle(fontSize: emojiSize, height: 1.1),
      );
      final key = m.clientMsgId ?? m.id;
      final burst = _loveTapBursts[key];
      if (burst != null) {
        jumbo = ReactionBurst(
          key: ValueKey('love-tap-burst-${burst.id}'),
          emoji: burst.emoji,
          big: true,
          // The row already pops in; the hearts are the extra.
          popChild: false,
          onDone: () => _endBurst(_loveTapBursts, key, burst),
          child: jumbo,
        );
      }
      return _side(
        m,
        mine,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: jumbo,
        ),
      );
    }
    final bubbleColor = mine
        ? context.palette.bubbleUserBg
        : context.palette.bubblePartnerBg;
    // No outline on mine; a faint edge on the partner's pale bubble (#87).
    final bubbleBorder = mine ? null : context.palette.bubblePartnerEdge;
    return _side(
      m,
      mine,
      child: Column(
        crossAxisAlignment: mine
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: [
          if (showSenderLabel)
            Padding(
              padding: const EdgeInsets.only(left: 14, top: 4),
              child: Text(
                m.from,
                key: Key('sender-label-${m.id}'),
                style: TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontSize: 10,
                  letterSpacing: 1.0,
                  color: _senderColor(m.from),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          Container(
            constraints: BoxConstraints(maxWidth: maxBubbleWidth),
            child: CustomPaint(
              key: Key('bubble-bg-${m.clientMsgId ?? m.id}'),
              painter: BubbleBackground(
                color: bubbleColor,
                border: bubbleBorder,
                mine: mine,
                tail: position.hasTail,
                radius: BubbleBackground.cornersFor(position, mine: mine),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                child: m.replyTo == null
                    ? _bubbleBody(m, mine, marker)
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _replyQuoteBanner(m, onUserBubble: mine),
                          _bubbleBody(m, mine, marker),
                        ],
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// A voice memo rendered inside a chat bubble — same [BubbleBackground]
  /// (colour, edge, run shape and tail) as a text message, with the audio player on
  /// top and the timestamp + status marker tucked bottom-right.
  Widget _audioBubble(
    Msg m,
    bool mine,
    RunPosition position,
    _Marker? marker,
    AttachmentDescriptor att,
  ) {
    final showSenderLabel = !mine && widget.room.members.length >= 3;
    final bubbleColor = mine
        ? context.palette.bubbleUserBg
        : context.palette.bubblePartnerBg;
    final meta = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          clockTime(m.ts.toLocal(), use24h: _use24h),
          style: TextStyle(
            fontSize: 10,
            color: mine
                ? context.palette.bubbleUserText.withValues(alpha: 0.55)
                : context.palette.textMuted,
          ),
        ),
        if (marker != null) ...[
          const SizedBox(width: 4),
          _markerWidget(marker),
        ],
      ],
    );
    return _side(
      m,
      mine,
      child: Column(
        crossAxisAlignment: mine
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: [
          if (showSenderLabel)
            Padding(
              padding: const EdgeInsets.only(left: 14, top: 4),
              child: Text(
                m.from,
                key: Key('sender-label-${m.id}'),
                style: TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontSize: 10,
                  letterSpacing: 1.0,
                  color: _senderColor(m.from),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          CustomPaint(
            key: Key('bubble-bg-${m.clientMsgId ?? m.id}'),
            painter: BubbleBackground(
              color: bubbleColor,
              border: mine ? null : context.palette.bubblePartnerEdge,
              mine: mine,
              tail: position.hasTail,
              radius: BubbleBackground.cornersFor(position, mine: mine),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 4, 10, 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (m.replyTo != null)
                    _replyQuoteBanner(m, onUserBubble: mine),
                  AudioBubble(
                    descriptor: att,
                    isMe: mine,
                    controller: ref.read(voicePlaybackControllerProvider),
                    conn: ref.read(liveConnectionProvider).asData?.value,
                  ),
                  meta,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Widget _bubbleBody(Msg m, bool mine, _Marker? marker) {
    final textColor = mine
        ? context.palette.bubbleUserText
        : context.palette.textPrimary;
    final highlightQuery = _searchQueryFor(m);
    final text = _MessageBody(
      body: m.body,
      baseStyle: TextStyle(color: textColor, fontSize: _bodyFontSize),
      linkStyle: TextStyle(
        color: textColor,
        fontSize: _bodyFontSize,
        decoration: TextDecoration.underline,
        decorationColor: textColor.withValues(alpha: 0.6),
      ),
      onOpenUrl: _openUrl,
      highlightQuery: highlightQuery,
      highlightStyle: highlightQuery.isEmpty ? null : _searchMarkFor(m),
    );
    // Every bubble carries an hh:mm timestamp bottom-right; my bubbles add the
    // sent/sending marker just to the right of the time. An edited message gets
    // a quiet "edited" tag just before the time (both sides see it).
    final metaColor = mine
        ? context.palette.bubbleUserText.withValues(alpha: 0.55)
        : context.palette.textMuted;
    final meta = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (m.edited) ...[
          Text(
            'edited',
            style: TextStyle(
              fontSize: 10,
              fontStyle: FontStyle.italic,
              color: metaColor,
            ),
          ),
          const SizedBox(width: 4),
        ],
        Text(
          clockTime(m.ts.toLocal(), use24h: _use24h),
          style: TextStyle(fontSize: 10, color: metaColor),
        ),
        if (marker != null) ...[
          const SizedBox(width: 4),
          _markerWidget(marker),
        ],
      ],
    );

    final preview = m.linkPreview;
    if (preview != null && preview.hasContent) {
      // Text, then the link-preview card, then the meta tucked bottom-right.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (m.body.trim().isNotEmpty) text,
          if (m.body.trim().isNotEmpty) const SizedBox(height: 8),
          _LinkPreviewCard(
            preview: preview,
            onOpen: () => _openUrl(preview.url),
          ),
          const SizedBox(height: 4),
          Align(alignment: Alignment.centerRight, child: meta),
        ],
      );
    }

    // Let the meta flow right after the text: it tucks onto the same line for
    // short messages and drops to the bottom-right for ones that wrap — no
    // fixed gutter carving an empty column down the side.
    return Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.end,
      spacing: 6,
      runSpacing: 2,
      children: [text, meta],
    );
  }

  /// The separator at the start of a day: the day and its first message's
  /// time on one line ("Today 6:12 PM").
  Widget _daySeparator(DateTime first) => ChatSeparator(
    _separatorLabel(first),
    key: ValueKey('day-${dateOnly(first).toIso8601String()}'),
  );

  /// A channel change as a centred line. A failed own send is tap-to-retry.
  Widget _channelLine(Msg m) {
    final update = m.channelUpdate!;
    final who = m.from == widget.selfUsername
        ? 'You'
        : displayNameFor(ref.read(profileStoreProvider), m.from);
    final clientMsgId = m.clientMsgId;
    final failed = m.sendStatus == SendStatus.failed && clientMsgId != null;
    return ChannelLineView(
      key: Key('channel-line-${clientMsgId ?? m.id}'),
      text: channelLineText(update, who: who),
      failed: failed,
      onRetry: failed && widget.onRetry != null
          ? () => widget.onRetry!(clientMsgId)
          : null,
    );
  }

  /// The header after an hour or more of silence, worded like the day
  /// separator ("Today 8:05 PM") so the two read as one system.
  Widget _gapHeader(DateTime t) => ChatSeparator(
    _separatorLabel(t),
    key: ValueKey('gap-${t.toIso8601String()}'),
  );

  /// Group messages by day and insert separators for date changes and for
  /// gaps of >= 1 hour within a day, marking each bubble's place in its run
  /// (#84). A run breaks at a separator, a sender change and a call-log row.
  static List<_Item> _itemize(List<Msg> sorted) {
    const gapThreshold = Duration(hours: 1);
    // First pass: the separator (if any) above each message.
    final headers = <_Item?>[];
    DateTime? prevLocal;
    for (final m in sorted) {
      final local = m.ts.toLocal();
      if (prevLocal == null || dateOnly(local) != dateOnly(prevLocal)) {
        headers.add(_DayItem(local));
      } else if (local.difference(prevLocal) >= gapThreshold) {
        headers.add(_GapItem(local));
      } else {
        headers.add(null);
      }
      prevLocal = local;
    }
    bool breaksBefore(int i) =>
        i == 0 ||
        headers[i] != null ||
        sorted[i].from != sorted[i - 1].from ||
        sorted[i].isTimelineEvent ||
        sorted[i - 1].isTimelineEvent;
    final out = <_Item>[];
    for (var i = 0; i < sorted.length; i++) {
      final header = headers[i];
      if (header != null) out.add(header);
      if (sorted[i].channelUpdate != null) {
        out.add(_ChannelLineItem(sorted[i]));
        continue;
      }
      out.add(
        _BubbleItem(
          sorted[i],
          position: RunPosition.of(
            starts: breaksBefore(i),
            ends: i == sorted.length - 1 || breaksBefore(i + 1),
          ),
          afterSeparator: header != null,
        ),
      );
    }
    return out;
  }

  /// Build the status model over the runs [_itemize] marked (#84), so status
  /// and bubble shape agree on where a run ends. Each run of mine gets one
  /// marker, on its last non-failed message and showing that message's own
  /// status (#86): a clock while it sends, a heart once sent, a double heart
  /// once read. A run with a failed send or one in [stuck] also gets a
  /// collapsed caption keyed to its last failed message (else its last stuck
  /// one), so one tap retries every failure. A failure is never hidden: failed
  /// messages carry no in-bubble marker and always surface the caption. A
  /// stuck send keeps its clock (it is still queued and may yet go).
  ///
  /// Positions are recomputed from the store on every build and rows are
  /// keyed by `clientMsgId ?? id`, so the marker stays on the same bubble when
  /// its optimistic row reconciles to the server id.
  static _StatusModel _statusModel(
    List<_Item> chronological,
    String me,
    Set<String> stuck,
  ) {
    final inBubble = <String, _Marker>{};
    final issueRun = <String, _RunIssue>{};
    var failedIds = <String>[];
    String? lastFailedId;
    String? lastStuckId;
    // The run's latest non-failed message so far, and its marker.
    (String, _Marker)? latest;
    for (final item in chronological) {
      // A run is one sender's, so my runs never interleave with the partner's.
      if (item is! _BubbleItem || item.msg.from != me) continue;
      if (item.position.startsRun) {
        failedIds = <String>[];
        lastFailedId = lastStuckId = null;
        latest = null;
      }
      final m = item.msg;
      final key = m.clientMsgId ?? m.id;
      switch (m.sendStatus) {
        case SendStatus.failed:
          failedIds.add(key);
          lastFailedId = m.id;
        case SendStatus.sending:
          latest = (m.id, _Marker.sending);
          if (stuck.contains(key)) lastStuckId = m.id;
        case SendStatus.sent:
          latest = (m.id, _Marker.sent);
        case SendStatus.read:
          latest = (m.id, _Marker.read);
      }
      if (!item.position.endsRun) continue;
      if (latest case (final id, final mark)) inBubble[id] = mark;
      final anchor = lastFailedId ?? lastStuckId;
      if (anchor != null) issueRun[anchor] = _RunIssue(failedIds);
    }
    return _StatusModel(inBubble, issueRun);
  }

  /// Keep [_stuck] in step with my in-flight sends: start a [stuckSendAfter]
  /// timer the first time a send is seen sending, and forget sends that have
  /// left the sending state (echoed, failed, or cancelled). Cheap bookkeeping,
  /// so it runs on each build rather than hooking every store mutation.
  void _trackSendingAge(List<Msg> sorted, String me) {
    final sending = <String>{
      for (final m in sorted)
        if (m.from == me && m.sendStatus == SendStatus.sending)
          m.clientMsgId ?? m.id,
    };
    _stuck.retainWhere(sending.contains);
    _stuckTimers.removeWhere((key, timer) {
      if (sending.contains(key)) return false;
      timer.cancel();
      return true;
    });
    for (final key in sending) {
      if (_stuck.contains(key) || _stuckTimers.containsKey(key)) continue;
      _stuckTimers[key] = Timer(stuckSendAfter, () {
        if (!mounted) return;
        setState(() {
          _stuckTimers.remove(key);
          _stuck.add(key);
        });
      });
    }
  }

  /// "Today 6:12 PM", "Yesterday 21:41", "Oct 3 9:41 PM": [dayLabel] and the
  /// clock time in the device's format (#85, #89).
  String _separatorLabel(DateTime t) =>
      '${dayLabel(t, now: DateTime.now())} ${clockTime(t, use24h: _use24h)}';

  /// The device's 12/24-hour choice, which every clock time on this page
  /// (bubble stamps, separators, the long-press header) follows (#85).
  bool get _use24h => MediaQuery.alwaysUse24HourFormatOf(context);

  /// Absolute date + time for the long-press menu header, e.g.
  /// "Saturday, Jun 13, 2026 at 3:42 PM". The in-bubble stamp is the time only.
  static String _formatFull(DateTime t, {required bool use24h}) =>
      '${weekdayName(t.weekday)}, ${monthName(t.month)} ${t.day}, '
      '${t.year} at ${clockTime(t, use24h: use24h)}';

  /// Base body text size for message bubbles and the composer. iMessage body
  /// text is ~17pt; matching it also nudges inline emoji up a touch.
  static const double _bodyFontSize = 17;

  /// Number of visual emoji in [text] when it is emoji-only (whitespace
  /// allowed), else 0. Counts grapheme clusters, not runes, so a ZWJ family,
  /// flag, or skin-tone-modified emoji counts as one — matching what the eye
  /// sees. iMessage only enlarges 1–3 emoji; the caller uses this both to gate
  /// the jumbo treatment and to size it by count.
  static int _emojiOnlyCount(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return 0;
    for (final r in trimmed.runes) {
      final ws = r == 0x20 || r == 0x0A || r == 0x09;
      if (!_runeIsEmoji(r) && !ws) return 0;
    }
    var count = 0;
    for (final g in trimmed.characters) {
      if (g.trim().isEmpty) continue;
      count++;
    }
    return count;
  }

  /// Frosted, darkened band behind the status bar + app-bar pills. Messages
  /// scroll under it and blur/darken so the OS clock/battery and the room title
  /// stay legible, Telegram-style. Drawn over the message list; pointer-through.
  ///
  /// Perf: a single `BackdropFilter` (not three stacked) — backdrop blur is a
  /// costly GPU pass on iOS, so one is plenty; the darker gradient carries the
  /// fade so the blur's lower edge isn't a hard line. Wrapped in a
  /// `RepaintBoundary` so an unrelated repaint elsewhere on the screen (the
  /// composer's blinking cursor, the typing dots) can't force the blur to
  /// re-composite every frame.
  Widget _topScrim(BuildContext context) {
    // Extend ~28px past the toolbar so the frost + darkening clear the bottom
    // of the title/action pills and fade out a few px below them, rather than
    // fading out right at the pills.
    final h = MediaQuery.of(context).padding.top + kToolbarHeight + 28;
    return Positioned(
      key: const Key('top-scrim'),
      top: 0,
      left: 0,
      right: 0,
      height: h,
      child: IgnorePointer(
        child: RepaintBoundary(
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Blur the top portion; the gradient below covers the blur's
              // bottom edge so there's no visible seam.
              _blurBand(top: 0, height: h * 0.82, sigma: 12),
              // Light darkening gradient (0x66 ≈ 40%) that holds through the
              // pills then fades out just below them — enough to keep the
              // clock/title legible over the wallpaper without reading heavy.
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Color(0x66000000),
                      Color(0x66000000),
                      Color(0x00000000),
                    ],
                    stops: [0.0, 0.5, 1.0],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The frosted slice of the top scrim. Reuses the composer's saturation
  /// matrix so the glass material reads consistently across the screen.
  Widget _blurBand({
    required double top,
    required double height,
    required double sigma,
  }) {
    return Positioned(
      top: top,
      left: 0,
      right: 0,
      height: height,
      child: ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.compose(
            outer: const ColorFilter.matrix(_glassSaturation),
            inner: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          ),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  Widget _composer(List<StagedAttachment> staged) {
    final shortcuts = <ShortcutActivator, Intent>{
      const SingleActivator(LogicalKeyboardKey.enter, meta: true):
          const _SendIntent(),
      const SingleActivator(LogicalKeyboardKey.enter, control: true):
          const _SendIntent(),
    };
    // Floating frosted pill — no full-width slab. The message list scrolls
    // straight up behind the composer with wallpaper showing through the
    // gutters; the glass lives in the pill itself (and the idle mic), so it
    // reads as a translucent chip hovering over the chat, Telegram-style.
    //
    // No tap-to-dismiss TapRegion wraps this: it fired on the pointer-down
    // that begins a scroll, snapping the keyboard shut the instant you touched
    // the list. Tap-to-dismiss now lives on the message list as a GestureDetector
    // onTap, which loses the gesture arena to a scroll drag — so you can scroll
    // history with the keyboard up.
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_editingId != null) _editBanner(),
            if (_replyDraft != null) _replyBanner(),
            if (staged.isNotEmpty) _stagingTray(staged),
            // Scope recorder-driven rebuilds (timer + live waveform fire
            // ~15×/sec) to the composer only, so the message list isn't
            // re-sorted/re-itemized on every tick while recording.
            ListenableBuilder(
              listenable: _recorder,
              builder: (context, _) => Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  // The pill: one rounded glass surface holding the attach
                  // action (inside-left, bottom-pinned) and the text field.
                  // Bottom alignment keeps the attach glyph on the last line as
                  // the field grows, instead of drifting to the vertical center.
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(22),
                      child: BackdropFilter(
                        // Apple-style material: blur the messages behind, then
                        // lift their saturation back up (ColorFilter implements
                        // ImageFilter, so compose() chains it over the blur) so
                        // the glass stays luminous instead of going muddy.
                        filter: ImageFilter.compose(
                          outer: const ColorFilter.matrix(_glassSaturation),
                          inner: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                        ),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: context.palette.bgSurface.withValues(
                              alpha: 0.55,
                            ),
                            borderRadius: BorderRadius.circular(22),
                            // Hairline all the way around so the glass edge
                            // reads crisply against messages passing behind it.
                            border: Border.all(
                              color: context.palette.textPrimary.withValues(
                                alpha: 0.10,
                              ),
                              width: 0.5,
                            ),
                          ),
                          // Recording keeps the pill in place — only its
                          // content swaps to the live waveform strip.
                          child:
                              _recorder.state == RecorderState.recording ||
                                  _recorder.state == RecorderState.locked
                              ? _recordingStrip()
                              : Row(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    if (widget.onPickMedia != null)
                                      IconButton(
                                        key: const Key('composer-attach'),
                                        onPressed: _pickMedia,
                                        icon: Icon(
                                          Icons.attach_file,
                                          color: context.palette.textMuted,
                                          size: 22,
                                        ),
                                        tooltip: 'Attach a photo or video',
                                      ),
                                    Expanded(
                                      child: Shortcuts(
                                        shortcuts: shortcuts,
                                        child: Actions(
                                          actions: {
                                            _SendIntent:
                                                CallbackAction<_SendIntent>(
                                                  onInvoke: (_) {
                                                    _submitFromIntent();
                                                    return null;
                                                  },
                                                ),
                                          },
                                          child: TextField(
                                            key: const Key('composer'),
                                            controller: _controller,
                                            focusNode: _composerFocus,
                                            onChanged: _onComposerChanged,
                                            // Match the bubble body (~17pt) so
                                            // what you type is the size it sends
                                            // at.
                                            style: TextStyle(
                                              fontSize: _bodyFontSize,
                                              color:
                                                  context.palette.textPrimary,
                                            ),
                                            minLines: 1,
                                            maxLines: 10,
                                            keyboardType:
                                                TextInputType.multiline,
                                            textInputAction:
                                                TextInputAction.newline,
                                            // Match iMessage/Telegram: capitalize
                                            // the first letter of each sentence.
                                            textCapitalization:
                                                TextCapitalization.sentences,
                                            decoration: InputDecoration(
                                              isDense: true,
                                              hintText: 'Message',
                                              hintStyle: TextStyle(
                                                color:
                                                    context.palette.textMuted,
                                              ),
                                              border: InputBorder.none,
                                              // Lead padding only when the attach
                                              // button isn't there to provide it.
                                              contentPadding:
                                                  EdgeInsets.fromLTRB(
                                                    widget.onPickMedia != null
                                                        ? 0
                                                        : 16,
                                                    11,
                                                    16,
                                                    11,
                                                  ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    _loveTapSlot(staged),
                                  ],
                                ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _trailingButton(staged),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The love-tap heart at the pill's trailing edge (#76), shown only while
  /// there's nothing to send: no text, no staged media, not editing. Listens to
  /// the controller itself so typing rebuilds just this slot.
  Widget _loveTapSlot(List<StagedAttachment> staged) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _controller,
      builder: (context, value, _) {
        final idle =
            value.text.trim().isEmpty && staged.isEmpty && _editingId == null;
        if (!idle) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(right: 2),
          child: LoveTapButton(onTap: _sendLoveTap),
        );
      },
    );
  }

  /// Single trailing control that morphs between an idle mic affordance and
  /// the active send button, Telegram-style. A cross-fade (not a scale) keeps
  /// whichever child is showing at full layout size, so it stays tappable the
  /// frame it appears.
  Widget _trailingButton(List<StagedAttachment> staged) {
    // Locked (hands-free) recording: the trailing becomes a voice send. While a
    // press-and-hold is still in flight we leave the normal mic path untouched
    // so the active gesture isn't torn out from under the finger.
    if (_recorder.state == RecorderState.locked) return _voiceSendButton();
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _controller,
      builder: (context, value, _) {
        final hasContent = value.text.trim().isNotEmpty || staged.isNotEmpty;
        return AnimatedSwitcher(
          duration: const Duration(milliseconds: 160),
          child: hasContent ? _sendButton() : _micButton(),
        );
      },
    );
  }

  /// The in-pill recording strip (red dot + timer + live waveform), shown while
  /// the composer is capturing a voice memo. The chat bar stays put.
  Widget _recordingStrip() {
    return RecordingStrip(
      elapsed: _recorder.elapsed,
      locked: _recorder.state == RecorderState.locked,
      cancelArmed: _cancelArmed,
      waveform: downsampleWaveform(_recorder.recentAmplitudes(), buckets: 28),
      barColor: context.palette.textPrimary,
      hintColor: context.palette.textMuted,
      onTrash: () => _recorder.cancel(),
    );
  }

  /// Filled circular send for a locked voice recording: stop + fan out.
  Widget _voiceSendButton() {
    return Material(
      key: const Key('recording-send'),
      color: context.palette.accentUser,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () async {
          final rec = await _recorder.stop();
          if (rec != null) await _sendVoiceMemo(rec);
        },
        child: const SizedBox(
          width: 44,
          height: 44,
          child: Icon(Icons.arrow_upward, color: Colors.white, size: 22),
        ),
      ),
    );
  }

  /// Filled circular send.
  Widget _sendButton() {
    return Material(
      key: const Key('composer-send'),
      color: context.palette.accentUser,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => _handleSubmit(_controller.text),
        child: const SizedBox(
          width: 44,
          height: 44,
          child: Icon(Icons.arrow_upward, color: Colors.white, size: 22),
        ),
      ),
    );
  }

  /// Idle-state mic affordance. Press-and-hold to record a voice memo,
  /// Telegram-style: slide left past the threshold to cancel, slide up to lock
  /// for hands-free recording, release to stop + send. When [onSendVoice] is
  /// null the gesture is disabled and a tap just signals it's unavailable.
  Widget _micButton() {
    final enabled = widget.onSendVoice != null;
    return GestureDetector(
      key: const Key('composer-mic'),
      // Opaque so the whole 44×44 circle reliably receives tap + long-press,
      // not just the painted glyph.
      behavior: HitTestBehavior.opaque,
      // Tap = hands-free recording (WhatsApp / new-Telegram): start, then lock
      // so the overlay shows stop/send/trash without holding. Press-and-hold
      // (below) remains the release-to-send gesture.
      onTap: enabled
          ? () async {
              if (await _recorder.start()) {
                _recorder.lock();
              } else if (mounted) {
                _showMicPermissionDenied();
              }
            }
          : () => ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Voice messages are coming soon'),
                duration: Duration(seconds: 2),
              ),
            ),
      onLongPressStart: enabled
          ? (_) async {
              _cancelArmed = false;
              _startFuture = _recorder.start();
              if (!await _startFuture! && mounted) {
                _showMicPermissionDenied();
              }
            }
          : null,
      onLongPressMoveUpdate: enabled
          ? (d) {
              final dx = d.offsetFromOrigin.dx;
              final dy = d.offsetFromOrigin.dy;
              if (dy < -80) _recorder.lock();
              if (_cancelArmed != (dx < -80)) {
                setState(() => _cancelArmed = dx < -80);
              }
            }
          : null,
      onLongPressEnd: enabled
          ? (_) async {
              // A quick tap-and-release can fire before the async start() has
              // flipped state to recording; await it first so stop() doesn't
              // no-op and silently drop (and orphan) the capture.
              await _startFuture;
              // Locked recording is finished via the overlay's stop/send
              // buttons, not the release of this press.
              if (_recorder.state == RecorderState.locked) return;
              if (_cancelArmed) {
                await _recorder.cancel();
              } else {
                final rec = await _recorder.stop();
                if (rec != null) await _sendVoiceMemo(rec);
              }
            }
          : null,
      child: _micGlassCircle(),
    );
  }

  /// Surface a denied/undetermined mic permission instead of failing silently
  /// (the recorder just stays idle, which otherwise reads as a dead button).
  void _showMicPermissionDenied() {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          'Microphone access is off — turn it on in Settings to send voice '
          'messages.',
        ),
        duration: Duration(seconds: 3),
      ),
    );
  }

  /// The frosted glass circle visual (matching the composer pill) used as the
  /// mic affordance.
  Widget _micGlassCircle() {
    return ClipOval(
      child: BackdropFilter(
        filter: ImageFilter.compose(
          outer: const ColorFilter.matrix(_glassSaturation),
          inner: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        ),
        child: Material(
          color: context.palette.bgSurface.withValues(alpha: 0.55),
          shape: const CircleBorder(
            side: BorderSide(color: Color(0x1AFFFFFF), width: 0.5),
          ),
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(Icons.mic, color: context.palette.textMuted, size: 24),
          ),
        ),
      ),
    );
  }

  /// Horizontal strip of staged media above the composer. Each chip shows a
  /// preview (image bytes, or a play badge for video) with a remove button.
  /// The "Editing message" banner shown above the composer while in edit mode:
  /// a pencil, the original text (one line), and an ✕ to cancel back to normal
  /// compose.
  Widget _editBanner() {
    final palette = context.palette;
    return Container(
      key: const Key('edit-banner'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: palette.bgSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border(left: BorderSide(color: palette.accentUser, width: 3)),
      ),
      child: Row(
        children: [
          Icon(Icons.edit_outlined, size: 18, color: palette.accentUser),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Editing message',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: palette.accentUser,
                  ),
                ),
                Text(
                  _editingOriginal,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: palette.textMuted),
                ),
              ],
            ),
          ),
          IconButton(
            key: const Key('edit-cancel'),
            icon: const Icon(Icons.close, size: 20),
            color: palette.textMuted,
            visualDensity: VisualDensity.compact,
            onPressed: _cancelEdit,
            tooltip: 'Cancel edit',
          ),
        ],
      ),
    );
  }

  Widget _replyBanner() {
    final palette = context.palette;
    final r = _replyDraft!;
    return Container(
      key: const Key('reply-banner'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: palette.bgSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border(left: BorderSide(color: palette.accentSage, width: 3)),
      ),
      child: Row(
        children: [
          Icon(Icons.reply, size: 18, color: palette.accentSage),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Replying to ${_replyAuthorLabel(r.author)}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: palette.accentSage,
                  ),
                ),
                Text(
                  _replyPreviewText(r),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: palette.textMuted),
                ),
              ],
            ),
          ),
          IconButton(
            key: const Key('reply-cancel'),
            icon: const Icon(Icons.close, size: 20),
            color: palette.textMuted,
            visualDensity: VisualDensity.compact,
            onPressed: _cancelReply,
            tooltip: 'Cancel reply',
          ),
        ],
      ),
    );
  }

  Widget _stagingTray(List<StagedAttachment> staged) {
    return Container(
      key: const Key('staging-tray'),
      height: 76,
      margin: const EdgeInsets.only(bottom: 8),
      alignment: Alignment.centerLeft,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: staged.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (_, i) =>
            _StagedChip(item: staged[i], onRemove: () => _removeStaged(i)),
      ),
    );
  }
}

/// A tappable link-preview card under a message: optional banner image, then
/// site name, title, and a short description — Telegram-style, with a sage
/// accent bar down the left. All data is embedded in the message (see
/// [LinkPreview]); tapping opens the URL in the browser.
class _LinkPreviewCard extends StatefulWidget {
  const _LinkPreviewCard({required this.preview, required this.onOpen});
  final LinkPreview preview;
  final VoidCallback onOpen;

  @override
  State<_LinkPreviewCard> createState() => _LinkPreviewCardState();
}

class _LinkPreviewCardState extends State<_LinkPreviewCard> {
  // Decode the embedded image once and hold the same bytes instance: decoding
  // in build would hand Image.memory a fresh Uint8List each frame, missing the
  // image cache and re-decoding on every scroll tick (a visible flash).
  Uint8List? _imageBytes;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(covariant _LinkPreviewCard old) {
    super.didUpdateWidget(old);
    if (old.preview.imageB64 != widget.preview.imageB64) _decode();
  }

  void _decode() {
    final b64 = widget.preview.imageB64;
    _imageBytes = (b64 == null || b64.isEmpty) ? null : base64.decode(b64);
  }

  @override
  Widget build(BuildContext context) {
    final preview = widget.preview;
    final bytes = _imageBytes;
    return GestureDetector(
      onTap: widget.onOpen,
      child: Container(
        key: const Key('link-preview-card'),
        constraints: const BoxConstraints(maxWidth: 300),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: context.palette.bgSurfaceAlt.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(10),
          border: Border(
            left: BorderSide(color: context.palette.accentSage, width: 3),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (bytes != null)
              LayoutBuilder(
                builder: (context, constraints) {
                  // Show the whole image at its real aspect ratio (Telegram-
                  // style dynamic height) instead of cropping to a fixed band.
                  // Clamp only the extremes so a very tall image can't make a
                  // giant card.
                  final w = constraints.maxWidth.isFinite
                      ? constraints.maxWidth
                      : 300.0;
                  final iw = preview.imageWidth, ih = preview.imageHeight;
                  final aspect = (iw != null && ih != null && iw > 0 && ih > 0)
                      ? iw / ih
                      : 1.91; // OG default banner ratio
                  final h = (w / aspect).clamp(120.0, 360.0);
                  return Image.memory(
                    bytes,
                    width: w,
                    height: h,
                    fit: BoxFit.cover,
                    filterQuality: FilterQuality.medium,
                    gaplessPlayback: true,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  );
                },
              ),
            Padding(
              padding: const EdgeInsets.all(10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (preview.siteName != null && preview.siteName!.isNotEmpty)
                    Text(
                      preview.siteName!.toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        letterSpacing: 0.8,
                        fontWeight: FontWeight.w600,
                        color: context.palette.accentSage,
                      ),
                    ),
                  if (preview.title != null && preview.title!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        preview.title!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: context.palette.textPrimary,
                        ),
                      ),
                    ),
                  if (preview.description != null &&
                      preview.description!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        preview.description!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: context.palette.textMuted,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-screen overlay holding the floating quick-reaction bar. A transparent
/// layer behind it dismisses on tap-outside; the bar scales + fades in from the
/// anchored bubble, Telegram style.
class _ReactionBarOverlay extends StatefulWidget {
  const _ReactionBarOverlay({
    required this.anchor,
    required this.timestamp,
    required this.selected,
    required this.showReactions,
    required this.onPick,
    required this.onMore,
    required this.onReply,
    required this.onCopy,
    required this.onEdit,
    required this.onDelete,
    required this.deleteLabel,
    required this.onDeleteForMe,
    required this.onSaveMedia,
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
  final VoidCallback onDismiss;

  @override
  State<_ReactionBarOverlay> createState() => _ReactionBarOverlayState();
}

class _ReactionBarOverlayState extends State<_ReactionBarOverlay>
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
            for (final e in _quickReactions) _emojiButton(e),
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
                label: 'Save to Photos',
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

/// A single staged-media chip in the composer tray: a square preview with a
/// remove (×) button. Images render their bytes inline; videos extract a poster
/// frame (async) and overlay a play badge, falling back to a neutral fill while
/// the frame is being decoded.
class _StagedChip extends StatefulWidget {
  const _StagedChip({required this.item, required this.onRemove});
  final StagedAttachment item;
  final VoidCallback onRemove;

  @override
  State<_StagedChip> createState() => _StagedChipState();
}

class _StagedChipState extends State<_StagedChip> {
  Future<Uint8List?>? _poster;

  @override
  void initState() {
    super.initState();
    final path = widget.item.videoPath;
    if (widget.item.isVideo && path != null) {
      _poster = _buildPoster(path);
    }
  }

  Future<Uint8List?> _buildPoster(String path) async {
    try {
      return (await buildVideoThumbnail(path)).jpeg;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 64,
      height: 64,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(width: 64, height: 64, child: _preview()),
          ),
          Positioned(
            top: -6,
            right: -6,
            child: GestureDetector(
              onTap: widget.onRemove,
              child: Container(
                decoration: const BoxDecoration(
                  color: Color(0xCC140C12),
                  shape: BoxShape.circle,
                ),
                padding: const EdgeInsets.all(2),
                child: const Icon(Icons.close, size: 16, color: Colors.white),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _preview() {
    if (!widget.item.isVideo) {
      // Decode at tile resolution, not full-res: the chip is 64pt (~192px on a
      // 3× screen), so cap the decoded bitmap at 256px. Without this a multi-
      // pick of large photos decodes each one to a full-resolution RGBA bitmap
      // (tens of MB apiece) just to paint a thumbnail — a real jetsam path on a
      // 3 GB iPhone. The raw bytes still ride on the item for send/encrypt.
      return Image.memory(
        widget.item.bytes,
        fit: BoxFit.cover,
        cacheWidth: 256,
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        FutureBuilder<Uint8List?>(
          future: _poster,
          builder: (_, snap) => snap.data != null
              ? Image.memory(snap.data!, fit: BoxFit.cover, cacheWidth: 256)
              : Container(color: context.palette.bgSurfaceAlt),
        ),
        const Center(child: _PlayBadge(size: 26)),
      ],
    );
  }
}

class _MediaBubble extends StatelessWidget {
  const _MediaBubble({
    required this.msg,
    required this.isMe,
    required this.marker,
    required this.onOpen,
    this.replyBanner,
    this.captionHighlights = const [],
    this.captionHighlightStyle,
  });
  final Msg msg;
  final bool isMe;
  final _Marker? marker;
  final VoidCallback onOpen;

  /// In-chat search matches in the caption (#96): media match on their caption
  /// only. Drawn with [captionHighlightStyle] over the caption's style.
  final List<TextRange> captionHighlights;
  final TextStyle? captionHighlightStyle;

  /// Telegram-style reply quote, rendered above the media tile inside the same
  /// bubble. Null when this media isn't a reply.
  final Widget? replyBanner;

  @override
  Widget build(BuildContext context) {
    final d = msg.attachment!;
    final aspect = (d.width > 0 && d.height > 0) ? d.width / d.height : 4 / 3;
    final sending = msg.sendStatus == SendStatus.sending;
    return GestureDetector(
      onTap: onOpen,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 240),
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: isMe
              ? context.palette.bubbleUserBg
              : context.palette.bubblePartnerBg,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (replyBanner != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(2, 1, 2, 5),
                child: replyBanner,
              ),
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: AspectRatio(
                aspectRatio: aspect.clamp(0.6, 1.9),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // Video keeps its poster thumb; a photo loads the full
                    // decrypted image (thumb shown until it arrives) so the
                    // tile is sharp rather than an upscaled thumbnail.
                    d.isVideo
                        ? _ThumbImage(thumbB64: d.thumbB64)
                        : _MediaImage(descriptor: d),
                    if (d.isVideo) const Center(child: _PlayBadge()),
                    if (sending)
                      Container(
                        color: const Color(0x57F4EBEC),
                        child: const Center(
                          child: SizedBox(
                            width: 30,
                            height: 30,
                            child: CircularProgressIndicator(strokeWidth: 3),
                          ),
                        ),
                      ),
                    // Time + read marker, on a scrim over the image bottom-right
                    // (the spinner already conveys the in-flight state).
                    if (!sending)
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: _MediaMeta(
                          time: clockTime(
                            msg.ts.toLocal(),
                            use24h: MediaQuery.alwaysUse24HourFormatOf(context),
                          ),
                          marker: marker,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            // Caption (the message sent with the media) renders under the tile,
            // keeping the photo + words in one bubble.
            if (msg.body.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 6, 4, 2),
                child: Text.rich(
                  TextSpan(
                    children: [
                      for (final piece in splitByRanges(
                        msg.body,
                        0,
                        captionHighlights,
                      ))
                        TextSpan(
                          text: piece.text,
                          style: piece.marked ? captionHighlightStyle : null,
                        ),
                    ],
                  ),
                  style: TextStyle(
                    color: isMe
                        ? context.palette.bubbleUserText
                        : context.palette.textPrimary,
                    fontSize: 15,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// A small time + read-marker chip on a dark scrim, sat over a media tile's
/// bottom-right corner so the timestamp and hearts read against any image.
class _MediaMeta extends StatelessWidget {
  const _MediaMeta({required this.time, required this.marker});
  final String time;
  final _Marker? marker;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0x73000000),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(time, style: const TextStyle(fontSize: 10, color: Colors.white)),
          if (marker != null) ...[
            const SizedBox(width: 4),
            _ConversationPageState._markerWidget(marker!),
          ],
        ],
      ),
    );
  }
}

/// Decodes + decrypts the inline thumb (FutureBuilder; tiny, fast).
class _ThumbImage extends StatefulWidget {
  const _ThumbImage({required this.thumbB64});
  final String thumbB64;
  @override
  State<_ThumbImage> createState() => _ThumbImageState();
}

class _ThumbImageState extends State<_ThumbImage> {
  late final Future<Uint8List> _bytes = decodeThumb(widget.thumbB64);
  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List>(
      future: _bytes,
      builder: (_, snap) {
        if (snap.hasData) {
          return Image.memory(
            snap.data!,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            // The thumb is still upscaled into the tile; medium filtering
            // smooths that far better than the default (nearest-ish).
            filterQuality: FilterQuality.medium,
          );
        }
        return Container(color: context.palette.bgSurfaceAlt);
      },
    );
  }
}

/// A photo tile: shows the tiny inline thumb instantly as a placeholder, then
/// fetches + decrypts the full image (disk-cached by [fetchAndDecrypt]) and
/// cross-fades it in so the tile is crisp instead of an upscaled thumbnail —
/// the same placeholder-then-full pattern WhatsApp/Telegram use. The full
/// bytes never leave E2EE: they're pulled from the blob store with the
/// per-file key already in the (decrypted) descriptor.
class _MediaImage extends ConsumerStatefulWidget {
  const _MediaImage({required this.descriptor});
  final AttachmentDescriptor descriptor;
  @override
  ConsumerState<_MediaImage> createState() => _MediaImageState();
}

class _MediaImageState extends ConsumerState<_MediaImage> {
  // Decrypted full-res files, cached across rebuilds/scroll by blob key so a
  // tile that scrolls off and back doesn't re-read from disk.
  static final Map<String, File> _fileCache = {};
  File? _file;
  bool _loading = false;

  // A fetch failed and we've stopped auto-retrying. Without this, every
  // `liveConnectionProvider` rebuild after a failure re-issued a network +
  // decrypt for the tile, hammering a flaky connection. Cleared only by an
  // explicit tap (see [_retry]).
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _file = _fileCache[widget.descriptor.blobKey];
  }

  Future<void> _load(LiveConnection conn) async {
    try {
      final file = await fetchAndDecrypt(
        conn: conn,
        descriptor: widget.descriptor,
      );
      _fileCache[widget.descriptor.blobKey] = file;
      if (mounted) setState(() => _file = file);
    } catch (_) {
      // Stop the auto-retry loop: leave the thumb placeholder and wait for an
      // explicit tap rather than re-fetching on every rebuild.
      if (mounted) setState(() => _failed = true);
      _loading = false;
    }
  }

  void _retry() {
    if (_file != null) return;
    setState(() {
      _failed = false;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    // Watch the socket so the fetch fires as soon as it's ready — reading it
    // once in initState raced the connection and could strand the tile on the
    // low-res thumb forever. A prior failure pins us on the placeholder until
    // the user taps to retry.
    if (_file == null && !_loading && !_failed) {
      final conn = ref.watch(liveConnectionProvider).asData?.value;
      if (conn != null) {
        _loading = true;
        WidgetsBinding.instance.addPostFrameCallback((_) => _load(conn));
      }
    }
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      child: _file == null
          ? GestureDetector(
              onTap: _failed ? _retry : null,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _ThumbImage(thumbB64: widget.descriptor.thumbB64),
                  if (_failed)
                    const ColoredBox(
                      color: Color(0x40000000),
                      child: Center(
                        child: Icon(
                          Icons.refresh,
                          color: Colors.white,
                          size: 28,
                        ),
                      ),
                    ),
                ],
              ),
            )
          : Image.file(
              _file!,
              key: ValueKey(widget.descriptor.blobKey),
              fit: BoxFit.cover,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
              // Cap the decoded bitmap; the tile is small, so 1080px wide is
              // plenty sharp without holding a full-resolution image in memory.
              cacheWidth: 1080,
            ),
    );
  }
}

class _PlayBadge extends StatelessWidget {
  const _PlayBadge({this.size = 52});
  final double size;
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: const Color(0x6B140C12),
      shape: BoxShape.circle,
      border: Border.all(color: const Color(0xBFFFFFFF), width: 1.5),
    ),
    child: Icon(
      Icons.play_arrow_rounded,
      color: Colors.white,
      size: size * 0.58,
    ),
  );
}

/// One-shot "pop" for a newly-arrived message: a quick scale-up from the
/// bubble's own bottom corner plus a fade. Runs once on first build of the
/// subtree — [TweenAnimationBuilder] fires when the end value first appears and
/// does not re-run while it stays constant, so a plain rebuild won't replay it.
class _PopIn extends StatelessWidget {
  const _PopIn({super.key, required this.child, required this.alignEnd});

  final Widget child;

  /// Own messages grow from the bottom-right; partner messages bottom-left.
  final bool alignEnd;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutBack,
      builder: (context, t, child) {
        final scale = 0.85 + 0.15 * t;
        // easeOutBack overshoots past 1.0; clamp opacity so it never exceeds 1.
        final opacity = t.clamp(0.0, 1.0);
        return Opacity(
          opacity: opacity,
          child: Transform.scale(
            scale: scale,
            alignment: alignEnd ? Alignment.bottomRight : Alignment.bottomLeft,
            child: child,
          ),
        );
      },
      child: child,
    );
  }
}

/// Swipe-to-reply: drags a bubble horizontally toward screen center (own
/// bubbles left, partner's right), revealing a reply arrow. Releasing past the
/// threshold fires [onReply]; the bubble springs back either way. Vertical
/// scrolling is untouched — only horizontal drags are claimed.
class _SwipeToReply extends StatefulWidget {
  const _SwipeToReply({
    required this.mine,
    required this.onReply,
    required this.child,
  });

  final bool mine;
  final VoidCallback onReply;
  final Widget child;

  @override
  State<_SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<_SwipeToReply> {
  static const _threshold = 56.0;
  static const _maxDrag = 80.0;
  double _dx = 0;
  bool _armed = false;

  void _update(DragUpdateDetails d) {
    // Own bubbles pull left (negative), partner's pull right (positive); ignore
    // drags in the wrong direction so the gesture only ever opens inward.
    final next = _dx + d.delta.dx;
    final clamped = widget.mine
        ? next.clamp(-_maxDrag, 0.0)
        : next.clamp(0.0, _maxDrag);
    final armed = clamped.abs() >= _threshold;
    if (armed && !_armed) HapticFeedback.lightImpact();
    setState(() {
      _dx = clamped;
      _armed = armed;
    });
  }

  void _end(DragEndDetails _) {
    if (_armed) widget.onReply();
    setState(() {
      _dx = 0;
      _armed = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final progress = (_dx.abs() / _threshold).clamp(0.0, 1.0);
    return Stack(
      alignment: widget.mine ? Alignment.centerRight : Alignment.centerLeft,
      children: [
        Positioned(
          left: widget.mine ? null : 12,
          right: widget.mine ? 12 : null,
          child: Opacity(
            opacity: progress,
            child: Icon(
              Icons.reply,
              size: 20,
              color: context.palette.accentSage,
            ),
          ),
        ),
        GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragUpdate: _update,
          onHorizontalDragEnd: _end,
          child: AnimatedContainer(
            // Snap back smoothly on release (_dx → 0); track the finger live.
            duration: _dx == 0
                ? const Duration(milliseconds: 160)
                : Duration.zero,
            curve: Curves.easeOut,
            transform: Matrix4.translationValues(_dx, 0, 0),
            child: widget.child,
          ),
        ),
      ],
    );
  }
}
