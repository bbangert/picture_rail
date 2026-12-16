defmodule PictureRail.ICloud.Client do
  @moduledoc """
  Reads iCloud shared albums through their public link, signed out.

  These are the albums shared from Photos with "Anyone with the Link"
  (iOS 27 and later), whose link is
  `https://photos.icloud.com/shared/album/<id>`. Apple has no documented
  API for them: this makes the CloudKit calls the album's web page makes,
  so it can stop working when Apple changes that page.

    * `records/resolve` turns the link's id into the album's CloudKit zone,
      the server that holds it and a token for reading it signed out. The
      token lasts 20 minutes, so each operation gets a new one.
    * `records/query` on that server counts the photos (with a sync token
      that moves when the album changes) and lists them.
    * `records/lookup` returns one photo, with links to its files that last
      15 minutes. They're looked up when the photo is downloaded, not
      kept from the listing.

  A photo is a pair of records: the asset (the photo as it is in the album)
  and the master it was made from. An edited photo has its files on the
  asset, any other on the master. The file used is the medium JPEG (2048
  pixels on the long side, already upright). Apple makes none for a smaller
  photo: that one's original is used if it's a JPEG or PNG, and otherwise
  its thumbnail. Videos are left out, and a Live Photo is a still.

  It is an `PictureRail.Immich.Api`, so `PictureRail.Immich.Cache` runs on
  it. Errors are `:offline` (no answer, a 5xx, or a refusal that may pass),
  `{:unsupported_format, content_type}`, `{:http_error, status}` and
  `:unexpected_answer`; for `album/2` also `:not_found` (a wrong link, or
  an album no longer shared) and `:not_public` (it asks for an Apple
  Account).

  Whoever has an album's link can open it, so the ids stay out of
  `inspect/1`, the log, and the photos' ids (which name files).
  """

  @behaviour PictureRail.Immich.Api

  require Logger

  alias PictureRail.Immich.{Album, Api, Asset}

  @derive {Inspect, except: [:req, :ids]}
  @enforce_keys [:req, :ids]
  defstruct [:req, :ids]

  @type t :: %__MODULE__{req: Req.Request.t(), ids: [String.t()]}
  @type error ::
          :offline
          | {:unsupported_format, String.t() | nil}
          | {:http_error, pos_integer()}
          | :unexpected_answer

  @resolve_url "https://ckdatabasews.icloud.com"
  @database "/database/1/com.apple.photos.cloud/production"
  # Photos per page; a page has two records for each, 200 at most.
  @page_size 100
  @index "CPLAssetAndMasterByAssetDateWithoutHiddenOrDeleted"
  @count_index "CPLAssetByAssetDateWithoutHiddenOrDeleted"
  # A bigger original isn't worth decoding on a frame.
  @max_side 4096

  # `dataClassType`
  @image 1

  @doc """
  A client for the albums with these ids (from their links). `opts` are
  extra Req options (tests pass `plug:`).
  """
  @spec new([String.t()], keyword()) :: t()
  def new(ids, opts \\ []) do
    req =
      [
        # what the web page sends
        headers: [{"origin", "https://photos.icloud.com"}],
        receive_timeout: 20_000,
        # As for Immich: give up connecting after 10 s, and don't reuse a
        # connection that sat idle.
        finch: [conn_max_idle_time: 10_000, conn_opts: [transport_opts: [timeout: 10_000]]],
        # Copies, as the cache keeps ids and checksums: by default each would
        # hold on to the whole answer it's a part of.
        decoders: [json: &Jason.decode(&1, strings: :copy)],
        retry: false
      ]
      |> Keyword.merge(opts)
      |> Req.new()

    %__MODULE__{req: req, ids: ids}
  end

  @impl Api
  def connect(%{ids: ids}) do
    options =
      :picture_rail
      |> Application.get_env(PictureRail.ICloud.Source, [])
      |> Keyword.get(:req_options, [])

    new(ids, options)
  end

  # Listing the albums, which follows, shows whether iCloud answers.
  @impl Api
  def ping(_client), do: :ok

  @impl Api
  def version(_client), do: {:ok, {0, 0, 0}}

  @doc """
  The client's albums. One that can't be opened (its link was turned off)
  is left out, so the others still show.
  """
  @impl Api
  @spec list_albums(t()) :: {:ok, [Album.t()]} | {:error, error()}
  def list_albums(client) do
    each_album(client.ids, fn id ->
      case album(client, id) do
        {:ok, album} ->
          {:ok, [album]}

        {:error, reason} when reason in [:not_found, :not_public] ->
          Logger.warning("iCloud: an album's link can't be opened (#{reason})")
          {:ok, []}

        error ->
          error
      end
    end)
  end

  @doc "The album behind a link's id, with its name and photo count."
  @spec album(t(), String.t()) :: {:ok, Album.t()} | {:error, error() | :not_found | :not_public}
  def album(client, id) do
    with {:ok, share} <- resolve(client, id),
         {:ok, body} <- database(client, share, "records/query", count_query()) do
      case body do
        %{"records" => [%{"fields" => %{"itemCount" => %{"value" => count}}} | _]} ->
          {:ok,
           %Album{
             id: album_key(id),
             name: share.title,
             asset_count: count,
             updated_at: body["syncToken"]
           }}

        _ ->
          {:error, :unexpected_answer}
      end
    end
  end

  @doc "Every photo in the given albums (ids as `list_albums/1` gives them)."
  @impl Api
  @spec list_album_images(t(), [String.t()], Api.version()) ::
          {:ok, [Asset.t()]} | {:error, error()}
  def list_album_images(client, album_keys, _version) do
    ids = Enum.filter(client.ids, &(album_key(&1) in album_keys))

    case each_album(ids, &list(client, &1)) do
      # a photo in two albums is two records of the same file: shown once
      {:ok, assets} -> {:ok, Enum.uniq_by(assets, & &1.checksum)}
      # the album went away after it was listed: look again later
      {:error, reason} when reason in [:not_found, :not_public] -> {:error, :offline}
      error -> error
    end
  end

  @doc "Download a photo (a JPEG or PNG) to `path`."
  @impl Api
  @spec download_preview(t(), String.t(), Path.t()) :: :ok | {:error, error()}
  def download_preview(client, photo_id, path) do
    with {:ok, id, record_name} <- split_photo_id(client, photo_id),
         {:ok, share} <- resolve(client, id),
         {:ok, asset} <- lookup(client, share, record_name),
         {:ok, master} <- lookup(client, share, master_name(asset)),
         %{url: url} <- file(asset, master) do
      fetch(client, url, path)
    else
      nil -> {:error, {:http_error, 404}}
      {:error, reason} when reason in [:not_found, :not_public] -> {:error, {:http_error, 404}}
      error -> error
    end
  end

  # Live Photos are stills here (no asset has a `live_photo_video_id`).
  @impl Api
  def download_clip(_client, _video_id, _path), do: {:error, {:http_error, 404}}

  defp each_album(ids, fun) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case fun.(id) do
        {:ok, items} -> {:cont, {:ok, acc ++ items}}
        error -> {:halt, error}
      end
    end)
  end

  # -- Ids --

  # Stands for an album wherever its link's id shouldn't appear.
  defp album_key(id),
    do: :sha256 |> :crypto.hash(id) |> binary_part(0, 6) |> Base.encode16(case: :lower)

  defp split_photo_id(client, photo_id) do
    with [key, record_name] <- String.split(photo_id, ".", parts: 2),
         id when is_binary(id) <- Enum.find(client.ids, &(album_key(&1) == key)) do
      {:ok, id, record_name}
    else
      _ -> {:error, :not_found}
    end
  end

  # -- Photos --

  defp list(client, id) do
    with {:ok, share} <- resolve(client, id), do: list(client, share, id, 0, [])
  end

  # Pages by rank (the photo's place in the index).
  defp list(client, share, id, rank, acc) do
    case database(client, share, "records/query", page_query(rank)) do
      {:ok, %{"records" => records}} ->
        {assets, masters} = Enum.split_with(records, &(&1["recordType"] == "CPLAsset"))
        masters = Map.new(masters, &{&1["recordName"], &1})
        photos = Enum.flat_map(assets, &photo(&1, masters[master_name(&1)], album_key(id)))

        if assets == [],
          do: {:ok, acc |> Enum.reverse() |> Enum.concat()},
          else: list(client, share, id, rank + length(assets), [photos | acc])

      {:ok, _body} ->
        {:error, :unexpected_answer}

      error ->
        error
    end
  end

  # As a list: empty for anything the frame can't show.
  defp photo(%{"recordName" => name} = asset, %{} = master, album_key) do
    # the name becomes part of a file's name
    with true <- name =~ ~r/\A[A-Za-z0-9-]+\z/,
         @image <- value(master, "dataClassType"),
         %{checksum: checksum, width: width, height: height} <- file(asset, master) do
      [
        %Asset{
          id: "#{album_key}.#{name}",
          checksum: checksum,
          width: width,
          height: height,
          mime: value(master, "itemType")
        }
      ]
    else
      _ -> []
    end
  end

  defp photo(_asset, _master, _album_key), do: []

  defp master_name(asset) do
    case value(asset, "masterRef") do
      %{"recordName" => name} -> name
      _ -> nil
    end
  end

  # The file to show. An edited photo's are on the asset; the master's are
  # then the photo before the edit.
  defp file(asset, master) do
    record = if files(asset) == [], do: master, else: asset
    record |> files() |> List.first()
  end

  defp files(record) do
    for {name, usable?} <- [
          {"resJPEGMed", &jpeg_or_png?/1},
          {"resOriginal", &(jpeg_or_png?(&1) and upright?(record) and fits?(&1))},
          {"resJPEGFull", &(jpeg_or_png?(&1) and fits?(&1))},
          {"resJPEGThumb", &jpeg_or_png?/1}
        ],
        %{"downloadURL" => url, "fileChecksum" => checksum}
        when is_binary(url) and is_binary(checksum) <- [value(record, name <> "Res")],
        file = %{
          url: url,
          checksum: checksum,
          type: value(record, name <> "FileType"),
          width: value(record, name <> "Width"),
          height: value(record, name <> "Height")
        },
        usable?.(file),
        do: file
  end

  defp jpeg_or_png?(%{type: type}), do: type in ["public.jpeg", "public.png"]
  defp upright?(record), do: value(record, "originalOrientation") in [nil, 1]

  defp fits?(%{width: w, height: h}),
    do: is_integer(w) and is_integer(h) and max(w, h) <= @max_side

  defp value(record, field), do: get_in(record, ["fields", field, "value"])

  defp lookup(_client, _share, nil), do: {:error, :not_found}

  defp lookup(client, share, record_name) do
    case database(client, share, "records/lookup", %{records: [%{recordName: record_name}]}) do
      {:ok, %{"records" => [%{"fields" => %{}} = record | _]}} -> {:ok, record}
      {:ok, %{"records" => [%{"serverErrorCode" => code} | _]}} -> {:error, reason(code)}
      {:ok, _body} -> {:error, :unexpected_answer}
      error -> error
    end
  end

  # -- Queries --

  defp count_query do
    %{
      query: %{
        recordType: "HyperionIndexCountLookup",
        filterBy: [
          %{
            fieldName: "indexCountID",
            comparator: "IN",
            fieldValue: %{value: [@count_index], type: "STRING_LIST"}
          }
        ]
      }
    }
  end

  defp page_query(rank) do
    %{
      query: %{
        recordType: @index,
        filterBy: [
          %{
            fieldName: "direction",
            comparator: "EQUALS",
            fieldValue: %{value: "ASCENDING", type: "STRING"}
          },
          %{
            fieldName: "startRank",
            comparator: "EQUALS",
            fieldValue: %{value: rank, type: "INT64"}
          }
        ]
      },
      resultsLimit: 2 * @page_size,
      desiredKeys: [
        "masterRef",
        "dataClassType",
        "itemType",
        "originalOrientation"
        | for(
            file <- ["resJPEGMed", "resOriginal", "resJPEGFull", "resJPEGThumb"],
            key <- ["Res", "FileType", "Width", "Height"],
            do: file <> key
          )
      ]
    }
  end

  # -- Requests --

  defp resolve(client, id) do
    url = @resolve_url <> @database <> "/public/records/resolve"

    case post(client, url, %{shortGUIDs: [%{value: id}]}, []) do
      {:ok, %{"results" => [%{"serverErrorCode" => code} | _]}} ->
        {:error, reason(code)}

      {:ok,
       %{
         "results" => [
           %{
             "anonymousPublicAccess" => %{"token" => token, "databasePartition" => server},
             "zoneID" => zone
           } = share
           | _
         ]
       }} ->
        {:ok, %{id: id, token: token, server: server, zone: zone, title: title(share)}}

      {:ok, %{"results" => [%{"zoneID" => _zone} | _]}} ->
        {:error, :not_public}

      {:ok, _body} ->
        {:error, :unexpected_answer}

      error ->
        error
    end
  end

  defp title(share) do
    case get_in(share, ["share", "fields", "cloudkit.title", "value"]) do
      title when is_binary(title) and title != "" -> title
      _ -> "Shared album"
    end
  end

  defp reason(code) when code in ["NOT_FOUND", "BAD_REQUEST", "ZONE_NOT_FOUND"], do: :not_found
  defp reason(code) when code in ["AUTHENTICATION_REQUIRED", "ACCESS_DENIED"], do: :not_public
  defp reason(_code), do: :offline

  defp database(client, share, path, body) do
    params = [
      remapEnums: true,
      getCurrentSyncToken: true,
      sharing_url_key: share.id,
      publicAccessAuthToken: share.token
    ]

    url = share.server <> @database <> "/shared/" <> path
    post(client, url, Map.put(body, :zoneID, share.zone), params: params)
  end

  defp post(%__MODULE__{req: req}, url, body, opts) do
    case Req.post(req, [url: url, json: body] ++ opts) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %Req.Response{status: 200}} -> {:error, :unexpected_answer}
      other -> error(other)
    end
  end

  # The link has a place for the name to save the file under.
  defp fetch(%__MODULE__{req: req}, url, path) do
    File.rm(path)
    url = String.replace(url, "${f}", "photo.jpg")

    case Req.get(req, url: url, into: File.stream!(path), decode_body: false) do
      {:ok, %Req.Response{status: 200} = resp} ->
        case content_type(resp) do
          type when type in ["image/jpeg", "image/png"] ->
            :ok

          type ->
            File.rm(path)
            {:error, {:unsupported_format, type}}
        end

      other ->
        File.rm(path)
        error(other)
    end
  end

  defp content_type(resp) do
    case Req.Response.get_header(resp, "content-type") do
      [type | _] -> type |> String.split(";") |> hd() |> String.trim() |> String.downcase()
      [] -> nil
    end
  end

  # Tokens and links are fresh each time, so a refusal isn't about this
  # photo: iCloud is limiting us, and it's worth trying again later.
  defp error({:ok, %Req.Response{status: status}})
       when status in [401, 403, 410, 421, 429] or status >= 500,
       do: {:error, :offline}

  defp error({:ok, %Req.Response{status: status}}), do: {:error, {:http_error, status}}
  defp error({:error, _exception}), do: {:error, :offline}
end
