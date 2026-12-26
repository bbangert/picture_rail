defmodule PictureRail.Lightroom.Source do
  @moduledoc """
  Adobe Lightroom shared albums as a photo source
  (`PictureRail.PhotoSource`): photos from albums, or from shares of picked
  photos, shared with "Anyone can view" and given by their links. A link is
  the long one (`https://lightroom.adobe.com/shares/...`) or the short one
  the Share button gives (`https://adobe.ly/...`). Each album has a name
  and can be turned off on its own; the photos come from those turned on.
  `PictureRail.Lightroom.Client` reads them and `PictureRail.Immich.Cache`
  keeps the photos, in a directory of its own.

  A short link is kept as it was typed, and where it points is asked of
  Adobe when the source needs it. So two links to the same album, a short
  one and a long one, are both taken: its photos are shown once.

  Photos are downloaded at the size that suits the frame's screen
  (`PictureRail.Lightroom.Client.rendition/1`).

  Extra Req options for the client can be set with `config :picture_rail,
  PictureRail.Lightroom.Source, req_options: [...]` (tests stub Adobe this
  way).
  """

  @behaviour PictureRail.PhotoSource

  alias PictureRail.Immich.Cache
  alias PictureRail.Lightroom.Client
  alias PictureRail.Settings
  alias PictureRail.Setup.Field

  defmodule Albums do
    @moduledoc """
    The albums to show, as the client connects with them: their links, and
    the size to download photos at. Whoever has a link can open its album,
    so they stay out of `inspect/1`.
    """
    @derive {Inspect, except: [:links]}
    @enforce_keys [:links, :size]
    defstruct [:links, :size]

    @type t :: %__MODULE__{links: [String.t()], size: String.t()}
  end

  @impl PictureRail.PhotoSource
  def type, do: "lightroom"

  @impl PictureRail.PhotoSource
  def label, do: "Lightroom"

  @impl PictureRail.PhotoSource
  def fields do
    [
      %Field{
        key: "albums",
        label: "Albums",
        item: "Album link",
        type: :albums,
        default: [],
        # a link opens its album for anyone
        private?: true,
        help:
          "https://lightroom.adobe.com/shares/... or https://adobe.ly/..., from an album " <>
            "shared with Anyone can view"
      }
    ]
  end

  @impl PictureRail.PhotoSource
  def validate(config) do
    albums = Field.albums(config["albums"])

    errors =
      for {%{"link" => link}, n} <- Enum.with_index(albums, 1),
          problem = link_problem(link, Enum.take(albums, n - 1)),
          do: "photo_sources.lightroom.albums.#{n} #{problem}"

    cond do
      albums == [] -> {:error, ["photo_sources.lightroom.albums is required"]}
      errors != [] -> {:error, errors}
      true -> {:ok, Map.put(config, "albums", albums)}
    end
  end

  # A link is in the list once: its switch is its own. A short link and a
  # long one to the same album can't be told to be the same here.
  defp link_problem(link, earlier) do
    case Client.identify(link) do
      nil ->
        "is not a Lightroom share link"

      what ->
        if Enum.any?(earlier, &(Client.identify(&1["link"]) == what)),
          do: "is already in the list"
    end
  end

  # The albums' links, each once.
  defp links(albums) do
    links = for %{"link" => link} <- albums, do: link

    cond do
      links == [] -> {:error, "No album link"}
      Enum.any?(links, &(Client.identify(&1) == nil)) -> {:error, "Not a Lightroom share link"}
      true -> {:ok, Enum.uniq_by(links, &Client.identify/1)}
    end
  end

  @impl PictureRail.PhotoSource
  def choices(key, _config), do: {:error, "no choices for #{key}"}

  @doc "Whether every album opens without signing in."
  @impl PictureRail.PhotoSource
  def check(config) do
    with {:ok, links} <- links(Field.albums(config["albums"])) do
      client = Client.connect(%Albums{links: links, size: size()})
      Enum.find_value(links, :ok, &problem(client, &1))
    end
  end

  defp problem(client, link) do
    case Client.album(client, link) do
      {:ok, _album} -> nil
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp describe(:offline), do: "Can't reach Adobe"
  defp describe(:not_found), do: "Album not found. Is it still shared?"
  defp describe({:http_error, status}), do: "Adobe answered #{status}"
  defp describe(_reason), do: "Unexpected answer from Adobe"

  # The size of photo that suits this frame's screen.
  defp size, do: Client.rendition(PictureRail.Hardware.impl().screen_size())

  @impl PictureRail.PhotoSource
  def cached?, do: true

  @impl PictureRail.PhotoSource
  defdelegate release(server, showing), to: Cache

  @impl PictureRail.PhotoSource
  defdelegate limit(server, bytes), to: Cache, as: :set_max_bytes

  @impl PictureRail.PhotoSource
  def discard, do: Cache.discard(PictureRail.Paths.photo_cache_dir(type()))

  @impl PictureRail.PhotoSource
  def child_spec(opts) do
    opts
    |> Keyword.fetch!(:name)
    |> Cache.supervised(
      api: Client,
      label: label(),
      type: type(),
      dir: PictureRail.Paths.photo_cache_dir(type()),
      max_bytes: Cache.max_bytes(Keyword.get(opts, :share, 1.0)),
      limit: opts[:limit],
      config: &lightroom/1,
      # running without anything to connect with: every album is off
      unset_status: :albums_off,
      # the client lists only the albums it was given
      select: fn albums, _config -> albums end
    )
  end

  @impl PictureRail.PhotoSource
  defdelegate next(server, screen, showing), to: Cache, as: :next_photo

  @impl PictureRail.PhotoSource
  defdelegate stats(server), to: Cache

  @impl PictureRail.PhotoSource
  def status_message(:no_albums), do: "The Lightroom album link doesn't open"
  def status_message(:albums_off), do: "Every Lightroom album is off"
  def status_message(_status), do: nil

  @doc """
  What the client connects with, from the settings: the links of the
  albums that are turned on, and the size of photo for this frame's
  screen. `nil` when Lightroom isn't set up, or is turned off, or every
  album is.
  """
  @spec lightroom(Settings.t()) :: Albums.t() | nil
  def lightroom(%Settings{} = settings) do
    with %Settings.PhotoSource{config: config} <- Settings.enabled(settings, __MODULE__),
         {:ok, links} <- links(Enum.filter(Field.albums(config["albums"]), & &1["enabled"])) do
      %Albums{links: links, size: size()}
    else
      _ -> nil
    end
  end
end
