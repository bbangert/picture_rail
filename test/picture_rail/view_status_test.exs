defmodule PictureRail.View.StatusTest do
  use ExUnit.Case, async: true

  alias PictureRail.View.Status

  @configured %{
    status: :ok,
    configured: %{photo_source: true, home_assistant: true}
  }

  # The photos controller's map, with the source the status is from.
  defp photos(stats, source \\ "immich"), do: Map.put(stats, :source, source)

  test "settings problems come first, then pointing at Setup" do
    assert Status.message(%{status: {:error, ["x"]}}, nil) == "picture_rail.json has errors"
    unset = %{status: :missing, configured: %{photo_source: false, home_assistant: false}}
    assert Status.message(unset, nil, nil) == "Tap to set up Wi-Fi"
    assert Status.message(unset, nil, %{status: :disconnected}) == "Tap to set up Wi-Fi"
    assert Status.message(unset, nil, %{status: :connected}) == "Tap to set up photos"
  end

  test "then the photo sources' status: common ones, then the source's own" do
    assert Status.message(@configured, photos(%{status: :invalid_key})) ==
             "Immich API key rejected"

    assert Status.message(
             @configured,
             photos(%{status: {:missing_permission, "Missing album.read"}})
           ) == "Missing album.read"

    assert Status.message(@configured, photos(%{status: :no_albums})) == "No albums found"
    assert Status.message(@configured, photos(%{status: :offline})) == "Immich offline"

    assert Status.message(@configured, photos(%{status: :albums_off}, "icloud")) ==
             "Every iCloud album is off"

    assert Status.message(@configured, photos(%{status: :albums_off}, "lightroom")) ==
             "Every Lightroom album is off"

    assert Status.message(@configured, photos(%{status: :no_albums}, "lightroom")) ==
             "The Lightroom album link doesn't open"

    assert Status.message(@configured, photos(%{status: :online, photos: 0})) ==
             "No photos to show"

    assert Status.message(@configured, photos(%{status: :online, photos: 5})) == "Loading photos"

    assert Status.message(@configured, photos(%{status: :connecting, photos: 0})) ==
             "Loading photos"

    assert Status.message(@configured, photos(%{status: :something_new})) == "Loading photos"
    assert Status.message(@configured, nil) == "Loading photos"

    assert Status.message(@configured, photos(%{status: :empty, photos: 0}, "uploads")) =~
             "No photos yet"

    assert Status.message(@configured, photos(%{status: :online, photos: 3}, "uploads")) ==
             "Loading photos"

    # none running yet, or one this version doesn't know
    assert Status.message(@configured, photos(%{status: :offline}, nil)) == "Photos offline"
    assert Status.message(@configured, photos(%{status: :offline}, "retired")) == "Photos offline"

    assert Status.message(@configured, photos(%{status: :invalid_key}, "retired")) ==
             "Loading photos"
  end
end
