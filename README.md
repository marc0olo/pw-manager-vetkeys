# vetVault

A small password manager on the Internet Computer, modelled on 1Password's shape:
vaults on the left, a searchable item list in the middle, item details on the right.

Secrets are encrypted **in the browser** with [vetKeys](https://internetcomputer.org/docs/building-apps/network-features/vetkeys/introduction)
`EncryptedMaps`. The canister only ever holds ciphertext, and there is no master
password — the vault key is derived for your Internet Identity principal.

```mermaid
flowchart LR
  B["Browser<br/>encrypts and decrypts"]
  II["Internet Identity"]
  C["backend canister<br/>ciphertext + access control"]
  K["vetKD<br/>(threshold key on a subnet)"]

  B -- "sign in" --> II
  II -- "delegation for a per-app principal" --> B
  B -- "encrypted items, sharing" --> C
  C -- "vetkd_derive_key" --> K
  K -- "vault key, encrypted to the browser" --> C
  C -- "ciphertext, encrypted vault key" --> B
```

The vault key is derived from the vault's owner and name by the subnet's
threshold key, and arrives encrypted under a key only the browser holds. Nobody
— not the canister, not a node operator — sees it or the secrets in the clear.

## Features

- **Internet Identity sign-in** — no account, no master password.
- **Auto-lock** after 5 minutes idle, whether the app is open or closed; locking
  in one tab locks them all.
- **Items** with title, username, password, website and notes; **search**
  across every field except the password.
- **Password generator** with length, digits and symbols, and a strength
  read-out.
- **Reveal / copy** — passwords are masked, auto-hide after 30 s, and copying
  one clears the clipboard after 45 s (only if it still holds that value).
- **Multiple vaults** — create, rename, empty and delete; names are unique per
  owner.
- **Sharing** by principal at three levels: read, read/write, and
  read/write/manage (can re-share). The vault key is re-encrypted for the
  grantee, so no secret changes hands. Read/write can delete items.
- **Live updates** — the vault list refreshes every 15 s and on returning to
  the tab, so new shares, items and revocations appear without a reload.
- **Change marks** — a dot on each vault and item that was added or edited
  since you last looked.
- **Trash and version history** — deleted items are recoverable for 90 days,
  every earlier version can be restored, and a writer can add versions but
  never destroy one.
- **No vault of your own needed** — with none, the app shows your principal so
  others can share with you.

Why each of these works the way it does: [docs/design.md](docs/design.md).

## Prerequisites

| Tool | Version | Install |
|---|---|---|
| Node.js | the line in `.nvmrc` (24); older down to `engines` in `package.json` works, but `npm` may warn on every command | [nvm](https://github.com/nvm-sh/nvm) or [fnm](https://github.com/Schniz/fnm) |
| [icp-cli](https://cli.internetcomputer.org) | 1.3.0 or later | `npm install -g @icp-sdk/icp-cli @icp-sdk/ic-wasm` |
| [mops](https://mops.one) | 3.1.0 or later | `npm install -g ic-mops` |

The Motoko compiler is not a separate install: `mops.toml` pins it and mops
fetches it on the first build. Alternatively, work inside
`ghcr.io/dfinity/icp-dev-env-motoko:v2.0.0`, the image CI builds the backend in.

Only Node is needed to run the frontend tests — the generated Candid binding is
committed, so `npm test` works on a fresh clone.

## Run it locally

```bash
nvm use                       # or fnm use — reads .nvmrc
npm install

icp network start -d          # local network on port 8100, Internet Identity included
icp deploy                    # builds the canister and the frontend, then syncs
```

Open **http://frontend.local.localhost:8100/** and sign in with the local
Internet Identity it offers.

- **Principals are per origin.** `npm run dev` (`http://localhost:5173`), the
  local deploy and mainnet are three different users with three different
  vaults.
- **The port is pinned to 8100** so your principal — and your vault — survives a
  network restart. If 8100 is taken, change it in `icp.yaml`.
- **After changing the backend's interface, run `npm run bindings`** to
  regenerate the committed binding; `npm run check-bindings` and CI fail if you
  forget.
- **If a deploy fails with `Candid compatibility check failed`, do not reach for
  `--mode reinstall`** — it drops every stored secret, and usually an upgrade is
  fine. See [operations](docs/operations.md#candid-compatibility-check-failed-is-not-a-reason-to-reinstall).

## Tests

```bash
npm test                      # frontend unit and component tests
npm run test:motoko           # backend unit tests
```

These and three static checks run in CI. Six further checks run against a
deployed local canister — `npm run smoke-test` is the end-to-end one — and are
not in CI, so run them before opening a pull request. They spend real cycles;
the full list, their cost and how to top up are in
[docs/operations.md](docs/operations.md).

## Deploy to mainnet

1. **Switch the vetKD key:** in `icp.yaml`, change `VETKD_KEY_NAME` from
   `test_key_1` to `key_1`.
2. **Deploy under a real identity:**

   ```bash
   icp identity default <your-identity>   # never deploy to mainnet as anonymous
   icp deploy -e ic
   ```

Internet Identity needs no configuration — a mainnet origin resolves to
`https://id.ai/authorize` on its own.

> **The vetKD key name and the domain separator are immutable once data exists.**
> Both feed key derivation, so changing either makes every stored secret
> undecryptable. In Motoko the key name is captured into stable state at first
> install — editing it on a later upgrade is silently ignored, and only a
> `reinstall` (which drops all data) switches keys. Because `test_key_1` is also a
> valid mainnet key, a production deploy that forgets to set `VETKD_KEY_NAME`
> silently runs on it.

`key_1` costs about 2.6× as much per derivation as `test_key_1`; see
[operations](docs/operations.md#mainnet-the-derive-fee-follows-the-key).

## Project layout

| Path | What is there |
|---|---|
| `src/backend/` | The Motoko canister: `main.mo` composes state and endpoint groups (`mixins/`); logic lives in `lib/` |
| `src/frontend/` | The React app; crypto, session and polling logic live in `lib/`, each file explaining itself in its header |
| `src/bindings/` | The generated Candid binding and stable signature — committed, regenerate with `npm run bindings` |
| `test/` | Motoko unit tests (`mops test`) |
| `scripts/` | The checks that run against a local replica, plus the CI consistency checks |
| `docs/` | [Design](docs/design.md), [operations](docs/operations.md), [upstream issues](docs/upstream.md) |

## Known limitations

- No browser extension, autofill, TOTP, or attachments.
- Sharing is by principal — you paste the other person's principal (the **My
  principal** button copies yours).
- Expired versions are not yet purged on a schedule. A deleted secret and its
  history are *unreachable* 90 days on, always, since the read paths filter by
  age — expiry never depends on a timer. The bytes are reclaimed on the next
  write to **that vault**, because deciding what has expired needs to know
  which secrets are still live and that is the encrypted-maps state. So a vault
  nobody writes to again keeps expired ciphertext on disk. Unreachable, but
  stored. A recurring purge timer would close this: timers do not persist
  across upgrades, but one armed from an actor initialization expression is
  re-armed on every install and upgrade.
- Revoking access does not rotate the vault key, and the Firefox key-store purge
  is incomplete — see [design](docs/design.md#why-key-material-is-cached-at-all).
- Some behaviour works around open issues in the vetKeys library — see
  [docs/upstream.md](docs/upstream.md).
