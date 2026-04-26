defmodule JobTracker.Repo.Migrations.AddApplicationTypeToApplications do
  use Ecto.Migration

  def change do
    alter table(:applications) do
      add :application_type, :string
    end

    create index(:applications, [:application_type])

    execute """
            UPDATE applications
            SET application_type = CASE
              WHEN source = 'manual' THEN 'real_application'
              ELSE 'noise'
            END
            WHERE application_type IS NULL
            """,
            "UPDATE applications SET application_type = NULL"
  end
end
