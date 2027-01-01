# Photos like iMessage

Issues: #124 (look), #68 (show at once, retry), #66 (file references), #57
(progress). Agreed with Court on 2027-01-01.

## Why

Photos should feel like they do in iMessage: several sent together stay
together, they show the moment you tap send, they look sharp, and none is ever
lost. Today each photo is its own message, nothing shows while it uploads, and a
dropped connection loses the rest.

## Goals

- Photos sent together are **one message**: one unread, one notification.
- The group shows at once, with progress, and survives a lost connection or a
  closed app. Retrying sends only what is missing.
- Sharp previews, without making messages heavy.
- Two or three photos make a collage, four or more a stack. Full screen swipes
  through them; "7 Photos" opens a grid.

Not goals: sharing or forwarding out of the app, editing photos, albums.

## Approaches considered

1. **One message per photo plus a group id.** Old versions keep working, and
   per-photo reactions come free. But five photos are five unread and five
   notifications, and a group can arrive incomplete.
2. **One message holding every photo (chosen).** Right counts, and a group is
   whole or not there. Needs both phones updated, and a photo index on
   reactions and replies.

For previews: raising the server's message limit was the other option. It makes
every catch-up heavier and the previews would still be small.

## The message

A new kind, `photos`. One photo or video on its own stays `file`.

```json
{"v":1,"kind":"photos","items":[<descriptor>, ...],"caption":"...","replyTo":{}}
```

- 2 to 20 items. More than 20 picked go out as several groups.
- A version that doesn't know `photos` keeps the message hidden and shows it
  once updated (`UnsupportedContent`), so nothing is lost.
- A descriptor may carry `preview`: `{blob_key, key, nonce}`, a second encrypted
  file with a JPEG up to 1080 px. `thumb` shrinks to a blurry placeholder of at
  most 1,000 bytes. Twenty photos then fit the 96 KiB limit with room for a
  caption. One photo on its own keeps its clearer inline picture, which older
  versions show.
- A reaction may carry `photo`, the index it is on; so may a reply's reference.
  Without it, the whole message (or its first photo) is meant.
- Reacting and replying are offered once the server has the message: before that
  the other phone has no id to match them to.
- The server names the message or upload an error is about (`client_msg_id`,
  `request_id`), so the app can fail that one and carry on with the rest.

Apart from naming errors, the server needs no change, and it learns nothing new: it sees encrypted files and
an encrypted message, as before.

## Sending

1. On send, each picture is copied into the decrypted media cache and a row is
   written to a new `media_uploads` table in the encrypted local database. The
   group appears in the chat.
2. An uploader works through the rows whenever there is a connection: encrypt,
   upload preview and full file, save the file keys it got. Progress is in
   memory only.
3. When every item is up, the message goes into the normal outbox under the same
   `client_msg_id`, and the row is deleted.

- **Lost connection or closed app:** the row stays and the uploader continues
  when it can. Finished items are not uploaded again.
- **Failure that isn't the connection** (three tries, or the local file is gone):
  "Couldn't send · tap to retry", on the photo that failed.
- **Delete while sending** removes the row and its files.
- **Sign-out** waits for the uploader to stop, then deletes the rows with the
  database, and the media cache as today.

My call: issue #68 asked for ciphertext on disk while waiting. The media cache
already holds every photo decrypted once it has been seen, and sign-out wipes
it, so a second encrypted copy would add parts without hiding anything.

## In the chat

- **Collage (2-3):** one below the other, overlapping at the edges, shifted left
  and right, tilted one or two degrees.
- **Stack (4+):** the first photo in front, up to three more fanned out behind.
  Above it, a grid icon and "7 Photos". Its badge also shows reactions on the
  photos behind the front one.
- **Tap a photo:** full screen on black, opened on that photo, swipe for the
  rest, swipe down to close. The title is who sent it and when.
- **Tap "7 Photos":** a two-column grid. Select at the top, then Reply and Save. With
  nothing selected, Reply quotes the group and Save takes all of it. Press and
  hold a photo to react to it, reply to it or save it.
- The caption is its own bubble below and carries the time and read mark.

## Checks

- Unit tests for the message, the size of a 20-photo group, the uploader (lost
  connection, restart, partial failure, delete), and each layout.
- Both simulators: send 3 and 7, airplane-style drop mid-upload, app closed
  mid-upload, react to one photo, reply to one photo.
- Court reviews the screens before merging.
