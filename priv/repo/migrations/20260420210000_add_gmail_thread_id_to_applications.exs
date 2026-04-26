defmodule JobTracker.Repo.Migrations.AddGmailThreadIdToApplications do
  use Ecto.Migration

  def change do
    alter table(:applications) do
      add :gmail_thread_id, :string
    end

    create index(:applications, [:gmail_thread_id])

    create unique_index(:applications, [:user_id, :gmail_thread_id],
             name: :applications_user_gmail_thread_unique,
             where: "gmail_thread_id IS NOT NULL"
           )
  end
end
