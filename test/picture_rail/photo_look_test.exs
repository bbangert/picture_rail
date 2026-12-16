defmodule PictureRail.PhotoLookTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PictureRail.{PhotoLayout, PhotoLook}

  @moduletag :tmp_dir

  @focus {:focus, {1280, 800}, :zoom}
  @face %{left: 0.5, top: 0.2, width: 0.1, height: 0.2}

  defp photo(w, h), do: %{id: "p", path: "/photos/p.jpg", width: w, height: h, clip: nil}

  # Tells the test what it's asked for, and finds one face and scores that
  # count the crops.
  defp opts(dir) do
    test = self()

    [
      dir: Path.join(dir, "backdrops"),
      saved: Path.join(dir, "focus"),
      draw: fn path, w, h ->
        send(test, {:drawn, path, w, h})
        :binary.copy(<<120, 170, 230, 255>>, w * h)
      end,
      faces: fn {_rgba, w, h} ->
        send(test, {:faces, w, h})
        [@face]
      end,
      scores: fn {_rgba, _w, _h}, crops ->
        send(test, {:scores, crops})
        Enum.map(1..length(crops), &(&1 / 1))
      end
    ]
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

  test "a backdrop is made from a tiny copy of the photo", %{tmp_dir: dir} do
    opts = opts(dir)
    assert %{backdrop: backdrop} = look = PhotoLook.look(photo(4000, 3000), [:backdrop], opts)
    assert map_size(look) == 1
    assert_received {:drawn, "/photos/p.jpg", 64, 48}
    refute_received {:faces, _, _}
    assert Path.dirname(backdrop) == opts[:dir]
    assert <<0x89, "PNG", _::binary-size(12), 32::32, 24::32, _::binary>> = File.read!(backdrop)
  end

  test "a focus has the faces, and scores for both ways to turn the frame", %{tmp_dir: dir} do
    assert %{focus: focus} = PhotoLook.look(photo(4000, 3000), [@focus], opts(dir))
    assert_received {:drawn, "/photos/p.jpg", 341, 256}
    assert_received {:faces, 341, 256}
    assert_received {:scores, crops}

    assert crops ==
             PhotoLayout.crops({4000, 3000}, {1280, 800}, :zoom) ++
               PhotoLayout.crops({4000, 3000}, {800, 1280}, :zoom)

    assert focus.faces == [@face]
    assert focus.landscape == Enum.map(1..25, &(&1 / 1))
    assert focus.portrait == Enum.map(26..50, &(&1 / 1))
  end

  test "a photo that needs no cutting one way has no scores for it", %{tmp_dir: dir} do
    assert %{focus: focus} = PhotoLook.look(photo(1600, 1000), [@focus], opts(dir))
    assert focus.landscape == [] and length(focus.portrait) == 25
  end

  test "the copy of a wide panorama stays small", %{tmp_dir: dir} do
    PhotoLook.look(photo(10_000, 1_000), [@focus], opts(dir))
    assert_received {:drawn, _, 1024, 102}
  end

  test "a focus is worked out once, for each screen and mode", %{tmp_dir: dir} do
    first = PhotoLook.look(photo(4000, 3000), [@focus], opts(dir))
    assert_received {:drawn, _, _, _}
    assert PhotoLook.look(photo(4000, 3000), [@focus], opts(dir)) == first
    refute_received {:drawn, _, _, _}

    PhotoLook.look(photo(4000, 3000), [{:focus, {1280, 800}, :blur}], opts(dir))
    assert_received {:drawn, _, _, _}

    # a broken file is written again
    for file <- File.ls!(Path.join(dir, "focus")),
        do: File.write!(Path.join([dir, "focus", file]), "{")

    assert PhotoLook.look(photo(4000, 3000), [@focus], opts(dir)) == first
    assert_received {:drawn, _, _, _}
    assert PhotoLook.look(photo(4000, 3000), [@focus], opts(dir)) == first
    refute_received {:drawn, _, _, _}
  end

  test "either the faces or the scores will do, but aren't saved", %{tmp_dir: dir} do
    broken = fn _ -> raise "no program" end

    log =
      capture_log(fn ->
        opts = Keyword.put(opts(dir), :faces, broken)
        assert %{focus: focus} = PhotoLook.look(photo(4, 3), [@focus], opts)
        assert Enum.sort(Map.keys(focus)) == [:landscape, :portrait]

        opts = Keyword.put(opts(dir), :scores, fn _, _ -> raise "no program" end)
        assert PhotoLook.look(photo(4, 3), [@focus], opts) == %{focus: %{faces: [@face]}}
      end)

    assert log =~ "couldn't look at /photos/p.jpg: no program"
    refute File.exists?(Path.join(dir, "focus"))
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
    opts = opts(dir)
    paths = for _ <- 1..7, do: PhotoLook.look(photo(4, 3), [:backdrop], opts).backdrop
    assert Enum.uniq(paths) == paths
    assert length(File.ls!(opts[:dir])) == 5
    assert File.exists?(List.last(paths))
  end

  test "a photo it can't look at has nothing to go by", %{tmp_dir: dir} do
    opts = Keyword.put(opts(dir), :draw, fn _, _, _ -> raise "no such photo" end)
    assert PhotoLook.look(photo(nil, nil), [@focus], opts) == %{}
    assert PhotoLook.look(photo(4, 3), [], opts) == %{}

    log =
      capture_log(fn -> assert PhotoLook.look(photo(4, 3), [@focus, :backdrop], opts) == %{} end)

    assert log =~ "couldn't look at /photos/p.jpg: no such photo"
  end
end
