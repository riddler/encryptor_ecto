defmodule Encryptor.Ecto.KeyStoreRepoTest do
  @moduledoc """
  `Encryptor.Ecto.KeyStore` against real rows, and the property the bead exists
  for.

  Everything here needs a table: the ordering the candidate list depends on,
  the two typed arms a caller routes on, and the acceptance property - a
  ciphertext moved from one partition into another fails authentication. That
  last one is `encryptor` ADR-0004's worked example made executable, and it is
  only a test at all because the vault, the engine and the store are all real
  here. A mocked provider would assert that a mock refused something.
  """

  use Encryptor.Ecto.RepoCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Encryptor.Ecto.KeyStore
  alias Encryptor.Ecto.TestGcpKms
  alias Encryptor.Ecto.TestKeyStore
  alias Encryptor.Ecto.TestMigrationWrappedKeys03Row
  alias Encryptor.Ecto.TestMigrationWrappedKeysPrefix
  alias Encryptor.Envelope.WrappedKey
  alias Encryptor.Error
  alias Encryptor.Message
  alias Encryptor.Provider.GcpKms
  alias Encryptor.Provider.GcpKms.UnwrapCache

  @context %{"table" => "cards", "column" => "pan"}

  # The 0.3.0-shaped table, its pre-upgrade row's selector, and the migrations
  # that built both: `Encryptor.Ecto.TestMigrationWrappedKeys03`,
  # `...03Row` and `...Shape`, run in that order from
  # `Encryptor.Ecto.TestRepo`'s list.
  @legacy_table "encryptor_wrapped_keys_03"
  @legacy_selector TestMigrationWrappedKeys03Row.selector()

  # The schema `Encryptor.Ecto.TestMigrationWrappedKeysPrefix` put a
  # same-named wrapped-key table in.
  @prefix TestMigrationWrappedKeysPrefix.prefix()

  describe "decryption_keys/2" do
    # Sabotage: dropped the `order_by` from the query. Postgres returned the
    # rows in insertion order, `encryption_key/2` answered version 1, and every
    # write after a rotation went under the *outgoing* key - which reads back
    # perfectly until the outgoing key is shredded. The conformance suite's
    # head property catches it too; this test says which direction is wrong.
    test "answers every live version, newest first" do
      TestKeyStore.provision!("merchant_7f3", 1)
      TestKeyStore.provision!("merchant_7f3", 2)
      TestKeyStore.provision!("merchant_7f3", 3)

      assert {:ok, [v3, v2, v1]} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")

      ref = ref(v3)
      assert [v3.name, v2.name, v1.name] == ["s/#{ref}/v3", "s/#{ref}/v2", "s/#{ref}/v1"]
    end

    # Sabotage: resolved every selector to one partition's rows. Each of the
    # name and material comparisons below goes red on its own - ExUnit stops
    # this test at the first failing assertion, so a single run shows only the
    # first of them - which is the same mutation the acceptance property
    # catches and the cheapest place to see it.
    test "never answers another scope's versions" do
      TestKeyStore.provision!("merchant_7f3", 1)
      TestKeyStore.provision!("merchant_a19", 1)

      assert {:ok, [mine]} = KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")
      assert {:ok, [theirs]} = KeyStore.decryption_keys(TestKeyStore.state(), "merchant_a19")

      refute mine.name == theirs.name
      refute digest(mine) == digest(theirs)
    end
  end

  describe "encryption_key/2" do
    test "answers the newest live version" do
      TestKeyStore.provision!("merchant_7f3", 1)
      TestKeyStore.provision!("merchant_7f3", 2)

      assert {:ok, current} = KeyStore.encryption_key(TestKeyStore.state(), "merchant_7f3")
      assert current.name == "s/#{ref(current)}/v2"
      assert current.bits == 256
    end
  end

  describe "the typed arms" do
    # Sabotage: answered `{:ok, []}` for a scope with no rows. The vault built
    # an empty candidate keyring and the failure surfaced as
    # `{:invalid_key_descriptor, _}` on the first write - a bug report about a
    # descriptor, for a scope that had simply never been provisioned.
    test "a scope with no row is a settled unknown_key on both callbacks" do
      state = TestKeyStore.state()

      assert {:error, {:unknown_key, "merchant_none"}} =
               KeyStore.encryption_key(state, "merchant_none")

      assert {:error, {:unknown_key, "merchant_none"}} =
               KeyStore.decryption_keys(state, "merchant_none")
    end

    # A scope store has no reference to derive for `:default` or for an empty
    # selector, and that is a selector it does not serve rather than a store
    # failure: `:unknown_key` is settled, `:key_unavailable` invites a retry
    # that can never succeed.
    test "a selector no scope reference exists for is unknown_key, not a raise" do
      state = TestKeyStore.state()

      for selector <- [:default, "", 42] do
        assert {:error, {:unknown_key, ^selector}} = KeyStore.encryption_key(state, selector)
        assert {:error, {:unknown_key, ^selector}} = KeyStore.decryption_keys(state, selector)
      end
    end

    # Sabotage: let `repo.all/1` raise through instead of translating it. The
    # vault reported a `RuntimeError` about a repo that was not started, from
    # inside a decrypt, with no indication that the row might be perfectly
    # fine - which is exactly the three-in-the-morning failure the provider
    # contract carves `:key_unavailable` out of `:decrypt_failed` to prevent.
    test "a store that cannot be asked is key_unavailable, not unknown_key" do
      TestKeyStore.provision!("merchant_7f3", 1)
      state = TestKeyStore.state(repo: TestKeyStore.UnstartedRepo)

      assert {:error, {:key_unavailable, "merchant_7f3"}} =
               KeyStore.encryption_key(state, "merchant_7f3")

      assert {:error, {:key_unavailable, "merchant_7f3"}} =
               KeyStore.decryption_keys(state, "merchant_7f3")
    end

    # Sabotage: returned the unwrap's own `Encryptor.Error` instead of a
    # provider reason. `Encryptor.Vault.Resolve` does not recognize it as one
    # of the five, so it became `{:invalid_key_descriptor, :provider_off_contract}`
    # with the whole error struct - and a wrapped key's failure detail - riding
    # in the `:engine` field a host may well log.
    test "a row that does not unwrap is invalid_key_descriptor, and carries nothing" do
      wrapped = TestKeyStore.provision!("merchant_7f3", 1)
      {:ok, foreign_ref} = scope_ref("merchant_a19")

      TestKeyStore.insert!(%{
        wrapped
        | scope_ref: foreign_ref,
          name: "s/#{foreign_ref}/v1"
      })

      assert {:error, {:invalid_key_descriptor, :unwrap_failed}} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_a19")
    end
  end

  describe "a version that will not unwrap" do
    # Sabotage: put `reduce_while`'s halt back, so one failed unwrap ended the
    # whole list. This assertion went red with `{:invalid_key_descriptor,
    # :unwrap_failed}` - every write for the scope refused because of a
    # wrapping from a rotation ago, which is the outage this bead exists to
    # remove.
    test "an older one does not block a write" do
      TestKeyStore.provision!("merchant_7f3", 2)
      corrupt!("merchant_7f3", 1)

      assert {:ok, current} = KeyStore.encryption_key(TestKeyStore.state(), "merchant_7f3")
      assert current.name == "s/#{ref(current)}/v2"
    end

    # The decided read semantics: skipped, not fatal. A version that will not
    # unwrap is already a version nothing can be decrypted under, so removing
    # it from the candidate list costs a caller nothing - and halting would
    # have made every value the scope ever wrote unreadable to protect the
    # subset written under this one.
    test "an older one is skipped, and the versions that do unwrap still answer" do
      TestKeyStore.provision!("merchant_7f3", 3)
      TestKeyStore.provision!("merchant_7f3", 2)
      corrupt!("merchant_7f3", 1)

      assert {:ok, [v3, v2]} = KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")

      ref = ref(v3)
      assert [v3.name, v2.name] == ["s/#{ref}/v3", "s/#{ref}/v2"]
    end

    # The newest row is the one a write would go under, so a write has to
    # fail - but reads of everything written before it keep working. The two
    # callbacks part company here on purpose, which is why `encryption_key/2`
    # is no longer documented as the head of the decryption list.
    test "the newest one blocks writes and leaves reads alone" do
      TestKeyStore.provision!("merchant_7f3", 1)
      corrupt!("merchant_7f3", 2)

      state = TestKeyStore.state()

      assert {:error, {:invalid_key_descriptor, :unwrap_failed}} =
               KeyStore.encryption_key(state, "merchant_7f3")

      assert {:ok, [only]} = KeyStore.decryption_keys(state, "merchant_7f3")
      assert only.name == "s/#{ref(only)}/v1"
    end

    # The other half of the decision, end to end and through the vault: a
    # value written under the version that later stopped unwrapping is the one
    # thing that does not read back, and everything else the scope has keeps
    # working. That is the whole trade - the loss is scoped to the rows whose
    # key is genuinely gone, rather than spread over every row the scope
    # owns, which is what halting on the bad version used to do.
    #
    # Sabotage: put the halt back. The value written *after* the break stopped
    # reading back too - the scope's whole history went dark because one
    # wrapping from before the rotation no longer opened.
    test "and reads of rows written under it fail, while the scope keeps working" do
      TestKeyStore.provision!("merchant_7f3", 1)

      assert {:ok, old} =
               TestKeyStore.Scope.encrypt("written under the version that broke",
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      TestKeyStore.provision!("merchant_7f3", 2)
      break_wrapping!("merchant_7f3", 1)

      assert {:error, %Error{reason: :decrypt_failed}} =
               TestKeyStore.Scope.decrypt(old, key: "merchant_7f3", encryption_context: @context)

      assert {:ok, current} =
               TestKeyStore.Scope.encrypt("written after",
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      assert {:ok, "written after"} =
               TestKeyStore.Scope.decrypt(current,
                 key: "merchant_7f3",
                 encryption_context: @context
               )
    end

    # Nothing was skipped into silence: with no row left to answer with, the
    # newest failing row's own reason is what arrives, which is the same term
    # a store holding only that row returned before the skip existed.
    test "and when no version unwraps, the newest one's reason is the answer" do
      corrupt!("merchant_7f3", 1)
      TestKeyStore.provision!("merchant_7f3", 2, wrapping_shape: "vault_transit")

      assert {:error, {:invalid_key_descriptor, {:unknown_wrapping_shape, "vault_transit"}}} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")
    end
  end

  describe "a permanent misconfiguration" do
    # Sabotage: restored the bare rescue. This raised no more - it answered
    # `{:key_unavailable, "merchant_7f3"}`, telling an operator to wait for a
    # table that nobody is going to create by waiting, and throwing away the
    # `Postgrex.Error` that names it.
    test "a table that was never migrated raises rather than reporting key_unavailable" do
      state = TestKeyStore.state(table: "encryptor_wrapped_keys_absent")

      assert_raise Postgrex.Error, fn -> KeyStore.decryption_keys(state, "merchant_7f3") end
    end

    # Column drift, reproduced against a real table with real columns that are
    # not these ones. It is the arm ADR-0005 decision 7 names: a 0.4.0 store
    # reading a 0.3.0 table selects `wrapping_shape` and does not find it.
    test "a table whose columns are not these ones raises" do
      state = TestKeyStore.state(table: "schema_migrations")

      assert_raise Postgrex.Error, fn -> KeyStore.encryption_key(state, "merchant_7f3") end
    end

    # A prefix naming a schema that does not exist is the same class of
    # mistake as a table that does not: a typo in a deploy, permanent until
    # somebody fixes it.
    test "a prefix naming a schema that does not exist raises" do
      state = TestKeyStore.state(prefix: "encryptor_test_no_such_schema")

      assert_raise Postgrex.Error, fn -> KeyStore.decryption_keys(state, "merchant_7f3") end
    end
  end

  describe "the schema prefix" do
    # The prefixed table carries the *same name* as the default-schema one, so
    # nothing here can pass on the table name alone: the only thing that can
    # separate the two rows below is the prefix reaching the adapter.
    #
    # Sabotage: dropped `:prefix` from the query options. Both assertions went
    # red at once - the prefixed row was invisible and the default-schema row
    # answered every lookup, which is a store quietly serving another
    # schema's keys.
    test "routes every query to the schema the table was placed in" do
      TestKeyStore.provision!("merchant_7f3", 1, prefix: @prefix)

      state = TestKeyStore.state(prefix: @prefix)

      assert {:ok, [descriptor]} = KeyStore.decryption_keys(state, "merchant_7f3")
      assert {:ok, ^descriptor} = KeyStore.encryption_key(state, "merchant_7f3")
    end

    test "and a store without it does not see that schema's rows" do
      TestKeyStore.provision!("merchant_7f3", 1, prefix: @prefix)

      assert {:error, {:unknown_key, "merchant_7f3"}} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")
    end

    test "and a store with it does not see the default schema's rows" do
      TestKeyStore.provision!("merchant_7f3", 1)

      assert {:error, {:unknown_key, "merchant_7f3"}} =
               KeyStore.decryption_keys(TestKeyStore.state(prefix: @prefix), "merchant_7f3")
    end
  end

  describe "dispatch on the row's wrapping shape" do
    # Sabotage: ignored `wrapping_shape` and sent every row down
    # `Envelope.unwrap/2`, as 0.3.0 did. The GCP row below unwrapped perfectly -
    # its `wrapped` really is an engine message here - and the test went red on
    # the expected error rather than on a decrypt failure, which is the whole
    # point: a store that guesses gets it right in the fixture and wrong in
    # production, where the bytes are a GCP ciphertext.
    #
    # The store here is configured without `:gcp_kms`, so the GCP branch has
    # no client and answers the refusal ADR-0005's Amendment A keeps for that
    # configuration. With the client configured, the row is served: see
    # "a gcp_kms_ciphertext row, with the GCP branch configured" below.
    test "a gcp_kms_ciphertext row is not unwrapped as an engine message, and without :gcp_kms is refused" do
      TestKeyStore.provision!("merchant_7f3", 1,
        wrapping_shape: "gcp_kms_ciphertext",
        key_id: "projects/p/locations/l/keyRings/r/cryptoKeys/k"
      )

      assert {:error, {:invalid_key_descriptor, {:unsupported_wrapping_shape, shape}}} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")

      assert shape == "gcp_kms_ciphertext"
    end

    # The two shapes coexist for the length of a host's migration, which is why
    # ADR-0005 decision 5 dispatches per row rather than per store: one setting
    # for the whole store would make the mixed window unrepresentable. Both rows
    # below are each produced by their own path - a root-vault engine message
    # and a GCP KMS ciphertext - and one store configured with both clients
    # serves both, in one scope and across two.
    #
    # Sabotage: sent the GCP row down the refusal arm whatever the
    # configuration. `merchant_a19` answered `{:unsupported_wrapping_shape,
    # "gcp_kms_ciphertext"}` and the mixed scope lost its GCP version from
    # the candidate list.
    test "one store serves both shapes at once, each down its own path" do
      wrapped = TestKeyStore.provision!("merchant_7f3", 1)
      gcp = TestGcpKms.provision!("merchant_a19")

      TestKeyStore.provision!("merchant_b22", 2)
      mixed_gcp = TestGcpKms.provision!("merchant_b22")

      state = TestGcpKms.state()

      assert {:ok, [descriptor]} = KeyStore.decryption_keys(state, "merchant_7f3")
      assert descriptor.name == wrapped.name

      assert {:ok, [gcp_descriptor]} = KeyStore.decryption_keys(state, "merchant_a19")
      assert gcp_descriptor.name == gcp.name

      assert {:ok, [v2, v1]} = KeyStore.decryption_keys(state, "merchant_b22")
      assert v2.name == "s/#{ref(v2)}/v2"
      assert v1.name == mixed_gcp.name
    end

    # Sabotage: used `String.to_existing_atom/1` on the column. A row carrying
    # a value nobody has ever written as an atom raised `ArgumentError` from
    # inside a provider callback, which the vault has no arm for - a crash
    # where the contract already has a word.
    test "a shape the record does not publish is invalid_key_descriptor, not a raise" do
      TestKeyStore.provision!("merchant_7f3", 1, wrapping_shape: "vault_transit")

      assert {:error, {:invalid_key_descriptor, {:unknown_wrapping_shape, "vault_transit"}}} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")
    end

    # The `key_id` rules are read-side because each is conditional on the other
    # column, and a conditional constraint is not portable DDL. Neither arm
    # carries the id out: a key id is a resource name.
    test "a gcp row with no key_id is missing_key_id, and carries nothing" do
      TestKeyStore.provision!("merchant_7f3", 1, wrapping_shape: "gcp_kms_ciphertext")

      assert {:error, {:invalid_key_descriptor, :missing_key_id}} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")
    end

    test "an engine-message row carrying a key_id is unexpected_key_id" do
      TestKeyStore.provision!("merchant_7f3", 1, key_id: "k1")

      assert {:error, {:invalid_key_descriptor, :unexpected_key_id}} =
               KeyStore.decryption_keys(TestKeyStore.state(), "merchant_7f3")
    end
  end

  describe "a gcp_kms_ciphertext row, with the GCP branch configured" do
    # ADR-0005 Amendment A: the row is handed to `Encryptor.Provider.GcpKms`'s
    # public `decryption_keys/2` through a one-row store, and what comes back
    # is the provider's own descriptor. The comparison below is against the
    # provider asked directly about the same row, so the store adds nothing
    # and loses nothing on the way through.
    #
    # Sabotage: restored the unconditional `{:unsupported_wrapping_shape,
    # "gcp_kms_ciphertext"}` arm. Both callbacks answered that refusal and the
    # first `assert {:ok, ...}` went red.
    test "round-trips: both callbacks answer the key the provider minted" do
      provisioned = TestGcpKms.provision!("merchant_7f3")
      state = TestGcpKms.state()

      assert {:ok, [descriptor]} = KeyStore.decryption_keys(state, "merchant_7f3")
      assert {:ok, ^descriptor} = KeyStore.encryption_key(state, "merchant_7f3")

      assert descriptor.name == provisioned.name
      assert descriptor.namespace == provisioned.namespace
      assert descriptor.bits == 256

      {:ok, direct} =
        GcpKms.init(
          Keyword.merge(TestGcpKms.opts(),
            reference_subkey: TestKeyStore.reference_subkey(),
            store: fn _scope_ref -> {:ok, [provisioned]} end
          )
        )

      assert {:ok, [from_provider]} =
               GcpKms.decryption_keys(direct, "merchant_7f3")

      assert digest(descriptor) == digest(from_provider)
    end

    # The same key, end to end: a value written through a scoped vault whose
    # only stored copy of its key is a GCP KMS ciphertext reads back, and the
    # message names the key the row declares.
    test "a value written through the vault reads back under the GCP-wrapped key" do
      provisioned = TestGcpKms.provision!("merchant_7f3")
      plaintext = "the value in merchant_7f3's column"

      assert {:ok, ciphertext} =
               TestGcpKms.Scope.encrypt(plaintext,
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      assert {:ok, ^plaintext} =
               TestGcpKms.Scope.decrypt(ciphertext,
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      assert {:ok, info} = Message.describe(ciphertext)
      assert [%{key_name: written_under}] = info.encrypted_data_keys
      assert written_under == provisioned.name
    end

    # A GCP wrapping is bound to its row's `scope_ref`, `version` and
    # `namespace` through the additional authenticated data, so a row filed
    # under another scope fails closed at `Decrypt`, which Cloud KMS refuses
    # with a `400`. The provider's public answer for that refusal is
    # `{:invalid_key_descriptor, {:kms_refused, 400}}` in `encryptor` 0.6.0,
    # apart from the `{:key_unavailable, selector}` of an unreachable
    # service, and the store returns it unrelabelled (ADR-0005 Amendment A5).
    #
    # Sabotage: translated every delegate failure into `{:invalid_key_descriptor,
    # :unwrap_failed}`. The first assertion went red on that term.
    #
    # Selectors of its own: the `UPDATE` writes a `{namespace, name}` that a
    # concurrent async test inserting `merchant_7f3` would also write, and two
    # sandboxed transactions contending on one unique key deadlocked.
    test "a row moved to another scope fails closed, in the provider's own term" do
      TestGcpKms.provision!("merchant_moved_from")
      {:ok, mine} = scope_ref("merchant_moved_to")
      {:ok, theirs} = scope_ref("merchant_moved_from")

      {1, _rows} =
        TestRepo.update_all(
          from(k in TestGcpKms.table(), where: k.scope_ref == ^theirs),
          set: [scope_ref: mine, name: "s/#{mine}/v1"]
        )

      state = TestGcpKms.state()

      assert {:error, {:invalid_key_descriptor, {:kms_refused, 400}}} =
               KeyStore.decryption_keys(state, "merchant_moved_to")

      assert {:error, {:invalid_key_descriptor, {:kms_refused, 400}}} =
               KeyStore.encryption_key(state, "merchant_moved_to")
    end

    # The "one bad row is not the whole store" rule holds for a GCP row as it
    # does for an engine message, because the dispatch is per row: with the
    # service unreachable, the scope's engine-message version still answers
    # reads, and a write - whose key is that newest row - is unaffected.
    #
    # Sabotage: matched the delegate's answer with `{:ok, [descriptor]} =`
    # instead of `with`, so its failure raised rather than returned. The first
    # assertion went red on a `MatchError` out of the callback - the whole
    # scope unreadable because one row's service was down.
    test "an unreachable service costs only the GCP rows" do
      TestGcpKms.provision!("merchant_7f3")
      TestKeyStore.provision!("merchant_7f3", 2)
      TestGcpKms.provision!("merchant_a19")

      state = TestGcpKms.state()
      TestGcpKms.outage(true)

      assert {:ok, [only]} = KeyStore.decryption_keys(state, "merchant_7f3")
      assert only.name == "s/#{ref(only)}/v2"
      assert {:ok, ^only} = KeyStore.encryption_key(state, "merchant_7f3")

      assert {:error, {:key_unavailable, "merchant_a19"}} =
               KeyStore.encryption_key(state, "merchant_a19")

      TestGcpKms.outage(false)

      assert {:ok, [_v2, _v1]} = KeyStore.decryption_keys(state, "merchant_7f3")
    end

    # The read-side `key_id` rule runs before the client is consulted, so a
    # configured store still answers the store's own term for it.
    #
    # Sabotage: moved the delegation clause above the `missing_key_id` clause.
    # The provider's own row check refused the `NULL` id first and the answer
    # became `{:invalid_key_descriptor, :invalid_row}`.
    test "a gcp row with no key_id is still missing_key_id" do
      TestKeyStore.provision!("merchant_7f3", 1, wrapping_shape: "gcp_kms_ciphertext")

      assert {:error, {:invalid_key_descriptor, :missing_key_id}} =
               KeyStore.decryption_keys(TestGcpKms.state(), "merchant_7f3")
    end
  end

  describe "a gcp_kms_ciphertext row, with the provider's unwrap cache" do
    # `encryptor` 0.10.0's `Encryptor.Provider.GcpKms` takes an
    # `unwrap_cache:` option naming a cache process the host starts. The key
    # store hands its `:gcp_kms` list to the provider as it stands, less the
    # two options it supplies, so the option reaches the provider on every
    # row with nothing in this package naming it. These tests pin that
    # pass-through and the key store's own read beside it: the table is still
    # read on every call, so a row the table no longer answers is never served
    # from the cache.
    #
    # The cache runs with no timer sweep and a clock fixed at zero, for the
    # provider and the owner alike, so no entry expires inside a test and
    # nothing here reads a real clock. `TestGcpKms.CountingHttp` counts the
    # `Decrypt` calls that reach the fake service from this process. Each
    # test names a cache of its own.
    setup do
      cache = Module.concat(__MODULE__, "Cache#{System.unique_integer([:positive])}")

      start_supervised!(
        {UnwrapCache,
         name: cache, max_age: 60, max_entries: 16, clock: fn -> 0 end, sweep_interval: :infinity}
      )

      %{cache: cache, state: TestGcpKms.cached_state(cache, clock: fn -> 0 end)}
    end

    # sabotage: dropped `:unwrap_cache` from the options `unwrap_row/4` hands
    # `GcpKms.init/1`; the second read made a `Decrypt` and `decrypts()` was 2.
    # sabotage: answered a scope's rows from a per-process memo after its
    # first read; the key table was queried once and the count went red.
    test "the option reaches the provider: two reads make one Decrypt, and two table reads",
         %{cache: cache, state: state} do
      TestGcpKms.provision!("scope-42")
      queries = TestGcpKms.count_key_table_queries()

      assert {:ok, [first]} = KeyStore.decryption_keys(state, "scope-42")
      assert {:ok, [second]} = KeyStore.decryption_keys(state, "scope-42")

      assert digest(first) == digest(second)
      assert TestGcpKms.decrypts() == 1
      assert queries.() == 2
      assert UnwrapCache.size(cache) == 1
    end

    # sabotage: answered a scope's rows from a per-process memo after its
    # first read; the deleted row's key was served and the first assertion
    # went red on `{:ok, [_]}`.
    test "a row deleted from the table is unknown_key, while the cache still holds its entry",
         %{cache: cache, state: state} do
      TestGcpKms.provision!("scope-42")
      {:ok, ref} = scope_ref("scope-42")

      assert {:ok, [_descriptor]} = KeyStore.decryption_keys(state, "scope-42")
      assert TestGcpKms.decrypts() == 1

      {1, _rows} =
        TestRepo.delete_all(from(k in TestGcpKms.table(), where: k.scope_ref == ^ref))

      assert {:error, {:unknown_key, "scope-42"}} = KeyStore.decryption_keys(state, "scope-42")
      assert {:error, {:unknown_key, "scope-42"}} = KeyStore.encryption_key(state, "scope-42")
      assert TestGcpKms.decrypts() == 1
      assert UnwrapCache.size(cache) == 1
    end

    # The cache key carries a digest of the row's wrapped bytes, so a row
    # re-wrapped in place is a new entry and is unwrapped again.
    #
    # sabotage: in a scratch copy of the provider's `cache_key/2`, put a
    # constant where the wrapped bytes' digest goes; the re-wrapped row was a
    # hit and `decrypts()` stayed 1.
    test "a row re-wrapped in place is unwrapped again, to the same key",
         %{cache: cache, state: state} do
      provisioned = TestGcpKms.provision!("scope-42")
      {:ok, ref} = scope_ref("scope-42")

      assert {:ok, [before]} = KeyStore.decryption_keys(state, "scope-42")
      rewrapped = TestGcpKms.rewrap!(provisioned.key_id, before.material)
      refute rewrapped == provisioned.wrapped

      {1, _rows} =
        TestRepo.update_all(from(k in TestGcpKms.table(), where: k.scope_ref == ^ref),
          set: [wrapped: rewrapped]
        )

      assert {:ok, [later]} = KeyStore.decryption_keys(state, "scope-42")
      assert TestGcpKms.decrypts() == 2
      assert digest(later) == digest(before)
      assert UnwrapCache.size(cache) == 2
    end

    # sabotage: relabelled the delegate's failure in `unwrap_row/4`'s GCP
    # clause to `{:invalid_key_descriptor, :unwrap_failed}`; the first
    # assertion went red on that term.
    test "a provider refusal is returned unrelabelled, and nothing is cached",
         %{cache: cache, state: state} do
      TestGcpKms.provision!("scope-42")
      TestGcpKms.not_found(true)

      assert {:error, {:invalid_key_descriptor, {:kms_refused, 404}}} =
               KeyStore.decryption_keys(state, "scope-42")

      assert {:error, {:invalid_key_descriptor, {:kms_refused, 404}}} =
               KeyStore.encryption_key(state, "scope-42")

      assert TestGcpKms.decrypts() == 2
      assert UnwrapCache.size(cache) == 0
    end

    # sabotage: dropped `:unwrap_cache` from the options `unwrap_row/4` hands
    # `GcpKms.init/1`; the warm read made a second `Decrypt`.
    test "a scope reads its own key warm, with no further Decrypt", %{state: state} do
      TestGcpKms.provision!("scope-42")

      assert {:ok, [warm]} = KeyStore.decryption_keys(state, "scope-42")
      assert {:ok, [again]} = KeyStore.decryption_keys(state, "scope-42")

      assert digest(again) == digest(warm)
      assert TestGcpKms.decrypts() == 1
    end

    # A wrapping filed under another scope's reference carries that scope's
    # reference into the cache key and into the additional authenticated
    # data, so it is a miss, and Cloud KMS refuses it by its binding.
    #
    # sabotage: in a scratch copy of the provider's `cache_key/2`, put a
    # constant where the row's `scope_ref` goes; the moved row was a hit, the
    # read answered `{:ok, [_]}` and the first assertion went red.
    test "a wrapping moved under another scope's reference is refused, never served warm",
         %{cache: cache, state: state} do
      provisioned = TestGcpKms.provision!("scope-42")
      {:ok, theirs} = scope_ref("scope-43")

      assert {:ok, [_warm]} = KeyStore.decryption_keys(state, "scope-42")
      hits = TestGcpKms.count_hits(cache)

      TestKeyStore.insert!(
        %WrappedKey{
          scope_ref: theirs,
          version: provisioned.version,
          namespace: provisioned.namespace,
          name: "s/#{theirs}/v#{provisioned.version}",
          bits: provisioned.bits,
          wrapped: provisioned.wrapped
        },
        wrapping_shape: "gcp_kms_ciphertext",
        key_id: provisioned.key_id
      )

      assert {:error, {:invalid_key_descriptor, {:kms_refused, 400}}} =
               KeyStore.decryption_keys(state, "scope-43")

      assert TestGcpKms.decrypts() == 2
      assert hits.() == 0
      assert UnwrapCache.size(cache) == 1
    end

    # sabotage: dropped `:unwrap_cache` from the options `unwrap_row/4` hands
    # `GcpKms.init/1`; each scope's second read made a `Decrypt` and the
    # count read 4.
    test "a warm scope never answers for another", %{cache: cache, state: state} do
      TestGcpKms.provision!("scope-42")
      TestGcpKms.provision!("scope-43")

      assert {:ok, [ours]} = KeyStore.decryption_keys(state, "scope-42")
      assert {:ok, [theirs]} = KeyStore.decryption_keys(state, "scope-43")
      assert TestGcpKms.decrypts() == 2
      refute digest(theirs) == digest(ours)

      assert {:ok, [ours_again]} = KeyStore.decryption_keys(state, "scope-42")
      assert {:ok, [theirs_again]} = KeyStore.decryption_keys(state, "scope-43")
      assert TestGcpKms.decrypts() == 2
      assert digest(ours_again) == digest(ours)
      assert digest(theirs_again) == digest(theirs)
      assert UnwrapCache.size(cache) == 2
    end

    # The option set and no process under the name: the provider bypasses the
    # cache and calls `Decrypt` as it does without the option.
    #
    # sabotage: in a scratch copy of the provider's `unwrap/3`, answered a
    # `:bypass` with `{:error, {:key_unavailable, selector}}`; the first read
    # went red on that term.
    test "with the cache process not running, every read makes its own Decrypt" do
      state = TestGcpKms.cached_state(Module.concat(__MODULE__, "NotStarted"))
      TestGcpKms.provision!("scope-42")

      assert {:ok, [first]} = KeyStore.decryption_keys(state, "scope-42")
      assert {:ok, [second]} = KeyStore.decryption_keys(state, "scope-42")
      assert digest(first) == digest(second)
      assert TestGcpKms.decrypts() == 2
    end

    # sabotage: dropped `:unwrap_cache` from the options `unwrap_row/4` hands
    # `GcpKms.init/1`; the write's key cost a second `Decrypt`.
    test "the write side shares the read side's entry", %{state: state} do
      TestGcpKms.provision!("scope-42")

      assert {:ok, [read]} = KeyStore.decryption_keys(state, "scope-42")
      assert {:ok, write} = KeyStore.encryption_key(state, "scope-42")
      assert digest(write) == digest(read)
      assert TestGcpKms.decrypts() == 1
    end

    # `shred/3` is unchanged: it deletes the rows, and the key store reads
    # the table before the provider, so the shredded scope is refused at once
    # on a warm cache. Clearing the entry is the provider's clear, and it
    # changes residency only. The shred goes through the GCP scoped vault the
    # suite starts, and its delete is the one this store reads.
    #
    # sabotage: answered a scope's rows from a per-process memo after its
    # first read; the shredded scope's key was served and the read went red on
    # `{:ok, [_]}`.
    test "after a whole-scope shred, a warm scope is refused at once with no Decrypt",
         %{cache: cache, state: state} do
      TestGcpKms.provision!("scope-42")

      assert {:ok, [_warm]} = KeyStore.decryption_keys(state, "scope-42")

      assert {:ok, %KeyStore.Shred{versions: [1], remaining: []}} =
               KeyStore.shred(TestGcpKms.Scope, "scope-42", version: :all, drain: :skip)

      assert {:error, {:unknown_key, "scope-42"}} = KeyStore.decryption_keys(state, "scope-42")
      assert TestGcpKms.decrypts() == 1
      assert UnwrapCache.size(cache) == 1
    end
  end

  describe "a store configured with :gcp_kms and no root vault" do
    # ADR-0005 Amendment B: a table holding only GCP rows needs no root vault,
    # and the store serves it without one. Each test has selectors of its own,
    # for the reason "a row moved to another scope" gives above.
    #
    # Sabotage: made `root_vault/1` require the option whatever `:gcp_kms`
    # held; init/1 refused and the first assertion went red.
    test "serves a gcp row on both callbacks" do
      provisioned = TestGcpKms.provision!("patron_rv_gcp")
      assert {:ok, state} = KeyStore.init(TestGcpKms.gcp_only_provider_opts())

      assert {:ok, [descriptor]} = KeyStore.decryption_keys(state, "patron_rv_gcp")
      assert {:ok, ^descriptor} = KeyStore.encryption_key(state, "patron_rv_gcp")
      assert descriptor.name == provisioned.name
    end

    # Sabotage: made `root_vault/1` require the option whatever `:gcp_kms`
    # held; the vault failed to start.
    test "a vault over it starts, and a value written through it reads back" do
      assert {:ok, _pid} = start_supervised(TestGcpKms.GcpOnlyScope)
      TestGcpKms.provision!("patron_rv_vault")
      plaintext = "the value in patron_rv_vault's column"

      assert {:ok, ciphertext} =
               TestGcpKms.GcpOnlyScope.encrypt(plaintext,
                 key: "patron_rv_vault",
                 encryption_context: @context
               )

      assert {:ok, ^plaintext} =
               TestGcpKms.GcpOnlyScope.decrypt(ciphertext,
                 key: "patron_rv_vault",
                 encryption_context: @context
               )
    end

    # Sabotage: answered `:unwrap_failed` from the no-root-vault clause of
    # `unwrap_row/4`; both assertions' term went red.
    test "an engine-message row is no_root_vault on both callbacks" do
      TestKeyStore.provision!("patron_rv_engine", 1)
      state = TestGcpKms.gcp_only_state()

      assert {:error, {:invalid_key_descriptor, {:no_root_vault, "engine_message"}}} =
               KeyStore.decryption_keys(state, "patron_rv_engine")

      assert {:error, {:invalid_key_descriptor, {:no_root_vault, "engine_message"}}} =
               KeyStore.encryption_key(state, "patron_rv_engine")
    end

    # The "one bad row" rule holds for this refusal as for any other: reads
    # keep the GCP version, and a write - whose key is the newest row, here
    # the engine message - answers that row's refusal.
    #
    # Sabotage: answered `:unwrap_failed` from the no-root-vault clause; the
    # write's refusal went red.
    test "costs only the engine-message rows of a mixed scope" do
      gcp = TestGcpKms.provision!("patron_rv_mixed")
      TestKeyStore.provision!("patron_rv_mixed", 2)
      state = TestGcpKms.gcp_only_state()

      assert {:ok, [only]} = KeyStore.decryption_keys(state, "patron_rv_mixed")
      assert only.name == gcp.name

      assert {:error, {:invalid_key_descriptor, {:no_root_vault, "engine_message"}}} =
               KeyStore.encryption_key(state, "patron_rv_mixed")
    end

    # Sabotage: let the no-root-vault clause match any `key_id`; the answer
    # became `:no_root_vault`.
    test "an engine-message row carrying a key_id is still unexpected_key_id" do
      TestKeyStore.provision!("patron_rv_key_id", 1, key_id: "k1")

      assert {:error, {:invalid_key_descriptor, :unexpected_key_id}} =
               KeyStore.decryption_keys(TestGcpKms.gcp_only_state(), "patron_rv_key_id")
    end
  end

  describe "a table created under 0.3.0, after the additive migration" do
    # ADR-0006 Amendment A, A3: a table generated before 0.8.0 keeps its
    # `tenant_ref` column and holds v1 rows, and this version reads neither.
    # The query names `scope_ref`, Postgres refuses it, and the refusal is
    # raised rather than translated: a missing column never stops missing, so
    # it is not `{:key_unavailable, selector}` (the moduledoc's "The failure
    # that is not in the vocabulary").
    #
    # Sabotage: queried `tenant_ref` in `rows/3` again. The pre-0.8.0 row
    # resolved, and `assert_raise` went red.
    test "a table generated before 0.8.0 is not read: the missing column raises" do
      state = TestKeyStore.state(table: @legacy_table)

      for read <- [&KeyStore.decryption_keys/2, &KeyStore.encryption_key/2] do
        error = assert_raise Postgrex.Error, fn -> read.(state, @legacy_selector) end
        assert %Postgrex.Error{postgres: %{code: :undefined_column}} = error
      end
    end

    # The row this holds was written by a data migration *before* the columns
    # existed, which is the only arrangement that can show the backfill is
    # right. ADR-0005 decision 3: every row any adopter holds today was written
    # for a read path with no branch in it, so `"engine_message"` is not a guess
    # about history - it is the only value history can hold.
    #
    # Sabotage: backfilled `NULL` instead. The column is `null: false`, so the
    # migration itself failed on the way up - in the host's deploy, against a
    # populated table, which is the worst place to find out.
    test "its pre-0.8.0 row was backfilled as an engine message with no key id" do
      assert [%{wrapping_shape: "engine_message", key_id: nil}] =
               TestRepo.all(
                 from(k in @legacy_table,
                   select: %{wrapping_shape: k.wrapping_shape, key_id: k.key_id}
                 )
               )
    end

    # Sabotage: left the backfill default in place by dropping the second
    # `alter`. This insert succeeded, silently, as an engine message - and
    # ADR-0005 decision 4 is that a forgotten shape must be a write-time error,
    # because this package writes no rows and every insert is the host's.
    test "the backfill default does not survive the migration" do
      assert_raise Postgrex.Error, fn ->
        TestRepo.insert_all(@legacy_table, [
          [
            tenant_ref: "whatever",
            version: 99,
            namespace: "n",
            name: "n/99",
            bits: 256,
            wrapped: <<0>>
          ]
        ])
      end
    end
  end

  describe "the acceptance property" do
    # `encryptor` ADR-0004's worked example, case 1: the bytes are moved into
    # another partition's row and read in that partition's scope.
    #
    # The read fails where the record's example says it does: the reading
    # partition's keyring cannot unwrap the data key, and the engine reports
    # `:unable_to_decrypt_data_key`. Through encryptor 0.7.0 it was refused
    # one step earlier, as `{:encryption_context_mismatch, "scope_ref"}`: the
    # engine stored every required pair in the header, and the vault compared
    # the stored `scope_ref` with the reading partition's before handing the
    # engine a keyring. From encryptor 0.8.0 (aws_encryption_sdk 1.1, encryptor
    # ADR-0004 Amendment B) a required pair is bound to the message without
    # being stored, so there is no stored `scope_ref` to compare; the vault
    # supplies the reading partition's own, and the first thing that refuses
    # is the unwrap. Both are authentication failures and both are
    # `:decrypt_failed` to a caller.
    #
    # The same refusal, engine term included, would come from a store handing
    # every partition one shared key: the keyring's unwrap authenticates the
    # encryption context, and the reading partition's `scope_ref` is not the
    # one the data key was wrapped under. So the refusal does not on its own
    # show that this provider separates keys. The second half of the test is
    # what does: the message names the writing partition's key, and that name
    # is not one the reading partition's candidate list contains.
    #
    # Sabotage: pinned the provider's selector-to-reference step to one
    # partition's reference, so every partition resolved to that partition's
    # rows - one shared key for the whole store. The `refute` below went red:
    # the reading partition's candidate list then contained the very name the
    # message was written under, which is the separation this store exists to
    # provide. The refusal assertion above, `:unable_to_decrypt_data_key`
    # included, stayed green under that same mutation (re-run on encryptor
    # 0.8.0), which is exactly why it is not the acceptance evidence on its
    # own.
    test "a ciphertext moved across partitions fails authentication" do
      TestKeyStore.provision!("merchant_7f3", 1)
      TestKeyStore.provision!("merchant_a19", 1)

      plaintext = "the value in merchant_7f3's column"

      assert {:ok, ciphertext} =
               TestKeyStore.Scope.encrypt(plaintext,
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      assert {:ok, ^plaintext} =
               TestKeyStore.Scope.decrypt(ciphertext,
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      assert {:error,
              %Error{
                reason: :decrypt_failed,
                operation: :decrypt,
                engine: :unable_to_decrypt_data_key
              }} =
               TestKeyStore.Scope.decrypt(ciphertext,
                 key: "merchant_a19",
                 encryption_context: @context
               )

      assert {:ok, info} = Message.describe(ciphertext)
      assert [%{key_name: written_under}] = info.encrypted_data_keys

      state = TestKeyStore.state()
      assert {:ok, [writer]} = KeyStore.decryption_keys(state, "merchant_7f3")
      assert {:ok, readers} = KeyStore.decryption_keys(state, "merchant_a19")

      assert written_under == writer.name
      refute written_under in Enum.map(readers, & &1.name)
    end

    # The same substitution against a partition that has no key at all reports
    # the resolution failure rather than collapsing to `:decrypt_failed`. The
    # two are different operational problems and the provider contract is
    # explicit that they stay distinguishable.
    test "and a partition with no key at all reports the resolution failure" do
      TestKeyStore.provision!("merchant_7f3", 1)

      assert {:ok, ciphertext} =
               TestKeyStore.Scope.encrypt("a value",
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      assert {:error, %Error{reason: {:unknown_key, "merchant_none"}}} =
               TestKeyStore.Scope.decrypt(ciphertext,
                 key: "merchant_none",
                 encryption_context: @context
               )
    end

    # A rotation adds a version and removes none, so a row written before it
    # still reads: the candidate list is what makes that true, and it is the
    # store's ordering that puts the new key at the head for writes.
    test "a rotation leaves rows written under the outgoing version readable" do
      TestKeyStore.provision!("merchant_7f3", 1)

      assert {:ok, old} =
               TestKeyStore.Scope.encrypt("written before the rotation",
                 key: "merchant_7f3",
                 encryption_context: @context
               )

      TestKeyStore.provision!("merchant_7f3", 2)

      assert {:ok, "written before the rotation"} =
               TestKeyStore.Scope.decrypt(old, key: "merchant_7f3", encryption_context: @context)
    end
  end

  # A row for this selector at this version whose `wrapped` will not open: a
  # real wrapping, produced for another partition, filed under this one's
  # reference and name. That is what a wrapping the root rotation has not
  # reached looks like from the read side - the bytes are intact and the
  # engine refuses them - and it is produced the same way the existing
  # `:unwrap_failed` test produces its own.
  defp corrupt!(selector, version) do
    {:ok, wrapped} =
      Encryptor.Envelope.provision(TestKeyStore.Root, "merchant_corrupt_source",
        reference_subkey: TestKeyStore.reference_subkey(),
        version: version
      )

    {:ok, ref} = scope_ref(selector)

    TestKeyStore.insert!(%{wrapped | scope_ref: ref, name: "s/#{ref}/v#{version}"})
  end

  # Ruins a row that is already there, which `corrupt!/2` cannot do: a value
  # has to be written under the version *before* its wrapping stops opening,
  # and that is the order a root rotation gone wrong happens in.
  defp break_wrapping!(selector, version) do
    {:ok, ref} = scope_ref(selector)

    {1, _rows} =
      TestRepo.update_all(
        from(k in KeyStore.default_table(),
          where: k.scope_ref == ^ref and k.version == ^version
        ),
        set: [wrapped: :binary.copy(<<0>>, 64)]
      )

    :ok
  end

  defp ref(descriptor) do
    ["s", ref, _version] = String.split(descriptor.name, "/")

    ref
  end

  # A digest rather than the bytes: a scope master key is key-shaped, and a
  # `refute` that fails prints both sides of what it compared.
  defp digest(descriptor), do: :crypto.hash(:sha256, descriptor.material)

  defp scope_ref(selector) do
    Encryptor.Envelope.scope_ref(TestKeyStore.reference_subkey(), selector)
  end
end
