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

  # One that keeps photos in memory, and says what share it was given.
  defmodule CachedSource do
    @behaviour PhotoSource

    defdelegate fields(), to: FakeSource
    defdelegate validate(config), to: FakeSource
    defdelegate choices(key, config), to: FakeSource
    defdelegate check(config), to: FakeSource
    defdelegate stats(server), to: FakeSource

    def type, do: "cached"
    def label, do: "Cached"
    def cached?, do: true

    def child_spec(opts),
      do: %{
        id: __MODULE__,
        start: {Agent, :start_link, [fn -> opts[:share] end, [name: opts[:name]]]}
      }

    def next(_server, _screen, _showing), do: :none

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

  defp modules(registry), do: for({_pid, module} <- PhotoSource.running(registry), do: module)

  setup do
    {:ok, settings} = Agent.start_link(fn -> Settings.defaults() end)
    name = :"photo_sources_#{System.unique_integer([:positive])}"
    registry = Module.concat(name, Registry)

    start_supervised!(
      {PhotoSource.Supervisor,
       name: name, registry: registry, app: nil, settings: fn -> Agent.get(settings, & &1) end}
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

  test "sources that keep photos in memory share it", %{set: set, registry: registry} do
    share = fn module -> registry |> PhotoSource.running(module) |> Agent.get(& &1) end

    set.(sources([{FakeSource, "a"}, {CachedSource, nil}]))
    assert share.(CachedSource) == 1.0
    pid = PhotoSource.running(registry, CachedSource)

    # another one: both are started with half
    Process.register(self(), :photo_source_test_discards)
    set.(sources([{FakeSource, "a"}, {CachedSource, nil}, {CachedToo, nil}]))
    assert share.(CachedSource) == 0.5
    assert share.(CachedToo) == 0.5
    refute Process.alive?(pid)
    # started again with another share: its photos stay
    refute_received {:discarded, _type}

    set.(sources([{CachedSource, nil, false}, {CachedToo, nil}]))
    assert share.(CachedToo) == 1.0
    # turned off: they go
    assert_received {:discarded, "cached"}
    refute_received {:discarded, _type}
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
    assert :sys.get_state(manager).running == %{FakeSource => 1.0}

    # one that stopped and wasn't taken away: the same
    :ok = Supervisor.terminate_child(sources, FakeSource)
    :sys.replace_state(manager, &%{&1 | running: %{}})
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
    assert :sys.get_state(manager).running == %{FakeSource => 1.0}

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
