defmodule Marsad.Metrics.Rollup do
  use Ecto.Schema
  import Ecto.Changeset

  @moduledoc """
  Hourly aggregate of raw metric snapshots.

  Raw snapshots are kept for a short window (48h by default); once they age
  out, `Marsad.Metrics.rollup_and_prune/1` folds them into one row per
  server per hour (avg + max per metric) and deletes the raw rows. Rollups
  are retained for 90 days so long-range charts and period reports keep a
  history without unbounded table growth.
  """

  schema "metrics_rollups" do
    belongs_to :server, Marsad.Fleet.Server
    field :bucket_start, :utc_datetime
    field :samples, :integer
    field :cpu_pct_avg, :float
    field :cpu_pct_max, :float
    field :mem_pct_avg, :float
    field :mem_pct_max, :float
    field :disk_pct_avg, :float
    field :disk_pct_max, :float

    timestamps(type: :utc_datetime, updated_at: false)
  end

  def changeset(rollup, attrs) do
    rollup
    |> cast(attrs, [
      :server_id,
      :bucket_start,
      :samples,
      :cpu_pct_avg,
      :cpu_pct_max,
      :mem_pct_avg,
      :mem_pct_max,
      :disk_pct_avg,
      :disk_pct_max
    ])
    |> validate_required([
      :server_id,
      :bucket_start,
      :samples,
      :cpu_pct_avg,
      :cpu_pct_max,
      :mem_pct_avg,
      :mem_pct_max,
      :disk_pct_avg,
      :disk_pct_max
    ])
    |> validate_number(:samples, greater_than_or_equal_to: 0)
    |> foreign_key_constraint(:server_id)
    |> unique_constraint([:server_id, :bucket_start])
  end
end
