use std::collections::HashMap;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// Default `kind` for a `RegisterPush` frame that omits it (older clients).
fn default_token_kind() -> String {
    crate::push_tokens::KIND_ALERT.to_string()
}

/// Day-1 legacy inbound frames (deprecated; preserved only for the on-disk
/// migration test harness). New v0.2 client frames use the kind-tagged
/// `RoomClientFrame` (see below).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum ClientFrame {
    Msg(MsgPayload),
    Hello(HelloPayload),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HelloPayload {
    pub since: chrono::DateTime<chrono::Utc>,
}

/// Day-1 legacy outbound frames. Kept for compatibility while WT-C-era
/// client tests still consume `type:"msg"` shapes; the new room-scoped
/// `Message` frame lives in `RoomServerFrame`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum ServerFrame {
    Msg(MsgPayload),
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MsgPayload {
    pub id: Uuid,
    pub from: String,
    pub to: String,
    pub body: String,
    pub ts: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub replayed: bool,
}

/// Inbound auth frames (kind-tagged per spec §8.2). Only the Identify frame
/// arrives here; once the client is past the handshake, it sends
/// `RoomClientFrame` shapes.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum AuthClientFrame {
    Identify(IdentifyPayload),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IdentifyPayload {
    pub username: String,
    /// Base64-encoded Ed25519 signature over the domain-separated input
    /// (see spec §3.3 and §8.5.1).
    pub signature: String,
}

/// Outbound auth frames (kind-tagged per spec §8.2). Once a client is
/// authenticated the server starts emitting `RoomServerFrame` shapes.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum AuthServerFrame {
    Challenge { nonce: String },
    Authenticated,
    Error { code: String, message: String },
}

/// What a `Send` is, as far as the recipient's unread count and notification
/// go. It says nothing about the content.
///
/// Read through [`serde_json::Value`] because a derived enum refuses a value it
/// doesn't know, and that would drop the whole `Send`: a lost message.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", from = "serde_json::Value")]
pub enum SendNotify {
    /// Counts as unread and pushes. Also what an absent or unknown value means:
    /// one notification too many beats a message nobody hears about.
    #[default]
    Message,
    /// Pushes "reacted to a message", doesn't count.
    Reaction,
    /// Neither counts nor pushes.
    Silent,
}

impl From<serde_json::Value> for SendNotify {
    fn from(value: serde_json::Value) -> Self {
        match value.as_str() {
            Some("reaction") => Self::Reaction,
            Some("silent") => Self::Silent,
            _ => Self::Message,
        }
    }
}

/// Post-Authenticated client frames (spec §8.2).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum RoomClientFrame {
    CreateInvite,
    ConsumeInvite {
        code: String,
        signature_over_token: String,
    },
    Subscribe {
        room_id: String,
        since_message_id: Option<String>,
    },
    Send {
        room_id: String,
        /// Map from recipient `x25519_pub_b64` to the addressed ciphertext (spec §6.2).
        bodies: HashMap<String, String>,
        client_msg_id: Uuid,
        /// What the recipient should be told. The server can't read the body,
        /// so the sender says. Absent from older apps, which reads as a
        /// message.
        #[serde(default)]
        notify: SendNotify,
        /// The server id of the message this send takes back, so that one
        /// stops counting as unread. Only honoured for the sender's own
        /// message in this room.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        unsends: Option<String>,
    },
    RequestUpload {
        request_id: Uuid,
        room_id: String,
        byte_size: i64,
    },
    RequestDownload {
        blob_key: String,
    },
    CreateRoom {
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        invite_human_partner: bool,
    },
    RenameRoom {
        room_id: String,
        name: String,
    },
    LeaveRoom {
        room_id: String,
    },
    /// Delete a channel for both partners: the room and everything in it.
    /// Refused for the partner chat (the unnamed room). Answered with
    /// `RoomDeleted` to every member, or an `Error` carrying this `room_id`.
    DeleteRoom {
        room_id: String,
    },
    /// Sent when the client opens a chat: acknowledges every message in the
    /// room up to and including `up_to_message_id` as read.
    MarkRead {
        room_id: String,
        up_to_message_id: String,
    },
    /// Register (or refresh) this device's APNs token for the authenticated
    /// account. Sent after the OS grants notification permission and on token
    /// refresh.
    RegisterPush {
        device_id: String,
        apns_token: String,
        environment: String,
        /// `alert` (message banners) or `voip` (PushKit call wake). Named
        /// `token_kind` (not `kind`) because `kind` is the enum's serde tag.
        /// Defaults to `alert` so older clients that omit it keep registering
        /// alert tokens.
        #[serde(default = "default_token_kind")]
        token_kind: String,
    },
    /// Drop this device's APNs token (logout / permission revoked).
    UnregisterPush {
        device_id: String,
    },
    /// Transient typing presence. Relayed to the other room member(s) and
    /// never stored. The client sends `typing:true` while composing and
    /// `typing:false` when it stops (or on send); a short client-side timeout
    /// covers a dropped `typing:false`.
    Typing {
        room_id: String,
        typing: bool,
    },
    /// Ask the server to mint short-lived ICE (STUN/TURN) credentials for a
    /// call. Answered with `CallTurnGrant`. Reuses the authenticated WS rather
    /// than a separate REST surface (mirrors the `RequestUpload` grant pattern).
    CallTurnRequest {
        call_id: String,
    },

    // ── Call signaling (spec §4) ────────────────────────────────────────────
    // All SDP/ICE payloads are opaque ciphertext (encrypted under the per-call
    // sig-key); the server forwards them blind, exactly like message bodies.
    /// Caller → server: start a call. `offer` is the encrypted SDP offer.
    /// `video` marks a video call (vs audio-only) — not secret, only used to
    /// shape the callee's native CallKit screen on a cold wake. Defaults false
    /// so older clients that omit it read as audio.
    CallInvite {
        room_id: String,
        call_id: String,
        offer: String,
        #[serde(default)]
        video: bool,
    },
    /// Callee → server: accept. `answer` is the encrypted SDP answer.
    CallAnswer {
        room_id: String,
        call_id: String,
        answer: String,
    },
    /// Either side → server: a trickled ICE candidate (encrypted).
    CallIce {
        room_id: String,
        call_id: String,
        candidate: String,
    },
    /// Either side → server: end/decline/cancel. `reason` ∈
    /// {hangup, decline, busy, timeout, cancel}.
    CallHangup {
        room_id: String,
        call_id: String,
        reason: String,
    },
    /// Publish my E2EE profile (display name + avatar ref). `envelope` is the
    /// base64 ciphertext, sealed with the pairwise room key; the server stores
    /// it opaquely and relays it to my partner.
    PublishProfile {
        envelope: String,
        #[serde(default)]
        avatar_key: Option<String>,
    },
}

/// Post-Authenticated server frames (spec §8.2).
///
/// `Eq` is intentionally not derived: `CallTurnGrant.ice_servers` carries an
/// arbitrary `serde_json::Value` (the Cloudflare response), which is `PartialEq`
/// but not `Eq`. Nothing keys this enum in a hash/btree set, so `PartialEq`
/// alone suffices.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "kind")]
pub enum RoomServerFrame {
    Rooms {
        rooms: Vec<RoomDetail>,
    },

    InviteCreated {
        code: String,
        qr_png_base64: String,
        expires_at: DateTime<Utc>,
    },

    InviteConsumed {
        room_id: String,
        name: String,
        members: Vec<Member>,
    },

    RoomCreated {
        room_id: String,
        name: String,
        members: Vec<Member>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pending_invite: Option<PendingInvite>,
    },

    RoomRenamed {
        room_id: String,
        name: String,
    },

    MemberLeft {
        room_id: String,
        username: String,
    },

    /// The room is gone for everyone. `deleted_by` is the authenticated
    /// deleter's username, so each phone can tell its own delete from its
    /// partner's.
    RoomDeleted {
        room_id: String,
        deleted_by: String,
    },

    Message {
        id: String,
        room_id: String,
        from: String,
        ts: DateTime<Utc>,
        body: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        replayed: bool,
        /// True on the sender's own self-copy once the partner has read this
        /// message. Set on `Subscribe` replay so double hearts survive a
        /// restart; omitted (false) for unread messages and incoming ones.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        read: bool,
        /// Echoed back to the sender on their own self-copy so the client can
        /// reconcile the optimistic local echo (keyed by this id) with the
        /// authoritative server row. Absent for messages addressed to other
        /// recipients and for replayed history (not persisted).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        client_msg_id: Option<Uuid>,
    },

    /// Relayed to a sender when the partner reads one or more of their
    /// messages. `message_ids` are the ids that just flipped to read.
    Read {
        room_id: String,
        message_ids: Vec<String>,
        reader: String,
    },

    /// Sent to a subscriber on Subscribe: when the newest message they've read in
    /// `room_id` was sent. Restores the app's local unread marker, which can be
    /// lost on the device. Not sent if they've read nothing there. Clients older
    /// than this frame drop it as an unknown kind.
    ReadMarker {
        room_id: String,
        read_up_to: DateTime<Utc>,
    },

    /// How many unread messages the account has in `room_id`: the one count the
    /// app shows. Sent to every session of the account on Subscribe (after the
    /// replay), after every `MarkRead`, and whenever a `Send` or an unsend
    /// changes it. Clients older than this frame drop it as an unknown kind.
    Unread {
        room_id: String,
        count: i64,
        /// Only on the answer to a `MarkRead`: its `up_to_message_id`, so the
        /// app knows that read was saved and can stop repeating it.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        read_up_to: Option<String>,
    },

    /// Relayed presence: `from` is composing (or stopped) in `room_id`. Not
    /// persisted — a fresh subscriber never replays it.
    Typing {
        room_id: String,
        from: String,
        typing: bool,
    },

    /// Partner presence: `user` is now online or offline. Server-authoritative —
    /// derived from the partner's authenticated WS sessions; clients never send
    /// this, and it is delivered only to the user's linked partner. Not
    /// persisted; a fresh connection learns current state on connect.
    /// `last_seen` is the partner's last-session timestamp, sent only when
    /// `online: false` (omitted otherwise).
    Presence {
        user: String,
        online: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        last_seen: Option<DateTime<Utc>>,
    },

    /// Relayed profile: `user` published a new profile. Delivered to the linked
    /// partner on publish and on connect (latest stored). `envelope` is opaque
    /// base64 ciphertext, sealed with the pairwise room key.
    Profile {
        user: String,
        envelope: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        avatar_key: Option<String>,
    },

    UploadGranted {
        request_id: Uuid,
        blob_key: String,
        url: String,
        expires_at: DateTime<Utc>,
    },

    DownloadGranted {
        blob_key: String,
        url: String,
        expires_at: DateTime<Utc>,
    },

    /// Short-lived ICE servers for a call, in response to `CallTurnRequest`.
    /// `ice_servers` is the Cloudflare `generate-ice-servers` object (or the
    /// local-coturn override) passed straight into `RTCPeerConnection`. Not
    /// E2EE-sensitive — it only authorizes relay use — so it is not encrypted.
    CallTurnGrant {
        call_id: String,
        ice_servers: serde_json::Value,
    },

    // ── Call signaling forwarded to the partner (spec §4) ───────────────────
    /// Forwarded to the callee. `from` is the caller's username; `offer` is the
    /// encrypted SDP offer. `video` marks a video call (see the client variant).
    CallInvite {
        room_id: String,
        call_id: String,
        from: String,
        offer: String,
        #[serde(default)]
        video: bool,
    },
    /// Forwarded to the caller. `answer` is the encrypted SDP answer.
    CallAnswer {
        room_id: String,
        call_id: String,
        answer: String,
    },
    /// Forwarded to the peer: a trickled ICE candidate (encrypted).
    CallIce {
        room_id: String,
        call_id: String,
        candidate: String,
    },
    /// Forwarded to the peer: end/decline/cancel.
    CallHangup {
        room_id: String,
        call_id: String,
        reason: String,
    },

    Error {
        code: String,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        message: String,
        /// The room the failed request named, when the handler sets it, so a
        /// client waiting on one request (DeleteRoom) can tell its error from
        /// another frame's in flight. Absent for older handlers.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        room_id: Option<String>,
        /// The `client_msg_id` of the `Send` this refuses, so the app can mark
        /// that message as failed. Absent for every other error.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        client_msg_id: Option<Uuid>,
        /// The `request_id` of the `RequestUpload` this refuses, so the app can
        /// tell which upload to give up on. Absent for every other error.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        request_id: Option<Uuid>,
    },
}

/// One member of a room (spec §7.1).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Member {
    /// Stable account id. `#[serde(default)]` keeps older payloads (which omit
    /// it) deserializable.
    #[serde(default)]
    pub account_id: i64,
    pub username: String,
    pub ed25519_pub: String,
    pub x25519_pub: String,
}

/// Carried inside `Rooms`, `RoomCreated`, `InviteConsumed` payloads (spec §7.1).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoomDetail {
    pub room_id: String,
    pub name: String,
    pub members: Vec<Member>,
    pub created_at: DateTime<Utc>,
}

/// Inlined into `RoomCreated` when the creator asked for an invite at room-
/// creation time (spec §5.2).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingInvite {
    pub code: String,
    pub qr_png_base64: String,
    pub expires_at: DateTime<Utc>,
}

/// Server error codes used in `RoomServerFrame::Error` (spec §8.2).
pub mod error_codes {
    pub const ALREADY_PAIRED: &str = "AlreadyPaired";
    pub const INVITE_NOT_FOUND: &str = "InviteNotFound";
    pub const INVITE_EXPIRED: &str = "InviteExpired";
    pub const INVITE_CONSUMED: &str = "InviteConsumed";
    pub const INVALID_SIGNATURE: &str = "InvalidSignature";
    pub const UNKNOWN_ROOM: &str = "UnknownRoom";
    pub const BAD_CODE: &str = "BadCode";
    pub const FAN_OUT_MISMATCH: &str = "FanOutMismatch";
    pub const MONOGAMY_VIOLATION: &str = "MonogamyViolation";
    pub const BODY_TOO_LARGE: &str = "BodyTooLarge";
    pub const BLOB_TOO_LARGE: &str = "BlobTooLarge";
    pub const UNKNOWN_BLOB: &str = "UnknownBlob";
    pub const R2_UNAVAILABLE: &str = "R2Unavailable";
    pub const RATE_LIMITED: &str = "RateLimited";
    /// The partner chat (the unnamed room) can't be renamed or deleted.
    pub const PARTNER_CHAT_LOCKED: &str = "PartnerChatLocked";
    /// The couple's last room can't be deleted (an old build let the partner
    /// chat be renamed, so some couples have only named rooms).
    pub const LAST_ROOM: &str = "LastRoom";
    pub const INTERNAL: &str = "Internal";
    /// A room name that is empty or too long.
    pub const BAD_NAME: &str = "BadName";
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_msg_frame() {
        let raw = r#"{"type":"msg","id":"7c4e1c8a-7e7e-4b7a-9f23-1a0a17070707","from":"court","to":"kaitlyn","body":"hey","ts":"2026-06-09T17:00:00Z"}"#;
        let frame: ClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            ClientFrame::Msg(m) => {
                assert_eq!(m.from, "court");
                assert_eq!(m.to, "kaitlyn");
                assert_eq!(m.body, "hey");
                assert!(!m.replayed);
            }
            _ => panic!("expected Msg"),
        }
    }

    #[test]
    fn serializes_msg_without_replayed_when_false() {
        let m = MsgPayload {
            id: Uuid::nil(),
            from: "court".into(),
            to: "kaitlyn".into(),
            body: "hi".into(),
            ts: "2026-06-09T17:00:00Z".parse().unwrap(),
            replayed: false,
        };
        let out = serde_json::to_string(&ServerFrame::Msg(m)).unwrap();
        assert!(!out.contains("replayed"));
        assert!(out.contains("\"type\":\"msg\""));
    }

    #[test]
    fn parses_a_hello_frame() {
        let raw = r#"{"type":"hello","since":"2026-06-08T00:00:00Z"}"#;
        let frame: ClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            ClientFrame::Hello(h) => {
                let expected: chrono::DateTime<chrono::Utc> =
                    "2026-06-08T00:00:00Z".parse().unwrap();
                assert_eq!(h.since, expected);
            }
            _ => panic!("expected Hello"),
        }
    }

    #[test]
    fn serializes_msg_with_replayed_when_true() {
        let m = MsgPayload {
            id: Uuid::nil(),
            from: "court".into(),
            to: "kaitlyn".into(),
            body: "hi".into(),
            ts: "2026-06-09T17:00:00Z".parse().unwrap(),
            replayed: true,
        };
        let out = serde_json::to_string(&ServerFrame::Msg(m)).unwrap();
        assert!(out.contains("\"replayed\":true"));
    }

    #[test]
    fn parses_an_identify_frame() {
        let raw = r#"{"kind":"Identify","username":"court","signature":"AAAA"}"#;
        let frame: AuthClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            AuthClientFrame::Identify(p) => {
                assert_eq!(p.username, "court");
                assert_eq!(p.signature, "AAAA");
            }
        }
    }

    #[test]
    fn serializes_challenge_frame() {
        let f = AuthServerFrame::Challenge {
            nonce: "AAAA".to_string(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Challenge""#));
        assert!(s.contains(r#""nonce":"AAAA""#));
    }

    #[test]
    fn serializes_authenticated_frame() {
        let s = serde_json::to_string(&AuthServerFrame::Authenticated).unwrap();
        assert_eq!(s, r#"{"kind":"Authenticated"}"#);
    }

    #[test]
    fn serializes_error_frame() {
        let f = AuthServerFrame::Error {
            code: "InvalidSignature".into(),
            message: "bad sig".into(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Error""#));
        assert!(s.contains(r#""code":"InvalidSignature""#));
    }

    #[test]
    fn parses_create_invite_frame() {
        let raw = r#"{"kind":"CreateInvite"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        assert!(matches!(frame, RoomClientFrame::CreateInvite));
    }

    #[test]
    fn parses_consume_invite_frame() {
        let raw = r#"{"kind":"ConsumeInvite","code":"a-b-c-d","signature_over_token":"AAAA"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::ConsumeInvite {
                code,
                signature_over_token,
            } => {
                assert_eq!(code, "a-b-c-d");
                assert_eq!(signature_over_token, "AAAA");
            }
            _ => panic!("expected ConsumeInvite"),
        }
    }

    #[test]
    fn parses_subscribe_frame_with_null_since() {
        let raw = r#"{"kind":"Subscribe","room_id":"01J","since_message_id":null}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::Subscribe {
                room_id,
                since_message_id,
            } => {
                assert_eq!(room_id, "01J");
                assert!(since_message_id.is_none());
            }
            _ => panic!("expected Subscribe"),
        }
    }

    #[test]
    fn parses_send_frame_with_bodies_map() {
        let raw = r#"{"kind":"Send","room_id":"01J","bodies":{"AAAA":"ct1","BBBB":"ct2"},"client_msg_id":"7c4e1c8a-7e7e-4b7a-9f23-1a0a17070707"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::Send {
                room_id,
                bodies,
                client_msg_id,
                notify,
                unsends,
            } => {
                // An older app sends neither label: it counts as a message.
                assert_eq!(notify, SendNotify::Message);
                assert!(unsends.is_none());
                assert_eq!(room_id, "01J");
                assert_eq!(bodies.len(), 2);
                assert_eq!(bodies["AAAA"], "ct1");
                assert_eq!(bodies["BBBB"], "ct2");
                assert!(!client_msg_id.is_nil());
            }
            _ => panic!("expected Send"),
        }
    }

    /// The `notify` a Send frame carrying this raw JSON value parses to.
    fn parsed_notify(raw_value: &str) -> SendNotify {
        let raw = format!(
            r#"{{"kind":"Send","room_id":"01J","bodies":{{}},"client_msg_id":"7c4e1c8a-7e7e-4b7a-9f23-1a0a17070707","notify":{raw_value}}}"#
        );
        match serde_json::from_str::<RoomClientFrame>(&raw) {
            Ok(RoomClientFrame::Send { notify, .. }) => notify,
            other => panic!("expected Send for notify {raw_value}, got {other:?}"),
        }
    }

    #[test]
    fn parses_every_send_notify_value() {
        assert_eq!(parsed_notify(r#""message""#), SendNotify::Message);
        assert_eq!(parsed_notify(r#""reaction""#), SendNotify::Reaction);
        assert_eq!(parsed_notify(r#""silent""#), SendNotify::Silent);
    }

    #[test]
    fn an_unknown_notify_is_a_message_and_never_drops_the_send() {
        for raw in [r#""sparkle""#, r#""Silent""#, r#""""#, "null", "7", "{}"] {
            assert_eq!(parsed_notify(raw), SendNotify::Message, "{raw}");
        }
    }

    #[test]
    fn send_frame_round_trips_its_labels() {
        let frame = RoomClientFrame::Send {
            room_id: "01J".into(),
            bodies: HashMap::new(),
            client_msg_id: Uuid::nil(),
            notify: SendNotify::Silent,
            unsends: Some("01JTARGET".into()),
        };
        let s = serde_json::to_string(&frame).unwrap();
        assert!(s.contains(r#""notify":"silent""#), "{s}");
        assert!(s.contains(r#""unsends":"01JTARGET""#), "{s}");
        match serde_json::from_str(&s).unwrap() {
            RoomClientFrame::Send {
                notify, unsends, ..
            } => {
                assert_eq!(notify, SendNotify::Silent);
                assert_eq!(unsends.as_deref(), Some("01JTARGET"));
            }
            other => panic!("expected Send, got {other:?}"),
        }
    }

    #[test]
    fn unread_frame_matches_the_wire_contract() {
        let answer = RoomServerFrame::Unread {
            room_id: "01JROOM".into(),
            count: 3,
            read_up_to: Some("01JMSG".into()),
        };
        let json = serde_json::to_value(&answer).unwrap();
        assert_eq!(
            json,
            serde_json::json!({
                "kind": "Unread", "room_id": "01JROOM", "count": 3, "read_up_to": "01JMSG"
            })
        );
        assert_eq!(
            serde_json::from_value::<RoomServerFrame>(json).unwrap(),
            answer
        );

        let change = RoomServerFrame::Unread {
            room_id: "01JROOM".into(),
            count: 0,
            read_up_to: None,
        };
        assert_eq!(
            serde_json::to_value(&change).unwrap(),
            serde_json::json!({ "kind": "Unread", "room_id": "01JROOM", "count": 0 })
        );
    }

    #[test]
    fn parses_create_room_frame_with_defaults() {
        let raw = r#"{"kind":"CreateRoom"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::CreateRoom {
                name,
                invite_human_partner,
            } => {
                assert!(name.is_none());
                assert!(!invite_human_partner);
            }
            _ => panic!("expected CreateRoom"),
        }
    }

    #[test]
    fn parses_create_room_frame_with_fields() {
        let raw = r#"{"kind":"CreateRoom","name":"Travel","invite_human_partner":true}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::CreateRoom {
                name,
                invite_human_partner,
            } => {
                assert_eq!(name.as_deref(), Some("Travel"));
                assert!(invite_human_partner);
            }
            _ => panic!("expected CreateRoom"),
        }
    }

    #[test]
    fn parses_rename_room_frame() {
        let raw = r#"{"kind":"RenameRoom","room_id":"01J","name":"New name"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::RenameRoom { room_id, name } => {
                assert_eq!(room_id, "01J");
                assert_eq!(name, "New name");
            }
            _ => panic!("expected RenameRoom"),
        }
    }

    #[test]
    fn parses_leave_room_frame() {
        let raw = r#"{"kind":"LeaveRoom","room_id":"01J"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::LeaveRoom { room_id } => {
                assert_eq!(room_id, "01J");
            }
            _ => panic!("expected LeaveRoom"),
        }
    }

    #[test]
    fn serializes_rooms_frame_with_member_roster() {
        let f = RoomServerFrame::Rooms {
            rooms: vec![RoomDetail {
                room_id: "01J".into(),
                name: "".into(),
                members: vec![
                    Member {
                        account_id: 1,
                        username: "court".into(),
                        ed25519_pub: "AAAA".into(),
                        x25519_pub: "BBBB".into(),
                    },
                    Member {
                        account_id: 2,
                        username: "kaitlyn".into(),
                        ed25519_pub: "CCCC".into(),
                        x25519_pub: "DDDD".into(),
                    },
                ],
                created_at: "2026-06-09T17:00:00Z".parse().unwrap(),
            }],
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Rooms""#));
        assert!(s.contains(r#""members":["#));
        assert!(s.contains(r#""username":"court""#));
        assert!(s.contains(r#""username":"kaitlyn""#));
    }

    #[test]
    fn serializes_invite_created_frame() {
        let f = RoomServerFrame::InviteCreated {
            code: "amber-fern-locket-tide".into(),
            qr_png_base64: "".into(),
            expires_at: "2026-06-09T18:00:00Z".parse().unwrap(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"InviteCreated""#));
        assert!(s.contains(r#""code":"amber-fern-locket-tide""#));
    }

    #[test]
    fn serializes_room_created_with_pending_invite() {
        let f = RoomServerFrame::RoomCreated {
            room_id: "01J".into(),
            name: "Travel planning".into(),
            members: vec![],
            pending_invite: Some(PendingInvite {
                code: "amber-fern-locket-tide".into(),
                qr_png_base64: "".into(),
                expires_at: "2026-06-09T18:00:00Z".parse().unwrap(),
            }),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"RoomCreated""#));
        assert!(s.contains(r#""pending_invite":{"#));
        assert!(s.contains(r#""code":"amber-fern-locket-tide""#));
    }

    #[test]
    fn serializes_room_created_omits_null_pending_invite() {
        let f = RoomServerFrame::RoomCreated {
            room_id: "01J".into(),
            name: "".into(),
            members: vec![],
            pending_invite: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(!s.contains("pending_invite"));
    }

    #[test]
    fn serializes_invite_consumed_frame() {
        let f = RoomServerFrame::InviteConsumed {
            room_id: "01J".into(),
            name: "".into(),
            members: vec![Member {
                account_id: 1,
                username: "court".into(),
                ed25519_pub: "AAAA".into(),
                x25519_pub: "BBBB".into(),
            }],
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"InviteConsumed""#));
        assert!(s.contains(r#""username":"court""#));
    }

    #[test]
    fn serializes_room_renamed_frame() {
        let f = RoomServerFrame::RoomRenamed {
            room_id: "01J".into(),
            name: "Travel".into(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"RoomRenamed""#));
        assert!(s.contains(r#""name":"Travel""#));
    }

    #[test]
    fn parses_delete_room_frame() {
        let raw = r#"{"kind":"DeleteRoom","room_id":"01J"}"#;
        match serde_json::from_str::<RoomClientFrame>(raw).unwrap() {
            RoomClientFrame::DeleteRoom { room_id } => assert_eq!(room_id, "01J"),
            _ => panic!("expected DeleteRoom"),
        }
    }

    #[test]
    fn serializes_room_deleted_frame() {
        let f = RoomServerFrame::RoomDeleted {
            room_id: "01J".into(),
            deleted_by: "court".into(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"RoomDeleted""#));
        assert!(s.contains(r#""room_id":"01J""#));
        assert!(s.contains(r#""deleted_by":"court""#));
    }

    #[test]
    fn error_frame_omits_room_id_when_none() {
        let f = RoomServerFrame::Error {
            code: error_codes::RATE_LIMITED.into(),
            message: String::new(),
            room_id: None,
            client_msg_id: None,
            request_id: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(!s.contains("room_id"), "{s}");
        assert!(!s.contains("client_msg_id"), "{s}");
    }

    #[test]
    fn error_frame_carries_room_id() {
        let f = RoomServerFrame::Error {
            code: error_codes::PARTNER_CHAT_LOCKED.into(),
            message: String::new(),
            room_id: Some("01J".into()),
            client_msg_id: None,
            request_id: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""code":"PartnerChatLocked""#), "{s}");
        assert!(s.contains(r#""room_id":"01J""#), "{s}");
    }

    #[test]
    fn error_frame_names_the_refused_send() {
        let id = Uuid::new_v4();
        let f = RoomServerFrame::Error {
            code: error_codes::BODY_TOO_LARGE.into(),
            message: String::new(),
            room_id: None,
            client_msg_id: Some(id),
            request_id: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert_eq!(
            s,
            format!(r#"{{"kind":"Error","code":"BodyTooLarge","client_msg_id":"{id}"}}"#)
        );
    }

    #[test]
    fn serializes_member_left_frame() {
        let f = RoomServerFrame::MemberLeft {
            room_id: "01J".into(),
            username: "kaitlyn".into(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"MemberLeft""#));
        assert!(s.contains(r#""username":"kaitlyn""#));
    }

    #[test]
    fn serializes_room_message_frame() {
        let f = RoomServerFrame::Message {
            id: "01J".into(),
            room_id: "01J".into(),
            from: "court".into(),
            ts: "2026-06-09T17:00:00Z".parse().unwrap(),
            body: "hi".into(),
            replayed: false,
            read: false,
            client_msg_id: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Message""#));
        assert!(!s.contains("replayed"), "false replayed should be omitted");
        assert!(
            !s.contains("client_msg_id"),
            "absent client_msg_id should be omitted"
        );
    }

    #[test]
    fn serializes_room_error_frame() {
        let f = RoomServerFrame::Error {
            code: error_codes::ALREADY_PAIRED.into(),
            message: "".into(),
            room_id: None,
            client_msg_id: None,
            request_id: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Error""#));
        assert!(s.contains(r#""code":"AlreadyPaired""#));
        assert!(!s.contains("\"message\""));
    }

    #[test]
    fn error_codes_module_carries_pairing_codes() {
        assert_eq!(error_codes::FAN_OUT_MISMATCH, "FanOutMismatch");
        assert_eq!(error_codes::MONOGAMY_VIOLATION, "MonogamyViolation");
        assert_eq!(error_codes::ALREADY_PAIRED, "AlreadyPaired");
    }

    #[test]
    fn parses_mark_read_frame() {
        let raw = r#"{"kind":"MarkRead","room_id":"01J","up_to_message_id":"01JX"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::MarkRead {
                room_id,
                up_to_message_id,
            } => {
                assert_eq!(room_id, "01J");
                assert_eq!(up_to_message_id, "01JX");
            }
            _ => panic!("expected MarkRead"),
        }
    }

    #[test]
    fn parses_register_push_frame() {
        // No `kind` field → defaults to "alert" (back-compat with older clients).
        let raw = r#"{"kind":"RegisterPush","device_id":"dev-1","apns_token":"abcd","environment":"sandbox"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::RegisterPush {
                device_id,
                apns_token,
                environment,
                token_kind,
            } => {
                assert_eq!(device_id, "dev-1");
                assert_eq!(apns_token, "abcd");
                assert_eq!(environment, "sandbox");
                assert_eq!(token_kind, "alert");
            }
            _ => panic!("expected RegisterPush"),
        }
    }

    #[test]
    fn parses_register_push_frame_with_voip_kind() {
        let raw = r#"{"kind":"RegisterPush","device_id":"dev-1","apns_token":"abcd","environment":"sandbox","token_kind":"voip"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::RegisterPush { token_kind, .. } => assert_eq!(token_kind, "voip"),
            _ => panic!("expected RegisterPush"),
        }
    }

    #[test]
    fn parses_unregister_push_frame() {
        let raw = r#"{"kind":"UnregisterPush","device_id":"dev-1"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        assert!(
            matches!(frame, RoomClientFrame::UnregisterPush { device_id } if device_id == "dev-1")
        );
    }

    #[test]
    fn parses_request_upload_frame() {
        let raw = r#"{"kind":"RequestUpload","request_id":"7c4e1c8a-7e7e-4b7a-9f23-1a0a17070707","room_id":"01J","byte_size":1048576}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::RequestUpload {
                room_id, byte_size, ..
            } => {
                assert_eq!(room_id, "01J");
                assert_eq!(byte_size, 1_048_576);
            }
            _ => panic!("expected RequestUpload"),
        }
    }

    #[test]
    fn serializes_read_marker_frame() {
        let f = RoomServerFrame::ReadMarker {
            room_id: "01J".into(),
            read_up_to: "2026-11-04T17:00:00.123456Z".parse().unwrap(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"ReadMarker""#), "{s}");
        assert!(s.contains(r#""room_id":"01J""#), "{s}");
        assert!(
            s.contains(r#""read_up_to":"2026-11-04T17:00:00.123456Z""#),
            "{s}"
        );
    }

    #[test]
    fn serializes_read_frame() {
        let f = RoomServerFrame::Read {
            room_id: "01J".into(),
            message_ids: vec!["01JA".into(), "01JB".into()],
            reader: "kaitlyn".into(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Read""#));
        assert!(s.contains(r#""reader":"kaitlyn""#));
        assert!(s.contains(r#""message_ids":["01JA","01JB"]"#));
    }

    #[test]
    fn serializes_message_frame_with_read_true() {
        let f = RoomServerFrame::Message {
            id: "01J".into(),
            room_id: "01J".into(),
            from: "court".into(),
            ts: "2026-06-09T17:00:00Z".parse().unwrap(),
            body: "hi".into(),
            replayed: true,
            read: true,
            client_msg_id: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""read":true"#));
    }

    #[test]
    fn message_frame_omits_read_when_false() {
        let f = RoomServerFrame::Message {
            id: "01J".into(),
            room_id: "01J".into(),
            from: "court".into(),
            ts: "2026-06-09T17:00:00Z".parse().unwrap(),
            body: "hi".into(),
            replayed: false,
            read: false,
            client_msg_id: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(!s.contains("read"), "false read should be omitted: {s}");
    }

    #[test]
    fn parses_typing_frame() {
        let raw = r#"{"kind":"Typing","room_id":"01J","typing":true}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::Typing { room_id, typing } => {
                assert_eq!(room_id, "01J");
                assert!(typing);
            }
            _ => panic!("expected Typing"),
        }
    }

    #[test]
    fn serializes_typing_server_frame() {
        let f = RoomServerFrame::Typing {
            room_id: "01J".into(),
            from: "court".into(),
            typing: false,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Typing""#));
        assert!(s.contains(r#""from":"court""#));
        assert!(s.contains(r#""typing":false"#));
    }

    #[test]
    fn serializes_presence_server_frame() {
        let f = RoomServerFrame::Presence {
            user: "kaitlyn".into(),
            online: true,
            last_seen: None,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"Presence""#));
        assert!(s.contains(r#""user":"kaitlyn""#));
        assert!(s.contains(r#""online":true"#));
    }

    #[test]
    fn presence_serializes_last_seen() {
        // Offline with a timestamp → key present, RFC3339.
        let t: DateTime<Utc> = "2026-06-24T17:00:00Z".parse().unwrap();
        let off = RoomServerFrame::Presence {
            user: "court".into(),
            online: false,
            last_seen: Some(t),
        };
        let j = serde_json::to_value(&off).unwrap();
        assert_eq!(j["kind"], "Presence");
        assert_eq!(j["online"], false);
        assert_eq!(j["last_seen"], "2026-06-24T17:00:00Z");

        // Online → key omitted entirely.
        let on = RoomServerFrame::Presence {
            user: "court".into(),
            online: true,
            last_seen: None,
        };
        let j = serde_json::to_value(&on).unwrap();
        assert!(
            j.get("last_seen").is_none(),
            "last_seen must be omitted when None"
        );
    }

    #[test]
    fn parses_request_download_frame() {
        let raw = r#"{"kind":"RequestDownload","blob_key":"01JBLOB"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        assert!(
            matches!(frame, RoomClientFrame::RequestDownload { blob_key } if blob_key == "01JBLOB")
        );
    }

    #[test]
    fn serializes_upload_granted_frame() {
        let f = RoomServerFrame::UploadGranted {
            request_id: Uuid::nil(),
            blob_key: "01JBLOB".into(),
            url: "https://r2/put".into(),
            expires_at: "2026-06-16T18:00:00Z".parse().unwrap(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"UploadGranted""#));
        assert!(s.contains(r#""blob_key":"01JBLOB""#));
    }

    #[test]
    fn serializes_download_granted_frame() {
        let f = RoomServerFrame::DownloadGranted {
            blob_key: "01JBLOB".into(),
            url: "https://r2/get".into(),
            expires_at: "2026-06-16T18:00:00Z".parse().unwrap(),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"DownloadGranted""#));
    }

    #[test]
    fn parses_call_turn_request_frame() {
        let raw = r#"{"kind":"CallTurnRequest","call_id":"01JCALL"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        assert!(
            matches!(frame, RoomClientFrame::CallTurnRequest { call_id } if call_id == "01JCALL")
        );
    }

    #[test]
    fn parses_call_invite_frame() {
        // No `video` key → defaults to false (older clients / audio calls).
        let raw = r#"{"kind":"CallInvite","room_id":"01J","call_id":"01JCALL","offer":"ENCSDP"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::CallInvite {
                room_id,
                call_id,
                offer,
                video,
            } => {
                assert_eq!(room_id, "01J");
                assert_eq!(call_id, "01JCALL");
                assert_eq!(offer, "ENCSDP");
                assert!(!video);
            }
            _ => panic!("expected CallInvite"),
        }
    }

    #[test]
    fn parses_call_invite_frame_with_video() {
        let raw = r#"{"kind":"CallInvite","room_id":"01J","call_id":"01JCALL","offer":"ENC","video":true}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::CallInvite { video, .. } => assert!(video),
            _ => panic!("expected CallInvite"),
        }
    }

    #[test]
    fn parses_call_hangup_frame_with_reason() {
        let raw = r#"{"kind":"CallHangup","room_id":"01J","call_id":"01JCALL","reason":"decline"}"#;
        let frame: RoomClientFrame = serde_json::from_str(raw).unwrap();
        match frame {
            RoomClientFrame::CallHangup { reason, .. } => assert_eq!(reason, "decline"),
            _ => panic!("expected CallHangup"),
        }
    }

    #[test]
    fn serializes_server_call_invite_with_from() {
        let f = RoomServerFrame::CallInvite {
            room_id: "01J".into(),
            call_id: "01JCALL".into(),
            from: "court".into(),
            offer: "ENCSDP".into(),
            video: false,
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"CallInvite""#));
        assert!(s.contains(r#""from":"court""#));
        assert!(s.contains(r#""offer":"ENCSDP""#));
    }

    #[test]
    fn serializes_call_turn_grant_frame_with_ice_servers() {
        let f = RoomServerFrame::CallTurnGrant {
            call_id: "01JCALL".into(),
            ice_servers: serde_json::json!({
                "iceServers": [{ "urls": "turn:turn.example:3478", "username": "u", "credential": "c" }]
            }),
        };
        let s = serde_json::to_string(&f).unwrap();
        assert!(s.contains(r#""kind":"CallTurnGrant""#));
        assert!(s.contains(r#""call_id":"01JCALL""#));
        // ice_servers nests cleanly (not double-encoded as a string).
        assert!(s.contains(r#""iceServers":[{"#));
        assert!(s.contains(r#""urls":"turn:turn.example:3478""#));
    }
}
