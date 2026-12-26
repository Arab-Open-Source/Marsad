defmodule Marsad.Repo.Migrations.AddSwapAndDiskIoToMetricsSnapshots do
  use Ecto.Migration

  def change do
    alter table(:metrics_snapshots) do
      add :swap_total_mb, :integer
      add :swap_used_mb, :integer
      add :disk_read_mb, :float
      add :disk_write_mb, :float
    end
  end
end
