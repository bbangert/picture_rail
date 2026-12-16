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

  Options, for tests: `:hardware` (as `backlight/0` returns it),
  `:settings` (a function returning the `screen` settings) and `:tick_ms`.
  """
  use GenServer

  require Logger

  alias PictureRail.{Hardware, Settings}
  alias PictureRail.Hardware.IIO

  @tick_ms 500
  @darkest 5.0
  # share of each new reading in the average
  @weight 0.15
  # percent per tick, and how far off it has to be to start moving
  @step 1.5
  @deadband 4.0

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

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

    {percent, moving?} =
      if settings == state.used and settings.auto_brightness,
        do: follow(state.percent, target, state.moving?),
        else: {target, false}

    state = %{state | used: settings, light: light, percent: percent, moving?: moving?}
    {:noreply, write(state)}
  end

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
         value = max(round(max * state.percent / 100), 1),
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
