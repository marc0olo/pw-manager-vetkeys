# Operations

Running the checks, keeping the canister funded, and deploying without losing
data. Setup and the basic commands are in the [README](../README.md).

- [Tests and checks](#tests-and-checks)
- [Cycles: what the checks cost](#cycles-what-the-checks-cost)
- [`IC0406`: the vault looks empty, but nothing is lost](#ic0406-the-vault-looks-empty-but-nothing-is-lost)
- [`Candid compatibility check failed` is not a reason to reinstall](#candid-compatibility-check-failed-is-not-a-reason-to-reinstall)
- [Mainnet: the derive fee follows the key](#mainnet-the-derive-fee-follows-the-key)

## Tests and checks

| Command | Checks | Replica | CI |
|---|---|---|---|
| `npm test` | unit tests and component transitions | no | yes |
| `npm run test:motoko` | backend unit tests | no | yes |
| `npm run check-bindings` | the committed Candid binding and stable signature still match the canister | no | yes |
| `npm run check-ii-metadata` | validates the II app-metadata document | no | yes |
| `npm run check-comments` | no stranded doc block, and no `///` in the composition root | no | yes |
| `npm run smoke-test` | crypto + access control end to end | yes | no |
| `npm run check-capabilities` | the access-level table the share dialog states, and what changing someone's access does | yes | no |
| `npm run check-poll-cost` | a poll derives no keys and carries no ciphertext | yes | no |
| `npm run check-vault-names` | renaming moves no map and derives no key | yes | no |
| `npm run check-history` | a writer can add versions but destroy none | yes | no |
| `npm run check-owned-vaults` | creation is a vault's only origin, and a vault survives being emptied | yes | no |

The replica checks need a running local network and a deployed canister. CI
does not run them, so run them locally before opening a pull request.

## Cycles: what the checks cost

**Running the replica checks is what drains the canister.** Each ends with what
it cost and how much headroom is left, measured rather than assumed:

```
this run cost 20.2 B; 11.31 T left, about 559 more run(s)
```

A `vetkd_derive_key` on `test_key_1` reserves 10 B cycles and the checks derive
heavily, so a round of all six costs **roughly half a trillion**, and a
canister topped up to 10 T affords something like twenty. Mutation testing,
which redeploys and re-runs them per mutant, is what actually empties one.
Exact figures are not listed here because each check prints its own, measured
on the run you just did — they drift every time a check gains a case.

Top up with:

```bash
icp canister top-up backend --amount 10000000000000
```

## `IC0406`: the vault looks empty, but nothing is lost

**`IC0406`** means the canister's *outbound* call failed, not why. Running out
of cycles is the cause you will hit here; a vetKD key missing from the subnet,
a freezing threshold reserving the balance, and queue pressure look identical
from outside — the reject text even varies (`could not perform remote call`,
`could not perform self call`), which is why the code is what the app matches
on.

Worth recognising because in this app it presents as data loss — unlocking
fails, so the secrets look gone, when nothing is gone and a top-up restores
everything.

Measured on a local replica, on `test_key_1`: derivation still worked at
**482 B** and failed at **472 B**. The 10 B gap between those is exactly what
that key reserves; the *level* is a different question, and mostly not the
fee. At the idle burn recorded then, the freezing threshold accounts for
roughly 48 B of it, and the remainder is unattributed. The threshold was also
being changed to provoke `IC0406` while this was measured.

So treat 472 B as a local observation, not a formula: it does not scale with
the fee, and it does not transfer to mainnet, where both the freezing reserve
and the key's price differ. The watchdog's threshold is counted in rounds of
the checks above that cliff rather than as a multiple of the fee, for the same
reason.

The canister tries not to let you reach it: an hourly timer checks its own
balance and logs a warning while it still works, and the replica checks surface
that warning. Canister logs are controller-only (`icp canister logs backend`).
Because the check is hourly, a warning can trail the run that caused it by up
to an hour — the balance each check prints at the end is current.

If a user does reach it, the app asks `get_service_health` and leads with the
answer to the only question they have — the passwords are still there,
encrypted and unchanged — then names the cause if the canister knows one. The
reject goes to the console rather than the banner: a method name and an error
code under a heading about a canister is what made this read as data loss in
the first place. That answer is a state and never a balance, and only callers
who already have a vault get one — by the time a derive can fail for you, you
have one.

## `Candid compatibility check failed` is not a reason to reinstall

Two different things block a deploy and only one loses data:

- **The Candid interface is no longer a subtype** — a method removed, renamed
  or retyped. That breaks *clients*, not stored state.
  `icp deploy --mode upgrade -y` accepts the break and keeps every secret.
- **The stable signature is incompatible** — a stable variable's type changed
  in a way an upgrade cannot carry. Only this needs a migration, or
  `icp deploy --mode reinstall -y`, which **drops every stored secret**.

They look identical from the error, so check rather than guess:

```bash
"$(mops toolchain bin moc)" --stable-compatible \
  src/bindings/backend.most .mops/.build/backend.most
# exit 0 means an upgrade carries the data
```

Use `mops toolchain bin moc` — there is no `moc` on `PATH`, and the mops cache
can hold other versions than the pinned one (it once resolved to 1.9.0 by
picking the lexically last). Both files must come from `icp build`, since the
generated type names depend on how the file was produced.

A reinstall is also sometimes *wanted* where an upgrade would work — to clear
state a new invariant assumes away, which is free pre-production. That is a
different question from whether an upgrade is *possible*, and conflating the
two has produced a wrong deploy instruction here twice, in both directions
(#42).

## Mainnet: the derive fee follows the key

The fee is set by the subnet the vetKey lives on, not by your canister, so
`key_1` costs
[26_153_846_153 cycles](https://docs.internetcomputer.org/references/cycle-costs/#vetkeys)
on the 34-node fiduciary subnet wherever you deploy, against 10_000_000_000
for `test_key_1` on its 13-node subnet. Switching keys multiplies the
per-derivation cost by about 2.6, so the thresholds in `lib/Cycles.mo` —
measured locally — are a local calibration and not a mainnet one.
