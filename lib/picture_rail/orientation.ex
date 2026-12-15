defmodule PictureRail.Orientation do
  @moduledoc """
  Which way up the screen is, as reported by a hardware module's sensor.

  Names say how the device stands, whichever way its screen is mounted:

    * `:landscape` - upright in landscape
    * `:landscape_inverted` - upside down
    * `:portrait_x_pos` / `:portrait_x_neg` - turned onto either side
    * `:flat` - lying face up or down; the UI keeps its last orientation
  """

  @type t :: :landscape | :landscape_inverted | :portrait_x_pos | :portrait_x_neg
  @type reading :: t() | :flat

  @doc """
  Report a new orientation reading from a sensor. The UI picks it up (with
  hysteresis) once the app is running; until then readings are dropped.
  """
  @spec report(reading()) :: :ok
  def report(orientation)
      when orientation in [
             :landscape,
             :landscape_inverted,
             :portrait_x_pos,
             :portrait_x_neg,
             :flat
           ] do
    if Process.whereis(PictureRail.App) do
      Solve.dispatch(PictureRail.App, :orientation, :reading, orientation)
    end

    :ok
  end

  @doc """
  Clockwise rotation (degrees) that turns the UI upright for `orientation`.

  A landscape screen needs none in `:landscape`. A portrait one
  (`native_portrait?`) needs none in `:portrait_x_neg`.
  """
  @spec rotation(t(), boolean()) :: 0 | 90 | 180 | 270
  def rotation(orientation, native_portrait?)
  def rotation(orientation, true), do: rem(rotation(orientation) + 270, 360)
  def rotation(orientation, false), do: rotation(orientation)

  # Which portrait side needs 90 vs 270 is checked on the device in the
  # rotation spike (plan task 2.3).
  @doc "`rotation/2` for a landscape screen."
  @spec rotation(t()) :: 0 | 90 | 180 | 270
  def rotation(:landscape), do: 0
  def rotation(:portrait_x_neg), do: 90
  def rotation(:landscape_inverted), do: 180
  def rotation(:portrait_x_pos), do: 270

  @doc "True for the two portrait orientations."
  @spec portrait?(t()) :: boolean()
  def portrait?(orientation), do: orientation in [:portrait_x_pos, :portrait_x_neg]
end
