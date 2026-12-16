defmodule PictureRail.Uploads do
  @moduledoc """
  The photos uploaded to the frame from the settings web page
  (`PictureRail.Web.Router`, `/photos`), kept in the uploads directory
  (`PictureRail.Paths.uploads_dir/0`) and shown by the Uploads photo
  source (`PictureRail.Uploads.Source`).

  The directory is the whole record: a photo is one file, named
  `<id>-<width>x<height>.<jpg|png>`. The id is the start of the file's
  SHA-256, so the same photo sent twice is kept once. Listing reads only
  the directory, never the files.

  The page resizes a photo to the frame's screen before sending it, so a
  file is normally a few hundred kilobytes. What arrives is still checked
  here: it must be a JPEG or PNG by its own bytes
  (`PictureRail.Uploads.Image`), within `max_bytes/0` and `max_edge/0`,
  and the directory holds at most `max_photos/0`.
  """

  alias PictureRail.Uploads.Image

  @max_bytes 8_000_000
  @max_edge 8192
  @max_photos 1000
  @name ~r/\A([0-9a-f]{16})-(\d{1,5})x(\d{1,5})\.(jpg|png)\z/

  @type photo :: %{
          id: String.t(),
          name: String.t(),
          path: Path.t(),
          width: pos_integer(),
          height: pos_integer()
        }

  @type reason :: :not_an_image | :too_big | :full | File.posix()

  @doc "The largest file kept, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The longest edge kept, in pixels."
  @spec max_edge() :: pos_integer()
  def max_edge, do: @max_edge

  @doc "The most photos kept."
  @spec max_photos() :: pos_integer()
  def max_photos, do: @max_photos

  @doc "The photos in `dir`, newest first."
  @spec list(Path.t()) :: [photo()]
  def list(dir \\ PictureRail.Paths.uploads_dir()) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.flat_map(&(dir |> photo(&1) |> List.wrap()))
        |> Enum.sort_by(&{mtime(&1.path), &1.name}, :desc)

      {:error, _reason} ->
        []
    end
  end

  @doc "The photo stored under a file name, or `nil`: only names `list/1` gives."
  @spec fetch(Path.t(), String.t()) :: photo() | nil
  def fetch(dir, name) when is_binary(name) do
    with %{path: path} = photo <- photo(dir, name),
         true <- File.regular?(path) do
      photo
    else
      _ -> nil
    end
  end

  @doc """
  Keep the image in the file at `source` (a finished upload). A photo
  that's already there is left as it is.
  """
  @spec add(Path.t(), Path.t()) :: {:ok, photo()} | {:error, reason()}
  def add(dir, source) do
    with {:ok, %File.Stat{size: size}} <- File.stat(source),
         :ok <- if(size <= @max_bytes, do: :ok, else: {:error, :too_big}),
         {:ok, bytes} <- File.read(source),
         {:ok, info} <- image(bytes) do
      id = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower) |> binary_part(0, 16)
      name = "#{id}-#{info.width}x#{info.height}.#{Image.extension(info.format)}"
      store(dir, name, bytes)
    end
  end

  defp image(bytes) do
    case Image.info(bytes) do
      {:ok, %{width: width, height: height}} when width > @max_edge or height > @max_edge ->
        {:error, :too_big}

      {:ok, info} ->
        {:ok, info}

      :error ->
        {:error, :not_an_image}
    end
  end

  defp store(dir, name, bytes) do
    path = Path.join(dir, name)

    cond do
      File.regular?(path) -> {:ok, photo(dir, name)}
      length(list(dir)) >= @max_photos -> {:error, :full}
      true -> write(dir, name, bytes)
    end
  end

  # Written beside its final name and renamed, so a listing (and the
  # slideshow) never sees half a file.
  defp write(dir, name, bytes) do
    path = Path.join(dir, name)
    # of its own: the same photo can arrive twice at once
    tmp = "#{path}.#{System.unique_integer([:positive])}.part"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, bytes, [:sync]),
         :ok <- File.rename(tmp, path) do
      {:ok, photo(dir, name)}
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, reason}
    end
  end

  @doc "Remove the photo with `id`. `:ok` when it is gone, was it there or not."
  @spec delete(Path.t(), String.t()) :: :ok
  def delete(dir, id) when is_binary(id) do
    for %{id: ^id, path: path} <- list(dir), do: File.rm(path)
    :ok
  end

  defp photo(dir, name) do
    case Regex.run(@name, name) do
      [_, id, width, height, _extension] ->
        %{
          id: id,
          name: name,
          path: Path.join(dir, name),
          width: String.to_integer(width),
          height: String.to_integer(height)
        }

      nil ->
        nil
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime
      {:error, _reason} -> 0
    end
  end
end
