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

  A source that stops by itself is the supervisor's to start again: it
  runs there under its module as its id, so this stops the right one
  whichever process that is by then.
  """
  use GenServer

  require Logger

  alias PictureRail.{PhotoSource, Settings}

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
      # module => its share
      running: %{}
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state),
    do: {:noreply, state |> subscribe_settings() |> apply_settings()}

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
      for {module, share} <- state.running,
          not match?(%{^module => {_config, ^share}}, wanted),
          reduce: state do
        state -> stop(state, module, if(is_map_key(wanted, module), do: :restart, else: :off))
      end

    for %Settings.PhotoSource{module: module} <- enabled,
        {config, share} = wanted[module],
        not is_map_key(state.running, module),
        reduce: state,
        do: (state -> start(state, module, config, share))
  end

  # Under its module as the child's id, so it's the same child after the
  # supervisor has restarted it.
  defp start(state, module, config, share) do
    name = PhotoSource.via(state.registry, module)

    spec =
      Supervisor.child_spec(module.child_spec(name: name, config: config, share: share),
        id: module
      )

    case start_child(state.sources, spec, module) do
      {:ok, _pid} ->
        Logger.info("Photo source: started #{module.label()}")
        %{state | running: Map.put(state.running, module, share)}

      {:error, reason} ->
        # tried again on the next settings change
        Logger.error("Photo source: #{module.label()} didn't start: #{inspect(reason)}")
        state
    end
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

  # `:off` for good, or to `:restart` it with another share. One that is
  # off gives back the memory its photos took.
  defp stop(state, module, why) do
    Supervisor.terminate_child(state.sources, module)
    Supervisor.delete_child(state.sources, module)
    Logger.info("Photo source: stopped #{module.label()}")
    if why == :off, do: PhotoSource.discard(module)
    stopped(%{state | running: Map.delete(state.running, module)}, module)
  end

  # A stopped source reports nothing more: say so, or its last status
  # stays on the screen.
  defp stopped(state, module) do
    if state.app && Process.whereis(state.app),
      do: Solve.dispatch(state.app, :photos, :stopped, module.type())

    state
  end
end
