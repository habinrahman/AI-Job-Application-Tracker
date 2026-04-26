defmodule JobTracker.Repo.Migrations.AddEmailContextToApplications do
  use Ecto.Migration

  def change do
    alter table(:applications) do
      add :last_email_subject, :text
      add :last_email_snippet, :text
    end
  end
end
