defmodule PictureRail.BrightnessTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PictureRail.Brightness

  @auto %{brightness: 80, auto_brightness: true}
  @manual %{brightness: 80, auto_brightness: false}

  test "the setting is for a well-lit room, and it's dim in the dark" do
    assert Brightness.target(@auto, 1.0) == 80.0
    assert Brightness.target(@auto, 0.0) == 5.0
    assert Brightness.target(@manual, 0.0) == 80.0
    # no sensor, or one that can't be read
    assert Brightness.target(@auto, nil) == 80.0
  end

  test "it ignores small changes, and follows larger ones all the way in steps" do
    assert Brightness.follow(50.0, 53.0, false) == {50.0, false}
    assert Brightness.follow(50.0, 60.0, false) == {51.5, true}
    assert Brightness.follow(50.0, 40.0, false) == {48.5, true}
    assert Brightness.follow(58.5, 60.0, true) == {60.0, false}
  end

  describe "on a device" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      light = Path.join(dir, "light")
      File.write!(Path.join(dir, "max_brightness"), "255\n")
      File.write!(light, "63\n")
      {:ok, settings} = Agent.start_link(fn -> @auto end)

      opts = [
        hardware: %{path: dir, light: %{path: light, dark: 0, bright: 63}},
        settings: fn -> Agent.get(settings, & &1) end,
        tick_ms: 1
      ]

      %{light: light, settings: settings, opts: opts}
    end

    test "follows the room, and a changed setting", %{tmp_dir: dir} = ctx do
      start_supervised!({Brightness, ctx.opts})
      await(dir, "204")

      File.write!(ctx.light, "0\n")
      await(dir, "13")

      Agent.update(ctx.settings, fn _ -> %{@manual | brightness: 100} end)
      await(dir, "255")
    end

    test "without a backlight it isn't started, or says so once", %{tmp_dir: dir} = ctx do
      assert Brightness.start_link(hardware: nil) == :ignore

      log =
        capture_log(fn ->
          opts = put_in(ctx.opts, [:hardware, :path], Path.join(dir, "none"))
          pid = start_supervised!({Brightness, opts})
          await_failed(pid)
          # time for more tries, which say nothing
          Process.sleep(20)
        end)

      assert length(String.split(log, "can't set the backlight")) == 2
    end

    defp await_failed(pid, tries \\ 1_000) do
      unless :sys.get_state(pid).written == :failed do
        if tries == 0, do: flunk("it never tried the backlight")
        Process.sleep(5)
        await_failed(pid, tries - 1)
      end
    end

    defp await(dir, value, tries \\ 1_000) do
      case File.read(Path.join(dir, "brightness")) do
        {:ok, ^value} ->
          :ok

        other when tries == 0 ->
          flunk("expected #{value}, got #{inspect(other)}")

        _ ->
          Process.sleep(2)
          await(dir, value, tries - 1)
      end
    end
  end
end
