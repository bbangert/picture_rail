defmodule PictureRail.App.Slideshow do
  @moduledoc """
  `:slideshow` controller: which photo is on screen, which one is fading
  out, and which one comes next.

  A photo is made ready while the one before it is still on screen, as soon
  as that one has faded in: it's chosen through the `:next_photo` callback
  (`PictureRail.PhotoSource.next/1`, which never waits), looked at, and
  exposed as `next`, which the view has the renderer load and decode out of
  sight. Only a photo that has been there for `@lead_ms` is
  shown, so that its fade starts with everything in place; until then the
  one on screen stays.

  Every `slideshow.interval_ms` the next photo goes on screen. The previous
  one stays exposed for the length of the fade (`slideshow.fade_ms`) plus a
  margin, so the view can crossfade. While the panel is up the slideshow
  doesn't advance; it carries on at the next tick after the panel hides.

  With `slideshow.fitting_only` it asks for photos that fit the screen the
  way it's turned now (`PictureRail.PhotoFit`). Turning the frame, or the
  setting on, brings up the next photo as soon as it's ready.

  With `slideshow.zoom` or `slideshow.blur` photos can lose their edges or
  need a backdrop. Both are worked out from the photo's pixels through the
  `:look` callback (`PictureRail.PhotoLook.look/2`) when it's made ready.
  That takes the frames a few seconds, so a process of its own does it and
  sends `{:looked, ref, parts}`. `next` is exposed after that. A photo
  whose look takes longer than `@look_ms`, or crashes, is shown without it.

  Exposes `%{current: photo | nil, previous: photo | nil, next: photo | nil, index: n, fade_ms: ms, mode: mode}`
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
  # How long the renderer gets to load and decode a photo before it's shown.
  # On the PF1007L that takes it about half a second.
  @lead_ms 1_500
  @look_ms 15_000

  @impl Solve.Controller
  def init(_params, dependencies) do
    send(self(), :tick)

    %{
      current: nil,
      previous: nil,
      # the photo made ready: %{photo:, wanted:, parts:, ready_at:, looking:, due?:}
      # with the ref of the look it's waiting for (or nil), and whether it's
      # its turn to be shown
      next: nil,
      index: 0,
      timer: nil,
      clear: nil,
      wanted: wanted(dependencies),
      panel_up?: panel_visible?(dependencies)
    }
  end

  @impl Solve.Controller
  def deps_changed(%{wanted: before} = state, deps, _params) do
    wanted = wanted(deps)
    if wanted not in [before, :any], do: send(self(), :tick)
    up? = panel_visible?(deps)
    # nothing is drawn under the panel, so loading starts over without it
    state = if state.panel_up? and not up?, do: restart_lead(state), else: state
    %{state | wanted: wanted, panel_up?: up?}
  end

  defp restart_lead(%{next: %{looking: nil}} = state),
    do: put_in(state.next.ready_at, now() + @lead_ms)

  defp restart_lead(state), do: state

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

  # The fade is over: time to get the next photo ready.
  def handle_info({:clear_previous, index}, %{index: index} = state, deps, callbacks),
    do: prepare(%{state | previous: nil}, deps, callbacks)

  def handle_info(
        {:looked, ref, found},
        %{next: %{looking: ref} = next} = state,
        _deps,
        callbacks
      )
      when ref != nil do
    lead = Map.get(callbacks, :lead_ms, @lead_ms)
    photo = Map.merge(next.photo, found)
    state = %{state | next: %{next | photo: photo, looking: nil, ready_at: now() + lead}}
    if next.due?, do: schedule(state, lead), else: state
  end

  def handle_info(_message, state, _deps, _callbacks), do: state

  @doc false
  # Show the next photo if it's ready, unless the panel is up.
  @spec tick(map(), map(), map()) :: map()
  def tick(state, deps, callbacks) do
    %{interval_ms: interval, fade_ms: fade} = timings(deps)

    if panel_visible?(deps) do
      schedule(state, interval)
    else
      state = prepare(state, deps, callbacks)

      if state.next do
        show_at(state, max(state.next.ready_at - now(), 0), fade, interval)
      else
        look_again(state, deps |> wanted() |> screen(callbacks), interval)
      end
    end
  end

  defp look_again(state, screen, interval),
    do: schedule(state, if(waiting?(state, screen), do: @empty_retry_ms, else: interval))

  defp show_at(state, 0, fade, interval), do: state |> show(fade) |> schedule(interval)

  defp show_at(state, wait, _fade, _interval),
    do: schedule(put_in(state.next.due?, true), wait)

  defp show(%{next: %{photo: photo}} = state, fade) do
    index = state.index + 1
    Process.send_after(self(), {:clear_previous, index}, fade + @fade_margin_ms)
    %{state | current: photo, previous: state.current, next: nil, index: index}
  end

  # Have a photo ready to follow the one on screen, if there's one to be
  # had. One that's ready already stays, unless its file is gone (it was
  # removed on the web page) or the frame was turned and it no longer fits;
  # after a change of the settings it's looked at again.
  defp prepare(state, deps, callbacks) do
    exists? = Map.get(callbacks, :exists?, &File.regular?/1)

    state =
      if state.next && not exists?.(state.next.photo.path), do: %{state | next: nil}, else: state

    wanted = wanted(deps)
    parts = parts(timings(deps), callbacks)
    screen = screen(wanted, callbacks)

    case state.next do
      %{wanted: ^wanted, parts: ^parts} ->
        state

      %{photo: photo} = next ->
        if next.wanted == wanted or PhotoFit.fits?(photo, screen),
          do: put_next(state, Map.drop(photo, [:focus, :backdrop]), wanted, parts, callbacks),
          else: choose(state, wanted, parts, screen, callbacks)

      nil ->
        choose(state, wanted, parts, screen, callbacks)
    end
  end

  defp choose(state, wanted, parts, screen, callbacks) do
    case callbacks.next_photo.(screen) do
      {:ok, %{path: path} = entry} when state.current == nil or path != state.current.path ->
        put_next(state, to_photo(entry), wanted, parts, callbacks)

      # none, or only the one on screen
      _ ->
        %{state | next: nil}
    end
  end

  defp put_next(state, photo, wanted, parts, callbacks) do
    {looking, wait} =
      if parts == [],
        do: {nil, Map.get(callbacks, :lead_ms, @lead_ms)},
        else: {look(photo, parts, callbacks), @look_ms}

    next = %{photo: photo, wanted: wanted, parts: parts, looking: looking, due?: false}
    %{state | next: Map.put(next, :ready_at, now() + wait)}
  end

  defp look(photo, parts, callbacks) do
    {slideshow, ref} = {self(), make_ref()}

    {:ok, _pid} =
      Task.start(fn -> send(slideshow, {:looked, ref, callbacks.look.(photo, parts)}) end)

    ref
  end

  defp now, do: System.monotonic_time(:millisecond)

  # Nothing to show yet, or the photo on screen stayed there for want of
  # one that fits.
  defp waiting?(%{current: nil}, _screen), do: true
  defp waiting?(state, screen), do: not PhotoFit.fits?(state.current, screen)

  defp screen(:any, _callbacks), do: nil

  defp screen(wanted, callbacks) do
    {long, short} = screen_sides(callbacks)
    if wanted == :portrait, do: {short, long}, else: {long, short}
  end

  defp screen_sides(callbacks) do
    # a window on the host has no size until it's drawn
    {w, h} = callbacks.screen_size.() || {1920, 1080}
    {max(w, h), min(w, h)}
  end

  # What has to be worked out from a photo's pixels.
  defp parts(timings, callbacks) do
    mode = mode(timings)
    smart? = mode != :whole and Map.get(timings, :smart_crop, true)
    focus = if smart?, do: [{:focus, screen_sides(callbacks), mode}], else: []
    backdrop = if mode == :blur, do: [:backdrop], else: []
    focus ++ backdrop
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
      next: ready_photo(state.next),
      index: state.index,
      fade_ms: timings.fade_ms,
      mode: mode(timings)
    }
  end

  defp ready_photo(%{looking: nil, photo: photo}), do: photo
  defp ready_photo(_next), do: nil
end
