defmodule PictureRail.DisplayHoursSetupTest do
  # sets the hardware module
  use ExUnit.Case, async: false

  alias PictureRail.{Settings, Setup}
  alias PictureRail.View.SetupPage
  alias PictureRail.Web.{Form, Page}

  defmodule Backlit do
    def backlight, do: %{path: "/nowhere"}
  end

  defmodule Sensing do
    def backlight, do: %{path: "/nowhere", light: %{path: "/none", dark: 0, bright: 63}}
  end

  setup do
    before = Application.fetch_env(:picture_rail, :hardware)
    Application.put_env(:picture_rail, :hardware, Backlit)

    on_exit(fn ->
      case before do
        {:ok, module} -> Application.put_env(:picture_rail, :hardware, module)
        :error -> Application.delete_env(:picture_rail, :hardware)
      end
    end)
  end

  defp screen_keys, do: for({"screen", f} <- Setup.fields(:display, %{}), do: f.key)

  test "a backlight has the display hours; dimming with the room needs a sensor" do
    assert screen_keys() == ~w(brightness schedule on_at off_at time_zone)

    Application.put_env(:picture_rail, :hardware, Sensing)
    assert screen_keys() == ~w(brightness auto_brightness schedule on_at off_at time_zone)

    Application.put_env(:picture_rail, :hardware, PictureRail.Hardware.Host)
    assert screen_keys() == []
  end

  test "times step by a quarter of an hour, round the clock" do
    on_at = Setup.field(:display, %{}, {"screen", "on_at"})
    assert Setup.step(on_at, "07:00", 1) == "07:15"
    assert Setup.step(on_at, "07:00", -1) == "06:45"
    assert Setup.step(on_at, "23:45", 1) == "00:00"
    assert Setup.step(on_at, "00:00", -1) == "23:45"
    # from between steps, to the next one
    assert Setup.step(on_at, "07:05", 1) == "07:15"
    assert Setup.step(on_at, "07:05", -1) == "07:00"
    assert Setup.step(on_at, nil, 1) == "07:15"
  end

  test "the frame shows the times as steppers and the time zone as text" do
    public = Settings.public(Settings.defaults())
    draft = Setup.draft(:display, public)
    setup = %{section: :display, draft: draft, errors: %{}, choices: %{}}
    rows = SetupPage.field_rows(setup, public, nil)

    assert {:toggle, _, "Off outside display hours", false, nil} =
             List.keyfind(rows, {"screen", "schedule"}, 1)

    assert {:stepper, _, "On at", "07:00", true, true, nil} =
             List.keyfind(rows, {"screen", "on_at"}, 1)

    assert {:text, _, "Time zone", nil, false, nil} =
             List.keyfind(rows, {"screen", "time_zone"}, 1)
  end

  test "the web page has a time input and a list of zones, and reads them back" do
    {:ok, settings} =
      Settings.parse(%{
        "screen" => %{"schedule" => true, "off_at" => "23:30", "time_zone" => "US/Pacific"}
      })

    public = Settings.public(settings)
    inputs = Form.inputs(:display, Setup.draft(:display, public), public, %{}, %{})

    html =
      Page.section("csrf", %{
        section: :display,
        inputs: inputs,
        types: [],
        type: nil,
        message: nil
      })

    assert html =~
             ~s{<input type="time" id="f-screen-off_at" name="f[screen][off_at]" value="23:30">}

    assert html =~ ~s{<option value="Europe/Berlin">Europe/Berlin</option>}
    assert html =~ ~s{<option value="America/Los_Angeles">America/Los Angeles</option>}
    # an older name that's saved stays selectable
    assert html =~ ~s{<option value="US/Pacific" selected>US/Pacific</option>}

    params = %{
      "shown" => ["screen/schedule", "screen/on_at", "screen/off_at", "screen/time_zone"],
      "f" => %{
        "screen" => %{"on_at" => "06:30", "off_at" => "21:00", "time_zone" => "Europe/Berlin"}
      }
    }

    draft = Form.draft(:display, params, public)
    assert draft[{"screen", "schedule"}] == false
    assert draft[{"screen", "on_at"}] == "06:30"
    assert draft[{"screen", "time_zone"}] == "Europe/Berlin"

    values = Setup.values(:display, draft)
    assert values["screen"]["off_at"] == "21:00"

    # "Not set" posts an empty value
    unset = put_in(params, ["f", "screen", "time_zone"], "")
    assert Form.draft(:display, unset, public)[{"screen", "time_zone"}] == nil
  end
end
