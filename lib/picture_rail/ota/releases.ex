defmodule PictureRail.OTA.Releases do
  @moduledoc false
  alias NervesGithubUpdater.GithubClient
  @repo "bbangert/picture_rail"
  @dir "/root/rail/ota"
  @options [retry: false, receive_timeout: 30_000]
  @limit 268_435_456

  def latest(device) do
    with {:ok, %{tag_name: "v" <> tag, assets: assets}} <-
           GithubClient.latest_release(@repo, channel: :stable, req_options: @options),
         :ok <- File.mkdir_p(@dir) do
      # A staged download outlives the reboot that follows it.
      File.rm(candidate())
      File.rm(candidate() <> ".part")
      select(device, tag, assets)
    else
      {:ok, _} -> {:error, :no_fresh_release}
      other -> other
    end
  end

  @doc """
  The device's own asset in a stable release newer than what it runs.
  `:current` when the release isn't newer, `:unsupported` when it carries
  nothing for this target (a FRAME156 target names its kernel baseline).
  """
  def select(device, tag, assets) do
    name = "#{device.target}-#{tag}.fw"

    cond do
      not newer?(device, tag) -> if stable?(tag), do: :current, else: {:error, :bad_release}
      not Enum.any?(assets, &(&1.name == name)) -> :unsupported
      true -> describe(assets, name, tag)
    end
  end

  @doc "Whether `release` is still this device's asset of a newer stable version."
  def eligible?(device, release) do
    newer?(device, release.version) and
      release.asset == "#{device.target}-#{release.version}.fw" and release.size in 1..@limit
  end

  defp describe(assets, name, tag) do
    with {:ok, asset} <- lookup(assets, name, @limit) do
      {:ok, %{asset: name, size: asset.size, url: asset.url, version: tag}}
    end
  end

  defp stable?(tag), do: match?({:ok, %Version{pre: []}}, Version.parse(tag))

  defp newer?(device, tag) do
    with {:ok, %Version{pre: []} = candidate} <- Version.parse(tag),
         {:ok, current} <- Version.parse(device.version) do
      Version.compare(candidate, current) == :gt
    else
      _ -> false
    end
  end

  def download(release, space \\ &available/0) do
    path = candidate()

    with {:ok, bytes} <- space.(),
         true <- bytes >= release.size + 16_777_216,
         :ok <-
           GithubClient.download_asset(release.url, path,
             max_bytes: release.size,
             expected_size: release.size,
             req_options: @options
           ) do
      {:ok, path}
    else
      false -> {:error, :low_space}
      other -> other
    end
  end

  defp candidate, do: Path.join(@dir, "candidate.fw")

  defp available do
    with {output, 0} <- System.cmd("df", ["-k", @dir]),
         [_, _, _, blocks | _] <-
           output |> String.split("\n", trim: true) |> List.last() |> String.split(),
         {count, ""} <- Integer.parse(blocks) do
      {:ok, count * 1024}
    else
      _ -> {:error, :space_unknown}
    end
  end

  defp lookup(assets, name, limit) do
    case Enum.filter(assets, &(&1.name == name)) do
      [
        %{url: "https://api.github.com/repos/" <> @repo <> "/releases/assets/" <> _, size: size} =
            asset
      ]
      when is_integer(size) and size > 0 and size <= limit ->
        {:ok, asset}

      _ ->
        {:error, :bad_asset}
    end
  end
end
