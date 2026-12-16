defmodule PictureRail.PhotoLook do
  @moduledoc """
  What the slideshow works out from a photo's pixels before showing it:

    * `:focus` - where the photo is worth looking at, for cutting off the
      rest (`PictureRail.PhotoLayout`): `%{faces: [...], cols: [...], rows: [...]}`.
      `faces` are the ones `PictureRail.Faces` finds. `cols` and `rows` say
      how much there is to see in each column and row of a small copy, for
      photos without faces and for what to keep besides them. Fine detail,
      strong colours, and colours in the range of human skin (of any tone:
      they differ in brightness far more than in hue) count, unless they're
      like those along the top edge, which is a wall more often than a person.
    * `:backdrop` - a tiny, blurred and darkened copy as a PNG file, which
      fills the screen behind a photo that doesn't. The renderer smooths it
      further as it stretches it.

  They come from a copy of the photo at most 64 pixels wide or high, and the
  faces from one of 320, drawn by Emerge's off-screen renderer. On the
  PF1007L that takes about 250 ms each for a 3-megapixel photo, and finding
  the faces half a second, so a second in all. When it fails, the photo is shown without them.
  """
  # not `use Emerge.UI`, whose `max` and `min` are for sizes
  import Emerge.UI, only: [el: 2, none: 0]
  import Emerge.UI.Size, only: [height: 1, px: 1, width: 1]

  alias Emerge.UI.Background

  require Logger

  @size 64
  @face_size 320
  @keep 5
  @darken 0.5

  @type focus :: %{
          optional(:faces) => [PictureRail.Faces.face()],
          cols: [float()],
          rows: [float()]
        }
  @type t :: %{optional(:focus) => focus(), optional(:backdrop) => Path.t()}
  @typep pixel :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @doc "Where backdrops go: in memory on the frames, whose `/tmp` is."
  @spec dir() :: Path.t()
  def dir, do: Path.join([System.tmp_dir!(), "picture_rail", "backdrops"])

  @doc """
  Look at a photo, for the parts in `wanted` (`:focus`, `:backdrop`). Takes
  a while: see above. `opts` has `:dir` (for `dir/0`) and `:draw`, the
  function that draws the small copy (the file, its width and its height to
  rows of `{r, g, b}`), and `:faces`, the one that finds the faces (the same
  to a list of them), for tests.
  """
  @spec look(PictureRail.PhotoSource.photo(), [:focus | :backdrop], keyword()) :: t()
  def look(photo, wanted, opts \\ [])

  def look(%{path: path, width: w, height: h}, [_ | _] = wanted, opts)
      when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    draw = Keyword.get(opts, :draw, &draw/3)
    dir = Keyword.get_lazy(opts, :dir, &dir/0)
    {small_w, small_h} = within(w, h, @size)
    rows = draw.(path, small_w, small_h)

    wanted
    |> Map.new(&part(&1, rows, dir))
    |> add_faces(path, within(w, h, @face_size), Keyword.get(opts, :faces, &faces/3))
  rescue
    error ->
      Logger.warning("Slideshow: couldn't look at #{path}: #{Exception.message(error)}")
      %{}
  end

  def look(_photo, _wanted, _opts), do: %{}

  defp within(w, h, size) do
    scale = size / max(w, h)
    {max(round(w * scale), 4), max(round(h * scale), 4)}
  end

  # Without the faces, the rest still tells where to look.
  defp add_faces(%{focus: focus} = look, path, {w, h}, find) do
    %{look | focus: Map.put(focus, :faces, find.(path, w, h))}
  rescue
    error ->
      Logger.warning("Slideshow: no faces from #{path}: #{Exception.message(error)}")
      look
  end

  defp add_faces(look, _path, _size, _find), do: look

  defp faces(path, w, h), do: path |> pixels(w, h) |> PictureRail.Faces.find(w, h)

  defp part(:focus, rows, _dir), do: {:focus, focus(rows)}
  defp part(:backdrop, rows, dir), do: {:backdrop, write(backdrop(rows), dir)}

  defp draw(path, w, h) do
    rgb = for <<r, g, b, _a <- pixels(path, w, h)>>, do: {r, g, b}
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

  @doc false
  @spec focus([[pixel()]]) :: focus()
  def focus(rows) do
    lumas = Enum.map(rows, fn row -> Enum.map(row, &luma/1) end)
    # the row above and below each; the edge rows are their own neighbours
    above = [hd(lumas) | lumas]
    below = tl(lumas) ++ [List.last(lumas)]

    background = average(hd(rows))

    scores =
      [rows, lumas, above, below]
      |> Enum.zip_with(fn [row, luma, up, down] ->
        row_scores(row, luma, up, down, background)
      end)

    %{
      cols: Enum.zip_with(scores, &Enum.sum/1),
      rows: Enum.map(scores, &Enum.sum/1)
    }
  end

  defp row_scores(row, luma, up, down, background) do
    left = [hd(luma) | luma]
    right = tl(luma) ++ [List.last(luma)]

    Enum.zip_with([row, luma, left, right, up, down], fn [rgb, y, l, r, u, d] ->
      detail = min(abs(4 * y - l - r - u - d) / 255, 1.0)
      detail + skin(rgb, y) * apart(rgb, background) + 0.2 * saturation(rgb)
    end)
  end

  defp luma({r, g, b}), do: 0.299 * r + 0.587 * g + 0.114 * b

  # The usual bounds for skin in YCbCr, which leave brightness out of it.
  defp skin({r, _g, b}, y) when y > 20 do
    cb = 128 + 0.564 * (b - y)
    cr = 128 + 0.713 * (r - y)
    if cb >= 77 and cb <= 127 and cr >= 133 and cr <= 173, do: 0.6, else: 0.0
  end

  defp skin(_rgb, _y), do: 0.0

  defp average(row) do
    n = length(row)
    {r, g, b} = Enum.reduce(row, fn {r, g, b}, {r0, g0, b0} -> {r0 + r, g0 + g, b0 + b} end)
    {r / n, g / n, b / n}
  end

  # How different a colour is from the top edge's, 0 to 1: a beige wall or a
  # wooden ceiling passes for skin, but goes on to the top.
  defp apart({r1, g1, b1}, {r2, g2, b2}),
    do: min((abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2)) / 150, 1.0)

  defp saturation({r, g, b}) do
    case max(r, max(g, b)) do
      0 -> 0.0
      most -> (most - min(r, min(g, b))) / 255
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
