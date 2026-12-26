defmodule MarsadWeb.MetricsExportController do
  @moduledoc """
  Downloads one server's metric history as CSV for the window currently
  selected in the Monitor charts (aggregate %, load, memory/swap,
  cumulative + derived net/disk rates, and per-core CPU%).
  """
  use MarsadWeb, :controller

  alias Marsad.Metrics

  @doc "GET /monitor/metrics.csv?server_id=&hours= — attachment download."
  def download(conn, %{"server_id" => sid} = params) do
    with {server_id, ""} <- Integer.parse(to_string(sid)),
         true <- server_id > 0 do
      hours =
        case Integer.parse(to_string(params["hours"] || "24")) do
          {h, ""} when h >= 1 -> min(h, 24 * 90)
          _ -> 24
        end

      csv = rows_to_csv(Metrics.chart_rows(server_id, hours))
      filename = "marsad-metrics-#{server_id}-#{hours}h.csv"

      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header("content-disposition", "attachment; filename=\"#{filename}\"")
      |> send_resp(200, csv)
    else
      _ ->
        send_resp(conn, 400, "server_id is required")
    end
  end

  def download(conn, _params), do: send_resp(conn, 400, "server_id is required")

  @doc false
  def rows_to_csv(rows) do
    core_count =
      rows
      |> Enum.map(fn r -> length(r.cpu_per_core_pcts || []) end)
      |> Enum.max(fn -> 0 end)

    per_core_headers = for i <- 0..max(core_count - 1, -1)//1, do: "cpu#{i}_pct"

    headers =
      [
        "timestamp",
        "cpu_pct",
        "mem_pct",
        "disk_pct",
        "load1",
        "load5",
        "load15",
        "cores",
        "mem_used_mb",
        "mem_total_mb",
        "swap_used_mb",
        "swap_total_mb",
        "disk_read_mb",
        "disk_write_mb",
        "net_rx_mb",
        "net_tx_mb",
        "rx_mbps",
        "tx_mbps",
        "read_mb_s",
        "write_mb_s"
      ] ++ per_core_headers

    lines =
      [Enum.join(headers, ",")] ++
        Enum.map(rows, fn r ->
          base = [
            DateTime.to_iso8601(r.ts),
            fmt(r.cpu_pct),
            fmt(r.mem_pct),
            fmt(r.disk_pct),
            fmt(r.load1),
            fmt(r.load5),
            fmt(r.load15),
            fmt(r.cores),
            fmt(r.mem_used_mb),
            fmt(r.mem_total_mb),
            fmt(r.swap_used_mb),
            fmt(r.swap_total_mb),
            fmt(r.disk_read_mb),
            fmt(r.disk_write_mb),
            fmt(r.net_rx_mb),
            fmt(r.net_tx_mb),
            fmt(r.rx_mbps),
            fmt(r.tx_mbps),
            fmt(r.read_mb_s),
            fmt(r.write_mb_s)
          ]

          per_core =
            for i <- 0..max(core_count - 1, -1)//1,
                do: fmt(Enum.at(r.cpu_per_core_pcts || [], i))

          Enum.join(base ++ per_core, ",")
        end)

    Enum.join(lines, "\n") <> "\n"
  end

  defp fmt(nil), do: ""
  defp fmt(v) when is_integer(v), do: Integer.to_string(v)
  defp fmt(v) when is_float(v), do: v |> Float.round(2) |> to_string()
  defp fmt(v), do: to_string(v)
end
