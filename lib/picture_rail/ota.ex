defmodule PictureRail.OTA do
  @moduledoc "One scheduled update check per provisioned device."
  use GenServer
  require Logger

  alias PictureRail.OTA.{Attempts, Boot, Installer}

  @day :timer.hours(24)
  @minute :timer.minutes(1)

  @doc """
  Install a firmware file its owner copied to the frame, and restart into
  it: `scripts/push-firmware` sends one over SSH and calls this. For a
  frame installed from a private installer or updated since, not a
  developer build, which has no trial ledger (`mix upload` is for those).
  The firmware must be for this frame (and, on a FRAME156, its kernel
  baseline), and is tried and validated like an update. Unlike an update
  it may be any version. The file is removed.
  """
  @spec install_file(Path.t()) :: term()
  def install_file(path) do
    Installer.install_file(path, %{boot: Boot, store: Attempts})
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    state = %{
      boot: Keyword.get(opts, :boot, PictureRail.OTA.Boot),
      transport: Keyword.get(opts, :transport, PictureRail.OTA.Releases),
      flash: Keyword.get(opts, :flash, PictureRail.OTA.Installer),
      store: Keyword.get(opts, :store, PictureRail.OTA.Attempts),
      clock: Keyword.get(opts, :clock, &synchronized?/0),
      backoff: @minute,
      job: nil
    }

    schedule(state, @minute)
  end

  @impl true
  def handle_info(:check, %{job: nil} = state) do
    job = Task.Supervisor.async_nolink(PictureRail.TaskSup, fn -> check(state) end)
    {:noreply, %{state | job: job.ref}}
  end

  def handle_info({ref, result}, %{job: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    finish(state, result)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{job: ref} = state), do: finish(state, :failed)
  def handle_info(_, state), do: {:noreply, state}

  @doc """
  One check: settle the last trial, then install this device's asset from
  a newer stable release. Under the installer's lock from the start, so it
  can't settle a trial that firmware sent over SSH is in the middle of
  recording, and not at all once the frame is restarting into one.
  """
  def check(opts) do
    Installer.exclusive(fn ->
      with false <- stopping?(),
           {:ok, device} <- opts.boot.ready(),
           :ok <- opts.store.reconcile(device),
           {:clock, true} <- {:clock, opts.clock.()},
           {:ok, release} <- opts.transport.latest(device) do
        opts.flash.install(device, release, opts)
      else
        true -> {:error, :restarting}
        {:clock, _} -> {:error, :unsynchronized}
        other -> other
      end
    end)
  end

  defp stopping?, do: match?({:stopping, _}, :init.get_status())

  defp finish(state, result) do
    {delay, backoff} = pace(result, state.backoff)
    if backoff != @minute, do: Logger.warning("OTA paused. Check storage, hardware and time.")
    reschedule(%{state | backoff: backoff}, delay)
  end

  @doc """
  When to check again after `result`, and the backoff to carry: a day once
  there's nothing to do (a release this device already refused included),
  otherwise the backoff, doubling up to six hours.
  """
  def pace(result, _backoff)
      when result in [:ok, :current, :unsupported, {:error, :quarantined}],
      do: {@day, @minute}

  def pace(_result, backoff), do: {backoff, min(backoff * 2, :timer.hours(6))}

  if Code.ensure_loaded?(NervesTime) do
    defp synchronized?, do: NervesTime.synchronized?()
  else
    defp synchronized?, do: false
  end

  defp schedule(state, delay) do
    Process.send_after(self(), :check, delay + :rand.uniform(div(delay, 10)))
    {:ok, state}
  end

  defp reschedule(state, delay) do
    {:ok, state} = schedule(%{state | job: nil}, delay)
    {:noreply, state}
  end
end
