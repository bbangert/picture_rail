defmodule PictureRail.PhotoSource.Manager do
  @moduledoc """
  Runs the photo sources the settings have turned on, and starts and
  stops them as that changes (see `PictureRail.PhotoSource.Supervisor`).

  Follows the `:settings` controller and reads the settings themselves
  from `PictureRail.Settings.current/0`. A change within a source (a new
  URL, other albums) is left to the source, which follows the settings
  itself.

  Sources that keep downloaded photos in memory
  (`PictureRail.PhotoSource.cached?/1`) share the room there is, by how
  many photos each has (`shares/2`), so a small album beside a large
  library doesn't hold half the memory for a handful of photos. They start
  with even shares, as their counts aren't known yet. Once a minute the
  counts are read from the sources' stats and each is told its limit
  (`c:PictureRail.PhotoSource.limit/2`) while it runs: none is started
  again for it. To keep shares from going back and forth, they change
  only when one of them moves by 4 MB or more. A source that has photos
  but isn't online keeps the limit it has: it couldn't download again
  what a smaller one would delete. While one is still connecting, the
  shares are even. When a source that keeps photos is turned on or off,
  they are even again until the next count, for every source: the memory
  there is comes before the photos of one that is offline.

  A source that stops by itself is the supervisor's to start again: it
  runs there under its module as its id, so this stops the right one
  whichever process that is by then.
  """
  use GenServer

  require Logger

  alias PictureRail.Immich.Cache
  alias PictureRail.{PhotoSource, Settings}

  # The least a source gets, and the least a share moves by.
  @floor 4 * 1024 * 1024
  @step 4 * 1024 * 1024

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Check the settings again now."
  @spec refresh(GenServer.server()) :: :ok
  def refresh(server), do: GenServer.call(server, :refresh)

  @doc """
  How `total` bytes are shared among sources with these photo counts
  (`nil`: not known), as `%{source => bytes}` adding up to `total`.

  In proportion to the counts, but no source gets less than 4 MB (an even
  share, when that is less): what that takes comes from the others, in
  proportion. Evenly while a count isn't known, or when no source has any
  photo.
  """
  @spec shares(%{optional(source) => non_neg_integer() | nil}, non_neg_integer()) ::
          %{optional(source) => non_neg_integer()}
        when source: term()
  def shares(counts, _total) when map_size(counts) == 0, do: %{}

  def shares(counts, total) do
    sources = Enum.sort(counts)
    known? = Enum.all?(sources, fn {_source, count} -> is_integer(count) end)
    floor = min(@floor, div(total, length(sources)))

    shares =
      if known? and Enum.any?(sources, fn {_source, count} -> count > 0 end),
        do: by_count(sources, total, floor),
        else: Map.new(sources, fn {source, _count} -> {source, div(total, length(sources))} end)

    # what rounding left over goes to the one with the most
    {most, _bytes} = Enum.max_by(shares, fn {_source, bytes} -> bytes end)
    Map.update!(shares, most, &(&1 + total - Enum.sum(Map.values(shares))))
  end

  # Those whose part by count would be under the floor get the floor, and
  # the rest share what is left, by count, in the same way.
  defp by_count(sources, total, floor) do
    sum = sources |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    {low, high} = Enum.split_with(sources, fn {_source, count} -> count * total < floor * sum end)

    cond do
      low == [] ->
        Map.new(sources, fn {source, count} -> {source, div(total * count, sum)} end)

      high == [] ->
        Map.new(low, fn {source, _count} -> {source, floor} end)

      true ->
        low
        |> Map.new(fn {source, _count} -> {source, floor} end)
        |> Map.merge(by_count(high, total - floor * length(low), floor))
    end
  end

  @impl GenServer
  def init(opts) do
    state = %{
      registry: Keyword.fetch!(opts, :registry),
      sources: Keyword.fetch!(opts, :sources),
      settings_fun: Keyword.get(opts, :settings, &Settings.current/0),
      app: Keyword.get(opts, :app, PictureRail.App),
      app_monitor: nil,
      # the memory for downloaded photos, and how often its shares are
      # looked at again (nil: only when asked)
      total_bytes: Keyword.get_lazy(opts, :total_bytes, fn -> Cache.max_bytes(1.0) end),
      rebalance_ms: Keyword.get(opts, :rebalance_ms, 60_000),
      timer: nil,
      # the modules that are running
      running: MapSet.new(),
      # of those that keep photos in memory: the limit each was told, and
      # the process that was told it
      limits: %{},
      told: %{}
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state),
    do: {:noreply, state |> subscribe_settings() |> apply_settings() |> schedule()}

  @impl GenServer
  def handle_call(:refresh, _from, state), do: {:reply, :ok, apply_settings(state)}

  @impl GenServer
  def handle_info(%Solve.Message{}, state), do: {:noreply, apply_settings(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{app_monitor: ref} = state) do
    Process.send_after(self(), :resubscribe, 1_000)
    {:noreply, %{state | app_monitor: nil}}
  end

  def handle_info(:resubscribe, state),
    do: {:noreply, state |> subscribe_settings() |> apply_settings()}

  def handle_info(:rebalance, state), do: {:noreply, state |> rebalance() |> schedule()}

  def handle_info(_message, state), do: {:noreply, state}

  defp subscribe_settings(state) do
    app = state.app

    case app && Process.whereis(app) do
      pid when is_pid(pid) ->
        Solve.subscribe(app, :settings)
        %{state | app_monitor: Process.monitor(pid)}

      _ ->
        if app, do: Process.send_after(self(), :resubscribe, 1_000)
        state
    end
  end

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    timer =
      if state.rebalance_ms, do: Process.send_after(self(), :rebalance, state.rebalance_ms)

    %{state | timer: timer}
  end

  defp apply_settings(state) do
    enabled = Settings.enabled(state.settings_fun.())
    wanted = MapSet.new(enabled, & &1.module)

    cached =
      for %Settings.PhotoSource{module: module} <- enabled,
          PhotoSource.cached?(module),
          do: module

    regroup? = Enum.sort(cached) != Enum.sort(Map.keys(state.limits))

    state =
      for module <- state.running, not MapSet.member?(wanted, module), reduce: state do
        state -> stop(state, module)
      end

    # another set of sources shares the memory: evenly, until they're counted
    state = if regroup?, do: even(state, cached), else: state
    even = div(state.total_bytes, max(length(cached), 1))

    for %Settings.PhotoSource{module: module, config: config} <- enabled,
        not MapSet.member?(state.running, module),
        reduce: state do
      state ->
        bytes = if PhotoSource.cached?(module), do: even
        start(state, module, config, bytes)
    end
  end

  # Tell those that are running their even share; the others start with it.
  defp even(state, cached) do
    bytes = div(state.total_bytes, max(length(cached), 1))

    for module <- cached, is_map_key(state.limits, module), reduce: state do
      state -> tell(state, module, bytes)
    end
  end

  # Under its module as the child's id, so it's the same child after the
  # supervisor has restarted it. `bytes`: its limit, when it keeps photos.
  defp start(state, module, config, bytes) do
    name = PhotoSource.via(state.registry, module)
    share = if bytes, do: bytes / max(state.total_bytes, 1), else: 1.0
    registry = state.registry
    if bytes, do: keep_limit(state, module, bytes)

    spec =
      Supervisor.child_spec(
        module.child_spec(
          name: name,
          config: config,
          share: share,
          # what it starts with when its supervisor starts it again
          limit: fn -> PhotoSource.limit_of(registry, module) end
        ),
        id: module
      )

    case start_child(state.sources, spec, module) do
      {:ok, _pid} ->
        Logger.info("Photo source: started #{module.label()}")
        state = %{state | running: MapSet.put(state.running, module)}

        if bytes,
          do: %{state | limits: Map.put(state.limits, module, bytes), told: told(state, module)},
          else: state

      {:error, reason} ->
        # tried again on the next settings change
        Logger.error("Photo source: #{module.label()} didn't start: #{inspect(reason)}")
        state
    end
  end

  defp told(state, module),
    do: Map.put(state.told, module, PhotoSource.running(state.registry, module))

  # In the registry, where a source's process finds its limit when it starts.
  defp keep_limit(state, module, bytes) do
    with {:error, {:already_registered, _pid}} <-
           Registry.register(state.registry, {:limit, module}, bytes),
         do: Registry.update_value(state.registry, {:limit, module}, fn _ -> bytes end)
  end

  # Give a running source its limit.
  defp tell(state, module, bytes) do
    keep_limit(state, module, bytes)
    pid = PhotoSource.running(state.registry, module)
    if pid && bytes > 0, do: PhotoSource.limit(module, pid, bytes)

    %{
      state
      | limits: Map.put(state.limits, module, bytes),
        told: Map.put(state.told, module, pid)
    }
  end

  # -- Sharing the memory --

  # The shares by what the sources have now. A source that has photos
  # but isn't online keeps its limit, as it couldn't download again what a
  # smaller one deletes; the others share what that leaves.
  defp rebalance(state) do
    stats =
      for {pid, module} <- PhotoSource.running(state.registry),
          is_map_key(state.limits, module),
          into: %{},
          do: {module, {pid, stats(module, pid)}}

    state = Enum.reduce(stats, state, &told_again/2)

    # (a count can be nil, which a filter in `for` would take for false)
    counts =
      stats
      |> Enum.map(fn {module, {_pid, stats}} -> {module, count(stats)} end)
      |> Enum.reject(fn {_module, count} -> count == :keep end)
      |> Map.new()

    held = for {module, bytes} <- state.limits, not is_map_key(counts, module), do: bytes
    wanted = shares(counts, max(state.total_bytes - Enum.sum(held), 0))

    if Enum.any?(wanted, fn {module, bytes} -> abs(bytes - state.limits[module]) >= @step end) do
      Logger.info("Photo source: memory shared anew, #{describe(wanted)}")

      # those that give way first
      wanted
      |> Enum.sort_by(fn {module, bytes} -> bytes - state.limits[module] end)
      |> Enum.reduce(state, fn {module, bytes}, state -> tell(state, module, bytes) end)
    else
      state
    end
  end

  # What a source counts for: its photos; `nil` while it is finding out;
  # `:keep` when it has photos and can't get others, or didn't say.
  defp count(nil), do: :keep
  defp count(%{status: :online} = stats), do: PhotoSource.weight(stats)

  defp count(stats) do
    case {stats.status, PhotoSource.weight(stats)} do
      {:connecting, 0} -> nil
      {_status, 0} -> 0
      {_status, _photos} -> :keep
    end
  end

  # A source the supervisor started again takes its limit from the registry
  # when it starts, if it is one that does: it is told again all the same.
  defp told_again({module, {pid, _stats}}, state) do
    if state.told[module] == pid, do: state, else: tell(state, module, state.limits[module])
  end

  defp stats(module, pid) do
    module.stats(pid)
  catch
    # busy or stopping: not a source without photos
    :exit, _reason -> nil
  end

  defp describe(shares) do
    shares
    |> Enum.sort_by(fn {module, _bytes} -> PhotoSource.place(module.type()) end)
    |> Enum.map_join(", ", fn {module, bytes} ->
      "#{module.label()} #{div(bytes, 1024 * 1024)} MB"
    end)
  end

  # One that is there from before, which this process doesn't know of,
  # goes first: it starts with what's set now, and can be stopped again.
  defp start_child(sources, spec, module) do
    case Supervisor.start_child(sources, spec) do
      {:error, :already_present} -> replace_child(sources, spec, module)
      {:error, {:already_started, _pid}} -> replace_child(sources, spec, module)
      result -> result
    end
  end

  defp replace_child(sources, spec, module) do
    Supervisor.terminate_child(sources, module)
    Supervisor.delete_child(sources, module)
    Supervisor.start_child(sources, spec)
  end

  # One that is off gives back the memory its photos took.
  defp stop(state, module) do
    Supervisor.terminate_child(state.sources, module)
    Supervisor.delete_child(state.sources, module)
    Logger.info("Photo source: stopped #{module.label()}")
    PhotoSource.discard(module)
    Registry.unregister(state.registry, {:limit, module})

    stopped(
      %{
        state
        | running: MapSet.delete(state.running, module),
          limits: Map.delete(state.limits, module),
          told: Map.delete(state.told, module)
      },
      module
    )
  end

  # A stopped source reports nothing more: say so, or its last status
  # stays on the screen.
  defp stopped(state, module) do
    if state.app && Process.whereis(state.app),
      do: Solve.dispatch(state.app, :photos, :stopped, module.type())

    state
  end
end
