defmodule MarsadWeb.ReportsLiveTest do
  use MarsadWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Marsad.Fleet
  alias Marsad.Fleet.Services
  alias Marsad.Metrics

  defp make_server!(name, status) do
    {:ok, server} =
      Fleet.create_server(%{
        name: name,
        host: "10.0.0.9",
        port: 22,
        username: "root",
        auth_type: "password",
        secret: "s3cret",
        status: status
      })

    server
  end

  defp make_snapshot!(server_id) do
    {:ok, snapshot} =
      Metrics.create_snapshot(%{
        server_id: server_id,
        load1: 0.5,
        load5: 0.4,
        load15: 0.3,
        cores: 2,
        mem_total_mb: 1000,
        mem_used_mb: 500,
        disk_total_mb: 10_000,
        disk_used_mb: 2500,
        disk_pct: 25
      })

    snapshot
  end

  setup %{conn: conn} do
    {:ok, conn: log_in_admin(conn)}
  end

  test "reports page shows summary, server table, activity and export actions", %{conn: conn} do
    alpha = make_server!("alpha-host", "online")
    make_server!("bravo-host", "offline")
    make_snapshot!(alpha.id)
    Services.audit(alpha.id, "docker_start", "web", "ok")

    {:ok, view, _html} = live(conn, ~p"/reports")

    assert has_element?(view, "#reports-page")
    assert has_element?(view, "#nav-reports")

    assert render(element(view, "#report-summary-total")) =~ "2"
    assert render(element(view, "#report-summary-online")) =~ "1"
    assert render(element(view, "#report-summary-offline")) =~ "1"

    assert has_element?(view, "table#report-servers")
    assert has_element?(view, "#report-server-#{alpha.id}")
    assert has_element?(view, "#report-activity")
    assert has_element?(view, "#report-print")

    csv_link = element(view, "#report-download-csv")
    assert has_element?(view, "#report-download-csv")
    assert render(csv_link) =~ "/reports/fleet.csv"

    html = render(view)
    assert html =~ "alpha-host"
    assert html =~ "docker_start"
  end

  test "send now emails the report to the configured recipient", %{conn: conn} do
    make_server!("alpha-host", "online")
    Marsad.Settings.put("report_email", "ops@example.com")
    Marsad.Settings.put("report_schedule", "weekly")

    {:ok, view, _html} = live(conn, ~p"/reports")

    assert has_element?(view, "#report-email")
    assert render(element(view, "#report-email-recipient")) =~ "ops@example.com"
    assert render(element(view, "#report-email-schedule")) =~ "weekly"

    view |> element("#report-send-email") |> render_click()

    assert render(view) =~ "Report sent"
  end

  test "send now without recipient shows guidance", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/reports")

    assert has_element?(view, "#report-send-email")

    view |> element("#report-send-email") |> render_click()

    assert render(view) =~ "No report recipient configured"
  end

  test "fleet.csv downloads the server report as CSV", %{conn: conn} do
    make_server!("alpha-host", "online")

    conn = get(conn, ~p"/reports/fleet.csv")

    assert response(conn, 200)
    assert get_resp_header(conn, "content-type") |> hd() =~ "text/csv"
    assert get_resp_header(conn, "content-disposition") |> hd() =~ "attachment"
    assert conn.resp_body =~ "name,host,port,username,auth_type,status"
    assert conn.resp_body =~ "alpha-host"
  end
end
