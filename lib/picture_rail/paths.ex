defmodule PictureRail.Paths do
  @moduledoc """
  Where Picture Rail keeps its settings and caches.

  Everything lives under the data directory (`config :picture_rail,
  data_dir: ...`): `/root` on Nerves devices (the writable application
  partition), `tmp/data` in the project when running on the host.
  """

  @doc "The data directory."
  @spec data_dir() :: Path.t()
  def data_dir, do: Application.get_env(:picture_rail, :data_dir, "/root")

  @doc "The settings file, edited over SSH."
  @spec settings_file() :: Path.t()
  def settings_file, do: Path.join(data_dir(), "picture_rail.json")

  @doc "Downloaded photos and Live Photo clips."
  @spec photo_cache_dir() :: Path.t()
  def photo_cache_dir, do: Path.join([data_dir(), "cache", "photos"])

  @doc "Photos downloaded from iCloud shared albums."
  @spec icloud_cache_dir() :: Path.t()
  def icloud_cache_dir, do: Path.join([data_dir(), "cache", "icloud"])

  @doc "Photos uploaded from the settings web page (`PictureRail.Uploads`)."
  @spec uploads_dir() :: Path.t()
  def uploads_dir, do: Path.join(data_dir(), "uploads")

  @doc "What the slideshow worked out about photos (`PictureRail.PhotoLook`)."
  @spec focus_dir() :: Path.t()
  def focus_dir, do: Path.join([data_dir(), "cache", "focus"])

  @doc """
  Everywhere a photo source keeps photos. The renderer only opens files in
  these (`PictureRail.View.Config`): a source with a directory of its own
  has to add it, or its photos show as a red cross.
  """
  @spec photo_dirs() :: [Path.t()]
  def photo_dirs, do: [photo_cache_dir(), icloud_cache_dir(), uploads_dir()]
end
