defmodule PictureRail.Settings.Watcher do
  @moduledoc """
  Keeps the settings file loaded, and writes it.

  Loads it at start, re-reads it within ten seconds of a change (an edit
  over SSH) or on `reload/0`, and hands every successfully loaded version
  to the `:settings` controller. A file that doesn't validate is reported
  and the previous settings stay in use.

  `update/2` is how the Setup page and the web page save: it changes
  sections of the file and loads the result, serialized with the reloads.
  A missing file is fine: the frame guides setting it up. Frames set up
  before that have a template written on first boot; while unedited it
  still counts as not set up (`:template`).

  The file holds credentials, so its mode is kept at 0600.
  """
  use GenServer

  require Logger

  alias PictureRail.{PrivateFile, Settings}
  alias PictureRail.Setup.{Field, Secret}

  @poll_ms 10_000

  # Written on first boot by earlier versions; recognized, no longer written.
  @template """
  {
    "immich": {
      "url": "https://photos.example.com",
      "api_key": "",
      "album_ids": []
    },
    "home_assistant": {
      "url": "http://homeassistant.local:8123",
      "token": ""
    }
  }
  """

  @type status :: :ok | :missing | :template | {:error, [String.t()]}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The settings in use."
  @spec current(GenServer.server()) :: Settings.t()
  def current(server \\ __MODULE__), do: GenServer.call(server, :current)

  @doc "The settings in use and the status of the last load."
  @spec state(GenServer.server()) :: {Settings.t(), status()}
  def state(server \\ __MODULE__), do: GenServer.call(server, :state)

  @doc "Re-read the file now."
  @spec reload(GenServer.server()) :: :ok | {:error, [String.t()]}
  def reload(server \\ __MODULE__), do: GenServer.call(server, :reload)

  @doc """
  Change sections of the settings file and load the result.

  `sections` maps section names to the values to set in them (string
  keys); a `nil` section is removed. Keys left out of a section keep their
  value, and so does a secret given as `""` or `nil` (secrets are never
  shown, only replaced), unless the section now points at another server
  (`PictureRail.Setup.Field.same_server?/3`): then it has to be given
  again. Keys and sections this version doesn't know are kept.

  `"photo_source"` isn't a section of the file: its values, with a
  `"type"`, change that one photo source in `photo_sources`, and leave the
  others alone. A `photo_source` or `immich` section from an older version
  is moved into `photo_sources` by any update.

  The result is validated as a whole: on errors nothing is written and
  they're returned. Otherwise the file is replaced atomically, private
  from the first byte (`PictureRail.PrivateFile`), and loaded. A file that
  isn't valid JSON is never overwritten.

  Instead of the sections, a function works them out from the settings as
  they are when the change is made (`{:ok, sections}`), or refuses
  (`{:error, reason}`, which is returned): for a change that depends on
  what is saved, like one item of a list. It runs in this process, so it
  must be quick and must not call it.
  """
  @spec update(
          %{String.t() => map() | nil} | (Settings.t() -> {:ok, map()} | {:error, term()}),
          GenServer.server()
        ) :: :ok | {:error, [String.t()] | term()}
  def update(sections, server \\ __MODULE__)

  def update(sections, server) when is_map(sections),
    do: GenServer.call(server, {:update, %Secret{value: sections}})

  def update(fun, server) when is_function(fun, 1),
    do: GenServer.call(server, {:update, fun})

  @impl GenServer
  def init(opts) do
    state = %{
      path: Keyword.get_lazy(opts, :path, &PictureRail.Paths.settings_file/0),
      poll_ms: Keyword.get(opts, :poll_ms, @poll_ms),
      notify: Keyword.get(opts, :notify, &notify_app/2),
      mtime: nil,
      settings: Settings.defaults(),
      status: :missing
    }

    {:ok, state, {:continue, :load}}
  end

  @impl GenServer
  def handle_continue(:load, state) do
    state = load(state)
    Process.send_after(self(), :poll, state.poll_ms)
    {:noreply, state}
  end

  @impl GenServer
  def handle_call(:current, _from, state), do: {:reply, state.settings, state}
  def handle_call(:state, _from, state), do: {:reply, {state.settings, state.status}, state}

  def handle_call(:reload, _from, state) do
    state = load(state)

    reply =
      case state.status do
        {:error, errors} -> {:error, errors}
        _ -> :ok
      end

    {:reply, reply, state}
  end

  def handle_call({:update, fun}, from, state) when is_function(fun, 1) do
    # as the file is now, not as it was at the last look
    state = load(state)

    case run(fun, state.settings) do
      {:ok, sections} when is_map(sections) ->
        handle_call({:update, %Secret{value: sections}}, from, state)

      {:error, _reason} = refused ->
        {:reply, refused, state}

      _other ->
        {:reply, {:error, ["The change couldn't be worked out"]}, state}
    end
  end

  def handle_call({:update, %Secret{value: sections}}, _from, state) do
    with {:ok, current} <- read_json(state.path),
         {:ok, merged} <- merge(current, sections),
         {:ok, _settings} <- Settings.parse(merged),
         :ok <- write(state.path, merged) do
      state = load(state)

      case state.status do
        {:error, errors} -> {:reply, {:error, errors}, state}
        _ -> {:reply, :ok, state}
      end
    else
      {:error, errors} -> {:reply, {:error, errors}, state}
    end
  end

  @impl GenServer
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, state.poll_ms)
    if mtime(state.path) != state.mtime, do: {:noreply, load(state)}, else: {:noreply, state}
  end

  # The caller's function works on what was typed, here in the process
  # that holds the settings: a mistake in it is the caller's answer, not
  # the end of this process.
  defp run(fun, settings) do
    fun.(settings)
  rescue
    error ->
      # not its message: that can hold what was typed, a key too
      Logger.error("Settings: a change failed (#{inspect(error.__struct__)})")
      :failed
  catch
    kind, _reason ->
      Logger.error("Settings: a change failed (#{kind})")
      :failed
  end

  defp load(state) do
    mtime = mtime(state.path)
    secure(state.path)

    case read(state.path) do
      {:ok, settings, status} ->
        Logger.info("Settings: loaded #{state.path} (#{inspect(status)})")
        state.notify.(settings, status)
        %{state | settings: settings, status: status, mtime: mtime}

      {:error, errors} ->
        Logger.error(
          "Settings: #{state.path} is invalid, keeping the previous settings:\n  " <>
            Enum.join(errors, "\n  ")
        )

        state.notify.(state.settings, {:error, errors})
        %{state | status: {:error, errors}, mtime: mtime}
    end
  end

  # The unedited template means "not configured yet", not an invalid file.
  defp read(path) do
    case File.read(path) do
      {:ok, @template} ->
        {:ok, Settings.defaults(), :template}

      {:ok, json} ->
        with {:ok, settings} <- Settings.decode(json), do: {:ok, settings, :ok}

      {:error, :enoent} ->
        {:ok, Settings.defaults(), :missing}

      {:error, reason} ->
        {:error, ["can't read #{path}: #{:file.format_error(reason)}"]}
    end
  end

  # The file as JSON, to change and write back. Nothing (or the unedited
  # template) is an empty object; JSON that doesn't parse is left alone.
  defp read_json(path) do
    case File.read(path) do
      {:ok, @template} ->
        {:ok, %{}}

      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{} = map} -> {:ok, map}
          {:ok, _other} -> {:error, ["the settings file must contain a JSON object"]}
          {:error, error} -> {:error, ["not valid JSON: #{Exception.message(error)}"]}
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, ["can't read #{path}: #{:file.format_error(reason)}"]}
    end
  end

  defp merge(current, sections) do
    Enum.reduce(sections, migrate(current), fn
      section, {:ok, acc} -> merge_into(acc, section)
      _section, error -> error
    end)
  end

  defp merge_into(acc, {"photo_source", nil}), do: {:ok, Map.delete(acc, "photo_sources")}

  defp merge_into(acc, {"photo_source", %{"type" => type} = values}) when is_binary(type) do
    # `null` in a file edited by hand is none
    sources = with nil <- acc["photo_sources"], do: %{}
    values = Map.delete(values, "type")

    with {:ok, section} <- merge_section({"photo_source", type}, sources[type], values),
         do: {:ok, Map.put(acc, "photo_sources", Map.put(sources, type, section))}
  end

  defp merge_into(_acc, {"photo_source", _values}),
    do: {:error, ["photo_source.type is required"]}

  defp merge_into(acc, {name, nil}), do: {:ok, Map.delete(acc, name)}

  defp merge_into(acc, {name, values}) do
    with {:ok, section} <- merge_section(name, Map.get(acc, name), values),
         do: {:ok, Map.put(acc, name, section)}
  end

  # Files from when there was one photo source at a time (`photo_source`,
  # with its type) and from before photo sources (`immich`): what they have
  # goes into `photo_sources`.
  defp migrate(map) do
    with {:ok, sources} <- Settings.source_sections(map) do
      map = Map.drop(map, ["photo_source", "immich"])
      {:ok, if(sources == %{}, do: map, else: Map.put(map, "photo_sources", sources))}
    end
  end

  defp merge_section(name, old, values) do
    old = if is_map(old), do: old, else: %{}
    fields = Settings.fields(name)
    secrets = Field.secret_keys(fields)

    merged = put_values(old, values, secrets)

    # a kept secret only goes to the server it was given for
    kept = for key <- secrets, Map.get(values, key) in [nil, ""], Map.has_key?(old, key), do: key

    if kept == [] or Field.same_server?(fields, old, merged),
      do: {:ok, merged},
      else: {:error, for(key <- kept, do: "#{label(name)}.#{key} #{Field.retype()}")}
  end

  defp label({"photo_source", type}), do: "photo_sources.#{type}"
  defp label(name), do: name

  defp put_values(old, values, secrets) do
    Enum.reduce(values, old, fn {key, value}, acc ->
      cond do
        value in [nil, ""] and key in secrets -> acc
        value == nil -> Map.delete(acc, key)
        true -> Map.put(acc, key, value)
      end
    end)
  end

  defp write(path, map) do
    case PrivateFile.write(path, [Jason.encode_to_iodata!(map, pretty: true), "
"]) do
      :ok -> :ok
      {:error, reason} -> {:error, ["can't write #{path}: #{:file.format_error(reason)}"]}
    end
  end

  # Credentials: keep the file private to its owner.
  defp secure(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        Logger.warning("Settings: #{path} was readable by others; setting its mode to 0600")
        File.chmod(path, 0o600)

      _ ->
        :ok
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime, size: size}} -> {mtime, size}
      {:error, _} -> nil
    end
  end

  defp notify_app(settings, status) do
    if Process.whereis(PictureRail.App) do
      Solve.dispatch(PictureRail.App, :settings, :loaded, {settings, status})
    end

    :ok
  end
end
