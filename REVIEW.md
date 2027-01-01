# Code review guide

Review instructions for little-love: an iOS-only, end-to-end encrypted
messenger for exactly two partners. Flutter/Dart app in `app/`, Rust (axum +
sqlx + Postgres) server in `server/`, shared primitives in `crypto/`.

Coding standards live in `.claude/rules/dart.md` and `.claude/rules/rust.md`;
project rules in `CLAUDE.md`. Read the one matching each changed file. A
violation of those in new or changed code is a finding; restating them is
not. Each rules file ends with a **Known gaps** list of existing code that
doesn't meet the rules yet: those are not findings unless the change makes
them worse or touches those lines.

Every item in the checklist below comes from a bug that actually shipped or
nearly shipped here. Prioritize these over generic advice.

## Grading rubric

Every finding carries exactly one label. **BLOCKER and MAJOR must be resolved
before the PR merges.** MINOR and NIT never block.

| Label | Meaning | Before merge |
|---|---|---|
| **BLOCKER** | Ships a security, privacy or data-loss bug, or breaks the build | Must fix |
| **MAJOR** | A real bug users will hit, or a missing safeguard the checklist requires | Must fix |
| **MINOR** | Worth fixing, but the PR is safe to merge without it | Fix, or open a follow-up issue |
| **NIT** | Style, naming, wording | Optional |

**BLOCKER**, for example:
- E2EE or privacy broken: plaintext, keys, identifiers or content reaching the
  server, logs, crash reports, pushes, or the next account on the device.
- One partner can act as the other (missing apply-layer authorization).
- Messages lost or duplicated; a migration that loses data or isn't
  schema-only; an edit to an already-applied migration.
- Breaks CI, the iOS build, or App Store submission.

**MAJOR**, for example:
- A message, status, read-state or badge bug a user will see.
- A race that corrupts state; a crash on a reachable path.
- A new or changed server handler missing membership, partner-derivation,
  rate-limit or size-cap gating.
- A wire change on one side only; a new message kind missing from an
  exhaustive consumer.
- A new persisted store not wiped on sign-out.
- In docs, rules or CI config: an instruction that would cause one of the
  above if someone followed it.

**MINOR**, for example: resource leak, unbounded growth, missing timeout, a
flaky or non-hermetic test, a missing test for a changed invariant, docs that
are inaccurate but harmless, a new standards violation with no behavioural
effect.

**NIT**: style drift from the standards docs, naming, stale comments,
wording. Report at most 5, only on changed lines; mention any others as a
count in the summary.

Grading rules:
- Grade by consequence, not by how much code it takes to fix.
- A pre-existing problem on a line the change touches, which the change
  didn't introduce or worsen, is MINOR at most, labelled "pre-existing", and
  never blocks. Pre-existing problems on untouched lines aren't reported. Known gaps listed in the
  rules files aren't reported at all unless the change touches them.
- When unsure between two labels, pick the lower one and say why it might be
  higher.
- If the GitHub Code Review service runs, its 🔴 Important covers BLOCKER and
  MAJOR; its 🟡 Nit covers MINOR and NIT.

Resolving a BLOCKER or MAJOR means one of:
- the code is fixed, or
- the author replies with evidence that the finding is wrong, or re-grades it
  with a stated reason, and the thread is resolved.

"Will fix later" doesn't resolve a BLOCKER or MAJOR. It can resolve a MINOR
if the reply links the follow-up issue.

Don't report: formatting that `dart format` / `cargo fmt` would fix, lints
that `flutter analyze` / `clippy -D warnings` would catch (CI enforces them),
pre-existing issues on unchanged lines, or requests for group-chat, Android or
desktop support (out of scope).

## Checklist

The checklist says *what to look for*; the detailed rule lives in
`.claude/rules/dart.md` or `rust.md` (cited as `dart.md § Section`). The rules
files are the source of truth: if this list and a rules file disagree, follow
the rules file and flag the drift.

### 1. Authorization at the apply layer (E2EE)

Both partners hold the room key, so either one can craft any encrypted body.

- **Author-only actions** (delete/unsend, edit, and any new action that
  changes someone's own message) check `target.from == requester` **on every
  path that applies them**: the live router, outbox rehydrate, deferred
  application inside `add`/`reconcile`, and the `MessageDb` projection. A UI
  that only shows the button on your own bubbles is not enforcement.
- **Actions on the partner's content** (reactions, call frames) must *not*
  get that check: reacting to the partner's message is the normal case.
  Instead, the actor is the authenticated frame sender (`f.from`) and the
  action only changes that actor's own entry (a reaction is keyed by the
  reactor's username). Decide which kind a new action is, explicitly.
- For every action, the acting identity comes from the authenticated
  frame/session or room membership, never from a field inside the body (e.g.
  call peer derived from membership, not the invite's `from`).
- Server: nothing in a request names who is acting; signatures cover every
  field the server acts on, are domain-separated, and can't be replayed.

### 2. State that must survive the optimistic → server-id reconcile

- Any new per-message state (read, deleted, cancelled, edited, ...) is
  recorded in a set/map and re-applied in `add` / `setAll` / `reconcile`,
  not just flipped on rows that happen to exist.
- Per-row UI state (keys, animations, pop-in) is keyed by
  `clientMsgId ?? id`.
- A late echo can't resurrect a cancelled send.
- Look for a test of the "update arrives before its row" ordering.

### 3. New message kind or frame type

- Every exhaustive `switch` handles it: inbound router, outbox rehydrate,
  `MessageDb`, FTS indexing, chat-info tabs, reply-quote preview, banner,
  chime and unread counting.
- Control kinds (reaction, delete, edit) and timeline events (call logs,
  channel lines) don't bump unread, banner or chime.
- `MessageContent.notify` says what the partner's phone makes of it: counts as
  unread, only notifies, or stays quiet. The server can't read the message, so
  a wrong label is a wrong badge.
- A message the app drops or hides is still covered by the read watermark
  (`ReadReportNotifier.received`), since the server may be counting it.
- The change is mirrored in `server/src/wire.rs` **and**
  `app/lib/wire/frames.dart`, with round-trip tests on both sides. Serde
  ignores unknown fields, so a one-sided rename silently no-ops.
- Id formats match the typed field (`Uuid` vs ULID). CallKit call ids must be
  UUIDs.

### 4. Read state and replay

- There is one unread count, the server's (`Unread` frames). Nothing else may
  set the badge, and only while someone is looking, connected, and every room's
  count has come in since (`knownTotalUnreadProvider`).
- Every read path (live, replay on reconnect, resume, cold launch) goes through
  `markRoomRead`. It reports the read until the server confirms it, and does
  nothing while the app is in the background or locked.
- On the server, counting and delivering (an `Unread` frame or a push) happen
  under the account's lock, or an older count can land last.
- Anything delivered "live only" has a replay/backfill path for a peer that
  was offline.
- A room's high-water mark (where catching up starts) means everything up to it
  is saved. Only a replayed message moves it, once all before it are saved.
  Saving a live message or my own echo never does: that is how messages sent
  while a phone was offline got lost. So a live message comes again on the next
  connection, and applying anything twice, or an older edit, reaction or target
  after a newer one, must change nothing, even for a moment (`ChangeSlot`).
- One room's messages are applied one at a time, in the order they came, so one
  can wait behind a long catch-up. What can't wait goes before the queue: my
  echo takes its outbox row away at once, or a lost connection sends it twice.
  What must not run early goes inside: a message is only read once it's applied.
- The server never leaves a message out of a replay; if it can't send one, it
  stops there.
- Debounced timers re-check their preconditions when they fire.
- A trigger or query on `messages_fts` only removes a row the index holds
  (`deleted = 0`). Removing one it doesn't hold fails the statement with
  "database disk image is malformed", or leaves stray entries, and that reads
  like disk corruption. Refill it with `delete-all` plus live rows, never
  FTS5's `rebuild`, which puts unsent bodies back.
- Anything that must hear frames holds one subscription and moves it to each
  new socket, as `CallController` and `RoomMessageRouter` do. A provider that
  `ref.watch`es the connection is disposed and only rebuilt on the next frame,
  which can be seconds away behind the Face ID prompt, and the socket's stream
  doesn't buffer once anyone is listening. That lost the room list, which the
  server sends once per connection, and left the home screen blank.
- A local file that other state depends on is written to a temp file and
  renamed, never rewritten in place, and nothing saves over it before it has
  loaded. An in-place rewrite of `read_state.json` wiped every room's unread
  marker. Local read markers only move forward, and the server restores them
  on subscribe (`ReadMarker`).

### 5. Honest UI

- Chime, toast and "sent" fire only after the durable step (outbox enqueue),
  never optimistically.
- Every failure after an optimistic insert ends in `failed` (tap to retry) or
  removes the bubble; nothing can stay "sending" forever.
- A local save and a best-effort partner sync are reported separately.

### 6. Sign-out and device-global state

- Does the change add anything persisted (store, cache, pref, FTS/index
  table, keychain item)? Then it must be wiped on sign-out per
  `dart.md § Persistence`, or the next account on the device inherits it.
- Does it save after an `await`? Then a sign-out can wipe in between, and the
  save must be stopped, waited for, or dropped.

### 7. Server handler gating

For every new or changed `RoomClientFrame` arm or REST route:

- `is_member` check on the named room before any work.
- Recipient derived from `partner_account_id`, never client-supplied.
- A **new** frame is rate-limited per `rust.md § WebSocket handlers`.
  Frames already unlimited are listed in `rust.md § Known gaps`; don't flag
  them on a change that only touches their handler logic.
- Client-supplied sizes capped with a documented constant, and the client
  encoder guarantees it fits (thumbnails once overflowed the body cap).
- Existence not leaked (`UNKNOWN_BLOB`, not forbidden).
- Error codes and client messages follow `rust.md § Wire protocol` and
  `§ Errors`.
- New routes are added to both `main.rs` and `tests/common/mod.rs`.

### 8. Atomicity and migrations

- Invariants are backed by a DB constraint plus a transaction, not a
  read-then-write. Locks in canonical order. Irreversible "consume" steps
  last.
- Postgres migrations are schema-only (no `UPDATE`/`INSERT`/`DELETE`/backfill,
  no `DO $$` data checks).
- No edits to an already-applied migration file.
- New FKs state `ON DELETE` and it's compatible with `leave_room` and
  account deletion.

### 9. Privacy in logs, crash reports and pushes

- Logging and crash reports follow `rust.md § Logging and observability` and
  `dart.md § Async, errors, logging`: identifiers as structured fields,
  constant `reportFault` contexts, and new identifying field names added to
  both scrub files.
- APNs/VoIP payloads carry no text, names or senders.
- No secrets in `Debug` output.
- No new third-party network requests (fonts, analytics, CDNs).
- Content stays between the partners: no share-sheet, forward, or
  export-to-third-party affordances. Saving received media to your own
  Photos library (Save to Photos, #61) is allowed.

### 10. Async ordering and lifecycle

- For each native→Dart or server→client event: is someone subscribed at the
  moment it fires? PushKit tokens and the first `Rooms` frame were both lost
  this way. Prefer pull or buffered APIs; long-lived listeners must be
  eagerly instantiated.
- Anything a VoIP wake needs (connection, rooms, call controller) must run
  with no frames: iOS draws none in the background, so widget builds never
  run and a mounted scope's invalidated providers don't rebuild until read.
  Start it from `main` (`keepCallStackRunning`), never from a screen's
  `build`. Incoming calls on a locked phone were unanswerable this way.
- WebRTC: remote ICE candidates that arrive before the remote description
  (or before the callee answers) are held, not dropped; offers and answers
  carry their gathered candidates. Dropping them broke every call that
  wasn't on one Wi-Fi.
- Guard flags reset in `finally`; side effects emitted before a teardown that
  can re-enter.
- Every outbox enqueue followed by `drain.kick()`.
- `mounted` / `context.mounted` checked after every `await` in widget code.
- Widgets read live providers, not constructor snapshots or one-time latches.
- Presence-like flags have a heartbeat or expiry.

### 11. Resources

- Dart: `AnimationController`, `OverlayEntry`, `TapGestureRecognizer`,
  subscriptions and timers disposed. Image decodes bounded with
  `cacheWidth`. No sorts/decodes in `build` or per-frame paths. Stable list
  keys.
- Rust: outbound HTTP clients have timeouts; in-memory TTL maps have a
  sweeper; no `std::sync::Mutex` guard held across `.await`;
  `interval_at` when the first tick shouldn't be immediate; `saturating_sub`
  on size/time math; secrets compared in constant time.
- Untrusted ids are validated before being joined into a file path.

### 12. iOS build and platform

- Any `pubspec.yaml` plugin change: was it verified with a real
  `flutter build ios` / device install? `flutter test` doesn't compile the
  iOS plugin graph. Check the minimum iOS target (15) and that it doesn't
  pull GoogleMLKit.
- New native capability → Info.plist purpose string.
- Known iOS traps: `applicationIconBadgeNumber` is a no-op on iOS 18+ (use
  `setBadgeCount`); universal links arrive at `SceneDelegate` under UIScene;
  requesting mic and camera together crashes; `Platform.environment` is empty
  (use `--dart-define`); the sandbox root isn't writable (use `Documents/`).
- Widgets under `MaterialApp.builder` need their own `Material` ancestor and
  `StackFit.expand`.

### 13. Tests

- A changed invariant has a test that would fail without the change, named as
  the invariant (`'applyDelete from a non-author is ignored'`).
- Security-relevant server changes include a negative test (non-member,
  replay, flood).
- Waits are condition-based (`pumpUntil`, bounded timeouts), not fixed
  delays.
- Tests are hermetic: no real home dir, no dev DB. Server DB test
  serialization follows `rust.md § Tests`.
- The test drives the production flow when the bug is in navigation or
  wiring, not a screen mounted in isolation.

### 14. Docs drift

- If the change makes `CLAUDE.md`, `.claude/rules/*.md`, `server/PUSH.md`,
  `docs/error-monitoring.md` or a code comment untrue, flag it.

## Output

If the review tool prescribes its own output format (e.g. a structured
findings list), use that format; just start each finding's summary with its
label (`[MAJOR] ...`) and keep the tally line wherever a summary goes. The
format below is for free-text reviews and PR comments.

Open the summary with a tally and a merge verdict:

```
BLOCKER 0 · MAJOR 2 · MINOR 3 · NIT 1. Not mergeable until the 2 MAJOR findings are resolved.
```

or "No blocking findings" when there are no BLOCKER or MAJOR findings.

Then list findings ordered BLOCKER, MAJOR, MINOR, NIT. Start each one (and
each inline comment) with its label in bold, e.g. `**[MAJOR]**`, followed by:
- file:line,
- the concrete failure scenario (inputs and ordering that trigger it),
- the fix.

Only grade something BLOCKER or MAJOR if you can describe how it fails. If
nothing survives verification, say so plainly.

On a re-review, don't re-report resolved threads. Grade new findings the same
way, and say whether any BLOCKER or MAJOR from the previous round is still
open.
