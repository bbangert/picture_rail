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

  It keeps a timeline of the photos it showed, the last `@back` and the one
  on screen, each as it was shown (its focus, its backdrop), with a cursor on
  the one on screen. Going back moves the cursor; a new photo goes to the
  timeline's end, with the cursor, and the oldest leaves it. A photo that
  comes round again (a small album) is listed once, at the end. Changing the
  photo sources empties it, but for the photo on screen.

  Events, from taps on the photos (`PictureRail.View.Zones`):

    * `:back` - show the photo before the one on screen, for a full
      interval; after it new photos carry on. With none to go back to (the
      first photo, `@back` steps taken, or the file is gone), `mark` is
      `:no_older` for `@mark_ms`
    * `:skip` - show the next new photo now, also after going back. One
      that isn't ready is shown the moment it is, and `mark` is `:coming`
      until then; when none comes, for `@skip_wait_ms`
    * `:hold` - keep the photo on screen until it's released: `held?`, and
      `mark` is `:paused`. The next photo is still made ready. A hold lasts
      through the panel being up and ends when the frame is turned to
      portrait, where there's no way to see or end one
    * `:release` - end a hold; the photo stays for a full interval more

  While a photo is held, `:back` and `:skip` do nothing: a tap releases it.

  The slideshow alone knows which files are in use. Each time it asks the
  photo source for a photo it says which files have to stay (`showing`):
  those of the timeline, which can be shown again, and of the photo fading
  out. It has each backdrop deleted (`:discard`) when its photo has left the
  timeline and has faded out.

  Exposes `%{current: photo | nil, previous: photo | nil, next: photo | nil, index: n, fade_ms: ms, mode: mode, held?: boolean, mark: mark}`
  where a photo is `%{path:, id:, width:, height:, portrait?:}`, with
  `:focus` and `:backdrop` when they're wanted, and `index` counts photos
  shown, going back included (the view keys each photo's layer on it).
  `mode` is how they're laid out (`t:PictureRail.PhotoLayout.mode/0`).
  `mark` is what to draw over the photo: `:paused | :no_older | :coming`, or
  `nil`.
  """
  use Solve.Controller, events: [:back, :skip, :hold, :release]

  alias PictureRail.PhotoFit

  # How soon to look again while there's nothing to show yet, or nothing
  # that fits.
  @empty_retry_ms 2_000
  @fade_margin_ms 200
  # How long the renderer gets to load and decode a photo before it's shown.
  # On the PF1007L that takes it about half a second.
  @lead_ms 1_500
  @look_ms 15_000
  # How many photos are kept to go back to, with their files.
  @back 3
  # How long "no older photo" shows.
  @mark_ms 1_500
  # How long a skip waits for a photo before it gives up.
  @skip_wait_ms 10_000

  @impl Solve.Controller
  def init(_params, dependencies) do
    send(self(), :tick)

    %{
      current: nil,
      previous: nil,
      # the photos shown, oldest first: %{photo:, parts:}, with what each
      # was looked at for; `current` is the photo of the one at `cursor`
      timeline: [],
      cursor: nil,
      # the photo made ready: %{photo:, wanted:, parts:, source:, ready_at:,
      # looking:, due?:} with a hash of its source's settings, the task
      # it's waiting for (or nil), and whether it's its turn to be shown
      next: nil,
      index: 0,
      timer: nil,
      clear: nil,
      held?: false,
      # :no_older or :coming, until {:clear_mark, mark_token} or a photo is
      # shown
      mark: nil,
      mark_token: nil,
      wanted: wanted(dependencies),
      panel_up?: panel_visible?(dependencies),
      source: source(dependencies)
    }
  end

  @impl Solve.Controller
  def deps_changed(%{wanted: before} = state, deps, _params) do
    wanted = wanted(deps)
    up? = panel_visible?(deps)
    # nothing is drawn under the panel, so loading starts over without it
    state = if state.panel_up? and not up?, do: restart_lead(state), else: state

    state =
      %{state | wanted: wanted, panel_up?: up?}
      |> release_in_portrait(deps)
      |> forget(source(deps))

    # last: a release sets the timer anew, which drops a tick that's waiting
    if wanted not in [before, :any], do: send(self(), :tick)
    state
  end

  # Portrait has no hold, and no way to see or end one.
  defp release_in_portrait(%{held?: true} = state, %{orientation: %{portrait?: true}} = deps),
    do: release(nil, state, deps)

  defp release_in_portrait(state, _deps), do: state

  # The photo sources were changed: a photo of an album that was taken out
  # can't be gone back to. The one on screen stays. Nothing can be deleted
  # from here (no callbacks), so the backdrops go by a message.
  defp forget(%{source: source} = state, source), do: state

  defp forget(state, source) do
    on_screen = on_screen(state)
    gone = for entry <- state.timeline, entry != on_screen, do: entry.photo
    if gone != [], do: send(self(), {:forgotten, gone})
    %{state | source: source, timeline: List.wrap(on_screen), cursor: on_screen && 0}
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
    %{state | previous: nil}
    |> discard_backdrops([state.previous], callbacks)
    |> prepare(deps, callbacks)
  end

  def handle_info({:clear_mark, token}, %{mark_token: token} = state, _deps, callbacks),
    do: mark_time_up(state, callbacks)

  def handle_info({:forgotten, photos}, state, _deps, callbacks),
    do: discard_backdrops(state, photos, callbacks)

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
  # Show the next photo if it's ready, unless the panel is up or the photo
  # on screen is held.
  @spec tick(map(), map(), map()) :: map()
  def tick(state, deps, callbacks) do
    interval = timings(deps).interval_ms

    cond do
      panel_visible?(deps) -> schedule(state, interval)
      # the next photo is still made ready, to follow when it's released
      state.held? -> state |> prepare(deps, callbacks) |> schedule(interval)
      true -> advance(state, deps, callbacks)
    end
  end

  @doc """
  Show the photo before the one on screen, for a full interval. The photo
  made ready stays: it follows after the interval. With no photo to go back
  to, `mark` is `:no_older` for `@mark_ms` (the `:mark_ms` callback option).
  Nothing while a photo is held.
  """
  @spec back(term(), map(), map(), map()) :: map()
  def back(_payload, %{held?: true} = state, _deps, _callbacks), do: state

  def back(_payload, state, deps, callbacks) do
    %{interval_ms: interval, fade_ms: fade} = timings(deps)

    case drop_missing(state, callbacks) do
      %{cursor: cursor, timeline: timeline} = state when is_integer(cursor) and cursor > 0 ->
        %{photo: photo} = Enum.at(timeline, cursor - 1)

        %{state | cursor: cursor - 1}
        |> not_due()
        |> put_on_screen(photo, [], fade, callbacks)
        |> schedule(interval)

      state ->
        put_mark(state, :no_older, Map.get(callbacks, :mark_ms, @mark_ms))
    end
  end

  @doc """
  Show the next new photo now, whichever photo is on screen. One that isn't
  ready yet (it's being looked at, or the renderer hasn't had its time with
  it) is shown the moment it is; `mark` is `:coming` until then, however
  long its look takes. With none to be had it looks every
  `@empty_retry_ms`, and gives up after `@skip_wait_ms` (the
  `:skip_wait_ms` callback option). Nothing while a photo is held.
  """
  @spec skip(term(), map(), map(), map()) :: map()
  def skip(_payload, %{held?: true} = state, _deps, _callbacks), do: state

  def skip(_payload, state, deps, callbacks) do
    state
    |> put_mark(:coming, Map.get(callbacks, :skip_wait_ms, @skip_wait_ms))
    |> advance(deps, callbacks)
  end

  @doc """
  Keep the photo on screen until `release/3`. A photo waiting for its turn
  (a skip) loses it. Nothing in portrait, or with no photo on screen.
  """
  @spec hold(term(), map(), map()) :: map()
  def hold(_payload, %{current: %{}} = state, deps) do
    if portrait?(deps),
      do: state,
      else: %{(state |> not_due() |> clear_mark()) | held?: true}
  end

  def hold(_payload, state, _deps), do: state

  @doc "End a hold. The photo on screen gets a full interval from now."
  @spec release(term(), map(), map()) :: map()
  def release(_payload, %{held?: true} = state, deps),
    do: schedule(%{state | held?: false}, timings(deps).interval_ms)

  def release(_payload, state, _deps), do: state

  # Show the next photo if it's ready, or else as soon as it is.
  defp advance(state, deps, callbacks) do
    %{interval_ms: interval, fade_ms: fade} = timings(deps)
    state = prepare(state, deps, callbacks)

    if state.next do
      show_at(state, max(state.next.ready_at - now(), 0), {fade, interval}, callbacks)
    else
      look_again(state, deps |> wanted() |> screen(callbacks), interval)
    end
  end

  # A skip is waiting for a photo.
  defp look_again(%{mark: :coming} = state, _screen, _interval),
    do: schedule(state, @empty_retry_ms)

  defp look_again(state, screen, interval),
    do: schedule(state, if(waiting?(state, screen), do: @empty_retry_ms, else: interval))

  # The photo made ready waits for the interval again, not for its look.
  defp not_due(%{next: %{}} = state), do: put_in(state.next.due?, false)
  defp not_due(state), do: state

  # A fresh token per mark: the timer of one that was replaced is ignored.
  defp put_mark(state, mark, ms) do
    token = make_ref()
    Process.send_after(self(), {:clear_mark, token}, ms)
    %{state | mark: mark, mark_token: token}
  end

  defp clear_mark(state), do: %{state | mark: nil, mark_token: nil}

  # A skip gives up when no photo has come. One that has, and is only being
  # looked at still (that can take longer), keeps its mark until it's shown.
  defp mark_time_up(%{mark: :coming, next: %{due?: true}} = state, callbacks),
    do: put_mark(state, :coming, Map.get(callbacks, :skip_wait_ms, @skip_wait_ms))

  defp mark_time_up(state, _callbacks), do: clear_mark(state)

  # Photos before the one on screen whose files are gone (removed on the web
  # page) can't be gone back to.
  defp drop_missing(%{cursor: cursor} = state, callbacks) when is_integer(cursor) do
    {before, rest} = Enum.split(state.timeline, cursor)
    {there, gone} = Enum.split_with(before, &there?(&1.photo, callbacks))

    %{state | timeline: there ++ rest, cursor: length(there)}
    |> discard_backdrops(Enum.map(gone, & &1.photo), callbacks)
  end

  defp drop_missing(state, _callbacks), do: state

  # The look takes too long: on without it.
  defp show_at(%{next: %{looking: %Task{} = task}} = state, 0, _times, callbacks) do
    Task.shutdown(task, :brutal_kill)
    looked(put_in(state.next.due?, true), %{}, callbacks)
  end

  defp show_at(state, 0, {fade, interval}, callbacks),
    do: state |> show(fade, callbacks) |> schedule(interval)

  defp show_at(state, wait, _times, _callbacks),
    do: schedule(put_in(state.next.due?, true), wait)

  # The photo made ready goes on screen, and to the end of the timeline.
  defp show(%{next: %{photo: photo, parts: parts}} = state, fade, callbacks) do
    {timeline, gone} = add(state.timeline, %{photo: photo, parts: parts})

    %{state | timeline: timeline, cursor: length(timeline) - 1, next: nil}
    |> put_on_screen(photo, gone, fade, callbacks)
  end

  # The timeline with a photo at its end, and the photos that left it: the
  # same one from when it was shown before (a small album comes round), and
  # those more than `@back` before it.
  defp add(timeline, %{photo: %{path: path}} = entry) do
    {same, others} = Enum.split_with(timeline, &(&1.photo.path == path))
    {old, kept} = Enum.split(others, -@back)
    {kept ++ [entry], Enum.map(same ++ old, & &1.photo)}
  end

  # A photo of the timeline goes on screen; the one that was there fades
  # out. `gone` are the photos that left the timeline for it.
  defp put_on_screen(state, photo, gone, fade, callbacks) do
    index = state.index + 1
    Process.send_after(self(), {:clear_previous, index}, fade + @fade_margin_ms)

    %{clear_mark(state) | current: photo, previous: state.current, index: index}
    # shown early (the frame was turned, or a tap): the fade before isn't over
    |> discard_backdrops([state.previous | gone], callbacks)
  end

  defp on_screen(%{cursor: nil}), do: nil
  defp on_screen(%{timeline: timeline, cursor: cursor}), do: Enum.at(timeline, cursor)

  # Have a photo ready to follow the one on screen, if there's one to be
  # had. One that's ready already stays, unless its file is gone (it was
  # removed on the web page), the photo source was changed, the frame was
  # turned and it no longer fits, or it's on screen by now (gone back to);
  # after a change of how photos are shown it's looked at again.
  defp prepare(state, deps, callbacks) do
    wanted = wanted(deps)
    screen = screen(wanted, callbacks)
    # what a photo is made ready for
    want = %{wanted: wanted, parts: parts(timings(deps), callbacks), source: source(deps)}

    cond do
      state.next == nil ->
        choose(state, want, screen, callbacks)

      not new?(state, state.next.photo, state.next) ->
        state |> drop_next(callbacks) |> choose(want, screen, callbacks)

      Map.take(state.next, [:wanted, :parts, :source]) == want and
          there?(state.next.photo, callbacks) ->
        state

      usable?(state.next, want, screen) and there?(state.next.photo, callbacks) ->
        again(state, want, callbacks)

      true ->
        state |> drop_next(callbacks) |> choose(want, screen, callbacks)
    end
  end

  defp there?(%{path: path}, callbacks),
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
  defp new?(state, %{path: path}, want) do
    case on_screen(state) do
      %{photo: %{path: ^path}, parts: parts} -> want.parts -- parts != []
      _ -> true
    end
  end

  # The files in use: those of the timeline's photos, newest first, which
  # can be gone back to, and of the one fading out.
  defp showing(state) do
    shown = state.timeline |> Enum.reverse() |> Enum.map(& &1.photo)
    Enum.uniq(for %{path: path} <- shown ++ [state.previous], do: path)
  end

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

  # Of photos that were shown: a backdrop goes when its photo has left the
  # timeline and isn't fading out either. (A photo that came round again has
  # a new one.)
  defp discard_backdrops(state, photos, callbacks) do
    shown = [state.previous | Enum.map(state.timeline, & &1.photo)]
    in_use = for %{backdrop: path} <- shown, do: path
    gone = for %{backdrop: path} <- photos, path not in in_use, do: path
    Enum.each(Enum.uniq(gone), callbacks.discard)
    state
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

  defp portrait?(%{orientation: %{portrait?: true}}), do: true
  defp portrait?(_deps), do: false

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
      mode: mode(timings),
      held?: state.held?,
      mark: if(state.held?, do: :paused, else: state.mark)
    }
  end

  # With smart_crop turned off, a focus found before doesn't count.
  defp laid_out(%{focus: _} = photo, %{smart_crop: false}), do: Map.delete(photo, :focus)
  defp laid_out(photo, _timings), do: photo

  defp ready_photo(%{looking: nil, photo: photo}), do: photo
  defp ready_photo(_next), do: nil
end
