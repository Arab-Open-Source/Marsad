defmodule Marsad.ReportsTest do
  use Marsad.DataCase, async: false

  import Ecto.Query, warn: false

  alias Marsad.Fleet
  alias Marsad.Fleet.Services
  alias Marsad.Metrics
  alias Marsad.Repo
  alias Marsad.Reports
  alias Marsad.Settings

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

  defp make_snapshot!(server_id, attrs \\ %{}) do
    {:ok, snapshot} =
      Metrics.create_snapshot(
        Map.merge(
          %{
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
          },
          attrs
        )
      )

    snapshot
  end

  defp backdate_snapshot!(id, dt) do
    {1, _} =
      Repo.update_all(
        from(s in Metrics.Snapshot, where: s.id == ^id),
        set: [inserted_at: dt]
      )

    :ok
  end

  test "fleet_report aggregates summary, servers with latest snapshot, and recent audits" do
    alpha = make_server!("alpha-host", "online")
    make_server!("bravo-host", "offline")

    older = make_snapshot!(alpha.id, %{load1: 9.9})
    backdate_snapshot!(older.id, DateTime.add(DateTime.utc_now(), -3600, :second))
    latest = make_snapshot!(alpha.id, %{load1: 0.5})

    Services.audit(alpha.id, "docker_start", "web", "ok")

    report = Reports.fleet_report()

    assert %DateTime{} = report.generated_at
    assert report.summary == %{total: 2, online: 1, offline: 1, other: 0}

    assert [%{server: %{name: "alpha-host"}, snapshot: snapshot} | _] =
             Enum.sort_by(report.servers, & &1.server.name)

    assert snapshot.id == latest.id

    bravo = Enum.find(report.servers, &(&1.server.name == "bravo-host"))
    assert bravo.snapshot == nil

    assert Enum.any?(report.audits, &(&1.action == "docker_start"))
  end

  test "servers_csv renders header and escaped rows with computed percentages" do
    alpha = make_server!("alpha-host", "online")
    make_server!("weird,name", "offline")
    make_snapshot!(alpha.id)

    csv = Reports.servers_csv(Reports.fleet_report())
    lines = String.split(csv, "\n", trim: true)

    assert hd(lines) ==
             "name,host,port,username,auth_type,status,last_seen_at,load1,cores,mem_pct,disk_pct,snapshot_at"

    alpha_line = Enum.find(lines, &String.contains?(&1, "alpha-host"))
    assert alpha_line =~ ",50,25,"

    assert Enum.any?(lines, &String.contains?(&1, "\"weird,name\""))
  end

  test "deliver sends the fleet report email to the recipient" do
    alpha = make_server!("alpha-host", "online")
    make_snapshot!(alpha.id)

    assert {:ok, _email} = Reports.deliver("ops@example.com")

    assert_received {:email, email}
    assert email.subject =~ "Marsad fleet report"
    assert email.text_body =~ "alpha-host"
    assert email.text_body =~ "1 online"
    assert email.html_body =~ "alpha-host"
  end

  test "due?/3 follows the weekly and monthly cadence" do
    now = ~U[2026-12-10 09:00:00Z]

    refute Reports.due?("off", nil, now)
    assert Reports.due?("weekly", nil, now)
    refute Reports.due?("weekly", DateTime.add(now, -3, :day), now)
    assert Reports.due?("weekly", DateTime.add(now, -8, :day), now)
    refute Reports.due?("monthly", DateTime.add(now, -20, :day), now)
    assert Reports.due?("monthly", DateTime.add(now, -31, :day), now)
  end

  test "maybe_send_scheduled sends once when due and records last sent" do
    assert Reports.maybe_send_scheduled() == :no_recipient

    Settings.put("report_email", "ops@example.com")
    Settings.put("report_schedule", "weekly")

    assert Reports.maybe_send_scheduled() == :sent
    assert_received {:email, _email}

    assert Reports.maybe_send_scheduled() == :not_due
  end
end
