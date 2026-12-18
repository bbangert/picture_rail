defmodule PictureRail.DisplayHoursSetupTest do
  # sets the hardware module
  use ExUnit.Case, async: false

  alias PictureRail.App.Setup, as: Controller
  alias PictureRail.{DisplayHours, Settings, Setup}
  alias PictureRail.View.{SetupPage, Theme}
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

  test "the frame shows the times as steppers and the time zone as one to pick" do
    public = Settings.public(Settings.defaults())
    draft = Setup.draft(:display, public)
    setup = %{section: :display, draft: draft, errors: %{}, choices: %{}}
    rows = SetupPage.field_rows(setup, public, nil)

    assert {:toggle, _, "Off outside display hours", false, nil} =
             List.keyfind(rows, {"screen", "schedule"}, 1)

    assert {:stepper, _, "On at", "07:00", true, true, nil} =
             List.keyfind(rows, {"screen", "on_at"}, 1)

    assert {:pick, _, "Time zone", nil, nil} = List.keyfind(rows, {"screen", "time_zone"}, 1)

    set = put_in(setup, [:draft, {"screen", "time_zone"}], "America/Los_Angeles")

    assert {:pick, _, "Time zone", "America/Los Angeles", nil} =
             set |> SetupPage.field_rows(public, nil) |> List.keyfind({"screen", "time_zone"}, 1)
  end

  test "the frame picks a time zone from a list: the part of the world, then the zone" do
    id = {"screen", "time_zone"}
    deps = %{settings: %{settings: Settings.public(Settings.defaults())}}
    state = Controller.open(:display, Controller.init(nil, deps), deps, %{})
    assert state.picking == nil

    # nothing but a time zone is picked, and it has no keyboard
    assert Controller.pick({"screen", "on_at"}, state).picking == nil
    assert Controller.edit(id, state).editing == nil

    state = Controller.pick(id, state)
    assert state.picking == {id, nil}
    # an open list doesn't keep the panel up, and closing the editor closes it
    assert %{picking: {^id, nil}, busy?: false} = Controller.expose(state, deps, nil)
    assert Controller.close(nil, state).picking == nil
    assert Controller.discard(nil, state, deps).picking == nil

    # its pages are its own, from the first for each list
    assert Controller.pick_page(2, Controller.init(nil, deps)).pick_page == 0
    state = Controller.pick_page(2, state)
    assert Controller.expose(state, deps, nil).pick_page == 2
    state = Controller.pick_region("Europe", state)
    assert {state.picking, state.pick_page} == {{id, "Europe"}, 0}
    assert Controller.pick_page(-1, state).pick_page == 0
    assert Controller.pick_region(nil, state).picking == {id, nil}
    assert Controller.pick_cancel(nil, state).picking == nil

    state = Controller.pick_set("Europe/Berlin", state)
    assert state.picking == nil
    assert state.draft[id] == "Europe/Berlin"

    # opens on the part of the world of the zone that's set
    state = Controller.pick(id, state)
    assert state.picking == {id, "Europe"}
    state = Controller.pick_set(nil, state)
    assert state.draft[id] == nil

    # not without the list open
    assert Controller.pick_set("Europe/Berlin", state).draft[id] == nil
  end

  test "the list: a pill per part of the world, then per zone" do
    ctx = %{cols: 4, content_w: 1200, setup: %{}}
    regions = DisplayHours.regions()
    assert {"America", zones} = List.keyfind(regions, "America", 0)
    assert "America/Los_Angeles" in zones
    assert DisplayHours.place("America/Indiana/Knox") == "Indiana/Knox"
    assert DisplayHours.place("Etc/UTC") == "UTC"

    pills = fn blocks -> for {:row, _h, pills, _heading} <- blocks, pill <- pills, do: pill end

    [{:heading, _, "Time zone"} | _] =
      top =
      SetupPage.picker_blocks(ctx, {"Time zone", nil, nil}, Theme.hex(:orange))

    # with Not set and Cancel
    assert length(pills.(top)) == length(regions) + 2

    [{:heading, _, "Time zone: America"} | _] =
      america =
      SetupPage.picker_blocks(
        ctx,
        {"Time zone", "America", "America/Denver"},
        Theme.hex(:orange)
      )

    assert length(pills.(america)) == length(zones) + 2

    # a part of the world there isn't: the parts again
    assert length(
             pills.(
               SetupPage.picker_blocks(
                 ctx,
                 {"Time zone", "Mars", nil},
                 Theme.hex(:orange)
               )
             )
           ) ==
             length(regions) + 2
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
