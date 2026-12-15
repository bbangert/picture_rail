defmodule PictureRail.PhotoFitTest do
  use ExUnit.Case, async: true

  alias PictureRail.PhotoFit

  defp fits?(w, h, screen), do: PhotoFit.fits?(%{width: w, height: h}, screen)

  test "usual photos fit a screen the same way up, others don't" do
    for screen <- [{1280, 800}, {1920, 1080}] do
      turned = {elem(screen, 1), elem(screen, 0)}

      for {w, h} <- [{4, 3}, {3, 2}, {16, 9}] do
        assert fits?(w, h, screen)
        assert fits?(h, w, turned)
        refute fits?(h, w, screen)
        refute fits?(w, h, turned)
      end

      # a square, a panorama
      refute fits?(1, 1, screen)
      refute fits?(3, 1, screen)
    end
  end

  test "anything goes without a screen, or a size to go by" do
    assert fits?(1, 9, nil)
    assert fits?(nil, nil, {1280, 800})
    assert fits?(0, 0, {1280, 800})
  end
end
