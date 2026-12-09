defmodule Marsad.Repo.Migrations.CreateMetricsRollups do
  use Ecto.Migration

  def change do
    create table(:metrics_rollups) do
      add :server_id, references(:servers, on_delete: :delete_all), null: false
      add :bucket_start, :utc_datetime, null: false
      add :samples, :integer, null: false, default: 0
      add :cpu_pct_avg, :float, null: false, default: 0.0
      add :cpu_pct_max, :float, null: false, default: 0.0
      add :mem_pct_avg, :float, null: false, default: 0.0
      add :mem_pct_max, :float, null: false, default: 0.0
      add :disk_pct_avg, :float, null: false, default: 0.0
      add :disk_pct_max, :float, null: false, default: 0.0

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:metrics_rollups, [:server_id, :bucket_start])
    create index(:metrics_rollups, [:bucket_start])
  end
end
