defmodule PictureRail.VisionTest do
  use ExUnit.Case, async: true

  alias PictureRail.Vision

  # A drawn face, `size` wide, around {cx, cy} on a plain wall.
  defp picture(w, h, {cx, cy}, size) do
    for y <- 0..(h - 1), x <- 0..(w - 1), into: <<>> do
      {r, g, b} = colour((x - cx) / size, (y - cy) / size)
      <<r, g, b, 255>>
    end
  end

  # Ovals, front to back: centre, radii and colour, mirrored.
  @features [
    # pupils, eyes, brows
    {{0.2, -0.08}, {0.045, 0.045}, {30, 20, 20}},
    {{0.2, -0.08}, {0.1, 0.055}, {245, 245, 245}},
    {{0.2, -0.2}, {0.12, 0.025}, {70, 45, 30}},
    # nose, mouth, face, hair
    {{0, 0.13}, {0.07, 0.05}, {180, 120, 95}},
    {{0, 0.34}, {0.17, 0.05}, {170, 70, 70}},
    {{0, 0.05}, {0.5, 0.6}, {225, 172, 140}},
    {{0, -0.1}, {0.58, 0.65}, {60, 40, 30}}
  ]
  @wall {150, 170, 190}

  defp colour(x, y) do
    Enum.find_value(@features, @wall, fn {{cx, cy}, {rx, ry}, colour} ->
      if oval?(abs(x) - cx, y - cy, rx, ry), do: colour
    end)
  end

  defp oval?(x, y, rx, ry), do: x * x / (rx * rx) + y * y / (ry * ry) < 1

  test "finds a face, where it is" do
    assert [face] = Vision.faces({picture(320, 240, {220, 100}, 60), 320, 240})
    assert_in_delta face.left + face.width / 2, 220 / 320, 0.03
    assert_in_delta face.top + face.height / 2, 100 / 240, 0.06
    assert_in_delta face.width, 60 / 320, 0.06
  end

  test "finds none on a wall, in any shape of picture" do
    for {w, h} <- [{320, 240}, {180, 320}, {341, 256}] do
      assert Vision.faces({:binary.copy(<<150, 170, 190, 255>>, w * h), w, h}) == []
    end
  end

  test "a crop with the face in it scores better than one that cuts it" do
    picture = {picture(341, 256, {250, 130}, 90), 341, 256}
    assert Vision.scores(picture, []) == []
    assert [left, right] = Vision.scores(picture, [{0, 0, 0.7, 1}, {0.3, 0, 1, 1}])
    assert right > left
  end

  test "say why they can't look" do
    wide = {:binary.copy(<<0>>, 2000 * 32 * 4), 2000, 32}
    assert_raise RuntimeError, ~r/faces failed.*bad image size/, fn -> Vision.faces(wide) end

    assert_raise RuntimeError, ~r/crops failed.*bad image size/, fn ->
      Vision.scores(wide, [{0, 0, 1, 1}])
    end
  end
end
