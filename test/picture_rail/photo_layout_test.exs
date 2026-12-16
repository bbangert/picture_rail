defmodule PictureRail.PhotoLayoutTest do
  use ExUnit.Case, async: true

  alias PictureRail.PhotoLayout

  @landscape {1280, 800}
  @portrait {800, 1280}

  defp photo(w, h, focus \\ nil), do: %{width: w, height: h, focus: focus}

  # The scores of the 25 parts, when the one at `best` looks best.
  defp best(best), do: for(i <- 0..24, do: -abs(i - best) / 1)

  test "whole photos, and ones of unknown size, have no layout" do
    assert PhotoLayout.layout(photo(4, 3), @landscape, :whole) == nil
    assert PhotoLayout.layout(photo(nil, nil), @landscape, :zoom) == nil
    assert PhotoLayout.layout(photo(4, 3), nil, :blur) == nil
  end

  test "zoom fills the screen, and cuts evenly without a focus" do
    assert PhotoLayout.layout(photo(4000, 3000), @landscape, :zoom) ==
             %{width: 1280, height: 960, x: 0, y: -80}

    assert PhotoLayout.layout(photo(3000, 4000), @portrait, :zoom) ==
             %{width: 960, height: 1280, x: -80, y: 0}

    assert PhotoLayout.layout(%{width: 1000, height: 1000}, @landscape, :zoom) ==
             %{width: 1280, height: 1280, x: 0, y: -240}
  end

  test "blur fills the screen with the usual shapes" do
    for {w, h} <- [{4000, 3000}, {3000, 2000}, {1920, 1080}] do
      assert PhotoLayout.layout(photo(w, h), @landscape, :blur) ==
               PhotoLayout.layout(photo(w, h), @landscape, :zoom)
    end
  end

  test "blur cuts at most a fifth off the others, and leaves room around them" do
    square = PhotoLayout.layout(photo(1000, 1000), @landscape, :blur)
    assert square == %{width: 1000, height: 1000, x: 140, y: -100}

    upright = PhotoLayout.layout(photo(3000, 4000), @landscape, :blur)
    assert upright == %{width: 750, height: 1000, x: 265, y: -100}
  end

  test "the parts to choose from go from one end to the other" do
    parts = PhotoLayout.crops({4000, 3000}, @landscape, :zoom)
    assert length(parts) == 25
    assert {0, first, 1, first_end} = hd(parts)
    assert {0, last, 1, last_end} = List.last(parts)
    assert first == 0
    assert_in_delta first_end, 800 / 960, 1.0e-6
    assert_in_delta last, 160 / 960, 1.0e-6
    assert_in_delta last_end, 1.0, 1.0e-6

    assert [{+0.0, 0, _, 1} | _] = PhotoLayout.crops({4000, 3000}, @portrait, :zoom)
    assert PhotoLayout.crops({1600, 1000}, @landscape, :zoom) == []
  end

  test "the part that looks best stays, by the scores for this screen" do
    focus = %{landscape: best(0), portrait: best(24)}
    assert PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom).y == 0
    # 1707 wide, so 907 sticks out
    assert PhotoLayout.layout(photo(4000, 3000, focus), @portrait, :zoom).x == -907
  end

  test "scores for something else are no use" do
    for focus <- [%{landscape: []}, %{landscape: [1.0, 2.0]}, %{portrait: best(0)}] do
      assert PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom).y == -80
    end
  end

  defp face(left, top, size), do: %{left: left, top: top, width: size, height: size}

  test "faces stay in view, with room around them, whatever looks best" do
    focus = %{landscape: best(0), faces: [face(0.4, 0.75, 0.1)]}
    %{y: y, height: height} = PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom)
    assert (800 - y) / height >= 0.87

    # and the hair of one near the top
    focus = %{landscape: best(24), faces: [face(0.4, 0.1, 0.1)]}
    %{y: y, height: height} = PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom)
    assert -y / height <= 0.06
  end

  test "as long as they do, the rest is up to the scores" do
    focus = %{landscape: best(20), faces: [face(0.4, 0.5, 0.1)]}
    assert PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom).y == -133
    # or the middle, without them
    focus = %{faces: [face(0.4, 0.5, 0.1)]}
    assert PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom).y == -80
  end

  test "of faces too far apart, the largest stays, and whole" do
    focus = %{faces: [face(0.05, 0.4, 0.1), face(0.8, 0.4, 0.15)]}
    %{x: x, width: width} = PhotoLayout.layout(photo(3000, 1000, focus), @landscape, :zoom)
    assert -x / width <= 0.8 and (1280 - x) / width >= 0.94
  end
end
