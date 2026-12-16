defmodule PictureRail.Hardware.IIOTest do
  use ExUnit.Case, async: true

  alias PictureRail.Hardware.IIO

  @moduletag :tmp_dir

  test "sensors are found by name", %{tmp_dir: dir} do
    for {n, name} <- [{0, "axp22x-adc"}, {1, "sc7a20"}] do
      device = Path.join(dir, "iio:device#{n}")
      File.mkdir_p!(device)
      File.write!(Path.join(device, "name"), name <> "\n")
    end

    assert IIO.device("sc7a20", dir) == Path.join(dir, "iio:device1")
    assert IIO.device("sun4i-lradc", dir) == nil
  end

  test "numbers, whole or not", %{tmp_dir: dir} do
    path = Path.join(dir, "value")

    for {text, value} <- [{"-12\n", -12.0}, {"0.0098\n", 0.0098}] do
      File.write!(path, text)
      assert IIO.number(path) == {:ok, value}
    end

    File.write!(path, "n/a")
    assert {:error, {:not_a_number, "n/a"}} = IIO.number(path)
    assert IIO.number(Path.join(dir, "none")) == {:error, :enoent}
  end
end
