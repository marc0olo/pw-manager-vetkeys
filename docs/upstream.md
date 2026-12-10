# Upstream issues

Some of vetVault's behaviour is shaped by open issues upstream, mostly in
[dfinity/vetkeys](https://github.com/dfinity/vetkeys) — all filed from this
project. This file is the one place they are tracked; the roadmap (#22) links
here rather than keeping its own copy.

State checked **2026-12-10**. Treat the column as of that date rather than as
current. Three habits this table earned the hard way:

- Verify a fix against the **shipped bundle** rather than the issue, since an
  issue closes when a fix merges and not when it ships.
- Check **who** closed an issue before assuming a maintainer did.
- **Never put a closing keyword before an issue reference in a PR title or
  body.** GitHub's parser matches `close`/`closes`/`closed`/`fixes`/`resolves`
  ahead of a reference regardless of grammar — a negation and a past-tense
  narrative both fire it. A full URL is *not* an escape; the parser accepts
  that form too. The only safe shape is no keyword before the reference:
  reword, or put the reference first.

| Upstream | State | What it costs us |
|---|---|---|
| [dfinity/vetkeys#437] | open | Nothing now. A `ReadWriteManage` grantee could get the owner's vault listed to its owner twice, because ACL writes targeting the owner were accepted. The canister refuses those writes in its own access-control group. |
| [dfinity/vetkeys#438] | reopened | A grantee cannot read their own rights, so the backend reads the access list itself. **We closed it by accident twice**, both times from prose GitHub's parser read as a directive: #35's body said "this does not close dfinity/vetkeys#438", and #72's *title* said "who closed #438" — a PR whose purpose was documenting the first one. Reopened; the behaviour is unchanged at 0.6.0. |
| [dfinity/vetkeys#439] | open | An owned vault cannot exist while empty, so the canister keeps its own registry of owned vaults and unions it with the library's listing. |
| [dfinity/vetkeys#440] | fixed, unreleased | The derived-key cache held an IndexedDB connection that never yielded. Fixed upstream in #441, absent from `@icp-sdk/vetkeys` 0.7.0, so the purge still skips a store the live client holds. |
| [dfinity/vetkeys#442] | open | The Motoko library hardcodes the vetKD derive fee instead of querying `ic0.cost_vetkd_derive_key`. |
| [dfinity/vetkeys#443] | open | Motoko: `EncryptedMapsCanister` is the unit, so owning one endpoint means hand-writing seven. Asks for the composite to be a composition of includable parts. This app runs that split locally and owns two of the six groups. |
| [dfinity/vetkeys#444] | open | Sharing a map that was never created lists it for the grantee. The canister refuses the share, which only an adopter owning that endpoint can do. |
| [dfinity/vetkeys#445] | open | The committed `.did` files are never checked against the canisters they describe, so the artifact the frontend declarations are generated from can drift silently. |
| [dfinity/vetkeys#446] | open | Meta: the reports filed from this project are three clusters, not ten defects — three of them are one four-line function. Carries the sequencing constraints. |
| [dfinity/vetkeys#447] | open | Rust: the macro generates `#[init]` and `#[post_upgrade]`, and a canister may have only one of each — so an adopter with its own state has nowhere to put its lifecycle. Split out of #443. |
| [dfinity/icp-js-bindgen#161] | open | Candid `///` doc comments become JSDoc with a stray slash on every line, so the generated declarations carry mangled documentation — 170 lines of `backend.did.d.ts` at 0.4.0. Nothing to work around locally; it goes away on a bindgen bump that carries the fix, and 0.4.1, the latest, does not list one. |

[dfinity/vetkeys#437]: https://github.com/dfinity/vetkeys/issues/437
[dfinity/vetkeys#438]: https://github.com/dfinity/vetkeys/issues/438
[dfinity/vetkeys#439]: https://github.com/dfinity/vetkeys/issues/439
[dfinity/vetkeys#440]: https://github.com/dfinity/vetkeys/issues/440
[dfinity/vetkeys#442]: https://github.com/dfinity/vetkeys/issues/442
[dfinity/vetkeys#443]: https://github.com/dfinity/vetkeys/issues/443
[dfinity/vetkeys#444]: https://github.com/dfinity/vetkeys/issues/444
[dfinity/vetkeys#445]: https://github.com/dfinity/vetkeys/issues/445
[dfinity/vetkeys#446]: https://github.com/dfinity/vetkeys/issues/446
[dfinity/vetkeys#447]: https://github.com/dfinity/vetkeys/issues/447
[dfinity/icp-js-bindgen#161]: https://github.com/dfinity/icp-js-bindgen/issues/161
