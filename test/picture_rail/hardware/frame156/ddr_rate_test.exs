defmodule PictureRail.Hardware.Frame156.DdrRateTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PictureRail.Hardware.Frame156.DdrRate

  @moduletag :tmp_dir

  defp devfreq(dir, rates) do
    File.mkdir_p!(Path.join(dir, "userspace"))
    File.write!(Path.join(dir, "userspace/set_freq"), "")
    File.write!(Path.join(dir, "available_frequencies"), rates)
    File.write!(Path.join(dir, "cur_freq"), "332000000\n")
    dir
  end

  defp set_freq(dir), do: File.read!(Path.join(dir, "userspace/set_freq"))

  test "asks for the RK809 board's highest rate", %{tmp_dir: dir} do
    capture_log(fn -> DdrRate.run(devfreq(dir, "194000000 328000000 400000000\n")) end)
    assert set_freq(dir) == "400000000"
  end

  test "asks for the RK805 board's highest rate", %{tmp_dir: dir} do
    capture_log(fn -> DdrRate.run(devfreq(dir, "328000000 666000000\n")) end)
    assert set_freq(dir) == "666000000"
  end

  test "leaves the rate alone when the driver lists none", %{tmp_dir: dir} do
    log = capture_log(fn -> DdrRate.run(devfreq(dir, "\n")) end)
    assert log =~ "no_rates"
    assert set_freq(dir) == ""
  end

  test "does nothing without the DMC driver", %{tmp_dir: dir} do
    assert capture_log(fn -> DdrRate.run(dir) end) =~ "leaving DDR alone"
    assert File.ls!(dir) == []
  end
end
