defmodule PictureRail.Hardware.PF1007LTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PictureRail.Hardware.PF1007L.{Accelerometer, Panel}

  describe "accelerometer" do
    defp g(x, y, z), do: %{x: x, y: y, z: z}

    test "a sample is three left-justified 12-bit numbers" do
      data =
        <<576 * 16::little-signed-16, -512 * 16::little-signed-16, 1024 * 16::little-signed-16>>

      assert Accelerometer.decode(data) == %{x: 0.5625, y: -0.5, z: 1.0}
    end

    test "the orientation is found while leaning back on the stand" do
      # the first is as read on a frame standing in landscape; the rest follow from it
      assert Accelerometer.classify(g(-0.97, 0.0, 0.24), :unknown) == :landscape
      assert Accelerometer.classify(g(0.56, 0.0, 0.85), :unknown) == :landscape_inverted
      assert Accelerometer.classify(g(0.0, -0.56, 0.85), :unknown) == :portrait_x_pos
      assert Accelerometer.classify(g(0.0, 0.56, 0.85), :unknown) == :portrait_x_neg
    end

    test "lying down is flat; halfway between two keeps the previous one" do
      assert Accelerometer.classify(g(0.05, -0.1, 1.0), :landscape) == :flat
      assert Accelerometer.classify(g(0.5, -0.5, 0.7), :portrait_x_pos) == :portrait_x_pos
    end
  end

  describe "panel" do
    @describetag :tmp_dir

    test "takes the console off the screen and runs the helper", %{tmp_dir: dir} do
      console = Path.join(dir, "bind")
      ran = Path.join(dir, "ran")
      helper = Path.join(dir, "helper")
      File.write!(helper, "#!/bin/sh\ntouch #{ran}\n")
      File.chmod!(helper, 0o755)

      assert Panel.start_link(console: console, helper: helper) == :ignore
      assert File.read!(console) == "0\n"
      assert File.exists?(ran)
    end

    test "a helper that fails or isn't there doesn't stop the app", %{tmp_dir: dir} do
      opts = [console: Path.join(dir, "no/such"), helper: Path.join(dir, "none")]

      assert capture_log(fn -> assert Panel.start_link(opts) == :ignore end) =~
               "Panel: setup failed"
    end
  end
end
