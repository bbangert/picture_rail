defmodule PictureRail.PathsTest do
  use ExUnit.Case, async: true

  alias PictureRail.HA.Picture
  alias PictureRail.Paths
  alias PictureRail.PhotoLook

  # The frames' storage wears out: only what someone set or sent goes there.
  test "what the app writes by itself stays out of the data directory" do
    for dir <- [Paths.photo_cache_dir(), Paths.focus_dir(), PhotoLook.dir(), Picture.dir()] do
      assert String.starts_with?(dir, System.tmp_dir!())
      refute String.starts_with?(dir, Paths.data_dir())
    end
  end
end
