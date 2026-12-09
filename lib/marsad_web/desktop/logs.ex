defmodule MarsadWeb.Desktop.Logs do
  @moduledoc """
  Shared log-tail options for the desktop panels.

  Moved verbatim out of DesktopLive: pure option builders used by the
  Docker, systemd and nginx panels.
  """

  alias Marsad.Fleet.Services

  @doc "Log tail sizes offered by the UI (canonical list lives in `Marsad.Fleet.Services`)."
  def tail_sizes, do: Services.log_tails()

  def logs_opts(%{logs: %{tail: tail, timestamps: timestamps}}),
    do: [tail: tail, timestamps: timestamps]

  def logs_opts(_), do: [tail: 200, timestamps: false]

  def parse_log_tail(tail) do
    case Integer.parse(to_string(tail)) do
      {n, ""} -> if n in tail_sizes(), do: {:ok, n}, else: {:ok, 200}
      _ -> {:ok, 200}
    end
  end
end
