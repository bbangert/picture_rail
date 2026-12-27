defmodule PictureRail.Brightness do
  @moduledoc """
  Sets the screen's brightness, on devices with a backlight
  (`c:PictureRail.Hardware.backlight/0`).

  `screen.brightness` in the settings is the brightness in a well-lit room.
  With `screen.auto_brightness` on, and a light sensor, the screen dims as
  the room does, down to 5% in the dark.

  The light is averaged over a few seconds, the screen follows it in small
  steps, and it stays put until the light has changed enough to matter: a
  shadow passing over the frame shouldn't show. A change of the settings
  shows within a second.

  Outside the display hours (`PictureRail.DisplayHours`) the backlight is
  off. A touch (`wake/1`) lights the screen for a minute after the last
  one, so the frame can still be used. The touch that lights it does
  nothing else: `wake/1` says so (`:woke`), and the viewport drops it.
  The viewport asks at every touch and times touches as they come in, so it
  isn't made to wait for the answer: whether the screen is lit is kept
  where it can be read (an `:atomics` in `:persistent_term`, by pid), and
  the waking itself is a cast.

  Options, for tests: `:hardware` (as `backlight/0` returns it),
  `:settings` (a function returning the `screen` settings), `:now` (a
  function returning the time, in UTC), `:wake_ms` and `:tick_ms`.
  """
  use GenServer

  require Logger

  alias PictureRail.{DisplayHours, Hardware, Settings}
  alias PictureRail.Hardware.IIO

  @tick_ms 500
  @darkest 5.0
  # share of each new reading in the average
  @weight 0.15
  # percent per tick, and how far off it has to be to start moving
  @step 1.5
  @deadband 4.0
  # how long a touch lights the screen outside the display hours
  @wake_ms 60_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc """
  Light the screen for a minute if it's off for the night, at a touch.
  `:woke` when it was off: that touch was to light it, and does nothing
  else. `:ok` when it was on, and where no backlight is being set. It
  doesn't wait for the process, however busy that is.
  """
  @spec wake(GenServer.server()) :: :woke | :ok
  def wake(server \\ __MODULE__) do
    pid = if is_pid(server), do: server, else: Process.whereis(server)

    case pid && :persistent_term.get({__MODULE__, pid}, nil) do
      nil ->
        :ok

      lit ->
        # read first: the cast can be acted on before the next line runs
        dark? = :atomics.get(lit, 1) == 0
        GenServer.cast(pid, :wake)
        if dark?, do: :woke, else: :ok
    end
  end

  @impl GenServer
  def init(opts) do
    case Keyword.get_lazy(opts, :hardware, &Hardware.backlight/0) do
      nil ->
        :ignore

      hardware ->
        # 1 while the backlight is on, for `wake/1` to read; taken away
        # again in `terminate/2`
        Process.flag(:trap_exit, true)
        lit = :atomics.new(1, [])
        :atomics.put(lit, 1, 1)
        :persistent_term.put({__MODULE__, self()}, lit)

        state = %{
          lit: lit,
          hardware: hardware,
          settings: Keyword.get(opts, :settings, fn -> Settings.Watcher.current().screen end),
          tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
          now: Keyword.get(opts, :now, &DateTime.utc_now/0),
          wake_ms: Keyword.get(opts, :wake_ms, @wake_ms),
          awake_until: nil,
          on?: true,
          used: nil,
          light: nil,
          percent: nil,
          moving?: false,
          written: nil
        }

        {:ok, state, {:continue, :tick}}
    end
  end

  @impl GenServer
  def handle_continue(:tick, state), do: handle_info(:tick, state)

  @impl GenServer
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.tick_ms)
    settings = state.settings.()
    light = average(state.light, read_light(state.hardware))
    target = target(settings, light)

    on? = awake?(state) or DisplayHours.on?(settings, state.now.())

    # straight to it after a change of the settings, and when coming on
    {percent, moving?} =
      if settings == state.used and settings.auto_brightness and state.on?,
        do: follow(state.percent, target, state.moving?),
        else: {target, false}

    state = %{state | used: settings, light: light, percent: percent, moving?: moving?, on?: on?}
    {:noreply, write(state)}
  end

  # Exits are trapped only so that `terminate/2` runs; nothing is linked
  # whose exit matters here.
  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_cast(:wake, state) do
    state = %{state | awake_until: System.monotonic_time(:millisecond) + state.wake_ms}
    # lit now, not at the next tick
    if state.on?, do: {:noreply, state}, else: {:noreply, write(%{state | on?: true})}
  end

  @impl GenServer
  def terminate(_reason, _state) do
    :persistent_term.erase({__MODULE__, self()})
    :ok
  end

  defp awake?(%{awake_until: nil}), do: false
  defp awake?(%{awake_until: time}), do: System.monotonic_time(:millisecond) < time

  @doc """
  The brightness (percent) for the settings and the light, from 0 (dark) to
  1, or `nil` without a reading.
  """
  @spec target(%{brightness: number(), auto_brightness: boolean()}, float() | nil) :: float()
  def target(%{brightness: brightness, auto_brightness: auto?}, light)
      when not auto? or light == nil,
      do: brightness / 1

  def target(%{brightness: brightness}, light),
    do: @darkest + (brightness - @darkest) * light

  @doc "One tick's move from `percent` towards `target`: `{percent, still moving?}`."
  @spec follow(float(), float(), boolean()) :: {float(), boolean()}
  def follow(percent, target, moving?) do
    distance = target - percent

    cond do
      not moving? and abs(distance) < @deadband -> {percent, false}
      abs(distance) <= @step -> {target, false}
      distance > 0 -> {percent + @step, true}
      true -> {percent - @step, true}
    end
  end

  defp average(light, nil), do: light
  defp average(nil, reading), do: reading
  defp average(light, reading), do: light + (reading - light) * @weight

  defp read_light(%{light: %{path: path, dark: dark, bright: bright}}) do
    case IIO.number(path) do
      {:ok, raw} -> ((raw - dark) / (bright - dark)) |> max(0.0) |> min(1.0)
      {:error, _reason} -> nil
    end
  end

  defp read_light(_hardware), do: nil

  defp write(state) do
    :atomics.put(state.lit, 1, if(state.on?, do: 1, else: 0))

    with {:ok, max} <- IIO.number(Path.join(state.hardware.path, "max_brightness")),
         value = if(state.on?, do: max(round(max * state.percent / 100), 1), else: 0),
         false <- value == state.written,
         :ok <- File.write(Path.join(state.hardware.path, "brightness"), "#{value}") do
      %{state | written: value}
    else
      true ->
        state

      {:error, reason} ->
        unless state.written == :failed,
          do: Logger.warning("Brightness: can't set the backlight: #{inspect(reason)}")

        %{state | written: :failed}
    end
  end
end
