defmodule PictureRail.OTA.Activation do
  @moduledoc false
  alias Nerves.Runtime.KVBackend.UBootEnv, as: Environment
  alias PictureRail.OTA.Boot

  def commit(device, release, uuid, slot) do
    changes = metadata(device, release, uuid, slot)

    with {:ok, ^device} <- Boot.ready(),
         :ok <- Environment.save(changes, []),
         {_, 0} <- System.cmd("sync", []),
         {:ok, values} <- Environment.load([]),
         ^changes <- Map.take(values, Map.keys(changes)),
         :ok <- request_boot(device.target) do
      Nerves.Runtime.reboot()
    else
      _ -> {:error, :activation_failed}
    end
  end

  def metadata(device, release, uuid, slot) do
    {platform, arch, fs, part, flags} =
      if device.target == "pf1007l" do
        {"pf1007l", "arm", "f2fs", "/dev/rootdisk0p4",
         %{
           "nerves_fw_booted" => "0",
           "nerves_fw_autovalidate" => "0",
           "upgrade_available" => "1",
           "bootcount" => "0"
         }}
      else
        {"rk3326_frame156", "aarch64", "ext4", "/dev/mmcblk0p9", %{}}
      end

    Map.merge(flags, %{
      "nerves_fw_active" => slot,
      "nerves_fw_validated" => "0",
      "#{slot}.nerves_fw_product" => "picture_rail",
      "#{slot}.nerves_fw_platform" => platform,
      "#{slot}.nerves_fw_architecture" => arch,
      "#{slot}.nerves_fw_version" => release.version,
      "#{slot}.nerves_fw_uuid" => uuid,
      "#{slot}.nerves_fw_application_part0_target" => "/root",
      "#{slot}.nerves_fw_application_part0_devpath" => part,
      "#{slot}.nerves_fw_application_part0_fstype" => fs
    })
  end

  defp request_boot("pf1007l"), do: :ok
  defp request_boot("rk3326_frame156-" <> _), do: File.write("/run/reboot-param", "recovery")
end
