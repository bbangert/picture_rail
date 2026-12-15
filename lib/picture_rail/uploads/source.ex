defmodule PictureRail.Uploads.Source do
  @moduledoc """
  Uploaded photos as a photo source (`PictureRail.PhotoSource`): the
  photos sent to the frame from the settings web page
  (`PictureRail.Uploads`), with nothing to set up and no network needed.

  A pass shows every photo once, in a shuffled order, before any comes
  round again. The web page calls `changed/0` after an upload or a
  removal: new photos go to the front of the pass, so one just sent shows
  next, and removed ones are dropped from it.

  Status (reported to the `:photos` controller): `:online`, or `:empty`
  while there's nothing uploaded yet.
  """

  @behaviour PictureRail.PhotoSource

  use GenServer

  alias PictureRail.{PhotoSource, Uploads}

  @impl PictureRail.PhotoSource
  def type, do: "uploads"

  @impl PictureRail.PhotoSource
  def label, do: "Uploads"

  @impl PictureRail.PhotoSource
  def fields, do: []

  @impl PictureRail.PhotoSource
  def validate(config), do: {:ok, config}

  @impl PictureRail.PhotoSource
  def choices(key, _config), do: {:error, "no choices for #{key}"}

  @doc "Whether the uploads directory can be written to."
  @impl PictureRail.PhotoSource
  def check(_config) do
    dir = PictureRail.Paths.uploads_dir()
    probe = Path.join(dir, ".check")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(probe, ""),
         :ok <- File.rm(probe) do
      :ok
    else
      {:error, reason} -> {:error, "Can't write to the frame: #{:file.format_error(reason)}"}
    end
  end

  @impl PictureRail.PhotoSource
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @impl PictureRail.PhotoSource
  def next(server), do: GenServer.call(server, :next)

  @impl PictureRail.PhotoSource
  def stats(server), do: GenServer.call(server, :stats)

  @impl PictureRail.PhotoSource
  def status_message(:empty), do: "No photos yet. Open Setup to add some from your phone"
  def status_message(_status), do: nil

  @doc """
  Options: `:name`, `:dir` (the uploads directory) and `:notify` (called
  with the stats when they change; by default they go to the `:photos`
  controller). `:config` is accepted and unused: there are no settings.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc """
  Tell the running Uploads source its directory changed (a photo was
  added or removed). Does nothing when another source, or none, is
  running.
  """
  @spec changed(atom()) :: :ok
  def changed(registry \\ PictureRail.PhotoSource.Registry) do
    case PhotoSource.active(registry) do
      {pid, __MODULE__} -> GenServer.cast(pid, :changed)
      _other -> :ok
    end
  end

  # -- GenServer --

  @impl GenServer
  def init(opts) do
    state = %{
      dir: Keyword.get_lazy(opts, :dir, &PictureRail.Paths.uploads_dir/0),
      notify: Keyword.get(opts, :notify, &notify_app/1),
      # every photo by id, and the ids the current pass hasn't shown yet
      photos: %{},
      pass: [],
      current: nil
    }

    {:ok, state, {:continue, :scan}}
  end

  @impl GenServer
  def handle_continue(:scan, state), do: {:noreply, state |> scan() |> notify()}

  @impl GenServer
  def handle_call(:next, _from, state) do
    {reply, state} = take(state)
    {:reply, reply, state}
  end

  def handle_call(:stats, _from, state), do: {:reply, stats_of(state), state}

  @impl GenServer
  def handle_cast(:changed, state), do: {:noreply, state |> scan() |> notify()}

  # The next photo of the pass whose file is still there. A new pass
  # starts when this one runs out, not opening with the photo on screen.
  defp take(%{photos: photos} = state) when map_size(photos) == 0,
    do: {:none, %{state | pass: [], current: nil}}

  defp take(%{pass: []} = state) do
    ids = state.photos |> Map.keys() |> Enum.shuffle()

    ids =
      case ids do
        [first | [_ | _] = rest] when first == state.current -> rest ++ [first]
        ids -> ids
      end

    take(%{state | pass: ids})
  end

  defp take(%{pass: [id | rest]} = state) do
    photo = state.photos[id]

    if File.regular?(photo.path) do
      {{:ok, entry(photo)}, %{state | pass: rest, current: id}}
    else
      # removed behind our back (over SSH): forget it and look again
      take(%{state | pass: rest, photos: Map.delete(state.photos, id)})
    end
  end

  defp entry(photo),
    do: %{id: photo.id, path: photo.path, width: photo.width, height: photo.height, clip: nil}

  defp scan(state) do
    found = Map.new(Uploads.list(state.dir), &{&1.id, &1})
    new = for {id, _photo} <- found, not is_map_key(state.photos, id), do: id
    kept = Enum.filter(state.pass, &is_map_key(found, &1))
    %{state | photos: found, pass: Enum.shuffle(new) ++ kept}
  end

  defp stats_of(%{photos: photos}) do
    count = map_size(photos)

    %{
      status: if(count == 0, do: :empty, else: :online),
      photos: count,
      ready: count,
      window: count,
      downloading?: false
    }
  end

  defp notify(state) do
    state.notify.(stats_of(state))
    state
  end

  defp notify_app(stats) do
    if Process.whereis(PictureRail.App),
      do: Solve.dispatch(PictureRail.App, :photos, :stats, stats)

    :ok
  end
end
