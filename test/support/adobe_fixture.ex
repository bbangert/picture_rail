defmodule PictureRail.AdobeFixture do
  @moduledoc """
  A stand-in for Adobe in tests of the Lightroom source: short links, the
  shares they point to, and those shares' albums and photos, answered as
  `lightroom.adobe.com` does. Every id, code and name is made up.
  """

  import ExUnit.Assertions
  import Plug.Conn

  @prefix "while (1) {}\n"

  @doc "An id as Adobe's are: 32 hex digits."
  @spec id(non_neg_integer()) :: String.t()
  def id(n), do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")

  @doc "The long link of the share with this id."
  @spec link(String.t()) :: String.t()
  def link(space), do: "https://lightroom.adobe.com/shares/" <> space

  @doc "What a photo's file holds at a size."
  @spec jpeg(String.t()) :: binary()
  def jpeg(size), do: <<0xFF, 0xD8, 0xFF>> <> size

  @doc """
  The checksum the client gives photo `n` at a size, and after an edit
  (`revision`).
  """
  @spec checksum(pos_integer(), String.t(), pos_integer() | nil) :: String.t()
  def checksum(n, size \\ "2048", revision \\ nil),
    do: "#{id(revision || 1000 + n)}-#{rendition(n, size)}"

  defp rendition(n, size), do: id(String.to_integer(size) * 100_000 + n)

  @doc """
  Photo `n` as an album lists it. `opts`: `id`, `subtype`, `revision`,
  `width`, `height`, `orientation`, `sizes` (those it has a file for).
  """
  @spec photo(pos_integer(), keyword()) :: map()
  def photo(n, opts \\ []) do
    id = Keyword.get(opts, :id, id(n))
    revision = id(Keyword.get(opts, :revision, 1000 + n))

    links =
      for size <- Keyword.get(opts, :sizes, ["2048", "1280", "640"]), into: %{} do
        href = "assets/#{id}/revisions/#{revision}/renditions/#{rendition(n, size)}"
        {"/rels/rendition_type/#{size}", %{"href" => href}}
      end

    %{
      "id" => id(900_000 + n),
      "type" => "album_asset",
      "asset" => %{
        "id" => id,
        "type" => "asset",
        "subtype" => Keyword.get(opts, :subtype, "image"),
        "updated" => "2026-03-01T10:00:00Z",
        "payload" => %{
          "develop" => %{
            "croppedWidth" => Keyword.get(opts, :width, 6000),
            "croppedHeight" => Keyword.get(opts, :height, 4000),
            "userOrientation" => Keyword.get(opts, :orientation, 1)
          },
          "importSource" => %{"contentType" => "image/x-adobe-dng"}
        },
        "links" => links
      }
    }
  end

  @doc "Album `n` of a share, with these photos. `opts`: `name`, `updated`."
  @spec album(pos_integer(), [map()], keyword()) :: map()
  def album(n, photos, opts \\ []) do
    %{
      id: id(500_000 + n),
      name: Keyword.get(opts, :name, "Trip"),
      updated: Keyword.get(opts, :updated, "2026-03-0#{n}T10:00:00Z"),
      photos: photos
    }
  end

  @doc """
  Answer under the `Req.Test` stub `name` for `shares`, `%{id => [album]}`;
  an id it doesn't have isn't shared. `opts`:

    * `short` - `%{code => where the short link points}`; an unknown code
      points to Adobe's front page, as theirs do
    * `short_answer` - `{status, headers}` every short link answers with
    * `page` - photos per page
    * `next` - what the first page gives as the next one's address
    * `down` - `:transport` or a status, for every request
    * `content`, `type` - the status and content type of a photo's file
    * `answer` - a function from the request's path to the JSON to answer
      with (`nil`: as usual)
    * `raw` - the body of every JSON answer, as it is
    * `notify` - a process that gets `{:adobe, host, path}` for each request
  """
  @spec serve(atom(), %{String.t() => [map()]}, keyword()) :: :ok
  def serve(name, shares, opts \\ []) do
    Req.Test.stub(name, fn conn ->
      if pid = opts[:notify], do: send(pid, {:adobe, conn.host, conn.request_path})
      assert get_req_header(conn, "user-agent") == ["PictureRail"]

      case {opts[:down], conn.host} do
        {:transport, _host} -> Req.Test.transport_error(conn, :econnrefused)
        {status, _host} when is_integer(status) -> send_resp(conn, status, "")
        {nil, "adobe.ly"} -> short(conn, opts)
        {nil, "lightroom.adobe.com"} -> api(conn, shares, opts)
      end
    end)
  end

  defp short(conn, opts) do
    "/" <> code = conn.request_path

    case opts[:short_answer] || opts[:short] do
      {status, headers} ->
        headers
        |> Enum.reduce(conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)
        |> send_resp(status, "")

      %{^code => location} ->
        conn |> put_resp_header("location", location) |> send_resp(301, "")

      _ ->
        conn |> put_resp_header("location", "http://www.adobe.com/") |> send_resp(302, "")
    end
  end

  defp api(conn, shares, opts) do
    assert conn.scheme == :https
    ["/", "v2", "spaces", space | rest] = Path.split(conn.request_path)
    custom = opts[:answer] && opts[:answer].(conn.request_path)

    cond do
      opts[:raw] && not match?(["assets", _, "renditions", _], rest) ->
        text(conn, 200, opts[:raw])

      custom ->
        json(conn, 200, custom)

      not is_map_key(shares, space) ->
        not_found(conn)

      true ->
        answer(conn, rest, shares[space], opts)
    end
  end

  defp answer(conn, ["resources"], albums, _opts) do
    resources =
      for album <- albums do
        %{
          "id" => album.id,
          "type" => "album",
          "subtype" => "collection",
          "updated" => album.updated,
          "payload" => %{"name" => album.name}
        }
      end

    json(conn, 200, %{"resources" => resources})
  end

  defp answer(conn, ["albums", id, "assets"], albums, opts) do
    query = fetch_query_params(conn).query_params

    assert %{
             "embed" => "asset",
             "limit" => "500",
             "subtype" => "image",
             "exclude" => "incomplete",
             "order_after" => _
           } = query

    case Enum.find(albums, &(&1.id == id)) do
      nil -> not_found(conn)
      album -> json(conn, 200, page(album, query["order_after"], opts))
    end
  end

  defp answer(conn, ["assets", id, "renditions", size], albums, opts) do
    assert size in ["1280", "2048"]
    photos = Enum.flat_map(albums, & &1.photos)

    if Enum.any?(photos, &(&1["asset"]["id"] == id)) do
      conn
      |> put_resp_content_type(opts[:type] || "image/jpeg", nil)
      |> send_resp(opts[:content] || 200, jpeg(size))
    else
      not_found(conn)
    end
  end

  defp page(album, after_, opts) do
    from = if after_ == "-", do: 0, else: String.to_integer(after_)
    size = opts[:page] || 500
    to = from + size

    next =
      cond do
        from == 0 and opts[:next] -> opts[:next]
        to < length(album.photos) -> next_href(album, to)
        true -> nil
      end

    links = if next, do: %{"next" => %{"href" => next}}, else: %{}
    %{"resources" => Enum.slice(album.photos, from, size), "links" => links}
  end

  defp next_href(album, from) do
    "albums/#{album.id}/assets?embed=asset&limit=500&order_after=#{from}" <>
      "&exclude=incomplete&subtype=image"
  end

  defp not_found(conn),
    do: json(conn, 404, %{"code" => 1000, "subtype" => "ResourceNotFoundError"})

  defp json(conn, status, body), do: text(conn, status, @prefix <> Jason.encode!(body))

  defp text(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, body)
  end
end
