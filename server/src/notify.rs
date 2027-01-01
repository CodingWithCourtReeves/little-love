//! Telling an account about a change to its unread messages: the `Unread`
//! frame for its open sessions and the push for its phones.
//!
//! Invariant: of two frames, or of two pushes, the one counted earlier never
//! goes out after the one counted later, or the older number would stay until
//! something else changed it. Each count-then-send happens under a lock per
//! account ([`AccountLocks`]), so whoever sends last also counted last.
//! Counting after the change is committed is the caller's job.
//!
//! Frames and pushes have separate locks. A push attempt holds its lock for as
//! long as APNs takes to answer, and an open app shouldn't wait for that to
//! hear its count. Nothing keeps a frame and a push in order with each other,
//! and Apple wouldn't either; every change that lowers the count also pushes
//! the badge, so a phone that got an old number gets the new one after it.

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

/// How long to wait before counting again for an `Unread` frame that couldn't
/// be counted. Short: the app shows no badge number at all until it hears.
pub const UNREAD_RETRY_DELAYS: &[Duration] = &[Duration::from_millis(250), Duration::from_secs(1)];

/// One async lock per account, in memory: there is a single server instance,
/// and [`crate::routing::Routing`] relies on that too. Waiters go in order.
/// Don't take the same lock for one account twice in one task: it would wait
/// forever.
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

/// What this module keeps between calls: whose turn it is, and how patient to
/// be. One per server, in `AppState`.
pub struct Notify {
    /// Held to count and queue an `Unread` frame.
    pub frame_locks: AccountLocks,
    /// Held to count and make one push attempt.
    pub push_locks: AccountLocks,
    unread_retry_delays: &'static [Duration],
    push_retry_delays: &'static [Duration],
}

impl Notify {
    /// The production timings, or the test's own.
    pub fn new(
        unread_retry_delays: &'static [Duration],
        push_retry_delays: &'static [Duration],
    ) -> Self {
        Self {
            frame_locks: AccountLocks::new(),
            push_locks: AccountLocks::new(),
            unread_retry_delays,
            push_retry_delays,
        }
    }
}

impl Default for Notify {
    fn default() -> Self {
        Self::new(UNREAD_RETRY_DELAYS, PUSH_RETRY_DELAYS)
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

/// Why a phone gets a push. The ids are the server's.
#[derive(Debug, Clone)]
pub enum PushReason {
    /// A new message: once it's read or unsent there's nothing left to
    /// announce.
    Message(String),
    /// A reaction to one of their messages: still news after it's read, but not
    /// once its room is deleted.
    Reaction(String),
    /// Something other than a new message changed the count: a read, an unsend,
    /// or a deleted channel.
    CountLowered,
}

impl PushReason {
    fn alert(&self) -> PushAlert {
        match self {
            Self::Message(_) => PushAlert::Message,
            Self::Reaction(_) => PushAlert::Reaction,
            Self::CountLowered => PushAlert::BadgeOnly,
        }
    }

    /// Whether there's still something to tell `account_id`.
    async fn still_holds(&self, store: &Store, account_id: i64) -> anyhow::Result<bool> {
        match self {
            Self::Message(id) => store.is_unread_message(id, account_id).await,
            Self::Reaction(id) => store.has_message(id, account_id).await,
            Self::CountLowered => Ok(true),
        }
    }
}

/// Send `target` its unread count for the room, on every open session.
/// `read_up_to` is the `MarkRead` watermark this answers, if it answers one.
///
/// Call it after the change is committed and after queueing any frame the count
/// should follow. Returns after the first try, so the count directly follows
/// that frame. If it couldn't be counted, it's tried again in the background:
/// without a count the app shows no badge number until it reconnects.
pub async fn send_unread(state: &AppState, target: Target, read_up_to: Option<String>) {
    if try_unread(state, &target, &read_up_to).await {
        return;
    }
    let state = state.clone();
    tokio::spawn(async move {
        for delay in state.notify.unread_retry_delays {
            tokio::time::sleep(*delay).await;
            if try_unread(&state, &target, &read_up_to).await {
                return;
            }
        }
        // A read stays unconfirmed, so the app sends it again later.
        warn!(room_id = %target.room_id, "unread count: giving up");
    });
}

/// Count and deliver, once. False if it couldn't be counted: no frame then,
/// rather than a made-up number.
async fn try_unread(state: &AppState, target: &Target, read_up_to: &Option<String>) -> bool {
    let Some(store) = state.store.as_ref() else {
        return true;
    };
    let _turn = state.notify.frame_locks.lock(target.account_id).await;
    match store
        .unread_count_in_room(target.account_id, &target.room_id)
        .await
    {
        Ok(count) => {
            let frame = RoomServerFrame::Unread {
                room_id: target.room_id.clone(),
                count,
                read_up_to: read_up_to.clone(),
            };
            state.routing.deliver(&target.username, frame).await;
            true
        }
        Err(e) => {
            warn!(room_id = %target.room_id, "unread_count_in_room failed: {e}");
            false
        }
    }
}

/// Push to all of an account's phones, and try again the ones APNs didn't take.
/// Spawned, so a socket loop never waits for APNs.
///
/// Call it after the change is committed. A push goes out even with a session
/// open: iOS keeps a backgrounded app's socket alive for a while, so a live
/// session doesn't mean anyone is looking. The app hides the banner itself when
/// it's in front.
pub fn spawn_push(state: &AppState, account_id: i64, room_id: &str, reason: PushReason) {
    let (Some(sender), Some(store)) = (state.push.clone(), state.store.clone()) else {
        return;
    };
    let notify = state.notify.clone();
    let room_id = room_id.to_string();
    tokio::spawn(async move {
        let mut phones = Phones::All;
        let mut delays = notify.push_retry_delays.iter();
        loop {
            // Held for one attempt, never for a delay: the account's other
            // pushes would wait with it.
            let turn = notify.push_locks.lock(account_id).await;
            let failed = try_push(&sender, &store, account_id, &room_id, &reason, phones).await;
            drop(turn);
            let Some(failed) = failed else {
                return;
            };
            let Some(delay) = delays.next() else {
                warn!(room_id = %room_id, alert = ?reason.alert(), "push: giving up");
                return;
            };
            tokio::time::sleep(*delay).await;
            phones = failed;
        }
    });
}

/// Which of an account's phones an attempt is for.
enum Phones {
    All,
    /// The device ids that failed last time. Not their tokens: Apple can give a
    /// phone a new one while this waits.
    Only(HashSet<String>),
}

impl Phones {
    fn includes(&self, device_id: &str) -> bool {
        match self {
            Self::All => true,
            Self::Only(devices) => devices.contains(device_id),
        }
    }
}

/// One attempt at a push, to every phone in `phones` at once. Returns the
/// phones worth trying again, or `None` when there's nothing more to do. The
/// caller holds the account's push lock.
///
/// Everything is read fresh each time: the badge, whether the reason still
/// holds, and the tokens, since a phone may have signed into another account
/// while this waited.
async fn try_push(
    sender: &Arc<dyn PushSender>,
    store: &Store,
    account_id: i64,
    room_id: &str,
    reason: &PushReason,
    phones: Phones,
) -> Option<Phones> {
    match reason.still_holds(store, account_id).await {
        Ok(true) => {}
        Ok(false) => return None,
        // Can't tell, so announce it: a notification too many beats a message
        // nobody hears about.
        Err(e) => warn!("push: still_holds failed: {e}"),
    }
    let badge = match store.unread_count(account_id).await {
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
    let mut tokens = match tokens_for_account(store.pool(), account_id).await {
        Ok(tokens) => tokens,
        Err(e) => {
            warn!("push: tokens_for_account failed: {e}");
            return Some(phones);
        }
    };
    tokens.retain(|t| phones.includes(&t.device_id));

    let attempts = tokens.into_iter().map(|t| async move {
        let msg = PushMessage {
            token: t.apns_token,
            environment: t.environment,
            room_id: room_id.to_string(),
            alert,
            badge,
            push_type: PushKind::Alert,
            call_id: None,
            video: false,
        };
        let outcome = sender.send(&msg).await;
        tracing::debug!(
            account_id,
            env = %msg.environment,
            ?alert,
            ?badge,
            ?outcome,
            "push: sent"
        );
        match outcome {
            SendOutcome::Delivered => None,
            SendOutcome::Transient => Some(t.device_id),
            SendOutcome::DropToken => {
                if let Err(e) = delete_token_value(store.pool(), account_id, &msg.token).await {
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
