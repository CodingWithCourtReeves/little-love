//! Migration 0018: `messages.counts` and the partial index the unread count
//! uses.

use serial_test::file_serial;

mod common;

#[file_serial(db)]
#[tokio::test]
async fn messages_counts_is_not_null_and_defaults_to_true() {
    let store = common::fresh_store().await;
    let (data_type, nullable, default): (String, String, Option<String>) = sqlx::query_as(
        "SELECT data_type, is_nullable, column_default
         FROM information_schema.columns
         WHERE table_name = 'messages' AND column_name = 'counts'",
    )
    .fetch_one(store.pool())
    .await
    .expect("messages.counts column must exist");
    assert_eq!(data_type, "boolean");
    assert_eq!(nullable, "NO");
    assert_eq!(default.as_deref(), Some("true"));
}

#[file_serial(db)]
#[tokio::test]
async fn unread_count_index_covers_only_unread_counting_rows() {
    let store = common::fresh_store().await;
    let (def,): (String,) = sqlx::query_as(
        "SELECT indexdef FROM pg_indexes
         WHERE tablename = 'messages' AND indexname = 'messages_recipient_counting_idx'",
    )
    .fetch_one(store.pool())
    .await
    .expect("messages_recipient_counting_idx must exist");
    assert!(def.contains("(recipient_account_id, room_id)"), "{def}");
    assert!(
        def.contains("WHERE ((read_at IS NULL) AND counts)"),
        "{def}"
    );
}
