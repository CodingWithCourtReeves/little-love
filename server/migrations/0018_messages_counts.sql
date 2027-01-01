-- Whether a row counts as an unread message. Every stored row used to count,
-- so reactions, edits, unsends, call log lines and channel changes all raised
-- the badge. The sender now labels each Send (`notify`), and an unsend stops
-- its target counting. Schema-only: the DEFAULT keeps existing rows, and rows
-- from older apps, counting as they did before.
ALTER TABLE messages ADD COLUMN counts BOOLEAN NOT NULL DEFAULT TRUE;

-- Supports the unread count, per account (the badge) and per room (the
-- `Unread` frame). 0010's messages_recipient_unread_idx stays: mark-read
-- flips every unread row up to its watermark, counting or not.
CREATE INDEX messages_recipient_counting_idx
  ON messages (recipient_account_id, room_id)
  WHERE read_at IS NULL AND counts;
