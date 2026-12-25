defmodule PictureRail.App.PhotosTest do
  use ExUnit.Case, async: true

  alias PictureRail.App.Photos, as: Controller
  alias PictureRail.PhotoSource

  defp stats(status, photos),
    do: %{PhotoSource.unconfigured_stats() | status: status, photos: photos}

  test "each source's stats are kept by its type, and shown as one" do
    state = Controller.stats({"immich", stats(:offline, 0)}, %{})
    state = Controller.stats({"uploads", stats(:online, 3)}, state)

    assert %{status: :online, source: "uploads", photos: 3, sources: sources} =
             Controller.expose(state, %{}, nil)

    assert Map.keys(sources) == ["immich", "uploads"]

    # a newer report replaces the source's last one
    state = Controller.stats({"immich", stats(:online, 40)}, state)
    assert %{source: "immich", photos: 43} = Controller.expose(state, %{}, nil)

    # a stopped source reports nothing more
    state = Controller.stopped("immich", state)
    assert %{source: "uploads", photos: 3} = Controller.expose(state, %{}, nil)

    assert Controller.expose(Controller.stopped("uploads", state), %{}, nil) ==
             Map.merge(PhotoSource.unconfigured_stats(), %{source: nil, sources: %{}})
  end

  test "stats without a type are ignored" do
    assert Controller.stats(stats(:online, 1), %{}) == %{}
  end
end
