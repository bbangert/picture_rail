defmodule PictureRail.OTA.Attempts do
  @moduledoc false
  @path "/root/rail/attempt.json"

  def allow(release, path \\ @path) do
    with {:ok, state} <- read(path) do
      if state["status"] != "pending" and
           (state["status"] == "initial" or
              Version.compare(release.version, state["version"]) == :gt),
         do: :ok,
         else: {:error, :quarantined}
    end
  end

  def pending(release, uuid, slot, path \\ @path) do
    with :ok <- allow(release, path) do
      save(path, %{
        "status" => "pending",
        "uuid" => uuid,
        "slot" => slot,
        "version" => release.version
      })
    end
  end

  @doc """
  Record a trial of firmware its owner sent, whatever its version. Not
  while another trial is still pending.
  """
  def force(release, uuid, slot, path \\ @path) do
    case read(path) do
      {:ok, %{"status" => "pending"}} ->
        {:error, :quarantined}

      {:ok, _state} ->
        save(path, %{
          "status" => "pending",
          "uuid" => uuid,
          "slot" => slot,
          "version" => release.version
        })

      error ->
        error
    end
  end

  def reconcile(device, path \\ @path) do
    case read(path) do
      {:ok, %{"status" => "pending"} = state} ->
        cond do
          device.slot != state["slot"] ->
            save(path, %{state | "status" => "failed"})

          device.uuid == state["uuid"] and device.version == state["version"] ->
            save(path, %{state | "status" => "accepted"})

          true ->
            {:error, :inconsistent_trial}
        end

      {:ok, _} ->
        :ok

      error ->
        error
    end
  end

  def trial?(slot, uuid, version) do
    case read(@path) do
      {:ok, %{"status" => "pending", "slot" => ^slot, "uuid" => ^uuid, "version" => ^version}} ->
        true

      _ ->
        false
    end
  end

  defp read(path) do
    with {:ok, %{type: :regular, size: size}} when size <= 2048 <- File.lstat(path),
         {:ok, data} <- File.read(path),
         {:ok, %{"status" => status} = state} <- Jason.decode(data),
         true <- valid?(status, state) do
      {:ok, state}
    else
      _ -> {:error, :invalid_ledger}
    end
  end

  defp valid?("initial", state), do: map_size(state) == 1

  defp valid?(status, %{"slot" => slot, "uuid" => uuid, "version" => version} = state)
       when status in ["pending", "accepted", "failed"] and slot in ["a", "b"] and is_binary(uuid) and
              is_binary(version) and map_size(state) == 4 do
    uuid != "" and match?({:ok, _}, Version.parse(version))
  end

  defp valid?(_, _), do: false

  defp save(path, state) do
    tmp = path <> ".tmp"
    File.rm(tmp)

    with :ok <- File.write(tmp, Jason.encode!(state), [:exclusive, :sync]),
         :ok <- File.rename(tmp, path),
         {_, 0} <- System.cmd("sync", []),
         {:ok, ^state} <- read(path) do
      :ok
    else
      _ -> {:error, :persistence}
    end
  end
end
