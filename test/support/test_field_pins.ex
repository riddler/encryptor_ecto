defmodule Encryptor.Ecto.TestFieldPins do
  @moduledoc """
  A library's patrons, whose email is pinned where the field is declared:
  the fixtures for the migrator's reading of ADR-0002 decision 3 as its
  Amendment of 2026-12-10 states it.

  The physical column is `email_encrypted` on the `patrons` table, and the
  field pins the declared pair `"patron"` and `"email"`, so a later rename of
  either moves nothing. Each row belongs to a branch, `"branch-east"` or
  `"branch-west"`, read from `branch_id`; the vault holds one key per branch.

  The legacy side is `Encryptor.Ecto.TestSources.LegacyType`'s format, which
  stands in for whatever reader a host already runs.
  """

  alias Encryptor.Ecto.TestSources.LegacyType
  alias Encryptor.Ecto.TestVaults
  alias Encryptor.Key.Aes
  alias Encryptor.Vault.Reference

  @branches ["branch-east", "branch-west"]

  @doc "The branches the vault holds a key for."
  @spec branches() :: [String.t()]
  def branches, do: @branches

  @doc "The descriptor a branch selector resolves to."
  @spec branch_descriptor(String.t()) :: Aes.t()
  def branch_descriptor(selector) do
    %Aes{
      namespace: "encryptor-scope",
      name: "s/" <> Reference.derive(TestVaults.reference_subkey(), selector) <> "/v1",
      material: branch_key(selector),
      bits: 256
    }
  end

  # Fixed test material, one value per branch, so a failure reproduces. No
  # test renders it.
  defp branch_key("branch-east"), do: :binary.copy(<<0x71>>, 32)
  defp branch_key("branch-west"), do: :binary.copy(<<0x72>>, 32)

  @doc "A provider resolving a branch selector to that branch's own key."
  @spec branch_provider() :: {module(), keyword()}
  def branch_provider do
    {Encryptor.Provider.Function,
     encryption_key: fn
       selector when selector in @branches -> {:ok, branch_descriptor(selector)}
       selector -> {:error, {:unknown_key, selector}}
     end,
     decryption_keys: fn
       selector when selector in @branches -> {:ok, [branch_descriptor(selector)]}
       selector -> {:error, {:unknown_key, selector}}
     end}
  end

  defmodule Vault do
    @moduledoc """
    The per-branch vault: a `:scoped` profile requiring the column pair, so a
    value bound to one declared pair does not open under another.
    """

    use Encryptor.Vault,
      otp_app: :encryptor_ecto,
      context_profile: :scoped,
      algorithm_suite_id: 0x0478,
      required_context: ["table", "column"],
      cache: false

    alias Encryptor.Ecto.TestFieldPins
    alias Encryptor.Ecto.TestVaults

    @doc "Layer 5: the provider and the reference subkey, both key material."
    def init(config) do
      {:ok,
       Keyword.merge(config,
         provider: TestFieldPins.branch_provider(),
         reference_subkey: TestVaults.reference_subkey(),
         derivation_salt: TestVaults.derivation_salt()
       )}
    end
  end

  defmodule Email do
    @moduledoc "The host's email type: the plan's `to:`, which the schema declares."

    use Encryptor.Ecto.String, vault: Encryptor.Ecto.TestFieldPins.Vault
  end

  defmodule EmailDerived do
    @moduledoc """
    `Email`'s declaration again, as a module of its own: what reads the rows
    an earlier pass wrote under the derived pair, and a `to:` the schema does
    not declare.
    """

    use Encryptor.Ecto.String, vault: Encryptor.Ecto.TestFieldPins.Vault
  end

  defmodule EmailPrevious do
    @moduledoc "The declaration a schema's column held before a move to another column."

    use Encryptor.Ecto.String, vault: Encryptor.Ecto.TestFieldPins.Vault
  end

  defmodule EmailAtUse do
    @moduledoc "A type pinning the table where it is used rather than where the field is."

    use Encryptor.Ecto.String, vault: Encryptor.Ecto.TestFieldPins.Vault, table: "cards"
  end

  defmodule EmailMidWindow do
    @moduledoc "`Email` during a migration window, reading legacy rows through `legacy:`."

    use Encryptor.Ecto.String,
      vault: Encryptor.Ecto.TestFieldPins.Vault,
      legacy: LegacyType
  end

  defmodule Notes do
    @moduledoc "A second encrypted column on the same table."

    use Encryptor.Ecto.Binary, vault: Encryptor.Ecto.TestFieldPins.Vault
  end

  defmodule Badge do
    @moduledoc """
    A host's own `Ecto.ParameterizedType`, not one of this package's: its
    `init/1` needs a `:label` beyond the schema and the field, and it writes
    only when its params are exactly what `init/1` froze.
    """

    use Ecto.ParameterizedType

    @impl Ecto.ParameterizedType
    def type(_params), do: :binary

    @impl Ecto.ParameterizedType
    def init(opts) do
      case Keyword.fetch(opts, :label) do
        {:ok, label} when is_binary(label) -> %{label: label}
        _missing -> raise ArgumentError, "Badge needs a :label"
      end
    end

    @impl Ecto.ParameterizedType
    def cast(value, _params), do: {:ok, value}

    @impl Ecto.ParameterizedType
    def load(nil, _loader, _params), do: {:ok, nil}

    def load(bytes, _loader, %{label: label}) do
      prefix = label <> ":"

      if String.starts_with?(bytes, prefix) do
        {:ok, binary_part(bytes, byte_size(prefix), byte_size(bytes) - byte_size(prefix))}
      else
        :error
      end
    end

    @impl Ecto.ParameterizedType
    def dump(nil, _dumper, _params), do: {:ok, nil}

    def dump(value, _dumper, %{label: label} = params) when map_size(params) == 1,
      do: {:ok, label <> ":" <> value}

    def dump(_value, _dumper, _params), do: :error
  end

  defmodule EmailLabelled do
    @moduledoc """
    A host's own type whose `init/1` freezes exactly `Email`'s params, but
    only when the field declares a `:label`: one of this package's shapes
    that `init/1` with the schema and the field alone cannot produce.
    """

    use Ecto.ParameterizedType

    alias Encryptor.Ecto.TestFieldPins.Email

    @impl Ecto.ParameterizedType
    def type(params), do: Email.type(params)

    @impl Ecto.ParameterizedType
    def init(opts) do
      if not Keyword.has_key?(opts, :label), do: raise(ArgumentError, "needs a :label")
      Email.init(Keyword.delete(opts, :label))
    end

    @impl Ecto.ParameterizedType
    def cast(value, params), do: Email.cast(value, params)

    @impl Ecto.ParameterizedType
    def load(value, loader, params), do: Email.load(value, loader, params)

    @impl Ecto.ParameterizedType
    def dump(value, dumper, params), do: Email.dump(value, dumper, params)
  end

  defmodule PatronLabelled do
    @moduledoc "The same table, declaring its email with `EmailLabelled`. Never queried."

    use Ecto.Schema

    @type t :: %__MODULE__{}

    schema "patrons" do
      field(:email_encrypted, Encryptor.Ecto.TestFieldPins.EmailLabelled,
        label: "contact",
        table: "patron",
        column: "email"
      )
    end
  end

  defmodule Patron do
    @moduledoc "A patron row, its email pinned at the field."

    use Ecto.Schema

    import Encryptor.Ecto.BlindIndex

    alias Encryptor.Ecto.TestFieldPins

    @type t :: %__MODULE__{}

    schema "patrons" do
      field(:branch_id, :string)
      field(:email, :binary)
      field(:email_encrypted, TestFieldPins.Email, table: "patron", column: "email")
      field(:email_index, :binary)
      blind_index(:email_encrypted, :email_index, normalize: :email)
      field(:notes, TestFieldPins.Notes)
      field(:badge, TestFieldPins.Badge, label: "card")
    end
  end

  defmodule PatronAtUse do
    @moduledoc "The same table, its email declared with a type pinned at the `use` only."

    use Ecto.Schema

    @type t :: %__MODULE__{}

    schema "patrons" do
      field(:branch_id, :string)
      field(:email_encrypted, Encryptor.Ecto.TestFieldPins.EmailAtUse)
    end
  end

  defmodule PatronAtUsePinned do
    @moduledoc "The same type, with a pin at the field that wins over the one at the `use`."

    use Ecto.Schema

    @type t :: %__MODULE__{}

    schema "patrons" do
      field(:branch_id, :string)
      field(:email_encrypted, Encryptor.Ecto.TestFieldPins.EmailAtUse, table: "patron")
    end
  end

  defmodule PatronMidWindow do
    @moduledoc "The same table mid-window: the pinned field's type declares `legacy:`."

    use Ecto.Schema

    @type t :: %__MODULE__{}

    schema "patrons" do
      field(:branch_id, :string)

      field(:email_encrypted, Encryptor.Ecto.TestFieldPins.EmailMidWindow,
        table: "patron",
        column: "email"
      )
    end
  end

  defmodule PatronMoving do
    @moduledoc """
    The same table with the email moving between two pinned columns: the
    plan's `from:` side is itself declared on the schema, pinned at the field.
    """

    use Ecto.Schema

    @type t :: %__MODULE__{}

    schema "patrons" do
      field(:branch_id, :string)

      field(:email_encrypted, Encryptor.Ecto.TestFieldPins.EmailPrevious,
        table: "patron",
        column: "email"
      )

      field(:email_next, Encryptor.Ecto.TestFieldPins.Email,
        table: "patron",
        column: "contact_email"
      )
    end
  end
end

defmodule Encryptor.Ecto.TestFieldPinPlans do
  @moduledoc "The plans the field-pin tests run against `Encryptor.Ecto.TestFieldPins`."

  defmodule IntoPinned do
    @moduledoc "A backfill `into:` the pinned column."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.Patron do
      scope_from :branch_id

      field :email,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.Email,
        into: :email_encrypted,
        source_authenticated: true
    end
  end

  defmodule IntoPinnedIndexed do
    @moduledoc "`IntoPinned`, folding the blind index into the pass."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.Patron do
      scope_from :branch_id

      field :email,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.Email,
        into: :email_encrypted,
        index: :email_index,
        source_authenticated: true
    end
  end

  defmodule InPlacePinned do
    @moduledoc "A rewrite of the pinned column in place."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.Patron do
      scope_from :branch_id

      field :email_encrypted,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.Email,
        source_authenticated: true
    end
  end

  defmodule AtUse do
    @moduledoc "A rewrite whose `to:` pins its table at the `use`, the field pinning nothing."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.PatronAtUse do
      scope_from :branch_id

      field :email_encrypted,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.EmailAtUse,
        source_authenticated: true
    end
  end

  defmodule AtUsePinned do
    @moduledoc "The same `to:`, the field pinning its own table."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.PatronAtUsePinned do
      scope_from :branch_id

      field :email_encrypted,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.EmailAtUse,
        source_authenticated: true
    end
  end

  defmodule MidWindow do
    @moduledoc "A rewrite whose pinned `to:` declares `legacy:`."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.PatronMidWindow do
      scope_from :branch_id

      field :email_encrypted,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.EmailMidWindow,
        source_authenticated: true
    end
  end

  defmodule Upgrade do
    @moduledoc """
    The two-declaration plan for rows an earlier pass wrote under the derived
    pair: `from:` is the same declaration with no pin at the field.
    """

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.Patron do
      scope_from :branch_id

      field :email_encrypted,
        from: Encryptor.Ecto.TestFieldPins.EmailDerived,
        to: Encryptor.Ecto.TestFieldPins.Email
    end
  end

  defmodule SourcePinned do
    @moduledoc "A move between two pinned columns: the `from:` side is the schema's own field."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.PatronMoving do
      scope_from :branch_id

      field :email_encrypted,
        from: Encryptor.Ecto.TestFieldPins.EmailPrevious,
        to: Encryptor.Ecto.TestFieldPins.Email,
        into: :email_next
    end
  end

  defmodule Undeclared do
    @moduledoc """
    Two fields: one whose `to:` the schema does not declare its target column
    with, and one whose `to:` it does.
    """

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.Patron do
      scope_from :branch_id

      field :email,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.EmailDerived,
        into: :email_encrypted,
        source_authenticated: true

      field :notes,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.Notes,
        source_authenticated: true
    end
  end

  defmodule Foreign do
    @moduledoc "A rewrite whose `to:` is a host's own parameterized type the schema declares."

    use Encryptor.Ecto.Migration, repo: Encryptor.Ecto.TestRepo

    rewrite Encryptor.Ecto.TestFieldPins.Patron do
      scope_from :branch_id

      field :badge,
        from: Encryptor.Ecto.TestSources.LegacyType,
        to: Encryptor.Ecto.TestFieldPins.Badge,
        source_authenticated: true
    end
  end
end
