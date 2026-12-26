defmodule PictureRail.Immich.CacheTest do
  use ExUnit.Case, async: true

  alias PictureRail.Immich.{Album, Asset, Cache}
  alias PictureRail.Settings

  @moduletag :tmp_dir

  # A fake Immich server: the conn is an Agent holding the albums and
  # photos, failures to inject, and a log of calls.
  defmodule Fake do
    @behaviour PictureRail.Immich.Api

    def start(assets, opts \\ []) do
      {:ok, agent} =
        Agent.start_link(fn ->
          %{
            assets: assets,
            album: %Album{id: "a1", name: "Frame", asset_count: length(assets), updated_at: "t0"},
            fail: Keyword.get(opts, :fail),
            formats: Keyword.get(opts, :formats, %{}),
            calls: []
          }
        end)

      agent
    end

    def set(agent, fun), do: Agent.update(agent, fun)
    def calls(agent, name), do: agent |> Agent.get(& &1.calls) |> Enum.count(&(&1 == name))

    defp call(agent, name, fun) do
      Agent.get_and_update(agent, fn s ->
        s = %{s | calls: [name | s.calls]}
        if pid = Map.get(s, :notify), do: send(pid, {:fake_call, name})
        if s.fail, do: {{:error, s.fail}, s}, else: {fun.(s), s}
      end)
    end

    # A gate stands in for a server that doesn't answer: `wait/1` blocks
    # until the test calls `release/1` (before or after), and the test is
    # told `:gate_waiting` when a caller is held.
    def gate do
      test = self()
      spawn_link(fn -> gate_loop(test, []) end)
    end

    def release(gate), do: send(gate, :release)

    defp gate_loop(test, waiting) do
      receive do
        {:wait, pid} ->
          send(test, :gate_waiting)
          gate_loop(test, [pid | waiting])

        :release ->
          Enum.each(waiting, &send(&1, :go))
          gate_open()
      end
    end

    defp gate_open do
      receive do
        {:wait, pid} ->
          send(pid, :go)
          gate_open()
      end
    end

    defp wait(gate) do
      send(gate, {:wait, self()})
      receive(do: (:go -> :ok))
    end

    @impl true
    def connect(_settings), do: raise("tests pass :conn")
    @impl true
    def ping(agent) do
      if Agent.get(agent, &Map.get(&1, :raise)), do: raise("boom")

      # A gate: an agent that answers only once the test sends it :release,
      # standing in for a server that doesn't answer.
      case Agent.get(agent, &Map.get(&1, :gate)) do
        nil -> :ok
        gate -> wait(gate)
      end

      call(agent, :ping, fn _ -> :ok end)
    end

    @impl true
    def version(agent), do: call(agent, :version, fn _ -> {:ok, {3, 3, 1}} end)
    @impl true
    def list_albums(agent), do: call(agent, :list_albums, &{:ok, [&1.album]})
    @impl true
    def list_album_images(agent, ["a1"], _v) do
      if gate = Agent.get(agent, &Map.get(&1, :list_gate)), do: wait(gate)
      call(agent, :list_images, &{:ok, &1.assets})
    end

    @impl true
    def download_preview(agent, id, path) do
      case Agent.get(agent, &Map.get(&1, :download_gate)) do
        nil -> :ok
        gate -> wait(gate)
      end

      result = call(agent, :download, fn s -> Map.get(s.formats, id, :ok) end)

      if result == :raise do
        File.write!(path, "the first part")
        raise("download blew up")
      end

      if result == :ok, do: File.write!(path, <<0xFF, 0xD8, 0xFF, "photo ", id::binary>>)
      result
    end

    @impl true
    def download_clip(_agent, "crashes", path) do
      File.write!(path, "the first part")
      raise "clip blew up"
    end

    def download_clip(_agent, _id, path), do: File.write!(path, "clip")
  end

  defp asset(n), do: %Asset{id: "p#{n}", checksum: Base.encode64("sum#{n}"), width: 4, height: 3}

  defp settings(window) do
    %Settings{
      photo_sources: %{
        "immich" => %Settings.PhotoSource{
          module: PictureRail.Immich.Source,
          config: %{
            "enabled" => true,
            "url" => "http://immich",
            "api_key" => "k",
            "album_ids" => ["a1"],
            "album_names" => []
          }
        }
      },
      cache: %{window: window, include_live_photos: true}
    }
  end

  defp start_cache(agent, dir, opts \\ []) do
    test = self()
    window = Keyword.get(opts, :window, 3)

    opts =
      [
        name: :"cache_#{System.unique_integer([:positive])}",
        api: Fake,
        conn: agent,
        dir: dir,
        settings: Keyword.get(opts, :settings, fn -> settings(window) end),
        notify: &send(test, {:stats, &1}),
        app: nil,
        backoff_initial_ms: 20,
        backoff_max_ms: 40,
        download_retry_ms: Keyword.get(opts, :download_retry_ms, 20),
        album_poll_ms: Keyword.get(opts, :album_poll_ms, 60_000)
      ] ++ Keyword.take(opts, [:max_bytes, :limit, :label, :unset_status])

    pid = start_supervised!({Cache, opts}, id: opts[:name])
    {pid, opts[:name]}
  end

  # The cache reports every change of its stats (`notify`): wait for one
  # that matches.
  defp await_stats(fun, timeout \\ 2_000) do
    receive do
      {:stats, stats} -> if fun.(stats), do: stats, else: await_stats(fun, timeout)
    after
      timeout -> flunk("no matching stats")
    end
  end

  defp wait_ready(n), do: await_stats(&(&1.ready >= n and not &1.downloading?))

  defp poll(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && poll(fun, tries - 1)
    end
  end

  defp jpgs(dir), do: dir |> Path.join("*.jpg") |> Path.wildcard() |> length()

  test "fills the window and refills it as photos are shown", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..12, &asset/1))
    {_pid, cache} = start_cache(agent, dir)

    wait_ready(3)
    assert %{status: :online, photos: 12, ready: 3, window: 3} = Cache.stats(cache)
    assert jpgs(dir) == 3

    {:ok, first} = Cache.next(cache)
    assert File.exists?(first.path)
    wait_ready(3)
    assert jpgs(dir) == 4

    # The slideshow asks for others, and more are fetched, while the first
    # is still on screen.
    for _ <- 1..4 do
      {:ok, _} = Cache.next(cache, nil, [first.path])
      wait_ready(3)
      assert File.exists?(first.path)
      # with the last one it had, those before are gone
      assert jpgs(dir) <= 6
    end

    {:ok, _} = Cache.next(cache)
    refute File.exists?(first.path)
  end

  test "a photo on screen outlives a restart of the cache", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..12, &asset/1))
    {_pid, cache} = start_cache(agent, dir)
    wait_ready(3)
    {:ok, shown} = Cache.next(cache)
    {:ok, _ready} = Cache.next(cache, nil, [shown.path])
    stop_supervised!(cache)

    {_pid, cache} = start_cache(agent, dir)
    assert poll(fn -> Cache.stats(cache).status == :online end)
    assert File.exists?(shown.path)
    {:ok, _} = Cache.next(cache, nil, [shown.path])
    assert File.exists?(shown.path)
    {:ok, _} = Cache.next(cache)
    refute File.exists?(shown.path)
  end

  test "next and stats answer while Immich hangs", %{tmp_dir: dir} do
    gate = Fake.gate()
    agent = Fake.start([asset(1)])
    Fake.set(agent, &Map.put(&1, :gate, gate))
    {_pid, cache} = start_cache(agent, dir)

    # the connect is stuck in ping; the cache still answers at once
    {micros, :none} = :timer.tc(fn -> Cache.next(cache) end)
    assert micros < 100_000
    assert %{status: :connecting} = Cache.stats(cache)

    Fake.release(gate)
    assert_receive {:stats, %{ready: 1, downloading?: false}}, 1_000
  end

  test "a request started before a settings change is dropped", %{tmp_dir: dir} do
    gate = Fake.gate()
    agent = Fake.start([asset(1)])
    test = self()
    Fake.set(agent, &Map.merge(&1, %{gate: gate, notify: test}))
    {pid, _cache} = start_cache(agent, dir)

    # The first connect hangs. The settings change (a new generation), and
    # the second connect starts without waiting for the first.
    assert_receive :gate_waiting
    Fake.set(agent, &Map.put(&1, :gate, nil))
    :sys.replace_state(pid, &%{&1 | immich: nil})
    send(pid, %Solve.Message{type: :update, payload: %{}})
    assert_receive {:stats, %{status: :online, ready: 1, downloading?: false}}, 1_000
    assert_received {:fake_call, :list_images}

    # The album changes; then the stale connect finishes and sees it. Applied,
    # it would re-list the album; dropped, nothing happens.
    Fake.set(agent, &%{&1 | album: %{&1.album | updated_at: "t9"}})
    Fake.release(gate)
    assert_receive {:fake_call, :list_albums}, 1_000
    refute_receive {:fake_call, :list_images}, 200
  end

  defp turn(pid, orientation),
    do: send(pid, Solve.Message.update(nil, :orientation, %{orientation: orientation}))

  test "a photo that left the albums isn't handed out again, the last one either", %{
    tmp_dir: dir
  } do
    agent = Fake.start([asset(1)])
    {pid, cache} = start_cache(agent, dir)
    wait_ready(1)
    {:ok, %{asset: %{id: "p1"}, path: shown}} = Cache.next(cache)
    # with nothing else, it's shown again
    assert {:ok, %{asset: %{id: "p1"}}} = Cache.next(cache, nil, [shown])

    # the albums that are left are empty
    Fake.set(agent, fn s -> %{s | assets: [], album: %{s.album | updated_at: "t1"}} end)
    send(pid, :poll_albums)
    await_stats(&(&1.photos == 0))

    assert Cache.next(cache, nil, [shown]) == :none
    assert File.exists?(shown)
    assert Cache.next(cache, nil, []) == :none
    refute File.exists?(shown)
  end

  test "turning the frame checks the albums", %{tmp_dir: dir} do
    agent = Fake.start([asset(1)])
    {pid, cache} = start_cache(agent, dir)
    wait_ready(1)
    test = self()
    Fake.set(agent, &Map.put(&1, :notify, test))

    # where it starts isn't a turn, nor is the same reading again
    turn(pid, :landscape)
    turn(pid, :landscape)
    refute_receive {:fake_call, :list_albums}, 100

    Fake.set(agent, fn s ->
      %{s | assets: [asset(1), asset(2)], album: %{s.album | updated_at: "t1"}}
    end)

    turn(pid, :portrait_x_pos)
    await_stats(&(&1.photos == 2))
    wait_ready(2)

    # offline, it's another try at connecting
    Fake.set(agent, &%{&1 | fail: :offline})
    turn(pid, :landscape)
    await_stats(&(&1.status == :offline))
    Fake.set(agent, &%{&1 | fail: nil})
    turn(pid, :portrait_x_pos)
    await_stats(&(&1.status == :online))
    assert Cache.stats(cache).photos == 2
  end

  test "turned while a check is under way, the regular checks go on", %{tmp_dir: dir} do
    gate = Fake.gate()
    agent = Fake.start([asset(1)])
    Fake.set(agent, &Map.put(&1, :gate, gate))
    {pid, _cache} = start_cache(agent, dir, album_poll_ms: 50)
    assert_receive :gate_waiting

    turn(pid, :landscape)
    turn(pid, :portrait_x_pos)
    Fake.release(gate)
    wait_ready(1)
    test = self()
    Fake.set(agent, &Map.put(&1, :notify, test))
    for _ <- 1..2, do: assert_receive({:fake_call, :list_albums}, 1_000)
  end

  test "offline, the photos on disk keep cycling", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..3, &asset/1))
    {pid, cache} = start_cache(agent, dir)
    wait_ready(3)

    Fake.set(agent, &%{&1 | fail: :offline})
    send(pid, :poll_albums)
    await_stats(&(&1.status == :offline))

    shown = for _ <- 1..7, do: elem(Cache.next(cache), 1).asset.id
    assert Enum.uniq(shown) |> length() == 3
    assert Enum.take(shown, 3) == Enum.slice(shown, 3, 3)
    assert jpgs(dir) == 3
  end

  test "an album that fits in the window cycles without re-downloading", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..2, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 5)
    wait_ready(2)

    for _ <- 1..6, do: {:ok, _} = Cache.next(cache)
    assert Fake.calls(agent, :download) == 2
  end

  test "the files take no more than max_bytes, those on screen too", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..8, &asset/1))
    # each of the fake photos is 11 bytes: the third one fills it
    {_pid, cache} = start_cache(agent, dir, window: 6, max_bytes: 30)
    assert shown_once_each(cache, 8, fn -> assert jpgs(dir) <= 3 end)
  end

  test "started again with less room, it keeps only what fits", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..8, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 6)
    wait_ready(6)
    assert jpgs(dir) == 6
    stop_supervised!(cache)

    # each is 11 bytes: the third one fills it
    {_pid, cache} = start_cache(agent, dir, window: 6, max_bytes: 30)
    assert Cache.stats(cache).ready == 3
    assert jpgs(dir) == 3
  end

  test "given less room while running, it keeps what fits with the photo on screen",
       %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..12, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 6)
    wait_ready(6)
    {:ok, %{asset: %{id: first}, path: shown}} = Cache.next(cache, nil, [])
    wait_ready(6)
    assert jpgs(dir) == 7
    downloads = Fake.calls(agent, :download)

    # each is 11 bytes: with the one on screen, the second waiting fills it
    assert Cache.set_max_bytes(cache, 30) == :ok
    # and it says so, though nothing was downloaded for it
    assert %{ready: 2} = await_stats(&(&1.ready < 6))
    assert Cache.stats(cache).ready == 2
    assert File.exists?(shown)
    assert jpgs(dir) == 3
    assert Fake.calls(agent, :download) == downloads
    assert :sys.get_state(cache).opts.max_bytes == 30

    manifest = dir |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
    # the two waiting, and the one on screen
    assert length(manifest["entries"]) == 3

    # the photos that went weren't shown: the pass still has every one,
    # once, within the room there is
    {ids, _path} =
      Enum.map_reduce(1..11, shown, fn _, showing ->
        assert poll(fn ->
                 stats = Cache.stats(cache)
                 stats.ready > 0 and not stats.downloading?
               end)

        assert jpgs(dir) <= 3
        {:ok, %{asset: %{id: id}, path: path}} = Cache.next(cache, nil, [showing])
        {id, path}
      end)

    assert length(Enum.uniq([first | ids])) == 12
  end

  test "however little room, one photo waits beside those on screen", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..6, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 3)
    wait_ready(3)
    {:ok, %{path: shown}} = Cache.next(cache, nil, [])
    wait_ready(3)

    Cache.set_max_bytes(cache, 1)
    assert Cache.stats(cache).ready == 1
    assert {:ok, %{path: next}} = Cache.next(cache, nil, [shown])
    assert next != shown
  end

  test "given less room while a photo is on its way, that photo makes way", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..8, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 3)
    wait_ready(3)

    gate = Fake.gate()
    Fake.set(agent, &Map.put(&1, :download_gate, gate))
    {:ok, %{asset: %{id: first}, path: shown}} = Cache.next(cache, nil, [])
    assert_receive :gate_waiting, 1_000

    # the one on screen and the two waiting are 33 bytes: all there's room for
    Cache.set_max_bytes(cache, 30)
    assert Cache.stats(cache).ready == 2
    downloads = Fake.calls(agent, :download)

    Fake.release(gate)
    assert poll(fn -> not Cache.stats(cache).downloading? end)
    assert Cache.stats(cache).ready == 2
    assert jpgs(dir) == 3
    assert File.exists?(shown)
    # the one held back, and it isn't fetched over and over
    assert Fake.calls(agent, :download) == downloads + 1

    # it wasn't shown: every photo still comes, once
    {ids, _path} =
      Enum.map_reduce(1..7, shown, fn _, showing ->
        assert poll(fn ->
                 stats = Cache.stats(cache)
                 stats.ready > 0 and not stats.downloading?
               end)

        {:ok, %{asset: %{id: id}, path: path}} = Cache.next(cache, nil, [showing])
        {id, path}
      end)

    assert length(Enum.uniq(ids)) == 7
    refute first in ids
  end

  test "given less room when a new pass has begun, no photo is in the pass twice",
       %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..6, &asset/1))
    {pid, cache} = start_cache(agent, dir, window: 3)
    wait_ready(3)

    # a pass that has just begun lists every photo, those waiting too
    :sys.replace_state(pid, fn state ->
      waiting = state.ready |> :queue.to_list() |> Enum.map(& &1.asset)
      %{state | pass: Enum.shuffle(waiting ++ state.pass)}
    end)

    Cache.set_max_bytes(cache, 1)
    assert Cache.stats(cache).ready == 1
    state = :sys.get_state(pid)
    [%{asset: %{id: waiting}}] = :queue.to_list(state.ready)
    ids = Enum.map(state.pass, & &1.id)
    assert ids == Enum.uniq(ids)
    # every photo is still to come, the one waiting listed as it was
    assert Enum.sort(ids) == ~w(p1 p2 p3 p4 p5 p6)
    assert waiting in ids
  end

  test "started again with less room, the photo on screen counts though it waits too",
       %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..8, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 3)
    wait_ready(3)
    {:ok, %{path: shown}} = Cache.next(cache, nil, [])
    wait_ready(3)
    stop_supervised!(cache)

    # the one last shown is kept, and last among those waiting
    {_pid, cache} = start_cache(agent, dir, window: 4, max_bytes: 30)
    assert Cache.stats(cache).ready == 2
    assert File.exists?(shown)
    assert jpgs(dir) == 3
  end

  test "given less room after a restart, the photo on screen isn't put back in the pass",
       %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..8, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 3)
    wait_ready(3)
    {:ok, %{asset: %{id: first}, path: shown}} = Cache.next(cache, nil, [])
    wait_ready(3)
    stop_supervised!(cache)

    # it is kept, and waits last to be shown again
    {pid, cache} = start_cache(agent, dir, window: 4)
    assert Cache.stats(cache).ready == 4

    Cache.set_max_bytes(cache, 30)
    assert Cache.stats(cache).ready == 2
    assert File.exists?(shown)
    state = :sys.get_state(pid)
    # the other one that made way comes next; the one shown stays seen
    refute first in Enum.map(state.pass, & &1.id)
    assert Enum.any?(state.seen, &match?({^first, _checksum}, &1))
  end

  test "started again, it has the limit it was last told, not the one it started with",
       %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..8, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 6)
    wait_ready(6)
    stop_supervised!(cache)

    # its supervisor starts it with the options it first had (room for
    # three), and it was told more since
    {_pid, cache} = start_cache(agent, dir, window: 6, max_bytes: 30, limit: fn -> 1_000 end)
    assert Cache.stats(cache).ready == 6
    assert :sys.get_state(cache).opts.max_bytes == 1_000
    stop_supervised!(cache)

    # told nothing yet: as it started
    {_pid, cache} = start_cache(agent, dir, window: 6, max_bytes: 30, limit: fn -> nil end)
    assert Cache.stats(cache).ready == 3
  end

  test "given more room while running, the window fills further", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..12, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 6, max_bytes: 30)
    wait_ready(3)
    assert poll(fn -> not Cache.stats(cache).downloading? end)
    assert Cache.stats(cache).ready == 3

    assert Cache.set_max_bytes(cache, 1_000) == :ok
    wait_ready(6)
    assert jpgs(dir) == 6
  end

  test "a stopped cache's photos are discarded, but for the one on screen", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..4, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 3)
    wait_ready(3)
    {:ok, %{path: shown}} = Cache.next(cache)
    assert poll(fn -> not Cache.stats(cache).downloading? end)
    stop_supervised!(cache)
    assert jpgs(dir) > 1

    assert Cache.discard(dir) == :ok
    assert Enum.sort(File.ls!(dir)) == Enum.sort(["manifest.json", Path.basename(shown)])

    # started there again while it's still on screen: it stays, until it's off
    {_pid, again} = start_cache(agent, dir, window: 3)
    assert File.exists?(shown)
    Cache.release(again, [shown])
    Cache.stats(again)
    assert File.exists?(shown)
    stop_supervised!(again)
    # nothing there, or no such directory: nothing to do
    assert Cache.discard(dir) == :ok
    assert Cache.discard(Path.join(dir, "none")) == :ok
  end

  test "with nothing to show any more, the photos go once they're off the screen", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..4, &asset/1))
    {:ok, on?} = Agent.start_link(fn -> true end)

    # as when every album of a source is turned off
    current = fn ->
      settings = settings(3)
      if Agent.get(on?, & &1), do: settings, else: %{settings | photo_sources: %{}}
    end

    {pid, cache} = start_cache(agent, dir, window: 3, settings: current)
    wait_ready(3)
    {:ok, %{path: shown}} = Cache.next(cache)
    assert poll(fn -> not Cache.stats(cache).downloading? end)

    Agent.update(on?, fn _ -> false end)
    send(pid, struct(Solve.Message))
    assert %{status: :unconfigured, ready: 0} = Cache.stats(cache)
    assert jpgs(dir) == 1 and File.exists?(shown)

    assert Cache.next(cache, nil, [shown]) == :none
    assert File.exists?(shown)
    # another source has the next photo: this one is only told what's shown
    assert Cache.release(cache, [shown]) == :ok
    assert %{ready: 0} = Cache.stats(cache)
    assert File.exists?(shown)
    Cache.release(cache, [])
    assert %{ready: 0} = Cache.stats(cache)
    assert jpgs(dir) == 0

    # started with nothing to show, and photos there from before
    Agent.update(on?, fn _ -> true end)
    send(pid, struct(Solve.Message))

    assert poll(fn ->
             stats = Cache.stats(cache)
             stats.ready == 3 and not stats.downloading?
           end)

    {:ok, %{path: shown}} = Cache.next(cache)
    assert poll(fn -> not Cache.stats(cache).downloading? end)
    stop_supervised!(cache)
    Agent.update(on?, fn _ -> false end)
    assert jpgs(dir) > 1

    {_pid, cache} = start_cache(agent, dir, window: 3, settings: current)
    assert %{status: :unconfigured, ready: 0} = Cache.stats(cache)
    assert Cache.next(cache, nil, [shown]) == :none
    assert jpgs(dir) == 1 and File.exists?(shown)
    stop_supervised!(cache)

    # a source can have its own word for running with nothing to show
    {_pid, cache} =
      start_cache(agent, dir, window: 3, settings: current, unset_status: :albums_off)

    assert %{status: :albums_off, ready: 0} = Cache.stats(cache)
    # said at the start, where nothing changed to say it
    assert_receive {:stats, %{status: :albums_off}}
  end

  test "photos larger than max_bytes are still shown", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..4, &asset/1))
    {_pid, cache} = start_cache(agent, dir, max_bytes: 1)
    assert shown_once_each(cache, 4, fn -> :ok end)
  end

  # Whether it shows all of them before any comes round again, with each one
  # still on screen when the next is asked for. `check` runs between them.
  defp shown_once_each(cache, count, check) do
    {ids, _path} =
      Enum.map_reduce(1..count, nil, fn _, showing ->
        assert poll(fn ->
                 stats = Cache.stats(cache)
                 stats.ready > 0 and not stats.downloading?
               end)

        check.()
        {:ok, %{asset: %{id: id}, path: path}} = Cache.next(cache, nil, List.wrap(showing))
        {id, path}
      end)

    ids |> Enum.uniq() |> length() == count
  end

  test "a clip whose download crashes leaves the photo", %{tmp_dir: dir} do
    agent = Fake.start([%{asset(1) | live_photo_video_id: "crashes"}])
    {_pid, cache} = start_cache(agent, dir)
    wait_ready(1)
    assert {:ok, %{clip: nil, path: path}} = Cache.next(cache)
    assert Path.wildcard(Path.join(dir, "*.{jpg,mp4,part}")) == [path]
  end

  test "another source's photos go, but for the one on screen", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..4, &asset/1))
    {_pid, cache} = start_cache(agent, dir, label: "Immich")
    wait_ready(3)
    {:ok, shown} = Cache.next(cache)
    wait_ready(3)
    stop_supervised!(cache)

    # the other server doesn't answer, so there's nothing new to show
    {_pid, cache} = start_cache(Fake.start([], fail: :offline), dir, label: "iCloud")
    assert %{ready: 0} = Cache.stats(cache)
    assert Path.wildcard(Path.join(dir, "*.jpg")) == [shown.path]
    assert MapSet.size(seen(dir)) == 0

    assert :none = Cache.next(cache, nil, [shown.path])
    assert File.exists?(shown.path)
    assert :none = Cache.next(cache)
    refute File.exists?(shown.path)
  end

  test "the manifest brings the window back after a restart without network", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..4, &asset/1))
    {pid, cache} = start_cache(agent, dir)
    wait_ready(3)
    stop_supervised!(cache)
    refute Process.alive?(pid)

    # One photo got corrupted, and a stray file appeared.
    [broken | _] = dir |> Path.join("*.jpg") |> Path.wildcard()
    File.write!(broken, "not a jpeg")
    File.write!(Path.join(dir, "stray.part"), "x")

    offline = Fake.start([], fail: :offline)
    {_pid, cache} = start_cache(offline, dir)
    # the window is back before Immich has answered
    assert %{ready: 2} = Cache.stats(cache)
    assert_receive {:stats, %{status: :offline}}, 1_000
    refute File.exists?(broken)
    refute File.exists?(Path.join(dir, "stray.part"))
    assert {:ok, %{path: path}} = Cache.next(cache)
    assert File.exists?(path)
  end

  # ids of the photos on disk, and of those the pass has taken (seen.log)
  defp on_disk(dir),
    do:
      dir
      |> Path.join("*.jpg")
      |> Path.wildcard()
      |> MapSet.new(&(&1 |> Path.basename() |> String.split("-") |> hd()))

  defp seen(dir) do
    dir
    |> Path.join("seen.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> MapSet.new(&(&1 |> String.split("\t") |> hd()))
  end

  test "a restart carries on with the photos the pass hasn't shown", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..8, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 2)
    wait_ready(2)

    for _ <- 1..2 do
      {:ok, _} = Cache.next(cache)
      wait_ready(2)
    end

    taken = seen(dir)
    assert MapSet.size(taken) == 4
    stop_supervised!(cache)

    {_pid, cache} = start_cache(agent, dir, window: 2)
    await_stats(&(&1.status == :online))

    # every photo downloaded from here is one the pass hadn't taken
    downloaded =
      Enum.reduce(1..3, MapSet.new(), fn _, downloaded ->
        before = on_disk(dir)
        {:ok, _} = Cache.next(cache)

        # asked, not read from the reports: one sent before the restart's
        # window was full would end the wait with the download still to come
        assert poll(fn ->
                 stats = Cache.stats(cache)
                 stats.ready >= 2 and not stats.downloading?
               end)

        MapSet.union(downloaded, MapSet.difference(on_disk(dir), before))
      end)

    assert MapSet.size(downloaded) > 0
    assert MapSet.disjoint?(downloaded, taken)
  end

  test "a pass left with only a photo already on disk starts the next one", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..3, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 1)
    wait_ready(1)
    [on_disk] = dir |> on_disk() |> MapSet.to_list()
    stop_supervised!(cache)

    # after restarts, the pass has seen the other two; the one on disk is all that's left
    others = for n <- 1..3, "p#{n}" != on_disk, do: ["p#{n}", ?\t, Base.encode64("sum#{n}"), ?\n]
    File.write!(Path.join(dir, "seen.log"), others)

    {_pid, cache} = start_cache(agent, dir, window: 1)
    await_stats(&(&1.status == :online))
    assert {:ok, %{asset: %{id: ^on_disk}}} = Cache.next(cache)

    # a new pass begins, so the window refills with another photo (polled:
    # stats messages from before the restart may still be waiting)
    assert poll(fn -> Cache.stats(cache).ready == 1 end)
    assert {:ok, %{asset: %{id: next}}} = Cache.next(cache)
    refute next == on_disk
  end

  test "a photo whose download a restart cut short stays in the pass", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..3, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 1)
    wait_ready(1)

    gate = Fake.gate()
    Fake.set(agent, &Map.put(&1, :download_gate, gate))
    {:ok, %{asset: %{id: first}}} = Cache.next(cache)
    assert_receive :gate_waiting, 1_000

    # the download in flight isn't seen yet
    assert seen(dir) == MapSet.new([first])
    stop_supervised!(cache)
    Fake.set(agent, &Map.delete(&1, :download_gate))

    # after the restart, the two photos not shown yet come before any repeat
    {_pid, cache} = start_cache(agent, dir, window: 1)
    await_stats(&(&1.status == :online))
    assert {:ok, %{asset: %{id: ^first}}} = Cache.next(cache)

    rest =
      for _ <- 1..2 do
        assert poll(fn -> Cache.stats(cache).ready == 1 end)
        {:ok, %{asset: %{id: id}}} = Cache.next(cache)
        id
      end

    assert Enum.sort(rest) == ["p1", "p2", "p3"] -- [first]
  end

  test "a photo removed from the albums leaves the log; the rest stays", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..6, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 2, album_poll_ms: 20)
    wait_ready(2)
    {:ok, _} = Cache.next(cache)
    wait_ready(2)

    logged = seen(dir)
    assert MapSet.size(logged) == 3
    [gone | kept] = Enum.sort(logged)

    Fake.set(agent, fn s ->
      assets = Enum.reject(s.assets, &(&1.id == gone))
      %{s | assets: assets, album: %{s.album | asset_count: 5, updated_at: "t1"}}
    end)

    await_stats(&(&1.photos == 5))
    assert poll(fn -> not MapSet.member?(seen(dir), gone) end)
    # the pass hasn't rolled over: the other photos it took are still logged
    assert MapSet.subset?(MapSet.new(kept), seen(dir))
  end

  test "a pass shows every photo, then a new one starts", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..4, &asset/1))
    {_pid, cache} = start_cache(agent, dir, window: 1)
    wait_ready(1)

    shown =
      for _ <- 1..4 do
        {:ok, entry} = Cache.next(cache)
        wait_ready(1)
        entry.asset.id
      end

    assert Enum.sort(shown) == ["p1", "p2", "p3", "p4"]
    # the next pass has begun: the log holds only its photos
    assert MapSet.size(seen(dir)) < 4
  end

  test "albums are re-listed only when they change; removed photos go", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..3, &asset/1))
    test = self()
    Fake.set(agent, &Map.put(&1, :notify, test))
    {_pid, _cache} = start_cache(agent, dir, album_poll_ms: 20)
    wait_ready(3)
    for _ <- 1..3, do: assert_receive({:fake_call, :list_albums}, 1_000)
    assert Fake.calls(agent, :list_images) == 1

    Fake.set(agent, fn s ->
      %{s | assets: [asset(1), asset(2)], album: %{s.album | asset_count: 2, updated_at: "t1"}}
    end)

    await_stats(&(&1.photos == 2))
    assert Fake.calls(agent, :list_images) == 2
    assert jpgs(dir) == 2
    # a photo that's gone isn't remembered as seen
    refute MapSet.member?(seen(dir), "p3")
  end

  test "a photo removed from the album while on screen doesn't come round again",
       %{tmp_dir: dir} do
    # the album fits in the window, so shown photos are re-queued
    agent = Fake.start(Enum.map(1..2, &asset/1))
    {pid, cache} = start_cache(agent, dir, window: 5)
    wait_ready(2)

    {:ok, shown} = Cache.next(cache)
    gone = shown.asset.id

    # it leaves the album while on screen; the re-list can't drop it yet
    Fake.set(agent, fn s ->
      %{s | assets: Enum.reject(s.assets, &(&1.id == gone)), album: %{s.album | updated_at: "t1"}}
    end)

    send(pid, :poll_albums)
    await_stats(&(&1.photos == 1))

    ids = for _ <- 1..4, do: elem(Cache.next(cache), 1).asset.id
    refute gone in ids
    refute File.exists?(shown.path)
  end

  test "a preview in an unsupported format is skipped", %{tmp_dir: dir} do
    agent =
      Fake.start(Enum.map(1..3, &asset/1),
        formats: %{"p2" => {:error, {:unsupported_format, "image/webp"}}}
      )

    {_pid, cache} = start_cache(agent, dir)
    wait_ready(2)
    assert Cache.stats(cache).ready == 2
    ids = for _ <- 1..2, do: elem(Cache.next(cache), 1).asset.id
    refute "p2" in ids
  end

  test "a photo that can't be downloaded doesn't hold up the next passes", %{tmp_dir: dir} do
    agent =
      Fake.start(Enum.map(1..4, &asset/1),
        formats: %{"p2" => {:error, {:unsupported_format, "image/webp"}}}
      )

    {_pid, cache} = start_cache(agent, dir, window: 1)
    wait_ready(1)

    # three passes over the three good photos, each one downloaded anew
    ids =
      for _ <- 1..9 do
        {:ok, entry} = Cache.next(cache)
        wait_ready(1)
        entry.asset.id
      end

    assert ids |> Enum.frequencies() |> Map.values() |> Enum.sort() == [3, 3, 3]
    refute "p2" in ids
  end

  test "a download that times out doesn't make the cache go offline", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..3, &asset/1), formats: %{"p2" => {:error, :offline}})
    {_pid, cache} = start_cache(agent, dir)

    # every report on the way there, not only the last
    await_stats(fn stats ->
      assert stats.status != :offline
      stats.ready >= 2
    end)

    assert Cache.stats(cache).status == :online
    refute_receive {:stats, %{status: :offline}}, 100
  end

  test "a photo that keeps timing out doesn't stop the next passes", %{tmp_dir: dir} do
    keeps_failing(dir, {:error, :offline})
  end

  @tag :capture_log
  test "a photo whose download keeps crashing doesn't stop the next passes", %{tmp_dir: dir} do
    keeps_failing(dir, :raise)
  end

  # p2's download always fails as `failure`: the good photos still cycle,
  # pass after pass, and p2 is shown once its download works.
  defp keeps_failing(dir, failure) do
    agent = Fake.start(Enum.map(1..4, &asset/1), formats: %{"p2" => failure})
    {_pid, cache} = start_cache(agent, dir, window: 1)
    wait_ready(1)

    # three passes over the good photos, each downloaded anew
    ids =
      for _ <- 1..9 do
        assert poll(fn -> Cache.stats(cache).ready == 1 end)
        {:ok, %{asset: %{id: id}}} = Cache.next(cache)
        id
      end

    assert ids |> Enum.frequencies() |> Map.values() |> Enum.sort() == [3, 3, 3]

    # nothing is left of the failed downloads
    assert poll(fn -> Path.wildcard(Path.join(dir, "*.part")) == [] end)

    # and each pass tries it again: once it downloads, it's shown
    Fake.set(agent, &%{&1 | formats: %{}})

    ids =
      for _ <- 1..8 do
        assert poll(fn -> Cache.stats(cache).ready == 1 end)
        {:ok, %{asset: %{id: id}}} = Cache.next(cache)
        id
      end

    assert "p2" in ids
  end

  @tag :capture_log
  test "while downloads fail, the photos on disk keep cycling", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..12, &asset/1))
    {pid, cache} = start_cache(agent, dir, download_retry_ms: 60_000)
    wait_ready(3)

    failing = Map.new(1..12, &{"p#{&1}", {:error, :offline}})
    Fake.set(agent, &%{&1 | formats: failing})
    {:ok, _first} = Cache.next(cache)
    assert poll(fn -> :sys.get_state(pid).paused? end)

    shown = for _ <- 1..7, do: elem(Cache.next(cache), 1).asset.id
    assert Enum.uniq(shown) |> length() == 3
    assert Enum.take(shown, 3) == Enum.slice(shown, 3, 3)
  end

  # Every download fails as `failure`, and the test hears of each try.
  defp all_fail(failure) do
    agent = Fake.start(Enum.map(1..4, &asset/1), formats: Map.new(1..4, &{"p#{&1}", failure}))
    test = self()
    Fake.set(agent, &Map.put(&1, :notify, test))
    agent
  end

  for failure <- [{:error, :offline}, :raise] do
    @failure failure

    @tag :capture_log
    test "after a failed download (#{inspect(failure)}) the next waits", %{tmp_dir: dir} do
      agent = all_fail(@failure)
      {pid, cache} = start_cache(agent, dir, download_retry_ms: 60_000)
      assert_receive {:fake_call, :download}, 1_000

      # the slideshow asking for a photo doesn't cut that short
      assert Cache.next(cache) == :none
      refute_receive {:fake_call, :download}, 100

      # a look at the albums does: the server answers
      Fake.set(agent, &%{&1 | formats: %{}})
      send(pid, :poll_albums)
      wait_ready(3)
    end

    @tag :capture_log
    test "while downloads fail (#{inspect(failure)}) the waits double", %{tmp_dir: dir} do
      agent = all_fail(@failure)
      {pid, _cache} = start_cache(agent, dir, download_retry_ms: 5)

      # up to backoff_max_ms, and it doesn't give up
      for _ <- 1..6, do: assert_receive({:fake_call, :download}, 1_000)
      assert :sys.get_state(pid).retry_ms == 40

      Fake.set(agent, &%{&1 | formats: %{}})
      wait_ready(3)
      assert :sys.get_state(pid).retry_ms == 5
    end
  end

  test "a poll that comes due while the photos are listed isn't the last", %{tmp_dir: dir} do
    agent = Fake.start([asset(1)])
    gate = Fake.gate()
    Fake.set(agent, &Map.put(&1, :list_gate, gate))
    {pid, _cache} = start_cache(agent, dir, album_poll_ms: 50)
    assert_receive :gate_waiting, 1_000
    assert poll(fn -> :sys.get_state(pid).timer == nil end)

    test = self()
    Fake.set(agent, &Map.put(&1, :notify, test))
    Fake.release(gate)
    assert_receive {:fake_call, :list_images}, 1_000
    assert_receive {:fake_call, :list_albums}, 1_000
  end

  test "an exception from the Immich side counts as offline, not a crash", %{tmp_dir: dir} do
    agent = Fake.start([asset(1)])
    Fake.set(agent, &Map.put(&1, :raise, true))
    {pid, _cache} = start_cache(agent, dir)

    assert_receive {:stats, %{status: :offline}}, 1_000
    assert Process.alive?(pid)
    Fake.set(agent, &Map.put(&1, :raise, false))
    await_stats(&(&1.ready == 1))
  end

  test "a revoked key is reported", %{tmp_dir: dir} do
    agent = Fake.start([asset(1)], fail: :invalid_key)
    {_pid, cache} = start_cache(agent, dir)
    assert_receive {:stats, %{status: :invalid_key}}
    assert Cache.stats(cache).status == :invalid_key
  end

  # -- Only photos that fit the screen --

  @landscape {1280, 800}
  @portrait {800, 1280}

  defp tall(n), do: %{asset(n) | width: 3, height: 4}

  defp await_ready(cache),
    do: assert(poll(fn -> match?(%{ready: n} when n > 0, Cache.stats(cache)) end))

  defp next_id(cache, screen) do
    await_ready(cache)
    {:ok, %{asset: %{id: id}}} = Cache.next(cache, screen)
    id
  end

  test "with a screen, the window holds only photos that fit", %{tmp_dir: dir} do
    agent = Fake.start(Enum.map(1..4, &asset/1) ++ Enum.map(5..8, &tall/1))
    {_pid, cache} = start_cache(agent, dir, window: 2)
    wait_ready(2)

    # none fits yet, or one just came
    Cache.next(cache, @portrait)
    await_ready(cache)

    ids = for _ <- 1..8, do: next_id(cache, @portrait)
    assert ids |> Enum.uniq() |> Enum.sort() == ~w(p5 p6 p7 p8)
  end

  test "turned, the photo on screen stays until one that fits is there", %{tmp_dir: dir} do
    agent = Fake.start([asset(1), asset(2), tall(3)])
    {_pid, cache} = start_cache(agent, dir, window: 5)
    wait_ready(3)
    {:ok, shown} = Cache.next(cache, @landscape)
    assert shown.asset.id in ~w(p1 p2)
    # the portrait photo made way
    assert poll(fn -> jpgs(dir) == 2 end)

    gate = Fake.gate()
    Fake.set(agent, &Map.put(&1, :download_gate, gate))
    assert :none = Cache.next(cache, @portrait)
    assert_receive :gate_waiting
    assert :none = Cache.next(cache, @portrait)
    assert File.exists?(shown.path)

    Fake.release(gate)
    await_stats(&(&1.ready == 1 and not &1.downloading?))
    assert {:ok, %{asset: %{id: "p3"}}} = Cache.next(cache, @portrait)
    # the only one that fits: it stays
    assert {:ok, %{asset: %{id: "p3"}}} = Cache.next(cache, @portrait)

    # and back again
    assert :none = Cache.next(cache, @landscape)
    await_ready(cache)
    assert next_id(cache, @landscape) in ~w(p1 p2)
  end

  test "the photo on screen keeps its file when the frame is turned", %{tmp_dir: dir} do
    # the album fits in the window, so the photo on screen is back in it
    agent = Fake.start([asset(1), asset(2), tall(3), tall(4)])
    {_pid, cache} = start_cache(agent, dir, window: 5)
    wait_ready(4)

    {:ok, shown} = Cache.next(cache, @landscape)
    {:ok, ready} = Cache.next(cache, @landscape, [shown.path])
    assert [shown.asset.id, ready.asset.id] |> Enum.sort() == ~w(p1 p2)

    # the one made ready doesn't fit now, and isn't shown
    Cache.next(cache, @portrait, [shown.path])
    await_ready(cache)
    assert {:ok, %{asset: %{id: id}}} = Cache.next(cache, @portrait, [shown.path])
    assert id in ~w(p3 p4)
    assert File.exists?(shown.path)
  end

  test "photos of any shape when none fits, or none that does downloads", %{tmp_dir: dir} do
    agent = Fake.start([asset(1), asset(2)])
    {_pid, cache} = start_cache(agent, dir)
    wait_ready(2)
    ids = for _ <- 1..4, do: next_id(cache, @portrait)
    assert Enum.sort(Enum.uniq(ids)) == ~w(p1 p2)

    agent =
      Fake.start([asset(1), asset(2), tall(3)],
        formats: %{"p3" => {:error, {:unsupported_format, "image/webp"}}}
      )

    {_pid, cache} = start_cache(agent, Path.join(dir, "b"))
    wait_ready(2)
    ids = for _ <- 1..4, do: next_id(cache, @portrait)
    assert Enum.sort(Enum.uniq(ids)) == ~w(p1 p2)
  end

  test "offline, photos that fit come first and the rest aren't deleted", %{tmp_dir: dir} do
    agent = Fake.start([asset(1), asset(2), tall(3)])
    {_pid, cache} = start_cache(agent, dir)
    wait_ready(3)
    stop_supervised!(cache)

    offline = Fake.start([], fail: :offline)
    {_pid, cache} = start_cache(offline, dir)
    assert_receive {:stats, %{status: :offline, ready: 3}}, 1_000

    assert {:ok, %{asset: %{id: "p3"}}} = Cache.next(cache, @portrait)
    assert {:ok, %{asset: %{id: "p3"}}} = Cache.next(cache, @portrait)
    {:ok, %{asset: %{id: first}}} = Cache.next(cache, @landscape)
    {:ok, %{asset: %{id: second}}} = Cache.next(cache, @landscape)
    assert Enum.sort([first, second]) == ~w(p1 p2)
    assert jpgs(dir) == 3
  end
end
