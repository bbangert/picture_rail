defmodule PictureRail.Hardware do
  @moduledoc """
  What differs between the devices Picture Rail runs on.

  Each supported device has a module implementing this behaviour, chosen
  with `config :picture_rail, hardware: Module` in the target's config file
  (`config/<target>.exs`). `PictureRail.Hardware.Host` is used for
  development on a laptop.

  A hardware module that can sense its orientation reports it with
  `PictureRail.Orientation.report/1`; one that can't simply doesn't, and the
  UI stays in its configured default orientation.
  """

  @doc """
  Processes the device needs (sensors, boot-time tweaks), started before
  the rest of the app.
  """
  @callback children() :: [Supervisor.child_spec() | {module(), term()} | module()]

  @doc """
  Emerge settings for this device's screen: `:output`, `:renderer` and
  `:input` fields of `Emerge.Config`. Fields left out keep Emerge's
  defaults.
  """
  @callback emerge_config() :: keyword()

  @doc """
  The screen's size in pixels, `{width, height}`, or `nil` to learn it from
  Emerge's `:resize` events (a desktop window). DRM output sends no resize
  event, and a portrait UI needs the size to lay itself out.
  """
  @callback screen_size() :: {pos_integer(), pos_integer()} | nil

  @doc """
  Which way up the display is now, from the device's sensor, or `:unknown`
  (no sensor, or no reading yet). The UI starts from this, since sensors
  report only changes.
  """
  @callback orientation() :: PictureRail.Orientation.reading() | :unknown

  @doc """
  The screen's backlight, if its brightness can be set: its directory in
  `/sys/class/backlight` and, with a light sensor, the sensor's file and
  what it reads in the dark and in a bright room.
  """
  @callback backlight() :: backlight() | nil
  @optional_callbacks backlight: 0

  @type backlight :: %{
          required(:path) => Path.t(),
          optional(:light) => %{path: Path.t(), dark: number(), bright: number()} | nil
        }

  @doc "The backlight of the device this runs on (`c:backlight/0`), or `nil`."
  @spec backlight() :: backlight() | nil
  def backlight do
    impl = impl()

    if Code.ensure_loaded?(impl) and function_exported?(impl, :backlight, 0),
      do: impl.backlight(),
      else: nil
  end

  @doc """
  The mode of the first connected connector on a DRM card, read from
  sysfs (`/sys/class/drm/<card>-*/modes`), or `nil`.
  """
  @spec drm_screen_size(String.t(), Path.t()) :: {pos_integer(), pos_integer()} | nil
  def drm_screen_size(card \\ "card0", sysfs \\ "/sys/class/drm") do
    Path.join(sysfs, "#{card}-*")
    |> Path.wildcard()
    |> Enum.find_value(fn connector ->
      with {:ok, "connected" <> _} <- File.read(Path.join(connector, "status")),
           {:ok, modes} <- File.read(Path.join(connector, "modes")),
           [mode | _] <- String.split(modes, "\n", trim: true),
           [w, h] <- String.split(mode, "x"),
           {w, ""} <- Integer.parse(w),
           {h, _} <- Integer.parse(h) do
        {w, h}
      else
        _ -> nil
      end
    end)
  end

  @doc """
  The DRM card with a display on it (`"card0"`), or `nil`: the one that has
  connectors. A GPU can be a card of its own, with none.
  """
  @spec drm_display_card(Path.t()) :: String.t() | nil
  def drm_display_card(sysfs \\ "/sys/class/drm") do
    Path.join(sysfs, "card*-*")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.find_value(fn connector ->
      case File.read(Path.join(connector, "status")) do
        {:ok, "connected" <> _} -> connector |> Path.basename() |> String.split("-") |> hd()
        _ -> nil
      end
    end)
  end

  @doc """
  Whether the screen itself is taller than wide, so that the UI is upright
  without any rotation when the device stands in portrait.
  """
  @spec native_portrait?() :: boolean()
  def native_portrait? do
    case impl().screen_size() do
      {width, height} -> height > width
      nil -> false
    end
  end

  @doc "The configured hardware module."
  @spec impl() :: module()
  def impl, do: Application.get_env(:picture_rail, :hardware, PictureRail.Hardware.Host)
end
