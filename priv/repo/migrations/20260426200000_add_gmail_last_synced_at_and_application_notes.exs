defmodule JobTracker.Repo.Migrations.AddGmailLastSyncedAtAndApplicationNotes do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :gmail_last_synced_at, :utc_datetime
    end

    alter table(:applications) do
      add :notes, :text
    end
  end
end
