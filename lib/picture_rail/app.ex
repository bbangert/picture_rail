defmodule PictureRail.App do
  @moduledoc """
  The Solve application: Picture Rail's state, as a graph of controllers.

  | Controller | Exposes |
  |---|---|
  | `:settings` | settings without credentials, file status |
  | `:orientation` | the UI's orientation and rotation |
  | `:panel` | whether the panel is up, its view, the idle timeout |
  | `:photos` | the photo source's status and counts |
  | `:slideshow` | the photo on screen, the one fading out, whether it's held |
  | `:setup` | the Setup page's editor |
  | `:network` | Wi-Fi status, networks around, a join on trial |
  | `:pairing` | the code for pairing a phone with the settings web page |
  | `:ha` | Home Assistant status and the panel view's slice of the model |

  Outside processes (the settings watcher, the orientation sensor, the
  photo source, the Home Assistant connection) feed it with
  `Solve.dispatch/4`; the viewport subscribes with `Solve.Lookup`.
  """
  use Solve

  alias PictureRail.HA.Picture
  alias PictureRail.Network
  alias PictureRail.Settings.Watcher
  alias PictureRail.Web.Pairing

  @impl Solve
  def controllers do
    [
      controller!(name: :settings, module: PictureRail.App.Settings),
      controller!(name: :orientation, module: PictureRail.App.Orientation),
      controller!(name: :network, module: PictureRail.App.Network),
      controller!(
        name: :pairing,
        module: PictureRail.App.Pairing,
        dependencies: [:network],
        callbacks: %{forget: &forget_paired/0}
      ),
      controller!(
        name: :setup,
        module: PictureRail.App.Setup,
        dependencies: [:settings, :network],
        callbacks: %{
          run: &run_task/1,
          stored: &stored/1,
          save: &Watcher.update/1,
          join: &Network.join/3,
          wifi_watch: &wifi_watch/0
        }
      ),
      controller!(
        name: :panel,
        module: PictureRail.App.Panel,
        dependencies: [:settings, :setup],
        callbacks: %{
          open_setup: fn section -> dispatch(:setup, :open, section) end,
          first_boot?: &first_boot?/1,
          viewing: fn view -> dispatch(:pictures, :view, view) end
        }
      ),
      controller!(
        name: :pictures,
        module: PictureRail.App.Pictures,
        callbacks: %{fetch: &fetch_picture/2, discard: &Picture.discard/1}
      ),
      controller!(name: :photos, module: PictureRail.App.Photos),
      controller!(
        name: :slideshow,
        module: PictureRail.App.Slideshow,
        dependencies: [:settings, :panel, :orientation],
        callbacks: %{
          next_photo: &PictureRail.PhotoSource.next/2,
          run: &run_task/1,
          look: &PictureRail.PhotoLook.look/2,
          discard: &File.rm/1,
          screen_size: fn -> PictureRail.Hardware.impl().screen_size() end
        }
      ),
      controller!(
        name: :ha,
        module: PictureRail.App.HA,
        dependencies: [:panel],
        callbacks: %{
          call_service: &call_service/1,
          open: fn view -> dispatch(:panel, :open, view) end,
          activity: fn -> dispatch(:panel, :activity, nil) end
        }
      )
    ]
  end

  # Runs from the `:ha` controller, which gets the task's reply.
  defp call_service(%{domain: domain, service: service, entity_id: entity_id} = request) do
    call = %Hassock.ServiceCall{
      domain: domain,
      service: service,
      target: %{entity_id: entity_id},
      service_data: Map.get(request, :data, %{})
    }

    Task.Supervisor.async_nolink(PictureRail.TaskSup, fn ->
      Hassock.call_service(PictureRail.HA.Connection, call)
    end)
  end

  # Runs from the `:pictures` controller, which gets the task's reply.
  defp fetch_picture(entity_id, last) do
    Task.Supervisor.async_nolink(PictureRail.TaskSup, fn ->
      Picture.fetch(entity_id, last)
    end)
  end

  # Setup's slow work (talking to a photo source, saving); the `:setup`
  # controller gets the task's reply.
  defp run_task(fun), do: Task.Supervisor.async_nolink(PictureRail.TaskSup, fun)

  defp wifi_watch do
    if Process.whereis(Network), do: Network.watch()
    :ok
  end

  # A saved section with its credentials, read inside those tasks only.
  defp stored(name), do: PictureRail.Settings.values(PictureRail.Settings.current(), name)

  # Every web page session ends (the sessions' secret is replaced).
  defp forget_paired do
    if Process.whereis(Pairing), do: Pairing.forget(), else: :ok
  end

  @doc false
  # Nothing to show and no way to set it up from a phone: no Wi-Fi or
  # Ethernet, and nothing in the settings. Not without the network (it
  # isn't started in tests), nor if its backend can't answer.
  @spec first_boot?(map()) :: boolean()
  def first_boot?(configured) do
    if Process.whereis(Network) do
      backend = Network.Backend.impl()

      Network.first_boot?(
        backend.configured_networks?(),
        backend.ethernet_up?(),
        configured
      )
    else
      false
    end
  catch
    :exit, _reason -> false
  end
end
