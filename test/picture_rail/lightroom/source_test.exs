defmodule PictureRail.Lightroom.SourceTest do
  use ExUnit.Case, async: true

  import PictureRail.AdobeFixture

  alias PictureRail.Immich.Cache
  alias PictureRail.Lightroom.{Client, Source}
  alias PictureRail.Settings
  alias PictureRail.Setup.Field

  @moduletag :tmp_dir

  @space "5b01c3e97f204b6d8a15e0b2749fd6c1"
  @other "5b02d4fa80315c7e9b26f1c3850ae7d2"
  @link link(@space)

  # A short link's answer is remembered for as long as the tests run: each
  # test has codes of its own.
  defp short, do: "https://adobe.ly/s#{System.unique_integer([:positive])}"
  defp code("https://adobe.ly/" <> code), do: code

  defp albums(list), do: %{"albums" => list}
  defp links(links), do: albums(for link <- links, do: %{"link" => link})

  defp settings(config) do
    {:ok, settings} = Settings.parse(%{"photo_sources" => %{"lightroom" => config}})
    settings
  end

  # -- Settings --

  test "is a source of its own, with a list of albums" do
    assert Source.type() == "lightroom"
    assert Source.label() == "Lightroom"
    assert Source.cached?()

    assert [%Field{key: "albums", type: :albums, item: "Album link", private?: true, help: help}] =
             Source.fields()

    assert help =~ "lightroom.adobe.com/shares/"
    assert help =~ "adobe.ly/"
    assert help =~ "Anyone can view"
    assert {:error, _} = Source.choices("albums", links([@link]))
  end

  test "takes albums by either link, each with a name and a switch of its own" do
    short = short()
    given = albums([%{"name" => "Trip", "link" => @link, "enabled" => false}, %{"link" => short}])

    assert {:ok, section} = Field.validate(Source.fields(), "photo_source", given)

    # one without a name gets a number, and is on
    assert section["albums"] == [
             %{"name" => "Trip", "link" => @link, "enabled" => false},
             %{"name" => "Album 2", "link" => short, "enabled" => true}
           ]

    assert Source.validate(section) == {:ok, section}

    for link <- [@link <> "/", @link <> "?x=1#top", @link <> "/albums/#{id(7)}", short <> "/"] do
      assert {:ok, _} = Source.validate(links([link]))
    end

    assert Source.validate(albums([])) == {:error, ["photo_sources.lightroom.albums is required"]}
    assert Source.validate(%{}) == {:error, ["photo_sources.lightroom.albums is required"]}
  end

  test "a link that isn't one of a share is refused, by its place in the list" do
    for wrong <- [
          "nope",
          "http://lightroom.adobe.com/shares/#{@space}",
          "https://lightroom.adobe.com.example.com/shares/#{@space}",
          "https://lightroom.adobe.com/shares/short",
          "https://photos.icloud.com/shared/album/0AAtestAlbum",
          "https://adobe.ly/",
          "https://adobe.ly.example.com/abc"
        ] do
      assert Source.validate(links([wrong])) ==
               {:error, ["photo_sources.lightroom.albums.1 is not a Lightroom share link"]}
    end

    assert {:error,
            [
              "photo_sources.lightroom.albums.2 is not" <> _,
              "photo_sources.lightroom.albums.3 is not" <> _
            ]} = Source.validate(links([@link, "nope", "neither"]))
  end

  test "a link is in the list once, however it is written" do
    short = short()

    twice = [@link, short, link(@other), @link <> "/?x=1"]

    assert Source.validate(links(twice)) ==
             {:error, ["photo_sources.lightroom.albums.4 is already in the list"]}

    assert Source.validate(links([short, @link, short <> "?x=1"])) ==
             {:error, ["photo_sources.lightroom.albums.3 is already in the list"]}

    # a short link and a long one may be of the same album: both are taken
    assert {:ok, _} = Source.validate(links([short, @link]))
  end

  test "only the albums that are turned on are shown, at the size for the screen" do
    short = short()
    list = [%{"link" => @link, "enabled" => false}, %{"link" => short}]

    # the host has no screen to go by
    assert %Source.Albums{links: [^short], size: "2048"} =
             Source.lightroom(settings(albums(list)))

    none = for album <- list, do: Map.put(album, "enabled", false)
    assert Source.lightroom(settings(albums(none))) == nil

    # turned off, it has no albums to show; nor when it isn't set up
    off = Map.put(albums(list), "enabled", false)
    assert Source.lightroom(settings(off)) == nil
    assert Source.lightroom(%Settings{}) == nil
  end

  test "album links stay out of what's logged" do
    short = short()
    config = Map.put(links([@link, short]), "enabled", true)
    source = %Settings.PhotoSource{module: Source, config: config}
    albums = Source.lightroom(%Settings{photo_sources: %{"lightroom" => source}})

    assert %{links: [@link, ^short]} = albums

    for text <- [inspect(albums), inspect(source), inspect(Client.connect(albums))],
        secret <- [@space, code(short)],
        part <- [secret, String.slice(secret, 0, 8), String.slice(secret, -8, 8)] do
      refute text =~ part
    end
  end

  test "the check says what's wrong" do
    short = short()
    shares = %{@space => [album(1, [])], @other => [album(2, [])]}

    serve(Source, shares, short: %{code(short) => link(@other)})
    assert Source.check(links([@link, short])) == :ok
    # as the Setup page and the web page try it, turned off or not
    assert Source.check(albums([%{"link" => @link, "enabled" => false}])) == :ok

    assert {:error, "Not a Lightroom" <> _} = Source.check(links(["nope"]))
    assert {:error, "No album" <> _} = Source.check(albums([]))
    assert {:error, "No album" <> _} = Source.check(%{})

    # the second isn't shared any more; a short link that leads nowhere
    serve(Source, %{@space => [album(1, [])]})
    assert {:error, "Album not found" <> _} = Source.check(links([@link, link(@other)]))
    assert {:error, "Album not found" <> _} = Source.check(links([short()]))

    serve(Source, %{}, down: :transport)
    assert Source.check(links([@link])) == {:error, "Can't reach Adobe"}
    serve(Source, %{}, down: 503)
    assert Source.check(links([@link])) == {:error, "Can't reach Adobe"}
    serve(Source, %{}, down: 403)
    assert Source.check(links([@link])) == {:error, "Adobe answered 403"}
    serve(Source, %{}, raw: "<html>")
    assert Source.check(links([@link])) == {:error, "Unexpected answer from Adobe"}
  end

  test "its own statuses in words" do
    assert Source.status_message(:no_albums) == "The Lightroom album link doesn't open"
    assert Source.status_message(:albums_off) == "Every Lightroom album is off"
    assert Source.status_message(:online) == nil
  end

  # -- The cache --

  defp start_cache(name, dir, settings, test) do
    Req.Test.allow(Source, self(), fn -> GenServer.whereis(name) end)

    start_supervised!(
      {Cache,
       name: name,
       api: Client,
       label: "Lightroom",
       dir: dir,
       config: &Source.lightroom/1,
       select: fn albums, _config -> albums end,
       unset_status: :albums_off,
       settings: fn -> settings end,
       notify: &send(test, {:stats, &1}),
       app: nil}
    )
  end

  defp cache_settings(config) do
    %Settings{
      photo_sources: %{
        "lightroom" => %Settings.PhotoSource{
          module: Source,
          config: Map.put(config, "enabled", true)
        }
      },
      cache: %{window: 5, include_live_photos: true}
    }
  end

  @tag :capture_log
  test "the photo cache runs on it", %{tmp_dir: dir} do
    name = :"lightroom_cache_#{System.unique_integer([:positive])}"
    short = short()

    serve(
      Source,
      %{
        @space => [album(1, [photo(1, width: 6000, height: 4000)])],
        @other => [album(2, [photo(2, width: 4000, height: 6000)])]
      },
      short: %{code(short) => link(@other)}
    )

    start_cache(name, dir, cache_settings(links([@link, short])), self())

    assert_receive {:stats, %{status: :online, photos: 2, ready: 2}}, 2_000

    photos =
      for _ <- 1..2 do
        assert {:ok, %{id: id, path: path, width: w, height: h, clip: nil}} =
                 Source.next(name, nil, [])

        assert File.read!(path) == jpeg("2048")
        # the photo's file is named after its id: no link, no share's id
        for secret <- [@space, @other, code(short)], do: refute(path =~ secret)
        assert id =~ ~r/\A[0-9a-f]{12}\.[0-9a-f]{32}\z/
        {w, h}
      end

    assert Enum.sort(photos) == [{4000, 6000}, {6000, 4000}]
  end

  @tag :capture_log
  test "an album that doesn't open is left out; with none, it says so", %{tmp_dir: dir} do
    name = :"lightroom_cache_#{System.unique_integer([:positive])}"
    serve(Source, %{@space => [album(1, [photo(1)])]})

    start_cache(name, dir, cache_settings(links([link(@other), @link])), self())
    assert_receive {:stats, %{status: :online, photos: 1, ready: 1}}, 2_000
    stop_supervised!(Cache)

    serve(Source, %{})
    start_cache(name, Path.join(dir, "none"), cache_settings(links([@link])), self())
    assert_receive {:stats, %{status: :no_albums}}, 2_000
    assert Source.status_message(:no_albums) =~ "doesn't open"
  end

  @tag :capture_log
  test "with every album off it waits, and says so", %{tmp_dir: dir} do
    name = :"lightroom_cache_#{System.unique_integer([:positive])}"
    config = albums([%{"link" => @link, "enabled" => false}])
    start_cache(name, dir, cache_settings(config), self())
    assert %{status: :albums_off, photos: 0} = Source.stats(name)
  end

  test "its process starts from the child spec, with its share of the memory" do
    name = :"lightroom_source_#{System.unique_integer([:positive])}"
    start_supervised!(Source.child_spec(name: name, config: %{}, share: 0.25))
    state = :sys.get_state(name)

    assert state.api == Client
    assert state.dir == PictureRail.Paths.photo_cache_dir("lightroom")
    assert state.opts.max_bytes == Cache.max_bytes(0.25)
    assert state.opts.label == "Lightroom"
    assert state.opts.type == "lightroom"
  end
end
