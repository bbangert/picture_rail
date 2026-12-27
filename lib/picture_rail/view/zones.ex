defmodule PictureRail.View.Zones do
  @moduledoc """
  What a tap on the photos does, by where it lands.

  In landscape the screen is divided by its two diagonals into four
  triangles: a tap in the left one goes back a photo, in the top one holds
  the photo, in the right one shows the next photo now, and in the bottom
  one opens the panel. In portrait a tap anywhere opens the panel.

  Emerge's presses carry no position, and its hit areas are rectangles, so
  the viewport takes the position from the raw touch that came before the
  press. That one is in the screen's own coordinates, whichever way the UI
  is turned: `to_ui/3` turns it into the UI's, `zone/2` finds the triangle
  and `action/2` says what the tap does. Nothing here draws or keeps state.
  """

  @type pos :: {number(), number()}
  @type size :: {pos_integer(), pos_integer()}
  @type zone :: :left | :top | :right | :bottom
  @type action ::
          {:panel, :show} | {:slideshow, :back | :skip | :hold | :release} | nil

  @doc """
  A position on the screen as a position in the UI, which is turned
  clockwise by `rotation` degrees about the screen's centre
  (`PictureRail.Orientation.rotation/2`). `screen_size` is the screen's, not
  the UI's: after a quarter turn the UI is as wide as the screen is high.

      iex> PictureRail.View.Zones.to_ui({1920, 0}, {1920, 1080}, 90)
      {0, 0}
  """
  @spec to_ui(pos(), size(), 0 | 90 | 180 | 270) :: pos()
  def to_ui(pos, screen_size, rotation)
  def to_ui({x, y}, _screen_size, 0), do: {x, y}
  def to_ui({x, y}, {w, _h}, 90), do: {y, w - x}
  def to_ui({x, y}, {w, h}, 180), do: {w - x, h - y}
  def to_ui({x, y}, {_w, h}, 270), do: {h - y, x}

  @doc """
  The triangle a position in the UI is in, of the four the UI's diagonals
  make. With the position measured from the centre, as a part of the width
  and of the height, it's left or right where it's further across than up
  or down, and top or bottom otherwise: so a position on a diagonal, and
  the centre, belong to the top or the bottom.

      iex> PictureRail.View.Zones.zone({100, 540}, {1920, 1080})
      :left
  """
  @spec zone(pos(), size()) :: zone()
  def zone({x, y}, {w, h}) do
    # x / w - 0.5 and y / h - 0.5, both times 2 * w * h: whole numbers stay
    # whole, so a position on a diagonal is found to be on it
    across = (2 * x - w) * h
    down = (2 * y - h) * w

    cond do
      abs(across) > abs(down) and across < 0 -> :left
      abs(across) > abs(down) -> :right
      down < 0 -> :top
      true -> :bottom
    end
  end

  @doc """
  What a tap on the photos does, the first of these that applies:

    * `woke?`, the touch lit a dark screen: nothing
    * `held?`, a photo is held: it's released, wherever the tap was
    * in portrait, with no photo on screen, or with no `zone` (the tap's
      position isn't known): the panel opens
    * `:left`, `:right`, `:top`: the slideshow goes back, skips, holds
    * `:bottom`: the panel opens
  """
  @spec action(zone() | nil, %{
          woke?: boolean(),
          portrait?: boolean(),
          photo?: boolean(),
          held?: boolean()
        }) :: action()
  def action(zone, tap)
  def action(_zone, %{woke?: true}), do: nil
  def action(_zone, %{held?: true}), do: {:slideshow, :release}
  def action(_zone, %{portrait?: true}), do: {:panel, :show}
  def action(_zone, %{photo?: false}), do: {:panel, :show}
  def action(:left, _tap), do: {:slideshow, :back}
  def action(:right, _tap), do: {:slideshow, :skip}
  def action(:top, _tap), do: {:slideshow, :hold}
  def action(_zone, _tap), do: {:panel, :show}
end
