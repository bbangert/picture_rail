defmodule PictureRail.App.SlideshowTest do
  use ExUnit.Case, async: true

  alias PictureRail.App.Slideshow

  @deps %{
    settings: %{settings: %{slideshow: %{interval_ms: 50, fade_ms: 10}}},
    panel: %{visible?: false}
  }

  defp entry(n, w \\ 4, h \\ 3),
    do: %{id: "p#{n}", width: w, height: h, path: "/cache/p#{n}.jpg", clip: nil}

  # Callbacks that hand out the given photos in turn, then :none. They're
  # ready at once, unless a test sets `lead_ms`.
  defp photos(entries) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> entries end)

    %{
      lead_ms: 0,
      exists?: fn _path -> true end,
      run: &Task.Supervisor.async_nolink(PictureRail.TaskSup, &1),
      discard: &send(test, {:discard, &1}),
      screen_size: fn -> {800, 1280} end,
      next_photo: fn _screen, _showing ->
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

  # A tick, and the one after the photo it's waiting for was looked at.
  defp tick(state, deps, callbacks) do
    state = Slideshow.tick(state, deps, callbacks)

    if state.next && state.next.looking do
      state = looked(state, deps, callbacks)
      if state.next.ready_at <= now(), do: Slideshow.tick(state, deps, callbacks), else: state
    else
      state
    end
  end

  defp looked(%{next: %{looking: %Task{ref: ref}}} = state, deps, callbacks) do
    assert_receive {^ref, _found} = message, 1_000
    Slideshow.handle_info(message, state, deps, callbacks)
  end

  defp now, do: System.monotonic_time(:millisecond)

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

  describe "getting the next photo ready" do
    defp slow(callbacks), do: Map.put(callbacks, :lead_ms, 60_000)
    defp ready(state), do: put_in(state.next.ready_at, System.monotonic_time(:millisecond))

    test "happens while the one before it is on screen, once that has faded in" do
      test = self()

      look = fn photo, _parts ->
        send(test, {:look, photo.id})
        %{focus: photo.id}
      end

      deps = put_in(@deps.settings.settings.slideshow[:zoom], true)
      callbacks = Map.put(photos([entry(1), entry(2), entry(3)]), :look, look)

      state = tick(init(), deps, callbacks)
      assert %{current: %{id: "p1"}, next: nil} = Slideshow.expose(state, deps, nil)
      assert_received {:look, "p1"}
      refute_received {:look, _}

      assert_receive {:clear_previous, 1} = faded, 1_000
      state = Slideshow.handle_info(faded, state, deps, slow(callbacks))
      assert %{current: %{id: "p1"}, next: nil} = Slideshow.expose(state, deps, nil)
      state = looked(state, deps, slow(callbacks))
      assert_received {:look, "p2"}

      assert %{current: %{id: "p1"}, next: %{id: "p2", focus: "p2"}, previous: nil} =
               Slideshow.expose(state, deps, nil)

      state = Slideshow.tick(ready(state), deps, slow(callbacks))

      assert %{current: %{id: "p2", focus: "p2"}, next: nil, previous: %{id: "p1"}} =
               Slideshow.expose(state, deps, nil)

      # it was all done before
      refute_received {:look, _}
    end

    test "keeps the photo on screen until the next one has had its time" do
      callbacks = photos([entry(1), entry(2)])
      state = Slideshow.tick(init(), @deps, callbacks)
      state = Slideshow.tick(state, @deps, slow(callbacks))

      assert %{current: %{id: "p1"}, next: %{id: "p2"}} = Slideshow.expose(state, @deps, nil)
      # looks again when it's ready, not after the (50 ms) interval
      assert Process.read_timer(state.timer) > 50_000
    end

    test "starts over when the panel, under which nothing is drawn, hides" do
      callbacks = photos([entry(1), entry(2)])
      state = Slideshow.tick(init(), @deps, callbacks)
      state = ready(Slideshow.tick(state, @deps, slow(callbacks)))

      state = Slideshow.deps_changed(state, %{@deps | panel: %{visible?: true}}, nil)
      state = Slideshow.deps_changed(state, @deps, nil)
      assert Slideshow.tick(state, @deps, callbacks).current.id == "p1"
    end

    test "is done again for a changed setting, with the same photo" do
      test = self()

      look = fn _photo, parts ->
        for part <- parts, is_atom(part), into: %{}, do: {part, send(test, part)}
      end

      callbacks = Map.put(photos([entry(1), entry(2)]), :look, look)
      state = Slideshow.tick(init(), @deps, callbacks)
      state = Slideshow.tick(state, @deps, slow(callbacks))
      assert state.next.photo.id == "p2"
      refute_received :backdrop

      blur = put_in(@deps.settings.settings.slideshow[:blur], true)
      state = tick(ready(state), blur, slow(callbacks))
      assert_received :backdrop

      assert %{current: %{id: "p1"}, next: %{id: "p2", backdrop: :backdrop}} =
               Slideshow.expose(state, blur, nil)
    end
  end

  describe "a photo that's still being looked at" do
    setup do
      deps = put_in(@deps.settings.settings.slideshow[:zoom], true)
      callbacks = Map.put(photos([entry(1), entry(2)]), :look, fn _, _ -> %{focus: :found} end)
      state = tick(init(), deps, callbacks)
      %{deps: deps, callbacks: callbacks, state: Slideshow.tick(state, deps, callbacks)}
    end

    test "waits, and is shown as soon as it's ready", context do
      %{deps: deps, callbacks: callbacks, state: state} = context
      assert %{current: %{id: "p1"}, next: nil} = Slideshow.expose(state, deps, nil)
      assert Process.read_timer(state.timer) > 10_000

      state = looked(state, deps, callbacks)
      assert_receive :tick, 1_000
      state = Slideshow.tick(state, deps, callbacks)
      assert %{id: "p2", focus: :found} = Slideshow.expose(state, deps, nil).current
    end

    test "is made ready without it when that takes too long, or crashes", context do
      %{deps: deps, callbacks: callbacks, state: state} = context
      stuck = Map.put(callbacks, :look, fn _, _ -> Process.sleep(:infinity) end)
      state = Slideshow.tick(%{state | next: nil}, deps, %{stuck | next_photo: one(3)})
      pid = state.next.looking.pid
      monitor = Process.monitor(pid)

      state = Slideshow.tick(ready(state), deps, slow(stuck))
      assert_receive {:DOWN, ^monitor, _, _, :killed}
      # first it's exposed, for the renderer to load
      assert %{current: %{id: "p1"}, next: %{id: "p3"} = next} =
               Slideshow.expose(state, deps, nil)

      refute Map.has_key?(next, :focus)
      assert Slideshow.tick(ready(state), deps, callbacks).current.id == "p3"

      crash = %{callbacks | next_photo: one(4), look: fn _, _ -> exit(:shutdown) end}
      state = Slideshow.tick(%{state | next: nil}, deps, crash)
      ref = state.next.looking.ref
      assert_receive {:DOWN, ^ref, _, _, _} = down
      state = Slideshow.handle_info(down, state, deps, slow(crash))
      assert %{next: %{id: "p4"}} = Slideshow.expose(state, deps, nil)
    end

    test "is dropped with its look when the photo source changes", context do
      %{deps: deps, callbacks: callbacks, state: state} = context
      stuck = %{callbacks | next_photo: one(3), look: fn _, _ -> Process.sleep(:infinity) end}
      state = Slideshow.tick(%{state | next: nil}, deps, stuck)
      monitor = Process.monitor(state.next.looking.pid)

      other = put_in(deps.settings.settings[:photo_sources], %{"uploads" => %{"enabled" => true}})
      state = Slideshow.tick(state, other, %{stuck | next_photo: fn _, _ -> :none end})
      assert_receive {:DOWN, ^monitor, _, _, :killed}
      assert %{current: %{id: "p1"}, next: nil} = Slideshow.expose(state, other, nil)
    end

    defp one(n), do: fn _screen, _showing -> {:ok, entry(n)} end
  end

  test "the source hears what's on screen, and backdrops go with their photos" do
    deps = put_in(@deps.settings.settings.slideshow[:blur], true)
    deps = put_in(deps.settings.settings.slideshow[:smart_crop], false)
    look = fn photo, [:backdrop] -> %{backdrop: "/b/#{photo.id}"} end
    callbacks = Map.put(asked({:ok, entry(1)}), :look, look)
    state = tick(init(), deps, callbacks)
    assert_received {:showing, []}

    state = tick(state, deps, Map.put(asked({:ok, entry(2)}), :look, look))
    assert_received {:showing, ["/cache/p1.jpg"]}
    refute_received {:discard, _}

    waiting = Map.merge(asked({:ok, entry(3)}), %{look: look, lead_ms: 60_000})
    state = Slideshow.tick(state, deps, waiting)
    assert_received {:showing, ["/cache/p2.jpg", "/cache/p1.jpg"]}
    state = looked(state, deps, waiting)

    # faded out, but it can be gone back to
    state = Slideshow.handle_info({:clear_previous, 2}, state, deps, waiting)
    refute_received {:discard, _}

    # removed before it was shown
    gone = %{asked(:none) | exists?: fn _ -> false end}
    state = Slideshow.tick(state, deps, gone)
    assert_received {:discard, "/b/p3"}
    refute_received {:discard, _}
    assert state.current.backdrop == "/b/p2"
  end

  # -- Taps on the photos --

  # A minute between photos: a timer set for the interval is told from one
  # set for less.
  @slow put_in(@deps.settings.settings.slideshow.interval_ms, 60_000)

  @blur @deps
        |> put_in([:settings, :settings, :slideshow, :blur], true)
        |> put_in([:settings, :settings, :slideshow, :smart_crop], false)

  defp entries(numbers), do: Enum.map(numbers, &entry/1)

  # As many ticks, each of which shows a photo.
  defp show(state, count, deps, callbacks),
    do: Enum.reduce(1..count, state, fn _, state -> tick(state, deps, callbacks) end)

  # Has the test told which files the source was asked to keep.
  defp telling(callbacks) do
    test = self()

    Map.update!(callbacks, :next_photo, fn next ->
      fn screen, showing ->
        send(test, {:showing, showing})
        next.(screen, showing)
      end
    end)
  end

  defp with_backdrops(callbacks),
    do: Map.put(callbacks, :look, fn photo, [:backdrop] -> %{backdrop: "/b/#{photo.id}"} end)

  defp faded(state, index, deps, callbacks),
    do: Slideshow.handle_info({:clear_previous, index}, state, deps, callbacks)

  defp paths(state), do: Enum.map(state.timeline, & &1.photo.path)

  # The timer that ran before was stopped, and a new one runs for the
  # (minute-long) interval.
  defp assert_interval_restarted(before, state) do
    assert state.timer != before.timer
    if before.timer, do: assert(Process.read_timer(before.timer) == false)
    left = Process.read_timer(state.timer)
    assert is_integer(left) and left > 50_000
  end

  describe "going back" do
    test "shows the photo before, one more each time, and no further than three" do
      callbacks = Map.put(photos(entries(1..5)), :mark_ms, 10)
      state = show(init(), 5, @slow, callbacks)

      assert %{current: %{id: "p5"}, index: 5, mark: nil} = Slideshow.expose(state, @slow, nil)

      before = state
      state = Slideshow.back(nil, state, @slow, callbacks)

      assert %{current: %{id: "p4"}, previous: %{id: "p5"}, index: 6, mark: nil} =
               Slideshow.expose(state, @slow, nil)

      assert_receive {:clear_previous, 6}, 1_000
      # it stays for a full interval
      assert_interval_restarted(before, state)

      state = Slideshow.back(nil, state, @slow, callbacks)

      assert %{current: %{id: "p3"}, previous: %{id: "p4"}, index: 7} =
               Slideshow.expose(state, @slow, nil)

      state = Slideshow.back(nil, state, @slow, callbacks)
      assert %{current: %{id: "p2"}, index: 8, mark: nil} = Slideshow.expose(state, @slow, nil)

      # p1 is more than three back
      state = Slideshow.back(nil, state, @slow, callbacks)

      assert %{current: %{id: "p2"}, previous: %{id: "p3"}, index: 8, mark: :no_older} =
               Slideshow.expose(state, @slow, nil)

      # another tap: the first mark's timer doesn't take the second with it
      first = state.mark_token
      state = Slideshow.back(nil, state, @slow, callbacks)
      assert state.mark_token != first
      assert_receive {:clear_mark, ^first} = stale, 1_000
      state = Slideshow.handle_info(stale, state, @slow, callbacks)
      assert Slideshow.expose(state, @slow, nil).mark == :no_older

      assert_receive {:clear_mark, token} = clear, 1_000
      assert token == state.mark_token
      state = Slideshow.handle_info(clear, state, @slow, callbacks)
      assert Slideshow.expose(state, @slow, nil).mark == nil
    end

    test "from the first photo, and with none, there's nothing older" do
      callbacks = photos(entries(1..1))

      state = Slideshow.back(nil, init(), @deps, callbacks)
      assert %{current: nil, index: 0, mark: :no_older} = Slideshow.expose(state, @deps, nil)

      state = tick(state, @deps, callbacks)
      assert %{current: %{id: "p1"}, mark: nil} = Slideshow.expose(state, @deps, nil)

      state = Slideshow.back(nil, state, @deps, callbacks)

      assert %{current: %{id: "p1"}, index: 1, mark: :no_older} =
               Slideshow.expose(state, @deps, nil)
    end

    test "new photos carry on after it, and the ones passed can be gone back to" do
      callbacks = photos(entries(1..5))
      state = show(init(), 4, @deps, callbacks)

      state = Slideshow.back(nil, state, @deps, callbacks)
      state = Slideshow.back(nil, state, @deps, callbacks)
      assert state.current.id == "p2"

      # not p3, which it went back over
      state = tick(state, @deps, callbacks)

      assert %{current: %{id: "p5"}, previous: %{id: "p2"}, index: 7} =
               Slideshow.expose(state, @deps, nil)

      state = Slideshow.back(nil, state, @deps, callbacks)
      assert state.current.id == "p4"
    end

    test "the photo made ready stays, and waits for the interval" do
      waiting = Map.put(photos(entries(1..3)), :lead_ms, 60_000)
      state = show(init(), 2, @slow, photos(entries(1..2)))
      state = Slideshow.skip(nil, state, @slow, %{waiting | next_photo: one(3)})
      assert state.next.due?

      before = state
      state = Slideshow.back(nil, state, @slow, waiting)

      assert %{current: %{id: "p1"}, next: %{id: "p3"}, mark: nil} =
               Slideshow.expose(state, @slow, nil)

      refute state.next.due?
      assert_interval_restarted(before, state)
    end

    test "a photo whose file is gone is passed over" do
      callbacks = with_backdrops(photos(entries(1..3)))
      state = show(init(), 3, @blur, callbacks)

      removed = %{callbacks | exists?: &(&1 != entry(2).path)}
      state = Slideshow.back(nil, state, @blur, removed)
      assert %{current: %{id: "p1"}, index: 4} = Slideshow.expose(state, @blur, nil)
      assert_received {:discard, "/b/p2"}
      refute_received {:discard, _}

      state = Slideshow.back(nil, state, @blur, removed)

      assert %{current: %{id: "p1"}, index: 4, mark: :no_older} =
               Slideshow.expose(state, @blur, nil)
    end

    test "to a photo that was made ready to follow: another follows instead" do
      # a small album: p1 comes round while p2 is on screen
      callbacks = photos(entries([1, 2, 1, 3]))
      state = show(init(), 2, @deps, callbacks)
      state = faded(state, 2, @deps, Map.put(callbacks, :lead_ms, 60_000))
      assert state.next.photo.id == "p1"

      state = Slideshow.back(nil, state, @deps, callbacks)
      assert %{current: %{id: "p1"}, index: 3} = Slideshow.expose(state, @deps, nil)

      state = tick(state, @deps, callbacks)
      assert %{current: %{id: "p3"}, index: 4} = Slideshow.expose(state, @deps, nil)
    end
  end

  describe "the photos kept to go back to" do
    test "are the last three and the one on screen, and their files stay" do
      callbacks = telling(photos(entries(1..7)))

      state =
        Enum.reduce(1..6, init(), fn n, state ->
          state = tick(state, @deps, callbacks)
          assert length(state.timeline) == min(n, 4)
          state
        end)

      assert paths(state) == Enum.map(3..6, &entry(&1).path)

      for _ <- 1..6, do: assert_received({:showing, _})
      tick(state, @deps, callbacks)
      # newest first; the one fading out (p5) is one of them
      assert_received {:showing, showing}
      assert showing == Enum.map(6..3//-1, &entry(&1).path)
    end

    test "include the one fading out when that has left them" do
      callbacks = telling(photos(entries(1..6)))
      state = show(init(), 4, @deps, callbacks)

      state =
        Enum.reduce(1..3, state, fn _, state -> Slideshow.back(nil, state, @deps, callbacks) end)

      assert state.current.id == "p1"

      # p5 takes p1's place among them while p1 fades out
      state = tick(state, @deps, callbacks)
      assert paths(state) == Enum.map(2..5, &entry(&1).path)

      for _ <- 1..5, do: assert_received({:showing, _})
      tick(state, @deps, callbacks)
      assert_received {:showing, showing}
      assert showing == Enum.map([5, 4, 3, 2, 1], &entry(&1).path)
    end

    test "list a photo that comes round again once, at the end" do
      callbacks = photos(entries([1, 2, 3, 1]))
      state = show(init(), 4, @deps, callbacks)

      assert paths(state) == Enum.map([2, 3, 1], &entry(&1).path)
      assert %{current: %{id: "p1"}, previous: %{id: "p3"}} = Slideshow.expose(state, @deps, nil)

      state = Slideshow.back(nil, state, @deps, callbacks)
      state = Slideshow.back(nil, state, @deps, callbacks)
      assert state.current.id == "p2"
      assert Slideshow.back(nil, state, @deps, callbacks).mark == :no_older
    end

    test "keep their backdrops until they leave, not until they've faded out" do
      callbacks = with_backdrops(photos(entries(1..5)))

      state =
        Enum.reduce(1..4, init(), fn n, state ->
          state |> tick(@blur, callbacks) |> faded(n, @blur, %{callbacks | next_photo: none()})
        end)

      refute_received {:discard, _}

      # p5 is the fifth
      state = tick(state, @blur, callbacks)
      assert_received {:discard, "/b/p1"}
      refute_received {:discard, _}
      assert state.previous.backdrop == "/b/p4"
    end

    test "keep the backdrop of one that leaves while it fades out" do
      callbacks = with_backdrops(photos(entries(1..5)))
      state = show(init(), 4, @blur, callbacks)

      state =
        Enum.reduce(1..3, state, fn _, state -> Slideshow.back(nil, state, @blur, callbacks) end)

      state = tick(state, @blur, callbacks)
      assert %{current: %{id: "p5"}, previous: %{id: "p1"}} = Slideshow.expose(state, @blur, nil)
      refute_received {:discard, _}

      faded(state, state.index, @blur, %{callbacks | next_photo: none()})
      assert_received {:discard, "/b/p1"}
      refute_received {:discard, _}
    end

    test "let go of the old backdrop of a photo that comes round again" do
      test = self()

      look = fn photo, [:backdrop] ->
        path = "/b/#{photo.id}/#{System.unique_integer([:positive])}"
        send(test, {:backdrop, photo.id, path})
        %{backdrop: path}
      end

      callbacks = Map.put(photos(entries([1, 2, 1])), :look, look)
      state = show(init(), 2, @blur, callbacks)
      assert_received {:backdrop, "p1", first}
      refute_received {:discard, _}

      state = tick(state, @blur, callbacks)
      assert_received {:backdrop, "p1", second}
      assert state.current.backdrop == second
      assert_received {:discard, ^first}
      refute_received {:discard, _}
    end

    test "are forgotten when the photo sources change, but for the one on screen" do
      callbacks = telling(with_backdrops(photos(entries(1..4))))
      state = show(init(), 3, @blur, callbacks)
      state = Slideshow.back(nil, state, @blur, callbacks)
      assert state.current.id == "p2"

      # nothing else about the settings does that
      state =
        Slideshow.deps_changed(state, put_in(@blur.settings.settings.slideshow.fade_ms, 20), nil)

      assert length(state.timeline) == 3

      other =
        put_in(@blur.settings.settings[:photo_sources], %{"uploads" => %{"enabled" => true}})

      state = Slideshow.deps_changed(state, other, nil)
      assert paths(state) == [entry(2).path]
      assert %{current: %{id: "p2"}} = Slideshow.expose(state, other, nil)

      # p3 is still fading out
      assert_receive {:forgotten, _photos} = forgotten
      state = Slideshow.handle_info(forgotten, state, other, callbacks)
      assert_received {:discard, "/b/p1"}
      refute_received {:discard, _}

      for _ <- 1..3, do: assert_received({:showing, _})
      state = faded(state, state.index, other, callbacks)
      assert_received {:discard, "/b/p3"}
      assert_received {:showing, showing}
      assert showing == [entry(2).path]

      state = Slideshow.back(nil, state, other, callbacks)
      assert %{current: %{id: "p2"}, mark: :no_older} = Slideshow.expose(state, other, nil)
    end

    defp none, do: fn _screen, _showing -> :none end
  end

  describe "skipping to the next photo" do
    test "shows one that's ready at once, for a full interval" do
      callbacks = photos(entries(1..2))
      state = tick(init(), @slow, callbacks)

      before = state
      state = Slideshow.skip(nil, state, @slow, callbacks)

      assert %{current: %{id: "p2"}, previous: %{id: "p1"}, index: 2, mark: nil} =
               Slideshow.expose(state, @slow, nil)

      assert_interval_restarted(before, state)
      # the mark that wasn't needed has no timer left to clear another
      assert state.mark_token == nil
    end

    test "shows one the renderer hasn't had its time with the moment it has" do
      callbacks = Map.put(photos(entries(1..2)), :lead_ms, 50)
      state = Slideshow.tick(init(), @slow, callbacks)
      assert_receive :tick, 1_000
      state = Slideshow.tick(state, @slow, callbacks)
      assert state.current.id == "p1"

      state = Slideshow.skip(nil, state, @slow, callbacks)

      assert %{current: %{id: "p1"}, next: %{id: "p2"}, mark: :coming} =
               Slideshow.expose(state, @slow, nil)

      assert Process.read_timer(state.timer) <= 50

      assert_receive :tick, 1_000
      state = Slideshow.tick(state, @slow, callbacks)
      assert %{current: %{id: "p2"}, index: 2, mark: nil} = Slideshow.expose(state, @slow, nil)
    end

    test "shows one that's being looked at when that's done" do
      callbacks = with_backdrops(photos(entries(1..2)))
      state = tick(init(), @blur, callbacks)

      state = Slideshow.skip(nil, state, @blur, callbacks)

      assert %{current: %{id: "p1"}, next: nil, mark: :coming} =
               Slideshow.expose(state, @blur, nil)

      state = looked(state, @blur, callbacks)
      assert_receive :tick, 1_000
      state = Slideshow.tick(state, @blur, callbacks)

      assert %{current: %{id: "p2", backdrop: "/b/p2"}, mark: nil} =
               Slideshow.expose(state, @blur, nil)
    end

    test "keeps its mark while the photo's look takes longer than it waits for none" do
      callbacks = Map.put(with_backdrops(photos(entries(1..2))), :skip_wait_ms, 10)
      state = tick(init(), @blur, callbacks)

      state = Slideshow.skip(nil, state, @blur, callbacks)
      assert state.next.looking
      first = state.mark_token

      assert_receive {:clear_mark, ^first} = time_up, 1_000
      state = Slideshow.handle_info(time_up, state, @blur, callbacks)
      assert %{current: %{id: "p1"}, mark: :coming} = Slideshow.expose(state, @blur, nil)
      # it's asked again later, not kept for good
      assert state.mark_token != first
      assert_receive {:clear_mark, second}, 1_000
      assert second == state.mark_token

      state = looked(state, @blur, callbacks)
      assert_receive :tick, 1_000
      state = Slideshow.tick(state, @blur, callbacks)
      assert %{current: %{id: "p2"}, mark: nil} = Slideshow.expose(state, @blur, nil)
    end

    test "with none to be had, looks often and shows the first that comes" do
      state = tick(init(), @slow, photos(entries(1..1)))

      state = Slideshow.skip(nil, state, @slow, photos([]))
      assert %{current: %{id: "p1"}, mark: :coming} = Slideshow.expose(state, @slow, nil)
      assert Process.read_timer(state.timer) in 1_000..2_000

      state = Slideshow.tick(state, @slow, photos([]))
      assert Slideshow.expose(state, @slow, nil).mark == :coming
      assert Process.read_timer(state.timer) in 1_000..2_000

      before = state
      state = Slideshow.tick(state, @slow, photos(entries(2..2)))
      assert %{current: %{id: "p2"}, mark: nil} = Slideshow.expose(state, @slow, nil)
      assert_interval_restarted(before, state)
    end

    test "gives up after a while, and the interval carries on" do
      state = tick(init(), @slow, photos(entries(1..1)))
      empty = Map.put(photos([]), :skip_wait_ms, 10)

      state = Slideshow.skip(nil, state, @slow, empty)
      assert Slideshow.expose(state, @slow, nil).mark == :coming

      assert_receive {:clear_mark, _token} = clear, 1_000
      state = Slideshow.handle_info(clear, state, @slow, empty)
      assert %{current: %{id: "p1"}, mark: nil} = Slideshow.expose(state, @slow, nil)

      before = state
      state = Slideshow.tick(state, @slow, empty)
      assert_interval_restarted(before, state)
    end

    test "after going back, shows a new photo and not the one that was passed" do
      callbacks = photos(entries(1..3))
      state = show(init(), 2, @deps, callbacks)
      state = Slideshow.back(nil, state, @deps, callbacks)
      assert state.current.id == "p1"

      state = Slideshow.skip(nil, state, @deps, callbacks)
      assert %{current: %{id: "p3"}, previous: %{id: "p1"}} = Slideshow.expose(state, @deps, nil)
    end

    test "works under the panel's rule too: a tick wouldn't have shown it" do
      callbacks = photos(entries(1..2))
      state = tick(init(), @deps, callbacks)
      panel_up = %{@deps | panel: %{visible?: true}}

      assert Slideshow.tick(state, panel_up, callbacks).current.id == "p1"
      assert Slideshow.skip(nil, state, panel_up, callbacks).current.id == "p2"
    end
  end

  describe "holding a photo" do
    @landscape Map.put(@slow, :orientation, %{portrait?: false})

    test "keeps it on screen through the ticks, with the next one made ready" do
      callbacks = Map.put(photos(entries(2..2)), :lead_ms, 60_000)
      state = Slideshow.tick(init(), @landscape, photos(entries(1..1)))
      assert %{held?: false, mark: nil} = Slideshow.expose(state, @landscape, nil)

      state = Slideshow.hold(nil, state, @landscape)
      assert %{held?: true, mark: :paused} = Slideshow.expose(state, @landscape, nil)

      state = Slideshow.tick(state, @landscape, callbacks)
      before = state
      state = Slideshow.tick(ready(state), @landscape, callbacks)

      assert %{current: %{id: "p1"}, next: %{id: "p2"}, index: 1, held?: true, mark: :paused} =
               Slideshow.expose(state, @landscape, nil)

      assert_interval_restarted(before, state)
    end

    test "ends with a release, a full interval before the next photo" do
      callbacks = photos(entries(1..2))
      state = Slideshow.tick(init(), @landscape, callbacks)
      state = Slideshow.hold(nil, state, @landscape)
      state = Slideshow.tick(state, @landscape, callbacks)

      before = state
      state = Slideshow.release(nil, state, @landscape)

      assert %{current: %{id: "p1"}, held?: false, mark: nil} =
               Slideshow.expose(state, @landscape, nil)

      assert_interval_restarted(before, state)
      assert Slideshow.tick(state, @landscape, callbacks).current.id == "p2"
    end

    test "a release without a hold leaves the interval as it is" do
      state = Slideshow.tick(init(), @landscape, photos(entries(1..1)))
      assert Slideshow.release(nil, state, @landscape) == state
    end

    test "going back and skipping wait for the release" do
      callbacks = photos(entries(1..3))
      state = show(init(), 2, @landscape, callbacks)
      state = Slideshow.hold(nil, state, @landscape)

      assert Slideshow.back(nil, state, @landscape, callbacks) == state
      assert Slideshow.skip(nil, state, @landscape, callbacks) == state
    end

    test "takes its turn from a photo that a skip is waiting for" do
      waiting = Map.put(photos(entries(2..2)), :lead_ms, 60_000)
      state = Slideshow.tick(init(), @landscape, photos(entries(1..1)))
      state = Slideshow.skip(nil, state, @landscape, waiting)
      assert %{mark: :coming} = Slideshow.expose(state, @landscape, nil)
      assert state.next.due?

      state = Slideshow.hold(nil, state, @landscape)
      assert %{mark: :paused, next: %{id: "p2"}} = Slideshow.expose(state, @landscape, nil)
      refute state.next.due?

      # the skip's mark doesn't come back with the release
      state = Slideshow.release(nil, state, @landscape)
      assert Slideshow.expose(state, @landscape, nil).mark == nil
    end

    test "lasts while the panel is up" do
      callbacks = photos(entries(1..2))
      state = Slideshow.tick(init(), @landscape, callbacks)
      state = Slideshow.hold(nil, state, @landscape)

      panel_up = %{@landscape | panel: %{visible?: true}}
      state = Slideshow.deps_changed(state, panel_up, nil)
      state = Slideshow.tick(state, panel_up, callbacks)
      state = Slideshow.deps_changed(state, @landscape, nil)

      assert %{current: %{id: "p1"}, held?: true} = Slideshow.expose(state, @landscape, nil)
    end

    test "ends when the frame is turned to portrait, with a full interval" do
      portrait = Map.put(@slow, :orientation, %{portrait?: true})
      state = Slideshow.tick(init(), @landscape, photos(entries(1..1)))
      state = Slideshow.hold(nil, state, @landscape)

      before = state
      state = Slideshow.deps_changed(state, portrait, nil)

      assert %{current: %{id: "p1"}, held?: false, mark: nil} =
               Slideshow.expose(state, portrait, nil)

      assert_interval_restarted(before, state)
    end

    test "isn't begun in portrait, or with no photo on screen" do
      portrait = Map.put(@slow, :orientation, %{portrait?: true})
      state = Slideshow.tick(init(), portrait, photos(entries(1..1)))
      refute Slideshow.hold(nil, state, portrait).held?

      refute Slideshow.hold(nil, init(), @landscape).held?
    end

    test "a turn to portrait with only fitting photos still looks for one at once" do
      fitting = put_in(@landscape, [:settings, :settings, :slideshow, :fitting_only], true)
      state = Slideshow.init(nil, fitting)
      assert_receive :tick
      state = Slideshow.tick(state, fitting, photos(entries(1..1)))
      state = Slideshow.hold(nil, state, fitting)

      state =
        Slideshow.deps_changed(state, Map.put(fitting, :orientation, %{portrait?: true}), nil)

      refute state.held?
      # the release set the timer anew; the tick for the turn came after it
      assert_received :tick
    end
  end

  test "with smart crop turned off, the photo on screen loses its focus" do
    deps = put_in(@deps.settings.settings.slideshow[:zoom], true)
    only = Map.put(asked({:ok, entry(1)}), :look, fn _, _ -> %{focus: :found} end)
    state = tick(init(), deps, only)
    assert Slideshow.expose(state, deps, nil).current.focus == :found

    off = put_in(deps.settings.settings.slideshow[:smart_crop], false)
    refute Map.has_key?(Slideshow.expose(state, off, nil).current, :focus)
  end

  test "the only photo is shown again to look at it for a changed setting" do
    only =
      Map.put(asked({:ok, entry(1)}), :look, fn _, parts -> Map.new(parts, &{&1, :found}) end)

    state = tick(init(), @deps, only)
    assert tick(state, @deps, only).index == 1

    blur = put_in(@deps.settings.settings.slideshow[:blur], true)
    blur = put_in(blur.settings.settings.slideshow[:smart_crop], false)
    state = tick(state, blur, only)

    assert %{index: 2, current: %{id: "p1", backdrop: :found}} =
             Slideshow.expose(state, blur, nil)

    assert tick(state, blur, only).index == 2
    # nothing more to see
    assert tick(state, @deps, only).index == 2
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

        Map.new(wanted, fn
          {:focus, _screen, _mode} -> {:focus, :found}
          part -> {part, :found}
        end)
      end

      deps = with_slideshow(settings)
      state = tick(init(), deps, Map.put(photos([entry(1)]), :look, look))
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
      # whichever way the screen is turned
      assert_received {:look, "p1", [{:focus, {1280, 800}, :zoom}]}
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

      init() |> tick(deps, callbacks) |> tick(deps, callbacks)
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
      lead_ms: 0,
      exists?: fn _path -> true end,
      run: &Task.Supervisor.async_nolink(PictureRail.TaskSup, &1),
      discard: &send(test, {:discard, &1}),
      next_photo: fn screen, showing ->
        send(test, {:asked, screen})
        send(test, {:showing, showing})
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

  test "a photo that was ready but no longer fits makes way for one that does" do
    waiting = Map.put(asked({:ok, entry(2)}), :lead_ms, 60_000)
    state = Slideshow.tick(init(), turned(false), asked({:ok, entry(1)}))
    state = Slideshow.tick(state, turned(false), waiting)
    assert state.next.photo.id == "p2"

    state = Slideshow.tick(state, turned(true), asked({:ok, entry(3, 3, 4)}))
    assert state.current.id == "p3"
  end

  test "nothing better yet: after a turn the photo on screen stays" do
    state = Slideshow.tick(init(), turned(false), asked({:ok, entry(1)}))
    waiting = Map.put(asked({:ok, entry(2)}), :lead_ms, 60_000)
    state = Slideshow.tick(state, turned(false), waiting)
    assert state.next.photo.id == "p2"

    state = Slideshow.tick(state, turned(true), asked(:none))
    assert %{current: %{id: "p1"}, next: nil} = Slideshow.expose(state, turned(true), nil)
    assert Process.read_timer(state.timer) > 1_000
  end

  test "a photo that was ready but has been removed makes way for another" do
    waiting = Map.put(asked({:ok, entry(2)}), :lead_ms, 60_000)
    state = Slideshow.tick(init(), @deps, asked({:ok, entry(1)}))
    state = Slideshow.tick(state, @deps, waiting)
    assert state.next.photo.id == "p2"

    removed = Map.put(asked({:ok, entry(3)}), :exists?, &(&1 != entry(2).path))
    assert Slideshow.tick(state, @deps, removed).current.id == "p3"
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
