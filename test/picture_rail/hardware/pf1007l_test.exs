defmodule PictureRail.Hardware.PF1007LTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PictureRail.Hardware.PF1007L
  alias PictureRail.Hardware.PF1007L.{Accelerometer, Panel}

  describe "accelerometer" do
    defp g(x, y, z), do: %{x: x, y: y, z: z}

    # A sensor's directory, reading this many hundredths of a g.
    defp sensor(dir, {x, y, z}) do
      for {axis, raw} <- [x: x, y: y, z: z] do
        File.write!(Path.join(dir, "in_accel_#{axis}_raw"), "#{raw}\n")
        File.write!(Path.join(dir, "in_accel_#{axis}_scale"), "0.0980665\n")
      end
    end

    # Without its name, which the device's own would have.
    defp start(device) do
      test = self()
      opts = [device: device, report: &send(test, {:reported, &1})]
      start = {GenServer, :start_link, [Accelerometer, opts]}
      start_supervised!(%{id: Accelerometer, start: start})
    end

    # A poll now, over by the time this returns.
    defp poll(pid) do
      send(pid, :poll)
      GenServer.call(pid, :get)
    end

    @tag :tmp_dir
    test "each change is reported, once", %{tmp_dir: dir} do
      sensor(dir, {-97, 0, 24})
      pid = start(dir)
      assert_receive {:reported, :landscape}
      assert poll(pid) == :landscape
      assert %{x: x} = GenServer.call(pid, :acceleration)
      assert_in_delta x, -0.97, 0.001

      sensor(dir, {0, 56, 85})
      assert poll(pid) == :portrait_x_neg
      assert poll(pid) == :portrait_x_neg
      assert_received {:reported, :portrait_x_neg}
      refute_received {:reported, _}
    end

    @tag :tmp_dir
    test "failed reads keep the orientation, and are logged once in a row", %{tmp_dir: dir} do
      sensor(dir, {-97, 0, 24})
      pid = start(dir)
      assert_receive {:reported, :landscape}

      # `change` runs inside the capture: the sensor's own next poll can
      # come at any time after it, and its line counts too
      failures = fn change ->
        log =
          capture_log(fn ->
            change.()
            for _ <- 1..3, do: assert(poll(pid) == :landscape)
          end)

        length(String.split(log, "Accelerometer: read failed")) - 1
      end

      gone = fn -> File.rm!(Path.join(dir, "in_accel_x_raw")) end
      nothing = fn -> :ok end

      assert failures.(gone) == 1
      assert failures.(nothing) == 0

      # it works again, and then it doesn't
      assert failures.(fn -> sensor(dir, {-97, 0, 24}) end) == 0
      assert failures.(gone) == 1
      refute_received {:reported, _}
    end

    test "without the sensor the app still starts, and the orientation isn't known" do
      assert capture_log(fn -> assert Accelerometer.start_link(device: nil) == :ignore end) =~
               "Accelerometer: not found"

      assert PF1007L.orientation() == :unknown
    end

    @tag :tmp_dir
    test "a reading is each axis's number times its scale, in g", %{tmp_dir: dir} do
      sensor(dir, {-101, 1.2, 25})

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
