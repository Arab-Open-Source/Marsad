defmodule MarsadWeb.ReportsController do
  use MarsadWeb, :controller

  alias Marsad.Reports

  @doc "Downloads the fleet server report as a dated CSV attachment."
  def fleet_csv(conn, _params) do
    csv = Reports.fleet_report() |> Reports.servers_csv()
    filename = "marsad-fleet-#{Date.utc_today() |> Date.to_iso8601()}.csv"

    conn
    |> put_resp_content_type("text/csv")
    |> put_resp_header("content-disposition", "attachment; filename=\"#{filename}\"")
    |> send_resp(200, csv)
  end
end
