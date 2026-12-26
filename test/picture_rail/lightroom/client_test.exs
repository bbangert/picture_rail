defmodule PictureRail.Lightroom.ClientTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import PictureRail.AdobeFixture

  alias PictureRail.Immich.{Album, Asset}
  alias PictureRail.Lightroom.Client

  @moduletag :tmp_dir

  @space "5a01c3e97f204b6d8a15e0b2749fd6c1"
  @other "5a02d4fa80315c7e9b26f1c3850ae7d2"
  @day ~D[2026-03-09]

  setup do
    %{stub: :"lightroom_#{System.unique_integer([:positive])}"}
  end

  # A short link's answer is remembered for as long as the tests run: each
  # test has codes of its own.
  defp code, do: "t#{System.unique_integer([:positive])}"
  defp short(code), do: "https://adobe.ly/" <> code

  defp client(stub, links, opts \\ []) do
    {size, opts} = Keyword.pop(opts, :size, "2048")
    Client.new(links, size, Keyword.merge([plug: {Req.Test, stub}, today: fn -> @day end], opts))
  end

  defp list(client) do
    {:ok, albums} = Client.list_albums(client)
    Client.list_album_images(client, Enum.map(albums, & &1.id), {0, 0, 0})
  end

  defp requests(host) do
    receive do
      {:adobe, ^host, path} -> [path | requests(host)]
    after
      0 -> []
    end
  end

  # -- Links --

  test "tells a long link from a short one, and from anything else" do
    assert Client.identify(link(@space)) == {:space, @space}
    assert Client.identify(link(@space) <> "/") == {:space, @space}
    assert Client.identify(link(@space) <> "?x=1#top") == {:space, @space}
    assert Client.identify(link(@space) <> "/albums/" <> id(7)) == {:space, @space}
    assert Client.identify("https://adobe.ly/4aBcD_e-F") == {:short, "4aBcD_e-F"}
    assert Client.identify("https://adobe.ly/4aBcDeF/?x=1") == {:short, "4aBcDeF"}

    for wrong <- [
          "nonsense",
          "",
          "http://lightroom.adobe.com/shares/#{@space}",
          "https://lightroom.adobe.com.example.com/shares/#{@space}",
          "https://lightroom.adobe.com/shares/#{String.slice(@space, 1..-1//1)}",
          "https://lightroom.adobe.com/shares/#{@space}0",
          "https://lightroom.adobe.com/shares/#{String.upcase(id(0xABCDEF))}",
          "https://lightroom.adobe.com/gallery/#{@space}",
          "https://adobe.ly/",
          "https://adobe.ly/a/b",
          "https://adobe.ly.example.com/abc",
          "http://adobe.ly/abc",
          "https://adobe.ly/abc def"
        ] do
      assert Client.identify(wrong) == nil, wrong
    end
  end

  test "picks the size for the screen" do
    assert Client.rendition({1920, 1080}) == "2048"
    assert Client.rendition({1366, 768}) == "2048"
    assert Client.rendition({800, 1280}) == "1280"
    assert Client.rendition({1280, 800}) == "1280"
    assert Client.rendition({1281, 1}) == "2048"
    assert Client.rendition(nil) == "2048"
  end

  test "a short link is asked once, and where it points remembered", %{stub: stub, tmp_dir: dir} do
    code = code()
    target = "http://lightroom.adobe.com/shares/#{@space}"
    serve(stub, %{@space => [album(1, [photo(1)])]}, short: %{code => target}, notify: self())
    client = client(stub, [short(code)])

    assert {:ok, [%Album{name: "Trip"}]} = Client.list_albums(client)
    assert {:ok, [%Asset{id: id}]} = list(client)
    assert Client.download_preview(client, id, Path.join(dir, "p")) == :ok
    # another client, as after a settings change
    assert {:ok, [_album]} = Client.list_albums(client(stub, [short(code)]))

    assert requests("adobe.ly") == ["/" <> code]
  end

  test "a short link pointing anywhere else is no album, and isn't followed", %{stub: stub} do
    [unknown, elsewhere, longer] = [code(), code(), code()]

    serve(stub, %{@space => [album(1, [])]},
      short: %{
        elsewhere => "https://lightroom.adobe.com.example.com/shares/#{@space}",
        longer => "https://lightroom.adobe.com/shares/#{@space}00"
      },
      notify: self()
    )

    for code <- [unknown, elsewhere, longer] do
      client = client(stub, [short(code)])
      assert Client.album(client, short(code)) == {:error, :not_found}
      assert requests("adobe.ly") == ["/" <> code]
    end

    # nothing was asked of the place it pointed to (the stand-in has no
    # other host), nor of Lightroom
    assert requests("lightroom.adobe.com") == []

    # not remembered: it is asked again
    client = client(stub, [short(unknown)])
    assert capture_log(fn -> assert Client.list_albums(client) == {:ok, []} end) =~ "can't be"
    assert requests("adobe.ly") == ["/" <> unknown]
  end

  test "any redirect to a share will do; an answer that isn't one is no album", %{stub: stub} do
    for status <- [301, 302, 303, 307, 308] do
      code = code()

      serve(stub, %{@space => [album(1, [])]},
        short_answer: {status, [{"location", link(@space)}]}
      )

      assert {:ok, _album} = Client.album(client(stub, [short(code)]), short(code))
    end

    for answer <- [{301, []}, {200, []}, {404, []}, {410, []}] do
      code = code()
      serve(stub, %{@space => [album(1, [])]}, short_answer: answer)
      assert Client.album(client(stub, [short(code)]), short(code)) == {:error, :not_found}
    end

    code = code()
    serve(stub, %{}, short_answer: {403, []})
    assert Client.album(client(stub, [short(code)]), short(code)) == {:error, {:http_error, 403}}
  end

  test "a short link that doesn't answer is tried again later", %{stub: stub} do
    code = code()
    client = client(stub, [short(code)])

    for down <- [:transport, 429, 503] do
      serve(stub, %{}, down: down)
      assert Client.list_albums(client) == {:error, :offline}
    end

    serve(stub, %{@space => [album(1, [])]}, short: %{code => link(@space)})
    assert {:ok, [_album]} = Client.list_albums(client)
  end

  # -- Albums --

  test "reads an answer behind its first line, or without one", %{stub: stub} do
    client = client(stub, [link(@space)])
    resources = Jason.encode!(%{"resources" => []})

    for raw <- ["while (1) {}\n" <> resources, "while (1) {}" <> resources, resources] do
      serve(stub, %{}, raw: raw)
      assert {:ok, %Album{name: "Shared album"}} = Client.album(client, link(@space))
    end

    for raw <- ["", "while (1) {}\n", "<html>", "[1]", "while (1) {}\n{\"resources\": 1}"] do
      serve(stub, %{}, raw: raw)
      assert Client.album(client, link(@space)) == {:error, :unexpected_answer}
      assert Client.list_albums(client) == {:error, :unexpected_answer}
    end
  end

  test "an album for each link, without the link or the share's id", %{stub: stub} do
    code = code()

    serve(stub, %{@space => [album(1, [photo(1)])], @other => [album(2, [], name: "Garden")]},
      short: %{code => "https://lightroom.adobe.com/shares/#{@other}"}
    )

    client = client(stub, [link(@space), short(code)])

    assert {:ok, [%Album{name: "Trip"} = one, %Album{name: "Garden"} = two]} =
             Client.list_albums(client)

    assert one.id =~ ~r/\A[0-9a-f]{12}\z/
    assert one.id != two.id

    assert {:ok, [%Asset{id: id}]} = list(client)
    assert id == "#{one.id}.#{id(1)}"

    # nor a part of them
    for text <- [one.id, two.id, id, inspect(client)],
        secret <- [@space, @other, code],
        part <- [secret, String.slice(secret, 0, 8), String.slice(secret, -8, 8)] do
      refute text =~ part
    end

    # however the link is written, it is the same album
    assert {:ok, [%Album{id: id}]} = Client.list_albums(client(stub, [link(@space) <> "/?x=1"]))
    assert id == one.id
  end

  test "a share's albums are one album, named after the first with a name", %{stub: stub} do
    first = album(1, [photo(1), photo(2)], name: "")
    second = album(2, [photo(2), photo(3)], name: "Second")
    serve(stub, %{@space => [first, second]})
    client = client(stub, [link(@space)])

    assert {:ok, [%Album{name: "Second", updated_at: updated}]} = Client.list_albums(client)
    assert updated == "#{first.updated} #{second.updated} 2026-03-09"

    assert {:ok, assets} = list(client)
    assert Enum.map(assets, & &1.checksum) == Enum.map(1..3, &checksum/1)
  end

  test "an album's version moves when photos are added, and with the day", %{stub: stub} do
    version = fn updated, day ->
      serve(stub, %{@space => [album(1, [], updated: updated)]})
      client = client(stub, [link(@space)], today: fn -> day end)
      {:ok, [album]} = Client.list_albums(client)
      Album.version(album)
    end

    before = version.("2026-03-01T10:00:00Z", @day)
    assert version.("2026-03-01T10:00:00Z", @day) == before
    assert version.("2026-03-09T08:00:00Z", @day) != before
    assert version.("2026-03-01T10:00:00Z", Date.add(@day, 1)) != before
  end

  @tag :capture_log
  test "a share that is gone is left out, and the others still show", %{stub: stub} do
    serve(stub, %{@space => [album(1, [photo(1)])]})
    client = client(stub, [link(@other), link(@space)])

    log =
      capture_log(fn ->
        assert {:ok, [%Album{name: "Trip"}]} = Client.list_albums(client)
      end)

    assert log =~ "Lightroom: an album's link can't be opened"
    refute log =~ @other
    assert Client.album(client, link(@other)) == {:error, :not_found}
    assert Client.album(client, "nonsense") == {:error, :not_found}
    assert {:ok, [_photo]} = list(client)
  end

  test "no answer is an error, not an album left out", %{stub: stub} do
    client = client(stub, [link(@space)])

    for {down, error} <- [
          {:transport, :offline},
          {429, :offline},
          {500, :offline},
          {503, :offline},
          {403, {:http_error, 403}}
        ] do
      serve(stub, %{}, down: down)
      assert Client.list_albums(client) == {:error, error}
      assert Client.album(client, link(@space)) == {:error, error}
    end
  end

  # -- Photos --

  test "lists every page", %{stub: stub} do
    serve(stub, %{@space => [album(1, Enum.map(1..5, &photo/1))]}, page: 2, notify: self())
    assert {:ok, assets} = list(client(stub, [link(@space)]))
    assert Enum.map(assets, & &1.checksum) == Enum.map(1..5, &checksum/1)

    pages = for path <- requests("lightroom.adobe.com"), path =~ "/assets", do: path
    assert length(pages) == 3
  end

  test "a next page that isn't this album's is not asked for", %{stub: stub} do
    photos = Enum.map(1..4, &photo/1)

    for next <- [
          "https://evil.example.com/albums/#{id(500_001)}/assets?x=1",
          "//evil.example.com/albums/#{id(500_001)}/assets?x=1",
          "../../spaces/#{@other}/albums/#{id(500_001)}/assets?x=1",
          "albums/#{id(500_002)}/assets?order_after=2",
          "albums/#{id(500_001)}/../../#{@other}/resources",
          "/v2/spaces/#{@space}/albums/#{id(500_001)}/assets?order_after=2",
          %{"href" => "albums"},
          7
        ] do
      serve(stub, %{@space => [album(1, photos)]}, page: 2, next: next, notify: self())
      assert {:ok, assets} = list(client(stub, [link(@space)]))
      assert length(assets) == 2

      assert ["/v2/spaces/#{@space}/albums/#{id(500_001)}/assets"] ==
               for(path <- requests("lightroom.adobe.com"), path =~ "/assets", do: path)
    end
  end

  test "a listing that never ends is cut off", %{stub: stub} do
    again =
      "albums/#{id(500_001)}/assets?embed=asset&limit=500&exclude=incomplete&subtype=image&order_after=-"

    serve(stub, %{@space => [album(1, [photo(1)])]}, next: again, notify: self())
    client = client(stub, [link(@space)])
    {:ok, albums} = Client.list_albums(client)
    requests("lightroom.adobe.com")

    # the first page gives itself as the next, every time
    assert {:ok, [_photo]} =
             Client.list_album_images(client, Enum.map(albums, & &1.id), {0, 0, 0})

    pages = for path <- requests("lightroom.adobe.com"), path =~ "/assets", do: path
    assert length(pages) == 40
  end

  test "what a share lists that isn't an album is passed over", %{stub: stub} do
    answer = fn path ->
      if path =~ "/resources" do
        %{
          "resources" => [
            %{"type" => "album", "id" => "../" <> id(500_001), "payload" => %{"name" => "Odd"}},
            %{"type" => "asset", "id" => id(500_002), "payload" => %{"name" => "Photo"}},
            %{"type" => "album", "id" => 7},
            "text",
            %{"type" => "album", "id" => id(500_001), "payload" => "none", "updated" => %{}}
          ]
        }
      end
    end

    serve(stub, %{@space => [album(1, [photo(1)])]}, answer: answer, notify: self())
    client = client(stub, [link(@space)])

    assert {:ok, [%Album{name: "Shared album", updated_at: "2026-03-09"}]} =
             Client.list_albums(client)

    assert {:ok, [_photo]} = list(client)
    pages = for path <- requests("lightroom.adobe.com"), path =~ "/assets", do: path
    assert pages == ["/v2/spaces/#{@space}/albums/#{id(500_001)}/assets"]
  end

  test "videos, and photos with an id that isn't one, are left out", %{stub: stub} do
    photos = [
      photo(1),
      photo(2, subtype: "video"),
      photo(3, id: "../../etc/passwd"),
      photo(4, id: String.upcase(id(0xABC))),
      photo(5, id: id(5) <> "0"),
      # no file of the size wanted
      photo(6, sizes: ["640"]),
      %{"asset" => %{"id" => id(7), "subtype" => "image", "links" => "none"}},
      %{"asset" => %{"id" => 8, "subtype" => "image"}},
      %{"asset" => nil},
      "text",
      photo(9)
    ]

    serve(stub, %{@space => [album(1, photos)]})
    assert {:ok, assets} = list(client(stub, [link(@space)]))
    assert Enum.map(assets, & &1.checksum) == [checksum(1), checksum(9)]
  end

  test "a rendition link that isn't one is no photo", %{stub: stub} do
    answer = fn path ->
      if path =~ "/assets" do
        hrefs = ["assets/x/revisions/zz/renditions/#{id(1)}", "elsewhere", nil, %{}]

        resources =
          for {href, n} <- Enum.with_index(hrefs, 1) do
            links = %{"/rels/rendition_type/2048" => %{"href" => href}}
            %{"asset" => %{"id" => id(n), "subtype" => "image", "links" => links}}
          end

        %{"resources" => resources}
      end
    end

    serve(stub, %{@space => [album(1, [])]}, answer: answer)
    assert list(client(stub, [link(@space)])) == {:ok, []}
  end

  test "a photo has its size as shown, turned or not", %{stub: stub} do
    photos = [
      photo(1, width: 6000, height: 4000),
      # turned in Lightroom: its size is given upright already
      photo(2, width: 4000, height: 6000, orientation: 6),
      photo(3, width: "wide", height: 0)
    ]

    serve(stub, %{@space => [album(1, photos)]})
    assert {:ok, assets} = list(client(stub, [link(@space)]))

    assert [{6000, 4000}, {4000, 6000}, {nil, nil}] == Enum.map(assets, &{&1.width, &1.height})
    assert Enum.all?(assets, &(&1.mime == "image/jpeg"))
  end

  test "a photo's checksum is of the size wanted, and moves with an edit", %{stub: stub} do
    checksums = fn photo, size ->
      serve(stub, %{@space => [album(1, [photo])]})
      {:ok, assets} = list(client(stub, [link(@space)], size: size))
      Enum.map(assets, & &1.checksum)
    end

    assert checksums.(photo(1), "2048") == [checksum(1, "2048")]
    assert checksums.(photo(1), "1280") == [checksum(1, "1280")]
    assert checksums.(photo(1, revision: 77), "2048") == [checksum(1, "2048", 77)]
    assert checksum(1, "2048", 77) != checksum(1, "2048")
  end

  test "a photo two links lead to is listed once", %{stub: stub} do
    code = code()

    serve(
      stub,
      %{@space => [album(1, [photo(1), photo(2)])], @other => [album(2, [photo(3)])]},
      short: %{code => link(@space)}
    )

    client = client(stub, [link(@space), short(code), link(@other)])
    assert {:ok, [first, _second, _third] = albums} = Client.list_albums(client)

    assert {:ok, assets} = Client.list_album_images(client, Enum.map(albums, & &1.id), {0, 0, 0})
    assert Enum.map(assets, & &1.checksum) == Enum.map(1..3, &checksum/1)

    # only the albums asked for
    assert {:ok, [_one, _two]} = Client.list_album_images(client, [first.id], {0, 0, 0})
    assert Client.list_album_images(client, ["unknown"], {0, 0, 0}) == {:ok, []}
  end

  test "a share gone since it was listed is tried again later", %{stub: stub} do
    serve(stub, %{@space => [album(1, [photo(1)])]})
    client = client(stub, [link(@space)])
    {:ok, [album]} = Client.list_albums(client)

    serve(stub, %{})
    assert Client.list_album_images(client, [album.id], {0, 0, 0}) == {:error, :offline}

    answer = fn path -> if path =~ "/assets", do: %{"photos" => []} end
    serve(stub, %{@space => [album(1, [photo(1)])]}, answer: answer)
    assert Client.list_album_images(client, [album.id], {0, 0, 0}) == {:error, :unexpected_answer}
  end

  # -- Downloading --

  test "downloads a photo at the size wanted", %{stub: stub, tmp_dir: dir} do
    path = Path.join(dir, "p")
    serve(stub, %{@space => [album(1, [photo(1)])]})

    for size <- ["2048", "1280"] do
      client = client(stub, [link(@space)], size: size)
      {:ok, [%{id: id}]} = list(client)
      assert Client.download_preview(client, id, path) == :ok
      assert File.read!(path) == jpeg(size)
    end

    # a PNG, however its type is written
    serve(stub, %{@space => [album(1, [photo(1)])]}, type: "Image/PNG; q=1")
    client = client(stub, [link(@space)])
    {:ok, [%{id: id}]} = list(client)
    assert Client.download_preview(client, id, path) == :ok

    assert Client.download_clip(client(stub, [link(@space)]), "x", path) ==
             {:error, {:http_error, 404}}
  end

  test "a failed download leaves no file, and only a missing photo is final",
       %{stub: stub, tmp_dir: dir} do
    path = Path.join(dir, "p")
    shares = %{@space => [album(1, [photo(1)])]}
    serve(stub, shares)
    client = client(stub, [link(@space)])
    {:ok, [%{id: id}]} = list(client)
    [key, _asset] = String.split(id, ".")
    download = fn id -> Client.download_preview(client, id, path) end

    for {opts, error} <- [
          {[content: 404], {:http_error, 404}},
          {[content: 403], {:http_error, 403}},
          {[content: 429], :offline},
          {[content: 500], :offline},
          {[down: :transport], :offline},
          {[type: "text/html"], {:unsupported_format, "text/html"}},
          {[type: "image/heic"], {:unsupported_format, "image/heic"}}
        ] do
      File.write!(path, "from before")
      serve(stub, shares, opts)
      assert download.(id) == {:error, error}
      refute File.exists?(path)
    end

    # removed from the album since it was listed, or the share is gone
    serve(stub, %{@space => [album(1, [])]})
    assert download.(id) == {:error, {:http_error, 404}}
    serve(stub, %{})
    assert download.(id) == {:error, {:http_error, 404}}

    # ids that aren't the client's own
    serve(stub, shares, notify: self())

    for odd <- ["unknown.#{id(1)}", "#{key}.../../x", "#{key}.#{id(1)}/..", key, ""] do
      assert download.(odd) == {:error, {:http_error, 404}}
    end

    assert requests("lightroom.adobe.com") == []
    refute File.exists?(path)
  end
end
