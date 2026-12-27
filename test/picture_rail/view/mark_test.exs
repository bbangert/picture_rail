defmodule PictureRail.View.MarkTest do
  use ExUnit.Case, async: true

  alias Emerge.Engine.Element
  alias Emerge.UI.Event
  alias PictureRail.View.Mark

  describe "bar/3, where a line's bar goes" do
    test "an upright line: a bar turned a quarter about its centre" do
      # from (17, 8) down to (17, 40), 12 thick: 32 long and its round ends
      assert {left, top, length, degrees} = Mark.bar({17, 8}, {17, 40}, 12)
      assert length == 44.0
      assert degrees == 90.0
      # centred on the line's middle, (17, 24), before it's turned
      assert left + length / 2 == 17.0
      assert top + 12 / 2 == 24.0
    end

    test "a level line isn't turned" do
      assert Mark.bar({10, 20}, {50, 20}, 6) == {7.0, 17.0, 46.0, 0.0}
    end

    test "a slanted line is turned by its slope, up or down" do
      {_, _, up_length, up} = Mark.bar({0, 30}, {30, 0}, 6)
      {_, _, down_length, down} = Mark.bar({0, 0}, {30, 30}, 6)

      assert_in_delta up, -45.0, 0.001
      assert_in_delta down, 45.0, 0.001
      assert_in_delta up_length, 30 * :math.sqrt(2) + 6, 0.001
      assert up_length == down_length
    end
  end

  test "there's an element for each mark the slideshow has, in the top right corner" do
    for mark <- [:paused, :no_older, :coming] do
      assert %Element{attrs: attrs} = Mark.render(mark)
      assert %{align_x: :right, align_y: :top} = attrs
      refute Map.has_key?(attrs, :on_press)
    end

    assert_raise FunctionClauseError, fn -> Mark.render(:unknown) end
  end

  test "it carries the press it's given: it's in front of the photos' own" do
    press = Event.on_press(:photo_tap)
    me = self()

    assert %Element{attrs: %{on_press: {^me, :photo_tap}}} =
             Mark.render(:paused, [press])
  end
end
