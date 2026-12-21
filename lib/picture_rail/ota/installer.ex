defmodule PictureRail.OTA.Installer do
  @moduledoc false
  alias PictureRail.OTA.{Activation, Releases}

  def install(device, release, opts) do
    exclusive(fn ->
      with {:ok, ^device} <- opts.boot.ready(),
           :ok <- verify_release(device, release),
           :ok <- opts.store.allow(release),
           {:ok, path} <- opts.transport.download(release) do
        try do
          stage(device, release, opts, path)
        after
          File.rm(path)
        end
      else
        {:ok, _} -> {:error, :device_changed}
        other -> other
      end
    end)
  end

  def exclusive(fun) do
    case :global.trans({__MODULE__, self()}, fun, [node()], 0) do
      :aborted -> {:error, :busy}
      result -> result
    end
  end

  defp verify_release(device, release) do
    if Releases.eligible?(device, release), do: :ok, else: {:error, :invalid_context}
  end

  defp stage(device, release, opts, path) do
    slot = if device.slot == "a", do: "b", else: "a"

    with {:ok, %{size: size, type: :regular}} when size == release.size <- File.lstat(path),
         {_, 0} <- fwup(path, ["-V"]),
         {:ok, uuid} <- identity(device, release, path),
         {:ok, ^device} <- opts.boot.ready(),
         :ok <- opts.store.allow(release),
         {_, 0} <-
           fwup(path, ["-a", "-U", "--verify-writes", "-d", device.disk, "-t", "stage." <> slot]),
         :ok <- opts.store.pending(release, uuid, slot) do
      Activation.commit(device, release, uuid, slot)
    else
      _ -> {:error, :stage_failed}
    end
  end

  defp fwup(path, args),
    do: System.cmd("fwup", ["-i", path] ++ args, stderr_to_stdout: true)

  defp identity(device, release, path) do
    {platform, arch} =
      if device.target == "pf1007l", do: {"pf1007l", "arm"}, else: {"rk3326_frame156", "aarch64"}

    with "picture_rail" <- meta(path, "product"),
         ^platform <- meta(path, "platform"),
         ^arch <- meta(path, "architecture"),
         version when version == release.version <- meta(path, "version"),
         uuid when is_binary(uuid) and uuid != device.uuid <- meta(path, "uuid"),
         true <- Regex.match?(~r/\A[0-9a-f-]{36}\z/, uuid) do
      {:ok, uuid}
    else
      _ -> {:error, :identity}
    end
  end

  defp meta(path, key) do
    case fwup(path, ["-m", "--metadata-key", "meta-" <> key]) do
      {value, 0} -> String.trim(value)
      _ -> nil
    end
  end
end
