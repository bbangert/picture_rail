defmodule PictureRail.App.Photos do
  @moduledoc """
  `:photos` controller: the photo sources' status and counts, as reported
  by each running source (`PictureRail.PhotoSource`).

  Events: `:stats` (`{type, stats}`, from a source) and `:stopped` (`type`,
  from `PictureRail.PhotoSource.Manager`).

  Exposes them as one (`PictureRail.PhotoSource.combine/1`): `%{status:
  status, source: type, photos: n, ready: n, window: n, downloading?:
  boolean, sources: %{type => stats}}` (see `PictureRail.PhotoSource` for
  the statuses).
  """
  use Solve.Controller, events: [:stats, :stopped]

  alias PictureRail.PhotoSource

  @impl Solve.Controller
  # A restarted controller asks the sources again.
  def init(_params, _dependencies), do: PhotoSource.all_stats()

  def stats({type, stats}, state) when is_binary(type), do: Map.put(state, type, stats)
  def stats(_other, state), do: state

  def stopped(type, state), do: Map.delete(state, type)

  @impl Solve.Controller
  def expose(state, _dependencies, _params), do: PhotoSource.combine(state)
end
