defmodule Marsad.Metrics do
  import Ecto.Query, warn: false
  alias Marsad.Repo
  alias Marsad.Metrics.Snapshot
  alias Marsad.Metrics.Rollup

  @moduledoc """
  Metric snapshots plus hourly rollups.

  Retention model:

  * Raw snapshots are kept for `raw_hours` (48h default) — enough for the
    short-range charts.
  * `rollup_and_prune/1` folds aged snapshots into hourly rollups
    (`metrics_rollups`, avg + max per metric) and deletes the raw rows.
  * Rollups are kept for `retention_days` (90 days default) so long-range
    charts (`chart_data/2` beyond 48h) and period reports keep a history
    without unbounded raw-table growth.

  The desktop poller calls `rollup_and_prune/1` instead of the old plain
  `prune_old/1` delete, so aged data is summarized before it disappears.
  """

  @default_raw_hours 48
  @default_retention_days 90

  def list_snapshots(server_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)
    hours = Keyword.get(opts, :hours, 24)

    since =
      case Keyword.get(opts, :since) do
        nil -> DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
        dt -> dt
      end

    Snapshot
    |> where([s], s.server_id == ^server_id and s.inserted_at >= ^since)
    |> order_by([s], asc: s.inserted_at)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc "Most recent snapshot for a server, or nil when none exists."
  def latest_snapshot(server_id) do
    Snapshot
    |> where([s], s.server_id == ^server_id)
    |> order_by([s], desc: s.inserted_at, desc: s.id)
    |> limit(1)
    |> Repo.one()
  end

  def create_snapshot(attrs) do
    %Snapshot{}
    |> Snapshot.changeset(attrs)
    |> Repo.insert()
  end

  def list_rollups(server_id, opts \\ []) do
    days = Keyword.get(opts, :days, @default_retention_days)

    since =
      case Keyword.get(opts, :since) do
        nil -> DateTime.add(DateTime.utc_now(), -days * 24 * 3600, :second)
        dt -> dt
      end

    Rollup
    |> where([r], r.server_id == ^server_id and r.bucket_start >= ^since)
    |> order_by([r], asc: r.bucket_start)
    |> limit(^Keyword.get(opts, :limit, 5_000))
    |> Repo.all()
  end

  def create_rollup(attrs) do
    %Rollup{}
    |> Rollup.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Plain retention delete for raw snapshots older than `hours`.

  Kept for compatibility/tests. Production polling uses
  `rollup_and_prune/1` so aged snapshots are summarized first.
  """
  def prune_old(hours \\ @default_raw_hours) do
    cutoff = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
    Repo.delete_all(from s in Snapshot, where: s.inserted_at < ^cutoff)
  end

  @doc """
  Fold snapshots older than `raw_hours` into hourly rollups, delete those
  raw rows, then drop rollups older than `retention_days`.

  Options: `:now`, `:raw_hours` (default #{@default_raw_hours}),
  `:retention_days` (default #{@default_retention_days}).

  Returns `%{pruned_snapshots: n, rollup_buckets: n}` where
  `rollup_buckets` is the number of (server, hour) groups folded in this
  run. Re-running is idempotent. When a group lands in an hour that
  already has a rollup (partial bucket at the cutoff boundary), averages
  are merged weighted by sample count and maxes take the larger value.
  """
  def rollup_and_prune(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    raw_hours = Keyword.get(opts, :raw_hours, @default_raw_hours)
    retention_days = Keyword.get(opts, :retention_days, @default_retention_days)

    cutoff = DateTime.add(now, -raw_hours * 3600, :second)
    rollup_cutoff = DateTime.add(now, -retention_days * 24 * 3600, :second)

    aged =
      Repo.all(
        from s in Snapshot,
          where: s.inserted_at < ^cutoff,
          order_by: [asc: s.inserted_at]
      )

    groups =
      Enum.group_by(aged, fn s -> {s.server_id, hour_floor(s.inserted_at)} end)

    {:ok, result} =
      Repo.transaction(fn ->
        Enum.each(groups, fn {{server_id, bucket}, snaps} ->
          upsert_rollup(server_id, bucket, snaps)
        end)

        {pruned, _} =
          Repo.delete_all(from s in Snapshot, where: s.inserted_at < ^cutoff)

        Repo.delete_all(from r in Rollup, where: r.bucket_start < ^rollup_cutoff)

        %{pruned_snapshots: pruned, rollup_buckets: map_size(groups)}
      end)

    result
  end

  @doc """
  Weighted average metrics over a period, combining whatever raw snapshots
  remain with the hourly rollups covering the rest of the window.

  Returns `%{samples, cpu_pct, mem_pct, disk_pct}` or `nil` when there is
  no data. Rollup buckets are included from the hour containing `since`,
  so the boundary hour is approximated — fine for reporting.
  """
  def period_average(server_id, since) do
    snapshots =
      Repo.all(
        from s in Snapshot,
          where: s.server_id == ^server_id and s.inserted_at >= ^since
      )

    rollups =
      Repo.all(
        from r in Rollup,
          where: r.server_id == ^server_id and r.bucket_start >= ^hour_floor(since)
      )

    rollup_samples = Enum.reduce(rollups, 0, fn r, acc -> acc + (r.samples || 0) end)
    total = length(snapshots) + rollup_samples

    if total == 0 do
      nil
    else
      cpu_sum =
        Enum.reduce(snapshots, rollup_sum(rollups, :cpu_pct_avg), fn s, acc ->
          acc + cpu_pct_value(s)
        end)

      mem_sum =
        Enum.reduce(snapshots, rollup_sum(rollups, :mem_pct_avg), fn s, acc ->
          acc + mem_pct_value(s)
        end)

      disk_sum =
        Enum.reduce(snapshots, rollup_sum(rollups, :disk_pct_avg), fn s, acc ->
          acc + disk_pct_value(s)
        end)

      %{
        samples: total,
        cpu_pct: cpu_sum / total,
        mem_pct: mem_sum / total,
        disk_pct: disk_sum / total
      }
    end
  end

  def chart_data(server_id, hours \\ 24) do
    # Use local time for labels, include date for multi-day views
    label_fmt = if hours <= 24, do: "%H:%M", else: "%m/%d %H:%M"

    points =
      if hours <= @default_raw_hours do
        server_id
        |> list_snapshots(hours: hours, limit: 200)
        |> Enum.map(fn s ->
          {s.inserted_at, round(cpu_pct_value(s)), round(mem_pct_value(s)), disk_pct_value(s)}
        end)
      else
        # Long range: hourly rollups for the aged part of the window plus
        # whatever raw snapshots are still around (the recent tail).
        since = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

        rollup_points =
          server_id
          |> list_rollups(since: since)
          |> Enum.map(fn r ->
            {r.bucket_start, round(r.cpu_pct_avg || 0.0), round(r.mem_pct_avg || 0.0),
             round(r.disk_pct_avg || 0.0)}
          end)

        snapshot_points =
          server_id
          |> list_snapshots(hours: hours, limit: 200)
          |> Enum.map(fn s ->
            {s.inserted_at, round(cpu_pct_value(s)), round(mem_pct_value(s)), disk_pct_value(s)}
          end)

        Enum.sort_by(rollup_points ++ snapshot_points, fn {dt, _, _, _} -> dt end)
      end

    %{
      labels: Enum.map(points, fn {dt, _, _, _} -> format_label(dt, label_fmt) end),
      datasets: [
        %{
          label: "CPU %",
          data: Enum.map(points, fn {_, cpu, _, _} -> cpu end),
          borderColor: "#0ea5e9",
          backgroundColor: "rgba(14,165,233,0.12)",
          tension: 0.35,
          fill: true,
          pointRadius: 0,
          pointHoverRadius: 3
        },
        %{
          label: "Mem %",
          data: Enum.map(points, fn {_, _, mem, _} -> mem end),
          borderColor: "#10b981",
          backgroundColor: "rgba(16,185,129,0.12)",
          tension: 0.35,
          fill: true,
          pointRadius: 0,
          pointHoverRadius: 3
        },
        %{
          label: "Disk %",
          data: Enum.map(points, fn {_, _, _, disk} -> disk end),
          borderColor: "#f59e0b",
          backgroundColor: "rgba(245,158,11,0.12)",
          tension: 0.35,
          fill: true,
          pointRadius: 0,
          pointHoverRadius: 3
        }
      ]
    }
  end

  # --- aggregation helpers ---

  # CPU % as load1/cores*100, capped at 200 (burst allowance).
  defp cpu_pct_value(%Snapshot{} = s) do
    cores = max(s.cores || 1, 1)
    load1 = s.load1 || 0.0
    min(load1 / cores * 100, 200.0)
  end

  defp mem_pct_value(%Snapshot{} = s) do
    total = s.mem_total_mb || 0
    used = s.mem_used_mb || 0
    if total > 0, do: used / total * 100, else: 0.0
  end

  defp disk_pct_value(%Snapshot{} = s) do
    (s.disk_pct || 0) |> max(0) |> min(100)
  end

  # DateTime.truncate/2 has no :hour unit, so floor manually.
  # NOTE: microsecond must stay a {value, precision} tuple in a DateTime struct.
  defp hour_floor(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp rollup_sum(rollups, field) do
    Enum.reduce(rollups, 0.0, fn r, acc ->
      acc + Map.fetch!(r, field) * (r.samples || 0)
    end)
  end

  defp upsert_rollup(server_id, bucket, snapshots) do
    count = length(snapshots)
    cpu_values = Enum.map(snapshots, &cpu_pct_value/1)
    mem_values = Enum.map(snapshots, &mem_pct_value/1)
    disk_values = Enum.map(snapshots, &disk_pct_value/1)

    fresh = %{
      server_id: server_id,
      bucket_start: bucket,
      samples: count,
      cpu_pct_avg: Enum.sum(cpu_values) / count,
      cpu_pct_max: Enum.max(cpu_values),
      mem_pct_avg: Enum.sum(mem_values) / count,
      mem_pct_max: Enum.max(mem_values),
      disk_pct_avg: Enum.sum(disk_values) / count,
      disk_pct_max: Enum.max(disk_values) * 1.0
    }

    case Repo.get_by(Rollup, server_id: server_id, bucket_start: bucket) do
      nil ->
        %Rollup{} |> Rollup.changeset(fresh) |> Repo.insert!()

      existing ->
        merged = merge_rollup(existing, fresh)
        existing |> Rollup.changeset(merged) |> Repo.update!()
    end
  end

  defp merge_rollup(existing, fresh) do
    total = (existing.samples || 0) + fresh.samples

    weighted = fn existing_avg, fresh_avg ->
      if total == 0 do
        0.0
      else
        (existing_avg * (existing.samples || 0) + fresh_avg * fresh.samples) / total
      end
    end

    %{
      server_id: existing.server_id,
      bucket_start: existing.bucket_start,
      samples: total,
      cpu_pct_avg: weighted.(existing.cpu_pct_avg, fresh.cpu_pct_avg),
      cpu_pct_max: max(existing.cpu_pct_max, fresh.cpu_pct_max),
      mem_pct_avg: weighted.(existing.mem_pct_avg, fresh.mem_pct_avg),
      mem_pct_max: max(existing.mem_pct_max, fresh.mem_pct_max),
      disk_pct_avg: weighted.(existing.disk_pct_avg, fresh.disk_pct_avg),
      disk_pct_max: max(existing.disk_pct_max, fresh.disk_pct_max)
    }
  end

  defp format_label(nil, _fmt), do: "—"

  defp format_label(%DateTime{} = dt, fmt) do
    case DateTime.shift_zone(dt, "Etc/UTC") do
      {:ok, shifted} -> Calendar.strftime(shifted, fmt)
      _ -> Calendar.strftime(dt, fmt)
    end
  rescue
    _ -> "—"
  end

  defp format_label(_, _), do: "—"
end
