defmodule PictureRail.Hardware.PF1007L.Panel do
  @moduledoc """
  Takes the kernel's text console off the PF1007L's screen, so that it
  doesn't show through before the viewport draws. The kernel's driver does
  the rest, so once this has started there's nothing left to supervise.
  """
  require Logger

  @console "/sys/class/vtconsole/vtcon1/bind"

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}

  @doc "Unbind the console. Options (for tests): its `:console` path."
  @spec start_link(keyword()) :: :ignore
  def start_link(opts \\ []) do
    case File.write(Keyword.get(opts, :console, @console), "0\n") do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Panel: the console stays on: #{inspect(reason)}")
    end

    :ignore
  end
end
