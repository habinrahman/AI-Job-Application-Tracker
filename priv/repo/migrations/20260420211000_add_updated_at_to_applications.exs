defmodule JobTracker.Repo.Migrations.AddUpdatedAtToApplications do
  use Ecto.Migration

  def change do
    alter table(:applications) do
      add :updated_at, :utc_datetime
    end
  end
end
