defmodule PictureRail.App.Slideshow do
  @moduledoc """
  `:slideshow` controller: which photo is on screen, which one is fading
  out, and which one comes next.

  A photo is made ready while the one before it is still on screen, as soon
  as that one has faded in: it's chosen through the `:next_photo` callback
  (`PictureRail.PhotoSource.next/2`, which never waits), looked at, and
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
  That takes the frames a few seconds, so a task does it (`:run`), one at a
  time: it's stopped when its photo isn't wanted any more. `next` is exposed
  after it. A photo whose look takes longer than `@look_ms`, or crashes, is
  made ready without it.

  The slideshow alone knows which files are in use. It tells the photo source
  which photos are on screen each time it asks for one, so their files stay,
  and has each backdrop deleted (`:discard`) when its photo is gone.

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
      # what the one on screen was looked at for
      parts: [],
      # the photo made ready: %{photo:, wanted:, parts:, source:, ready_at:,
      # looking:, due?:} with a hash of its source's settings, the task
      # it's waiting for (or nil), and whether it's its turn to be shown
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
  def handle_info({:clear_previous, index}, %{index: index} = state, deps, callbacks) do
    discard_backdrop(state.previous, callbacks)
    prepare(%{state | previous: nil}, deps, callbacks)
  end

  def handle_info({ref, found}, %{next: %{looking: %Task{ref: ref}}} = state, _deps, callbacks) do
    Process.demonitor(ref, [:flush])
    looked(state, found, callbacks)
  end

  # The look crashed.
  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{next: %{looking: %Task{ref: ref}}} = state,
        _deps,
        callbacks
      ),
      do: looked(state, %{}, callbacks)

  def handle_info(_message, state, _deps, _callbacks), do: state

  # From here on the photo is exposed, for the renderer to load.
  defp looked(%{next: next} = state, found, callbacks) do
    lead = Map.get(callbacks, :lead_ms, @lead_ms)
    photo = Map.merge(next.photo, found)
    state = %{state | next: %{next | photo: photo, looking: nil, ready_at: now() + lead}}
    if next.due?, do: schedule(state, lead), else: state
  end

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
        show_at(state, max(state.next.ready_at - now(), 0), {fade, interval}, callbacks)
      else
        look_again(state, deps |> wanted() |> screen(callbacks), interval)
      end
    end
  end

  defp look_again(state, screen, interval),
    do: schedule(state, if(waiting?(state, screen), do: @empty_retry_ms, else: interval))

  # The look takes too long: on without it.
  defp show_at(%{next: %{looking: %Task{} = task}} = state, 0, _times, callbacks) do
    Task.shutdown(task, :brutal_kill)
    looked(put_in(state.next.due?, true), %{}, callbacks)
  end

  defp show_at(state, 0, {fade, interval}, callbacks),
    do: state |> show(fade, callbacks) |> schedule(interval)

  defp show_at(state, wait, _times, _callbacks),
    do: schedule(put_in(state.next.due?, true), wait)

  defp show(%{next: %{photo: photo, parts: parts}} = state, fade, callbacks) do
    index = state.index + 1
    Process.send_after(self(), {:clear_previous, index}, fade + @fade_margin_ms)
    # shown early, when the frame was turned: the fade before isn't over
    discard_backdrop(state.previous, callbacks)
    %{state | current: photo, previous: state.current, parts: parts, next: nil, index: index}
  end

  # Have a photo ready to follow the one on screen, if there's one to be
  # had. One that's ready already stays, unless its file is gone (it was
  # removed on the web page), the photo source was changed, or the frame was
  # turned and it no longer fits; after a change of how photos are shown it's
  # looked at again.
  defp prepare(state, deps, callbacks) do
    wanted = wanted(deps)
    screen = screen(wanted, callbacks)
    # what a photo is made ready for
    want = %{wanted: wanted, parts: parts(timings(deps), callbacks), source: source(deps)}

    cond do
      state.next == nil ->
        choose(state, want, screen, callbacks)

      Map.take(state.next, [:wanted, :parts, :source]) == want and there?(state, callbacks) ->
        state

      usable?(state.next, want, screen) and there?(state, callbacks) ->
        again(state, want, callbacks)

      true ->
        state |> drop_next(callbacks) |> choose(want, screen, callbacks)
    end
  end

  defp there?(%{next: %{photo: %{path: path}}}, callbacks),
    do: Map.get(callbacks, :exists?, &File.regular?/1).(path)

  defp usable?(next, want, screen),
    do:
      next.source == want.source and
        (next.wanted == want.wanted or PhotoFit.fits?(next.photo, screen))

  defp again(%{next: %{photo: photo}} = state, want, callbacks) do
    photo = Map.drop(photo, [:focus, :backdrop])
    state |> drop_next(callbacks) |> put_next(photo, want, callbacks)
  end

  defp choose(state, want, screen, callbacks) do
    with {:ok, entry} <- callbacks.next_photo.(screen, showing(state)),
         true <- new?(state, entry, want) do
      put_next(state, to_photo(entry), want, callbacks)
    else
      # none, or only the one on screen
      _ -> state
    end
  end

  # The photo on screen is shown again only to look at it for more than it
  # was, when the settings changed and there's no other.
  defp new?(%{current: %{path: path}, parts: parts}, %{path: path}, want),
    do: want.parts -- parts != []

  defp new?(_state, _entry, _want), do: true

  defp showing(state), do: for(%{path: path} <- [state.current, state.previous], do: path)

  defp put_next(state, photo, want, callbacks) do
    {looking, wait} =
      if want.parts == [],
        do: {nil, Map.get(callbacks, :lead_ms, @lead_ms)},
        else: {callbacks.run.(fn -> callbacks.look.(photo, want.parts) end), @look_ms}

    next = %{photo: photo, looking: looking, due?: false, ready_at: now() + wait}
    %{state | next: Map.merge(next, want)}
  end

  defp drop_next(%{next: next} = state, callbacks) do
    if next.looking, do: Task.shutdown(next.looking, :brutal_kill)
    discard_backdrop(next.photo, callbacks)
    %{state | next: nil}
  end

  defp discard_backdrop(%{backdrop: path}, callbacks), do: callbacks.discard.(path)
  defp discard_backdrop(_photo, _callbacks), do: :ok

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

  # Only to notice a change: album links have no place in this state.
  defp source(%{settings: %{settings: %{photo_sources: sources}}}), do: :erlang.phash2(sources)
  defp source(_deps), do: nil

  defp timings(%{settings: %{settings: %{slideshow: slideshow}}}), do: slideshow
  defp timings(_deps), do: PictureRail.Settings.defaults().slideshow

  @impl Solve.Controller
  def expose(state, deps, _params) do
    timings = timings(deps)

    %{
      current: laid_out(state.current, timings),
      previous: laid_out(state.previous, timings),
      next: state.next |> ready_photo() |> laid_out(timings),
      index: state.index,
      fade_ms: timings.fade_ms,
      mode: mode(timings)
    }
  end

  # With smart_crop turned off, a focus found before doesn't count.
  defp laid_out(%{focus: _} = photo, %{smart_crop: false}), do: Map.delete(photo, :focus)
  defp laid_out(photo, _timings), do: photo

  defp ready_photo(%{looking: nil, photo: photo}), do: photo
  defp ready_photo(_next), do: nil
end
