defmodule Marsad.Metrics.Snapshot do
  use Ecto.Schema
  import Ecto.Changeset

  schema "metrics_snapshots" do
    belongs_to :server, Marsad.Fleet.Server
    field :load1, :float
    field :load5, :float
    field :load15, :float
    field :cores, :integer
    field :mem_total_mb, :integer
    field :mem_used_mb, :integer
    field :disk_total_mb, :integer
    field :disk_used_mb, :integer
    field :disk_pct, :integer
    field :disks, :string
    field :cpu_per_core, :string
    field :net_rx_mb, :float
    field :net_tx_mb, :float
    field :swap_total_mb, :integer
    field :swap_used_mb, :integer
    field :disk_read_mb, :float
    field :disk_write_mb, :float
    field :docker_stats, :string

    timestamps(type: :utc_datetime, updated_at: false)
  end

  def changeset(snapshot, attrs) do
    snapshot
    |> cast(attrs, [
      :server_id,
      :load1,
      :load5,
      :load15,
      :cores,
      :mem_total_mb,
      :mem_used_mb,
      :disk_total_mb,
      :disk_used_mb,
      :disk_pct,
      :disks,
      :cpu_per_core,
      :net_rx_mb,
      :net_tx_mb,
      :swap_total_mb,
      :swap_used_mb,
      :disk_read_mb,
      :disk_write_mb,
      :docker_stats
    ])
    |> validate_required([:server_id, :load1, :cores, :mem_total_mb, :mem_used_mb])
    |> foreign_key_constraint(:server_id)
  end
end
