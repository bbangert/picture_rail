defmodule PictureRail.DisplayHoursTest do
  use ExUnit.Case, async: true

  alias PictureRail.DisplayHours

  @day %{schedule: true, on_at: "07:00", off_at: "22:00", time_zone: "America/Los_Angeles"}

  test "times are HH:MM, 24 hours" do
    assert DisplayHours.minutes("00:00") == {:ok, 0}
    assert DisplayHours.minutes("23:59") == {:ok, 1439}

    for bad <- [
          "24:00",
          "7:00",
          "07:60",
          "0700",
          "ab:cd",
          "-1:00",
          "+7:00",
          "07:+5",
          "29:00",
          "07:00 ",
          nil,
          700
        ],
        do: assert(DisplayHours.minutes(bad) == :error)

    assert DisplayHours.time(450) == "07:30"
    assert DisplayHours.time(1500) == "01:00"
    assert DisplayHours.time(-15) == "23:45"
  end

  test "time zones are IANA names, older ones too" do
    assert "America/Los_Angeles" in DisplayHours.time_zones()
    assert "Etc/UTC" in DisplayHours.time_zones()
    assert Enum.all?(DisplayHours.time_zones(), &DisplayHours.time_zone?/1)
    assert DisplayHours.time_zone?("US/Pacific")
    refute DisplayHours.time_zone?("Mars/Olympus")
    refute DisplayHours.time_zone?(nil)
  end

  test "on between the two times, by the clock on the wall there" do
    # winter: 8 hours behind UTC
    refute DisplayHours.on?(@day, ~U[2026-12-18 14:59:59Z])
    assert DisplayHours.on?(@day, ~U[2026-12-18 15:00:00Z])
    assert DisplayHours.on?(@day, ~U[2026-12-19 05:59:59Z])
    refute DisplayHours.on?(@day, ~U[2026-12-19 06:00:00Z])
    # summer: 7
    refute DisplayHours.on?(@day, ~U[2026-07-01 13:59:59Z])
    assert DisplayHours.on?(@day, ~U[2026-07-01 14:00:00Z])
  end

  test "a day can end after midnight" do
    late = %{@day | off_at: "01:00", time_zone: "Etc/UTC"}
    assert DisplayHours.on?(late, ~U[2026-12-18 23:30:00Z])
    assert DisplayHours.on?(late, ~U[2026-12-18 00:59:00Z])
    refute DisplayHours.on?(late, ~U[2026-12-18 01:00:00Z])
    refute DisplayHours.on?(late, ~U[2026-12-18 06:59:00Z])
    assert DisplayHours.on?(late, ~U[2026-12-18 07:00:00Z])
  end

  test "on when there's no schedule, or none that can be told" do
    night = ~U[2026-12-18 10:00:00Z]
    refute DisplayHours.on?(@day, night)
    assert DisplayHours.on?(%{@day | schedule: false}, night)
    assert DisplayHours.on?(%{@day | time_zone: nil}, night)
    assert DisplayHours.on?(%{@day | time_zone: "Mars/Olympus"}, night)
    assert DisplayHours.on?(%{@day | on_at: "soon"}, night)
    assert DisplayHours.on?(%{@day | off_at: "07:00"}, night)
    assert DisplayHours.on?(%{brightness: 80, auto_brightness: true}, night)
  end
end
