defmodule PictureRail.PathsTest do
  use ExUnit.Case, async: true

  alias PictureRail.HA.Picture
  alias PictureRail.Paths
  alias PictureRail.PhotoLook

  # The frames' storage wears out: only what someone set or sent goes there.
  test "what the app writes by itself goes to memory, the rest to the storage" do
    for dir <- [Paths.photo_cache_dir(), Paths.focus_dir(), PhotoLook.dir(), Picture.dir()],
        do: assert(Path.dirname(dir) == Paths.memory_dir())

    for path <- [Paths.settings_file(), Paths.uploads_dir()],
        do: assert(Path.dirname(path) == Paths.data_dir())
  end
end
