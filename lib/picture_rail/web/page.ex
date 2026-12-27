defmodule PictureRail.Web.Page do
  @moduledoc """
  The settings web page's HTML: the pairing form, the list of sections,
  a section's form (from `PictureRail.Web.Form.inputs/5`) and the uploaded
  photos. Plain server-rendered pages. Only the photos page has a script
  (`priv/web/upload.js`, which resizes photos before sending them).

  Templates escape everything they print with `h/1`; nothing is printed
  without it except the output of another template here.
  """
  require EEx

  alias PictureRail.Setup
  alias PictureRail.View.SetupPage
  alias PictureRail.Web.Form

  @doc "Escape text for HTML (content and attribute values)."
  @spec h(term()) :: String.t()
  def h(nil), do: ""
  def h(value), do: value |> to_string() |> Plug.HTML.html_escape()

  @doc """
  The pairing form. `error` is `nil`, `:wrong` or `:locked`; `code` fills
  it in (from the frame's QR code).
  """
  @spec pair(String.t(), :wrong | :locked | nil, String.t() | nil) :: String.t()
  def pair(csrf, error, code \\ nil), do: layout("Pair", pair_body(csrf, error, code))

  @doc "The sections, with the log-out button."
  @spec index(String.t()) :: String.t()
  def index(csrf) do
    sections = for s <- Form.sections(), do: {Form.slug(s), Setup.label(s)}
    layout("Settings", index_body(csrf, sections))
  end

  @doc """
  A section's form. `assigns`: `:section`, `:inputs`, `:types` (the photo
  sources, `[{type, label, on?}]`: more than one shows a link to each),
  `:type` (the source the form is about), `:message` (`{:ok | :error,
  text}` or `nil`).
  """
  @spec section(String.t(), map()) :: String.t()
  def section(csrf, assigns) do
    title = Setup.label(assigns.section)
    layout(title, section_body(csrf, Map.put(assigns, :title, title)))
  end

  @doc """
  The uploaded photos, with the form that adds more. `assigns`: `:photos`
  (`PictureRail.Uploads.list/1`), `:max_photos`, `:max_edge` (the longest
  edge, in pixels, the page resizes a photo to), `:active?` (whether
  Uploads is the photo source in use) and `:message` (`{:ok | :error,
  text}` or `nil`).
  """
  @spec photos(String.t(), map()) :: String.t()
  def photos(csrf, assigns), do: layout("Photos", photos_body(csrf, assigns))

  @doc """
  The page an album is added or changed on. `assigns`: `:type` (the photo
  source), `:label` (what a link is called), `:help`, `:index` (`:new` for
  one to add), `:name`, `:link`, `:was` (the link it had, to tell it's
  still the same album when the page is posted), `:error` (about the
  link) and `:message`.
  """
  @spec album(String.t(), map()) :: String.t()
  def album(csrf, assigns) do
    title = if assigns.index == :new, do: "Add #{String.downcase(assigns.label)}", else: "Album"
    layout(title, album_body(csrf, Map.put(assigns, :title, title)))
  end

  @doc "A plain page with a message (not found, and the like)."
  @spec message(String.t(), String.t()) :: String.t()
  def message(title, text), do: layout(title, message_body(title, text))

  # -- Inputs --

  defp input(%{field: %{type: :toggle}, switch?: true} = i) do
    on? = i.value == true

    ~s{<div class="toggle"><span>#{h(i.field.label)}</span>} <>
      switch(i, {{:field, i.id}, not on?}, on?, i.field.label, dom_id(i.id)) <> "</div>"
  end

  defp input(%{field: %{type: :toggle}} = i) do
    checked = if i.value == true, do: " checked", else: ""

    ~s{<label class="toggle"><input type="checkbox" name="#{name(i.id)}" value="true"#{checked}> #{h(i.field.label)}</label>} <>
      shown(i.id)
  end

  defp input(%{field: %{type: {:choices, _}}} = i) do
    case i.choices do
      {:ok, []} ->
        ~s{<p class="note">Nothing to choose from.</p>}

      {:ok, list} ->
        boxes = list |> Enum.with_index() |> Enum.map_join(&choice(i, &1))
        ~s{<div class="choices">#{boxes}</div>} <> if(i.switch?, do: "", else: shown(i.id))

      {:error, text} ->
        ~s{<p class="note">#{h(text)}</p>}
    end
  end

  defp input(%{field: %{type: :secret}} = i) do
    placeholder = if i.set?, do: "Set. Leave empty to keep it", else: "Not set"

    ~s{<input type="password" id="#{dom_id(i.id)}" name="#{name(i.id)}" placeholder="#{placeholder}" autocomplete="off" autocapitalize="none" spellcheck="false" maxlength="#{max_length(i.field)}">} <>
      shown(i.id)
  end

  defp input(%{field: %{type: type} = f} = i) when type in [:integer, :seconds] do
    # the field's step is the frame's button increment, not a constraint:
    # a browser would refuse values off it (25 with min 1, step 5)
    {min, max, step, unit} =
      if type == :seconds,
        do: {seconds(f.min), seconds(f.max), "any", " s"},
        else: {f.min, f.max, 1, ""}

    attrs = for {k, v} <- [min: min, max: max, step: step], v != nil, do: ~s{ #{k}="#{h(v)}"}

    ~s{<span class="number"><input type="number" inputmode="decimal" id="#{dom_id(i.id)}" name="#{name(i.id)}" value="#{h(i.value)}"#{Enum.join(attrs)}>#{unit}</span>} <>
      shown(i.id)
  end

  defp input(%{field: %{type: :time}} = i) do
    ~s{<input type="time" id="#{dom_id(i.id)}" name="#{name(i.id)}" value="#{h(i.value)}">} <>
      shown(i.id)
  end

  # Every zone, and what's saved if that is an older name for one.
  defp input(%{field: %{type: :time_zone}} = i) do
    zones = PictureRail.DisplayHours.time_zones()
    zones = if i.value in [nil, "" | zones], do: zones, else: [i.value | zones]

    options =
      for zone <- zones do
        selected = if zone == i.value, do: " selected", else: ""

        ~s{<option value="#{h(zone)}"#{selected}>#{h(PictureRail.DisplayHours.label(zone))}</option>}
      end

    ~s{<select id="#{dom_id(i.id)}" name="#{name(i.id)}"><option value="">Not set</option>#{options}</select>} <>
      shown(i.id)
  end

  # A row per album: its switch and the way to its own page; then the way
  # to the page that adds one.
  defp input(%{field: %{type: :albums} = f} = i) do
    page = "/settings/photo_source/album?type=#{h(URI.encode_www_form(i.type || ""))}"

    albums =
      for {album, index} <- Enum.with_index(i.value) do
        error = if text = i.errors[index], do: ~s{<p class="error">#{h(text)}</p>}, else: ""
        on? = album["enabled"] == true
        to = {{:album, i.id, album["link"]}, not on?}
        row = "#{dom_id(i.id)}-#{index}"

        ~s{<div class="album" id="#{row}"><span class="name">#{h(album["name"])}<small>#{h(link_text(album["link"]))}</small></span>} <>
          switch(i, to, on?, album["name"], row) <>
          ~s{<a class="pill small" href="#{page}&amp;index=#{index}" aria-label="Edit #{h(album["name"])}">Edit</a></div>#{error}}
      end

    none = if i.value == [], do: ~s{<p class="note">No albums yet.</p>}, else: ""

    ~s{#{albums}#{none}<p><a class="pill" href="#{page}">Add #{h(String.downcase(f.item))}</a></p>}
  end

  defp input(%{field: f} = i) do
    type = if f.type == :url, do: "url", else: "text"

    ~s{<input type="#{type}" id="#{dom_id(i.id)}" name="#{name(i.id)}" value="#{h(i.value)}" autocapitalize="none" autocorrect="off" spellcheck="false" maxlength="#{max_length(f)}">} <>
      shown(i.id)
  end

  # the end of a link is what tells it from another
  defp link_text(link), do: SetupPage.link_text(link || "", 34)

  defp choice(%{switch?: true} = i, {{value, label}, index}) do
    on? = value in i.value
    row = "#{dom_id(i.id)}-#{index}"

    ~s{<div class="choice" id="#{row}"><span>#{h(label)}</span>} <>
      switch(i, {{:choice, i.id, value}, not on?}, on?, label, row) <> "</div>"
  end

  defp choice(i, {{value, label}, _index}) do
    checked = if value in i.value, do: " checked", else: ""

    ~s{<label class="choice"><input type="checkbox" name="#{name(i.id)}[]" value="#{h(value)}"#{checked}> #{h(label)}</label>}
  end

  # A switch that's saved as it's pressed: a button of the form, which
  # posts what to turn it to. The page comes back at the row it's in
  # (`anchor`).
  defp switch(i, to, on?, label, anchor) do
    action = "/settings/#{h(Form.slug(i.section))}##{anchor}"

    ~s{<button class="switch#{if on?, do: " on"}" type="submit" name="switch" value="#{h(Form.switch_value(to))}" formaction="#{action}" formnovalidate role="switch" aria-checked="#{on?}" aria-label="#{h(label)}">#{if on?, do: "On", else: "Off"}</button>}
  end

  defp seconds(nil), do: nil
  defp seconds(ms), do: Form.seconds(ms)

  defp max_length(field), do: Setup.Field.max_length(field)
  defp name({section, key}), do: "f[#{h(section)}][#{h(key)}]"
  defp dom_id({section, key}), do: h("f-#{section}-#{key}")
  defp shown(id), do: ~s{<input type="hidden" name="shown[]" value="#{h(Form.shown_id(id))}">}

  defp labelled?(%{field: %{type: type}}), do: type not in [:toggle, {:choices, :multi}, :albums]

  defp count(1), do: "1 photo"
  defp count(n), do: "#{n} photos"

  # -- Templates --

  EEx.function_from_string(
    :defp,
    :layout,
    ~S"""
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="referrer" content="no-referrer">
    <title><%= h(title) %> · Picture Rail</title>
    <style>
    :root { color-scheme: dark; --orange: #ff9900; --peach: #ff9966; --lilac: #cc99cc; --sky: #99ccff; --bluey: #8899ff; --red: #ff5555; }
    * { box-sizing: border-box; }
    body { margin: 0; background: #000; color: #fff; font: 17px/1.4 "Antonio", "Arial Narrow", system-ui, sans-serif; }
    header { display: flex; align-items: center; gap: 12px; padding: 16px; }
    header .cap { width: 36px; height: 36px; border-radius: 18px 0 0 18px; background: var(--orange); }
    header .bar { flex: 1; height: 10px; background: var(--orange); border-radius: 0 5px 5px 0; }
    header a { color: var(--orange); text-decoration: none; font-size: 24px; letter-spacing: 1px; text-transform: uppercase; }
    main { padding: 0 16px 48px; max-width: 640px; margin: 0 auto; }
    h1 { color: var(--peach); text-transform: uppercase; letter-spacing: 1px; font-weight: 600; }
    .field { margin: 0 0 22px; }
    .field > label { display: block; color: var(--peach); text-transform: uppercase; margin-bottom: 6px; }
    input[type=text], input[type=url], input[type=password], input[type=number], input[type=time] { width: 100%; padding: 12px 14px; font-size: 17px; color: #fff; background: #1a1a24; border: 2px solid var(--orange); border-radius: 12px; }
    .number { display: flex; align-items: center; gap: 8px; } .number input { width: 9em; } input[type=time] { width: 9em; color-scheme: dark; }
    .help, .note { color: #bbb; font-size: 15px; margin: 6px 0 0; }
    .error { color: var(--red); margin: 6px 0 0; }
    .toggle, .choice { display: flex; align-items: center; gap: 10px; padding: 8px 0; }
    .toggle input, .choice input { width: 24px; height: 24px; accent-color: var(--orange); }
    .choices { max-height: 50vh; overflow: auto; border: 2px solid #333; border-radius: 12px; padding: 4px 12px; }
    .toggle span, .choice span { flex: 1; min-width: 0; }
    button.switch { min-width: 4.5em; padding: 10px 16px; font-size: 16px; text-align: center; color: #fff; background: #445; }
    button.switch.on { color: #000; background: var(--orange); }
    .album { display: flex; align-items: center; gap: 10px; margin-bottom: 6px; } .album .name { flex: 1; min-width: 0; }
    .album small { display: block; color: #bbb; font-size: 14px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .album span { min-width: 0; } .pill.small { min-width: 6.5em; padding: 12px 18px; font-size: 16px; background: var(--bluey); }
    .default { position: absolute; width: 1px; height: 1px; min-width: 0; padding: 0; opacity: 0; pointer-events: none; }
    .buttons { display: flex; flex-wrap: wrap; gap: 12px; margin-top: 28px; }
    button, .pill { min-width: 9em; padding: 14px 24px; border: 0; border-radius: 999px; font: inherit; font-size: 18px; text-transform: uppercase; letter-spacing: 1px; color: #000; background: var(--orange); text-align: right; text-decoration: none; display: inline-block; }
    button.second { background: var(--lilac); }
    .pill.back { background: var(--bluey); }
    .pills { display: flex; flex-direction: column; gap: 12px; }
    .pills .pill { background: var(--sky); text-align: left; }
    .tabs { display: flex; flex-wrap: wrap; gap: 10px; margin: 0 0 14px; }
    .tab { padding: 10px 18px; border-radius: 999px; color: #fff; background: #445; text-decoration: none; text-transform: uppercase; letter-spacing: 1px; }
    .tab.current { color: #000; background: var(--sky); } .tab span { font-size: 13px; }
    .message { padding: 12px 16px; border-radius: 12px; background: #1a1a24; }
    .message:empty { margin: 0; padding: 0; }
    .message.ok { color: var(--sky); } .message.error { color: var(--red); }
    .code { width: 9em; font-size: 28px; letter-spacing: 6px; text-align: center; }
    input[type=file] { width: 100%; padding: 12px 14px; font: inherit; color: #fff; background: #1a1a24; border: 2px solid var(--orange); border-radius: 12px; }
    select { width: 100%; padding: 12px 14px; font: inherit; color: #fff; background: #1a1a24; border: 2px solid var(--orange); border-radius: 12px; }
    .note a { color: var(--sky); }
    .note.lead { margin: 0 0 22px; }
    .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(140px, 1fr)); gap: 12px; }
    .tile { margin: 0; display: flex; flex-direction: column; gap: 6px; }
    .tile img { width: 100%; height: 120px; object-fit: cover; border-radius: 12px; background: #1a1a24; }
    .tile button { min-width: 0; padding: 8px 16px; font-size: 15px; text-align: center; }
    </style>
    </head>
    <body>
    <header><span class="cap"></span><a href="/">Picture Rail</a><span class="bar"></span></header>
    <main>
    <%= body %>
    </main>
    </body>
    </html>
    """,
    [:title, :body]
  )

  EEx.function_from_string(
    :defp,
    :pair_body,
    ~S"""
    <h1>Pair this device</h1>
    <%= if code do %><p>Tap <b>Pair</b> to pair this device with the frame.</p><% else %><p>Open <b>Setup</b> on the frame and enter the code it shows under “Settings on your phone”, or scan its QR code.</p><% end %>
    <%= if error == :wrong do %><p class="error">That code isn't right. Check the frame; the code changes after five wrong tries.</p><% end %>
    <%= if error == :locked do %><p class="error">Too many wrong codes. Wait a while, or tap Forget devices on the frame, then try the code it shows.</p><% end %>
    <form method="post" action="/pair">
    <input type="hidden" name="_csrf_token" value="<%= h(csrf) %>">
    <div class="field"><label for="code">Code</label>
    <input class="code" type="text" id="code" name="code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9 ]*" maxlength="9"<%= if code do %> value="<%= h(code) %>"<% else %> autofocus<% end %>></div>
    <div class="buttons"><button type="submit"<%= if code, do: " autofocus" %>>Pair</button></div>
    </form>
    """,
    [:csrf, :error, :code]
  )

  EEx.function_from_string(
    :defp,
    :index_body,
    ~S"""
    <h1>Settings</h1>
    <div class="pills">
    <%= for {slug, label} <- sections do %><a class="pill" href="/settings/<%= h(slug) %>"><%= h(label) %></a>
    <% end %><a class="pill" href="/photos">Uploaded photos</a>
    </div>
    <p class="note">Wi-Fi is set on the frame itself.</p>
    <form method="post" action="/logout">
    <input type="hidden" name="_csrf_token" value="<%= h(csrf) %>">
    <div class="buttons"><button class="second" type="submit">Log out</button></div>
    </form>
    """,
    [:csrf, :sections]
  )

  EEx.function_from_string(
    :defp,
    :section_body,
    ~S"""
    <h1><%= h(a.title) %></h1>
    <%= case a.message do %><% {kind, text} -> %><p class="message <%= h(kind) %>"><%= h(text) %></p><% nil -> %><% end %>
    <form method="post" action="/settings/<%= h(Form.slug(a.section)) %>">
    <input type="hidden" name="_csrf_token" value="<%= h(csrf) %>">
    <%!-- what Enter in an input presses: the form's first button --%><button class="default" type="submit" name="action" value="save" tabindex="-1" aria-hidden="true">Save</button>
    <%= if a.section == :photo_source and length(a.types) > 1 do %><nav class="tabs" aria-label="Photo sources">
    <%= for {type, label, on?} <- a.types do %><a class="tab<%= if type == a.type, do: " current" %>" href="/settings/photo_source?type=<%= h(type) %>"<%= if type == a.type, do: ~s( aria-current="page") %>><%= h(label) %> <span><%= if on?, do: "on", else: "off" %></span></a>
    <% end %></nav>
    <p class="note lead">The frame shows the photos of every source that is turned on.</p>
    <% end %><input type="hidden" name="type" value="<%= h(a.type) %>">
    <%= if a[:connection] do %><input type="hidden" name="connection" value="<%= h(a.connection) %>"><% end %>
    <%= for i <- a.inputs do %><div class="field"<%= if i.switch? and i.field.type == :toggle do %> id="<%= dom_id(i.id) %>"<% end %>>
    <%= if labelled?(i) do %><label for="<%= dom_id(i.id) %>"><%= h(i.field.label) %></label><% end %>
    <%= if i.field.type in [{:choices, :multi}, :albums] do %><label><%= h(i.field.label) %></label><% end %>
    <%= input(i) %>
    <%= if i.field.help do %><p class="help"><%= h(i.field.help) %></p><% end %>
    <%= if i.error do %><p class="error"><%= h(i.error) %></p><% end %>
    </div>
    <% end %>
    <%= if a.section == :photo_source and a.type == "uploads" do %><p class="note"><a href="/photos">Add or remove uploaded photos</a></p><% end %>
    <div class="buttons">
    <button type="submit" name="action" value="save">Save</button>
    <%= if a.section == :photo_source do %><button class="second" type="submit" name="action" value="test">Test</button><% end %>
    <a class="pill back" href="/">Back</a>
    </div>
    </form>
    """,
    [:csrf, :a]
  )

  EEx.function_from_string(
    :defp,
    :album_body,
    ~S"""
    <h1><%= h(a.title) %></h1>
    <%= case a.message do %><% {kind, text} -> %><p class="message <%= h(kind) %>"><%= h(text) %></p><% nil -> %><% end %>
    <form method="post" action="/settings/photo_source/album">
    <input type="hidden" name="_csrf_token" value="<%= h(csrf) %>">
    <input type="hidden" name="type" value="<%= h(a.type) %>">
    <%= if a.index != :new do %><input type="hidden" name="index" value="<%= h(a.index) %>"><input type="hidden" name="was" value="<%= h(a.was) %>"><% end %>
    <div class="field"><label for="album-name">Name</label>
    <input type="text" id="album-name" name="name" value="<%= h(a.name) %>" maxlength="<%= PictureRail.Setup.Field.album_name_max() %>" placeholder="Album <%= if a.index == :new, do: "name", else: a.index + 1 %>">
    <p class="help">What to call this album. Left empty, it gets a number.</p></div>
    <div class="field"><label for="album-link"><%= h(a.label) %></label>
    <input type="text" inputmode="url" id="album-link" name="link" value="<%= h(a.link) %>" required autocapitalize="none" autocorrect="off" spellcheck="false">
    <%= if a.help do %><p class="help"><%= h(a.help) %></p><% end %>
    <%= if a.error do %><p class="error"><%= h(a.error) %></p><% end %></div>
    <div class="buttons">
    <button type="submit" name="action" value="save"><%= if a.index == :new, do: "Add", else: "Save" %></button>
    <%= if a.index != :new do %><button class="second" type="submit" name="action" value="remove" formnovalidate>Remove</button><% end %>
    <a class="pill back" href="/settings/photo_source?type=<%= h(a.type) %>">Back</a>
    </div>
    </form>
    """,
    [:csrf, :a]
  )

  EEx.function_from_string(
    :defp,
    :photos_body,
    ~S"""
    <h1>Add photos</h1>
    <%= case a.message do %><% {kind, text} -> %><p class="message <%= h(kind) %>"><%= h(text) %></p><% nil -> %><% end %>
    <%= if not a.active? do %><p class="note lead">The frame shows these when Uploads is turned on. <a href="/settings/photo_source?type=uploads">Turn it on</a></p><% end %>
    <form id="upload" method="post" action="/photos" enctype="multipart/form-data" data-max-edge="<%= h(a.max_edge) %>">
    <input type="hidden" name="_csrf_token" value="<%= h(csrf) %>">
    <div class="field"><label for="files">Photos</label>
    <input type="file" id="files" name="photo" accept="image/*" multiple>
    <p class="help">Each photo is resized to fit the frame before it's sent. The frame keeps up to <%= h(a.max_photos) %>.</p></div>
    <p id="progress" class="message" role="status"></p>
    <noscript><p class="note">Adding photos needs JavaScript turned on for this page.</p></noscript>
    <div class="buttons"><button type="submit">Send</button><a class="pill back" href="/">Back</a></div>
    </form>
    <h1><%= h(count(length(a.photos))) %> on the frame</h1>
    <div class="grid">
    <%= for {photo, n} <- Enum.with_index(a.photos, 1) do %><form class="tile" method="post" action="/photos/<%= h(photo.id) %>/delete">
    <input type="hidden" name="_csrf_token" value="<%= h(csrf) %>">
    <img src="/photos/file/<%= h(photo.name) %>" width="<%= h(photo.width) %>" height="<%= h(photo.height) %>" loading="lazy" alt="Photo <%= n %>">
    <button class="second" type="submit" aria-label="Remove photo <%= n %>">Remove</button>
    </form>
    <% end %></div>
    <script src="/assets/upload.js"></script>
    """,
    [:csrf, :a]
  )

  EEx.function_from_string(
    :defp,
    :message_body,
    ~S"""
    <h1><%= h(title) %></h1>
    <p><%= h(text) %></p>
    <p><a class="pill" href="/">Back</a></p>
    """,
    [:title, :text]
  )
end
