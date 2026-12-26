defmodule PictureRail.ICloud.Source do
  @moduledoc """
  iCloud shared albums as a photo source (`PictureRail.PhotoSource`):
  photos from albums shared with "Anyone with the Link", given by their
  links. Each album has a name and can be turned off on its own; the
  photos come from those turned on. `PictureRail.ICloud.Client` reads them
  and `PictureRail.Immich.Cache` keeps the photos, in a directory of its
  own.

  An older settings file has the links alone (`"links"`): each is read as
  an album, "Album 1", "Album 2" and so on, turned on.

  Extra Req options for the client can be set with `config :picture_rail,
  PictureRail.ICloud.Source, req_options: [...]` (tests stub iCloud this
  way).
  """

  @behaviour PictureRail.PhotoSource

  alias PictureRail.ICloud.Client
  alias PictureRail.Immich.Cache
  alias PictureRail.Settings
  alias PictureRail.Setup.Field

  defmodule Albums do
    @moduledoc """
    The albums to show, as the client connects with them. Whoever has an id
    can open its album, so they stay out of `inspect/1`.
    """
    @derive {Inspect, except: [:ids]}
    @enforce_keys [:ids]
    defstruct [:ids]

    @type t :: %__MODULE__{ids: [String.t()]}
  end

  @link ~r{\Ahttps://photos\.icloud\.com/shared/album/([A-Za-z0-9_-]+)/?(?:[?#]\S*)?\z}

  @impl PictureRail.PhotoSource
  def type, do: "icloud"

  @impl PictureRail.PhotoSource
  def label, do: "iCloud"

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
          "https://photos.icloud.com/shared/album/..., from an album shared with " <>
            "Anyone with the Link"
      },
      %Field{
        key: "links",
        label: "Album links",
        type: :links,
        ui?: false,
        superseded_by: "albums",
        private?: true
      }
    ]
  end

  @impl PictureRail.PhotoSource
  def validate(config) do
    albums = albums(config)

    errors =
      for {%{"link" => link}, n} <- Enum.with_index(albums, 1),
          problem = link_problem(link, Enum.take(albums, n - 1)),
          do: "photo_sources.icloud.albums.#{n} #{problem}"

    cond do
      albums == [] -> {:error, ["photo_sources.icloud.albums is required"]}
      errors != [] -> {:error, errors}
      true -> {:ok, config |> Map.delete("links") |> Map.put("albums", albums)}
    end
  end

  # An album is in the list once: its switch is its own.
  defp link_problem(link, earlier) do
    case Regex.run(@link, link) do
      [_, id] ->
        if Enum.any?(earlier, &(album_id(&1["link"]) == id)),
          do: "is already in the list"

      nil ->
        "is not an iCloud shared album link"
    end
  end

  # The albums, with those an older file gives by their links alone.
  defp albums(config) do
    albums = Field.albums(config["albums"])
    known = MapSet.new(albums, &album_id(&1["link"]))

    older =
      for link <- Enum.uniq_by(Field.links(config["links"]), &album_id/1),
          not MapSet.member?(known, album_id(link)),
          do: %{"link" => link}

    Field.albums(albums ++ older)
  end

  # What tells an album from another: its id, or the link itself when
  # it isn't one of an album.
  defp album_id(link) do
    case Regex.run(@link, link) do
      [_, id] -> id
      nil -> link
    end
  end

  # The albums' ids, from their links.
  defp ids(albums) do
    ids = for %{"link" => link} <- albums, [_, id] <- [Regex.run(@link, link)], do: id

    cond do
      albums == [] -> {:error, "No album link"}
      length(ids) < length(albums) -> {:error, "Not an iCloud shared album link"}
      true -> {:ok, Enum.uniq(ids)}
    end
  end

  @impl PictureRail.PhotoSource
  def choices(key, _config), do: {:error, "no choices for #{key}"}

  @doc "Whether every album opens without signing in."
  @impl PictureRail.PhotoSource
  def check(config) do
    with {:ok, ids} <- ids(albums(config)) do
      client = Client.connect(%Albums{ids: ids})
      Enum.find_value(ids, :ok, &problem(client, &1))
    end
  end

  defp problem(client, id) do
    case Client.album(client, id) do
      {:ok, _album} -> nil
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp describe(:offline), do: "Can't reach iCloud"
  defp describe(:not_found), do: "Album not found. Is it still shared?"
  defp describe(:not_public), do: "The album isn't shared with Anyone with the Link"
  defp describe({:http_error, status}), do: "iCloud answered #{status}"
  defp describe(_reason), do: "Unexpected answer from iCloud"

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
      config: &icloud/1,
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
  def status_message(:no_albums), do: "The iCloud album link doesn't open"
  def status_message(:albums_off), do: "Every iCloud album is off"
  def status_message(_status), do: nil

  @doc """
  What the client connects with, from the settings: the albums that are
  turned on. `nil` when iCloud isn't set up, or is turned off, or every
  album is.
  """
  @spec icloud(Settings.t()) :: Albums.t() | nil
  def icloud(%Settings{} = settings) do
    with %Settings.PhotoSource{config: config} <- Settings.enabled(settings, __MODULE__),
         {:ok, ids} <- ids(Enum.filter(albums(config), & &1["enabled"])) do
      %Albums{ids: ids}
    else
      _ -> nil
    end
  end
end
