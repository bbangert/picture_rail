defmodule PictureRail.ICloud.Source do
  @moduledoc """
  iCloud shared albums as a photo source (`PictureRail.PhotoSource`):
  photos from albums shared with "Anyone with the Link", given by their
  links. `PictureRail.ICloud.Client` reads them and
  `PictureRail.Immich.Cache` keeps the photos, in a directory of its own.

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
        key: "links",
        label: "Album links",
        item: "Album link",
        type: :links,
        required?: true,
        # a link opens its album for anyone
        private?: true,
        help:
          "https://photos.icloud.com/shared/album/..., from an album shared with " <>
            "Anyone with the Link"
      }
    ]
  end

  @impl PictureRail.PhotoSource
  def validate(%{"links" => links} = config) do
    errors =
      for {link, n} <- Enum.with_index(Field.links(links), 1),
          not Regex.match?(@link, link),
          do: "photo_sources.icloud.links.#{n} is not an iCloud shared album link"

    if errors == [], do: {:ok, config}, else: {:error, errors}
  end

  # The albums' ids, from their links.
  defp ids(links) do
    links = Field.links(links)
    ids = for link <- links, [_, id] <- [Regex.run(@link, link)], do: id

    cond do
      links == [] -> {:error, "No album link"}
      length(ids) < length(links) -> {:error, "Not an iCloud shared album link"}
      true -> {:ok, Enum.uniq(ids)}
    end
  end

  @impl PictureRail.PhotoSource
  def choices(key, _config), do: {:error, "no choices for #{key}"}

  @doc "Whether every album opens without signing in."
  @impl PictureRail.PhotoSource
  def check(config) do
    with {:ok, ids} <- ids(config["links"]) do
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
  def child_spec(opts) do
    opts
    |> Keyword.fetch!(:name)
    |> Cache.supervised(
      api: Client,
      label: label(),
      type: type(),
      dir: PictureRail.Paths.photo_cache_dir(type()),
      max_bytes: Cache.max_bytes(Keyword.get(opts, :share, 1.0)),
      config: &icloud/1,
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
  def status_message(_status), do: nil

  @doc """
  What the client connects with, from the settings; `nil` when iCloud
  isn't set up, or is turned off.
  """
  @spec icloud(Settings.t()) :: Albums.t() | nil
  def icloud(%Settings{} = settings) do
    with %Settings.PhotoSource{config: config} <- Settings.enabled(settings, __MODULE__),
         {:ok, ids} <- ids(config["links"]) do
      %Albums{ids: ids}
    else
      _ -> nil
    end
  end
end
