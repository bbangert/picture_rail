defmodule PictureRail.View.Mark do
  @moduledoc """
  The mark over the photos, in the top right corner, for what a tap on them
  did (`mark` of the `:slideshow` controller):

    * `:paused` - the photo is held: two upright bars. It stays until the
      photo is released
    * `:no_older` - there's no photo to go back to: an arrowhead to the
      left, against a bar
    * `:coming` - the next photo isn't ready yet: an arrowhead to the right,
      against a bar. It pulses until the photo shows

  Each is drawn from rounded bars, on a dark, half-clear backing so that it
  reads on any photo: the bundled fonts have no such symbols.
  """
  use Emerge.UI

  alias PictureRail.View.Theme

  @type mark :: :paused | :no_older | :coming

  # The symbols' box, and each symbol as lines in it: `{from, to, thickness}`.
  @box {56, 48}

  @symbols %{
    paused: [{{17, 8}, {17, 40}, 12}, {{39, 8}, {39, 40}, 12}],
    no_older: [{{9, 7}, {9, 41}, 7}, {{24, 24}, {46, 7}, 7}, {{24, 24}, {46, 41}, 7}],
    coming: [{{47, 7}, {47, 41}, 7}, {{32, 24}, {10, 7}, 7}, {{32, 24}, {10, 41}, 7}]
  }

  @pulse_ms 1_200

  @doc """
  The element for a mark, to go in front of the photos (`Nearby.in_front/1`).
  `attrs` are added to it: the photos' press, as it covers their corner.
  """
  @spec render(mark(), [term()]) :: term()
  def render(mark, attrs \\ []) when is_map_key(@symbols, mark) do
    side = Theme.size(:pill)

    el(
      [align_right(), align_top(), padding(Theme.size(:gutter))] ++ attrs,
      el(
        [
          width(px(side)),
          height(px(side)),
          Background.color(Theme.color(:black, 0.5)),
          Border.rounded(Theme.size(:gutter))
        ] ++ pulse(mark),
        symbol(mark)
      )
    )
  end

  defp pulse(:coming) do
    dim = [Transform.alpha(0.35)]

    [
      Animation.animate(
        [[Transform.alpha(1.0)], dim, [Transform.alpha(1.0)]],
        @pulse_ms,
        :ease_in_out,
        :loop
      )
    ]
  end

  defp pulse(_mark), do: []

  defp symbol(mark) do
    {w, h} = @box
    lines = for line <- Map.fetch!(@symbols, mark), do: Nearby.in_front(line(line))
    el([width(px(w)), height(px(h)), center_x(), center_y()] ++ lines, none())
  end

  @doc false
  # Where a line's bar goes: `{left, top, length, degrees}` of a bar as long
  # as the line and its two round ends, turned about its centre.
  @spec bar({number(), number()}, {number(), number()}, number()) ::
          {float(), float(), float(), float()}
  def bar({x0, y0}, {x1, y1}, thickness) do
    length = :math.sqrt((x1 - x0) ** 2 + (y1 - y0) ** 2) + thickness
    degrees = :math.atan2(y1 - y0, x1 - x0) * 180 / :math.pi()
    {(x0 + x1) / 2 - length / 2, (y0 + y1) / 2 - thickness / 2, length, degrees}
  end

  defp line({from, to, thickness}) do
    {left, top, length, degrees} = bar(from, to, thickness)

    el(
      [
        width(px(length)),
        height(px(thickness)),
        align_left(),
        align_top(),
        Transform.move_x(left),
        Transform.move_y(top),
        Transform.rotate(degrees),
        Background.color(Theme.color(:white, 0.92)),
        Border.rounded(thickness / 2)
      ],
      none()
    )
  end
end
