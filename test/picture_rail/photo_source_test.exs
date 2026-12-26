defmodule PictureRail.PhotoSourceTest do
  use ExUnit.Case, async: true

  alias PictureRail.PhotoSource
  alias PictureRail.Settings

  # A source whose process hands out one photo and reports its config.
  defmodule FakeSource do
    @behaviour PhotoSource
    use Agent

    @impl PhotoSource
    def type, do: "fake"
    @impl PhotoSource
    def label, do: "Fake"
    @impl PhotoSource
    def fields, do: []
    @impl PhotoSource
    def validate(config), do: {:ok, config}
    @impl PhotoSource
    def choices(_key, _config), do: {:ok, []}
    @impl PhotoSource
    def check(_config), do: :ok

    @impl PhotoSource
    def child_spec(opts),
      do: %{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> opts[:config] end, [name: opts[:name]]]}
      }

    @impl PhotoSource
    def next(server, _screen, _showing) do
      id = Agent.get(server, & &1["photo"])
      {:ok, %{id: id, path: "/" <> id, width: 1, height: 1, clip: nil}}
    end

    @impl PhotoSource
    def stats(_server),
      do: %{status: :online, photos: 1, ready: 1, window: 1, downloading?: false}
  end

  # Another type, with more photos, to run beside it.
  defmodule OtherSource do
    @behaviour PhotoSource

    defdelegate fields(), to: FakeSource
    defdelegate validate(config), to: FakeSource
    defdelegate choices(key, config), to: FakeSource
    defdelegate check(config), to: FakeSource
    defdelegate child_spec(opts), to: FakeSource
    defdelegate next(server, screen, showing), to: FakeSource

    def type, do: "other"
    def label, do: "Other"

    def stats(_server),
      do: %{status: :connecting, photos: 3, ready: 2, window: 5, downloading?: true}
  end

  # One with no photos of its own yet, that keeps note of what's on screen.
  defmodule KeepingSource do
    @behaviour PhotoSource

    defdelegate fields(), to: FakeSource
    defdelegate validate(config), to: FakeSource
    defdelegate choices(key, config), to: FakeSource
    defdelegate check(config), to: FakeSource
    defdelegate child_spec(opts), to: FakeSource

    def type, do: "keeping"
    def label, do: "Keeping"
    def next(_server, _screen, _showing), do: :none

    def stats(_server),
      do: %{status: :online, photos: 0, ready: 0, window: 1, downloading?: false}

    def release(server, showing), do: Agent.update(server, &Map.put(&1, "released", showing))
  end

  # One that keeps photos in memory, and says what share it started with
  # and the limits it was told since. Its stats are what the test sets
  # (`count/3`), kept by the test's own process so they outlast a restart.
  defmodule CachedSource do
    @behaviour PhotoSource

    defdelegate fields(), to: FakeSource
    defdelegate validate(config), to: FakeSource
    defdelegate choices(key, config), to: FakeSource
    defdelegate check(config), to: FakeSource

    def type, do: "cached"
    def label, do: "Cached"
    def cached?, do: true

    def child_spec(opts) do
      state = %{share: opts[:share], limits: [], stats: opts[:config]["stats"]}
      # each time it is started: the limit it finds
      init = fn -> Map.put(state, :found, opts[:limit].()) end
      %{id: __MODULE__, start: {Agent, :start_link, [init, [name: opts[:name]]]}}
    end

    def next(_server, _screen, _showing), do: :none

    def stats(server) do
      stats = Agent.get(server, & &1.stats)
      Map.merge(FakeSource.stats(server), (stats && Agent.get(stats, & &1)) || %{})
    end

    def limit(server, bytes), do: Agent.update(server, &%{&1 | limits: &1.limits ++ [bytes]})

    def discard do
      if test = Process.whereis(:photo_source_test_discards), do: send(test, {:discarded, type()})
      :ok
    end
  end

  # One whose photo is as wide as a screen.
  defmodule WideSource do
    @behaviour PhotoSource

    defdelegate fields(), to: FakeSource
    defdelegate validate(config), to: FakeSource
    defdelegate choices(key, config), to: FakeSource
    defdelegate check(config), to: FakeSource
    defdelegate child_spec(opts), to: FakeSource
    defdelegate stats(server), to: FakeSource

    def type, do: "wide"
    def label, do: "Wide"

    def next(server, _screen, _showing) do
      id = Agent.get(server, & &1["photo"])
      {:ok, %{id: id, path: "/" <> id, width: 1600, height: 1000, clip: nil}}
    end
  end

  defmodule CachedToo do
    @behaviour PhotoSource

    defdelegate fields(), to: CachedSource
    defdelegate validate(config), to: CachedSource
    defdelegate choices(key, config), to: CachedSource
    defdelegate check(config), to: CachedSource
    defdelegate stats(server), to: CachedSource
    defdelegate child_spec(opts), to: CachedSource
    defdelegate next(server, screen, showing), to: CachedSource
    defdelegate cached?(), to: CachedSource
    defdelegate limit(server, bytes), to: CachedSource

    def type, do: "cached_too"
    def label, do: "Cached too"
  end

  # Settings with these sources: `{module, photo}`, or `{module, photo, false}`
  # for one that is turned off.
  defp sources(list) do
    sources =
      for entry <- list, into: %{} do
        {module, photo, enabled?} =
          case entry do
            {module, photo} -> {module, photo, true}
            entry -> entry
          end

        config = %{"photo" => photo, "enabled" => enabled?}
        {module.type(), %Settings.PhotoSource{module: module, config: config}}
      end

    %Settings{photo_sources: sources}
  end

  defp poll(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && poll(fun, tries - 1)
    end
  end

  @mb 1024 * 1024

  defp modules(registry), do: for({_pid, module} <- PhotoSource.running(registry), do: module)

  setup do
    {:ok, settings} = Agent.start_link(fn -> Settings.defaults() end)
    name = :"photo_sources_#{System.unique_integer([:positive])}"
    registry = Module.concat(name, Registry)

    # the memory is shared anew only when a test asks (`rebalance/1`)
    start_supervised!(
      {PhotoSource.Supervisor,
       name: name,
       registry: registry,
       app: nil,
       settings: fn -> Agent.get(settings, & &1) end,
       total_bytes: 40 * @mb,
       rebalance_ms: nil}
    )

    set = fn value ->
      Agent.update(settings, fn _ -> value end)
      PhotoSource.Supervisor.refresh(name)
    end

    %{set: set, registry: registry, sup: name, manager: Module.concat(name, PhotoSource.Manager)}
  end

  test "nothing configured: no photo, unconfigured stats", %{registry: registry} do
    assert PhotoSource.running(registry) == []
    assert PhotoSource.next(nil, [], registry) == :none

    assert PhotoSource.stats(registry) ==
             Map.merge(PhotoSource.unconfigured_stats(), %{source: nil, sources: %{}})
  end

  test "starts a source that is turned on and dispatches to it", %{set: set, registry: registry} do
    set.(sources([{FakeSource, "a"}]))
    assert [{pid, FakeSource}] = PhotoSource.running(registry)
    assert PhotoSource.running(registry, FakeSource) == pid
    assert PhotoSource.running(registry, OtherSource) == nil
    assert {:ok, %{id: "a"}} = PhotoSource.next(nil, [], registry)
    assert %{status: :online, source: "fake"} = PhotoSource.stats(registry)

    # it stays running when its settings change (it follows them itself)
    set.(sources([{FakeSource, "b"}]))
    assert [{^pid, FakeSource}] = PhotoSource.running(registry)
  end

  test "runs every source that is turned on, and stops one turned off or removed", %{
    set: set,
    registry: registry
  } do
    set.(sources([{FakeSource, "a"}, {OtherSource, "b", false}]))
    assert modules(registry) == [FakeSource]
    pid = PhotoSource.running(registry, FakeSource)
    ref = Process.monitor(pid)

    set.(sources([{FakeSource, "a"}, {OtherSource, "b"}]))
    assert modules(registry) == [FakeSource, OtherSource]
    # the one that was running was left alone
    assert PhotoSource.running(registry, FakeSource) == pid

    set.(sources([{FakeSource, "a", false}, {OtherSource, "b"}]))
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert modules(registry) == [OtherSource]
    assert {:ok, %{id: "b"}} = PhotoSource.next(nil, [], registry)

    set.(Settings.defaults())
    assert PhotoSource.running(registry) == []
    assert PhotoSource.next(nil, [], registry) == :none
  end

  test "photos come from every running source, and their stats are added up", %{
    set: set,
    registry: registry
  } do
    set.(sources([{FakeSource, "a"}, {OtherSource, "b"}]))

    ids = for _ <- 1..200, {:ok, %{id: id}} = PhotoSource.next(nil, [], registry), do: id
    assert Enum.sort(Enum.uniq(ids)) == ["a", "b"]
    # the one with three photos to the other's one comes more often
    assert Enum.count(ids, &(&1 == "b")) > Enum.count(ids, &(&1 == "a"))

    assert %{
             status: :online,
             source: "fake",
             photos: 4,
             ready: 3,
             window: 6,
             downloading?: true,
             sources: %{"fake" => %{photos: 1}, "other" => %{status: :connecting}}
           } = PhotoSource.stats(registry)
  end

  test "a source that isn't asked is told what's on screen", %{set: set, registry: registry} do
    set.(sources([{FakeSource, "a"}, {KeepingSource, "k"}]))
    assert {:ok, %{id: "a"}} = PhotoSource.next(nil, ["/shown.jpg"], registry)
    keeping = PhotoSource.running(registry, KeepingSource)
    assert Agent.get(keeping, & &1["released"]) == ["/shown.jpg"]
  end

  test "a source with only the photo on screen leaves it to the others", ctx do
    %{set: set, registry: registry} = ctx
    set.(sources([{FakeSource, "a"}, {KeepingSource, "k"}]))
    # no other source has one: the same again
    assert {:ok, %{id: "a"}} = PhotoSource.next(nil, ["/a"], registry)

    # another has: whichever is asked first, it's that one's
    set.(sources([{FakeSource, "a"}, {OtherSource, "b"}]))
    for _ <- 1..20, do: assert({:ok, %{id: "b"}} = PhotoSource.next(nil, ["/a"], registry))
    for _ <- 1..20, do: assert({:ok, %{id: "a"}} = PhotoSource.next(nil, ["/b"], registry))
  end

  test "a photo that doesn't fit the screen is shown only when no source has one that does",
       %{set: set, registry: registry} do
    screen = {1600, 1000}
    # the only one there is
    set.(sources([{FakeSource, "square"}, {KeepingSource, "k"}]))
    assert {:ok, %{id: "square"}} = PhotoSource.next(screen, [], registry)

    set.(sources([{FakeSource, "square"}, {WideSource, "wide"}]))
    for _ <- 1..20, do: assert({:ok, %{id: "wide"}} = PhotoSource.next(screen, [], registry))
    # one that fits and is on screen, or one that doesn't: the other one
    assert {:ok, %{id: "square"}} = PhotoSource.next(screen, ["/wide"], registry)
    # any photo will do: both come
    ids = for _ <- 1..200, do: elem(PhotoSource.next(nil, [], registry), 1).id
    assert Enum.sort(Enum.uniq(ids)) == ["square", "wide"]
  end

  test "a source with nothing ready leaves it to the others", %{set: set, registry: registry} do
    set.(sources([{FakeSource, "a"}, {CachedSource, nil}]))
    for _ <- 1..20, do: assert({:ok, %{id: "a"}} = PhotoSource.next(nil, [], registry))
  end

  # What a cached source's process says: the share it started with, and the
  # limits it was told since.
  defp cached(registry, module),
    do: registry |> PhotoSource.running(module) |> Agent.get(&{&1.share, &1.limits})

  # Stats for a cached source, which a test changes with `count/3`.
  defp counted(stats \\ %{}) do
    {:ok, agent} = Agent.start_link(fn -> stats end)
    agent
  end

  defp count(agent, photos, more \\ %{}),
    do: Agent.update(agent, fn _ -> Map.merge(%{status: :online, photos: photos}, more) end)

  # Settings with cached sources (`{module, stats}`) whose stats the test sets.
  defp counted_sources(counted) do
    settings = sources(for {module, _agent} <- counted, do: {module, nil})

    Enum.reduce(counted, settings, fn {module, agent}, settings ->
      update_in(settings.photo_sources[module.type()].config, &Map.put(&1, "stats", agent))
    end)
  end

  defp rebalance(manager) do
    send(manager, :rebalance)
    :sys.get_state(manager)
  end

  test "sources that keep photos in memory share it, evenly to begin with", %{
    set: set,
    registry: registry
  } do
    set.(sources([{FakeSource, "a"}, {CachedSource, nil}]))
    assert cached(registry, CachedSource) == {1.0, []}
    pid = PhotoSource.running(registry, CachedSource)

    # another one starts with half, and the first is told its half: it
    # isn't started again
    Process.register(self(), :photo_source_test_discards)
    set.(sources([{FakeSource, "a"}, {CachedSource, nil}, {CachedToo, nil}]))
    assert cached(registry, CachedToo) == {0.5, []}
    assert cached(registry, CachedSource) == {1.0, [20 * @mb]}
    assert PhotoSource.running(registry, CachedSource) == pid
    refute_received {:discarded, _type}

    # a change that isn't of which sources there are: nothing is told
    set.(sources([{CachedSource, nil}, {CachedToo, nil}]))
    assert cached(registry, CachedSource) == {1.0, [20 * @mb]}
    assert cached(registry, CachedToo) == {0.5, []}

    too = PhotoSource.running(registry, CachedToo)
    set.(sources([{CachedSource, nil, false}, {CachedToo, nil}]))
    assert cached(registry, CachedToo) == {0.5, [40 * @mb]}
    assert PhotoSource.running(registry, CachedToo) == too
    # turned off: its photos go, and its limit
    assert_received {:discarded, "cached"}
    assert PhotoSource.limit_of(registry, CachedSource) == nil
    assert PhotoSource.limit_of(registry, CachedToo) == 40 * @mb
    refute_received {:discarded, _type}
  end

  test "the memory follows the photo counts, without a source being started again", ctx do
    %{set: set, registry: registry, manager: manager} = ctx
    {large, small} = {counted(), counted()}
    set.(counted_sources([{CachedSource, large}, {CachedToo, small}]))
    pids = PhotoSource.running(registry)
    limits = fn -> {cached(registry, CachedSource), cached(registry, CachedToo)} end
    assert limits.() == {{0.5, []}, {0.5, []}}

    # a library beside two photos: the two keep the least there is
    count(small, 2)
    count(large, 4000)
    rebalance(manager)
    assert limits.() == {{0.5, [36 * @mb]}, {0.5, [4 * @mb]}}

    # a share that would move by less than 4 MB stays
    count(small, 600)
    rebalance(manager)
    count(large, 3000)
    rebalance(manager)
    assert limits.() == {{0.5, [36 * @mb]}, {0.5, [4 * @mb]}}

    count(small, 1000)
    rebalance(manager)
    assert limits.() == {{0.5, [36 * @mb, 30 * @mb]}, {0.5, [4 * @mb, 10 * @mb]}}

    # one is finding out what it has (another server, say): even until then
    count(large, 0, %{status: :connecting, ready: 0})
    rebalance(manager)

    assert limits.() ==
             {{0.5, [36 * @mb, 30 * @mb, 20 * @mb]}, {0.5, [4 * @mb, 10 * @mb, 20 * @mb]}}

    assert PhotoSource.running(registry) == pids
  end

  test "a source that keeps no photos has no part in it, nor one that doesn't answer", ctx do
    %{set: set, registry: registry, manager: manager} = ctx
    {large, small} = {counted(), counted()}
    settings = counted_sources([{CachedSource, large}, {CachedToo, small}])
    fake = sources([{FakeSource, "a"}]).photo_sources
    set.(%{settings | photo_sources: Map.merge(settings.photo_sources, fake)})

    count(large, 4000)
    count(small, 2)
    rebalance(manager)
    assert cached(registry, CachedSource) == {0.5, [36 * @mb]}
    assert PhotoSource.limit(FakeSource, PhotoSource.running(registry, FakeSource), 1) == :ok

    # its stats can't be read: it keeps what it has, and so does the other
    Agent.stop(small)
    count(large, 10)
    rebalance(manager)
    assert cached(registry, CachedSource) == {0.5, [36 * @mb]}
  end

  test "a source with photos that can't get others keeps its room", ctx do
    %{set: set, registry: registry, manager: manager} = ctx
    {large, small} = {counted(), counted()}
    set.(counted_sources([{CachedSource, large}, {CachedToo, small}]))
    limits = fn -> {cached(registry, CachedSource), cached(registry, CachedToo)} end

    # offline since it started, with photos from before: the other has
    # what that leaves, which it has already
    count(large, 4000)
    count(small, 0, %{status: :offline, ready: 5})
    rebalance(manager)
    assert limits.() == {{0.5, []}, {0.5, []}}

    # with none, it has nothing to lose
    count(small, 0, %{status: :offline, ready: 0})
    rebalance(manager)
    assert limits.() == {{0.5, [36 * @mb]}, {0.5, [4 * @mb]}}

    # back with many: the one that went offline meanwhile keeps its 36
    count(small, 4000)
    count(large, 0, %{status: :offline, ready: 30})
    rebalance(manager)
    assert limits.() == {{0.5, [36 * @mb]}, {0.5, [4 * @mb]}}

    count(large, 4000)
    rebalance(manager)
    assert limits.() == {{0.5, [36 * @mb, 20 * @mb]}, {0.5, [4 * @mb, 20 * @mb]}}
  end

  test "a source that was started again is told its limit again", ctx do
    %{set: set, registry: registry, manager: manager} = ctx
    {large, small} = {counted(), counted()}
    set.(counted_sources([{CachedSource, large}, {CachedToo, small}]))
    count(large, 4000)
    count(small, 2)
    rebalance(manager)
    assert cached(registry, CachedSource) == {0.5, [36 * @mb]}

    pid = PhotoSource.running(registry, CachedSource)
    Process.exit(pid, :kill)
    assert poll(fn -> PhotoSource.running(registry, CachedSource) not in [nil, pid] end)
    # as its supervisor started it: with the share it first had, and the
    # limit it was told since there for it to take
    assert cached(registry, CachedSource) == {0.5, []}
    found = fn module -> registry |> PhotoSource.running(module) |> Agent.get(& &1.found) end
    assert found.(CachedSource) == 36 * @mb
    assert found.(CachedToo) == 20 * @mb
    assert PhotoSource.limit_of(registry, CachedToo) == 4 * @mb
    assert PhotoSource.limit_of(registry, FakeSource) == nil
    assert PhotoSource.limit_of(:no_such_registry, CachedSource) == nil

    rebalance(manager)
    assert cached(registry, CachedSource) == {0.5, [36 * @mb]}
    assert cached(registry, CachedToo) == {0.5, [4 * @mb]}
  end

  test "the shares are looked at again by themselves", %{registry: registry} do
    {:ok, settings} = Agent.start_link(fn -> Settings.defaults() end)
    name = :"photo_sources_#{System.unique_integer([:positive])}"
    registry2 = Module.concat(name, Registry)
    large = counted(%{status: :online, photos: 4000})
    small = counted(%{status: :online, photos: 2})
    counted = counted_sources([{CachedSource, large}, {CachedToo, small}])
    Agent.update(settings, fn _ -> counted end)

    start_supervised!(
      {PhotoSource.Supervisor,
       name: name,
       registry: registry2,
       app: nil,
       settings: fn -> Agent.get(settings, & &1) end,
       total_bytes: 40 * @mb,
       rebalance_ms: 20},
      id: name
    )

    PhotoSource.Supervisor.refresh(name)
    assert poll(fn -> cached(registry2, CachedSource) == {0.5, [36 * @mb]} end)
    # and again, without being told the same each time
    count(small, 4000)
    assert poll(fn -> cached(registry2, CachedSource) == {0.5, [36 * @mb, 20 * @mb]} end)
    assert PhotoSource.running(registry) == []
  end

  describe "shares/2" do
    alias PictureRail.PhotoSource.Manager

    test "by photo count, adding up to the whole" do
      assert Manager.shares(%{a: 3000, b: 1000}, 40 * @mb) == %{a: 30 * @mb, b: 10 * @mb}

      assert Manager.shares(%{a: 1, b: 1, c: 2}, 40 * @mb) == %{
               a: 10 * @mb,
               b: 10 * @mb,
               c: 20 * @mb
             }

      # what doesn't divide goes to the one with the most
      shares = Manager.shares(%{a: 1, b: 1, c: 1}, 40 * @mb)
      assert Enum.sum(Map.values(shares)) == 40 * @mb
      assert Enum.max(Map.values(shares)) - Enum.min(Map.values(shares)) <= 2

      for counts <- [%{a: 4000, b: 634, c: 2}, %{a: 7, b: 13, c: 29}, %{a: 1, b: 999_999}] do
        assert counts |> Manager.shares(40 * @mb + 7) |> Map.values() |> Enum.sum() ==
                 40 * @mb + 7
      end
    end

    test "no source gets less than 4 MB, which comes from the others by their counts" do
      assert Manager.shares(%{a: 4000, b: 2}, 40 * @mb) == %{a: 36 * @mb, b: 4 * @mb}
      assert Manager.shares(%{a: 4000, b: 0}, 40 * @mb) == %{a: 36 * @mb, b: 4 * @mb}

      assert Manager.shares(%{a: 3000, b: 1000, c: 2}, 40 * @mb) ==
               %{a: 27 * @mb, b: 9 * @mb, c: 4 * @mb}

      # taking the floor from the others can put one of them under it too
      assert Manager.shares(%{a: 9000, b: 1020, c: 1}, 40 * @mb) ==
               %{a: 32 * @mb, b: 4 * @mb, c: 4 * @mb}

      # less to share than a floor each: evenly
      assert Manager.shares(%{a: 4000, b: 2}, 6 * @mb) == %{a: 3 * @mb, b: 3 * @mb}
      assert Manager.shares(%{a: 4000, b: 2}, 0) == %{a: 0, b: 0}
    end

    test "evenly while a count isn't known, or there is nothing to count" do
      assert Manager.shares(%{a: 4000, b: nil}, 40 * @mb) == %{a: 20 * @mb, b: 20 * @mb}
      assert Manager.shares(%{a: nil, b: nil}, 40 * @mb) == %{a: 20 * @mb, b: 20 * @mb}
      assert Manager.shares(%{a: 0, b: 0}, 40 * @mb) == %{a: 20 * @mb, b: 20 * @mb}
    end

    test "one source has all of it; none, nothing" do
      assert Manager.shares(%{a: 2}, 40 * @mb) == %{a: 40 * @mb}
      assert Manager.shares(%{a: 0}, 40 * @mb) == %{a: 40 * @mb}
      assert Manager.shares(%{a: nil}, 40 * @mb) == %{a: 40 * @mb}
      assert Manager.shares(%{}, 40 * @mb) == %{}
    end
  end

  test "the status is the best there is, and the first source's when none works" do
    stats = fn status -> %{PhotoSource.unconfigured_stats() | status: status} end

    assert %{status: :online, source: "icloud"} =
             PhotoSource.combine(%{"immich" => stats.(:offline), "icloud" => stats.(:online)})

    assert %{status: :connecting, source: "uploads"} =
             PhotoSource.combine(%{
               "immich" => stats.(:offline),
               "uploads" => stats.(:connecting)
             })

    assert %{status: :invalid_key, source: "immich"} =
             PhotoSource.combine(%{"uploads" => stats.(:empty), "immich" => stats.(:invalid_key)})
  end

  test "sources are drawn by weight, those without any last" do
    assert PhotoSource.by_weight([]) == []
    assert PhotoSource.by_weight([{:a, 0}]) == [:a]

    firsts = for _ <- 1..300, do: hd(PhotoSource.by_weight([{:a, 1}, {:b, 9}, {:c, 0}]))
    assert :c not in firsts
    assert Enum.count(firsts, &(&1 == :b)) > Enum.count(firsts, &(&1 == :a))
    assert List.last(PhotoSource.by_weight([{:c, 0}, {:a, 1}, {:b, 9}])) == :c
  end

  test "a source left running without the manager knowing of it is replaced", ctx do
    %{set: set, registry: registry, manager: manager} = ctx
    sources = :sys.get_state(manager).sources

    # as its supervisor has it, started by an earlier manager
    spec = %{id: FakeSource, start: {Agent, :start_link, [fn -> %{"photo" => "old"} end]}}
    {:ok, left} = Supervisor.start_child(sources, spec)

    set.(sources([{FakeSource, "new"}]))
    refute Process.alive?(left)
    assert {:ok, %{id: "new"}} = PhotoSource.next(nil, [], registry)
    assert :sys.get_state(manager).running == MapSet.new([FakeSource])

    # one that stopped and wasn't taken away: the same
    :ok = Supervisor.terminate_child(sources, FakeSource)
    :sys.replace_state(manager, &%{&1 | running: MapSet.new()})
    set.(sources([{FakeSource, "newer"}]))
    assert {:ok, %{id: "newer"}} = PhotoSource.next(nil, [], registry)

    set.(sources([{FakeSource, "newer", false}]))
    assert PhotoSource.running(registry) == []
  end

  test "a source that stopped by itself is started again, and can still be turned off", ctx do
    %{set: set, registry: registry, manager: manager} = ctx
    set.(sources([{FakeSource, "p1"}]))
    [{pid, FakeSource}] = PhotoSource.running(registry)

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    # its supervisor starts it again, as another process
    assert poll(fn ->
             match?([{other, FakeSource}] when other != pid, PhotoSource.running(registry))
           end)

    [{again, FakeSource}] = PhotoSource.running(registry)
    assert :sys.get_state(manager).running == MapSet.new([FakeSource])

    set.(sources([{FakeSource, "p1", false}]))
    assert PhotoSource.running(registry) == []
    refute Process.alive?(again)
  end

  test "a restarted manager starts the sources again", %{
    set: set,
    registry: registry,
    sup: sup,
    manager: manager
  } do
    set.(sources([{FakeSource, "a"}]))
    pid = PhotoSource.running(registry, FakeSource)
    ref = Process.monitor(pid)

    manager_pid = Process.whereis(manager)
    Process.exit(manager_pid, :kill)
    # the sources go with their manager (it no longer knows their
    # processes), and the new one starts them again: none runs twice
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    assert {_, new_pid, _, _} =
             List.keyfind(Supervisor.which_children(sup), PhotoSource.Manager, 0)

    assert is_pid(new_pid) and new_pid != manager_pid
    PhotoSource.Supervisor.refresh(sup)
    assert [{other, FakeSource}] = PhotoSource.running(registry)
    assert other != pid

    set.(sources([{OtherSource, "c"}]))
    assert modules(registry) == [OtherSource]
  end

  test "a source counts by its photos, or by those it has ready when it knows of none" do
    stats = %{status: :offline, photos: 0, ready: 25, window: 25, downloading?: false}
    assert PhotoSource.weight(stats) == 25
    assert PhotoSource.weight(%{stats | status: :online, photos: 4000}) == 4000
    assert PhotoSource.weight(%{stats | ready: 0}) == 0
  end

  test "module lookup by type" do
    assert PhotoSource.module_for("immich") == {:ok, PictureRail.Immich.Source}
    assert PhotoSource.module_for("nope") == :error
    assert PhotoSource.types() == ["immich", "icloud", "lightroom", "uploads"]
    assert PhotoSource.status_message(FakeSource, :weird) == nil
    assert [%{key: "enabled", type: :toggle, default: true} | _] = PhotoSource.fields(FakeSource)
    assert PhotoSource.cached?(PictureRail.Immich.Source)
    refute PhotoSource.cached?(PictureRail.Uploads.Source)
  end
end
