defmodule PictureRail.PhotoLayout do
  @moduledoc """
  Where a photo goes on the screen, for the modes that cut some of it off:

    * `:zoom` - it fills the screen
    * `:blur` - it's enlarged until it fills the screen or a fifth of it is
      cut off, whichever comes first. On a 16:10 screen that fills it with
      a 4:3, 3:2 or 16:9 photo of the same orientation. Around a square or
      one of the other orientation some room is left, for its backdrop.

  What's cut off is always on two opposite sides. With a focus
  (`PictureRail.PhotoLook`) the part that stays is the one with the most of
  the faces, the larger ones first, and then with the most to see, leaning
  towards the middle, and a little above it when the top and bottom are cut:
  that's where heads are. Without one, the cut is even.
  """

  @max_cut 0.2
  @steps 24
  # How much of all there is to see in the photo the middle is worth.
  @lean 0.08
  # The same for its faces: more than all the rest together.
  @faces 3
  # The room a face gets, in its own widths and heights: the hair is above
  # what's found, and the chin near its lower edge.
  @beside 0.25
  @above 0.5
  @below 0.3

  @type mode :: :whole | :zoom | :blur
  @typedoc "The photo's size on the screen, and its top left corner's offset from the screen's."
  @type t :: %{width: pos_integer(), height: pos_integer(), x: integer(), y: integer()}

  @doc """
  The layout of `photo` (its `:width` and `:height`, and `:focus` if it has
  one) on a screen, as it's read. `nil` when it's shown whole, or its size
  isn't known.
  """
  @spec layout(map(), {pos_integer(), pos_integer()} | nil, mode()) :: t() | nil
  def layout(%{width: w, height: h} = photo, {screen_w, screen_h}, mode)
      when mode in [:zoom, :blur] and is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    {sx, sy} = {screen_w / w, screen_h / h}
    fill = max(sx, sy)
    scale = if mode == :zoom, do: fill, else: min(fill, min(sx, sy) / (1 - @max_cut))
    {width, height} = {round(w * scale), round(h * scale)}
    focus = photo[:focus] || %{}

    %{
      width: width,
      height: height,
      x: offset(width, screen_w, focus[:cols], beside(focus), 0.5),
      y: offset(height, screen_h, focus[:rows], upright(focus), 0.4)
    }
  end

  def layout(_photo, _screen, _mode), do: nil

  # Where the faces are across and down the photo: from, to, and how much
  # each counts, which is by its area.
  defp beside(focus) do
    for %{left: from, width: size} = face <- focus[:faces] || [],
        do: stretch(from - size * @beside, from + size * (1 + @beside), face)
  end

  defp upright(focus) do
    for %{top: from, height: size} = face <- focus[:faces] || [],
        do: stretch(from - size * @above, from + size * (1 + @below), face)
  end

  defp stretch(from, to, face), do: {max(from, 0.0), min(to, 1.0), face.width * face.height}

  # It fits this way (or is cut by a rounding error), or nothing says which
  # part to keep: in the middle.
  defp offset(size, screen, scores, _faces, _lean_to)
       when size <= screen + 1 or scores in [nil, []],
       do: div(screen - size, 2)

  defp offset(size, screen, scores, faces, lean_to) do
    spare = size - screen
    total = Enum.sum(scores)

    best =
      if total > 0 or faces != [] do
        visible = screen / size
        sums = sums(scores)

        Enum.max_by(0..@steps, fn step ->
          at = step / @steps
          from = at * (1 - visible)
          seen = (up_to(sums, from + visible) - up_to(sums, from)) / max(total, 1.0e-6)
          @faces * kept(faces, from, from + visible) + seen - @lean * abs(at - lean_to)
        end) / @steps
      else
        0.5
      end

    -round(best * spare)
  end

  # How much of the faces is between `from` and `to`, 0 to 1. One that's cut
  # counts for less than the part that's left: better one whole than two halves.
  defp kept([], _from, _to), do: 0

  defp kept(faces, from, to) do
    {kept, all} =
      Enum.reduce(faces, {0, 0}, fn {left, right, worth}, {kept, all} ->
        part = max(min(right, to) - max(left, from), 0) / max(right - left, 1.0e-6)
        {kept + worth * part * part, all + worth}
      end)

    kept / max(all, 1.0e-9)
  end

  # Running totals, to have the sum of any stretch at once.
  defp sums(scores), do: List.to_tuple([0 | Enum.scan(scores, &(&1 + &2))])

  # The total up to `at` (0 to 1) of the way along.
  defp up_to(sums, at) do
    count = tuple_size(sums) - 1
    place = min(max(at, 0) * count, count)
    whole = min(trunc(place), count - 1)
    {a, b} = {elem(sums, whole), elem(sums, whole + 1)}
    a + (b - a) * (place - whole)
  end
end
