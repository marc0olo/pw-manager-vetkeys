# Design

Why vetVault behaves the way it does. The [README](../README.md) says *what* it
does; this is the reasoning behind it, for anyone changing the code.

- [What the canister can and cannot see](#what-the-canister-can-and-cannot-see)
- [Vaults](#vaults)
- [Sharing](#sharing)
- [Live updates and change marks](#live-updates-and-change-marks)
- [Trash and version history](#trash-and-version-history)
- [What persists in the browser](#what-persists-in-the-browser-and-for-how-long)
- [Sessions and locking](#sessions-and-locking)
- [Why key material is cached at all](#why-key-material-is-cached-at-all)
- [Internet Identity](#internet-identity)
- [Backend composition](#backend-composition)
- [Generated bindings](#generated-bindings)

## What the canister can and cannot see

| Stored | Visible to the canister and node operators |
|---|---|
| Item contents (title, username, password, URL, notes) | No — one encrypted blob per item |
| Item id | Yes — so ids are random bytes and leak nothing |
| Vault name, owner, and who it is shared with | Yes — access control has to be enforced in the clear |

## Vaults

- **A vault is `(owner, mapName)`** and its key derives from that pair, so a new
  vault gets a *random* map name with a display name beside it. The map name can
  never change, which is why renaming only sets the label — the original stays
  in the clear, and the dialog says so.
- **No two of your vaults may show the same name** — the empty-vault and
  delete-vault confirmations arm on the typed label, so duplicates would have
  you confirm a name rather than a vault. Per owner, exact after trimming, and
  case-sensitive.
- **Deleting** takes the contents, every version of them, the trash and the
  sharing in one call. It does not destroy the key, which is derived rather than
  stored.
- **Empty vault** removes every item at once behind a typed confirmation, and
  the vault and its sharing survive. It is separate from Delete because revoking
  needs manage rights, so a `ReadWrite` collaborator can only empty.

## Sharing

- **Sharing re-encrypts the vault key for the grantee**, so no secret changes
  hands.
- **Read/write is destructive** — the canister guards "delete every item" with
  the same write check, so there is no separate delete right, and the share
  dialog says so.
- **One entry per person, not one per grant.** Sharing with someone who already
  has access replaces their level rather than adding a row, so promoting and
  demoting are the same operation, effective immediately with no
  re-derivation. A demotion is not a revocation: writes are refused at once
  while reads keep working.
- **The library only tells a manager their rights**, so this backend reports
  what *you* may do from the access list it already holds. Controls match
  permissions from the first render. A demotion between polls is refused by the
  canister, and the app then re-reads your rights at once.

## Live updates and change marks

- **Polling is cheap by construction.** The vault list is re-read every 15 s and
  on returning to the tab; the **check-for-changes** button only cuts the wait.
  Listing needs no key, so polling costs no derivations, and it carries no
  ciphertext either — the canister returns one digest per vault instead of its
  contents, ~89 % less on the wire.
- **Change marks** are a dot on the sidebar row, and a dot per item once you
  open that vault, saying whether it was added or edited. Your own writes are
  never marked, a vault seen for the first
  time is recorded rather than flagged, and the marks survive a lock, because
  "since I last looked" is meaningless if locking resets it.

## Trash and version history

- **Trash, version history and the audit trail are one append-only log** — a
  deletion is a version with nothing after it. A trashed item — or a whole
  emptied vault — decrypts under exactly the key material it always had; the
  dialog shows real titles, decrypted in the browser under the cached key.
- **Every version is shown:** how many an item has, newest first, with the
  password as it was, plus who recorded each version and when. Any can be
  restored, and restoring keeps the value it replaces.
- **"Updated" is the canister's timestamp**, not the item's own `updatedAt`,
  which lives inside the encrypted payload and is the writer's to choose.
- **Who sees it:** the log belongs to the vault, so everyone who can read the
  vault reads it, including members added later.
- **A writer cannot destroy anything.** Editing and deleting only append.
  Removing is the owner's — **Empty trash** makes deletions unrecoverable, and
  dropping a secret's history clears the ciphertext while keeping the events,
  so pruning cannot launder the record. Time is the only other remover.
- **Expiry is enforced on read, reclamation is separate.** A deleted secret and
  its history are *unreachable* 90 days on, always, since the read paths filter
  by age — no timer has to have run. Then the whole group goes: every version,
  and every event's who, when and kind with it, so nothing about the secret
  stays on the canister. A live secret's history never expires, and dropping
  it keeps the events. The bytes are reclaimed by an hourly sweep
  (#80), driven by an index of when each deletion expires: a run touches only
  what is due, never re-checks what an earlier run handled, and costs one
  lookup when nothing is due. Each due secret is re-checked before anything is
  removed — restored since, deleted again, or holding a value again — so a
  stale index entry reclaims nothing. Writes no longer reclaim anything, which
  spared every save a read of the whole vault.
- **The log is a B-tree keyed `(owner, mapName, mapKey, seq)`** (`mo:core/Map`),
  so one secret's or one vault's rows are a contiguous range. Reading the trash,
  a history or a vault's keys costs the rows it returns, not a scan of every
  user's events.

## What persists in the browser, and for how long

| | Where | Lifetime |
|---|---|---|
| Internet Identity sign-in (session key, current delegation) | IndexedDB (`@icp-sdk/auth`) | until the idle window lapses, capped at 8 h — also ended at the II canister on sign-out |
| Derived vault key material | IndexedDB, namespaced per principal | the same — purged with the sign-in |
| Last-activity mark | `localStorage` | cleared on lock |
| Changed-since-last-look marks | `localStorage`, per principal | survive a lock; swept for other principals on sign-in |

A mark is `<owner principal>/<map id>` → `<digest>:<digest>`. The **display name
is not written**, so nothing on disk says `Divorce lawyer`, and map ids are
random for vaults this app creates. What the keys *do* carry is the **owner
principals of vaults shared with you**, and how many vaults each shares — the
only place this app records other people's identifiers locally. Item-level marks
add random item ids and write times under their own key. Signing in sweeps every
other principal's marks, for the same reason the key-store purge deletes stores
left by principals no longer recorded.

## Sessions and locking

**One timeout governs both open and closed time.** The app auto-locks after
`idleMinutes` of inactivity while open; a session left closed for longer than
that is refused on the next load, and the sign-in and every cached vault key
are purged together before anything can use them. `signInHours` is only a
ceiling the session cannot outlive even with continuous use, and Internet
Identity enforces it too. Both live in `SESSION_POLICY` in
`src/frontend/lib/session.ts`. The sidebar shows both deadlines — the sliding
idle lock and the fixed sign-in expiry — with whichever comes first
highlighted.

**Why a deadline checked on load rather than clearing on close:** there is no
reliable "the app was closed" hook. `pagehide`/`beforeunload` do not run on a
crash, force-quit or OS kill — so anything relying on them leaves credentials
behind exactly when it matters — and they *also* fire on an ordinary reload, so
clearing there would demand a fresh passkey on every refresh. A stored deadline
needs no cooperation from the shutdown path: whatever killed the app, the next
load refuses and purges. A missing mark counts as expired, so it fails closed.

The vault locks four ways while open, all through `lock(reason)` in `App.tsx`,
always in the same order — drop the derived key material, then the delegation,
then all vault state — with each step running even if an earlier one throws.
Locking in one tab broadcasts to the others, so they lock too. The lock screen
says which happened.

| Trigger | When |
|---|---|
| `manual` | the **Lock vault** button |
| `idle` | 5 minutes without interaction, **or** reopening after that long away |
| `expired` | the delegation is gone, or the stored session cannot be trusted |
| `elsewhere` | another tab locked |
| `unreachable` | on load, resuming the sign-in needed Internet Identity and could not reach it, so the browser was signed out |

A reload keeps you signed in (it lands well inside the idle window) and reuses
the cached vault keys, so it costs no derivations.

The idle timeout is owned by `lib/session`, not by `@icp-sdk/auth`'s
`IdleManager`: that is created only inside `signIn()`, so a callback registered at
construction never runs, and it is single-shot. Owning it also means the in-page
timer and the persisted mark are driven by the same activity events, so the two
halves of the timeout cannot disagree.

Both halves compare against the **wall clock** rather than waiting for a timer to
fire. Timers do not run while a page is frozen or the machine is asleep, and a
pending timeout resumes with its original remaining delay — so a lid closed for an
hour would otherwise reopen on a decrypted vault with minutes still to run.

Because both halves read the clock, both also guard against it being wound
**backwards**: a jump of more than 30 s back makes a stale session look recent, so
it locks or refuses rather than being waited out. Forward jumps need no guard —
they only make the measured age larger, which already locks sooner. Smaller skew
(NTP, resume from sleep) is tolerated so it cannot log anyone out on its own.

## Why key material is cached at all

Opening a vault costs one `vetkd_derive_key` call — about 0.026 XDR on `key_1`,
paid by the canister. Three things keep that bounded:

- **Vaults are opened lazily.** Listing costs **no derivations at all**; a key is
  derived only for the vault you actually open. A user with 1 owned + 25 shared
  vaults pays 1 derivation instead of 26.
- **The listing carries no ciphertext.** `get_vault_summaries` returns each
  vault's owner, name, access control and item *keys* — plus one SHA-256 digest
  standing in for its contents, so the client can still tell whether a vault
  changed without downloading it. The values are the bulk, and the poll never
  needed them. Both properties are asserted against a live replica by
  `npm run check-poll-cost`.
- **The derived key is cached**, so reopening a vault, and any reload inside the
  session window, costs nothing.

What is stored is a **non-extractable `CryptoKey` handle**: `exportKey` throws, so
the raw key bytes can never leave the device. The exposure is "same-origin code
could use the handle", not "key material can be copied off the machine".

Persisting it is sound only because its lifetime is tied to the session's, which
is what the purge-on-load rule above enforces, and because the store is
namespaced per principal so one identity's keys are never served to another.

The purge finds stores with `indexedDB.databases()`, so a store left behind by
a principal no longer recorded is deleted too. Every current browser has it —
Firefox since 126 (2024). One without it falls back to deleting the last
recorded principal's store only.

### Revoking access

**Revoking stops future reads; it cannot take back what someone already saw.**
The canister refuses a revoked collaborator from the next call on, so they can
no longer fetch ciphertext. What they read before — and could have copied — is
theirs, whatever happens to the key. The remedy is the same as in any shared
password manager: **change the passwords they could see.** 1Password's
[offboarding guide](https://support.1password.com/offboarding/) and Bitwarden's
[member-removal guide](https://bitwarden.com/help/remove-users/) both say
exactly that.

`EncryptedMaps` does not rotate the vault key on revocation. Rotation would add
little here: a revoked collaborator cannot fetch the ciphertext it would protect.
Their cached key handle stays valid until their own session ends, but without
ciphertext it decrypts nothing new.

## Internet Identity

**Which II** is decided at runtime from the origin the page is served from,
because a locally deployed II is served by the *same gateway* as this app:

| Served from | Internet Identity |
|---|---|
| `*.localhost` (local gateway) | `http://id.ai.localhost:<same port>/authorize` |
| anything else (mainnet, custom domain) | `https://id.ai/authorize` |

That is the whole mechanism — `resolveIdentityProvider()` in
`src/frontend/lib/auth.ts`. There is no build configuration, and a mainnet origin
cannot resolve to a localhost URL. `npm run dev` is the one exception, since Vite
serves on its own port rather than the gateway's; the dev server passes the
gateway origin in the `ic_env` cookie it already fakes.

Local Internet Identity requires `ii: true` on the local network in `icp.yaml`
(already set). A local-II build says so on the lock screen.

**The gate**: everything sensitive hangs off `VaultClient`, built only from a
non-anonymous identity, so no code path reaches an item without a delegation. The
canister enforces the same independently through EncryptedMaps access control —
the gate is defence in depth, not the security boundary.

**The delegation is not canister-scoped.** Internet Identity does not issue
scoped delegations — it ignores a `targets` request and returns an unscoped
chain, which the client then rejects, so sign-in fails outright. Little is lost:
II derives a principal per *origin*, so this principal exists only for this app
and holds nothing on any other canister, and the IC is reverse-gas, so a leaked
delegation cannot spend the user's cycles elsewhere.

**Principals are per origin.** `http://localhost:5173` (`npm run dev`),
`http://frontend.local.localhost:8100` (deployed locally) and mainnet are three
different users with three different vaults.

### Why the gateway port is pinned

II derives a principal per origin, and the port is part of the origin. With an
OS-assigned port (`gateway.port: 0`) every `icp network start` would hand you a
new principal — and an apparently empty vault. The port is pinned to **8100**
(not the icp-cli default of 8000, so this project coexists with others). If 8100
is taken, change it in `icp.yaml`; everything else reads the port dynamically.

### On mainnet

A mainnet origin resolves to `https://id.ai/authorize` on its own. Do **not**
add `derivationOrigin` for the gateway domains: II canonicalizes `ic0.app`,
`icp0.io` and `icp.net` to one form, so they already yield the same principal,
and adding it would break sign-in.

The sign-in screen shows this app's name, tagline and logo from
`public/.well-known/ii-app-metadata`. Its rules fail as a unit — one invalid field
voids the whole document — so run `npm run check-ii-metadata` after editing it.

## Backend composition

The backend includes no library mixin. It builds one `EncryptedMaps` instance
and passes it to the endpoint groups — the split proposed in
dfinity/vetkeys#443, implemented locally under `src/backend/lib/vetkeys/` to
test those boundaries before the library commits to them (#58). Four of the
library's six behave exactly as its mixin did. Two are ours: the value
**writes**, because owning them is the only way to record a version of a secret
as it is replaced, and the **access-control writes**, because a vault must exist
before it can be shared and the library has no notion of a vault existing.

Two constraints the proposal did not anticipate, both found by building it:

- **Groups take the constructed instance rather than the state**, because
  sibling mixins cannot both declare `encryptedMaps` (M0051 rejects a duplicate
  binding as readily as a duplicate type).
- **The shared types are referenced through `lib/vetkeys/Types.mo`** rather
  than aliased locally, because a local alias makes the generated binding churn
  its `Result_N` names.

The signatures `@icp-sdk/vetkeys`' client calls are kept exactly, so the stock
client still works; everything beyond them is additive and needs a binding of
ours.

## Generated bindings

That binding is **generated** from the canister's Candid, not written by hand.
It is also **committed**, so a clone can typecheck, test and run the replica
checks without a Motoko toolchain — without it `tsc` fails and most of the test
suite cannot even load. The trade is that committed generated code can go stale,
so **run `npm run bindings` after changing `src/backend/main.mo`**;
`npm run check-bindings` fails if you forget, and CI runs it on every pull
request. Additive drift is the quiet kind: Candid ignores record fields it does
not know, so a new field goes unnoticed, while a removed or retyped one fails
loudly.

Committed beside it is `backend.most`, the canister's **stable signature**.
Nothing reads it at runtime — it is there so that changing the type of a stable
variable appears in the diff, which is what tells a reviewer whether an upgrade
still carries the data. Reading a Candid failure as a state incompatibility has
produced a wrong deploy instruction twice here, in opposite directions; see
[`Candid compatibility check failed`](operations.md#candid-compatibility-check-failed-is-not-a-reason-to-reinstall),
and #42.
