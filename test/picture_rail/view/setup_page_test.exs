defmodule PictureRail.View.SetupPageTest do
  use ExUnit.Case, async: true

  alias PictureRail.App.Pairing
  alias PictureRail.{Settings, Setup, WhatsNew}
  alias PictureRail.Setup.Secret
  alias PictureRail.View.SetupPage

  defp exposed(map) do
    {:ok, settings} = Settings.parse(map)
    %{settings: Settings.public(settings)}
  end

  @immich %{
    "photo_sources" => %{
      "immich" => %{
        "url" => "https://photos.example.com",
        "api_key" => "k",
        "album_ids" => ["a1", "a2", "a3"]
      }
    },
    "home_assistant" => %{"url" => "http://homeassistant.local:8123", "token" => "t"},
    "slideshow" => %{"interval_ms" => 10_000, "fade_ms" => 1_250}
  }

  test "section summaries" do
    settings = exposed(@immich)
    assert SetupPage.section_summary(:photo_source, settings) == "Immich"

    assert SetupPage.section_summary(:photo_source, settings, %{status: :online, photos: 40}) ==
             "Immich · 40 photos"

    assert SetupPage.section_summary(:home_assistant, settings) == "homeassistant.local"
    assert SetupPage.section_summary(:display, settings) == "Every 10 s · fade 1.25 s"
    assert SetupPage.section_summary(:photo_source, exposed(%{})) == "Not set up"
    assert SetupPage.section_summary(:home_assistant, exposed(%{})) == "Not set up"
    assert SetupPage.section_summary(:photo_source, nil) == "Not set up"

    uploads = exposed(%{"photo_sources" => %{"uploads" => %{}}})
    assert SetupPage.section_summary(:photo_source, uploads) == "Uploads"

    # every source that is turned on; none of them, when all are off
    both = put_in(@immich, ["photo_sources", "uploads"], %{})

    assert SetupPage.section_summary(:photo_source, exposed(both), %{status: :online, photos: 52}) ==
             "Immich + Uploads · 52 photos"

    all =
      put_in(both, ["photo_sources", "icloud"], %{
        "albums" => [%{"link" => "https://photos.icloud.com/shared/album/one"}]
      })

    assert SetupPage.section_summary(:photo_source, exposed(all), %{status: :online, photos: 52}) ==
             "3 sources · 52 photos"

    off = exposed(%{"photo_sources" => %{"uploads" => %{"enabled" => false}}})
    assert SetupPage.section_summary(:photo_source, off, %{status: :unconfigured}) == "Turned off"

    assert SetupPage.section_summary(:photo_source, uploads, %{status: :online, photos: 12}) ==
             "Uploads · 12 photos"

    assert SetupPage.section_summary(:photo_source, uploads, %{status: :empty, photos: 0}) ==
             "Uploads"
  end

  test "field rows of a section: values, masked or set secrets, bounds, choices" do
    public = exposed(@immich).settings
    draft = Setup.draft(:photo_source, public)

    setup = %{
      section: :photo_source,
      draft: draft,
      errors: %{{"photo_source", "url"} => "must start with http:// or https://"},
      choices: %{{"photo_source", "album_ids"} => :loading}
    }

    assert SetupPage.field_rows(setup, public, nil) == [
             {:toggle, {"photo_source", "enabled"}, "Show Immich photos", true, nil},
             {:text, {"photo_source", "url"}, "Server URL", "https://photos.example.com", true,
              "must start with http:// or https://"},
             {:text, {"photo_source", "api_key"}, "API key", "•••• set", true, nil},
             {:choices, {"photo_source", "album_ids"}, "Albums", :loading, ["a1", "a2", "a3"],
              nil}
           ]

    typed = %{setup | draft: Map.put(draft, {"photo_source", "api_key"}, %Secret{value: "abc"})}

    assert {:text, _, _, "•••", true, nil} =
             typed |> SetupPage.field_rows(public, nil) |> Enum.at(2)

    unset = Setup.draft(:home_assistant, exposed(%{}).settings)

    assert [
             {:text, _, "Server URL", nil, false, nil},
             {:text, _, "Access token", nil, false, nil},
             {:toggle, {"home_assistant", "ssl_verify"}, _, true, nil}
           ] =
             SetupPage.field_rows(
               %{section: :home_assistant, draft: unset, errors: %{}, choices: %{}},
               exposed(%{}).settings,
               nil
             )

    display = %{
      section: :display,
      draft: Setup.draft(:display, exposed(%{}).settings),
      errors: %{},
      choices: %{}
    }

    rows = SetupPage.field_rows(display, exposed(%{}).settings, nil)
    assert {:stepper, _, "Photo interval", "6 s", true, true, nil} = hd(rows)
    assert {:stepper, _, "Fade", "1.5 s", true, true, nil} = Enum.at(rows, 1)

    at_min = put_in(display, [:draft, {"slideshow", "fade_ms"}], 0)

    assert {:stepper, _, "Fade", "0 s", false, true, nil} =
             at_min |> SetupPage.field_rows(exposed(%{}).settings, nil) |> Enum.at(1)
  end

  test "durations" do
    assert SetupPage.seconds(6_000) == "6 s"
    assert SetupPage.seconds(500) == "0.5 s"
    assert SetupPage.seconds(0) == "0 s"
  end

  test "Wi-Fi: the overview line, the status and each network's line" do
    connected = %{status: :connected, ssid: "Home", ip: "192.168.1.40", trial: nil, result: nil}
    assert SetupPage.section_summary(:wifi, nil, nil, connected) == "Home · 192.168.1.40"
    assert SetupPage.section_summary(:wifi, nil, nil, %{status: :disconnected}) == "Not connected"

    assert SetupPage.wifi_status(connected) == {"Connected to Home · 192.168.1.40", :sky}

    assert {"Connecting to Cafe...", _} =
             SetupPage.wifi_status(%{connected | trial: %{ssid: "Cafe"}})

    assert SetupPage.wifi_status(%{connected | result: {:failed, :wrong_password, "Cafe"}}) ==
             {"Wrong password for Cafe, back on Home", :red}

    assert {"Couldn't connect to Far", :red} =
             SetupPage.wifi_status(%{
               status: :disconnected,
               ssid: nil,
               trial: nil,
               result: {:failed, :timeout, "Far"}
             })

    assert SetupPage.wifi_status(%{status: :disconnected, trial: nil, result: nil}) ==
             {"Not connected", :peach}

    assert SetupPage.network_line(%{security: :wpa2, signal: 72}) == "WPA2 · 72%"
    assert SetupPage.network_line(%{security: :wpa3_only, signal: 5}) =~ "may not work"
  end

  test "the overview offers the web page while connected: beside the pills, or under them" do
    assert SetupPage.code("01234567") == "0123 4567"

    connected = %{status: :connected, ip: "192.168.1.40", ssid: "Home"}

    # as the :pairing controller exposes it, for a network
    pairing = fn code, network ->
      state = %{code: code, forget_failed?: false, address: "http://frame.local"}
      Pairing.expose(state, %{network: network}, true)
    end

    ctx =
      Map.merge(exposed(@immich), %{
        photos: nil,
        panel: nil,
        network: connected,
        pairing: pairing.("01234567", connected),
        portrait?: false,
        content_w: 1574,
        content_h: 782
      })

    # landscape: one block, on the first page
    assert [{:block, h, _}] = SetupPage.blocks(ctx, :setup)
    assert h <= ctx.content_h

    # portrait: the pills, then the phone's section
    portrait = %{ctx | portrait?: true, content_w: 1048, content_h: 1100}
    blocks = SetupPage.blocks(portrait, :setup)
    assert [{:heading, _, "Settings"} | _] = blocks
    assert Enum.count(blocks, &match?({:row, _, [_], _}, &1)) == 5
    assert Enum.any?(blocks, &match?({:heading, _, "Settings on your phone"}, &1))

    # not connected (no QR code), or no code yet: only the pills
    for pairing <- [
          pairing.("01234567", %{connected | status: :disconnected}),
          pairing.(nil, connected)
        ] do
      ctx = %{ctx | pairing: pairing}
      assert pairing.qr == nil
      assert [{:heading, _, "Settings"} | rows] = SetupPage.blocks(ctx, :setup)
      assert length(rows) == 5
    end
  end

  test "the overview's last pill is What's new, and says the version that runs" do
    ctx =
      Map.merge(exposed(@immich), %{
        photos: nil,
        panel: nil,
        network: nil,
        pairing: nil,
        portrait?: true,
        content_w: 1048,
        content_h: 1100
      })

    assert {:row, _, [pill], _} = ctx |> SetupPage.blocks(:setup) |> List.last()
    drawn = inspect(pill, limit: :infinity, printable_limit: :infinity)

    assert drawn =~ "WHAT'S NEW"
    assert drawn =~ "Picture Rail " <> WhatsNew.running()
  end

  test "What's new: a heading per version, then a row per item, as tall as its lines" do
    ctx = %{portrait?: false, content_w: 1574, content_h: 782}
    blocks = SetupPage.blocks(ctx, {:setup, :whats_new})

    headings = for {:heading, _, title} <- blocks, do: title
    assert headings == Enum.map(WhatsNew.releases(), &WhatsNew.title/1)

    rows = for {:row, h, [item], {:heading, _, _}} <- blocks, do: {h, item}
    assert length(rows) == WhatsNew.releases() |> Enum.flat_map(& &1.items) |> length()

    lines = fn item ->
      drawn = inspect(item.(), limit: :infinity, printable_limit: :infinity)
      for [_, line] <- Regex.scan(~r/content: "([^"]*)"/, drawn), do: line
    end

    # a row is as tall as the lines drawn in it, and they are the item's words
    items = Enum.flat_map(WhatsNew.releases(), & &1.items)

    for {{h, item}, text} <- Enum.zip(rows, items) do
      drawn = lines.(item)
      assert drawn != []
      assert h == length(drawn) * 36
      assert h <= ctx.content_h
      assert Enum.join(drawn, " ") == text
    end

    # a narrow page has more lines for the same items, and a line there fits
    narrow = SetupPage.blocks(%{ctx | content_w: 400.0}, {:setup, :whats_new})
    height = fn blocks -> Enum.sum(for {:row, h, _, _} <- blocks, do: h) end
    assert height.(narrow) > height.(blocks)

    narrow_lines = for {:row, _, [item], _} <- narrow, line <- lines.(item), do: line
    assert length(narrow_lines) > length(items)
    assert Enum.all?(narrow_lines, &(String.length(&1) <= 24))
  end

  test "five pills beside the phone's column fit a short screen" do
    connected = %{status: :connected, ip: "192.168.1.40", ssid: "Home"}
    state = %{code: "01234567", forget_failed?: false, address: "http://frame.local"}

    ctx =
      Map.merge(exposed(@immich), %{
        photos: nil,
        panel: nil,
        network: connected,
        pairing: Pairing.expose(state, %{network: connected}, true),
        portrait?: false,
        content_w: 1000,
        content_h: 500
      })

    # the pills are shorter than they'd like to be (96)
    assert [{:block, h, _}] = SetupPage.blocks(ctx, :setup)
    assert h <= ctx.content_h
    assert h == 38 + 5 * (80 + 12)
  end

  test "a list of albums: a row each, with its switch and its own error" do
    album = "https://photos.icloud.com/shared/album/"

    source = %{
      "albums" => [
        %{"name" => "Trip", "link" => album <> "one"},
        %{"link" => album <> "two", "enabled" => false}
      ]
    }

    public = exposed(%{"photo_sources" => %{"icloud" => source}}).settings
    {one, two} = {{"photo_source", "albums", 0}, {"photo_source", "albums", 1}}

    setup = %{
      section: :photo_source,
      draft: Setup.draft(:photo_source, public),
      errors: %{two => "is wrong"},
      choices: %{},
      check: nil,
      message: nil,
      saving?: false
    }

    assert SetupPage.field_rows(setup, public, nil) == [
             {:toggle, {"photo_source", "enabled"}, "Show iCloud photos", true, nil},
             {:albums, {"photo_source", "albums"}, "Albums",
              [
                {one, "Trip", album <> "one", true, nil},
                {two, "Album 2", album <> "two", false, "is wrong"}
              ], nil}
           ]

    ctx = %{
      setup: setup,
      settings: %{settings: public},
      photos: nil,
      panel: nil,
      portrait?: true,
      cols: 2,
      content_w: 768,
      content_h: 1000
    }

    # the one with an error is taller; a wide screen draws them too
    for ctx <- [ctx, %{ctx | portrait?: false, cols: 4, content_w: 1574}] do
      blocks = SetupPage.blocks(ctx, {:setup, :photo_source})

      [_heading, {:block, h1, _}, {:block, h2, _}, {:block, h1, add} | _] =
        Enum.drop_while(blocks, &(not match?({:heading, _, "Albums"}, &1)))

      assert h2 > h1
      assert inspect(add, limit: :infinity, printable_limit: :infinity) =~ "ADD ALBUM LINK"
    end

    # an album's own screen: its name and link, in place of the fields
    link = {"photo_source", "albums", 1, "link"}

    assert SetupPage.album_rows(setup, two) == [
             {:text, {"photo_source", "albums", 1, "name"}, "Name", "Album 2", true, nil},
             {:text, link, "Album link", "photos.icloud.com/shared/album/two", true, "is wrong"}
           ]

    screen = fn setup ->
      blocks = SetupPage.blocks(%{ctx | setup: setup}, {:setup, :photo_source})
      {blocks, inspect(blocks, limit: :infinity, printable_limit: :infinity)}
    end

    {[{:heading, _, "Album 2"} | _], shown} = screen.(Map.put(setup, :album, two))
    assert shown =~ "DONE" and shown =~ "CANCEL" and shown =~ "REMOVE"
    refute shown =~ "SAVE\""

    adding =
      setup
      |> put_in(
        [:draft, {"photo_source", "albums"}],
        setup.draft[{"photo_source", "albums"}] ++ [Setup.new_album()]
      )
      |> Map.merge(%{album: {"photo_source", "albums", 2}, album_new?: true})

    {[{:heading, _, "Add album link"} | _], shown} = screen.(adding)
    assert shown =~ "not set"
    refute shown =~ "REMOVE"

    # the keyboard, on its link
    editing = %{editing: link, edits: 1, reveal?: false, keyboard: Setup.Keyboard.new()}

    editor =
      SetupPage.editor(%{ctx | setup: Map.merge(setup, editing)} |> Map.put(:size, {800, 1280}))

    shown = inspect(editor, limit: :infinity, printable_limit: :infinity)
    assert shown =~ "ALBUM LINK"
    assert shown =~ album <> "two"

    assert SetupPage.link_text(album <> "abcdefgh/?x=1", 100) ==
             "photos.icloud.com/shared/album/abcdefgh"

    assert SetupPage.link_text(album <> "abcdefgh", 10) == "…/abcdefgh"
  end

  test "Lightroom's albums are listed the same way, by either link" do
    long = "https://lightroom.adobe.com/shares/" <> String.duplicate("0c", 16)
    short = "https://adobe.ly/touchTest1"

    source = %{
      "albums" => [%{"name" => "Trip", "link" => short}, %{"link" => long, "enabled" => false}]
    }

    public = exposed(%{"photo_sources" => %{"lightroom" => source}}).settings
    {one, two} = {{"photo_source", "albums", 0}, {"photo_source", "albums", 1}}

    setup = %{
      section: :photo_source,
      draft: Setup.draft(:photo_source, public),
      errors: %{two => "is not a Lightroom share link"},
      choices: %{},
      check: nil,
      message: nil,
      saving?: false
    }

    assert SetupPage.field_rows(setup, public, nil) == [
             {:toggle, {"photo_source", "enabled"}, "Show Lightroom photos", true, nil},
             {:albums, {"photo_source", "albums"}, "Albums",
              [
                {one, "Trip", short, true, nil},
                {two, "Album 2", long, false, "is not a Lightroom share link"}
              ], nil}
           ]

    assert SetupPage.album_rows(setup, one) == [
             {:text, {"photo_source", "albums", 0, "name"}, "Name", "Trip", true, nil},
             {:text, {"photo_source", "albums", 0, "link"}, "Album link", "adobe.ly/touchTest1",
              true, nil}
           ]

    assert SetupPage.section_summary(:photo_source, %{settings: public}) == "Lightroom"
  end
end
