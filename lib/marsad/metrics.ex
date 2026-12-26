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
    descending = Keyword.get(opts, :order, :asc) == :desc

    since =
      case Keyword.get(opts, :since) do
        nil -> DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
        dt -> dt
      end

    query =
      Snapshot
      |> where([s], s.server_id == ^server_id and s.inserted_at >= ^since)
      |> limit(^limit)

    # With a LIMIT, ASC keeps the OLDEST rows and silently drops the
    # newest — with 5s polling a 1h window holds 720 rows. Callers that
    # want the recent tail pass `order: :desc` (and reverse themselves).
    query
    |> order_by([s], [{^if(descending, do: :desc, else: :asc), s.inserted_at}])
    |> Repo.all()
  end

  @doc """
  Latest snapshot per server for a whole fleet in ONE query
  (max id per server joined back), as `%{server_id => snapshot}`.
  Servers without snapshots are absent from the map.
  """
  def latest_snapshots(server_ids) when is_list(server_ids) do
    if server_ids == [] do
      %{}
    else
      latest_ids =
        from s in Snapshot,
          where: s.server_id in ^server_ids,
          group_by: s.server_id,
          select: %{server_id: s.server_id, max_id: max(s.id)}

      query =
        from s in Snapshot,
          join: m in subquery(latest_ids),
          on: s.id == m.max_id,
          select: s

      query
      |> Repo.all()
      |> Map.new(&{&1.server_id, &1})
    end
  end

  def latest_snapshots(_), do: %{}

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

  @doc """
  Unified, ascending chart rows for a server over the last `hours`:
  raw snapshots inside the retention window, hourly rollups beyond it.
  Each row carries the raw fields plus derived rates vs the previous row
  (`rx_mbps`/`tx_mbps`, `read_mb_s`/`write_mb_s`, `cpu_per_core_pcts`);
  the first row and any counter reset yield `nil` rates. This is the
  single source behind `chart_data/2`, `per_core_chart_data/2`,
  `network_chart_data/2` and the metrics CSV export.
  """
  def chart_rows(server_id, hours \\ 24) do
    rows =
      if hours <= @default_raw_hours do
        server_id
        |> list_snapshots(hours: hours, limit: 500, order: :desc)
        |> Enum.reverse()
        |> Enum.map(&snapshot_row/1)
      else
        # Long range: hourly rollups for the aged part of the window plus
        # whatever raw snapshots are still around (the recent tail).
        since = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

        rollup_rows =
          server_id
          |> list_rollups(since: since)
          |> Enum.map(&rollup_row/1)

        snapshot_rows =
          server_id
          |> list_snapshots(hours: hours, limit: 500, order: :desc)
          |> Enum.reverse()
          |> Enum.map(&snapshot_row/1)

        Enum.sort_by(rollup_rows ++ snapshot_rows, & &1.ts)
      end

    enrich_rates(rows)
  end

  def chart_data(server_id, hours \\ 24) do
    # Use local time for labels, include date for multi-day views
    label_fmt = if hours <= 24, do: "%H:%M", else: "%m/%d %H:%M"
    rows = chart_rows(server_id, hours)

    %{
      labels: Enum.map(rows, fn r -> format_label(r.ts, label_fmt) end),
      times: Enum.map(rows, fn r -> epoch_ms(r.ts) end),
      datasets: [
        %{
          label: "CPU %",
          data: Enum.map(rows, fn r -> r.cpu_pct || 0.0 end),
          borderColor: "#0ea5e9",
          backgroundColor: "rgba(14,165,233,0.12)",
          tension: 0.35,
          fill: true,
          pointRadius: 0,
          pointHoverRadius: 3
        },
        %{
          label: "Mem %",
          data: Enum.map(rows, fn r -> r.mem_pct || 0.0 end),
          borderColor: "#10b981",
          backgroundColor: "rgba(16,185,129,0.12)",
          tension: 0.35,
          fill: true,
          pointRadius: 0,
          pointHoverRadius: 3
        },
        %{
          label: "Disk %",
          data: Enum.map(rows, fn r -> r.disk_pct || 0.0 end),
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

  @per_core_colors [
    "#0ea5e9",
    "#10b981",
    "#f59e0b",
    "#a78bfa",
    "#f472b6",
    "#22d3ee",
    "#fb923c",
    "#94a3b8"
  ]

  @doc """
  Per-core CPU% chart data, derived from jiffy deltas between consecutive
  raw snapshots (rollups carry no per-core data, so windows beyond raw
  retention only cover the raw tail). At most 16 cores are plotted.
  Returns empty labels/datasets until two usable snapshots exist.
  """
  def per_core_chart_data(server_id, hours \\ 24) do
    label_fmt = if hours <= 24, do: "%H:%M", else: "%m/%d %H:%M"

    points =
      server_id
      |> chart_rows(min(hours, @default_raw_hours))
      |> Enum.filter(& &1.cpu_per_core_pcts)

    case points do
      [] ->
        %{labels: [], datasets: [], times: []}

      _ ->
        core_count =
          points
          |> Enum.map(&length(&1.cpu_per_core_pcts))
          |> Enum.max()
          |> min(16)

        datasets =
          for idx <- 0..(core_count - 1) do
            color = Enum.at(@per_core_colors, rem(idx, length(@per_core_colors)))

            %{
              label: "CPU#{idx}",
              data: Enum.map(points, fn r -> Enum.at(r.cpu_per_core_pcts, idx) end),
              borderColor: color,
              backgroundColor: color <> "1f",
              tension: 0.35,
              fill: idx == 0,
              spanGaps: true,
              pointRadius: 0,
              pointHoverRadius: 3
            }
          end

        %{
          labels: Enum.map(points, fn r -> format_label(r.ts, label_fmt) end),
          times: Enum.map(points, fn r -> epoch_ms(r.ts) end),
          datasets: datasets
        }
    end
  end

  @doc """
  Network throughput chart data (RX/TX in Mbps) from cumulative counter
  deltas between raw snapshots. Counter resets become gaps (`spanGaps`).
  Empty until two usable snapshots exist.
  """
  def network_chart_data(server_id, hours \\ 24) do
    label_fmt = if hours <= 24, do: "%H:%M", else: "%m/%d %H:%M"

    points =
      server_id
      |> chart_rows(min(hours, @default_raw_hours))
      |> Enum.filter(&(&1.rx_mbps != nil or &1.tx_mbps != nil))

    case points do
      [] ->
        %{labels: [], datasets: [], times: []}

      _ ->
        %{
          labels: Enum.map(points, fn r -> format_label(r.ts, label_fmt) end),
          times: Enum.map(points, fn r -> epoch_ms(r.ts) end),
          datasets: [
            %{
              label: "RX",
              data: Enum.map(points, & &1.rx_mbps),
              borderColor: "#a78bfa",
              backgroundColor: "rgba(167,139,250,0.12)",
              tension: 0.35,
              fill: true,
              spanGaps: true,
              pointRadius: 0,
              pointHoverRadius: 3
            },
            %{
              label: "TX",
              data: Enum.map(points, & &1.tx_mbps),
              borderColor: "#f59e0b",
              backgroundColor: "rgba(245,158,11,0.12)",
              tension: 0.35,
              fill: false,
              spanGaps: true,
              pointRadius: 0,
              pointHoverRadius: 3
            }
          ]
        }
    end
  end

  defp epoch_ms(nil), do: nil
  defp epoch_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  # --- chart row construction ---

  defp snapshot_row(%Snapshot{} = s) do
    %{
      ts: s.inserted_at,
      cpu_pct: cpu_pct_value(s),
      mem_pct: mem_pct_value(s),
      disk_pct: disk_pct_value(s),
      load1: s.load1,
      load5: s.load5,
      load15: s.load15,
      cores: s.cores,
      mem_used_mb: s.mem_used_mb,
      mem_total_mb: s.mem_total_mb,
      swap_used_mb: s.swap_used_mb,
      swap_total_mb: s.swap_total_mb,
      disk_read_mb: s.disk_read_mb,
      disk_write_mb: s.disk_write_mb,
      net_rx_mb: s.net_rx_mb,
      net_tx_mb: s.net_tx_mb,
      cpu_per_core: decode_cpu_per_core(s.cpu_per_core)
    }
  end

  defp rollup_row(%Rollup{} = r) do
    %{
      ts: r.bucket_start,
      cpu_pct: r.cpu_pct_avg || 0.0,
      mem_pct: r.mem_pct_avg || 0.0,
      disk_pct: r.disk_pct_avg || 0.0,
      load1: nil,
      load5: nil,
      load15: nil,
      cores: nil,
      mem_used_mb: nil,
      mem_total_mb: nil,
      swap_used_mb: nil,
      swap_total_mb: nil,
      disk_read_mb: nil,
      disk_write_mb: nil,
      net_rx_mb: nil,
      net_tx_mb: nil,
      cpu_per_core: nil
    }
  end

  # cpu_per_core is stored as a JSON string of cumulative jiffy arrays.
  # Older rows hold "[]" (the column existed but was never filled).
  defp decode_cpu_per_core(nil), do: nil
  defp decode_cpu_per_core(""), do: nil

  defp decode_cpu_per_core(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, cores} when is_list(cores) and cores != [] -> cores
      _ -> nil
    end
  end

  defp decode_cpu_per_core(_), do: nil

  defp enrich_rates(rows) do
    {enriched_rev, _last} =
      Enum.reduce(rows, {[], nil}, fn row, {acc, prev} ->
        rates =
          if prev && prev.ts && row.ts do
            %{
              rx_mbps: counter_rate_mbps(prev.net_rx_mb, row.net_rx_mb, prev.ts, row.ts),
              tx_mbps: counter_rate_mbps(prev.net_tx_mb, row.net_tx_mb, prev.ts, row.ts),
              read_mb_s: counter_rate(prev.disk_read_mb, row.disk_read_mb, prev.ts, row.ts),
              write_mb_s: counter_rate(prev.disk_write_mb, row.disk_write_mb, prev.ts, row.ts),
              cpu_per_core_pcts: per_core_pcts(prev.cpu_per_core, row.cpu_per_core)
            }
          else
            %{rx_mbps: nil, tx_mbps: nil, read_mb_s: nil, write_mb_s: nil, cpu_per_core_pcts: nil}
          end

        {[Map.merge(row, rates) | acc], row}
      end)

    Enum.reverse(enriched_rev)
  end

  # MB/s between two cumulative counters; nil on missing data, non-positive
  # elapsed time, or a counter reset (value went backwards).
  defp counter_rate(nil, _, _, _), do: nil
  defp counter_rate(_, nil, _, _), do: nil

  defp counter_rate(prev_v, cur_v, prev_ts, cur_ts) do
    dt = DateTime.diff(cur_ts, prev_ts, :second)
    delta = cur_v - prev_v

    if dt > 0 and delta >= 0, do: delta / dt, else: nil
  end

  defp counter_rate_mbps(prev_v, cur_v, prev_ts, cur_ts) do
    case counter_rate(prev_v, cur_v, prev_ts, cur_ts) do
      nil -> nil
      mb_s -> mb_s * 8
    end
  end

  # Busy% per core from cumulative jiffy deltas:
  # busy = 1 - (idle+iowait delta)/(total delta). Fixed layout per
  # SysInfo.parse_cpu_per_core/1: [user, nice, system, idle, iowait, ...].
  defp per_core_pcts(nil, _), do: nil
  defp per_core_pcts(_, nil), do: nil

  defp per_core_pcts(prev_cores, cur_cores) do
    count = min(length(prev_cores), length(cur_cores))

    if count == 0 do
      nil
    else
      pcts =
        for i <- 0..(count - 1) do
          prev = Enum.at(prev_cores, i)
          cur = Enum.at(cur_cores, i)
          total_delta = Enum.sum(cur) - Enum.sum(prev)
          idle_delta = at(cur, 3) + at(cur, 4) - (at(prev, 3) + at(prev, 4))

          if total_delta > 0 and idle_delta >= 0 do
            max(1.0 - idle_delta / total_delta, 0.0) * 100
          end
        end

      if Enum.all?(pcts, &is_nil/1), do: nil, else: pcts
    end
  end

  defp at(list, idx), do: Enum.at(list, idx, 0)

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

  # The stored disk_pct comes straight from `df`'s Use% column (which
  # accounts for reserved blocks, so used/total would differ). It is an
  # integer at the source; widened to float for a uniform chart payload.
  defp disk_pct_value(%Snapshot{} = s) do
    ((s.disk_pct || 0) |> max(0) |> min(100)) * 1.0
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
