defmodule PictureRail.SettingsTest do
  use ExUnit.Case, async: true

  alias PictureRail.Immich.Source
  alias PictureRail.Settings
  alias PictureRail.Settings.{HomeAssistant, PhotoSource}

  @immich %{
    "url" => "https://photos.example.com/",
    "api_key" => "secret-key",
    "album_ids" => ["a1", "a2"]
  }

  @full %{
    "photo_sources" => %{"immich" => @immich, "uploads" => %{"enabled" => false}},
    "home_assistant" => %{"url" => "http://ha.lan:8123", "token" => "secret-token"},
    "slideshow" => %{"interval_ms" => 10_000},
    "cache" => %{"window" => 40, "include_live_photos" => false}
  }

  test "a full file parses, with defaults for what's left out" do
    assert {:ok, settings} = Settings.parse(@full)

    assert %{
             "immich" => %PhotoSource{
               module: Source,
               config: %{
                 "enabled" => true,
                 "url" => "https://photos.example.com",
                 "api_key" => "secret-key",
                 "album_ids" => ["a1", "a2"],
                 "album_names" => []
               }
             },
             "uploads" => %PhotoSource{
               module: PictureRail.Uploads.Source,
               config: %{"enabled" => false}
             }
           } = settings.photo_sources

    # those turned on, as the slideshow runs them
    assert [%PhotoSource{module: Source}] = Settings.enabled(settings)
    assert %PhotoSource{module: Source} = Settings.enabled(settings, Source)
    assert Settings.enabled(settings, PictureRail.Uploads.Source) == nil
    assert Settings.enabled(settings, PictureRail.ICloud.Source) == nil

    assert %HomeAssistant{url: "http://ha.lan:8123", token: "secret-token", ssl_verify: true} =
             settings.home_assistant

    assert settings.slideshow == %{
             interval_ms: 10_000,
             fade_ms: 1_500,
             fitting_only: false,
             zoom: false,
             blur: false,
             smart_crop: true
           }

    assert settings.cache == %{window: 40, include_live_photos: false}
    assert settings.panel == %{timeout_ms: 30_000, long_press_ms: 500}
    assert settings.live_photo == %{pause_ms: 3_000}
  end

  test "an older file's one photo source is read as that source, turned on" do
    assert {:ok, current} = Settings.parse(%{"photo_sources" => %{"immich" => @immich}})

    # one source at a time, with its type
    typed = %{"photo_source" => Map.put(@immich, "type", "immich")}
    assert {:ok, settings} = Settings.parse(typed)
    assert settings.photo_sources == current.photo_sources

    # before photo sources
    assert {:ok, settings} = Settings.parse(%{"immich" => @immich})
    assert settings.photo_sources == current.photo_sources

    assert %PictureRail.Settings.Immich{url: "https://photos.example.com", api_key: "secret-key"} =
             Source.immich(settings)

    assert {:error, ["photo_sources.immich.api_key is required"]} =
             Settings.parse(%{"immich" => %{"url" => "http://immich"}})

    assert {:error, ["photo_sources.immich must be an object"]} =
             Settings.parse(%{"immich" => "x"})
  end

  test "the newer section wins over the older ones" do
    both = Map.put(@full, "immich", %{"url" => "nonsense"})
    assert {:ok, settings} = Settings.parse(both)
    assert settings.photo_sources["immich"].config["url"] == "https://photos.example.com"

    both = %{"photo_source" => Map.put(@immich, "type", "immich"), "immich" => %{"url" => "no"}}
    assert {:ok, settings} = Settings.parse(both)
    assert settings.photo_sources["immich"].config["url"] == "https://photos.example.com"
  end

  test "a photo source must be complete; an unknown one is ignored" do
    # one of another version is left alone, as an unknown section is
    assert Settings.parse(%{"photo_sources" => %{"flickr" => %{}}}) == {:ok, Settings.defaults()}

    assert Settings.parse(%{"photo_source" => %{"type" => "flickr"}}) ==
             {:ok, Settings.defaults()}

    assert {:error, ["photo_source.type is required"]} =
             Settings.parse(%{"photo_source" => %{"type" => 1}})

    assert {:error, ["photo_source.type is required"]} =
             Settings.parse(%{"photo_source" => %{"url" => "http://x"}})

    assert {:error, ["photo_source must be an object"]} =
             Settings.parse(%{"photo_source" => []})

    assert {:error, ["photo_sources must be an object"]} =
             Settings.parse(%{"photo_sources" => []})

    assert {:error, ["photo_sources.immich must be an object"]} =
             Settings.parse(%{"photo_sources" => %{"immich" => nil}})

    assert {:error,
            ["photo_sources.immich.url is required", "photo_sources.immich.api_key is required"]} =
             Settings.parse(%{"photo_sources" => %{"immich" => %{}}})

    # one that is turned off has to be complete too
    assert {:error, [_, _]} =
             Settings.parse(%{"photo_sources" => %{"immich" => %{"enabled" => false}}})

    assert {:error, ["photo_sources.uploads.enabled must be true or false"]} =
             Settings.parse(%{"photo_sources" => %{"uploads" => %{"enabled" => "yes"}}})
  end

  test "values, fields and credentials of each section" do
    {:ok, settings} = Settings.parse(@full)

    assert Settings.values(settings, {"photo_source", "immich"})["api_key"] == "secret-key"
    assert Settings.values(settings, {"photo_source", "uploads"}) == %{"enabled" => false}
    assert Settings.values(settings, {"photo_source", "icloud"}) == nil
    assert Settings.values(settings, "home_assistant")["token"] == "secret-token"

    assert Settings.values(settings, "slideshow") == %{
             "interval_ms" => 10_000,
             "fade_ms" => 1_500,
             "fitting_only" => false,
             "zoom" => false,
             "blur" => false,
             "smart_crop" => true
           }

    assert Settings.values(Settings.defaults(), {"photo_source", "immich"}) == nil

    assert Settings.fields({"photo_source", "immich"}) ==
             PictureRail.PhotoSource.fields(Source)

    assert Settings.fields({"photo_source", "flickr"}) == []
    assert Settings.fields("nonsense") == []

    assert Settings.credentials(settings) == %{
             {"photo_source", "immich"} => %{"api_key" => "secret-key"},
             {"photo_source", "uploads"} => %{},
             "home_assistant" => %{"token" => "secret-token"}
           }

    assert Settings.credentials(Settings.defaults()) == %{"home_assistant" => %{}}
  end

  test "an empty object is the defaults: nothing configured" do
    assert Settings.parse(%{}) == {:ok, Settings.defaults()}
    assert Settings.defaults().photo_sources == %{}
    assert Settings.enabled(Settings.defaults()) == []
  end

  test "incomplete or wrongly typed sections are reported, all at once" do
    bad = %{
      "immich" => %{"url" => "photos.example.com", "album_ids" => "a1"},
      "live_photo" => %{"pause_ms" => 60_001},
      "home_assistant" => %{"url" => "http://ha", "token" => "", "ssl_verify" => "no"},
      "slideshow" => %{"interval_ms" => 0, "fade_ms" => -1},
      "panel" => "fast"
    }

    assert {:error, errors} = Settings.parse(bad)

    assert errors == [
             "photo_sources.immich.url must start with http:// or https://",
             "photo_sources.immich.api_key is required",
             "photo_sources.immich.album_ids must be a list of strings",
             "home_assistant.token must be a non-empty string",
             "home_assistant.ssl_verify must be true or false",
             "slideshow.interval_ms must be a positive integer",
             "slideshow.fade_ms must be a non-negative integer",
             "panel must be an object",
             "live_photo.pause_ms must be at most 60000"
           ]
  end

  test "the fade must be shorter than the interval" do
    assert {:error, ["slideshow.fade_ms must be shorter than slideshow.interval_ms"]} =
             Settings.parse(%{"slideshow" => %{"interval_ms" => 1_000, "fade_ms" => 1_000}})
  end

  test "display hours: off by default, and they need a time zone and two times" do
    assert %{schedule: false, on_at: "07:00", off_at: "22:00", time_zone: nil} =
             Settings.defaults().screen

    assert {:ok, %{screen: %{time_zone: nil, brightness: 50}}} =
             Settings.parse(%{"screen" => %{"brightness" => 50, "time_zone" => nil}})

    # emptied on the frame's keyboard
    assert {:ok, %{screen: %{time_zone: nil}}} =
             Settings.parse(%{"screen" => %{"time_zone" => ""}})

    hours = %{"schedule" => true, "on_at" => "06:30", "off_at" => "23:00"}

    assert Settings.parse(%{"screen" => Map.put(hours, "time_zone", "")}) ==
             {:error, ["screen.time_zone is needed for the display hours"]}

    assert {:ok, settings} =
             Settings.parse(%{"screen" => Map.put(hours, "time_zone", "Europe/Berlin")})

    assert %{schedule: true, on_at: "06:30", off_at: "23:00", time_zone: "Europe/Berlin"} =
             settings.screen

    assert Settings.values(settings, "screen")["time_zone"] == "Europe/Berlin"

    assert Settings.parse(%{"screen" => hours}) ==
             {:error, ["screen.time_zone is needed for the display hours"]}

    assert Settings.parse(%{
             "screen" => %{hours | "off_at" => "06:30"} |> Map.put("time_zone", "Etc/UTC")
           }) == {:error, ["screen.off_at must be another time than screen.on_at"]}

    assert Settings.parse(%{"screen" => %{"on_at" => "7am", "time_zone" => "Home"}}) ==
             {:error,
              [
                ~s{screen.on_at must be a time like "07:30"},
                ~s{screen.time_zone must be a time zone like "America/Los_Angeles"}
              ]}
  end

  test "bad JSON and non-objects are reported" do
    assert {:error, ["not valid JSON: " <> _]} = Settings.decode("{")
    assert {:error, ["the settings file must contain a JSON object"]} = Settings.decode("[]")
  end

  test "credentials stay out of inspect output and the public copy" do
    {:ok, settings} = Settings.parse(@full)
    refute inspect(settings) =~ "secret"
    public = Settings.public(settings)
    refute inspect(public) =~ "secret"
    assert public.photo_sources["immich"]["url"] == "https://photos.example.com"
    assert public.photo_sources["immich"]["enabled"]
    assert public.photo_sources["immich"]["api_key_set?"]
    assert public.photo_sources["uploads"] == %{"enabled" => false}
    assert public.home_assistant["ssl_verify"]
    assert public.home_assistant["token_set?"]
    assert public.slideshow.interval_ms == 10_000
    assert Settings.public(Settings.defaults()).photo_sources == %{}
  end

  test "a missing file gives the defaults" do
    assert Settings.load("/nonexistent/picture_rail.json") == {:ok, Settings.defaults()}
  end
end
