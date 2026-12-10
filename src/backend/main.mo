import VetKdEndpoints "lib/vetkeys/VetKdEndpoints";
import EnumerationEndpoints "lib/vetkeys/EnumerationEndpoints";
import AccessControlReadEndpoints "lib/vetkeys/AccessControlReadEndpoints";
import ValueReadEndpoints "lib/vetkeys/ValueReadEndpoints";
import EncryptedMaps "mo:ic-vetkeys/encrypted_maps/EncryptedMaps";
import VetKeys "mo:ic-vetkeys/Types";
import Types "types";
import Runtime "mo:core/Runtime";
import Map "mo:core/pure/Map";
import History "lib/History";
import Cycles "lib/Cycles";
import Recording "lib/Recording";
import Timer "mo:core/Timer";
import HealthMixin "mixins/Health";
import ValueWritesMixin "mixins/ValueWrites";
import AccessControlWritesMixin "mixins/AccessControlWrites";
import TrashMixin "mixins/Trash";
import HistoryMixin "mixins/History";
import VaultsMixin "mixins/Vaults";

// The whole vault backend (persistent by default via --default-persistent-actors). Every secret is encrypted in the browser under a
// vetKey; this canister only ever sees ciphertext and enforces who may read or
// write which vault.
actor PasswordManager {
  // `transient`: the key name is baked into `encryptedMapsState` at install and
  // never re-read. Local networks provision `test_key_1`; set VETKD_KEY_NAME
  // explicitly for mainnet.
  transient let keyName = Runtime.envVar<system>("VETKD_KEY_NAME") ?? "test_key_1";

  // The domain separator isolates this app's derived keys. Like the key name it
  // must stay stable for the life of the canister — changing either makes every
  // stored secret undecryptable.
  let encryptedMapsState = EncryptedMaps.newEncryptedMapsState<VetKeys.AccessRights>(
    { curve = #bls12_381_g2; name = keyName },
    "pw_manager_vetkeys",
  );

  // The endpoint groups dfinity/vetkeys#443 proposes, built under
  // `lib/vetkeys/` to test its boundaries before the library commits to them
  // (#58). Four are included exactly as the library would provide them. Two —
  // the value writes and the access-control writes — are this application's
  // own and appear further down, each because it enforces something the
  // library has no concept of: the value each write replaced, and the rule
  // that a vault must exist before it can be written to or shared.
  //
  // Owning them is an either/or rather than an addition: the `encrypted-maps`
  // skill is explicit that exposing both the library's value mutators and ours
  // desynchronises the two stores.
  //
  // Nothing about the interface changes. Every group delegates to the same
  // `encryptedMaps.*` call the mixin made, with the same signature, so
  // `DefaultEncryptedMapsClient` cannot tell the difference — and
  // `npm run check-bindings` holds that to account, byte-for-byte, against the
  // binding generated before the split.
  //
  // The instance is constructed here and passed to each group rather than each
  // group building its own from the state. Sibling mixins cannot both declare
  // `encryptedMaps`: M0051 rejects a duplicate binding exactly as it rejects a
  // duplicate type, and a `transient let` is no exception — mixin-local
  // implementation details share one namespace with their siblings.
  //
  // Relatedly, though by a different mechanism and without any error:
  // `ByteBuf` and `Result` come from `lib/vetkeys/Types` and are referenced
  // through it rather than aliased here. A local
  // `public type Result<Ok, Err> = Shared.Result<Ok, Err>` compiles fine and
  // leaves the service correct, but declares the type twice, and the generated
  // binding then churns its `Result_N` names. Silent where M0051 above is
  // loud, which is what makes it worth writing down.

  // State comes before the `include`s that take it. An `include` argument is
  // evaluated where it appears, so it cannot name state declared later
  // (M0016) — `transient` makes no difference, and a *function* body can
  // forward-reference freely because it runs later. Each record exists because
  // a mixin takes a `var` by value, so a group's writes to a bare `var` would
  // never reach the actor.

  // The append-only event log and the sequence it hands out. See lib/Recording.
  let events : Types.EventsState = { log = History.empty(); var nextSeq = 0 };

  // Whether the low-balance warning is standing. See lib/Cycles.
  let health : Types.HealthState = { var warnedLowCycles = false };

  // Vault ownership and the display name each vault carries.
  let vaults : Types.VaultsState = {
    var owned = Map.empty<Principal, Map.Map<Blob, ()>>();
    var names = Map.empty<Principal, Map.Map<Blob, Text>>();
  };

  transient let encryptedMaps = EncryptedMaps.EncryptedMaps(encryptedMapsState, VetKeys.accessRightsOperations());

  include VetKdEndpoints(encryptedMaps);
  include EnumerationEndpoints(encryptedMaps);
  include AccessControlReadEndpoints(encryptedMaps);
  include ValueReadEndpoints(encryptedMaps);

  // ---------------------------------------------------------------------------
  // This application's own groups
  // ---------------------------------------------------------------------------

  include ValueWritesMixin(encryptedMaps, events, vaults);
  include AccessControlWritesMixin(encryptedMaps, vaults);
  include TrashMixin(encryptedMaps, events);
  include HistoryMixin(encryptedMaps, events);
  include VaultsMixin(encryptedMaps, encryptedMapsState, events, vaults);
  include HealthMixin(encryptedMaps, vaults);

  // ---------------------------------------------------------------------------
  // Timers (#80)
  // ---------------------------------------------------------------------------

  // Timers are not persisted across upgrades. Each is armed by a `transient let`
  // here, an actor initialization expression, which runs on install and on every
  // upgrade — measured in #68, with no duplicates accumulating. No `postupgrade`:
  // moc 1.16 deprecates it (M0270), and nothing here needs it. The ids are
  // transient for the same reason: the timer they named died with the upgrade,
  // so there is nothing to persist or cancel.
  //
  // Two timers rather than one with a tick counter, so changing one cadence
  // cannot silently change the other.

  // Hourly: warn the operator while derivation still works. Not on the update
  // path, where it used to be: a session that only opens vaults never wrote, and
  // `get_encrypted_vetkey` — the call that fails — is the library's, so it
  // could not be wrapped. See lib/Cycles.
  func watch() : async () { Cycles.watchdog(health) };
  transient let _watchdogTimer = Timer.recurringTimer<system>(#hours 1, watch);

  // Hourly: reclaim the history whose retention has run out. Driven by an
  // index of expiry times, so a run touches only what is due and an empty run
  // costs one lookup — which is what makes hourly affordable. A cap per run
  // keeps one message clear of the instruction limit after a burst of
  // deletions; when it is hit, the sweep schedules itself again at once, in a
  // fresh message, until nothing due is left. Expired rows are unreachable
  // whether or not they have been reclaimed, so nothing depends on the pace.
  // See lib/History.sweep.
  func sweep<system>() : async () {
    if (Recording.sweep(encryptedMaps, events, 1_000)) {
      ignore Timer.setTimer<system>(#seconds 0, sweep);
    };
  };
  transient let _sweepTimer = Timer.recurringTimer<system>(#hours 1, sweep);
};
