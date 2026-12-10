defmodule Encryptor.Ecto.KeyStore do
  @moduledoc """
  The store-backed key provider: a wrapped-key table in, key descriptors out.

  `encryptor`'s ADR-0002 decision 5 puts the Ecto-backed provider in *this*
  package because it owns a schema, a migration and a repo, and its ADR-0003
  decision 9 says the vault package defines no storage at all: the vault owns
  the six fields of `Encryptor.Envelope.WrappedKey` and nothing about where
  they live. This module is the other half - the table, the query, and the
  `Encryptor.Provider` implementation that turns rows into the descriptors a
  scoped vault builds keyrings from.

  ## Configuring it

      defmodule MyApp.ScopedVault do
        use Encryptor.Vault, otp_app: :my_app, context_profile: :scoped

        def init(config) do
          # `root_subkey/2` takes the 32 root-key *bytes*, not a vault module.
          # Expand them once and hand the same value to both keys, so the
          # provider looks for a row under the reference the vault writes.
          subkey = Encryptor.Envelope.root_subkey(root_key(), "scope-ref")

          {:ok,
           Keyword.merge(config,
             provider:
               {Encryptor.Ecto.KeyStore,
                repo: MyApp.Repo,
                root_vault: MyApp.RootVault,
                reference_subkey: subkey},
             reference_subkey: subkey
           )}
        end

        # The pinned reference root, wherever this host keeps key material -
        # the same bytes `MyApp.RootVault` is configured with.
        defp root_key do
          :my_app
          |> Application.fetch_env!(:root_key_base64)
          |> Base.decode64!()
        end
      end

  | Option | | |
  |---|---|---|
  | `:repo` | required | The `Ecto.Repo` the wrapped-key table lives in |
  | `:root_vault` | required unless `:gcp_kms` is set | The vault the `"engine_message"` wrappings were produced by. `Static` provider, `cache: false` |
  | `:reference_subkey` | required | 32 bytes: the pinned reference root expanded under `"scope-ref"` |
  | `:table` | `"encryptor_wrapped_keys"` | The table to read |
  | `:prefix` | `nil` | The schema prefix the table lives in; the repo's default when absent |
  | `:gcp_kms` | `nil` | `Encryptor.Provider.GcpKms`'s options, for a table holding `"gcp_kms_ciphertext"` rows. Absent, such a row is refused |

  ### `:prefix` is a placement decision, and it is singular

  A host that puts the wrapped-key table in a non-default Postgres schema
  names that schema here, and every query this module issues carries it. It
  is singular for the same reason `Encryptor.Ecto.Migrator`'s is: a prefix is
  a deployment-time placement decision rather than a fact about the table, so
  a host running several schemas configures one provider per schema rather
  than asking this module to enumerate them. Nothing here reads a database
  catalog to discover one.

  The generators write no prefix into their migration source, deliberately.
  `mix ecto.migrate --prefix` is Ecto's own way to place a migration, it
  applies to the table and both indexes together, and baking the schema name
  into a file the host commits would freeze a placement decision into source
  that outlives it.

  ### `:reference_subkey` is required, and it is not an extra

  A row is found by `scope_ref`, never by the selector: the selector is the
  host's scope identifier and putting it in a column would publish it beside
  every ciphertext, which is the whole reason `Encryptor.Envelope.scope_ref/2`
  is a keyed derivation rather than a hash. So resolving a selector to a row
  *is* that derivation, and the subkey it derives under has to be in provider
  state. It must be the same value the vault itself is configured with, or the
  provider will look for a row under one reference while the vault writes a
  header claiming another.

  ### `:gcp_kms` is the GCP branch's client, and the store keeps the read

  A table can hold rows wrapped by `Encryptor.Provider.GcpKms` beside rows
  wrapped by the root vault (ADR-0005 decision 5), and a GCP row needs a
  configured KMS client to unwrap. `:gcp_kms` is that client's configuration:
  the keyword list `Encryptor.Provider.GcpKms` documents, less the two options
  this store supplies itself.

      provider:
        {Encryptor.Ecto.KeyStore,
         repo: MyApp.Repo,
         root_vault: MyApp.RootVault,
         reference_subkey: subkey,
         gcp_kms: [
           project: "myapp-prod",
           location: "us-east1",
           key_ring: "encryptor-scope-keys",
           http_client: MyApp.KmsHttp,
           goth: MyApp.Goth
         ]}

  `:reference_subkey` is this store's own, so the two cannot disagree about
  which row a selector names. `:store` is supplied per row: a GCP row is
  unwrapped by handing `Encryptor.Provider.GcpKms.decryption_keys/2` a store
  that answers that one row, so the per-row dispatch and the "one bad row"
  rule below hold for GCP rows exactly as they do for engine messages. Naming
  either inside `:gcp_kms` is refused at start rather than silently
  overridden. The options are checked through `Encryptor.Provider.GcpKms`'s
  own `c:Encryptor.Provider.init/1` at start, so a misconfigured client fails
  the vault's boot rather than its first GCP read. The decision is this
  package's ADR-0005, "Amendment A (2026-09-24)".

  ### `:gcp_kms` can name the provider's unwrap cache

  From `encryptor` 0.10.0 (its ADR-0012), `Encryptor.Provider.GcpKms` takes
  an `:unwrap_cache` option naming a bounded, per-node cache of unwrapped
  scope keys, `Encryptor.Provider.GcpKms.UnwrapCache`, a process the host
  starts ahead of the vault. It is the provider's own option, so it goes
  inside `:gcp_kms` and this store passes it on with the rest:

      gcp_kms: [
        project: "myapp-prod",
        location: "us-east1",
        key_ring: "encryptor-scope-keys",
        http_client: MyApp.KmsHttp,
        goth: MyApp.Goth,
        unwrap_cache: [name: MyApp.UnwrapCache]
      ]

  A malformed one is refused at start in the provider's own term, as the
  rest of `:gcp_kms` is. With it set, a second read of one scope key version
  inside the cache's `max_age` makes no `Decrypt`; the table is still read
  on every call, and the cache is consulted only for a row the table just
  answered, so a deleted row is never served from it. Without it, nothing
  here changes. Starting the process, its two bounds, what a key's residency
  in node memory means and the crash-dump obligation a host takes on with it
  are that module's documentation; the how-to guide "How to keep scope keys
  in Google Cloud KMS through the key store" shows the supervision tree.

  ### `:root_vault` is required only when `:gcp_kms` is absent

  The root vault unwraps `"engine_message"` rows and nothing else. A table
  that holds only `"gcp_kms_ciphertext"` rows has no use for one, so a store
  configured with `:gcp_kms` starts without it. A store configured with
  neither is refused at start as `{:missing_config, [:provider,
  :root_vault]}`: it could serve no row at all.

  Without a root vault, an `"engine_message"` row is answered rather than
  crashed on, as `{:invalid_key_descriptor, {:no_root_vault,
  "engine_message"}}`, and the "one bad row" rule below keeps that answer to
  the one row. The decision is this package's ADR-0005, "Amendment B
  (2026-09-29)".

  ## What it does, and the three things it will not do

  `c:Encryptor.Provider.decryption_keys/2` reads every row for the selector's
  `scope_ref`, newest version first, and unwraps each under the root vault.
  `c:Encryptor.Provider.encryption_key/2` reads the same rows in the same
  single query and unwraps the newest one, which is the provider contract's
  "the encryption key is the current one" stated as one query rather than two.

  ### One bad row is not the whole store

  The two callbacks share the query and part company on what a row that will
  not unwrap means to each of them, because it does not mean the same thing.

  `c:Encryptor.Provider.encryption_key/2` unwraps the newest row and no
  other. A wrapping four rotations old that no longer opens - a root rotation
  the rewrap pass has not finished, a row somebody edited, a shape this build
  cannot serve - says nothing about whether this scope can be written to,
  and blocking every write for the scope on it would turn one stale row into
  an outage. The newest row is the one a write is going to be encrypted
  under, so it is the only one a write's answer may depend on.

  `c:Encryptor.Provider.decryption_keys/2` skips the rows that do not unwrap
  and answers with the ones that do, newest first. The list is a candidate
  list: a version missing from it is a version the vault cannot decrypt
  under, and that is already true of a row that will not unwrap. Halting on
  the first failure instead would make *every* stored value for the scope
  unreadable to protect the subset written under the one bad version, which
  is the outage again, in the other direction.

  When no row unwraps there is nothing to answer with, and the failure of the
  newest row is returned - the same term, for the same row, that a store
  holding only that row has always returned. So the arms below are unchanged
  for a scope whose rows are all bad, and a partially-broken scope now
  keeps the half that works.

  A consequence worth naming: during a partial root rotation
  `c:Encryptor.Provider.encryption_key/2` can fail while
  `c:Encryptor.Provider.decryption_keys/2` succeeds with the older versions.
  That is the honest report - reads work, and a write must not go under a
  key this store cannot vouch for - and it is why the encryption key is not
  described here as "the head of the decryption list" any more.

  It **mints nothing**. `c:Encryptor.Provider.init/1` resolves configuration
  and touches no database; neither callback writes. Key creation is
  `Encryptor.Envelope.provision/3` and re-wrap is `Encryptor.Envelope.rewrap/2`,
  verbs that operate on a key, which ADR-0002 decision 9 keeps out of this
  package's task list. Crypto-shred is the one write this module performs,
  and only when the host calls `shred/3`: never from a callback, never on a
  schedule (ADR-0007 decision 3). Resolution is a lookup, and the provider
  contract requires exactly that: a provider that minted material on the
  first encrypt after a deploy would fail `Encryptor.Provider.Conformance`'s
  stability property, and rightly.

  It **issues no DDL**. The table arrives as generated migration source the
  host reads, commits and runs - `mix encryptor.ecto.gen.key_store_migration`,
  the same arrangement ADR-0002 decision 9 already makes for the migrator's
  checkpoint table.

  It **adds no cache**. It reads the table on every call, so a row the table
  no longer answers is answered `{:unknown_key, selector}` at once. The
  scoped vault's materials cache does not stand in for one: it sits in front
  of the CMM, not in front of this provider, so it never collapses a call
  here (`Encryptor.Provider`, "A provider may not add a second unbounded
  cache"). The one cache on this path is `Encryptor.Provider.GcpKms`'s unwrap
  cache, which a host turns on inside `:gcp_kms` ("`:gcp_kms` can name the
  provider's unwrap cache" above). It saves a GCP row's `Decrypt` and never
  the table read; nothing caches an engine-message row's unwrap.

  ## The table

  | Column | |
  |---|---|
  | `id` | the surrogate primary key `Ecto.Migration.create/2` adds by default. This module never selects it |
  | `scope_ref` | `Encryptor.Envelope.scope_ref/2` of the host's selector. The lookup key, which `rows/3` selects as `:scope_ref`. A table generated before 0.8.0 names this column `tenant_ref` and holds rows this version does not read (ADR-0006 Amendment A) |
  | `version` | the key version. Ordering is the store's job, per ADR-0002 decision 4 |
  | `namespace`, `name` | what the encrypted data key matches on, byte for byte |
  | `bits` | `256` on this path |
  | `wrapped` | the wrapping, whose kind the next column names |
  | `wrapping_shape` | which kind of wrapping `wrapped` holds: `"engine_message"` or `"gcp_kms_ciphertext"` |
  | `key_id` | `NULL` for an engine message; the `CryptoKey` id a GCP ciphertext was produced under |
  | `inserted_at`, `updated_at` | nullable `:utc_datetime` timestamps the generator emits. This module neither writes nor reads them |

  The generated DDL is those eleven columns and nothing else - see the
  migration the `mix encryptor.ecto.gen.key_store_migration` task writes. The
  timestamps are nullable and carry no default because this package writes no
  rows: a host that inserts them gets them, and one that does not gets `NULL`
  rather than a `NOT NULL` violation on its own insert.

  `wrapping_shape` and `key_id` are ADR-0005's, and they are the reason a
  reader never guesses.
  Both wrapping kinds are opaque binaries, so a reader that picks the wrong
  unwrap path gets a failure indistinguishable from a wrong key - one `varchar`
  per row removes the guess. The vocabulary is closed at those two values here,
  by that record, rather than by a database enum: this module queries the table
  schemalessly and names no adapter, so a third value is an amendment to the
  record and a clause in this module, not a migration on every adopter.

  Two unique indexes carry properties nothing at runtime can:

    * `{scope_ref, version}` closes the race ADR-0003 leaves to this package -
      "calling `provision/3` twice concurrently for one scope can produce two
      rows claiming the same version; the transaction that closes that race is
      `encryptor_ecto`'s". A second row claiming a live version is a candidate
      list with two entries for one version, and the loser of the race is the
      one no message was ever written under.
    * `{namespace, name}` is the name contract made mechanical. A name is bound
      to its bytes forever, and two rows sharing one is the failure the
      contract exists to prevent - caught by the database rather than years
      later as an undecryptable row.

  A shred is a `DELETE` of the row, which is honest: the wrapping is the only
  copy of the key, so destroying it destroys the key. Nothing here soft-deletes,
  because a soft-deleted wrapping is still a wrapping. `shred/3` is that delete
  for `encryptor`'s enc-ADR-0005 P3 and P4, with the cache-drain wait and a
  returned `Encryptor.Ecto.KeyStore.Shred` record.

  ## The failure vocabulary

  Where either callback answers at all, it answers in
  `t:Encryptor.Provider.reason/0` and nothing else. The conditions that are
  not answers - a store configured wrong - raise instead, and "The failure
  that is not in the vocabulary" below is that case.

    * `{:unknown_key, selector}` - no row for this selector's `scope_ref`. A
      settled negative answer, and the same answer for a selector a scoped
      store cannot have a reference for at all (`:default`, `""`).
    * `{:key_unavailable, selector}` - the store could not be asked, *and
      asking again later could work*. The repo is not started, the connection
      pool is exhausted, the server is shutting down or refusing connections,
      the query was cancelled. This is the one a caller retries, and telling
      it apart from the row genuinely being absent is why the provider
      contract carves both out of the decrypt path's collapse to
      `:decrypt_failed`.
    * `{:invalid_key_descriptor, :unwrap_failed}` - a row was found and did not
      unwrap under the root vault. During a root rotation that is the expected
      answer for a wrapping the rewrap pass has not reached yet. The
      underlying `Encryptor.Error` is deliberately not carried out of here: a
      provider's return travels into the vault's error struct, and a wrapped
      key's failure detail is the last place a value should be allowed to ride
      along.
    * `{:invalid_key_descriptor, {:unknown_wrapping_shape, value}}` - the row's
      `wrapping_shape` is not one of the two ADR-0005 decision 1 publishes.
      This one *does* carry the stored value out, and it is the only thing here
      that does: a shape is not a failure detail but one of a closed set of
      literals a record publishes, and an operator debugging a stray row needs
      to know which literal it was.
    * `{:invalid_key_descriptor, :missing_key_id}` - a `"gcp_kms_ciphertext"`
      row whose `key_id` is `NULL`. The requirement is a read-side rule rather
      than a `NOT NULL` because it is conditional on another column's value,
      and a conditional constraint is not portable DDL.
    * `{:invalid_key_descriptor, :unexpected_key_id}` - an `"engine_message"`
      row carrying a `key_id`. An engine message names its own keyring material
      inside the message, so a key id beside one means the row was written by
      something that did not know which shape it was writing.
    * `{:invalid_key_descriptor, {:unsupported_wrapping_shape,
      "gcp_kms_ciphertext"}}` - a well-formed GCP row in a store configured
      without `:gcp_kms`. The branch has no client to unwrap with, so it
      answers rather than crashes. A store with no GCP-shaped rows never
      reaches it.
    * `{:invalid_key_descriptor, {:no_root_vault, "engine_message"}}` - a
      well-formed engine-message row in a store configured with `:gcp_kms`
      and without `:root_vault`. There is no vault to unwrap it under, so it
      answers rather than crashes. A store with no engine-message rows never
      reaches it, and the `key_id` rule above runs first.

  None of those six widens `t:Encryptor.Provider.reason/0`: they are new terms
  inside `{:invalid_key_descriptor, term()}`, which is open by construction.

  A GCP row in a store configured *with* `:gcp_kms` answers whatever
  `Encryptor.Provider.GcpKms` answers for that row, unrelabelled. A `Decrypt`
  that Cloud KMS refuses with HTTP 400 or 404 - the row's `scope_ref`,
  `version` or `namespace` no longer matching the data its wrapping was bound
  to, a key version destroyed or disabled, a key that is not there - is
  `{:invalid_key_descriptor, {:kms_refused, status}}`, which a retry does not
  change. An IAM denial (403), a throttle, a server error, or the service
  unreachable is `{:key_unavailable, selector}`, the term a caller retries.
  A stored row it would never have written is
  `{:invalid_key_descriptor, :invalid_row}`.

  ## The failure that is not in the vocabulary

  A store that was configured wrong does not answer at all: the exception
  raises out of the callback, unchanged.

  `t:Encryptor.Provider.reason/0` is a closed vocabulary and this package does
  not get to widen it, so there is no term here for "the table was never
  migrated", "`:repo` is not a repo" or "the columns are not the ones this
  version reads". Reporting those as `{:key_unavailable, selector}` - which is
  what a bare `rescue` did - is worse than having no term: it tells an
  operator to wait for a transient condition to clear, and it never clears. A
  host that forgot the migration would get `key_unavailable` for that scope
  forever, and the `Postgrex.Error` naming the missing table would be dropped
  on the floor.

  So the rescue is narrowed to the conditions a retry can actually resolve,
  and everything else keeps its own exception - `Postgrex.Error` with
  `undefined_table` or `undefined_column`, `UndefinedFunctionError` for a
  `:repo` that is not one. Those are deploy-time mistakes, they are permanent
  until somebody changes something, and a loud crash naming the real cause is
  the report they deserve. Nothing about this is a reason a caller matches on;
  it is the absence of one.

  Records: `encryptor` ADR-0002 decisions 4, 5 and 6; ADR-0003 decisions 1, 3,
  4 and 9; ADR-0005 decisions 8 and 9; this package's ADR-0002 decision 9,
  ADR-0005 and ADR-0007.
  """

  @behaviour Encryptor.Provider

  import Ecto.Query, only: [from: 2]

  alias Encryptor.Ecto.KeyStore.Shred
  alias Encryptor.Ecto.SuspensionStore
  alias Encryptor.Envelope
  alias Encryptor.Envelope.WrappedKey
  alias Encryptor.Key.Aes
  alias Encryptor.Provider
  alias Encryptor.Provider.GcpKms
  alias Encryptor.Vault

  @default_table "encryptor_wrapped_keys"
  @reference_subkey_bytes 32
  @table_name ~r/\A[a-z_][a-z0-9_]*\z/

  @typedoc """
  What `c:Encryptor.Provider.init/1` freezes for the life of the vault.

  Everything in it is constant and none of it is a connection: the repo is a
  module name, and the pool behind it is the repo's own business.
  """
  @type state :: %{
          repo: module(),
          root_vault: module() | nil,
          reference_subkey: binary(),
          table: String.t(),
          prefix: String.t() | nil,
          gcp_kms: keyword() | nil
        }

  @typedoc "One row of the wrapped-key table, as selected by `rows/3`."
  @type row :: %{
          scope_ref: String.t(),
          version: pos_integer(),
          namespace: String.t(),
          name: String.t(),
          bits: 256,
          wrapped: binary(),
          wrapping_shape: String.t(),
          key_id: String.t() | nil
        }

  @typedoc """
  The closed vocabulary of ADR-0005 decision 1, as the read side branches on it.

  The stored column is a string; this is what the string is translated into
  before anything dispatches on it, and the translation is where a value the
  record does not publish stops being a row.
  """
  @type wrapping_shape :: :engine_message | :gcp_kms_ciphertext

  @doc """
  The table name a host gets unless it names another.

      iex> Encryptor.Ecto.KeyStore.default_table()
      "encryptor_wrapped_keys"
  """
  @spec default_table() :: String.t()
  def default_table, do: @default_table

  @doc """
  Resolves the provider's options into state. Opens no connection.

  A missing or malformed option is refused here, at vault start, in the same
  terms `Encryptor.Vault.Config` uses for the same values - which is the point
  of refusing at start rather than on the first encrypted write.
  """
  @impl Provider
  @spec init(keyword()) :: {:ok, state()} | {:error, term()}
  def init(opts) when is_list(opts) do
    with {:ok, repo} <- module_option(opts, :repo),
         {:ok, root_vault} <- root_vault(opts),
         {:ok, subkey} <- reference_subkey(opts),
         {:ok, table} <- table(opts),
         {:ok, prefix} <- prefix(opts),
         {:ok, gcp_kms} <- gcp_kms(opts, subkey) do
      {:ok,
       %{
         repo: repo,
         root_vault: root_vault,
         reference_subkey: subkey,
         table: table,
         prefix: prefix,
         gcp_kms: gcp_kms
       }}
    end
  end

  @doc """
  The newest live version for this selector.

  The same single query `c:Encryptor.Provider.decryption_keys/2` runs, so the
  two cannot disagree about which version is current - but only the newest
  row is unwrapped. An older wrapping that no longer opens is not a reason a
  scope cannot be written to, and the moduledoc's "one bad row is not the
  whole store" says why at length.
  """
  @impl Provider
  @spec encryption_key(state(), Provider.selector()) ::
          {:ok, Aes.t()} | {:error, Provider.reason()}
  def encryption_key(state, selector) do
    with {:ok, ref} <- scope_ref(state, selector),
         {:ok, [newest | _older]} <- rows(state, ref, selector) do
      descriptor(state, newest, selector)
    else
      {:ok, []} -> {:error, {:unknown_key, selector}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Every live version for this selector, newest first.

  Dropping a row from the table is what removes an entry from this list, and
  that is the crypto-shred mechanism rather than a cleanup. A row that will
  not unwrap is skipped rather than fatal, for the reasons the moduledoc's
  "one bad row is not the whole store" gives; the error arrives only when no
  row unwrapped at all.
  """
  @impl Provider
  @spec decryption_keys(state(), Provider.selector()) ::
          {:ok, [Aes.t(), ...]} | {:error, Provider.reason()}
  def decryption_keys(state, selector) do
    with {:ok, ref} <- scope_ref(state, selector),
         {:ok, rows} <- rows(state, ref, selector) do
      unwrap_all(state, rows, selector)
    end
  end

  @typedoc """
  What `shred/3` answers instead of a record. Every one of them is answered
  before anything is deleted, except that a transaction the database aborts
  deletes nothing either. The one answer that does not mean "nothing was
  deleted" is `{:key_unavailable, selector}` for a connection lost after
  `COMMIT` was sent, where the outcome is unknown; `shred/3` says how to
  learn it.
  """
  @type shred_error ::
          {:unknown_key, Provider.selector()}
          | {:key_unavailable, Provider.selector()}
          | {:unknown_version, pos_integer()}
          | {:current_version, pos_integer()}
          | {:not_a_key_store_vault, module()}
          | {:missing_option, :version}
          | {:invalid_option, :version | :drain}
          | {:unknown_options, [atom()]}
          | Encryptor.Error.t()

  @shred_options [:version, :drain]

  @doc """
  Crypto-shreds a scope, or one version of it, from the store a running vault
  reads: `encryptor`'s enc-ADR-0005 P3 (`version: :all`) or P4
  (`version: n`). Irreversible.

      {:ok, %Encryptor.Ecto.KeyStore.Shred{procedure: :scope, versions: [1, 2]}} =
        Encryptor.Ecto.KeyStore.shred(MyApp.ScopedVault, "scope-1", version: :all)

  `vault` is a started vault whose provider is this module; the rows are
  deleted from the table, prefix and repo its provider options name, so the
  shred cannot reach a different store from the one the vault decrypts
  through. The call does P3's steps 2 and 3, or P4's steps 1 and 2, and the
  procedures' preconditions stay the operator's: a recorded human decision
  for P3, and a green whole-scope verification for P4.

  ## Options

    * `:version` - required. `:all` deletes every version of the scope (P3).
      A positive integer deletes that one version (P4), and is refused as
      `{:current_version, n}` when it is the scope's newest version: removing
      it would make an older version current again, and a scope whose only
      version goes is P3, which asks for a decision of its own.
    * `:drain` - `:wait` (the default) returns only once the vault's
      materials cache has dropped every entry made before the delete
      committed, which is its cache `max_age` after the delete commits, and
      at once for a vault configured `cache: false`. The wait is a step of
      the procedures and is harmless; it is not what keeps a deleted version
      from being served (see "How far `:drained_at` holds" below). `:skip`
      returns at once, for a host that restarts its vaults instead; the
      record's `:drained_at` still says when waiting would have finished.

  ## What it answers

  `{:ok, %Encryptor.Ecto.KeyStore.Shred{}}` once the rows are deleted and,
  under `drain: :wait`, drained. The record is ADR-0007 decision 4's: the
  versions deleted, the versions left, the scope reference, and the two
  timestamps a host certifies from.

  After it, a read through the vault fails the way enc-ADR-0005 decision 9
  says: `{:unknown_key, selector}` after P3, because no row is left for the
  scope, and `:decrypt_failed` after P4 for a value written under the
  deleted version, because the other versions still resolve.

  Every refusal deletes nothing, with the one exception its
  `{:key_unavailable, selector}` entry names:

    * `{:unknown_key, selector}` - no row for the scope, or a selector no
      scope reference is derived from (`:default`, `""`).
    * `{:unknown_version, n}` - the scope has no version `n`.
    * `{:current_version, n}` - `n` is the scope's newest version.
    * `{:key_unavailable, selector}` - the store could not be asked, and
      asking again later could work: the same transient conditions the
      provider callbacks answer this for. The delete is one transaction, so a
      failure part way deletes nothing. The one exception is a connection
      lost after `COMMIT` was sent: the database may have committed the
      delete, and the call cannot tell, so it answers this and the outcome
      is unknown rather than known to be nothing. Run the same shred again
      to learn which: `{:unknown_key, selector}` after P3, or
      `{:unknown_version, n}` after P4, says the first call's delete
      committed, and a record says the second call did it.
    * `{:not_a_key_store_vault, vault}` - the vault's provider is not this
      module.
    * `{:missing_option, :version}`, `{:invalid_option, key}` and
      `{:unknown_options, keys}` - the options above.
    * `%Encryptor.Error{}` - the vault is not started, as
      `Encryptor.Vault.config/1` reports it.

  ## A version provisioned while P3 runs

  The scope's rows are locked `FOR UPDATE`, which stops nobody inserting a
  new version beside them. So P3 checks again after its delete, in the same
  transaction: a version committed in between - an
  `Encryptor.Envelope.provision/3` the host ran concurrently - is deleted too
  and listed in `:versions`, and `remaining: []` is what that second look
  found. The check reads what has committed when it starts, which is
  Postgres's default `READ COMMITTED` behaviour; a repo whose transactions
  run at a stricter isolation level reads a snapshot and does not see the
  late row.

  A version committed after the check starts is out of the call's reach and
  survives as the scope's newest key, with the record saying `remaining: []`.
  The host closes that window, not this call: it stops provisioning for a
  scope before shredding it, and confirms afterwards that the store holds no
  row for `:scope_ref`, as enc-ADR-0005's P3 verification asks. P4 deletes
  the one version it names, so a version provisioned during it is left alone
  and is not listed in `:remaining`.

  ## The scope's suspension row

  A scope suspended before its whole-scope shred keeps a row in the
  suspension table, and that row holds the selector as the host wrote it.
  When the vault's `:suspension_store` is `Encryptor.Ecto.SuspensionStore` on
  the same repo as this key store, P3 deletes that row too, last and in the
  same transaction as the key rows: a failure there deletes nothing, the
  keys included, and answers as any other failure of the delete does. After
  the vault's next suspension poll the scope is no longer in its suspended
  set, and a read answers `{:unknown_key, selector}`.

  The shred deletes the row through the store directly, so it emits no
  suspension write event: no `[:encryptor, :suspension, :changed]` event
  reports the reinstatement, and the vault that held the scope suspended
  keeps it suspended until that next poll.

  A suspension store on another repo is outside the transaction, and a
  store module other than this package's keeps its set where this call
  cannot see; the shred leaves either alone. There the host removes the
  scope's entry itself after the shred, with
  `Encryptor.Vault.reinstate/2`. P4 leaves the scope alive, so its
  suspension stands.

  A suspension row left by a whole-scope shred on `encryptor_ecto` 0.9.0
  or earlier stays: those releases never deleted it, and a second shred of
  that scope answers `{:unknown_key, selector}` before it reaches the row.
  A host upgrading clears such a row with `Encryptor.Vault.reinstate/2`.

  ## How far `:drained_at` holds

  `:drained_at` is `:deleted_at` plus `max_age`, and it bounds how long a
  cache entry made before the delete committed stays resident. Residency is
  not serving. From `encryptor` 0.8.0 (its ADR-0001 Amendment C) both cache
  partition ids carry a fingerprint of the key material, and the read side's
  id is computed over the provider's whole candidate list, so a list that
  loses a version is a new partition. Under P4 the provider's shorter list
  after the delete is a new partition: the warm entry for a value written
  under the retired version is not found, and the next read of that value
  fails at once with `:decrypt_failed`, with or without the drain. Under P3
  the provider answers `{:unknown_key, selector}` before the cache is
  consulted, as before. The amendment does not speak to a read that was
  already past the provider's answer when the delete committed. A host that
  wants the entries gone from memory at once restarts its vaults after the
  shred.

  ## The GCP provider's unwrap cache after a shred

  This call does not touch `Encryptor.Provider.GcpKms`'s unwrap cache. A
  store whose `:gcp_kms` names one can still hold the shredded versions'
  unwrapped keys on each node after the delete commits, for up to the
  cache's `max_age` plus its sweep interval, and `:drained_at` does not
  bound that: it follows the vault's materials cache, not this one. That is
  residency, not reachability. This store reads the table before the
  provider is asked, so once the delete commits no read reaches those
  entries, warm cache or not: after a whole-scope shred the scope answers
  `{:unknown_key, selector}` at once, and after a one-version shred that
  version is no longer among the rows the provider is handed.

  A host that wants the keys out of node memory sooner then clears the
  scope's entries with the provider's clear, passing the record's
  `:scope_ref`: `Encryptor.Provider.GcpKms.UnwrapCache.clear_cluster/3` on
  every connected node, or `Encryptor.Provider.GcpKms.UnwrapCache.clear/2`
  on this one. `encryptor` gates neither: both are callable by any code on a
  connected node, the answer is a count and a node list only, and who may
  trigger a clear is the host's decision (that module's "The clear").

  ## Telemetry

  One `[:encryptor_ecto, :shred]` event per shred, emitted after the delete
  commits and before the drain wait. Its measurement is `count`, the number
  of versions deleted, and its metadata is closed at `vault`, `procedure` and
  `table`: no selector, no scope reference and no version number, because a
  shred is exactly the event an operator would want to label with the scope,
  and `encryptor`'s telemetry records carry no per-scope dimension
  (ADR-0007 decision 5).
  """
  @spec shred(module(), Provider.selector(), keyword()) ::
          {:ok, Shred.t()} | {:error, shred_error()}
  def shred(vault, selector, opts) when is_atom(vault) and is_list(opts) do
    with {:ok, which, drain} <- shred_options(opts),
         {:ok, config} <- Vault.config(vault),
         {:ok, state} <- key_store_state(config),
         {:ok, ref} <- scope_ref(state, selector),
         {:ok, {deleted, remaining}} <-
           delete_versions(state, ref, which, selector, suspension_state(config, state)) do
      deleted_at = DateTime.utc_now()
      emit_shred(vault, which, state, deleted)
      drained_at = DateTime.add(deleted_at, drain_seconds(config), :second)

      if drain == :wait, do: wait_until(drained_at)

      {:ok,
       %Shred{
         vault: vault,
         procedure: procedure(which),
         scope_ref: ref,
         versions: deleted,
         remaining: remaining,
         table: state.table,
         prefix: state.prefix,
         deleted_at: deleted_at,
         drained_at: drained_at,
         drain: if(drain == :wait, do: :waited, else: :skipped)
       }}
    end
  end

  @spec shred_options(keyword()) ::
          {:ok, :all | pos_integer(), :wait | :skip} | {:error, shred_error()}
  defp shred_options(opts) do
    case Enum.uniq(Keyword.keys(opts) -- @shred_options) do
      [] ->
        with {:ok, which} <- shred_version(opts),
             {:ok, drain} <- shred_drain(opts),
             do: {:ok, which, drain}

      unknown ->
        {:error, {:unknown_options, unknown}}
    end
  end

  @spec shred_version(keyword()) :: {:ok, :all | pos_integer()} | {:error, shred_error()}
  defp shred_version(opts) do
    case Keyword.fetch(opts, :version) do
      {:ok, :all} -> {:ok, :all}
      {:ok, version} when is_integer(version) and version > 0 -> {:ok, version}
      {:ok, _other} -> {:error, {:invalid_option, :version}}
      :error -> {:error, {:missing_option, :version}}
    end
  end

  @spec shred_drain(keyword()) :: {:ok, :wait | :skip} | {:error, shred_error()}
  defp shred_drain(opts) do
    case Keyword.get(opts, :drain, :wait) do
      drain when drain in [:wait, :skip] -> {:ok, drain}
      _other -> {:error, {:invalid_option, :drain}}
    end
  end

  # The vault's suspension store, when the shred's transaction can reach it:
  # this package's store on the key store's own repo. Another repo is another
  # transaction, and another store module keeps its set where this package
  # cannot see; either way the shred leaves it, and `shred/3`'s documentation
  # gives the host the step.
  @spec suspension_state(Vault.Config.t(), state()) :: SuspensionStore.state() | nil
  defp suspension_state(
         %Vault.Config{
           suspension_store: {SuspensionStore, _opts},
           suspension_store_state: %{repo: repo} = suspension
         },
         %{repo: repo}
       ),
       do: suspension

  defp suspension_state(_config, _state), do: nil

  # The provider state the vault froze at start, which is what makes the
  # shred reach the store the vault reads and no other.
  @spec key_store_state(Vault.Config.t()) :: {:ok, state()} | {:error, shred_error()}
  defp key_store_state(%Vault.Config{provider: {__MODULE__, _opts}, provider_state: state}),
    do: {:ok, state}

  defp key_store_state(%Vault.Config{vault: vault}),
    do: {:error, {:not_a_key_store_vault, vault}}

  # One transaction: the scope's rows are read under `FOR UPDATE`, the
  # refusals are decided against what is actually there, and the delete runs
  # against the same locked set, so the versions the record names are the
  # versions deleted. enc-ADR-0005's P3 calls a partly completed delete the
  # worst state it has; the transaction makes that state unreachable here.
  #
  # `FOR UPDATE` locks the rows it read and nothing else: it does not stop
  # another transaction inserting a new version of the scope. P3 therefore
  # re-checks after its delete (`recheck/5`), inside the same transaction.
  #
  # The rescue is `rows/3`'s: only a condition a retry can resolve becomes
  # `{:key_unavailable, selector}`, and a missing table still raises. A
  # connection lost after `COMMIT` was sent is one of those conditions, and
  # there the outcome is not known: the moduledoc of `shred/3` says so.
  #
  # P3 also deletes the scope's suspension row, last and in the same
  # transaction (`forget_suspension/3`), so a failure there takes the key
  # delete back with it and a row naming the selector never outlives the keys.
  @spec delete_versions(
          state(),
          String.t(),
          :all | pos_integer(),
          Provider.selector(),
          SuspensionStore.state() | nil
        ) ::
          {:ok, {[pos_integer(), ...], [pos_integer()]}} | {:error, shred_error()}
  defp delete_versions(state, ref, which, selector, suspension) do
    opts = query_opts(state)

    state.repo.transaction(fn ->
      live =
        state.repo.all(
          from(k in state.table,
            where: k.scope_ref == ^ref,
            order_by: [asc: k.version],
            lock: "FOR UPDATE",
            select: k.version
          ),
          opts
        )

      case doomed(live, which, selector) do
        {:ok, doomed, remaining} ->
          count = length(doomed)

          {^count, _rows} =
            state.repo.delete_all(
              from(k in state.table,
                where: k.scope_ref == ^ref and k.version in type(^doomed, {:array, :integer})
              ),
              opts
            )

          deleted_and_remaining = recheck(state, ref, which, {doomed, remaining}, opts)
          :ok = forget_suspension(which, suspension, selector)
          deleted_and_remaining

        {:error, reason} ->
          state.repo.rollback(reason)
      end
    end)
  rescue
    exception ->
      if transient?(exception),
        do: {:error, {:key_unavailable, selector}},
        else: reraise(exception, __STACKTRACE__)
  end

  # P3's re-check for a remaining row. A version another transaction
  # inserted and committed after the `FOR UPDATE` read is not in the locked
  # set, so the delete above leaves it, and a record saying `remaining: []`
  # beside a live row would be the record lying. Under `READ COMMITTED`,
  # Postgres's default, every statement reads what has committed before it
  # starts, so this second delete sees such a row, deletes it as P3's step 2
  # asks ("every wrapping for the tenant"), and names it among the versions
  # deleted. A zero-row answer is the check passing. A row committed after
  # this statement starts is the one no check inside the transaction can
  # see, and `shred/3`'s documentation says what a host does about it.
  #
  # P4 names one version and deletes that one only, so a version provisioned
  # beside it is left alone and simply not listed in `remaining`.
  @spec recheck(
          state(),
          String.t(),
          :all | pos_integer(),
          {[pos_integer(), ...], [pos_integer()]},
          keyword()
        ) :: {[pos_integer(), ...], [pos_integer()]}
  defp recheck(state, ref, :all, {doomed, []}, opts) do
    {_count, late} =
      state.repo.delete_all(
        from(k in state.table, where: k.scope_ref == ^ref, select: k.version),
        opts
      )

    {Enum.sort(doomed ++ late), []}
  end

  defp recheck(_state, _ref, _version, deleted_and_remaining, _opts), do: deleted_and_remaining

  # A scope with no key left has nothing to suspend, and its suspension row
  # is where this package would keep the host's selector past the shred.
  # P4 leaves the scope alive, so its suspension stands. The delete is the
  # store's own `reinstate/2`, which runs on the connection this transaction
  # holds.
  @spec forget_suspension(
          :all | pos_integer(),
          SuspensionStore.state() | nil,
          Provider.selector()
        ) :: :ok
  defp forget_suspension(:all, %{} = suspension, selector),
    do: SuspensionStore.reinstate(suspension, selector)

  defp forget_suspension(_which, _suspension, _selector), do: :ok

  @spec doomed([pos_integer()], :all | pos_integer(), Provider.selector()) ::
          {:ok, [pos_integer(), ...], [pos_integer()]} | {:error, shred_error()}
  defp doomed([], _which, selector), do: {:error, {:unknown_key, selector}}
  defp doomed(live, :all, _selector), do: {:ok, live, []}

  defp doomed(live, version, _selector) do
    cond do
      version not in live -> {:error, {:unknown_version, version}}
      version == List.last(live) -> {:error, {:current_version, version}}
      true -> {:ok, [version], List.delete(live, version)}
    end
  end

  @spec procedure(:all | pos_integer()) :: Shred.procedure()
  defp procedure(:all), do: :scope
  defp procedure(_version), do: :version

  # enc-ADR-0005 decision 2: a cached entry made before the delete stays
  # resident for up to `max_age` seconds after the row is gone, and the bound a
  # shred waits on is that one. From encryptor 0.8.0 (its ADR-0001 Amendment C)
  # a read after the delete no longer finds the entry.
  @spec drain_seconds(Vault.Config.t()) :: non_neg_integer()
  defp drain_seconds(%Vault.Config{cache: false}), do: 0
  defp drain_seconds(%Vault.Config{cache: %{max_age: max_age}}), do: max_age

  @spec wait_until(DateTime.t()) :: :ok
  defp wait_until(moment) do
    moment
    |> DateTime.diff(DateTime.utc_now(), :millisecond)
    |> max(0)
    |> Process.sleep()
  end

  # ADR-0007 decision 5, and its metadata set is closed at these three keys.
  @spec emit_shred(module(), :all | pos_integer(), state(), [pos_integer(), ...]) :: :ok
  defp emit_shred(vault, which, state, deleted) do
    :telemetry.execute(
      [:encryptor_ecto, :shred],
      %{count: length(deleted)},
      %{vault: vault, procedure: procedure(which), table: state.table}
    )
  end

  # A selector a scope reference cannot be derived from - `:default`, an empty
  # string - is not a store failure and not a caller retrying into success. It
  # is a selector this provider does not serve, which is what `:unknown_key`
  # means, and it is the arm `Encryptor.Provider.Conformance` holds every
  # adapter to.
  @spec scope_ref(state(), Provider.selector()) ::
          {:ok, String.t()} | {:error, Provider.reason()}
  defp scope_ref(state, selector) do
    case Envelope.scope_ref(state.reference_subkey, selector) do
      {:ok, ref} -> {:ok, ref}
      {:error, _error} -> {:error, {:unknown_key, selector}}
    end
  end

  # The whole candidate list in one query, ordered by the store because
  # ordering information is the store's and not the struct's.
  #
  # The rescue is not a rescue-to-default: it is the translation an exception
  # needs to become the event the provider contract requires. `repo.all/2`
  # raises when the repo is not started and when the pool cannot answer, and
  # both of those are `:key_unavailable` - the reason a caller retries. The
  # exception itself is dropped rather than carried, for the reason the
  # moduledoc gives.
  #
  # It is narrow on purpose. An exception `transient?/1` does not recognize is
  # re-raised with its original stacktrace rather than translated, because
  # `{:key_unavailable, selector}` is a promise that retrying might help and a
  # missing table never stops missing. The moduledoc's "the failure that is
  # not in the vocabulary" is the whole argument.
  @spec rows(state(), String.t(), Provider.selector()) ::
          {:ok, [map()]} | {:error, Provider.reason()}
  defp rows(state, ref, selector) do
    query =
      from(k in state.table,
        where: k.scope_ref == ^ref,
        order_by: [desc: k.version],
        select: %{
          scope_ref: k.scope_ref,
          version: k.version,
          namespace: k.namespace,
          name: k.name,
          bits: k.bits,
          wrapped: k.wrapped,
          wrapping_shape: k.wrapping_shape,
          key_id: k.key_id
        }
      )

    {:ok, state.repo.all(query, query_opts(state))}
  rescue
    exception ->
      if transient?(exception),
        do: {:error, {:key_unavailable, selector}},
        else: reraise(exception, __STACKTRACE__)
  end

  # `:prefix` is passed as a query option rather than spelled into the query
  # source, which is what lets the adapter quote it - the same shape
  # `Encryptor.Ecto.Migrator.Pass` passes its own prefix in.
  @spec query_opts(state()) :: keyword()
  defp query_opts(%{prefix: nil}), do: []
  defp query_opts(%{prefix: prefix}), do: [prefix: prefix]

  # Matched as bare maps rather than as struct literals: `postgrex` and
  # `db_connection` are `only: :test` dependencies of this package, so naming
  # `%Postgrex.Error{}` here would not compile in a host's build. The atom in
  # a map pattern needs no module.
  #
  # A `Postgrex.Error` that carries no `:postgres` map never reached the
  # server at all, which is the connection being gone. One that does carries
  # the server's own verdict, and only the codes below describe a condition
  # that can clear on its own - `undefined_table`, `undefined_column`,
  # `invalid_schema_name` and `insufficient_privilege` are all deploy-time
  # mistakes and deliberately absent.
  @transient_postgres_codes [
    :admin_shutdown,
    :cannot_connect_now,
    :configuration_limit_exceeded,
    :connection_does_not_exist,
    :connection_failure,
    :crash_shutdown,
    :deadlock_detected,
    :disk_full,
    :idle_session_timeout,
    :insufficient_resources,
    :lock_not_available,
    :out_of_memory,
    :query_canceled,
    :serialization_failure,
    :sqlclient_unable_to_establish_sqlconnection,
    :sqlserver_rejected_establishment_of_sqlconnection,
    :too_many_connections
  ]

  # `Ecto.Repo.Registry` raises this, and only this, for a repo whose
  # supervisor has not come up. It reads "or it does not exist" too, and a
  # repo module that was never started and one that will never exist are
  # genuinely indistinguishable from here - so the arm a retry might resolve
  # is the one taken.
  @unstarted_repo "could not lookup Ecto repo"

  @spec transient?(Exception.t()) :: boolean()
  defp transient?(%{__struct__: DBConnection.ConnectionError}), do: true

  defp transient?(%{__struct__: Postgrex.Error, postgres: %{code: code}}),
    do: code in @transient_postgres_codes

  defp transient?(%{__struct__: Postgrex.Error}), do: true

  defp transient?(%RuntimeError{message: message}) when is_binary(message),
    do: String.contains?(message, @unstarted_repo)

  defp transient?(_exception), do: false

  # Every row is attempted and the failures are set aside rather than halted
  # on: the candidate list is what a stored message might have been written
  # under, and a version that will not unwrap is already not a version
  # anything can be decrypted under. The reason kept is the *newest* failing
  # row's, because `rows/3` orders newest first and a store whose only row is
  # bad has to keep answering exactly what it answered before this split.
  @spec unwrap_all(state(), [row()], Provider.selector()) ::
          {:ok, [Aes.t(), ...]} | {:error, Provider.reason()}
  defp unwrap_all(_state, [], selector), do: {:error, {:unknown_key, selector}}

  defp unwrap_all(state, rows, selector) do
    {descriptors, reasons} =
      rows
      |> Enum.map(&descriptor(state, &1, selector))
      |> Enum.split_with(&match?({:ok, _descriptor}, &1))

    case descriptors do
      [_ | _] -> {:ok, Enum.map(descriptors, fn {:ok, descriptor} -> descriptor end)}
      [] -> hd(reasons)
    end
  end

  # ADR-0005 decision 5: the dispatch is per row and at read time, never per
  # store. A host moving one scope's wrapping from a root vault to GCP KMS has
  # a table holding both shapes at once for the length of that migration, and a
  # per-store setting would make the mixed window unrepresentable.
  @spec descriptor(state(), row(), Provider.selector()) ::
          {:ok, Aes.t()} | {:error, Provider.reason()}
  defp descriptor(state, row, selector) do
    with {:ok, shape} <- shape(row.wrapping_shape), do: unwrap_row(state, shape, row, selector)
  end

  # One clause per value the record publishes, plus a catch-all, and
  # deliberately not `String.to_existing_atom/1`: a stored shape is host data,
  # and turning host data into an atom-table lookup would make an unknown value
  # an `ArgumentError` raised from inside a provider callback rather than a
  # reason the contract already has a word for.
  @spec shape(String.t() | nil) :: {:ok, wrapping_shape()} | {:error, Provider.reason()}
  defp shape("engine_message"), do: {:ok, :engine_message}
  defp shape("gcp_kms_ciphertext"), do: {:ok, :gcp_kms_ciphertext}

  defp shape(other), do: {:error, {:invalid_key_descriptor, {:unknown_wrapping_shape, other}}}

  # The `key_id` rules are read-side because each is conditional on the shape,
  # and a conditional constraint is not portable DDL. A key id is a resource
  # name, so neither arm carries one out.
  @spec unwrap_row(state(), wrapping_shape(), row(), Provider.selector()) ::
          {:ok, Aes.t()} | {:error, Provider.reason()}
  # ADR-0005 Amendment B: a store configured with `:gcp_kms` may start without
  # a root vault, and an engine-message row it meets then is an answer rather
  # than a crash. It matches only a well-formed row, so the `key_id` rule
  # below still answers first, as `missing_key_id` does on the GCP side.
  defp unwrap_row(%{root_vault: nil}, :engine_message, %{key_id: nil}, _selector),
    do: {:error, {:invalid_key_descriptor, {:no_root_vault, "engine_message"}}}

  defp unwrap_row(state, :engine_message, %{key_id: nil} = row, _selector) do
    case Envelope.unwrap(state.root_vault, wrapped_key(row)) do
      {:ok, descriptor} -> {:ok, descriptor}
      {:error, _error} -> {:error, {:invalid_key_descriptor, :unwrap_failed}}
    end
  end

  defp unwrap_row(_state, :engine_message, _row, _selector),
    do: {:error, {:invalid_key_descriptor, :unexpected_key_id}}

  defp unwrap_row(_state, :gcp_kms_ciphertext, %{key_id: nil}, _selector),
    do: {:error, {:invalid_key_descriptor, :missing_key_id}}

  # ADR-0005 Amendment A: a store configured without `:gcp_kms` has no client
  # for this branch, and decision 5 is written so that this is an answer
  # rather than a crash.
  defp unwrap_row(%{gcp_kms: nil}, :gcp_kms_ciphertext, _row, _selector),
    do: {:error, {:invalid_key_descriptor, {:unsupported_wrapping_shape, "gcp_kms_ciphertext"}}}

  # ADR-0005 Amendment A: the delegation. `Encryptor.Provider.GcpKms` has no
  # public single-row unwrap, so the row is handed to its public
  # `decryption_keys/2` through a store that answers this one row and nothing
  # else. Its answer is returned unrelabelled - the provider's reasons are
  # already `t:Encryptor.Provider.reason/0`.
  defp unwrap_row(state, :gcp_kms_ciphertext, row, selector) do
    provisioned = Map.delete(row, :wrapping_shape)
    opts = Keyword.put(state.gcp_kms, :store, fn _scope_ref -> {:ok, [provisioned]} end)

    with {:ok, gcp_state} <- GcpKms.init(opts),
         {:ok, [descriptor]} <- GcpKms.decryption_keys(gcp_state, selector) do
      {:ok, descriptor}
    end
  end

  @spec wrapped_key(row()) :: WrappedKey.t()
  defp wrapped_key(row) do
    %WrappedKey{
      scope_ref: row.scope_ref,
      version: row.version,
      namespace: row.namespace,
      name: row.name,
      bits: row.bits,
      wrapped: row.wrapped
    }
  end

  @spec module_option(keyword(), atom()) :: {:ok, module()} | {:error, term()}
  defp module_option(opts, key) do
    case Keyword.get(opts, key) do
      nil -> {:error, {:missing_config, [:provider, key]}}
      value when is_atom(value) -> {:ok, value}
      _other -> {:error, {:invalid_config, key, :not_a_module}}
    end
  end

  # ADR-0005 Amendment B. The root vault unwraps engine messages and nothing
  # else, so a store with the GCP branch's client may go without one. A store
  # with neither could serve no row, and is refused in the terms the option
  # was always refused in. Presence is all that is read here: a `:gcp_kms`
  # that is malformed is refused by `gcp_kms/2`, further down the chain.
  @spec root_vault(keyword()) :: {:ok, module() | nil} | {:error, term()}
  defp root_vault(opts) do
    if Keyword.get(opts, :root_vault) == nil and Keyword.get(opts, :gcp_kms) != nil,
      do: {:ok, nil},
      else: module_option(opts, :root_vault)
  end

  @spec reference_subkey(keyword()) :: {:ok, binary()} | {:error, term()}
  defp reference_subkey(opts) do
    case Keyword.get(opts, :reference_subkey) do
      nil ->
        {:error, {:missing_config, [:provider, :reference_subkey]}}

      subkey when is_binary(subkey) and byte_size(subkey) == @reference_subkey_bytes ->
        {:ok, subkey}

      _other ->
        {:error, {:invalid_config, :reference_subkey, :invalid_length}}
    end
  end

  # The table name is interpolated into a query source rather than bound as a
  # parameter - no adapter parameterizes a table - so the grammar is checked
  # here, once, at start.
  @spec table(keyword()) :: {:ok, String.t()} | {:error, term()}
  defp table(opts) do
    case Keyword.get(opts, :table, @default_table) do
      table when is_binary(table) ->
        if table =~ @table_name,
          do: {:ok, table},
          else: {:error, {:invalid_config, :table, :invalid_name}}

      _other ->
        {:error, {:invalid_config, :table, :invalid_name}}
    end
  end

  # ADR-0005 Amendment A. The two options this store supplies are refused
  # rather than overridden: a host that names its own `:reference_subkey` here
  # believes it configured something, and a silent override would hide that it
  # did not. The rest is checked by `Encryptor.Provider.GcpKms.init/1` itself,
  # once, now, with a store that answers nothing - so the client's own refusal
  # terms reach the host unchanged, at vault start.
  @gcp_kms_supplied [:reference_subkey, :store]

  @spec gcp_kms(keyword(), binary()) :: {:ok, keyword() | nil} | {:error, term()}
  defp gcp_kms(opts, subkey) do
    case Keyword.get(opts, :gcp_kms) do
      nil ->
        {:ok, nil}

      gcp_opts when is_list(gcp_opts) ->
        if Keyword.keyword?(gcp_opts),
          do: gcp_kms_opts(gcp_opts, subkey),
          else: {:error, {:invalid_config, :gcp_kms, :not_a_keyword_list}}

      _other ->
        {:error, {:invalid_config, :gcp_kms, :not_a_keyword_list}}
    end
  end

  @spec gcp_kms_opts(keyword(), binary()) :: {:ok, keyword()} | {:error, term()}
  defp gcp_kms_opts(gcp_opts, subkey) do
    case Enum.find(@gcp_kms_supplied, &Keyword.has_key?(gcp_opts, &1)) do
      nil ->
        resolved = Keyword.put(gcp_opts, :reference_subkey, subkey)

        with {:ok, _checked} <- GcpKms.init(Keyword.put(resolved, :store, &no_rows/1)),
             do: {:ok, resolved}

      supplied ->
        {:error, {:invalid_config, :gcp_kms, {:supplied_by_key_store, supplied}}}
    end
  end

  @spec no_rows(String.t()) :: {:ok, []}
  defp no_rows(_scope_ref), do: {:ok, []}

  # A prefix goes to the adapter as a query option, which quotes it, so it
  # needs no identifier grammar the way the interpolated table name does -
  # only to be absent or a real name. An empty string is refused rather than
  # treated as absent: it would read as "the default schema" while saying
  # something was configured.
  @spec prefix(keyword()) :: {:ok, String.t() | nil} | {:error, term()}
  defp prefix(opts) do
    case Keyword.get(opts, :prefix) do
      nil -> {:ok, nil}
      prefix when is_binary(prefix) and prefix != "" -> {:ok, prefix}
      _other -> {:error, {:invalid_config, :prefix, :invalid_name}}
    end
  end
end
