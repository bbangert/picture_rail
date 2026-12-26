defmodule PictureRail.Settings.WatcherTest do
  use ExUnit.Case, async: true

  alias PictureRail.{Settings, Setup}
  alias PictureRail.Settings.Watcher

  @moduletag :tmp_dir

  defp start(path, opts \\ []) do
    test = self()
    notify = fn settings, status -> send(test, {:notified, settings, status}) end
    name = :"watcher_#{System.unique_integer([:positive])}"
    opts = Keyword.merge([path: path, name: name, notify: notify, poll_ms: 20], opts)
    start_supervised!({Watcher, opts}, id: name)
    name
  end

  defp write(path, map), do: File.write!(path, Jason.encode!(map))

  defp mode(path), do: File.stat!(path).mode |> Bitwise.band(0o777)

  @template """
  {
    "immich": {
      "url": "https://photos.example.com",
      "api_key": "",
      "album_ids": []
    },
    "home_assistant": {
      "url": "http://homeassistant.local:8123",
      "token": ""
    }
  }
  """

  test "no file means nothing set up, and none is written", %{tmp_dir: dir} do
    path = Path.join(dir, "picture_rail.json")
    watcher = start(path)

    assert_receive {:notified, settings, :missing}
    assert settings.photo_sources == %{}
    refute File.exists?(path)
    assert {_settings, :missing} = Watcher.state(watcher)
  end

  test "the template earlier versions wrote still means not set up", %{tmp_dir: dir} do
    path = Path.join(dir, "picture_rail.json")
    File.write!(path, @template)
    start(path)
    assert_receive {:notified, settings, :template}
    assert settings.home_assistant == nil
  end

  test "an edited file is picked up and a world-readable one is made private", %{tmp_dir: dir} do
    path = Path.join(dir, "picture_rail.json")
    write(path, %{})
    File.chmod!(path, 0o644)
    watcher = start(path)
    assert_receive {:notified, _, :ok}
    assert mode(path) == 0o600

    write(path, %{"slideshow" => %{"interval_ms" => 12_345}})
    assert_receive {:notified, settings, :ok}, 2_000
    assert settings.slideshow.interval_ms == 12_345
    assert Watcher.current(watcher).slideshow.interval_ms == 12_345
  end

  test "an invalid edit keeps the previous settings", %{tmp_dir: dir} do
    path = Path.join(dir, "picture_rail.json")
    write(path, %{"cache" => %{"window" => 10}})
    watcher = start(path, poll_ms: 60_000)
    assert_receive {:notified, _, :ok}

    write(path, %{"cache" => %{"window" => "lots"}})
    assert {:error, ["cache.window must be a positive integer"]} = Watcher.reload(watcher)
    assert_receive {:notified, settings, {:error, _}}
    assert settings.cache.window == 10
    assert Watcher.current(watcher).cache.window == 10
  end

  describe "update/2" do
    @immich %{
      "url" => "http://immich",
      "api_key" => "secret-key",
      "album_ids" => ["a1"]
    }

    # A change to the Immich source, as a save names it.
    defp immich(values), do: %{"photo_source" => Map.put(values, "type", "immich")}

    defp saved(path), do: path |> File.read!() |> Jason.decode!()

    test "creates the file, private, pretty-printed, and loads it", %{tmp_dir: dir} do
      path = Path.join([dir, "data", "picture_rail.json"])
      watcher = start(path)
      assert_receive {:notified, _, :missing}

      assert :ok = Watcher.update(immich(@immich), watcher)
      assert_receive {:notified, settings, :ok}
      assert settings.photo_sources["immich"].config["api_key"] == "secret-key"
      assert Watcher.current(watcher).photo_sources["immich"].config["album_ids"] == ["a1"]
      assert mode(path) == 0o600
      assert File.read!(path) =~ ~s(\n  "photo_sources": {\n    "immich": {\n)
      # the type names the source: it isn't one of its settings
      assert saved(path) == %{"photo_sources" => %{"immich" => @immich}}
      refute File.exists?(path <> ".tmp")
    end

    test "merges: other sections, unknown keys and omitted secrets stay", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")

      write(path, %{
        "photo_sources" => %{
          "immich" => Map.put(@immich, "extra", 1),
          "uploads" => %{"enabled" => false},
          "future" => %{"y" => 1}
        },
        "home_assistant" => %{"url" => "http://ha", "token" => "secret-token"},
        "future" => %{"x" => true}
      })

      watcher = start(path)
      assert_receive {:notified, _, :ok}

      assert :ok =
               Watcher.update(
                 Map.merge(
                   immich(%{"api_key" => "", "album_ids" => ["a2"], "enabled" => false}),
                   %{
                     "home_assistant" => %{"url" => "http://ha/", "token" => nil},
                     "slideshow" => %{"interval_ms" => 9_000}
                   }
                 ),
                 watcher
               )

      json = saved(path)

      # only the source that was named changed; the others are as they were
      assert json["photo_sources"] == %{
               "immich" => %{
                 "enabled" => false,
                 "url" => "http://immich",
                 "api_key" => "secret-key",
                 "album_ids" => ["a2"],
                 "extra" => 1
               },
               "uploads" => %{"enabled" => false},
               "future" => %{"y" => 1}
             }

      assert json["home_assistant"] == %{"url" => "http://ha/", "token" => "secret-token"}
      assert json["slideshow"] == %{"interval_ms" => 9_000}
      assert json["future"] == %{"x" => true}
      assert Watcher.current(watcher).slideshow.interval_ms == 9_000
    end

    test "a kept secret goes only to the server it was given for", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")

      before = %{
        "photo_sources" => %{"immich" => @immich},
        "home_assistant" => %{"url" => "https://ha:8123", "token" => "secret-token"}
      }

      write(path, before)
      watcher = start(path)
      assert_receive {:notified, _, :ok}

      # another host, port or scheme, or the certificate check turned off
      for {name, values, key} <- [
            {"home_assistant", %{"url" => "https://ha:8124"}, "token"},
            {"home_assistant", %{"url" => "http://ha:8123", "token" => nil}, "token"},
            {"home_assistant", %{"ssl_verify" => false}, "token"}
          ] do
        assert {:error, [message]} = Watcher.update(%{name => values}, watcher)
        assert message == "#{name}.#{key} must be entered again for a new server"
      end

      assert Watcher.update(immich(%{"url" => "http://attacker", "api_key" => ""}), watcher) ==
               {:error, ["photo_sources.immich.api_key must be entered again for a new server"]}

      assert saved(path) == before

      # the same server (path and case aside), or the secret given again
      assert :ok = Watcher.update(%{"home_assistant" => %{"url" => "https://HA:8123/x"}}, watcher)

      assert :ok =
               Watcher.update(immich(%{"url" => "http://new", "api_key" => "new-key"}), watcher)

      json = saved(path)
      assert json["home_assistant"]["token"] == "secret-token"
      assert json["photo_sources"]["immich"]["api_key"] == "new-key"
    end

    test "choosing albums replaces albums picked by name; other saves keep them", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "picture_rail.json")
      legacy = %{@immich | "album_ids" => []} |> Map.put("album_names", ["Old"])
      write(path, %{"photo_sources" => %{"immich" => legacy}})
      watcher = start(path)
      assert_receive {:notified, _, :ok}
      draft = Setup.draft(:photo_source, Settings.public(Watcher.current(watcher)))

      # a new key, the album list not shown (it couldn't load): kept
      keyed = Map.put(draft, {"photo_source", "api_key"}, %PictureRail.Setup.Secret{value: "k2"})
      assert :ok = Watcher.update(Setup.values(:photo_source, keyed, draft), watcher)
      json = saved(path)["photo_sources"]["immich"]
      assert json["album_names"] == ["Old"]
      assert json["api_key"] == "k2"

      # albums chosen: they replace the names
      chosen = Map.put(draft, {"photo_source", "album_ids"}, ["a2"])
      assert :ok = Watcher.update(Setup.values(:photo_source, chosen, draft), watcher)
      json = saved(path)["photo_sources"]["immich"]
      refute Map.has_key?(json, "album_names")
      assert json["album_ids"] == ["a2"]
    end

    test "a null photo_source next to a legacy immich section: the immich one", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "picture_rail.json")
      write(path, %{"immich" => @immich, "photo_source" => nil})
      watcher = start(path)
      assert_receive {:notified, settings, :ok}
      assert settings.photo_sources["immich"].config["api_key"] == "secret-key"

      assert :ok = Watcher.update(%{"slideshow" => %{"interval_ms" => 8_000}}, watcher)
      json = saved(path)
      assert json["photo_sources"] == %{"immich" => @immich}
      refute Map.has_key?(json, "immich")
      refute Map.has_key?(json, "photo_source")
    end

    test "a function works the change out from what's saved when it's made", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      watcher = start(path, poll_ms: 60_000)
      assert :ok = Watcher.update(%{"slideshow" => %{"interval_ms" => 8_000}}, watcher)
      # edited since the watcher last looked
      write(path, %{"slideshow" => %{"interval_ms" => 9_000}})
      File.touch!(path, System.os_time(:second) + 5)

      longer = fn settings ->
        {:ok, %{"slideshow" => %{"interval_ms" => settings.slideshow.interval_ms + 1_000}}}
      end

      assert :ok = Watcher.update(longer, watcher)
      assert saved(path)["slideshow"]["interval_ms"] == 10_000

      assert Watcher.update(fn _settings -> {:error, :stale} end, watcher) == {:error, :stale}
      assert saved(path)["slideshow"]["interval_ms"] == 10_000

      assert {:error, [_ | _]} =
               Watcher.update(
                 fn _ -> {:ok, %{"slideshow" => %{"interval_ms" => "x"}}} end,
                 watcher
               )
    end

    test "a function that fails is the caller's answer, and nothing is saved", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      watcher = start(path, poll_ms: 60_000)
      assert :ok = Watcher.update(%{"slideshow" => %{"interval_ms" => 8_000}}, watcher)
      pid = Process.whereis(watcher)

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Watcher.update(fn _settings -> raise "typed: secret-key" end, watcher)
        end)

      assert {:error, [_]} = result
      assert log =~ "a change failed (RuntimeError)"
      refute log =~ "secret-key"
      assert {:error, [_]} = Watcher.update(fn _settings -> :nonsense end, watcher)

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          Watcher.update(fn _settings -> throw(:away) end, watcher)
        end)

      assert {:error, [_]} = result

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          Watcher.update(fn _settings -> exit(:gone) end, watcher)
        end)

      assert {:error, [_]} = result
      assert Process.whereis(watcher) == pid
      assert saved(path)["slideshow"]["interval_ms"] == 8_000
      assert :ok = Watcher.update(%{"slideshow" => %{"interval_ms" => 9_000}}, watcher)
    end

    test "a null photo_sources in the file is none", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      write(path, %{"photo_sources" => nil})
      watcher = start(path)
      assert_receive {:notified, %{photo_sources: none}, _status} when none == %{}

      assert :ok = Watcher.update(%{"photo_source" => %{"type" => "uploads"}}, watcher)
      assert saved(path)["photo_sources"] == %{"uploads" => %{}}
      assert %{"uploads" => _} = Watcher.current(watcher).photo_sources
    end

    test "a nil section is removed, a nil key goes back to its default", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")

      write(path, %{
        "home_assistant" => %{"url" => "http://ha", "token" => "t"},
        "slideshow" => %{"interval_ms" => 9_000, "fade_ms" => 500}
      })

      watcher = start(path)

      assert :ok =
               Watcher.update(
                 %{"home_assistant" => nil, "slideshow" => %{"fade_ms" => nil}},
                 watcher
               )

      assert Watcher.current(watcher).home_assistant == nil

      assert Watcher.current(watcher).slideshow == %{
               interval_ms: 9_000,
               fade_ms: 1_500,
               fitting_only: false,
               zoom: false,
               blur: false,
               smart_crop: true
             }
    end

    test "invalid results are refused and the file is left as it was", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      write(path, %{"cache" => %{"window" => 10}})
      before = File.read!(path)
      watcher = start(path)
      assert_receive {:notified, _, :ok}

      assert {:error, ["slideshow.fade_ms must be shorter than slideshow.interval_ms"]} =
               Watcher.update(
                 %{"slideshow" => %{"interval_ms" => 1_000, "fade_ms" => 1_000}},
                 watcher
               )

      assert {:error, ["photo_sources.immich.api_key is required"]} =
               Watcher.update(immich(%{"url" => "http://i"}), watcher)

      # which source isn't said
      assert {:error, ["photo_source.type is required"]} =
               Watcher.update(%{"photo_source" => %{"url" => "http://i"}}, watcher)

      assert File.read!(path) == before
      refute_receive {:notified, _, _}
    end

    test "a file that isn't JSON is never overwritten", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      File.write!(path, "{oops")
      watcher = start(path)

      assert {:error, ["not valid JSON: " <> _]} =
               Watcher.update(%{"cache" => %{"window" => 5}}, watcher)

      assert File.read!(path) == "{oops"
    end

    test "an older file's photo source moves into photo_sources", %{tmp_dir: dir} do
      for {older, n} <-
            Enum.with_index([
              %{"immich" => @immich},
              %{"photo_source" => Map.put(@immich, "type", "immich")}
            ]) do
        path = Path.join(dir, "picture_rail-#{n}.json")
        write(path, older)
        watcher = start(path)

        assert :ok = Watcher.update(%{"cache" => %{"window" => 5}}, watcher)

        assert saved(path) == %{
                 "photo_sources" => %{"immich" => @immich},
                 "cache" => %{"window" => 5}
               }

        assert Watcher.current(watcher).photo_sources["immich"].config["api_key"] == "secret-key"
      end
    end

    test "turning another source on leaves the first as it was", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      write(path, %{"photo_source" => Map.put(@immich, "type", "immich")})
      watcher = start(path)
      assert_receive {:notified, _, :ok}

      update = %{"photo_source" => %{"type" => "uploads", "enabled" => true}}
      assert :ok = Watcher.update(update, watcher)

      assert saved(path)["photo_sources"] == %{
               "immich" => @immich,
               "uploads" => %{"enabled" => true}
             }

      assert [%{module: PictureRail.Immich.Source}, %{module: PictureRail.Uploads.Source}] =
               Settings.enabled(Watcher.current(watcher))

      # and no photo source at all
      assert :ok = Watcher.update(%{"photo_source" => nil}, watcher)
      refute Map.has_key?(saved(path), "photo_sources")
    end

    test "the template is replaced, not merged", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      File.write!(path, @template)
      watcher = start(path)

      assert :ok = Watcher.update(%{"cache" => %{"window" => 5}}, watcher)
      assert path |> File.read!() |> Jason.decode!() == %{"cache" => %{"window" => 5}}
    end

    test "a source this version doesn't know is kept, and doesn't get in the way", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "picture_rail.json")
      write(path, %{"photo_source" => Map.put(@immich, "type", "retired")})
      watcher = start(path)
      assert_receive {:notified, settings, :ok}
      assert settings.photo_sources == %{}

      assert {:error,
              ["photo_sources.immich.url is required", "photo_sources.immich.api_key is required"]} =
               Watcher.update(immich(%{}), watcher)

      assert :ok = Watcher.update(immich(@immich), watcher)
      assert saved(path)["photo_sources"] == %{"retired" => @immich, "immich" => @immich}
    end

    test "a leftover temporary file doesn't get in the way", %{tmp_dir: dir} do
      path = Path.join(dir, "picture_rail.json")
      File.write!(path <> ".tmp", "junk")
      File.chmod!(path <> ".tmp", 0o644)
      watcher = start(path)

      assert :ok = Watcher.update(%{"cache" => %{"window" => 5}}, watcher)
      assert mode(path) == 0o600
      refute File.exists?(path <> ".tmp")
    end
  end
end
