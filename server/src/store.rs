use chrono::{DateTime, Utc};
use sqlx::{PgConnection, PgPool};

/// One per-recipient row in the v0.3 `messages` table. The same logical
/// message has N rows (one per recipient) sharing the same `id`/`room_id`/
/// `from_account_id`/`ts`, each with its own addressed `body` ciphertext.
/// Composite PK is `(id, recipient_account_id)`.
#[derive(Debug, Clone)]
pub struct MessageRow {
    pub id: String,
    pub room_id: String,
    pub from_account_id: i64,
    pub recipient_account_id: i64,
    pub body: String,
    pub ts: DateTime<Utc>,
    /// Read receipt: true when *another* recipient of this message id has read
    /// it. Output-only — computed by [`Store::messages_for_recipient`] and
    /// ignored on insert (the column defaults NULL, then `mark_read` sets it).
    pub read: bool,
    /// Whether this row counts as an unread message: false for a reaction, an
    /// edit, an unsend or a timeline line (`Send.notify`).
    pub counts: bool,
}

/// The message a Send takes back. Everything but `message_id` is the server's
/// own knowledge: the authenticated sender, and a room they're a member of.
#[derive(Debug, Clone, Copy)]
pub struct Unsend<'a> {
    pub room_id: &'a str,
    pub sender_account_id: i64,
    /// From the client, so it may name any message.
    pub message_id: &'a str,
}

/// A row [`Store::mark_read`] just marked read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReadRow {
    pub id: String,
    pub from_account_id: i64,
    /// Whether it counted as unread, so reading it lowered the count.
    pub counts: bool,
}

#[derive(Clone)]
pub struct Store {
    pool: PgPool,
}

type MessageDbRow = (String, String, i64, i64, String, DateTime<Utc>, bool, bool);

impl Store {
    pub async fn connect(database_url: &str) -> anyhow::Result<Self> {
        let pool = PgPool::connect(database_url).await?;
        sqlx::migrate!("./migrations").run(&pool).await?;
        Ok(Self { pool })
    }

    pub fn pool(&self) -> &PgPool {
        &self.pool
    }

    pub async fn insert(&self, row: MessageRow) -> anyhow::Result<()> {
        sqlx::query(
            "INSERT INTO messages (id, room_id, from_account_id, recipient_account_id, body, ts, counts)
             VALUES ($1, $2, $3, $4, $5, $6, $7)
             ON CONFLICT (id, recipient_account_id) DO NOTHING",
        )
        .bind(&row.id)
        .bind(&row.room_id)
        .bind(row.from_account_id)
        .bind(row.recipient_account_id)
        .bind(&row.body)
        .bind(row.ts)
        .bind(row.counts)
        .execute(&self.pool)
        .await?;
        Ok(())
    }

    /// Atomically insert all per-recipient rows for one logical Send. Either
    /// every recipient lands or none do — without this, a mid-loop failure
    /// would leave earlier recipients with a row the sender thinks failed
    /// (sender 500s and retries → duplicates for earlier recipients, nothing
    /// for later ones).
    ///
    /// The message it `unsends`, if any, stops counting as unread in the same
    /// transaction: a stored unsend whose target still counts would leave the
    /// badge showing a message that's gone. True if that changed a count, i.e.
    /// the target was still unread and counting for someone.
    pub async fn insert_many(
        &self,
        rows: &[MessageRow],
        unsends: Option<Unsend<'_>>,
    ) -> anyhow::Result<bool> {
        let mut tx = self.pool.begin().await?;
        for row in rows {
            sqlx::query(
                "INSERT INTO messages (id, room_id, from_account_id, recipient_account_id, body, ts, counts)
                 VALUES ($1, $2, $3, $4, $5, $6, $7)
                 ON CONFLICT (id, recipient_account_id) DO NOTHING",
            )
            .bind(&row.id)
            .bind(&row.room_id)
            .bind(row.from_account_id)
            .bind(row.recipient_account_id)
            .bind(&row.body)
            .bind(row.ts)
            .bind(row.counts)
            .execute(&mut *tx)
            .await?;
        }
        let stopped = match unsends {
            Some(unsend) => stop_counting(&mut tx, unsend).await?,
            None => false,
        };
        tx.commit().await?;
        Ok(stopped)
    }

    /// Replay every message in `room_id` addressed to `recipient_account_id`,
    /// after `since_message_id` (exclusive). Ordered by ULID `id ASC` —
    /// ULIDs are monotonic so this is the correct replay order in v0.3.
    ///
    /// Invariant: `since_message_id` (and every stored `id`) is a canonical
    /// 26-char Crockford-base32 ULID — `Ulid::new().to_string()` always emits
    /// uppercase, and we never accept rows from any other source. The `id > $3`
    /// string comparison relies on consistent casing across all historical
    /// rows; if that ever changes (mixed-case ULIDs, externally inserted ids),
    /// the ordering will silently misbehave.
    pub async fn messages_for_recipient(
        &self,
        room_id: &str,
        recipient_account_id: i64,
        since_message_id: Option<&str>,
    ) -> anyhow::Result<Vec<MessageRow>> {
        // `read` is true when another recipient of the same message id has it
        // marked read. Meaningful for the caller's own self-copies (did the
        // partner read what I sent?); harmless for incoming messages, where the
        // client never renders a send marker anyway.
        let read_and_counts = "EXISTS (SELECT 1 FROM messages r
                 WHERE r.id = m.id
                   AND r.recipient_account_id <> m.recipient_account_id
                   AND r.read_at IS NOT NULL) AS read, m.counts";
        let rows = if let Some(since) = since_message_id {
            sqlx::query_as::<_, MessageDbRow>(&format!(
                "SELECT m.id, m.room_id, m.from_account_id, m.recipient_account_id, m.body, m.ts,
                        {read_and_counts}
                 FROM messages m
                 WHERE m.room_id = $1 AND m.recipient_account_id = $2 AND m.id > $3
                 ORDER BY m.id ASC"
            ))
            .bind(room_id)
            .bind(recipient_account_id)
            .bind(since)
            .fetch_all(&self.pool)
            .await?
        } else {
            sqlx::query_as::<_, MessageDbRow>(&format!(
                "SELECT m.id, m.room_id, m.from_account_id, m.recipient_account_id, m.body, m.ts,
                        {read_and_counts}
                 FROM messages m
                 WHERE m.room_id = $1 AND m.recipient_account_id = $2
                 ORDER BY m.id ASC"
            ))
            .bind(room_id)
            .bind(recipient_account_id)
            .fetch_all(&self.pool)
            .await?
        };
        Ok(rows
            .into_iter()
            .map(
                |(id, room_id, from_account_id, recipient_account_id, body, ts, read, counts)| {
                    MessageRow {
                        id,
                        room_id,
                        from_account_id,
                        recipient_account_id,
                        body,
                        ts,
                        read,
                        counts,
                    }
                },
            )
            .collect())
    }

    /// Mark every message in `room_id` addressed to `reader_account_id` as read,
    /// up to and including `up_to_message_id`, skipping the reader's own
    /// self-copies and rows already read. Returns the rows that flipped so the
    /// caller can notify each sender. Idempotent: a second call with the same
    /// watermark flips nothing.
    pub async fn mark_read(
        &self,
        room_id: &str,
        reader_account_id: i64,
        up_to_message_id: &str,
    ) -> anyhow::Result<Vec<ReadRow>> {
        let rows = sqlx::query_as::<_, (String, i64, bool)>(
            "UPDATE messages
             SET read_at = now()
             WHERE room_id = $1
               AND recipient_account_id = $2
               AND from_account_id <> $2
               AND read_at IS NULL
               AND id <= $3
             RETURNING id, from_account_id, counts",
        )
        .bind(room_id)
        .bind(reader_account_id)
        .bind(up_to_message_id)
        .fetch_all(&self.pool)
        .await?;
        Ok(rows
            .into_iter()
            .map(|(id, from_account_id, counts)| ReadRow {
                id,
                from_account_id,
                counts,
            })
            .collect())
    }

    /// The ids of `sender_account_id`'s own messages in `room_id` that the
    /// partner has marked read (the partner's recipient row has `read_at` set),
    /// ascending. Drives read-state backfill on subscribe: the live `Read` frame
    /// is missed while the sender is offline, and the watermarked message replay
    /// (`messages_for_recipient`, `id > since`) never re-delivers an
    /// already-synced message whose read flag flipped *after* it was synced.
    pub async fn read_sent_message_ids(
        &self,
        room_id: &str,
        sender_account_id: i64,
    ) -> anyhow::Result<Vec<String>> {
        let rows = sqlx::query_as::<_, (String,)>(
            "SELECT id FROM messages
             WHERE room_id = $1
               AND from_account_id = $2
               AND recipient_account_id <> $2
               AND read_at IS NOT NULL
             ORDER BY id ASC",
        )
        .bind(room_id)
        .bind(sender_account_id)
        .fetch_all(&self.pool)
        .await?;
        Ok(rows.into_iter().map(|(id,)| id).collect())
    }

    /// When the newest message `reader_account_id` has read in `room_id` was
    /// sent, or `None` if they've read nothing there. Sent back on subscribe as
    /// the client's unread marker: the app counts unread locally and its marker
    /// file can be lost, while `read_at` here is durable. Everything older is
    /// already read, because `mark_read` flips every row up to its watermark.
    pub async fn newest_read_incoming_ts(
        &self,
        room_id: &str,
        reader_account_id: i64,
    ) -> anyhow::Result<Option<DateTime<Utc>>> {
        let (ts,): (Option<DateTime<Utc>>,) = sqlx::query_as(
            "SELECT MAX(ts) FROM messages
             WHERE room_id = $1
               AND recipient_account_id = $2
               AND from_account_id <> $2
               AND read_at IS NOT NULL",
        )
        .bind(room_id)
        .bind(reader_account_id)
        .fetch_one(&self.pool)
        .await?;
        Ok(ts)
    }

    /// Total unread messages for an account, across all its rooms: the app-icon
    /// badge. Leaves out rows that don't count (reactions, edits, unsends and
    /// unsent messages) and the account's own self-copies.
    pub async fn unread_count(&self, account_id: i64) -> anyhow::Result<i64> {
        let (n,): (i64,) = sqlx::query_as(
            "SELECT COUNT(*) FROM messages
             WHERE recipient_account_id = $1
               AND from_account_id <> $1
               AND read_at IS NULL
               AND counts",
        )
        .bind(account_id)
        .fetch_one(&self.pool)
        .await?;
        Ok(n)
    }

    /// [`Self::unread_count`] for one room: what the `Unread` frame carries.
    pub async fn unread_count_in_room(
        &self,
        account_id: i64,
        room_id: &str,
    ) -> anyhow::Result<i64> {
        let (n,): (i64,) = sqlx::query_as(
            "SELECT COUNT(*) FROM messages
             WHERE recipient_account_id = $1
               AND room_id = $2
               AND from_account_id <> $1
               AND read_at IS NULL
               AND counts",
        )
        .bind(account_id)
        .bind(room_id)
        .fetch_one(&self.pool)
        .await?;
        Ok(n)
    }

    /// Whether `recipient_account_id` still has this message unread, and it
    /// still counts. False once it's read, unsent, or deleted with its room, so
    /// a push about it would be wrong.
    pub async fn is_unread_message(
        &self,
        message_id: &str,
        recipient_account_id: i64,
    ) -> anyhow::Result<bool> {
        let (unread,): (bool,) = sqlx::query_as(
            "SELECT EXISTS (SELECT 1 FROM messages
             WHERE id = $1
               AND recipient_account_id = $2
               AND read_at IS NULL
               AND counts)",
        )
        .bind(message_id)
        .bind(recipient_account_id)
        .fetch_one(&self.pool)
        .await?;
        Ok(unread)
    }

    /// Whether this message is still stored for `recipient_account_id`, read or
    /// not. False once its room is deleted.
    pub async fn has_message(
        &self,
        message_id: &str,
        recipient_account_id: i64,
    ) -> anyhow::Result<bool> {
        let (stored,): (bool,) = sqlx::query_as(
            "SELECT EXISTS (SELECT 1 FROM messages
             WHERE id = $1 AND recipient_account_id = $2)",
        )
        .bind(message_id)
        .bind(recipient_account_id)
        .fetch_one(&self.pool)
        .await?;
        Ok(stored)
    }
}

/// Stop an unsent message counting as unread. True if that changed a count.
///
/// The rule is enforced here, since the id comes from the client: only the
/// message's own sender, and only in the room they named. Anything else matches
/// no row.
async fn stop_counting(conn: &mut PgConnection, unsend: Unsend<'_>) -> sqlx::Result<bool> {
    let done = sqlx::query(
        "UPDATE messages
         SET counts = FALSE
         WHERE id = $1
           AND room_id = $2
           AND from_account_id = $3
           AND recipient_account_id <> $3
           AND read_at IS NULL
           AND counts",
    )
    .bind(unsend.message_id)
    .bind(unsend.room_id)
    .bind(unsend.sender_account_id)
    .execute(conn)
    .await?;
    Ok(done.rows_affected() > 0)
}
