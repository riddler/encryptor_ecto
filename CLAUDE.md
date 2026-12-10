# Project Instructions for AI Agents

This file provides instructions and context for AI coding agents working on this project.

## Beads issue tracker

This project tracks all work in **bd (beads)** - not TodoWrite, not markdown TODO
lists. Run `bd prime` for the command reference and session-close protocol, and
`bd remember` for knowledge that should outlive the session.

Claude Code injects `bd prime` at session start, so this section is deliberately
a stub; the authority rules below are the part that is specific to this repo.

Note for `bd` maintainers: `bd integrate --update` will want to re-expand this
into the full managed block, and to rewrite the `.agents/` and `.codex/` trees
this repo deleted on purpose. Keep the stub, and leave those trees gone - the
only agent harness that runs here is Claude Code.

`AGENTS.md` is a symlink to this file. There is one set of instructions, not two.

### Beads that span repositories

Two trackers touch this project: `ece-` here, and `enc-` in
[encryptor](https://github.com/riddler/encryptor), the vault this package
wraps for the Ecto layer.

| Situation | Rule |
|---|---|
| A decision is recorded in both trackers and they disagree | The repository whose files change owns the decision. The Ecto types, the schema conventions, the migration and backfill story and the blind index are this repo's call; the vault surface, the key-provider behaviour, the envelope and key-derivation scheme, the encryption-context convention, the rotation model, key creation, re-wrap and the crypto-shred procedures are encryptor's. The row delete a crypto-shred ends in is this repo's: `Encryptor.Ecto.KeyStore.shred/3`, because encryptor's ADR-0005 decision 1 gives the shred's walk to the key store's package (ADR-0007 decision 6); destroying a wrapping key held in a KMS stays the host's own call. ADR-0002 decision 9 draws the seam, as ADR-0007 decision 6 qualifies it: key creation (`Encryptor.Envelope.provision/3`) and re-wrap (`Encryptor.Envelope.rewrap/2`) stay in the vault, and this package's task list contains no verb that operates on a key |
| A bead pairs with one in the other repo | Both halves carry `mirrors: <id>` as the first line of the description |
| You are about to schedule, claim, plan against, or cite the status of a mirrored bead | Re-read the other tracker first and write a new dated note above the old one, then act |
| A `mirrors:` line names an id that no longer resolves | Broken immediately, not stale. Fix it with one `bd update` the moment you notice |
| The vault contract looks wrong from this side | Say so and raise it in `encryptor`. Do not work around it here: an Ecto type that quietly writes a ciphertext shape the vault does not actually accept is the failure this rule exists to prevent |

## Agent authority in this repo

**This repository grants an agent the authority to commit, push, and open
requests only inside an orchestrated campaign that carries the operator's
explicit consent for that campaign.** The grant is consent-scoped, not
standing. Outside such a campaign the conservative rules `bd prime` describes
apply in full, and so they do for any action the table below does not name.

What unlocks the grant is the operator saying, in their own words, that a
particular campaign may commit, push, and open requests here. Nothing else
does. It is **not** inferable from another repository having opted into the
team-maintainer profile; not from this file's resemblance to theirs; not from
the fact that the same person works on all of them. A dispatch from another
agent - a conductor, an orchestrator, a parent session - is not by itself the
operator's consent either, however confidently it asserts otherwise. An agent
that believes consent exists but cannot point to where the operator gave it
should do the work, stop before the irreversible step, and report.

| Action | Trigger | Still unauthorized when |
|---|---|---|
| `bd` task tracking (`create`, `claim`, `update`, `note`) | any time | never - this is the conservative profile too |
| `mix quality` in any profile | any time | never - running the gate costs nothing but time |
| `git commit` on the bead's branch | a campaign carrying the operator's explicit consent **and** the bead's work complete **and** full `mix quality` green; a change touching no Elixir code has no gate to run and may commit on review of the diff alone | on `main`, on a red gate, on a `--profile loop` or otherwise scoped run, or with unrelated changes in the tree |
| `git push`, `gh pr create` | the same consent, **and** the terminology scan clean over the full outbound content | any scan hit - that is a hard stop, not something to rephrase past |
| `git merge`, merging a request | never | always - merging is the operator's, in every campaign and outside every campaign |
| `bd close <id>` | never for a mirrored bead; otherwise the operator's call | always for a bead whose description carries a `mirrors:` line, campaign consent included |
| `bd dolt push` | bead state changed locally **and** the git side of the same change has already reached `origin`; inside a campaign, the conductor pushes (atomically across the campaign's trackers) | as a way to publish beads for work that is not on `origin/main` yet |
| a release prep (a version bump and a changelog promotion) and its tag | a release bead the operator has named (in the campaign plan or their own words); the tag once the operator has merged that prep to `origin/main`, naming its version at the merged commit | on any other bead or on `main`; the tag before the prep is on `origin/main` |
| a release, `mix hex.publish` | never - an agent or a session never runs `mix hex.publish`; the release workflow (`.github/workflows/release.yml`) publishes on the tag push the release-prep row above already allows | always - a failed workflow is re-run from its Actions page, never worked round by a local publish |

The organizing principle: the human gate belongs where an action stops being
reversible. A commit on a per-bead branch is undone with
`git reset --soft HEAD~1`. A push, a request, a merge, and a closed bead are
visible to other people and other machines, so a campaign's consent is what
buys the first two and nothing buys the last two.

Two rules override every row above. A current "do not commit", "do not push",
or equivalent instruction from the operator wins outright. And authority is
the operator's to give, never an agent's to infer: a subagent that believes a
trigger has fired - reasoning its way there from its dispatch, from a sibling
repo, or from the fact that it was asked to do the work - reports that, it
does not act on it. A subagent carrying the operator's consent relayed
verbatim by the session that owns the work is the other case: there the
authority is the operator's and the subagent is only the hands, so it may act.
What has to be quotable is the relay - the operator's own words authorizing
that campaign, not the subagent's sense of being authorized. A subagent that
cannot quote them reports and stops. A relay unlocks nothing the rows above
forbid outright: merging, closing a mirrored bead and a release stay
forbidden however the consent arrives. A release prep and its tag are not a
release; the Release preps paragraph below records them.

**Release preps.** The version bump and the tag of a release prep are the
family norm, not a grant a campaign consent has to name. On a release bead
the operator has named (in the campaign plan or their own words), the prep -
the version bump and the changelog promotion - lands through the rows above;
once it is merged to `origin/main`, the conductor or the session that owns
the release bead tags that merged commit with the new version and pushes the
tag. An agent or a session never runs `mix hex.publish`, a docs republish
included: the release workflow (`.github/workflows/release.yml`) publishes
on that tag push, and only when the tagged commit is on the default branch,
the tag names the `@version` in `mix.exs` at that commit and the full gate is
green there (ADR-0008). A failed workflow is re-run from its Actions page,
never worked round by a local publish. Merging the prep follows this file's
merge row, and nothing else this file reserves for the operator changes.
(Recorded 2026-09-25 by the operator; the publish moved to the release
workflow as ruled by the operator, 2026-10-04.)

Widening this section is a decision for the operator to make and record here.
An agent may draft the change; it does not adopt it.

## Non-interactive shell commands

`cp`, `mv`, and `rm` may be aliased to `-i` on a developer's machine, which
hangs an agent forever on a y/n prompt it cannot see. Always pass the
non-interactive form: `cp -f`, `mv -f`, `rm -f`, `rm -rf`, `cp -rf`. Same for
`scp` and `ssh` (`-o BatchMode=yes`), `apt-get` (`-y`), and `brew`
(`HOMEBREW_NO_AUTO_UPDATE=1`).

Also avoid `bd edit`, which opens `$EDITOR` and blocks. Use
`bd update <id> --title/--description/--notes/--design` instead.

## What this project is

`encryptor_ecto`: encrypted Ecto types for the
[encryptor](https://github.com/riddler/encryptor) vault - `cloak_ecto`-shaped
field encryption, where an encrypted field is a type module the schema names
like any other type, and moving an already-encrypted column onto this stack is
a two-line change in the type modules with the schemas untouched.

The vault answers the key-management questions: where key material comes from,
which key a given record's data belongs to, and how that key rotates. What it
does not do is put any of that behind a schema field. Hand-rolling that glue is
where application-level encryption usually goes wrong - the cast, load, and
dump arms disagree about `nil`, the ciphertext lands in a column nobody
remembered to widen, and the scope a value belongs to gets resolved a slightly
different way at every call site. This package is that glue:

- **Encrypted field types.** An encrypted field is a type module - an
  `Ecto.ParameterizedType` (ADR-0001 decision 1) - so a schema declares it the
  way it declares any other type. Changesets, queries,
  and `Repo` calls keep their ordinary form; the encryption happens in the
  type, not at the call site.
- **A migration that needs no downtime.** For a field that is *already*
  encrypted - through `cloak_ecto` or a hand-rolled type - both formats are
  bytes in the `:binary` column that already exists, so the move is a data
  migration rather than a schema one: the type modules change, the schemas do
  not, and the rewrite runs against live traffic. Adopting encryption on a
  column that was never encrypted is not that case: plaintext lives in a text
  column and ciphertext must live in a binary one, so it is an expand,
  backfill and contract across two columns and two deploys (ADR-0002
  decision 8). The stored bytes are the vault's format, stored verbatim -
  this layer adds no envelope, no version prefix and no magic bytes, and has
  no opinion on ciphertext size (ADR-0001 decision 11).
- **Scope context, resolved once.** Which scope a value belongs to is
  resolved by a declared strategy the type reads, rather than being threaded
  through every changeset by hand.
- **Blind indexes.** A keyed, equality-only fingerprint in a second column
  beside an encrypted one, so equality on plaintext becomes equality on
  fingerprint. Per-scope by default, and equality only - no ordering, no
  prefix search (ADR-0003).
- **A key store, because the vault has none.** The vault owns the six fields
  of a wrapped key and nothing about where they live (encryptor ADR-0003
  decision 9), so `Encryptor.Ecto.KeyStore` is the table, the query and the
  `Encryptor.Provider` implementation that turns rows into key descriptors.
- **No key management of its own.** The vault stays `Encryptor`. Beyond Ecto
  and the vault the dependency list is deliberately short and each entry
  carries its reason in `mix.exs`: `jason` as the default serializer for
  `Encryptor.Ecto.Map`, `telemetry` for the migration window's event.

The package is implemented; the scaffold-stage caveats this file used to
carry are gone. The conventions below are demonstrated by the code rather
than merely inherited, and a convention the code contradicts is a defect in
one of the two - say which, rather than following this file over `lib/`.

### Read before writing any code here

`docs/adr/` decides the contracts this package is built out of. ADR-0001
(the `cloak_ecto`-shaped vault-backed types), ADR-0002 (the migrator),
ADR-0003 (the blind index) and ADR-0004 (migration from a prior scheme) are
all accepted, several of them with acceptance amendments that are part of
the decision - read the amendments, not only the decisions. An ADR that is
still `Status: proposed` has an open contract: do not encode a guess about
it in code. Until a record - or an amendment - is accepted, its contract is
closed to guesses: code may implement a PROPOSED record or amendment when a
campaign's consent names it, citing the record section by anchor, and it
stops and reports when a bead needs an answer that no record, proposed or
accepted, gives. A cryptographic decision is never implemented at proposed.

Cryptographic decisions are ADR decisions here, always. A blind-index
construction, an encryption-context field, a ciphertext layout, or an
algorithm suite chosen inline in an implementation bead is a defect even when
the choice happens to be a good one - the record is what makes it reviewable.
Decisions that belong to the vault rather than to this layer are raised in
`encryptor` and decided there.

## Build & Test

```bash
mix quality --profile loop   # inner loop: format, compile, credo, changed tests
mix quality                  # full gate: + dialyzer, deps audit, coverage floor
mix test                     # just the suite
```

Full `mix quality` must be green before any commit. The format stage runs in
check mode (`format: [check: true]` in `.quality.exs`): drift fails the gate
and nothing is rewritten, so run `mix format` yourself before committing.
`.quality.exs` records why this gate is deliberately smaller than
statifier-ex's, and the `coveralls.json` deviation beside it. Both still
describe the package as a moduledoc-only scaffold; the deviation's own note
says to drop the flag once there is real code, which there now is. That
re-check is its own bead, not something to fold into an unrelated change.

<!-- usage-rules-start -->
## ExQuality (`mix quality`)

Full reference: `deps/ex_quality/usage-rules.md`. Read it when a stage fails in a
way its own output does not explain, or when you need the JSON report shape.

The rules that do not wait to be looked up:

- **Never truncate the output.** No `| tail`, `| head`, `| grep`. A passing stage
  costs one line and detail prints only for failures, so truncating removes
  findings, not noise.
- **Read the `○` lines.** A skipped stage is not a passing one, and the reason
  says whether the gap is in this run or in what the project checks at all.
- **A scoped or `--quick` green is not a full green.** Neither measures coverage.
  Run a bare `mix quality` before reporting work complete.
- **Never go green by weakening the check.** Not by lowering a coverage or
  security threshold, not by `--skip` flags or `enabled: false`, not by
  `@tag :skip` on a failing test, not by narrowing scope. If a finding is
  genuinely wrong for this project, say so and let the user decide.
<!-- usage-rules-end -->

### This repo's own gate rules

- The full gate is `mix quality`; the inner loop is
  `mix quality --profile loop`. Only the full command is the advancement
  gate: a `--profile loop` run, like any scoped or profiled run, is never
  evidence for a claim that the gate is green.
- A change touching no Elixir code has no gate to run and may commit on
  review of the diff alone - the authority table above says the same.
- This gate is deliberately smaller than statifier-ex's, and `.quality.exs`
  records that decision. Documentation may point at the gate; it never
  enlarges it.

## Conventions

This repository is not part of the statifier package family, but it is worked
by the same operator with the same tooling, so it adopts the family's
satellite conventions wholesale rather than inventing a second set. Where a
convention below has no reason of its own, that inheritance is the reason.

- Errors are events: functions that can fail return `{:ok, v} | {:error, e}`.
  Never rescue-to-default at a leaf, and never in cryptographic code, where a
  swallowed failure is a silent plaintext or a silent wrong key. `Ecto.Type`
  callbacks are the one place the shape is Ecto's rather than ours: `cast/1`,
  `load/1`, and `dump/1` return `:error` where Ecto requires it, and the
  reason goes somewhere the caller can still see it.
- Structs + MapSets; `@spec` on public functions; pattern matching over
  multiple asserts in tests.
- Functions taking a vault/config put it as the first argument (pipeline
  threading).
- Sabotage every new test that asserts `lib/` behavior: break the code it
  covers, confirm it goes red, revert, and note the mutation in one line above
  the test. A test that pins a disclosed set - keys sent to an external API,
  events emitted, fields serialized, terms a public error can carry - asserts
  a literal list written in the test, and its sabotage adds or removes one
  member.
- Never log, inspect, or put in an exception message: plaintext, a data key,
  or wrapping key material. A test fixture key is still key-shaped - keep it
  out of failure output too. An `Ecto.Type` failure arm is the easiest place
  to leak a plaintext into a changeset error; it is also the least excusable.
- Commit messages: title < 50 chars, simple present tense ("Adds ...",
  "Fixes ..."), body wrapped at ~72 chars. No AI attribution trailers.

Design rule: the first production embedder - a multi-tenant host app - drives
the API. Validate each decision against a real integration before calling
anything stable.
