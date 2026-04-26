defmodule JobTracker.Repo.Migrations.AddJobSourceToApplications do
  use Ecto.Migration

  def change do
    alter table(:applications) do
      add :job_source, :string
    end

    create index(:applications, [:job_source])
  end
end
