defmodule PictureRail.SetupTest do
  use ExUnit.Case, async: true

  alias PictureRail.{Settings, Setup}
  alias PictureRail.Setup.Secret

  defp public(map) do
    {:ok, settings} = Settings.parse(map)
    Settings.public(settings)
  end

  @source %{
    "url" => "https://photos.example.com",
    "api_key" => "secret-key",
    "album_ids" => ["a1"]
  }

  @immich %{"photo_sources" => %{"immich" => @source}}

  test "a draft holds what's saved, or the defaults, and never a stored secret" do
    draft = Setup.draft(:photo_source, public(@immich))

    assert draft == %{
             {"photo_source", "type"} => "immich",
             {"photo_source", "enabled"} => true,
             {"photo_source", "url"} => "https://photos.example.com",
             {"photo_source", "album_ids"} => ["a1"]
           }

    assert Setup.draft(:photo_source, public(%{})) == %{
             {"photo_source", "type"} => "immich",
             {"photo_source", "enabled"} => true,
             {"photo_source", "url"} => nil,
             {"photo_source", "album_ids"} => []
           }

    assert Setup.draft(:home_assistant, public(%{})) == %{
             {"home_assistant", "url"} => nil,
             {"home_assistant", "ssl_verify"} => true
           }

    display = Setup.draft(:display, public(%{"slideshow" => %{"interval_ms" => 9_000}}))
    assert display[{"slideshow", "interval_ms"}] == 9_000
    assert display[{"cache", "include_live_photos"}] == true
    assert display[{"panel", "long_press_ms"}] == 500
    # not shown: not in the draft either
    refute Map.has_key?(display, {"live_photo", "pause_ms"})
  end

  test "a photo source's draft is about one source: the first turned on, or the one asked for" do
    both = %{
      "photo_sources" => %{
        "immich" => Map.put(@source, "enabled", false),
        "uploads" => %{"enabled" => true}
      }
    }

    p = public(both)

    assert Setup.draft(:photo_source, p) == %{
             {"photo_source", "type"} => "uploads",
             {"photo_source", "enabled"} => true
           }

    assert %{{"photo_source", "enabled"} => false, {"photo_source", "album_ids"} => ["a1"]} =
             Setup.draft(:photo_source, p, "immich")

    # none turned on: the first that is set up
    off = put_in(both, ["photo_sources", "uploads", "enabled"], false)
    assert Setup.draft(:photo_source, public(off))[Setup.type_id()] == "immich"

    # one that isn't set up starts turned on when there's something to fill
    # in, and turned off when saving is all there is to do
    assert Setup.draft(:photo_source, public(%{}), "icloud") == %{
             {"photo_source", "type"} => "icloud",
             {"photo_source", "enabled"} => true,
             {"photo_source", "albums"} => []
           }

    assert Setup.draft(:photo_source, public(%{}), "uploads") == %{
             {"photo_source", "type"} => "uploads",
             {"photo_source", "enabled"} => false
           }

    assert [{"photo_source", %{key: "enabled", label: "Show Uploads photos"}}] =
             Setup.fields(:photo_source, %{Setup.type_id() => "uploads"})
  end

  test "secret_set? from the public settings, only for the stored type" do
    p = public(@immich)
    draft = Setup.draft(:photo_source, p)
    assert Setup.secret_set?({"photo_source", "api_key"}, draft, p)

    refute Setup.secret_set?(
             {"photo_source", "api_key"},
             %{draft | {"photo_source", "type"} => "x"},
             p
           )

    refute Setup.secret_set?({"home_assistant", "token"}, %{}, p)
  end

  test "values to save: typed secrets unwrapped, untouched ones left out" do
    draft = Setup.draft(:photo_source, public(@immich))

    assert Setup.values(:photo_source, draft) == %{
             "photo_source" => %{
               "type" => "immich",
               "enabled" => true,
               "url" => "https://photos.example.com",
               "album_ids" => ["a1"]
             }
           }

    # albums by name (hand-edited files) give way to albums chosen, and
    # only then
    assert Setup.values(:photo_source, draft, draft)["photo_source"] ==
             Setup.values(:photo_source, draft)["photo_source"]

    chosen = Map.put(draft, {"photo_source", "album_ids"}, ["a2"])
    assert Setup.values(:photo_source, chosen, draft)["photo_source"]["album_names"] == nil
    assert Map.has_key?(Setup.values(:photo_source, chosen, draft)["photo_source"], "album_names")

    typed = Map.put(draft, {"photo_source", "api_key"}, %Secret{value: "new"})
    assert Setup.values(:photo_source, typed)["photo_source"]["api_key"] == "new"

    emptied = Map.put(draft, {"photo_source", "api_key"}, %Secret{value: ""})
    refute Map.has_key?(Setup.values(:photo_source, emptied)["photo_source"], "api_key")

    display = Setup.values(:display, Setup.draft(:display, public(%{})))
    assert Map.keys(display) == ~w(cache live_photo panel slideshow)
    # not shown (nothing plays Live Photos yet): left as it is
    assert display["live_photo"] == %{}
  end

  test "the config to try a draft with fills in the stored secret, for the same server" do
    draft = Setup.draft(:photo_source, public(@immich))
    stored = Map.put(@source, "album_ids", ["old"])
    assert {:ok, config} = Setup.source_config(draft, stored)
    assert config["api_key"] == "secret-key"
    assert config["album_ids"] == ["a1"]

    # another server: the key has to be typed again
    moved = Map.put(draft, {"photo_source", "url"}, "http://attacker")

    assert Setup.source_config(moved, stored) ==
             {:error, "API key must be entered again for a new server"}

    retyped = Map.put(moved, {"photo_source", "api_key"}, %Secret{value: "typed"})

    assert {:ok, %{"api_key" => "typed", "url" => "http://attacker"}} =
             Setup.source_config(retyped, stored)

    # nothing stored for this source: no key to fill in
    assert {:ok, config} = Setup.source_config(draft, nil)
    refute Map.has_key?(config, "api_key")
  end

  test "steps stay within the field's bounds" do
    interval = Setup.field(:display, %{}, {"slideshow", "interval_ms"})
    assert Setup.step(interval, 6_000, 1) == 7_000
    assert Setup.step(interval, 1_000, -1) == 1
    assert Setup.step(interval, 3_600_000, 1) == 3_600_000
    assert Setup.step(interval, nil, 1) == 7_000
  end

  test "choices toggle in and out" do
    assert Setup.toggle_choice(nil, "a") == ["a"]
    assert Setup.toggle_choice(["a", "b"], "a") == ["b"]
    assert Setup.toggle_choice(["b"], "a") == ["b", "a"]
  end

  test "validation messages land on their fields; the rest stay with the section" do
    messages = [
      "slideshow.fade_ms must be shorter than slideshow.interval_ms",
      "panel.timeout_ms must be a positive integer",
      "the settings file must contain a JSON object"
    ]

    assert Setup.field_errors(:display, %{}, messages) ==
             {%{
                {"slideshow", "fade_ms"} => "must be shorter than slideshow.interval_ms",
                {"panel", "timeout_ms"} => "must be a positive integer"
              }, ["the settings file must contain a JSON object"]}
  end

  test "a photo source's messages are under its type" do
    draft =
      Setup.draft(:photo_source, public(%{}), "icloud")
      |> Map.put({"photo_source", "albums"}, [%{"link" => "a"}, %{"link" => "b"}])

    messages = [
      "photo_sources.icloud.albums.2 is not an iCloud shared album link",
      "photo_sources.icloud.enabled must be true or false",
      "photo_sources.immich.url is required"
    ]

    assert Setup.field_errors(:photo_source, draft, messages) ==
             {%{
                {"photo_source", "albums", 1} => "is not an iCloud shared album link",
                {"photo_source", "enabled"} => "must be true or false"
              }, ["photo_sources.immich.url is required"]}
  end

  test "a Lightroom album's messages are under its place in the list" do
    draft =
      Setup.draft(:photo_source, public(%{}), "lightroom")
      |> Map.put({"photo_source", "albums"}, [%{"link" => "a"}, %{"link" => "a"}])

    assert draft[{"photo_source", "type"}] == "lightroom"

    messages = [
      "photo_sources.lightroom.albums.1 is not a Lightroom share link",
      "photo_sources.lightroom.albums.2 is already in the list",
      "photo_sources.icloud.albums.1 is not an iCloud shared album link"
    ]

    assert Setup.field_errors(:photo_source, draft, messages) ==
             {%{
                {"photo_source", "albums", 0} => "is not a Lightroom share link",
                {"photo_source", "albums", 1} => "is already in the list"
              }, ["photo_sources.icloud.albums.1 is not an iCloud shared album link"]}
  end

  test "secrets in a draft don't show in inspect" do
    refute inspect(%{x: %Secret{value: "hunter2"}}) =~ "hunter2"
  end

  describe "Wi-Fi" do
    test "a listed network asks for a password only when it has one" do
      secured = Setup.wifi_draft(%{ssid: "Home", security: :wpa2})
      assert [{"wifi", %{key: "password", type: :secret}}] = Setup.fields(:wifi, secured)
      assert Setup.fields(:wifi, Setup.wifi_draft(%{ssid: "Cafe", security: :open})) == []
      assert Setup.fields(:wifi, Setup.draft(:wifi, %{})) == []

      other = Setup.wifi_draft(nil)

      assert ["ssid", "secured", "password"] =
               Enum.map(Setup.fields(:wifi, other), &elem(&1, 1).key)

      open = Map.put(other, Setup.wifi_id("secured"), false)
      assert ["ssid", "secured"] = Enum.map(Setup.fields(:wifi, open), &elem(&1, 1).key)
    end

    test "what to join, or what's missing" do
      draft = Setup.wifi_draft(%{ssid: "Home", security: :wpa2})

      assert Setup.wifi_join(draft) == {:error, %{{"wifi", "password"} => "is required"}}

      typed = Map.put(draft, Setup.wifi_id("password"), %Secret{value: "goodpassword"})
      assert Setup.wifi_join(typed) == {:ok, {"Home", "goodpassword", false}}

      assert Setup.wifi_join(Setup.wifi_draft(%{ssid: "Cafe", security: :open})) ==
               {:ok, {"Cafe", nil, false}}

      hidden =
        Setup.wifi_draft(nil)
        |> Map.put(Setup.wifi_id("ssid"), "  Secret ")
        |> Map.put(Setup.wifi_id("secured"), false)

      # spaces are part of the name
      assert Setup.wifi_join(hidden) == {:ok, {"  Secret ", nil, true}}

      assert Setup.wifi_join(Setup.wifi_draft(%{ssid: " Home ", security: :open})) ==
               {:ok, {" Home ", nil, false}}

      for ssid <- [nil, "   "] do
        blank = Map.put(Setup.wifi_draft(nil), Setup.wifi_id("ssid"), ssid)
        assert {:error, %{{"wifi", "ssid"} => "is required"}} = Setup.wifi_join(blank)
      end
    end
  end

  describe "switches, saved by themselves" do
    @album "https://photos.icloud.com/shared/album/"

    defp icloud do
      albums = [
        %{"name" => "One", "link" => @album <> "one", "enabled" => true},
        %{"name" => "Two", "link" => @album <> "two", "enabled" => false}
      ]

      Setup.draft(
        :photo_source,
        public(%{"photo_sources" => %{"icloud" => %{"albums" => albums}}})
      )
    end

    test "a toggle, an album's, and a choice of a list are" do
      draft = Setup.draft(:photo_source, public(@immich))
      enabled = {"photo_source", "enabled"}
      ids = {"photo_source", "album_ids"}

      assert Setup.switch(:photo_source, draft, enabled) == {{:field, enabled}, true}

      assert Setup.switch(:photo_source, draft, {:choice, ids, "a1"}) ==
               {{:choice, ids, "a1"}, true}

      assert Setup.switch(:photo_source, draft, {:choice, ids, "a2"}) ==
               {{:choice, ids, "a2"}, false}

      albums = {"photo_source", "albums"}

      assert Setup.switch(:photo_source, icloud(), {"photo_source", "albums", 1, "enabled"}) ==
               {{:album, albums, @album <> "two"}, false}

      assert Setup.switch(:display, Setup.draft(:display, public(%{})), {"slideshow", "zoom"}) ==
               {{:field, {"slideshow", "zoom"}}, false}
    end

    test "nothing else is: other fields, a toggle that guards a key, Wi-Fi's" do
      draft = Setup.draft(:photo_source, public(@immich))
      home = Setup.draft(:home_assistant, public(%{}))

      assert Setup.switch(:photo_source, draft, {"photo_source", "url"}) == nil
      assert Setup.switch(:photo_source, draft, {"photo_source", "nope"}) == nil
      assert Setup.switch(:photo_source, draft, {:choice, {"photo_source", "url"}, "a1"}) == nil

      assert Setup.switch(:photo_source, draft, {:choice, {"photo_source", "album_ids"}, 1}) ==
               nil

      assert Setup.switch(:home_assistant, home, {"home_assistant", "ssl_verify"}) == nil

      assert Setup.switch(:photo_source, icloud(), {"photo_source", "albums", 5, "enabled"}) ==
               nil

      assert Setup.switch(:photo_source, icloud(), {"photo_source", "albums", 0, "name"}) == nil

      wifi = Setup.wifi_draft(nil)
      assert Setup.switch(:wifi, wifi, Setup.wifi_id("secured")) == nil

      # an album without a link yet isn't one to tell from the others
      adding = Map.update!(icloud(), {"photo_source", "albums"}, &(&1 ++ [Setup.new_album()]))
      assert Setup.switch(:photo_source, adding, {"photo_source", "albums", 2, "enabled"}) == nil
      refute Setup.switch?(:photo_source, draft, {:album, {"photo_source", "album_ids"}, "x"})
      refute Setup.switch?(:photo_source, draft, :nonsense)
    end

    test "flipped in another draft: the album of the link, wherever it is now" do
      albums = {"photo_source", "albums"}
      draft = Map.update!(icloud(), albums, &Enum.reverse/1)

      assert {:ok, switched} = Setup.switched(draft, {{:album, albums, @album <> "one"}, false})

      assert [%{"name" => "Two", "enabled" => false}, %{"name" => "One", "enabled" => false}] =
               switched[albums]

      assert Setup.switched(draft, {{:album, albums, @album <> "gone"}, true}) == :error

      ids = {"photo_source", "album_ids"}
      draft = Setup.draft(:photo_source, public(@immich))
      assert {:ok, %{^ids => ["a1", "a2"]}} = Setup.switched(draft, {{:choice, ids, "a2"}, true})
      assert {:ok, %{^ids => ["a1"]}} = Setup.switched(draft, {{:choice, ids, "a1"}, true})
      assert {:ok, %{^ids => []}} = Setup.switched(draft, {{:choice, ids, "a1"}, false})
      # a file written by hand may have one twice
      twice = %{draft | ids => ["a1", "a2", "a1"]}
      assert {:ok, %{^ids => ["a2"]}} = Setup.switched(twice, {{:choice, ids, "a1"}, false})
      assert Setup.toggle_choice(["a1", "a2", "a1"], "a1") == ["a2"]
      assert {:ok, %{^ids => ["a1"]}} = Setup.switched(draft, {{:choice, ids, "a2"}, false})

      enabled = {"photo_source", "enabled"}
      assert {:ok, %{^enabled => false}} = Setup.switched(draft, {{:field, enabled}, false})
    end

    test "a photo source's only once it's saved, or has nothing to fill in" do
      public = public(@immich)
      assert Setup.set_up?(Setup.draft(:photo_source, public, "immich"), public)
      refute Setup.set_up?(Setup.draft(:photo_source, public, "icloud"), public)
      assert Setup.set_up?(Setup.draft(:photo_source, public, "uploads"), public)
      refute Setup.set_up?(Setup.draft(:photo_source, public(%{})), public(%{}))
      assert Setup.set_up?(Setup.draft(:display, public), public)
      refute Setup.set_up?(%{Setup.type_id() => "flickr"}, public)
    end
  end
end
