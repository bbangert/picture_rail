defmodule PictureRail.Lightroom.Client do
  @moduledoc """
  Reads Adobe Lightroom albums through their share link, signed out.

  These are the albums (and the shares of picked photos, which Adobe keeps
  as an album) shared from Lightroom with "Anyone can view". A link is
  either the long one, `https://lightroom.adobe.com/shares/<id>`, or the
  short one the Share button gives, `https://adobe.ly/<code>`. Adobe has no
  documented API for them signed out: this makes the calls the share's web
  page makes, so it can stop working when Adobe changes that page.

    * A short link answers with a redirect to the long one. It is asked
      once and never followed: the id is taken from where it points, and
      only when that is a Lightroom share. The answer is remembered until
      the frame restarts.
    * `spaces/<id>/resources` lists the share's albums, each with a time
      that moves when photos are added.
    * `spaces/<id>/albums/<album>/assets` lists an album's photos, 500 at a
      time.
    * `spaces/<id>/assets/<photo>/renditions/<size>` is a photo as a JPEG,
      upright, of at most `size` pixels on its long side (`rendition/1`
      picks 1280 or 2048 by the screen).

  Every JSON answer starts with the line `while (1) {}`, which is taken off.

  Editing a photo doesn't move its album's time, so the day (UTC) is part
  of what `list_albums/1` reports as an album's version: the cache lists
  the photos again once a day, and an edit shows then. A photo's checksum
  is made of its revision and rendition ids, which an edit changes.

  It is an `PictureRail.Immich.Api`, so `PictureRail.Immich.Cache` runs on
  it. Errors are `:offline` (no answer, a 429 or a 5xx),
  `{:unsupported_format, content_type}`, `{:http_error, status}` and
  `:unexpected_answer`; for `album/2` also `:not_found` (a wrong link, or
  one no longer shared).

  Whoever has a link can open its album, so the links and the ids behind
  them stay out of `inspect/1`, the log, and the photos' ids (which name
  files). In those ids a link is a keyed hash of itself, with a key made
  anew each time the frame starts.
  """

  @behaviour PictureRail.Immich.Api

  require Logger

  alias PictureRail.Immich.{Album, Api, Asset}

  @derive {Inspect, except: [:req, :links]}
  @enforce_keys [:req, :links, :size, :today]
  defstruct [:req, :links, :size, :today]

  @type t :: %__MODULE__{
          req: Req.Request.t(),
          links: [String.t()],
          size: String.t(),
          today: (-> Date.t())
        }
  @type error ::
          :offline
          | {:unsupported_format, String.t() | nil}
          | {:http_error, pos_integer()}
          | :unexpected_answer

  @base_url "https://lightroom.adobe.com/v2/"
  @short_url "https://adobe.ly/"

  @long_link ~r"\Ahttps://lightroom\.adobe\.com/shares/([0-9a-f]{32})(?:[/?#]\S*)?\z"
  @short_link ~r"\Ahttps://adobe\.ly/([A-Za-z0-9_-]+)/?(?:[?#]\S*)?\z"
  # Where a short link may point.
  @target ~r"\Ahttps?://lightroom\.adobe\.com/shares/([0-9a-f]{32})(?:[/?#]|\z)"
  @id ~r/\A[0-9a-f]{32}\z/
  @rendition ~r"/revisions/([0-9a-f]+)/renditions/([0-9a-f]+)\z"

  @sizes ["1280", "2048"]
  # Photos per page (Adobe gives no more), and the most pages of one album.
  @page_size 500
  @max_pages 40

  @doc """
  A client for the albums behind these links, downloading photos at `size`
  (`rendition/1`). `opts` are extra Req options (tests pass `plug:`), and
  `today:`, a function giving the day.
  """
  @spec new([String.t()], String.t(), keyword()) :: t()
  def new(links, size, opts \\ []) when size in @sizes do
    {today, opts} = Keyword.pop(opts, :today, &Date.utc_today/0)

    req =
      [
        base_url: @base_url,
        # a name of its own, which says nothing of the frame or its owner
        headers: [{"user-agent", "PictureRail"}],
        receive_timeout: 20_000,
        # As for Immich: give up connecting after 10 s, and don't reuse a
        # connection that sat idle.
        finch: [conn_max_idle_time: 10_000, conn_opts: [transport_opts: [timeout: 10_000]]],
        # a short link's redirect is read, not followed
        redirect: false,
        # the answers have a line before the JSON: decoded here
        decode_body: false,
        retry: false
      ]
      |> Keyword.merge(opts)
      |> Req.new()

    %__MODULE__{req: req, links: links, size: size, today: today}
  end

  @impl Api
  def connect(%{links: links, size: size}) do
    options =
      :picture_rail
      |> Application.get_env(PictureRail.Lightroom.Source, [])
      |> Keyword.get(:req_options, [])

    new(links, size, options)
  end

  # Listing the albums, which follows, shows whether Adobe answers.
  @impl Api
  def ping(_client), do: :ok

  @impl Api
  def version(_client), do: {:ok, {0, 0, 0}}

  @doc """
  What a link is of: `{:space, id}` for a long link (the share's id),
  `{:short, code}` for a short one, `nil` for anything else. Two links to
  the same share are told apart only when both are long, or both short.
  """
  @spec identify(String.t()) :: {:space, String.t()} | {:short, String.t()} | nil
  def identify(link) when is_binary(link) do
    case {Regex.run(@long_link, link), Regex.run(@short_link, link)} do
      {[_, id], _} -> {:space, id}
      {nil, [_, code]} -> {:short, code}
      {nil, nil} -> nil
    end
  end

  @doc """
  The size to download photos at for a screen of `{width, height}` pixels:
  the smaller of Adobe's 1280 and 2048 that covers its long side (2048 for
  a larger screen, or one whose size isn't known).
  """
  @spec rendition({pos_integer(), pos_integer()} | nil) :: String.t()
  def rendition({width, height}) when max(width, height) <= 1280, do: "1280"
  def rendition(_screen), do: "2048"

  @doc """
  The client's albums, one for each link. One that can't be opened (it is
  no longer shared) is left out, so the others still show.
  """
  @impl Api
  @spec list_albums(t()) :: {:ok, [Album.t()]} | {:error, error()}
  def list_albums(client) do
    each(client.links, fn link ->
      case album(client, link) do
        {:ok, album} ->
          {:ok, [album]}

        {:error, :not_found} ->
          Logger.warning("Lightroom: an album's link can't be opened")
          {:ok, []}

        error ->
          error
      end
    end)
  end

  @doc """
  The album behind a link, with its name and what tells that it changed:
  the times of the share's albums, and the day.
  """
  @spec album(t(), String.t()) :: {:ok, Album.t()} | {:error, error() | :not_found}
  def album(client, link) do
    with {:ok, space} <- space(client, link),
         {:ok, albums} <- albums(client, space) do
      marks = for(%{updated: updated} when is_binary(updated) <- albums, do: updated)
      marks = marks ++ [Date.to_iso8601(client.today.())]

      {:ok,
       %Album{
         id: key(link),
         name: Enum.find_value(albums, "Shared album", & &1.name),
         updated_at: Enum.join(marks, " ")
       }}
    end
  end

  @doc "Every photo in the given albums (ids as `list_albums/1` gives them)."
  @impl Api
  @spec list_album_images(t(), [String.t()], Api.version()) ::
          {:ok, [Asset.t()]} | {:error, error()}
  def list_album_images(client, keys, _version) do
    links = Enum.filter(client.links, &(key(&1) in keys))

    case each(links, &photos(client, &1)) do
      # a photo two links lead to is shown once
      {:ok, assets} -> {:ok, Enum.uniq_by(assets, & &1.checksum)}
      # the share went away after it was listed: look again later
      {:error, :not_found} -> {:error, :offline}
      error -> error
    end
  end

  @doc "Download a photo (a JPEG) to `path`."
  @impl Api
  @spec download_preview(t(), String.t(), Path.t()) :: :ok | {:error, error()}
  def download_preview(client, photo_id, path) do
    with {:ok, link, asset} <- split_photo_id(client, photo_id),
         {:ok, space} <- space(client, link) do
      fetch(client, "spaces/#{space}/assets/#{asset}/renditions/#{client.size}", path)
    else
      {:error, :not_found} -> {:error, {:http_error, 404}}
      error -> error
    end
  end

  # Videos are left out, so no photo has a clip.
  @impl Api
  def download_clip(_client, _video_id, _path), do: {:error, {:http_error, 404}}

  defp each(links, fun) do
    Enum.reduce_while(links, {:ok, []}, fn link, {:ok, acc} ->
      case fun.(link) do
        {:ok, items} -> {:cont, {:ok, acc ++ items}}
        error -> {:halt, error}
      end
    end)
  end

  # -- Links --

  # Stands for a link wherever it, or the share's id, shouldn't appear. A
  # short link's code is short enough to be found by trying them all against
  # a plain hash, so the hash is keyed.
  defp key(link) do
    name =
      case identify(link) do
        {:space, id} -> "space:" <> id
        {:short, code} -> "short:" <> code
        nil -> link
      end

    :hmac
    |> :crypto.mac(:sha256, salt(), name)
    |> binary_part(0, 6)
    |> Base.encode16(case: :lower)
  end

  # Random, and made once for as long as the frame runs: the photos are in
  # memory, so nothing that outlives it is named with a key.
  defp salt do
    with nil <- :persistent_term.get({__MODULE__, :salt}, nil),
         do: :global.trans({{__MODULE__, :salt}, self()}, &make_salt/0)
  end

  # One at a time, so two that start together agree.
  defp make_salt do
    with nil <- :persistent_term.get({__MODULE__, :salt}, nil) do
      salt = :crypto.strong_rand_bytes(32)
      :persistent_term.put({__MODULE__, :salt}, salt)
      salt
    end
  end

  defp split_photo_id(client, photo_id) do
    with [key, asset] <- String.split(photo_id, ".", parts: 2),
         true <- asset =~ @id,
         link when is_binary(link) <- Enum.find(client.links, &(key(&1) == key)) do
      {:ok, link, asset}
    else
      _ -> {:error, :not_found}
    end
  end

  # The id of the share a link opens.
  defp space(client, link) do
    case identify(link) do
      {:space, id} -> {:ok, id}
      {:short, code} -> resolve(client, code)
      nil -> {:error, :not_found}
    end
  end

  # Where a short link points, asked once: every download needs it, and
  # the cache has no place to keep it. It is written once for each link and
  # never replaced, which is what `:persistent_term` is cheap for.
  defp resolve(client, code) do
    memo = {__MODULE__, :crypto.hash(:sha256, code)}

    case :persistent_term.get(memo, nil) do
      nil ->
        with {:ok, id} <- follow(client, code) do
          :persistent_term.put(memo, id)
          {:ok, id}
        end

      id ->
        {:ok, id}
    end
  end

  # The redirect is only read. One that points elsewhere (as an unknown
  # code's does) is no album.
  defp follow(%__MODULE__{req: req}, code) do
    case Req.get(req, url: @short_url <> code) do
      {:ok, %Req.Response{status: status} = resp} when status in [301, 302, 303, 307, 308] ->
        with [location | _] <- Req.Response.get_header(resp, "location"),
             [_, id] <- Regex.run(@target, location) do
          {:ok, id}
        else
          _ -> {:error, :not_found}
        end

      {:ok, %Req.Response{status: status}} when status in [200, 404, 410] ->
        {:error, :not_found}

      other ->
        error(other)
    end
  end

  # -- Albums and photos --

  # A share's albums: `%{id, name, updated}`.
  defp albums(client, space) do
    case get_json(client, "spaces/#{space}/resources") do
      {:ok, %{"resources" => resources}} when is_list(resources) ->
        {:ok, Enum.flat_map(resources, &album_resource/1)}

      {:ok, _body} ->
        {:error, :unexpected_answer}

      error ->
        error
    end
  end

  defp album_resource(%{"type" => "album", "id" => id} = resource) when is_binary(id) do
    if id =~ @id do
      [%{id: id, name: text(dig(resource, ["payload", "name"])), updated: resource["updated"]}]
    else
      []
    end
  end

  defp album_resource(_resource), do: []

  defp text(text) when is_binary(text) and text != "", do: text
  defp text(_other), do: nil

  defp photos(client, link) do
    with {:ok, space} <- space(client, link),
         {:ok, albums} <- albums(client, space) do
      each(albums, fn album ->
        query = "embed=asset&limit=#{@page_size}&order_after=-&exclude=incomplete&subtype=image"
        pages(client, space, album.id, "albums/#{album.id}/assets?" <> query, key(link), 1, [])
      end)
    end
  end

  defp pages(client, space, album, href, key, page, acc) do
    case get_json(client, "spaces/#{space}/" <> href) do
      {:ok, %{"resources" => resources} = body} when is_list(resources) ->
        acc = [Enum.flat_map(resources, &photo(&1, key, client.size)) | acc]

        case next_page(body, album) do
          next when is_binary(next) and page < @max_pages ->
            pages(client, space, album, next, key, page + 1, acc)

          _ ->
            {:ok, acc |> Enum.reverse() |> Enum.concat()}
        end

      {:ok, _body} ->
        {:error, :unexpected_answer}

      error ->
        error
    end
  end

  # The next page's address, which is asked for under this share: only a
  # further page of the same album is taken.
  defp next_page(body, album) do
    case dig(body, ["links", "next", "href"]) do
      href when is_binary(href) ->
        if String.starts_with?(href, "albums/#{album}/assets?"), do: href

      _ ->
        nil
    end
  end

  # As a list: empty for anything the frame can't show.
  defp photo(%{"asset" => %{"id" => id, "subtype" => "image"} = asset}, key, size)
       when is_binary(id) do
    href = dig(asset, ["links", "/rels/rendition_type/" <> size, "href"])

    # the id becomes part of a file's name
    with true <- id =~ @id,
         true <- is_binary(href),
         [_, revision, rendition] <- Regex.run(@rendition, href) do
      [
        %Asset{
          id: "#{key}.#{id}",
          checksum: "#{revision}-#{rendition}",
          width: side(dig(asset, ["payload", "develop", "croppedWidth"])),
          height: side(dig(asset, ["payload", "develop", "croppedHeight"])),
          mime: "image/jpeg"
        }
      ]
    else
      _ -> []
    end
  end

  defp photo(_resource, _key, _size), do: []

  defp side(pixels) when is_integer(pixels) and pixels > 0, do: pixels
  defp side(_other), do: nil

  # A value some keys down in an answer, whatever shape the answer has.
  defp dig(value, []), do: value
  defp dig(%{} = map, [key | keys]), do: dig(Map.get(map, key), keys)
  defp dig(_other, _keys), do: nil

  # -- Requests --

  defp get_json(%__MODULE__{req: req}, url) do
    case Req.get(req, url: url) do
      {:ok, %Req.Response{status: 200, body: body}} -> decode(body)
      {:ok, %Req.Response{status: 404}} -> {:error, :not_found}
      other -> error(other)
    end
  end

  # Copies, as the cache keeps ids and checksums: by default each would hold
  # on to the whole answer it's a part of.
  defp decode(body) when is_binary(body) do
    case body |> String.replace_prefix("while (1) {}", "") |> Jason.decode(strings: :copy) do
      {:ok, %{} = answer} -> {:ok, answer}
      _ -> {:error, :unexpected_answer}
    end
  end

  defp decode(_body), do: {:error, :unexpected_answer}

  defp fetch(%__MODULE__{req: req}, url, path) do
    File.rm(path)

    case Req.get(req, url: url, into: File.stream!(path)) do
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

  defp error({:ok, %Req.Response{status: status}}) when status == 429 or status >= 500,
    do: {:error, :offline}

  defp error({:ok, %Req.Response{status: status}}), do: {:error, {:http_error, status}}
  defp error({:error, _exception}), do: {:error, :offline}
end
