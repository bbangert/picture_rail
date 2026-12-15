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
        type: :text,
        required?: true,
        max: 2048,
        help:
          "https://photos.icloud.com/shared/album/..., from an album shared with " <>
            "Anyone with the Link. Put a space between links"
      }
    ]
  end

  @impl PictureRail.PhotoSource
  def validate(%{"links" => links} = config) do
    case ids(links) do
      {:ok, _ids} -> {:ok, config}
      {:error, message} -> {:error, ["photo_source.links: #{message}"]}
    end
  end

  # The albums' ids, from links separated by spaces, commas or new lines.
  defp ids(links) when is_binary(links) do
    links = String.split(links, ~r/[\s,]+/, trim: true)
    ids = for link <- links, [_, id] <- [Regex.run(@link, link)], do: id

    cond do
      links == [] -> {:error, "no album link"}
      length(ids) < length(links) -> {:error, "not an iCloud shared album link"}
      true -> {:ok, Enum.uniq(ids)}
    end
  end

  defp ids(_links), do: {:error, "no album link"}

  @impl PictureRail.PhotoSource
  def choices(key, _config), do: {:error, "no choices for #{key}"}

  @doc "Whether every album opens without signing in."
  @impl PictureRail.PhotoSource
  def check(config) do
    with {:ok, ids} <- ids(config["links"]) do
      client = Client.connect(%{ids: ids})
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
  def child_spec(opts) do
    opts
    |> Keyword.fetch!(:name)
    |> Cache.supervised(
      api: Client,
      label: label(),
      dir: PictureRail.Paths.icloud_cache_dir(),
      config: &icloud/1,
      # the client lists only the albums it was given
      select: fn albums, _config -> albums end
    )
  end

  @impl PictureRail.PhotoSource
  defdelegate next(server, screen), to: Cache, as: :next_photo

  @impl PictureRail.PhotoSource
  defdelegate stats(server), to: Cache

  @impl PictureRail.PhotoSource
  def status_message(:no_albums), do: "The iCloud album link doesn't open"
  def status_message(_status), do: nil

  @doc """
  What the client connects with, from the settings; `nil` when the photo
  source isn't iCloud.
  """
  @spec icloud(Settings.t()) :: %{ids: [String.t()]} | nil
  def icloud(%Settings{photo_source: %Settings.PhotoSource{module: __MODULE__, config: config}}) do
    case ids(config["links"]) do
      {:ok, ids} -> %{ids: ids}
      {:error, _message} -> nil
    end
  end

  def icloud(%Settings{}), do: nil
end
