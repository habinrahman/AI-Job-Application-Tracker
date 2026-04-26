defmodule JobTracker.Repo.Migrations.AddGmailTokensToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :gmail_access_token, :text
      add :gmail_refresh_token, :text
      add :gmail_token_expires_at, :utc_datetime
    end
  end
end
