defmodule PictureRail.ICloud.SourceTest do
  use ExUnit.Case, async: true

  alias PictureRail.ICloud.{Client, Source}
  alias PictureRail.Immich.{Album, Asset, Cache}
  alias PictureRail.Settings
  alias PictureRail.Setup.Field

  @moduletag :tmp_dir

  @id "0AAtestAlbum_one-1234567"
  @other "0BBtestAlbum_two-1234567"
  @link "https://photos.icloud.com/shared/album/#{@id}/"
  @jpeg <<0xFF, 0xD8, 0xFF, "photo">>

  # -- A stand-in for iCloud --

  defp field(value), do: %{"value" => value}

  # The fields of one of a record's files.
  defp file(name, checksum, width, height, type \\ "public.jpeg") do
    %{
      "#{name}Res" =>
        field(%{
          "fileChecksum" => Base.encode64(checksum),
          "downloadURL" => "https://content.example.com/#{checksum}/${f}?e=1"
        }),
      "#{name}FileType" => field(type),
      "#{name}Width" => field(width),
      "#{name}Height" => field(height)
    }
  end

  defp medium(checksum), do: file("resJPEGMed", checksum, 2048, 1536)

  # An asset and the master it was made from, as records.
  defp photo(name, master_files, opts \\ []) do
    fields = Enum.reduce(master_files, %{}, &Map.merge(&2, &1))

    master =
      Map.merge(
        %{
          "dataClassType" => field(opts[:class] || 1),
          "itemType" => field("public.heic"),
          "originalOrientation" => field(opts[:orientation] || 1)
        },
        fields
      )

    asset =
      Map.merge(
        %{"masterRef" => field(%{"recordName" => "master/#{name}+="})},
        opts[:edit] || %{}
      )

    {%{"recordName" => name, "recordType" => "CPLAsset", "fields" => asset},
     %{"recordName" => "master/#{name}+=", "recordType" => "CPLMaster", "fields" => master}}
  end

  # Answers for albums `%{id => [photo]}`; an id it doesn't have isn't
  # shared. `opts`: `page` (photos per page), `private` (ids that need an
  # account), `down`/`content` (`:transport` or a status for the API / the
  # files).
  defp serve(albums, opts \\ []) do
    Req.Test.stub(Source, fn conn ->
      case {opts[:down], conn.host} do
        {:transport, _} -> Req.Test.transport_error(conn, :econnrefused)
        {status, _} when is_integer(status) -> Plug.Conn.send_resp(conn, status, "")
        {nil, "content.example.com"} -> send_file(conn, opts)
        {nil, _} -> Req.Test.json(conn, answer(conn, albums, opts))
      end
    end)
  end

  defp send_file(conn, opts) do
    assert conn.request_path =~ ~r{/photo\.jpg$}

    conn
    |> Plug.Conn.put_resp_content_type(opts[:type] || "image/jpeg", nil)
    |> Plug.Conn.send_resp(opts[:content] || 200, @jpeg)
  end

  defp answer(conn, albums, opts) do
    body = conn |> Req.Test.raw_body() |> IO.iodata_to_binary() |> Jason.decode!()

    case Path.split(conn.request_path) |> Enum.take(-3) do
      ["public", "records", "resolve"] ->
        assert conn.host == "ckdatabasews.icloud.com"
        %{"shortGUIDs" => [%{"value" => id}]} = body
        %{"results" => [resolved(id, albums, opts)]}

      ["shared", "records", action] ->
        # the server, token and zone the link resolved to
        assert conn.host == "p1.example.com"
        %{"zoneID" => %{"zoneName" => "zone-" <> id}} = body
        query = Plug.Conn.fetch_query_params(conn).query_params
        assert %{"publicAccessAuthToken" => "token", "sharing_url_key" => ^id} = query
        records(action, body, albums[id], opts)
    end
  end

  defp resolved(id, albums, opts) do
    cond do
      not is_map_key(albums, id) ->
        %{"serverErrorCode" => "NOT_FOUND"}

      id in Keyword.get(opts, :private, []) ->
        %{"zoneID" => %{"zoneName" => "zone-#{id}"}}

      true ->
        %{
          "zoneID" => %{"zoneName" => "zone-#{id}"},
          "share" => %{"fields" => %{"cloudkit.title" => field("Trip")}},
          "anonymousPublicAccess" => %{
            "token" => "token",
            "databasePartition" => "https://p1.example.com:443"
          }
        }
    end
  end

  defp records("lookup", %{"records" => [%{"recordName" => name}]}, photos, _opts) do
    found =
      photos |> Enum.flat_map(&Tuple.to_list/1) |> Enum.find(&(&1["recordName"] == name))

    %{"records" => [found || %{"recordName" => name, "serverErrorCode" => "NOT_FOUND"}]}
  end

  defp records("query", %{"query" => %{"recordType" => "HyperionIndex" <> _}}, photos, _opts) do
    %{
      "records" => [%{"fields" => %{"itemCount" => field(length(photos))}}],
      "syncToken" => "s#{length(photos)}"
    }
  end

  defp records("query", %{"query" => query}, photos, opts) do
    ["ASCENDING", rank] = Enum.map(query["filterBy"], & &1["fieldValue"]["value"])
    {assets, masters} = photos |> Enum.slice(rank, opts[:page] || 100) |> Enum.unzip()
    %{"records" => masters ++ assets}
  end

  defp client(ids \\ [@id]), do: Client.connect(%{ids: ids})

  defp list(client) do
    {:ok, albums} = Client.list_albums(client)
    Client.list_album_images(client, Enum.map(albums, & &1.id), {0, 0, 0})
  end

  defp config(links), do: %{"links" => links}

  # -- Settings --

  defp albums(list), do: %{"albums" => list}

  test "takes albums, each with a name and a switch of its own" do
    other = "https://photos.icloud.com/shared/album/#{@other}"
    given = albums([%{"name" => "Trip", "link" => @link, "enabled" => false}, %{"link" => other}])

    assert {:ok, section} = Field.validate(Source.fields(), "photo_source", given)

    # one without a name gets a number, and is on
    assert section["albums"] == [
             %{"name" => "Trip", "link" => @link, "enabled" => false},
             %{"name" => "Album 2", "link" => other, "enabled" => true}
           ]

    assert Source.validate(section) == {:ok, section}

    assert {:error, ["photo_sources.icloud.albums.2 is not an iCloud" <> _]} =
             Source.validate(albums([%{"link" => @link}, %{"name" => "x", "link" => "nope"}]))

    for wrong <- ["text", [@link], [%{"name" => "No link"}], [%{"link" => @link, "enabled" => 1}]] do
      assert {:error, ["photo_source.albums must be a list of albums" <> _]} =
               Field.validate(Source.fields(), "photo_source", albums(wrong))
    end

    assert Source.validate(albums([])) == {:error, ["photo_sources.icloud.albums is required"]}

    # an album is there once, however its link is written
    twice = [
      %{"link" => @link},
      %{"link" => other},
      %{"link" => String.trim_trailing(@link, "/") <> "?x=1"}
    ]

    assert Source.validate(albums(twice)) ==
             {:error, ["photo_sources.icloud.albums.3 is already in the list"]}
  end

  test "only the albums that are turned on are shown" do
    other = "https://photos.icloud.com/shared/album/#{@other}"
    list = [%{"link" => @link, "enabled" => false}, %{"link" => other}]
    assert {:ok, settings} = Settings.parse(%{"photo_sources" => %{"icloud" => albums(list)}})
    assert %{ids: [@other]} = Source.icloud(settings)

    none = for album <- list, do: Map.put(album, "enabled", false)
    assert {:ok, settings} = Settings.parse(%{"photo_sources" => %{"icloud" => albums(none)}})
    assert Source.icloud(settings) == nil
  end

  test "links alone, from an earlier version, are albums numbered in turn" do
    other = "https://photos.icloud.com/shared/album/#{@other}"

    assert {:ok, section} =
             Field.validate(Source.fields(), "photo_source", config([@link, other]))

    assert {:ok, read} = Source.validate(section)

    assert read == %{
             "albums" => [
               %{"name" => "Album 1", "link" => @link, "enabled" => true},
               %{"name" => "Album 2", "link" => other, "enabled" => true}
             ]
           }

    # saved since without the links being taken out: each is there once
    both = Map.merge(section, albums([%{"name" => "Trip", "link" => @link, "enabled" => false}]))

    assert {:ok, %{"albums" => [%{"name" => "Trip", "enabled" => false}, %{"name" => "Album 2"}]}} =
             Source.validate(both)
  end

  test "takes one or more album links, and nothing else" do
    assert {:ok, section} = Field.validate(Source.fields(), "photo_source", config(@link))
    assert section["links"] == [@link]
    assert {:ok, %{"albums" => [%{"link" => @link}]}} = Source.validate(section)

    for links <- [
          [@link, "https://photos.icloud.com/shared/album/#{@other}"],
          String.trim_trailing(@link, "/"),
          @link <> "?x=1#top",
          "  #{@link},\n https://photos.icloud.com/shared/album/#{@other} "
        ] do
      assert {:ok, _} = Source.validate(config(links))
    end

    for nothing <- [" ", [], [""]] do
      assert {:ok, section} = Field.validate(Source.fields(), "photo_source", config(nothing))
      assert Source.validate(section) == {:error, ["photo_sources.icloud.albums is required"]}
    end

    for links <- [
          "https://www.icloud.com/sharedalbum/#B0abc",
          "http://photos.icloud.com/shared/album/#{@id}",
          "https://photos.icloud.com.example.com/shared/album/#{@id}",
          "https://photos.icloud.com/shared/album/",
          ["nonsense", @link]
        ] do
      assert {:error, ["photo_sources.icloud.albums.1 is not an iCloud" <> _]} =
               Source.validate(config(links))
    end

    assert {:error,
            [
              "photo_sources.icloud.albums.2 is not" <> _,
              "photo_sources.icloud.albums.3 is not" <> _
            ]} =
             Source.validate(config([@link, "nope", "neither"]))

    assert {:error, _} = Source.choices("links", config(@link))
  end

  test "the settings file selects it, and the cache gets the albums' ids" do
    section = %{"links" => "#{@link} #{@link}"}
    assert {:ok, settings} = Settings.parse(%{"photo_sources" => %{"icloud" => section}})
    assert %{ids: [@id]} = Source.icloud(settings)
    assert Source.icloud(%Settings{}) == nil

    # turned off, it has no albums to show
    off = %{"photo_sources" => %{"icloud" => Map.put(section, "enabled", false)}}
    assert {:ok, settings} = Settings.parse(off)
    assert Source.icloud(settings) == nil

    # as files had it when there was one source at a time
    older = %{"photo_source" => Map.put(section, "type", "icloud")}
    assert {:ok, settings} = Settings.parse(older)
    assert %{ids: [@id]} = Source.icloud(settings)
  end

  test "the check says what's wrong" do
    serve(%{@id => []})
    assert Source.check(config(@link)) == :ok
    assert {:error, "Not an iCloud" <> _} = Source.check(config("nope"))
    assert {:error, _} = Source.check(%{})

    two = "#{@link} https://photos.icloud.com/shared/album/#{@other}"
    assert {:error, "Album not found" <> _} = Source.check(config(two))

    serve(%{@id => []}, private: [@id])
    assert {:error, "The album isn't shared" <> _} = Source.check(config(@link))

    # as the Setup page and the web page try it, turned off or not
    serve(%{@id => []})
    assert Source.check(albums([%{"link" => @link, "enabled" => false}])) == :ok
    assert {:error, "No album" <> _} = Source.check(albums([]))

    serve(%{}, down: :transport)
    assert Source.check(config(@link)) == {:error, "Can't reach iCloud"}
  end

  test "its own statuses in words" do
    assert Source.status_message(:no_albums) =~ "link"
    assert Source.status_message(:albums_off) == "Every iCloud album is off"
    assert Source.status_message(:online) == nil
  end

  # -- Listing --

  test "album links stay out of what's logged" do
    config = %{"albums" => [%{"name" => "Trip", "link" => @link}], "enabled" => true}
    source = %Settings.PhotoSource{module: Source, config: config}
    albums = Source.icloud(%Settings{photo_sources: %{"icloud" => source}})
    assert %{ids: [@id]} = albums
    refute inspect(albums) =~ @id
    refute inspect(source) =~ @id
  end

  test "lists albums with what changes when they do, without the link's id" do
    serve(%{@id => [photo("P1", [medium("m1")])]})

    assert {:ok, [%Album{name: "Trip", asset_count: 1, updated_at: "s1"} = album]} =
             Client.list_albums(client())

    refute album.id =~ @id
    refute inspect(client()) =~ @id
    assert {:ok, [%Asset{id: id}]} = list(client())
    refute id =~ @id
  end

  test "an album that can't be opened is left out; no answer is an error" do
    serve(%{@id => []})
    assert {:ok, [_one]} = Client.list_albums(client([@other, @id]))

    for down <- [:transport, 503, 429] do
      serve(%{}, down: down)
      assert Client.list_albums(client()) == {:error, :offline}
    end
  end

  test "lists every page, and a photo in two albums once" do
    photos = for n <- 1..5, do: photo("P#{n}", [medium("m#{n}")])
    serve(%{@id => photos, @other => [hd(photos), photo("Q1", [medium("q1")])]}, page: 2)

    assert {:ok, assets} = list(client([@id, @other]))
    checksums = Enum.map(assets, &Base.decode64!(&1.checksum))
    assert checksums == ["m1", "m2", "m3", "m4", "m5", "q1"]
  end

  test "picks the file to show" do
    thumb = file("resJPEGThumb", "thumb", 480, 360)
    heic = file("resOriginal", "heic", 1500, 1000, "public.heic")
    png = file("resOriginal", "png", 1170, 2000, "public.png")

    pick = fn files, opts ->
      serve(%{@id => [photo("P1", files, opts)]})
      {:ok, assets} = list(client())
      Enum.map(assets, &{Base.decode64!(&1.checksum), &1.width, &1.height})
    end

    assert pick.([thumb, heic, medium("medium")], []) == [{"medium", 2048, 1536}]
    # a small photo has no medium JPEG
    assert pick.([thumb, png], []) == [{"png", 1170, 2000}]
    assert pick.([thumb, heic], []) == [{"thumb", 480, 360}]
    # an original on its side, or huge
    assert pick.([thumb, png], orientation: 6) == [{"thumb", 480, 360}]
    huge = file("resOriginal", "huge", 9000, 6000)
    assert pick.([thumb, huge], []) == [{"thumb", 480, 360}]
    # the edited photo, not the one before the edit
    assert pick.([medium("before")], edit: medium("after")) == [{"after", 2048, 1536}]
    # nothing to show
    assert pick.([heic], []) == []
    assert pick.([medium("poster")], class: 2) == []
  end

  test "a record name that isn't a plain name is left out" do
    serve(%{@id => [photo("../../P1", [medium("m1")])]})
    assert list(client()) == {:ok, []}
  end

  # -- Downloading --

  test "downloads a photo", %{tmp_dir: dir} do
    path = Path.join(dir, "p")
    serve(%{@id => [photo("P1", [medium("m1")])]})
    {:ok, [%{id: id}]} = list(client())

    assert Client.download_preview(client(), id, path) == :ok
    assert File.read!(path) == @jpeg
  end

  test "a failed download leaves no file, and only a missing photo is final",
       %{tmp_dir: dir} do
    path = Path.join(dir, "p")
    albums = %{@id => [photo("P1", [medium("m1")])]}
    serve(albums)
    {:ok, [%{id: id}]} = list(client())
    download = fn id -> Client.download_preview(client(), id, path) end

    # refused: iCloud is limiting us
    serve(albums, content: 403)
    assert download.(id) == {:error, :offline}
    serve(albums, content: 404)
    assert download.(id) == {:error, {:http_error, 404}}
    serve(albums, type: "image/heic")
    assert download.(id) == {:error, {:unsupported_format, "image/heic"}}

    # removed from the album since it was listed
    serve(%{@id => []})
    assert download.(id) == {:error, {:http_error, 404}}
    assert download.("unknown.P1") == {:error, {:http_error, 404}}
    refute File.exists?(path)
  end

  test "the photo cache runs on it", %{tmp_dir: dir} do
    test = self()
    name = :"icloud_cache_#{System.unique_integer([:positive])}"
    serve(%{@id => for(n <- 1..2, do: photo("P#{n}", [medium("m#{n}")]))})
    Req.Test.allow(Source, self(), fn -> GenServer.whereis(name) end)

    settings = %Settings{
      photo_sources: %{
        "icloud" => %Settings.PhotoSource{
          module: Source,
          config: Map.put(config(@link), "enabled", true)
        }
      },
      cache: %{window: 5, include_live_photos: true}
    }

    start_supervised!(
      {Cache,
       name: name,
       api: Client,
       label: "iCloud",
       dir: dir,
       config: &Source.icloud/1,
       select: fn albums, _config -> albums end,
       settings: fn -> settings end,
       notify: &send(test, {:stats, &1}),
       app: nil}
    )

    assert_receive {:stats, %{status: :online, photos: 2, ready: 2}}, 2_000
    assert {:ok, %{path: path, width: 2048, height: 1536, clip: nil}} = Source.next(name, nil, [])
    assert File.read!(path) == @jpeg
  end
end
