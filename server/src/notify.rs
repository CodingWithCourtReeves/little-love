//! Telling an account about a change to its unread messages: the `Unread`
//! frame for its open sessions and the push for its phones.
//!
//! Invariant: a count made earlier never goes out after a later one, or the
//! badge would show the older number until something else changed it. Every
//! count-then-send here happens under one lock per account ([`AccountLocks`]),
//! so whoever sends last also counted last. Counting after the change is
//! committed is the caller's job.
//!
//! A push attempt can hold that lock for as long as APNs takes to answer, so
//! nothing here is awaited by a socket loop: the public functions spawn.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use futures::future::join_all;
use tracing::warn;

use crate::push::{PushAlert, PushKind, PushMessage, PushSender, SendOutcome};
use crate::push_tokens::{delete_token_value, tokens_for_account};
use crate::store::Store;
use crate::wire::RoomServerFrame;
use crate::ws::AppState;

/// How long to wait before each new try of a push APNs didn't take: enough to
/// ride out a dropped connection or a short outage, without announcing a
/// message long after it was sent.
pub const PUSH_RETRY_DELAYS: &[Duration] = &[
    Duration::from_secs(1),
    Duration::from_secs(5),
    Duration::from_secs(30),
];

/// One async lock per account, in memory: there is a single server instance,
/// and [`crate::routing::Routing`] relies on that too. Waiters go in order.
/// Don't take the same account's lock twice in one task: it would wait forever.
#[derive(Default)]
pub struct AccountLocks {
    /// Weak, so an account nobody is waiting on costs nothing: dead entries are
    /// dropped whenever a new one is added.
    inner: Mutex<HashMap<i64, Weak<tokio::sync::Mutex<()>>>>,
}

impl AccountLocks {
    pub fn new() -> Self {
        Self::default()
    }

    /// Wait for this account's turn. Released when the guard is dropped.
    pub async fn lock(&self, account_id: i64) -> tokio::sync::OwnedMutexGuard<()> {
        self.entry(account_id).lock_owned().await
    }

    fn entry(&self, account_id: i64) -> Arc<tokio::sync::Mutex<()>> {
        let mut locks = self.inner.lock().unwrap();
        if let Some(lock) = locks.get(&account_id).and_then(Weak::upgrade) {
            return lock;
        }
        locks.retain(|_, lock| lock.strong_count() > 0);
        let lock = Arc::new(tokio::sync::Mutex::new(()));
        locks.insert(account_id, Arc::downgrade(&lock));
        lock
    }
}

/// An account to tell, and the room it's about.
#[derive(Debug, Clone)]
pub struct Target {
    pub account_id: i64,
    /// What [`crate::routing::Routing`] knows its sessions by.
    pub username: String,
    pub room_id: String,
}

/// Why a phone gets a push.
#[derive(Debug, Clone)]
pub enum PushReason {
    /// A new message, by its server id: once it's read or unsent there's
    /// nothing left to announce.
    Message(String),
    /// A reaction to one of their messages.
    Reaction,
    /// An unsend lowered the count.
    Unsent,
}

impl PushReason {
    fn alert(&self) -> PushAlert {
        match self {
            Self::Message(_) => PushAlert::Message,
            Self::Reaction => PushAlert::Reaction,
            Self::Unsent => PushAlert::BadgeOnly,
        }
    }
}

/// Send `target` its unread count for the room, on every open session.
/// `read_up_to` is the `MarkRead` watermark this answers, if it answers one.
///
/// Call it after the change is committed and after queueing any frame the
/// count should follow.
pub fn spawn_unread(state: &AppState, target: Target, read_up_to: Option<String>) {
    let state = state.clone();
    tokio::spawn(async move {
        let _turn = state.account_locks.lock(target.account_id).await;
        deliver_unread(&state, &target, read_up_to).await;
    });
}

/// Tell the recipient of a `Send` what it changed: the new count if
/// `count_changed`, then the push if there's a reason for one.
///
/// Call it after the `Message` frame is queued, so the count follows it. A push
/// goes out even with a session open: iOS keeps a backgrounded app's socket
/// alive for a while, so a live session doesn't mean anyone is looking. The app
/// hides the banner itself when it's in front.
pub fn spawn_after_send(
    state: &AppState,
    target: Target,
    count_changed: bool,
    push: Option<PushReason>,
) {
    if !count_changed && push.is_none() {
        return;
    }
    let state = state.clone();
    tokio::spawn(async move {
        let mut turn = state.account_locks.lock(target.account_id).await;
        if count_changed {
            deliver_unread(&state, &target, None).await;
        }
        let (Some(sender), Some(store), Some(reason)) = (&state.push, &state.store, &push) else {
            return;
        };
        let mut phones = Phones::All;
        let mut delays = state.push_retry_delays.iter();
        loop {
            let Some(failed) = try_push(sender, store, &target, reason, phones).await else {
                return;
            };
            // Never wait out a delay holding the lock: everything else this
            // account should hear would wait with it.
            drop(turn);
            let Some(delay) = delays.next() else {
                warn!(room_id = %target.room_id, alert = ?reason.alert(), "push: giving up");
                return;
            };
            tokio::time::sleep(*delay).await;
            phones = failed;
            turn = state.account_locks.lock(target.account_id).await;
        }
    });
}

/// Count and deliver. The caller holds the account's lock.
async fn deliver_unread(state: &AppState, target: &Target, read_up_to: Option<String>) {
    let Some(store) = state.store.as_ref() else {
        return;
    };
    match store
        .unread_count_in_room(target.account_id, &target.room_id)
        .await
    {
        Ok(count) => {
            let frame = RoomServerFrame::Unread {
                room_id: target.room_id.clone(),
                count,
                read_up_to,
            };
            state.routing.deliver(&target.username, frame).await;
        }
        // No frame rather than a made-up number. A read stays unconfirmed, so
        // the app sends it again.
        Err(e) => warn!(room_id = %target.room_id, "unread_count_in_room failed: {e}"),
    }
}

/// Which of an account's phones an attempt is for.
enum Phones {
    All,
    /// The tokens that failed last time.
    Only(HashSet<String>),
}

impl Phones {
    fn includes(&self, token: &str) -> bool {
        match self {
            Self::All => true,
            Self::Only(tokens) => tokens.contains(token),
        }
    }
}

/// One attempt at a push, to every phone in `phones` at once. Returns the
/// phones worth trying again, or `None` when there's nothing more to do. The
/// caller holds the account's lock.
///
/// Everything is read fresh each time: the badge, whether the message is still
/// unread, and the tokens, since a phone may have signed into another account
/// while this waited.
async fn try_push(
    sender: &Arc<dyn PushSender>,
    store: &Store,
    target: &Target,
    reason: &PushReason,
    phones: Phones,
) -> Option<Phones> {
    if let PushReason::Message(id) = reason {
        match store.is_unread_message(id, target.account_id).await {
            Ok(true) => {}
            Ok(false) => return None,
            // Can't tell, so announce it: a notification too many beats a
            // message nobody hears about.
            Err(e) => warn!("push: is_unread_message failed: {e}"),
        }
    }
    let badge = match store.unread_count(target.account_id).await {
        Ok(n) => Some(u32::try_from(n).unwrap_or(u32::MAX)),
        Err(e) => {
            warn!("push: unread_count failed: {e}");
            None
        }
    };
    let alert = reason.alert();
    if alert == PushAlert::BadgeOnly && badge.is_none() {
        return Some(phones); // Nothing to say until it can be counted.
    }
    let mut tokens = match tokens_for_account(store.pool(), target.account_id).await {
        Ok(tokens) => tokens,
        Err(e) => {
            warn!("push: tokens_for_account failed: {e}");
            return Some(phones);
        }
    };
    tokens.retain(|t| phones.includes(&t.apns_token));

    let attempts = tokens.into_iter().map(|t| async move {
        let msg = PushMessage {
            token: t.apns_token,
            environment: t.environment,
            room_id: target.room_id.clone(),
            alert,
            badge,
            push_type: PushKind::Alert,
            call_id: None,
            video: false,
        };
        let outcome = sender.send(&msg).await;
        tracing::debug!(
            account_id = target.account_id,
            env = %msg.environment,
            ?alert,
            ?badge,
            ?outcome,
            "push: sent"
        );
        match outcome {
            SendOutcome::Delivered => None,
            SendOutcome::Transient => Some(msg.token),
            SendOutcome::DropToken => {
                if let Err(e) =
                    delete_token_value(store.pool(), target.account_id, &msg.token).await
                {
                    warn!("push: delete_token_value failed: {e}");
                }
                None
            }
        }
    });
    let failed: HashSet<String> = join_all(attempts).await.into_iter().flatten().collect();
    (!failed.is_empty()).then_some(Phones::Only(failed))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Whether `locks` would hand out this account's lock right now.
    async fn is_free(locks: &AccountLocks, account_id: i64) -> bool {
        tokio::time::timeout(Duration::from_millis(20), locks.lock(account_id))
            .await
            .is_ok()
    }

    #[tokio::test]
    async fn one_account_waits_for_itself_and_not_for_others() {
        let locks = AccountLocks::new();
        let held = locks.lock(1).await;
        assert!(!is_free(&locks, 1).await);
        assert!(is_free(&locks, 2).await);
        drop(held);
        assert!(is_free(&locks, 1).await);
    }

    #[tokio::test]
    async fn locks_nobody_holds_are_forgotten() {
        let locks = AccountLocks::new();
        for account_id in 0..100 {
            drop(locks.lock(account_id).await);
        }
        let _held = locks.lock(1).await;
        let _other = locks.lock(2).await;
        assert_eq!(locks.inner.lock().unwrap().len(), 2);
        // Dropping the forgotten ones didn't drop the one in use.
        assert!(!is_free(&locks, 1).await);
    }

    #[test]
    fn a_push_is_retried_after_1_5_and_30_seconds() {
        assert_eq!(
            PUSH_RETRY_DELAYS
                .iter()
                .map(Duration::as_secs)
                .collect::<Vec<_>>(),
            [1, 5, 30]
        );
    }
}
