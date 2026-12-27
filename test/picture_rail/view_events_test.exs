defmodule PictureRail.ViewEventsTest do
  use ExUnit.Case, async: true

  alias PictureRail.View

  test "a value event with a fixed argument reaches its controller as one payload" do
    id = {"home_assistant", "url"}

    # as Emerge routes a text field's change: the element's message, then the text
    assert View.wrap_payload({:solve_event, :set, id}, "http://ha", :change) ==
             {:solve_event, :set, {id, "http://ha"}}

    # an event without an argument takes the value as its payload
    assert View.wrap_payload({:solve_event, :page}, 2, :change) == {:solve_event, :page, 2}

    # anything else is left to Emerge
    assert View.wrap_payload({:slider, "light.hall", :brightness}, 40, :change) ==
             {:slider, "light.hall", :brightness, 40}
  end

  describe "the zone of a tap on the photos" do
    test "is found in the UI as it's turned, from where the screen was touched" do
      # a landscape screen, upright and upside down
      upright = %{rotation: 0, portrait?: false}
      inverted = %{rotation: 180, portrait?: false}
      assert View.tapped_zone(%{pos: {100, 540}}, {1920, 1080}, upright) == :left
      assert View.tapped_zone(%{pos: {100, 540}}, {1920, 1080}, inverted) == :right
      assert View.tapped_zone(%{pos: {960, 1000}}, {1920, 1080}, upright) == :bottom
      assert View.tapped_zone(%{pos: {960, 1000}}, {1920, 1080}, inverted) == :top

      # a portrait screen on its side: the UI is 1280 x 800
      assert View.tapped_zone(%{pos: {400, 100}}, {800, 1280}, %{rotation: 90}) == :left
      assert View.tapped_zone(%{pos: {400, 100}}, {800, 1280}, %{rotation: 270}) == :right
      assert View.tapped_zone(%{pos: {700.5, 640.0}}, {800, 1280}, %{rotation: 90}) == :top
    end

    test "is unknown without a position, the screen's size or the orientation" do
      upright = %{rotation: 0, portrait?: false}

      assert View.tapped_zone(nil, {1920, 1080}, upright) == nil
      # a release from before positions were kept with it
      assert View.tapped_zone(%{held_ms: 80, moved: 0.0}, {1920, 1080}, upright) == nil
      # a desktop window that hasn't been drawn yet
      assert View.tapped_zone(%{pos: {100, 540}}, nil, upright) == nil
      assert View.tapped_zone(%{pos: {100, 540}}, {1920, 1080}, nil) == nil
    end
  end
end
