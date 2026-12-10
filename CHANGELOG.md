# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Entries for unreleased work are not written here directly. Each issue drops a
fragment in [`changelog.d/`](https://github.com/riddler/encryptor_ecto/blob/v0.11.0/changelog.d/README.md); the fragments are assembled
into a version section at release. See that README for the format and for when a
change warrants an entry at all.

## [0.11.0] - 2026-12-10

### Changed

- The vault pin moves from `encryptor == 0.9.0` to `encryptor == 0.10.0`, so a host resolves `encryptor` 0.10.0 through this package.
- `Encryptor.Ecto.KeyStore` passes `Encryptor.Provider.GcpKms`'s new `unwrap_cache:` option through `:gcp_kms` like the rest of the provider's options, so a host that names the cache and starts its process gets at most one Cloud KMS `Decrypt` per scope key version per `max_age` per node while the entry stays cached (an eviction at `max_entries` or a re-wrapped row adds more), while the key table is still read on every call; with the option absent nothing changes.
- `Encryptor.Ecto.KeyStore`'s documentation no longer says the vault's materials cache collapses provider round trips, names the provider's unwrap cache as the one cache on this path, and says how to clear a shredded scope's entries from it.

### Fixed

- An `Encryptor.Ecto.Migrator` pass over a field whose schema declares it with the plan's `to:` module and pins `table:` or `column:` at the field now writes under that pinned table and column, so the schema reads every row the pass wrote; before, the pass wrote under the table and column derived from the schema and the field, and the schema refused those rows with `Encryptor.Ecto.DecryptError`. A field with no pin, or pinned only at the type's `use`, is rewritten exactly as before.
- `Encryptor.Ecto.Migrator.verify/2` and a `mode: :dry_run` pass judge such a field's rows by the same pinned declaration, so after upgrading, rows an earlier pass wrote under the derived names are reported as not in the target state rather than as complete; a new pass rewrites them when its `from:` side reads them, which is a declaration with the same `use` options and no pin at the field, as a module of its own named `from:` (the two-declaration form `Encryptor.Ecto.Migration` describes).
- The same holds for a plan's `from:` side when the schema declares the source column with the `from:` module: the pass reads that column through the field's own params, and at plan compile `Encryptor.Ecto.Migrator.Source.vault_backed?/2` and the `legacy:` check read the same params, so a vault-backed `from:` whose `init/1` needs more than the schema and the field now answers `true` there and its field may stay silent about `source_authenticated:` where the plan was refused before. The same holds for a host's own `Ecto.ParameterizedType` named `to:` that the schema declares, which now receives the field's own params untouched instead of an `init/1` call with the schema and the field alone.
- A `mode: :write` pass logs one warning line at its start for each field whose target column the schema does not declare with the plan's `to:` module, naming the schema and the column; such a field is still rewritten under the `to:` module's own declaration, as before.

## [0.10.0] - 2026-10-20

A breaking release: this version requires `encryptor` 0.9.0, whose vault
refuses on decrypt two kinds of message it used to read - one whose stored
context lacks a pair the field passes, and one under an algorithm suite
the vault neither writes nor accepts. Each has a vault option that keeps
it readable while the host re-encrypts; the Breaking entries say which
rows meet each refusal and what a host does about it.

### **Breaking**

- A field's row whose stored context lacks a pair the field now declares, such as a row written before a key was added to the field's `:context`, no longer loads: this package passes a field's declared pairs to the vault as per-call context, and `encryptor` 0.9.0's vault refuses on decrypt, as `:decrypt_failed`, a per-call context key the message's stored context lacks, so the load raises `Encryptor.Ecto.DecryptError`. A host with such rows sets the vault's new `:legacy_context` option to `:accept` (default `:refuse`) while re-encrypting those pre-context ciphertexts, then sets it back.
- A field's row, or a wrapped key the key store holds, written under an algorithm suite that is neither the vault's configured `:algorithm_suite_id` nor listed in `encryptor` 0.9.0's new `:accept_suites` option (default empty), such as one written before the vault's suite was changed, is refused on decrypt as `:decrypt_failed`; a host whose stored messages use another suite lists that suite in `:accept_suites` while it re-encrypts them, then removes it.

### Changed

- Requires `encryptor` 0.9.0: the pin moves from `encryptor == 0.8.1` to `encryptor == 0.9.0`, so a host resolving this package gets that release's two decrypt refusals, the Breaking entries above, and its two new vault options, `:accept_suites` and `:legacy_context`. Its changelog says what each refusal answers.
- A host upgrading from `encryptor_ecto` 0.9.0 or earlier still holds the suspension rows that earlier whole-scope shreds left behind; a second shred of such a scope answers `{:unknown_key, selector}` before it reaches the row, so clear each one with `Encryptor.Vault.reinstate/2`.
- `Encryptor.Ecto.KeyStore.shred/3` emits no suspension write event when it deletes a scope's suspension row, so a vault that held the scope suspended keeps it suspended until its next poll.

### Fixed

- A migration plan field with no `source_authenticated:` whose vault-backed `from:` type fails on the second `init/1` call now raises a `CompileError` with the plan's file and line, naming the field, where it raised the type's own bare exception.

## [0.9.1] - 2026-10-12

A patch release: the vault pin moves to `encryptor` 0.8.1, a patch release
of the vault, and the migrator, the key store's whole-scope shred and the
table-name check are fixed as the Fixed entries say. No module, function or
option is added or removed, and no stored format changes.

### Changed

- Requires `encryptor` 0.8.1: the pin moves from `encryptor == 0.8.0` to `encryptor == 0.8.1`, so a host resolving this package gets that release's Fixed changes (`Encryptor.Vault.derive/3` returns its configuration errors instead of raising; `Encryptor.Envelope.unwrap/2` and `rewrap/2` refuse a wrapped-key row whose `name` is not the name its `scope_ref` and `version` derive, or whose `bits` is not 256, and on `unwrap/2` two existing refusals change their detail; the Cloud KMS provider refuses a key-store row naming another scope and answers a store's descriptor refusal on `provision` as the read path does; `{:key_name_in_use, selector}` from a read callback answers as off-contract; a vault's suspended set is written only through the vault). Its changelog says what each refusal answers.

### Fixed

- A table name with a trailing newline, such as `"wrapped_keys\n"`, is now refused at configuration like any other name that is not an unquoted lowercase identifier: `Encryptor.Ecto.KeyStore` and `Encryptor.Ecto.SuspensionStore` answer `{:error, {:invalid_config, :table, :invalid_name}}`, and the `--table` option of the migration generators exits with their usual "unquoted table name" refusal. The grammar previously let one trailing newline through.
- A `mode: :dry_run` pass with `resume: true` (`--mode dry-run --resume`) after a completed `mode: :write` pass scans the field from the beginning and reports its counts, instead of answering as a no-op with every count at zero, migratable included. The completion mark counts only in `mode: :write`, where a resume of a completed pass is still a no-op.
- `Encryptor.Ecto.Migrator.run/2` reads the checkpoint row's `counts` as a map whatever the adapter returns for the column, so an adapter that returns JSON as text no longer reads every checkpoint as having no recorded run: a resume under different options is refused, and a `mode: :write` resume of a completed pass is a no-op, as they already were on an adapter that returns a map.
- The `mix encryptor.ecto.migrate` failure line prints a host reason that is an improper list, such as `[:a | "x"]`, instead of crashing; `Encryptor.Ecto.Error.redact/1` renders the tail after a bar. The reduction applied to a host reason keeps a list's length, so a charlist payload shows as many `:redacted` elements as it has characters, as `redact/1` shows a binary's byte count.
- `Encryptor.Ecto.KeyStore.shred/3` with `version: :all` deletes the scope's suspension row, in the same transaction as its keys, when the vault's suspension store is `Encryptor.Ecto.SuspensionStore` on the key store's repo, so the selector no longer outlives the shred in the suspension table; after the vault's next suspension poll a read of the shredded scope answers `{:unknown_key, selector}`. A suspension store on another repo, or another store module, is left alone, and the host reinstates the scope after the shred.

## [0.9.0] - 2026-10-07

A breaking release: this version requires `encryptor` 0.8.0, which no longer
stores a vault's required pairs in a message's header, so a node still on an
earlier version cannot read a row this version writes with required context;
and a migrator resume under a different run's scopes or writing key now
raises. The Breaking entries say what a host does about each.

### **Breaking**

- A node still on an earlier version cannot read a row this version writes with required context (every scoped field's `"scope_ref"`, and the keys in `:required_context`), so upgrade every node that reads a column before any node writes it. Rows written earlier still load.
- `Encryptor.Ecto.Migrator.run/2` with `resume: true` continues only the run that recorded the checkpoint: the checkpoint now records the run's `only_scopes:`, `except_scopes:` and `writing_key:`, and a resume under different ones raises an `ArgumentError` naming the difference instead of starting after another run's cursor, which skipped the rows below it and reported a clean pass. Run without `resume: true` (`--resume`) to start such a pass from the beginning; a checkpoint written by an earlier version records no run and is re-scanned rather than resumed.

### Changed

- Requires `encryptor` 0.8.0, which runs on `aws_encryption_sdk` 1.1: the pin moves from `encryptor == 0.7.0` to `encryptor == 0.8.0`, and a vault's required pairs (every scoped field's `"scope_ref"`, and the keys in `:required_context`) are bound to each message without being stored in its header, so `Encryptor.Message.describe/1` no longer shows them.

### Fixed

- `Encryptor.Ecto.Migrator.run/2` recognises a row written through `encryptor` 0.8.0 as already in the target state: its header probe no longer expects the header to store a pair the target's vault requires, which would have counted every such row migratable on a dry run and sent it to the source reader, to be reported undecryptable, on a write run. A header that leaves such a pair out is settled by loading the row; a row written earlier, whose header stores the pairs, is recognised as before.
- A pass that reaches the end of its rows in write mode is now marked complete, and a resume of it is a no-op whose report carries `:complete` as that field's cursor (and `mix encryptor.ecto.migrate --resume` prints an "already complete" line) rather than a pass that visits only the rows inserted since.
- A failure reason that a plan's `from:` reader or `to:` writer returns as `{:error, reason}` is now reduced to its atoms before `Encryptor.Ecto.Migrator.run/2` and `verify/2` record it: tags and module names are kept, and every other term in it (a binary, a number, a map) becomes `:redacted`, so a reader that put the value it failed to read into its error no longer puts it into the report's `failures`, the reports the `:progress` callback receives, or the failure lines `mix encryptor.ecto.migrate` and `mix encryptor.ecto.verify` print. A host that matched on a payload its own reader returned finds `:redacted` in that position instead; match on the tag. The failure line now renders a reason through `Encryptor.Ecto.Error.redact/1`.

## [0.8.0] - 2026-10-06

A breaking release: this version requires `encryptor` 0.7.0, the vault's
wire format v2, and the key store's lookup column is `scope_ref`. Nothing
written under `encryptor` 0.6.x or earlier opens under it; the Breaking
entries say what a host with such rows or such a table does.

### **Breaking**

- A field or a wrapped key written under encryptor 0.6.x or earlier does not
  open under this version, which requires encryptor 0.7.0 (encryptor's
  ADR-0009 Amendment A, A3): a host holding such rows stays on
  encryptor_ecto 0.7.x, since neither package ships a re-encrypt. A host also
  expands its `:reference_subkey` under `"scope-ref"` from now on;
  `Encryptor.Envelope.root_subkey/2` in encryptor 0.7.0 still accepts
  `"tenant-ref"`, so a subkey left on the old purpose raises no error, and
  the call that derives it has to be changed by hand.
- The key store's lookup column is `scope_ref`, with its unique index over
  `(scope_ref, version)`: `mix encryptor.ecto.gen.key_store_migration` writes
  that column and every key-store query reads it. A wrapped-key table
  generated before 0.8.0 (column `tenant_ref`) is not read by this version,
  and no migration renames the column: such a table also holds v1 rows
  (ADR-0006 Amendment A, A3), so a host that has one stays on 0.7.x or
  re-encrypts every row, which neither package ships. A host that has not
  created the table yet runs the generator as before.

### Changed

- Requires encryptor 0.7.0, the vault's wire format v2: the pin moves from
  `encryptor == 0.6.1` to `encryptor == 0.7.0`, and the reference subkey a
  host passes as `:reference_subkey` is expanded under the root purpose
  `"scope-ref"`, which encryptor 0.7.0 names in place of `"tenant-ref"`.

## [0.7.2] - 2026-10-06

A dependency release: the vault pin moves to `encryptor` 0.6.1, a
documentation release of the vault. No module, function, option or stored
format changes here, and nothing in a host's code or configuration needs to
move.

### Changed

- Requires encryptor 0.6.1 (a documentation release; no change to stored
  bytes or the API).

## [0.7.1] - 2026-10-05

A documentation-only release: no module, function, option or stored format
changes, and nothing in a host's code or configuration needs to move.

### Added

- An explanation page, "Why the Ecto types are a second package", on where
  the line between the vault and this package falls, the alternatives to two
  packages and what the split costs. It ships in the package files and in
  the hexdocs extras.

### Changed

- The hexdocs sidebar groups its pages by kind: "How-to guides" for the pages
  under `docs/guides/` and "Explanation" for the pages under
  `docs/explanation/`, where one "Guides" group held them all.
- Two how-to pages take "How to" titles: "How to keep a customer scope and an
  agreement scope in two vaults" and "How to resolve the scope in jobs and
  projectors". Their file names do not change.
- The README is an introduction: what the package is, why it exists,
  installation, one basic-usage example and a documentation map grouped by
  the reader's question. The quickstart, the blind-index and migration
  walkthroughs and the records table it carried move behind links to the
  guides, the module docs and the decision records.
- The repository carries a docs manifest, `.claude/diataxis.md`, naming the
  audience and where each kind of page lives. It is not in the package.

## [0.7.0] - 2026-09-30

### **Breaking**

- **Breaking.** This version requires `encryptor` 0.6.0 exactly, whose vaults
  refuse to start on an option they do not read, where 0.5.0 ignored it: the
  refusal is `{:invalid_config, layer, {:unknown_options, keys}}`. Rename or
  remove each listed option in your vaults' configuration; `encryptor`'s own
  0.6.0 changelog lists the rest of what that version changes.
- **Breaking.** `Encryptor.Ecto.KeyStore` answers a `"gcp_kms_ciphertext"`
  row whose `Decrypt` Cloud KMS refuses with HTTP 400 or 404 - a destroyed or
  disabled key version, a key that is not there, a row moved to another
  scope - as `{:invalid_key_descriptor, {:kms_refused, status}}`, where it
  answered `{:key_unavailable, selector}`; the store passes the provider's
  answer through unchanged. An IAM denial (403), a throttle, a server error
  and an unreachable service still answer `{:key_unavailable, selector}`.
  Match the new term wherever you handled such a row as `:key_unavailable`,
  and stop retrying it.
- **Breaking.** A migration plan field whose `from:` is one of this package's
  own types declared with `legacy:` - a reverse plan run while the migration
  window is open - no longer compiles without `source_authenticated:`, because
  a row the vault cannot read is read through that legacy module. Declare
  `source_authenticated:` on each such field with the answer the forward plan
  gave for the same legacy cipher: `true` for an authenticated cipher such as
  AES-GCM, `false` (with a `validate:`) otherwise.

### Added

- `Encryptor.Ecto.KeyStore` starts without `:root_vault` when `:gcp_kms` is
  set, so a table holding only `"gcp_kms_ciphertext"` rows needs no root
  vault. A store configured with neither is still refused as
  `{:missing_config, [:provider, :root_vault]}`. An `"engine_message"` row
  met by a store without a root vault answers
  `{:invalid_key_descriptor, {:no_root_vault, "engine_message"}}`. A
  `:gcp_kms` that is not a keyword list, in a store with no root vault, is
  now refused as `{:invalid_config, :gcp_kms, :not_a_keyword_list}`, where
  it was refused as `{:missing_config, [:provider, :root_vault]}`.

### Fixed

- `Encryptor.Ecto.KeyStore.shred/3` with `version: :all` re-checks the scope
  after its delete, so a version provisioned while it ran is deleted too and
  listed in `versions` rather than surviving beside a record that says
  `remaining: []`.

## [0.6.0] - 2026-09-24

### **Breaking**

- **Breaking.** This version requires `encryptor` 0.5.0 exactly, which renames
  the key's owner from *tenant* to *scope*: change `context_profile: :tenant`
  to `context_profile: :scoped` in every vault's configuration. Nothing stored
  changes - every ciphertext, wrapped key and blind index value written before
  this version reads after it, and no data migration runs.
- **Breaking.** The owner noun is now *scope* in this package too, with no
  deprecated aliases: `Encryptor.Ecto.Tenant` is `Encryptor.Ecto.Scope`,
  `Encryptor.Ecto.TenantContext` is `Encryptor.Ecto.ScopeContext`,
  `Encryptor.Ecto.TenantContext.Scope` is
  `Encryptor.Ecto.ScopeContext.Process`, `Encryptor.Ecto.MissingTenantError`
  is `Encryptor.Ecto.MissingScopeError`, and
  `Encryptor.Ecto.Migrator.RowTenant` is `Encryptor.Ecto.Migrator.RowScope`
  with `with_tenant/2` renamed `with_scope/2`. Rename the modules you call,
  and change a resolver's `@behaviour Encryptor.Ecto.TenantContext` to
  `@behaviour Encryptor.Ecto.ScopeContext`; the callback is still `resolve/2`.
- **Breaking.** The test helper `Encryptor.Ecto.TenantScope` is
  `Encryptor.Ecto.ScopeSetup`: `scope_tenant "branch_north"` becomes
  `setup_scope "branch_north"` and `put_tenant/1` becomes `put_scope/1`.
  Update the `import`, and the `import_deps` formatter entry keeps working
  unchanged.
- **Breaking.** The type option `tenant:` on `use Encryptor.Ecto.Binary` and
  every type built on it, `Encryptor.Ecto.Map` included, is `scope:`, and its
  default value `:scope` is `:process`: `tenant: :scope` becomes `scope:
  :process`, `tenant: :none` becomes `scope: :none`, and `tenant:
  MyApp.Resolver` becomes `scope: MyApp.Resolver`. A type module that never
  wrote the option needs no edit. The frozen params key `:tenant` an arity-3
  `from:` module receives is `:scope`.
- **Breaking.** The blind index option `scope:` is `derive:`, and its value
  `:tenant` is `:per_scope`: `scope: :tenant` becomes `derive: :per_scope`
  (still the default) and `scope: :global` becomes `derive: :global`. The
  fields of `Encryptor.Ecto.BlindIndex.Declaration` are `:derive` and
  `:derive_declared?` (were `:scope` and `:scope_declared?`),
  `Encryptor.Ecto.BlindIndex.Derivation`'s field and `new!/1` option are
  `:derive` (was `:scope`), its type `scope/0` is `derive/0`, and a
  derivation's selector `{:tenant, selector}` is `{:scope, selector}`. No
  stored index value changes.
- **Breaking.** The migration plan DSL's `tenant_from :branch_id` is
  `scope_from :branch_id` and `tenant :none` is `scope :none`; `mix
  encryptor.ecto.gen.plan` now emits `scope_from :TODO_scope_column`. The
  migrator options `only_tenants:` and `except_tenants:` are `only_scopes:`
  and `except_scopes:`, and the flags `--only-tenant` and `--except-tenant`
  are `--only-scope` and `--except-scope`. The old option and the old flag are
  refused as unknown before any row is read, never ignored.
- **Breaking.** The exception family's `:tenant` field is `:scope`, and every
  message says `scope` where it said `tenant`. The error reasons are renamed:
  `:no_tenant_in_scope` is `:no_scope_in_process`, `{:tenant_profile_vault,
  vault}` is `{:scoped_profile_vault, vault}`, `:field_declared_tenant_none`
  is `:field_declared_scope_none`, `{:invalid, :scope, :not_tenant_or_global}`
  is `{:invalid, :derive, :not_per_scope_or_global}`, and `{:no_row_tenant,
  op}`, `{:null_tenant_column, op}` and `{:unusable_tenant_column, op}` are
  `{:no_row_scope, op}`, `{:null_scope_column, op}` and
  `{:unusable_scope_column, op}`. `Encryptor.Ecto.VaultProfileError`'s
  `:profile` reports `:scoped`. Update any match on the old terms.
- **Breaking.** `Encryptor.Ecto.KeyStore.row/0`'s `:tenant_ref` key is
  `:scope_ref`, the name `encryptor` 0.5.0 gives the same value. The key-store
  table's `tenant_ref` column and its unique index keep their names, and both
  key-store migration generators are unchanged, so an adopter's table needs no
  migration.
- **Breaking.** The migrator's public structures follow the rename:
  `Encryptor.Ecto.Migrator.Plan`'s `tenant/0` type is `scope/0` and a
  rewrite's `:tenant` key is `:scope`; `Encryptor.Ecto.Migrator.Pass`'s fields
  `:tenant`, `:tenant_column`, `:only_tenants` and `:except_tenants` are
  `:scope`, `:scope_column`, `:only_scopes` and `:except_scopes`, and
  `target_header/0`'s `:tenant_ref?` key is `:scope_ref?`;
  `Encryptor.Ecto.Migrator.Keyset.tenant_filter/4` is `scope_filter/4`; and
  the census `:progress` query's `:tenant` placeholder is `:scope`. Rename any
  code that builds or matches them.

### Added

- `Encryptor.Ecto.KeyStore` takes a `:gcp_kms` option carrying `Encryptor.Provider.GcpKms`'s configuration, and with it serves `"gcp_kms_ciphertext"` rows that it previously refused as `{:invalid_key_descriptor, {:unsupported_wrapping_shape, "gcp_kms_ciphertext"}}`; a store configured without the option still refuses them the same way.
- A migration plan field may name `index: :some_index_column` to fold a blind
  index into the rewrite pass: the pass computes the index from the plaintext
  it already loaded, through the same declaration `put_index/3` uses, and
  writes it in the same compare-and-swap update as the ciphertext. Without the
  option the pass writes ciphertext only, as before, and the index remains a
  separate backfill. A failure computing the index is reported against the row
  as `{:blind_index, column, reason}`.
- `Encryptor.Ecto.SuspensionStore`, an `Encryptor.Vault.Suspension.Store` over the host's repo: configured as a vault's `suspension_store: {Encryptor.Ecto.SuspensionStore, repo: MyApp.Repo}`, a suspension written on one node is enforced on every node within one poll interval and survives restarts. Its table comes from the new `mix encryptor.ecto.gen.suspension_store_migration`.
- `Encryptor.Ecto.KeyStore.shred/3` deletes a scope's wrapped keys (`version: :all`) or one retired version (`version: n`) from the store a running vault reads, in one transaction, waits out the vault's cache `max_age` unless given `drain: :skip`, and returns an `Encryptor.Ecto.KeyStore.Shred` record of the versions deleted and when the delete took effect. Each shred emits `[:encryptor_ecto, :shred]`.

### Fixed

- `Encryptor.Ecto.Migrator.verify/2` no longer reports an unmigrated row as
  already in the target state when the plan's `to:` type module declares
  `legacy:`. The migrator now loads its target without the legacy reader, so
  the runbook's plan - whose `to:` is the host's own type module, `legacy:`
  set for the whole window - verifies red until every row is rewritten.
- `Encryptor.Ecto.Migrator.run/2` no longer returns `{:ok, report}` having
  written nothing when the target's vault is not running and the plan's `to:`
  declares `legacy:`. Every legacy row used to be counted `already_target`
  through the target's legacy reader; each is now a recorded failure, and the
  pass returns `{:error, report}`.

## [0.5.0] - 2026-09-13

### Added

- `Encryptor.Ecto.Migrator.run/2` takes `writing_key:`, the name of the
  wrapping key the rows in scope are supposed to claim, which makes a single
  tenant's data-key rotation rewrite the rows a pass without it left alone.

### Changed

- Migrating an in-place declaration edit - a field gaining a `:context` pair,
  or moving between tenant strategies - is documented as two declarations: the
  old declaration is kept as a module of its own and named `from:`, and the
  edited one is `to:`. Naming the same module on both sides no longer
  describes that case, because the source side reads the `from:` type's own
  current declaration and an edited declaration has only one current form. The
  field spec gains no source-side params or context option.

## [0.4.1] - 2026-09-13

### Changed

- The package now requires `encryptor` 0.4.0 (`== 0.4.0`). The 0.4.0 release
  on Hex was published requiring `encryptor` 0.3.0, so it does not deliver
  that release's telemetry - encryptor's ADR-0006 - through this package;
  upgrade to 0.4.1 to consume it. Nothing else changed.

## [0.4.0] - 2026-09-13

### **Breaking**

- **Breaking.** `Encryptor.Ecto.KeyStore` now selects `wrapping_shape` and
  `key_id`, which a table created before this version does not have, and a
  store reading one raises the `Postgrex.Error` naming the missing column
  until it does. Run `mix encryptor.ecto.gen.key_store_shape_migration`, review the
  file it writes, and `mix ecto.migrate` it *before* deploying this version,
  not after. A table created by `mix encryptor.ecto.gen.key_store_migration` at
  this version already has both columns and needs nothing.
- Host code that inserts wrapped-key rows must set `wrapping_shape`:
  `"engine_message"` for a wrapping the root vault produced, or
  `"gcp_kms_ciphertext"` with the `key_id` it was produced under. The column
  has no default once the migration finishes, so a forgotten shape is a write
  that fails rather than a row that lies about itself.

### Added

- `mix encryptor.ecto.gen.key_store_shape_migration` writes the additive
  migration that adds `wrapping_shape` and `key_id` to a wrapped-key table an
  earlier version created, backfilling every existing row as an engine message.
- A wrapped-key row declares which kind of wrapping it holds in its own
  `wrapping_shape` column, and `Encryptor.Ecto.KeyStore` picks the unwrap path
  from it per row, so a store can hold engine messages and GCP KMS ciphertexts
  at once instead of guessing (ADR-0005).
- `Encryptor.Ecto.KeyStore` takes a `:prefix` option and routes every query it
  issues to that Postgres schema, so a wrapped-key table placed outside the
  repo's default search path is reachable. Place the table with
  `mix ecto.migrate --prefix`; the generators write no schema name into the
  migration they produce.

### Changed

- A permanent store misconfiguration - a table that was never migrated, a
  `:repo` that is not a repository, columns that are not the ones this version
  reads - now raises the exception that names it instead of being reported as
  a retryable `{:key_unavailable, selector}`. `key_unavailable` is narrowed to
  the conditions a retry can actually resolve: the repo not started, the pool
  or the server unable to answer, a cancelled query. A caller that rescued
  around a resolution failure to retry it should expect the misconfiguration
  to come through.

### Fixed

- A migration plan whose `from:` is one of this package's own encrypted types
  now reads its rows: the migrator builds that side's params from the type's
  own declaration, under the plan's tenant strategy, instead of handing it the
  identifying map an unknown legacy reader gets, which every such row used to
  raise on and report `:undecryptable`.
- An older wrapped-key version that no longer unwraps no longer blocks writes
  for the whole tenant: `encryption_key/2` unwraps only the newest row, and
  `decryption_keys/2` skips the versions that will not open and answers with
  the ones that will. A tenant whose rows all fail reports exactly what it
  reported before.

## [0.3.0] - 2026-09-12

### Added

- `Encryptor.Ecto.KeyStore` resolves a vault's tenant selectors against a
  wrapped-key table, so per-tenant keys come from the database instead of from
  configuration.
- `mix encryptor.ecto.gen.key_store_migration` writes that table's migration
  into the host's tree, to review and run like any other migration.
- `Encryptor.Ecto.Binary.declared_context/1` returns the encryption-context
  pairs a field declaration composes, names and values.
- `Encryptor.Ecto.Integer`, `Encryptor.Ecto.Float`, `Encryptor.Ecto.Date`,
  `Encryptor.Ecto.Time`, `Encryptor.Ecto.NaiveDateTime` and
  `Encryptor.Ecto.DateTime` encrypt a scalar field through the same vault call
  and the same closed option set as `Encryptor.Ecto.Binary`, casting with
  Ecto's own caster and storing the value's textual form.

### Changed

- A migration pass recognises already-migrated rows from their message
  headers, so a resumed or repeated run over a mostly migrated table spends
  one decrypt per wrapping key per batch instead of one per row it is going
  to skip. A row is only recognised this way once a load has proven the
  target reads that key, so a rewrite whose source differs in vault, key,
  algorithm suite or encryption context still rewrites every row. A
  verification (`mix encryptor.ecto.verify`) still opens every row it counts.
- `blind_index`'s `:slow` option now runs Argon2id over the normalized value
  before the HMAC, under the parameters the vault declares in `:slow_hash`
  and a salt derived per index, per tenant and per deployment - so a
  `slow: true` index finally costs an attacker one Argon2id hash per guess
  rather than one HMAC. A column already written under a `slow: true`
  declaration holds plain-HMAC bytes and is invalidated by this change:
  reindex it the way a `:normalize`, `:bits` or `:version` change is
  reindexed, through the two-column dance in `Encryptor.Ecto.BlindIndex`'s
  rotation notes. A host declaring a slow index also adds
  `{:argon2_elixir, "~> 4.0"}` to its own dependencies; this package still
  depends on no native code.

### Security

- A `slow: true` index against a vault that declares no `:slow_hash` now
  raises `Encryptor.Ecto.BlindIndex.DerivationError` and computes nothing,
  rather than silently writing plain-cost index values into a column an
  operator believes is hardened.

## [0.2.0] - 2026-08-28

### Added

- `Encryptor.Ecto.Binary` declares an encrypted `:binary` field: `use` it with
  a vault, name the module from a schema, and every read and write goes
  through the vault without a call site changing.
- The table and column a field was declared with are bound into every message
  as encryption context, so bytes lifted out of one column fail authentication
  in another rather than decrypting into the wrong place.
- A dump or load with no tenant resolved raises `MissingTenantError` naming
  the table and column, instead of falling back to a default tenant and
  writing a row nobody can recover.
- `Encryptor.Ecto.String` declares an encrypted text field: everything
  `Encryptor.Ecto.Binary` does, with a cast arm that accepts only valid UTF-8,
  so bytes from a mis-decoded payload become an error on the field instead of a
  column that decrypts years later into something no reader can render.
- `Encryptor.Ecto.Map` declares an encrypted map field, serialized through
  `:json` - any module exporting `encode!/1` and `decode!/1`, `Jason` by
  default - and checked at the declaration rather than on the first write.
- A loaded map has string keys - guaranteed by the default serializer, and
  trusted of a host-supplied one - and `%{}` round-trips as `%{}` rather than
  collapsing into `nil`.
- A struct handed to a map field is refused at `cast/2` rather than silently
  round-tripping into a plain map.
- A serializer failure raises `Encryptor.Ecto.SerializationError` naming the
  serializer and the direction, with the serializer's own exception reduced to
  its module: `Jason`'s carries the value it could not encode, and this package
  does not pass that on.
- A field declared `tenant: :none` must name a `:single`-profile vault, and
  pairing one with a `:tenant`-profile vault now raises
  `Encryptor.Ecto.VaultProfileError` naming the field, the vault and the
  profile - instead of surfacing on the first write as whatever the vault's
  key provider happens to refuse first, which names neither.
- `Encryptor.Ecto.Binary`'s documentation states at the option itself what
  `tenant: :none` costs: those ciphertexts are not crypto-shreddable with a
  tenant key.
- `Encryptor.Ecto.Declarations.check_unique!/1` refuses a deploy in which two
  encrypted fields share one declared table and column - fields that can
  silently decrypt each other's bytes - and `list/1` reports what a deploy
  considers encrypted and under what context.
- The `:table` and `:column` pins may be written at the field as well as at
  the `use`, so renaming a physical table or column is a one-line change that
  leaves every stored row readable.
- Encrypted-field failures raise a named exception - `MissingTenantError`,
  `MissingContextError`, `EncryptError`, `DecryptError` or
  `SerializationError` - each carrying the declared table, the declared column,
  the encryption-context key names and the upstream reason, and none of them
  carrying a plaintext, a ciphertext or key material in its message or its
  `Inspect` form.
- `Encryptor.Ecto.Tenant` holds the current tenant for a unit of work, with
  `wrap/2` restoring the previous scope so a pooled process cannot leak one.
- `Encryptor.Ecto.TenantContext` is the one-callback behaviour a host
  implements to resolve the tenant its own way; the default `:scope` strategy
  is an ordinary implementation of it.
- `Encryptor.Ecto.TenantScope.scope_tenant/1` scopes an ExUnit case or a single
  `describe` block to a named tenant, so a host's suite meets fail-closed
  tenancy without either a default tenant or six lines of setup per case.
- `Encryptor.Ecto.Tenant` documents the full list of boundaries a host is
  expected to wrap, rather than naming a few of them in passing.
- `Encryptor.Ecto.BlindIndex.blind_index/3` declares a keyed blind index on an
  encrypted field, inside the schema beside the column it indexes. The
  declaration is the one place an index's normalization and key derivation
  live, so the helper that writes the column and the helper that queries it
  cannot disagree about either.
- `Encryptor.Ecto.BlindIndex.Normalizer` ships the founding set - `:none`,
  `:trim`, `:downcase`, `:email`, `:digits`, and a host `{module, function}`.
  The built-ins are total on every binary, including one that is not valid
  UTF-8; a host normalizer that raises, throws, exits, is not exported, or
  returns a non-binary produces `NormalizationError` naming the table, the
  column and the index, and no value.
- `Encryptor.Ecto.BlindIndex.Declaration` is the read surface a helper
  resolves an index through: `list/1`, `fetch!/3`, `derivation!/1` and
  `normalize!/2`.
- Declaring a blind index on a `tenant: :none` field with no `:scope`, or with
  `scope: :tenant`, is a compile error. `scope: :global` is the only
  possibility there and it still has to be written, because the reviewer
  reading that schema line is the person who needs to know the column is
  cross-tenant correlatable and survives a tenant shred.
- Declaring one on a field this package does not encrypt is a compile error,
  as are an index column that is not a field on the schema, an index column
  that is itself encrypted, and two declarations sharing an index name or a
  `{source, column}` pair.
- `Encryptor.Ecto.BlindIndex.Derivation` derives a blind index's key through
  the vault's `derive/3`: the index tree is a salted subkey under the vault's
  reserved `"encryptor/v1/blind-index"` label, and the table, column, index
  name and version are the info string inside it, so an index key can never be
  an encryption key and two columns holding the same plaintext produce
  unrelated index values.
- Index keys are salted with the vault's per-deployment `:derivation_salt`,
  so two deployments provisioned from the same key material - a restored
  backup, a cloned staging environment - derive unrelated index values, and a
  vault without one refuses to derive rather than deriving under nothing.
- Key material never reaches this package: there is no argument on any
  function in the derivation that a tenant master key could be passed as, and
  every byte comes back from the vault already derived.
- A blind index resolves its tenant through the encrypted field's own
  configured strategy, so a host that replaced the default with a resolver
  module gets the same replacement for its indexes, and a missing tenant
  raises `MissingTenantError` rather than silently matching nothing.
- `Encryptor.Ecto.BlindIndex.DerivationError` reports a derivation that could
  not proceed, naming the table, column, index name and version, and never a
  value.
- `Encryptor.Ecto.BlindIndex.put_index/3` computes a declared index column
  from the cast plaintext: it applies the field's normalizer, derives the
  index key through the vault, and puts the HMAC. A source field that was not
  changed is not recomputed, and a source set to `nil` sets the index to `nil`
  - a `NULL` plaintext beside a non-`NULL` index would leak that a value
  exists (ADR-0003 decision 8).
- `Encryptor.Ecto.BlindIndex.where_eq/3` adds an equality constraint on the
  index column, against a computed value. Equality is the whole surface
  permanently (ADR-0003 decision 9): there is no `where_like`, no `where_gt`,
  no ordering helper, and no operator argument that could be made to generate
  one.
- `Encryptor.Ecto.BlindIndex.where_eq_candidates/3` is the same constraint
  under the weaker contract a truncated index answers under. `where_eq/3`
  refuses a truncated index by name, so a call site that has to filter the
  rows after decrypting them cannot forget that it does.
- `Encryptor.Ecto.BlindIndex.compute/3` returns the index value itself, for a
  host building its own query. It is a directly usable search token, and is on
  the never-logged list beside plaintext and key material.
- Each of the three read helpers has a four-argument form naming the index
  column, for a field carrying more than one index - ADR-0003 decision 7's
  rotation window, where both versions are declared and the source field names
  neither, and decision 3d's per-tenant and `scope: :global` pair. The
  three-argument form refuses an ambiguous field rather than choosing a key
  for the caller.
- `use Encryptor.Ecto.Migration, repo: MyApp.Repo` declares a migration plan:
  `rewrite` per schema, `tenant_from/1` or `tenant/1` for how the tenant is
  resolved, and `field/2` naming the `from:` and `to:` type modules of each
  column. The module compiles to an `Encryptor.Ecto.Migrator.Plan` struct,
  handed over by a generated `__plan__/0`.
- A plan that would fail on row one fails at `mix compile`: every field and
  `into:` column is checked against the schema, `tenant_from` against its
  columns, every `from:` module against the shapes
  `Encryptor.Ecto.Migrator.Source` can read, and every `to:` module against
  the load *and* dump pair it has to answer. Each refusal is a `CompileError`
  naming the schema and field, at the line the plan declared it.
- `Encryptor.Ecto.Migrator.Source` is the behaviour a migration plan's `from:`
  names: one `load/2` callback that reads a column's pre-migration value and
  returns `{:ok, plaintext}` or `{:error, reason}` rather than raising.
- `Encryptor.Ecto.Migrator.Source.EctoType` adapts any module that can already
  read those bytes - a plain `Ecto.Type` with `load/1`, which is every
  `cloak_ecto` type module and every hand-rolled one, or an
  `Ecto.ParameterizedType` with `load/3` - so migrating off a prior encryption
  scheme needs no dependency on the library being left behind.
- A failed legacy read is data rather than an exception: an `:error` return and
  a raise from the adapted module both become `{:error, reason}`, scoped to the
  one row, so the migrator can classify the row instead of losing the pass.
- A zero-arity function returned by a source is invoked once and its result is
  the plaintext, so a legacy type that defers its decrypt migrates the value
  rather than the closure.
- `Encryptor.Ecto.Migrator.Source.Plaintext` reads a column that was never
  encrypted, for the backfill leg of adopting encryption on one.
- A `from:` module that can read nothing fails at `mix compile` with an error
  naming the field, rather than on the first row of a live pass.
- `Encryptor.Ecto.Migrator.run/2` rewrites the ciphertext columns a plan names,
  against live traffic: every row is probed before it is rewritten, so running
  the pass twice, resuming it from the wrong cursor or interrupting it midway
  all converge on the same end state.
- Writes are compare-and-swap against the exact bytes the migrator read, so a
  row the application wrote in the meantime is counted as concurrently
  migrated rather than clobbered with a re-encryption of stale plaintext.
- Rows are visited in primary-key order with keyset pagination, one batch per
  transaction, with the batch's cursor and counts recorded in the same
  transaction. Single-column integer and binary primary keys are supported;
  a composite or otherwise unordered key is refused with a message naming the
  schema rather than paged over under a guess.
- The checkpoint key carries the schema prefix, so a host looping `run/2` over
  its prefixes gets one cursor per prefix instead of the second prefix
  resuming at the first's and skipping every row below it.
- `mode:` is required and has no default: `:dry_run` rehearses every read,
  probe, decrypt and encrypt and discards the write, `:write` performs it.
- A missing checkpoint table is refused with a message naming the generator -
  this package issues no DDL - and `checkpoint: :none` runs the documented
  degraded mode with no checkpoint at all.
- Failures are loud and the default is to stop: an unreadable row halts the
  pass, rolls back its batch, and reports the primary key, the schema, the
  field and a reason that carries no plaintext, ciphertext or key material.
  `on_error: :continue` records it and finishes, and still exits non-zero.
- `Encryptor.Ecto.Migrator.verify/2` is the read-only half of a migration: the
  same plan, the same classification, no writes, and a non-zero arm for any
  row that is not already in the target state. It is the acceptance test at
  the end of a rotation, the drift check a host runs on a schedule, and the
  signal that the mixed window has closed and `legacy:` can be dropped.
- `sample:` verifies a random draw of rows per field rather than the whole
  scope, for the scheduled check. The draw is random rather than the first
  rows in key order, because key order is the order a pass writes in and a
  prefix of it is the region a partial pass has already migrated.
- `Encryptor.Ecto.Migrator.Report.verified?/1` is that stricter arm as a
  function: every row `:already_target` or `:null`, and no failures. It counts
  a class it has never heard of against a verification, so a class added later
  cannot arrive as a green report.
- `Encryptor.Ecto.Migrator.Census` renders the SQL an operator or a DBA runs
  with no application and no key material: a format census over a byte prefix
  wide enough to separate two formats whose first byte collides, rotation
  progress for one tenant, and a before/after count showing nothing became
  `NULL` or empty.
- `legacy:` opens the migration window: name the type module the column was
  read with before, and a row the migration has not reached yet still loads,
  through that module, while every write goes out in the new format. The
  primary load is always attempted first, and the fallback hangs off the
  vault's refusal of the stored bytes alone - a missing tenant or a missing
  required context key raises, because answering a host misconfiguration with
  a successful legacy read turns a configuration bug into a silent year of
  un-migrated rows.
- A load that falls through emits `[:encryptor_ecto, :legacy_load]`, counting
  one, with the table and the column and nothing else. The window is
  per-field, so the pair is what tells a host which of its twelve encrypted
  columns still has a legacy reader open. The counter is a convenience and not
  a proof: it is evidence about traffic rather than about rows, and
  `Encryptor.Ecto.Migrator.verify/2` stays the signal a host drops `legacy:`
  on.
- When both loads fail, the exception raised is the primary
  `Encryptor.Ecto.DecryptError`. The legacy attempt's reason travels in the
  non-contractual `:engine` field, reduced to tags and module names, so a
  legacy reader that prints the bytes it choked on cannot put them into the
  failure a host sees.
- A migration plan field may declare `source_authenticated: false`, which
  acknowledges that its legacy cipher has no authentication tag: a wrong key
  or a corrupt row decrypts to something rather than failing, so a successful
  load is not evidence. Its rows are then counted `:migratable_unverified`
  rather than `:migratable`, in a dry run, a write and a verification alike,
  so no report claims a verification that never happened.
- `validate:` takes a host-supplied `(term() -> boolean())` applied to the
  loaded plaintext before it is re-encrypted - a card number is sixteen
  digits, a serialized map parses, a kept legacy hash column recomputes. A row
  it rejects is `:undecryptable` and is not written. There is no built-in
  generic validator: a printable?/UTF-8? check would be reassurance rather
  than a control, and only the host knows what its own values look like.
- `Encryptor.Ecto.Migrator.Report.classes/0` gains `:migratable_unverified`,
  which counts against `verified?/1` like every class but `:null` and
  `:already_target`.
- `mix encryptor.ecto.migrate PLAN --mode dry-run|write` runs a migration plan
  through `Encryptor.Ecto.Migrator.run/2`. `--mode` is required and has no
  default; `--batch-size`, `--resume`/`--no-resume`, `--prefix`,
  `--no-checkpoint`, `--only Schema:field`, `--only-tenant`,
  `--except-tenant` and `--on-error halt|continue` each map onto one option of
  `run/2` and add no capability the library function lacks.
- `mix encryptor.ecto.verify PLAN [--sample N|all] [--prefix PREFIX]` runs the
  read-only pass. Those two flags and no others: a migrate flag passed here
  refuses and names the verb it belongs to, rather than being silently
  ignored by a `verify/2` that has no such option.
- `mix encryptor.ecto.gen.migration` writes the checkpoint table's migration
  into the host's tree - `--table` renames it, `--migrations-path` places it.
  It issues no DDL and never overwrites an existing migration for the table;
  the host reviews the file, commits it, and runs it with its own
  `mix ecto.migrate`.
- The tasks carry the flag tables and the exit codes in their `@moduledoc`s,
  which are the reference half of the documentation set. Exit codes: `0` the
  pass completed with no failures, `1` the pass ran and found something (a dry
  run that finds `:undecryptable` rows included), `2` a usage error, a plan
  that will not compile, or a run that could not start.
- `mix encryptor.ecto.gen.plan` writes a migration plan skeleton into the
  host's tree. It loads the host's application, reads every Ecto schema in it,
  and emits one `rewrite` block per schema with one `field` line per field
  whose type is a module rather than a built-in Ecto type. `--repo` is read
  from the app's `:ecto_repos` when that names exactly one; `--app`,
  `--module` and `--output` cover the rest, and the generator never overwrites
  a plan that already exists.
- The generated file **does not compile**, on purpose (ADR-0004 decision 7),
  and carries a comment explaining why so that whoever runs `mix compile` next
  does not read it as a bug. Three facts are left visibly unanswered because a
  generator cannot know them: every block emits `tenant_from
  :TODO_tenant_column`, which the plan DSL rejects at compile time - guessing
  the tenant column re-encrypts every row under one tenant's key, and a
  skeleton that compiled would be a skeleton somebody ran; every field's `to:`
  is a comment rather than a value, since a half-guessed target type produces
  a diff that looks reviewed; and the field list over-reports, because per
  ADR-0004 decision 1 the generator tests for no other library's marker
  function, so a custom type that encrypts nothing is listed too. A false
  positive a human deletes beats a field nobody noticed.
- This is the one member of the task family with no release equivalent
  (ADR-0004 Q6): reading `__schema__(:type, field)` needs the host's schema
  modules loaded, which a Mix task has and a release command does not. It
  writes source into a working tree, which is not a thing a release does.

### Changed

- **`:bits` is applied.** A blind index declared `bits: 64`, `128` or `192`
  now stores that many bits - the leading 8, 16 or 24 bytes of the
  `HMAC-SHA256` - instead of the full 32 bytes it stored while ADR-0003
  decision 6's option half was carried unapplied. `bits: 256` remains the
  default and is unchanged. This is a behaviour change for any declaration
  already carrying a narrower width; no host has stored a blind index value
  yet, so nothing needs reindexing.
- `Encryptor.Ecto.BlindIndex.Value.byte_width/1` reports a declaration's
  stored width in bytes, which is what a host sizes its index column against.
- ADR-0004 gains a dated proposed amendment answering Q2 on the operator's
  ruling: silence about `source_authenticated:` is allowed only where
  authentication is provable from the `from:` type, and every other `from:`
  must declare it explicitly. Decision 3d's worked example changes with it.
  The compile-time enforcement is a later bead's; only the record's text lands
  here.
- `mode: :write` is refused, before a row is read, for a field that declares
  `source_authenticated: false` without a `validate:`. `mode: :dry_run` and
  `verify/2` still run it, which is how such a field is inspected first.
- A plan field whose `from:` type is not one of this package's own
  vault-backed types must now declare `source_authenticated:` explicitly, and
  fails at `mix compile` naming the schema and field if it does not. Silence
  is allowed only where authentication is provable - the context-change case,
  where `from:` names a type this package wrote the bytes with. Everywhere
  else `from:` is the host's own legacy reader, and this package cannot tell
  an AEAD cipher from a stream cipher by looking, so it asks where the
  question is cheap. Upgrading hosts declare `source_authenticated: true` per
  legacy field: the reviewable assertion that someone checked.

### Fixed

- `Encryptor.Ecto.String` and `Encryptor.Ecto.Map` fields now carry the marker
  that identifies an encrypted field, so `Encryptor.Ecto.Declarations` sees
  them. Its uniqueness check previously covered only `Encryptor.Ecto.Binary`
  fields, which meant a text or map field sharing a declared `{table, column}`
  pair with another field passed a check whose whole purpose is to deny that
  pairing - the two are mutually substitutable, since both ride the declared
  pair as AAD through the same code.

### Notes

- **Both sides raise on a missing tenant, `where_eq/3` included.** A query
  *built* outside tenant scope raises where it is built rather than executing
  and matching nothing, which is the failure ADR-0003 decision 5 calls the
  worst this feature can have, because it looks exactly like "the record does
  not exist".
- A write-side computation asks the field's tenant strategy with `:dump` and a
  read-side computation asks with `:load`, matching what the encrypted field
  itself would be doing at the same moment.
- `:bits` and `:slow` are carried rather than applied *by these helpers*:
  `where_eq/3`'s refusal reads the declared width and no helper computes with
  it. `:bits` is applied one layer down, in
  `Encryptor.Ecto.BlindIndex.Value` - see this release's `ece-6a6` entry, which
  landed after this one and supersedes its original claim that a declaration
  written with `bits: 64` stores a full-width value. `:slow` remains carried
  and unapplied.
- A tenant *key* rotation is not ADR-0003 decision 7's rotation. Only the
  current encryption key is consulted upstream, so rotating a tenant's key
  changes every index key under it without any declaration changing, and
  values stored under the superseded key stop being derivable - `where_eq/3`
  then matches nothing and raises nothing. The record does not describe that
  case and this package invents no behaviour for it: a host rotating a tenant
  key must reindex that tenant's index columns.
- **The output is truncated, never the key.** The index key stays the full 32
  bytes the derivation produces, and `:bits` never reaches the HKDF `info`
  string - so a width change stores different bytes under the *same* key. A
  shortened HMAC key would be a weakened HMAC; decision 6 asks for a collision
  knob on the stored value, and collisions are a property of the value's
  width.
- **The leading bytes are kept.** RFC 2104 section 5 defines HMAC truncation
  as "the leftmost t bits" and NIST SP 800-107 section 5.3.1 says the same for
  any approved hash output. Either end is equally sound here, so this is a
  convention rather than a security choice - but it is a constant a host's
  stored bytes depend on forever, so it is written down at
  `Encryptor.Ecto.BlindIndex.Value` rather than left to the reader of a
  `binary_part/3`.
- **Truncation happens in one place**, inside the single function every
  surface computes through, so `put_index/3` and `where_eq_candidates/3`
  cannot store and pin different widths. That is ADR-0003 decision 5's promise
  applied to decision 6, and it is why `:bits` is read at no call site.
- A `:bits` change invalidates the column exactly as a normalizer change does
  (decision 7): the stored value changes even though the key does not, so the
  two-column dance is the migration.
- **`:slow` is still carried rather than applied.** ADR-0003 decision 6 puts
  Argon2id's parameters in "the vault's configuration rather than this
  package's", and the vault exposes no Argon2id surface to read them from.
  Choosing a parameter set here would be this package making a cryptographic
  decision inline, which this repository's conventions call a defect even when
  the choice is a good one. A declaration written with `slow: true` is
  accepted, checked and carried, and does nothing.
