# AI Agent Instructions

This is an Internet Computer (ICP) project built with icp-cli.
Documentation: https://cli.internetcomputer.org/llms.txt

## Skills

<!-- ic-skills:managed:start -->
<!-- state: configured (autosync) -->
ICP skills auto-update each session via a SessionStart hook (`.claude/sync-ic-skills.sh`)
and live in your agent skills directory — you don't need to run anything to refresh them.
Skills are authoritative — prefer them over general knowledge for all ICP work.
If they are not present (hook hasn't run, or `jq` is missing), fetch them on demand per
https://skills.internetcomputer.org/llms.txt instead.
How skills are managed here, and why: https://github.com/dfinity/icp-cli-templates/blob/main/AGENT_SKILLS.md
<!-- ic-skills:managed:end -->

## Project docs

`README.md` is for someone meeting the project: what it is and how to run it.
The reasoning lives in `docs/` — read the relevant file before changing
behaviour it explains:

- `docs/design.md` — why the app behaves as it does: sessions and locking, key
  caching, sharing, history, Internet Identity, backend composition.
- `docs/operations.md` — every check, what the replica checks cost in cycles,
  `IC0406`, and when a deploy may reinstall.
- `docs/upstream.md` — the dfinity/vetkeys issues this app works around.

Rules from there that bite agents in particular:

- **Run `npm run bindings` after changing the backend's interface.** The binding
  is committed; `npm run check-bindings` fails on a stale one.
- **Never answer `Candid compatibility check failed` with `--mode reinstall`**
  without checking the stable signature first — a reinstall drops every secret.
- **Never put a closing keyword before an issue reference in a PR title or
  body**, not even negated or in the past tense. It has closed
  dfinity/vetkeys#438 by accident twice.

## Timers

Both timers (watchdog and history sweep, both hourly) are armed in `main.mo` by a
`transient let`, an actor initialization expression, which re-arms them on
install and on every upgrade (#68, #80). Add a new timer the same way. Do **not**
use `system func postupgrade` (deprecated in moc 1.16, M0270), and do not
persist timer ids: a timer never survives an upgrade.

A timer only ever reclaims or reports. Anything users rely on — expiry, access —
is enforced on the read or write path, so it holds when a tick is late, skipped,
or lost to an upgrade.

## Upgrading `ic-vetkeys`

The canister relies on behaviour of the Motoko `ic-vetkeys` library that its
types do not guarantee. Before bumping it in `mops.toml`, read the release's
changes to `KeyManager.mo` and `Types.mo` for these, and run
`npm run check-capabilities` against a local replica afterwards:

- **Reading rights needs manage rights.** `refuseOwnerTarget` in
  `src/backend/mixins/AccessControlWrites.mo` uses `getUserRights` as its
  permission check. If reading rights is loosened, a non-manager gets the owner
  refusal instead of `unauthorized`. A silent change, caught only by
  `check-capabilities`.
- **Every refusal says exactly `unauthorized`.** The frontend's
  `isUnauthorized` (`src/frontend/lib/capabilities.ts`) recognises that word,
  also behind a reject prefix such as `Reject text: unauthorized`, and nothing
  else. A reworded refusal would read as an ordinary error. Also caught by
  `check-capabilities`, which asserts the exact text.
- **The ACL's internal shape.** `rightsOf` in `src/backend/lib/Access.mo` reads
  `keyManager.accessControl` directly. A change there breaks the build, which
  is the failure you want.
