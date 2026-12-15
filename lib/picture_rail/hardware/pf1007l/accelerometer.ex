defmodule PictureRail.Hardware.PF1007L.Accelerometer do
  @moduledoc """
  Frame orientation from the SC7A20 accelerometer, through its kernel
  driver (`PictureRail.Hardware.IIO`). The system sets its sample rate at
  boot (`pf1007l-hw-init`).

  Standing in landscape the frame reads about -1 g on X, and in portrait
  about 1 g on Y. On its stand it leans well back, so much of gravity is on
  Z: which way up it is comes from comparing X with Y, not from how much of
  gravity either carries.

  Each change is reported with `PictureRail.Orientation.report/1` (or the
  `:report` function given in the options).
  """
  use GenServer

  require Logger

  alias PictureRail.Hardware.IIO

  @name "sc7a20"
  # m/s^2
  @g 9.80665
  @poll_ms 250

  # With less than this on both X and Y, the frame is lying down
  @flat 0.2
  # One of X and Y has to beat the other by this
  @margin 0.12

  @type acceleration :: %{x: float(), y: float(), z: float()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The current orientation"
  @spec get() :: PictureRail.Orientation.reading() | :unknown
  def get, do: GenServer.call(__MODULE__, :get)

  @doc "The latest reading, in g"
  @spec acceleration() :: acceleration() | nil
  def acceleration, do: GenServer.call(__MODULE__, :acceleration)

  @impl GenServer
  def init(opts) do
    report = Keyword.get(opts, :report, &PictureRail.Orientation.report/1)

    case Keyword.get_lazy(opts, :device, fn -> IIO.device(@name) end) do
      nil ->
        Logger.warning("Accelerometer: not found")
        :ignore

      device ->
        send(self(), :poll)

        {:ok,
         %{
           device: device,
           orientation: :unknown,
           acceleration: nil,
           report: report,
           failing?: false
         }}
    end
  end

  @impl GenServer
  def handle_call(:get, _from, state), do: {:reply, state.orientation, state}
  def handle_call(:acceleration, _from, state), do: {:reply, state.acceleration, state}

  @impl GenServer
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, @poll_ms)

    case read(state.device) do
      {:ok, accel} ->
        orientation = classify(accel, state.orientation)

        if orientation != state.orientation do
          Logger.info("Accelerometer: #{orientation}")
          state.report.(orientation)
        end

        {:noreply, %{state | acceleration: accel, orientation: orientation, failing?: false}}

      {:error, reason} ->
        # once per run of failures, not four times a second
        unless state.failing?,
          do: Logger.warning("Accelerometer: read failed: #{inspect(reason)}")

        {:noreply, %{state | failing?: true}}
    end
  end

  @doc "A reading of the sensor in `device` (its directory), in g."
  @spec read(Path.t()) :: {:ok, acceleration()} | {:error, term()}
  def read(device) do
    with {:ok, x} <- axis(device, "x"),
         {:ok, y} <- axis(device, "y"),
         {:ok, z} <- axis(device, "z"),
         do: {:ok, %{x: x, y: y, z: z}}
  end

  defp axis(device, axis) do
    with {:ok, raw} <- IIO.number(Path.join(device, "in_accel_#{axis}_raw")),
         {:ok, scale} <- IIO.number(Path.join(device, "in_accel_#{axis}_scale")),
         do: {:ok, raw * scale / @g}
  end

  @doc """
  The orientation for a reading: whichever of X and Y clearly carries more
  of gravity, `:flat` when neither carries any, or `previous` in between.
  """
  @spec classify(acceleration(), PictureRail.Orientation.reading() | :unknown) ::
          PictureRail.Orientation.reading() | :unknown
  def classify(%{x: x, y: y}, previous) do
    cond do
      abs(x) < @flat and abs(y) < @flat -> :flat
      abs(x) > abs(y) + @margin -> if x < 0, do: :landscape, else: :landscape_inverted
      abs(y) > abs(x) + @margin -> if y < 0, do: :portrait_x_pos, else: :portrait_x_neg
      true -> previous
    end
  end
end
