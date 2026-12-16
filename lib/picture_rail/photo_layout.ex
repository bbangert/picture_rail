defmodule PictureRail.PhotoLayout do
  @moduledoc """
  Where a photo goes on the screen, for the modes that cut some of it off:

    * `:zoom` - it fills the screen
    * `:blur` - it's enlarged until it fills the screen or a fifth of it is
      cut off, whichever comes first. On a 16:10 screen that fills it with
      a 4:3, 3:2 or 16:9 photo of the same orientation. Around a square or
      one of the other orientation some room is left, for its backdrop.

  What's cut off is always on two opposite sides. Which part stays is one of
  a few evenly spaced ones (`crops/3`), by the photo's focus
  (`PictureRail.PhotoLook`): one with as much of the faces as possible, the
  larger ones first, and of those the one that looks best. Without a focus
  the cut is even.
  """

  alias PictureRail.Vision

  @max_cut 0.2
  # The last of the parts to choose from, the first being 0.
  @last 24
  # Parts that keep nearly as much of the faces as the best one are as good.
  @nearly 0.1
  # The room a face gets, in its own widths and heights: the hair is above
  # what's found, and the chin near its lower edge.
  @beside 0.25
  @above 0.5
  @below 0.3

  @type mode :: :whole | :zoom | :blur
  @type screen :: {pos_integer(), pos_integer()}
  @typedoc "The photo's size on the screen, and its top left corner's offset from the screen's."
  @type t :: %{width: pos_integer(), height: pos_integer(), x: integer(), y: integer()}
  @typedoc """
  What's known about a photo: its faces, and how good each of its `crops/3`
  looks, on a screen that's wider than high and on one that isn't.
  """
  @type focus :: %{
          optional(:faces) => [Vision.face()],
          optional(:landscape) => [float()],
          optional(:portrait) => [float()]
        }

  @doc """
  The layout of `photo` (its `:width` and `:height`, and `:focus` if it has
  one) on a screen, as it's read. `nil` when it's shown whole, or its size
  isn't known.
  """
  @spec layout(map(), screen() | nil, mode()) :: t() | nil
  def layout(%{width: w, height: h} = photo, {screen_w, screen_h} = screen, mode)
      when mode in [:zoom, :blur] and is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    {width, height} = size(w, h, screen, mode)
    {cut_x, cut_y} = {cut(width, screen_w), cut(height, screen_h)}
    focus = photo[:focus] || %{}
    scores = focus[orientation(screen)] || []

    %{
      width: width,
      height: height,
      x:
        if(cut_x > 0,
          do: -part(cut_x, width, beside(focus), scores),
          else: div(screen_w - width, 2)
        ),
      y:
        if(cut_y > 0,
          do: -part(cut_y, height, upright(focus), scores),
          else: div(screen_h - height, 2)
        )
    }
  end

  def layout(_photo, _screen, _mode), do: nil

  @doc """
  The parts of a photo of `w` x `h` that `layout/3` chooses from, the first
  or leftmost one first. None when nothing of it is cut off.
  """
  @spec crops({pos_integer(), pos_integer()}, screen(), mode()) :: [Vision.crop()]
  def crops({w, h}, {screen_w, screen_h} = screen, mode) do
    {width, height} = size(w, h, screen, mode)

    case {cut(width, screen_w), cut(height, screen_h)} do
      {0, 0} -> []
      {cut, 0} -> for {from, to} <- parts(cut, width), do: {from, 0, to, 1}
      {_, cut} -> for {from, to} <- parts(cut, height), do: {0, from, 1, to}
    end
  end

  @doc "Which of a focus's scores are for this screen."
  @spec orientation(screen()) :: :landscape | :portrait
  def orientation({w, h}), do: if(w > h, do: :landscape, else: :portrait)

  defp size(w, h, {screen_w, screen_h}, mode) do
    {sx, sy} = {screen_w / w, screen_h / h}
    fill = max(sx, sy)
    scale = if mode == :zoom, do: fill, else: min(fill, min(sx, sy) / (1 - @max_cut))
    {round(w * scale), round(h * scale)}
  end

  # How many pixels don't fit; a single one is a rounding error.
  defp cut(size, screen), do: if(size > screen + 1, do: size - screen, else: 0)

  defp parts(cut, size) do
    visible = (size - cut) / size
    for i <- 0..@last, from = i / @last * (1 - visible), do: {from, from + visible}
  end

  # How many pixels to cut off before the part that stays.
  defp part(cut, size, faces, scores) do
    scores = if length(scores) == @last + 1, do: scores, else: even()

    kept = for {from, to} <- parts(cut, size), do: kept(faces, from, to)
    enough = Enum.max(kept) - @nearly

    {_score, best} =
      [scores, kept, 0..@last]
      |> Enum.zip()
      |> Enum.filter(fn {_score, kept, _i} -> kept >= enough end)
      |> Enum.map(fn {score, _kept, i} -> {score, i} end)
      |> Enum.max()

    round(best / @last * cut)
  end

  # Without scores, the closer to the middle the better.
  defp even, do: for(i <- 0..@last, do: -abs(i - @last / 2))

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
end
