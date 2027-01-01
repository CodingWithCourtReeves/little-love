//! Store-level unread counting: only rows that count as a message raise it,
//! reading lowers it, and an unsend stops its target counting, but only for
//! the message's own sender and in its own room.

mod common;

use littlelove_api::store::{MessageRow, Store, Unsend};
use serial_test::file_serial;

const ID1: &str = "01J000000000000000000000AA";
const ID2: &str = "01J000000000000000000000BB";
const ID3: &str = "01J000000000000000000000CC";

/// Store one message the way a real Send does: the partner's row plus the
/// sender's own copy, which must never count for the sender.
async fn send(store: &Store, id: &str, room: &str, from: i64, to: i64, counts: bool) {
    let row = |recipient: i64| MessageRow {
        id: id.to_string(),
        room_id: room.to_string(),
        from_account_id: from,
        recipient_account_id: recipient,
        body: "ct".into(),
        ts: chrono::Utc::now(),
        read: false,
        counts,
    };
    store
        .insert_many(&[row(to), row(from)], None)
        .await
        .unwrap();
}

/// Just the unsend half of a Send. Returns whether it changed a count.
async fn unsend(store: &Store, room: &str, from: i64, id: &str) -> bool {
    let unsend = Unsend {
        room_id: room,
        sender_account_id: from,
        message_id: id,
    };
    store.insert_many(&[], Some(unsend)).await.unwrap()
}

/// A second room for the same couple.
async fn second_room(store: &Store, court: i64, kait: i64) -> String {
    littlelove_api::rooms::create_room_with_members(
        store.pool(),
        court,
        Some(kait),
        "second".into(),
    )
    .await
    .unwrap()
}

#[file_serial(db)]
#[tokio::test]
async fn only_counting_rows_raise_the_unread_count() {
    let store = common::fresh_store().await;
    let (court, kait, room) = common::seed_couple_room(&store).await;
    send(&store, ID1, &room, court, kait, true).await;
    send(&store, ID2, &room, court, kait, false).await;

    assert_eq!(store.unread_count(kait).await.unwrap(), 1);
    assert_eq!(store.unread_count_in_room(kait, &room).await.unwrap(), 1);
    // The sender's own copies never count.
    assert_eq!(store.unread_count(court).await.unwrap(), 0);
    assert_eq!(store.unread_count_in_room(court, &room).await.unwrap(), 0);

    // What was stored is what comes back.
    let rows = store
        .messages_for_recipient(&room, kait, None)
        .await
        .unwrap();
    let counts: Vec<bool> = rows.iter().map(|r| r.counts).collect();
    assert_eq!(counts, [true, false]);
}

#[file_serial(db)]
#[tokio::test]
async fn the_room_count_leaves_out_other_rooms() {
    let store = common::fresh_store().await;
    let (court, kait, room) = common::seed_couple_room(&store).await;
    let other = second_room(&store, court, kait).await;
    send(&store, ID1, &room, court, kait, true).await;
    send(&store, ID2, &other, court, kait, true).await;
    send(&store, ID3, &other, court, kait, true).await;

    assert_eq!(store.unread_count_in_room(kait, &room).await.unwrap(), 1);
    assert_eq!(store.unread_count_in_room(kait, &other).await.unwrap(), 2);
    assert_eq!(store.unread_count(kait).await.unwrap(), 3);
}

#[file_serial(db)]
#[tokio::test]
async fn mark_read_still_flips_rows_that_do_not_count() {
    let store = common::fresh_store().await;
    let (court, kait, room) = common::seed_couple_room(&store).await;
    send(&store, ID1, &room, court, kait, true).await;
    send(&store, ID2, &room, court, kait, false).await;

    let flipped = store.mark_read(&room, kait, ID2).await.unwrap();
    let counted: Vec<bool> = {
        let mut rows = flipped.clone();
        rows.sort_by(|a, b| a.id.cmp(&b.id));
        rows.iter().map(|row| row.counts).collect()
    };
    assert_eq!(counted, [true, false], "{flipped:?}");
    assert_eq!(store.unread_count(kait).await.unwrap(), 0);
}

#[file_serial(db)]
#[tokio::test]
async fn an_unsend_lowers_the_count_once() {
    let store = common::fresh_store().await;
    let (court, kait, room) = common::seed_couple_room(&store).await;
    send(&store, ID1, &room, court, kait, true).await;
    send(&store, ID2, &room, court, kait, true).await;

    assert!(store.is_unread_message(ID1, kait).await.unwrap());
    assert!(unsend(&store, &room, court, ID1).await);
    assert_eq!(store.unread_count(kait).await.unwrap(), 1);
    assert!(!store.is_unread_message(ID1, kait).await.unwrap());
    assert!(store.is_unread_message(ID2, kait).await.unwrap());
    // Still stored: it only stopped counting.
    assert!(store.has_message(ID1, kait).await.unwrap());
    assert!(!store.has_message(ID3, kait).await.unwrap());

    // A repeat changes nothing and says so.
    assert!(!unsend(&store, &room, court, ID1).await);
    assert_eq!(store.unread_count(kait).await.unwrap(), 1);
}

#[file_serial(db)]
#[tokio::test]
async fn an_unsend_reports_no_change_for_a_message_already_read_or_never_counted() {
    let store = common::fresh_store().await;
    let (court, kait, room) = common::seed_couple_room(&store).await;
    send(&store, ID1, &room, court, kait, true).await;
    store.mark_read(&room, kait, ID1).await.unwrap();
    send(&store, ID2, &room, court, kait, false).await;

    assert!(!store.is_unread_message(ID1, kait).await.unwrap());
    assert!(!unsend(&store, &room, court, ID1).await);
    assert!(!unsend(&store, &room, court, ID2).await);
    assert!(!unsend(&store, &room, court, ID3).await);
}

#[file_serial(db)]
#[tokio::test]
async fn an_unsend_ignores_someone_elses_message_and_another_room() {
    let store = common::fresh_store().await;
    let (court, kait, room) = common::seed_couple_room(&store).await;
    let other = second_room(&store, court, kait).await;
    send(&store, ID1, &room, court, kait, true).await;

    // Kaitlyn didn't write it.
    assert!(!unsend(&store, &room, kait, ID1).await);
    // Court did, but not in that room.
    assert!(!unsend(&store, &other, court, ID1).await);
    assert_eq!(store.unread_count(kait).await.unwrap(), 1);
}
