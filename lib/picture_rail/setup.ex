defmodule PictureRail.Setup do
  @moduledoc """
  The sections of the Setup page and the drafts they're edited in, as pure
  functions over `PictureRail.Setup.Field` declarations (the frame's
  `:setup` controller and the web page share them).

  A section shows fields of one or more sections of the settings file:

    * `:wifi` - not in the settings file: the network to join
      (`PictureRail.Network`), with a `"mode"` of `:list` (picking from the
      scan), `:picked` (a listed network: its password) or `:other` (a
      hidden one: name, security, password)
    * `:photo_source` - one photo source at a time, the one of the
      draft's type (`type_id/0`): whether it's turned on, and its own
      fields. They go by the name `"photo_source"` whichever source it is
    * `:home_assistant` - `"home_assistant"`
    * `:display` - "Slideshow & panel": `"slideshow"`, `"cache"`,
      `"panel"` and `"live_photo"`, after `"screen"` on devices with a
      backlight (`PictureRail.Hardware.backlight/0`; "Dim with the room"
      only with a light sensor too)

  A field is addressed by its id, `{file_section, key}`. One album of an
  `:albums` field is `{file_section, key, index}` (from 0), and a part of
  it (`"name"`, `"link"` or `"enabled"`) `{file_section, key, index,
  part}`, which is a field of its own (`field/3`). A draft maps field ids
  to values (`get/2` and `put/3` take any of these ids). Stored secrets are never in a draft: a secret the user types is
  held as a `PictureRail.Setup.Secret`, and one left alone is left out of
  the saved values, so the stored one is kept.
  """

  alias PictureRail.DisplayHours
  alias PictureRail.Hardware
  alias PictureRail.PhotoSource
  alias PictureRail.Settings.Sections
  alias PictureRail.Setup.{Field, Secret}

  @type section :: :wifi | :photo_source | :home_assistant | :display
  @type id :: {String.t(), String.t()}
  @type item_id ::
          {String.t(), String.t(), non_neg_integer()}
          | {String.t(), String.t(), non_neg_integer(), String.t()}
  @type draft :: %{id() => term()}

  @display ~w(slideshow cache panel live_photo)

  @doc "The sections, in the order the Setup page lists them."
  @spec sections() :: [section()]
  def sections, do: [:wifi, :photo_source, :home_assistant, :display]

  @doc "A section's title."
  @spec label(section()) :: String.t()
  def label(:wifi), do: "Wi-Fi"
  def label(:photo_source), do: "Photos"
  def label(:home_assistant), do: "Home Assistant"
  def label(:display), do: "Slideshow & panel"

  @doc "The id, in a draft, of the type of the photo source it is about."
  @spec type_id() :: id()
  def type_id, do: {"photo_source", "type"}

  @doc """
  The fields a section shows (`ui?` ones only), with the file section each
  belongs to. For `:photo_source`, those of the draft's source type.
  """
  @spec fields(section(), draft()) :: [{String.t(), Field.t()}]
  def fields(:wifi, draft) do
    ssid = %Field{key: "ssid", label: "Network name", type: :text, required?: true, max: 32}

    secured = %Field{key: "secured", label: "Password protected", type: :toggle, default: true}

    password = %Field{
      key: "password",
      label: "Password",
      type: :secret,
      max: 63,
      help: "WPA2: 8 to 63 characters"
    }

    fields =
      case draft[wifi_id("mode")] do
        :other -> [ssid, secured] ++ if(draft[wifi_id("secured")], do: [password], else: [])
        :picked -> if draft[wifi_id("secured")], do: [password], else: []
        _list -> []
      end

    for f <- fields, do: {"wifi", f}
  end

  def fields(:photo_source, draft) do
    case source(draft) do
      nil -> []
      module -> for %Field{ui?: true} = f <- PhotoSource.fields(module), do: {"photo_source", f}
    end
  end

  def fields(:home_assistant, _draft),
    do: for(%Field{ui?: true} = f <- Sections.fields("home_assistant"), do: {"home_assistant", f})

  def fields(:display, _draft) do
    for name <- display(), %Field{ui?: true} = f <- Sections.fields(name), shown?(name, f) do
      {name, f}
    end
  end

  # Without a light sensor there's nothing to follow.
  defp shown?("screen", %Field{key: "auto_brightness"}),
    do: match?(%{light: %{}}, Hardware.backlight())

  defp shown?(_name, _field), do: true

  @doc "The file sections a section saves."
  @spec file_sections(section()) :: [String.t()]
  def file_sections(:wifi), do: []
  def file_sections(:photo_source), do: ["photo_source"]
  def file_sections(:home_assistant), do: ["home_assistant"]
  def file_sections(:display), do: display()

  defp display, do: if(Hardware.backlight(), do: ["screen" | @display], else: @display)

  @doc ~s{The id of a Wi-Fi draft value: `"mode"`, `"ssid"`, ...}
  @spec wifi_id(String.t()) :: id()
  def wifi_id(key), do: {"wifi", key}

  @doc """
  A Wi-Fi draft for joining a listed network (`PictureRail.Network.networks/1`)
  or, with `nil`, one typed in by hand.
  """
  @spec wifi_draft(map() | nil) :: draft()
  def wifi_draft(%{ssid: ssid, security: security}) do
    %{
      wifi_id("mode") => :picked,
      wifi_id("ssid") => ssid,
      wifi_id("secured") => security != :open,
      wifi_id("hidden") => false
    }
  end

  def wifi_draft(nil) do
    %{
      wifi_id("mode") => :other,
      wifi_id("ssid") => "",
      wifi_id("secured") => true,
      wifi_id("hidden") => true
    }
  end

  @doc """
  What to join from a Wi-Fi draft: `{:ok, {ssid, password | nil, hidden?}}`,
  or errors by field id.
  """
  @spec wifi_join(draft()) :: {:ok, {String.t(), String.t() | nil, boolean()}} | {:error, map()}
  def wifi_join(draft) do
    # verbatim: spaces at either end are part of a network's name
    ssid = draft[wifi_id("ssid")] || ""

    password =
      case draft[wifi_id("password")] do
        %Secret{value: value} -> value
        _ -> ""
      end

    secured? = draft[wifi_id("secured")] == true

    errors =
      %{}
      |> then(
        &if(String.trim(ssid) == "", do: Map.put(&1, wifi_id("ssid"), "is required"), else: &1)
      )
      |> then(
        &if(secured? and password == "",
          do: Map.put(&1, wifi_id("password"), "is required"),
          else: &1
        )
      )

    if errors == %{},
      do: {:ok, {ssid, if(secured?, do: password), draft[wifi_id("hidden")] == true}},
      else: {:error, errors}
  end

  @doc "The photo source module a draft is for (`nil` if its type is unknown)."
  @spec source(draft()) :: module() | nil
  def source(draft) do
    case PhotoSource.module_for(Map.get(draft, type_id(), "")) do
      {:ok, module} -> module
      :error -> nil
    end
  end

  @doc """
  A fresh draft of a section from the settings the UI holds
  (`PictureRail.Settings.public/1`): what's saved, or the defaults. For
  `:photo_source` it's about the first source that is turned on, or set up,
  or the first there is.
  """
  @spec draft(section(), map()) :: draft()
  def draft(:wifi, _public), do: %{wifi_id("mode") => :list}

  def draft(:photo_source, public) do
    types = PhotoSource.types()
    stored = public.photo_sources

    type =
      Enum.find(types, &(stored[&1]["enabled"] == true)) ||
        Enum.find(types, &is_map_key(stored, &1)) || hd(types)

    draft(:photo_source, public, type)
  end

  def draft(section, public) do
    section
    |> fields(%{})
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.reduce(%{}, fn {name, fields}, draft ->
      Map.merge(draft, values_of(fields, stored(public, name)))
    end)
  end

  @doc """
  A fresh draft of the photo source of a `type`. One that isn't set up
  starts turned on if it has settings to fill in (saving them is what
  turns it on), and turned off if it has none.
  """
  @spec draft(:photo_source, map(), String.t()) :: draft()
  def draft(:photo_source, public, type) do
    with_type = %{type_id() => type}
    stored = public.photo_sources[type]
    draft = Map.merge(with_type, values_of(fields(:photo_source, with_type), stored || %{}))

    case {stored, source(with_type)} do
      {nil, module} when module != nil ->
        Map.put(draft, {"photo_source", "enabled"}, module.fields() != [])

      _ ->
        draft
    end
  end

  defp stored(public, name) do
    case Map.get(public, String.to_existing_atom(name)) do
      nil -> %{}
      map -> Map.new(map, fn {key, value} -> {to_string(key), value} end)
    end
  end

  defp values_of(fields, stored) do
    for {name, %Field{} = f} <- fields, f.type != :secret, into: %{} do
      value = Map.get(stored, f.key, f.default)
      {{name, f.key}, if(f.type == :albums, do: Field.albums(value), else: value)}
    end
  end

  @doc "A field's value in a draft, or one album of an `:albums` field, or a part of one."
  @spec get(draft(), id() | item_id()) :: term()
  def get(draft, {name, key, index, part}), do: get(draft, {name, key, index})[part]
  def get(draft, {name, key, index}), do: Enum.at(draft[{name, key}] || [], index)
  def get(draft, id), do: draft[id]

  @doc "Set a field's value in a draft, or one album of an `:albums` field, or a part of one."
  @spec put(draft(), id() | item_id(), term()) :: draft()
  def put(draft, {name, key, index, part}, value) do
    case get(draft, {name, key, index}) do
      %{} = album -> put(draft, {name, key, index}, Map.put(album, part, value))
      nil -> draft
    end
  end

  def put(draft, {name, key, index}, value),
    do: Map.update(draft, {name, key}, [], &List.replace_at(&1, index, value))

  def put(draft, id, value), do: Map.put(draft, id, value)

  @doc "The id of the field an id belongs to."
  @spec field_id(id() | item_id()) :: id()
  def field_id({name, key, _index, _part}), do: {name, key}
  def field_id({name, key, _index}), do: {name, key}
  def field_id(id), do: id

  @doc "The id of the album an id belongs to, if it's one's or a part of one's."
  @spec album_id(id() | item_id()) :: item_id() | nil
  def album_id({name, key, index, _part}), do: {name, key, index}
  def album_id({_name, _key, _index} = id), do: id
  def album_id(_id), do: nil

  @doc "An album as an `:albums` field takes a new one: no name or link yet, turned on."
  @spec new_album() :: map()
  def new_album, do: %{"name" => "", "link" => "", "enabled" => true}

  @doc """
  Whether a secret field has a stored value, from the public settings
  (`"<key>_set?"`): for a photo source, those of the draft's type.
  """
  @spec secret_set?(id(), draft(), map()) :: boolean()
  def secret_set?({"photo_source", key}, draft, public) do
    stored = public.photo_sources[draft[type_id()]] || %{}
    stored[key <> "_set?"] == true
  end

  def secret_set?({"wifi", _key}, _draft, _public), do: false

  def secret_set?({name, key}, _draft, public),
    do: stored(public, name)[key <> "_set?"] == true

  @doc """
  The draft as `PictureRail.Settings.Watcher.update/2` takes it: values by
  file section, typed secrets unwrapped, untouched (or emptied) ones left
  out so the stored value is kept.

  With `original`, the draft it was edited from: a hidden older field
  (`superseded_by`) is removed when the field superseding it was changed,
  and only then (a list that couldn't load leaves both as they were).
  """
  @spec values(section(), draft(), draft() | nil) :: %{String.t() => map()}
  def values(section, draft, original \\ nil) do
    base =
      for name <- file_sections(section), into: %{}, do: {name, %{}}

    base =
      if section == :photo_source,
        do: Map.put(base, "photo_source", %{"type" => draft[type_id()]}),
        else: base

    values =
      Enum.reduce(fields(section, draft), base, fn {name, field}, acc ->
        case {field.type, Map.get(draft, {name, field.key})} do
          {:secret, %Secret{value: value}} when value != "" ->
            put_in(acc, [name, field.key], value)

          {:secret, _} ->
            acc

          {_type, value} ->
            put_in(acc, [name, field.key], value)
        end
      end)

    if original, do: drop_superseded(values, section, draft, original), else: values
  end

  # A hidden older field the save replaces is removed (`nil`).
  defp drop_superseded(values, section, draft, original) do
    for {name, %Field{superseded_by: newer} = f} <- all_fields(section, draft),
        newer != nil,
        Map.has_key?(values[name] || %{}, newer),
        draft[{name, newer}] != original[{name, newer}],
        reduce: values,
        do: (acc -> put_in(acc, [name, f.key], nil))
  end

  defp all_fields(:photo_source, draft) do
    case source(draft) do
      nil -> []
      module -> for f <- PhotoSource.fields(module), do: {"photo_source", f}
    end
  end

  defp all_fields(_section, _draft), do: []

  @doc """
  The photo source settings to try a draft with (Test, loading choices):
  the draft over the stored ones of its type
  (`PictureRail.Settings.values/2`, with credentials), so a secret that
  wasn't retyped is the stored one. A stored secret isn't sent to another
  server (`PictureRail.Setup.Field.same_server?/3`): that needs it typed
  again.
  """
  @spec source_config(draft(), map() | nil) :: {:ok, map()} | {:error, String.t()}
  def source_config(draft, stored) do
    stored = stored || %{}
    typed = values(:photo_source, draft)["photo_source"]
    config = Map.merge(stored, typed)
    fields = Enum.map(fields(:photo_source, draft), &elem(&1, 1))

    kept =
      for %Field{type: :secret} = f <- fields,
          Map.has_key?(stored, f.key),
          not Map.has_key?(typed, f.key),
          do: f

    case kept do
      [f | _] -> if Field.same_server?(fields, stored, config), do: {:ok, config}, else: retype(f)
      [] -> {:ok, config}
    end
  end

  defp retype(%Field{label: label}), do: {:error, "#{label} #{Field.retype()}"}

  @doc """
  Step an `:integer` or `:seconds` value by one `step` up (`1`) or down
  (`-1`), or a `:time` by `step` minutes, round the clock.
  """
  @spec step(Field.t(), integer() | String.t() | nil, 1 | -1) :: integer() | String.t()
  def step(%Field{type: :time} = field, value, direction) do
    minutes =
      case DisplayHours.minutes(value || field.default) do
        {:ok, minutes} -> minutes
        :error -> 0
      end

    step = field.step || 1
    # from a time between steps, to the next one
    stepped =
      if direction == 1, do: div(minutes, step) + 1, else: div(minutes + step - 1, step) - 1

    DisplayHours.time(stepped * step)
  end

  def step(%Field{} = field, value, direction) do
    step = field.step || 1
    value = (value || field.default || 0) + direction * step
    value = if field.min, do: Kernel.max(value, field.min), else: value
    if field.max, do: Kernel.min(value, field.max), else: value
  end

  @doc "Add `choice` to a multi-choice value, or take it out."
  @spec toggle_choice([String.t()] | nil, String.t()) :: [String.t()]
  def toggle_choice(list, choice) do
    list = list || []
    if choice in list, do: List.delete(list, choice), else: list ++ [choice]
  end

  @doc """
  Validation messages (`"slideshow.fade_ms must be ..."`) sorted onto the
  fields of a section by their `file_section.key` prefix; the rest are
  returned for the section as a whole. One about a single album has its
  number in the prefix, from 1 (`"photo_sources.icloud.albums.2 is not
  ..."`: a photo source's are under its type).
  """
  @spec field_errors(section(), draft(), [String.t()]) ::
          {%{(id() | item_id()) => String.t()}, [String.t()]}
  def field_errors(section, draft, messages) do
    ids = Enum.flat_map(fields(section, draft), &ids(&1, draft))
    type = draft[type_id()]

    Enum.reduce(messages, {%{}, []}, fn message, {by_field, rest} ->
      case on_field(ids, type, message) do
        {id, detail} -> {Map.put_new(by_field, id, detail), rest}
        nil -> {by_field, rest ++ [message]}
      end
    end)
  end

  defp ids({name, %Field{type: :albums, key: key}}, draft) do
    items =
      for {_album, index} <- Enum.with_index(draft[{name, key}] || []), do: {name, key, index}

    [{name, key} | items]
  end

  defp ids({name, %Field{key: key}}, _draft), do: [{name, key}]

  defp prefix({name, key}, type), do: "#{file_name(name, type)}.#{key} "
  defp prefix({name, key, index}, type), do: "#{file_name(name, type)}.#{key}.#{index + 1} "

  defp file_name("photo_source", type), do: "photo_sources.#{type}"
  defp file_name(name, _type), do: name

  defp on_field(ids, type, message) do
    Enum.find_value(ids, fn id ->
      prefix = prefix(id, type)

      if String.starts_with?(message, prefix),
        do: {id, String.replace_prefix(message, prefix, "")}
    end)
  end

  @doc """
  The field a section shows under an id. For an album of an `:albums`
  field that's the field itself, and each part of it is a field of its
  own: its name a `:text`, its link a `:url`, and whether it's on a
  `:toggle`.
  """
  @spec field(section(), draft(), id() | item_id()) :: Field.t() | nil
  def field(section, draft, {name, key, index, part}) do
    case field(section, draft, {name, key, index}) do
      %Field{} = f -> part_field(f, part)
      nil -> nil
    end
  end

  def field(section, draft, {name, key, index}) do
    with %Field{type: :albums} = f <- field(section, draft, {name, key}),
         true <- index in 0..(length(draft[{name, key}] || []) - 1)//1 do
      f
    else
      _ -> nil
    end
  end

  def field(section, draft, {name, key}) do
    Enum.find_value(fields(section, draft), fn
      {^name, %Field{key: ^key} = f} -> f
      _ -> nil
    end)
  end

  defp part_field(_f, "name"),
    do: %Field{
      key: "name",
      label: "Name",
      type: :text,
      max: Field.album_name_max(),
      help: "What to call this album"
    }

  defp part_field(f, "link"),
    do: %Field{key: "link", label: f.item || f.label, type: :url, help: f.help}

  defp part_field(_f, "enabled"), do: %Field{key: "enabled", label: "Show", type: :toggle}
  defp part_field(_f, _part), do: nil
end
