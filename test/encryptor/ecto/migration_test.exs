defmodule Encryptor.Ecto.MigrationTest do
  use ExUnit.Case, async: true

  alias Encryptor.Ecto.Migrator.Plan
  alias Encryptor.Ecto.Migrator.Source
  alias Encryptor.Ecto.TestChecks
  alias Encryptor.Ecto.TestEnginePlans
  alias Encryptor.Ecto.TestPlans
  alias Encryptor.Ecto.TestSchemas.Card

  doctest Encryptor.Ecto.Migration

  defmodule ReadOnlyTarget do
    @moduledoc "Loads at arity 3 and cannot dump - a half-written target."

    def init(opts), do: Map.new(opts)
    def type(_params), do: :binary
    def cast(value, _params), do: {:ok, value}
    def load(value, _loader, _params), do: {:ok, value}
  end

  defmodule SecondCallRaises do
    @moduledoc """
    A vault-backed type whose `init/1` answers the frozen map once per process
    and raises on every call after the first: the shape a plan sees when the
    host's `init/1` is impure.
    """

    def init(opts) do
      case Process.get({__MODULE__, :calls}, 0) do
        0 ->
          Process.put({__MODULE__, :calls}, 1)

          opts
          |> Map.new()
          |> Map.merge(%{
            vault: Encryptor.Ecto.TestVaults.Merchant,
            scope: :none,
            context: [],
            table: "cards",
            column: "pan",
            legacy: Encryptor.Ecto.TestLegacy.Binary
          })

        _later ->
          raise "init/1 is not repeatable"
      end
    end

    def type(_params), do: :binary
    def cast(value, _params), do: {:ok, value}
    def load(value, _loader, _params), do: {:ok, value}
    def dump(value, _dumper, _params), do: {:ok, value}
  end

  defmodule SecondCallAnswersNothing do
    @moduledoc """
    `SecondCallRaises`'s sibling: every call after the first answers `nil`
    where the frozen map belongs.
    """

    def init(opts) do
      case Process.get({__MODULE__, :calls}, 0) do
        0 ->
          Process.put({__MODULE__, :calls}, 1)
          SecondCallRaises.init(opts)

        _later ->
          nil
      end
    end

    def type(_params), do: :binary
    def cast(value, _params), do: {:ok, value}
    def load(value, _loader, _params), do: {:ok, value}
    def dump(value, _dumper, _params), do: {:ok, value}
  end

  defmodule PlainTarget do
    @moduledoc "A plain `Ecto.Type` target: loads and dumps at arity 1."

    def type, do: :binary
    def cast(value), do: {:ok, value}
    def load(value), do: {:ok, value}
    def dump(value), do: {:ok, value}
  end

  # A plan module compiled from source, so a refusal is observable as the
  # `CompileError` a host would see. Each gets a unique name: a redefinition
  # warning would be noise, and a leftover module from an earlier test would
  # make the next one's failure depend on the order they ran in.
  defp compile(source) do
    Code.compile_string(source, "plan.ex")
  end

  defp compile_plan(body, use_opts \\ "repo: Encryptor.Ecto.TestRepo") do
    use_line =
      case use_opts do
        "" -> "use Encryptor.Ecto.Migration"
        opts -> "use Encryptor.Ecto.Migration, #{opts}"
      end

    compile("""
    defmodule #{unique_name()} do
      #{use_line}
    #{body}
    end
    """)
  end

  defp compile_rewrite(body, schema \\ "Encryptor.Ecto.TestSchemas.Card") do
    compile_plan("""
      rewrite #{schema} do
    #{body}
      end
    """)
  end

  defp unique_name do
    "Encryptor.Ecto.MigrationTest.Generated#{System.unique_integer([:positive])}"
  end

  defp refusal(fun) do
    fun |> assert_compile_error() |> Exception.message()
  end

  defp assert_compile_error(fun) do
    assert_raise CompileError, fun
  end

  describe "the compiled plan" do
    # Sabotage: `__before_compile__`'s `Enum.reverse(rewrites)` dropped - the
    # accumulated attribute is in reverse declaration order, so a plan read
    # its schemas backwards.
    test "carries the repo and the rewrites in declaration order" do
      assert %Plan{repo: Encryptor.Ecto.TestRepo, rewrites: [card, signup]} =
               TestPlans.Cloak.__plan__()

      assert card.schema == Card
      assert signup.schema == Encryptor.Ecto.TestSchemas.Signup
    end

    # Sabotage: `__close__`'s `Enum.reverse(rewrite.fields)` dropped - the
    # fields came back reversed, and the report would name them in an order
    # the plan does not.
    test "carries the fields of a rewrite in declaration order" do
      %Plan{rewrites: [rewrite, _signup]} = TestPlans.Cloak.__plan__()

      assert [{:pan, _pan}, {:notes, _notes}] = rewrite.fields
    end

    # Sabotage: `scope_from/1` quoting `unquote(column)` instead of
    # `{:column, unquote(column)}` - red before the suite ran, because the
    # fixture plan is compiled by the compiler and a bare atom reaches the
    # resolver-module arm, which refuses it.
    test "records scope_from as the column to read off each row" do
      %Plan{rewrites: [rewrite, _signup]} = TestPlans.Cloak.__plan__()

      assert rewrite.scope == {:column, :merchant_id}
    end

    # Sabotage: `validate_scope!(:none, ...)` returning something other than
    # `:none` - a global field would be resolved as if it named a resolver.
    test "records scope :none as declared" do
      %Plan{rewrites: [rewrite]} = TestPlans.SameModuleBothSides.__plan__()

      assert rewrite.scope == :none
    end

    # Sabotage: `validate_scope!/3`'s module arm returning `:none` - a host
    # resolver was silently replaced by "this field is global".
    test "records a resolver module as declared" do
      %Plan{rewrites: [rewrite]} = TestPlans.Adoption.__plan__()

      assert rewrite.scope == Encryptor.Ecto.TestResolvers.Fixed
    end

    # Sabotage: the field spec's `source:` entry dropped - the plan compiled
    # and the resolution ADR-0004 decision 2 fixes at compile time was gone.
    test "carries the source resolve!/2 decided for the from: module" do
      %Plan{rewrites: [rewrite, _signup]} = TestPlans.Cloak.__plan__()
      {:pan, spec} = List.keyfind(rewrite.fields, :pan, 0)

      assert spec[:from] == Encryptor.Ecto.TestSources.LegacyType
      assert spec[:to] == Encryptor.Ecto.TestTypes.Pan
      assert spec[:into] == nil

      assert spec[:source] ==
               {Source.EctoType,
                %{source_module: Encryptor.Ecto.TestSources.LegacyType, source_arity: 1}}
    end

    # Sabotage: `validate_into!/3`'s atom arm returning `nil` - the backfill
    # leg wrote back over the plaintext column it read.
    test "carries into: as the target column of a backfill" do
      %Plan{rewrites: [rewrite]} = TestPlans.Adoption.__plan__()
      {:email, spec} = List.keyfind(rewrite.fields, :email, 0)

      assert spec[:into] == :email_encrypted
      assert spec[:source] == {Encryptor.Ecto.Migrator.Source.Plaintext, %{}}
    end

    # Sabotage: the field spec's `index:` entry written as `nil` - the plan
    # compiled and the pass fell back to the two-pass path the host opted out
    # of.
    test "carries index: as the blind index column the pass folds in" do
      %Plan{rewrites: [rewrite]} = TestEnginePlans.FoldedIndex.__plan__()
      {:email, spec} = List.keyfind(rewrite.fields, :email, 0)

      assert spec[:index] == :email_index
    end

    # Sabotage: added a `from == to` refusal to `__field__` - red before the
    # suite ran, since the fixture plan stopped compiling: the data-key rotation
    # ADR-0002 decision 3 leaves expressible had become inexpressible.
    test "accepts the same module on both sides" do
      %Plan{rewrites: [rewrite]} = TestPlans.SameModuleBothSides.__plan__()
      {:pan, spec} = List.keyfind(rewrite.fields, :pan, 0)

      assert spec[:from] == spec[:to]
    end

    # Sabotage: `@behaviour` dropped from `__using__` - `__plan__/0` was still
    # defined, but nothing checked the plan module against the contract.
    test "is reachable through the behaviour" do
      assert Encryptor.Ecto.Migration in TestPlans.Cloak.__info__(:attributes)[:behaviour]
    end
  end

  describe "the use options" do
    # Sabotage: `__repo__!`'s `:error` arm returning `nil` - a plan with no
    # repo compiled, and failed when the migrator went to query.
    test "refuse a plan that names no repo" do
      message = refusal(fn -> compile_plan("", "") end)

      assert message =~ "requires `repo:`"
    end

    # Sabotage: `assert_repo!/2` returning the module unconditionally - a
    # schema named where the repo goes compiled.
    test "refuse a repo module that is not one" do
      message = refusal(fn -> compile_plan("", "repo: Encryptor.Ecto.TestSchemas.Card") end)

      assert message =~ "is not an Ecto repo"
      assert message =~ "__adapter__/0"
    end

    # Sabotage: `refuse_unknown!/4`'s `given -- known` replaced by `[]` - a
    # misspelled option was accepted and did nothing.
    test "refuse an unknown option" do
      message =
        refusal(fn -> compile_plan("", "repo: Encryptor.Ecto.TestRepo, prefix: \"x\"") end)

      assert message =~ "unknown option [:prefix]"
      assert message =~ "[:repo]"
    end

    # Sabotage: `assert_keyword!/3` returning its input - `use` with a
    # non-keyword raised a FunctionClauseError from deep inside Keyword.
    test "refuse options that are not a keyword list" do
      message = refusal(fn -> compile_plan("", ":repo") end)

      assert message =~ "expects a keyword list"
    end
  end

  describe "the rewrite block" do
    # Sabotage: `__open__`'s `__schema__/1` check inverted - a plan rewrote a
    # module with no table and failed on the first query.
    test "refuses a module that is not an Ecto schema" do
      message = refusal(fn -> compile_rewrite("    scope :none", "Encryptor.Ecto.Binary") end)

      assert message =~ "is not an Ecto schema"
      assert message =~ "__schema__/1"
    end

    # Sabotage: `__open__`'s duplicate check dropped - two rewrites of one
    # schema compiled, and their checkpoint cursors collided.
    test "refuses two rewrites of one schema" do
      message =
        refusal(fn ->
          compile_plan("""
            rewrite Encryptor.Ecto.TestSchemas.Card do
              scope :none
              field :pan, from: Encryptor.Ecto.TestTypes.Pan, to: Encryptor.Ecto.TestTypes.Pan
            end

            rewrite Encryptor.Ecto.TestSchemas.Card do
              scope :none
              field :notes, from: Encryptor.Ecto.TestTypes.Notes, to: Encryptor.Ecto.TestTypes.Notes
            end
          """)
        end)

      assert message =~ "rewritten twice"
    end

    # Sabotage: `__open__`'s nested-block refusal dropped - the inner block
    # overwrote the outer one's fields and the outer schema went unrewritten.
    test "refuses a nested rewrite" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none

              rewrite Encryptor.Ecto.TestSchemas.Signup do
                scope :none
              end
          """)
        end)

      assert message =~ "cannot contain another one"
    end

    # Sabotage: `__close__`'s empty-fields refusal dropped - a rewrite that
    # names no field compiled and silently rewrote nothing.
    test "refuses a rewrite that declares no fields" do
      message = refusal(fn -> compile_rewrite("    scope :none") end)

      assert message =~ "declares no fields"
    end

    # Sabotage: `__before_compile__`'s empty-plan refusal dropped - an empty
    # plan compiled, ran, and reported success having done nothing.
    test "refuses a plan that declares no rewrites" do
      message = refusal(fn -> compile_plan("") end)

      assert message =~ "declares no rewrites"
    end

    # Sabotage: `open!/3` returning an empty rewrite instead of raising - a
    # stray `field` outside any block was attributed to no schema.
    test "refuses a declaration outside a rewrite block" do
      message =
        refusal(fn ->
          compile_plan("  scope :none")
        end)

      assert message =~ "only be called inside a `rewrite` block"
    end
  end

  describe "the scope strategy" do
    # Sabotage: `__close__`'s `scope == nil` refusal dropped - a rewrite with
    # no scope compiled, and every row resolved under no key at all.
    test "refuses a rewrite that declares none" do
      message =
        refusal(fn ->
          compile_rewrite(
            "    field :pan, from: Encryptor.Ecto.TestTypes.Pan, to: Encryptor.Ecto.TestTypes.Pan"
          )
        end)

      assert message =~ "declares no scope"
    end

    # Sabotage: `__scope__`'s duplicate refusal dropped - the second
    # declaration silently won over the first.
    test "refuses two declarations in one rewrite" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              scope_from :merchant_id
          """)
        end)

      assert message =~ "declares a scope twice"
    end

    # Sabotage: `validate_scope!/3`'s column membership check dropped - a
    # typo'd scope column failed on row one, against production data.
    test "refuses a scope_from column the schema does not have" do
      message = refusal(fn -> compile_rewrite("    scope_from :account_id") end)

      assert message =~ "scope_from names :account_id"
      assert message =~ "merchant_id"
    end

    # Sabotage: `validate_scope!(:process, ...)`'s raise replaced by `:process` -
    # a plan compiled that would read an empty process scope for every row.
    test "refuses :process, which a release command does not have" do
      message = refusal(fn -> compile_rewrite("    scope :process") end)

      assert message =~ "ambient state"
    end

    # Sabotage: `validate_scope!/3`'s module arm returning the module without
    # the export check - a resolver that cannot resolve compiled.
    test "refuses a module that implements no resolve/2" do
      message =
        refusal(fn -> compile_rewrite("    scope Encryptor.Ecto.TestSources.NotASource") end)

      assert message =~ "resolve/2"
      assert message =~ "ScopeContext"
    end
  end

  describe "a field" do
    # Sabotage: `__field__`'s schema-membership check dropped - a misspelled
    # field compiled and the pass failed on its first query.
    test "must name a column of the schema" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pann, from: Encryptor.Ecto.TestTypes.Pan, to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "field names :pann"
      assert message =~ ":pan"
    end

    # Sabotage: `__field__`'s `List.keymember?` refusal dropped - one field
    # declared twice was rewritten twice in one pass.
    test "may not be declared twice in one rewrite" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan, from: Encryptor.Ecto.TestTypes.Pan, to: Encryptor.Ecto.TestTypes.Pan
              field :pan, from: Encryptor.Ecto.TestTypes.Pan, to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "declared twice"
    end

    # Sabotage: `required_module!/5`'s `:error` arm returning `nil` - a field
    # with no `from:` compiled, and resolve!/2 was handed nil.
    test "must name a from: module" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan, to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "declares no `from:`"
    end

    # Sabotage: the same arm - the `to:` half, which is the side that has to
    # write the rewritten bytes.
    test "must name a to: module" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan, from: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "declares no `to:`"
    end

    # Sabotage: `refuse_unknown!/4` skipped for fields - a misspelled
    # `source_authenticated:` was accepted and ignored, which is the one way
    # that option could be worse than absent.
    test "refuses an unknown option, naming the ones it knows" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestTypes.Pan,
                to: Encryptor.Ecto.TestTypes.Pan,
                source_authenticated?: false
          """)
        end)

      assert message =~ "unknown option [:source_authenticated?]"
      assert message =~ "[:from, :to, :into, :source_authenticated, :validate, :index]"
    end

    # Sabotage: `validate_into!/3`'s membership check dropped - the backfill
    # wrote to a column the table does not have.
    test "refuses an into: column the schema does not have" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestTypes.Pan,
                to: Encryptor.Ecto.TestTypes.Pan,
                into: :pan_encrypted
          """)
        end)

      assert message =~ "into: names :pan_encrypted"
    end

    # Sabotage: `validate_index!/4`'s declaration lookup replaced by `column` -
    # a plan naming an index the schema never declared compiled, and the pass
    # would have had no normalization or key derivation to compute it with.
    test "refuses an index: the schema declares no blind index for" do
      message =
        refusal(fn ->
          compile_rewrite(
            """
                scope_from :merchant_id
                field :email,
                  from: Encryptor.Ecto.TestSources.LegacyType,
                  to: Encryptor.Ecto.TestTypes.HolderName,
                  source_authenticated: true,
                  index: :nickname_index
            """,
            "Encryptor.Ecto.TestSchemas.Cardholder"
          )
        end)

      assert message =~ "`index: :nickname_index` names no blind index"
      assert message =~ "Declared over :email: :email_index"
    end

    # Sabotage: `validate_index!/4`'s non-atom arm returning the value - a
    # string reached the declaration lookup's `is_atom/1` guard instead.
    test "refuses an index: that is not a column name" do
      message =
        refusal(fn ->
          compile_rewrite(
            """
                scope_from :merchant_id
                field :email,
                  from: Encryptor.Ecto.TestSources.LegacyType,
                  to: Encryptor.Ecto.TestTypes.HolderName,
                  source_authenticated: true,
                  index: "email_index"
            """,
            "Encryptor.Ecto.TestSchemas.Cardholder"
          )
        end)

      assert message =~ "`index:` expects the name of a blind index column"
    end

    # Sabotage: `required_module!/5`'s non-atom arm returning the value - a
    # string where a module goes reached `Code.ensure_compiled/1`.
    test "refuses a from: that is not a module" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan, from: "MyApp.Legacy", to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "from: expects a module"
    end
  end

  describe "the type checks on both sides" do
    # Sabotage: the `Source.resolve!/2` call dropped from `__field__` - a
    # `from:` module that can read nothing compiled, which is exactly the
    # promise ADR-0002 decision 2 makes.
    test "refuse a from: module that can read nothing" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestSources.NotASource,
                to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "Card.pan"
      assert message =~ "load/1"
    end

    # Sabotage: `assert_target!/4`'s `and exports?(module, :dump, 3)` half
    # dropped - a target that can read but not write compiled, and the pass
    # failed after decrypting a production row.
    test "refuse a to: module that loads but cannot dump" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestTypes.Pan,
                to: Encryptor.Ecto.MigrationTest.ReadOnlyTarget
          """)
        end)

      assert message =~ "Card.pan"
      assert message =~ "cannot write the rewritten bytes"
    end

    # Sabotage: `assert_target!/4`'s arity-1 arm dropped - a plain `Ecto.Type`
    # target was refused, though it is what a host migrating between two
    # hand-rolled types names.
    test "accept a plain Ecto.Type on both sides" do
      assert [_ | _] =
               compile_rewrite("""
                   scope :none
                   field :pan,
                     from: Encryptor.Ecto.MigrationTest.PlainTarget,
                     to: Encryptor.Ecto.MigrationTest.PlainTarget,
                     source_authenticated: true
               """)
    end

    # Sabotage: `raise_at!/2` hard-coding "nofile" and 0 - the CompileError
    # pointed nowhere, and a plan of thirty fields gave no line to open.
    test "report the file and line of the offending declaration" do
      error =
        assert_compile_error(fn ->
          compile_rewrite("""
              scope :none
              field :nope, from: Encryptor.Ecto.TestTypes.Pan, to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert Exception.message(error) =~ "plan.ex:"
    end
  end

  describe "the unauthenticated-source acknowledgement" do
    # Sabotage: made `source_authenticated!/4`'s `:error` arm return `true`
    # instead of asking `vault_backed?/2` - every silent field compiled, which
    # is the state ADR-0004 Q2 was answered to end.
    test "refuses a from: this package cannot prove authenticates" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestSources.LegacyType,
                to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "Card.pan"
      assert message =~ "declares no `source_authenticated:`"
      assert message =~ "source_authenticated: true"
      assert message =~ "source_authenticated: false"
    end

    # Sabotage: made `vault_backed?/2` answer `false` for everything - the
    # same-module plan of ADR-0002 decision 3 stopped compiling, and the
    # amendment's one silent case was gone. (Red before the suite ran: the
    # `SameModuleBothSides` fixture is compiled by the compiler.)
    test "one of this package's own types needs no declaration" do
      %Plan{rewrites: [rewrite]} = TestPlans.SameModuleBothSides.__plan__()
      {:pan, spec} = List.keyfind(rewrite.fields, :pan, 0)

      assert spec[:from] == Encryptor.Ecto.TestTypes.Pan
      assert spec[:source_authenticated] == true
      assert spec[:validate] == nil
    end

    # Sabotage: made `source_authenticated!/4`'s `:error` arm ask
    # `vault_backed?/2` alone - a from: with `legacy:` set compiled silent,
    # and its unmigrated rows went through the legacy reader unacknowledged.
    test "refuses a from: of this package's own type that declares legacy:" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestTypes.PanLegacy,
                to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert message =~ "Card.pan"
      assert message =~ "declares no `source_authenticated:`"
      assert message =~ "Encryptor.Ecto.TestTypes.PanLegacy"
      assert message =~ "`legacy: Encryptor.Ecto.TestLegacy.Binary`"
      assert message =~ "source_authenticated: true"
      assert message =~ "source_authenticated: false"
    end

    # Sabotage: made `legacy_reader/3`'s `{:raised, _}` arm re-raise - the
    # second `init/1` call's failure reached the host as the type's own bare
    # exception, with no file, no line and no field.
    test "locates a from: type whose second init/1 call raises" do
      Process.delete({SecondCallRaises, :calls})

      error =
        assert_compile_error(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.MigrationTest.SecondCallRaises,
                to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert error.file == "plan.ex"
      assert error.line > 0
      message = Exception.message(error)
      assert message =~ "plan.ex:#{error.line}"
      assert message =~ "Card.pan"
      assert message =~ "Encryptor.Ecto.MigrationTest.SecondCallRaises"
      assert message =~ "init/1 is not repeatable"
      assert message =~ "source_authenticated: true"
    end

    # Sabotage: made `legacy_reader/3`'s `{:ok, other}` arm return `nil` - a
    # type whose second `init/1` call answered no frozen map compiled silent,
    # as if it declared no `legacy:` module.
    test "locates a from: type whose second init/1 call answers no frozen map" do
      Process.delete({SecondCallRaises, :calls})
      Process.delete({SecondCallAnswersNothing, :calls})

      error =
        assert_compile_error(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.MigrationTest.SecondCallAnswersNothing,
                to: Encryptor.Ecto.TestTypes.Pan
          """)
        end)

      assert error.file == "plan.ex"
      assert error.line > 0
      message = Exception.message(error)
      assert message =~ "Card.pan"
      assert message =~ "Encryptor.Ecto.MigrationTest.SecondCallAnswersNothing"
      assert message =~ "answered something other than the frozen map"
      refute message =~ "failed with"
    end

    # sabotage: second_init/2 went back to init/1 alone - init/1 without :label raised, the plan was refused.
    test "a silent from: the schema declares is read through the declared field" do
      compiled =
        try do
          {:ok,
           compile_rewrite(
             """
                 scope :none
                 field :email_encrypted,
                   from: Encryptor.Ecto.TestFieldPins.EmailLabelled,
                   to: Encryptor.Ecto.TestFieldPins.Email
             """,
             "Encryptor.Ecto.TestFieldPins.PatronLabelled"
           )}
        rescue
          error in CompileError -> {:refused, Exception.message(error)}
        end

      assert {:ok, [{plan, _bytecode}]} = compiled
      %Plan{rewrites: [rewrite]} = plan.__plan__()
      {:email_encrypted, spec} = List.keyfind(rewrite.fields, :email_encrypted, 0)
      assert spec[:source_authenticated] == true
    end

    # Sabotage: made the `legacy:` refusal fire for a declared `false` too - a
    # reverse plan that answered the question still did not compile.
    test "a from: that declares legacy: compiles once the field declares" do
      for declared <- [true, false] do
        compiled =
          try do
            {:ok,
             compile_rewrite("""
                 scope :none
                 field :pan,
                   from: Encryptor.Ecto.TestTypes.PanLegacy,
                   to: Encryptor.Ecto.TestTypes.Pan,
                   source_authenticated: #{declared}
             """)}
          rescue
            error in CompileError -> {:error, Exception.message(error)}
          end

        assert {:ok, [{module, _bytecode}]} = compiled
        %Plan{rewrites: [rewrite]} = module.__plan__()
        {:pan, spec} = List.keyfind(rewrite.fields, :pan, 0)

        assert spec[:source_authenticated] == declared
      end
    end

    # Sabotage: made the compiled spec omit `:source_authenticated` when the
    # plan declared nothing - the engine's `Keyword.fetch!/2` then failed on
    # the first pass of a plan that compiled.
    test "an undeclared field is authenticated in the compiled spec" do
      %Plan{rewrites: [rewrite, _signup]} = TestPlans.Cloak.__plan__()
      {:pan, spec} = List.keyfind(rewrite.fields, :pan, 0)

      assert spec[:source_authenticated] == true
    end

    # Sabotage: made `source_authenticated!/4` discard a declared `false` and
    # return `true` - the acknowledgement compiled away, and with it both
    # behaviours decision 3a attaches to it.
    test "carries a declared acknowledgement and its validator" do
      %Plan{rewrites: [rewrite]} = TestPlans.Adoption.__plan__()
      {:email, spec} = List.keyfind(rewrite.fields, :email, 0)

      assert spec[:source_authenticated] == false
      assert spec[:validate] == (&TestChecks.email?/1)
      assert spec[:validate].("buyer@example.com")
    end

    # Sabotage: dropped the `is_boolean/1` guard - `source_authenticated: nil`
    # compiled and read as authenticated, which is the unsafe answer arriving
    # through a typo.
    test "refuses an acknowledgement that is not true or false" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestTypes.Pan,
                to: Encryptor.Ecto.TestTypes.Pan,
                source_authenticated: :maybe
          """)
        end)

      assert message =~ "Card.pan"
      assert message =~ "`source_authenticated: :maybe`"
    end

    # Sabotage: dropped `validate_fun!/4`'s arity guard - `validate: :tax_id?`
    # compiled, and the pass raised on row one calling an atom.
    test "refuses a validator that is not a one-argument function" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestTypes.Pan,
                to: Encryptor.Ecto.TestTypes.Pan,
                validate: :pan?
          """)
        end)

      assert message =~ "Card.pan"
      assert message =~ "not a one-argument function"
    end

    # Sabotage: dropped the external-capture check - `Macro.escape/1` refused
    # the anonymous function instead, with a message about quoting that says
    # nothing about plans or validators.
    test "refuses an anonymous validator, which cannot survive into the plan" do
      message =
        refusal(fn ->
          compile_rewrite("""
              scope :none
              field :pan,
                from: Encryptor.Ecto.TestTypes.Pan,
                to: Encryptor.Ecto.TestTypes.Pan,
                validate: fn value -> is_binary(value) end
          """)
        end)

      assert message =~ "Card.pan"
      assert message =~ "not a remote capture"
    end
  end
end
