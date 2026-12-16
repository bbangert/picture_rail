defmodule PictureRail.PhotoFit do
  @moduledoc """
  Whether a photo suits the screen's shape (the setting
  `slideshow.fitting_only`).

  Photos are shown whole, so one of another shape leaves black bars. What
  a photo covers of the screen is the smaller of the two aspect ratios
  over the larger; it fits when that's at least 70%. On a 16:10 screen a
  4:3 photo covers 83% and a square one 63%; on 16:9 a 4:3 photo covers
  75%. A portrait photo on a landscape screen covers less than half.
  """

  @min_covered 0.7

  @typedoc "The screen as it's read, `{width, height}`, or `nil` when any photo will do."
  @type screen :: {pos_integer(), pos_integer()} | nil

  @doc "Whether the photo fits. One whose size isn't known gets the benefit of the doubt."
  @spec fits?(photo, screen()) :: boolean()
        when photo: %{
               required(:width) => integer() | nil,
               required(:height) => integer() | nil,
               optional(atom()) => term()
             }
  def fits?(%{width: w, height: h}, {screen_w, screen_h})
      when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    {a, b} = {w * screen_h, h * screen_w}
    min(a, b) >= @min_covered * max(a, b)
  end

  def fits?(_photo, _screen), do: true
end
