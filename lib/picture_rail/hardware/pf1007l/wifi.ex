defmodule PictureRail.Hardware.PF1007L.WiFi do
  @moduledoc """
  Loads the PF1007L's Wi-Fi modules (AIC8800DC, on SDIO), once, in the
  background.

  Nothing loads them by itself: the driver lists no device IDs. The chip
  also has to be in its boot ROM when they load, which after a warm restart
  it isn't, so its SDIO host is unbound and bound again first: that takes
  the chip through a power cycle. VintageNet picks `wlan0` up when it
  appears.
  """
  use Task, restart: :temporary

  require Logger

  @interface "/sys/class/net/wlan0"
  @mmc_driver "/sys/bus/platform/drivers/sunxi-mmc"
  @mmc_host "1c10000.mmc"
  # Let the display, USB networking and SSH come up first.
  @delay_ms 4_000

  @spec start_link(term()) :: {:ok, pid()}
  def start_link(_opts), do: Task.start_link(__MODULE__, :load, [])

  @doc false
  @spec load() :: :ok
  def load do
    Process.sleep(@delay_ms)
    if File.exists?(@interface), do: :ok, else: power_cycle_and_load()
  end

  defp power_cycle_and_load do
    if File.exists?(Path.join(@mmc_driver, @mmc_host)) do
      _ = File.write(Path.join(@mmc_driver, "unbind"), @mmc_host)
      Process.sleep(300)
      _ = File.write(Path.join(@mmc_driver, "bind"), @mmc_host)
      Process.sleep(800)
    end

    with :ok <- modprobe("aic8800_bsp"),
         :ok <- Process.sleep(300),
         :ok <- modprobe("aic8800_fdrv") do
      Logger.info("Wi-Fi: modules loaded")
    else
      {:error, message} -> Logger.error("Wi-Fi: #{message}")
    end

    :ok
  end

  defp modprobe(module) do
    case System.cmd("modprobe", [module], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> {:error, "modprobe #{module}: exit #{status}: #{String.trim(output)}"}
    end
  rescue
    error in ErlangError -> {:error, "modprobe #{module}: #{inspect(error.original)}"}
  end
end
