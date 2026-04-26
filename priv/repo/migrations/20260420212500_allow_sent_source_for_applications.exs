defmodule JobTracker.Repo.Migrations.AllowSentSourceForApplications do
  use Ecto.Migration

  def change do
    drop constraint(:applications, :applications_source_check)

    create constraint(:applications, :applications_source_check,
             check: "source IN ('gmail', 'manual', 'sent')"
           )
  end
end
