defmodule PictureRail.App.Slideshow do
  @moduledoc """
  `:slideshow` controller: which photo is on screen and which one is
  fading out.

  Every `slideshow.interval_ms` it takes the next photo through the
  `:next_photo` callback (`PictureRail.PhotoSource.next/1`, which never
  waits). The previous photo stays exposed for the length of the fade
  (`slideshow.fade_ms`) plus a margin, so the view can crossfade. While the
  panel is up the slideshow doesn't advance; it carries on at the next tick
  after the panel hides.

  With `slideshow.fitting_only` it asks for photos that fit the screen the
  way it's turned now (`PictureRail.PhotoFit`). Turning the frame, or the
  setting on, brings up the next photo straight away.

  With `slideshow.zoom` or `slideshow.blur` photos can lose their edges or
  need a backdrop. Both are worked out from the photo's pixels through the
  `:look` callback (`PictureRail.PhotoLook.look/2`) before it's shown, which
  holds this process up for a fraction of a second, and nothing else.

  Exposes `%{current: photo | nil, previous: photo | nil, index: n, fade_ms: ms, mode: mode}`
  where a photo is `%{path:, id:, width:, height:, portrait?:}`, with
  `:focus` and `:backdrop` when they're wanted, and `index` counts photos
  shown (the view keys each photo's layer on it). `mode` is how they're laid
  out (`t:PictureRail.PhotoLayout.mode/0`).
  """
  use Solve.Controller, events: []

  alias PictureRail.PhotoFit

  # How soon to look again while there's nothing to show yet, or nothing
  # that fits.
  @empty_retry_ms 2_000
  @fade_margin_ms 200

  @impl Solve.Controller
  def init(_params, dependencies) do
    send(self(), :tick)

    %{
      current: nil,
      previous: nil,
      index: 0,
      timer: nil,
      clear: nil,
      wanted: wanted(dependencies)
    }
  end

  @impl Solve.Controller
  def deps_changed(%{wanted: before} = state, deps, _params) do
    wanted = wanted(deps)
    if wanted not in [before, :any], do: send(self(), :tick)
    %{state | wanted: wanted}
  end

  # Which photos to ask for, by how the UI is laid out.
  defp wanted(%{orientation: %{portrait?: portrait?}} = deps) do
    case {timings(deps), portrait?} do
      {%{fitting_only: true}, true} -> :portrait
      {%{fitting_only: true}, _} -> :landscape
      _ -> :any
    end
  end

  defp wanted(_deps), do: :any

  def handle_info(:tick, state, deps, callbacks), do: tick(state, deps, callbacks)

  def handle_info({:clear_previous, index}, %{index: index} = state, _deps, _callbacks),
    do: %{state | previous: nil}

  def handle_info(_message, state, _deps, _callbacks), do: state

  @doc false
  # Show the next photo, unless the panel is up or there's none yet.
  @spec tick(map(), map(), map()) :: map()
  def tick(state, deps, callbacks) do
    %{interval_ms: interval, fade_ms: fade} = timings(deps)

    if panel_visible?(deps) do
      schedule(state, interval)
    else
      screen = deps |> wanted() |> screen(callbacks)
      look = fn photo -> look(photo, timings(deps), callbacks) end
      next = advance(state, callbacks.next_photo.(screen), look, fade)
      schedule(next, if(waiting?(state, next, screen), do: @empty_retry_ms, else: interval))
    end
  end

  # Nothing to show yet, or the photo on screen stayed there for want of
  # one that fits.
  defp waiting?(_state, %{current: nil}, _screen), do: true

  defp waiting?(state, next, screen),
    do: next.index == state.index and not PhotoFit.fits?(next.current, screen)

  defp screen(:any, _callbacks), do: nil

  defp screen(wanted, callbacks) do
    # a window on the host has no size until it's drawn
    {w, h} = callbacks.screen_size.() || {1920, 1080}
    if wanted == :portrait, do: {min(w, h), max(w, h)}, else: {max(w, h), min(w, h)}
  end

  defp advance(state, {:ok, entry}, look, fade) do
    if state.current && entry.path == state.current.path do
      state
    else
      photo = Map.merge(to_photo(entry), look.(entry))
      index = state.index + 1
      Process.send_after(self(), {:clear_previous, index}, fade + @fade_margin_ms)
      %{state | current: photo, previous: state.current, index: index}
    end
  end

  defp advance(state, :none, _look, _fade), do: state

  defp look(photo, timings, callbacks) do
    mode = mode(timings)
    focus = if mode != :whole and Map.get(timings, :smart_crop, true), do: [:focus], else: []
    backdrop = if mode == :blur, do: [:backdrop], else: []

    case focus ++ backdrop do
      [] -> %{}
      wanted -> callbacks.look.(photo, wanted)
    end
  end

  defp mode(%{zoom: true}), do: :zoom
  defp mode(%{blur: true}), do: :blur
  defp mode(_timings), do: :whole

  defp schedule(state, ms) do
    if state.timer, do: cancel_tick(state.timer)
    %{state | timer: Process.send_after(self(), :tick, ms)}
  end

  # A :tick that fired just before the cancel would advance twice.
  defp cancel_tick(timer) do
    Process.cancel_timer(timer)

    receive do
      :tick -> :ok
    after
      0 -> :ok
    end
  end

  defp to_photo(%{id: id, path: path, width: width, height: height}) do
    portrait? = is_integer(width) and is_integer(height) and height > width
    %{path: path, id: id, width: width, height: height, portrait?: portrait?}
  end

  defp panel_visible?(%{panel: %{visible?: true}}), do: true
  defp panel_visible?(_deps), do: false

  defp timings(%{settings: %{settings: %{slideshow: slideshow}}}), do: slideshow
  defp timings(_deps), do: PictureRail.Settings.defaults().slideshow

  @impl Solve.Controller
  def expose(state, deps, _params) do
    timings = timings(deps)

    %{
      current: state.current,
      previous: state.previous,
      index: state.index,
      fade_ms: timings.fade_ms,
      mode: mode(timings)
    }
  end
end
