defmodule PictureRail.Web.RouterTest do
  use ExUnit.Case, async: true

  import PictureRail.TestImages
  import Plug.Test

  alias PictureRail.Settings
  alias PictureRail.Settings.Watcher
  alias PictureRail.Uploads
  alias PictureRail.Web.{Pairing, Router}

  @moduletag :tmp_dir

  @immich %{
    "type" => "immich",
    "url" => "https://photos.example.com",
    "api_key" => "secret-key",
    "album_ids" => ["a1"]
  }

  setup %{tmp_dir: dir} do
    id = System.unique_integer([:positive])
    pairing = :"pairing_#{id}"
    watcher = :"watcher_#{id}"
    path = Path.join(dir, "picture_rail.json")

    start_supervised!(
      {Pairing,
       name: pairing, secret_file: Path.join(dir, "web_secret"), notify: fn _ -> :ok end},
      id: pairing
    )

    start_supervised!({Watcher, path: path, name: watcher, notify: fn _, _ -> :ok end},
      id: watcher
    )

    %{pairing: pairing, watcher: watcher, path: path, uploads_dir: Path.join(dir, "uploads")}
  end

  # A request, carrying the cookies `from` a previous one.
  defp request(ctx, method, path, params \\ nil, from \\ nil, headers \\ []) do
    conn = conn(method, path, params)
    conn = if from, do: recycle_cookies(conn, from), else: conn

    conn =
      Enum.reduce(headers, conn, fn {key, value}, conn ->
        Plug.Conn.put_req_header(conn, key, value)
      end)

    opts =
      ctx |> Map.take([:pairing, :watcher, :uploads_dir, :registry, :ssh_access]) |> Map.to_list()

    Router.call(conn, Router.init(opts))
  end

  defp csrf(conn) do
    [_, token] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, conn.resp_body)
    token
  end

  defp paired(ctx) do
    page = request(ctx, :get, "/")
    code = Pairing.code(ctx.pairing)
    conn = request(ctx, :post, "/pair", %{"_csrf_token" => csrf(page), "code" => code}, page)
    assert redirected_to(conn) == "/"
    conn
  end

  defp redirected_to(conn) do
    assert conn.status == 303
    conn |> Plug.Conn.get_resp_header("location") |> hd()
  end

  defp save(ctx, from, slug, params) do
    page = request(ctx, :get, "/settings/#{slug}", nil, from)
    params = Map.merge(%{"_csrf_token" => csrf(page), "action" => "save"}, params)
    request(ctx, :post, "/settings/#{slug}", params, page)
  end

  defp saved(ctx), do: ctx.path |> File.read!() |> Jason.decode!()

  # A switch's button pressed on a page: the form as it is, with `switch`.
  defp press(ctx, page, type, switch, form \\ %{}) do
    # with what the page says its lists are of
    connection =
      case Regex.run(~r/name="connection" value="([^"]+)"/, page.resp_body) do
        [_, id] -> %{"connection" => id}
        nil -> %{}
      end

    params =
      %{"_csrf_token" => csrf(page), "type" => type, "switch" => switch}
      |> Map.merge(connection)
      |> Map.merge(form)

    request(ctx, :post, "/settings/photo_source", params, page)
  end

  defp switch_button(value, anchor, on?, label) do
    ~s{name="switch" value="#{value}" formaction="/settings/photo_source##{anchor}" formnovalidate } <>
      ~s{role="switch" aria-checked="#{on?}" aria-label="#{label}">#{if on?, do: "On", else: "Off"}</button>}
  end

  defp albums_server(albums) do
    Req.Test.stub(PictureRail.Immich.Source, fn conn ->
      case conn.request_path do
        "/api/server/ping" -> Req.Test.json(conn, %{"res" => "pong"})
        "/api/server/version" -> Req.Test.json(conn, %{"major" => 2, "minor" => 1, "patch" => 0})
        "/api/albums" -> Req.Test.json(conn, albums)
      end
    end)
  end

  test "unpaired: the pairing form, and the settings send you to it", ctx do
    conn = request(ctx, :get, "/")
    assert conn.status == 200
    assert conn.resp_body =~ "Pair this device"
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]

    assert redirected_to(request(ctx, :get, "/settings/home_assistant")) == "/"
  end

  test "a wrong code is refused", ctx do
    page = request(ctx, :get, "/")
    code = Pairing.code(ctx.pairing)
    wrong = if code == "00000000", do: "00000001", else: "00000000"
    conn = request(ctx, :post, "/pair", %{"_csrf_token" => csrf(page), "code" => wrong}, page)
    assert conn.resp_body =~ "That code isn't right"
    assert redirected_to(request(ctx, :get, "/settings/display", nil, conn)) == "/"
  end

  test "the QR link fills the code in; Pair pairs, once", ctx do
    code = Pairing.code(ctx.pairing)
    form = request(ctx, :get, "/pair?code=#{code}")
    assert form.status == 200
    assert form.resp_body =~ ~s{value="#{code}"}
    # opening the link (a link preview, say) doesn't use the code up
    assert Pairing.code(ctx.pairing) == code
    assert redirected_to(request(ctx, :get, "/settings/display", nil, form)) == "/"

    params = %{"_csrf_token" => csrf(form), "code" => code}
    conn = request(ctx, :post, "/pair", params, form)
    assert redirected_to(conn) == "/"

    index = request(ctx, :get, "/", nil, conn)
    assert index.resp_body =~ "/settings/photo_source"
    assert index.resp_body =~ "Wi-Fi is set on the frame"

    # (one time in 10^8 the new code is the same)
    if Pairing.code(ctx.pairing) != code do
      again = request(ctx, :post, "/pair", params, form)
      assert again.resp_body =~ "That code isn't right"
    end
  end

  test "pairing needs the CSRF token: another site can't post guesses", ctx do
    code = Pairing.code(ctx.pairing)
    conn = request(ctx, :post, "/pair", %{"code" => code})
    assert conn.status == 403
    # not even counted as a try
    assert Pairing.code(ctx.pairing) == code
    assert :sys.get_state(ctx.pairing).failures == 0
  end

  test "only the frame's own name or an address", ctx do
    {:ok, hostname} = :inet.gethostname()

    for host <- ["#{hostname}.local", "#{hostname}.local:4080", "192.168.1.40", "[::1]:4080"] do
      assert Router.allowed_host?(host), host
    end

    for host <- ["rebind.example.com", "rebind.example.com:80", "#{hostname}.local.evil", ""] do
      refute Router.allowed_host?(host), host
    end

    # as Bandit passes it on (Plug.Test only sets conn.host, which isn't read)
    conn = conn(:get, "/")

    conn =
      %{conn | req_headers: [{"host", "rebind.example.com"} | conn.req_headers]}
      |> Router.call(Router.init(pairing: ctx.pairing, watcher: ctx.watcher))

    assert conn.status == 421
    refute conn.resp_body =~ "_csrf_token"
  end

  test "forgetting paired devices ends the session", ctx do
    conn = paired(ctx)
    assert request(ctx, :get, "/settings/display", nil, conn).status == 200
    Pairing.forget(ctx.pairing)
    assert redirected_to(request(ctx, :get, "/settings/display", nil, conn)) == "/"
  end

  test "log out ends the session", ctx do
    conn = paired(ctx)
    index = request(ctx, :get, "/", nil, conn)
    out = request(ctx, :post, "/logout", %{"_csrf_token" => csrf(index)}, index)
    assert redirected_to(out) == "/"
    assert redirected_to(request(ctx, :get, "/settings/display", nil, out)) == "/"
  end

  test "a post without the CSRF token saves nothing", ctx do
    conn = paired(ctx)

    params = %{
      "action" => "save",
      "f" => %{"slideshow" => %{"interval_ms" => "12"}},
      "shown" => ["slideshow/interval_ms"]
    }

    assert request(ctx, :post, "/settings/display", params, conn).status == 403
    refute File.exists?(ctx.path)
    # still paired: the session wasn't touched
    assert request(ctx, :get, "/settings/display", nil, conn).status == 200
  end

  test "saving Home Assistant: the token is stored and never sent back", ctx do
    conn = paired(ctx)
    token = "eyJhbGciOiJIUzI1NiJ9.long-lived-token"

    params = %{
      "f" => %{"home_assistant" => %{"url" => "http://ha.local:8123/", "token" => token}},
      "shown" => ["home_assistant/url", "home_assistant/token", "home_assistant/ssl_verify"]
    }

    result = save(ctx, conn, "home_assistant", params)
    assert redirected_to(result) == "/settings/home_assistant?saved=1"

    assert saved(ctx)["home_assistant"] == %{
             "url" => "http://ha.local:8123/",
             "token" => token,
             "ssl_verify" => false
           }

    page = request(ctx, :get, "/settings/home_assistant?saved=1", nil, result)
    assert page.resp_body =~ "Saved"
    # back to the sections, without saving
    assert page.resp_body =~ ~s{<a class="pill back" href="/">Back</a>}
    assert page.resp_body =~ "Set. Leave empty to keep it"
    refute page.resp_body =~ token

    # an error: the page comes back with it, still without the token
    params = %{
      "f" => %{"home_assistant" => %{"url" => "ftp://ha.local", "token" => "another-#{token}"}},
      "shown" => ["home_assistant/url", "home_assistant/token"]
    }

    bad = save(ctx, page, "home_assistant", params)
    assert bad.status == 422
    assert bad.resp_body =~ "must start with http:// or https://"
    assert bad.resp_body =~ "Paste the key again"
    refute bad.resp_body =~ token
    assert saved(ctx)["home_assistant"]["token"] == token
  end

  test "display settings in seconds", ctx do
    conn = paired(ctx)

    params = %{
      "f" => %{"slideshow" => %{"interval_ms" => "12", "fade_ms" => "0.75"}},
      "shown" => ["slideshow/interval_ms", "slideshow/fade_ms"]
    }

    # number inputs take any whole number: 25 is off the frame's step of 5
    page = request(ctx, :get, "/settings/display", nil, conn)
    assert page.resp_body =~ ~r{value="25" min="1" max="\d+" step="1"}

    assert redirected_to(save(ctx, conn, "display", params)) =~ "saved=1"

    assert saved(ctx)["slideshow"] == %{
             "interval_ms" => 12_000,
             "fade_ms" => 750,
             "fitting_only" => false,
             "zoom" => false,
             "blur" => false,
             "smart_crop" => true
           }
  end

  test "a number of seconds no setting can hold is refused, and the settings stay", ctx do
    conn = paired(ctx)
    watcher = Process.whereis(ctx.watcher)

    for huge <- ["1e308", "-1e308", "2000000000"] do
      params = %{
        "f" => %{"slideshow" => %{"interval_ms" => huge}},
        "shown" => ["slideshow/interval_ms"]
      }

      assert save(ctx, conn, "display", params).status == 422
    end

    assert Process.whereis(ctx.watcher) == watcher
    refute File.exists?(ctx.path)
  end

  test "albums from the saved source, escaped; unloaded albums are kept", ctx do
    :ok = Watcher.update(%{"photo_source" => @immich}, ctx.watcher)
    conn = paired(ctx)

    albums_server([
      %{"id" => "a1", "albumName" => "Frame", "assetCount" => 2},
      %{"id" => "a2", "albumName" => "<script>x</script>", "assetCount" => 1}
    ])

    page = request(ctx, :get, "/settings/photo_source", nil, conn)

    assert page.resp_body =~
             switch_button(
               "choice photo_source/album_ids false a1",
               "f-photo_source-album_ids-1",
               true,
               "Frame (2 photos)"
             )

    refute page.resp_body =~ "photo_source/album_ids\">"
    assert page.resp_body =~ "&lt;script&gt;x&lt;/script&gt; (1 photo)"
    refute page.resp_body =~ "<script>"
    refute page.resp_body =~ "secret-key"

    params = %{
      "_csrf_token" => csrf(page),
      "action" => "save",
      "type" => "immich",
      "f" => %{"photo_source" => %{"url" => @immich["url"], "album_ids" => ["a2"]}},
      "shown" => ["photo_source/url", "photo_source/api_key", "photo_source/album_ids"]
    }

    result = request(ctx, :post, "/settings/photo_source", params, page)
    assert redirected_to(result) =~ "saved=1"
    assert redirected_to(result) =~ "type=immich"
    assert saved(ctx)["photo_sources"]["immich"]["album_ids"] == ["a2"]
    assert saved(ctx)["photo_sources"]["immich"]["api_key"] == "secret-key"

    # the albums couldn't be shown: a save leaves them alone
    Req.Test.stub(PictureRail.Immich.Source, &Req.Test.transport_error(&1, :econnrefused))
    page = request(ctx, :get, "/settings/photo_source", nil, result)
    assert page.resp_body =~ "Can&#39;t reach the server"
    refute page.resp_body =~ "photo_source/album_ids"

    params = %{params | "_csrf_token" => csrf(page), "shown" => ["photo_source/url"]}
    assert redirected_to(request(ctx, :post, "/settings/photo_source", params, page)) =~ "saved"
    assert saved(ctx)["photo_sources"]["immich"]["album_ids"] == ["a2"]
  end

  test "a switch is saved as it's pressed, and nothing else of the form", ctx do
    :ok = Watcher.update(%{"photo_source" => @immich}, ctx.watcher)
    conn = paired(ctx)

    albums_server([
      %{"id" => "a1", "albumName" => "Frame", "assetCount" => 2},
      %{"id" => "a2", "albumName" => "Trip", "assetCount" => 1}
    ])

    page = request(ctx, :get, "/settings/photo_source", nil, conn)
    # Enter in a field saves the form: it doesn't press a switch
    assert [_, "action"] =
             Regex.run(~r/<button[^>]* type="submit" name="([^"]+)"/, page.resp_body)

    typed = %{
      "f" => %{"photo_source" => %{"url" => "https://other.example.com", "api_key" => "new"}},
      "shown" => ["photo_source/url", "photo_source/api_key"]
    }

    result = press(ctx, page, "immich", "choice photo_source/album_ids true a2", typed)
    assert result.status == 200
    immich = saved(ctx)["photo_sources"]["immich"]
    assert immich["album_ids"] == ["a1", "a2"]
    assert immich["url"] == @immich["url"]
    assert immich["api_key"] == "secret-key"

    # the page comes back with it on, and with what was typed (but a key)
    assert result.resp_body =~
             switch_button(
               "choice photo_source/album_ids false a2",
               "f-photo_source-album_ids-1",
               true,
               "Trip (1 photo)"
             )

    assert result.resp_body =~ ~s{value="https://other.example.com"}
    assert result.resp_body =~ "Paste the key again before saving"
    refute result.resp_body =~ ~s{value="new"}

    # the source's own switch, and one pressed twice
    off = press(ctx, result, "immich", "field photo_source/enabled false")
    assert off.status == 200

    # nothing to say: the switch shows it
    refute off.resp_body =~ ~s{<p class="message}
    assert saved(ctx)["photo_sources"]["immich"]["enabled"] == false
    assert press(ctx, off, "immich", "field photo_source/enabled false").status == 200
    assert saved(ctx)["photo_sources"]["immich"]["enabled"] == false

    assert off.resp_body =~
             switch_button(
               "field photo_source/enabled true",
               "f-photo_source-enabled",
               false,
               "Show Immich photos"
             )

    # what isn't a switch is refused, and so is one of a source that isn't
    # set up yet
    before = saved(ctx)

    for switch <- [
          "field photo_source/url true",
          "field photo_source/ssl_verify false",
          "field photo_source/enabled maybe",
          "album photo_source/album_ids true a1",
          "choice photo_source/album_ids",
          "nonsense",
          ""
        ] do
      refused = press(ctx, off, "immich", switch)
      assert refused.status == 422, switch
      assert refused.resp_body =~ "Not saved: That isn&#39;t a switch of this page"
    end

    assert press(ctx, off, "icloud", "field photo_source/enabled false").status == 422
    assert press(ctx, off, "lightroom", "field photo_source/enabled true").status == 422
    assert saved(ctx) == before

    # a choice from a page drawn for another address or key isn't this
    # connection's: with the key changed since, it isn't saved
    refute off.resp_body =~ "secret-key"
    :ok = Watcher.update(%{"photo_source" => %{@immich | "api_key" => "another"}}, ctx.watcher)

    typed = %{
      "f" => %{"photo_source" => %{"api_key" => "new"}},
      "shown" => ["photo_source/api_key"]
    }

    stale = press(ctx, off, "immich", "choice photo_source/album_ids true a3", typed)
    assert stale.status == 422
    assert stale.resp_body =~ "Not saved: That was changed elsewhere"
    assert stale.resp_body =~ "Paste the key again before saving"
    refute "a3" in saved(ctx)["photo_sources"]["immich"]["album_ids"]

    assert press(ctx, off, "immich", "choice photo_source/album_ids true a3", %{"connection" => 1}).status ==
             422

    assert press(ctx, stale, "immich", "choice photo_source/album_ids true a3").status == 200
    assert "a3" in saved(ctx)["photo_sources"]["immich"]["album_ids"]
    before = saved(ctx)

    # without the token, nothing
    forged = request(ctx, :post, "/settings/photo_source", %{"switch" => "nonsense"}, off)
    assert forged.status == 403
    assert saved(ctx) == before
  end

  test "a section's toggles are switches; one that guards a key is saved with the form", ctx do
    conn = paired(ctx)
    page = request(ctx, :get, "/settings/display", nil, conn)

    assert page.resp_body =~
             ~s{name="switch" value="field slideshow/zoom true" formaction="/settings/display#f-slideshow-zoom" formnovalidate}

    refute page.resp_body =~ ~s{value="slideshow/zoom"}

    params = %{
      "_csrf_token" => csrf(page),
      "switch" => "field slideshow/zoom true",
      "f" => %{"slideshow" => %{"interval_ms" => "9"}},
      "shown" => ["slideshow/interval_ms"]
    }

    result = request(ctx, :post, "/settings/display", params, page)
    assert result.status == 200
    assert saved(ctx)["slideshow"]["zoom"] == true
    refute saved(ctx)["slideshow"]["interval_ms"] == 9_000
    assert result.resp_body =~ ~s{value="field slideshow/zoom false"}
    assert result.resp_body =~ ~s{name="f[slideshow][interval_ms]" value="9"}

    home = request(ctx, :get, "/settings/home_assistant", nil, conn)
    assert home.resp_body =~ ~s{type="checkbox" name="f[home_assistant][ssl_verify]"}
    refute home.resp_body =~ ~s{name="switch"}
  end

  test "Test checks the source with the form's values", ctx do
    conn = paired(ctx)
    albums_server([])
    page = request(ctx, :get, "/settings/photo_source", nil, conn)
    assert page.resp_body =~ "Save the connection first"

    params = %{
      "_csrf_token" => csrf(page),
      "action" => "test",
      "type" => "immich",
      "f" => %{"photo_source" => %{"url" => @immich["url"], "api_key" => "secret-key"}},
      "shown" => ["photo_source/url", "photo_source/api_key"]
    }

    result = request(ctx, :post, "/settings/photo_source", params, page)
    assert result.status == 200
    assert result.resp_body =~ "Connection works"
    refute result.resp_body =~ "secret-key"
    refute File.exists?(ctx.path)
  end

  test "Test against another server needs the key again; it isn't sent there", ctx do
    :ok = Watcher.update(%{"photo_source" => @immich}, ctx.watcher)
    conn = paired(ctx)
    test = self()

    Req.Test.stub(PictureRail.Immich.Source, fn conn ->
      send(test, {:request, conn.host, Plug.Conn.get_req_header(conn, "x-api-key")})
      Req.Test.json(conn, [])
    end)

    page = request(ctx, :get, "/settings/photo_source", nil, conn)
    assert_receive {:request, "photos.example.com", ["secret-key"]}

    params = %{
      "_csrf_token" => csrf(page),
      "type" => "immich",
      "f" => %{"photo_source" => %{"url" => "http://attacker.example", "api_key" => ""}},
      "shown" => ["photo_source/url", "photo_source/api_key"]
    }

    tested =
      request(ctx, :post, "/settings/photo_source", Map.put(params, "action", "test"), page)

    assert tested.resp_body =~ "API key must be entered again for a new server"
    refute_received {:request, "attacker.example", _}

    saved = request(ctx, :post, "/settings/photo_source", Map.put(params, "action", "save"), page)
    assert saved.status == 422
    assert saved.resp_body =~ "must be entered again for a new server"
    assert saved(ctx)["photo_sources"]["immich"]["url"] == @immich["url"]
    refute_received {:request, "attacker.example", _}
  end

  describe "albums" do
    @album "https://photos.icloud.com/shared/album/"

    setup ctx do
      [one, two] = for id <- ~w(one two), do: @album <> id

      # links alone, as earlier versions saved them
      :ok =
        Watcher.update(
          %{"photo_source" => %{"type" => "icloud", "links" => "#{one} #{two}"}},
          ctx.watcher
        )

      conn = paired(ctx)
      %{conn: conn, page: request(ctx, :get, "/settings/photo_source", nil, conn)}
    end

    defp albums(ctx), do: Watcher.current(ctx.watcher).photo_sources["icloud"].config["albums"]

    defp post_album(ctx, from, params) do
      params = Map.merge(%{"_csrf_token" => csrf(from), "type" => "icloud"}, params)
      request(ctx, :post, "/settings/photo_source/album", params, from)
    end

    test "each has a name and a switch on the source's page, saved as it's pressed", ctx do
      body = ctx.page.resp_body
      assert body =~ ~s{<span class="name">Album 1<small>}

      assert body =~
               switch_button(
                 "album photo_source/albums false #{@album}two",
                 "f-photo_source-albums-1",
                 true,
                 "Album 2"
               )

      refute body =~ ~s{value="photo_source/albums"}

      assert body =~
               ~s{href="/settings/photo_source/album?type=icloud&amp;index=1" aria-label="Edit Album 2"}

      assert body =~ ~s{href="/settings/photo_source/album?type=icloud">Add album link</a>}
      # Enter saves
      assert [_, "save"] = Regex.run(~r/name="action" value="([^"]+)"/, body)

      # an album added elsewhere since this page was drawn
      added = request(ctx, :get, "/settings/photo_source/album?type=icloud", nil, ctx.conn)
      post_album(ctx, added, %{"name" => "Summer", "link" => @album <> "three"})

      # the first one's switch, on the page from before
      off = "album photo_source/albums false #{@album}one"
      page = press(ctx, ctx.page, "icloud", off)
      assert page.status == 200

      assert page.resp_body =~
               switch_button(
                 "album photo_source/albums true #{@album}one",
                 "f-photo_source-albums-0",
                 false,
                 "Album 1"
               )

      assert page.resp_body =~ ~s{aria-checked="true" aria-label="Summer"}

      # one that isn't saved, and an old form's boxes: nothing changes
      gone = press(ctx, page, "icloud", "album photo_source/albums false #{@album}gone")
      assert gone.status == 422
      assert gone.resp_body =~ "Not saved: That was changed elsewhere"

      form = %{
        "_csrf_token" => csrf(page),
        "action" => "save",
        "type" => "icloud",
        "shown" => ["photo_source/enabled", "photo_source/albums"],
        "f" => %{
          "photo_source" => %{
            "enabled" => "true",
            "albums" => %{"1" => %{"link" => @album <> "two"}, "x" => "y"}
          }
        }
      }

      assert redirected_to(request(ctx, :post, "/settings/photo_source", form, page)) =~ "saved"

      assert saved(ctx)["photo_sources"] == %{
               "icloud" => %{
                 "enabled" => true,
                 "albums" => [
                   %{"name" => "Album 1", "link" => @album <> "one", "enabled" => false},
                   %{"name" => "Album 2", "link" => @album <> "two", "enabled" => true},
                   # as it was added: the page that didn't have it leaves it
                   %{"name" => "Summer", "link" => @album <> "three", "enabled" => true}
                 ]
               }
             }

      page = request(ctx, :get, "/settings/photo_source?type=icloud", nil, ctx.conn)
      assert page.resp_body =~ ~s{aria-checked="false" aria-label="Album 1"}
      assert page.resp_body =~ ~s{aria-checked="true" aria-label="Album 2"}
    end

    test "Add album link: a page for its name and link, saved from there", ctx do
      page = request(ctx, :get, "/settings/photo_source/album?type=icloud", nil, ctx.conn)
      assert page.status == 200
      assert page.resp_body =~ "<h1>Add album link</h1>"
      assert page.resp_body =~ ~s{name="name" value=""}
      assert page.resp_body =~ ~s{name="link" value=""}
      refute page.resp_body =~ ~s{value="remove"}

      wrong = post_album(ctx, page, %{"name" => "Summer", "link" => "https://example.com/<x>"})
      assert wrong.status == 422
      assert wrong.resp_body =~ "is not an iCloud shared album link"
      assert wrong.resp_body =~ ~s{name="name" value="Summer"}
      assert wrong.resp_body =~ "<h1>Add album link</h1>"
      refute wrong.resp_body =~ "<x>"
      assert length(albums(ctx)) == 2

      added = post_album(ctx, page, %{"name" => " Summer ", "link" => " #{@album}three "})
      assert redirected_to(added) == "/settings/photo_source?type=icloud&saved=1"

      assert albums(ctx) |> List.last() ==
               %{"name" => "Summer", "link" => @album <> "three", "enabled" => true}

      # not named: numbered
      post_album(ctx, page, %{"name" => "", "link" => @album <> "four"})
      assert %{"name" => "Album 4"} = List.last(albums(ctx))
      refute is_map_key(saved(ctx)["photo_sources"]["icloud"], "links")
    end

    test "an album is renamed, given another link, or removed on its page", ctx do
      page = request(ctx, :get, "/settings/photo_source/album?type=icloud&index=1", nil, ctx.conn)
      assert page.resp_body =~ ~s{name="name" value="Album 2"}
      assert page.resp_body =~ ~s{name="link" value="#{@album}two"}
      assert page.resp_body =~ ~s{name="was" value="#{@album}two"}
      was = %{"index" => "1", "was" => @album <> "two"}

      renamed =
        post_album(ctx, page, Map.merge(was, %{"name" => "Trip", "link" => @album <> "2"}))

      assert redirected_to(renamed) =~ "saved"

      assert albums(ctx) == [
               %{"name" => "Album 1", "link" => @album <> "one", "enabled" => true},
               %{"name" => "Trip", "link" => @album <> "2", "enabled" => true}
             ]

      # the page is of an album that has changed since
      stale = post_album(ctx, page, Map.merge(was, %{"name" => "Other", "link" => @album <> "x"}))
      assert stale.status == 409
      assert post_album(ctx, page, Map.put(was, "action", "remove")).status == 409
      assert length(albums(ctx)) == 2

      now = %{"index" => "1", "was" => @album <> "2", "action" => "remove"}
      assert redirected_to(post_album(ctx, page, now)) =~ "saved"
      assert [%{"name" => "Album 1"}] = albums(ctx)

      # the last one stays: the source needs an album
      last = %{"index" => "0", "was" => @album <> "one", "action" => "remove"}
      refused = post_album(ctx, page, last)
      assert refused.status == 422
      assert refused.resp_body =~ "Turn the source off instead"
      assert [%{"name" => "Album 1"}] = albums(ctx)
    end

    test "no such album, or a source without albums: not found; unpaired: no page", ctx do
      for path <- [
            "/settings/photo_source/album?type=icloud&index=7",
            "/settings/photo_source/album?type=icloud&index=x",
            "/settings/photo_source/album?type=immich",
            "/settings/photo_source/album?type=nope",
            "/settings/photo_source/album"
          ] do
        assert request(ctx, :get, path, nil, ctx.conn).status == 404
      end

      assert post_album(ctx, ctx.page, %{"index" => "7", "name" => "x", "link" => "y"}).status ==
               404

      assert redirected_to(request(ctx, :get, "/settings/photo_source/album?type=icloud")) == "/"

      # a post needs the token
      params = %{"type" => "icloud", "link" => @album <> "three"}
      assert request(ctx, :post, "/settings/photo_source/album", params, ctx.conn).status == 403
      assert length(albums(ctx)) == 2
    end
  end

  describe "Lightroom albums" do
    @share "https://lightroom.adobe.com/shares/"
    @short "https://adobe.ly/webTest1"

    defp lightroom(ctx), do: Watcher.current(ctx.watcher).photo_sources["lightroom"].config

    defp post_share(ctx, from, params) do
      params = Map.merge(%{"_csrf_token" => csrf(from), "type" => "lightroom"}, params)
      request(ctx, :post, "/settings/photo_source/album", params, from)
    end

    test "added by either link, switched off, and a link that isn't one refused", ctx do
      conn = paired(ctx)
      long = @share <> String.duplicate("0a", 16)

      page = request(ctx, :get, "/settings/photo_source?type=lightroom", nil, conn)
      assert page.resp_body =~ "Show Lightroom photos"
      assert page.resp_body =~ "shared with Anyone can view"

      assert page.resp_body =~
               ~s{href="/settings/photo_source/album?type=lightroom">Add album link</a>}

      adding = request(ctx, :get, "/settings/photo_source/album?type=lightroom", nil, conn)
      assert adding.resp_body =~ "<h1>Add album link</h1>"

      for link <- ["https://example.com/<x>", "https://photos.icloud.com/shared/album/one"] do
        wrong = post_share(ctx, adding, %{"name" => "Summer", "link" => link})
        assert wrong.status == 422
        assert wrong.resp_body =~ "is not a Lightroom share link"
        assert wrong.resp_body =~ ~s{name="name" value="Summer"}
        refute wrong.resp_body =~ "<x>"
      end

      refute File.exists?(ctx.path)

      # the short link, as the Share button gives it; then the long one
      added = post_share(ctx, adding, %{"name" => " Summer ", "link" => " #{@short} "})
      assert redirected_to(added) == "/settings/photo_source?type=lightroom&saved=1"
      post_share(ctx, adding, %{"name" => "", "link" => long})

      assert lightroom(ctx)["albums"] == [
               %{"name" => "Summer", "link" => @short, "enabled" => true},
               %{"name" => "Album 2", "link" => long, "enabled" => true}
             ]

      again = post_share(ctx, adding, %{"name" => "Again", "link" => @short <> "/"})
      assert again.status == 422
      assert again.resp_body =~ "is already in the list"

      # the first one switched off
      page = request(ctx, :get, "/settings/photo_source?type=lightroom", nil, conn)
      off = "album photo_source/albums false #{@short}"
      assert page.resp_body =~ ~s{name="switch" value="#{off}"}
      assert press(ctx, page, "lightroom", off).status == 200

      assert saved(ctx)["photo_sources"] == %{
               "lightroom" => %{
                 "enabled" => true,
                 "albums" => [
                   %{"name" => "Summer", "link" => @short, "enabled" => false},
                   %{"name" => "Album 2", "link" => long, "enabled" => true}
                 ]
               }
             }

      # the tab says it is on
      page = request(ctx, :get, "/settings/photo_source?type=immich", nil, conn)

      assert page.resp_body =~
               ~s{href="/settings/photo_source?type=lightroom">Lightroom <span>on</span>}
    end

    test "Test opens every album, signed out", ctx do
      space = String.duplicate("0b", 16)
      source = %{"albums" => [%{"link" => @share <> space}]}
      :ok = Watcher.update(%{"photo_sources" => %{"lightroom" => source}}, ctx.watcher)
      before = File.read!(ctx.path)

      conn = paired(ctx)
      page = request(ctx, :get, "/settings/photo_source?type=lightroom", nil, conn)

      test = fn ->
        params = %{
          "_csrf_token" => csrf(page),
          "action" => "test",
          "type" => "lightroom",
          "shown" => ["photo_source/enabled", "photo_source/albums"],
          "f" => %{
            "photo_source" => %{
              "enabled" => "true",
              "albums" => %{"0" => %{"link" => @share <> space, "enabled" => "true"}}
            }
          }
        }

        request(ctx, :post, "/settings/photo_source", params, page)
      end

      PictureRail.AdobeFixture.serve(PictureRail.Lightroom.Source, %{
        space => [PictureRail.AdobeFixture.album(1, [])]
      })

      assert test.().resp_body =~ "Connection works"

      PictureRail.AdobeFixture.serve(PictureRail.Lightroom.Source, %{})
      assert test.().resp_body =~ "Album not found. Is it still shared?"
      assert File.read!(ctx.path) == before
    end
  end

  test "the photo sources' form has a tab for each, and says which are on", ctx do
    :ok = Watcher.update(%{"photo_source" => @immich}, ctx.watcher)
    conn = paired(ctx)
    albums_server([])
    tab = ~s{class="tab}

    # opens on the one that is turned on
    page = request(ctx, :get, "/settings/photo_source", nil, conn)

    assert page.resp_body =~
             ~s{href="/settings/photo_source?type=immich" aria-current="page">Immich <span>on</span>}

    assert page.resp_body =~ ~s{href="/settings/photo_source?type=icloud">iCloud <span>off</span>}
    assert page.resp_body =~ ~s{aria-checked="true" aria-label="Show Immich photos">On</button>}

    # another source's tab: its own form, and nothing of the first's
    uploads = request(ctx, :get, "/settings/photo_source?type=uploads", nil, conn)
    assert uploads.resp_body =~ ~s{<input type="hidden" name="type" value="uploads">}

    # nothing to fill in: its switch is saved by itself from the start
    assert uploads.resp_body =~
             ~s{aria-checked="false" aria-label="Show Uploads photos">Off</button>}

    # one that has to be set up first is turned on with the rest of its form
    icloud = request(ctx, :get, "/settings/photo_source?type=icloud", nil, conn)
    assert icloud.resp_body =~ ~s{type="checkbox" name="f[photo_source][enabled]" value="true"}

    assert uploads.resp_body =~ ~s{href="/photos"}
    refute uploads.resp_body =~ "photos.example.com"

    # a type there isn't: the one the page opens on
    other = request(ctx, :get, "/settings/photo_source?type=flickr", nil, conn)
    assert other.resp_body =~ ~s{name="type" value="immich"}

    for slug <- ~w(home_assistant display),
        do: refute(request(ctx, :get, "/settings/#{slug}", nil, conn).resp_body =~ tab)
  end

  test "sources are turned on and off one by one; the others keep their settings", ctx do
    :ok = Watcher.update(%{"photo_source" => @immich}, ctx.watcher)
    conn = paired(ctx)
    albums_server([])

    post = fn type, fields ->
      page = request(ctx, :get, "/settings/photo_source?type=#{type}", nil, conn)

      params = %{
        "_csrf_token" => csrf(page),
        "action" => "save",
        "type" => type,
        "f" => %{"photo_source" => fields},
        "shown" => ["photo_source/enabled"]
      }

      request(ctx, :post, "/settings/photo_source", params, page)
    end

    # Uploads on, beside Immich
    assert redirected_to(post.("uploads", %{"enabled" => "true"})) ==
             "/settings/photo_source?type=uploads&saved=1"

    assert saved(ctx)["photo_sources"] == %{
             "immich" => Map.delete(@immich, "type"),
             "uploads" => %{"enabled" => true}
           }

    assert [%{module: PictureRail.Immich.Source}, %{module: Uploads.Source}] =
             Settings.enabled(Watcher.current(ctx.watcher))

    # Immich off (its box unticked posts nothing): its settings stay
    assert redirected_to(post.("immich", %{})) =~ "type=immich"
    immich = saved(ctx)["photo_sources"]["immich"]
    assert immich == @immich |> Map.delete("type") |> Map.put("enabled", false)
    assert [%{module: Uploads.Source}] = Settings.enabled(Watcher.current(ctx.watcher))

    page = request(ctx, :get, "/settings/photo_source", nil, conn)
    assert page.resp_body =~ ~s{name="type" value="uploads"}
    assert page.resp_body =~ "Immich <span>off</span>"
    assert page.resp_body =~ "Uploads <span>on</span>"
  end

  test "unknown pages", ctx do
    conn = paired(ctx)
    assert request(ctx, :get, "/settings/wifi", nil, conn).status == 404
    assert request(ctx, :get, "/nope").status == 404
  end

  describe "photos" do
    @html [{"accept", "text/html,application/xhtml+xml"}]

    # A finished upload, as Plug.Parsers hands it over.
    defp upload(ctx, bytes) do
      path = Path.join(Path.dirname(ctx.path), "upload-#{System.unique_integer([:positive])}")
      File.write!(path, bytes)
      %Plug.Upload{path: path, filename: "photo.jpg", content_type: "image/jpeg"}
    end

    # Post a photo from the photos page, as its script does.
    defp send_photo(ctx, from, bytes, headers \\ []) do
      page = request(ctx, :get, "/photos", nil, from)
      params = %{"_csrf_token" => csrf(page), "photo" => upload(ctx, bytes)}
      request(ctx, :post, "/photos", params, page, headers)
    end

    defp csp(conn), do: conn |> Plug.Conn.get_resp_header("content-security-policy") |> hd()

    test "unpaired: no page, no photos, and a post is refused before it's read", ctx do
      assert redirected_to(request(ctx, :get, "/photos")) == "/"
      assert request(ctx, :get, "/photos/file/0000000000000000-1x1.jpg").status == 404

      page = request(ctx, :get, "/")
      params = %{"_csrf_token" => csrf(page), "photo" => upload(ctx, jpeg(10, 10))}
      assert request(ctx, :post, "/photos", params, page).status == 403
      assert request(ctx, :post, "/photos/0000000000000000/delete", params, page).status == 403
      assert Uploads.list(ctx.uploads_dir) == []
    end

    test "unpaired: however the path is written", ctx do
      page = request(ctx, :get, "/")
      photo = jpeg(10, 10)
      params = %{"_csrf_token" => csrf(page), "photo" => upload(ctx, photo)}
      assert request(ctx, :post, "/%70hotos", params, page).status == 403
      assert Uploads.list(ctx.uploads_dir) == []

      {:ok, %{id: id}} = Uploads.add(ctx.uploads_dir, upload(ctx, photo).path)
      assert request(ctx, :post, "/%70hotos/#{id}/delete", params, page).status == 403
      assert [%{id: ^id}] = Uploads.list(ctx.uploads_dir)
    end

    test "no other page takes in a file, paired or not", ctx do
      body =
        ~s(--x\r\ncontent-disposition: form-data; name="photo"; filename="a.jpg"\r\n) <>
          "content-type: image/jpeg\r\n\r\nbytes\r\n--x--\r\n"

      headers = [{"content-type", "multipart/form-data; boundary=x"}]

      for path <- ["/pair", "/nope", "/%70hotos"] do
        assert_raise Plug.Parsers.UnsupportedMediaTypeError, fn ->
          request(ctx, :post, path, body, nil, headers)
        end
      end
    end

    test "the page: its form, its script, and a policy that lets only that script run", ctx do
      conn = paired(ctx)
      assert request(ctx, :get, "/", nil, conn).resp_body =~ ~s{href="/photos"}

      page = request(ctx, :get, "/photos", nil, conn)
      assert page.status == 200
      assert page.resp_body =~ ~s{<form id="upload" method="post" action="/photos"}
      assert page.resp_body =~ ~s{data-max-edge="1920"}
      assert page.resp_body =~ ~s{accept="image/*" multiple}
      assert page.resp_body =~ "0 photos on the frame"
      # there from the start, so what's written to it is read out
      assert page.resp_body =~ ~s{<p id="progress" class="message" role="status"></p>}
      assert page.resp_body =~ ~s{<script src="/assets/upload.js"></script>}
      assert csp(page) =~ "script-src 'self'"
      assert csp(page) =~ "default-src 'none'"
      refute csp(page) =~ "unsafe-eval"

      # the other pages still allow no script at all
      refute csp(request(ctx, :get, "/", nil, conn)) =~ "script-src"
      refute csp(request(ctx, :get, "/settings/display", nil, conn)) =~ "script-src"

      script = request(ctx, :get, "/assets/upload.js")
      assert script.status == 200

      assert Plug.Conn.get_resp_header(script, "content-type") == [
               "text/javascript; charset=utf-8"
             ]

      assert script.resp_body =~ "canvas.toBlob"
    end

    test "a photo is stored, listed, served and removed", ctx do
      conn = paired(ctx)
      bytes = jpeg(1920, 1080)

      sent = send_photo(ctx, conn, bytes)
      assert sent.status == 201
      assert sent.resp_body == "Saved"
      assert [photo] = Uploads.list(ctx.uploads_dir)
      assert %{width: 1920, height: 1080} = photo

      page = request(ctx, :get, "/photos", nil, conn)
      assert page.resp_body =~ "1 photo on the frame"
      assert page.resp_body =~ ~s{src="/photos/file/#{photo.name}"}
      assert page.resp_body =~ ~s{action="/photos/#{photo.id}/delete"}

      file = request(ctx, :get, "/photos/file/#{photo.name}", nil, conn)
      assert file.status == 200
      assert file.resp_body == bytes
      assert Plug.Conn.get_resp_header(file, "content-type") == ["image/jpeg"]
      assert Plug.Conn.get_resp_header(file, "x-content-type-options") == ["nosniff"]

      # only stored photos, and only to a paired browser
      assert request(ctx, :get, "/photos/file/..%2Fpicture_rail.json", nil, conn).status == 404
      assert request(ctx, :get, "/photos/file/#{photo.name}").status == 404

      removed =
        request(ctx, :post, "/photos/#{photo.id}/delete", %{"_csrf_token" => csrf(page)}, page)

      assert redirected_to(removed) == "/photos"
      assert Uploads.list(ctx.uploads_dir) == []
    end

    test "the slideshow is told of a photo added and one removed", ctx do
      registry = :"registry_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: registry})
      ctx = Map.put(ctx, :registry, registry)
      test = self()

      start_supervised!(
        {Uploads.Source,
         name: PictureRail.PhotoSource.via(registry, Uploads.Source),
         dir: ctx.uploads_dir,
         notify: &send(test, {:photos, &1.photos})}
      )

      assert_receive {:photos, 0}
      conn = paired(ctx)
      assert send_photo(ctx, conn, jpeg(10, 10)).status == 201
      assert_receive {:photos, 1}

      page = request(ctx, :get, "/photos", nil, conn)
      [photo] = Uploads.list(ctx.uploads_dir)
      request(ctx, :post, "/photos/#{photo.id}/delete", %{"_csrf_token" => csrf(page)}, page)
      assert_receive {:photos, 0}
    end

    test "a post needs the CSRF token", ctx do
      conn = paired(ctx)
      params = %{"photo" => upload(ctx, jpeg(10, 10))}
      assert request(ctx, :post, "/photos", params, conn).status == 403
      assert Uploads.list(ctx.uploads_dir) == []

      assert send_photo(ctx, conn, jpeg(10, 10)).status == 201
      [photo] = Uploads.list(ctx.uploads_dir)
      assert request(ctx, :post, "/photos/#{photo.id}/delete", %{}, conn).status == 403
      assert Uploads.list(ctx.uploads_dir) == [photo]
    end

    test "the script is told in words when pairing ran out; a browser gets a page", ctx do
      page = request(ctx, :get, "/")
      params = %{"_csrf_token" => csrf(page), "photo" => upload(ctx, jpeg(10, 10))}

      unpaired = request(ctx, :post, "/photos", params, page)
      assert unpaired.status == 403
      assert Plug.Conn.get_resp_header(unpaired, "content-type") == ["text/plain; charset=utf-8"]
      refute unpaired.resp_body =~ "<"

      assert request(ctx, :post, "/photos", params, page, @html).resp_body =~
               "<h1>Pair first</h1>"

      stale = request(ctx, :post, "/photos", Map.delete(params, "_csrf_token"), paired(ctx))
      assert stale.status == 403
      assert Plug.Conn.get_resp_header(stale, "content-type") == ["text/plain; charset=utf-8"]
      refute stale.resp_body =~ "<"
    end

    test "what isn't a photo is refused, in words", ctx do
      conn = paired(ctx)

      refused = send_photo(ctx, conn, "<html><script>alert(1)</script></html>")
      assert refused.status == 422
      assert refused.resp_body == "That isn't a JPEG or PNG photo"
      assert Plug.Conn.get_resp_header(refused, "content-type") == ["text/plain; charset=utf-8"]

      too_big = send_photo(ctx, conn, jpeg(Uploads.max_edge() + 1, 10))
      assert too_big.status == 422
      assert too_big.resp_body == "That photo is too large"

      page = request(ctx, :get, "/photos", nil, conn)
      none = request(ctx, :post, "/photos", %{"_csrf_token" => csrf(page)}, page)
      assert none.status == 422
      assert none.resp_body == "No photo was sent"

      assert Uploads.list(ctx.uploads_dir) == []
    end

    # The body as a browser sends it, so Plug's own limits are the ones tried.
    defp send_raw(ctx, from, parts) do
      page = request(ctx, :get, "/photos", nil, from)

      body =
        for {head, bytes} <- [{~s(name="_csrf_token"), csrf(page)} | parts], into: "" do
          "--edge\r\ncontent-disposition: form-data; #{head}\r\n\r\n#{bytes}\r\n"
        end

      type = [{"content-type", "multipart/form-data; boundary=edge"}]
      request(ctx, :post, "/photos", body <> "--edge--\r\n", page, type)
    end

    test "the body's size is limited: ten megabytes of file, little else", ctx do
      conn = paired(ctx)
      file = ~s(name="photo"; filename="photo.jpg"\r\ncontent-type: image/jpeg)

      assert send_raw(ctx, conn, [{file, jpeg(640, 480)}]).status == 201

      for parts <- [
            [{file, :binary.copy("x", 10_100_000)}],
            [{~s(name="photo"), :binary.copy("x", 150_000)}]
          ] do
        assert_raise Plug.Parsers.RequestTooLargeError, fn -> send_raw(ctx, conn, parts) end
      end

      assert [_photo] = Uploads.list(ctx.uploads_dir)
    end

    test "a form posted without the script gets pages back", ctx do
      conn = paired(ctx)

      refused = send_photo(ctx, conn, "not a photo", @html)
      assert refused.status == 422
      assert refused.resp_body =~ "That isn&#39;t a JPEG or PNG photo"
      assert refused.resp_body =~ ~s{<form id="upload"}

      assert redirected_to(send_photo(ctx, conn, jpeg(640, 480), @html)) == "/photos"
      assert [_photo] = Uploads.list(ctx.uploads_dir)
    end

    test "the page says when Uploads isn't turned on", ctx do
      conn = paired(ctx)
      note = "when Uploads is turned on"

      assert request(ctx, :get, "/photos", nil, conn).resp_body =~ note

      # Uploads has nothing to set up: turning it on is all there is to save
      params = %{
        "type" => "uploads",
        "f" => %{"photo_source" => %{"enabled" => "true"}},
        "shown" => ["photo_source/enabled"]
      }

      assert redirected_to(save(ctx, conn, "photo_source", params)) =~ "saved=1"
      assert saved(ctx)["photo_sources"] == %{"uploads" => %{"enabled" => true}}

      refute request(ctx, :get, "/photos", nil, conn).resp_body =~ note
    end
  end

  describe "GET /ssh-key" do
    defp ssh_access(uptime_ms) do
      name = :"ssh_access_#{System.unique_integer([:positive])}"
      keypair = PictureRail.SSHAccess.generate()

      start_supervised!(
        {PictureRail.SSHAccess,
         name: name, keypair: fn -> keypair end, uptime_ms: fn -> uptime_ms end},
        id: name
      )

      {name, keypair}
    end

    test "is the private key, as a file, without pairing, soon after the frame starts", ctx do
      {name, keypair} = ssh_access(60_000)
      conn = request(Map.put(ctx, :ssh_access, name), :get, "/ssh-key")

      assert conn.status == 200
      assert conn.resp_body == keypair.private_key
      assert ["text/plain" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
      assert ["no-store"] = Plug.Conn.get_resp_header(conn, "cache-control")

      assert [~s(attachment; filename="picture_rail_ssh_key")] =
               Plug.Conn.get_resp_header(conn, "content-disposition")
    end

    test "is gone 15 minutes after the frame starts", ctx do
      {name, keypair} = ssh_access(15 * 60 * 1000)
      conn = request(Map.put(ctx, :ssh_access, name), :get, "/ssh-key")

      assert conn.status == 404
      refute conn.resp_body =~ "PRIVATE KEY"
      refute conn.resp_body =~ keypair.fingerprint
      assert Plug.Conn.get_resp_header(conn, "content-disposition") == []
      assert ["no-store"] = Plug.Conn.get_resp_header(conn, "cache-control")
    end

    test "is a 404 where no SSH server runs", ctx do
      conn = request(Map.put(ctx, :ssh_access, :no_such_ssh_access), :get, "/ssh-key")
      assert conn.status == 404
    end

    test "is refused for another site's name", ctx do
      {name, _keypair} = ssh_access(0)

      conn = conn(:get, "/ssh-key")
      conn = %{conn | req_headers: [{"host", "rebind.example.com"} | conn.req_headers]}
      conn = Router.call(conn, Router.init(pairing: ctx.pairing, ssh_access: name))

      assert conn.status == 421
      refute conn.resp_body =~ "PRIVATE KEY"
    end
  end
end
