import Blob "mo:core/Blob";
import Map "mo:core/Map";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";
import Iter "mo:core/Iter";
import List "mo:core/List";

/// Every version of every secret, as an append-only log of events.
///
/// One store serves three views, because they are the same rows read three ways:
///
/// - **trash** — the newest event for a key that has no live value
/// - **version history** — every value-carrying event for a key
/// - **audit log** — every event, without the ciphertext
///
/// ## Why events rather than items
///
/// Keying by `(owner, mapName, mapKey)` — one row per secret — meant a second
/// deletion of the same key *replaced* the first. Anyone who could write could
/// therefore destroy a trashed secret by re-inserting at its key and deleting
/// again, and the replacement carried their principal and timestamp, so the
/// record of who deleted it was theirs to choose. Keying by event closes both:
/// a later event adds a row, and no write path can remove or alter one.
///
/// ## Append-only, and what that rests on
///
/// Nothing here removes a row except {@link discardTrash}, {@link discardVault},
/// {@link dropHistory} and {@link sweep} — the first three are the owner's
/// decision, the last is storage reclamation. In particular **restoring removes nothing**: the trash
/// view is derived from whether a key has a live value, so an entry stops being
/// "in the trash" because the secret came back, not because a row was deleted.
///
/// That is what makes a writer unable to destroy anything. It also means a
/// trashed secret keeps its history, and a recovered one keeps it too, without
/// anything being moved: the ciphertext stays keyed as it always was, so it
/// still decrypts under the vault key.
///
/// ## Expiry is enforced on read, and per secret
///
/// "Expired entries are gone" must not depend on a timer having run: a timer
/// fires late, can be starved, and is not persisted across upgrades (it has to
/// be re-armed from an actor initialization expression). So the read paths
/// filter by age and {@link sweep} only reclaims bytes.
///
/// Expiry is a property of the **secret**, not of the row. A row is
/// unreachable once the key it belongs to has been deleted for longer than
/// retention — so a two-year-old version of a live secret stays, and deleting
/// that secret starts one clock over its whole history. Restore inside the
/// window and the group stops expiring, which is why recovery brings the
/// history back with it.
///
/// Self-contained: every function takes the store, `now`, and — where liveness
/// matters — a predicate supplied by the caller. Nothing reads a clock, a
/// caller or canister state, which is what lets these rules be tested without a
/// replica.
module {

  /// How long a deleted secret and its history can be recovered: 90 days, in
  /// nanoseconds.
  ///
  /// Written out rather than computed. A module-level `let` must be a static
  /// expression, so `90 * 24 * 60 * 60 * 1_000_000_000` does not compile here —
  /// the test suite checks the number against that product.
  public let RETENTION_NS : Nat64 = 7_776_000_000_000_000;

  /// Why a version stopped being current, or that a secret began.
  public type Kind = {
    /// A first write, superseding nothing. Carries no value — the value it
    /// created is the live one. Recorded so that every secret has an
    /// authoritative creation time and an author: without it a never-edited
    /// secret has no canister-side record at all, and the only timestamp is
    /// the one the writer put inside the plaintext.
    #Created;
    /// Superseded by a write. Carries the value it replaced.
    #Edited;
    /// Removed from the map. Carries the value it removed.
    #Deleted;
    /// Put back. Carries no value: the key was empty, so the insert superseded
    /// nothing. Recorded anyway, or "who restored this" would go unrecorded.
    #Restored;
  };

  /// `seq` is what makes a row an event rather than a secret. Monotonic and
  /// canister-wide, so it also orders events across vaults for the audit log.
  public type Key = (Principal, Blob, Blob, Nat64);

  public type Entry = {
    /// The ciphertext exactly as it was stored, or `null` for an event that
    /// superseded nothing (a restore) or whose value the owner has dropped.
    ///
    /// Never re-encrypted: the map key is unchanged, so it still decrypts under
    /// the key material it always did.
    value : ?Blob;
    at : Nat64;
    by : Principal;
    kind : Kind;
  };

  /// A secret: `(owner, mapName, mapKey)`. Expiry is decided per secret.
  public type Secret = (Principal, Blob, Blob);

  /// When a secret's newest deletion falls out of retention, and which secret.
  /// Ordered by time first, so the due entries are a prefix of the index.
  public type Due = (Nat64, Principal, Blob, Blob);

  /// The log, plus an index of when each deletion expires.
  ///
  /// `mo:core/Map` rather than `mo:core/pure/Map`, because every read here is a
  /// range — one secret, or one vault — and only the B-tree can start an
  /// iteration at a key (`entriesFrom`). The log is ordered by
  /// `(owner, mapName, mapKey, seq)`, so a vault's rows and a secret's rows are
  /// each contiguous, and a read costs the rows it returns plus one descent.
  ///
  /// `due` is what lets {@link sweep} touch only what has expired. Every
  /// deletion adds an entry; nothing removes one but the sweep. An entry can be
  /// stale — the secret was restored, deleted again, or discarded since — so
  /// the sweep re-checks the secret before reclaiming anything, and a stale
  /// entry costs one lookup on the day it falls due.
  public type Store = {
    log : Map.Map<Key, Entry>;
    due : Map.Map<Due, ()>;
  };

  public func empty() : Store = { log = Map.empty<Key, Entry>(); due = Map.empty<Due, ()>() };

  public func compareKeys(a : Key, b : Key) : { #less; #greater; #equal } {
    let byOwner = Principal.compare(a.0, b.0);
    if (byOwner != #equal) return byOwner;
    let byMap = Blob.compare(a.1, b.1);
    if (byMap != #equal) return byMap;
    let byKey = Blob.compare(a.2, b.2);
    if (byKey != #equal) return byKey;
    Nat64.compare(a.3, b.3);
  };

  func compareDue(a : Due, b : Due) : { #less; #greater; #equal } {
    let byTime = Nat64.compare(a.0, b.0);
    if (byTime != #equal) byTime else compareKeys((a.1, a.2, a.3, 0), (b.1, b.2, b.3, 0));
  };

  /// Record one event. `seq` must be unique and increasing; the canister owns
  /// the counter. A deletion also schedules its expiry in the index.
  public func append(store : Store, key : Key, entry : Entry) {
    store.log.add(compareKeys, key, entry);
    if (entry.kind == #Deleted) {
      store.due.add(compareDue, (entry.at + RETENTION_NS, key.0, key.1, key.2), ());
    };
  };

  func inVault(key : Key, owner : Principal, mapName : Blob) : Bool {
    Principal.compare(key.0, owner) == #equal and Blob.compare(key.1, mapName) == #equal;
  };

  /// The rows of one vault, in key order — a range, not a scan.
  func vaultRows(store : Store, owner : Principal, mapName : Blob) : Iter.Iter<(Key, Entry)> {
    Iter.takeWhile<(Key, Entry)>(
      store.log.entriesFrom(compareKeys, (owner, mapName, "" : Blob, 0 : Nat64)),
      func((key, _)) { inVault(key, owner, mapName) },
    );
  };

  /// Every event for one secret, oldest first.
  public func forKey(store : Store, owner : Principal, mapName : Blob, mapKey : Blob) : [(Nat64, Entry)] {
    let rows = Iter.takeWhile<(Key, Entry)>(
      store.log.entriesFrom(compareKeys, (owner, mapName, mapKey, 0 : Nat64)),
      func((key, _)) { inVault(key, owner, mapName) and Blob.compare(key.2, mapKey) == #equal },
    );
    Iter.toArray(Iter.map<(Key, Entry), (Nat64, Entry)>(rows, func((key, entry)) { (key.3, entry) }));
  };

  /// The distinct secrets this vault has events for, in key order.
  public func keysIn(store : Store, owner : Principal, mapName : Blob) : [Blob] {
    let out = List.empty<Blob>();
    var last : ?Blob = null;
    for ((key, _) in vaultRows(store, owner, mapName)) {
      if (last != ?key.2) { out.add(key.2); last := ?key.2 };
    };
    out.toArray();
  };

  /// When this secret was last deleted, if its newest event is a deletion.
  ///
  /// `null` for a secret whose newest event is an edit or a restore — either
  /// way it is not sitting in the trash, and its history does not expire.
  func deletedAt(rows : [(Nat64, Entry)]) : ?Nat64 {
    var newest : ?(Nat64, Entry) = null;
    for ((seq, entry) in rows.values()) {
      switch (newest) {
        case (null) { newest := ?(seq, entry) };
        case (?(bestSeq, _)) { if (seq > bestSeq) { newest := ?(seq, entry) } };
      };
    };
    switch (newest) {
      case (?(_, entry)) { if (entry.kind == #Deleted) ?entry.at else null };
      case (null) { null };
    };
  };

  /// Whether a secret's whole group of events is past retention.
  ///
  /// Takes the group rather than one row, because expiry belongs to the secret:
  /// a live secret's history never expires, and a deleted one's expires all at
  /// once, 90 days after the deletion.
  public func groupExpired(rows : [(Nat64, Entry)], isLive : Bool, now : Nat64) : Bool {
    if (isLive) return false;
    switch (deletedAt(rows)) {
      case (null) { false };
      case (?at) { now >= at + RETENTION_NS };
    };
  };

  /// What is recoverable in one vault: the newest event for each secret that
  /// has no live value and has not expired.
  ///
  /// `isLive` answers "does this map key currently hold a value?" — the mixin's
  /// state, injected so this module stays testable on its own.
  public func trash(
    store : Store,
    owner : Principal,
    mapName : Blob,
    isLive : Blob -> Bool,
    now : Nat64,
  ) : [(Blob, Nat64, Entry)] {
    let out = List.empty<(Blob, Nat64, Entry)>();
    for (mapKey in keysIn(store, owner, mapName).values()) {
      if (not isLive(mapKey)) {
        let rows = forKey(store, owner, mapName, mapKey);
        if (not groupExpired(rows, false, now)) {
          var newest : ?(Nat64, Entry) = null;
          for ((seq, entry) in rows.values()) {
            switch (newest) {
              case (null) { newest := ?(seq, entry) };
              case (?(bestSeq, _)) { if (seq > bestSeq) { newest := ?(seq, entry) } };
            };
          };
          switch (newest) {
            // A group whose newest event carries no value has nothing to put
            // back — the owner dropped the ciphertext. It is history, not trash.
            case (?(seq, entry)) { if (entry.value != null) { out.add((mapKey, seq, entry)) } };
            case (null) {};
          };
        };
      };
    };
    out.toArray();
  };

  /// One event by its sequence number, if it is still reachable.
  public func get(store : Store, key : Key) : ?Entry {
    store.log.get(compareKeys, key);
  };

  /// Remove rows by key. Collected first, because a map must not change under
  /// its own iterator.
  func removeAll(store : Store, keys : [Key]) : Nat {
    for (key in keys.values()) { store.log.remove(compareKeys, key) };
    keys.size();
  };

  /// Drop the events of every secret in this vault that has no live value —
  /// the trash, and the history belonging to it.
  ///
  /// Scoped to non-live keys deliberately. Dropping every row for the vault
  /// would take the version history of secrets that are still there, so
  /// emptying the trash before sharing would silently destroy live data.
  ///
  /// Leaves the dropped secrets' `due` entries to go stale; the sweep finds
  /// nothing under them and discards them on the day they fall due.
  public func discardTrash(store : Store, owner : Principal, mapName : Blob, isLive : Blob -> Bool) : Nat {
    let doomed = List.empty<Key>();
    for ((key, _) in vaultRows(store, owner, mapName)) {
      if (not isLive(key.2)) doomed.add(key);
    };
    removeAll(store, doomed.toArray());
  };

  /// Drop every event belonging to one vault, whatever its state.
  ///
  /// For deleting the vault itself, where {@link discardTrash}'s scoping to
  /// non-live keys would be wrong: nothing should survive a vault that is gone,
  /// and leaving events behind would strand them under a name no listing
  /// returns. Distinct from `discardTrash` so the intent is in the name rather
  /// than in the caller happening to have removed the values first.
  public func discardVault(store : Store, owner : Principal, mapName : Blob) : Nat {
    let doomed = List.empty<Key>();
    for ((key, _) in vaultRows(store, owner, mapName)) doomed.add(key);
    removeAll(store, doomed.toArray());
  };

  /// Drop the *ciphertext* of one live secret's history, keeping the events.
  ///
  /// The owner's way to reclaim storage without losing the record: "edited by X
  /// at T" survives, so pruning cannot be used to launder the audit trail.
  public func dropHistory(store : Store, owner : Principal, mapName : Blob, mapKey : Blob) : Nat {
    var cleared = 0;
    for ((seq, entry) in forKey(store, owner, mapName, mapKey).values()) {
      if (entry.value != null) {
        store.log.add(compareKeys, (owner, mapName, mapKey, seq), { entry with value = null });
        cleared += 1;
      };
    };
    cleared;
  };

  /// Reclaim the secrets whose retention has run out by `now`, for as long as
  /// `canContinue` allows, and say whether more are due.
  ///
  /// Storage reclamation only — correctness does not depend on this having
  /// run, because {@link trash} and {@link forKey}'s callers filter by age too.
  ///
  /// Driven by the `due` index rather than a walk of the log, so a run touches
  /// only what is due: one descent to the oldest entry, then a range read of
  /// each due secret. Nothing that has not expired is looked at, and nothing
  /// checked in an earlier run is checked again — an entry leaves the index the
  /// moment it is handled. A run with nothing due costs one lookup.
  ///
  /// Each due secret is re-checked, because its entry may be stale: restored
  /// since, deleted again (a later entry covers that), or already discarded.
  /// `isLive` asks the library whether the key holds a value, which a stale
  /// deletion clock must never override.
  ///
  /// **Bounded by work, not by a count.** `canContinue` is asked before every
  /// secret after the first; the canister answers it from the instruction
  /// counter. A count of secrets would not bound anything, since a secret's
  /// version count is not bounded — and a run that traps at the instruction
  /// limit rolls back whole, index included, so the next run would meet the
  /// same secrets and trap again, silently, forever. The first secret is always
  /// handled, so every run makes progress; only a single secret too large for
  /// one message on its own could still stall it.
  ///
  /// Rows are removed as each secret is decided, so the work the counter sees
  /// includes them. Index entries are removed after the walk, because a map
  /// must not change under its own iterator.
  public func sweep(store : Store, canContinue : () -> Bool, isLive : Secret -> Bool, now : Nat64) : (reclaimed : Nat, more : Bool) {
    let handled = List.empty<Due>();
    var reclaimed = 0;
    var more = false;
    label walk for ((due, _) in store.due.entries()) {
      if (due.0 > now) break walk;
      if (not handled.isEmpty() and not canContinue()) { more := true; break walk };
      handled.add(due);
      let (_, owner, mapName, mapKey) = due;
      let rows = forKey(store, owner, mapName, mapKey);
      if (rows.size() > 0 and groupExpired(rows, isLive((owner, mapName, mapKey)), now)) {
        for ((seq, _) in rows.values()) store.log.remove(compareKeys, (owner, mapName, mapKey, seq));
        reclaimed += rows.size();
      };
    };
    for (due in handled.values()) { store.due.remove(compareDue, due) };
    (reclaimed, more);
  };
};
