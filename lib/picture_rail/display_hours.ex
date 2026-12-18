defmodule PictureRail.DisplayHours do
  @moduledoc """
  The hours the screen is on (`screen.schedule` and the settings after it):
  from `screen.on_at` to `screen.off_at`, as the clock on the wall reads in
  `screen.time_zone`. Outside them `PictureRail.Brightness` turns the
  backlight off.

  Times are `"HH:MM"`, 24 hours. `off_at` before `on_at` is a day that ends
  after midnight (on at 07:00, off at 01:00).

  Time zones are the IANA names (`"America/Los_Angeles"`), from the `tz`
  library, whose data is compiled in.
  """

  @zone_tab Path.join(Mix.Project.deps_paths()[:tz], "priv")
            |> Path.join("*/zone1970.tab")
            |> Path.wildcard()
            |> List.last()
  @external_resource @zone_tab

  # zone1970.tab: country codes, coordinates, name, comments
  @zones (for line <- File.stream!(@zone_tab),
              not String.starts_with?(line, "#"),
              [_codes, _coordinates, name | _] <- [String.split(String.trim(line), "\t")] do
            name
          end)
         |> Enum.concat(["Etc/UTC"])
         |> Enum.sort()

  @doc "The time zones to choose from: one name for each."
  @spec time_zones() :: [String.t()]
  def time_zones, do: @zones

  @doc """
  The time zones by the part of the world their names start with, for
  picking one in two steps: `[{"America", ["America/Adak", ...]}, ...]`.
  """
  @spec regions() :: [{String.t(), [String.t()]}]
  def regions do
    @zones |> Enum.group_by(&region/1) |> Enum.sort()
  end

  @doc ~s{The part of the world in a zone's name: `"America"`.}
  @spec region(String.t()) :: String.t()
  def region(zone), do: zone |> String.split("/", parts: 2) |> hd()

  @doc ~s{A zone's name as it's shown: `"America/Los Angeles"`.}
  @spec label(String.t()) :: String.t()
  def label(zone), do: String.replace(zone, "_", " ")

  @doc ~s{A zone's name within its region: `"Los Angeles"`, `"Indiana/Knox"`.}
  @spec place(String.t()) :: String.t()
  def place(zone), do: zone |> String.split("/", parts: 2) |> List.last() |> label()

  @doc "Whether `name` is a time zone (older names for one count)."
  @spec time_zone?(term()) :: boolean()
  def time_zone?(name) when is_binary(name),
    do: match?({:ok, _periods}, Tz.PeriodsProvider.periods(name))

  def time_zone?(_name), do: false

  @doc ~s{The minutes after midnight of an `"HH:MM"` time, or `:error`.}
  @spec minutes(term()) :: {:ok, 0..1439} | :error
  def minutes(<<h1, h2, ":", m1, m2>>)
      when h1 in ?0..?2 and h2 in ?0..?9 and m1 in ?0..?5 and m2 in ?0..?9 do
    hours = (h1 - ?0) * 10 + h2 - ?0
    if hours < 24, do: {:ok, hours * 60 + (m1 - ?0) * 10 + m2 - ?0}, else: :error
  end

  def minutes(_time), do: :error

  @doc ~s{Minutes after midnight as `"HH:MM"` (of any day: 1500 is `"01:00"`).}
  @spec time(integer()) :: String.t()
  def time(minutes) do
    minutes = Integer.mod(minutes, 1440)
    pad = &String.pad_leading(Integer.to_string(&1), 2, "0")
    "#{pad.(div(minutes, 60))}:#{pad.(rem(minutes, 60))}"
  end

  @doc """
  Whether the screen is on at `now` with these `screen` settings. It is
  whenever there is no schedule, and when the schedule can't be told (a
  time zone that isn't known any more).
  """
  @spec on?(map(), DateTime.t()) :: boolean()
  def on?(%{schedule: true, on_at: on_at, off_at: off_at, time_zone: zone}, %DateTime{} = now) do
    with {:ok, on} <- minutes(on_at),
         {:ok, off} <- minutes(off_at),
         true <- is_binary(zone),
         {:ok, local} <- DateTime.shift_zone(now, zone, Tz.TimeZoneDatabase) do
      minute = local.hour * 60 + local.minute

      cond do
        on == off -> true
        on < off -> minute >= on and minute < off
        true -> minute >= on or minute < off
      end
    else
      _ -> true
    end
  end

  def on?(_screen, _now), do: true
end
