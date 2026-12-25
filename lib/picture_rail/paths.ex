defmodule PictureRail.Paths do
  @moduledoc """
  Where Picture Rail keeps its files.

  What someone set or sent (the settings, the settings page's secret,
  uploaded photos) is under the data directory (`config :picture_rail,
  data_dir: ...`): `/root` on Nerves devices (the writable application
  partition), `tmp/data` in the project when running on the host.

  Everything the app writes by itself is under `memory_dir/0`, in memory on
  the frames: their storage wears out when it's written to all day.
  """

  @doc "The data directory."
  @spec data_dir() :: Path.t()
  def data_dir, do: Application.get_env(:picture_rail, :data_dir, "/root")

  @doc "The settings file, edited over SSH."
  @spec settings_file() :: Path.t()
  def settings_file, do: Path.join(data_dir(), "picture_rail.json")

  @doc "For what can be fetched or worked out again: the frames' `/tmp` is in memory."
  @spec memory_dir() :: Path.t()
  def memory_dir do
    Application.get_env(:picture_rail, :memory_dir) ||
      Path.join(System.tmp_dir!(), "picture_rail")
  end

  @doc "Where earlier versions kept downloaded photos and focuses, on the storage."
  @spec old_cache_dir() :: Path.t()
  def old_cache_dir, do: Path.join(data_dir(), "cache")

  @doc "Downloaded photos and Live Photo clips: a directory in it for each source."
  @spec photo_cache_dir() :: Path.t()
  def photo_cache_dir, do: Path.join(memory_dir(), "photos")

  @doc "The downloaded photos of the photo source of a `type`."
  @spec photo_cache_dir(String.t()) :: Path.t()
  def photo_cache_dir(type), do: Path.join(photo_cache_dir(), type)

  @doc "Photos uploaded from the settings web page (`PictureRail.Uploads`)."
  @spec uploads_dir() :: Path.t()
  def uploads_dir, do: Path.join(data_dir(), "uploads")

  @doc "What the slideshow worked out about photos (`PictureRail.PhotoLook`)."
  @spec focus_dir() :: Path.t()
  def focus_dir, do: Path.join(memory_dir(), "focus")

  @doc """
  Everywhere a photo source keeps photos. The renderer only opens files in
  these (`PictureRail.View.Config`): a source with a directory of its own
  has to add it, or its photos show as a red cross.
  """
  @spec photo_dirs() :: [Path.t()]
  def photo_dirs do
    cached = for type <- PictureRail.PhotoSource.types(), do: photo_cache_dir(type)
    [photo_cache_dir(), uploads_dir() | cached]
  end
end
