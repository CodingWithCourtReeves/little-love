#![allow(dead_code)]

use std::net::SocketAddr;

use axum::{
    routing::{get, post},
    Router,
};
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use ed25519_dalek::{Signer, SigningKey, VerifyingKey};
use futures::{SinkExt, StreamExt};
use littlelove_api::{
    accounts::{create_account, get_account_by_username},
    config::R2Config,
    invites::preview_invite,
    notify::Notify,
    r2::R2Presigner,
    routing::Routing,
    store::Store,
    well_known::{apple_app_site_association, pair_landing},
    ws::{ws_handler, AppState},
};
use littlelove_crypto::sig::{challenge_signing_input, invite_consume_signing_input};
use tokio::net::TcpListener;
use tokio_tungstenite::{
    connect_async, tungstenite::Message as WsMessage, MaybeTlsStream, WebSocketStream,
};

pub type Ws = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;

pub fn db_url() -> String {
    std::env::var("DATABASE_URL").expect("DATABASE_URL must be set; run via dev-up")
}

pub async fn fresh_store() -> Store {
    let store = Store::connect(&db_url()).await.expect("connect");
    // Order matters: messages and room_members FK rooms; invites FK accounts.
    // Truncate the dependent tables first, then the parents, with CASCADE on
    // accounts and rooms to catch anything we missed.
    for table in [
        // CASCADE reaches account_profiles, which FK-references attachments.
        "TRUNCATE TABLE attachments CASCADE",
        "TRUNCATE TABLE messages",
        "TRUNCATE TABLE room_members",
        "TRUNCATE TABLE rooms CASCADE",
        "TRUNCATE TABLE invites",
        "TRUNCATE TABLE accounts RESTART IDENTITY CASCADE",
    ] {
        sqlx::query(table)
            .execute(store.pool())
            .await
            .unwrap_or_else(|e| panic!("{table}: {e}"));
    }
    store
}

pub fn test_presigner() -> R2Presigner {
    R2Presigner::new(&R2Config {
        account_id: "acct123".into(),
        bucket: "littlelove-media".into(),
        access_key_id: "AKIDEXAMPLE".into(),
        secret_access_key: "secretexample".into(),
        endpoint: None,
    })
    .unwrap()
}

pub fn build_app_with_push(
    store: Option<Store>,
    push: Option<std::sync::Arc<dyn littlelove_api::push::PushSender>>,
) -> Router {
    router(app_state(store, push, Notify::default()))
}

/// The server's state, with its retry timings chosen by the test so retries
/// don't take real seconds.
pub fn app_state(
    store: Option<Store>,
    push: Option<std::sync::Arc<dyn littlelove_api::push::PushSender>>,
    notify: Notify,
) -> AppState {
    AppState {
        routing: Routing::new(),
        store,
        r2: Some(test_presigner()),
        push,
        turn: None,
        http: reqwest::Client::new(),
        pending_calls: std::sync::Arc::new(littlelove_api::calls::PendingCalls::new()),
        notify: std::sync::Arc::new(notify),
    }
}

pub fn router(state: AppState) -> Router {
    Router::new()
        .route("/accounts", post(create_account))
        .route(
            "/accounts/by-username/:username",
            get(get_account_by_username),
        )
        .route("/invites/:code/preview", post(preview_invite))
        .route(
            "/.well-known/apple-app-site-association",
            get(apple_app_site_association),
        )
        .route("/pair/:token", get(pair_landing))
        .route("/ws", get(ws_handler))
        .with_state(state)
}

pub fn build_app(store: Option<Store>) -> Router {
    build_app_with_push(store, None)
}

pub async fn spawn_server_with_push(
    store: Option<Store>,
    push: Option<std::sync::Arc<dyn littlelove_api::push::PushSender>>,
) -> SocketAddr {
    spawn_app(build_app_with_push(store, push)).await
}

/// Serve `app` on a free local port.
pub async fn spawn_app(app: Router) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    addr
}

pub async fn spawn_server(store: Option<Store>) -> SocketAddr {
    spawn_server_with_push(store, None).await
}

pub fn signing_key_from_seed(seed: [u8; 32]) -> SigningKey {
    SigningKey::from_bytes(&seed)
}

pub fn ed_pub_b64(sk: &SigningKey) -> String {
    B64.encode(sk.verifying_key().to_bytes())
}

/// Sign the **domain-separated** Challenge input (spec §8.5.1) and return
/// the base64 of the signature. Tests must use this — signing the bare
/// nonce will produce a sig that the server rejects.
pub fn sign_nonce_b64(sk: &SigningKey, nonce: &[u8]) -> String {
    let input = challenge_signing_input(nonce);
    let sig = sk.sign(&input).to_bytes();
    B64.encode(sig)
}

/// Insert an account row directly via SQL (skips REST round-trip).
/// `x25519_pub` is filled with deterministic bytes derived from the username
/// so room peers have distinguishable x25519_pubs in the wire output.
pub async fn insert_account(store: &Store, username: &str, vk: &VerifyingKey) {
    let mut x = [0u8; 32];
    for (i, b) in username.bytes().enumerate().take(32) {
        x[i] = b;
    }
    sqlx::query("INSERT INTO accounts (username, ed25519_pub, x25519_pub) VALUES ($1, $2, $3)")
        .bind(username)
        .bind(vk.to_bytes().to_vec())
        .bind(x.to_vec())
        .execute(store.pool())
        .await
        .unwrap();
}

/// Seed two humans with no partner link set. Returns `(a_id, b_id)`.
pub async fn seed_two_humans(store: &Store) -> (i64, i64) {
    let pool = store.pool();
    let (a,): (i64,) = sqlx::query_as(
        "INSERT INTO accounts (username, ed25519_pub, x25519_pub)
         VALUES ('court', $1, $2) RETURNING id",
    )
    .bind(vec![10u8; 32])
    .bind(vec![11u8; 32])
    .fetch_one(pool)
    .await
    .unwrap();
    let (b,): (i64,) = sqlx::query_as(
        "INSERT INTO accounts (username, ed25519_pub, x25519_pub)
         VALUES ('kaitlyn', $1, $2) RETURNING id",
    )
    .bind(vec![20u8; 32])
    .bind(vec![21u8; 32])
    .fetch_one(pool)
    .await
    .unwrap();
    (a, b)
}

/// Seed three humans with no partner link set. Returns `(a_id, b_id, c_id)`.
pub async fn seed_three_humans(store: &Store) -> (i64, i64, i64) {
    let (a, b) = seed_two_humans(store).await;
    let (c,): (i64,) = sqlx::query_as(
        "INSERT INTO accounts (username, ed25519_pub, x25519_pub)
         VALUES ('riley', $1, $2) RETURNING id",
    )
    .bind(vec![40u8; 32])
    .bind(vec![41u8; 32])
    .fetch_one(store.pool())
    .await
    .unwrap();
    (a, b, c)
}

/// Seed a shared room with three humans:
/// - `court` + `kaitlyn` (monogamy partners)
/// - `riley` (a third co-member, no partner link)
/// - a room with all 3 members.
///
/// Returns `(court_id, kaitlyn_id, riley_id, room_id)`.
pub async fn seed_trio_room(store: &Store) -> (i64, i64, i64, String) {
    let pool = store.pool();

    let (court_id,): (i64,) = sqlx::query_as(
        "INSERT INTO accounts (username, ed25519_pub, x25519_pub)
         VALUES ('court', $1, $2) RETURNING id",
    )
    .bind(vec![10u8; 32])
    .bind(vec![11u8; 32])
    .fetch_one(pool)
    .await
    .unwrap();

    let (kait_id,): (i64,) = sqlx::query_as(
        "INSERT INTO accounts (username, ed25519_pub, x25519_pub)
         VALUES ('kaitlyn', $1, $2) RETURNING id",
    )
    .bind(vec![20u8; 32])
    .bind(vec![21u8; 32])
    .fetch_one(pool)
    .await
    .unwrap();

    sqlx::query("UPDATE accounts SET partner_account_id = $1 WHERE id = $2")
        .bind(kait_id)
        .bind(court_id)
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("UPDATE accounts SET partner_account_id = $1 WHERE id = $2")
        .bind(court_id)
        .bind(kait_id)
        .execute(pool)
        .await
        .unwrap();

    let (riley_id,): (i64,) = sqlx::query_as(
        "INSERT INTO accounts (username, ed25519_pub, x25519_pub)
         VALUES ('riley', $1, $2) RETURNING id",
    )
    .bind(vec![30u8; 32])
    .bind(vec![31u8; 32])
    .fetch_one(pool)
    .await
    .unwrap();

    let room_id = ulid::Ulid::new().to_string();
    sqlx::query("INSERT INTO rooms (id, name) VALUES ($1, '')")
        .bind(&room_id)
        .execute(pool)
        .await
        .unwrap();
    for who in [court_id, kait_id, riley_id] {
        sqlx::query("INSERT INTO room_members (room_id, account_id) VALUES ($1, $2)")
            .bind(&room_id)
            .bind(who)
            .execute(pool)
            .await
            .unwrap();
    }

    (court_id, kait_id, riley_id, room_id)
}

/// Seed the couple `court` + `kaitlyn` (partner-linked) plus a shared room
/// with exactly the two of them — the real product topology. Returns
/// `(court_id, kaitlyn_id, room_id)`.
pub async fn seed_couple_room(store: &Store) -> (i64, i64, String) {
    let pool = store.pool();
    let (court_id, kait_id) = seed_two_humans(store).await;
    sqlx::query("UPDATE accounts SET partner_account_id = $1 WHERE id = $2")
        .bind(kait_id)
        .bind(court_id)
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("UPDATE accounts SET partner_account_id = $1 WHERE id = $2")
        .bind(court_id)
        .bind(kait_id)
        .execute(pool)
        .await
        .unwrap();
    let room_id = ulid::Ulid::new().to_string();
    sqlx::query("INSERT INTO rooms (id, name) VALUES ($1, '')")
        .bind(&room_id)
        .execute(pool)
        .await
        .unwrap();
    for who in [court_id, kait_id] {
        sqlx::query("INSERT INTO room_members (room_id, account_id) VALUES ($1, $2)")
            .bind(&room_id)
            .bind(who)
            .execute(pool)
            .await
            .unwrap();
    }
    (court_id, kait_id, room_id)
}

/// The base64 x25519 key `insert_account` gives `username`: the key its copy of
/// a `Send` body goes under.
pub fn x25519_b64(username: &str) -> String {
    let mut x = [0u8; 32];
    for (i, b) in username.bytes().enumerate().take(32) {
        x[i] = b;
    }
    B64.encode(x)
}

/// `court` + `kaitlyn`, paired, with one shared room, and a server they can
/// connect to. Nobody is connected yet.
pub struct Couple {
    pub store: Store,
    pub addr: SocketAddr,
    pub court_id: i64,
    pub kait_id: i64,
    pub room_id: String,
}

fn couple_key(username: &str) -> SigningKey {
    SigningKey::from_bytes(&[username.len() as u8; 32])
}

impl Couple {
    /// Truncates the database, then seeds it. `app` builds the server.
    pub async fn with_app(app: impl FnOnce(Store) -> Router) -> Self {
        let store = fresh_store().await;
        for name in ["court", "kaitlyn"] {
            insert_account(&store, name, &couple_key(name).verifying_key()).await;
        }
        let court_id = account_id(&store, "court").await;
        let kait_id = account_id(&store, "kaitlyn").await;
        littlelove_api::rooms::set_partner_link(store.pool(), court_id, kait_id)
            .await
            .unwrap();
        let addr = spawn_app(app(store.clone())).await;
        let mut couple = Self {
            store,
            addr,
            court_id,
            kait_id,
            room_id: String::new(),
        };
        couple.room_id = couple.new_room("").await;
        couple
    }

    pub async fn new() -> Self {
        Self::with_app(|store| build_app(Some(store))).await
    }

    /// Another room the two of them share.
    pub async fn new_room(&self, name: &str) -> String {
        littlelove_api::rooms::create_room_with_members(
            self.store.pool(),
            self.court_id,
            Some(self.kait_id),
            name.to_string(),
        )
        .await
        .unwrap()
    }

    /// A new session for `username`, past its `Rooms` frame.
    pub async fn connect(&self, username: &str) -> Ws {
        let mut sock = handshake_as(self.addr, username, &couple_key(username)).await;
        drain_rooms(&mut sock).await;
        sock
    }
}

async fn account_id(store: &Store, username: &str) -> i64 {
    let (id,): (i64,) = sqlx::query_as("SELECT id FROM accounts WHERE username = $1")
        .bind(username)
        .fetch_one(store.pool())
        .await
        .unwrap();
    id
}

/// Send one client frame.
pub async fn send_json(sock: &mut Ws, frame: serde_json::Value) {
    sock.send(WsMessage::Text(frame.to_string())).await.unwrap();
}

/// A `Send` from one of the couple, with a copy for each of them, plus whatever
/// `labels` holds (`notify`, `unsends`). Waits for the sender's own copy, so
/// the message is stored when this returns, and returns its id.
pub async fn send_labelled(sock: &mut Ws, room_id: &str, labels: serde_json::Value) -> String {
    let client_msg_id = uuid::Uuid::new_v4().to_string();
    let mut frame = serde_json::json!({
        "kind": "Send",
        "room_id": room_id,
        "bodies": { x25519_b64("court"): "ct", x25519_b64("kaitlyn"): "ct" },
        "client_msg_id": client_msg_id,
    });
    for (key, value) in labels.as_object().unwrap() {
        frame[key] = value.clone();
    }
    send_json(sock, frame).await;
    let echo = next_frame(sock).await;
    assert_eq!(echo["client_msg_id"], client_msg_id, "{echo}");
    echo["id"].as_str().unwrap().to_string()
}

pub async fn mark_read(sock: &mut Ws, room_id: &str, up_to: &str) {
    send_json(
        sock,
        serde_json::json!({ "kind": "MarkRead", "room_id": room_id, "up_to_message_id": up_to }),
    )
    .await;
}

/// The next frame must be this `Message`.
pub async fn expect_message(sock: &mut Ws, id: &str) {
    let f = next_frame(sock).await;
    assert_eq!(f["kind"], "Message", "{f}");
    assert_eq!(f["id"], id, "{f}");
}

/// The next frame must be exactly this `Unread`, extra fields included.
pub async fn expect_unread(sock: &mut Ws, room_id: &str, count: i64, read_up_to: Option<&str>) {
    let mut want = serde_json::json!({ "kind": "Unread", "room_id": room_id, "count": count });
    if let Some(id) = read_up_to {
        want["read_up_to"] = id.into();
    }
    assert_eq!(next_frame(sock).await, want);
}

/// Nothing (but presence and heartbeats) arrives for a while.
pub async fn expect_silence(sock: &mut Ws) {
    let quiet = tokio::time::timeout(std::time::Duration::from_millis(300), next_frame(sock)).await;
    assert!(quiet.is_err(), "expected no frame, got {quiet:?}");
}

/// A second connection to the test database whose queries fail after 100 ms of
/// waiting for a lock. With [`lock_messages`] a test can make counting fail.
pub async fn impatient_store() -> Store {
    let url = format!("{}?options=-c%20lock_timeout%3D100ms", db_url());
    Store::connect(&url).await.unwrap()
}

/// Returns once some query on this database is waiting for a lock.
pub async fn wait_until_a_query_is_blocked(store: &Store) {
    for _ in 0..500 {
        let (blocked,): (bool,) = sqlx::query_as(
            "SELECT EXISTS (SELECT 1 FROM pg_stat_activity
             WHERE datname = current_database() AND wait_event_type = 'Lock')",
        )
        .fetch_one(store.pool())
        .await
        .unwrap();
        if blocked {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    panic!("no query is waiting for a lock");
}

/// Make every other use of `messages` wait until the transaction ends.
pub async fn lock_messages(store: &Store) -> sqlx::Transaction<'static, sqlx::Postgres> {
    let mut tx = store.pool().begin().await.unwrap();
    sqlx::query("LOCK TABLE messages IN ACCESS EXCLUSIVE MODE")
        .execute(&mut *tx)
        .await
        .unwrap();
    tx
}

/// Sign the **domain-separated** ConsumeInvite input (spec §8.5.1) over the
/// canonical 32-byte token. Returns base64 of the signature.
pub fn sign_invite_consume_b64(sk: &SigningKey, canonical_token: &[u8]) -> String {
    let input = invite_consume_signing_input(canonical_token);
    let sig = sk.sign(&input).to_bytes();
    B64.encode(sig)
}

/// Read the next meaningful WS text frame as JSON, skipping async `Presence`
/// frames and heartbeat Ping/Pong. Panics on any other non-text item.
pub async fn next_frame(sock: &mut Ws) -> serde_json::Value {
    loop {
        let next = tokio::time::timeout(std::time::Duration::from_secs(10), sock.next())
            .await
            .expect("timed out waiting for a frame (10s)")
            .expect("stream open")
            .expect("recv ok");
        let text = match next {
            WsMessage::Text(t) => t,
            // Heartbeat control frames aren't test payload.
            WsMessage::Ping(_) | WsMessage::Pong(_) => continue,
            other => panic!("expected text, got {other:?}"),
        };
        let v: serde_json::Value = serde_json::from_str(&text).expect("valid JSON");
        // `Presence` is async and can interleave at any point; skip it as noise.
        if v["kind"] == "Presence" {
            continue;
        }
        return v;
    }
}

/// Consume the immediate post-Authenticated `Rooms` frame (which every
/// handshake_as session receives). Tests use this to skip past it before
/// awaiting handler-specific responses.
pub async fn drain_rooms(sock: &mut Ws) -> serde_json::Value {
    let v = next_frame(sock).await;
    assert_eq!(v["kind"], "Rooms", "expected initial Rooms frame, got {v}");
    v
}

/// Open a WS connection and complete the Challenge → Identify → Authenticated handshake.
pub async fn handshake_as(addr: SocketAddr, username: &str, sk: &SigningKey) -> Ws {
    let url = format!("ws://{addr}/ws");
    let (mut sock, _) = connect_async(url).await.unwrap();

    let challenge_text = match sock.next().await.unwrap().unwrap() {
        WsMessage::Text(t) => t,
        other => panic!("expected Challenge text, got {other:?}"),
    };
    let challenge: serde_json::Value = serde_json::from_str(&challenge_text).unwrap();
    assert_eq!(challenge["kind"], "Challenge");
    let nonce = B64.decode(challenge["nonce"].as_str().unwrap()).unwrap();

    let signature = sign_nonce_b64(sk, &nonce);
    let identify = serde_json::json!({
        "kind": "Identify",
        "username": username,
        "signature": signature,
    });
    sock.send(WsMessage::Text(identify.to_string()))
        .await
        .unwrap();

    let auth_text = match sock.next().await.unwrap().unwrap() {
        WsMessage::Text(t) => t,
        other => panic!("expected Authenticated, got {other:?}"),
    };
    let auth: serde_json::Value = serde_json::from_str(&auth_text).unwrap();
    assert_eq!(
        auth["kind"], "Authenticated",
        "handshake should succeed: {auth_text}"
    );

    sock
}
