defmodule PictureRail.SSHAccess do
  @moduledoc """
  The frame's own SSH key, and the SSH server it lets in.

  The first time it starts, the frame makes an ed25519 key pair and keeps
  it in `<data_dir>/ssh_access_key` (mode 0600), so it is the same after a
  restart or a firmware update. The public half is the server's authorized
  key. The private half is handed out by the settings web page at
  `/ssh-key` (`PictureRail.Web.Router`) for the first 15 minutes after the
  frame starts, and not after that until the next restart:

      curl -o picture_rail_ssh_key http://<frame>/ssh-key
      chmod 600 picture_rail_ssh_key
      ssh -i picture_rail_ssh_key root@<frame>

  The server stays up the whole time. It is `NervesSSH`, started by
  `children/0` with the key rather than by its own application, which
  only starts one when it has configuration of its own. That keeps the
  key list in memory: `NervesSSH.add_authorized_key/1` would write it to
  the storage on every start. The server's host key is made once, in
  `<data_dir>/ssh`. A server that keeps failing is given up on until the
  next restart, so it can't take the slideshow down with it.

  `config :picture_rail, ssh:` turns all of this on (the devices).
  `ssh_authorized_keys:` are more public keys to let in (a developer
  build's own), and `ssh_firmware_upload: true` keeps the subsystem that
  writes firmware sent over SSH. Without it only the updater installs
  firmware (`PictureRail.OTA`).

  OTP's `:ssh_file` writes an ed25519 public key but not an OpenSSH
  private key file, so that is put together here: one unencrypted key, as
  PROTOCOL.key in the OpenSSH source lays it out.
  """

  use GenServer

  alias PictureRail.{Paths, PrivateFile}

  require Logger

  defmodule Keypair do
    @moduledoc """
    The key pair `PictureRail.SSHAccess` holds. Inspecting one leaves the
    private key out, so it can't end up in a log.
    """

    @enforce_keys [:public_key, :private_key, :fingerprint]
    defstruct [:public_key, :private_key, :fingerprint]

    @type t :: %__MODULE__{
            public_key: String.t(),
            private_key: String.t(),
            fingerprint: String.t()
          }

    defimpl Inspect do
      def inspect(keypair, _opts), do: "#PictureRail.SSHAccess.Keypair<#{keypair.fingerprint}>"
    end
  end

  @ed25519_oid {1, 3, 101, 112}
  @comment "root@picture-rail"
  @window_ms 15 * 60 * 1000

  @doc "How long after the frame starts the private key can be fetched (ms)."
  @spec window_ms() :: pos_integer()
  def window_ms, do: @window_ms

  @doc """
  The children to start: this server and the SSH server, or none without
  `config :picture_rail, ssh: true`. The key is read or made here, as the
  SSH server needs it to start.
  """
  @spec children() :: [Supervisor.child_spec() | {module(), term()}]
  def children do
    if Application.get_env(:picture_rail, :ssh, false) do
      keypair = load_or_generate(key_file())
      [{__MODULE__, keypair: keypair}] ++ daemon(keypair)
    else
      []
    end
  end

  @doc """
  Options: `keypair:` (required), `name:`, and `uptime_ms:`, a function
  giving the time since the frame started (for tests).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The private key file, while it can still be fetched: `{:error, :closed}`
  once the frame has been up for `window_ms/0`.
  """
  @spec private_key(GenServer.server()) :: {:ok, String.t()} | {:error, :closed}
  def private_key(server \\ __MODULE__), do: GenServer.call(server, :private_key)

  @doc "The key's `authorized_keys` line."
  @spec public_key(GenServer.server()) :: String.t()
  def public_key(server \\ __MODULE__), do: GenServer.call(server, :public_key)

  @doc "The key's `SHA256:...` fingerprint."
  @spec fingerprint(GenServer.server()) :: String.t()
  def fingerprint(server \\ __MODULE__), do: GenServer.call(server, :fingerprint)

  # -- GenServer --

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       keypair: Keyword.fetch!(opts, :keypair),
       uptime_ms: Keyword.get(opts, :uptime_ms, &uptime_ms/0)
     }}
  end

  @impl GenServer
  def handle_call(:private_key, _from, state) do
    reply =
      if state.uptime_ms.() < @window_ms,
        do: {:ok, state.keypair.private_key},
        else: {:error, :closed}

    {:reply, reply, state}
  end

  def handle_call(:public_key, _from, state), do: {:reply, state.keypair.public_key, state}
  def handle_call(:fingerprint, _from, state), do: {:reply, state.keypair.fingerprint, state}

  # A crash report prints the state: keep the private key out of it.
  @impl GenServer
  def format_status(status), do: Map.replace(status, :state, :hidden)

  # The frame restarts whenever the Erlang VM stops, so the VM's age is the
  # time since it started.
  defp uptime_ms do
    :erlang.monotonic_time(:millisecond) -
      :erlang.convert_time_unit(:erlang.system_info(:start_time), :native, :millisecond)
  end

  # -- The key --

  @doc "Where the key pair is kept."
  @spec key_file() :: Path.t()
  def key_file, do: Path.join(Paths.data_dir(), "ssh_access_key")

  @doc """
  The key pair in `file`, or a new one saved there. A new one that can't
  be saved still works until the frame restarts, when another is made.
  """
  @spec load_or_generate(Path.t()) :: Keypair.t()
  def load_or_generate(file) do
    case load(file) do
      {:ok, keypair} ->
        keypair

      :error ->
        keypair = generate()

        case PrivateFile.write(file, Jason.encode!(Map.from_struct(keypair))) do
          :ok ->
            Logger.info("SSH: made the frame's key (#{keypair.fingerprint})")

          {:error, reason} ->
            Logger.error("SSH: couldn't save the frame's key (#{inspect(reason)})")
        end

        keypair
    end
  end

  defp load(file) do
    with {:ok, text} <- File.read(file),
         {:ok, %{"public_key" => public, "private_key" => private, "fingerprint" => fingerprint}}
         when is_binary(public) and is_binary(private) and is_binary(fingerprint) <-
           Jason.decode(text) do
      {:ok, %Keypair{public_key: public, private_key: private, fingerprint: fingerprint}}
    else
      _ -> :error
    end
  end

  @doc "A new key pair."
  @spec generate() :: Keypair.t()
  def generate do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    record = {{:ECPoint, public}, {:namedCurve, @ed25519_oid}}

    line =
      [{record, [comment: String.to_charlist(@comment)]}]
      |> :ssh_file.encode(:auth_keys)
      |> IO.iodata_to_binary()
      |> String.trim_trailing()

    %Keypair{
      public_key: line,
      private_key: private_key_file(public, private),
      fingerprint: to_string(:ssh.hostkey_fingerprint(:sha256, record))
    }
  end

  defp private_key_file(public, private) do
    type = string("ssh-ed25519")
    # The same number twice, which a reader checks after decrypting. There
    # is nothing to decrypt here.
    check = :crypto.strong_rand_bytes(4)

    keys =
      pad(
        check <>
          check <> type <> string(public) <> string(private <> public) <> string(@comment)
      )

    body =
      "openssh-key-v1\0" <>
        string("none") <>
        string("none") <>
        string("") <>
        <<1::32>> <>
        string(type <> string(public)) <>
        string(keys)

    lines =
      body
      |> Base.encode64()
      |> String.graphemes()
      |> Enum.chunk_every(70)
      |> Enum.map_join("\n", &Enum.join/1)

    "-----BEGIN OPENSSH PRIVATE KEY-----\n" <> lines <> "\n-----END OPENSSH PRIVATE KEY-----\n"
  end

  defp string(binary), do: <<byte_size(binary)::32, binary::binary>>

  # To a multiple of 8 bytes, with 1, 2, 3...
  defp pad(binary) do
    count = rem(8 - rem(byte_size(binary), 8), 8)
    binary <> for(byte <- 1..count//1, into: <<>>, do: <<byte>>)
  end

  # -- The SSH server --

  @doc """
  Make the server's host key in `dir` if it has none. NervesSSH makes one
  itself, but hands OTP's server the new key in a form it stopped taking,
  so the server's first start would fail (it reads the saved file fine).
  """
  @spec ensure_host_key(Path.t()) :: :ok | {:error, File.posix()}
  def ensure_host_key(dir) do
    file = Path.join(dir, "ssh_host_ed25519_key")

    if File.regular?(file) do
      :ok
    else
      {public, private} = :crypto.generate_key(:eddsa, :ed25519)
      PrivateFile.write(file, private_key_file(public, private))
    end
  end

  # NervesSSH is a dependency of the devices only: `apply/3` keeps the
  # compiler and Dialyzer from looking for it on the host.
  # credo:disable-for-lines:40 Credo.Check.Refactor.Apply
  defp daemon(keypair) do
    if Code.ensure_loaded?(NervesSSH) do
      keys = [keypair.public_key | Application.get_env(:picture_rail, :ssh_authorized_keys, [])]
      system_dir = Path.join(Paths.data_dir(), "ssh")

      with {:error, reason} <- ensure_host_key(system_dir),
           do: Logger.error("SSH: couldn't save the host key (#{inspect(reason)})")

      options =
        apply(NervesSSH.Options, :with_defaults, [
          [
            authorized_keys: keys,
            system_dir: system_dir,
            # NervesSSH writes the key list here on every start
            user_dir: Path.join(Paths.memory_dir(), "ssh_user")
          ]
        ])

      options =
        if Application.get_env(:picture_rail, :ssh_firmware_upload, false),
          do: options,
          else: apply(NervesSSH.Options, :remove_subsystem, [options, ~c"fwup"])

      # Under a supervisor of its own that isn't restarted: an SSH server
      # that keeps failing is given up on, and the frame carries on.
      [
        %{
          id: PictureRail.SSHAccess.Daemon,
          type: :supervisor,
          restart: :temporary,
          start:
            {Supervisor, :start_link,
             [[{NervesSSH, options}], [strategy: :one_for_one, max_restarts: 5, max_seconds: 60]]}
        }
      ]
    else
      []
    end
  end
end
