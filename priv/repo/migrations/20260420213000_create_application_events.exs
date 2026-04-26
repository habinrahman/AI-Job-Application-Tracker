defmodule JobTracker.Repo.Migrations.CreateApplicationEvents do
  use Ecto.Migration

  def change do
    create table(:application_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :application_id,
          references(:applications, type: :binary_id, on_delete: :delete_all),
          null: false

      add :event_type, :string, null: false
      add :source, :string, null: false

      timestamps(inserted_at: :created_at, updated_at: false, type: :utc_datetime)
    end

    create index(:application_events, [:application_id])
    create index(:application_events, [:event_type])

    # Prevent duplicate Gmail-derived events when re-syncing.
    create unique_index(:application_events, [:application_id, :event_type, :source, :created_at],
             name: :application_events_dedupe_unique
           )

    create constraint(:application_events, :application_events_source_check,
             check: "source IN ('gmail', 'manual')"
           )
  end
end
