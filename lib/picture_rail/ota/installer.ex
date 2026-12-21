defmodule PictureRail.OTA.Installer do
  @moduledoc false
  alias PictureRail.OTA.{Activation, Releases}

  # As lib/picture_rail/ota/releases.ex allows a download.
  @limit 268_435_456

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

  @doc """
  Install the firmware file at `path`, sent by its owner rather than found
  by the updater (`PictureRail.OTA.install_file/1`). Staged, checked and
  tried like a release, on the inactive slot, but any version may be sent:
  an older one, or one whose trial failed. The file is removed either way.
  """
  def install_file(path, opts) do
    exclusive(fn ->
      try do
        with {:ok, device} <- opts.boot.ready(),
             :ok <- opts.store.reconcile(device),
             :ok <- File.mkdir_p(Path.dirname(path)),
             {:ok, release} <- describe_file(path) do
          stage(device, release, %{opts | store: owner(opts.store)}, path)
        end
      after
        File.rm(path)
      end
    end)
  end

  defp describe_file(path) do
    with {:ok, %{size: size, type: :regular}} when size in 1..@limit <- File.lstat(path),
         version when is_binary(version) <- meta(path, "version"),
         {:ok, _version} <- Version.parse(version) do
      {:ok, %{asset: Path.basename(path), size: size, version: version}}
    else
      _ -> {:error, :bad_file}
    end
  end

  # What the owner sends isn't held to the ledger's order of versions. The
  # trial is still recorded: validation asks for it.
  defp owner(store) do
    %{allow: fn _release -> :ok end, pending: &store.force/3}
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
         :ok <- allow(opts.store, release),
         {_, 0} <-
           fwup(path, ["-a", "-U", "--verify-writes", "-d", device.disk, "-t", "stage." <> slot]),
         :ok <- pending(opts.store, release, uuid, slot) do
      # The slot holds it now, and the restart that follows a commit comes
      # before any cleanup after this call.
      _ = File.rm(path)
      Activation.commit(device, release, uuid, slot)
    else
      _ -> {:error, :stage_failed}
    end
  end

  # The ledger module, or the owner's stand-in for it.
  defp allow(%{allow: allow}, release), do: allow.(release)
  defp allow(store, release), do: store.allow(release)

  defp pending(%{pending: pending}, release, uuid, slot), do: pending.(release, uuid, slot)
  defp pending(store, release, uuid, slot), do: store.pending(release, uuid, slot)

  # Without fwup (a laptop) nothing passes, as when fwup refuses.
  defp fwup(path, args) do
    System.cmd("fwup", ["-i", path] ++ args, stderr_to_stdout: true)
  rescue
    ErlangError -> {"", 127}
  end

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
