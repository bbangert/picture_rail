defmodule PictureRail.OTA.Boot do
  @moduledoc false
  alias Nerves.Runtime.{FwupOps, KV}
  alias PictureRail.OTA.Attempts

  def validate do
    with true <- hardware?(),
         {:ok, %{active: slot}} <- FwupOps.status(),
         # Everything `ready/0` asks for besides the validation itself, before
         # validating: afterwards there's no previous firmware to go back to.
         {:ok, %{slot: ^slot, uuid: uuid}} <- describe(:trial),
         true <-
           Attempts.trial?(
             slot,
             uuid,
             to_string(Application.spec(:picture_rail, :vsn))
           ),
         :ok <- FwupOps.validate(),
         {:ok, %{slot: ^slot, uuid: ^uuid}} <- ready() do
      :ok
    else
      _ -> {:error, :trial_mismatch}
    end
  end

  def ready do
    with :ok <- KV.reload(),
         :validated <- Nerves.Runtime.firmware_validation_status(),
         "1" <- KV.get("nerves_fw_validated") do
      describe(:validated)
    else
      _ -> {:error, :not_ready}
    end
  end

  defp describe(stage) do
    with :ok <- KV.reload(),
         true <- File.regular?("/run/rail-ready"),
         true <- hardware?(),
         {:ok, raw} <- File.read("/run/rail-slot"),
         slot when slot in ["a", "b"] <- String.trim(raw),
         ^slot <- KV.get("nerves_fw_active"),
         "picture_rail" <- KV.get_active("nerves_fw_product"),
         {:ok, target, disk} <- target(KV.get_active("nerves_fw_platform"), slot, stage),
         uuid when is_binary(uuid) and uuid != "" <- KV.get_active("nerves_fw_uuid") do
      {:ok,
       %{
         target: target,
         disk: disk,
         slot: slot,
         uuid: uuid,
         version: to_string(Application.spec(:picture_rail, :vsn))
       }}
    else
      _ -> {:error, :not_ready}
    end
  end

  def hardware? do
    File.dir?("/sys/class/net/wlan0") and
      Enum.any?(Path.wildcard("/sys/class/input/event*/device/name"), fn path ->
        case File.read(path) do
          {:ok, name} -> String.contains?(String.downcase(name), ["silead", "gsl"])
          _ -> false
        end
      end)
  end

  # U-Boot's trial flag is still set until the firmware is validated.
  defp target("pf1007l", _, stage) do
    if (stage == :trial or KV.get("upgrade_available") == "0") and mounted?("/dev/rootdisk0p4"),
      do: {:ok, "pf1007l", "/dev/rootdisk0"}
  end

  # Validating is what names this slot's boot partition and records it.
  defp target("rk3326_frame156", slot, stage) do
    with true <- mounted?("/dev/mmcblk0p9"),
         true <- stage == :trial or (gpt?(slot) and KV.get("nerves_fw_boot_slot") == slot),
         {:ok, raw} <- File.read("/etc/rail/baseline.id"),
         id = String.trim(raw),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, id),
         ^id <- KV.get("picture_rail_baseline") do
      {:ok, "rk3326_frame156-" <> id, "/dev/mmcblk0"}
    end
  end

  defp target(_, _, _), do: :unsupported

  defp mounted?(partition) do
    with {path, 0} <- System.cmd("readlink", ["-f", partition]),
         {:ok, dev} <- File.read("/sys/class/block/#{Path.basename(String.trim(path))}/dev"),
         {:ok, mounts} <- File.read("/proc/self/mountinfo") do
      String.contains?(mounts, " #{String.trim(dev)} / /root rw,")
    else
      _ -> false
    end
  end

  defp gpt?(slot) do
    File.open("/dev/mmcblk0", [:read, :binary], &check_gpt(&1, slot)) == {:ok, true}
  end

  defp check_gpt(io, slot) do
    with {:ok,
          <<"EFI PART", _::binary-size(4), size::little-32, crc::little-32, rest::binary>> =
            header} <- :file.pread(io, 512, 512),
         true <- size in 92..512,
         true <-
           :erlang.crc32(
             binary_part(header, 0, 16) <> <<0::32>> <> binary_part(rest, 0, size - 20)
           ) == crc,
         <<_::binary-size(72), 2::little-64, n::little-32, 128::little-32, checksum::little-32,
           _::binary>> <- header,
         true <- n in 9..128,
         {:ok, entries} <- :file.pread(io, 1024, n * 128),
         true <- :erlang.crc32(entries) == checksum do
      i = if slot == "a", do: 4, else: 5
      binary_part(entries, i * 128 + 56, 10) == <<"b", 0, "o", 0, "o", 0, "t", 0, 0, 0>>
    else
      _ -> false
    end
  end
end
