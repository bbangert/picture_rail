defmodule PictureRail.Settings.Sections do
  @moduledoc """
  The built-in sections of the settings file, declared as
  `PictureRail.Setup.Field`s: Home Assistant, and the screen,
  slideshow, cache, panel and Live Photo timings. Photo sources declare their own
  (`PictureRail.PhotoSource`).
  """

  alias PictureRail.Setup.Field

  @doc "The built-in section names, in the order they're validated."
  @spec names() :: [String.t()]
  def names, do: ~w(home_assistant screen slideshow cache panel live_photo)

  @doc "The fields of a built-in section."
  @spec fields(String.t()) :: [Field.t()]
  def fields("home_assistant") do
    [
      %Field{
        key: "url",
        label: "Server URL",
        type: :url,
        required?: true,
        help: "e.g. http://homeassistant.local:8123"
      },
      %Field{
        key: "token",
        label: "Access token",
        type: :secret,
        required?: true,
        help: "A long-lived access token, from your Home Assistant profile"
      },
      %Field{
        key: "ssl_verify",
        label: "Check the certificate",
        type: :toggle,
        default: true,
        secures?: true,
        help: "Turn off for a self-signed certificate"
      }
    ]
  end

  def fields("screen") do
    [
      %Field{
        key: "brightness",
        label: "Brightness (%)",
        type: :integer,
        default: 80,
        min: 10,
        max: 100,
        step: 10
      },
      %Field{
        key: "auto_brightness",
        label: "Dim with the room",
        type: :toggle,
        default: true,
        help: "Follows the light sensor: the brightness above is for a well-lit room"
      },
      %Field{
        key: "schedule",
        label: "Off outside display hours",
        type: :toggle,
        default: false,
        help:
          "The screen goes dark outside the hours below. A touch lights it for a minute, and does nothing else"
      },
      %Field{key: "on_at", label: "On at", type: :time, default: "07:00", step: 15},
      %Field{key: "off_at", label: "Off at", type: :time, default: "22:00", step: 15},
      %Field{
        key: "time_zone",
        label: "Time zone",
        type: :time_zone,
        max: 64,
        help: "For the display hours, e.g. America/Los_Angeles"
      }
    ]
  end

  def fields("slideshow") do
    [
      %Field{
        key: "interval_ms",
        label: "Photo interval",
        type: :seconds,
        default: 6_000,
        min: 1,
        max: 3_600_000,
        step: 1_000
      },
      %Field{
        key: "fade_ms",
        label: "Fade",
        type: :seconds,
        default: 1_500,
        min: 0,
        max: 10_000,
        step: 250,
        help: "Shorter than the photo interval"
      },
      %Field{
        key: "fitting_only",
        label: "Only photos that fit",
        type: :toggle,
        default: false,
        help: "Skip photos that would leave large black bars, whichever way up the frame is"
      },
      %Field{
        key: "zoom",
        label: "Zoom to fill",
        type: :toggle,
        default: false,
        help: "No black bars: photos fill the screen and their edges are cut off"
      },
      %Field{
        key: "blur",
        label: "Blurred edges",
        type: :toggle,
        default: false,
        help:
          "No black bars: photos are enlarged a little, and a blurred copy fills the rest. Zoom to fill goes before it"
      },
      %Field{
        key: "smart_crop",
        label: "Smart crop",
        type: :toggle,
        default: true,
        help: "When edges are cut off, keep the part with the most to see, not the middle"
      }
    ]
  end

  def fields("cache") do
    [
      %Field{
        key: "window",
        label: "Photos kept ready",
        type: :integer,
        default: 25,
        min: 1,
        max: 200,
        step: 5,
        help: "How many photos are downloaded ahead"
      },
      %Field{key: "include_live_photos", label: "Live Photos", type: :toggle, default: true}
    ]
  end

  def fields("panel") do
    [
      %Field{
        key: "timeout_ms",
        label: "Panel hides after",
        type: :seconds,
        default: 30_000,
        min: 1,
        max: 600_000,
        step: 5_000
      },
      %Field{
        key: "long_press_ms",
        label: "Long press",
        type: :seconds,
        default: 500,
        min: 1,
        max: 5_000,
        step: 100
      }
    ]
  end

  def fields("live_photo") do
    [
      # Not shown until Live Photos play: nothing reads it yet.
      %Field{
        key: "pause_ms",
        label: "Live Photo pause",
        type: :seconds,
        default: 3_000,
        min: 0,
        max: 60_000,
        step: 500,
        ui?: false
      }
    ]
  end

  @doc """
  The defaults of a section without credentials, with atom keys (the shape
  of `PictureRail.Settings`' timing sections).
  """
  @spec defaults(String.t()) :: map()
  def defaults(name), do: Map.new(fields(name), &{atom_key(&1.key), &1.default})

  @atom_keys Map.new(
               ~w(brightness auto_brightness schedule on_at off_at time_zone interval_ms fade_ms fitting_only zoom blur smart_crop window include_live_photos timeout_ms long_press_ms pause_ms)a,
               &{Atom.to_string(&1), &1}
             )

  @doc "The atom key of a timing section's field."
  @spec atom_key(String.t()) :: atom()
  def atom_key(key), do: Map.fetch!(@atom_keys, key)
end
