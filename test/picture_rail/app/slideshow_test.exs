defmodule PictureRail.App.SlideshowTest do
  use ExUnit.Case, async: true

  alias PictureRail.App.Slideshow

  @deps %{
    settings: %{settings: %{slideshow: %{interval_ms: 50, fade_ms: 10}}},
    panel: %{visible?: false}
  }

  defp entry(n, w \\ 4, h \\ 3),
    do: %{id: "p#{n}", width: w, height: h, path: "/cache/p#{n}.jpg", clip: nil}

  # A callback that hands out the given photos in turn, then :none.
  defp photos(entries) do
    {:ok, agent} = Agent.start_link(fn -> entries end)

    %{
      next_photo: fn _screen ->
        Agent.get_and_update(agent, fn
          [e | rest] -> {{:ok, e}, rest}
          [] -> {:none, []}
        end)
      end
    }
  end

  defp init do
    state = Slideshow.init(nil, @deps)
    assert_receive :tick
    state
  end

  test "each tick shows the next photo and keeps the last one for the fade" do
    callbacks = photos([entry(1), entry(2, 3, 4)])

    state = Slideshow.tick(init(), @deps, callbacks)

    assert %{current: %{id: "p1", portrait?: false}, previous: nil, index: 1, fade_ms: 10} =
             Slideshow.expose(state, @deps, nil)

    state = Slideshow.tick(state, @deps, callbacks)

    assert %{current: %{id: "p2", portrait?: true}, previous: %{id: "p1"}, index: 2} =
             Slideshow.expose(state, @deps, nil)

    assert_receive {:clear_previous, 2}, 1_000
  end

  test "nothing advances while the panel is up" do
    callbacks = photos([entry(1), entry(2)])
    state = Slideshow.tick(init(), @deps, callbacks)
    panel_up = %{@deps | panel: %{visible?: true}}

    state = Slideshow.tick(state, panel_up, callbacks)
    assert Slideshow.expose(state, panel_up, nil).current.id == "p1"

    state = Slideshow.tick(state, @deps, callbacks)
    assert Slideshow.expose(state, @deps, nil).current.id == "p2"
  end

  test "rescheduling drops a tick its old timer already delivered" do
    callbacks = photos([entry(1), entry(2), entry(3)])
    state = Slideshow.tick(init(), @deps, callbacks)

    # let the timer fire, so its :tick is waiting in the mailbox
    wait_until(fn -> Process.read_timer(state.timer) == false end)
    {:messages, waiting} = Process.info(self(), :messages)
    assert :tick in waiting

    # rescheduling now (a tick handled out of turn) must not leave that
    # one behind, or the slideshow would advance twice
    state = Slideshow.tick(state, @deps, callbacks)
    refute_received :tick
    assert Slideshow.expose(state, @deps, nil).current.id == "p2"

    # the replacement timer still ticks, once
    assert_receive :tick, 1_000
    refute_receive :tick, 100
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out waiting")
      true -> wait_again(fun, tries)
    end
  end

  defp wait_again(fun, tries) do
    Process.sleep(5)
    wait_until(fun, tries - 1)
  end

  test "with nothing to show yet it looks again soon; the same photo isn't re-shown" do
    # soon: the empty retry (2 s), not the (here, minute-long) slide interval
    slow = put_in(@deps.settings.settings.slideshow.interval_ms, 60_000)
    empty = Slideshow.tick(init(), slow, photos([]))
    assert Process.read_timer(empty.timer) in 1_000..2_000

    state = Slideshow.tick(init(), @deps, photos([]))
    assert %{current: nil, index: 0} = Slideshow.expose(state, @deps, nil)

    state = Slideshow.tick(state, @deps, photos([entry(1)]))
    state = Slideshow.tick(state, @deps, photos([entry(1)]))
    assert %{current: %{id: "p1"}, previous: nil, index: 1} = Slideshow.expose(state, @deps, nil)
  end

  describe "cutting photos off" do
    defp with_slideshow(settings),
      do: update_in(@deps.settings.settings.slideshow, &Map.merge(&1, settings))

    # What a photo was looked at for, when it's shown with these settings.
    defp looked_for(settings) do
      test = self()

      look = fn photo, wanted ->
        send(test, {:look, photo.id, wanted})
        Map.new(wanted, &{&1, :found})
      end

      deps = with_slideshow(settings)
      state = Slideshow.tick(init(), deps, Map.put(photos([entry(1)]), :look, look))
      %{current: photo, mode: mode} = Slideshow.expose(state, deps, nil)
      {mode, photo |> Map.take([:focus, :backdrop]) |> Map.keys() |> Enum.sort()}
    end

    test "whole photos aren't looked at" do
      assert looked_for(%{}) == {:whole, []}
      assert looked_for(%{smart_crop: true}) == {:whole, []}
      refute_received {:look, _, _}
    end

    test "zoomed ones are looked at for their focus, with smart_crop" do
      assert looked_for(%{zoom: true, smart_crop: true}) == {:zoom, [:focus]}
      assert_received {:look, "p1", [:focus]}
      assert looked_for(%{zoom: true, smart_crop: false}) == {:zoom, []}
      refute_received {:look, _, _}
    end

    test "blurred edges need a backdrop too; zoom goes before them" do
      assert looked_for(%{blur: true, smart_crop: true}) == {:blur, [:backdrop, :focus]}
      assert looked_for(%{blur: true, smart_crop: false}) == {:blur, [:backdrop]}
      assert looked_for(%{blur: true, zoom: true, smart_crop: true}) == {:zoom, [:focus]}
    end

    test "a photo that's still on screen isn't looked at again" do
      deps = with_slideshow(%{zoom: true, smart_crop: true})
      test = self()

      look = fn _photo, _wanted ->
        send(test, :look)
        %{}
      end

      callbacks = Map.put(photos([entry(1), entry(1)]), :look, look)

      init() |> Slideshow.tick(deps, callbacks) |> Slideshow.tick(deps, callbacks)
      assert_received :look
      refute_received :look
    end
  end

  # -- Only photos that fit --

  @fitting put_in(@deps, [:settings, :settings, :slideshow, :fitting_only], true)

  defp turned(portrait?), do: Map.put(@fitting, :orientation, %{portrait?: portrait?})

  # Tells the test which screen it was asked for, and hands out `entry`.
  defp asked(entry, size \\ {800, 1280}) do
    test = self()

    %{
      next_photo: fn screen ->
        send(test, {:asked, screen})
        entry
      end,
      screen_size: fn -> size end
    }
  end

  test "asks for photos that fit the screen as it's turned, when set to" do
    callbacks = asked({:ok, entry(1)})

    Slideshow.tick(init(), turned(false), callbacks)
    assert_received {:asked, {1280, 800}}
    Slideshow.tick(init(), turned(true), callbacks)
    assert_received {:asked, {800, 1280}}

    # a window that hasn't been drawn yet
    Slideshow.tick(init(), turned(true), asked({:ok, entry(1)}, nil))
    assert_received {:asked, {1080, 1920}}

    any = Map.put(@deps, :orientation, %{portrait?: true})
    Slideshow.tick(init(), any, callbacks)
    assert_received {:asked, nil}
  end

  test "turning the frame, or the setting on, looks for a photo at once" do
    landscape = turned(false)
    state = Slideshow.init(nil, landscape)
    assert_receive :tick

    state = Slideshow.deps_changed(state, landscape, nil)
    refute_received :tick
    state = Slideshow.deps_changed(state, turned(true), nil)
    assert_received :tick

    # any photo will do: the one on screen can stay
    state = Slideshow.deps_changed(state, Map.put(@deps, :orientation, %{portrait?: true}), nil)
    refute_received :tick
    state = Slideshow.deps_changed(state, Map.put(@deps, :orientation, %{portrait?: false}), nil)
    refute_received :tick
    Slideshow.deps_changed(state, landscape, nil)
    assert_received :tick
  end

  test "a photo kept for want of one that fits is replaced soon" do
    slow = put_in(turned(true), [:settings, :settings, :slideshow, :interval_ms], 3_600_000)
    landscape = asked({:ok, entry(1)})

    # the only photo there is: shown for the interval
    state = Slideshow.tick(init(), slow, landscape)
    assert Process.read_timer(state.timer) > 3_000_000
    # still the same one: a fitting one may be on its way
    state = Slideshow.tick(state, slow, landscape)
    assert Process.read_timer(state.timer) <= 2_000

    state = Slideshow.tick(state, slow, asked({:ok, entry(2, 3, 4)}))
    assert state.current.id == "p2"
    assert Process.read_timer(state.timer) > 3_000_000
  end
end
