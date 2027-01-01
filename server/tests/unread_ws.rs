//! The server's unread count, as the app sees it: `Unread` frames after
//! Subscribe, Send, unsend and MarkRead, to every session of the account.

use serde_json::json;
use serial_test::file_serial;

use std::time::Duration;
use tokio::sync::mpsc;

use littlelove_api::notify::{send_unread, Notify, Target};
use littlelove_api::wire::RoomServerFrame;
use littlelove_api::ws::AppState;

mod common;
use common::{
    app_state, expect_message, expect_silence, expect_unread, impatient_store, lock_messages,
    mark_read, next_frame, router, send_json, send_labelled, Couple, Ws,
};

/// A plain message, labelled the way the app labels one.
fn message() -> serde_json::Value {
    json!({ "notify": "message" })
}

/// `from` sends a message in `room_id` and `to` hears it, which leaves `to`
/// with `unread` there. Waiting for that count matters: one still on its way
/// would reach any session `to` opens next.
async fn message_arrives(from: &mut Ws, to: &mut Ws, room_id: &str, unread: i64) -> String {
    let id = send_labelled(from, room_id, message()).await;
    expect_message(to, &id).await;
    expect_unread(to, room_id, unread, None).await;
    id
}

fn unsend_of(id: &str) -> serde_json::Value {
    json!({ "notify": "silent", "unsends": id })
}

#[file_serial(db)]
#[tokio::test]
async fn a_message_is_followed_by_the_new_count_on_every_session() {
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let mut phone = c.connect("kaitlyn").await;
    let mut ipad = c.connect("kaitlyn").await;

    for count in 1..=2 {
        let id = send_labelled(&mut court, &c.room_id, message()).await;
        for sock in [&mut phone, &mut ipad] {
            expect_message(sock, &id).await;
            expect_unread(sock, &c.room_id, count, None).await;
        }
    }
    // Your own message changes nothing for you.
    expect_silence(&mut court).await;
}

#[file_serial(db)]
#[tokio::test]
async fn reactions_and_silent_sends_do_not_count_and_send_no_unread() {
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;

    for notify in ["reaction", "silent"] {
        let id = send_labelled(&mut court, &c.room_id, json!({ "notify": notify })).await;
        expect_message(&mut kaitlyn, &id).await;
        expect_silence(&mut kaitlyn).await;
    }
    let id = send_labelled(&mut court, &c.room_id, message()).await;
    expect_message(&mut kaitlyn, &id).await;
    expect_unread(&mut kaitlyn, &c.room_id, 1, None).await;
}

#[file_serial(db)]
#[tokio::test]
async fn a_send_with_no_label_or_an_unknown_one_counts_as_a_message() {
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;

    let labels = [
        json!({}),
        json!({ "notify": "sparkle" }),
        json!({ "notify": null }),
    ];
    for (i, label) in labels.into_iter().enumerate() {
        let id = send_labelled(&mut court, &c.room_id, label).await;
        expect_message(&mut kaitlyn, &id).await;
        expect_unread(&mut kaitlyn, &c.room_id, i as i64 + 1, None).await;
    }
}

#[file_serial(db)]
#[tokio::test]
async fn subscribe_ends_with_that_rooms_count() {
    let c = Couple::new().await;
    let other = c.new_room("other").await;
    let mut court = c.connect("court").await;
    let mut ipad = c.connect("kaitlyn").await;
    let first = message_arrives(&mut court, &mut ipad, &c.room_id, 1).await;
    let edit = send_labelled(&mut court, &c.room_id, json!({ "notify": "silent" })).await;
    expect_message(&mut ipad, &edit).await;
    message_arrives(&mut court, &mut ipad, &other, 1).await;
    message_arrives(&mut court, &mut ipad, &other, 2).await;

    // A phone that was offline until now.
    let mut kaitlyn = c.connect("kaitlyn").await;
    send_json(
        &mut kaitlyn,
        json!({ "kind": "Subscribe", "room_id": c.room_id, "since_message_id": null }),
    )
    .await;
    expect_message(&mut kaitlyn, &first).await;
    expect_message(&mut kaitlyn, &edit).await;
    expect_unread(&mut kaitlyn, &c.room_id, 1, None).await;
}

#[file_serial(db)]
#[tokio::test]
async fn subscribe_sends_a_count_of_zero() {
    // A phone that read everything on another device has to hear it's at 0.
    let c = Couple::new().await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    send_json(
        &mut kaitlyn,
        json!({ "kind": "Subscribe", "room_id": c.room_id, "since_message_id": null }),
    )
    .await;
    expect_unread(&mut kaitlyn, &c.room_id, 0, None).await;
}

#[file_serial(db)]
#[tokio::test]
async fn mark_read_is_always_answered_on_every_session_with_what_is_left() {
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let mut phone = c.connect("kaitlyn").await;
    let mut ids = Vec::new();
    for unread in 1..=3 {
        ids.push(message_arrives(&mut court, &mut phone, &c.room_id, unread).await);
    }

    let mut ipad = c.connect("kaitlyn").await;
    // The second time changes nothing and is still answered: the app repeats a
    // read until it hears that the server has it.
    for _ in 0..2 {
        mark_read(&mut phone, &c.room_id, &ids[1]).await;
        for sock in [&mut phone, &mut ipad] {
            expect_unread(sock, &c.room_id, 1, Some(&ids[1])).await;
        }
    }
    mark_read(&mut phone, &c.room_id, &ids[2]).await;
    expect_unread(&mut phone, &c.room_id, 0, Some(&ids[2])).await;
}

#[file_serial(db)]
#[tokio::test]
async fn mark_read_outside_the_room_is_not_answered_with_a_count() {
    let c = Couple::new().await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    mark_read(&mut kaitlyn, "01ROOMTHATDOESNOTEXIST000", "01J").await;
    let f = next_frame(&mut kaitlyn).await;
    assert_eq!(f["code"], "UnknownRoom", "{f}");
    expect_silence(&mut kaitlyn).await;
}

#[file_serial(db)]
#[tokio::test]
async fn mark_read_still_relays_rows_that_do_not_count() {
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let text = message_arrives(&mut court, &mut kaitlyn, &c.room_id, 1).await;
    let reaction = send_labelled(&mut court, &c.room_id, json!({ "notify": "reaction" })).await;
    expect_message(&mut kaitlyn, &reaction).await;

    mark_read(&mut kaitlyn, &c.room_id, &reaction).await;
    expect_unread(&mut kaitlyn, &c.room_id, 0, Some(&reaction)).await;

    let read = next_frame(&mut court).await;
    assert_eq!(read["kind"], "Read", "{read}");
    let mut ids: Vec<&str> = read["message_ids"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap())
        .collect();
    ids.sort_unstable();
    let mut want = [text.as_str(), reaction.as_str()];
    want.sort_unstable();
    assert_eq!(ids, want);
}

#[file_serial(db)]
#[tokio::test]
async fn unsending_an_unread_message_lowers_the_count() {
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let first = message_arrives(&mut court, &mut kaitlyn, &c.room_id, 1).await;
    message_arrives(&mut court, &mut kaitlyn, &c.room_id, 2).await;

    let unsend = send_labelled(&mut court, &c.room_id, unsend_of(&first)).await;
    expect_message(&mut kaitlyn, &unsend).await;
    expect_unread(&mut kaitlyn, &c.room_id, 1, None).await;
}

#[file_serial(db)]
#[tokio::test]
async fn unsending_a_read_message_changes_no_count() {
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let id = message_arrives(&mut court, &mut kaitlyn, &c.room_id, 1).await;
    mark_read(&mut kaitlyn, &c.room_id, &id).await;
    expect_unread(&mut kaitlyn, &c.room_id, 0, Some(&id)).await;
    let read = next_frame(&mut court).await;
    assert_eq!(read["kind"], "Read", "{read}");

    let unsend = send_labelled(&mut court, &c.room_id, unsend_of(&id)).await;
    expect_message(&mut kaitlyn, &unsend).await;
    expect_silence(&mut kaitlyn).await;
}

#[file_serial(db)]
#[tokio::test]
async fn unsending_the_partners_message_changes_nothing() {
    let c = Couple::new().await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let mut court = c.connect("court").await;
    let hers = message_arrives(&mut kaitlyn, &mut court, &c.room_id, 1).await;

    let forged = send_labelled(&mut court, &c.room_id, unsend_of(&hers)).await;
    // It's delivered like any other silent send, and that's all.
    expect_message(&mut kaitlyn, &forged).await;
    expect_silence(&mut kaitlyn).await;
    expect_silence(&mut court).await;
    assert_eq!(c.store.unread_count(c.court_id).await.unwrap(), 1);
}

#[file_serial(db)]
#[tokio::test]
async fn unsending_through_another_room_changes_nothing() {
    let c = Couple::new().await;
    let other = c.new_room("other").await;
    let mut court = c.connect("court").await;
    let mut kaitlyn = c.connect("kaitlyn").await;
    let id = message_arrives(&mut court, &mut kaitlyn, &c.room_id, 1).await;

    let forged = send_labelled(&mut court, &other, unsend_of(&id)).await;
    expect_message(&mut kaitlyn, &forged).await;
    expect_silence(&mut kaitlyn).await;
    assert_eq!(c.store.unread_count(c.kait_id).await.unwrap(), 1);
}

#[file_serial(db)]
#[tokio::test]
async fn a_refused_unsend_changes_nothing() {
    // Court's own message, but the Send itself is refused (no copy for
    // kaitlyn), so the unsend it carries must not happen either.
    let c = Couple::new().await;
    let mut court = c.connect("court").await;
    let id = send_labelled(&mut court, &c.room_id, message()).await;
    send_json(
        &mut court,
        json!({
            "kind": "Send",
            "room_id": c.room_id,
            "bodies": {},
            "client_msg_id": uuid::Uuid::new_v4().to_string(),
            "notify": "silent",
            "unsends": id,
        }),
    )
    .await;
    let f = next_frame(&mut court).await;
    assert_eq!(f["code"], "FanOutMismatch", "{f}");
    assert_eq!(c.store.unread_count(c.kait_id).await.unwrap(), 1);
}

#[file_serial(db)]
#[tokio::test]
async fn an_unsend_that_cannot_stop_its_target_counting_is_refused_whole() {
    // Otherwise the message is gone from the chat and still on the badge.
    let impatient = impatient_store().await;
    let c = Couple::with_app(|_| router(app_state(Some(impatient), None, Notify::default()))).await;
    let mut court = c.connect("court").await;
    let id = send_labelled(&mut court, &c.room_id, message()).await;

    let mut holding = c.store.pool().begin().await.unwrap();
    sqlx::query("SELECT 1 FROM messages WHERE id = $1 FOR UPDATE")
        .bind(&id)
        .execute(&mut *holding)
        .await
        .unwrap();
    let client_msg_id = uuid::Uuid::new_v4().to_string();
    send_json(
        &mut court,
        json!({
            "kind": "Send",
            "room_id": c.room_id,
            "bodies": { common::x25519_b64("kaitlyn"): "ct", common::x25519_b64("court"): "ct" },
            "client_msg_id": client_msg_id,
            "notify": "silent",
            "unsends": id,
        }),
    )
    .await;
    let f = next_frame(&mut court).await;
    assert_eq!(f["code"], "Internal", "{f}");
    assert_eq!(f["client_msg_id"], client_msg_id, "{f}");
    holding.rollback().await.unwrap();

    let stored = c
        .store
        .messages_for_recipient(&c.room_id, c.kait_id, None)
        .await
        .unwrap();
    assert_eq!(stored.len(), 1, "only the message itself");
    assert_eq!(c.store.unread_count(c.kait_id).await.unwrap(), 1);
}

/// The server's state on a store whose queries fail while `messages` is locked,
/// with kaitlyn's session as a plain channel.
async fn state_that_can_fail_to_count(
    c: &Couple,
    retry_delays: &'static [Duration],
) -> (AppState, Target, mpsc::UnboundedReceiver<RoomServerFrame>) {
    let notify = Notify::new(retry_delays, &[]);
    let state = app_state(Some(impatient_store().await), None, notify);
    let (tx, rx) = mpsc::unbounded_channel();
    state.routing.register("kaitlyn".into(), tx).await;
    let target = Target {
        account_id: c.kait_id,
        username: "kaitlyn".into(),
        room_id: c.room_id.clone(),
    };
    (state, target, rx)
}

async fn next_unread(rx: &mut mpsc::UnboundedReceiver<RoomServerFrame>) -> Option<String> {
    let frame = tokio::time::timeout(Duration::from_secs(5), rx.recv())
        .await
        .expect("an Unread frame should be sent")
        .unwrap();
    match frame {
        RoomServerFrame::Unread {
            count: 0,
            read_up_to,
            ..
        } => read_up_to,
        other => panic!("expected Unread with 0, got {other:?}"),
    }
}

#[file_serial(db)]
#[tokio::test]
async fn a_count_is_made_only_once_it_is_its_turn_to_go_out() {
    // Counting first and waiting after would send the older number last.
    let c = Couple::new().await;
    let (state, target, mut rx) = state_that_can_fail_to_count(&c, &[]).await;
    let someone_elses_turn = state.notify.frame_locks.lock(c.kait_id).await;
    let waiting = {
        let state = state.clone();
        tokio::spawn(async move { send_unread(&state, target, None).await })
    };
    let early = tokio::time::timeout(Duration::from_millis(300), rx.recv()).await;
    assert!(early.is_err(), "it went out of turn: {early:?}");

    let mut court = c.connect("court").await;
    send_labelled(&mut court, &c.room_id, message()).await;
    drop(someone_elses_turn);
    waiting.await.unwrap();
    let frame = rx.recv().await.unwrap();
    assert!(
        matches!(frame, RoomServerFrame::Unread { count: 1, .. }),
        "{frame:?}"
    );
}

#[file_serial(db)]
#[tokio::test]
async fn the_sender_hears_it_was_sent_while_the_count_is_slow() {
    // The app sends again what it never heard back about, and the partner would
    // get it twice.
    let mut notify = None;
    let c = Couple::with_app(|store| {
        let state = app_state(Some(store), None, Notify::default());
        notify = Some(state.notify.clone());
        router(state)
    })
    .await;
    let _slow_count = notify.unwrap().frame_locks.lock(c.kait_id).await;
    let mut court = c.connect("court").await;
    let sent = send_labelled(&mut court, &c.room_id, message());
    tokio::time::timeout(Duration::from_secs(2), sent)
        .await
        .expect("the echo waited for the partner's count");
}

#[file_serial(db)]
#[tokio::test]
async fn an_unread_count_that_failed_is_tried_again() {
    const SOON: &[Duration] = &[Duration::from_millis(1); 50];
    let c = Couple::new().await;
    let (state, target, mut rx) = state_that_can_fail_to_count(&c, SOON).await;
    let lock = lock_messages(&c.store).await;
    send_unread(&state, target, Some("01J".into())).await;
    // Longer than one count takes to fail.
    let early = tokio::time::timeout(Duration::from_millis(300), rx.recv()).await;
    assert!(early.is_err(), "it can't have been counted: {early:?}");
    lock.rollback().await.unwrap();
    assert_eq!(next_unread(&mut rx).await.as_deref(), Some("01J"));
}

#[file_serial(db)]
#[tokio::test]
async fn waiting_to_count_again_holds_up_no_other_count() {
    const AN_HOUR: &[Duration] = &[Duration::from_secs(3600)];
    let c = Couple::new().await;
    let (state, target, mut rx) = state_that_can_fail_to_count(&c, AN_HOUR).await;
    let lock = lock_messages(&c.store).await;
    send_unread(&state, target.clone(), Some("first".into())).await;
    let early = tokio::time::timeout(Duration::from_millis(300), rx.recv()).await;
    assert!(early.is_err(), "it can't have been counted: {early:?}");
    lock.rollback().await.unwrap();

    send_unread(&state, target, Some("second".into())).await;
    assert_eq!(next_unread(&mut rx).await.as_deref(), Some("second"));
}
