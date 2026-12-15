defmodule PictureRail.Hardware.PF1007L.Accelerometer do
  @moduledoc """
  Frame orientation from the SC7A20 accelerometer on i2c1 at 0x19, read
  directly from `/dev/i2c-1`: 12-bit X/Y/Z, left-justified in 16 bits (LSB
  first) at 0x28-0x2D, about 16384 counts per g in the +/-2 g range.

  Standing in landscape the frame reads about -1 g on X, and in portrait
  about 1 g on Y. (That's a quarter turn from what the system's sample app
  expects.) On its stand it leans well back, so much of gravity is on Z:
  which way up it is comes from comparing X with Y, not from how much of
  gravity either carries.

  Each change is reported with `PictureRail.Orientation.report/1` (or the
  `:report` function given in the options).
  """
  use GenServer

  require Logger

  @bus "i2c-1"
  @address 0x19
  @reg_ctrl1 0x20
  # 50 Hz, X, Y and Z on
  @ctrl1_on 0x47
  @reg_ctrl4 0x23
  # whole samples only (block data update), high resolution, +/-2 g
  @ctrl4_2g 0x88
  # 0x28, with the bit that steps through the registers
  @reg_xout 0xA8
  @counts_per_g 16_384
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

    with {:ok, i2c} <- Circuits.I2C.open(@bus),
         :ok <- Circuits.I2C.write(i2c, @address, <<@reg_ctrl1, @ctrl1_on>>),
         :ok <- Circuits.I2C.write(i2c, @address, <<@reg_ctrl4, @ctrl4_2g>>) do
      send(self(), :poll)
      {:ok, %{i2c: i2c, orientation: :unknown, acceleration: nil, report: report}}
    else
      error ->
        Logger.warning("Accelerometer: not available: #{inspect(error)}")
        :ignore
    end
  end

  @impl GenServer
  def handle_call(:get, _from, state), do: {:reply, state.orientation, state}
  def handle_call(:acceleration, _from, state), do: {:reply, state.acceleration, state}

  @impl GenServer
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, @poll_ms)

    case Circuits.I2C.write_read(state.i2c, @address, <<@reg_xout>>, 6) do
      {:ok, data} ->
        accel = decode(data)
        orientation = classify(accel, state.orientation)

        if orientation != state.orientation do
          Logger.info("Accelerometer: #{orientation}")
          state.report.(orientation)
        end

        {:noreply, %{state | acceleration: accel, orientation: orientation}}

      error ->
        Logger.warning("Accelerometer: read failed: #{inspect(error)}")
        {:noreply, state}
    end
  end

  @doc "A sample's six bytes, in g."
  @spec decode(<<_::48>>) :: acceleration()
  def decode(<<x::little-signed-16, y::little-signed-16, z::little-signed-16>>),
    do: %{x: x / @counts_per_g, y: y / @counts_per_g, z: z / @counts_per_g}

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
