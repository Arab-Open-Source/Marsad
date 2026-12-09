defmodule Marsad.Reports.Scheduler do
  @moduledoc """
  Periodically asks `Marsad.Reports` whether a scheduled fleet report is
  due (weekly/monthly, configured via settings) and sends it when it is.

  The check interval defaults to one hour and can be overridden with
  `config :marsad, :report_check_interval_ms`.
  """

  use GenServer

  require Logger

  alias Marsad.Reports

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    schedule_tick()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:tick, state) do
    Reports.maybe_send_scheduled()
    |> log_result()

    schedule_tick()
    {:noreply, state}
  end

  defp schedule_tick do
    Process.send_after(self(), :tick, interval_ms())
  end

  defp interval_ms do
    Application.get_env(:marsad, :report_check_interval_ms, :timer.hours(1))
  end

  defp log_result(:sent), do: Logger.info("Scheduled fleet report sent")
  defp log_result(:not_due), do: :ok
  defp log_result(:no_recipient), do: :ok

  defp log_result({:error, reason}),
    do: Logger.error("Scheduled fleet report failed: #{inspect(reason)}")
end
