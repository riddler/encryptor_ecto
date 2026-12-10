defmodule Encryptor.Ecto.Migrator do
  @moduledoc """
  Rewrites the ciphertext columns a plan names, against live traffic.

  ADR-0002. `run/2` takes a plan **module** - the one
  `Encryptor.Ecto.Migration` compiled - and an option list whose `:mode` is
  required, and returns a `t:Encryptor.Ecto.Migrator.Report.t/0` on both arms:

      MyApp.Encryption.CloakMigration
      |> Encryptor.Ecto.Migrator.run(mode: :dry_run)

      MyApp.Encryption.CloakMigration
      |> Encryptor.Ecto.Migrator.run(mode: :write, resume: true)

  `verify/2` is the read-only half (decision 10): the same plan, the same
  classification, no writes, and a non-zero arm for any row that is not
  already in the target state.

      MyApp.Encryption.CloakMigration
      |> Encryptor.Ecto.Migrator.verify(sample: :all)

  The library function is the interface and the `mix encryptor.ecto.migrate`
  and `mix encryptor.ecto.verify` tasks are thin argument parsers over it,
  because a production host runs releases and a release has no Mix: a rotation
  reachable only from a developer's laptop against production credentials is
  the opposite of the control it is supposed to be (decision 1).

  ## What one pass does

  For each field of each rewrite, in the order the plan declares them, and one
  `{schema, field, prefix}` at a time:

    * rows are visited in primary-key order with keyset pagination - never
      `OFFSET`, which degrades quadratically and skips rows when the set
      shifts under it (decision 6);
    * every row is **probed** before it is rewritten, so the pass is
      idempotent by construction and the checkpoint is a performance record
      rather than a correctness one (decision 5);
    * every write is a **compare-and-swap** against the exact bytes the
      migrator read, so a row the application wrote in the meantime is counted
      rather than clobbered with a re-encryption of stale plaintext
      (decision 4);
    * every batch is one transaction, and the checkpoint row is written inside
      it (decision 6).

  `Encryptor.Ecto.Migrator.Pass` holds the per-row order and the reasoning
  behind it; this module decides what is visited and with what.

  ## Where each side's params come from

  ADR-0002 decision 3, as its Amendment of 2026-12-10 states it. A side whose
  column the plan's schema declares with the module the plan names for that
  side - `to:` for the target column, `from:` for the source column - takes
  that field's own frozen params, so a `:table` or `:column` pinned where the
  field is declared is what the pass writes under, what the probe and
  `verify/2` judge by, and what the declaring schema reads. A side whose
  column the schema declares with another module, or not at all, takes the
  named module's own `init/1` with the schema and the column, as before: that
  is the `from:` side of an in-place declaration edit, whose old declaration
  is a module of its own. A `mode: :write` pass logs one warning line at its
  start for each field whose target column the schema does not declare with
  the plan's `to:` module, naming the schema and the column.

  The rule is the same for a foreign `Ecto.ParameterizedType` the schema
  declares: the pass hands it that field's params, untouched.

  ## There is no default mode

  Exactly one of `mode: :dry_run` or `mode: :write` (decision 7). A missing
  mode is an `ArgumentError`, not a dry run: making dry-run the default trains
  operators to add a flag they stop reading, and making write the default puts
  an irreversible pass one typo away.

  A dry run performs every read, every probe, every decrypt and every encrypt
  and discards the write, so it is an exact rehearsal of the work - including
  which rows fail to decrypt, how long it takes, and whether the checkpoint
  table is there.

  `mode: :write` is refused outright - before a row is visited - while any
  field in scope declares `source_authenticated: false` without a `validate:`
  (ADR-0004 decision 3a). That field's legacy cipher cannot fail a decrypt on
  wrong bytes, so nothing but the host's own check stands between a corrupt
  row and a permanent, authenticated re-encryption of whatever it decrypted
  to. A dry run and a verification are unaffected: they answer the question
  the operator is supposed to ask first, and their counts say
  `:migratable_unverified` while they do it.

  ## Options

  | Option | Default | |
  |---|---|---|
  | `:mode` | **required** | `:dry_run` or `:write` |
  | `:batch_size` | `500` | Rows per transaction |
  | `:resume` | `false` | Continue the checkpoint this same run recorded (below) |
  | `:prefix` | `nil` | The schema prefix to visit; the repo's default when absent |
  | `:checkpoint` | `:table` | `:none` runs with no checkpoint at all |
  | `:checkpoint_table` | `"encryptor_ecto_migration_checkpoints"` | |
  | `:on_error` | `:halt` | `:continue` records the failure and finishes |
  | `:only_scopes` | `nil` | Visit only these scopes |
  | `:except_scopes` | `[]` | Visit every scope but these |
  | `:only` | `nil` | `[{Schema, [:field]}]`, to narrow the plan |
  | `:writing_key` | `nil` | The wrapping key name a rotation's rows must claim |
  | `:progress` | no-op | Called with the report after each batch |

  `:prefix` is singular and the plan carries none, per ADR-0002 proposed
  amendment 6: a prefix is a deployment-time placement decision rather than a
  fact about the schema, and a host with several prefixes loops `run/2` over
  its own list. No mode enumerates prefixes and no database catalog is read to
  find them.

  `on_error: :continue` carries a pass past the rows it fails, so the pass
  still reaches the end of its rows and is marked complete with those rows in
  its failures: a `:write` resume of it is then a no-op that visits none of
  them again. The report names them; re-visit them with a run without
  `resume: true`.

  `checkpoint: :none` with `resume: true` is an `ArgumentError`: resuming from
  a checkpoint that was never written is a request with no meaning.

  A resume continues only the run that recorded the checkpoint. The checkpoint
  carries the run's `only_scopes:`, `except_scopes:` (each in any order) and
  `writing_key:`, and a resume under different ones is an `ArgumentError`
  naming the difference, raised before any row is visited: the recorded
  cursor says how far *that* run got through the rows *it* visits, and
  starting after it would skip rows this run has never seen. A pass that
  reached the end of its rows is marked complete, and a `mode: :write` resume
  of it is a no-op whose report carries `:complete` as that field's cursor; a
  `mode: :dry_run` resume of it scans from the beginning, so that a rehearsal
  is never answered by a mark it did not make. Either way, `resume: false`
  starts from the beginning, which probe-first makes safe.

  ## A rotation is a pass with `writing_key:` set

  A single scope's data-key rotation is this same tool with `from:` and `to:`
  naming one declaration under one vault - and, without this option, it
  rewrites nothing. Assumptions A11 and A12 leave the outgoing key version
  decryptable, so both probes answer "already in the target state" for a row
  written under the previous version and the pass writes nothing at all.
  `:writing_key` supplies the one fact that fixes it: the name of the wrapping
  key the rows in scope are supposed to claim. A row whose header names any
  other key is rewritten - under whatever version is current, which this
  package never selects (A10) - and a row already claiming it is left alone.

  The name is the message's own, as `Encryptor.Message.describe/1` reports it
  for each of the header's encrypted data keys, and the operator running the
  plan is where it comes from: nothing keyless can ask a vault for "this
  scope's current version", and the operator who minted the version knows its
  name. It is a comparison target and never an authorization input. A stale
  name is self-correcting rather than dangerous - every row is classified
  migratable and rewritten, each rewrite encrypts under whatever version is
  actually current, and a second pass under the right name reports a clean
  scope.

  There is no rotation mode. `mode:` is still exactly one of `:dry_run` or
  `:write` (decision 7): a rotation is one of those two with the option set,
  the dry run being the census and the write the rewrite. A rotation adds no
  report class either. A row whose header names another key is `:migratable`,
  because both halves of that class are literally true of it - the probe
  failed and the `from` load succeeded.

  One literal key name belongs to one key holder, so `writing_key:` against a
  `:scoped`-profile vault requires `only_scopes:` naming exactly one scope,
  and against a `:single`-profile vault - whose scope holds one key holder
  already - it requires no scope filter and permits none. `only:` stays
  orthogonal: a rotation narrowed to some of the plan's columns is a partial
  rotation. A field whose target this package cannot read a header claim out
  of takes the load attempt instead, and the load attempt cannot answer the
  rotation question at all, so a `writing_key:` pass whose scope holds such a
  field is refused rather than run with that field silently answering "already
  in the target state" for every row.

  A rotation is verified by a second `mode: :dry_run` pass carrying the same
  `writing_key:`, which reports an empty migratable count over the whole
  scope. It is not verified by `verify/2`: a verification takes the load
  attempt by design, and by A12 the outgoing version loads.

  A host rotating several scopes loops `run/2` over them, one scope per pass,
  and runs each pass without `resume: true`. The checkpoint holds one row per
  field per prefix, so each scope's pass records over the previous scope's,
  and a resume under the next scope's `only_scopes:` is refused as another
  run's. Resume only the scope whose pass was interrupted, before the next
  scope's pass starts.

  ## Which failures are exceptions and which are reports

  A run that **cannot start** raises: an unknown option, a missing mode, a
  schema whose primary key cannot be paged over, a scope filter against a
  rewrite that has no scope column, a missing checkpoint table, a resume of a
  checkpoint another run recorded. None of those is about rows, and none of
  them is improved by being handed back as an empty report.

  A run that started reports. `{:error, report}` means the pass found rows an
  operator has to decide about; the report says which, and carries everything
  the pass did before it stopped (decision 11). There is no mode that skips a
  row silently, and no arm that exits zero with failures recorded.

  ## What lives elsewhere

  `Encryptor.Ecto.Migrator.Census` renders the SQL half of decision 10 - the
  queries a DBA runs against the database with no application and no key.
  The `mix` task family is `mix encryptor.ecto.migrate` and
  `mix encryptor.ecto.verify`. `source_authenticated:` and `validate:`
  are declared in `Encryptor.Ecto.Migration` and applied in
  `Encryptor.Ecto.Migrator.Pass`; this module carries only the half that has
  to be decided before any row is read, which is the `--mode write` refusal
  below.
  """

  alias Encryptor.Ecto.Binary
  alias Encryptor.Ecto.BlindIndex.Declaration
  alias Encryptor.Ecto.Migrator.Checkpoint
  alias Encryptor.Ecto.Migrator.Keyset
  alias Encryptor.Ecto.Migrator.Pass
  alias Encryptor.Ecto.Migrator.Plan
  alias Encryptor.Ecto.Migrator.Report
  alias Encryptor.Ecto.Migrator.RowScope
  alias Encryptor.Ecto.Migrator.Source

  require Logger

  @typedoc "The mode a run performs. There is no default (decision 7)."
  @type mode :: :dry_run | :write

  @typedoc """
  Every mode a pass can be executed in, `verify/2`'s included.

  Separate from `t:mode/0` because `t:mode/0` is `run/2`'s **option**, and
  decision 7's "exactly one of two, with no default" is a statement about that
  option. `:verify` is not a third thing an operator may ask `run/2` for; it
  is the mode `verify/2` puts a pass in, and a `mode: :verify` reaching
  `run/2` is an unknown mode there exactly as `:sideways` would be.
  """
  @type pass_mode :: mode() | :verify

  @typedoc """
  How much of the scope a verification reads (decision 10).

  `:all` is the whole scope, visited with the same keyset pagination a run
  uses. A positive integer is a random sample of that many rows per field.
  """
  @type sample :: pos_integer() | :all

  @type verify_opts :: [sample: sample(), prefix: String.t() | nil]

  @type opts :: [
          mode: mode(),
          batch_size: pos_integer(),
          resume: boolean(),
          prefix: String.t() | nil,
          checkpoint: :table | :none,
          checkpoint_table: String.t(),
          on_error: :halt | :continue,
          only_scopes: [String.t()] | nil,
          except_scopes: [String.t()],
          only: [{module(), [atom()]}] | nil,
          writing_key: String.t() | nil,
          progress: (Report.t() -> any())
        ]

  @typep options :: %{
           mode: pass_mode(),
           batch_size: pos_integer(),
           sample: sample(),
           resume: boolean(),
           prefix: String.t() | nil,
           checkpoint: :table | :none,
           checkpoint_table: String.t(),
           on_error: :halt | :continue,
           only_scopes: [String.t()] | nil,
           except_scopes: [String.t()],
           only: [{module(), [atom()]}] | nil,
           writing_key: String.t() | nil,
           progress: (Report.t() -> any())
         }

  @known_options [
    :mode,
    :batch_size,
    :resume,
    :prefix,
    :checkpoint,
    :checkpoint_table,
    :on_error,
    :only_scopes,
    :except_scopes,
    :only,
    :writing_key,
    :progress
  ]

  @verify_options [:sample, :prefix]

  @doc """
  Runs a plan, in exactly one of the two modes.

  Returns `{:ok, report}` when no row needed an operator's decision and
  `{:error, report}` when one did. Raises before visiting anything when the
  run cannot start - see "Which failures are exceptions and which are
  reports".
  """
  @spec run(module(), opts()) :: {:ok, Report.t()} | {:error, Report.t()}
  def run(plan_module, opts) do
    plan = Plan.fetch!(plan_module, "Encryptor.Ecto.Migrator.run/2")
    options = options!(opts)
    passes = passes!(plan_module, plan, options)

    :ok = preflight!(plan.repo, options)
    :ok = warn_undeclared(passes, options)

    passes
    |> report(options)
    |> Report.finish()
    |> result()
  end

  @doc """
  Classifies the plan's rows without writing anything (decision 10).

  Returns `{:ok, report}` when **every** row it saw was `:already_target` or
  `:null`, and `{:error, report}` otherwise. That is a stricter arm than
  `run/2`'s: a readable legacy row is a perfectly good dry run and a failed
  verification, because the question here is whether the rotation is finished
  rather than whether it can proceed.

      MyApp.Encryption.CloakMigration
      |> Encryptor.Ecto.Migrator.verify(sample: :all)

  Three jobs, one function. It is the acceptance test at the end of a rotation
  (ADR-0004 decision 8, step 6); it is what a host runs on a schedule to
  detect drift; and exiting zero over `sample: :all` is ADR-0004 decision 5's
  primary signal that the mixed window has closed and that dropping `legacy:`
  is due. The telemetry counter that decision names is a convenience beside
  it - a counter at zero is evidence about traffic, and a cold partition
  nobody reads reports zero while still holding legacy bytes.

  ## Options

  | Option | Default | |
  |---|---|---|
  | `:sample` | `:all` | `:all`, or a positive integer of rows per field |
  | `:prefix` | `nil` | The schema prefix to visit; the repo's default when absent |

  Deliberately no others. `--prefix` is here because a verification that
  silently checked a different prefix than the pass wrote to would be worse
  than no verification. The rest of `run/2`'s options are absent because the
  contract in ADR-0002's amended typespec has exactly these two, and a
  verification whose scope can be narrowed in six ways is a verification whose
  green is hard to read.

  ## What it does per row, and what it does not

  The probe and the classification are the pass's, unchanged
  (`Encryptor.Ecto.Migrator.Pass`), which is the point: a verification that
  reimplemented "is this row in the target state?" would be a second answer to
  the question the migrator already answers, free to drift from it. What the
  verify mode skips is the dump - see that module's "The third mode reads and
  stops".

  It takes the expensive half of the one probe. A rewrite reads an
  already-migrated row's header and skips it without a key (decision 5's
  short-circuit); a verification opens the bytes, because "it says it is ours"
  is what the keyless census answers and this is the function that exists to
  answer more than that. Same code, same classification, one mode flag - see
  the pass's "Two ways to probe".

  A verification never halts on a row. It runs with `on_error: :continue`, so
  a table with unreadable rows produces a count of them rather than a report
  that stops at the first: an operator asking "is this finished?" is asking
  about the whole scope, and a report that stopped at row one answers a
  different question. It still exits non-zero - `Report.verified?/1` is about
  what was found, not about how the pass ended.

  It writes no checkpoint and reads none. A verification is not resumable and
  has nothing to resume: it holds no lock, changes nothing, and can simply be
  run again.
  """
  @spec verify(module(), verify_opts()) :: {:ok, Report.t()} | {:error, Report.t()}
  def verify(plan_module, opts \\ []) do
    plan = Plan.fetch!(plan_module, "Encryptor.Ecto.Migrator.verify/2")
    options = verify_options!(opts)

    plan_module
    |> passes!(plan, options)
    |> report(options)
    |> Report.finish()
    |> verify_result()
  end

  @spec verify_result(Report.t()) :: {:ok, Report.t()} | {:error, Report.t()}
  defp verify_result(report) do
    if Report.verified?(report), do: {:ok, report}, else: {:error, report}
  end

  # Every pass's resume point is read before the first pass runs, so a
  # checkpoint recorded by a different run is refused before any row of any
  # field is visited - a run that cannot start raises, and this one cannot.
  @spec report([Pass.t()], options()) :: Report.t()
  defp report(passes, options) do
    resumes = Enum.map(passes, &{&1, Pass.resume_cursor(&1, options.resume)})

    {report, _status} =
      Enum.reduce_while(resumes, {Report.new(options.mode), :ok}, fn {pass, cursor},
                                                                     {report, _status} ->
        case Pass.run(pass, report, cursor) do
          {report, :ok} -> {:cont, {report, :ok}}
          {report, :halt} -> {:halt, {report, :halt}}
        end
      end)

    report
  end

  @spec result(Report.t()) :: {:ok, Report.t()} | {:error, Report.t()}
  defp result(report) do
    if Report.ok?(report), do: {:ok, report}, else: {:error, report}
  end

  # -- the plan -------------------------------------------------------------

  @spec passes!(module(), Plan.t(), options()) :: [Pass.t()]
  defp passes!(plan_module, plan, options) do
    plan.rewrites
    |> Enum.flat_map(&fields(&1, options.only))
    |> Enum.map(fn {rewrite, field} -> pass!(plan_module, plan, rewrite, field, options) end)
  end

  @spec fields(Plan.rewrite(), [{module(), [atom()]}] | nil) :: [{Plan.rewrite(), tuple()}]
  defp fields(rewrite, nil), do: Enum.map(rewrite.fields, &{rewrite, &1})

  defp fields(rewrite, only) do
    case List.keyfind(only, rewrite.schema, 0) do
      nil ->
        []

      {_schema, names} ->
        for {name, _spec} = field <- rewrite.fields, name in names, do: {rewrite, field}
    end
  end

  @spec pass!(module(), Plan.t(), Plan.rewrite(), {atom(), keyword()}, options()) :: Pass.t()
  defp pass!(plan_module, plan, rewrite, {field, spec}, options) do
    :ok = writable!(rewrite.schema, field, spec, options)
    key = key!(rewrite.schema)
    target_column = Keyword.get(spec, :into) || field
    to = Keyword.fetch!(spec, :to)
    {arity, params} = target!(to, rewrite, target_column)

    header =
      target_header(arity, params, source_params(Keyword.fetch!(spec, :from), rewrite, field))

    :ok = rotatable!(rewrite.schema, field, header, vault_profile(arity, params), options)

    %Pass{
      repo: plan.repo,
      plan: plan_module,
      schema: rewrite.schema,
      source: Keyset.source(rewrite.schema),
      key: key,
      field: field,
      source_column: field,
      target_column: target_column,
      scope: rewrite.scope,
      scope_column: scope_column!(rewrite, options),
      from_source: source!(spec, rewrite, field),
      source_authenticated: Keyword.fetch!(spec, :source_authenticated),
      validate: Keyword.fetch!(spec, :validate),
      index: index(rewrite, target_column, Keyword.get(spec, :index)),
      to: to,
      to_arity: arity,
      to_params: params,
      target_header: header,
      mode: options.mode,
      writing_key: options.writing_key,
      batch_size: options.batch_size,
      sample: options.sample,
      on_error: options.on_error,
      prefix: options.prefix,
      checkpoint: options.checkpoint,
      checkpoint_table: options.checkpoint_table,
      only_scopes: options.only_scopes,
      except_scopes: options.except_scopes,
      progress: options.progress
    }
  end

  # ADR-0004 decision 3a's second behaviour. Raised rather than reported,
  # and raised from the pass construction so that a plan whose third field is
  # unacknowledged never starts rewriting its first: this is a run that cannot
  # start, and an empty report would not improve it. Only fields in scope are
  # checked, because `only:` has already narrowed what this run would write.
  @spec writable!(module(), atom(), keyword(), options()) :: :ok
  defp writable!(schema, field, spec, %{mode: :write}) do
    unverifiable? =
      Keyword.fetch!(spec, :source_authenticated) == false and
        Keyword.fetch!(spec, :validate) == nil

    if unverifiable?, do: raise(ArgumentError, unvalidated_write_message(schema, field))

    :ok
  end

  defp writable!(_schema, _field, _spec, _options), do: :ok

  @spec key!(module()) :: Keyset.key()
  defp key!(schema) do
    case Keyset.primary_key(schema) do
      {:ok, key} -> key
      {:error, message} -> raise ArgumentError, message
    end
  end

  # A scope filter is a `where` on the scope column (decision 11), so a
  # rewrite that resolves its scope any other way has no column to filter on.
  # Refused rather than ignored: a run that quietly visited every scope of a
  # `scope :none` rewrite while the operator believed it was scoped to one is
  # the failure the filter exists to prevent.
  @spec scope_column!(Plan.rewrite(), options()) :: atom() | nil
  defp scope_column!(%{scope: {:column, column}}, _options), do: column

  defp scope_column!(rewrite, options) do
    if filtering?(options) do
      raise ArgumentError, unfilterable_message(rewrite.schema, rewrite.scope)
    end

    nil
  end

  @spec filtering?(options()) :: boolean()
  defp filtering?(options), do: options.only_scopes != nil or options.except_scopes != []

  # The two refusals a rotation forces (ADR-0002's "the rotation pass"), both
  # of them knowable only here: the vault's context profile, and whether this
  # package can read a header claim out of the target, are facts about the
  # resolved declaration rather than about the option list. That is why the
  # option-shape half of the scope rule lives in `options!/1` and this half
  # lives beside `unfilterable_message/2`.
  #
  # The first is the scope rule. A scope's wrapping key name belongs to one
  # scope, so one literal name compared against another scope's rows would
  # classify every one of them migratable: a `:scoped`-profile vault needs
  # `only_scopes:` naming exactly one scope, and a `:single`-profile one,
  # whose scope holds a single key holder already, needs no scope filter and
  # permits none.
  #
  # The second is the probe rule. A target this package cannot read a header
  # claim out of takes the load attempt, and the load attempt answers "already
  # in the target state" for every row of a rotation by A12 - the silence this
  # option exists to remove. Refused for the whole pass rather than tolerated
  # one field at a time.
  @spec rotatable!(module(), atom(), Pass.target_header() | nil, atom() | nil, options()) :: :ok
  defp rotatable!(_schema, _field, _header, _profile, %{writing_key: nil}), do: :ok

  defp rotatable!(schema, field, nil, _profile, _options) do
    raise ArgumentError, unreadable_rotation_message(schema, field)
  end

  defp rotatable!(schema, _field, _header, :scoped, %{only_scopes: nil}) do
    raise ArgumentError, unscoped_rotation_message(schema)
  end

  defp rotatable!(schema, _field, _header, :single, options) do
    if filtering?(options), do: raise(ArgumentError, filtered_rotation_message(schema))

    :ok
  end

  defp rotatable!(_schema, _field, _header, _profile, _options), do: :ok

  # -- the source type ------------------------------------------------------

  # The other half of decision 3, and the half the record's context-change
  # case rests on: a `from:` that is one of this package's own types is read
  # with *its* params, not with the identifying map an unknown legacy reader
  # gets. The map is right for a host's own legacy module, which is the only
  # thing decision 3 was ever describing, and wrong for one of ours: these
  # types read `:vault`, `:context` and `:legacy` off their params, and the
  # `:scope` they read is a resolution strategy rather than one row's scope
  # selector.
  #
  # The params travel in the resolution rather than in the per-row map because
  # `Encryptor.Ecto.Migrator.Source.load/3` merges the resolution over the
  # per-field map: the adapter's own keys still win, a foreign `from:` still
  # sees exactly what it saw before, and nothing is decided per row.
  #
  # The scope is replaced the way `target_params/3` replaces it, and for the
  # same reason: a pass supplies the scope explicitly, per row, and a source
  # type reading the ambient process scope would open the wrong key or none.
  @spec source!(keyword(), Plan.rewrite(), atom()) :: Source.resolved()
  defp source!(spec, rewrite, column) do
    {source, resolved} = Keyword.fetch!(spec, :source)

    case source_params(Keyword.fetch!(spec, :from), rewrite, column) do
      nil -> {source, resolved}
      ours -> {source, Map.merge(ours, resolved)}
    end
  end

  # `nil` for everything that is not provably one of ours - the same answer,
  # for the same reason, as `Encryptor.Ecto.Migrator.Source.vault_backed?/2`
  # gives the plan at compile time, including for an `init/1` that raises.
  #
  # The params are the source column's own frozen params when the schema
  # declares that column with `from:`, pins at the field included, and the
  # `from:` module's own `init/1` otherwise (ADR-0002's Amendment of
  # 2026-12-10, rules 1 and 2). The otherwise is the old declaration of an
  # in-place edit, which is a module of its own the schema no longer names.
  @spec source_params(module(), Plan.rewrite(), atom()) :: map() | nil
  defp source_params(from, rewrite, column) do
    case declared_params(rewrite.schema, column, from) do
      {:ok, params} ->
        ours_or_nil(params, rewrite)

      :error ->
        if Code.ensure_loaded?(from) and function_exported?(from, :init, 1) do
          ours_or_nil(from.init(schema: rewrite.schema, field: column), rewrite)
        end
    end
  rescue
    _exception -> nil
  end

  @spec ours_or_nil(term(), Plan.rewrite()) :: map() | nil
  defp ours_or_nil(params, rewrite) do
    if ours?(params), do: Map.put(params, :scope, resolver(rewrite.scope))
  end

  # -- a folded blind index -------------------------------------------------

  # ADR-0004's Note of 2026-09-24 (Q1): the declaration a folded index is
  # computed through, resolved once per pass. The plan compiled only because
  # the declaration exists (`Encryptor.Ecto.Migration`'s `validate_index!/4`),
  # so `fetch!/3` here raises only for a plan compiled against a schema that
  # has since lost it - a run that cannot start.
  #
  # The params are the encrypted field's own, with the scope replaced by the
  # plan's strategy for the reason `target_params/3` replaces it: the field's
  # declared strategy reads a process scope the migrator never sets
  # (`Encryptor.Ecto.Migrator.RowScope`), so an index computed through it
  # would raise `Encryptor.Ecto.MissingScopeError` on every row. The value is
  # then `Encryptor.Ecto.BlindIndex.put_index/3`'s, computed by the same
  # function over the same declaration.
  @spec index(Plan.rewrite(), atom(), atom() | nil) :: Pass.index() | nil
  defp index(_rewrite, _target_column, nil), do: nil

  defp index(rewrite, target_column, column) do
    declaration = Declaration.fetch!(rewrite.schema, target_column, column)

    params =
      declaration
      |> Declaration.field_params!()
      |> Map.put(:scope, resolver(rewrite.scope))

    %{column: column, declaration: declaration, params: params}
  end

  # -- the target type ------------------------------------------------------

  # The migrator constructs both sides' params itself (decision 3), which is
  # what lets a plan name one of this package's own types on either side: each
  # side's params come from the declaration that side names, so the two differ
  # exactly when the two declarations do. An in-place declaration edit is
  # therefore two declarations rather than one module named twice (decision 3
  # as amended 2026-09-13). Where the schema declares a side's column with the
  # module the plan names for it, that declaration is the field's own, read
  # from the schema with any pin written at the field (decision 3 as amended
  # 2026-12-10); `target_params/3` and `source_params/3` take that step first.
  # The scope is replaced by the plan's own strategy: a `scope_from` rewrite
  # resolves per row through `Encryptor.Ecto.Migrator.RowScope`, never through
  # the process scope the type would otherwise read.
  @spec target!(module(), Plan.rewrite(), atom()) :: {1 | 3, term()}
  defp target!(to, rewrite, target_column) do
    _loaded = Code.ensure_loaded(to)

    cond do
      function_exported?(to, :load, 3) -> {3, target_params(to, rewrite, target_column)}
      function_exported?(to, :load, 1) -> {1, nil}
      true -> raise ArgumentError, unwritable_target_message(rewrite.schema, to)
    end
  end

  # The target's `:legacy` reader is dropped from the params the pass holds.
  # The runbook's `to:` is the host's own type module, which carries `legacy:`
  # for the whole migration window, and a load attempt through it answers a
  # legacy row through the legacy reader - so every probe that takes the load
  # attempt (`verify/2` always does) would call an unmigrated row already in
  # the target state. The dump is unaffected: it has no legacy arm.
  #
  # The params are the target column's own frozen params when the schema
  # declares that column with `to:`, and `to:`'s own `init/1` with the schema
  # and the column otherwise (ADR-0002's Amendment of 2026-12-10, rules 1, 2
  # and 4). A foreign parameterized `to:` the schema declares gets its params
  # as the schema froze them and nothing here rewrites them.
  @spec target_params(module(), Plan.rewrite(), atom()) :: term()
  defp target_params(to, rewrite, target_column) do
    params =
      case declared_params(rewrite.schema, target_column, to) do
        {:ok, params} -> params
        :error -> to.init(schema: rewrite.schema, field: target_column)
      end

    if ours?(params) do
      params
      |> Map.put(:scope, resolver(rewrite.scope))
      |> Map.put(:legacy, nil)
    else
      params
    end
  end

  # ADR-0002 decision 5's probe short-circuit, resolved once per pass: what a
  # message this field's target writes says about itself, keylessly (A9, and
  # `Encryptor.Ecto.Migrator.Pass`'s "Two ways to probe"). The vault's static
  # pairs and its algorithm suite are the half of it that is knowable without
  # a key, and both live in the frozen configuration, so this is the one place
  # that reads them - a probe that read them per row would be asking a
  # supervised process a question whose answer cannot change while the pass
  # runs. The other half, the wrapping key the header names, is not knowable
  # from configuration at all and the pass proves it per batch instead.
  #
  # `nil` is the fallback to the load attempt and has three causes, none of
  # them an error here: a target that is not one of ours, a target that is a
  # plain arity-1 `Ecto.Type`, and a vault that is not running yet. The third
  # is deliberate rather than tolerated: `run/2` does not require the vault at
  # build time, the dump will raise soon enough if it is genuinely down, and a
  # pass that refused to start would be this function inventing a lifecycle
  # check ADR-0002 does not give it.
  #
  # The vault's required keys are read from the same configuration, because
  # the engine binds a required pair to a message without storing it in the
  # header (encryptor 0.8.0 on aws_encryption_sdk 1.1; a message written
  # earlier stores it), so which of the declared pairs a header may leave out
  # is a fact about the vault. `:shared_proof?` is computed here too, from the
  # `from:` side's declaration when it is one of ours: see
  # `shared_proof?/3`.
  @spec target_header(1 | 3, term(), map() | nil) :: Pass.target_header() | nil
  defp target_header(1, _params, _from_params), do: nil

  defp target_header(3, params, from_params) do
    with true <- ours?(params),
         {:ok, config} <- params.vault.config() do
      context = Map.merge(config.static_encryption_context, Binary.declared_context(params))

      %{
        context: context,
        scope_ref?: params.scope != :none,
        suite: config.algorithm_suite_id,
        required: config.required_keys,
        shared_proof?: shared_proof?(context, config.required_keys, from_params)
      }
    else
      _no_header -> nil
    end
  end

  # Whether one load's proof may carry a header claim that leaves a required
  # pair unstored to the rest of the batch (`Encryptor.Ecto.Migrator.Pass`'s
  # "A required pair the header does not store"). A claim like that compares
  # every pair the header stores and none of the ones it leaves out, so two
  # rows under one wrapping key can make the same claim while binding
  # different values for an unstored pair - and only a load can tell them
  # apart. The rows that could do that in this column are the `from:` side's,
  # so the proof is shared in one case only: the `from:` side is one of this
  # package's declarations and binds every required key to the value the
  # target binds it to. A `from:` side that is not one of this package's
  # declarations cannot be compared: a host's own type may write messages of
  # this format through the same vault and bind a required key its own way,
  # and on the 1.0.x engine those rows stored the pair and were rewritten, so
  # sharing the proof with them would leave them unrewritten. Such a `from:`
  # is treated as disagreeing, and so is a `from:` declaration of ours whose
  # vault is not running: every such claim then takes its own load.
  @spec shared_proof?(map(), [String.t()], map() | nil) :: boolean()
  defp shared_proof?(_context, _required, nil), do: false

  defp shared_proof?(context, required, from_params) do
    case from_params.vault.config() do
      {:ok, from_config} ->
        from_context =
          Map.merge(from_config.static_encryption_context, Binary.declared_context(from_params))

        Enum.all?(required, &(Map.fetch(from_context, &1) == Map.fetch(context, &1)))

      _not_running ->
        false
    end
  end

  # The context profile of the vault this field's target writes through, read
  # at the same point and from the same frozen configuration as
  # `target_header/3`, for the one caller that needs it: `rotatable!/5`'s scope
  # rule is a question about how many key holders the vault's scope holds,
  # which is exactly what the profile says (`Encryptor.Vault.Config`'s
  # `:context_profile`). `nil` has the same three causes the header's `nil`
  # has, and the header refusal reaches those fields first.
  @spec vault_profile(1 | 3, term()) :: Encryptor.Vault.Config.profile() | nil
  defp vault_profile(1, _params), do: nil

  defp vault_profile(3, params) do
    with true <- ours?(params),
         {:ok, config} <- params.vault.config() do
      config.context_profile
    else
      _no_profile -> nil
    end
  end

  # A foreign `Ecto.ParameterizedType` gets its own params untouched: its
  # `:scope` key, if it has one, means whatever that module decided it means,
  # and writing ours over it would be this package reaching into a contract it
  # does not own.
  #
  # Recognised by the frozen params rather than by the
  # `__encryptor_ecto__/1` marker `Encryptor.Ecto.Declarations` uses. Every
  # field type this package ships defines that marker (the `__using__` of
  # `Encryptor.Ecto.Binary`, `Encryptor.Ecto.Map`, `Encryptor.Ecto.Scalar` and
  # `Encryptor.Ecto.String` each do), but it says only that a field is
  # encrypted, not what it froze. The shape checked here is the whole of what
  # `Encryptor.Ecto.Binary.init/2` freezes - six keys, `:vault` and `:legacy`
  # among them - which an unrelated parameterized type does not carry by
  # accident.
  @our_params [:vault, :scope, :context, :table, :column, :legacy]

  @spec ours?(term()) :: boolean()
  defp ours?(params) when is_map(params),
    do: Enum.all?(@our_params, &Map.has_key?(params, &1))

  defp ours?(_params), do: false

  @spec resolver(Plan.scope()) :: module() | :none
  defp resolver({:column, _column}), do: RowScope
  defp resolver(:none), do: :none
  defp resolver(module) when is_atom(module), do: module

  # -- the schema's own declaration -------------------------------------------

  # ADR-0002's Amendment of 2026-12-10, rule 1: a side's params are the schema
  # field's own frozen params when the schema declares that column with the
  # module the plan names for the side. A pin written at the field lives only
  # there - Ecto freezes it into these params when the field is declared - so
  # this is the one read that sees it. `:error` is rule 2's fallback: the
  # schema declares the column with another module, or not at all.
  @spec declared_params(module(), atom(), module()) :: {:ok, term()} | :error
  defp declared_params(schema, column, module) do
    case schema.__schema__(:type, column) do
      {:parameterized, {^module, params}} -> {:ok, params}
      _other -> :error
    end
  end

  # Whether the schema declares the column with `module` at all, for the
  # warning below: a plain `Ecto.Type` is declared by its bare module name,
  # and has no params to take.
  @spec declared_with?(module(), atom(), module()) :: boolean()
  defp declared_with?(schema, column, module) do
    case schema.__schema__(:type, column) do
      ^module -> true
      {:parameterized, {^module, _params}} -> true
      _other -> false
    end
  end

  # The Amendment's rule 3 (ruled by the operator, 2026-12-10): a
  # `mode: :write` pass keeps the fallback and logs one warning line, at its
  # start, for each field whose target column the schema does not declare
  # with the plan's `to:` module. The line names the schema and the column
  # and nothing else - no scope, no key, no row. A dry run and `verify/2`
  # write nothing, so they say nothing.
  @spec warn_undeclared([Pass.t()], options()) :: :ok
  defp warn_undeclared(passes, %{mode: :write}) do
    for pass <- passes, not declared_with?(pass.schema, pass.target_column, pass.to) do
      Logger.warning(undeclared_target_message(pass.schema, pass.target_column))
    end

    :ok
  end

  defp warn_undeclared(_passes, _options), do: :ok

  # -- the options ----------------------------------------------------------

  @spec options!(term()) :: options()
  defp options!(opts) do
    opts = keyword!(opts)
    unknown!(opts)

    options = %{
      mode: mode!(opts),
      batch_size: batch_size!(opts),
      sample: :all,
      resume: boolean!(opts, :resume, false),
      prefix: prefix!(opts),
      checkpoint: one_of!(opts, :checkpoint, [:table, :none], :table),
      checkpoint_table: checkpoint_table!(opts),
      on_error: one_of!(opts, :on_error, [:halt, :continue], :halt),
      only_scopes: scopes!(opts, :only_scopes, nil),
      except_scopes: scopes!(opts, :except_scopes, []),
      only: only!(opts),
      writing_key: writing_key!(opts),
      progress: progress!(opts)
    }

    if options.checkpoint == :none and options.resume do
      raise ArgumentError, resume_without_checkpoint_message()
    end

    # The half of the rotation scope rule that is a fact about the option list:
    # whatever the vault's profile turns out to be, a scope filter given
    # beside `writing_key:` names exactly one scope or it is wrong, because
    # one literal key name belongs to one key holder. Which of "one" and "none"
    # a given vault requires is `rotatable!/5`'s.
    if options.writing_key != nil and is_list(options.only_scopes) and
         length(options.only_scopes) != 1 do
      raise ArgumentError, rotation_scopes_message(options.only_scopes)
    end

    options
  end

  # A verification borrows the run's option map so that `pass!/5` stays one
  # function: everything below `:sample` and `:prefix` is fixed here rather
  # than offered, and each value is fixed for a reason the moduledoc gives.
  @spec verify_options!(term()) :: options()
  defp verify_options!(opts) do
    opts = keyword!(opts)

    case Keyword.keys(opts) -- @verify_options do
      [] -> :ok
      unknown -> raise ArgumentError, unknown_verify_options_message(unknown)
    end

    %{
      mode: :verify,
      batch_size: 500,
      sample: sample!(opts),
      resume: false,
      prefix: prefix!(opts),
      # Redundant with `Pass`'s read-only arm for `:verify`, and kept: the two
      # say different things. That arm says a verification opens no
      # transaction; this says a verification has no checkpoint, which is also
      # why it needs no checkpoint table and runs no preflight for one.
      checkpoint: :none,
      checkpoint_table: Checkpoint.default_table(),
      on_error: :continue,
      only_scopes: nil,
      except_scopes: [],
      only: nil,
      # A verification cannot use it: it takes the load attempt by design and
      # the outgoing key version loads (A12), so a rotation's acceptance check
      # is a second dry run carrying the option rather than this function.
      writing_key: nil,
      progress: fn _report -> :ok end
    }
  end

  @spec sample!(keyword()) :: sample()
  defp sample!(opts) do
    case Keyword.get(opts, :sample, :all) do
      :all -> :all
      size when is_integer(size) and size > 0 -> size
      other -> raise ArgumentError, bad_sample_message(other)
    end
  end

  @spec keyword!(term()) :: keyword()
  defp keyword!(opts) do
    if Keyword.keyword?(opts) do
      opts
    else
      raise ArgumentError, "Encryptor.Ecto.Migrator.run/2 expects a keyword list of options"
    end
  end

  @spec unknown!(keyword()) :: :ok
  defp unknown!(opts) do
    case Keyword.keys(opts) -- @known_options do
      [] -> :ok
      unknown -> raise ArgumentError, unknown_options_message(unknown)
    end
  end

  @spec mode!(keyword()) :: mode()
  defp mode!(opts) do
    case Keyword.fetch(opts, :mode) do
      {:ok, mode} when mode in [:dry_run, :write] -> mode
      {:ok, other} -> raise ArgumentError, bad_mode_message(other)
      :error -> raise ArgumentError, missing_mode_message()
    end
  end

  @spec batch_size!(keyword()) :: pos_integer()
  defp batch_size!(opts) do
    case Keyword.get(opts, :batch_size, 500) do
      size when is_integer(size) and size > 0 ->
        size

      other ->
        raise ArgumentError, "batch_size: expects a positive integer, got #{inspect(other)}"
    end
  end

  @spec boolean!(keyword(), atom(), boolean()) :: boolean()
  defp boolean!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_boolean(value) -> value
      other -> raise ArgumentError, "#{key}: expects true or false, got #{inspect(other)}"
    end
  end

  @spec prefix!(keyword()) :: String.t() | nil
  defp prefix!(opts) do
    case Keyword.get(opts, :prefix) do
      nil -> nil
      prefix when is_binary(prefix) and prefix != "" -> prefix
      other -> raise ArgumentError, "prefix: expects a non-empty string, got #{inspect(other)}"
    end
  end

  @spec checkpoint_table!(keyword()) :: String.t()
  defp checkpoint_table!(opts) do
    case Keyword.get(opts, :checkpoint_table, Checkpoint.default_table()) do
      table when is_binary(table) and table != "" ->
        table

      other ->
        raise ArgumentError, "checkpoint_table: expects a table name, got #{inspect(other)}"
    end
  end

  @spec one_of!(keyword(), atom(), [atom()], atom()) :: atom()
  defp one_of!(opts, key, allowed, default) do
    value = Keyword.get(opts, key, default)

    if value in allowed do
      value
    else
      raise ArgumentError, "#{key}: expects one of #{inspect(allowed)}, got #{inspect(value)}"
    end
  end

  @spec scopes!(keyword(), atom(), [String.t()] | nil) :: [String.t()] | nil
  defp scopes!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      nil ->
        nil

      list when is_list(list) ->
        assert_scope_list!(list, key)

      other ->
        raise ArgumentError, "#{key}: expects a list of scope identifiers, got #{inspect(other)}"
    end
  end

  @spec assert_scope_list!([term()], atom()) :: [String.t()]
  defp assert_scope_list!(list, key) do
    if Enum.all?(list, &is_binary/1) do
      list
    else
      raise ArgumentError, "#{key}: expects a list of scope identifiers as strings"
    end
  end

  @spec only!(keyword()) :: [{module(), [atom()]}] | nil
  defp only!(opts) do
    case Keyword.get(opts, :only) do
      nil -> nil
      list when is_list(list) -> assert_only!(list)
      other -> raise ArgumentError, only_message(other)
    end
  end

  @spec assert_only!([term()]) :: [{module(), [atom()]}]
  defp assert_only!(list) do
    valid? =
      Enum.all?(list, fn
        {schema, fields} when is_atom(schema) and is_list(fields) -> Enum.all?(fields, &is_atom/1)
        _other -> false
      end)

    if valid?, do: list, else: raise(ArgumentError, only_message(list))
  end

  @spec writing_key!(keyword()) :: String.t() | nil
  defp writing_key!(opts) do
    case Keyword.get(opts, :writing_key) do
      nil -> nil
      name when is_binary(name) and name != "" -> name
      other -> raise ArgumentError, bad_writing_key_message(other)
    end
  end

  @spec progress!(keyword()) :: (Report.t() -> any())
  defp progress!(opts) do
    case Keyword.get(opts, :progress, fn _report -> :ok end) do
      fun when is_function(fun, 1) ->
        fun

      other ->
        raise ArgumentError, "progress: expects a one-argument function, got #{inspect(other)}"
    end
  end

  # -- preflight ------------------------------------------------------------

  # The checkpoint table is checked in **both** modes, so that a dry run is a
  # rehearsal of the whole thing rather than of everything except the part
  # that stops the real run on its first batch (ADR-0002 decision 9 and
  # proposed amendment 5).
  @spec preflight!(module(), options()) :: :ok
  defp preflight!(_repo, %{checkpoint: :none}), do: :ok

  defp preflight!(repo, options) do
    case Checkpoint.preflight(repo, options.checkpoint_table) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, message
    end
  end

  # -- the messages ---------------------------------------------------------

  defp missing_mode_message do
    "Encryptor.Ecto.Migrator.run/2 requires `mode:`, and there is no default " <>
      "(ADR-0002 decision 7): `mode: :dry_run` rehearses the whole pass and " <>
      "discards every write, `mode: :write` performs it. Making dry-run the " <>
      "default would train operators to add a flag they stop reading; making " <>
      "write the default would put an irreversible pass one typo away."
  end

  defp bad_mode_message(given) do
    "mode: expects :dry_run or :write, got #{inspect(given)}."
  end

  defp resume_without_checkpoint_message do
    "`checkpoint: :none` and `resume: true` cannot be combined: resuming " <>
      "from a checkpoint that was never written is a request with no " <>
      "meaning. Without a checkpoint every run is a full scan, which " <>
      "probe-first idempotence (ADR-0002 decision 5) makes correct."
  end

  defp unknown_options_message(unknown) do
    "Encryptor.Ecto.Migrator.run/2 was given unknown options " <>
      "#{inspect(unknown)}. Known options: #{inspect(@known_options)}."
  end

  defp unknown_verify_options_message(unknown) do
    "Encryptor.Ecto.Migrator.verify/2 was given unknown options " <>
      "#{inspect(unknown)}. Known options: #{inspect(@verify_options)}. A " <>
      "verification is read-only and takes no mode, no checkpoint and no " <>
      "resume (ADR-0002 decision 10); `run/2` is the function with the rest " <>
      "of them."
  end

  defp bad_sample_message(given) do
    "sample: expects :all or a positive integer of rows per field, got " <>
      "#{inspect(given)}. `:all` visits the whole scope and is the acceptance " <>
      "test; an integer draws that many rows at random and is the drift check."
  end

  defp only_message(given) do
    "only: expects a list of `{Schema, [:field, :field]}` pairs, got " <>
      "#{inspect(given)}."
  end

  defp unfilterable_message(schema, scope) do
    "a scope filter was given, but `rewrite #{inspect(schema)}` resolves " <>
      "its scope as #{inspect(scope)} rather than from a column, so there " <>
      "is nothing to filter on. `only_scopes:` and `except_scopes:` are a " <>
      "`where` on the scope column (ADR-0002 decision 11); narrow the run " <>
      "with `only:` instead, or give the rewrite a `scope_from`."
  end

  defp bad_writing_key_message(given) do
    "writing_key: expects a single wrapping key name as a non-empty string, " <>
      "got #{inspect(given)}. It is the name the rows in scope are supposed " <>
      "to claim - the one the operator minted for this rotation - and it is " <>
      "compared against every encrypted data key the header names."
  end

  defp rotation_scopes_message(given) do
    "writing_key: was given with `only_scopes: #{inspect(given)}`, and a " <>
      "scope filter beside it names exactly one scope. One literal wrapping " <>
      "key name belongs to one key holder, so comparing it against a second " <>
      "scope's rows would classify every one of them migratable and rewrite " <>
      "them for nothing."
  end

  defp unscoped_rotation_message(schema) do
    "writing_key: was given for a rewrite of #{inspect(schema)} whose target " <>
      "rides a `:scoped`-profile vault, so `only_scopes:` naming exactly one " <>
      "scope is required with it. A scope's wrapping key name belongs to " <>
      "that scope alone; a pass comparing it against every scope's rows " <>
      "would classify all of them migratable."
  end

  defp filtered_rotation_message(schema) do
    "writing_key: was given for a rewrite of #{inspect(schema)} whose target " <>
      "rides a `:single`-profile vault, together with a scope filter. That " <>
      "vault's scope holds one key holder already, so the rotation needs no " <>
      "scope filter and takes none. Narrow the run with `only:` instead."
  end

  defp unreadable_rotation_message(schema, field) do
    "writing_key: was given, and #{inspect(schema)}.#{field} has a target " <>
      "this package cannot read a header claim out of - a plain `Ecto.Type`, " <>
      "someone else's parameterized type, or a vault that is not running - so " <>
      "its probe is the load attempt. The load attempt cannot answer the " <>
      "rotation question: the outgoing key version still decrypts (ADR-0002 " <>
      "A12), so every row of that field would be counted already in the " <>
      "target state and rewritten never. Narrow the run with `only:` to the " <>
      "fields whose target is one of this package's own types."
  end

  defp unvalidated_write_message(schema, field) do
    "#{inspect(schema)}.#{field} declares `source_authenticated: false`, so " <>
      "`mode: :write` is refused for it without a `validate:` (ADR-0004 " <>
      "decision 3a). Its legacy cipher has no authentication tag: a wrong " <>
      "key or a corrupt row decrypts to something rather than failing, and " <>
      "the pass would re-encrypt that something into authenticated storage " <>
      "permanently. Declare `validate:` with the host's own check on the " <>
      "loaded value - a kept legacy hash column is the strongest one " <>
      "available (decision 3c) - or narrow the run with `only:`. " <>
      "`mode: :dry_run` and `verify/2` need neither and are how this field " <>
      "is inspected first."
  end

  defp unwritable_target_message(schema, to) do
    "`rewrite #{inspect(schema)}` names #{inspect(to)} as a `to:` type, but " <>
      "that module exports neither `load/3` nor `load/1` here. A plan that " <>
      "compiled cannot normally reach this: check that the module is in the " <>
      "release the pass is running from."
  end

  defp undeclared_target_message(schema, column) do
    "Encryptor.Ecto.Migrator: #{inspect(schema)}.#{column} is not declared with " <>
      "the plan's `to:` module, so this pass writes it under that module's own " <>
      "declaration and a table or column pinned at the field is not used"
  end
end
