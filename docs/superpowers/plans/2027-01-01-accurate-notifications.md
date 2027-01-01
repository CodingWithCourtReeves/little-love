# Accurate notifications: design and plan

**Goal:** the badge, the home list and the notification always tell the truth.

**Architecture:** the server holds the one unread count. Each send says whether
it counts as a message. The app shows the server's count and keeps reporting
what was read until the server confirms it.

**Tech stack:** Rust (axum, sqlx, a2), Flutter (Riverpod 2, sqflite), Swift.

## Why it was wrong

- Every stored row counted as unread and sent "Your partner sent you a
  message", including reactions, edits, unsends, call log rows and channel
  changes. The app never marked those read, so they piled up.
- A read was sent once. With no connection it was lost.
- The phone and the server counted by different rules (a clock-based marker
  against rows), and each overwrote the other's badge.
- Launching set the badge to 0 before the chats had loaded, which also cleared
  Notification Center.
- A message arriving while the app was in the background with its chat open was
  marked read at once.
- A push that failed was never tried again, and a phone that was offline when
  its token arrived never registered. Signing out left the phone registered.

## Approaches considered

1. **Server count, labelled sends (chosen).** One rule in one place. The server
   learns which sends are messages, which are reactions, and which message an
   unsend is about. It never learns what any of them say.
2. Decrypt in the notification extension and count on the phone. Works only
   when Apple delivers every push, and needs the room key in the extension.
   Could come later for showing the message text.
3. Keep both counts and make the rules match. That is what kept breaking.

## Wire contract (both sides)

`Send` gains two optional fields:

- `notify`: `"message"` (also when absent, so older apps behave as before),
  `"reaction"` or `"silent"`. Any other value is treated as `"message"`.
- `unsends`: the server id of the message this send takes back. Omitted
  otherwise.

| Content | `notify` | Counts | Push |
|---|---|---|---|
| text, photos, file, voice memo | `message` | yes | "💜 Your partner sent you a message" |
| adding a reaction | `reaction` | no | "💜 Your partner reacted to a message" |
| removing a reaction, edit, call log, channel change | `silent` | no | none |
| unsend | `silent` + `unsends` | no, and its target stops counting | badge only, if the target was unread |

New server frame:

```json
{"kind":"Unread","room_id":"01J…","count":3,"read_up_to":"01J…"}
```

`read_up_to` is present only in the reply to a `MarkRead`, and echoes its
`up_to_message_id`. Sent to every session of the account:

- on `Subscribe`, after the replay (without `read_up_to`),
- after a `Send` changes the recipient's count (after the `Message` frame),
- after an unsend stops its target counting,
- after every `MarkRead`, even one that changed nothing.

Older apps drop it as an unknown kind.

## Global constraints

- Migrations are schema only, no data statements.
- The server never receives or logs message content. Push text stays generic.
- `unsends` only affects a message the sender wrote, in that room.
- Outbox rows written by an older app have no label and are sent without one.
- No em dashes in anything the user reads.
- The server must be released before the app build that relies on it. The app
  falls back to its local count when the server sends none. The badge has no
  such fallback: it stays as the pushes set it, so the server goes first and
  isn't rolled back past this release.

## Review focus

1. A count computed earlier must not arrive after a later one. Count and
   deliver under one lock per account, for pushes and `Unread` frames.
2. Reading offline, killing the app, then reconnecting must clear the count.
3. A message arriving while the app is in the background or locked must not be
   marked read, and must be once the chat is looked at again.
4. An unsend naming the partner's message, or one in another room, changes
   nothing.
5. Signing out and into another account on the same phone must not leave the
   first account's pushes coming to it, even if sign-out happened offline.

## Task 1: server

**Files:** `server/migrations/0018_messages_counts.sql`, `server/src/wire.rs`,
`server/src/store.rs`, `server/src/ws.rs`, `server/src/push.rs`,
`server/src/push_tokens.rs`, `server/src/state.rs` (or wherever `AppState` is);
tests `server/tests/unread_ws.rs`, `push_send_ws.rs`, `push_tokens_store.rs`,
`migration_0018_schema.rs`, `wire.rs` unit tests.

- [x] `messages.counts BOOLEAN NOT NULL DEFAULT TRUE`, and a partial index for
      the count: `(recipient_account_id, room_id) WHERE read_at IS NULL AND counts`.
- [x] `MessageRow.counts`; `insert_many` stores it. `unread_count(account)` and
      new `unread_count_in_room(account, room)` count only `counts` rows.
- [x] `Store::stop_counting(room_id, sender_account_id, message_id) ->
      anyhow::Result<bool>`: true if a row that was unread and counting changed.
- [x] `Send.notify` / `Send.unsends`, `RoomServerFrame::Unread`.
- [x] One async lock per account around count-then-deliver and around
      count-then-push.
- [x] `PushMessage.alert: PushAlert { Message, Reaction, BadgeOnly }` and
      `badge: Option<u32>`: a failed count sends the push without a badge.
      `Reaction` uses its own collapse id so it doesn't replace the message's
      banner. `BadgeOnly` has no text, sound or mutable-content.
- [x] `Transient` is retried up to 3 more times (1 s, 5 s, 30 s), with the badge
      counted again each time. A retry for a message that has since been read or
      unsent is dropped. Giving up is logged at warn, without the token.
- [x] Registering a token removes the same token, or the same device, from any
      other account.

## Task 2: app, sending

**Files:** `app/lib/conversation/message_content.dart`, `send_fanout.dart`,
`app/lib/wire/frames.dart`, `app/lib/outbox/outbox_store.dart`,
`outbox_drain.dart`, and every `enqueue` call site.

- [x] `enum SendNotify { message, reaction, silent }`;
      `MessageContent.notify` and `MessageContent.unsends`, exhaustive.
- [x] `buildSendFrame` sets both from the plaintext, so no call site can forget.
- [x] Outbox version 2 stores both (nullable). Senders queue the whole frame
      (`enqueueFrame`), so the label can't be left behind. The drain sends it.

## Task 3: app, reading

**Files:** `app/lib/inbox/read_report.dart` (new), `select_room.dart`,
`server_unread.dart` (new), `read_state_provider.dart`,
`app/lib/conversation/message_db.dart` (version 10: `pending_reads`),
`room_message_router.dart`, `app/lib/app_lock/looking.dart` (new).

- [x] A read is saved in `pending_reads(room_id, up_to)` until an `Unread` frame
      confirms it, and sent again on every connection.
- [x] The read covers every message received in the room, including kinds with
      no row (the newest of the store's ids and the sync high-water mark).
- [x] `roomUnreadCountProvider`: the server's count, or 0 while a read is
      waiting. The local count if the server never sent one.
- [x] Messages are marked read only while the app is in front and unlocked; the
      open chat is marked read on coming back.
- [x] Wiped on sign-out and when a channel is deleted.

## Task 4: app, badge and registration

**Files:** `app/lib/push/*`, `app/ios/Runner/AppDelegate.swift`,
`app/lib/identity/sign_out.dart`.

- [x] The badge is set only while someone is looking, connected, and every
      room's count has come in since. Opening the app asks for them again.
- [x] Reading a room removes its notifications from Notification Center.
- [x] Tokens are sent again on every connection.
- [x] Sign-out unregisters with the server and with iOS, and clears the badge.
      The next sign-in registers again.
- [x] A tap on a notification for a chat that hasn't loaded opens it when it
      has. A live tap is not replayed later.

## Task 5: check it

- [x] Full suites, two simulators: badge after reactions, edits and unsends;
      reading offline; background arrival; relaunch keeps the badge.
- [x] `.claude/rules/*.md` and `REVIEW.md` brought up to date.
