defmodule PictureRail.PhotoSource.Manager do
  @moduledoc """
  Runs the photo sources the settings have turned on, and starts and
  stops them as that changes (see `PictureRail.PhotoSource.Supervisor`).

  Follows the `:settings` controller and reads the settings themselves
  from `PictureRail.Settings.current/0`. A change within a source (a new
  URL, other albums) is left to the source, which follows the settings
  itself. Sources that keep downloaded photos in memory
  (`PictureRail.PhotoSource.cached?/1`) share the room there is: one is
  started again when the number of them changes, with its new share.

  A source that stops by itself is started again here, a second later,
  not by the supervisor (it runs as a `:temporary` child): so the pid this
  keeps of each source is the one that is running, and turning a source
  off always stops it.
  """
  use GenServer

  require Logger

  alias PictureRail.{PhotoSource, Settings}

  @restart_ms 1_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Check the settings again now."
  @spec refresh(GenServer.server()) :: :ok
  def refresh(server), do: GenServer.call(server, :refresh)

  @impl GenServer
  def init(opts) do
    state = %{
      registry: Keyword.fetch!(opts, :registry),
      sources: Keyword.fetch!(opts, :sources),
      settings_fun: Keyword.get(opts, :settings, &Settings.current/0),
      app: Keyword.get(opts, :app, PictureRail.App),
      app_monitor: nil,
      # module => {the pid under `sources`, its monitor, its share}
      running: %{}
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    # Restarted alone (`:rest_for_one`, last): the sources it started are
    # still running, and it no longer knows which is which.
    for {_id, pid, _type, _modules} when is_pid(pid) <-
          DynamicSupervisor.which_children(state.sources),
        do: DynamicSupervisor.terminate_child(state.sources, pid)

    {:noreply, state |> subscribe_settings() |> apply_settings()}
  end

  @impl GenServer
  def handle_call(:refresh, _from, state), do: {:reply, :ok, apply_settings(state)}

  @impl GenServer
  def handle_info(%Solve.Message{}, state), do: {:noreply, apply_settings(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{app_monitor: ref} = state) do
    Process.send_after(self(), :resubscribe, 1_000)
    {:noreply, %{state | app_monitor: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.running, &match?({_module, {_pid, ^ref, _share}}, &1)) do
      {module, _running} ->
        Logger.warning("Photo source: #{module.label()} stopped (#{inspect(reason)}), restarting")
        Process.send_after(self(), :restart, @restart_ms)
        {:noreply, state |> Map.update!(:running, &Map.delete(&1, module)) |> stopped(module)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(:restart, state), do: {:noreply, apply_settings(state)}

  def handle_info(:resubscribe, state),
    do: {:noreply, state |> subscribe_settings() |> apply_settings()}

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

  defp apply_settings(state) do
    enabled = Settings.enabled(state.settings_fun.())
    cached = Enum.count(enabled, &PhotoSource.cached?(&1.module))

    wanted =
      for %Settings.PhotoSource{module: module, config: config} <- enabled, into: %{} do
        share = if PhotoSource.cached?(module), do: 1 / cached, else: 1.0
        {module, {config, share}}
      end

    state =
      for {module, {_pid, _ref, share}} <- state.running,
          not match?(%{^module => {_config, ^share}}, wanted),
          reduce: state,
          do: (state -> stop(state, module))

    for %Settings.PhotoSource{module: module} <- enabled,
        {config, share} = wanted[module],
        not is_map_key(state.running, module),
        reduce: state,
        do: (state -> start(state, module, config, share))
  end

  defp start(state, module, config, share) do
    name = PhotoSource.via(state.registry, module)
    # restarted from here (see the moduledoc)
    spec =
      Supervisor.child_spec(module.child_spec(name: name, config: config, share: share),
        restart: :temporary
      )

    case DynamicSupervisor.start_child(state.sources, spec) do
      {:ok, pid} ->
        Logger.info("Photo source: started #{module.label()}")
        running = Map.put(state.running, module, {pid, Process.monitor(pid), share})
        %{state | running: running}

      {:error, reason} ->
        # tried again on the next settings change
        Logger.error("Photo source: #{module.label()} didn't start: #{inspect(reason)}")
        state
    end
  end

  defp stop(state, module) do
    {{pid, ref, _share}, running} = Map.pop!(state.running, module)
    Process.demonitor(ref, [:flush])
    DynamicSupervisor.terminate_child(state.sources, pid)
    Logger.info("Photo source: stopped #{module.label()}")
    stopped(%{state | running: running}, module)
  end

  # A stopped source reports nothing more: say so, or its last status
  # stays on the screen.
  defp stopped(state, module) do
    if state.app && Process.whereis(state.app),
      do: Solve.dispatch(state.app, :photos, :stopped, module.type())

    state
  end
end
