//! A refused `Send` names the message it refused, so the app can mark that one
//! as failed instead of showing it as still sending forever.

use base64::{engine::general_purpose::STANDARD as B64, Engine};
use ed25519_dalek::SigningKey;
use futures::SinkExt;
use serial_test::file_serial;
use tokio_tungstenite::tungstenite::Message as WsMessage;

mod common;
use common::{drain_rooms, fresh_store, handshake_as, insert_account, next_frame, spawn_server};

fn x25519_b64(username: &str) -> String {
    let mut x = [0u8; 32];
    x[..username.len()].copy_from_slice(username.as_bytes());
    B64.encode(x)
}

#[file_serial(db)]
#[tokio::test]
async fn a_refused_send_names_its_client_msg_id() {
    let store = fresh_store().await;
    let court_sk = SigningKey::from_bytes(&[1u8; 32]);
    let kait_sk = SigningKey::from_bytes(&[2u8; 32]);
    insert_account(&store, "court", &court_sk.verifying_key()).await;
    insert_account(&store, "kaitlyn", &kait_sk.verifying_key()).await;
    let (court_id,): (i64,) = sqlx::query_as("SELECT id FROM accounts WHERE username = 'court'")
        .fetch_one(store.pool())
        .await
        .unwrap();
    let (kait_id,): (i64,) = sqlx::query_as("SELECT id FROM accounts WHERE username = 'kaitlyn'")
        .fetch_one(store.pool())
        .await
        .unwrap();
    littlelove_api::rooms::set_partner_link(store.pool(), court_id, kait_id)
        .await
        .unwrap();
    let room_id = littlelove_api::rooms::create_room_with_members(
        store.pool(),
        court_id,
        Some(kait_id),
        String::new(),
    )
    .await
    .unwrap();

    let addr = spawn_server(Some(store.clone())).await;
    let mut court = handshake_as(addr, "court", &court_sk).await;
    drain_rooms(&mut court).await;

    let kait = x25519_b64("kaitlyn");
    let too_large = "x".repeat(98_305);
    for (room, key, body, code) in [
        (
            room_id.as_str(),
            kait.as_str(),
            too_large.as_str(),
            "BodyTooLarge",
        ),
        ("no-such-room", kait.as_str(), "ct", "UnknownRoom"),
        (room_id.as_str(), "someone-else", "ct", "FanOutMismatch"),
    ] {
        let client_msg_id = uuid::Uuid::new_v4().to_string();
        court
            .send(WsMessage::Text(
                serde_json::json!({
                    "kind": "Send",
                    "room_id": room,
                    "bodies": { key: body },
                    "client_msg_id": client_msg_id,
                })
                .to_string(),
            ))
            .await
            .unwrap();
        let error = next_frame(&mut court).await;
        assert_eq!(error["kind"], "Error", "{error}");
        assert_eq!(error["code"], code, "{error}");
        assert_eq!(error["client_msg_id"], client_msg_id, "{error}");
        // The delete sheet takes any error naming its room for its own answer.
        assert!(error.get("room_id").is_none(), "{error}");
    }
}
