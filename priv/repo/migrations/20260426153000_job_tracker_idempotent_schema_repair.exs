defmodule JobTracker.Repo.Migrations.JobTrackerIdempotentSchemaRepair do
  @moduledoc """
  Idempotent repair for PostgreSQL when physical schema lags migration files (partial apply,
  restored snapshot, etc.). Uses `IF NOT EXISTS` / guarded DDL. Does not drop columns or data.

  `down/0` is intentionally empty (repair forward-only).
  """

  use Ecto.Migration

  def up do
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS gmail_thread_id varchar;"
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS updated_at timestamp;"
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS last_email_subject text;"
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS last_email_snippet text;"
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS job_source varchar;"
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS confidence_score integer;"
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS application_type varchar;"
    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS last_email_from varchar;"

    execute "ALTER TABLE applications ADD COLUMN IF NOT EXISTS interview_confidence_score integer;"

    execute """
    CREATE INDEX IF NOT EXISTS applications_user_id_index ON applications (user_id);
    """

    execute """
    CREATE INDEX IF NOT EXISTS applications_gmail_thread_id_index ON applications (gmail_thread_id);
    """

    execute """
    CREATE UNIQUE INDEX IF NOT EXISTS applications_email_id_unique
      ON applications (email_id) WHERE (email_id IS NOT NULL);
    """

    execute """
    CREATE UNIQUE INDEX IF NOT EXISTS applications_user_gmail_thread_unique
      ON applications (user_id, gmail_thread_id) WHERE (gmail_thread_id IS NOT NULL);
    """

    execute """
    CREATE INDEX IF NOT EXISTS applications_job_source_index ON applications (job_source);
    """

    execute """
    CREATE INDEX IF NOT EXISTS applications_application_type_index ON applications (application_type);
    """

    execute """
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'applications_source_check'
      ) THEN
        ALTER TABLE applications
          ADD CONSTRAINT applications_source_check
          CHECK (source IN ('gmail', 'manual', 'sent'));
      END IF;
    END $$;
    """

    execute """
    DO $$
    BEGIN
      IF to_regclass('public.application_events') IS NOT NULL THEN
        EXECUTE 'CREATE INDEX IF NOT EXISTS application_events_application_id_index ON application_events (application_id)';
        EXECUTE 'CREATE INDEX IF NOT EXISTS application_events_event_type_index ON application_events (event_type)';
        EXECUTE 'CREATE UNIQUE INDEX IF NOT EXISTS application_events_dedupe_unique ON application_events (application_id, event_type, source, created_at)';

        IF NOT EXISTS (
          SELECT 1 FROM pg_constraint WHERE conname = 'application_events_source_check'
        ) THEN
          ALTER TABLE application_events
            ADD CONSTRAINT application_events_source_check
            CHECK (source IN ('gmail', 'manual'));
        END IF;
      END IF;
    END $$;
    """

    execute "ALTER TABLE users ADD COLUMN IF NOT EXISTS gmail_access_token text;"
    execute "ALTER TABLE users ADD COLUMN IF NOT EXISTS gmail_refresh_token text;"
    execute "ALTER TABLE users ADD COLUMN IF NOT EXISTS gmail_token_expires_at timestamp;"
  end

  def down do
    :ok
  end
end
