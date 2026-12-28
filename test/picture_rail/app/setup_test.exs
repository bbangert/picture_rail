defmodule PictureRail.App.SetupTest do
  use ExUnit.Case, async: true

  alias PictureRail.App.Setup, as: Controller
  alias PictureRail.Settings
  alias PictureRail.Settings.Watcher
  alias PictureRail.Setup.Secret

  @moduletag :tmp_dir

  @immich %{
    "url" => "https://photos.example.com",
    "api_key" => "secret-key",
    "album_ids" => ["a1"]
  }

  defp deps(map) do
    {:ok, settings} = Settings.parse(map)
    # what the settings watcher has, when a save asks it
    Process.put(:saved_settings, settings)
    configured = %{photo_source: Settings.enabled(settings) != [], home_assistant: false}
    %{settings: %{settings: Settings.public(settings), configured: configured}}
  end

  # Runs the work in a task (as the app does) and records what it's given.
  defp callbacks(opts \\ []) do
    test = self()
    settings = Process.get(:saved_settings, Settings.defaults())

    %{
      run: fn fun -> Task.async(fun) end,
      stored: fn name ->
        send(test, {:stored, name})
        Keyword.get(opts, :stored, @immich)
      end,
      save:
        Keyword.get(opts, :save, fn change ->
          # as PictureRail.Settings.Watcher.update/2 runs it
          with {:ok, values} <- change.(settings) do
            send(test, {:save, values})
            :ok
          end
        end),
      join: fn ssid, password, hidden? ->
        send(test, {:join, ssid, password, hidden?})
        Keyword.get(opts, :join, :ok)
      end,
      wifi_watch: fn ->
        send(test, :wifi_watch)
        :ok
      end
    }
  end

  defp open(section, deps, callbacks),
    do: Controller.open(section, Controller.init(nil, deps), deps, callbacks)

  # The task's reply, handed to the controller as Solve would.
  defp settle(state, callbacks \\ callbacks()) do
    receive do
      {ref, _result} = message when is_reference(ref) ->
        Controller.task_reply(message, state, callbacks)
    after
      5_000 -> flunk("no task reply")
    end
  end

  defp exposed(state, deps), do: Controller.expose(state, deps, nil)

  test "edits: set, toggle, steps within bounds, choices" do
    deps = deps(%{})
    state = open(:display, deps, callbacks())
    interval = {"slideshow", "interval_ms"}

    state = Controller.step({interval, 1}, state)
    assert state.draft[interval] == 7_000

    state =
      Enum.reduce(1..10, state, fn _, s -> Controller.step({{"slideshow", "fade_ms"}, -1}, s) end)

    assert state.draft[{"slideshow", "fade_ms"}] == 0

    state = Controller.toggle({"cache", "include_live_photos"}, state, deps, callbacks())
    assert state.draft[{"cache", "include_live_photos"}] == false

    # not a field of this section: ignored
    assert Controller.set({{"photo_source", "url"}, "x"}, state) == state
    assert exposed(state, deps).busy?
  end

  test "opening the photo source loads its choices with the stored credentials" do
    # before opening: the load starts at once
    Req.Test.stub(PictureRail.Immich.Source, fn conn ->
      Req.Test.json(conn, [%{"id" => "a1", "albumName" => "Frame", "assetCount" => 2}])
    end)

    deps = deps(%{"photo_sources" => %{"immich" => @immich}})
    state = open(:photo_source, deps, callbacks())
    id = {"photo_source", "album_ids"}
    assert state.choices[id] == :loading
    assert exposed(state, deps).busy?

    state = settle(state)
    assert_received {:stored, {"photo_source", "immich"}}
    assert {:ok, [{"a1", "Frame (2 photos)"}]} = state.choices[id]

    # a choice is saved as it's picked
    state = Controller.toggle_choice({id, "a2"}, state, deps, callbacks())
    assert state.draft[id] == ["a1", "a2"]
    state = settle(state)
    assert_received {:save, %{"photo_source" => saved}}
    assert %{"album_ids" => ["a1", "a2"], "url" => "https://photos.example.com"} = saved
    assert state.errors == %{}

    state = Controller.toggle_choice({id, "a1"}, state, deps, callbacks()) |> settle()
    assert state.draft[id] == ["a2"]
    assert_received {:save, %{"photo_source" => %{"album_ids" => []}}}

    # the list is the saved server's, whatever is typed since
    typed = Controller.set({{"photo_source", "url"}, "https://other.example.com"}, state)
    picked = Controller.toggle_choice({id, "a3"}, typed, deps, callbacks()) |> settle()
    assert picked.draft[{"photo_source", "url"}] == "https://other.example.com"
    assert_received {:save, %{"photo_source" => %{"url" => "https://photos.example.com"}}}
  end

  describe "a switch is saved as it's flipped" do
    test "by itself: what else is unsaved stays so" do
      deps = deps(%{})
      interval = {"slideshow", "interval_ms"}
      zoom = {"slideshow", "zoom"}

      state = open(:display, deps, callbacks())
      state = Controller.step({interval, 1}, state)
      state = Controller.toggle(zoom, state, deps, callbacks())
      assert state.draft[zoom] == true
      assert exposed(state, deps).busy?
      refute exposed(state, deps).saving?

      state = settle(state)
      assert_received {:save, %{"slideshow" => %{"zoom" => true, "interval_ms" => 6_000}}}
      assert state.pending == %{}
      assert state.message == nil
      assert state.draft[interval] == 7_000

      # and it's part of what's saved from here on
      later = deps(%{"slideshow" => %{"zoom" => true}})
      assert exposed(state, later).busy?
      assert Controller.discard(nil, state, later).draft[zoom] == true
      refute exposed(Controller.discard(nil, state, later), later).busy?
    end

    test "a source that isn't set up waits for SAVE, as a toggle that guards a key does" do
      deps = deps(%{})
      state = open(:photo_source, deps, callbacks())
      state = Controller.toggle({"photo_source", "enabled"}, state, deps, callbacks())
      assert state.draft[{"photo_source", "enabled"}] == false
      assert state.pending == %{}

      state = open(:home_assistant, deps, callbacks())
      state = Controller.toggle({"home_assistant", "ssl_verify"}, state, deps, callbacks())
      assert state.draft[{"home_assistant", "ssl_verify"}] == false
      assert state.pending == %{}

      # joining a network is no setting
      state = Controller.wifi_other(nil, open(:wifi, deps, callbacks()))
      state = Controller.toggle({"wifi", "secured"}, state, deps, callbacks())
      assert state.draft[{"wifi", "secured"}] == false
      assert state.pending == %{}
      refute_received {:save, _}
    end

    test "one that fails is marked, and stays flipped for SAVE" do
      deps = deps(%{})
      zoom = {"slideshow", "zoom"}
      failing = callbacks(save: fn _change -> {:error, ["the file can't be written"]} end)

      state = open(:display, deps, callbacks())
      state = Controller.toggle(zoom, state, deps, failing) |> settle()
      assert state.draft[zoom] == true
      assert state.errors == %{zoom => "not saved"}
      assert state.message == {:error, "Not saved: the file can't be written"}
      assert exposed(state, deps).busy?

      # flipping it again tries again
      state = Controller.toggle(zoom, state, deps, callbacks()) |> settle()
      assert state.errors == %{}
      assert_received {:save, %{"slideshow" => %{"zoom" => false}}}
    end

    test "writes are made one at a time, in the order they were asked for" do
      deps = deps(%{})
      zoom = {"slideshow", "zoom"}
      blur = {"slideshow", "blur"}

      state = open(:display, deps, callbacks())
      state = Controller.toggle(zoom, state, deps, callbacks())
      state = Controller.toggle(blur, state, deps, callbacks())
      state = Controller.toggle(zoom, state, deps, callbacks())
      state = Controller.toggle(zoom, state, deps, callbacks())
      state = Controller.save(nil, state, deps, callbacks())
      state = Controller.toggle(blur, state, deps, callbacks())

      # the first is on its way; of the flips of one switch that wait,
      # only the last is written
      assert [{:switch, {_, {:field, ^zoom}}, {_, true}}] = Map.values(state.pending)

      assert [
               {:switch, _, {{:field, ^zoom}, true}, _},
               {:save, %{^blur => true, ^zoom => true}},
               {:switch, _, {{:field, ^blur}, false}, _}
             ] = state.queue

      assert exposed(state, deps).saving?
      assert_receive {:save, %{"slideshow" => %{"zoom" => true, "blur" => false}}}, 5_000
      refute_received {:save, _}

      # each starts when the one before has answered
      state = settle(state)
      assert_receive {:save, %{"slideshow" => %{"zoom" => true}}}, 5_000
      refute_received {:save, _}
      state = settle(state)
      assert Map.values(state.pending) == [:save]
      # as it was when SAVE was tapped
      assert_receive {:save, %{"slideshow" => %{"zoom" => true, "blur" => true}}}, 5_000
      state = settle(state)
      assert state.message == {:ok, "Saved"}
      assert_receive {:save, %{"slideshow" => %{"blur" => false}}}, 5_000
      state = settle(state)
      assert state.pending == %{} and state.queue == []
      assert state.base == state.draft
    end

    test "SAVE writes the draft it was tapped on, not what was changed while it waited" do
      deps = deps(%{})
      interval = {"slideshow", "interval_ms"}

      state = open(:display, deps, callbacks())
      state = Controller.toggle({"slideshow", "zoom"}, state, deps, callbacks())
      state = Controller.step({interval, 1}, state)
      state = Controller.save(nil, state, deps, callbacks())
      state = Controller.step({interval, 1}, state)
      assert_receive {:save, %{"slideshow" => %{"zoom" => true, "interval_ms" => 6_000}}}, 5_000

      state = settle(state)
      assert_receive {:save, %{"slideshow" => %{"interval_ms" => 7_000}}}, 5_000
      state = settle(state)
      assert state.message == {:ok, "Saved"}
      assert state.draft[interval] == 8_000
      assert state.base[interval] == 7_000
    end

    test "a switch that failed and then was saved is no longer marked" do
      deps = deps(%{})
      zoom = {"slideshow", "zoom"}
      blur = {"slideshow", "blur"}
      failing = callbacks(save: fn _change -> {:error, "no room"} end)

      state = open(:display, deps, callbacks())
      state = Controller.toggle(blur, state, deps, failing) |> settle(failing)
      # flipped again before the first try has answered
      state = Controller.toggle(zoom, state, deps, failing)
      state = Controller.toggle(zoom, state, deps, failing)
      assert state.errors == %{blur => "not saved"}

      state = settle(state)
      assert state.errors == %{blur => "not saved", zoom => "not saved"}
      state = settle(state)
      # the other one's is left
      assert state.errors == %{blur => "not saved"}
      assert {:error, "Not saved: " <> _} = state.message

      state = Controller.toggle(blur, state, deps, callbacks()) |> settle()
      assert state.errors == %{}
      assert state.message == nil
    end

    test "a choice saved doesn't unmark another of its list that wasn't" do
      Req.Test.stub(PictureRail.Immich.Source, fn conn -> Req.Test.json(conn, []) end)
      deps = deps(%{"photo_sources" => %{"immich" => @immich}})
      id = {"photo_source", "album_ids"}
      failing = callbacks(save: fn _change -> {:error, "no room"} end)

      state = open(:photo_source, deps, callbacks()) |> settle()
      state = Controller.toggle_choice({id, "a2"}, state, deps, failing)
      state = Controller.toggle_choice({id, "a3"}, state, deps, failing)
      state = state |> settle() |> settle()
      assert state.errors == %{id => "not saved"}
      assert_received {:save, %{"photo_source" => %{"album_ids" => ["a1", "a3"]}}}
      assert {:error, "Not saved: no room"} = state.message

      # nor does picking another: a2 still isn't saved
      state = Controller.toggle_choice({id, "a4"}, state, deps, callbacks())
      assert state.errors == %{id => "not saved"}
      state = settle(state)
      assert state.errors == %{id => "not saved"}

      # a2 again, and saved: nothing is left to say
      state = Controller.toggle_choice({id, "a2"}, state, deps, failing)
      assert state.errors == %{}

      state =
        Controller.toggle_choice({id, "a2"}, state, deps, callbacks()) |> settle() |> settle()

      assert state.errors == %{}
      assert state.message == nil
    end

    test "a choice isn't saved to a connection its list isn't of" do
      Req.Test.stub(PictureRail.Immich.Source, fn conn ->
        Req.Test.json(conn, [%{"id" => "a1", "albumName" => "Frame", "assetCount" => 2}])
      end)

      deps = deps(%{"photo_sources" => %{"immich" => @immich}})
      id = {"photo_source", "album_ids"}
      state = open(:photo_source, deps, callbacks()) |> settle()

      # the key changed from the web page since: the address is the same,
      # and nothing here shows it
      {:ok, now} =
        Settings.parse(%{"photo_sources" => %{"immich" => %{@immich | "api_key" => "another"}}})

      Process.put(:saved_settings, now)
      picked = Controller.toggle_choice({id, "a2"}, state, deps, callbacks()) |> settle()
      refute_received {:save, _}
      assert picked.errors == %{id => "not saved"}
      assert {:error, "Not saved: It was changed elsewhere" <> _} = picked.message
      # neither the key nor anything made of it is shown
      refute inspect(exposed(picked, deps)) =~ "secret-key"
    end

    test "closing, or opening something else, still writes what was flipped" do
      deps = deps(%{})
      zoom = {"slideshow", "zoom"}
      blur = {"slideshow", "blur"}

      state = open(:display, deps, callbacks())
      state = Controller.toggle(zoom, state, deps, callbacks())
      state = Controller.toggle(blur, state, deps, callbacks())
      state = Controller.save(nil, state, deps, callbacks())
      closed = Controller.close(nil, state)
      assert closed.section == nil and closed.draft == %{}
      refute exposed(closed, deps).busy?
      # the SAVE that waited was the editor's
      assert [{:switch, _, _, _}] = closed.queue

      assert_receive {:save, %{"slideshow" => %{"zoom" => true}}}, 5_000
      closed = settle(closed)
      assert_receive {:save, %{"slideshow" => %{"blur" => true}}}, 5_000
      closed = settle(closed)
      assert closed.pending == %{} and closed.queue == []
      assert closed.message == nil

      # through the Wi-Fi screens too
      state = open(:display, deps, callbacks())
      state = Controller.toggle(zoom, state, deps, callbacks())
      state = Controller.toggle(blur, state, deps, callbacks())
      wifi = Controller.open(:wifi, state, deps, callbacks())
      wifi = Controller.wifi_other(nil, wifi)
      wifi = Controller.wifi_list(nil, wifi, deps, callbacks())
      assert wifi.draft == %{{"wifi", "mode"} => :list}
      assert_receive {:save, %{"slideshow" => %{"zoom" => true}}}, 5_000
      wifi = settle(wifi)
      assert_receive {:save, %{"slideshow" => %{"blur" => true}}}, 5_000
      assert settle(wifi).pending == %{}
    end

    test "a SAVE of an editor that was left holds the next write till it has answered" do
      deps = deps(%{})
      zoom = {"slideshow", "zoom"}

      state = open(:display, deps, callbacks())
      state = Controller.step({{"slideshow", "interval_ms"}, 1}, state)
      state = Controller.save(nil, state, deps, callbacks())
      assert_receive {:save, %{"slideshow" => %{"interval_ms" => 7_000}}}, 5_000
      state = Controller.discard(nil, state, deps)
      state = Controller.toggle(zoom, state, deps, callbacks())
      assert Map.values(state.pending) == [:left_save]
      refute_received {:save, _}

      state = settle(state)
      # not this editor's to report
      assert state.message == nil
      assert_receive {:save, %{"slideshow" => %{"zoom" => true}}}, 5_000
      assert settle(state).pending == %{}
    end

    test "another source's tab and back: one on its way is still shown flipped" do
      sources = %{"immich" => @immich, "uploads" => %{"enabled" => false}}
      deps = deps(%{"photo_sources" => sources})
      Req.Test.stub(PictureRail.Immich.Source, fn conn -> Req.Test.json(conn, []) end)
      enabled = {"photo_source", "enabled"}

      state = open(:photo_source, deps, callbacks()) |> settle()
      uploads = Controller.set_type("uploads", state, deps, callbacks())
      on = Controller.toggle(enabled, uploads, deps, callbacks())

      assert_receive {:save, %{"photo_source" => %{"type" => "uploads", "enabled" => true}}},
                     5_000

      # the settings this has are still those from before it; Immich's
      # own switch isn't the one that was flipped
      away = Controller.set_type("immich", on, deps, callbacks())
      assert away.draft[enabled] == true
      assert away.base[enabled] == true
      back = Controller.set_type("uploads", away, deps, callbacks())
      assert back.draft[enabled] == true
      # not taken as saved before it is
      assert back.base[enabled] == false

      # both answers (the albums asked for on the way, and the switch)
      back = back |> settle() |> settle()
      assert back.pending == %{}
      assert back.base[enabled] == true
      assert back.errors == %{}
    end

    test "one that fails after its source's tab was left says so, and marks nothing" do
      sources = %{"immich" => @immich, "uploads" => %{"enabled" => false}}
      deps = deps(%{"photo_sources" => sources})
      Req.Test.stub(PictureRail.Immich.Source, fn conn -> Req.Test.json(conn, []) end)
      failing = callbacks(save: fn _change -> :nonsense end)

      state = open(:photo_source, deps, callbacks()) |> settle()
      uploads = Controller.set_type("uploads", state, deps, callbacks())
      on = Controller.toggle({"photo_source", "enabled"}, uploads, deps, failing)
      away = Controller.set_type("immich", on, deps, callbacks()) |> settle() |> settle()
      assert away.pending == %{}
      assert away.errors == %{}
      assert away.message == {:error, "Not saved: Unexpected: :nonsense"}
    end

    test "DISCARD keeps one that is on its way, and doesn't take it as saved" do
      deps = deps(%{})
      zoom = {"slideshow", "zoom"}
      interval = {"slideshow", "interval_ms"}
      failing = callbacks(save: fn _change -> {:error, "no room"} end)

      state = open(:display, deps, callbacks())
      state = Controller.step({interval, 1}, state)
      state = Controller.toggle(zoom, state, deps, failing)
      state = Controller.discard(nil, state, deps)
      assert state.draft[interval] == 6_000
      assert state.draft[zoom] == true
      assert state.base[zoom] == false
      assert map_size(state.pending) == 1

      # it failed: still to be saved, and SAVE does
      state = settle(state)
      assert state.pending == %{}
      assert state.errors == %{zoom => "not saved"}
      assert state.message == {:error, "Not saved: no room"}
      assert exposed(state, deps).busy?
      saved = Controller.save(nil, state, deps, callbacks()) |> settle()
      assert saved.message == {:ok, "Saved"}
      assert_received {:save, %{"slideshow" => %{"zoom" => true}}}
    end

    test "a choice from a list loaded with another address isn't the saved server's" do
      Req.Test.stub(PictureRail.Immich.Source, fn conn ->
        Req.Test.json(conn, [%{"id" => "a1", "albumName" => "Frame", "assetCount" => 2}])
      end)

      deps = deps(%{"photo_sources" => %{"immich" => @immich}})
      id = {"photo_source", "album_ids"}
      state = open(:photo_source, deps, callbacks()) |> settle()

      typed = Controller.set({{"photo_source", "url"}, "https://other.example.com"}, state)
      typed = put_in(typed.draft[{"photo_source", "api_key"}], %Secret{value: "its-key"})
      other = Controller.load_choices(id, typed, deps, callbacks()) |> settle()
      # DISCARD puts the saved address back, and the list is still the other one's
      back = Controller.discard(nil, other, deps)
      assert back.draft[{"photo_source", "url"}] == "https://photos.example.com"
      assert {:ok, _} = back.choices[id]
      picked = Controller.toggle_choice({id, "b1"}, back, deps, callbacks())
      assert picked.draft[id] == ["a1", "b1"]
      assert picked.pending == %{} and picked.queue == []

      # loaded again, it's the saved server's
      own = Controller.load_choices(id, back, deps, callbacks()) |> settle()
      picked = Controller.toggle_choice({id, "a2"}, own, deps, callbacks()) |> settle()
      assert_received {:save, %{"photo_source" => %{"album_ids" => ["a1", "a2"]}}}
      assert picked.pending == %{}
    end
  end

  test "each photo source is edited on its own, and turned on and off" do
    sources = %{"immich" => @immich, "uploads" => %{"enabled" => false}}
    deps = deps(%{"photo_sources" => sources})
    Req.Test.stub(PictureRail.Immich.Source, fn conn -> Req.Test.json(conn, []) end)
    enabled = {"photo_source", "enabled"}

    # opens on the one that is turned on
    state = open(:photo_source, deps, callbacks()) |> settle()
    assert state.draft[{"photo_source", "type"}] == "immich"
    assert state.draft[enabled] == true

    # another source: what's saved of it, and nothing to load for it
    uploads = Controller.set_type("uploads", state, deps, callbacks())
    assert uploads.draft == %{{"photo_source", "type"} => "uploads", enabled => false}
    assert uploads.pending == %{}
    refute exposed(uploads, deps).busy?

    # turning it on saves that
    on = Controller.toggle(enabled, uploads, deps, callbacks())
    assert exposed(on, deps).busy?
    on = settle(on)
    assert_received {:save, %{"photo_source" => %{"type" => "uploads", "enabled" => true}}}
    assert on.message == nil
    saved = Controller.save(nil, on, deps, callbacks()) |> settle()
    assert_received {:save, %{"photo_source" => %{"type" => "uploads", "enabled" => true}}}
    assert saved.message == {:ok, "Saved"}

    # discarding stays with the source being edited
    assert Controller.discard(nil, on, deps).draft == uploads.draft

    # one that isn't set up has no saved key to load albums with
    icloud = Controller.set_type("icloud", state, deps, callbacks())
    assert icloud.draft[{"photo_source", "type"}] == "icloud"
    assert icloud.pending == %{}

    # back to the first: its saved settings, not a blank form
    back = Controller.set_type("immich", uploads, deps, callbacks()) |> settle()
    assert back.draft[{"photo_source", "url"}] == "https://photos.example.com"
    assert_received {:stored, {"photo_source", "immich"}}

    assert Controller.set_type("flickr", state, deps, callbacks()) == state
  end

  test "a result for an editor that moved on is dropped" do
    deps = deps(%{"photo_sources" => %{"immich" => @immich}})
    Req.Test.stub(PictureRail.Immich.Source, fn conn -> Req.Test.json(conn, []) end)
    _loading = open(:photo_source, deps, callbacks())
    moved_on = open(:display, deps, callbacks())

    receive do
      {ref, _} = message when is_reference(ref) ->
        assert Controller.task_reply(message, moved_on) == moved_on
    after
      5_000 -> flunk("no task reply")
    end
  end

  test "save sends only typed secrets, and errors land on their fields" do
    deps = deps(%{"photo_sources" => %{"immich" => @immich}})
    state = open(:home_assistant, deps, callbacks())
    state = Controller.set({{"home_assistant", "url"}, "http://ha"}, state)

    state = Controller.save(nil, state, deps, callbacks())
    assert exposed(state, deps).saving?
    state = settle(state)
    assert_received {:save, %{"home_assistant" => values}}
    assert values == %{"url" => "http://ha", "ssl_verify" => true}
    assert state.message == {:ok, "Saved"}

    typed = Controller.set({{"home_assistant", "token"}, %Secret{value: "tok"}}, state)
    typed = Controller.save(nil, typed, deps, callbacks()) |> settle()
    assert_received {:save, %{"home_assistant" => %{"token" => "tok"}}}
    # saved: the typed secret leaves the draft
    refute Map.has_key?(typed.draft, {"home_assistant", "token"})
  end

  test "save against a real watcher: errors mapped, success written", %{tmp_dir: dir} do
    path = Path.join(dir, "picture_rail.json")
    name = :"watcher_#{System.unique_integer([:positive])}"
    start_supervised!({Watcher, path: path, name: name, notify: fn _, _ -> :ok end})
    cbs = callbacks(save: &Watcher.update(&1, name))
    deps = deps(%{})

    state = open(:home_assistant, deps, cbs)
    state = Controller.set({{"home_assistant", "url"}, "ha.lan"}, state)
    state = Controller.save(nil, state, deps, cbs) |> settle()

    assert state.errors == %{
             {"home_assistant", "url"} => "must start with http:// or https://",
             {"home_assistant", "token"} => "is required"
           }

    assert state.message == {:error, "Check the fields marked"}
    refute File.exists?(path)

    state = Controller.set({{"home_assistant", "url"}, "http://ha.lan"}, state)
    refute Map.has_key?(state.errors, {"home_assistant", "url"})
    state = Controller.set({{"home_assistant", "token"}, %Secret{value: "tok"}}, state)
    state = Controller.save(nil, state, deps, cbs) |> settle()
    assert state.message == {:ok, "Saved"}
    assert Watcher.current(name).home_assistant.token == "tok"
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
  end

  test "switches and SAVE against a real watcher: each keeps what the ones before wrote",
       %{tmp_dir: dir} do
    path = Path.join(dir, "picture_rail.json")
    name = :"watcher_#{System.unique_integer([:positive])}"
    start_supervised!({Watcher, path: path, name: name, notify: fn _, _ -> :ok end})
    test = self()

    # what the file has after each write, read before the next one starts
    cbs =
      callbacks(
        save: fn change ->
          result = Watcher.update(change, name)

          send(
            test,
            {:written, path |> File.read!() |> Jason.decode!() |> Map.fetch!("slideshow")}
          )

          result
        end
      )

    deps = deps(%{})

    state = open(:display, deps, cbs)
    state = Controller.toggle({"slideshow", "zoom"}, state, deps, cbs)
    state = Controller.step({{"slideshow", "interval_ms"}, 1}, state)
    state = Controller.toggle({"slideshow", "blur"}, state, deps, cbs)
    state = Controller.save(nil, state, deps, cbs)
    state = Controller.toggle({"slideshow", "zoom"}, state, deps, cbs)
    state = Enum.reduce(1..4, state, fn _, state -> settle(state, cbs) end)

    assert_received {:written, %{"zoom" => true, "blur" => false, "interval_ms" => 6_000}}
    assert_received {:written, %{"zoom" => true, "blur" => true, "interval_ms" => 6_000}}
    assert_received {:written, %{"zoom" => true, "blur" => true, "interval_ms" => 7_000}}
    assert_received {:written, %{"zoom" => false, "blur" => true, "interval_ms" => 7_000}}
    refute_received {:written, _}
    assert state.message == {:ok, "Saved"}
    assert state.pending == %{} and state.queue == []
    assert state.errors == %{}
  end

  test "a key typed while SAVE waited is still to be saved when it has answered" do
    deps = deps(%{})
    token = {"home_assistant", "token"}

    state = open(:home_assistant, deps, callbacks())
    state = Controller.set({{"home_assistant", "url"}, "http://ha.lan"}, state)
    state = Controller.set({token, %Secret{value: "first"}}, state)
    state = Controller.save(nil, state, deps, callbacks())
    typed = Controller.set({token, %Secret{value: "second"}}, state)

    # the one that was written shows as set; the newer one stays typed
    assert settle(state).draft[token] == nil
    assert_received {:save, %{"home_assistant" => %{"token" => "first"}}}

    assert Controller.task_reply({hd(Map.keys(typed.pending)), :ok}, typed).draft[token] ==
             %Secret{value: "second"}
  end

  test "test runs the source's check with the draft" do
    deps = deps(%{"photo_sources" => %{"immich" => @immich}})

    Req.Test.stub(PictureRail.Immich.Source, fn conn ->
      conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{})
    end)

    # opening loads the albums first
    state = open(:photo_source, deps, callbacks()) |> settle()
    assert state.choices[{"photo_source", "album_ids"}] == {:error, "API key rejected"}

    state = Controller.test(nil, state, deps, callbacks())
    assert state.check == :running
    state = settle(state)
    assert state.check == {:error, "API key rejected"}
  end

  test "discard goes back to what's saved; close ends editing" do
    deps = deps(%{})
    state = open(:display, deps, callbacks())
    changed = Controller.step({{"slideshow", "interval_ms"}, 1}, state)
    assert Controller.discard(nil, changed, deps).draft == state.draft
    refute exposed(Controller.discard(nil, changed, deps), deps).busy?
    assert exposed(Controller.close(nil, changed), deps).section == nil
  end

  test "nothing typed stays out of what's exposed" do
    # opening loads the albums: something has to answer
    Req.Test.stub(PictureRail.Immich.Source, fn conn -> Req.Test.json(conn, []) end)
    deps = deps(%{"photo_sources" => %{"immich" => @immich}})
    state = %{open(:photo_source, deps, callbacks()) | pending: %{}}
    state = Controller.set({{"photo_source", "api_key"}, %Secret{value: "typed-key"}}, state)
    refute inspect(exposed(state, deps)) =~ "typed-key"
    refute inspect(exposed(state, deps)) =~ "secret-key"
  end

  describe "the keyboard" do
    setup do
      deps = deps(%{"photo_sources" => %{"immich" => @immich}})
      state = %{open(:home_assistant, deps, callbacks()) | pending: %{}}
      %{deps: deps, state: Controller.set({{"home_assistant", "url"}, "http://ha"}, state)}
    end

    test "edit, typing, cancel puts the old value back", %{state: state, deps: deps} do
      url = {"home_assistant", "url"}
      state = Controller.edit(url, state)
      assert %{editing: ^url, edits: 1} = exposed(state, deps)

      state = Controller.set({url, "http://ha.lan"}, state)
      assert state.draft[url] == "http://ha.lan"

      cancelled = Controller.kb(:cancel, state)
      assert cancelled.draft[url] == "http://ha"
      assert cancelled.editing == nil

      done = Controller.kb(:done, state)
      assert done.draft[url] == "http://ha.lan"
      assert done.editing == nil
    end

    test "typed text is cut to the field's limit and ends a one-shot shift", %{state: state} do
      url = {"home_assistant", "url"}
      state = state |> then(&Controller.edit(url, &1)) |> then(&Controller.kb(:shift, &1))
      assert state.keyboard.shift == :once

      state = Controller.set({url, "http://haA"}, state)
      assert state.keyboard.shift == :off

      long = String.duplicate("x", 600)
      assert String.length(Controller.set({url, long}, state).draft[url]) == 512
    end

    test "a masked secret starts empty and is typed through key events", %{
      state: state,
      deps: deps
    } do
      token = {"home_assistant", "token"}
      state = Controller.edit(token, state)
      assert state.draft[token] == %Secret{value: ""}

      state =
        Enum.reduce([{:char, "a"}, {:char, "b"}, :space, :backspace, {:char, "c"}], state, fn key,
                                                                                              s ->
          Controller.kb(key, s)
        end)

      assert state.draft[token] == %Secret{value: "abc"}
      refute inspect(exposed(state, deps)) =~ "abc"

      # shown in clear: the native field's text, still a secret
      revealed = Controller.kb(:reveal, state)
      assert revealed.reveal?
      assert revealed.edits == state.edits + 1
      assert Controller.set({token, "abcd"}, revealed).draft[token] == %Secret{value: "abcd"}
      # keys of a revealed secret go to the native field, not here
      assert Controller.kb({:char, "z"}, revealed).draft[token] == %Secret{value: "abc"}

      # cancel: no secret typed after all
      refute Map.has_key?(Controller.kb(:cancel, state).draft, token)
    end

    test "layers, and nothing happens with the keyboard closed", %{state: state} do
      editing = Controller.edit({"home_assistant", "url"}, state)
      assert Controller.kb({:layer, :symbols}, editing).keyboard.layer == :symbols
      assert Controller.kb(:shift, state) == state
      # not a text field
      assert Controller.edit({"home_assistant", "ssl_verify"}, state) == state
    end
  end

  describe "Wi-Fi" do
    @network %{status: :disconnected, trial: nil, networks: [], ssid: nil, ip: nil}

    test "opening it watches for networks; picking one and joining", %{} do
      deps = Map.put(deps(%{}), :network, @network)
      state = open(:wifi, deps, callbacks())
      assert_received :wifi_watch
      # not connected yet: the panel stays up
      assert exposed(state, deps).busy?

      state = Controller.wifi_pick(%{ssid: "Home", security: :wpa2}, state, deps, callbacks())
      password = {"wifi", "password"}

      missing = Controller.join(nil, state, deps, callbacks())
      assert missing.errors == %{password => "is required"}

      state = state |> then(&Controller.edit(password, &1))

      state =
        Enum.reduce(String.graphemes("goodpass"), state, &Controller.kb({:char, &1}, &2))
        |> then(&Controller.kb(:done, &1))

      state = Controller.join(nil, state, deps, callbacks())
      assert exposed(state, deps).joining?
      state = settle(state)
      assert_received {:join, "Home", "goodpass", false}
      # the typed password is gone once the trial is under way
      assert state.draft == %{{"wifi", "mode"} => :list}

      connected = %{@network | status: :connected, ssid: "Home"}
      refute exposed(state, %{deps | network: connected}).busy?
    end

    test "a refused join says why", %{} do
      deps = Map.put(deps(%{}), :network, @network)
      cbs = callbacks(join: {:error, "The password needs at least 8 characters"})
      state = open(:wifi, deps, cbs)
      state = Controller.wifi_pick(%{ssid: "Cafe", security: :open}, state, deps, cbs)
      state = Controller.join(nil, state, deps, cbs) |> settle()
      assert state.message == {:error, "The password needs at least 8 characters"}
    end

    test "other network, and back to the list", %{} do
      deps = Map.put(deps(%{}), :network, @network)
      state = open(:wifi, deps, callbacks())
      other = Controller.wifi_other(nil, state)
      assert other.draft[{"wifi", "hidden"}] == true

      assert Controller.wifi_list(nil, other, deps, callbacks()).draft == %{
               {"wifi", "mode"} => :list
             }
    end
  end

  describe "a list of albums" do
    @albums {"photo_source", "albums"}
    @album "https://photos.icloud.com/shared/album/"

    # saved as links alone, as earlier versions did
    defp albums_editor do
      source = %{"type" => "icloud", "links" => "#{@album}one #{@album}two"}
      deps = deps(%{"photo_source" => source})
      {open(:photo_source, deps, callbacks()), deps}
    end

    defp album(index), do: {"photo_source", "albums", index}
    defp album(index, part), do: {"photo_source", "albums", index, part}
    defp album(name, link, on?), do: %{"name" => name, "link" => @album <> link, "enabled" => on?}

    test "links from an earlier version are albums, numbered until named" do
      {state, deps} = albums_editor()

      assert state.draft[@albums] == [
               album("Album 1", "one", true),
               album("Album 2", "two", true)
             ]

      refute exposed(state, deps).busy?
      assert exposed(state, deps).album == nil
    end

    test "each has a switch of its own" do
      {state, deps} = albums_editor()
      state = Controller.set({album(0, "name"), "Renamed"}, state)
      state = Controller.toggle(album(1, "enabled"), state, deps, callbacks())

      assert state.draft[@albums] == [
               album("Renamed", "one", true),
               album("Album 2", "two", false)
             ]

      assert exposed(state, deps).busy?
      assert Controller.toggle(album(2, "enabled"), state, deps, callbacks()) == state

      # saved as it's flipped: the switch alone, of the album of that link
      state = settle(state)
      assert_received {:save, %{"photo_source" => saved}}

      assert [%{"name" => "Album 1", "enabled" => true}, %{"enabled" => false}] =
               saved["albums"]

      assert [%{"name" => "Album 1"}, %{"enabled" => false}] = state.base[@albums]
      # the links alone are of no use any more
      assert saved["links"] == nil and is_map_key(saved, "links")
      {:ok, now} = Settings.parse(%{"photo_sources" => %{"icloud" => Map.delete(saved, "type")}})
      Process.put(:saved_settings, now)

      _ = Controller.save(nil, state, deps, callbacks()) |> settle()
      assert_received {:save, %{"photo_source" => saved}}
      assert [%{"name" => "Renamed", "enabled" => true}, %{"enabled" => false}] = saved["albums"]
      # the links alone are of no use any more
      assert saved["links"] == nil and is_map_key(saved, "links")
    end

    test "each is named, changed and removed on a screen of its own" do
      {state, deps} = albums_editor()
      state = Controller.edit_album(album(1), state)
      assert %{album: {"photo_source", "albums", 1}, album_new?: false} = exposed(state, deps)

      state = Controller.edit(album(1, "name"), state)
      assert state.editing == album(1, "name")
      state = Controller.set({album(1, "name"), "Summer"}, state)
      state = Controller.kb(:done, state)
      assert state.editing == nil

      typing = Controller.set({album(1, "link"), "x"}, Controller.edit(album(1, "link"), state))
      assert Controller.kb(:cancel, typing).draft == state.draft

      cancelled = Controller.album_cancel(nil, state)
      assert cancelled.album == nil
      assert cancelled.draft[@albums] |> Enum.map(& &1["name"]) == ["Album 1", "Album 2"]

      done = Controller.album_done(nil, state)
      assert done.album == nil
      assert done.draft[@albums] == [album("Album 1", "one", true), album("Summer", "two", true)]

      # without a link it isn't an album
      emptied =
        Controller.set({album(1, "link"), " "}, state) |> then(&Controller.album_done(nil, &1))

      assert emptied.album != nil
      assert emptied.errors == %{album(1, "link") => "is required"}

      removed = Controller.remove_album(album(0), Controller.edit_album(album(0), done))
      assert removed.album == nil
      assert removed.draft[@albums] == [album("Summer", "two", true)]

      # no such album
      assert Controller.remove_album(album(1), removed) == removed
      assert Controller.edit_album(album(1), removed) == removed
      assert Controller.edit(album(1, "name"), removed) == removed
      assert Controller.discard(nil, removed, deps).draft[@albums] |> length() == 2
    end

    test "one is added on that screen, with a name and a link" do
      {state, deps} = albums_editor()
      before = state.draft
      adding = Controller.add_album(@albums, state)
      assert %{album: {"photo_source", "albums", 2}, album_new?: true} = exposed(adding, deps)
      assert adding.editing == nil

      # nothing typed adds nothing
      assert Controller.album_cancel(nil, adding).draft == before
      assert Controller.album_done(nil, adding).draft == before
      assert Controller.album_done(nil, adding).album == nil

      linked = Controller.set({album(2, "link"), " #{@album}new "}, adding)
      added = Controller.album_done(nil, linked)
      # not named: the next number
      assert List.last(added.draft[@albums]) == album("Album 3", "new", true)

      named = Controller.set({album(2, "name"), "Winter"}, linked)

      assert List.last(Controller.album_done(nil, named).draft[@albums]) ==
               album("Winter", "new", true)

      assert Controller.add_album({"photo_source", "type"}, state) == state
      # one at a time
      assert Controller.add_album(@albums, adding) == adding
    end

    test "a list changed elsewhere since isn't written over" do
      {state, deps} = albums_editor()
      state = Controller.set({album(0, "name"), "Renamed"}, state)

      # an album added on the web page meanwhile
      {:ok, now} =
        Settings.parse(%{
          "photo_sources" => %{
            "icloud" => %{"links" => "#{@album}one #{@album}two #{@album}three"}
          }
        })

      Process.put(:saved_settings, now)
      refused = Controller.save(nil, state, deps, callbacks()) |> settle()
      refute_received {:save, _}
      assert {:error, "The albums were changed elsewhere" <> _} = refused.message
      # nothing typed is lost
      assert refused.draft == state.draft

      # from the list as it is now
      later = deps(%{"photo_sources" => %{"icloud" => now.photo_sources["icloud"].config}})
      fresh = Controller.discard(nil, refused, later)
      assert length(fresh.draft[@albums]) == 3
      saved = Controller.save(nil, fresh, later, callbacks()) |> settle()
      assert saved.message == {:ok, "Saved"}
      assert_received {:save, %{"photo_source" => %{"albums" => [_, _, _]}}}

      # and what was just saved is what the next save starts from. A
      # switch that is saved by itself is no change from elsewhere: SAVE
      # waits for it, and a switch flipped meanwhile waits for SAVE
      written = fn state ->
        assert_receive {:save, %{"photo_source" => %{"albums" => albums}}}, 5_000
        {:ok, now} = Settings.parse(%{"photo_sources" => %{"icloud" => %{"albums" => albums}}})
        Process.put(:saved_settings, now)
        {albums, settle(state)}
      end

      again = Controller.toggle(album(0, "enabled"), saved, later, callbacks())
      saving = Controller.save(nil, again, later, callbacks())
      flipped = Controller.toggle(album(1, "enabled"), saving, later, callbacks())

      assert [_, :save] =
               Enum.map(flipped.queue, &if(is_tuple(&1), do: elem(&1, 0), else: &1))
               |> Enum.reverse()

      {albums, flipped} = written.(flipped)
      assert [%{"enabled" => false}, %{"enabled" => true}, _] = albums
      # SAVE writes what it was tapped on
      {albums, flipped} = written.(flipped)
      assert [%{"enabled" => false}, %{"enabled" => true}, _] = albums
      assert flipped.message == {:ok, "Saved"}
      {albums, flipped} = written.(flipped)
      assert [%{"enabled" => false}, %{"enabled" => false}, _] = albums
      assert flipped.pending == %{} and flipped.queue == []
      assert flipped.errors == %{}
      assert flipped.base == flipped.draft
      last = Controller.save(nil, flipped, later, callbacks()) |> settle()
      assert last.message == {:ok, "Saved"}
      assert_received {:save, %{"photo_source" => %{"albums" => [%{"enabled" => false} | _]}}}
    end

    test "a new album given a saved one's link doesn't flip that one" do
      {state, deps} = albums_editor()
      state = Controller.add_album(@albums, state)
      state = Controller.set({album(2, "link"), @album <> "one"}, state)
      state = Controller.album_done(nil, state)
      assert [_, _, %{"link" => @album <> "one"}] = state.draft[@albums]

      # neither row is told from the other by its link
      for index <- [0, 2] do
        flipped = Controller.toggle(album(index, "enabled"), state, deps, callbacks())
        assert flipped.pending == %{} and flipped.queue == []
      end

      # nor a new row with the link of a saved album that was removed
      removed = Controller.remove_album(album(0), state)
      assert [%{"name" => "Album 2"}, %{"link" => @album <> "one"}] = removed.draft[@albums]
      flipped = Controller.toggle(album(1, "enabled"), removed, deps, callbacks())
      assert flipped.pending == %{} and flipped.queue == []

      # nor is a new row with a link of its own saved yet
      state = Controller.set({album(2, "link"), @album <> "three"}, state)
      flipped = Controller.toggle(album(2, "enabled"), state, deps, callbacks())
      assert flipped.pending == %{} and flipped.queue == []
      refute_received {:save, _}
    end

    test "a switch that failed is marked where its album is now" do
      {state, deps} = albums_editor()
      failing = callbacks(save: fn _change -> {:error, ["no room"]} end)

      flipped = Controller.toggle(album(1, "enabled"), state, deps, failing)
      moved = Controller.remove_album(album(0), flipped)
      assert settle(moved).errors == %{album(0) => "not saved"}

      # also when it had failed before the other album was removed
      failed = Controller.toggle(album(1, "enabled"), state, deps, failing) |> settle()
      assert failed.errors == %{album(1) => "not saved"}
      assert Controller.remove_album(album(0), failed).errors == %{album(0) => "not saved"}
      assert Controller.remove_album(album(1), failed).errors == %{}

      flipped = Controller.toggle(album(1, "enabled"), state, deps, failing)
      gone = flipped |> then(&Controller.remove_album(album(1), &1)) |> settle()
      assert gone.errors == %{}
      assert gone.message == {:error, "Not saved: no room"}
    end

    test "a wrong link is marked, until it or the list changes" do
      {state, deps} = albums_editor()

      save =
        callbacks(save: fn _ -> {:error, ["photo_sources.icloud.albums.2 is not an album"]} end)

      state = Controller.save(nil, state, deps, save) |> settle()
      assert state.errors == %{album(1) => "is not an album"}
      assert Controller.set({album(1, "link"), "x"}, state).errors == %{}
      assert Controller.remove_album(album(0), state).errors == %{}
      # another album's switch leaves it
      flipped = Controller.toggle(album(0, "enabled"), state, deps, callbacks())
      assert flipped.errors == state.errors
    end
  end
end
