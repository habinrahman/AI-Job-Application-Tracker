defmodule JobTracker.Repo.Migrations.AddConfidenceScoreToApplications do
  use Ecto.Migration

  def change do
    alter table(:applications) do
      add :confidence_score, :integer
    end
  end
end
