defmodule Encryptor.Ecto.MigratorFieldPinsTest do
  @moduledoc """
  The migrator over a field pinned where it is declared: ADR-0002 decision 3
  as its Amendment of 2026-12-10 states it, against real rows.

  The property is that what a pass writes, the declaring schema can read. A
  pass, a second pass, the dry run and `verify/2` all agree with themselves
  whichever params they are built from, so every test here that is about the
  pin reads the rewritten rows back through the schema, or through a type
  initialised with another declared pair, rather than through the migrator.
  """

  use Encryptor.Ecto.RepoCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Encryptor.Ecto.BlindIndex
  alias Encryptor.Ecto.DecryptError
  alias Encryptor.Ecto.Migrator
  alias Encryptor.Ecto.Scope
  alias Encryptor.Ecto.TestFieldPinPlans, as: Plans
  alias Encryptor.Ecto.TestFieldPins.Email
  alias Encryptor.Ecto.TestFieldPins.EmailAtUse
  alias Encryptor.Ecto.TestFieldPins.EmailDerived
  alias Encryptor.Ecto.TestFieldPins.Patron
  alias Encryptor.Ecto.TestFieldPins.PatronAtUse
  alias Encryptor.Ecto.TestFieldPins.PatronAtUsePinned
  alias Encryptor.Ecto.TestFieldPins.PatronMidWindow
  alias Encryptor.Ecto.TestFieldPins.PatronMoving

  require Logger

  @east "branch-east"
  @west "branch-west"

  @emails [
    {@east, "ada@example.org"},
    {@east, "grace@example.org"},
    {@east, "edsger@example.org"},
    {@west, "barbara@example.org"},
    {@west, "donald@example.org"}
  ]

  setup do
    on_exit(&Scope.clear/0)
  end

  describe "a pass over a field pinned at the field" do
    # sabotage: target_params/3 back to to.init/1 only - the schema refused every row.
    test "writes every row so that the declaring schema loads it" do
      ids = insert_legacy_emails()

      assert {:ok, report} = Migrator.run(Plans.IntoPinned, mode: :write)
      assert report.counts.migratable == 5

      for {id, {branch, email}} <- Enum.zip(ids, @emails) do
        Scope.put(branch)

        assert {:ok, %Patron{email_encrypted: ^email}} =
                 attempt(fn -> TestRepo.get!(Patron, id) end)
      end
    end

    # sabotage: target_params/3 back to to.init/1 only - the derived declaration opened the bytes.
    test "binds the bytes to the pinned pair, not the derived one" do
      [id | _rest] = insert_legacy_emails()

      assert {:ok, _report} = Migrator.run(Plans.IntoPinned, mode: :write)

      derived = Email.init(schema: Patron, field: :email_encrypted)
      Scope.put(@east)

      assert_raise DecryptError, fn ->
        Email.load(raw(id, :email_encrypted), &Ecto.Type.load/2, derived)
      end
    end

    # sabotage: schema-declared params kept the field's :process scope - the first pass halted on row one.
    test "a second pass finds every row already in the target state" do
      ids = insert_legacy_emails()

      assert {:ok, _first} = Migrator.run(Plans.IntoPinned, mode: :write)
      written = Enum.map(ids, &raw(&1, :email_encrypted))

      assert {:ok, second} = Migrator.run(Plans.IntoPinned, mode: :write)
      assert second.counts.already_target == 5
      assert second.counts.migratable == 0
      assert Enum.map(ids, &raw(&1, :email_encrypted)) == written
    end

    # sabotage: target_params/3 back to to.init/1 only - the schema's own rows were undecryptable.
    test "rows the schema wrote under the pin are already the target" do
      mine = [
        insert_through_schema(@east, "ada@example.org"),
        insert_through_schema(@west, "barbara@example.org")
      ]

      before = Enum.map(mine, &raw(&1, :email_encrypted))

      legacy =
        for {branch, email} <- Enum.take(@emails, 3),
            do: insert_patron(branch_id: branch, email_encrypted: legacy(email))

      assert {:ok, report} = Migrator.run(Plans.InPlacePinned, mode: :write)
      assert report.counts.already_target == 2
      assert report.counts.migratable == 3
      assert Enum.map(mine, &raw(&1, :email_encrypted)) == before

      for {id, {branch, email}} <- Enum.zip(legacy, Enum.take(@emails, 3)) do
        Scope.put(branch)

        assert {:ok, %Patron{email_encrypted: ^email}} =
                 attempt(fn -> TestRepo.get!(Patron, id) end)
      end
    end

    # sabotage: schema-declared params kept :legacy - verify/2 read the legacy row through it and passed.
    test "a pinned target that declares legacy: still finds and rewrites a legacy row" do
      id = insert_patron(branch_id: @east, email_encrypted: legacy("ada@example.org"))

      assert {:error, verified} = Migrator.verify(Plans.MidWindow)
      assert verified.counts.migratable == 1

      assert {:ok, report} = Migrator.run(Plans.MidWindow, mode: :write)
      assert report.counts.migratable == 1
      refute raw(id, :email_encrypted) == legacy("ada@example.org")

      Scope.put(@east)

      assert {:ok, %PatronMidWindow{email_encrypted: "ada@example.org"}} =
               attempt(fn -> TestRepo.get!(PatronMidWindow, id) end)
    end

    # sabotage: source_params/3 skipped its schema-declared branch - every row read as undecryptable.
    test "reads the from: side through the pinned field the schema declares" do
      ids =
        for {branch, email} <- @emails do
          Scope.put(branch)
          %{id: id} = TestRepo.insert!(%PatronMoving{branch_id: branch, email_encrypted: email})
          id
        end

      assert {:ok, report} = Migrator.run(Plans.SourcePinned, mode: :write)
      assert report.counts.migratable == 5
      assert report.counts.undecryptable == 0

      for {id, {branch, email}} <- Enum.zip(ids, @emails) do
        Scope.put(branch)

        assert {:ok, %PatronMoving{email_next: ^email}} =
                 attempt(fn -> TestRepo.get!(PatronMoving, id) end)
      end
    end
  end

  describe "a pin at the use" do
    # sabotage: schema-declared params kept the field's :process scope - the pass halted on row one.
    test "is still honoured when the field pins nothing" do
      id = insert_patron(branch_id: @east, email_encrypted: legacy("ada@example.org"))

      assert {:ok, _report} = Migrator.run(Plans.AtUse, mode: :write)

      Scope.put(@east)
      at_use = EmailAtUse.init(schema: PatronAtUse, field: :email_encrypted)
      assert at_use.table == "cards"

      assert {:ok, {:ok, "ada@example.org"}} =
               attempt(fn ->
                 EmailAtUse.load(raw(id, :email_encrypted), &Ecto.Type.load/2, at_use)
               end)

      assert {:ok, %PatronAtUse{email_encrypted: "ada@example.org"}} =
               attempt(fn -> TestRepo.get!(PatronAtUse, id) end)
    end

    # sabotage: target_params/3 back to to.init/1 only - the schema refused the row, the use's pair opened it.
    test "loses to a pin at the field" do
      id = insert_patron(branch_id: @east, email_encrypted: legacy("ada@example.org"))

      assert {:ok, _report} = Migrator.run(Plans.AtUsePinned, mode: :write)

      Scope.put(@east)

      assert {:ok, %PatronAtUsePinned{email_encrypted: "ada@example.org"}} =
               attempt(fn -> TestRepo.get!(PatronAtUsePinned, id) end)

      at_use = EmailAtUse.init(schema: PatronAtUsePinned, field: :email_encrypted)

      assert_raise DecryptError, fn ->
        EmailAtUse.load(raw(id, :email_encrypted), &Ecto.Type.load/2, at_use)
      end
    end
  end

  describe "rows an earlier pass wrote under the derived names" do
    # sabotage: declared_params/3 matched any declaring module - the from: side took the pin, rows undecryptable.
    test "are rewritten by a two-declaration pass and then load through the schema" do
      ids = insert_derived_emails()

      assert {:ok, report} = Migrator.run(Plans.Upgrade, mode: :write)
      assert report.counts.migratable == 5

      for {id, {branch, email}} <- Enum.zip(ids, @emails) do
        Scope.put(branch)

        assert {:ok, %Patron{email_encrypted: ^email}} =
                 attempt(fn -> TestRepo.get!(Patron, id) end)
      end
    end

    # sabotage: target_params/3 back to to.init/1 only - the dry run counted every row already_target.
    test "are migratable to a dry run" do
      ids = insert_derived_emails()
      before = Enum.map(ids, &raw(&1, :email_encrypted))

      assert {:ok, report} = Migrator.run(Plans.Upgrade, mode: :dry_run)
      assert report.counts.already_target == 0
      assert report.counts.migratable == 5
      assert Enum.map(ids, &raw(&1, :email_encrypted)) == before
    end
  end

  describe "a folded blind index" do
    # sabotage: target_params/3 back to to.init/1 only - ciphertext under the derived pair, the schema refused it.
    test "and its ciphertext share the declared pair" do
      [id | _rest] = insert_legacy_emails()

      assert {:ok, _report} = Migrator.run(Plans.IntoPinnedIndexed, mode: :write)

      Scope.put(@east)

      assert {:ok, %Patron{email_encrypted: "ada@example.org"}} =
               attempt(fn -> TestRepo.get!(Patron, id) end)

      query = BlindIndex.where_eq(Patron, :email_encrypted, "ada@example.org")
      assert {:ok, [%Patron{id: ^id}]} = attempt(fn -> TestRepo.all(query) end)
    end
  end

  describe "who can read a rewritten row" do
    # sabotage: schema-declared params kept the field's :process scope - the pass halted on row one.
    test "its own scope reads it" do
      [id | _rest] = insert_legacy_emails()
      assert {:ok, _report} = Migrator.run(Plans.IntoPinned, mode: :write)

      Scope.put(@east)

      assert {:ok, %Patron{email_encrypted: "ada@example.org"}} =
               attempt(fn -> TestRepo.get!(Patron, id) end)
    end

    # sabotage: schema-declared params kept the field's :process scope - the pass halted on row one.
    test "another scope cannot, and the error names the column and not the value" do
      [id | _rest] = insert_legacy_emails()
      assert {:ok, _report} = Migrator.run(Plans.IntoPinned, mode: :write)

      Scope.put(@west)
      error = assert_raise DecryptError, fn -> TestRepo.get!(Patron, id) end
      message = Exception.message(error)

      assert message =~ "email"
      refute message =~ "ada@example.org"
    end

    # sabotage: schema-declared params kept the field's :process scope - the pass halted on row one.
    test "another declared field cannot" do
      [id | _rest] = insert_legacy_emails()
      assert {:ok, _report} = Migrator.run(Plans.IntoPinned, mode: :write)

      phone =
        Email.init(schema: Patron, field: :email_encrypted, table: "patron", column: "phone")

      Scope.put(@east)

      assert_raise DecryptError, fn ->
        Email.load(raw(id, :email_encrypted), &Ecto.Type.load/2, phone)
      end
    end
  end

  describe "a foreign parameterized to: the schema declares" do
    # sabotage: target_params/3 put the plan's scope on foreign params - the type declined the dump.
    test "gets the schema's params, untouched" do
      id = insert_patron(branch_id: @east, badge: legacy("A-1024"))

      assert {:ok, report} = Migrator.run(Plans.Foreign, mode: :write)
      assert report.counts.migratable == 1
      assert raw(id, :badge) == "card:A-1024"
    end
  end

  describe "a target column the schema does not declare with to:" do
    # sabotage: declared_params/3 matched any declaring module - the pass wrote under the pin.
    test "falls back to to:'s own declaration, as before" do
      [id | _rest] = insert_legacy_emails()

      capture_log(fn ->
        assert {:ok, report} = Migrator.run(Plans.Undeclared, mode: :write)
        assert report.counts.migratable == 5
      end)

      derived = EmailDerived.init(schema: Patron, field: :email_encrypted)
      Scope.put(@east)

      assert {:ok, {:ok, "ada@example.org"}} =
               attempt(fn ->
                 EmailDerived.load(raw(id, :email_encrypted), &Ecto.Type.load/2, derived)
               end)
    end

    # sabotage: warn_undeclared/2 warned for every field - two lines, the declared notes field among them.
    test "logs one warning line per such field, before the first batch" do
      _ids = insert_legacy_emails()

      log =
        capture_log(fn ->
          assert {:ok, _report} =
                   Migrator.run(Plans.Undeclared,
                     mode: :write,
                     progress: fn _report -> Logger.warning("first batch done") end
                   )
        end)

      warnings = Regex.scan(~r/is not declared with the plan's `to:` module/, log)
      assert length(warnings) == 1
      assert log =~ "#{inspect(Patron)}.email_encrypted is not declared"
      refute log =~ "#{inspect(Patron)}.notes"

      {warned, _length} = :binary.match(log, "is not declared")
      {batch, _length} = :binary.match(log, "first batch done")
      assert warned < batch
    end

    # sabotage: warn_undeclared/2's mode match removed - the dry run and the verification warned too.
    test "a dry run and a verification log no such line" do
      _ids = insert_legacy_emails()

      log =
        capture_log(fn ->
          assert {:ok, _report} = Migrator.run(Plans.Undeclared, mode: :dry_run)
          assert {:error, _report} = Migrator.verify(Plans.Undeclared)
        end)

      refute log =~ "is not declared"
    end
  end

  describe "rows the pass refuses" do
    # sabotage: RowScope.resolve/2's nil arm answered {:ok, "branch-east"} - the row was written.
    test "a row whose scope column is NULL is refused and left as it was" do
      id = insert_patron(branch_id: nil, email_encrypted: legacy("ada@example.org"))

      assert {:error, report} =
               Migrator.run(Plans.InPlacePinned, mode: :write, on_error: :continue)

      assert [%{id: ^id, field: :email_encrypted}] = report.failures
      assert raw(id, :email_encrypted) == legacy("ada@example.org")
    end

    # sabotage: Source.load/3's {:error, reason} arm answered {:ok, ""} - the unreadable row was overwritten.
    test "a row neither side can read is reported, not written" do
      bytes = :crypto.strong_rand_bytes(48)
      id = insert_patron(branch_id: @east, email_encrypted: bytes)

      assert {:error, report} =
               Migrator.run(Plans.InPlacePinned, mode: :write, on_error: :continue)

      assert report.counts.undecryptable == 1
      assert [%{id: ^id}] = report.failures
      assert raw(id, :email_encrypted) == bytes
    end
  end

  describe "verify/2" do
    # sabotage: schema-declared params kept the field's :process scope - the pass halted before verify.
    test "passes after a pass over a pinned field" do
      _ids = insert_legacy_emails()
      assert {:ok, _report} = Migrator.run(Plans.IntoPinned, mode: :write)

      assert {:ok, report} = Migrator.verify(Plans.IntoPinned)
      assert report.counts.already_target == 5
    end

    # sabotage: target_params/3 back to to.init/1 only - verify/2 called every derived row the target.
    test "reports rows written under the derived names as not in the target state" do
      _ids = insert_derived_emails()

      assert {:error, report} = Migrator.verify(Plans.Upgrade)
      assert report.counts.already_target == 0
      assert report.counts.migratable == 5
    end
  end

  # -- helpers ----------------------------------------------------------------

  # `LegacyType`'s format: the literal prefix, then the reversed plaintext.
  defp legacy(plaintext), do: "legacy:" <> String.reverse(plaintext)

  # A read that the vault refuses raises; this turns the refusal into a value,
  # so a test whose read is refused fails on its assertion rather than on the
  # raise. Only `DecryptError` is caught.
  defp attempt(read) do
    {:ok, read.()}
  rescue
    DecryptError -> {:error, DecryptError}
  end

  defp insert_legacy_emails do
    for {branch, email} <- @emails, do: insert_patron(branch_id: branch, email: legacy(email))
  end

  # What a pass of the earlier migrator wrote for this field: the email under
  # the derived pair, `"patrons"` and `"email_encrypted"`.
  defp insert_derived_emails do
    derived = EmailDerived.init(schema: Patron, field: :email_encrypted)

    for {branch, email} <- @emails do
      Scope.put(branch)
      {:ok, bytes} = EmailDerived.dump(email, &Ecto.Type.dump/2, derived)
      insert_patron(branch_id: branch, email_encrypted: bytes)
    end
  end

  defp insert_through_schema(branch, email) do
    Scope.put(branch)
    %{id: id} = TestRepo.insert!(%Patron{branch_id: branch, email_encrypted: email})
    id
  end

  defp insert_patron(attrs) do
    {1, [%{id: id}]} = TestRepo.insert_all("patrons", [Map.new(attrs)], returning: [:id])
    id
  end

  defp raw(id, column) do
    [[value]] =
      TestRepo.all(from(p in "patrons", where: p.id == ^id, select: [field(p, ^column)]))

    value
  end
end
