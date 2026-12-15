defmodule PictureRail.UploadsTest do
  use ExUnit.Case, async: true

  import PictureRail.TestImages

  alias PictureRail.Uploads

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    %{dir: Path.join(tmp, "uploads"), incoming: Path.join(tmp, "incoming")}
  end

  defp incoming(ctx, bytes) do
    File.write!(ctx.incoming, bytes)
    ctx.incoming
  end

  test "a photo is kept under its hash and size; the same one twice is kept once", ctx do
    assert Uploads.list(ctx.dir) == []

    assert {:ok, photo} = Uploads.add(ctx.dir, incoming(ctx, jpeg(1920, 1080)))
    assert %{width: 1920, height: 1080} = photo
    assert photo.name =~ ~r/\A[0-9a-f]{16}-1920x1080\.jpg\z/
    assert photo.name == "#{photo.id}-1920x1080.jpg"
    assert File.read!(photo.path) == jpeg(1920, 1080)

    assert {:ok, ^photo} = Uploads.add(ctx.dir, incoming(ctx, jpeg(1920, 1080)))
    assert Uploads.list(ctx.dir) == [photo]

    assert {:ok, png} = Uploads.add(ctx.dir, incoming(ctx, png(800, 1280)))
    assert Path.extname(png.name) == ".png"

    assert ctx.dir |> Uploads.list() |> Enum.map(& &1.id) |> Enum.sort() ==
             Enum.sort([photo.id, png.id])

    # nothing but the photos is left in the directory
    assert ctx.dir |> File.ls!() |> Enum.sort() == Enum.sort([photo.name, png.name])
  end

  test "what isn't a JPEG or PNG, or is too big, is refused", ctx do
    assert Uploads.add(ctx.dir, incoming(ctx, "<html></html>")) == {:error, :not_an_image}
    assert Uploads.add(ctx.dir, incoming(ctx, "")) == {:error, :not_an_image}

    edge = Uploads.max_edge() + 1
    assert Uploads.add(ctx.dir, incoming(ctx, jpeg(edge, 10))) == {:error, :too_big}
    assert Uploads.add(ctx.dir, incoming(ctx, png(10, edge))) == {:error, :too_big}

    padded = jpeg(10, 10, :binary.copy(<<0>>, Uploads.max_bytes()))
    assert Uploads.add(ctx.dir, incoming(ctx, padded)) == {:error, :too_big}

    assert Uploads.add(ctx.dir, Path.join(ctx.dir, "missing")) == {:error, :enoent}
    assert Uploads.list(ctx.dir) == []
  end

  test "the directory holds only so many photos", ctx do
    File.mkdir_p!(ctx.dir)

    for n <- 1..Uploads.max_photos() do
      id = n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(16, "0")
      File.write!(Path.join(ctx.dir, "#{id}-10x10.jpg"), "")
    end

    assert Uploads.add(ctx.dir, incoming(ctx, jpeg(10, 10))) == {:error, :full}

    # one that's already there is still fine
    [%{id: id} | _] = Uploads.list(ctx.dir)
    Uploads.delete(ctx.dir, id)
    assert {:ok, photo} = Uploads.add(ctx.dir, incoming(ctx, jpeg(10, 10)))
    assert {:ok, ^photo} = Uploads.add(ctx.dir, incoming(ctx, jpeg(10, 10)))
  end

  test "fetch gives only stored photos, by their own names", ctx do
    {:ok, photo} = Uploads.add(ctx.dir, incoming(ctx, jpeg(640, 480)))
    File.write!(Path.join(ctx.dir, "notes.txt"), "not a photo")

    assert Uploads.fetch(ctx.dir, photo.name) == photo

    for name <- ["notes.txt", "../incoming", "/etc/passwd", "", photo.id, photo.name <> ".part"] do
      assert Uploads.fetch(ctx.dir, name) == nil
    end

    # the right shape, but no such file
    assert Uploads.fetch(ctx.dir, "0000000000000000-1x1.jpg") == nil
  end

  test "delete removes a photo, and is fine with one that's gone", ctx do
    {:ok, one} = Uploads.add(ctx.dir, incoming(ctx, jpeg(640, 480, "one")))
    {:ok, two} = Uploads.add(ctx.dir, incoming(ctx, jpeg(640, 480, "two")))

    assert Uploads.delete(ctx.dir, one.id) == :ok
    assert Uploads.list(ctx.dir) == [two]
    assert Uploads.delete(ctx.dir, one.id) == :ok
    assert Uploads.delete(ctx.dir, "../" <> two.name) == :ok
    assert Uploads.list(ctx.dir) == [two]
  end
end
