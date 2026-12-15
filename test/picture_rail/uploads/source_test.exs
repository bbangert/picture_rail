defmodule PictureRail.Uploads.SourceTest do
  use ExUnit.Case, async: true

  import PictureRail.TestImages

  alias PictureRail.{PhotoSource, Uploads}
  alias PictureRail.Uploads.Source

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    %{dir: Path.join(tmp, "uploads"), incoming: Path.join(tmp, "incoming")}
  end

  defp add(ctx, seed) do
    File.write!(ctx.incoming, jpeg(1920, 1080, seed))
    {:ok, photo} = Uploads.add(ctx.dir, ctx.incoming)
    photo
  end

  defp start(ctx, opts \\ []) do
    test = self()
    notify = fn stats -> send(test, {:stats, stats}) end
    start_supervised!({Source, [dir: ctx.dir, notify: notify] ++ opts})
  end

  defp take(source, count),
    do:
      for(
        _ <- 1..count,
        do:
          (
            {:ok, photo} = Source.next(source)
            photo.id
          )
      )

  test "it's a photo source with nothing to set up" do
    assert Source.type() == "uploads"
    assert Source.label() == "Uploads"
    assert Source.fields() == []
    assert Source.validate(%{}) == {:ok, %{}}
    assert {:error, _} = Source.choices("albums", %{})
    assert Source.check(%{}) == :ok
    assert Source in PhotoSource.sources()
    assert PhotoSource.module_for("uploads") == {:ok, Source}
  end

  test "with nothing uploaded it says so", ctx do
    source = start(ctx)

    assert_receive {:stats, %{status: :empty, photos: 0}}
    assert Source.next(source) == :none
    assert Source.stats(source).status == :empty
    assert Source.status_message(:empty) =~ "No photos yet"
    assert Source.status_message(:online) == nil
  end

  test "every photo is shown once per pass, as the slideshow takes them", ctx do
    photos = for seed <- ~w(a b c d), do: add(ctx, seed)
    ids = photos |> Enum.map(& &1.id) |> Enum.sort()
    source = start(ctx)

    assert_receive {:stats, %{status: :online, photos: 4, ready: 4, downloading?: false}}

    assert {:ok, first} = Source.next(source)
    assert %{width: 1920, height: 1080, clip: nil} = first
    assert first.path == Enum.find(photos, &(&1.id == first.id)).path

    first_pass = [first.id | take(source, 3)]
    assert Enum.sort(first_pass) == ids

    second_pass = take(source, 4)
    assert Enum.sort(second_pass) == ids
    # a new pass doesn't open with the photo on screen
    assert hd(second_pass) != List.last(first_pass)
  end

  test "a new photo is shown next; a removed one isn't shown again", ctx do
    for seed <- ~w(a b c), do: add(ctx, seed)
    source = start(ctx)
    assert_receive {:stats, %{photos: 3}}
    [_shown] = take(source, 1)

    new = add(ctx, "new")
    GenServer.cast(source, :changed)
    assert_receive {:stats, %{photos: 4}}
    assert {:ok, %{id: id}} = Source.next(source)
    assert id == new.id

    for photo <- Uploads.list(ctx.dir), photo.id != new.id, do: Uploads.delete(ctx.dir, photo.id)
    GenServer.cast(source, :changed)
    assert_receive {:stats, %{photos: 1}}
    assert take(source, 3) == [new.id, new.id, new.id]

    Uploads.delete(ctx.dir, new.id)
    GenServer.cast(source, :changed)
    assert_receive {:stats, %{status: :empty, photos: 0}}
    assert Source.next(source) == :none
  end

  test "a file removed without a word is skipped", ctx do
    one = add(ctx, "one")
    two = add(ctx, "two")
    source = start(ctx)
    assert_receive {:stats, %{photos: 2}}

    File.rm!(one.path)
    assert take(source, 2) == [two.id, two.id]
    assert Source.stats(source).photos == 1
  end

  test "changed/1 reaches the running source through the registry", ctx do
    registry = :"registry_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: registry})

    # nothing running: nothing to tell
    assert Source.changed(registry) == :ok

    start(ctx, name: {:via, Registry, {registry, :active, Source}})
    assert_receive {:stats, %{photos: 0}}

    add(ctx, "new")
    assert Source.changed(registry) == :ok
    assert_receive {:stats, %{status: :online, photos: 1}}
    assert {:ok, _photo} = PhotoSource.next(registry)
  end
end
