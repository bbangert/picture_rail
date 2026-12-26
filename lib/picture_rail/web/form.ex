defmodule PictureRail.Web.Form do
  @moduledoc """
  The settings web page's forms, as pure functions over the Setup page's
  sections and drafts (`PictureRail.Setup`): which sections the page has,
  a draft from a posted form, and what each input shows.

  Inputs are named `f[<file section>][<key>]`. Every input the page draws
  also posts its id in `shown[]` (`"<file section>/<key>"`): only those
  are taken from the form, the rest keep what's saved. So an unticked
  checkbox (which posts nothing) reads as off, while an album list that
  couldn't be loaded, and so wasn't drawn, leaves the saved albums alone.

  A list of albums posts each one's switch, with its link along to tell
  which album it is (`f[<file section>][<key>][<index>][link]`,
  `[enabled]`): only the switches of the saved albums are taken from the
  form, so a page drawn before an album was added, changed or removed
  elsewhere leaves that as it is. An album is added, changed and removed
  on a page of its own, which saves just that (`put_album/4`,
  `delete_album/3`).

  A secret is never put back into a page: its input is always empty, and
  left empty it keeps the saved one.
  """

  alias PictureRail.{PhotoSource, Setup}
  alias PictureRail.Setup.{Field, Secret}

  @sections %{
    "photo_source" => :photo_source,
    "home_assistant" => :home_assistant,
    "display" => :display
  }

  @doc "The sections the web page edits (Wi-Fi is set on the frame only)."
  @spec sections() :: [Setup.section()]
  def sections, do: [:photo_source, :home_assistant, :display]

  @doc "A section from its path segment (`\"photo_source\"`), or `:error`."
  @spec section(String.t()) :: {:ok, Setup.section()} | :error
  def section(slug), do: Map.fetch(@sections, slug)

  @doc "A section's path segment."
  @spec slug(Setup.section()) :: String.t()
  def slug(section), do: Atom.to_string(section)

  @doc "An input's id in `shown[]`."
  @spec shown_id(Setup.id()) :: String.t()
  def shown_id({name, key}), do: "#{name}/#{key}"

  @doc """
  The draft a posted form makes: what's saved (`public`, from
  `PictureRail.Settings.public/1`), with the shown inputs' values over it.
  For the photo sources it's about the one the form names (`type`).
  """
  @spec draft(Setup.section(), map(), map()) :: Setup.draft()
  def draft(section, params, public) do
    base = base_draft(section, params, public)
    form = map_param(params, "f")
    shown = params |> Map.get("shown") |> List.wrap() |> MapSet.new()

    for {name, %Field{} = f} <- Setup.fields(section, base),
        MapSet.member?(shown, shown_id({name, f.key})),
        reduce: base do
      draft ->
        id = {name, f.key}
        raw = map_param(form, name)[f.key]
        value = if f.type == :albums, do: switched(base[id] || [], raw), else: value(f, raw)
        Map.put(draft, id, value)
    end
  end

  # The saved albums, each turned on or off as the form has the album of
  # its link (one the form doesn't have stays as it is).
  defp switched(albums, %{} = raw) do
    posted =
      for {_index, %{"link" => link} = album} <- raw, is_binary(link), into: %{} do
        {String.trim(link), album["enabled"] == "true"}
      end

    for album <- albums,
        do: Map.put(album, "enabled", Map.get(posted, album["link"], album["enabled"]))
  end

  defp switched(albums, _raw), do: albums

  @doc """
  The id of the `:albums` field of the photo source a draft is about, with
  the field, or `nil` when it has none.
  """
  @spec albums_field(Setup.draft()) :: {Setup.id(), Field.t()} | nil
  def albums_field(draft) do
    Enum.find_value(Setup.fields(:photo_source, draft), fn
      {name, %Field{type: :albums} = f} -> {{name, f.key}, f}
      _ -> nil
    end)
  end

  @doc """
  The album a request means by its `index` (a string, from 0) in a draft's
  albums: `{:ok, index, album}`, `{:ok, :new, album}` for none given (an
  album to add), or `:error` for one that isn't there.
  """
  @spec album(Setup.draft(), Setup.id(), term()) ::
          {:ok, non_neg_integer() | :new, map()} | :error
  def album(_draft, _id, index) when index in [nil, ""], do: {:ok, :new, Setup.new_album()}

  def album(draft, id, index) when is_binary(index) do
    with {index, ""} when index >= 0 <- Integer.parse(index),
         %{} = album <- Enum.at(draft[id] || [], index) do
      {:ok, index, album}
    else
      _ -> :error
    end
  end

  def album(_draft, _id, _index), do: :error

  @doc """
  A draft with an album put at `index` of its albums (`:new`: added at the
  end) from the posted `name` and `link`. Its switch stays as it was.
  """
  @spec put_album(Setup.draft(), Setup.id(), non_neg_integer() | :new, map()) :: Setup.draft()
  def put_album(draft, id, index, params) do
    albums = draft[id] || []
    old = if index == :new, do: Setup.new_album(), else: Enum.at(albums, index)
    album = %{old | "name" => trim(params["name"]), "link" => trim(params["link"])}

    albums =
      if index == :new, do: albums ++ [album], else: List.replace_at(albums, index, album)

    Map.put(draft, id, Field.albums(albums))
  end

  @doc "A draft without the album at `index` of its albums."
  @spec delete_album(Setup.draft(), Setup.id(), non_neg_integer()) :: Setup.draft()
  def delete_album(draft, id, index),
    do: Map.put(draft, id, List.delete_at(draft[id] || [], index))

  defp base_draft(:photo_source, params, public), do: source_draft(public, params["type"])

  defp base_draft(section, _params, public), do: Setup.draft(section, public)

  @doc """
  A fresh draft of the photo source of a `type` (a request's `type`): the
  one `PictureRail.Setup.draft/2` picks when it isn't one the frame knows.
  """
  @spec source_draft(map(), term()) :: Setup.draft()
  def source_draft(public, type) do
    if is_binary(type) and type in PhotoSource.types(),
      do: Setup.draft(:photo_source, public, type),
      else: Setup.draft(:photo_source, public)
  end

  defp map_param(params, key) do
    case Map.get(params, key) do
      %{} = map -> map
      _ -> %{}
    end
  end

  # A posted value as the draft holds it. What doesn't parse is kept as
  # text, for validation to reject with its message.
  defp value(%Field{type: :toggle}, raw), do: raw == "true"

  defp value(%Field{type: {:choices, _}}, raw) when is_list(raw),
    do: Enum.filter(raw, &is_binary/1)

  defp value(%Field{type: {:choices, _}}, _raw), do: []

  defp value(%Field{type: :secret}, raw) do
    case trim(raw) do
      "" -> nil
      value -> %Secret{value: value}
    end
  end

  defp value(%Field{type: :integer}, raw) do
    case trim(raw) do
      "" -> nil
      text -> parse(Integer.parse(text), text, & &1)
    end
  end

  defp value(%Field{type: :seconds}, raw) do
    case trim(raw) do
      "" -> nil
      text -> milliseconds(Float.parse(text), text)
    end
  end

  defp value(%Field{}, raw) do
    case trim(raw) do
      "" -> nil
      text -> text
    end
  end

  # More seconds than a number holds as milliseconds stay as typed, for
  # the field's check to refuse.
  @most_seconds 1.0e9
  defp milliseconds({seconds, ""}, _text) when abs(seconds) <= @most_seconds,
    do: round(seconds * 1000)

  defp milliseconds(_result, text), do: text

  defp parse({number, ""}, _text, fun), do: fun.(number)
  defp parse(_result, text, _fun), do: text

  defp trim(raw) when is_binary(raw), do: String.trim(raw)
  defp trim(_raw), do: ""

  @doc """
  The inputs of a section, for the page to draw: `%{id:, field:, value:,
  set?:, error:, errors:, choices:, type:}`. `value` is what the input shows (`nil` for a
  secret, seconds as a number for `:seconds`), `set?` whether a secret is
  saved, `errors` those of single albums by index, `type` the photo source the draft is about, `choices` `{:ok, [{value, label}]}` or `{:error, text}` for a
  multiple choice (from `choices`, by id).
  """
  @spec inputs(Setup.section(), Setup.draft(), map(), map(), map()) :: [map()]
  def inputs(section, draft, public, errors, choices) do
    for {name, %Field{} = f} <- Setup.fields(section, draft) do
      id = {name, f.key}

      %{
        id: id,
        field: f,
        value: shown_value(f, Map.get(draft, id)),
        set?: f.type == :secret and Setup.secret_set?(id, draft, public),
        error: Map.get(errors, id),
        errors:
          for({{^name, key, index}, text} <- errors, key == f.key, into: %{}, do: {index, text}),
        choices: Map.get(choices, id, {:error, "Not loaded"}),
        type: draft[Setup.type_id()]
      }
    end
  end

  defp shown_value(%Field{type: :secret}, _value), do: nil
  defp shown_value(%Field{type: :seconds}, ms) when is_integer(ms), do: seconds(ms)
  defp shown_value(%Field{type: {:choices, _}}, value), do: List.wrap(value)
  defp shown_value(%Field{type: :albums}, value), do: value || []
  defp shown_value(%Field{}, value), do: value

  @doc ~s{Milliseconds as the seconds a number input shows: `"6"`, `"1.5"`.}
  @spec seconds(integer()) :: String.t()
  def seconds(ms) when rem(ms, 1000) == 0, do: Integer.to_string(div(ms, 1000))
  def seconds(ms), do: :erlang.float_to_binary(ms / 1000, [:compact, decimals: 3])

  @doc "Whether the draft holds a secret that was typed (and won't be shown back)."
  @spec typed_secret?(Setup.draft()) :: boolean()
  def typed_secret?(draft), do: Enum.any?(draft, fn {_id, value} -> is_struct(value, Secret) end)
end
