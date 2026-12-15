defmodule PictureRail.Hardware.PF1007LTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PictureRail.Hardware.PF1007L.{Accelerometer, Panel}

  describe "accelerometer" do
    defp g(x, y, z), do: %{x: x, y: y, z: z}

    @tag :tmp_dir
    test "a reading is each axis's number times its scale, in g", %{tmp_dir: dir} do
      for {axis, raw} <- [x: -1010, y: 12, z: 250] do
        File.write!(Path.join(dir, "in_accel_#{axis}_raw"), "#{raw}\n")
        File.write!(Path.join(dir, "in_accel_#{axis}_scale"), "0.009806\n")
      end

      assert {:ok, %{x: x, y: y, z: z}} = Accelerometer.read(dir)
      assert_in_delta x, -1.01, 0.001
      assert_in_delta y, 0.012, 0.001
      assert_in_delta z, 0.25, 0.001

      File.rm!(Path.join(dir, "in_accel_z_raw"))
      assert Accelerometer.read(dir) == {:error, :enoent}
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

    test "takes the console off the screen; without one the app still starts", %{tmp_dir: dir} do
      console = Path.join(dir, "bind")
      assert Panel.start_link(console: console) == :ignore
      assert File.read!(console) == "0\n"

      assert capture_log(fn ->
               assert Panel.start_link(console: Path.join(dir, "no/such")) == :ignore
             end) =~ "the console stays on"
    end
  end
end
