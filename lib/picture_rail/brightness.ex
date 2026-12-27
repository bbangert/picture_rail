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
  # how long the viewport, which asks at every touch, waits for the answer
  @wake_call_ms 500

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc """
  Light the screen for a minute if it's off for the night, at a touch.
  `:woke` when it was off: that touch was to light it, and does nothing
  else. `:ok` when it was on, where no backlight is being set, and when
  there's no answer in half a second (a touch isn't kept waiting).
  """
  @spec wake(GenServer.server()) :: :woke | :ok
  def wake(server \\ __MODULE__) do
    if is_pid(server) or Process.whereis(server),
      do: GenServer.call(server, :wake, @wake_call_ms),
      else: :ok
  catch
    # it stopped, or is busy
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init(opts) do
    case Keyword.get_lazy(opts, :hardware, &Hardware.backlight/0) do
      nil ->
        :ignore

      hardware ->
        state = %{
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

  @impl GenServer
  def handle_call(:wake, from, state) do
    state = %{state | awake_until: System.monotonic_time(:millisecond) + state.wake_ms}

    if state.on? do
      {:reply, :ok, state}
    else
      # the answer first: the viewport is waiting for it with the touch
      GenServer.reply(from, :woke)
      # lit now, not at the next tick
      {:noreply, write(%{state | on?: true})}
    end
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
