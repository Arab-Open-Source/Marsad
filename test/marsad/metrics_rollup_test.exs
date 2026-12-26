defmodule Marsad.MetricsRollupTest do
  use Marsad.DataCase, async: false

  import Ecto.Query, warn: false

  alias Marsad.Metrics
  alias Marsad.Repo

  defp create_server do
    {:ok, server} =
      Marsad.Fleet.create_server(%{
        name: "rollup-#{System.unique_integer([:positive])}",
        host: "127.0.0.1",
        port: 22,
        username: "root",
        auth_type: "password",
        secret: "x"
      })

    server
  end

  defp snapshot_attrs(server_id, extra \\ %{}) do
    Map.merge(
      %{
        server_id: server_id,
        load1: 1.5,
        load5: 1.0,
        load15: 0.5,
        cores: 2,
        mem_total_mb: 1000,
        mem_used_mb: 250,
        disk_total_mb: 10_000,
        disk_used_mb: 2500,
        disk_pct: 25
      },
      extra
    )
  end

  defp backdate(id, dt) do
    {1, _} =
      Repo.update_all(
        from(s in Marsad.Metrics.Snapshot, where: s.id == ^id),
        set: [inserted_at: dt]
      )

    :ok
  end

  defp hour_floor(dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  test "rollup_and_prune summarizes aged snapshots into an hourly rollup and deletes them" do
    server = create_server()
    now = DateTime.utc_now()
    bucket = now |> DateTime.add(-3 * 24 * 3600, :second) |> hour_floor()

    {:ok, s1} =
      Metrics.create_snapshot(
        snapshot_attrs(server.id, %{load1: 2.0, mem_used_mb: 250, disk_pct: 25})
      )

    {:ok, s2} =
      Metrics.create_snapshot(
        snapshot_attrs(server.id, %{load1: 4.0, mem_used_mb: 750, disk_pct: 75})
      )

    backdate(s1.id, DateTime.add(bucket, 600, :second))
    backdate(s2.id, DateTime.add(bucket, 2400, :second))

    # A recent snapshot must survive pruning.
    {:ok, recent} = Metrics.create_snapshot(snapshot_attrs(server.id, %{load1: 1.0}))

    result = Metrics.rollup_and_prune(now: now)
    assert result.pruned_snapshots == 2
    assert result.rollup_buckets == 1

    remaining = Metrics.list_snapshots(server.id, hours: 24 * 7)
    assert Enum.map(remaining, & &1.id) == [recent.id]

    rollups = Metrics.list_rollups(server.id)
    assert [r] = rollups
    assert r.bucket_start == bucket
    assert r.samples == 2
    assert_in_delta r.cpu_pct_avg, 150.0, 0.01
    assert_in_delta r.cpu_pct_max, 200.0, 0.01
    assert_in_delta r.mem_pct_avg, 50.0, 0.01
    assert_in_delta r.mem_pct_max, 75.0, 0.01
    assert_in_delta r.disk_pct_avg, 50.0, 0.01
    assert_in_delta r.disk_pct_max, 75.0, 0.01

    # Idempotent: a second run changes nothing.
    again = Metrics.rollup_and_prune(now: now)
    assert again.pruned_snapshots == 0
    assert [^r] = Metrics.list_rollups(server.id)
  end

  test "rollups older than the retention window are pruned" do
    server = create_server()
    {:ok, old} = Metrics.create_snapshot(snapshot_attrs(server.id))

    backdate(old.id, DateTime.add(DateTime.utc_now(), -100 * 24 * 3600, :second))

    result = Metrics.rollup_and_prune()
    assert result.pruned_snapshots == 1
    assert Metrics.list_snapshots(server.id, hours: 24 * 120) == []
    assert Metrics.list_rollups(server.id) == []
  end

  test "chart_data over a long range reads hourly rollups" do
    server = create_server()

    bucket =
      DateTime.utc_now() |> DateTime.add(-5 * 24 * 3600, :second) |> hour_floor()

    {:ok, s1} = Metrics.create_snapshot(snapshot_attrs(server.id, %{load1: 2.0}))
    {:ok, s2} = Metrics.create_snapshot(snapshot_attrs(server.id, %{load1: 4.0}))
    backdate(s1.id, DateTime.add(bucket, 600, :second))
    backdate(s2.id, DateTime.add(bucket, 2400, :second))
    {:ok, _recent} = Metrics.create_snapshot(snapshot_attrs(server.id, %{load1: 1.0}))

    Metrics.rollup_and_prune()

    data = Metrics.chart_data(server.id, 24 * 30)
    [cpu | _] = data.datasets
    assert 150.0 in cpu.data
    assert Calendar.strftime(bucket, "%m/%d %H:%M") in data.labels
  end

  test "period_average combines recent snapshots and returns nil without data" do
    server = create_server()
    since = DateTime.add(DateTime.utc_now(), -3600, :second)

    assert Metrics.period_average(999_999, since) == nil

    {:ok, _} =
      Metrics.create_snapshot(
        snapshot_attrs(server.id, %{load1: 2.0, mem_used_mb: 500, disk_pct: 40})
      )

    {:ok, _} =
      Metrics.create_snapshot(
        snapshot_attrs(server.id, %{load1: 0.0, mem_used_mb: 1000, disk_pct: 60})
      )

    avg = Metrics.period_average(server.id, since)
    assert avg.samples == 2
    assert_in_delta avg.cpu_pct, 50.0, 0.01
    assert_in_delta avg.mem_pct, 75.0, 0.01
    assert_in_delta avg.disk_pct, 50.0, 0.01
  end
end
