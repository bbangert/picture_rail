defmodule PictureRail.App.Setup do
  @moduledoc """
  `:setup` controller: the Setup page's editor, one section at a time (see
  `PictureRail.Setup` for the sections and drafts).

  Events from the view:

    * `:open` - start editing a section, from what's saved (a section with
      choices to pick from loads them when its source is set up)
    * `:set` - `{id, value}`
    * `:toggle` - flip a `:toggle` field (`id`). A switch is saved as
      it's flipped, by itself (`PictureRail.Setup.switch/3`): what else of
      the draft is unsaved stays unsaved. One that can't be saved that way
      (a source that isn't set up, an album that isn't saved yet, a choice
      from a list loaded with an address or key that isn't the saved one)
      waits for `:save`; a save that fails marks the switch
    * `:step` - `{id, 1 | -1}`: an `:integer`, `:seconds` or `:time` field by a step
    * `:toggle_choice` - `{id, value}`: pick or unpick a choice (saved
      as a switch is)
    * `:add_album` - a new album of an `:albums` field (`id`), on a screen
      of its own with its name and link; `:edit_album` - that screen for
      one there is (its id); `:album_done` - keep it (a new one left
      without a link goes; one without a name is called "Album N");
      `:album_cancel` - put back what was there; `:remove_album` - take
      the album out (its id). An album's switch is a `:toggle` of its
      `"enabled"` part
    * `:set_type` - show another photo source (a fresh draft of it, from
      what's saved)
    * `:load_choices` - (re)load a choices field's choices (`id`)
    * `:test` - check the photo source with the draft
    * `:save` - write the draft (`PictureRail.Settings.Watcher.update/2`);
      validation errors land on their fields. A list of albums that was
      changed elsewhere (the web page) since the draft was made isn't
      written over: the save is refused, and DISCARD shows the list as it
      is
    * `:discard` - back to what's saved
    * `:close` - stop editing
    * `:edit` - open the keyboard on a text field (`id`); a secret starts
      empty (the stored one is never shown) and is held as a
      `PictureRail.Setup.Secret`
    * `:pick` - open the list a `:time_zone` field is picked from (`id`);
      `:pick_region` - show a part of the world's zones (its name), or the
      parts again (`nil`); `:pick_set` - take a zone, or none (`nil`);
      `:pick_page` - turn the list to page `n`; `:pick_cancel` - close
      the list
    * `:kb` - a keyboard key that's the app's (`PictureRail.View.Keyboard`):
      shift, layers, `:done` (keep the typed value), `:cancel` (put back
      the value from before), and every key of a masked secret
    * `:reveal` - show the secret being typed in clear (a native field),
      or mask it again
    * `:wifi_pick` - a listed network (`PictureRail.Network.networks/1`)
      to join; `:wifi_other` - one typed in by hand; `:wifi_list` - back to
      the list
    * `:join` - join the Wi-Fi draft's network (the `:join` callback,
      `PictureRail.Network.join/3`); how it goes is the `:network`
      controller's

  Opening Wi-Fi asks for scans while it's open (the `:wifi_watch`
  callback).

  While the keyboard is open, `:set` from the native field is cut to the
  field's `PictureRail.Setup.Field.max_length/1` (the field re-renders
  with the shorter value) and ends a one-shot shift.

  Loading choices, the check and saving run in tasks (the `:run`
  callback), each tagged with its ref: a result for an editor that has
  since moved on is dropped. Writes (a switch by itself, `:save`) are made
  one at a time, in the order they were asked for, each started when the
  one before has answered; switches still to be written are written also
  after the editor has moved on or closed. The stored credentials only ever enter those
  tasks (the `:stored` callback), never this state.

  Exposes `%{section:, draft:, errors:, message:, choices:, check:,
  saving?:, joining?:, busy?:, editing:, picking:, pick_page:, keyboard:, reveal?:, edits:,
  album:, album_new?:}`: `editing` the
  id the keyboard is open on, `album` the id of the album whose screen is
  open (`album_new?`: one being added), `keyboard` its layer and shift, `edits`
  counts keyboard openings (the field is keyed on it, so it mounts
  focused); `errors` by field id, `message` `{:ok | :error,
  text}` for the section, `choices` by field id (`:idle`, `:loading`,
  `{:ok, [{value, label}]}`, `{:error, text}`), `check` `nil`, `:running`,
  `:ok` or `{:error, text}`. `busy?` (unsaved changes, or a task running)
  keeps the panel up longer.
  """
  use Solve.Controller,
    events: [
      :open,
      :set,
      :toggle,
      :step,
      :toggle_choice,
      :add_album,
      :edit_album,
      :album_done,
      :album_cancel,
      :remove_album,
      :set_type,
      :load_choices,
      :test,
      :save,
      :discard,
      :close,
      :edit,
      :pick,
      :pick_region,
      :pick_set,
      :pick_page,
      :pick_cancel,
      :kb,
      :reveal,
      :wifi_pick,
      :wifi_other,
      :wifi_list,
      :join
    ]

  require Logger

  alias PictureRail.DisplayHours
  alias PictureRail.Setup
  alias PictureRail.Setup.{Field, Keyboard, Secret}

  @impl Solve.Controller
  def init(_params, _dependencies), do: closed()

  defp closed do
    %{
      section: nil,
      draft: %{},
      errors: %{},
      message: nil,
      choices: %{},
      check: nil,
      pending: %{},
      editing: nil,
      picking: nil,
      pick_page: 0,
      before: nil,
      # the draft as it was made from what's saved, and the one a save
      # that hasn't answered yet is writing
      base: %{},
      submitted: nil,
      # what is still to be written, in the order it was asked for, one at
      # a time: `{:switch, {about, target}, switch, change}` (a switch by
      # itself, of what `about/1` says) and `{:save, draft}` (the draft as
      # it was when SAVE was tapped)
      queue: [],
      # what each list of choices was loaded with: `%{typed:, id:}`, the
      # draft's address and key then, and the connection's
      # `PictureRail.Setup.connection_id/2` once it has answered
      loaded_with: %{},
      # the switches of this editor whose own save failed, till it's made
      unsaved: [],
      # the album whose screen is open: `{id, albums before, new?}`
      album: nil,
      keyboard: Keyboard.new(),
      reveal?: false,
      edits: 0
    }
  end

  def open(section, state, deps, callbacks) do
    state = carry(state, editor(section, Setup.draft(section, public(deps))))

    cond do
      section == :photo_source ->
        load_saved_choices(state, deps, callbacks)

      section == :wifi ->
        callbacks.wifi_watch.()
        state

      true ->
        state
    end
  end

  def wifi_pick(network, %{section: :wifi} = state, _deps, callbacks) do
    callbacks.wifi_watch.()
    carry(state, editor(:wifi, Setup.wifi_draft(network)))
  end

  def wifi_pick(_network, state, _deps, _callbacks), do: state

  def wifi_other(_payload, %{section: :wifi} = state),
    do: carry(state, editor(:wifi, Setup.wifi_draft(nil)))

  def wifi_other(_payload, state), do: state

  def wifi_list(_payload, %{section: :wifi} = state, _deps, callbacks) do
    callbacks.wifi_watch.()
    carry(state, editor(:wifi, Setup.draft(:wifi, %{})))
  end

  def wifi_list(_payload, state, _deps, _callbacks), do: state

  def join(_payload, %{section: :wifi} = state, _deps, callbacks) do
    case Setup.wifi_join(state.draft) do
      {:ok, {ssid, password, hidden?}} ->
        fun = fn -> callbacks.join.(ssid, password, hidden?) end
        %{run(state, :join, fun, callbacks) | errors: %{}, message: nil}

      {:error, errors} ->
        %{state | errors: errors, message: {:error, "Check the fields marked"}}
    end
  end

  def join(_payload, state, _deps, _callbacks), do: state

  defp editor(section, draft), do: %{closed() | section: section, draft: draft, base: draft}

  # What is still to be written is written all the same.
  def close(_payload, state), do: carry(state, closed())

  def discard(_payload, %{section: nil} = state, _deps), do: state

  def discard(_payload, state, deps) do
    fresh = carry(state, editor(state.section, saved(state, deps)))
    %{fresh | choices: state.choices, loaded_with: state.loaded_with}
  end

  # A fresh editor after another: the switches still to be written go
  # along, and those of what it shows are shown flipped, as the settings
  # it was made from may be from before them. (Not in `base`: one that
  # fails isn't saved.) A SAVE that was on its way is no longer this
  # editor's, but nothing is written before it has answered.
  defp carry(state, fresh) do
    pending =
      for {ref, job} <- state.pending, job = left(job), into: %{}, do: {ref, job}

    queue = Enum.reject(state.queue, &match?({:save, _draft}, &1))
    carried = %{fresh | pending: pending, queue: queue}
    %{carried | draft: with_switching(carried, fresh.draft, about(fresh))}
  end

  defp left({:switch, _key, _switch} = job), do: job
  defp left(job) when job in [:save, :left_save], do: :left_save
  defp left(_job), do: nil

  # What an editor's switches are of: its section, and for the photo
  # sources the one it shows.
  defp about(%{section: section, draft: draft}), do: {section, draft[Setup.type_id()]}

  defp with_switching(state, draft, about) do
    flying = for {_ref, {:switch, {^about, _target}, switch}} <- state.pending, do: switch
    queued = for {:switch, {^about, _target}, switch, _change} <- state.queue, do: switch
    Enum.reduce(flying ++ queued, draft, &flipped(&2, &1))
  end

  # What's saved of the section being edited: for the photo sources, of the
  # one the draft is about.
  defp saved(state, deps), do: saved_draft(state, public(deps))

  defp saved_draft(%{section: :photo_source, draft: draft}, public) do
    case draft[Setup.type_id()] do
      type when is_binary(type) -> Setup.draft(:photo_source, public, type)
      _ -> Setup.draft(:photo_source, public)
    end
  end

  defp saved_draft(state, public), do: Setup.draft(state.section, public)

  def set({id, value}, %{editing: id} = state) when is_binary(value) do
    field = Setup.field(state.section, state.draft, id)
    value = String.slice(value, 0, Field.max_length(field))
    longer? = String.length(value) > String.length(text_of(Setup.get(state.draft, id)))
    value = if field.type == :secret, do: %Secret{value: value}, else: value
    state = change(state, id, fn _old -> value end)
    if longer?, do: %{state | keyboard: Keyboard.typed(state.keyboard)}, else: state
  end

  def set({id, value}, state), do: change(state, id, fn _old -> value end)

  def toggle(id, state, deps, callbacks),
    do: state |> change(id, &(!&1)) |> save_switch(id, deps, callbacks)

  def step({id, direction}, state) when direction in [1, -1] do
    case Setup.field(state.section, state.draft, id) do
      %Field{type: type} = field when type in [:integer, :seconds, :time] ->
        change(state, id, &Setup.step(field, &1, direction))

      _ ->
        state
    end
  end

  def toggle_choice({id, choice}, state, deps, callbacks) do
    state
    |> change(id, &Setup.toggle_choice(&1, choice))
    |> save_switch({:choice, id, choice}, deps, callbacks)
  end

  # A new album, on a screen of its own; left without a link or cancelled,
  # it goes.
  def add_album(id, %{section: section, album: nil} = state) when section != nil do
    case Setup.field(section, state.draft, id) do
      %Field{type: :albums} ->
        {name, key} = id
        albums = state.draft[id] || []
        adding = change(state, id, fn _old -> albums ++ [Setup.new_album()] end)
        %{adding | album: {{name, key, length(albums)}, albums, true}}

      _ ->
        state
    end
  end

  def add_album(_id, state), do: state

  def edit_album({name, key, _index} = item, %{album: nil} = state) do
    if state.section && Setup.field(state.section, state.draft, item),
      do: %{state | album: {item, state.draft[{name, key}], false}},
      else: state
  end

  def edit_album(_id, state), do: state

  def album_done(_payload, %{album: {{name, key, index} = item, _before, new?}} = state) do
    id = {name, key}
    album = Setup.get(state.draft, item)
    link = String.trim(album["link"] || "")

    cond do
      link == "" and new? ->
        album_cancel(nil, state)

      link == "" ->
        errors = Map.put(state.errors, {name, key, index, "link"}, "is required")
        %{state | errors: errors}

      true ->
        albums = state.draft |> Setup.put(item, %{album | "link" => link}) |> Map.get(id)
        %{state | draft: Map.put(state.draft, id, Field.albums(albums)), album: nil}
    end
  end

  def album_done(_payload, state), do: state

  def album_cancel(_payload, %{album: {item, before, _new?}} = state) do
    id = Setup.field_id(item)
    errors = Map.reject(state.errors, fn {error_id, _text} -> tuple_size(error_id) == 4 end)
    %{state | draft: Map.put(state.draft, id, before), errors: errors, album: nil}
  end

  def album_cancel(_payload, state), do: state

  def remove_album({name, key, index} = item, state) do
    if state.section && Setup.field(state.section, state.draft, item) do
      id = {name, key}
      state = change(state, id, &List.delete_at(&1, index))
      # an album whose switch wasn't saved is marked where it is now
      still_unsaved(%{state | errors: without_albums(state.errors, id), album: nil}, nil)
    else
      state
    end
  end

  def remove_album(_id, state), do: state

  # The albums' errors go by position, which a change to the list shifts.
  defp without_albums(errors, id),
    do: Map.reject(errors, fn {error_id, _text} -> Setup.field_id(error_id) == id end)

  def edit(id, %{section: section} = state) when section != nil do
    case Setup.field(section, state.draft, id) do
      %Field{type: type} when type in [:text, :url, :secret] ->
        before = Map.fetch(state.draft, Setup.field_id(id))

        draft =
          if type == :secret and not is_struct(state.draft[id], Secret),
            do: Map.put(state.draft, id, %Secret{}),
            else: state.draft

        %{
          state
          | draft: draft,
            editing: id,
            before: before,
            keyboard: Keyboard.new(),
            reveal?: false,
            edits: state.edits + 1
        }

      _ ->
        state
    end
  end

  def edit(_id, state), do: state

  def pick(id, %{section: section} = state) when section != nil do
    case Setup.field(section, state.draft, id) do
      %Field{type: :time_zone} ->
        region = with zone when is_binary(zone) <- state.draft[id], do: DisplayHours.region(zone)
        %{state | picking: {id, region}, pick_page: 0}

      _ ->
        state
    end
  end

  def pick(_id, state), do: state

  def pick_region(region, %{picking: {id, _}} = state) when is_binary(region) or region == nil,
    do: %{state | picking: {id, region}, pick_page: 0}

  def pick_region(_region, state), do: state

  def pick_page(n, %{picking: {_id, _region}} = state) when is_integer(n) and n >= 0,
    do: %{state | pick_page: n}

  def pick_page(_n, state), do: state

  def pick_set(zone, %{picking: {id, _}} = state) when is_binary(zone) or zone == nil,
    do: %{change(state, id, fn _old -> zone end) | picking: nil}

  def pick_set(_zone, state), do: state

  def pick_cancel(_payload, state), do: %{state | picking: nil}

  def kb(_key, %{editing: nil} = state), do: state

  def kb(:shift, state),
    do: %{state | keyboard: Keyboard.press_shift(state.keyboard, now())}

  def kb({:layer, layer}, state), do: %{state | keyboard: Keyboard.layer(state.keyboard, layer)}

  def kb(:reveal, state), do: reveal(nil, state)

  def kb(:done, state), do: %{state | editing: nil, before: nil, reveal?: false}

  def kb(:cancel, %{editing: editing} = state) do
    id = Setup.field_id(editing)

    draft =
      case state.before do
        {:ok, value} -> Map.put(state.draft, id, value)
        :error -> Map.delete(state.draft, id)
      end

    %{state | draft: draft, editing: nil, before: nil, reveal?: false}
  end

  # a masked secret's keys
  def kb(key, %{editing: id, reveal?: false} = state) do
    case Setup.field(state.section, state.draft, id) do
      %Field{type: :secret} = field ->
        value = Keyboard.edit(text_of(state.draft[id]), key, Field.max_length(field))
        state = change(state, id, fn _old -> %Secret{value: value} end)
        typed? = match?({:char, _}, key) or key == :space
        if typed?, do: %{state | keyboard: Keyboard.typed(state.keyboard)}, else: state

      _ ->
        state
    end
  end

  def kb(_key, state), do: state

  def reveal(_payload, %{editing: id} = state) when id != nil,
    do: %{state | reveal?: not state.reveal?, edits: state.edits + 1}

  def reveal(_payload, state), do: state

  defp text_of(%Secret{value: value}), do: value
  defp text_of(value) when is_binary(value), do: value
  defp text_of(_value), do: ""

  defp now, do: System.monotonic_time(:millisecond)

  def set_type(type, %{section: :photo_source} = state, deps, callbacks) do
    if type in PictureRail.PhotoSource.types() do
      state
      |> carry(editor(:photo_source, Setup.draft(:photo_source, public(deps), type)))
      |> load_saved_choices(deps, callbacks)
    else
      state
    end
  end

  def set_type(_type, state, _deps, _callbacks), do: state

  def load_choices(id, %{section: section} = state, _deps, callbacks) when section != nil,
    do: start_choices(state, id, callbacks)

  def load_choices(_id, state, _deps, _callbacks), do: state

  def test(_payload, %{section: :photo_source} = state, _deps, callbacks) do
    case Setup.source(state.draft) do
      nil ->
        state

      module ->
        fun = with_source_config(state.draft, callbacks, &module.check/1)
        %{run(state, :check, fun, callbacks) | check: :running}
    end
  end

  def test(_payload, state, _deps, _callbacks), do: state

  def save(_payload, %{section: nil} = state, _deps, _callbacks), do: state

  # After what is still being written, so that it's from what that left.
  def save(_payload, state, _deps, callbacks) do
    queue = Enum.reject(state.queue, &match?({:save, _draft}, &1)) ++ [{:save, state.draft}]
    next_write(%{state | message: nil, queue: queue}, callbacks)
  end

  # One write at a time, in the order they were asked for: each is from
  # the settings the one before it left.
  defp next_write(%{queue: [next | rest]} = state, callbacks) do
    if writing?(state), do: state, else: start_write(next, %{state | queue: rest}, callbacks)
  end

  defp next_write(state, _callbacks), do: state

  defp writing?(state) do
    Enum.any?(state.pending, fn {_ref, job} ->
      job in [:save, :left_save] or match?({:switch, _key, _switch}, job)
    end)
  end

  # The values are worked out from the settings as they are when they're
  # written (`change` runs in the settings watcher).
  # The draft is the one SAVE was tapped on; what it's checked against is
  # what the writes before it left.
  defp start_write({:save, draft}, state, callbacks) do
    editing = %{section: state.section, draft: draft, base: state.base}

    change = fn settings ->
      now = saved_draft(editing, PictureRail.Settings.public(settings))

      if albums(editing, now) == albums(editing, editing.base),
        do: {:ok, Setup.values(editing.section, editing.draft, now)},
        else: {:error, ["The albums were changed elsewhere. DISCARD shows them as they are now"]}
    end

    state = run(state, :save, fn -> callbacks.save.(change) end, callbacks)
    %{state | submitted: draft}
  end

  defp start_write({:switch, key, switch, change}, state, callbacks),
    do: run(state, {:switch, key, switch}, fn -> callbacks.save.(change) end, callbacks)

  # A switch flipped in the draft is saved by itself, over the settings as
  # they are when it's written: what else of the draft is unsaved stays
  # so. One that what's saved has no place for waits for SAVE, and so does
  # a choice from a list loaded with another address or key than the saved
  # ones (it's that server's).
  defp save_switch(%{section: nil} = state, _at, _deps, _callbacks), do: state

  defp save_switch(state, at, deps, callbacks) do
    state = still_unsaved(state, at)

    with {target, _on?} = switch <- Setup.switch(state.section, state.draft, at),
         true <- Setup.set_up?(state.draft, public(deps)),
         saved = saved(state, deps),
         true <- own?(state, target, saved),
         {:ok, _draft} <- Setup.switched(saved, switch) do
      key = {about(state), target}
      change = switch_change(Map.take(state, [:section, :draft]), switch, from(state, target))
      # flipped again before it was written: only the last is
      queue = Enum.reject(state.queue, &match?({:switch, ^key, _switch, _change}, &1))
      next_write(%{state | queue: queue ++ [{:switch, key, switch, change}]}, callbacks)
    else
      _ -> state
    end
  end

  # Whether a switch is of something that's saved as the draft has it. A
  # choice: its list was loaded with the saved address and no typed key
  # (whether the key is still the saved one is checked as it's written:
  # `from/2`). An album: the list has the albums it had when the draft
  # was made, each once, so every row is a saved album's (a row added, or
  # given another link, may have the link of a saved album that was
  # removed or is still there).
  defp own?(state, {:choice, id, _choice}, saved) do
    case state.loaded_with[id] do
      %{typed: typed, id: from} when is_binary(from) -> typed == connection(state.section, saved)
      _ -> false
    end
  end

  defp own?(state, {:album, id, link}, _saved) do
    links = links(state.draft[id])
    links == links(state.base[id]) and Enum.count(links, &(&1 == link)) == 1
  end

  defp own?(_state, _target, _saved), do: true

  # The connection a choice's list is of: it's saved to that one only.
  defp from(state, {:choice, id, _choice}), do: state.loaded_with[id][:id]
  defp from(_state, _target), do: nil

  defp links(albums), do: Enum.map(albums || [], & &1["link"])

  # What a draft has of what a list of choices is loaded with.
  defp connection(section, draft) do
    for {name, %Field{type: type, key: key}} <- Setup.fields(section, draft),
        type in [:url, :text, :secret],
        into: %{},
        do: {{name, key}, Map.get(draft, {name, key})}
  end

  # What a switch saves, from the settings as they are when it's written.
  defp switch_change(editing, switch, from) do
    fn settings ->
      public = PictureRail.Settings.public(settings)
      now = saved_draft(editing, public)

      with true <- Setup.set_up?(now, public),
           true <- from == nil or from == connection_id(now, settings),
           {:ok, next} <- Setup.switched(now, switch) do
        {:ok, Setup.values(editing.section, next, now)}
      else
        _ -> {:error, ["It was changed elsewhere. DISCARD shows it as it is now"]}
      end
    end
  end

  defp connection_id(draft, settings) do
    stored = PictureRail.Settings.values(settings, {"photo_source", draft[Setup.type_id()]})
    Setup.connection_id(draft, stored)
  end

  # The lists of albums the section has, as a draft has them: a draft
  # holds all of a list, so saving one made from an older list would undo
  # what was done to the list since.
  defp albums(%{section: section, draft: draft}, from) do
    for {name, %Field{type: :albums, key: key}} <- Setup.fields(section, draft),
        do: from[{name, key}]
  end

  def handle_info(message, state, _deps, callbacks), do: task_reply(message, state, callbacks)

  @doc false
  # A task's reply (or its crash); anything else is ignored.
  # With the callbacks, what's next to be written is started.
  @spec task_reply(term(), map(), map() | nil) :: map()
  def task_reply(message, state, callbacks \\ nil)

  def task_reply({ref, result}, state, callbacks) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case Map.pop(state.pending, ref) do
      {nil, _pending} -> state
      {job, pending} -> job |> done(result, %{state | pending: pending}) |> then_next(callbacks)
    end
  end

  def task_reply({:DOWN, ref, :process, _pid, reason}, state, callbacks) do
    case Map.pop(state.pending, ref) do
      {nil, _pending} ->
        state

      {job, pending} ->
        Logger.warning("Setup: #{job_name(job)} crashed: #{inspect(reason)}")

        job
        |> done({:error, "Something went wrong"}, %{state | pending: pending})
        |> then_next(callbacks)
    end
  end

  def task_reply(_message, state, _callbacks), do: state

  defp then_next(state, nil), do: state
  defp then_next(state, callbacks), do: next_write(state, callbacks)

  # A job, without what it's about (an album's link is in a switch).
  defp job_name(job) when is_tuple(job), do: inspect(elem(job, 0))
  defp job_name(job), do: inspect(job)

  # -- Edits --

  defp change(%{section: nil} = state, _id, _fun), do: state

  defp change(state, id, fun) do
    if Setup.field(state.section, state.draft, id) do
      draft = Setup.put(state.draft, id, fun.(Setup.get(state.draft, id)))
      # an album's error is about its link
      errors = state.errors |> Map.delete(id) |> Map.delete(Setup.album_id(id))
      %{state | draft: draft, errors: errors, message: nil}
    else
      state
    end
  end

  # -- Tasks --

  # Choices come from the server, with the saved key: there are none to
  # load for a source that isn't set up yet.
  defp load_saved_choices(state, deps, callbacks) do
    if is_map_key(public(deps).photo_sources, state.draft[Setup.type_id()]),
      do: load_all_choices(state, callbacks),
      else: state
  end

  defp load_all_choices(state, callbacks) do
    for {name, %Field{type: {:choices, _}} = f} <- Setup.fields(state.section, state.draft),
        reduce: state do
      state -> start_choices(state, {name, f.key}, callbacks)
    end
  end

  defp start_choices(%{section: :photo_source} = state, {_, key} = id, callbacks) do
    case Setup.source(state.draft) do
      nil ->
        state

      module ->
        draft = state.draft

        # with the connection the list is of
        load = fn config ->
          {:loaded, module.choices(key, config), Setup.connection_id(draft, config)}
        end

        state = run(state, {:choices, id}, with_source_config(draft, callbacks, load), callbacks)
        with = %{typed: connection(state.section, draft), id: nil}

        %{
          state
          | choices: Map.put(state.choices, id, :loading),
            loaded_with: Map.put(state.loaded_with, id, with)
        }
    end
  end

  defp start_choices(state, _id, _callbacks), do: state

  # A job for the task: `fun` on the settings to try the draft with, or
  # the reason there are none (a stored key for another server).
  defp with_source_config(draft, callbacks, fun) do
    fn ->
      stored = callbacks.stored.({"photo_source", draft[Setup.type_id()]})

      with {:ok, config} <- Setup.source_config(draft, stored),
           do: fun.(config)
    end
  end

  defp run(state, job, fun, callbacks) do
    %{ref: ref} = callbacks.run.(fun)
    # one of each job at a time: a newer one supersedes
    pending = state.pending |> Enum.reject(fn {_ref, j} -> j == job end) |> Map.new()
    %{state | pending: Map.put(pending, ref, job)}
  end

  defp done({:choices, id}, {:loaded, result, from}, state) do
    loaded_with =
      case state.loaded_with[id] do
        %{} = with -> Map.put(state.loaded_with, id, %{with | id: from})
        nil -> state.loaded_with
      end

    done({:choices, id}, result, %{state | loaded_with: loaded_with})
  end

  defp done({:choices, id}, result, state) do
    choices =
      case result do
        {:ok, list} when is_list(list) -> {:ok, list}
        {:error, message} when is_binary(message) -> {:error, message}
        other -> {:error, "Unexpected: #{inspect(other)}"}
      end

    %{state | choices: Map.put(state.choices, id, choices)}
  end

  defp done(:check, result, state) do
    case result do
      :ok -> %{state | check: :ok}
      {:error, message} when is_binary(message) -> %{state | check: {:error, message}}
      other -> %{state | check: {:error, "Unexpected: #{inspect(other)}"}}
    end
  end

  defp done({:switch, {about, target}, switch}, result, state) do
    shown? = about == about(state)

    case result do
      # it's part of what's saved now
      :ok when shown? -> saved_switch(%{state | base: flipped(state.base, switch)}, target)
      :ok -> state
      failed when shown? -> not_saved(state, target, why(failed))
      failed -> %{state | message: {:error, "Not saved: #{why(failed)}"}}
    end
  end

  # A SAVE of an editor that was left.
  defp done(:left_save, _result, state), do: state

  defp done(:save, :ok, state) do
    # typed secrets are saved: they show as set from here on
    # (those the save wrote: one typed since is still to be saved)
    written = state.submitted || state.draft

    draft =
      Map.reject(state.draft, fn {id, value} ->
        is_struct(value, Setup.Secret) and written[id] == value
      end)

    # what was written, not what has been changed since it was sent
    base = state.submitted || draft

    %{
      state
      | draft: draft,
        base: base,
        submitted: nil,
        unsaved: [],
        errors: %{},
        message: {:ok, "Saved"}
    }
  end

  defp done(:save, {:error, messages}, state) when is_list(messages) do
    {errors, rest} = Setup.field_errors(state.section, state.draft, messages)

    message =
      case rest do
        [] -> "Check the fields marked"
        rest -> Enum.join(rest, "; ")
      end

    %{state | errors: errors, message: {:error, message}}
  end

  # The network is on trial: the `:network` controller tells how it goes.
  # The typed password isn't needed any more.
  defp done(:join, :ok, state), do: %{state | draft: Setup.draft(:wifi, %{})}

  defp done(:join, {:error, message}, state),
    do: %{state | message: {:error, to_string(message)}}

  defp done(:save, {:error, message}, state),
    do: %{state | message: {:error, to_string(message)}}

  # An earlier try of it may have failed. The mark beside it stays while
  # another switch it's also beside (another choice of the list) isn't
  # saved, and the message while any isn't.
  defp saved_switch(state, target) do
    unsaved = List.delete(state.unsaved, target)
    marked = marked(state, target)

    errors =
      if state.errors[marked] == "not saved" and marked not in marks(state, unsaved),
        do: Map.delete(state.errors, marked),
        else: state.errors

    message =
      case state.message do
        {:error, "Not saved: " <> _why} when unsaved == [] -> nil
        message -> message
      end

    %{state | unsaved: unsaved, errors: errors, message: message}
  end

  defp not_saved(state, target, why) do
    marked = marked(state, target)
    errors = if marked, do: Map.put(state.errors, marked, "not saved"), else: state.errors
    unsaved = [target | List.delete(state.unsaved, target)]
    %{state | unsaved: unsaved, errors: errors, message: {:error, "Not saved: #{why}"}}
  end

  # Flipping a switch takes the mark beside it away: put back for the
  # other switches it's beside (other choices of the list) that aren't
  # saved.
  defp still_unsaved(%{unsaved: []} = state, _at), do: state

  defp still_unsaved(state, at) do
    flipped = with {target, _on?} <- Setup.switch(state.section, state.draft, at), do: target

    errors =
      for target <- state.unsaved,
          target != flipped,
          marked = marked(state, target),
          reduce: state.errors,
          do: (errors -> Map.put(errors, marked, "not saved"))

    %{state | errors: errors}
  end

  defp marks(state, targets), do: Enum.map(targets, &marked(state, &1))

  # Where a switch is in the draft now: an album by its link, as the
  # list may have changed since it was flipped.
  defp marked(state, {:album, {name, key} = id, link}) do
    index = Enum.find_index(state.draft[id] || [], &(&1["link"] == link))
    if index, do: {name, key, index}
  end

  defp marked(_state, {_kind, id}), do: id
  defp marked(_state, {_kind, id, _item}), do: id

  defp why({:error, reasons}) when is_list(reasons), do: Enum.join(reasons, "; ")
  defp why({:error, reason}) when is_binary(reason), do: reason
  defp why(other), do: "Unexpected: #{inspect(other)}"

  # A draft with a switch flipped, if it has the switch.
  defp flipped(draft, switch) do
    case Setup.switched(draft, switch) do
      {:ok, switched} -> switched
      :error -> draft
    end
  end

  # -- Exposed --

  defp public(%{settings: %{settings: public}}), do: public
  defp public(_deps), do: PictureRail.Settings.public(PictureRail.Settings.defaults())

  # Joining, or not connected yet: Wi-Fi setup stays up.
  defp wifi_busy?(%{section: :wifi}, %{network: network}),
    do: network.trial != nil or network.status != :connected

  defp wifi_busy?(_state, _deps), do: false

  @impl Solve.Controller
  def expose(state, deps, _params) do
    busy? =
      state.section != nil and
        (state.editing != nil or state.pending != %{} or state.queue != [] or
           wifi_busy?(state, deps) or
           state.draft != saved(state, deps))

    %{
      section: state.section,
      draft: state.draft,
      errors: state.errors,
      message: state.message,
      choices: state.choices,
      check: state.check,
      saving?:
        :save in Map.values(state.pending) or
          Enum.any?(state.queue, &match?({:save, _draft}, &1)),
      joining?: :join in Map.values(state.pending),
      busy?: busy?,
      editing: state.editing,
      picking: state.picking,
      pick_page: state.pick_page,
      keyboard: state.keyboard,
      reveal?: state.reveal?,
      edits: state.edits,
      album: with({id, _before, _new?} <- state.album, do: id),
      album_new?: match?({_id, _before, true}, state.album)
    }
  end
end
