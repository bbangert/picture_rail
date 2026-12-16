defmodule PictureRail.App.OrientationTest do
  use ExUnit.Case, async: true

  alias PictureRail.App.Orientation

  defp init, do: Orientation.init(%{default: :landscape, settle_ms: 10}, %{})

  test "a new orientation applies once it has held for the settle time" do
    state = Orientation.reading(:portrait_x_pos, init())
    assert Orientation.expose(state, %{}, nil).orientation == :landscape

    assert_receive {:settle, token}
    state = Orientation.settle(token, state)

    assert %{orientation: :portrait_x_pos, rotation: 270, portrait?: true} =
             Orientation.expose(state, %{}, nil)
  end

  test "going back before it settles cancels the change" do
    state =
      init()
      |> then(&Orientation.reading(:landscape_inverted, &1))
      |> then(&Orientation.reading(:landscape, &1))

    assert_receive {:settle, token}
    state = Orientation.settle(token, state)
    assert Orientation.expose(state, %{}, nil).orientation == :landscape
  end

  test "a different reading restarts the settle time; the old timer is ignored" do
    state = Orientation.reading(:portrait_x_pos, init())
    assert_receive {:settle, first}
    state = Orientation.reading(:portrait_x_neg, state)
    assert_receive {:settle, second}

    assert Orientation.settle(first, state) == state
    state = Orientation.settle(second, state)

    assert Orientation.expose(state, %{}, nil) == %{
             orientation: :portrait_x_neg,
             rotation: 90,
             portrait?: true
           }
  end

  test "a (re)started controller starts from the sensor's current reading" do
    assert %{current: :portrait_x_pos} =
             Orientation.init(%{default: :landscape, reading: :portrait_x_pos}, %{})

    # no reading yet, or lying flat: the default
    assert %{current: :landscape} =
             Orientation.init(%{default: :landscape, reading: :unknown}, %{})

    assert %{current: :landscape} = Orientation.init(%{default: :landscape, reading: :flat}, %{})
    # on the host the hardware has no sensor
    assert %{current: :landscape} = Orientation.init(%{default: :landscape}, %{})
  end

  test "flat readings keep the last orientation" do
    state = Orientation.reading(:flat, init())
    refute_receive {:settle, _}
    assert Orientation.expose(state, %{}, nil).orientation == :landscape
  end

  test "on a portrait screen, standing on one side needs no rotation" do
    rotations =
      for orientation <- [:portrait_x_pos, :landscape, :portrait_x_neg, :landscape_inverted] do
        params = %{default: :landscape, reading: orientation, native_portrait?: true}
        exposed = params |> Orientation.init(%{}) |> Orientation.expose(%{}, nil)
        {exposed.rotation, exposed.portrait?}
      end

    assert rotations == [{180, true}, {270, false}, {0, true}, {90, false}]
  end

  test "the UI is as wide as it's read, on either kind of screen" do
    assert PictureRail.View.ui_size({800, 1280}, %{rotation: 0}) == {800, 1280}
    assert PictureRail.View.ui_size({800, 1280}, %{rotation: 90}) == {1280, 800}
    assert PictureRail.View.ui_size({1920, 1080}, %{rotation: 270}) == {1080, 1920}
    assert PictureRail.View.ui_size({1920, 1080}, nil) == {1920, 1080}
  end
end
