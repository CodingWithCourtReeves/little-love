//! Push-notification composition + the `PushSender` seam. The actual APNs
//! transport (`ApnsSender`) lives behind the `PushSender` trait so the
//! send-trigger and token-hygiene logic is testable without a network.

use async_trait::async_trait;

/// Notification copy — generic and content-free (E2EE: the server never sees
/// the message, and we deliberately don't show content).
pub const PUSH_TITLE: &str = "Little Love";
pub const PUSH_BODY: &str = "💜 Your partner sent you a message";
pub const PUSH_REACTION_BODY: &str = "💜 Your partner reacted to a message";

/// What an alert push shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushAlert {
    /// "Your partner sent you a message", with sound.
    Message,
    /// "Your partner reacted to a message", with sound.
    Reaction,
    /// Nothing but the new badge number: an unsend lowered it.
    BadgeOnly,
}

/// Which kind of push this is. Alert = a visible message banner; Voip = a
/// data-only PushKit wake that must surface a CallKit incoming call on the
/// device (iOS-13 contract). They use different APNs topics and push-types.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushKind {
    Alert,
    Voip,
}

/// One addressed push: the device token, its APNs environment, and the opaque
/// room id carried as custom data for tap deep-linking / call routing.
#[derive(Debug, Clone)]
pub struct PushMessage {
    pub token: String,
    pub environment: String,
    pub room_id: String,
    /// What to show. Ignored for Voip.
    pub alert: PushAlert,
    /// Recipient's total unread count → the app-icon badge. `None` when it
    /// couldn't be counted: the push then leaves the badge as it is, where a
    /// made-up 0 would clear it. Ignored for Voip.
    pub badge: Option<u32>,
    /// Alert (message banner) or Voip (CallKit wake).
    pub push_type: PushKind,
    /// Carried as custom data on a Voip push so the client ties the CallKit UI
    /// to the incoming call. `None` for Alert pushes.
    pub call_id: Option<String>,
    /// Whether a Voip push is for a video call → the native CallKit screen shows
    /// the video affordance. Ignored for Alert pushes.
    pub video: bool,
}

/// The `a2` push-type for a `PushKind`.
pub(crate) fn apns_push_type(kind: PushKind) -> a2::PushType {
    match kind {
        PushKind::Alert => a2::PushType::Alert,
        PushKind::Voip => a2::PushType::Voip,
    }
}

/// What to do after a single send attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SendOutcome {
    /// APNs accepted the notification.
    Delivered,
    /// The token is permanently invalid — delete it.
    DropToken,
    /// A retryable / non-fatal error — keep the token, try again next time.
    Transient,
}

/// The transport seam. `ApnsSender` implements this over `a2`; tests use a fake.
#[async_trait]
pub trait PushSender: Send + Sync {
    async fn send(&self, msg: &PushMessage) -> SendOutcome;
}

/// Map an APNs HTTP status + reason string to an action. 410 Unregistered and
/// the 400 "bad/foreign token" reasons mean the token is dead; everything else
/// non-2xx is transient.
pub fn classify(code: u16, reason: Option<&str>) -> SendOutcome {
    match (code, reason) {
        (200, _) => SendOutcome::Delivered,
        (410, _) => SendOutcome::DropToken,
        (400, Some("BadDeviceToken")) | (400, Some("DeviceTokenNotForTopic")) => {
            SendOutcome::DropToken
        }
        _ => SendOutcome::Transient,
    }
}

use a2::{
    request::payload::Payload, Client, ClientConfig, DefaultNotificationBuilder, Endpoint,
    NotificationBuilder, NotificationOptions,
};
use std::sync::Arc;
use tracing::warn;

/// How long APNs gets to answer one request. It normally takes well under a
/// second, and an account's other pushes wait meanwhile. A late success costs at
/// most a repeat, which replaces the first banner (same collapse id).
const APNS_TIMEOUT_SECS: u64 = 5;

fn client_config(endpoint: Endpoint) -> ClientConfig {
    ClientConfig {
        request_timeout_secs: Some(APNS_TIMEOUT_SECS),
        ..ClientConfig::new(endpoint)
    }
}

/// `a2`-backed APNs transport. Holds one HTTP/2 client per environment so a
/// couple's mixed sandbox/production tokens both work from a single sender.
pub struct ApnsSender {
    sandbox: Arc<Client>,
    production: Arc<Client>,
    topic: String,
    voip_topic: String,
}

impl ApnsSender {
    pub fn new(cfg: &crate::config::ApnsConfig) -> anyhow::Result<Self> {
        let mk = |endpoint: Endpoint| -> anyhow::Result<Client> {
            let mut pem = cfg.key_p8.as_bytes();
            let client =
                Client::token(&mut pem, &cfg.key_id, &cfg.team_id, client_config(endpoint))?;
            Ok(client)
        };
        Ok(Self {
            sandbox: Arc::new(mk(Endpoint::Sandbox)?),
            production: Arc::new(mk(Endpoint::Production)?),
            topic: cfg.topic.clone(),
            voip_topic: cfg.voip_topic.clone(),
        })
    }

    /// The topic to send a given push kind under (alert vs `.voip`).
    fn topic_for(&self, kind: PushKind) -> &str {
        match kind {
            PushKind::Alert => &self.topic,
            PushKind::Voip => &self.voip_topic,
        }
    }

    fn client_for(&self, environment: &str) -> &Client {
        if environment == "production" {
            &self.production
        } else {
            &self.sandbox
        }
    }
}

/// The collapse id for an alert, so a burst in one room shows as one banner
/// (the badge still climbs) instead of N identical rows. A reaction has its own,
/// or it would replace an unread message's banner. A badge-only push has none:
/// under the message's id it could take that banner away.
///
/// A room id is a 26-char ULID, so this stays well under APNs' 64 bytes.
fn collapse_id(alert: PushAlert, room_id: &str) -> Option<String> {
    match alert {
        PushAlert::Message => Some(room_id.to_string()),
        PushAlert::Reaction => Some(format!("{room_id}:reaction")),
        PushAlert::BadgeOnly => None,
    }
}

/// The APNs payload for an alert push, without its custom data. Split from
/// `send` so what reaches the phone can be tested without a network.
fn alert_payload<'a>(
    msg: &'a PushMessage,
    topic: &'a str,
    collapse_id: Option<&'a str>,
) -> Payload<'a> {
    let options = NotificationOptions {
        apns_topic: Some(topic),
        apns_push_type: Some(apns_push_type(PushKind::Alert)),
        // .ok() degrades to no collapsing if the id is ever too long.
        apns_collapse_id: collapse_id.and_then(|id| a2::CollapseId::new(id).ok()),
        ..Default::default()
    };
    let mut builder = DefaultNotificationBuilder::new();
    if let Some(badge) = msg.badge {
        builder = builder.set_badge(badge);
    }
    let body = match msg.alert {
        PushAlert::Message => PUSH_BODY,
        PushAlert::Reaction => PUSH_REACTION_BODY,
        PushAlert::BadgeOnly => return builder.build(msg.token.as_str(), options),
    };
    builder
        .set_title(PUSH_TITLE)
        .set_body(body)
        .set_sound("default")
        .set_mutable_content()
        .build(msg.token.as_str(), options)
}

#[async_trait]
impl PushSender for ApnsSender {
    async fn send(&self, msg: &PushMessage) -> SendOutcome {
        let collapse_id = collapse_id(msg.alert, &msg.room_id);
        let mut payload = match msg.push_type {
            PushKind::Alert => {
                alert_payload(msg, self.topic_for(PushKind::Alert), collapse_id.as_deref())
            }
            PushKind::Voip => {
                // Data-only wake: no alert/sound/badge. iOS requires a distinct
                // topic (`.voip`) and push-type; the app must report a CallKit
                // call on receipt (iOS-13 contract). No collapse — every call
                // wakes independently.
                let options = NotificationOptions {
                    apns_topic: Some(self.topic_for(PushKind::Voip)),
                    apns_push_type: Some(apns_push_type(PushKind::Voip)),
                    ..Default::default()
                };
                DefaultNotificationBuilder::new().build(msg.token.as_str(), options)
            }
        };
        // Opaque room id (and call id, for Voip) as custom data. No message
        // content ever; E2EE intact.
        if let Err(e) = payload.add_custom_data("room_id", &msg.room_id) {
            warn!("push: add_custom_data room_id failed: {e}");
            return SendOutcome::Transient;
        }
        if let Some(call_id) = &msg.call_id {
            if let Err(e) = payload.add_custom_data("call_id", call_id) {
                warn!("push: add_custom_data call_id failed: {e}");
                return SendOutcome::Transient;
            }
            // Only meaningful alongside a call_id (Voip). Lets the woken client
            // show the native video-call screen before any SDP is decrypted.
            if let Err(e) = payload.add_custom_data("video", &msg.video) {
                warn!("push: add_custom_data video failed: {e}");
                return SendOutcome::Transient;
            }
        }

        match self.client_for(&msg.environment).send(payload).await {
            Ok(resp) => classify(resp.code, None),
            Err(a2::Error::ResponseError(resp)) => {
                let reason = resp.error.as_ref().map(|e| format!("{:?}", e.reason));
                classify(resp.code, reason.as_deref())
            }
            Err(e) => {
                warn!("push: APNs send error: {e}");
                SendOutcome::Transient
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classify_410_drops_the_token() {
        assert!(matches!(
            classify(410, Some("Unregistered")),
            SendOutcome::DropToken
        ));
    }

    #[test]
    fn classify_bad_device_token_drops() {
        assert!(matches!(
            classify(400, Some("BadDeviceToken")),
            SendOutcome::DropToken
        ));
        assert!(matches!(
            classify(400, Some("DeviceTokenNotForTopic")),
            SendOutcome::DropToken
        ));
    }

    #[test]
    fn classify_200_is_delivered() {
        assert!(matches!(classify(200, None), SendOutcome::Delivered));
    }

    #[test]
    fn classify_other_errors_are_transient() {
        assert!(matches!(
            classify(429, Some("TooManyRequests")),
            SendOutcome::Transient
        ));
        assert!(matches!(classify(500, None), SendOutcome::Transient));
    }

    /// The JSON and options APNs would get for one alert push.
    fn alert_push(alert: PushAlert, badge: Option<u32>) -> (serde_json::Value, Option<String>) {
        let msg = PushMessage {
            token: "TOKEN".into(),
            environment: "sandbox".into(),
            room_id: "01JROOM".into(),
            alert,
            badge,
            push_type: PushKind::Alert,
            call_id: None,
            video: false,
        };
        let id = collapse_id(alert, &msg.room_id);
        let payload = alert_payload(&msg, "topic", id.as_deref());
        assert!(matches!(
            payload.options.apns_push_type,
            Some(a2::PushType::Alert)
        ));
        let sent_id = payload
            .options
            .apns_collapse_id
            .as_ref()
            .map(|c| c.value.to_string());
        (serde_json::to_value(&payload).unwrap(), sent_id)
    }

    #[test]
    fn a_message_push_has_text_sound_and_badge() {
        let (json, id) = alert_push(PushAlert::Message, Some(3));
        assert_eq!(json["aps"]["alert"]["title"], PUSH_TITLE);
        assert_eq!(json["aps"]["alert"]["body"], PUSH_BODY);
        assert_eq!(json["aps"]["sound"], "default");
        assert_eq!(json["aps"]["badge"], 3);
        assert_eq!(json["aps"]["mutable-content"], 1);
        assert_eq!(id.as_deref(), Some("01JROOM"));
    }

    #[test]
    fn a_reaction_push_has_its_own_text_and_does_not_replace_the_message() {
        let (json, id) = alert_push(PushAlert::Reaction, Some(3));
        assert_eq!(
            json["aps"]["alert"]["body"],
            "💜 Your partner reacted to a message"
        );
        assert_eq!(json["aps"]["sound"], "default");
        assert_eq!(json["aps"]["mutable-content"], 1);
        assert_ne!(id, alert_push(PushAlert::Message, Some(3)).1);
        assert!(id.is_some());
    }

    #[test]
    fn a_badge_only_push_shows_and_plays_nothing() {
        let (json, id) = alert_push(PushAlert::BadgeOnly, Some(0));
        let aps = json["aps"].as_object().unwrap();
        // 0 is sent, not left out: it's what clears the badge.
        assert_eq!(aps["badge"], 0);
        assert!(!aps.contains_key("alert"), "{json}");
        assert!(!aps.contains_key("sound"), "{json}");
        assert_ne!(json["aps"]["mutable-content"], 1);
        assert_eq!(id, None);
    }

    #[test]
    fn a_push_without_a_count_leaves_the_badge_alone() {
        let (json, _) = alert_push(PushAlert::Message, None);
        assert!(!json["aps"].as_object().unwrap().contains_key("badge"));
        assert_eq!(json["aps"]["alert"]["body"], PUSH_BODY);
    }

    #[test]
    fn a_reaction_collapse_id_fits_apns_64_bytes() {
        let id = collapse_id(PushAlert::Reaction, &ulid::Ulid::new().to_string()).unwrap();
        assert!(a2::CollapseId::new(&id).is_ok());
    }

    #[test]
    fn apns_gets_five_seconds_to_answer() {
        let config = client_config(Endpoint::Sandbox);
        assert_eq!(config.request_timeout_secs, Some(5));
    }

    #[test]
    fn apns_push_type_maps_kind() {
        assert!(matches!(
            apns_push_type(PushKind::Alert),
            a2::PushType::Alert
        ));
        assert!(matches!(apns_push_type(PushKind::Voip), a2::PushType::Voip));
    }
}
