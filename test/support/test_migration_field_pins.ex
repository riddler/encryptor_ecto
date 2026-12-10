defmodule Encryptor.Ecto.TestMigrationFieldPins do
  @moduledoc """
  A library's patrons table, for the migrator over a field pinned where it is
  declared (ADR-0002's Amendment of 2026-12-10).

  `email` holds the bytes a host's legacy reader understands and
  `email_encrypted` the column a pass writes `into:`, or rewrites in place;
  `email_index` is a blind index column beside it, `email_next` a second
  target for a pass whose `from:` side is itself pinned, `notes` a second
  encrypted column for a plan with two fields, and `badge` a column a host's
  own parameterized type writes. `branch_id` is the scope column, nullable so
  a row with no scope can be written.
  """

  use Ecto.Migration

  @doc "Creates the patrons table."
  def change do
    create table(:patrons) do
      add(:branch_id, :string)
      add(:email, :binary)
      add(:email_encrypted, :binary)
      add(:email_index, :binary)
      add(:email_next, :binary)
      add(:notes, :binary)
      add(:badge, :binary)
    end
  end
end
