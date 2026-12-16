defmodule PictureRail.PhotoLayoutTest do
  use ExUnit.Case, async: true

  alias PictureRail.PhotoLayout

  @landscape {1280, 800}
  @portrait {800, 1280}

  defp photo(w, h, focus \\ nil), do: %{width: w, height: h, focus: focus}

  # There's only something to see between `from` and `to` (of 10 parts).
  defp peak(from, to), do: for(i <- 0..9, do: if(i in from..to//1, do: 1.0, else: 0.0))
  defp flat, do: List.duplicate(1.0, 10)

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

  test "what there is to see stays in view, and the photo always covers its side" do
    left = %{cols: peak(0, 2), rows: flat()}
    right = %{cols: peak(8, 9), rows: flat()}
    top = %{cols: flat(), rows: peak(0, 1)}
    bottom = %{cols: flat(), rows: peak(8, 9)}

    wide = fn focus -> PhotoLayout.layout(photo(3000, 1000, focus), @landscape, :zoom) end
    # 2400 wide, so 1120 sticks out
    assert wide.(left).x in -260..0
    assert wide.(right).x == -1120

    tall = fn focus -> PhotoLayout.layout(photo(3000, 4000, focus), @landscape, :zoom) end
    # 1707 high, so 907 sticks out
    assert tall.(top).y in -120..0
    assert tall.(bottom).y in -907..-870
  end

  test "with the same to see everywhere it stays about the middle, a little above it" do
    same = %{cols: flat(), rows: flat()}
    assert PhotoLayout.layout(photo(3000, 1000, same), @landscape, :zoom).x == -560

    y = PhotoLayout.layout(photo(3000, 4000, same), @landscape, :zoom).y
    assert y > -453 and y < -300
  end

  defp face(left, top, size), do: %{left: left, top: top, width: size, height: size}

  test "faces stay in view, with room around them, whatever else there is to see" do
    # all there is to see is at the top, and the face is near the bottom
    focus = %{cols: flat(), rows: peak(0, 1), faces: [face(0.4, 0.75, 0.1)]}
    %{y: y, height: height} = PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom)
    assert (800 - y) / height >= 0.88

    # and the hair of one near the top
    focus = %{cols: flat(), rows: peak(8, 9), faces: [face(0.4, 0.1, 0.1)]}
    %{y: y, height: height} = PhotoLayout.layout(photo(4000, 3000, focus), @landscape, :zoom)
    assert -y / height <= 0.05
  end

  test "of faces too far apart, the largest stays, and whole" do
    focus = %{cols: flat(), rows: flat(), faces: [face(0.05, 0.4, 0.1), face(0.8, 0.4, 0.15)]}
    %{x: x, width: width} = PhotoLayout.layout(photo(3000, 1000, focus), @landscape, :zoom)
    assert -x / width <= 0.8 and (1280 - x) / width >= 0.95
  end

  test "without faces, the rest decides" do
    focus = %{cols: flat(), rows: peak(8, 9)}

    assert PhotoLayout.layout(photo(3000, 4000, focus), @landscape, :zoom) ==
             PhotoLayout.layout(photo(3000, 4000, Map.put(focus, :faces, [])), @landscape, :zoom)
  end

  test "a photo of nothing at all is cut evenly" do
    none = %{cols: List.duplicate(0.0, 10), rows: List.duplicate(0.0, 10)}
    assert PhotoLayout.layout(photo(1000, 1000, none), @landscape, :zoom).y == -240
  end
end
