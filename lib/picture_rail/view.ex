defmodule PictureRail.View do
  @moduledoc """
  The Emerge viewport.

  Layout (the arrangement the Emerge spike found reliable for touch): a
  black root with one rotated, stable (unkeyed) container in front of it.
  The container holds the photo layer, and the panel in front of that as a
  `Nearby.in_front` overlay, so the panel isn't re-mounted when a new
  photo fades in.

  The container is turned by the `:orientation` controller's rotation.
  Emerge rotates it during layout, so hit testing follows: for a quarter
  turn the box is authored at the screen's height x width and turned 90 or
  270 degrees, which is why the viewport needs the screen size: from the
  hardware module (`screen_size/0`, DRM sends no resize event) or else from
  `:resize` events (a desktop window).

  Presses go straight to the controller that owns what they change: the
  views give elements Solve's event tuples (`event/2,3`), which Emerge
  sends to that controller without passing through here. `wrap_payload/3`
  folds a value event's payload in with its fixed argument (a text
  field's id and its text). Any touch or click while the panel is up
  restarts its idle timeout.

  One press still comes here: a pill's, which is a tap unless the touch
  that made it was held for `panel.long_press_ms` (settings) without
  moving. Emerge has no long-press event, and pairing `on_mouse_down`
  with `on_press` on one element can lose the press, so holds are timed
  from the raw `:touch` events, which arrive before the press, and only
  the viewport gets those. What the press does is the `:ha` controller's
  (`:press`).

  Start options: `spike: true` shows the rotation test card instead of the
  normal UI (plan task 2.3); `stats: true` logs Emerge's frame statistics.
  """
  use Emerge
  use Solve.Lookup

  require Logger

  alias PictureRail.App
  alias PictureRail.PhotoLayout
  alias PictureRail.View.{Config, Panel, SetupPage, Status}

  # how far a held finger may drift and still count as a long press
  @hold_slop_px 30

  @doc """
  Start the viewport (under `PictureRail.View.Supervisor`) by hand, over SSH,
  while it isn't started at boot.
  """
  @spec start(keyword()) :: Supervisor.on_start_child()
  def start(opts \\ []) do
    Supervisor.start_child(PictureRail.Supervisor, PictureRail.View.Supervisor.root_child(opts))
  end

  @doc "Stop a viewport started with `start/1`."
  @spec stop() :: :ok | {:error, :not_found}
  def stop, do: Supervisor.terminate_child(PictureRail.Supervisor, PictureRail.View.Supervisor)

  @doc "The running viewport's pid, or `nil` (also while it's being stopped)."
  @spec whereis() :: pid() | nil
  def whereis do
    with pid when is_pid(pid) <- Process.whereis(PictureRail.View.Supervisor) do
      Enum.find_value(Supervisor.which_children(pid), fn
        {__MODULE__, child, _, _} when is_pid(child) -> child
        _ -> nil
      end)
    end
  catch
    # The supervisor stopped during the call (it gave up, or was stopped).
    :exit, _ -> nil
  end

  @impl Viewport
  def mount(opts) do
    config = Config.build()
    # presses for the panel's timeout from a mouse too (a desktop window)
    config = %{config | input: add_events(config.input, [:resize, :pointer_button])}

    config =
      if Keyword.get(opts, :stats, false),
        do: %{config | diagnostics: %Emerge.Config.Diagnostics{logs: [:stats]}},
        else: config

    state = %{
      size: PictureRail.Hardware.impl().screen_size(),
      spike?: Keyword.get(opts, :spike, false),
      last_tap: nil,
      taps: 0,
      touches: %{},
      last_release: nil
    }

    {:ok, state, config}
  end

  defp add_events(input, extra) when is_list(input),
    do: Keyword.update(input, :events, extra, &Enum.uniq(&1 ++ extra))

  defp add_events(%Emerge.Config.Input{} = input, extra),
    do: %{input | events: Enum.uniq(input.events ++ extra)}

  @orientation_fade_ms 400

  @impl Viewport
  def render(state) do
    orientation = solve(App, :orientation)
    panel = solve(App, :panel)
    slideshow = solve(App, :slideshow)

    el(
      [
        width(fill()),
        height(fill()),
        Background.color(color(:black)),
        Font.family("Antonio"),
        Nearby.in_front(container(state, orientation, panel, slideshow))
      ],
      upcoming(state, orientation, panel, slideshow)
    )
  end

  # The next photo, for the renderer to load and decode before its fade
  # starts: drawn at the size it will have, but under black and behind the
  # container. (The renderer decodes a photo when it first draws it.) Two
  # things about Emerge 0.5.1 make it differ from the photo on screen:
  #
  #   * It's one element in another, not `Nearby` as in `photo_attrs/3`. What
  #     was drawn of a `Nearby` element is kept, and isn't drawn again when
  #     its image has loaded, unless something else about it changes.
  #   * It isn't rotated. A photo is decoded for the width and height it
  #     covers of the panel, so turned a quarter it comes out too small for
  #     the layer it fades in on, which is drawn upright and then turned, and
  #     it would be decoded again.
  defp upcoming(state, orientation, panel, %{next: %{path: _} = photo, mode: mode}) do
    if panel_up?(state, panel) do
      none()
    else
      screen = screen(state, orientation)
      el(size_attrs(screen) ++ backdrop(photo, mode), black(upcoming_photo(photo, screen, mode)))
    end
  end

  defp upcoming(_state, _orientation, _panel, _slideshow), do: none()

  defp upcoming_photo(photo, screen, mode) do
    case PhotoLayout.layout(photo, screen, mode) do
      nil -> el([width(fill()), height(fill()), whole(photo, mode)], black(none()))
      at -> placed(photo, at, black(none()))
    end
  end

  defp size_attrs({w, h}), do: [width(px(w)), height(px(h)), align_left(), align_top()]
  defp size_attrs(nil), do: [width(fill()), height(fill())]

  defp black(child),
    do: el([width(fill()), height(fill()), Background.color(color(:black))], child)

  # The container stays mounted while photos change (only a turn of the
  # frame re-mounts it, fading in from black): it is rotated to the
  # orientation, holds the photo that is fading out as its background, the
  # photo layer inside and the panel in front.
  defp container(state, orientation, panel, slideshow) do
    # Under the (opaque) panel the photos aren't drawn at all: every frame
    # would paint them for nothing. They fade back in on close.
    panel_up? = panel_up?(state, panel)
    overlay = overlay(state, orientation, panel, panel_up?)
    previous = if panel_up?, do: [], else: previous_photo(state, orientation, slideshow)

    el(
      [
        key({:orientation, orientation && orientation.orientation}),
        Animation.animate_enter(
          [[Transform.alpha(0.0)], [Transform.alpha(1.0)]],
          @orientation_fade_ms,
          :ease_out
        )
      ] ++ rotation_attrs(state.size, orientation) ++ previous ++ overlay,
      if(panel_up?,
        do: el([width(fill()), height(fill()), Background.color(color(:black))], none()),
        else: photo_layer(state, orientation, panel, slideshow)
      )
    )
  end

  defp panel_up?(%{spike?: true}, _panel), do: false
  defp panel_up?(_state, %{visible?: true}), do: true
  defp panel_up?(_state, _panel), do: false

  defp overlay(%{spike?: true} = state, orientation, _panel, _up?),
    do: [Nearby.in_front(spike_card(state, orientation))]

  defp overlay(state, orientation, panel, true),
    do: [Nearby.in_front(panel(state, orientation, panel))]

  defp overlay(_state, _orientation, _panel, false), do: []

  defp previous_photo(state, orientation, %{previous: %{path: _} = photo, mode: mode}),
    do: photo_attrs(photo, screen(state, orientation), mode)

  defp previous_photo(_state, _orientation, _slideshow), do: []

  # The UI's size; `nil` until a desktop window has one.
  defp screen(%{size: nil}, _orientation), do: nil
  defp screen(%{size: size}, orientation), do: ui_size(size, orientation)

  @doc false
  # A photo as the attributes of an element that fills the screen: whole, or
  # laid out by `PhotoLayout` (what sticks out is off the screen) in front of
  # its backdrop, if it has one.
  @spec photo_attrs(map(), {pos_integer(), pos_integer()} | nil, PhotoLayout.mode()) :: [term()]
  def photo_attrs(photo, screen, mode) do
    case PhotoLayout.layout(photo, screen, mode) do
      nil -> [whole(photo, mode)]
      at -> backdrop(photo, mode) ++ [Nearby.behind_content(placed(photo, at, none()))]
    end
  end

  defp whole(photo, mode) do
    fit = if mode == :zoom, do: :cover, else: :contain
    Background.image({:path, photo.path}, fit: fit)
  end

  defp placed(photo, at, child) do
    el(
      [
        width(px(at.width)),
        height(px(at.height)),
        align_left(),
        align_top(),
        Transform.move_x(at.x),
        Transform.move_y(at.y),
        Background.image({:path, photo.path}, fit: :cover)
      ],
      child
    )
  end

  defp backdrop(%{backdrop: path}, :blur), do: [Background.image({:path, path}, fit: :cover)]
  defp backdrop(_photo, _mode), do: []

  defp rotation_attrs({w, h}, %{rotation: degrees}) when degrees in [90, 270],
    do: [width(px(h)), height(px(w)), center_x(), center_y(), rotate(degrees)]

  defp rotation_attrs(_size, %{rotation: degrees}) when degrees != 0,
    do: [width(fill()), height(fill()), rotate(degrees)]

  defp rotation_attrs(_size, _orientation), do: [width(fill()), height(fill())]

  @doc false
  # The UI's size, as it's read: a quarter turn swaps the screen's edges.
  @spec ui_size({pos_integer(), pos_integer()}, map() | nil) :: {pos_integer(), pos_integer()}
  def ui_size({w, h}, %{rotation: degrees}) when degrees in [90, 270], do: {h, w}
  def ui_size(size, _orientation), do: size

  # Each photo fades in on its own black, keyed layer (so nothing of the
  # previous photo shows in the letterbox bars). A tap anywhere shows the
  # panel.
  defp photo_layer(state, orientation, panel, slideshow) do
    tap = if panel && !state.spike?, do: [Event.on_press(event(panel, :show))], else: []

    case slideshow do
      %{current: %{path: _} = photo, index: index, fade_ms: fade_ms, mode: mode} ->
        el(
          [
            key({:photo, index}),
            width(fill()),
            height(fill()),
            Background.color(color(:black)),
            Animation.animate_enter(
              [[Transform.alpha(0.0)], [Transform.alpha(1.0)]],
              fade_ms,
              :ease_in_out
            )
          ],
          el(
            [width(fill()), height(fill())] ++
              photo_attrs(photo, screen(state, orientation), mode) ++ tap,
            none()
          )
        )

      _ ->
        el(
          [width(fill()), height(fill()), Background.color(color(:black))] ++ tap,
          status_block()
        )
    end
  end

  # Nothing to show yet: a small status readout in the corner.
  defp status_block do
    message = Status.message(solve(App, :settings), solve(App, :photos), solve(App, :network))

    el(
      [align_bottom(), align_left(), padding(48)],
      row([spacing(12)], [
        el(
          [
            width(px(24)),
            height(px(56)),
            Border.rounded(12),
            Background.color(color_rgb(0xFF, 0x99, 0x00))
          ],
          none()
        ),
        el(
          [
            center_y(),
            Font.size(40),
            Font.color(color_rgb(0xFF, 0x99, 0x00))
          ],
          text(String.upcase(message))
        )
      ])
    )
  end

  defp panel(state, orientation, panel) do
    portrait? = orientation && orientation.portrait?

    ctx = %{
      size: ui_size(state.size || {1920, 1080}, orientation),
      portrait?: portrait? || false,
      panel: panel,
      ha: solve(App, :ha) || %{status: :unconfigured, slice: nil, states: %{}, names: %{}},
      setup: solve(App, :setup),
      settings: solve(App, :settings),
      photos: solve(App, :photos),
      network: solve(App, :network),
      pairing: solve(App, :pairing),
      pictures: solve(App, :pictures)
    }

    # the keyboard takes the whole screen while a Setup field is edited
    if Panel.setup_view?(panel.view) and match?(%{editing: id} when id != nil, ctx.setup),
      do: SetupPage.editor(ctx),
      else: Panel.render(ctx)
  end

  # Rotation spike: a target in each corner and the last one tapped, to
  # check that touch lands where it's drawn in every orientation.
  defp spike_card(state, orientation) do
    el(
      [width(fill()), height(fill()), Font.color(color(:white))],
      column([width(fill()), height(fill())], [
        row([width(fill())], [
          corner(:top_left, [align_left()]),
          corner(:top_right, [align_right()])
        ]),
        el(
          [center_x(), center_y(), Font.size(48)],
          text(
            "#{orientation.orientation} (#{orientation.rotation}°)  last: #{inspect(state.last_tap)}  taps: #{state.taps}"
          )
        ),
        row([width(fill()), align_bottom()], [
          corner(:bottom_left, [align_left()]),
          corner(:bottom_right, [align_right()])
        ])
      ])
    )
  end

  defp corner(name, align) do
    Input.button(
      [
        Event.on_press({:spike_tap, name}),
        width(px(320)),
        height(px(200)),
        Background.color(color_rgb(0xFF, 0x99, 0x00)),
        Font.color(color(:black)),
        Font.size(36)
      ] ++ align,
      el([center_x(), center_y()], text(name |> Atom.to_string() |> String.upcase()))
    )
  end

  @impl Viewport
  def handle_input({:resize, {w, h, _scale}}, state) do
    {:noreply, Viewport.rerender(%{state | size: {round(w), round(h)}})}
  end

  def handle_input({:touch, {id, :down, pos}}, state) do
    PictureRail.Brightness.wake()
    if panel_visible?(), do: send_event(:panel, :activity, nil)
    touch = %{at: now(), pos: pos, moved: 0.0}
    {:noreply, %{state | touches: Map.put(state.touches, id, touch)}}
  end

  def handle_input({:pointer_button, {_button, :press, _mods, _pos}}, state) do
    PictureRail.Brightness.wake()
    if panel_visible?(), do: send_event(:panel, :activity, nil)
    {:noreply, state}
  end

  def handle_input({:touch, {id, :move, pos}}, state) do
    case state.touches do
      %{^id => touch} ->
        moved = Kernel.max(touch.moved, distance(touch.pos, pos))
        {:noreply, %{state | touches: Map.put(state.touches, id, %{touch | moved: moved})}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_input({:touch, {id, phase, _pos}}, state) when phase in [:up, :cancel] do
    {touch, touches} = Map.pop(state.touches, id)

    release =
      if touch && phase == :up,
        do: %{held_ms: now() - touch.at, moved: touch.moved, at: now()}

    {:noreply, %{state | touches: touches, last_release: release}}
  end

  def handle_input(_event, state), do: {:noreply, state}

  defp distance({x0, y0}, {x1, y1}), do: :math.sqrt((x1 - x0) ** 2 + (y1 - y0) ** 2)
  defp now, do: System.monotonic_time(:millisecond)

  defp panel_visible? do
    match?(%{visible?: true}, solve(App, :panel))
  end

  defp send_event(controller, event, payload) do
    Solve.dispatch(App, controller, event, payload)
  end

  # -- Panel messages --

  @impl Viewport
  def handle_info({:pill, entity_id}, state) do
    send_event(:ha, :press, {entity_id, long_press?(state)})
    {:noreply, %{state | last_release: nil}}
  end

  def handle_info({:spike_tap, name}, state) do
    Logger.info("View: spike tap #{name}")
    {:noreply, Viewport.rerender(%{state | last_tap: name, taps: state.taps + 1})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp long_press?(%{last_release: %{held_ms: held, moved: moved}}) do
    held >= long_press_ms() and moved <= @hold_slop_px
  end

  defp long_press?(_state), do: false

  defp long_press_ms do
    case solve(App, :settings) do
      %{settings: %{panel: %{long_press_ms: ms}}} -> ms
      _ -> PictureRail.Settings.defaults().panel.long_press_ms
    end
  end

  # An event tuple with a fixed argument on a value event (`on_change`):
  # one payload, `{argument, value}`, as Solve takes one.
  @impl Emerge
  def wrap_payload({:solve_event, event, argument}, value, _event_type),
    do: {:solve_event, event, {argument, value}}

  def wrap_payload(message, payload, event_type),
    do: Emerge.default_wrap_payload(message, payload, event_type)

  @impl Solve.Lookup
  def handle_solve_updated(_updated, state), do: {:ok, Viewport.rerender(state)}
end
