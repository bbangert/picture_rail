defmodule PictureRail.View.Status do
  @moduledoc """
  What to say on screen while there's no photo to show.
  """

  alias PictureRail.PhotoSource

  @doc """
  A short status line from the `:settings`, `:photos` and `:network`
  controllers. With no photo source yet it points at the Setup page: Wi-Fi
  first if there's no network.
  """
  @spec message(map() | nil, map() | nil, map() | nil) :: String.t()
  def message(settings, photos, network \\ nil)

  def message(%{status: {:error, _}}, _photos, _network), do: "picture_rail.json has errors"

  def message(%{configured: %{photo_source: true}} = settings, photos, _network),
    do: photo_message(settings, photos)

  def message(_settings, _photos, %{status: :connected}), do: "Tap to set up photos"
  def message(_settings, _photos, _network), do: "Tap to set up Wi-Fi"

  defp photo_message(_settings, %{status: status} = photos) do
    source = source(photos)

    case status do
      :offline -> "#{if source, do: source.label(), else: "Photos"} offline"
      :online when photos.photos == 0 -> "No photos to show"
      generic when generic in [:unconfigured, :connecting, :online] -> "Loading photos"
      own -> own_message(source, own)
    end
  end

  defp photo_message(_settings, _photos), do: "Loading photos"

  # The source's own wording for a status of its own, if it has one.
  defp own_message(nil, _status), do: "Loading photos"

  defp own_message(source, status) do
    case PhotoSource.status_message(source, status) do
      message when is_binary(message) -> message
      nil -> "Loading photos"
    end
  end

  # The source the status is from (`PictureRail.PhotoSource.combine/1`).
  defp source(%{source: type}) when is_binary(type) do
    case PhotoSource.module_for(type) do
      {:ok, module} -> module
      :error -> nil
    end
  end

  defp source(_photos), do: nil
end
