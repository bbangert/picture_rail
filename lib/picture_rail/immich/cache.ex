defmodule PictureRail.Immich.Cache do
  @moduledoc """
  The rolling photo cache behind the slideshow.

  It indexes every photo in the selected albums, shuffles them once per
  pass, and keeps the next `cache.window` (default 25) downloaded in the
  photo cache directory, one download at a time. `next/3` hands out the
  next downloaded photo without ever waiting on the network.

  On the frames that directory is in memory (`PictureRail.Paths`), as their
  storage wears out. So the window is also full once its files and those of
  the photos on screen take `:max_bytes`, and it's gone after a reboot:
  without network there are no photos then until it's back.

  A pass shows every photo once before any comes round again. The photos
  it has downloaded are remembered in `seen.log` next to the manifest (a
  line appended per photo, once its download is in the manifest), so a
  restart of this process, or the albums changing, carries on with the photos the pass
  hasn't shown yet instead of starting over; the log is cleared when a
  new pass starts. A download cut short by a restart leaves its photo in
  the pass; one that fails (a timeout) counts as tried for the rest of
  this pass only, so the next pass tries it again.

  When new photos can be fetched, a photo that has been shown is deleted
  and the window refills. When they can't (Immich unreachable, or the
  albums fit in the window), shown photos go back to the end of the window
  instead, so the slideshow keeps cycling what it has.

  The slideshow asks for a photo while the one before it is on screen, and
  may ask again without having shown it, when the frame is turned. So it says
  which photos are on screen each time. Those keep their files, whatever
  becomes of them here, as the renderer can need them again.

  `next/3` can ask for photos that fit the screen only
  (`PictureRail.PhotoFit`). The window then fills with those, as if the
  albums had no others; when none of their photos fits, it carries on with
  all of them. When the frame is turned, photos that no longer fit make way
  for ones that do, and haven't been seen. Until those arrive `next/3`
  answers `:none`, and the photo on screen stays; offline with none on disk,
  the others are shown after all.

  The albums are checked for changes every ten minutes, and whenever the
  frame is turned: turning it is a way to ask for new photos now.

  A manifest next to the photos lists the window, so it survives a restart
  of this process. Files are checked on start (present, non-empty, a JPEG or
  PNG header); anything else in the directory is removed. Each source has
  a directory of its own (`PictureRail.Paths.photo_cache_dir/1`) and its
  share of the memory (`max_bytes/1` when it starts, `set_max_bytes/2`
  as the sources' photo counts become known, and `:limit`, a function
  giving the latest of those, when it is started again), so several can
  run side by side. The
  manifest says whose photos they are (`:label`): another's are removed,
  but for those on screen.

  Every Immich request (connecting, listing albums and photos, downloads)
  runs in a task, so the process only ever does in-memory work and `next/3`
  and `stats/1` answer at once even while Immich hangs. One request and
  one download run at a time. Each carries the configuration generation it
  was started under: a result from before a settings change is dropped
  (a download's files deleted), so a deselected album can't slip in.
  Timers carry a token, so a stale one is ignored.

  It is the process of the Immich photo source (`PictureRail.Immich.Source`)
  and of the iCloud and Lightroom ones (`PictureRail.ICloud.Source`,
  `PictureRail.Lightroom.Source`), which pass their own `:api`, `:config`,
  `:select`, `:label` and `:type`; "Immich" here stands for whichever
  server it is. `supervised/2` is the child spec they all use.
  Status (reported to the `:photos` controller, under `:type`): `:unconfigured`,
  `:connecting`, `:online`, `:offline`, `:invalid_key`,
  `{:missing_permission, message}` or `:no_albums`.
  """
  use GenServer

  require Logger

  alias PictureRail.Immich.{Album, Asset, Source}
  alias PictureRail.PhotoFit
  alias PictureRail.Settings

  @type entry :: %{
          asset: Asset.t(),
          path: Path.t(),
          clip: Path.t() | nil,
          bytes: non_neg_integer()
        }
  @type status ::
          :unconfigured
          | :connecting
          | :online
          | :offline
          | :invalid_key
          | {:missing_permission, String.t()}
          | :no_albums

  @defaults [
    api: PictureRail.Immich.Client,
    backoff_initial_ms: 5_000,
    backoff_max_ms: 300_000,
    # before the next download after a failed one; doubles while they all fail
    download_retry_ms: 1_000,
    album_poll_ms: 600_000,
    # the most the files take, give or take a photo: the frames' /tmp holds
    # about 95 MB, and a photo is usually under 1 MB
    max_bytes: 40 * 1024 * 1024,
    task_sup: PictureRail.TaskSup,
    app: PictureRail.App,
    # names the server in the log
    label: "Immich",
    # the photo source's type: whose stats they are
    type: "immich"
  ]

  @doc """
  The most a source's files take when `share` of the memory for downloaded
  photos is its own (`1.0`: all of it).
  """
  @spec max_bytes(number()) :: pos_integer()
  def max_bytes(share), do: trunc(@defaults[:max_bytes] * share)

  # -- API --

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  A source's child spec: the cache (registered as `name`) and the tasks it
  downloads in, as one subtree that lives and dies together
  (`:one_for_all`). Stopping the source stops the cache, then its tasks,
  before a replacement can start and tidy the same directory, and a crashed
  cache takes its downloads with it for the same reason. The tasks come
  first: the cache can start some in init.
  """
  @spec supervised(GenServer.name(), keyword()) :: Supervisor.child_spec()
  def supervised(name, opts \\ []) do
    tasks = tasks_name(name)

    children = [
      {Task.Supervisor, name: tasks},
      {__MODULE__, Keyword.merge(opts, name: name, task_sup: tasks)}
    ]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_all]]}
    }
  end

  # Next to the cache's name: in its registry, or beside its atom.
  defp tasks_name({:via, Registry, {registry, key, _value}}),
    do: {:via, Registry, {registry, {__MODULE__, :tasks, key}}}

  defp tasks_name(name) when is_atom(name), do: Module.concat(name, Tasks)

  @doc "`next/3` as a photo source answers it (`t:PictureRail.PhotoSource.photo/0`)."
  @spec next_photo(GenServer.server(), PhotoFit.screen(), [Path.t()]) ::
          {:ok, PictureRail.PhotoSource.photo()} | :none
  def next_photo(server, screen, showing) do
    case next(server, screen, showing) do
      {:ok, %{asset: asset, path: path, clip: clip}} ->
        {:ok, %{id: asset.id, path: path, width: asset.width, height: asset.height, clip: clip}}

      :none ->
        :none
    end
  end

  @doc """
  The next photo to show: `{:ok, entry}`, or `:none` while nothing is
  downloaded yet. Never waits on the network (requests run in tasks).
  With a `screen`, one that fits it, as far as there are any; `:none` while
  the first of those is on its way. The photos handed out before lose their
  files, but for those in `showing` (their paths).
  """
  @spec next(GenServer.server(), PhotoFit.screen(), [Path.t()]) :: {:ok, entry()} | :none
  def next(server \\ __MODULE__, screen \\ nil, showing \\ []),
    do: GenServer.call(server, {:next, screen, showing})

  @doc "Status and counts, for the UI and the IEx shell."
  @spec stats(GenServer.server()) :: map()
  def stats(server \\ __MODULE__), do: GenServer.call(server, :stats)

  # -- GenServer --

  @impl GenServer
  def init(opts) do
    opts = @defaults |> Keyword.merge(opts) |> current_limit()

    state = %{
      api: opts[:api],
      opts: Map.new(opts),
      dir: Keyword.get_lazy(opts, :dir, &PictureRail.Paths.photo_cache_dir/0),
      # the source's part of the settings (nil: not set up), and which of
      # the listed albums it wants
      config_fun: Keyword.get(opts, :config, &Source.immich/1),
      select_fun: Keyword.get(opts, :select, &select_albums/2),
      settings_fun: Keyword.get(opts, :settings, &Settings.current/0),
      notify: Keyword.get(opts, :notify, &notify_app(opts[:type], &1)),
      immich: nil,
      window: 25,
      include_live?: true,
      conn: nil,
      # with nothing to connect with, which a source may have its own word for
      status: Keyword.get(opts, :unset_status, :unconfigured),
      version: nil,
      album_versions: %{},
      album_ids: [],
      # every photo, and what's left of the current pass in shuffled order
      index: [],
      pass: [],
      # keys of the photos the current pass has taken (`seen.log`), and of
      # those whose download failed in it (tried again in the next pass)
      seen: MapSet.new(),
      failed: MapSet.new(),
      ready: :queue.new(),
      # photos have to fit this (nil: any will do)
      screen: nil,
      current: nil,
      # handed out and maybe in use, `current` too: their files stay
      kept: [],
      download: nil,
      # a download failed: no other until the timer has gone off and the
      # server answered; and how long that takes the next time
      paused?: false,
      retry_ms: opts[:download_retry_ms],
      # the Immich request in flight: {task ref, kind, generation}
      op: nil,
      # bumped when the server or albums change; tags requests and downloads
      gen: 0,
      backoff_ms: opts[:backoff_initial_ms],
      timer: nil,
      app_monitor: nil,
      # the frame's, to notice it being turned (nil: not known yet)
      orientation: nil,
      bad: MapSet.new()
    }

    {:ok, state, {:continue, :start}}
  end

  # Started again by its supervisor, a cache has the options it first
  # started with: `:limit` gives what it was told since (`set_max_bytes/2`),
  # before the photos from then are trimmed to less.
  defp current_limit(opts) do
    case opts[:limit] && opts[:limit].() do
      bytes when is_integer(bytes) and bytes > 0 -> Keyword.put(opts, :max_bytes, bytes)
      _ -> opts
    end
  end

  @doc """
  Delete the photos a cache that has stopped left in `dir`, but for those
  it had handed out last: they may still be on screen. Its list of them
  stays too, so a cache that starts there again knows them and keeps them
  until they're off the screen.
  """
  @spec discard(Path.t()) :: :ok
  def discard(dir) do
    kept =
      with {:ok, json} <- File.read(Path.join(dir, "manifest.json")),
           {:ok, %{"kept" => kept}} when is_list(kept) <- Jason.decode(json) do
        for %{} = entry <- kept, file <- [entry["file"], entry["clip"]], is_binary(file), do: file
      else
        _ -> []
      end

    with {:ok, files} <- File.ls(dir) do
      for file <- files,
          file not in ["manifest.json" | kept],
          do: File.rm_rf(Path.join(dir, file))
    end

    :ok
  end

  @doc """
  Say what is on screen (`showing`, their paths) without asking for a
  photo: the files of photos handed out earlier that aren't go.
  """
  @spec release(GenServer.server(), [Path.t()]) :: :ok
  def release(server, showing), do: GenServer.cast(server, {:release, showing})

  @doc """
  Change the most the files may take (`:max_bytes`) while running. With
  less, photos waiting to be shown go until the rest fit; those on screen
  stay. With more, the window fills further.
  """
  @spec set_max_bytes(GenServer.server(), pos_integer()) :: :ok
  def set_max_bytes(server, bytes) when is_integer(bytes) and bytes > 0,
    do: GenServer.cast(server, {:max_bytes, bytes})

  @impl GenServer
  def handle_cast({:release, showing}, state) do
    released = let_go(state, showing)
    {:noreply, if(released.kept == state.kept, do: state, else: write_manifest(released))}
  end

  def handle_cast({:max_bytes, bytes}, state) do
    ready = :queue.len(state.ready)
    state = put_in(state.opts.max_bytes, bytes) |> trim_window(:unsee) |> maybe_download()
    # fewer are ready, which nothing else may say for a while
    {:noreply, if(:queue.len(state.ready) == ready, do: state, else: report(state))}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    File.mkdir_p!(state.dir)
    state = state |> restore_manifest() |> subscribe_settings() |> apply_settings()
    # its own word for having nothing to connect with is said at the start
    # too, where nothing changed to say it
    idle? = state.immich == nil and state.status != :unconfigured
    {:noreply, if(idle?, do: report(state), else: state)}
  end

  @impl GenServer
  def handle_call({:next, screen, showing}, _from, state) do
    state = state |> let_go(showing) |> set_screen(screen)

    case next_ready(state) do
      {entry, rest} ->
        kept = [entry | Enum.reject(state.kept, &(&1.path == entry.path))]
        state = retire(state.current, %{state | ready: rest, current: entry, kept: kept})
        state = state |> write_manifest() |> maybe_download()
        {:reply, {:ok, entry}, state}

      nil ->
        {:reply, maybe_current(state), state}
    end
  end

  def handle_call(:stats, _from, state), do: {:reply, stats_of(state), state}

  @impl GenServer
  # Timers carry the token they were armed with; a stale one is ignored.
  def handle_info({:connect, token}, %{timer: {_ref, token}} = state),
    do: {:noreply, connect(%{state | timer: nil})}

  def handle_info({:poll_albums, token}, %{timer: {_ref, token}} = state),
    do: {:noreply, poll_albums(%{state | timer: nil})}

  # By hand (the IEx shell, tests): poll now.
  def handle_info(:poll_albums, state), do: {:noreply, poll_albums(cancel_timer(state))}

  def handle_info({ref, result}, %{op: {ref, kind, gen}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | op: nil}
    {:noreply, if(gen == state.gen, do: op_done(kind, result, state), else: state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{op: {ref, kind, gen}} = state) do
    Logger.warning("#{state.opts.label} cache: #{inspect(kind)} crashed: #{inspect(reason)}")
    state = %{state | op: nil}
    {:noreply, if(gen == state.gen, do: failed(state, :offline), else: state)}
  end

  def handle_info({ref, result}, %{download: {ref, asset, gen}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, download_done(result, asset, gen, %{state | download: nil})}
  end

  # A crashed download counts as a failed one (tried again next pass).
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{download: {ref, asset, gen}} = state) do
    Logger.warning(
      "#{state.opts.label} cache: download of #{asset.id} crashed: #{inspect(reason)}"
    )

    state = %{state | download: nil}
    {:noreply, if(gen == state.gen, do: retry_later(state, asset), else: maybe_download(state))}
  end

  # The frame was turned: check the albums now.
  def handle_info(
        %Solve.Message{
          payload: %Solve.Update{
            controller_name: :orientation,
            exposed_state: %{orientation: new}
          }
        },
        state
      ) do
    turned? = state.orientation not in [nil, new]
    state = %{state | orientation: new}
    {:noreply, if(turned?, do: check_now(state), else: state)}
  end

  # A stopped controller has no state.
  def handle_info(%Solve.Message{payload: %Solve.Update{controller_name: :orientation}}, state),
    do: {:noreply, state}

  # The settings controller changed: re-read them (with credentials).
  def handle_info(%Solve.Message{}, state), do: {:noreply, apply_settings(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{app_monitor: ref} = state) do
    Process.send_after(self(), :resubscribe, 1_000)
    {:noreply, %{state | app_monitor: nil}}
  end

  def handle_info(:resubscribe, state),
    do: {:noreply, state |> subscribe_settings() |> apply_settings()}

  def handle_info(_message, state), do: {:noreply, state}

  # -- Settings --

  defp subscribe_settings(state) do
    app = state.opts.app

    case app && Process.whereis(app) do
      pid when is_pid(pid) ->
        Solve.subscribe(app, :settings)
        state = %{state | app_monitor: Process.monitor(pid)}

        case Solve.subscribe(app, :orientation) do
          %{orientation: orientation} -> %{state | orientation: orientation}
          _ -> state
        end

      _ ->
        if app, do: Process.send_after(self(), :resubscribe, 1_000)
        state
    end
  end

  defp apply_settings(state) do
    settings = state.settings_fun.()
    immich = state.config_fun.(settings)
    window = settings.cache.window
    include_live? = settings.cache.include_live_photos

    cond do
      immich == state.immich and not (immich == nil and photos?(state)) ->
        %{state | window: window, include_live?: include_live?}
        |> trim_window()
        |> maybe_download()

      # also at the start, with photos from before it was turned off
      immich == nil ->
        Logger.info("#{state.opts.label} cache: not configured")

        # nothing of it is to be shown any more: the photos go, but for
        # those on screen (`kept`, until they're released)
        waiting = :queue.to_list(state.ready)

        cancel_timer(state)
        |> Map.merge(%{
          immich: nil,
          conn: nil,
          gen: state.gen + 1,
          window: window,
          include_live?: include_live?,
          album_versions: %{},
          album_ids: [],
          index: [],
          pass: [],
          ready: :queue.new(),
          current: nil
        })
        |> delete_unused(waiting)
        |> write_manifest()
        |> set_status(Map.get(state.opts, :unset_status, :unconfigured))

      true ->
        state
        |> cancel_timer()
        |> Map.merge(%{
          immich: immich,
          gen: state.gen + 1,
          conn: Map.get_lazy(state.opts, :conn, fn -> state.api.connect(immich) end),
          window: window,
          include_live?: include_live?,
          album_versions: %{},
          backoff_ms: state.opts.backoff_initial_ms,
          paused?: false,
          retry_ms: state.opts.download_retry_ms
        })
        |> trim_window()
        |> set_status(:connecting)
        |> connect()
    end
  end

  defp photos?(state), do: state.current != nil or not :queue.is_empty(state.ready)

  # -- Connecting and listing --

  defp connect(state), do: start_op(state, :connect, [])
  defp poll_albums(state), do: start_op(state, :poll, [])

  # Ahead of the timer: a poll, or another try at connecting. A request
  # already under way will do, and it arms the timer itself.
  defp check_now(%{op: {_ref, _kind, gen}, gen: gen} = state), do: state
  defp check_now(%{status: :online} = state), do: state |> cancel_timer() |> poll_albums()
  defp check_now(%{conn: nil} = state), do: state
  defp check_now(state), do: state |> cancel_timer() |> connect()

  # One Immich request at a time, in a task. A request from an older
  # generation still running doesn't hold up one for the current settings
  # (its result is dropped when it arrives).
  defp start_op(%{conn: nil} = state, _kind, _args), do: state
  defp start_op(%{op: {_ref, _kind, gen}} = state, _kind2, _args) when gen == state.gen, do: state

  defp start_op(state, kind, args) do
    {api, conn} = {state.api, state.conn}

    task =
      Task.Supervisor.async_nolink(state.opts.task_sup, fn -> request(api, conn, kind, args) end)

    %{state | op: {task.ref, kind, state.gen}}
  end

  # Runs in the task.
  defp request(api, conn, :connect, []) do
    with :ok <- call(api, conn, :ping, []),
         {:ok, version} <- call(api, conn, :version, []),
         {:ok, albums} <- call(api, conn, :list_albums, []),
         do: {:ok, {version, albums}}
  end

  defp request(api, conn, :poll, []), do: call(api, conn, :list_albums, [])

  defp request(api, conn, :list, [album_ids, version]),
    do: call(api, conn, :list_album_images, [album_ids, version])

  defp op_done(_kind, {:error, reason}, state), do: failed(state, reason)

  defp op_done(:connect, {:ok, {version, albums}}, state) do
    %{state | version: version, backoff_ms: state.opts.backoff_initial_ms, paused?: false}
    |> refresh_index(albums)
    |> maybe_download()
    |> schedule(:poll_albums, state.opts.album_poll_ms)
  end

  defp op_done(:poll, {:ok, albums}, state) do
    %{state | paused?: false}
    |> refresh_index(albums)
    |> maybe_download()
    |> schedule(:poll_albums, state.opts.album_poll_ms)
  end

  defp op_done({:list, album_ids, versions}, {:ok, assets}, state) do
    Logger.info(
      "#{state.opts.label} cache: #{length(assets)} photos in #{length(album_ids)} album(s)"
    )

    %{state | index: assets, album_ids: album_ids, album_versions: versions, pass: []}
    |> forget_removed()
    |> drop_removed()
    |> set_status(:online)
    |> ensure_timer()
    |> maybe_download()
    # the photo count changed
    |> report()
  end

  # The timer can go off during the listing, when it can't start a request.
  defp ensure_timer(%{timer: nil} = state),
    do: schedule(%{state | paused?: false}, :poll_albums, state.opts.album_poll_ms)

  defp ensure_timer(state), do: state

  # Re-list the photos only when a selected album's change fields moved.
  defp refresh_index(state, albums) do
    selected = state.select_fun.(albums, state.immich)
    versions = Map.new(selected, &{&1.id, Album.version(&1)})

    cond do
      selected == [] ->
        Logger.warning("#{state.opts.label} cache: none of the configured albums were found")
        %{state | album_ids: []} |> set_status(:no_albums)

      versions == state.album_versions ->
        set_status(state, :online)

      true ->
        list_images(state, Enum.map(selected, & &1.id), versions)
    end
  end

  defp select_albums(albums, immich) do
    Enum.filter(albums, &(&1.id in immich.album_ids or &1.name in immich.album_names))
  end

  defp list_images(%{conn: nil} = state, _album_ids, _versions), do: state

  defp list_images(state, album_ids, versions) do
    {api, conn, version} = {state.api, state.conn, state.version}

    task =
      Task.Supervisor.async_nolink(state.opts.task_sup, fn ->
        request(api, conn, :list, [album_ids, version])
      end)

    %{state | op: {task.ref, {:list, album_ids, versions}, state.gen}}
  end

  defp failed(state, reason) do
    status =
      case reason do
        :invalid_key -> :invalid_key
        {:missing_permission, _} = missing -> missing
        _ -> :offline
      end

    delay = state.backoff_ms

    Logger.warning(
      "#{state.opts.label} cache: #{inspect(reason)}, retrying in #{div(delay, 1000)} s"
    )

    %{state | backoff_ms: min(delay * 2, state.opts.backoff_max_ms)}
    |> set_status(status)
    |> schedule(:connect, delay)
  end

  # The Immich side is outside our control: an exception there (a bug, an
  # unexpected response) is logged and treated like being offline, so it
  # can't take the app down with it.
  defp call(api, conn, function, args) do
    apply(api, function, [conn | args])
  rescue
    exception ->
      Logger.error(
        "Photo cache: #{inspect(api)}.#{function} raised: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      {:error, :offline}
  end

  # -- The window --

  # Photos that left the albums go.
  defp drop_removed(state) do
    keys = MapSet.new(state.index, &key/1)

    {keep, gone} =
      state.ready |> :queue.to_list() |> Enum.split_with(&MapSet.member?(keys, key(&1.asset)))

    # the one handed out last isn't handed out again either; its file
    # stays while it's on screen (`kept`)
    current =
      if state.current && MapSet.member?(keys, key(state.current.asset)), do: state.current

    %{state | ready: :queue.from_list(keep), current: current}
    |> delete_unused(gone)
    |> write_manifest()
  end

  # No more photos than the window, nor (but for one) than fit the memory
  # this cache has, with those on screen: it can be less than when they
  # were downloaded. One stays whatever those on screen take, or the
  # slideshow would stop. With `:unsee`, for a limit that came down while
  # running, those that go count as not shown: they are no longer seen, and
  # come first in what's left of the pass. (At a start it can't be told
  # which of them were shown, and they stay seen.)
  defp trim_window(state, seen \\ :keep) do
    ready = :queue.to_list(state.ready)
    # the files on screen stay whatever is trimmed, one that also waits too:
    # they are counted first, and a waiting photo only for a file of its own
    shown = Enum.uniq_by(state.kept, & &1.path)
    on_screen = MapSet.new(shown, & &1.path)

    {keep, _bytes} =
      ready
      |> Enum.take(state.window)
      |> Enum.flat_map_reduce(Enum.sum_by(shown, & &1.bytes), fn entry, bytes ->
        cost = if MapSet.member?(on_screen, entry.path), do: 0, else: entry.bytes

        if bytes < state.opts.max_bytes,
          do: {[entry], bytes + cost},
          else: {[], bytes}
      end)

    keep = if keep == [], do: Enum.take(ready, 1), else: keep
    extra = ready -- keep

    if extra == [] do
      state
    else
      state = %{state | ready: :queue.from_list(keep)} |> delete_unused(extra) |> write_manifest()
      if seen == :unsee, do: unsee(state, extra), else: state
    end
  end

  defp unsee(state, entries) do
    # one still on screen was shown: it waited only to be shown again
    on_screen = MapSet.new(state.kept, & &1.path)
    entries = Enum.reject(entries, &MapSet.member?(on_screen, &1.path))
    known = MapSet.new(state.index, &key/1)
    assets = for %{asset: asset} <- entries, MapSet.member?(known, key(asset)), do: asset
    gone = MapSet.new(entries, &key(&1.asset))

    # a pass just begun still lists those waiting: each has one place in it
    pass = assets ++ Enum.reject(state.pass, &MapSet.member?(gone, key(&1)))
    write_seen(%{state | pass: pass}, MapSet.difference(state.seen, gone))
  end

  # The frame was turned, or the setting changed: what's left of the pass
  # is worked out again, and the window fills with photos that fit.
  defp set_screen(%{screen: screen} = state, screen), do: state
  defp set_screen(state, screen), do: maybe_download(%{state | screen: screen, pass: []})

  # Which photos are wanted, as a function: those that fit the screen, or
  # all when the albums have none that does and can be downloaded.
  defp wanted(%{screen: nil}), do: fn _asset -> true end

  defp wanted(state) do
    fits? = &PhotoFit.fits?(&1, state.screen)

    if state.index == [] or Enum.any?(state.index, &(fits?.(&1) and not bad?(state, &1))),
      do: fits?,
      else: fn _asset -> true end
  end

  # The first wanted photo of the window, and the window without it. With
  # none there, nil if the one handed out last is wanted or one is on its
  # way, else whatever comes first.
  defp next_ready(state) do
    wanted? = wanted(state)

    case state.ready |> :queue.to_list() |> Enum.split_while(&(not wanted?.(&1.asset))) do
      {others, [entry | rest]} ->
        {entry, :queue.from_list(others ++ rest)}

      {[], []} ->
        nil

      {[first | rest], []} ->
        if state.current != nil and (wanted?.(state.current.asset) or coming?(state, wanted?)),
          do: nil,
          else: {first, :queue.from_list(rest)}
    end
  end

  defp coming?(state, wanted?) do
    refilling?(state) and
      Enum.any?(state.index, fn asset ->
        wanted?.(asset) and not bad?(state, asset) and not on_disk?(state, asset) and
          not MapSet.member?(state.failed, key(asset))
      end)
  end

  # Photos that don't fit give up their place to ones that do. They
  # haven't been shown, so the pass still has them when the frame is
  # turned back.
  defp drop_unwanted(%{screen: nil} = state), do: state

  defp drop_unwanted(state) do
    wanted? = wanted(state)

    case state.ready |> :queue.to_list() |> Enum.split_with(&wanted?.(&1.asset)) do
      {_keep, []} ->
        state

      {keep, gone} ->
        unseen = MapSet.new(gone, &key(&1.asset))

        %{state | ready: :queue.from_list(keep)}
        |> delete_unused(gone)
        |> write_manifest()
        |> write_seen(MapSet.difference(state.seen, unseen))
    end
  end

  # The photo handed out before this one: done with if it has left the
  # albums since (once they've been listed: offline, the restored window
  # keeps cycling) or if the window can refill with new photos; otherwise
  # sent round again.
  defp retire(nil, state), do: state

  defp retire(old, state) do
    removed? =
      state.album_versions != %{} and
        not Enum.any?(state.index, &(key(&1) == key(old.asset)))

    again = %{state | ready: :queue.in(old, state.ready)}
    if removed? or can_refill?(again), do: state, else: again
  end

  # What's neither on screen nor handed out last isn't needed any more.
  defp let_go(state, showing) do
    {kept, done} =
      Enum.split_with(state.kept, &(&1.path in showing or &1 == state.current))

    delete_unused(%{state | kept: kept}, done)
  end

  # Delete the files of these entries, but for those still in use.
  defp delete_unused(state, entries) do
    used = MapSet.new(state.kept ++ :queue.to_list(state.ready), & &1.path)

    # downloaded again: its file may be there before its entry
    used =
      case state.download do
        {_ref, asset, _gen} -> MapSet.put(used, photo_path(state, asset))
        nil -> used
      end

    for entry <- entries, not MapSet.member?(used, entry.path), do: delete_entry(entry)
    state
  end

  # With nothing else to hand out, the last one again; or none, if it doesn't
  # fit and one that does is on its way.
  defp maybe_current(%{current: nil}), do: :none

  defp maybe_current(%{current: entry} = state) do
    wanted? = wanted(state)
    if wanted?.(entry.asset) or not coming?(state, wanted?), do: {:ok, entry}, else: :none
  end

  # New photos can come in while the window refills and some photo
  # isn't on disk yet.
  defp can_refill?(state) do
    wanted? = wanted(state)

    refilling?(state) and
      Enum.any?(state.index, &(wanted?.(&1) and not on_disk?(state, &1)))
  end

  # Offline, or waiting after a failed download, the window has to last.
  defp refilling?(state), do: state.status == :online and not state.paused?

  defp on_disk?(state, asset) do
    k = key(asset)

    (state.current != nil and key(state.current.asset) == k) or
      Enum.any?(:queue.to_list(state.ready), &(key(&1.asset) == k))
  end

  defp maybe_download(%{download: download} = state) when download != nil, do: state
  defp maybe_download(%{paused?: true} = state), do: state
  defp maybe_download(%{status: status} = state) when status != :online, do: state

  defp maybe_download(state) do
    state = drop_unwanted(state)

    if full?(state) do
      state
    else
      case next_to_download(state) do
        {nil, state} -> state
        {asset, state} -> start_download(state, asset)
      end
    end
  end

  defp full?(state) do
    ready = :queue.to_list(state.ready)
    files = Enum.uniq_by(ready ++ state.kept, & &1.path)

    # with none ready the next one is fetched however large those on screen
    # are, or the slideshow would stop
    length(ready) >= state.window or
      (ready != [] and Enum.sum_by(files, & &1.bytes) >= state.opts.max_bytes)
  end

  # The next photo of the current pass that isn't on disk; the pass is
  # (re)built when it runs out.
  defp next_to_download(state, rebuilt? \\ false) do
    case Enum.split_while(
           state.pass,
           &(on_disk?(state, &1) or bad?(state, &1))
         ) do
      {_skipped, [asset | rest]} ->
        {asset, %{state | pass: rest}}

      {_skipped, []} when rebuilt? ->
        {nil, %{state | pass: []}}

      {_skipped, []} ->
        next_to_download(build_pass(state), true)
    end
  end

  # The rest of the current pass: the photos it hasn't seen, shuffled. When
  # it has seen them all, a new pass starts with every photo. Photos it
  # can't download don't count (they're never seen), nor do those that
  # failed in this pass, nor those already on disk: they're shown anyway,
  # and a pass left with only those would never download again. Only wanted
  # photos take part; the others keep their place in their own pass.
  defp build_pass(%{index: []} = state), do: state

  defp build_pass(state) do
    photos = Enum.filter(state.index, wanted(state))

    case Enum.reject(photos, &left_out?(state, &1)) do
      [] ->
        %{state | pass: Enum.shuffle(photos), failed: MapSet.new()}
        |> write_seen(MapSet.difference(state.seen, MapSet.new(photos, &key/1)))

      unseen ->
        %{state | pass: Enum.shuffle(unseen)}
    end
  end

  defp left_out?(state, asset) do
    k = key(asset)

    MapSet.member?(state.seen, k) or MapSet.member?(state.bad, k) or
      MapSet.member?(state.failed, k) or on_disk?(state, asset)
  end

  defp bad?(state, asset), do: MapSet.member?(state.bad, key(asset))

  # A photo the pass has downloaded: remembered, across restarts too.
  defp see(state, asset) do
    File.write(seen_path(state), seen_line(asset), [:append])
    %{state | seen: MapSet.put(state.seen, key(asset))}
  end

  # Photos that left the albums no longer count as seen.
  defp forget_removed(state) do
    keys = MapSet.new(state.index, &key/1)
    seen = for key <- state.seen, MapSet.member?(keys, key), into: MapSet.new(), do: key
    if seen == state.seen, do: state, else: write_seen(state, seen)
  end

  defp start_download(state, asset) do
    path = photo_path(state, asset)
    clip = if state.include_live? and asset.live_photo_video_id, do: clip_path(state, asset)
    api = state.api
    conn = state.conn

    task =
      Task.Supervisor.async_nolink(state.opts.task_sup, fn ->
        fetch(api, conn, asset, path, clip)
      end)

    %{state | download: {task.ref, asset, state.gen}}
  end

  # Runs in a task: download to .part files, then rename.
  defp fetch(api, conn, asset, path, clip) do
    with :ok <- fetch_file(fn tmp -> api.download_preview(conn, asset.id, tmp) end, path),
         :ok <- fetch_clip(api, conn, asset, clip) do
      {:ok, entry(asset, path, clip)}
    end
  end

  defp fetch_clip(_api, _conn, _asset, nil), do: :ok

  defp fetch_clip(api, conn, asset, clip) do
    case fetch_file(&call(api, conn, :download_clip, [asset.live_photo_video_id, &1]), clip) do
      :ok ->
        :ok

      {:error, reason} ->
        # The still is still worth showing.
        Logger.warning("Photo cache: clip for #{asset.id} failed: #{inspect(reason)}")
        :ok
    end
  end

  defp fetch_file(download, path) do
    tmp = path <> ".part"

    with :ok <- download.(tmp), do: File.rename(tmp, path)
  after
    # whatever happened, also an exception (a full /tmp): what's left of a
    # failed download takes up memory
    File.rm(path <> ".part")
  end

  # A download started under replaced settings: its photo may be from an
  # album no longer shown, so it's thrown away.
  defp download_done({:ok, entry}, _asset, gen, %{gen: current} = state) when gen != current,
    do: state |> delete_unused([entry]) |> maybe_download()

  defp download_done(_error, _asset, gen, %{gen: current} = state) when gen != current,
    do: maybe_download(state)

  defp download_done(result, asset, _gen, state), do: download_done(result, asset, state)

  defp download_done({:ok, entry}, _asset, state) do
    %{state | ready: :queue.in(entry, state.ready), retry_ms: state.opts.download_retry_ms}
    |> write_manifest()
    |> see(entry.asset)
    # the limit may have come down while this one was on its way
    |> trim_window(:unsee)
    |> maybe_download()
    |> report()
  end

  defp download_done({:error, {:unsupported_format, type}}, asset, state) do
    Logger.warning("#{state.opts.label} cache: skipping #{asset.id}, its preview is #{type}")
    %{state | bad: MapSet.put(state.bad, key(asset))} |> maybe_download() |> report()
  end

  defp download_done({:error, {:http_error, status}}, asset, state) do
    Logger.warning("#{state.opts.label} cache: skipping #{asset.id} (HTTP #{status})")
    %{state | bad: MapSet.put(state.bad, key(asset))} |> maybe_download() |> report()
  end

  # A download that stalled or timed out doesn't mean Immich is down (the
  # device's Wi-Fi can stall): check with a ping and carry on; only a
  # failed ping counts as offline.
  defp download_done({:error, :offline}, asset, state) do
    Logger.warning(
      "#{state.opts.label} cache: download of #{asset.id} failed, checking the server"
    )

    retry_later(state, asset)
  end

  defp download_done({:error, reason}, asset, state), do: state |> tried(asset) |> failed(reason)

  defp retry_later(state, asset) do
    delay = state.retry_ms

    %{state | paused?: true, retry_ms: min(delay * 2, state.opts.backoff_max_ms)}
    |> tried(asset)
    |> schedule(:connect, delay)
  end

  # A failed download: left for the next pass (this one can still finish).
  defp tried(state, asset), do: %{state | failed: MapSet.put(state.failed, key(asset))}

  # -- Files and the manifest --

  defp key(%Asset{id: id, checksum: checksum}), do: {id, checksum}

  defp file_stem(%Asset{id: id, checksum: checksum}) do
    hash =
      case Base.decode64(checksum) do
        {:ok, raw} -> Base.encode16(raw, case: :lower)
        :error -> Integer.to_string(:erlang.phash2(checksum), 16)
      end

    "#{id}-#{hash}"
  end

  defp photo_path(state, asset), do: Path.join(state.dir, file_stem(asset) <> ".jpg")
  defp clip_path(state, asset), do: Path.join(state.dir, file_stem(asset) <> ".mp4")
  defp manifest_path(state), do: Path.join(state.dir, "manifest.json")
  defp seen_path(state), do: Path.join(state.dir, "seen.log")

  defp seen_line(%Asset{id: id, checksum: checksum}), do: [id, ?\t, checksum, ?\n]

  defp write_seen(state, seen) do
    lines = Enum.map(seen, fn {id, checksum} -> [id, ?\t, checksum, ?\n] end)
    tmp = seen_path(state) <> ".part"
    with :ok <- File.write(tmp, lines), do: File.rename(tmp, seen_path(state))
    %{state | seen: seen}
  end

  defp read_seen(state) do
    case File.read(seen_path(state)) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true),
            [id, checksum] <- [String.split(line, "\t")],
            into: MapSet.new(),
            do: {id, checksum}

      {:error, _} ->
        MapSet.new()
    end
  end

  # The clip is left out when it couldn't be downloaded.
  defp entry(asset, path, clip) do
    clip = if clip && File.regular?(clip), do: clip
    %{asset: asset, path: path, clip: clip, bytes: size(path) + size(clip)}
  end

  defp size(nil), do: 0

  defp size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, _} -> 0
    end
  end

  defp delete_entry(entry) do
    File.rm(entry.path)
    if entry.clip, do: File.rm(entry.clip)
  end

  defp write_manifest(state) do
    entries = :queue.to_list(state.ready) ++ List.wrap(state.current)

    json =
      Jason.encode!(%{
        version: 1,
        source: state.opts.label,
        entries: Enum.map(entries, &entry_to_json/1),
        kept: Enum.map(state.kept, &entry_to_json/1)
      })

    tmp = manifest_path(state) <> ".part"

    with :ok <- File.write(tmp, json), do: File.rename(tmp, manifest_path(state))
    state
  end

  defp entry_to_json(%{asset: asset, path: path, clip: clip}) do
    %{asset: Map.from_struct(asset), file: Path.basename(path), clip: clip && Path.basename(clip)}
  end

  # Rebuild the window from the manifest, keeping only intact files, and
  # remove everything else in the directory. If it was only this process that
  # restarted, or the source changed, a kept photo can still be on screen.
  defp restore_manifest(state) do
    manifest =
      with {:ok, json} <- File.read(manifest_path(state)),
           {:ok, %{"entries" => _} = manifest} <- Jason.decode(json) do
        manifest
      else
        _ -> %{}
      end

    {manifest, seen} =
      if manifest["source"] == state.opts.label,
        do: {manifest, read_seen(state)},
        else: {Map.delete(manifest, "entries"), MapSet.new()}

    [entries, kept] =
      for key <- ["entries", "kept"] do
        manifest
        |> Map.get(key, [])
        |> Enum.map(&entry_from_json(state, &1))
        |> Enum.filter(&intact?/1)
      end

    files = Enum.flat_map(entries ++ kept, &entry_files/1)
    keep = MapSet.new(["manifest.json", "seen.log" | files])

    for file <- File.ls!(state.dir),
        not MapSet.member?(keep, file),
        do: File.rm_rf(Path.join(state.dir, file))

    if entries != [],
      do: Logger.info("#{state.opts.label} cache: #{length(entries)} photos on disk")

    %{state | ready: :queue.from_list(entries), kept: kept}
    |> write_manifest()
    |> write_seen(seen)
  end

  defp entry_files(entry),
    do:
      Enum.reject([Path.basename(entry.path), entry.clip && Path.basename(entry.clip)], &is_nil/1)

  defp entry_from_json(state, %{"asset" => asset, "file" => file} = entry) do
    asset = %Asset{
      id: asset["id"],
      checksum: asset["checksum"],
      width: asset["width"],
      height: asset["height"],
      local_date_time: asset["local_date_time"],
      live_photo_video_id: asset["live_photo_video_id"],
      mime: asset["mime"]
    }

    clip = entry["clip"] && Path.join(state.dir, entry["clip"])
    entry(asset, Path.join(state.dir, file), clip)
  end

  defp entry_from_json(_state, _entry), do: nil

  defp intact?(nil), do: false

  defp intact?(%{asset: %Asset{id: id, checksum: checksum}, path: path})
       when is_binary(id) and is_binary(checksum) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 8)) do
      {:ok, <<0xFF, 0xD8, 0xFF, _::binary>>} -> true
      {:ok, <<0x89, "PNG", _::binary>>} -> true
      _ -> false
    end
  end

  defp intact?(_entry), do: false

  # -- Status --

  defp set_status(%{status: status} = state, status), do: state

  defp set_status(state, status) do
    Logger.info("#{state.opts.label} cache: #{inspect(status)}")
    report(%{state | status: status})
  end

  defp report(state) do
    state.notify.(stats_of(state))
    state
  end

  defp stats_of(state) do
    %{
      status: state.status,
      photos: length(state.index),
      ready: :queue.len(state.ready),
      window: state.window,
      downloading?: state.download != nil
    }
  end

  defp schedule(state, message, ms) do
    state = cancel_timer(state)
    token = make_ref()
    %{state | timer: {Process.send_after(self(), {message, token}, ms), token}}
  end

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(%{timer: {ref, _token}} = state) do
    Process.cancel_timer(ref)
    %{state | timer: nil}
  end

  defp notify_app(type, stats) do
    if Process.whereis(PictureRail.App),
      do: Solve.dispatch(PictureRail.App, :photos, :stats, {type, stats})

    :ok
  end
end
