defmodule PictureRail.Immich.Api do
  @moduledoc """
  The Immich calls the photo cache makes, as a behaviour so another server
  can stand in: a fake one in tests, iCloud (`PictureRail.ICloud.Client`)
  or Lightroom (`PictureRail.Lightroom.Client`).
  `PictureRail.Immich.Client` is the one for Immich; `config` is what the
  cache's `:config` function took from the settings, and `conn` whatever
  `connect/1` returns.
  """

  alias PictureRail.Immich.{Album, Asset, Client}

  @type config :: term()
  @type conn :: term()
  @type version :: {integer(), integer(), integer()}

  @callback connect(config()) :: conn()
  @callback ping(conn()) :: :ok | {:error, Client.error()}
  @callback version(conn()) :: {:ok, version()} | {:error, Client.error()}
  @callback list_albums(conn()) :: {:ok, [Album.t()]} | {:error, Client.error()}
  @callback list_album_images(conn(), [String.t()], version()) ::
              {:ok, [Asset.t()]} | {:error, Client.error()}
  @callback download_preview(conn(), String.t(), Path.t()) :: :ok | {:error, Client.error()}
  @callback download_clip(conn(), String.t(), Path.t()) :: :ok | {:error, Client.error()}
end
