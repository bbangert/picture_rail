defmodule PictureRail.Web.Router do
  @moduledoc """
  The settings web page, served on the LAN (`PictureRail.Web`): for
  pasting the long things (an API key, a token) from a phone or laptop
  instead of typing them on the frame.

    * `GET /` - the sections, or the pairing form when not paired
    * `GET /pair?code=` (the frame's QR code links here): the pairing form
      with the code filled in; only `POST /pair` checks it, so a link
      preview can't use the code up
    * `GET /settings/:section`, `POST /settings/:section` (`action`
      `save`, or `test` for a photo source; or `switch`, from a switch's
      button, which saves that switch and nothing else:
      `PictureRail.Web.Form.switch/3`). The photo sources are one
      section, a source at a time: `type` says which
    * `GET /settings/photo_source/album?type=` (and `index=` for one
      there is): the page an album of a source is added or changed on;
      `POST /settings/photo_source/album` saves it, or with `action`
      `remove` takes it out, and nothing else of the source changes
    * `GET /photos`: the uploaded photos (`PictureRail.Uploads`) and the
      form that adds more; `POST /photos` takes one photo (`photo`, a
      multipart file) from the page's script, which resizes it first;
      `GET /photos/file/:name` is a stored photo, and
      `POST /photos/:id/delete` removes one
    * `GET /assets/upload.js`: that script, the only one the page has
    * `POST /logout`
    * `GET /ssh-key`: the frame's SSH private key
      (`PictureRail.SSHAccess`), as a file, for the first 15 minutes after
      the frame starts and to anyone who asks; a 404 after that

  Everything but pairing and that key needs a session from `PictureRail.Web.Pairing`
  (a signed cookie, 12 hours). Posts need the CSRF token, pairing too, so
  another site can't post guesses from a browser on the LAN: a post
  without it gets a 403. Requests for any host but the frame's own name or
  an IP address are refused (421), so a site can't reach the page by
  pointing its own name at the frame (DNS rebinding).
  Saves go through `PictureRail.Settings.Watcher.update/2`, as the
  frame's do; secrets are never sent back. Wi-Fi isn't here: changing it
  from the network you're on would cut the page off.

  Redirects are paths only, and nothing uses `conn.host` (a client can
  choose it: EEF-CVE-2026-105660 in Bandit 1.12.5): the host check reads
  the raw `host` header.

  `POST /photos` alone takes in a file, and it's refused before its body is
  read unless the browser is paired, so only a paired one can make the
  frame write a file. The photos page alone gets a content security policy
  that lets its own script run, show the chosen photos and post them.

  Options (for tests): `pairing:`, `watcher:` and `ssh_access:` servers,
  `uploads_dir:` and the photo source `registry:`.
  """
  use Plug.Router, copy_opts_to_assign: :web

  alias PictureRail.{PhotoSource, Settings, Setup, SSHAccess, Uploads}
  alias PictureRail.Settings.Watcher
  alias PictureRail.Web.{Form, Page, Pairing}

  require Logger

  @session_s 12 * 3600
  @csrf Plug.CSRFProtection.init(with: :exception)
  @form Plug.Parsers.init(parsers: [:urlencoded], length: 100_000)

  # A photo the page has resized is a few hundred kilobytes; the rest is
  # room for a large screen and the form around it.
  @upload_bytes 10_000_000
  @upload Plug.Parsers.init(
            parsers: [:urlencoded, {:multipart, length: 100_000, file_length: @upload_bytes}],
            length: 100_000
          )
  # The screen's longest edge when the hardware doesn't say (a laptop).
  @default_edge 1920

  @upload_js_path Path.expand("../../../priv/web/upload.js", __DIR__)
  @external_resource @upload_js_path
  @upload_js File.read!(@upload_js_path)

  @photos_csp "default-src 'none'; style-src 'unsafe-inline'; script-src 'self'; " <>
                "img-src 'self' blob:; connect-src 'self'; form-action 'self'; " <>
                "frame-ancestors 'none'"

  plug(:check_host)
  plug(:put_secret_key_base)

  plug(Plug.Session,
    store: :cookie,
    key: "_picture_rail",
    signing_salt: "picture_rail web session",
    http_only: true,
    same_site: "Strict",
    max_age: @session_s
  )

  plug(:fetch_session)
  plug(:parse_body)
  plug(:check_csrf)
  plug(:put_headers)
  plug(:match)
  plug(:dispatch)

  get "/" do
    if paired?(conn),
      do: html(conn, 200, Page.index(csrf())),
      else: html(conn, 200, Page.pair(csrf(), nil))
  end

  get "/pair" do
    code = if is_binary(conn.params["code"]), do: conn.params["code"]
    html(conn, 200, Page.pair(csrf(), nil, code))
  end

  post "/pair" do
    case conn.params["code"] do
      code when is_binary(code) -> pair(conn, code)
      _ -> html(conn, 200, Page.pair(csrf(), :wrong))
    end
  end

  post "/logout" do
    conn |> configure_session(drop: true) |> redirect("/")
  end

  get "/settings/photo_source/album" do
    with_album(conn, conn.params, fn page -> render_album(conn, 200, page, page.album) end)
  end

  post "/settings/photo_source/album" do
    params = conn.body_params

    with_album(conn, params, fn page ->
      done = if params["action"] == "remove" and page.index != :new, do: :removed, else: :put
      save_album(conn, page, params, done)
    end)
  end

  get "/settings/:slug" do
    with_section(conn, slug, fn section ->
      message = if conn.params["saved"] == "1", do: {:ok, "Saved"}
      settings = Watcher.current(server(conn, :watcher))
      draft = saved_draft(section, Settings.public(settings), conn.params["type"])
      render_section(conn, 200, section, draft, settings, %{}, message)
    end)
  end

  post "/settings/:slug" do
    with_section(conn, slug, fn section ->
      watcher = server(conn, :watcher)
      settings = Watcher.current(watcher)
      draft = Form.draft(section, conn.body_params, Settings.public(settings))

      case conn.body_params do
        %{"switch" => posted} ->
          switch(conn, section, {draft, conn.body_params}, posted, watcher)

        %{"action" => "test"} when section == :photo_source ->
          test(conn, draft, settings)

        _save ->
          save(conn, section, {draft, conn.body_params}, settings, watcher)
      end
    end)
  end

  get "/assets/upload.js" do
    script(conn, @upload_js)
  end

  get "/photos" do
    if paired?(conn), do: render_photos(conn, 200, nil), else: redirect(conn, "/")
  end

  post "/photos" do
    case {paired?(conn), conn.body_params["photo"]} do
      {false, _} -> refuse_unpaired(conn)
      {true, %Plug.Upload{path: path}} -> add_photo(conn, path)
      {true, _} -> upload_failed(conn, "No photo was sent")
    end
  end

  get "/photos/file/:name" do
    photo = if paired?(conn), do: Uploads.fetch(uploads_dir(conn), name)

    case photo do
      nil -> html(conn, 404, Page.message("Not found", "There's no such photo."))
      photo -> send_photo(conn, photo)
    end
  end

  post "/photos/:id/delete" do
    if paired?(conn) do
      Uploads.delete(uploads_dir(conn), id)
      Uploads.Source.changed(registry(conn))
      redirect(conn, "/photos")
    else
      refuse_unpaired(conn)
    end
  end

  get "/ssh-key" do
    case ssh_key(conn) do
      {:ok, key} ->
        Logger.warning("Web: the SSH key was fetched from #{:inet.ntoa(conn.remote_ip)}")

        conn
        |> put_resp_header("content-disposition", ~s(attachment; filename="picture_rail_ssh_key"))
        |> text(200, key)

      {:error, _reason} ->
        html(
          conn,
          404,
          Page.message(
            "Not available",
            "The SSH key can be fetched for 15 minutes after the frame starts. Restart it to fetch the key."
          )
        )
    end
  end

  match _ do
    html(conn, 404, Page.message("Not found", "There's no page here."))
  end

  # -- The SSH key --

  # Not running on a laptop, or while the server restarts.
  defp ssh_key(conn) do
    SSHAccess.private_key(server(conn, :ssh_access))
  catch
    :exit, _ -> {:error, :unavailable}
  end

  # -- Pairing --

  defp pair(conn, code) do
    case Pairing.verify(code, server(conn, :pairing)) do
      :ok ->
        conn
        |> configure_session(renew: true)
        |> put_session("paired_at", System.os_time(:second))
        |> redirect("/")

      {:error, reason} ->
        html(conn, 200, Page.pair(csrf(), reason))
    end
  end

  defp paired?(conn) do
    case get_session(conn, "paired_at") do
      at when is_integer(at) -> (System.os_time(:second) - at) in 0..@session_s
      _ -> false
    end
  end

  # -- Photos --

  defp add_photo(conn, path) do
    case Uploads.add(uploads_dir(conn), path) do
      {:ok, _photo} ->
        Uploads.Source.changed(registry(conn))
        if wants_html?(conn), do: redirect(conn, "/photos"), else: text(conn, 201, "Saved")

      {:error, reason} ->
        upload_failed(conn, upload_error(reason))
    end
  end

  # The page's script reads the words; a form posted without it gets the
  # page back.
  defp upload_failed(conn, message) do
    if wants_html?(conn),
      do: render_photos(conn, 422, {:error, message}),
      else: text(conn, 422, message)
  end

  defp wants_html?(conn) do
    conn |> get_req_header("accept") |> Enum.any?(&String.contains?(&1, "text/html"))
  end

  defp upload_error(:not_an_image), do: "That isn't a JPEG or PNG photo"
  defp upload_error(:too_big), do: "That photo is too large"

  defp upload_error(:full),
    do: "The frame is full (#{Uploads.max_photos()} photos). Remove some first"

  defp upload_error(_reason), do: "The frame couldn't save it"

  defp render_photos(conn, status, message) do
    settings = Watcher.current(server(conn, :watcher))

    assigns = %{
      photos: Uploads.list(uploads_dir(conn)),
      max_photos: Uploads.max_photos(),
      max_edge: max_edge(),
      active?: Settings.enabled(settings, Uploads.Source) != nil,
      message: message
    }

    conn
    |> put_resp_header("content-security-policy", @photos_csp)
    |> html(status, Page.photos(csrf(), assigns))
  end

  # What the page resizes a photo to: the screen's longest edge, so a
  # photo fills it either way up.
  defp max_edge do
    case PictureRail.Hardware.impl().screen_size() do
      {width, height} -> max(width, height)
      nil -> @default_edge
    end
  end

  # `photo` is from PictureRail.Uploads.fetch/2: a file in the uploads
  # directory whose name matches the pattern stored photos have.
  # sobelow_skip ["Traversal.SendFile"]
  defp send_photo(conn, photo) do
    type =
      photo.name |> Path.extname() |> String.trim_leading(".") |> Uploads.Image.content_type()

    # named by its contents, so a browser can keep it
    conn
    |> put_resp_header("cache-control", "private, max-age=86400, immutable")
    |> put_resp_content_type(type, nil)
    |> send_file(200, photo.path)
  end

  defp uploads_dir(conn),
    do: Keyword.get_lazy(conn.assigns.web, :uploads_dir, &PictureRail.Paths.uploads_dir/0)

  defp registry(conn),
    do: Keyword.get(conn.assigns.web, :registry, PictureRail.PhotoSource.Registry)

  # -- Sections --

  defp with_section(conn, slug, fun) do
    case {paired?(conn), Form.section(slug)} do
      {false, _} -> redirect(conn, "/")
      {true, {:ok, section}} -> fun.(section)
      {true, :error} -> html(conn, 404, Page.message("Not found", "There's no such section."))
    end
  end

  # What's saved of a section: of the photo source of `type`, for those.
  defp saved_draft(:photo_source, public, type), do: Form.source_draft(public, type)
  defp saved_draft(section, public, _type), do: Setup.draft(section, public)

  # The form is laid over the settings as they are when they're written:
  # what it doesn't hold (an album added meanwhile on its own page) stays.
  # `draft` is the same from the settings the request found, to show again.
  defp save(conn, section, {draft, params}, settings, watcher) do
    type = draft[Setup.type_id()]

    change = fn now ->
      public = Settings.public(now)
      draft = Form.draft(section, params, public)
      {:ok, Setup.values(section, draft, saved_draft(section, public, draft[Setup.type_id()]))}
    end

    case Watcher.update(change, watcher) do
      :ok ->
        query = if type, do: "type=#{URI.encode_www_form(type)}&saved=1", else: "saved=1"
        redirect(conn, "/settings/#{Form.slug(section)}?#{query}")

      {:error, messages} ->
        {errors, rest} = Setup.field_errors(section, draft, messages)
        text = if rest == [], do: "Check the fields marked", else: Enum.join(rest, "; ")
        message = {:error, retype(text, draft)}
        render_section(conn, 422, section, draft, settings, errors, message)
    end
  end

  # A switch's button: only that switch is saved, over the settings as
  # they are when it's written. The page comes back with what else was
  # typed in it, still unsaved.
  defp switch(conn, section, {draft, params}, posted, watcher) do
    type = draft[Setup.type_id()]
    switch = Form.switch(section, draft, posted)

    change = fn now ->
      public = Settings.public(now)
      saved = saved_draft(section, public, type)

      with {target, _on?} <- switch,
           true <- Setup.set_up?(saved, public),
           true <- own_choice?(target, params["connection"], saved, now),
           {:ok, next} <- Setup.switched(saved, switch) do
        {:ok, Setup.values(section, next, saved)}
      else
        nil -> {:error, ["That isn't a switch of this page"]}
        _ -> {:error, ["That was changed elsewhere, and is shown here as it is now"]}
      end
    end

    result = Watcher.update(change, watcher)
    settings = Watcher.current(watcher)
    draft = Form.draft(section, params, Settings.public(settings))

    case result do
      :ok ->
        message = if Form.typed_secret?(draft), do: {:ok, retype("Saved the switch", draft)}
        render_section(conn, 200, section, draft, settings, %{}, message)

      {:error, messages} ->
        text = messages |> List.wrap() |> Enum.map_join("; ", &to_string/1)
        message = {:error, retype("Not saved: #{text}", draft)}
        render_section(conn, 422, section, draft, settings, %{}, message)
    end
  end

  # A choice is of the connection its page listed it from: not saved to
  # another, when the address or key was changed since the page was drawn.
  defp own_choice?({:choice, _id, _choice}, from, saved, settings),
    do: is_binary(from) and from == connection_id(saved, settings)

  defp own_choice?(_target, _from, _saved, _settings), do: true

  defp connection_id(draft, settings),
    do: Setup.connection_id(draft, Settings.values(settings, source_name(draft)))

  # -- An album's own page --

  # `fun` on what the request is about (`album_page/2`), from the settings
  # as they are saved.
  defp with_album(conn, params, fun) do
    if paired?(conn) do
      case album_page(Watcher.current(server(conn, :watcher)), params) do
        {:ok, page} -> fun.(page)
        :error -> html(conn, 404, Page.message("Not found", "There's no such album."))
      end
    else
      redirect(conn, "/")
    end
  end

  # What a request for an album's page is about: the saved `draft` of the
  # source it names, the `id` and `field` of that source's albums, and the
  # album it means, as saved, by its `index` (`:new` and an empty one, for
  # none).
  defp album_page(settings, params) do
    type = params["type"]

    with true <- is_binary(type) and type in PhotoSource.types(),
         draft = Setup.draft(:photo_source, Settings.public(settings), type),
         {id, field} <- Form.albums_field(draft),
         {:ok, index, album} <- Form.album(draft, id, params["index"]) do
      {:ok, %{draft: draft, id: id, field: field, index: index, album: album}}
    else
      _ -> :error
    end
  end

  # The albums of the page's source with its album put among them from the
  # form (`:put`), or `:removed`: `{:ok, draft}`, or `:stale` when the
  # album at that place is another one by now.
  defp edit_album(%{draft: draft, id: id, index: index} = page, params, done) do
    cond do
      index != :new and page.album["link"] != params["was"] -> :stale
      done == :removed -> {:ok, Form.delete_album(draft, id, index)}
      true -> {:ok, Form.put_album(draft, id, index, params)}
    end
  end

  # Saves the change to the page's album. It's worked out from the settings
  # as they are when they're written, so that of two changes made at once
  # neither undoes the other.
  defp save_album(conn, page, params, done) do
    type = URI.encode_www_form(page.draft[Setup.type_id()])

    change = fn settings ->
      with {:ok, now} <- album_page(settings, params),
           {:ok, edited} <- edit_album(now, params, done) do
        {:ok, Setup.values(:photo_source, edited, now.draft)}
      else
        _ -> {:error, :stale}
      end
    end

    case Watcher.update(change, server(conn, :watcher)) do
      :ok ->
        redirect(conn, "/settings/photo_source?type=#{type}&saved=1")

      {:error, :stale} ->
        message = "The albums changed meanwhile. Go back and try again."
        html(conn, 409, Page.message("Try again", message))

      {:error, messages} ->
        # what was refused, to show it again
        case edit_album(page, params, done) do
          {:ok, edited} ->
            errors = Setup.field_errors(:photo_source, edited, messages)
            album_refused(conn, page, edited, done, errors)

          :stale ->
            html(conn, 409, Page.message("Try again", "The albums changed meanwhile."))
        end
    end
  end

  defp album_refused(conn, %{id: id}, edited, :removed, {errors, rest}) do
    text =
      if edited[id] == [],
        do: "it's the only one, and the source needs one. Turn the source off instead",
        else: Enum.join(Map.values(errors) ++ rest, "; ")

    html(conn, 422, Page.message("Not removed", "The album is still there: #{text}."))
  end

  # The page again, with what was typed.
  defp album_refused(conn, %{id: {name, key}} = page, edited, :put, {errors, rest}) do
    albums = edited[{name, key}]
    at = if page.index == :new, do: length(albums) - 1, else: page.index
    {error, others} = Map.pop(errors, {name, key, at})
    others = rest ++ Map.values(others)
    message = if others == [], do: nil, else: {:error, Enum.join(others, "; ")}
    render_album(conn, 422, page, Enum.at(albums, at), error, message)
  end

  # `shown` is the album the inputs show; the page also posts the link
  # the saved one has, to tell on the post that it's still that album.
  defp render_album(conn, status, page, shown, error \\ nil, message \\ nil) do
    assigns = %{
      type: page.draft[Setup.type_id()],
      label: page.field.item || page.field.label,
      help: page.field.help,
      index: page.index,
      name: shown["name"],
      link: shown["link"],
      was: page.album["link"],
      error: error,
      message: message
    }

    html(conn, status, Page.album(csrf(), assigns))
  end

  defp test(conn, draft, settings) do
    message =
      case Setup.source(draft) do
        nil ->
          {:error, "Unknown photo source"}

        module ->
          result =
            with {:ok, config} <-
                   Setup.source_config(draft, Settings.values(settings, source_name(draft))),
                 do: module.check(config)

          case result do
            :ok -> {:ok, retype("Connection works", draft)}
            {:error, text} -> {:error, retype(text, draft)}
          end
      end

    render_section(conn, 200, :photo_source, draft, settings, %{}, message)
  end

  # A typed secret isn't sent back, so it has to be pasted again to save.
  defp retype(text, draft) do
    if Form.typed_secret?(draft),
      do: text <> ". Paste the key again before saving: it isn't kept until it's saved.",
      else: text
  end

  defp render_section(conn, status, section, draft, settings, errors, message) do
    public = Settings.public(settings)

    assigns = %{
      section: section,
      inputs: Form.inputs(section, draft, public, errors, choices(section, draft, settings)),
      types: for(m <- PhotoSource.sources(), do: {m.type(), m.label(), on?(public, m.type())}),
      type: draft[Setup.type_id()],
      connection: if(section == :photo_source, do: connection_id(draft, settings)),
      message: message
    }

    html(conn, status, Page.section(csrf(), assigns))
  end

  defp on?(public, type), do: public.photo_sources[type]["enabled"] == true

  # Choices (albums) come from the saved source: they need its saved
  # credentials, which a form only has when they're pasted again.
  defp choices(:photo_source, draft, settings) do
    saved = Settings.values(settings, source_name(draft))
    module = Setup.source(draft)

    for {name, %Setup.Field{type: {:choices, _}} = f} <- Setup.fields(:photo_source, draft),
        into: %{} do
      result =
        if module && saved,
          do: module.choices(f.key, saved),
          else: {:error, "Save the connection first, then choose here."}

      {{name, f.key}, result}
    end
  end

  defp choices(_section, _draft, _settings), do: %{}

  defp source_name(draft), do: {"photo_source", draft[Setup.type_id()]}

  # -- Plumbing --

  # The frame by name (`<hostname>.local`) or by address; no Host header
  # (HTTP/1.0) is let through, as a browser always sends one.
  defp check_host(conn, _opts) do
    case get_req_header(conn, "host") do
      [] ->
        conn

      [host | _] ->
        if allowed_host?(host),
          do: conn,
          else:
            conn
            |> html(421, Page.message("Wrong address", "Open the frame's own address."))
            |> halt()
    end
  end

  @doc false
  @spec allowed_host?(String.t()) :: boolean()
  def allowed_host?(host) do
    name =
      case host |> String.trim() |> String.downcase() do
        "[" <> rest -> rest |> String.split("]") |> hd()
        other -> other |> String.split(":") |> hd()
      end

    {:ok, hostname} = :inet.gethostname()
    hostname = String.downcase(to_string(hostname))

    name in [hostname, hostname <> ".local", "localhost"] or
      match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(name)))
  end

  # A multipart body is written to disk as it's parsed, so it's read for the
  # photos page only, and not before the browser is known to be paired. (This
  # compares the path as it was sent. Written another way it gets no file, and
  # the route checks the pairing itself.) The CSRF check still follows, once
  # the form is read.
  defp parse_body(%Plug.Conn{method: "POST", path_info: ["photos"]} = conn, _opts) do
    if paired?(conn),
      do: Plug.Parsers.call(conn, @upload),
      else: refuse_unpaired(conn)
  end

  defp parse_body(conn, _opts), do: Plug.Parsers.call(conn, @form)

  defp refuse_unpaired(conn),
    do: refuse(conn, "Pair first", "Pair this device, then try again.")

  defp check_csrf(conn, _opts) do
    Plug.CSRFProtection.call(conn, @csrf)
  rescue
    Plug.CSRFProtection.InvalidCSRFTokenError ->
      text = "This page was open too long, or came from somewhere else. Go back and try again."
      refuse(conn, "Try again", text)
  end

  # The photo page's script shows the words it's sent, so it gets only
  # those; a browser's own form post gets a page.
  defp refuse(conn, title, words) do
    conn =
      if wants_html?(conn),
        do: html(conn, 403, Page.message(title, words)),
        else: text(conn, 403, words)

    halt(conn)
  end

  defp server(conn, key), do: Keyword.get(conn.assigns.web, key, default(key))
  defp default(:pairing), do: Pairing
  defp default(:watcher), do: Watcher
  defp default(:ssh_access), do: SSHAccess

  defp put_secret_key_base(conn, _opts),
    do: %{conn | secret_key_base: Pairing.secret_key_base(server(conn, :pairing))}

  defp put_headers(conn, _opts) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-frame-options", "DENY")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header(
      "content-security-policy",
      "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'"
    )
  end

  defp csrf, do: Plug.CSRFProtection.get_csrf_token()

  # Every body comes from a PictureRail.Web.Page template, which escapes
  # what it prints with Page.h/1; the CSP also allows no scripts.
  # sobelow_skip ["XSS.SendResp"]
  defp html(conn, status, body) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, body)
  end

  # Fixed words from this module, or the frame's own key, as plain text.
  # sobelow_skip ["XSS.SendResp"]
  defp text(conn, status, body) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, body)
  end

  # The page's own script, read from priv/web at compile time. It holds
  # nothing of the frame's or the user's, so any page may load it:
  # Plug.CSRFProtection otherwise refuses JavaScript to a plain GET, which
  # is how a script tag asks for it.
  # sobelow_skip ["XSS.SendResp"]
  defp script(conn, body) do
    conn
    |> put_private(:plug_skip_csrf_protection, true)
    |> put_resp_content_type("text/javascript")
    |> send_resp(200, body)
  end

  defp redirect(conn, path) do
    conn
    |> put_resp_header("location", path)
    |> send_resp(303, "")
  end
end
