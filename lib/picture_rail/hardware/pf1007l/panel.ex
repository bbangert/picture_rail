defmodule PictureRail.Hardware.PF1007L.Panel do
  @moduledoc """
  Gets the PF1007L's panel showing a picture.

  The kernel's drivers set the display up, but the panel only scans out
  reliably once the system's `pf1007l-dsi-init` has configured the DSI
  link, the panel and the backlight again. That has to happen after the
  kernel has set the mode (it has, for its console, long before this runs)
  and before the viewport starts, so it runs while this starts and then
  there's nothing left to supervise.

  The kernel's text console is taken off the screen first.
  """
  require Logger

  @helper "/usr/bin/pf1007l-dsi-init"
  @console "/sys/class/vtconsole/vtcon1/bind"

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}

  @doc "Set the panel up. Options (for tests): `:helper` and `:console` paths."
  @spec start_link(keyword()) :: :ignore
  def start_link(opts \\ []) do
    _ = File.write(Keyword.get(opts, :console, @console), "0\n")

    case run(Keyword.get(opts, :helper, @helper)) do
      :ok -> Logger.info("Panel: set up")
      {:error, reason} -> Logger.error("Panel: setup failed: #{reason}")
    end

    :ignore
  end

  # The path is this module's own (or a test's).
  # sobelow_skip ["CI.System"]
  defp run(helper) do
    case System.cmd(helper, [], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> {:error, "exit #{status}: #{String.trim(output)}"}
    end
  rescue
    error in ErlangError -> {:error, inspect(error.original)}
  end
end
