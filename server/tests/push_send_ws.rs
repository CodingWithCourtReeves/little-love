//! End-to-end: the content-free push a Send causes, whether or not the
//! recipient is online (the app suppresses the banner itself when foreground),
//! what it shows, and how a failed one is retried. Uses a fake PushSender (no
//! network).

use serde_json::json;
use serial_test::file_serial;
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

mod common;
use common::{
    build_app_with_push_retries, db_url, expect_message, expect_silence, expect_unread, mark_read,
    next_frame, send_json, send_labelled, Couple, Ws,
};

use littlelove_api::push::{PushAlert, PushMessage, PushSender, SendOutcome};
use littlelove_api::push_tokens::{tokens_for_account, upsert_token, KIND_ALERT};
use littlelove_api::store::Store;

/// Retry at once: what matters here is what a retry does, not how long it waits.
const NO_WAIT: &[Duration] = &[Duration::ZERO; 3];

/// How APNs answers one attempt.
struct Answer {
    /// Hold the answer back until the test says so.
    after: Option<oneshot::Receiver<()>>,
    outcome: SendOutcome,
}

/// Records every attempt and answers from a script; once that runs out,
/// everything is delivered.
struct FakeApns {
    calls: mpsc::UnboundedSender<PushMessage>,
    script: Mutex<VecDeque<Answer>>,
}

#[async_trait::async_trait]
impl PushSender for FakeApns {
    async fn send(&self, msg: &PushMessage) -> SendOutcome {
        let answer = self.script.lock().unwrap().pop_front();
        let _ = self.calls.send(msg.clone());
        let Some(answer) = answer else {
            return SendOutcome::Delivered;
        };
        if let Some(after) = answer.after {
            let _ = after.await;
        }
        answer.outcome
    }
}

/// The test's end of a [`FakeApns`].
struct Pushes {
    fake: Arc<FakeApns>,
    calls: mpsc::UnboundedReceiver<PushMessage>,
}

impl Pushes {
    fn new() -> Self {
        let (tx, calls) = mpsc::unbounded_channel();
        let fake = Arc::new(FakeApns {
            calls: tx,
            script: Mutex::default(),
        });
        Self { fake, calls }
    }

    /// Answer the next unscripted attempt with `outcome`.
    fn then(&self, outcome: SendOutcome) {
        self.fake.script.lock().unwrap().push_back(Answer {
            after: None,
            outcome,
        });
    }

    /// Like [`Self::then`], but only once the returned sender fires: until
    /// then the attempt is in flight.
    fn then_held(&self, outcome: SendOutcome) -> oneshot::Sender<()> {
        let (release, after) = oneshot::channel();
        self.fake.script.lock().unwrap().push_back(Answer {
            after: Some(after),
            outcome,
        });
        release
    }

    async fn next(&mut self) -> PushMessage {
        tokio::time::timeout(Duration::from_secs(5), self.calls.recv())
            .await
            .expect("a push should be sent")
            .unwrap()
    }

    /// The next push must show `alert` with `badge`.
    async fn expect(&mut self, alert: PushAlert, badge: u32) {
        let got = self.next().await;
        assert_eq!((got.alert, got.badge), (alert, Some(badge)), "{got:?}");
    }

    async fn expect_none(&mut self) {
        let quiet = tokio::time::timeout(Duration::from_millis(400), self.calls.recv()).await;
        assert!(quiet.is_err(), "expected no push, got {quiet:?}");
    }
}

/// The couple, a server that pushes to the fake, and a phone for kaitlyn.
async fn couple_with_pushes(retry_delays: &'static [Duration]) -> (Couple, Pushes) {
    let pushes = Pushes::new();
    let fake = pushes.fake.clone();
    let c = Couple::with_app(|store| {
        build_app_with_push_retries(Some(store), Some(fake), retry_delays)
    })
    .await;
    register(&c, c.kait_id, "kait-dev", "kaitTOKEN").await;
    (c, pushes)
}

async fn register(c: &Couple, account_id: i64, device_id: &str, token: &str) {
    upsert_token(
        c.store.pool(),
        account_id,
        device_id,
        token,
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();
}

async fn send_message(sock: &mut Ws, c: &Couple) -> String {
    send_labelled(sock, &c.room_id, json!({ "notify": "message" })).await
}

async fn unsend(sock: &mut Ws, c: &Couple, id: &str) -> String {
    send_labelled(
        sock,
        &c.room_id,
        json!({ "notify": "silent", "unsends": id }),
    )
    .await
}

#[file_serial(db)]
#[tokio::test]
async fn push_fires_whether_or_not_recipient_online() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;

    // Kaitlyn is OFFLINE. No labels: an older app's sends still push.
    send_labelled(&mut court, &c.room_id, json!({})).await;
    let got = pushes.next().await;
    assert_eq!(got.token, "kaitTOKEN");
    assert_eq!(got.room_id, c.room_id);
    assert_eq!(got.environment, "sandbox");
    assert_eq!(got.alert, PushAlert::Message);
    assert_eq!(got.badge, Some(1), "one unread → badge 1");

    // Now kaitlyn comes ONLINE; a second send must STILL push. A live WS session
    // no longer means "actively looking" — a backgrounded app keeps its socket
    // alive, so the server pushes regardless and the app suppresses the banner
    // itself when foreground.
    let mut kaitlyn = c.connect("kaitlyn").await;
    let id = send_message(&mut court, &c).await;
    expect_message(&mut kaitlyn, &id).await;
    expect_unread(&mut kaitlyn, &c.room_id, 2, None).await;

    let got = pushes.next().await;
    assert_eq!(got.token, "kaitTOKEN");
    assert_eq!(got.room_id, c.room_id);
    assert_eq!(
        got.badge,
        Some(2),
        "two unread (kaitlyn never read) → badge 2"
    );
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_reaction_says_so_and_leaves_the_badge_where_it_was() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    send_labelled(&mut court, &c.room_id, json!({ "notify": "reaction" })).await;
    pushes.expect(PushAlert::Reaction, 1).await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_silent_send_pushes_nothing() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    send_labelled(&mut court, &c.room_id, json!({ "notify": "silent" })).await;
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn an_unknown_notify_pushes_as_a_message() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    send_labelled(&mut court, &c.room_id, json!({ "notify": "sparkle" })).await;
    pushes.expect(PushAlert::Message, 1).await;
}

#[file_serial(db)]
#[tokio::test]
async fn unsending_an_unread_message_pushes_only_the_lower_badge() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let id = send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    unsend(&mut court, &c, &id).await;
    pushes.expect(PushAlert::BadgeOnly, 0).await;
    // Unsending it again changes nothing, so there's nothing to say.
    unsend(&mut court, &c, &id).await;
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn unsending_a_read_message_pushes_nothing() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let id = send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    mark_read(&mut kaitlyn, &c.room_id, &id).await;
    expect_unread(&mut kaitlyn, &c.room_id, 0, Some(&id)).await;
    assert_eq!(next_frame(&mut court).await["kind"], "Read");

    unsend(&mut court, &c, &id).await;
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn unsending_the_partners_message_pushes_nothing_to_anyone() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    register(&c, c.court_id, "court-dev", "courtTOKEN").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let hers = send_message(&mut kaitlyn, &c).await;
    assert_eq!(pushes.next().await.token, "courtTOKEN");

    let mut court = c.connect("court").await;
    unsend(&mut court, &c, &hers).await;
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_later_count_waits_for_the_push_before_it() {
    // Otherwise the first push's lower badge could land last and stay.
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let release = pushes.then_held(SendOutcome::Delivered);
    let first = send_message(&mut court, &c).await;
    expect_message(&mut kaitlyn, &first).await;
    expect_unread(&mut kaitlyn, &c.room_id, 1, None).await;
    pushes.expect(PushAlert::Message, 1).await;

    // Neither of them is held up: the message is stored, echoed and delivered.
    // Only its count waits, in the frame and in the push.
    let second = send_message(&mut court, &c).await;
    expect_message(&mut kaitlyn, &second).await;
    expect_silence(&mut kaitlyn).await;
    pushes.expect_none().await;
    release.send(()).unwrap();
    expect_unread(&mut kaitlyn, &c.room_id, 2, None).await;
    pushes.expect(PushAlert::Message, 2).await;
}

#[file_serial(db)]
#[tokio::test]
async fn an_unread_frame_waits_for_the_push_in_flight_and_holds_up_nothing_else() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let release = pushes.then_held(SendOutcome::Delivered);
    let id = send_message(&mut court, &c).await;
    expect_message(&mut kaitlyn, &id).await;
    expect_unread(&mut kaitlyn, &c.room_id, 1, None).await;
    pushes.expect(PushAlert::Message, 1).await;

    // The read is saved and relayed at once; only the count waits, so the 0
    // can't be overtaken by the 1 still on its way to APNs.
    mark_read(&mut kaitlyn, &c.room_id, &id).await;
    assert_eq!(next_frame(&mut court).await["kind"], "Read");
    expect_silence(&mut kaitlyn).await;
    // Her connection still works meanwhile.
    send_json(
        &mut kaitlyn,
        json!({ "kind": "LeaveRoom", "room_id": "nope" }),
    )
    .await;
    assert_eq!(next_frame(&mut kaitlyn).await["code"], "UnknownRoom");

    release.send(()).unwrap();
    expect_unread(&mut kaitlyn, &c.room_id, 0, Some(&id)).await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_failed_push_is_retried_with_the_badge_counted_again() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let release = pushes.then_held(SendOutcome::Transient);
    send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    send_message(&mut court, &c).await;
    release.send(()).unwrap();

    // The second message's push and the first one's retry, in either order:
    // both carry the count as it is now.
    pushes.expect(PushAlert::Message, 2).await;
    pushes.expect(PushAlert::Message, 2).await;
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_push_is_given_up_after_three_retries() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    for _ in 0..10 {
        pushes.then(SendOutcome::Transient);
    }
    send_message(&mut court, &c).await;
    for _ in 0..4 {
        pushes.expect(PushAlert::Message, 1).await;
    }
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn waiting_to_retry_holds_up_nothing() {
    const AN_HOUR: &[Duration] = &[Duration::from_secs(3600)];
    let (c, mut pushes) = couple_with_pushes(AN_HOUR).await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    pushes.then(SendOutcome::Transient);
    let first = send_message(&mut court, &c).await;
    expect_message(&mut kaitlyn, &first).await;
    expect_unread(&mut kaitlyn, &c.room_id, 1, None).await;
    pushes.expect(PushAlert::Message, 1).await;

    // The first push now waits an hour. The next message doesn't.
    let second = send_message(&mut court, &c).await;
    expect_message(&mut kaitlyn, &second).await;
    expect_unread(&mut kaitlyn, &c.room_id, 2, None).await;
    pushes.expect(PushAlert::Message, 2).await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_retry_is_dropped_once_the_message_is_read() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let release = pushes.then_held(SendOutcome::Transient);
    let id = send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;

    let mut kaitlyn = c.connect("kaitlyn").await;
    mark_read(&mut kaitlyn, &c.room_id, &id).await;
    // The relay means the read is saved.
    assert_eq!(next_frame(&mut court).await["kind"], "Read");
    release.send(()).unwrap();
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_retry_is_dropped_once_the_message_is_unsent() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let release = pushes.then_held(SendOutcome::Transient);
    let id = send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    unsend(&mut court, &c, &id).await;
    release.send(()).unwrap();
    // The badge goes back down, and nobody hears about the message again.
    pushes.expect(PushAlert::BadgeOnly, 0).await;
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_reaction_is_retried_even_after_everything_is_read() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let release = pushes.then_held(SendOutcome::Transient);
    let id = send_labelled(&mut court, &c.room_id, json!({ "notify": "reaction" })).await;
    pushes.expect(PushAlert::Reaction, 0).await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    mark_read(&mut kaitlyn, &c.room_id, &id).await;
    assert_eq!(next_frame(&mut court).await["kind"], "Read");
    release.send(()).unwrap();
    pushes.expect(PushAlert::Reaction, 0).await;
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_badge_only_push_is_retried_with_the_count_as_it_is_now() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    let id = send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    let release = pushes.then_held(SendOutcome::Transient);
    unsend(&mut court, &c, &id).await;
    pushes.expect(PushAlert::BadgeOnly, 0).await;
    send_message(&mut court, &c).await;
    release.send(()).unwrap();

    let mut got = [pushes.next().await, pushes.next().await].map(|p| (p.alert, p.badge));
    got.sort_by_key(|(alert, _)| *alert == PushAlert::BadgeOnly);
    assert_eq!(
        got,
        [
            (PushAlert::Message, Some(1)),
            (PushAlert::BadgeOnly, Some(1))
        ]
    );
}

#[file_serial(db)]
#[tokio::test]
async fn only_the_phone_that_failed_is_retried() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    register(&c, c.kait_id, "kait-ipad", "ipadTOKEN").await;
    let mut court = c.connect("court").await;
    pushes.then(SendOutcome::Transient);
    send_message(&mut court, &c).await;
    let failed = pushes.next().await.token;
    let delivered = pushes.next().await.token;
    assert_ne!(failed, delivered);
    assert_eq!(pushes.next().await.token, failed);
    pushes.expect_none().await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_dead_token_is_deleted_and_not_retried() {
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;
    pushes.then(SendOutcome::DropToken);
    send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    pushes.expect_none().await;
    let left = tokens_for_account(c.store.pool(), c.kait_id).await.unwrap();
    assert!(left.is_empty(), "{left:?}");
}

/// Register a phone the way the app does, over its socket. The `Unread` answer
/// to the Subscribe after it means the server has handled both.
async fn register_over_socket(sock: &mut Ws, c: &Couple, device_id: &str, token: &str) {
    send_json(
        sock,
        json!({
            "kind": "RegisterPush",
            "device_id": device_id,
            "apns_token": token,
            "environment": "sandbox",
        }),
    )
    .await;
    send_json(
        sock,
        json!({ "kind": "Subscribe", "room_id": c.room_id, "since_message_id": "7ZZ" }),
    )
    .await;
    assert_eq!(next_frame(sock).await["kind"], "Unread");
}

#[file_serial(db)]
#[tokio::test]
async fn a_phone_signed_into_another_account_gets_no_more_of_the_firsts_pushes() {
    // Kaitlyn signed out offline, so the server never heard. Then court signed
    // in on that phone.
    let (c, mut pushes) = couple_with_pushes(NO_WAIT).await;
    let mut court = c.connect("court").await;

    // One of kaitlyn's pushes is being retried at that moment.
    let release = pushes.then_held(SendOutcome::Transient);
    send_message(&mut court, &c).await;
    assert_eq!(pushes.next().await.token, "kaitTOKEN");
    register_over_socket(&mut court, &c, "kait-dev", "kaitTOKEN").await;
    release.send(()).unwrap();
    pushes.expect_none().await;

    // And nothing new of hers goes there either.
    send_message(&mut court, &c).await;
    pushes.expect_none().await;

    // It gets court's pushes now.
    let mut kaitlyn = c.connect("kaitlyn").await;
    send_message(&mut kaitlyn, &c).await;
    assert_eq!(pushes.next().await.token, "kaitTOKEN");
}

/// The couple on a server whose queries fail after 100 ms of waiting for a
/// lock, so a test can make counting fail by locking `messages`.
async fn couple_that_can_fail_to_count() -> (Couple, Pushes) {
    let url = format!("{}?options=-c%20lock_timeout%3D100ms", db_url());
    let impatient = Store::connect(&url).await.unwrap();
    let pushes = Pushes::new();
    let fake = pushes.fake.clone();
    let c = Couple::with_app(|_| build_app_with_push_retries(Some(impatient), Some(fake), NO_WAIT))
        .await;
    register(&c, c.kait_id, "kait-dev", "kaitTOKEN").await;
    (c, pushes)
}

/// Make every read of `messages` fail until the transaction is dropped.
async fn lock_messages(c: &Couple) -> sqlx::Transaction<'static, sqlx::Postgres> {
    let mut tx = c.store.pool().begin().await.unwrap();
    sqlx::query("LOCK TABLE messages IN ACCESS EXCLUSIVE MODE")
        .execute(&mut *tx)
        .await
        .unwrap();
    tx
}

#[file_serial(db)]
#[tokio::test]
async fn a_push_goes_out_without_a_badge_when_counting_fails() {
    let (c, mut pushes) = couple_that_can_fail_to_count().await;
    let mut court = c.connect("court").await;
    let release = pushes.then_held(SendOutcome::Transient);
    send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;

    let lock = lock_messages(&c).await;
    release.send(()).unwrap();
    let got = pushes.next().await;
    assert_eq!((got.alert, got.badge), (PushAlert::Message, None));
    lock.rollback().await.unwrap();
}

#[file_serial(db)]
#[tokio::test]
async fn a_badge_only_push_waits_until_there_is_a_count_to_send() {
    let (c, mut pushes) = couple_that_can_fail_to_count().await;
    let mut court = c.connect("court").await;
    let id = send_message(&mut court, &c).await;
    pushes.expect(PushAlert::Message, 1).await;
    let release = pushes.then_held(SendOutcome::Transient);
    unsend(&mut court, &c, &id).await;
    pushes.expect(PushAlert::BadgeOnly, 0).await;

    // Every retry finds it can't count. An empty push would be pointless.
    let lock = lock_messages(&c).await;
    release.send(()).unwrap();
    pushes.expect_none().await;
    lock.rollback().await.unwrap();
}
