defmodule PictureRail.Hardware.PF1007L do
  @moduledoc """
  AEEZO PF1007L: Allwinner A33, 10.1" 800x1280 panel over DSI, Silead
  GSL1680 touchscreen, SC7A20 accelerometer, AIC8800DC Wi-Fi, Mali-400
  (lima) GPU.

  Needs nerves_system_pf1007l, which has the touchscreen's and the Wi-Fi
  chip's firmware. The panel is mounted upright, so its own orientation is
  portrait (`PictureRail.Hardware.native_portrait?/0`).

  The panel needs a helper run before anything is drawn (`Panel`), and the
  Wi-Fi modules are loaded by `WiFi`.

  The display is drawn with OpenGL ES 2. To try the CPU renderer instead,
  from IEx on the frame:

      PictureRail.View.stop()
      Application.put_env(:picture_rail, :renderer_api, :raster)
      PictureRail.View.start()
  """
  @behaviour PictureRail.Hardware

  alias PictureRail.Hardware
  alias PictureRail.Hardware.PF1007L.{Accelerometer, Panel, WiFi}

  @impl Hardware
  def children, do: [Panel, Accelerometer, WiFi]

  @impl Hardware
  def screen_size, do: Hardware.drm_screen_size(card())

  # The accelerometer starts before the app and never calls into it.
  @impl Hardware
  def orientation do
    if Process.whereis(Accelerometer), do: Accelerometer.get(), else: :unknown
  end

  @impl Hardware
  def emerge_config do
    [
      # One fixed panel: no hotplug polling
      output: %Emerge.Config.DRM{card: "/dev/dri/#{card()}", hotplug_interval_ms: nil},
      renderer: %Emerge.Config.Renderer{
        api: Application.get_env(:picture_rail, :renderer_api, :opengl)
      },
      input: [events: [:touch]]
    ]
  end

  # The GPU is a DRM card of its own, with no connectors, and which of the
  # two is card0 depends on the order they start in.
  defp card, do: Hardware.drm_display_card() || "card0"
end
