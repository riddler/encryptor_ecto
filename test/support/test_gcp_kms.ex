defmodule Encryptor.Ecto.TestGcpKms do
  @moduledoc """
  The furniture a `"gcp_kms_ciphertext"` row resolves through, with no network.

  `Encryptor.Provider.GcpKms` takes its transport from the host - an HTTP
  client module exporting `request/5` and a token server exporting `fetch/1` -
  and that boundary is the seam its own suite fakes. This is the same seam:
  `Http` below answers the three Cloud KMS calls the provider makes, keeping
  one AES-256-GCM key per `CryptoKey` id and binding every ciphertext to the
  additional authenticated data the provider sends. So a row's wrapping here
  is produced by the provider's real `provision/2`, and unwrapping it runs the
  provider's real binding check: a row whose `scope_ref`, `version` or
  `namespace` was edited fails to decrypt exactly as it would against the
  service.

  `outage/1` makes the fake answer a transport failure for the calling
  process, which is the arm a real network partition would take.
  `destroyed/2` makes it refuse `Encrypt` and `Decrypt` under one `CryptoKey`
  for the calling process, which is what the service answers once that key's
  only version has been through `DestroyCryptoKeyVersion`; setting it back to
  `false` is the restore.
  """

  alias Encryptor.Ecto.KeyStore
  alias Encryptor.Ecto.TestKeyStore
  alias Encryptor.Ecto.TestRepo
  alias Encryptor.Envelope.WrappedKey
  alias Encryptor.Provider.GcpKms

  @doc "The `:gcp_kms` options a host would write for this fake service."
  @spec opts() :: keyword()
  def opts do
    [
      project: "test-project",
      location: "us-east1",
      key_ring: "test-ring",
      http_client: __MODULE__.Http,
      goth: {__MODULE__.Token, :test}
    ]
  end

  @doc "Key store state configured with the GCP branch's client."
  @spec state(keyword()) :: term()
  def state(overrides \\ []), do: TestKeyStore.state(Keyword.put(overrides, :gcp_kms, opts()))

  @doc """
  The provider options of a store that holds only GCP rows: `:gcp_kms` set,
  and no `:root_vault` at all.
  """
  @spec gcp_only_provider_opts() :: keyword()
  def gcp_only_provider_opts do
    [gcp_kms: opts()]
    |> TestKeyStore.provider_opts()
    |> Keyword.delete(:root_vault)
  end

  @doc "Key store state for `gcp_only_provider_opts/0`, resolved as the vault resolves it."
  @spec gcp_only_state() :: term()
  def gcp_only_state do
    {:ok, state} = KeyStore.init(gcp_only_provider_opts())

    state
  end

  @doc """
  Mints a selector's master key through the provider and stores the row.

  `Encryptor.Provider.GcpKms.provision/2` mints version 1 and nothing else;
  its return carries `key_id`, which goes to the column of the same name.
  """
  @spec provision!(String.t(), keyword()) :: map()
  def provision!(selector, overrides \\ []) do
    {:ok, gcp} =
      GcpKms.init(
        Keyword.merge(opts(),
          reference_subkey: TestKeyStore.reference_subkey(),
          store: fn _scope_ref -> {:ok, []} end
        )
      )

    {:ok, provisioned} = GcpKms.provision(gcp, selector)

    WrappedKey
    |> struct(Map.delete(provisioned, :key_id))
    |> TestKeyStore.insert!(
      Keyword.merge(
        [wrapping_shape: "gcp_kms_ciphertext", key_id: provisioned.key_id],
        overrides
      )
    )

    provisioned
  end

  @doc "Makes the fake service unreachable from the calling process."
  @spec outage(boolean()) :: :ok
  def outage(down?) do
    Process.put({__MODULE__, :outage}, down?)
    :ok
  end

  @doc """
  Marks a `CryptoKey`'s version destroyed, or restored, for the calling process.

  `Encryptor.Provider.GcpKms.provision/2` creates each `CryptoKey` with one
  version and never rotates it, so destroying that version is destroying
  every version the key has. The fake answers a destroyed key the way the
  service answers a version that is not enabled: a `400` naming
  `FAILED_PRECONDITION`.
  """
  @spec destroyed(String.t(), boolean()) :: :ok
  def destroyed(key_id, destroyed?) do
    Process.put({__MODULE__, :destroyed, key_id}, destroyed?)
    :ok
  end

  @doc "The default table name, for a test that edits a row in place."
  @spec table() :: String.t()
  def table, do: KeyStore.default_table()

  @doc """
  The `:gcp_kms` options of a host that names the provider's unwrap cache.

  The client is `CountingHttp`, so a test can ask `decrypts/0` how many
  `Decrypt` calls reached the fake service from the calling process.
  """
  @spec cached_opts(atom(), keyword()) :: keyword()
  def cached_opts(cache, cache_opts \\ []) do
    Keyword.merge(opts(),
      http_client: __MODULE__.CountingHttp,
      unwrap_cache: [{:name, cache} | cache_opts]
    )
  end

  @doc "Key store state whose GCP client names the unwrap cache `cache`."
  @spec cached_state(atom(), keyword()) :: term()
  def cached_state(cache, cache_opts \\ []),
    do: TestKeyStore.state(gcp_kms: cached_opts(cache, cache_opts))

  @doc "How many `Decrypt` calls `CountingHttp` has passed on for the calling process."
  @spec decrypts() :: non_neg_integer()
  def decrypts, do: Process.get({__MODULE__, :decrypts}, 0)

  @doc """
  Makes `CountingHttp` answer every `Decrypt` from the calling process with
  the `404` Cloud KMS gives for a key or version that is not there, or puts
  the fake service back.
  """
  @spec not_found(boolean()) :: :ok
  def not_found(missing?) do
    Process.put({__MODULE__, :not_found}, missing?)
    :ok
  end

  @doc """
  A second wrapping of the key the last counted `Decrypt` answered.

  The fake service encrypts under a fresh random IV, so wrapping the same
  key material again under the same `CryptoKey` and the same additional
  authenticated data gives different bytes that unwrap to the same key: what
  a re-wrap in place leaves in the row.
  """
  @spec rewrap!(String.t(), binary()) :: binary()
  def rewrap!(key_id, material) do
    aad = Process.get({__MODULE__, :last_aad}) || raise("no Decrypt counted yet")
    url = "https://cloudkms.googleapis.com/v1/cryptoKeys/#{key_id}:encrypt"

    body =
      JSON.encode!(%{
        "plaintext" => Base.encode64(material),
        "additionalAuthenticatedData" => aad
      })

    {:ok, %{status: 200, body: answer}} = __MODULE__.Http.request(:post, url, [], body, [])

    answer |> JSON.decode!() |> Map.fetch!("ciphertext") |> Base.decode64!()
  end

  @doc """
  Counts this process's queries against the default key table, from the call
  on, through the test repo's own `:query` telemetry event. Answers a
  function that returns the count so far.
  """
  @spec count_key_table_queries() :: (-> non_neg_integer())
  def count_key_table_queries do
    event = TestRepo.config()[:telemetry_prefix] ++ [:query]
    count(event, fn metadata -> metadata.source == table() end)
  end

  @doc """
  Counts this process's `[:encryptor, :unwrap_cache, :hit]` events on
  `cache`, from the call on. Answers a function that returns the count so far.
  """
  @spec count_hits(atom()) :: (-> non_neg_integer())
  def count_hits(cache) do
    count([:encryptor, :unwrap_cache, :hit], fn metadata -> metadata.cache == cache end)
  end

  # A handler runs in the emitting process, so comparing it with the process
  # that attached the handler keeps an async neighbour's events out of the
  # count (`Encryptor.Ecto.TestTelemetry` explains why the id alone does not).
  defp count(event, keep?) do
    ref = make_ref()
    id = {__MODULE__, ref}
    :ok = :telemetry.attach(id, event, &__MODULE__.forward_count/4, {self(), ref, keep?})
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)

    fn -> drain(ref, 0) end
  end

  @doc false
  # A named function rather than a closure: `:telemetry` logs an advisory on
  # every local-function handler.
  @spec forward_count(:telemetry.event_name(), map(), map(), {pid(), reference(), function()}) ::
          :ok
  def forward_count(_event, _measurements, metadata, {owner, ref, keep?}) do
    if self() == owner and keep?.(metadata), do: send(owner, {ref, :counted})
    :ok
  end

  defp drain(ref, counted) do
    receive do
      {^ref, :counted} -> drain(ref, counted + 1)
    after
      0 -> counted
    end
  end

  defmodule Token do
    @moduledoc "A token server with Goth's return shape and nothing behind it."

    @doc "Always a token: the fake service does not check it."
    @spec fetch(term()) :: {:ok, %{token: String.t()}}
    def fetch(_name), do: {:ok, %{token: "test-token"}}
  end

  defmodule Http do
    @moduledoc """
    Cloud KMS `CreateCryptoKey`, `Encrypt` and `Decrypt`, in memory.

    Each `CryptoKey` id gets its own AES-256-GCM key, derived from the id, so
    the service needs no state between calls. A ciphertext is
    `iv <> tag <> bytes`; `Decrypt` under different additional authenticated
    data fails authentication and answers `400`, as the service does.
    """

    @iv_bytes 12
    @tag_bytes 16

    @doc "The `request/5` contract `Encryptor.Provider.GcpKms` documents."
    @spec request(atom(), String.t(), list(), binary(), keyword()) ::
            {:ok, %{status: non_neg_integer(), body: binary()}} | {:error, term()}
    def request(:post, url, _headers, body, _opts) do
      if Process.get({Encryptor.Ecto.TestGcpKms, :outage}, false),
        do: {:error, :econnrefused},
        else: route(url, JSON.decode!(body))
    end

    defp route(url, body) do
      cond do
        String.contains?(url, "/cryptoKeys?cryptoKeyId=") -> ok(%{})
        String.ends_with?(url, ":encrypt") -> use_key(key_id(url, ":encrypt"), &encrypt/2, body)
        String.ends_with?(url, ":decrypt") -> use_key(key_id(url, ":decrypt"), &decrypt/2, body)
      end
    end

    defp use_key(key_id, call, body) do
      if Process.get({Encryptor.Ecto.TestGcpKms, :destroyed, key_id}, false),
        do: {:ok, %{status: 400, body: ~s({"error":{"status":"FAILED_PRECONDITION"}})}},
        else: call.(key_id, body)
    end

    defp encrypt(key_id, %{"plaintext" => plaintext, "additionalAuthenticatedData" => aad}) do
      iv = :crypto.strong_rand_bytes(@iv_bytes)

      {bytes, tag} =
        :crypto.crypto_one_time_aead(
          :aes_256_gcm,
          key(key_id),
          iv,
          Base.decode64!(plaintext),
          Base.decode64!(aad),
          true
        )

      ok(%{"ciphertext" => Base.encode64(iv <> tag <> bytes)})
    end

    defp decrypt(key_id, %{"ciphertext" => ciphertext, "additionalAuthenticatedData" => aad}) do
      <<iv::binary-size(@iv_bytes), tag::binary-size(@tag_bytes), bytes::binary>> =
        Base.decode64!(ciphertext)

      case :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             key(key_id),
             iv,
             bytes,
             Base.decode64!(aad),
             tag,
             false
           ) do
        plaintext when is_binary(plaintext) -> ok(%{"plaintext" => Base.encode64(plaintext)})
        :error -> {:ok, %{status: 400, body: ~s({"error":{"status":"INVALID_ARGUMENT"}})}}
      end
    end

    defp key_id(url, verb) do
      url
      |> String.trim_trailing(verb)
      |> String.split("/cryptoKeys/")
      |> List.last()
    end

    defp key(key_id), do: :crypto.hash(:sha256, ["test-kms/", key_id])

    defp ok(map), do: {:ok, %{status: 200, body: JSON.encode!(map)}}
  end

  defmodule CountingHttp do
    @moduledoc """
    `Http`, counting the `Decrypt` calls that reach it.

    Every request goes on to `Http` unchanged, except that a `Decrypt` adds
    one to the calling process's count (`Encryptor.Ecto.TestGcpKms.decrypts/0`)
    and keeps the additional authenticated data it carried, for
    `Encryptor.Ecto.TestGcpKms.rewrap!/2`. With
    `Encryptor.Ecto.TestGcpKms.not_found/1` set, a `Decrypt` is counted and
    answered `404`.
    """

    alias Encryptor.Ecto.TestGcpKms

    @doc "The `request/5` contract `Encryptor.Provider.GcpKms` documents."
    @spec request(atom(), String.t(), list(), binary(), keyword()) ::
            {:ok, %{status: non_neg_integer(), body: binary()}} | {:error, term()}
    def request(:post, url, headers, body, opts) do
      if String.ends_with?(url, ":decrypt") do
        Process.put({TestGcpKms, :decrypts}, TestGcpKms.decrypts() + 1)

        Process.put(
          {TestGcpKms, :last_aad},
          Map.fetch!(JSON.decode!(body), "additionalAuthenticatedData")
        )
      end

      if String.ends_with?(url, ":decrypt") and Process.get({TestGcpKms, :not_found}, false),
        do: {:ok, %{status: 404, body: ~s({"error":{"status":"NOT_FOUND"}})}},
        else: TestGcpKms.Http.request(:post, url, headers, body, opts)
    end
  end

  defmodule Scope do
    @moduledoc """
    A scoped vault over the key store with the GCP branch configured.

    The same shape as `Encryptor.Ecto.TestKeyStore.Scope`, plus `:gcp_kms`,
    so a value can be written and read back under a key whose only stored
    copy is a GCP KMS ciphertext.
    """

    use Encryptor.Vault,
      otp_app: :encryptor_ecto,
      context_profile: :scoped,
      algorithm_suite_id: 0x0478,
      required_context: ["table", "column"],
      cache: false

    alias Encryptor.Ecto.KeyStore
    alias Encryptor.Ecto.TestGcpKms
    alias Encryptor.Ecto.TestKeyStore

    @doc "Layer 5: the provider and the reference subkey, both key material."
    def init(config) do
      {:ok,
       Keyword.merge(config,
         provider: {KeyStore, TestKeyStore.provider_opts(gcp_kms: TestGcpKms.opts())},
         reference_subkey: TestKeyStore.reference_subkey()
       )}
    end
  end

  defmodule GcpOnlyScope do
    @moduledoc """
    A scoped vault over a key store configured with `:gcp_kms` and no
    `:root_vault`.

    The test that uses it starts it, rather than `test_helper.exs`, so a key
    store that refused to start without a root vault fails that test's
    assertion rather than the suite's boot.
    """

    use Encryptor.Vault,
      otp_app: :encryptor_ecto,
      context_profile: :scoped,
      algorithm_suite_id: 0x0478,
      required_context: ["table", "column"],
      cache: false

    alias Encryptor.Ecto.KeyStore
    alias Encryptor.Ecto.TestGcpKms
    alias Encryptor.Ecto.TestKeyStore

    @doc "Layer 5: the provider and the reference subkey, both key material."
    def init(config) do
      {:ok,
       Keyword.merge(config,
         provider: {KeyStore, TestGcpKms.gcp_only_provider_opts()},
         reference_subkey: TestKeyStore.reference_subkey()
       )}
    end
  end
end
