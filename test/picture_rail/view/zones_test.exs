defmodule PictureRail.View.ZonesTest do
  use ExUnit.Case, async: true

  alias PictureRail.View.Zones

  doctest Zones

  @screens [{1920, 1080}, {1280, 800}]

  describe "zone/2" do
    test "the middle of each triangle" do
      for {w, h} = size <- @screens do
        assert Zones.zone({w / 6, h / 2}, size) == :left
        assert Zones.zone({w * 5 / 6, h / 2}, size) == :right
        assert Zones.zone({w / 2, h / 6}, size) == :top
        assert Zones.zone({w / 2, h * 5 / 6}, size) == :bottom
      end
    end

    test "the middle of each edge" do
      for {w, h} = size <- @screens do
        assert Zones.zone({0, div(h, 2)}, size) == :left
        assert Zones.zone({w, div(h, 2)}, size) == :right
        assert Zones.zone({div(w, 2), 0}, size) == :top
        assert Zones.zone({div(w, 2), h}, size) == :bottom
      end
    end

    test "either side of each diagonal" do
      for {w, h} = size <- @screens do
        # a quarter of the way along each diagonal from its upper corner
        {x, y} = {div(w, 4), div(h, 4)}

        assert Zones.zone({x - 1, y}, size) == :left
        assert Zones.zone({x, y - 1}, size) == :top
        assert Zones.zone({x + 1, y}, size) == :top
        assert Zones.zone({x, y + 1}, size) == :left

        assert Zones.zone({w - x + 1, y}, size) == :right
        assert Zones.zone({w - x, y - 1}, size) == :top
        assert Zones.zone({w - x - 1, y}, size) == :top
        assert Zones.zone({w - x, y + 1}, size) == :right

        assert Zones.zone({x - 1, h - y}, size) == :left
        assert Zones.zone({x, h - y + 1}, size) == :bottom
        assert Zones.zone({x + 1, h - y}, size) == :bottom
        assert Zones.zone({x, h - y - 1}, size) == :left

        assert Zones.zone({w - x + 1, h - y}, size) == :right
        assert Zones.zone({w - x, h - y + 1}, size) == :bottom
        assert Zones.zone({w - x - 1, h - y}, size) == :bottom
        assert Zones.zone({w - x, h - y - 1}, size) == :right
      end
    end

    test "a position on a diagonal is top or bottom, never left or right" do
      for {w, h} = size <- @screens, n <- 0..8 do
        {x, y} = {div(w * n, 8), div(h * n, 8)}
        expected = if n < 4, do: :top, else: :bottom

        assert Zones.zone({x, y}, size) == expected
        assert Zones.zone({w - x, y}, size) == expected
      end
    end

    test "the corners and the centre" do
      for {w, h} = size <- @screens do
        assert Zones.zone({0, 0}, size) == :top
        assert Zones.zone({w, 0}, size) == :top
        assert Zones.zone({0, h}, size) == :bottom
        assert Zones.zone({w, h}, size) == :bottom
        assert Zones.zone({div(w, 2), div(h, 2)}, size) == :bottom
      end
    end

    test "a UI in portrait has its own diagonals" do
      # 100 px in from the left, level with the centre
      assert Zones.zone({100, 960}, {1080, 1920}) == :left
      # as far from the top edge as from the left one: nearer the edge of
      # the longer side, as a part of it
      assert Zones.zone({300, 300}, {1080, 1920}) == :top
      assert Zones.zone({300, 300}, {1920, 1080}) == :left
    end

    test "takes the positions Emerge gives, which aren't whole" do
      assert Zones.zone({12.5, 540.25}, {1920, 1080}) == :left
      assert Zones.zone({960.0, 3.75}, {1920, 1080}) == :top
    end
  end

  describe "to_ui/3" do
    test "an upright UI is the screen" do
      for size <- @screens do
        assert Zones.to_ui({0, 0}, size, 0) == {0, 0}
        assert Zones.to_ui({123, 45}, size, 0) == {123, 45}
      end
    end

    test "the screen's corner at the UI's top left, for each rotation" do
      for {w, h} = size <- @screens do
        # turned clockwise, the UI's top left goes round the screen's
        # corners the same way: top left, top right, bottom right, bottom left
        assert Zones.to_ui({0, 0}, size, 0) == {0, 0}
        assert Zones.to_ui({w, 0}, size, 90) == {0, 0}
        assert Zones.to_ui({w, h}, size, 180) == {0, 0}
        assert Zones.to_ui({0, h}, size, 270) == {0, 0}
      end
    end

    test "the screen's corner at the UI's bottom right, for each rotation" do
      for {w, h} = size <- @screens do
        assert Zones.to_ui({w, h}, size, 0) == {w, h}
        assert Zones.to_ui({0, h}, size, 90) == {h, w}
        assert Zones.to_ui({0, 0}, size, 180) == {w, h}
        assert Zones.to_ui({w, 0}, size, 270) == {h, w}
      end
    end

    test "the screen's centre is the UI's" do
      for {w, h} = size <- @screens do
        assert Zones.to_ui({w / 2, h / 2}, size, 0) == {w / 2, h / 2}
        assert Zones.to_ui({w / 2, h / 2}, size, 180) == {w / 2, h / 2}
        assert Zones.to_ui({w / 2, h / 2}, size, 90) == {h / 2, w / 2}
        assert Zones.to_ui({w / 2, h / 2}, size, 270) == {h / 2, w / 2}
      end
    end

    test "a position off the centre, for each rotation" do
      # 10 px right of and 20 px below the screen's top left
      assert Zones.to_ui({10, 20}, {1920, 1080}, 0) == {10, 20}
      assert Zones.to_ui({10, 20}, {1920, 1080}, 90) == {20, 1910}
      assert Zones.to_ui({10, 20}, {1920, 1080}, 180) == {1910, 1060}
      assert Zones.to_ui({10, 20}, {1920, 1080}, 270) == {1060, 10}

      assert Zones.to_ui({10, 20}, {1280, 800}, 90) == {20, 1270}
      assert Zones.to_ui({10, 20}, {1280, 800}, 270) == {780, 10}
    end

    test "upside down, the zones swap sides" do
      size = {1920, 1080}

      assert {100, 540} |> Zones.to_ui(size, 180) |> Zones.zone(size) == :right
      assert {960, 100} |> Zones.to_ui(size, 180) |> Zones.zone(size) == :bottom
    end

    test "a quarter turn: the zones of a landscape UI on a portrait screen" do
      # the PF1007L's screen is 800 x 1280; in landscape its UI is 1280 x 800
      screen = {800, 1280}
      ui = {1280, 800}

      # turned 90 clockwise, the UI's left edge is the screen's top edge
      assert {400, 100} |> Zones.to_ui(screen, 90) |> Zones.zone(ui) == :left
      assert {700, 640} |> Zones.to_ui(screen, 90) |> Zones.zone(ui) == :top
      assert {400, 1180} |> Zones.to_ui(screen, 90) |> Zones.zone(ui) == :right
      assert {100, 640} |> Zones.to_ui(screen, 90) |> Zones.zone(ui) == :bottom

      # turned 270, it's the screen's bottom edge
      assert {400, 1180} |> Zones.to_ui(screen, 270) |> Zones.zone(ui) == :left
      assert {100, 640} |> Zones.to_ui(screen, 270) |> Zones.zone(ui) == :top
      assert {400, 100} |> Zones.to_ui(screen, 270) |> Zones.zone(ui) == :right
      assert {700, 640} |> Zones.to_ui(screen, 270) |> Zones.zone(ui) == :bottom
    end
  end

  describe "action/2" do
    @tap %{woke?: false, portrait?: false, photo?: true, held?: false}

    test "in landscape, each zone has its own" do
      assert Zones.action(:left, @tap) == {:slideshow, :back}
      assert Zones.action(:right, @tap) == {:slideshow, :skip}
      assert Zones.action(:top, @tap) == {:slideshow, :hold}
      assert Zones.action(:bottom, @tap) == {:panel, :show}
    end

    test "the touch that lit the screen does nothing, whatever else is so" do
      for zone <- [:left, :top, :right, :bottom, nil],
          portrait? <- [false, true],
          photo? <- [false, true],
          held? <- [false, true] do
        tap = %{woke?: true, portrait?: portrait?, photo?: photo?, held?: held?}
        assert Zones.action(zone, tap) == nil
      end
    end

    test "a tap anywhere releases a held photo, and does nothing else" do
      for zone <- [:left, :top, :right, :bottom, nil] do
        assert Zones.action(zone, %{@tap | held?: true}) == {:slideshow, :release}
      end
    end

    test "a photo still held in portrait is released too" do
      for zone <- [:left, :top, :right, :bottom, nil] do
        tap = %{@tap | held?: true, portrait?: true}
        assert Zones.action(zone, tap) == {:slideshow, :release}
      end
    end

    test "in portrait a tap anywhere opens the panel" do
      for zone <- [:left, :top, :right, :bottom, nil] do
        assert Zones.action(zone, %{@tap | portrait?: true}) == {:panel, :show}
      end
    end

    test "with no photo on screen a tap anywhere opens the panel" do
      for zone <- [:left, :top, :right, :bottom, nil] do
        assert Zones.action(zone, %{@tap | photo?: false}) == {:panel, :show}
      end
    end

    test "a tap whose position isn't known opens the panel" do
      assert Zones.action(nil, @tap) == {:panel, :show}
    end
  end
end
