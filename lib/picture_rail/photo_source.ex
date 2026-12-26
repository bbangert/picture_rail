defmodule PictureRail.PhotoSource do
  @moduledoc """
  Where the slideshow's photos come from.

  A photo source is a module implementing this behaviour. It declares its
  settings as `PictureRail.Setup.Field`s, which its part of the settings
  file's `photo_sources` section is validated against and the Setup page and
  web page render their forms from. Every source also has `"enabled"`
  (`enabled_field/1`): one that is turned off keeps its settings.

      {"photo_sources": {
        "immich": {"enabled": true, "url": "...", "api_key": "...", "album_ids": []},
        "uploads": {"enabled": false}
      }}

  The sources the frame knows are listed in the application environment
  (`config :picture_rail, photo_sources: [PictureRail.Immich.Source]`).

  Each source runs its own pipeline: `PictureRail.PhotoSource.Supervisor`
  starts the `child_spec/1` of every source that is set up and turned on,
  and stops one that is turned off. A source's process re-reads its own
  settings (with credentials, from `PictureRail.Settings.current/0`) when
  they change, and reports its `stats/1` to the `:photos` controller. The
  slideshow asks `next/3` here for the next photo, which never waits on the
  network. With several sources running it comes from one of them, picked
  by how many photos each has, so every photo is as likely as any other.

  Statuses common to every source are `:unconfigured`, `:connecting`,
  `:online` and `:offline`; anything else is the source's own, put into
  words by its `status_message/1`.
  """

  alias PictureRail.Setup.Field

  @registry PictureRail.PhotoSource.Registry

  @typedoc "A photo ready to show: the file, and its size when known."
  @type photo :: %{
          id: String.t(),
          path: Path.t(),
          width: pos_integer() | nil,
          height: pos_integer() | nil,
          clip: Path.t() | nil
        }

  @typedoc "Status and counts, for the UI and the IEx shell."
  @type stats :: %{
          status: :unconfigured | :connecting | :online | :offline | term(),
          photos: non_neg_integer(),
          ready: non_neg_integer(),
          window: non_neg_integer(),
          downloading?: boolean()
        }

  @typedoc """
  The stats of every running source as one (`combine/1`): the counts added
  up, `source` the type of the source the status is from (`nil` with none
  running) and `sources` each one's own, by type.
  """
  @type combined :: %{
          status: term(),
          source: String.t() | nil,
          photos: non_neg_integer(),
          ready: non_neg_integer(),
          window: non_neg_integer(),
          downloading?: boolean(),
          sources: %{String.t() => stats()}
        }

  @doc "The value of the `type` key that selects this source (`\"immich\"`)."
  @callback type() :: String.t()

  @doc "The source's name, as shown on the Setup page (`\"Immich\"`)."
  @callback label() :: String.t()

  @doc "The source's settings."
  @callback fields() :: [Field.t()]

  @doc """
  Checks beyond the fields' own, run on values that passed
  `PictureRail.Setup.Field.validate/3`.
  """
  @callback validate(config :: map()) :: {:ok, map()} | {:error, [String.t()]}

  @doc """
  The choices for a `{:choices, _}` field (Immich: the albums), as
  `{value, label}`, fetched with `config` (complete settings, possibly not
  saved yet). May take a while; runs in a task.
  """
  @callback choices(field_key :: String.t(), config :: map()) ::
              {:ok, [{String.t(), String.t()}]} | {:error, String.t()}

  @doc """
  Whether the source works with `config` (the Setup page's "Test"):
  `:ok`, or what's wrong in a few words. Runs in a task.
  """
  @callback check(config :: map()) :: :ok | {:error, String.t()}

  @doc """
  The source's process. `opts` has `:name` (register under it), `:config`
  (the settings it starts with) and `:share` (the part of the memory for
  downloaded photos that is this source's to start with, `1.0` when it's
  the only one that keeps any; see `cached?/0` and `limit/2`). For a
  source that keeps photos there is also `:limit`, a function giving the
  limit it was last told in bytes (`nil`: none yet): its process starts
  with that when its supervisor starts it again.
  """
  @callback child_spec(opts :: keyword()) :: Supervisor.child_spec()

  @doc """
  The next photo to show, or `:none` yet. Must not wait on the network.

  With a `screen`, only photos that fit it (`PictureRail.PhotoFit`),
  unless the source has none: then any photo is better than a black
  screen. It changes when the frame is turned. `:none` can then also mean
  that the first one that fits is on its way, so the photo on screen had
  better stay.

  A photo is asked for while the one before it is on screen, and may not be
  shown, when the frame is turned first. `showing` has the paths of those on
  screen: their files have to stay.
  """
  @callback next(GenServer.server(), PictureRail.PhotoFit.screen(), showing :: [Path.t()]) ::
              {:ok, photo()} | :none

  @doc "Status and counts. Must not wait on the network."
  @callback stats(GenServer.server()) :: stats()

  @doc "Words for a status of the source's own; `nil` for the common ones."
  @callback status_message(status :: term()) :: String.t() | nil

  @doc """
  Whether the source keeps downloaded photos in memory
  (`PictureRail.Paths.photo_cache_dir/1`). Those that do share the room
  there is, by how many photos each has (`c:limit/2`).
  """
  @callback cached?() :: boolean()

  @doc """
  Delete what the source kept while it ran (downloaded photos), now that
  it is turned off and stopped. A photo that may still be on screen stays.
  """
  @callback discard() :: :ok

  @doc """
  What is on screen now (`showing`, as `c:next/3` gets it), when another
  source was asked for the photo: a source that keeps files for the
  photos it handed out can let go of those no longer shown.
  """
  @callback release(server :: GenServer.server(), showing :: [Path.t()]) :: :ok

  @doc """
  The most the source's downloaded photos may take from now on, in bytes:
  its share of the memory has changed (`PictureRail.PhotoSource.Manager`).
  For a source that keeps photos in memory (`c:cached?/0`). Photos on
  screen have to stay.
  """
  @callback limit(server :: GenServer.server(), bytes :: pos_integer()) :: :ok

  @optional_callbacks status_message: 1, cached?: 0, discard: 0, release: 2, limit: 2

  @doc "The photo source modules the frame knows."
  @spec sources() :: [module()]
  def sources, do: Application.get_env(:picture_rail, :photo_sources, [PictureRail.Immich.Source])

  @doc "The source for a `type` value."
  @spec module_for(String.t()) :: {:ok, module()} | :error
  def module_for(type) do
    case Enum.find(sources(), &(&1.type() == type)) do
      nil -> :error
      module -> {:ok, module}
    end
  end

  @doc "The `type` values of the known sources."
  @spec types() :: [String.t()]
  def types, do: Enum.map(sources(), & &1.type())

  @doc "The stats when no source is running."
  @spec unconfigured_stats() :: stats()
  def unconfigured_stats,
    do: %{status: :unconfigured, photos: 0, ready: 0, window: 0, downloading?: false}

  @doc """
  The setting every source has: whether its photos are shown. Left out of
  the file it's on, so a section written by hand works.
  """
  @spec enabled_field(module()) :: Field.t()
  def enabled_field(module) do
    %Field{
      key: "enabled",
      label: "Show #{module.label()} photos",
      type: :toggle,
      default: true,
      help: if(module.fields() != [], do: "Turned off, the settings below are kept")
    }
  end

  @doc "A source's settings: `enabled_field/1`, then its own."
  @spec fields(module()) :: [Field.t()]
  def fields(module), do: [enabled_field(module) | module.fields()]

  @doc "Whether a source keeps downloaded photos in memory (`c:cached?/0`)."
  @spec cached?(module()) :: boolean()
  def cached?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :cached?, 0) and module.cached?()
  end

  @doc "Have a stopped source delete what it kept (`c:discard/0`), if it keeps anything."
  @spec discard(module()) :: :ok
  def discard(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :discard, 0),
      do: module.discard(),
      else: :ok
  end

  @doc "Tell a running source its new limit (`c:limit/2`), if it takes one."
  @spec limit(module(), GenServer.server(), pos_integer()) :: :ok
  def limit(module, server, bytes) do
    if function_exported?(module, :limit, 2), do: module.limit(server, bytes)
    :ok
  catch
    # stopped between the lookup and the call
    :exit, _reason -> :ok
  end

  @doc """
  The limit a source was last told (`limit/3`), as the manager keeps it in
  the registry; `nil` when it has none.
  """
  @spec limit_of(atom(), module()) :: pos_integer() | nil
  def limit_of(registry, module) do
    case Registry.lookup(registry, {:limit, module}) do
      [{_manager, bytes}] -> bytes
      [] -> nil
    end
  rescue
    # the registry is gone, with the sources
    ArgumentError -> nil
  end

  @doc "The name a source's process is registered under."
  @spec via(atom(), module()) :: {:via, module(), term()}
  def via(registry, module), do: {:via, Registry, {registry, {:source, module}, module}}

  @doc "The running sources' processes and modules, in the order of `sources/0`."
  @spec running(atom()) :: [{pid(), module()}]
  def running(registry \\ @registry) do
    # The registry starts with `PictureRail.PhotoSource.Supervisor`, after
    # the app whose controllers ask.
    # (the registry forgets a stopped source a moment after it stops)
    if Process.whereis(registry) do
      registry
      |> Registry.select([{{{:source, :"$1"}, :"$2", :_}, [], [{{:"$2", :"$1"}}]}])
      |> Enum.filter(fn {pid, _module} -> Process.alive?(pid) end)
      |> Enum.sort_by(fn {_pid, module} -> place(module.type()) end)
    else
      []
    end
  end

  @doc """
  Where a type comes among the known ones (`types/0`), to put sources in
  that order; one the frame doesn't know comes after them, by its name.
  """
  @spec place(String.t()) :: {non_neg_integer(), String.t()}
  def place(type) do
    types = types()
    {Enum.find_index(types, &(&1 == type)) || length(types), type}
  end

  @doc "A running source's process, if it is running."
  @spec running(atom(), module()) :: pid() | nil
  def running(registry, module) do
    Enum.find_value(running(registry), fn
      {pid, ^module} -> pid
      _other -> nil
    end)
  end

  @doc """
  The next photo, for this `screen` (`c:next/3`), from one of the running
  sources; `:none` when none has one, or nothing is running.

  The source is picked at random, by how many photos each has, so a small
  source next to a large one doesn't come round all the time. When the one
  picked has nothing ready the others are asked, also when all it has is
  the photo that is on screen already (in `showing`): that one is shown
  again only when no other source has another. The same goes for a photo
  that doesn't fit the screen. Those that weren't asked are told what's on
  screen (`c:release/2`).
  """
  @spec next(PictureRail.PhotoFit.screen(), [Path.t()], atom()) :: {:ok, photo()} | :none
  def next(screen, showing, registry \\ @registry) do
    registry
    |> running()
    |> Enum.map(fn {pid, module} -> {{pid, module}, weight(safely(module, pid))} end)
    |> by_weight()
    |> first_photo(screen, showing, :none)
  end

  @doc false
  # How much a source counts in the draw: its photos, or those it has
  # ready when it doesn't know its photos (offline since it started, with
  # photos from before).
  @spec weight(stats()) :: non_neg_integer()
  def weight(stats), do: max(stats.photos, Map.get(stats, :ready, 0))

  # `second`: what a source asked earlier had, and which is only shown
  # when no other has better: the photo on screen, or one that doesn't
  # fit the screen (a source with none that fits gives one that doesn't).
  defp first_photo([], _screen, _showing, second), do: second

  defp first_photo([{pid, module} | rest], screen, showing, second) do
    case ask(module, pid, screen, showing) do
      {:ok, photo} ->
        if showing?(photo, showing) or not PictureRail.PhotoFit.fits?(photo, screen),
          do: first_photo(rest, screen, showing, better(second, photo, showing)),
          else: taken(photo, rest, showing)

      :none ->
        first_photo(rest, screen, showing, second)
    end
  end

  defp showing?(photo, showing), do: Map.get(photo, :path) in showing

  # Of two second choices, one that isn't on screen already.
  defp better(:none, photo, _showing), do: {:ok, photo}

  defp better({:ok, earlier}, photo, showing) do
    if showing?(earlier, showing) and not showing?(photo, showing),
      do: {:ok, photo},
      else: {:ok, earlier}
  end

  defp taken(photo, unasked, showing) do
    for {pid, module} <- unasked, do: tell(module, pid, showing)
    {:ok, photo}
  end

  defp tell(module, pid, showing) do
    if function_exported?(module, :release, 2), do: module.release(pid, showing)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp ask(module, pid, screen, showing) do
    module.next(pid, screen, showing)
  catch
    # stopped between the lookup and the call (a settings change)
    :exit, _reason -> :none
  end

  @doc false
  # `[{item, weight}]` in a random order, the heavier the sooner: each
  # place goes to one of those left, with its weight's share of the chance.
  # Those weighing nothing come last.
  @spec by_weight([{term(), non_neg_integer()}]) :: [term()]
  def by_weight(weighted) do
    {heavy, light} = Enum.split_with(weighted, fn {_item, weight} -> weight > 0 end)
    draw(heavy) ++ Enum.shuffle(for {item, _weight} <- light, do: item)
  end

  defp draw([]), do: []

  defp draw(weighted) do
    total = weighted |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    at = :rand.uniform(total)

    {picked, _passed} =
      Enum.reduce_while(weighted, {nil, 0}, fn {item, weight}, {_picked, passed} ->
        if at <= passed + weight,
          do: {:halt, {item, passed}},
          else: {:cont, {nil, passed + weight}}
      end)

    [picked | draw(List.keydelete(weighted, picked, 0))]
  end

  @doc "Every running source's stats, by type."
  @spec all_stats(atom()) :: %{String.t() => stats()}
  def all_stats(registry \\ @registry) do
    for {pid, module} <- running(registry), into: %{}, do: {module.type(), safely(module, pid)}
  end

  defp safely(module, pid) do
    module.stats(pid)
  catch
    :exit, _reason -> unconfigured_stats()
  end

  @doc "The running sources' stats as one (`combine/1`)."
  @spec stats(atom()) :: combined()
  def stats(registry \\ @registry), do: registry |> all_stats() |> combine()

  @doc """
  Several sources' stats (by type) as one: the counts added up, and the
  status of the first that is online, else connecting, else of the first
  there is, in the order of `sources/0`. So one source that works is
  enough for the slideshow, and what's wrong is only said when none does.
  """
  @spec combine(%{String.t() => stats()}) :: combined()
  def combine(by_type) do
    ordered = Enum.sort_by(by_type, fn {type, _stats} -> place(type) end)

    {source, status} =
      Enum.find_value([:online, :connecting, nil], &first_with(ordered, &1)) ||
        {nil, :unconfigured}

    sum = fn key ->
      ordered |> Enum.map(fn {_type, stats} -> Map.fetch!(stats, key) end) |> Enum.sum()
    end

    %{
      status: status,
      source: source,
      photos: sum.(:photos),
      ready: sum.(:ready),
      window: sum.(:window),
      downloading?: Enum.any?(ordered, fn {_type, stats} -> stats.downloading? end),
      sources: Map.new(ordered)
    }
  end

  # The first source with this status (`nil`: any), and its status.
  defp first_with(ordered, wanted) do
    Enum.find_value(ordered, fn {type, %{status: status}} ->
      if wanted in [nil, status], do: {type, status}
    end)
  end

  @doc "Words for a source's own status (`nil` when it has none)."
  @spec status_message(module(), term()) :: String.t() | nil
  def status_message(module, status) do
    if function_exported?(module, :status_message, 1), do: module.status_message(status)
  end
end
