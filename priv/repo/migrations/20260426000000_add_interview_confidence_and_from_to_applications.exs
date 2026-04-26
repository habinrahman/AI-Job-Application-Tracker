defmodule JobTracker.Repo.Migrations.AddInterviewConfidenceAndFromToApplications do
  use Ecto.Migration

  def change do
    alter table(:applications) do
      add :last_email_from, :string
      add :interview_confidence_score, :integer
    end
  end
end
