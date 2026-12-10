import EncryptedMaps "mo:ic-vetkeys/encrypted_maps/EncryptedMaps";
import VetKeys "mo:ic-vetkeys/Types";
import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Nat64 "mo:core/Nat64";
import Time "mo:core/Time";
// `mo:core` exposes the instruction counter only through `countInstructions`,
// which measures a closure rather than the message so far.
import Prim "mo:⛔";
import Digest "Digest";
import History "History";
import Types "../types";

/// Writing to the event log, and the liveness question every write needs.
///
/// A module because the value writes, restores, and the poll all record or ask
/// about liveness — it belongs to no single group, and a group may not hold the
/// sequence counter it advances.
module {
  /// Instructions one sweep message may spend before it stops and hands the
  /// rest to a fresh message. A quarter of the 40 B a timer-driven message may
  /// use, leaving room for the secret in hand when the budget runs out and for
  /// removing the handled index entries after it.
  public let SWEEP_BUDGET : Nat64 = 10_000_000_000;

  public func now() : Nat64 = Nat64.fromIntWrap(Time.now());

  /// Which map keys currently hold a value, as a predicate.
  ///
  /// Liveness is the library's state and its key comparator is private, so this
  /// goes through the public read API. Every caller here has already passed an
  /// access check; a refusal yields "nothing is live", which only ever makes the
  /// trash view larger, never a disclosure.
  public func liveness(
    encryptedMaps : EncryptedMaps.EncryptedMaps<VetKeys.AccessRights>,
    caller : Principal,
    owner : Principal,
    mapName : Blob,
  ) : Blob -> Bool {
    let live = switch (encryptedMaps.getEncryptedValuesForMap(caller, (owner, mapName))) {
      case (#err(_)) { [] };
      case (#ok(pairs)) { pairs.map(func((key, _)) = key) };
    };
    livenessOf(live);
  };

  /// The same predicate from a list of keys already in hand, for the poll path
  /// where the listing has just produced them.
  public func livenessOf(keys : [Blob]) : Blob -> Bool {
    func(mapKey : Blob) : Bool = keys.contains(mapKey);
  };

  /// Append events. Reclaiming expired ones is the sweep's job, not the
  /// write's: the write path used to purge its vault on every call, which meant
  /// reading every value in the vault to decide liveness and rebuilding the
  /// whole log — on every save.
  public func record(
    events : Types.EventsState,
    by : Principal,
    owner : Principal,
    mapName : Blob,
    entries : [(Blob, ?Blob, History.Kind)],
  ) {
    let at = now();
    for ((mapKey, value, kind) in entries.values()) {
      History.append(events.log, (owner, mapName, mapKey, events.nextSeq), { value; at; by; kind });
      events.nextSeq += 1;
    };
  };

  /// Reclaim secrets whose retention has run out until the instruction budget
  /// is spent, and say whether more are due. The sweep timer's job; see
  /// {@link History.sweep}.
  ///
  /// Liveness is read per secret, as the vault's **owner**, who can always read
  /// it — a timer has no caller. One lookup per due secret, not a read of the
  /// vault. A vault whose map is gone reads as nothing live, which is right:
  /// its deletions are then judged by age alone.
  public func sweep(
    encryptedMaps : EncryptedMaps.EncryptedMaps<VetKeys.AccessRights>,
    events : Types.EventsState,
  ) : Bool {
    let (_, more) = History.sweep(
      events.log,
      func() : Bool = Prim.performanceCounter(0) < SWEEP_BUDGET,
      func((owner, mapName, mapKey) : History.Secret) : Bool {
        switch (encryptedMaps.getEncryptedValue(owner, (owner, mapName), mapKey)) {
          case (#ok(?_)) { true };
          case (_) { false };
        };
      },
      now(),
    );
    more;
  };

  /// Fingerprint of what a trash listing would return.
  public func trashDigest(rows : [(Blob, Nat64, History.Entry)]) : Blob {
    Digest.ofTrash(rows.map(func((key, seq, _)) = (key, seq)));
  };
};
