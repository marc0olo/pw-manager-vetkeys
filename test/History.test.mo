import Blob "mo:core/Blob";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import History "../src/backend/lib/History";

/// The event log, tested without a replica.
///
/// These are the properties that decide whether a deleted or edited secret is
/// recoverable, so they belong where they can be run for free — and where `now`
/// and liveness are arguments rather than a clock and a canister.

let alice = Principal.fromText("2ibo7-dia");
let bob = Principal.fromText("aaaaa-aa");
let vault = Text.encodeUtf8("Personal");
let other = Text.encodeUtf8("Work");
let key = func(t : Text) : Blob { Text.encodeUtf8(t) };

let T0 : Nat64 = 1_000_000_000_000;
let nothingLive = func(_ : Blob) : Bool { false };
let allLive = func(_ : Blob) : Bool { true };
let onlyLive = func(live : Text) : Blob -> Bool {
  func(k : Blob) : Bool { Blob.compare(k, key live) == #equal };
};

// The sweep's work budget, as a count: `budget n` lets it carry on past the
// first secret `n` more times. The canister answers from the instruction
// counter instead, which a test has no use for.
let always = func() : Bool = true;
let budget = func(n : Nat) : () -> Bool {
  var left = n;
  func() : Bool { if (left == 0) false else { left -= 1; true } };
};

var seq : Nat64 = 0;
let add = func(store : History.Store, mapName : Blob, k : Text, v : ?Text, at : Nat64, by : Principal, kind : History.Kind) : History.Store {
  let entry = {
    value = switch (v) { case (null) { null }; case (?text) { ?Text.encodeUtf8(text) } };
    at;
    by;
    kind;
  };
  // The store is mutable; returning it keeps `store := add(...)` readable.
  History.append(store, (alice, mapName, key k, seq), entry);
  seq += 1;
  store;
};

do {
  // The retention constant has to be written as a literal, so check the
  // arithmetic it stands for rather than trusting the digits.
  assert History.RETENTION_NS == 90 * 24 * 60 * 60 * 1_000_000_000;
};

do {
  // The fix, stated as a property. Deleting the same key twice must produce two
  // rows: with one row per key, the second deletion replaced the first, so
  // anyone who could write could destroy a trashed secret by re-inserting at
  // its key and deleting again — and the replacement carried their principal.
  var store = History.empty();
  store := add(store, vault, "k1", ?"the real secret", T0, alice, #Deleted);
  store := add(store, vault, "k1", ?"overwritten by bob", T0 + 1, bob, #Deleted);

  let rows = History.forKey(store, alice, vault, key "k1");
  assert rows.size() == 2;
  // Both survive, and the original is still readable.
  var sawOriginal = false;
  for ((_, entry) in rows.values()) {
    if (entry.value == ?Text.encodeUtf8("the real secret")) { sawOriginal := true };
  };
  assert sawOriginal;
};

do {
  // An edit keeps the value it replaced. This is what trash never covered:
  // deletions were recoverable, edits silently destroyed the previous secret.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, alice, #Edited);
  store := add(store, vault, "k1", ?"v2", T0 + 1, bob, #Edited);
  assert History.forKey(store, alice, vault, key "k1").size() == 2;
  // Still live, so none of it is trash.
  assert History.trash(store, alice, vault, allLive, T0 + 2).size() == 0;
};

do {
  // Trash is the newest event for a key with no live value — one row per
  // secret, not one per event, or "restore all" would replay every version and
  // each insert would overwrite the last.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, alice, #Edited);
  store := add(store, vault, "k1", ?"v2", T0 + 1, alice, #Deleted);

  let rows = History.trash(store, alice, vault, nothingLive, T0 + 2);
  assert rows.size() == 1;
  assert rows[0].2.value == ?Text.encodeUtf8("v2");
};

do {
  // Liveness is what takes a secret out of the trash, not the removal of a row.
  // That is what leaves a writer unable to destroy anything, and what lets a
  // recovered secret keep its history.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, alice, #Deleted);
  assert History.trash(store, alice, vault, nothingLive, T0 + 1).size() == 1;

  // Same store, key now live: gone from the trash, history untouched.
  assert History.trash(store, alice, vault, allLive, T0 + 1).size() == 0;
  assert History.forKey(store, alice, vault, key "k1").size() == 1;
};

do {
  // Expiry belongs to the secret. A live secret's history never expires,
  // however old — otherwise a two-year-old version would vanish from under a
  // secret still in use.
  var store = History.empty();
  store := add(store, vault, "k1", ?"ancient", T0, alice, #Edited);
  let rows = History.forKey(store, alice, vault, key "k1");
  assert not History.groupExpired(rows, true, T0 + 10 * History.RETENTION_NS);
};

do {
  // A deleted secret's whole group expires together, 90 days after the
  // *deletion* — not per row, or an old version would expire while yesterday's
  // deletion stayed and "the secret and its history go together" would be false.
  var store = History.empty();
  store := add(store, vault, "k1", ?"old version", T0, alice, #Edited);
  store := add(store, vault, "k1", ?"final", T0 + History.RETENTION_NS, alice, #Deleted);
  let rows = History.forKey(store, alice, vault, key "k1");

  // The edit is far older than retention, but the deletion anchors the clock.
  assert not History.groupExpired(rows, false, T0 + History.RETENTION_NS + 1);
  assert History.groupExpired(rows, false, T0 + 2 * History.RETENTION_NS);
};

do {
  // The case where liveness is load-bearing: a secret whose newest event is a
  // deletion but which holds a value again. Reachable from the app — you have
  // an item open, someone else deletes it, you save — so the insert lands at a
  // key whose last recorded event was a deletion.
  //
  // Its history must not expire on that stale deletion's clock: the secret is
  // in use, and the row is a version of something live.
  var store = History.empty();
  store := add(store, vault, "k1", ?"before", T0, bob, #Deleted);
  let rows = History.forKey(store, alice, vault, key "k1");
  let long = T0 + 10 * History.RETENTION_NS;
  assert History.groupExpired(rows, false, long);
  assert not History.groupExpired(rows, true, long);
  // And it is not offered for recovery either, because it is not deleted.
  assert History.trash(store, alice, vault, allLive, long).size() == 0;
};

do {
  // Restoring inside the window stops the group expiring, which is how
  // recovery brings the history back with the secret.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, alice, #Deleted);
  store := add(store, vault, "k1", null, T0 + 1, alice, #Restored);
  let rows = History.forKey(store, alice, vault, key "k1");
  // Newest event is a restore, so nothing is counting down.
  assert not History.groupExpired(rows, false, T0 + 10 * History.RETENTION_NS);
};

do {
  // Discarding is scoped to secrets with no live value. Dropping every row for
  // the vault would take the version history of secrets that are still there,
  // so emptying the trash before sharing would silently destroy live data.
  var store = History.empty();
  store := add(store, vault, "gone", ?"deleted thing", T0, alice, #Deleted);
  store := add(store, vault, "kept", ?"old version of a live thing", T0, alice, #Edited);

  assert History.discardTrash(store, alice, vault, onlyLive "kept") == 1;
  assert History.forKey(store, alice, vault, key "gone").size() == 0;
  assert History.forKey(store, alice, vault, key "kept").size() == 1;
};

do {
  // Dropping a live secret's history clears the ciphertext and keeps the
  // events, so "edited by X at T" survives: pruning must not be a way to
  // launder the audit trail.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, bob, #Edited);
  store := add(store, vault, "k1", ?"v2", T0 + 1, bob, #Edited);

  assert History.dropHistory(store, alice, vault, key "k1") == 2;
  let rows = History.forKey(store, alice, vault, key "k1");
  assert rows.size() == 2;
  for ((_, entry) in rows.values()) {
    assert entry.value == null;
    // The record of who and when is what is being preserved.
    assert Principal.compare(entry.by, bob) == #equal;
  };
};

do {
  // A group whose newest event carries no value has nothing to put back, so it
  // is history rather than trash — otherwise the dialog would offer a Restore
  // that could only fail.
  var store = History.empty();
  store := add(store, vault, "k1", null, T0, alice, #Deleted);
  assert History.trash(store, alice, vault, nothingLive, T0 + 1).size() == 0;
};

do {
  // Scoped to one vault, by owner *and* name: a vault is the pair, not the name.
  var store = History.empty();
  store := add(store, vault, "k1", ?"x", T0, alice, #Deleted);
  store := add(store, other, "k1", ?"y", T0, alice, #Deleted);

  assert History.discardTrash(store, alice, vault, nothingLive) == 1;
  assert History.trash(store, alice, other, nothingLive, T0 + 1).size() == 1;
  assert History.forKey(store, alice, vault, key "k1").size() == 0;
};

do {
  // Sweeping changes nothing a reader could see: the read paths already exclude
  // an expired group. This is what makes a late or skipped tick survivable.
  var store = History.empty();
  store := add(store, vault, "k1", ?"x", T0, alice, #Deleted);
  let late = T0 + 2 * History.RETENTION_NS;
  let before = History.trash(store, alice, vault, nothingLive, late).size();
  ignore History.sweep(store, always, func(_ : History.Secret) : Bool = false, late);
  assert History.trash(store, alice, vault, nothingLive, late).size() == before;
};

do {
  // One entry per distinct secret, however many events each has.
  var store = History.empty();
  for (k in ["a", "b", "a", "c", "b"].values()) {
    store := add(store, vault, k, ?"x", T0, alice, #Edited);
  };
  assert History.keysIn(store, alice, vault).size() == 3;
};

do {
  // Pruning is not restricted to live secrets, and applied to a deleted one it
  // takes the group out of the trash rather than leaving a listed row whose
  // value has gone. That is what lets the poll's digest stand in for the
  // ciphertext: a cleared value changes the row *set*, never a listed row's
  // meaning.
  var store = History.empty();
  store := add(store, vault, "k1", ?"deleted secret", T0, alice, #Deleted);
  assert History.trash(store, alice, vault, nothingLive, T0 + 1).size() == 1;

  assert History.dropHistory(store, alice, vault, key "k1") == 1;
  let after = store;
  // Gone from the trash, so nothing offers a Restore that could only fail.
  assert History.trash(after, alice, vault, nothingLive, T0 + 1).size() == 0;
  // But the event survives: who deleted it, and when, is still on the record.
  let rows = History.forKey(after, alice, vault, key "k1");
  assert rows.size() == 1;
  assert rows[0].1.value == null;
  assert rows[0].1.kind == #Deleted;
};

do {
  // The sweep reclaims an expired deletion and nothing else: a live secret's
  // old versions stay however old, and a deletion inside the window stays.
  var store = History.empty();
  store := add(store, vault, "gone", ?"v", T0, alice, #Deleted);
  store := add(store, vault, "kept", ?"old version", T0, alice, #Edited);
  store := add(store, vault, "recent", ?"v", T0 + History.RETENTION_NS, alice, #Deleted);
  let late = T0 + History.RETENTION_NS + 1;

  let (reclaimed, more) = History.sweep(store, always, func(_ : History.Secret) : Bool = false, late);
  assert reclaimed == 1;
  assert not more;
  assert History.forKey(store, alice, vault, key "gone").size() == 0;
  assert History.forKey(store, alice, vault, key "kept").size() == 1;
  assert History.forKey(store, alice, vault, key "recent").size() == 1;
};

do {
  // The whole group goes, not only the deletion: the secret and its history
  // expire together.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, alice, #Edited);
  store := add(store, vault, "k1", ?"v2", T0 + 1, alice, #Deleted);
  let (reclaimed, _) = History.sweep(store, always, func(_ : History.Secret) : Bool = false, T0 + 1 + History.RETENTION_NS);
  assert reclaimed == 2;
  assert History.forKey(store, alice, vault, key "k1").size() == 0;
};

do {
  // Only what is due is looked at, and nothing is looked at twice. Liveness is
  // the expensive question — a read from the library — so count it: a secret
  // still inside its window is never asked about, and a second run over the
  // same store asks nothing at all.
  var store = History.empty();
  store := add(store, vault, "due", ?"v", T0, alice, #Deleted);
  store := add(store, vault, "notYet", ?"v", T0 + History.RETENTION_NS, alice, #Deleted);
  var asked = 0;
  let counting = func(_ : History.Secret) : Bool { asked += 1; false };
  let late = T0 + History.RETENTION_NS;

  ignore History.sweep(store, always, counting, late);
  assert asked == 1;
  ignore History.sweep(store, always, counting, late);
  assert asked == 1;
};

do {
  // Bounded by `canContinue`, asked before every secret after the first; the
  // rest is reported rather than dropped, and the next run picks it up.
  var store = History.empty();
  for (k in ["a", "b", "c"].values()) { store := add(store, vault, k, ?"v", T0, alice, #Deleted) };
  let late = T0 + History.RETENTION_NS;
  let nobody = func(_ : History.Secret) : Bool = false;

  let (first, more) = History.sweep(store, budget 1, nobody, late);
  assert first == 2;
  assert more;
  let (second, stillMore) = History.sweep(store, budget 1, nobody, late);
  assert second == 1;
  assert not stillMore;
  assert History.keysIn(store, alice, vault).size() == 0;
};

do {
  // Every run makes progress: with no budget at all, the first due secret is
  // still handled. Otherwise a run that stops before its first secret would be
  // rescheduled forever without moving.
  var store = History.empty();
  for (k in ["a", "b"].values()) { store := add(store, vault, k, ?"v", T0, alice, #Deleted) };
  let (reclaimed, more) = History.sweep(store, budget 0, func(_ : History.Secret) : Bool = false, T0 + History.RETENTION_NS);
  assert reclaimed == 1;
  assert more;
};

do {
  // The budget is not asked when nothing is due, so an empty run cannot report
  // work it does not have.
  var store = History.empty();
  store := add(store, vault, "k", ?"v", T0, alice, #Deleted);
  let (reclaimed, more) = History.sweep(store, budget 0, func(_ : History.Secret) : Bool = false, T0);
  assert reclaimed == 0;
  assert not more;
};

do {
  // A stale entry reclaims nothing. Restored inside the window, the secret's
  // deletion clock stopped; its index entry still falls due and must be
  // re-checked rather than trusted.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, alice, #Deleted);
  store := add(store, vault, "k1", null, T0 + 1, alice, #Restored);
  let (reclaimed, _) = History.sweep(store, always, func(_ : History.Secret) : Bool = false, T0 + 10 * History.RETENTION_NS);
  assert reclaimed == 0;
  assert History.forKey(store, alice, vault, key "k1").size() == 2;
};

do {
  // Deleted, restored, deleted again: the first entry is stale when it falls
  // due, and the second one reclaims the group on its own day.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v1", T0, alice, #Deleted);
  store := add(store, vault, "k1", null, T0 + 1, alice, #Restored);
  store := add(store, vault, "k1", ?"v1", T0 + History.RETENTION_NS, alice, #Deleted);
  let nobody = func(_ : History.Secret) : Bool = false;

  let (early, _) = History.sweep(store, always, nobody, T0 + History.RETENTION_NS + 1);
  assert early == 0;
  let (onTime, _) = History.sweep(store, always, nobody, T0 + 2 * History.RETENTION_NS);
  assert onTime == 3;
};

do {
  // Liveness wins over a deletion clock: a key holding a value again keeps its
  // history, whatever the index says.
  var store = History.empty();
  store := add(store, vault, "k1", ?"v", T0, bob, #Deleted);
  let (reclaimed, _) = History.sweep(store, always, func(_ : History.Secret) : Bool = true, T0 + 10 * History.RETENTION_NS);
  assert reclaimed == 0;
  assert History.forKey(store, alice, vault, key "k1").size() == 1;
};

do {
  // Ranges stay inside their vault and their secret: a key that sorts right
  // after another, or a vault right after another, is not swept up with it.
  var store = History.empty();
  store := add(store, vault, "k", ?"v", T0, alice, #Deleted);
  store := add(store, vault, "k2", ?"v", T0, alice, #Edited);
  store := add(store, other, "k", ?"v", T0, alice, #Edited);
  assert History.forKey(store, alice, vault, key "k").size() == 1;
  assert History.keysIn(store, alice, vault).size() == 2;
  assert History.discardVault(store, alice, vault) == 2;
  assert History.forKey(store, alice, other, key "k").size() == 1;
};
