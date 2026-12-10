defmodule Encryptor.Ecto.MixProject do
  use Mix.Project

  @version "0.10.0"
  @source_url "https://github.com/riddler/encryptor_ecto"

  def project do
    [
      app: :encryptor_ecto,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "Encryptor.Ecto",
      description:
        "Encrypted Ecto types for the Encryptor vault - drop-in field encryption with a two-line migration",
      source_url: @source_url,
      docs: docs(),
      package: package(),
      test_coverage: [tool: ExCoveralls],
      dialyzer: [plt_add_apps: [:ex_unit, :mix]],
      preferred_cli_env: [
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.html": :test
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Hexdocs configuration. These paths are read off the publisher's disk at
  # `mix docs` time - the docs tarball hexdocs hosts is built separately from
  # the package tarball `mix deps.get` fetches. The guides README.md links to
  # relatively are also in package()'s files: list, because the hex.pm
  # package page renders README.md from the package tarball and resolves
  # those links inside it.
  defp docs do
    [
      name: "Encryptor.Ecto",
      source_ref: "v#{@version}",
      canonical: "https://hexdocs.pm/encryptor_ecto",
      source_url: @source_url,
      main: "readme",
      extras: [
        "README.md",
        "CHANGELOG.md",
        "docs/explanation/moving-off-cloak.md",
        "docs/explanation/why-a-second-package.md",
        "docs/explanation/threat-model.md",
        "docs/guides/migrate-from-cloak.md",
        "docs/guides/bind-extra-context.md",
        "docs/guides/declare-and-query-a-blind-index.md",
        "docs/guides/gcp-kms-key-store.md",
        "docs/guides/two-vaults-long-and-short-lived-scopes.md",
        "docs/guides/scope-in-jobs-and-projectors.md",
        "docs/reviews/261006-adversarial-review.md"
      ],
      groups_for_extras: [
        "How-to guides": ~r{docs/guides/},
        Explanation: ~r{docs/explanation/},
        Reviews: ~r{docs/reviews/}
      ],
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"]
    ]
  end

  defp package do
    [
      name: "encryptor_ecto",
      licenses: ["Apache-2.0"],
      files: ~w(
        lib
        mix.exs
        .formatter.exs
        README.md
        LICENSE
        CHANGELOG.md
        docs/explanation/moving-off-cloak.md
        docs/explanation/why-a-second-package.md
        docs/explanation/threat-model.md
        docs/guides/migrate-from-cloak.md
        docs/guides/bind-extra-context.md
        docs/guides/declare-and-query-a-blind-index.md
        docs/guides/gcp-kms-key-store.md
        docs/guides/two-vaults-long-and-short-lived-scopes.md
        docs/guides/scope-in-jobs-and-projectors.md
        docs/reviews/261006-adversarial-review.md
      ),
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp deps do
    [
      {:ecto, "~> 3.13"},

      # The vault, pinned exactly. Its stability notice reserves the right to
      # change public APIs, storage formats, and derivation constants between
      # any pre-1.0 releases, so a range here would let a host's deps.update
      # change what stored rows mean; the pin widens when the vault's
      # guarantees do.
      {:encryptor, "== 0.10.0"},

      # The serializer `Encryptor.Ecto.Map` defaults to (ADR-0001 decision 8).
      # A direct dependency rather than a transitive one: the vault happens to
      # pull Jason in today, and a default that works only because somebody
      # else's dependency tree supplies it is a default that breaks on an
      # upstream change nobody here reviews. `:json` still takes any module
      # exporting `encode!/1` and `decode!/1`, so a host with its own
      # serializer names it and this one goes unused.
      {:jason, "~> 1.4"},

      # The migration window's `[:encryptor_ecto, :legacy_load]` event
      # (ADR-0004 decision 5). A direct dependency for the same reason Jason
      # above is one: `ecto` happens to pull `telemetry` in today, and a call
      # that works only because somebody else's dependency tree supplies the
      # module is a call that breaks on an upstream change nobody here
      # reviews.
      {:telemetry, "~> 1.0"},

      # Dev / test
      #
      # `ecto_sql` and `postgrex` are test-only. The library's runtime
      # dependencies are `ecto`, the vault, and the JSON serializer above -
      # which is what the README claims, and the reason
      # `Encryptor.Ecto.TestDatabase` probes Postgres with a bare TCP connect
      # rather than a driver handshake. What they buy here is a real
      # repository for the database-backed tests: an `Ecto.Type` that only
      # ever round-trips through a hand-called `dump/3` has not been shown to
      # survive the adapter's own dump and load path.
      {:ecto_sql, "~> 3.13", only: :test},
      {:postgrex, "~> 0.21", only: :test},

      # The Argon2id NIF `Encryptor.Kdf.slow_hash/3` calls. It is optional
      # upstream and is deliberately NOT a dependency of this package -
      # ADR-0003 amendment C's consequences say a host that declares a
      # `slow: true` index adds it to its own `mix.exs`, and one that declares
      # none carries no native code. It is here on the same footing as
      # `ecto_sql` and `postgrex` above: test-only, absent from the published
      # package, and present so that the slow path is exercised end to end
      # rather than asserted about.
      {:argon2_elixir, "~> 4.0", only: [:dev, :test]},

      # The token server `Encryptor.Provider.GcpKms` asks for a bearer token,
      # optional in the vault and test-only here, at the version the vault
      # locks. Only the live KMS suites use it (`Encryptor.Ecto.GcpKmsLive`
      # and `Encryptor.Ecto.AwsKmsLive`, the second for the `Finch` pool it
      # brings); the default run never starts it. Absent from the published
      # package, like `ecto_sql` above.
      {:goth, "~> 1.4", only: :test},
      {:ex_quality, "~> 0.16", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:excoveralls, "~> 0.18", only: :test},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end
end
