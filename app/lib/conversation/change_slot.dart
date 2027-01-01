/// One thing about a message that a later change replaces: its text, or one
/// person's reaction on it (or on one photo of it). The newest change applied
/// to each is kept, in `MessageStore` and `MessageDb` both, because catching up
/// with the server can bring an older one again.
typedef ChangeSlot = ({String target, String slot});

/// [by] is part of it: an edit by someone who isn't the author never applies,
/// so it mustn't make the author's own look old either.
ChangeSlot editSlot(String target, String by) =>
    (target: target, slot: 'edit:$by');

/// [key] is the `Msg.reactionKey`.
ChangeSlot reactionSlot(String target, String key) =>
    (target: target, slot: 'reaction:$key');
