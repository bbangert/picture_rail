defmodule PictureRail.PhotoSource.Supervisor do
  @moduledoc """
  Runs the photo sources that are turned on (`PictureRail.PhotoSource`).

  Holds the registry the running sources are found through
  (`PictureRail.PhotoSource.via/2`), a dynamic supervisor for their
  processes, and `PictureRail.PhotoSource.Manager`, which starts and stops
  them as the settings change.
  """
  use Supervisor

  alias PictureRail.PhotoSource.Manager

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "Check the settings again now (they're also followed through `:settings`)."
  @spec refresh(atom()) :: :ok
  def refresh(name \\ __MODULE__), do: Manager.refresh(manager(name))

  @impl Supervisor
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    registry = Keyword.get(opts, :registry, PictureRail.PhotoSource.Registry)
    sources = Module.concat(name, Sources)

    manager_opts =
      opts
      |> Keyword.take([:settings, :app])
      |> Keyword.merge(name: manager(name), registry: registry, sources: sources)

    children = [
      {Registry, keys: :unique, name: registry},
      {DynamicSupervisor, name: sources, strategy: :one_for_one},
      {Manager, manager_opts}
    ]

    # The manager's idea of what's running is only right as long as the
    # registry and the sources are the ones it started with, and theirs
    # as long as it is the manager that started them: they go together.
    Supervisor.init(children, strategy: :one_for_all)
  end

  defp manager(name), do: Module.concat(name, Manager)
end
