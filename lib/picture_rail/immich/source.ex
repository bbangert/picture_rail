defmodule PictureRail.Immich.Source do
  @moduledoc """
  Immich as a photo source (`PictureRail.PhotoSource`): photos from the
  chosen albums on an Immich server, kept by `PictureRail.Immich.Cache`.

  `choices/2` and `check/1` talk to the server with the settings they're
  given (the Setup page's, possibly unsaved), through
  `PictureRail.Immich.Client`; extra Req options for them can be set with
  `config :picture_rail, PictureRail.Immich.Source, req_options: [...]`
  (tests stub the server this way).
  """

  @behaviour PictureRail.PhotoSource

  alias PictureRail.Immich.{Album, Cache, Client}
  alias PictureRail.Settings
  alias PictureRail.Setup.Field

  @impl PictureRail.PhotoSource
  def type, do: "immich"

  @impl PictureRail.PhotoSource
  def label, do: "Immich"

  @impl PictureRail.PhotoSource
  def fields do
    [
      %Field{
        key: "url",
        label: "Server URL",
        type: :url,
        required?: true,
        help: "e.g. https://photos.example.com"
      },
      %Field{
        key: "api_key",
        label: "API key",
        type: :secret,
        required?: true,
        help: "From Account Settings > API Keys, with album.read, asset.read and asset.view"
      },
      %Field{key: "album_ids", label: "Albums", type: {:choices, :multi}, default: []},
      # Albums picked by name, for files edited by hand before album_ids;
      # saving albums on the Setup page or web page replaces them.
      %Field{
        key: "album_names",
        label: "Album names",
        type: {:choices, :multi},
        default: [],
        ui?: false,
        superseded_by: "album_ids"
      }
    ]
  end

  @impl PictureRail.PhotoSource
  def validate(config), do: {:ok, config}

  @impl PictureRail.PhotoSource
  def choices("album_ids", config) do
    case config |> client() |> Client.list_albums() do
      {:ok, albums} when is_list(albums) ->
        {:ok,
         albums
         |> Enum.sort_by(&String.downcase(&1.name))
         |> Enum.map(&{&1.id, album_label(&1)})}

      other ->
        {:error, describe(other)}
    end
  end

  def choices(key, _config), do: {:error, "no choices for #{key}"}

  defp album_label(%Album{name: name, asset_count: 1}), do: "#{name} (1 photo)"

  defp album_label(%Album{name: name, asset_count: n}) when is_integer(n),
    do: "#{name} (#{n} photos)"

  defp album_label(%Album{name: name}), do: name

  @doc """
  Reaches the server, checks it's a version the frame can talk to, and
  that the key may list albums (a key without `album.read`, or a wrong
  one, fails here rather than in the slideshow).
  """
  @impl PictureRail.PhotoSource
  def check(config) do
    client = client(config)

    with :ok <- Client.ping(client),
         {:ok, _version} <- Client.version(client),
         {:ok, _albums} <- Client.list_albums(client) do
      :ok
    else
      other -> {:error, describe(other)}
    end
  end

  defp client(config) do
    options =
      :picture_rail |> Application.get_env(__MODULE__, []) |> Keyword.get(:req_options, [])

    Client.new(%Settings.Immich{url: url(config["url"]), api_key: config["api_key"]}, options)
  end

  # As validation stores it: Test and loading albums get the unsaved one.
  defp url(url) when is_binary(url), do: url |> String.trim() |> String.trim_trailing("/")
  defp url(url), do: url

  defp describe({:error, :offline}), do: "Can't reach the server"
  defp describe({:error, :invalid_key}), do: "API key rejected"
  defp describe({:error, {:missing_permission, message}}), do: message
  defp describe({:error, {:http_error, status}}), do: "The server answered #{status}"
  defp describe(_other), do: "Unexpected answer from the server"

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
      type: type(),
      dir: PictureRail.Paths.photo_cache_dir(type()),
      max_bytes: Cache.max_bytes(Keyword.get(opts, :share, 1.0)),
      limit: opts[:limit]
    )
  end

  @impl PictureRail.PhotoSource
  defdelegate next(server, screen, showing), to: Cache, as: :next_photo

  @impl PictureRail.PhotoSource
  defdelegate stats(server), to: Cache

  @impl PictureRail.PhotoSource
  def status_message(:invalid_key), do: "Immich API key rejected"
  def status_message({:missing_permission, detail}), do: detail
  def status_message(:no_albums), do: "No albums found"
  def status_message(_status), do: nil

  @doc """
  The Immich settings the client and cache use, from the settings' photo
  sources; `nil` when Immich isn't set up, or is turned off.
  """
  @spec immich(Settings.t()) :: Settings.Immich.t() | nil
  def immich(%Settings{} = settings) do
    case Settings.enabled(settings, __MODULE__) do
      %Settings.PhotoSource{config: config} ->
        %Settings.Immich{
          url: config["url"],
          api_key: config["api_key"],
          album_ids: config["album_ids"],
          album_names: config["album_names"]
        }

      nil ->
        nil
    end
  end
end
