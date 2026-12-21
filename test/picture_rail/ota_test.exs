defmodule PictureRail.OTATest do
  use ExUnit.Case, async: true
  alias PictureRail.OTA.Releases

  test "host does not start OTA" do
    refute Process.whereis(PictureRail.OTA)
  end

  test "only this device's asset in a newer stable release can advance" do
    device = %{target: "pf1007l", version: "0.1.0"}
    url = "https://api.github.com/repos/bbangert/picture_rail/releases/assets/1"
    assets = [%{name: "pf1007l-0.2.0.fw", size: 50, url: url}]

    assert {:ok, %{asset: "pf1007l-0.2.0.fw", size: 50, url: ^url, version: "0.2.0"} = release} =
             Releases.select(device, "0.2.0", assets)

    assert Releases.eligible?(device, release)
    refute Releases.eligible?(%{device | version: "0.2.0"}, release)
    refute Releases.eligible?(%{device | target: "rk3326_frame156-other"}, release)
    refute Releases.eligible?(device, %{release | size: 0})

    assert :unsupported =
             Releases.select(%{device | target: "rk3326_frame156-other"}, "0.2.0", assets)

    assert :unsupported = Releases.select(device, "0.3.0", assets)
    assert :current = Releases.select(%{device | version: "0.2.0"}, "0.2.0", assets)
    assert :current = Releases.select(%{device | version: "1.0.0"}, "0.2.0", assets)
    assert {:error, :bad_release} = Releases.select(device, "0.2.0-rc.1", assets)
    assert {:error, :bad_asset} = Releases.select(device, "0.2.0", assets ++ assets)

    for bad <- [%{size: 0}, %{size: 268_435_457}, %{url: "https://example.com/pf1007l-0.2.0.fw"}] do
      assert {:error, :bad_asset} =
               Releases.select(device, "0.2.0", [Map.merge(hd(assets), bad)])
    end
  end

  @tag :tmp_dir
  test "a failed trial cannot be replayed after reboot", %{tmp_dir: dir} do
    alias PictureRail.OTA.Attempts
    path = Path.join(dir, "ledger")
    release = %{version: "1.1.0"}
    assert {:error, :invalid_ledger} = Attempts.allow(release, path)
    File.write!(path, "bad")
    assert {:error, :invalid_ledger} = Attempts.allow(release, path)
    File.write!(path, Jason.encode!(%{status: "initial"}))
    assert :ok = Attempts.pending(release, "id", "b", path)
    assert {:error, :quarantined} = Attempts.allow(release, path)
    assert :ok = Attempts.reconcile(%{slot: "a"}, path)
    assert {:error, :quarantined} = Attempts.allow(release, path)
    assert {:error, :quarantined} = Attempts.allow(%{version: "1.0.0"}, path)
    assert :ok = Attempts.allow(%{version: "1.2.0"}, path)
  end

  test "a second writer is refused" do
    alias PictureRail.OTA.Installer

    Installer.exclusive(fn ->
      task = Task.async(fn -> Installer.exclusive(fn -> :unexpected end) end)
      assert {:error, :busy} = Task.await(task)
    end)
  end

  defmodule Fake do
    def ready, do: {:ok, %{target: "pf1007l"}}
    def reconcile(_), do: Process.get(:reconcile, :ok)
    def latest(_), do: Process.get(:fresh)
    def install(_, release, _), do: send(self(), {:install, release})
  end

  test "failed asynchronous checks never reuse the previous release" do
    opts = %{boot: Fake, transport: Fake, store: Fake, flash: Fake, clock: fn -> true end}
    Process.put(:fresh, {:ok, :release})
    PictureRail.OTA.check(opts)
    assert_received {:install, :release}

    for result <- [{:error, :timeout}, :unsupported, :current, {:error, :bad_asset}] do
      Process.put(:fresh, result)
      assert PictureRail.OTA.check(opts) == result
      refute_received {:install, _}
    end

    Process.put(:fresh, {:ok, :release})
    assert {:error, :unsynchronized} = PictureRail.OTA.check(%{opts | clock: fn -> false end})
    Process.put(:reconcile, {:error, :invalid_ledger})
    assert {:error, :invalid_ledger} = PictureRail.OTA.check(opts)
    refute_received {:install, _}
  end

  test "a settled check waits a day, a failed one backs off up to six hours" do
    minute = :timer.minutes(1)
    day = :timer.hours(24)

    for result <- [:ok, :current, :unsupported, {:error, :quarantined}] do
      assert {^day, ^minute} = PictureRail.OTA.pace(result, 8 * minute)
    end

    assert {^minute, backoff} = PictureRail.OTA.pace({:error, :timeout}, minute)
    assert backoff == 2 * minute
    assert {_, six} = PictureRail.OTA.pace(:failed, :timer.hours(5))
    assert six == :timer.hours(6)
  end

  defmodule Store do
    def ready, do: {:ok, %{target: "pf1007l", version: "0.1.0"}}
    def allow(_), do: Process.get(:allow, :ok)
    def download(release), do: send(self(), {:download, release})
  end

  test "nothing is downloaded for a release the device or its ledger refuses" do
    alias PictureRail.OTA.Installer
    {:ok, device} = Store.ready()
    opts = %{boot: Store, store: Store, transport: Store}
    release = %{asset: "pf1007l-0.2.0.fw", size: 50, version: "0.2.0", url: "u"}

    assert {:error, :invalid_context} =
             Installer.install(device, %{release | version: "0.1.0"}, opts)

    assert {:error, :device_changed} =
             Installer.install(%{device | version: "0.0.9"}, release, opts)

    Process.put(:allow, {:error, :quarantined})
    assert {:error, :quarantined} = Installer.install(device, release, opts)
    refute_received {:download, _}
  end

  test "space is checked before requesting any bytes" do
    assert {:error, :low_space} = Releases.download(%{size: 1}, fn -> {:ok, 1024} end)
  end

  @tag :tmp_dir
  test "ledger persistence failure leaves the previous state intact", %{tmp_dir: dir} do
    alias PictureRail.OTA.Attempts
    file = Path.join(dir, "ledger")
    File.write!(file, ~s({"status":"initial"}))
    File.mkdir!(file <> ".tmp")
    release = %{version: "0.3.0"}
    assert {:error, :persistence} = Attempts.pending(release, "new", "b", file)
    assert :ok = Attempts.allow(release, file)
  end

  @tag :tmp_dir
  test "an accepted version is never staged again", %{tmp_dir: dir} do
    alias PictureRail.OTA.Attempts
    path = Path.join(dir, "ledger")
    File.write!(path, ~s({"status":"initial"}))
    release = %{version: "0.3.0"}
    assert :ok = Attempts.pending(release, "new", "b", path)
    assert :ok = Attempts.reconcile(%{slot: "b", uuid: "new", version: "0.3.0"}, path)
    assert {:error, :quarantined} = Attempts.allow(release, path)
    assert :ok = Attempts.allow(%{version: "0.3.1"}, path)
    File.write!(path, ~s({"status":"initial","counter":0}))
    assert {:error, :invalid_ledger} = Attempts.allow(release, path)
  end

  test "trial metadata is scoped to the inactive slot" do
    alias PictureRail.OTA.Activation

    for target <- ["rk3326_frame156-test", "pf1007l"], slot <- ["a", "b"] do
      values = Activation.metadata(%{target: target}, %{version: "1.1.0"}, "candidate", slot)
      assert values["nerves_fw_active"] == slot
      assert values["nerves_fw_validated"] == "0"
      assert values["#{slot}.nerves_fw_uuid"] == "candidate"
      assert Map.has_key?(values, "upgrade_available") == (target == "pf1007l")
      refute Map.has_key?(values, "rail_setup")
    end
  end

  test "a check waits its turn, and doesn't settle a trial while firmware is being installed" do
    defmodule Busy do
      def ready, do: send(:ota_busy_test, :asked) && {:error, :not_ready}
    end

    Process.register(self(), :ota_busy_test)

    alias PictureRail.OTA.Installer

    Installer.exclusive(fn ->
      task = Task.async(fn -> PictureRail.OTA.check(%{boot: Busy}) end)
      assert {:error, :busy} = Task.await(task)
    end)

    refute_received :asked
    assert {:error, :not_ready} = PictureRail.OTA.check(%{boot: Busy})
    assert_received :asked
  end

  describe "firmware its owner sends" do
    defmodule Ready do
      def ready, do: Process.get(:ready, {:ok, %{target: "pf1007l", version: "0.1.0", slot: "a"}})
      def reconcile(_device), do: Process.get(:reconcile, :ok)
    end

    @tag :tmp_dir
    test "is refused and removed when it isn't firmware", %{tmp_dir: dir} do
      alias PictureRail.OTA.Installer
      opts = %{boot: Ready, store: Ready}

      for contents <- ["", "not firmware"] do
        file = Path.join(dir, "owner.fw")
        File.write!(file, contents)
        assert {:error, :bad_file} = Installer.install_file(file, opts)
        refute File.exists?(file)
      end

      assert {:error, :bad_file} = Installer.install_file(Path.join(dir, "missing.fw"), opts)
    end

    @tag :tmp_dir
    test "is refused and removed while the frame isn't ready for an update", %{tmp_dir: dir} do
      alias PictureRail.OTA.Installer
      file = Path.join(dir, "owner.fw")

      for {key, error} <- [ready: {:error, :not_ready}, reconcile: {:error, :inconsistent_trial}] do
        File.write!(file, "not read")
        Process.put(key, error)
        assert ^error = Installer.install_file(file, %{boot: Ready, store: Ready})
        refute File.exists?(file)
        Process.delete(key)
      end
    end

    @tag :tmp_dir
    test "is recorded as a trial whatever its version, but not over another trial", %{
      tmp_dir: dir
    } do
      alias PictureRail.OTA.Attempts
      path = Path.join(dir, "ledger")
      assert {:error, :invalid_ledger} = Attempts.force(%{version: "0.3.0"}, "one", "b", path)

      File.write!(path, ~s({"status":"initial"}))
      assert :ok = Attempts.pending(%{version: "0.3.0"}, "one", "b", path)
      assert {:error, :quarantined} = Attempts.force(%{version: "0.2.0"}, "two", "a", path)

      # accepted: the updater won't go back, the owner may
      assert :ok = Attempts.reconcile(%{slot: "b", uuid: "one", version: "0.3.0"}, path)
      assert {:error, :quarantined} = Attempts.allow(%{version: "0.2.0"}, path)
      assert :ok = Attempts.force(%{version: "0.2.0"}, "two", "a", path)

      # failed: the same version again
      assert :ok = Attempts.reconcile(%{slot: "b"}, path)
      assert {:error, :quarantined} = Attempts.allow(%{version: "0.2.0"}, path)
      assert :ok = Attempts.force(%{version: "0.2.0"}, "three", "a", path)
      assert :ok = Attempts.reconcile(%{slot: "a", uuid: "three", version: "0.2.0"}, path)
      assert :ok = Attempts.allow(%{version: "0.2.1"}, path)
    end
  end
end
