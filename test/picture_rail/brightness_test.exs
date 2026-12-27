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

    test "off outside the display hours, and a touch lights it for a while",
         %{tmp_dir: dir} = ctx do
      {:ok, clock} = Agent.start_link(fn -> ~U[2026-12-18 12:00:00Z] end)
      hours = %{schedule: true, on_at: "07:00", off_at: "22:00", time_zone: "Etc/UTC"}
      Agent.update(ctx.settings, fn _ -> Map.merge(@manual, hours) end)
      opts = ctx.opts ++ [now: fn -> Agent.get(clock, & &1) end, wake_ms: 300]

      pid = start_supervised!({Brightness, opts})
      await(dir, "204")

      Agent.update(clock, fn _ -> ~U[2026-12-18 22:00:00Z] end)
      await(dir, "0")

      # written at once, not at the next tick
      Brightness.wake(pid)
      :sys.get_state(pid)
      assert File.read!(Path.join(dir, "brightness")) == "204"
      await(dir, "0")

      Agent.update(clock, fn _ -> ~U[2026-12-19 07:00:00Z] end)
      await(dir, "204")

      Agent.update(ctx.settings, fn _ -> @manual end)
      # let a tick that read the old settings finish before the clock moves
      :sys.get_state(pid)
      Agent.update(clock, fn _ -> ~U[2026-12-19 23:00:00Z] end)
      Process.sleep(20)
      assert Process.alive?(pid)
      assert File.read!(Path.join(dir, "brightness")) == "204"
    end

    test "a touch hears whether it lit a dark screen", %{tmp_dir: dir} = ctx do
      {:ok, clock} = Agent.start_link(fn -> ~U[2026-12-18 12:00:00Z] end)
      hours = %{schedule: true, on_at: "07:00", off_at: "22:00", time_zone: "Etc/UTC"}
      Agent.update(ctx.settings, fn _ -> Map.merge(@manual, hours) end)
      opts = ctx.opts ++ [now: fn -> Agent.get(clock, & &1) end, wake_ms: 60_000]

      pid = start_supervised!({Brightness, opts})
      await(dir, "204")
      # inside the display hours it's on
      assert Brightness.wake(pid) == :ok

      # that touch doesn't keep it on into the night: it's off again when
      # its time is up, here at once
      :sys.replace_state(pid, &%{&1 | awake_until: nil})
      Agent.update(clock, fn _ -> ~U[2026-12-18 22:00:00Z] end)
      await(dir, "0")

      assert Brightness.wake(pid) == :woke
      # the next one, within the minute, finds it lit
      :sys.get_state(pid)
      assert Brightness.wake(pid) == :ok
      assert Brightness.wake(pid) == :ok
    end

    test "waking one that isn't running does nothing" do
      assert Brightness.wake(:no_brightness_here) == :ok
    end

    test "a touch doesn't wait for one that's busy, or fail with one that stops",
         %{tmp_dir: dir} = ctx do
      pid = start_supervised!({Brightness, ctx.opts})
      await(dir, "204")

      :sys.suspend(pid)
      {micros, answer} = :timer.tc(fn -> Brightness.wake(pid) end)
      assert answer == :ok
      assert micros < 100_000
      :sys.resume(pid)

      stop_supervised!(Brightness)
      assert Brightness.wake(pid) == :ok
      # nothing of it is left behind
      assert :persistent_term.get({Brightness, pid}, nil) == nil
    end

    test "a touch on a dark screen hears so though the process is busy", %{tmp_dir: dir} = ctx do
      {:ok, clock} = Agent.start_link(fn -> ~U[2026-12-18 23:00:00Z] end)
      hours = %{schedule: true, on_at: "07:00", off_at: "22:00", time_zone: "Etc/UTC"}
      Agent.update(ctx.settings, fn _ -> Map.merge(@manual, hours) end)
      pid = start_supervised!({Brightness, ctx.opts ++ [now: fn -> Agent.get(clock, & &1) end]})
      await(dir, "0")
      :sys.get_state(pid)

      :sys.suspend(pid)
      assert Brightness.wake(pid) == :woke
      :sys.resume(pid)
      # and it's lit when it gets to it
      await(dir, "204")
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
