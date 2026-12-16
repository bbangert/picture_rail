defmodule PictureRail.PhotoLookTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PictureRail.PhotoLook

  @moduletag :tmp_dir

  @sky {120, 170, 230}
  # light to dark
  @skin [{255, 219, 172}, {198, 134, 66}, {141, 85, 36}, {75, 45, 30}]

  # A plain picture with a spot (`cols` x `rows`) of another colour.
  defp picture(w, h, cols, rows, colour) do
    for y <- 0..(h - 1) do
      Enum.map(0..(w - 1), &if(&1 in cols and y in rows, do: colour, else: @sky))
    end
  end

  defp photo(w, h), do: %{id: "p", path: "/photos/p.jpg", width: w, height: h, clip: nil}

  defp top(scores), do: scores |> Enum.with_index() |> Enum.max() |> elem(1)

  test "the focus is where skin is, whatever its tone" do
    for colour <- @skin do
      focus = 40 |> picture(30, 28..33, 4..9, colour) |> PhotoLook.focus()
      assert length(focus.cols) == 40 and length(focus.rows) == 30
      assert top(focus.cols) in 27..34, "#{inspect(colour)}"
      assert top(focus.rows) in 3..10, "#{inspect(colour)}"
    end
  end

  test "a wall of a skin colour isn't taken for skin" do
    wall = {240, 208, 165}
    rows = picture(40, 30, 10..30, 18..26, {190, 120, 70})

    rows =
      for {row, y} <- Enum.with_index(rows),
          do: if(y < 12, do: List.duplicate(wall, 40), else: row)

    focus = PhotoLook.focus(rows)
    assert top(focus.rows) in 17..27
    assert Enum.sum(Enum.take(focus.rows, 11)) < Enum.sum(Enum.slice(focus.rows, 18..26)) / 2
  end

  test "detail counts as well" do
    rows =
      for y <- 0..29,
          do:
            for(
              x <- 0..39,
              do: if(x < 8 and rem(x + y, 2) == 0, do: {0, 0, 0}, else: {128, 128, 128})
            )

    assert top(PhotoLook.focus(rows).cols) < 9
  end

  test "the backdrop is small, dark and smooth" do
    half =
      for _ <- 1..48, do: List.duplicate({0, 0, 0}, 32) ++ List.duplicate({255, 255, 255}, 32)

    rows = PhotoLook.backdrop(half)
    assert length(rows) == 24 and length(hd(rows)) == 32

    greys = for {v, v, v} <- hd(rows), do: v
    assert Enum.max(greys) <= 128
    steps = Enum.zip_with(tl(greys), greys, &(&1 - &2))
    assert Enum.min(steps) >= 0 and Enum.max(steps) < 45
  end

  test "looks at a small copy of the photo", %{tmp_dir: dir} do
    test = self()

    draw = fn path, w, h ->
      send(test, {:drawn, path, w, h})
      picture(w, h, 48..56, 8..16, hd(@skin))
    end

    face = %{left: 0.5, top: 0.2, width: 0.1, height: 0.2}

    faces = fn path, w, h ->
      send(test, {:searched, path, w, h})
      [face]
    end

    opts = [dir: Path.join(dir, "out"), draw: draw, faces: faces]

    assert %{focus: focus, backdrop: backdrop} =
             PhotoLook.look(photo(4000, 3000), [:focus, :backdrop], opts)

    # once, for both
    assert_received {:drawn, "/photos/p.jpg", 64, 48}
    refute_received {:drawn, _, _, _}
    assert_received {:searched, "/photos/p.jpg", 320, 240}
    assert focus.faces == [face]

    assert length(focus.cols) == 64 and length(focus.rows) == 48
    assert top(focus.cols) in 47..57
    assert top(focus.rows) in 7..17

    assert Path.dirname(backdrop) == opts[:dir]
    assert <<0x89, "PNG", _::binary-size(12), 32::32, 24::32, _::binary>> = File.read!(backdrop)

    assert Map.keys(PhotoLook.look(photo(3000, 4000), [:focus], opts)) == [:focus]
    assert_received {:drawn, _, 48, 64}
    assert_received {:searched, _, 240, 320}

    # the backdrop needs no faces
    PhotoLook.look(photo(3000, 4000), [:backdrop], opts)
    refute_received {:searched, _, _, _}
  end

  test "without the faces it goes by the rest" do
    opts = [
      draw: fn _, w, h -> picture(w, h, 1..2, 1..2, @sky) end,
      faces: fn _, _, _ -> raise "no program" end
    ]

    log =
      capture_log(fn ->
        assert %{focus: focus} = PhotoLook.look(photo(4, 3), [:focus], opts)
        refute Map.has_key?(focus, :faces)
      end)

    assert log =~ "no faces from /photos/p.jpg: no program"
  end

  test "the backdrop is a PNG with the right pixels" do
    png = PhotoLook.png([[{1, 2, 3}, {4, 5, 6}], [{7, 8, 9}, {10, 11, 12}]])
    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, rest::binary>> = png

    assert [{"IHDR", <<2::32, 2::32, 8, 2, 0, 0, 0>>}, {"IDAT", data}, {"IEND", ""}] =
             chunks(rest)

    assert :zlib.uncompress(data) == <<0, 1, 2, 3, 4, 5, 6, 0, 7, 8, 9, 10, 11, 12>>
  end

  defp chunks(<<>>), do: []

  defp chunks(<<size::32, type::binary-size(4), data::binary-size(size), crc::32, rest::binary>>) do
    assert crc == :erlang.crc32(type <> data)
    [{type, data} | chunks(rest)]
  end

  test "keeps the last few backdrops only", %{tmp_dir: dir} do
    opts = [dir: Path.join(dir, "out"), draw: fn _, w, h -> picture(w, h, 1..2, 1..2, @sky) end]
    paths = for _ <- 1..7, do: PhotoLook.look(photo(4, 3), [:backdrop], opts).backdrop
    assert Enum.uniq(paths) == paths
    assert length(File.ls!(opts[:dir])) == 5
    assert File.exists?(List.last(paths))
  end

  test "a photo it can't look at has nothing to go by", %{tmp_dir: dir} do
    opts = [dir: dir, draw: fn _, _, _ -> raise "no such photo" end]
    assert PhotoLook.look(photo(nil, nil), [:focus], opts) == %{}
    assert PhotoLook.look(photo(4, 3), [], opts) == %{}

    log = capture_log(fn -> assert PhotoLook.look(photo(4, 3), [:focus], opts) == %{} end)
    assert log =~ "couldn't look at /photos/p.jpg: no such photo"
  end
end
