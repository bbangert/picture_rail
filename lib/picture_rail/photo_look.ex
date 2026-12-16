defmodule PictureRail.PhotoLook do
  @moduledoc """
  What the slideshow works out from a photo's pixels before showing it:

    * `:focus` - what to keep when some of it is cut off
      (`t:PictureRail.PhotoLayout.focus/0`): where its faces are, and how good
      the parts that could stay look, both from `PictureRail.Vision`. It's for
      a screen of a certain shape and a mode, and covers both ways the
      frame can be turned.
    * `:backdrop` - a tiny, blurred and darkened copy as a PNG file, which
      fills the screen behind a photo that doesn't. The renderer smooths it
      further as it stretches it.

  They come from small copies of the photo, drawn by Emerge's off-screen
  renderer. On the PF1007L a backdrop takes about a quarter of a second, and
  a focus two seconds. So the focus is saved, and worked out once for each
  photo, however often it comes round. When something fails, the photo is
  shown without it.
  """
  # not `use Emerge.UI`, whose `max` and `min` are for sizes
  import Emerge.UI, only: [el: 2, none: 0]
  import Emerge.UI.Size, only: [height: 1, px: 1, width: 1]

  alias Emerge.UI.Background
  alias PictureRail.{PhotoLayout, Vision}

  require Logger

  # The longer side of the copy for the backdrop.
  @size 64
  # The shorter side of the one for the focus, which GAIC was made for, and
  # the most the longer side can be.
  @focus_size 256
  @focus_longest 1024
  @keep 5
  @darken 0.5
  # A saved focus takes about a kilobyte.
  @saved 2_000

  @type wanted :: {:focus, PhotoLayout.screen(), :zoom | :blur} | :backdrop
  @type t :: %{optional(:focus) => PhotoLayout.focus(), optional(:backdrop) => Path.t()}
  @typep pixel :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @doc "Where backdrops go: in memory on the frames, whose `/tmp` is."
  @spec dir() :: Path.t()
  def dir, do: Path.join([System.tmp_dir!(), "picture_rail", "backdrops"])

  @doc """
  Look at a photo, for the parts in `wanted`. Takes a while: see above.
  `opts` are for tests: `:dir` (for `dir/0`), `:saved` (where focuses are
  saved), `:draw` (draws the small copies: the file, a width and a height to
  RGBA pixels), and `:faces` and `:scores` (for those of
  `PictureRail.Vision`).
  """
  @spec look(PictureRail.PhotoSource.photo(), [wanted()], keyword()) :: t()
  def look(photo, wanted, opts \\ [])

  def look(%{width: w, height: h} = photo, wanted, opts)
      when is_integer(w) and is_integer(h) and w > 0 and h > 0,
      do: wanted |> Enum.flat_map(&try_part(&1, photo, opts)) |> Map.new()

  def look(_photo, _wanted, _opts), do: %{}

  # Nothing, or the part found.
  defp try_part(part, photo, opts) do
    [part(part, photo, opts)]
  rescue
    error -> failed(photo.path, error, [])
  end

  defp failed(path, error, result) do
    Logger.warning("Slideshow: couldn't look at #{path}: #{Exception.message(error)}")
    result
  end

  defp part(:backdrop, %{path: path, width: w, height: h}, opts) do
    {_rgba, small_w, _h} = picture = draw(path, scaled(w, h, @size / max(w, h)), opts)
    dir = Keyword.get_lazy(opts, :dir, &dir/0)
    {:backdrop, picture |> rows(small_w) |> backdrop() |> write(dir)}
  end

  defp part({:focus, screen, mode}, photo, opts) do
    file = saved_file(photo, screen, mode, opts)

    case read_focus(file) do
      {:ok, focus} ->
        {:focus, focus}

      :error ->
        focus = focus(photo, screen, mode, opts)
        # with something missing it's worth another try next time
        if map_size(focus) == 3, do: save_focus(file, focus)
        {:focus, focus}
    end
  end

  defp draw(path, {w, h}, opts),
    do: {Keyword.get(opts, :draw, &pixels/3).(path, w, h), w, h}

  defp scaled(w, h, scale), do: {max(round(w * scale), 4), max(round(h * scale), 4)}

  defp rows({rgba, _w, _h}, w) do
    rgb = for <<r, g, b, _a <- rgba>>, do: {r, g, b}
    Enum.chunk_every(rgb, w)
  end

  # Emerge has no public way to draw a tree off screen (its renderer's own
  # module does); a version without it ends up in the rescue above.
  defp pixels(path, w, h) do
    tree = el([width(px(w)), height(px(h)), Background.image({:path, path}, fit: :cover)], none())

    opts = [
      otp_app: :picture_rail,
      width: w,
      height: h,
      asset_mode: :await,
      assets: [runtime_paths: [enabled: true, allowlist: [Path.dirname(path)]]]
    ]

    EmergeSkia.TreeRenderer.render_to_pixels(tree, opts, 5_000)
  end

  # -- Focus --

  # Both networks at once, as the frames have cores to spare.
  defp focus(%{path: path, width: w, height: h}, {long, short}, mode, opts) do
    scale = min(@focus_size / min(w, h), @focus_longest / max(w, h))
    picture = draw(path, scaled(w, h, scale), opts)
    landscape = PhotoLayout.crops({w, h}, {long, short}, mode)
    portrait = PhotoLayout.crops({w, h}, {short, long}, mode)
    faces = Keyword.get(opts, :faces, &Vision.faces/1)
    scores = Keyword.get(opts, :scores, &Vision.scores/2)

    find = fn -> %{faces: faces.(picture)} end

    score = fn ->
      {landscape, portrait} =
        picture |> scores.(landscape ++ portrait) |> Enum.split(length(landscape))

      %{landscape: landscape, portrait: portrait}
    end

    [find, score]
    |> Task.async_stream(&attempt(path, &1), timeout: :infinity)
    |> Enum.reduce(%{}, fn {:ok, found}, focus -> Map.merge(focus, found) end)
  end

  # One of them still helps without the other.
  defp attempt(path, fun) do
    fun.()
  rescue
    error -> failed(path, error, %{})
  end

  # A photo's file is named after its contents, so this never goes stale.
  defp saved_file(%{path: path}, {w, h}, mode, opts) do
    dir = Keyword.get_lazy(opts, :saved, &PictureRail.Paths.focus_dir/0)
    Path.join(dir, "#{Path.basename(path)}-#{w}x#{h}-#{mode}.json")
  end

  defp read_focus(file) do
    with {:ok, json} <- File.read(file),
         {:ok, %{"faces" => faces, "landscape" => landscape, "portrait" => portrait}}
         when is_list(faces) and is_list(landscape) and is_list(portrait) <- Jason.decode(json) do
      {:ok, %{faces: Enum.map(faces, &face/1), landscape: landscape, portrait: portrait}}
    else
      _ -> :error
    end
  end

  defp face(%{"left" => left, "top" => top, "width" => width, "height" => height}),
    do: %{left: left, top: top, width: width, height: height}

  # A full disk only means it's worked out again.
  defp save_focus(file, focus) do
    dir = Path.dirname(file)
    part = file <> ".part"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(part, Jason.encode!(focus)),
         :ok <- File.rename(part, file),
         {:ok, names} when length(names) > @saved <- File.ls(dir) do
      names
      |> Enum.map(&Path.join(dir, &1))
      |> Enum.sort_by(&modified/1)
      |> Enum.take(div(@saved, 10))
      |> Enum.each(&File.rm/1)
    end
  end

  defp modified(file) do
    case File.stat(file, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      _ -> 0
    end
  end

  # -- Backdrop --

  @doc false
  # The blurred, darkened copy, at half the thumbnail's size.
  @spec backdrop([[pixel()]]) :: [[pixel()]]
  def backdrop(rows) do
    rows
    |> halve()
    |> Enum.map(&halve_row/1)
    |> blur()
    |> transpose()
    |> blur()
    |> transpose()
    |> Enum.map(fn row -> Enum.map(row, &darken/1) end)
  end

  defp halve(rows) do
    rows
    |> Enum.chunk_every(2, 2, :discard)
    |> Enum.map(fn [a, b] -> Enum.zip_with(a, b, &mix/2) end)
  end

  defp halve_row(row),
    do: row |> Enum.chunk_every(2, 2, :discard) |> Enum.map(fn [a, b] -> mix(a, b) end)

  defp mix({r1, g1, b1}, {r2, g2, b2}), do: {(r1 + r2) / 2, (g1 + g2) / 2, (b1 + b2) / 2}

  defp darken({r, g, b}), do: {round(r * @darken), round(g * @darken), round(b * @darken)}

  defp transpose(rows), do: Enum.zip_with(rows, & &1)

  defp blur(rows), do: Enum.map(rows, &(&1 |> smooth() |> smooth() |> smooth() |> smooth()))

  # Each pixel with its neighbours, 1:2:1.
  defp smooth([first | rest] = row) do
    right = rest ++ [List.last(row)]

    Enum.zip_with([[first | row], row, right], fn [{r1, g1, b1}, {r2, g2, b2}, {r3, g3, b3}] ->
      {(r1 + 2 * r2 + r3) / 4, (g1 + 2 * g2 + g3) / 4, (b1 + 2 * b2 + b3) / 4}
    end)
  end

  # A new file each time, as Emerge keeps decoded images by path. The
  # photo fading out still needs its own, so a few stay.
  defp write(rows, dir) do
    File.mkdir_p!(dir)
    name = "#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}.png"
    path = Path.join(dir, name)
    File.write!(path, png(rows))

    dir
    |> File.ls!()
    |> Enum.sort_by(&created/1, :desc)
    |> Enum.drop(@keep)
    |> Enum.each(&File.rm(Path.join(dir, &1)))

    path
  end

  defp created(name) do
    case Integer.parse(name) do
      {ms, _rest} -> ms
      :error -> 0
    end
  end

  @doc false
  @spec png([[pixel()]]) :: binary()
  def png([row | _] = rows) do
    data =
      for row <- rows,
          into: <<>>,
          do: <<0, for({r, g, b} <- row, into: <<>>, do: <<r, g, b>>)::binary>>

    header = <<length(row)::32, length(rows)::32, 8, 2, 0, 0, 0>>

    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <>
      chunk("IHDR", header) <> chunk("IDAT", :zlib.compress(data)) <> chunk("IEND", "")
  end

  defp chunk(type, data),
    do: <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32([type, data])::32>>
end
