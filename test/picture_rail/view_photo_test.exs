defmodule PictureRail.ViewPhotoTest do
  use ExUnit.Case, async: true

  alias PictureRail.View

  @photo %{path: "/photos/p.jpg", width: 1000, height: 1000}
  @screen {1280, 800}

  defp attrs(photo, screen, mode), do: inspect(View.photo_attrs(photo, screen, mode))

  test "a whole photo is one background, and so is one of unknown size" do
    assert [_] = View.photo_attrs(@photo, @screen, :whole)
    assert attrs(@photo, @screen, :whole) =~ ":contain"
    assert [_] = View.photo_attrs(%{@photo | width: nil}, @screen, :zoom)
    assert attrs(%{@photo | width: nil}, @screen, :zoom) =~ ":cover"
    assert attrs(@photo, nil, :blur) =~ ":contain"
  end

  test "a laid out photo is in front of its backdrop, with blurred edges only" do
    photo = Map.put(@photo, :backdrop, "/tmp/b.png")
    assert [_backdrop, {:behind, _photo}] = View.photo_attrs(photo, @screen, :blur)
    assert attrs(photo, @screen, :blur) =~ "/tmp/b.png"
    assert [{:behind, _photo}] = View.photo_attrs(photo, @screen, :zoom)
    assert [{:behind, _photo}] = View.photo_attrs(@photo, @screen, :blur)
  end
end
