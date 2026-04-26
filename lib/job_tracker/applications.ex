defmodule JobTracker.Applications do
  @moduledoc """
  Job applications persistence and Gmail sync.

  When `RAW_MODE` is enabled, Gmail sync becomes a **data collection / debug** pipeline:

  * **No thread grouping** (each Gmail message is processed independently)
  * **No filtering**: every fetched message is parsed and **always** attempts an insert (nil /
    non-map parses are coerced to `UNKNOWN` for debugging).
  * **No dedupe / upsert** on this path (each message attempts a fresh insert)

  `sync_applications/1` **always** runs the RAW capture pipeline (`do_sync_raw/2`).

  For the old gated/upsert pipeline, use `sync_applications_legacy/1` (non-RAW, for local debugging only).

  In **RAW_MODE**, `email_id` is a synthetic unique key per inserted row to avoid collisions
  while still retaining the underlying Gmail message id in logs/metadata where needed.
  """

  import Ecto.Query

  alias JobTracker.Applications.Application, as: JobApplication
  alias JobTracker.Applications.ApplicationEvent
  alias JobTracker.EmailParser
  alias JobTracker.Gmail
  alias JobTracker.Repo
  alias JobTracker.Users.User

  require Logger

  # DATA COLLECTION MODE: maximize capture; clean/group/dedupe later.
  @raw_mode true

  # Public alias for operators who grep for `RAW_MODE`.
  def raw_mode?, do: @raw_mode

  # applied < assessment < interview < offer < rejected (only upgrades, never downgrades)
  @sync_status_rank %{
    "applied" => 0,
    "assessment" => 1,
    "interview" => 2,
    "offer" => 3,
    "rejected" => 4
  }

  @doc """
  Fetches Gmail messages for `user` and syncs them into `applications`.

  This always runs **maximum capture** RAW sync (see module doc). Use
  `sync_applications_legacy/1` for the old pipeline.

  Returns `{:ok, stats}` or passes through Gmail errors (`{:error, reason}`).
  """
  def sync_applications(%User{} = user) do
    Logger.info("🔥 RAW MODE ACTIVE")

    case Gmail.fetch_emails(user) do
      {:ok, %{messages: messages}} ->
        stats = do_sync_raw(user, messages)
        _ = JobTracker.Accounts.touch_gmail_last_synced_at(user)
        {:ok, stats}

      {:error, _} = err ->
        err
    end
  end

  @doc false
  def sync_applications_legacy(%User{} = user) do
    case Gmail.fetch_emails(user) do
      {:ok, %{messages: messages}} ->
        {:ok, do_sync_legacy(user, messages)}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Updates an application's status for a given user (used by the Kanban board).
  """
  def update_application_status(user_id, application_id, status)
      when is_binary(user_id) and user_id != "" and is_binary(application_id) and
             application_id != "" do
    event_type = status |> to_string() |> String.downcase() |> String.trim()

    with %JobApplication{} = app <-
           Repo.get_by(JobApplication, id: application_id, user_id: user_id),
         {:ok, _ev} <-
           insert_manual_event(app, %{
             "event_type" => event_type,
             "created_at" => DateTime.utc_now()
           }),
         {:ok, updated} <- refresh_status_from_events(app) do
      {:ok, updated}
    else
      nil -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  def update_application_status(_, _, _), do: {:error, :invalid}

  @doc """
  Allows user corrections to application identity fields (company/role).

  This does **not** create an event; events are for status timeline updates.
  """
  def update_application_details(user_id, application_id, attrs)
      when is_binary(user_id) and user_id != "" and is_binary(application_id) and
             application_id != "" and is_map(attrs) do
    with %JobApplication{} = app <-
           Repo.get_by(JobApplication, id: application_id, user_id: user_id),
         {:ok, updated} <-
           app
           |> JobApplication.changeset(%{
             company: Map.get(attrs, "company") || Map.get(attrs, :company),
             role: Map.get(attrs, "role") || Map.get(attrs, :role)
           })
           |> Repo.update() do
      {:ok, updated}
    else
      nil -> {:error, :not_found}
      {:error, %Ecto.Changeset{} = cs} -> {:error, cs}
      {:error, _} = err -> err
    end
  end

  def update_application_details(_, _, _), do: {:error, :invalid}

  @doc """
  Updates free-form `notes` on an application owned by `user_id`.
  """
  def update_application_notes(user_id, application_id, notes)
      when is_binary(user_id) and user_id != "" and is_binary(application_id) and
             application_id != "" do
    notes = notes |> to_string() |> String.slice(0, 10_000)

    with %JobApplication{} = app <-
           Repo.get_by(JobApplication, id: application_id, user_id: user_id),
         {:ok, updated} <-
           app
           |> JobApplication.notes_changeset(%{notes: notes})
           |> Repo.update() do
      {:ok, updated}
    else
      nil -> {:error, :not_found}
      {:error, %Ecto.Changeset{} = cs} -> {:error, cs}
      {:error, _} = err -> err
    end
  end

  def update_application_notes(_, _, _), do: {:error, :invalid}

  @doc """
  Builds a CSV export of all applications for `user_id` (every `application_type`).
  """
  def export_applications_csv(user_id) when is_binary(user_id) and user_id != "" do
    apps =
      list_applications(user_id: user_id, application_type: :all, status: nil, min_confidence: nil)

    header = [
      "id",
      "company",
      "role",
      "status",
      "application_type",
      "confidence_score",
      "interview_confidence_score",
      "source",
      "job_source",
      "applied_date",
      "inserted_at",
      "gmail_thread_id",
      "email_id",
      "last_email_subject",
      "notes"
    ]

    rows =
      Enum.map(apps, fn a ->
        [
          a.id,
          a.company,
          a.role,
          a.status,
          a.application_type,
          a.confidence_score,
          a.interview_confidence_score,
          a.source,
          a.job_source,
          a.applied_date,
          a.inserted_at,
          a.gmail_thread_id,
          a.email_id,
          a.last_email_subject,
          a.notes
        ]
        |> Enum.map(&csv_cell/1)
        |> Enum.join(",")
      end)

    Enum.join([Enum.join(header, ",") | rows], "\n") <> "\n"
  end

  def export_applications_csv(_), do: ""

  defp csv_cell(nil), do: ""

  defp csv_cell(v) when is_binary(v) do
    if String.contains?(v, [",", "\"", "\n", "\r"]) do
      "\"" <> String.replace(v, "\"", "\"\"") <> "\""
    else
      v
    end
  end

  defp csv_cell(%Date{} = d), do: Date.to_iso8601(d)

  defp csv_cell(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp csv_cell(v), do: csv_cell(to_string(v))

  defp do_sync_raw(%User{} = user, messages) do
    total = length(messages)
    Logger.info("[sync] gmail fetched=#{total}")

    # DB note (do not remove indexes): partial unique on `email_id` when NOT NULL —
    # `:applications_email_id_unique` (see migration `20260420120002_create_applications.exs`).
    # RAW inserts use synthetic `email_id` per row; failures are logged below.

    all_pairs =
      messages
      |> Enum.map(fn msg ->
        parsed = EmailParser.parse(msg)
        Logger.info("🔥 parsed: #{inspect(parsed)}")

        if is_nil(parsed) do
          Logger.error("❌ PARSER RETURNED NIL")
        end

        {msg, parsed}
      end)
      |> Enum.map(fn {msg, parsed} ->
        if is_nil(parsed) do
          Logger.error("❌ skipping nil parsed")
        end

        {msg, parsed}
      end)

    parsed_count = length(all_pairs)
    attempted_count = length(all_pairs)

    {type_counts, inserted_count, failed_count} =
      Enum.reduce(all_pairs, {%{}, 0, 0}, fn {msg, parsed}, {acc, oks, fails} ->
        parsed =
          cond do
            is_nil(parsed) ->
              %{
                company: "UNKNOWN",
                role: "UNKNOWN",
                status: "applied"
              }

            not is_map(parsed) ->
              Logger.error("❌ PARSER RETURNED NON-MAP: #{inspect(parsed)}")

              %{
                company: "UNKNOWN",
                role: "UNKNOWN",
                status: "applied"
              }

            true ->
              parsed
          end

        Logger.info("🔥 inserting: #{inspect(parsed)}")

        case insert_application(user, msg, parsed) do
          {:ok, app} ->
            Logger.info("✅ inserted")
            t = app.application_type |> to_string()
            {Map.update(acc, t, 1, &(&1 + 1)), oks + 1, fails}

          {:error, %Ecto.Changeset{} = cs} = err ->
            Logger.error("❌ insert failed: #{inspect(err)}")
            Logger.error("❌ insert changeset errors=#{inspect(cs.errors)}")

            Logger.error(
              "❌ DB hint: partial unique index :applications_email_id_unique on email_id (when NOT NULL); check constraint violations in errors above"
            )

            {acc, oks, fails + 1}

          {:error, reason} ->
            Logger.error("❌ insert failed: #{inspect(reason)}")
            {acc, oks, fails + 1}
        end
      end)

    real_c = Map.get(type_counts, "real_application", 0)
    maybe_c = Map.get(type_counts, "maybe_application", 0)
    noise_c = Map.get(type_counts, "noise", 0)

    Logger.info(
      "[sync] classification batch REAL=#{real_c} MAYBE=#{maybe_c} NOISE=#{noise_c} by_type=#{inspect(type_counts)}"
    )

    Logger.info("[sync] FINAL parsed=#{parsed_count} attempted=#{attempted_count}")

    if failed_count > 0 do
      Logger.error("[sync] FINAL insert_failures=#{failed_count} inserted=#{inserted_count}")
    end

    %{
      raw_mode: true,
      gmail_fetched: total,
      parsed: parsed_count,
      attempted: attempted_count,
      inserted: inserted_count,
      insert_failures: failed_count
    }
  end

  defp do_sync_legacy(%User{} = user, messages) do
    total_fetched = length(messages)

    messages =
      Enum.filter(messages, fn msg ->
        id = message_id(msg)
        is_binary(id) and id != ""
      end)

    scored =
      Enum.map(messages, fn msg ->
        parsed = EmailParser.parse(msg) |> EmailParser.normalize_identity(msg)
        score = EmailParser.confidence_score(msg)
        {msg, parsed, score}
      end)

    dist = score_distribution(scored)

    Logger.info(
      "[sync] score_distribution 0<=score<20=#{dist.lt20} 20<=score<40=#{dist.lt40} 40<=score<60=#{dist.lt60} 60<=score<=100=#{dist.ge60}"
    )

    kept =
      Enum.filter(scored, fn {msg, parsed, score} ->
        score >= 20 and EmailParser.has_company_or_role?(parsed, msg)
      end)

    kept_messages = Enum.map(kept, fn {msg, _parsed, _score} -> msg end)
    kept_count = length(kept_messages)
    avg_score = avg_score(kept)

    Logger.info("[sync] gmail fetched=#{total_fetched} kept=#{kept_count} avg_score=#{avg_score}")

    ids = Enum.map(kept_messages, &message_id/1)

    existing =
      if ids == [], do: MapSet.new(), else: existing_email_ids(ids)

    job_index = load_job_index(user.id)
    thread_index = load_thread_index(user.id)

    groups =
      Enum.map(kept_messages, fn msg ->
        %{thread_id: Gmail.thread_id(msg), messages: [msg]}
      end)

    init = %{
      inserted: 0,
      status_updated: 0,
      skipped_existing: 0,
      skipped_same_job: 0,
      skipped_incomplete: 0,
      errors: []
    }

    {stats, _seen, _jidx, _tidx} =
      Enum.reduce(groups, {init, existing, job_index, thread_index}, fn group,
                                                                        {acc, seen, jidx, tidx} ->
        msgs = Map.fetch!(group, :messages)
        ids_in_group = Enum.map(msgs, &message_id/1)

        cond do
          Enum.any?(ids_in_group, &(not is_binary(&1) or &1 == "")) ->
            {acc, seen, jidx, tidx}

          Enum.all?(ids_in_group, &MapSet.member?(seen, &1)) ->
            {%{acc | skipped_existing: acc.skipped_existing + 1}, seen, jidx, tidx}

          true ->
            rep_id = representative_message_id(msgs)
            parsed = parse_thread_group(msgs)

            case upsert_gmail_group(user, Map.get(group, :thread_id), rep_id, parsed, jidx, tidx) do
              {:inserted, _app, jidx, tidx} ->
                seen = Enum.reduce(ids_in_group, seen, &MapSet.put(&2, &1))
                {%{acc | inserted: acc.inserted + 1}, seen, jidx, tidx}

              {:status_updated, _app, jidx, tidx} ->
                seen = Enum.reduce(ids_in_group, seen, &MapSet.put(&2, &1))
                {%{acc | status_updated: acc.status_updated + 1}, seen, jidx, tidx}

              {:same_job_no_upgrade, jidx, tidx} ->
                seen = Enum.reduce(ids_in_group, seen, &MapSet.put(&2, &1))
                {%{acc | skipped_same_job: acc.skipped_same_job + 1}, seen, jidx, tidx}

              {:skipped_incomplete, jidx, tidx} ->
                {acc, seen, jidx, tidx}

              {:duplicate, jidx, tidx} ->
                seen = Enum.reduce(ids_in_group, seen, &MapSet.put(&2, &1))
                {%{acc | skipped_existing: acc.skipped_existing + 1}, seen, jidx, tidx}

              {:error, cs, jidx, tidx} ->
                {%{acc | errors: [{rep_id, cs} | acc.errors]}, seen, jidx, tidx}
            end
        end
      end)

    skipped_total =
      stats.skipped_existing + stats.skipped_incomplete + stats.skipped_same_job

    stats =
      stats
      |> Map.put(:skipped, skipped_total)

    {merged_apps, merged_events} = dedupe_user_applications(user.id)

    if merged_apps > 0 or merged_events > 0 do
      Logger.info("[sync] dedupe merged_apps=#{merged_apps} merged_events=#{merged_events}")
    end

    stats
    |> Map.put(:merged_apps, merged_apps)
    |> Map.put(:merged_events, merged_events)
  end

  defp insert_application(%User{id: user_id, email: user_email}, msg, parsed)
       when is_map(msg) and is_map(parsed) do
    mid =
      case message_id(msg) do
        id when is_binary(id) and id != "" -> id
        _ -> "no-id-#{System.unique_integer([:positive])}"
      end

    source = group_source([msg])

    identity_line =
      case source do
        "sent" -> msg_text_field(msg, :to)
        _ -> msg_text_field(msg, :from)
      end

    domain_fallback =
      if EmailParser.generic_notification_from?(identity_line),
        do: nil,
        else: company_from_domain_line(identity_line)

    company =
      (blank_to_nil(Map.get(parsed, :company)) || domain_fallback)
      |> case do
        nil -> "sender:#{String.slice(to_string(mid), 0, 40)}"
        v -> v
      end
      |> to_string()
      |> String.trim()
      |> String.slice(0, 200)
      |> EmailParser.refine_company_display(msg)
      |> scrub_company_if_matches_user_email(user_email)

    application_type =
      Map.get(parsed, :application_type) || EmailParser.classify_email(msg)

    role =
      (blank_to_nil(Map.get(parsed, :role)) ||
         role_from_subject_line(msg) ||
         role_from_snippet_line(msg))
      |> case do
        nil -> "subject:(empty)"
        v -> v
      end
      |> to_string()
      |> String.trim()
      |> String.slice(0, 200)

    email_id = "raw:#{mid}:#{System.unique_integer([:positive])}"
    applied_at = internal_ms_to_datetime(message_internal_ts(msg))

    parsed_for_event =
      parsed
      |> Map.put(:source, source)
      |> Map.put(:event_created_at, applied_at)
      |> Map.put(:last_email_from, msg_text_field(msg, :from))
      |> Map.put(:last_email_subject, msg_text_field(msg, :subject))
      |> Map.put(:last_email_snippet, msg_text_field(msg, :snippet))

    interview_score =
      case EmailParser.interview_verdict(
             String.downcase(
               (Map.get(parsed_for_event, :last_email_subject) || "") <>
                 " " <>
                 (Map.get(parsed_for_event, :last_email_snippet) || "")
             ),
             Map.get(parsed_for_event, :last_email_from) || ""
           ) do
        {:interview, score} -> score
        _ -> 0
      end

    attrs = %{
      user_id: user_id,
      company: company,
      role: role,
      applied_date: Map.get(parsed, :applied_date),
      source: source,
      email_id: email_id,
      status: status_from_event_type(event_type_from_parsed(parsed_for_event)),
      application_type: application_type,
      # RAW_MODE: avoid unique index collisions on (user_id, gmail_thread_id) while allowing
      # one row per Gmail message.
      gmail_thread_id: nil,
      confidence_score: Map.get(parsed, :confidence_score),
      interview_confidence_score: interview_score,
      last_email_from: Map.get(parsed_for_event, :last_email_from),
      last_email_subject: Map.get(parsed_for_event, :last_email_subject),
      last_email_snippet: Map.get(parsed_for_event, :last_email_snippet)
    }

    %JobApplication{}
    |> JobApplication.changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, app} ->
        with {:ok, _ev} <- insert_event_from_parsed(app, parsed_for_event) do
          {:ok, _app} = refresh_status_from_events(app)
          {:ok, app}
        else
          {:error, _} = err -> err
        end

      {:error, _} = err ->
        err
    end
  end

  defp scrub_company_if_matches_user_email(company, email)
       when is_binary(company) and is_binary(email) do
    c = company |> String.downcase() |> String.trim()

    local =
      case Regex.run(~r/^([^@]+)@/i, String.trim(email)) do
        [_, l] -> l |> String.downcase() |> String.trim()
        _ -> ""
      end

    tokens =
      local
      |> String.split(~r/[\.\+_-]+/, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.length(&1) < 3))

    matches_local? =
      local != "" and (c == local or String.contains?(c, local))

    matches_tokens? =
      tokens != [] and Enum.all?(tokens, &String.contains?(c, &1))

    if matches_local? or matches_tokens? do
      "Unknown Company"
    else
      company
    end
  end

  defp scrub_company_if_matches_user_email(company, _), do: company

  defp company_from_domain_line(line) when is_binary(line) do
    case Regex.run(~r/@([a-z0-9.-]+)>/i, line) do
      [_, host] ->
        domain_to_company_label(host)

      _ ->
        case Regex.run(~r/@([a-z0-9.-]+)\s*$/i, line) do
          [_, host] -> domain_to_company_label(host)
          _ -> nil
        end
    end
  end

  defp company_from_domain_line(_), do: nil

  defp domain_to_company_label(host) when is_binary(host) do
    JobTracker.Applications.ApplicationGrouping.company_from_domain_host(host)
  end

  defp role_from_subject_line(msg) do
    msg_text_field(msg, :subject)
    |> String.trim()
    |> case do
      "" -> nil
      s -> String.slice(s, 0, 200)
    end
  end

  defp role_from_snippet_line(msg) do
    msg_text_field(msg, :snippet)
    |> String.trim()
    |> case do
      "" -> nil
      s -> String.slice(s, 0, 200)
    end
  end

  defp message_id(msg), do: Gmail.message_id(msg)

  defp avg_score([]), do: 0

  defp avg_score(scored) when is_list(scored) do
    {sum, n} =
      Enum.reduce(scored, {0, 0}, fn
        {_msg, _parsed, score}, {s, c} when is_integer(score) -> {s + score, c + 1}
        _, acc -> acc
      end)

    if n == 0, do: 0, else: div(sum, n)
  end

  defp score_distribution(scored) when is_list(scored) do
    Enum.reduce(
      scored,
      %{lt20: 0, lt40: 0, lt60: 0, ge60: 0},
      fn
        # Buckets (half-open on the lower bound, except the top bucket is inclusive):
        # [0,20), [20,40), [40,60), [60,100]
        {_msg, _parsed, score}, acc when is_integer(score) and score < 20 ->
          %{acc | lt20: acc.lt20 + 1}

        {_msg, _parsed, score}, acc when is_integer(score) and score < 40 ->
          %{acc | lt40: acc.lt40 + 1}

        {_msg, _parsed, score}, acc when is_integer(score) and score < 60 ->
          %{acc | lt60: acc.lt60 + 1}

        {_msg, _parsed, score}, acc when is_integer(score) ->
          %{acc | ge60: acc.ge60 + 1}

        _, acc ->
          acc
      end
    )
  end

  defp existing_email_ids([]), do: MapSet.new()

  defp existing_email_ids(ids) do
    from(a in JobApplication,
      where: a.email_id in ^ids,
      select: a.email_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp load_job_index(user_id) do
    from(a in JobApplication, where: a.user_id == ^user_id)
    |> Repo.all()
    |> Enum.group_by(&job_key_from_app/1)
    |> Enum.map(fn {key, apps} -> {key, pick_canonical_application(apps)} end)
    |> Map.new()
  end

  defp load_thread_index(user_id) do
    from(a in JobApplication,
      where: a.user_id == ^user_id and not is_nil(a.gmail_thread_id)
    )
    |> Repo.all()
    |> Enum.group_by(& &1.gmail_thread_id)
    |> Enum.map(fn {tid, apps} -> {tid, pick_canonical_application(apps)} end)
    |> Map.new()
  end

  defp dedupe_user_applications(user_id) when is_binary(user_id) and user_id != "" do
    Repo.transaction(fn ->
      apps =
        from(a in JobApplication, where: a.user_id == ^user_id)
        |> Repo.all()

      {groups_by_thread, groups_by_job} =
        Enum.reduce(apps, {%{}, %{}}, fn %JobApplication{} = app, {tacc, jacc} ->
          cond do
            is_binary(app.gmail_thread_id) and app.gmail_thread_id != "" ->
              {Map.update(tacc, {:thread, app.gmail_thread_id}, [app], &[app | &1]), jacc}

            is_binary(app.company) and app.company != "" and is_binary(app.role) and
                app.role != "" ->
              key = {:job, norm_job_part(app.company), norm_job_part(app.role)}
              {tacc, Map.update(jacc, key, [app], &[app | &1])}

            true ->
              {tacc, jacc}
          end
        end)

      groups_by_interview =
        apps
        |> Enum.filter(&(to_string(&1.status || "") == "interview"))
        |> Enum.group_by(fn %JobApplication{} = app ->
          subj = app.last_email_subject || ""

          sender =
            case app.last_email_from do
              v when is_binary(v) -> v
              _ -> ""
            end

          sender_domain =
            case Regex.run(~r/@([\w\.-]+)/, sender) do
              [_, host] -> String.downcase(host)
              _ -> ""
            end

          {:intv, EmailParser.interview_thread_dedupe_key(subj), sender_domain}
        end)

      groups =
        groups_by_thread
        |> Map.merge(groups_by_job)
        |> Map.merge(groups_by_interview)

      Enum.reduce(groups, {0, 0}, fn {_key, apps_in_group}, {merged_apps, merged_events} ->
        apps_in_group = Enum.uniq_by(apps_in_group, & &1.id)

        if length(apps_in_group) <= 1 do
          {merged_apps, merged_events}
        else
          canonical = pick_canonical_application(apps_in_group)
          dups = Enum.reject(apps_in_group, &(&1.id == canonical.id))

          {merged_apps_delta, merged_events_delta} =
            Enum.reduce(dups, {0, 0}, fn dup, {ma, me} ->
              me_delta = move_events_dedupe(dup.id, canonical.id)

              # If this duplicate has fresher email context, keep it.
              maybe_update_canonical_from_duplicate(canonical, dup)
              |> Repo.update!()

              # Remove dup events + app after moving.
              from(e in ApplicationEvent, where: e.application_id == ^dup.id) |> Repo.delete_all()
              Repo.delete!(dup)

              {ma + 1, me + me_delta}
            end)

          {merged_apps + merged_apps_delta, merged_events + merged_events_delta}
        end
      end)
    end)
    |> case do
      {:ok, {merged_apps, merged_events}} -> {merged_apps, merged_events}
      {:error, _} -> {0, 0}
    end
  end

  defp dedupe_user_applications(_), do: {0, 0}

  defp move_events_dedupe(from_app_id, to_app_id) do
    events =
      from(e in ApplicationEvent,
        where: e.application_id == ^from_app_id,
        select: %{event_type: e.event_type, source: e.source, created_at: e.created_at}
      )
      |> Repo.all()

    rows =
      Enum.map(events, fn e ->
        %{
          id: Ecto.UUID.generate(),
          application_id: to_app_id,
          event_type: e.event_type,
          source: e.source,
          created_at: e.created_at
        }
      end)

    case rows do
      [] ->
        0

      _ ->
        {count, _} =
          Repo.insert_all(ApplicationEvent, rows,
            on_conflict: :nothing,
            conflict_target: [:application_id, :event_type, :source, :created_at]
          )

        count
    end
  end

  defp maybe_update_canonical_from_duplicate(
         %JobApplication{} = canonical,
         %JobApplication{} = dup
       ) do
    # Prefer the most recent email context; prefer keeping a thread id if missing.
    applied_date =
      case {canonical.applied_date, dup.applied_date} do
        {nil, d} -> d
        {d, nil} -> d
        {d1, d2} -> Enum.min([d1, d2])
      end

    {last_subject, last_snippet} =
      if inserted_unix(dup.updated_at) > inserted_unix(canonical.updated_at) do
        {dup.last_email_subject || canonical.last_email_subject,
         dup.last_email_snippet || canonical.last_email_snippet}
      else
        {canonical.last_email_subject, canonical.last_email_snippet}
      end

    canonical
    |> JobApplication.changeset(%{
      applied_date: applied_date,
      gmail_thread_id: canonical.gmail_thread_id || dup.gmail_thread_id,
      email_id: canonical.email_id || dup.email_id,
      last_email_subject: last_subject,
      last_email_snippet: last_snippet
    })
  end

  defp job_key_from_app(%JobApplication{company: c, role: r}), do: job_key(c, r)

  defp job_key(company, role) when is_binary(company) and is_binary(role) do
    {norm_job_part(company), norm_job_part(role)}
  end

  defp norm_job_part(s) do
    s |> String.trim() |> String.downcase()
  end

  defp pick_canonical_application([%JobApplication{} = app]), do: app

  defp pick_canonical_application(apps) when is_list(apps) do
    Enum.max_by(apps, fn %JobApplication{} = a ->
      {sync_status_rank(a.status), inserted_unix(a.inserted_at)}
    end)
  end

  defp inserted_unix(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)
  defp inserted_unix(_), do: 0

  defp sync_status_rank(status) do
    s = status |> to_string() |> String.downcase() |> String.trim()
    Map.get(@sync_status_rank, s, -1)
  end

  defp message_internal_ts(msg) do
    v = Map.get(msg, :internal_date_ms) || Map.get(msg, "internalDate") || "0"

    case Integer.parse(to_string(v)) do
      {n, _} -> n
      _ -> 0
    end
  end

  defp representative_message_id(messages) do
    messages |> Enum.max_by(&message_internal_ts/1) |> message_id()
  end

  defp parse_thread_group(messages) when is_list(messages) do
    sorted = Enum.sort_by(messages, &message_internal_ts/1, :asc)

    latest = Enum.max_by(sorted, &message_internal_ts/1)
    source = group_source(sorted)
    event_created_at = internal_ms_to_datetime(message_internal_ts(latest))

    # For sent threads, infer company from the recipient (`to`) rather than `from`.
    from_line =
      case source do
        "sent" -> msg_text_field(latest, :to)
        _ -> msg_text_field(latest, :from)
      end

    combined = %{
      subject: Enum.map_join(sorted, " \n ", &msg_text_field(&1, :subject)),
      snippet: Enum.map_join(sorted, "\n", &msg_text_field(&1, :snippet)),
      from: from_line
    }

    combined_parsed =
      EmailParser.parse(combined)
      |> EmailParser.normalize_identity(combined)

    combined_parsed =
      Map.put(combined_parsed, :confidence_score, EmailParser.confidence_score(combined))

    status = thread_status_rank_and_latest(sorted)

    combined_parsed
    |> Map.put(:status, status)
    |> Map.put(:source, source)
    |> Map.put(:event_created_at, event_created_at)
    |> Map.put(:last_email_subject, msg_text_field(latest, :subject))
    |> Map.put(:last_email_snippet, msg_text_field(latest, :snippet))
  end

  defp group_source(messages) do
    if Enum.any?(messages, &sent_message?/1), do: "sent", else: "gmail"
  end

  defp sent_message?(msg) do
    labels = Map.get(msg, :label_ids) || Map.get(msg, "labelIds") || []
    Enum.any?(labels, fn l -> to_string(l) == "SENT" end)
  end

  defp internal_ms_to_datetime(ms) when is_integer(ms) and ms > 0 do
    DateTime.from_unix!(div(ms, 1000))
  end

  defp internal_ms_to_datetime(_), do: DateTime.utc_now()

  defp msg_text_field(msg, key) when is_map(msg) do
    (Map.get(msg, key) || Map.get(msg, to_string(key)) || "")
    |> to_string()
    |> String.trim()
  end

  defp msg_text_field(_, _), do: ""

  defp thread_status_rank_and_latest(messages) do
    messages
    |> Enum.map(fn m -> {m, EmailParser.parse(m)} end)
    |> Enum.max_by(fn {m, p} ->
      {sync_status_rank(Map.get(p, :status, "applied")), message_internal_ts(m)}
    end)
    |> elem(1)
    |> Map.get(:status, "applied")
    |> to_string()
    |> String.trim()
  end

  defp upsert_gmail_group(user, gmail_thread_id, rep_email_id, parsed, job_index, thread_index) do
    cond do
      is_binary(gmail_thread_id) and gmail_thread_id != "" ->
        upsert_by_thread(user, gmail_thread_id, rep_email_id, parsed, job_index, thread_index)

      true ->
        upsert_by_job_key(user, rep_email_id, parsed, job_index, thread_index)
    end
  end

  defp upsert_by_thread(
         %User{id: user_id},
         tid,
         rep_email_id,
         parsed,
         job_index,
         thread_index
       ) do
    case {parsed.company, parsed.role} do
      {company, role}
      when is_binary(company) and company != "" and is_binary(role) and role != "" ->
        key = job_key(company, role)
        _new_status = Map.get(parsed, :status, "applied") |> to_string() |> String.trim()

        case Map.get(thread_index, tid) do
          %JobApplication{} = existing ->
            case update_thread_application(existing, parsed, rep_email_id) do
              {:ok, app} ->
                with {:ok, _ev} <- insert_event_from_parsed(app, parsed) do
                  {:ok, app} = refresh_status_from_events(app)
                  jidx = Map.put(job_index, key, app)
                  tidx = Map.put(thread_index, tid, app)
                  {:status_updated, app, jidx, tidx}
                else
                  {:error, %Ecto.Changeset{} = cs} ->
                    {:error, cs, job_index, thread_index}
                end

              {:error, cs} ->
                {:error, cs, job_index, thread_index}
            end

          nil ->
            # If we already have this {company, role} job (from fallback grouping),
            # attach the thread_id and continue on the same row rather than creating a duplicate.
            case Map.get(job_index, key) do
              %JobApplication{} = existing_job ->
                case existing_job.gmail_thread_id do
                  nil ->
                    case existing_job
                         |> JobApplication.changeset(%{
                           gmail_thread_id: tid,
                           email_id: rep_email_id,
                           confidence_score: Map.get(parsed, :confidence_score),
                           last_email_subject:
                             Map.get(parsed, :last_email_subject) ||
                               Map.get(parsed.source_lines, :subject),
                           last_email_snippet:
                             Map.get(parsed, :last_email_snippet) ||
                               Map.get(parsed.source_lines, :snippet)
                         })
                         |> Repo.update() do
                      {:ok, app} ->
                        with {:ok, _ev} <- insert_event_from_parsed(app, parsed) do
                          {:ok, app} = refresh_status_from_events(app)
                          jidx = Map.put(job_index, key, app)
                          tidx = Map.put(thread_index, tid, app)
                          {:status_updated, app, jidx, tidx}
                        else
                          {:error, %Ecto.Changeset{} = cs} ->
                            {:error, cs, job_index, thread_index}
                        end

                      {:error, %Ecto.Changeset{} = cs} ->
                        {:error, cs, job_index, thread_index}
                    end

                  _ ->
                    # Already linked to a thread_id (possibly different). Let dedupe merge later.
                    {:same_job_no_upgrade, job_index, thread_index}
                end

              nil ->
                raw_like = %{
                  subject: Map.get(parsed.source_lines, :subject) || "",
                  snippet: Map.get(parsed.source_lines, :snippet) || "",
                  from: Map.get(parsed.source_lines, :from) || ""
                }

                company = EmailParser.refine_company_display(company, raw_like)

                attrs = %{
                  user_id: user_id,
                  company: company,
                  role: role,
                  applied_date: parsed.applied_date,
                  source: Map.get(parsed, :source, "gmail"),
                  email_id: rep_email_id,
                  status: status_from_event_type(event_type_from_parsed(parsed)),
                  gmail_thread_id: tid,
                  application_type: EmailParser.classify_from_parsed(parsed),
                  confidence_score: Map.get(parsed, :confidence_score),
                  last_email_subject:
                    Map.get(parsed, :last_email_subject) || Map.get(parsed.source_lines, :subject),
                  last_email_snippet:
                    Map.get(parsed, :last_email_snippet) || Map.get(parsed.source_lines, :snippet)
                }

                %JobApplication{}
                |> JobApplication.changeset(attrs)
                |> Repo.insert()
                |> case do
                  {:ok, app} ->
                    with {:ok, _ev} <- insert_event_from_parsed(app, parsed) do
                      {:ok, app} = refresh_status_from_events(app)

                      {:inserted, app, Map.put(job_index, key, app),
                       Map.put(thread_index, tid, app)}
                    else
                      {:error, %Ecto.Changeset{} = cs} ->
                        {:error, cs, job_index, thread_index}
                    end

                  {:error, %Ecto.Changeset{} = cs} ->
                    if duplicate_insert?(cs) do
                      {:duplicate, job_index, thread_index}
                    else
                      {:error, cs, job_index, thread_index}
                    end
                end
            end
        end

      _ ->
        {:skipped_incomplete, job_index, thread_index}
    end
  end

  defp upsert_by_job_key(%User{id: user_id}, email_id, parsed, job_index, thread_index) do
    case {parsed.company, parsed.role} do
      {company, role}
      when is_binary(company) and company != "" and is_binary(role) and role != "" ->
        key = job_key(company, role)
        _new_status = Map.get(parsed, :status, "applied") |> to_string() |> String.trim()

        case Map.get(job_index, key) do
          %JobApplication{} = existing ->
            with {:ok, _ev} <- insert_event_from_parsed(existing, parsed),
                 {:ok, app} <- refresh_status_from_events(existing) do
              {:status_updated, app, Map.put(job_index, key, app), thread_index}
            else
              {:error, %Ecto.Changeset{} = cs} ->
                {:error, cs, job_index, thread_index}
            end

          nil ->
            raw_like = %{
              subject: Map.get(parsed.source_lines, :subject) || "",
              snippet: Map.get(parsed.source_lines, :snippet) || "",
              from: Map.get(parsed.source_lines, :from) || ""
            }

            company = EmailParser.refine_company_display(company, raw_like)

            attrs = %{
              user_id: user_id,
              company: company,
              role: role,
              applied_date: parsed.applied_date,
              source: Map.get(parsed, :source, "gmail"),
              email_id: email_id,
              status: status_from_event_type(event_type_from_parsed(parsed)),
              gmail_thread_id: nil,
              application_type: EmailParser.classify_from_parsed(parsed),
              confidence_score: Map.get(parsed, :confidence_score),
              last_email_subject: Map.get(parsed.source_lines, :subject),
              last_email_snippet: Map.get(parsed.source_lines, :snippet)
            }

            %JobApplication{}
            |> JobApplication.changeset(attrs)
            |> Repo.insert()
            |> case do
              {:ok, app} ->
                with {:ok, _ev} <- insert_event_from_parsed(app, parsed) do
                  {:ok, app} = refresh_status_from_events(app)
                  {:inserted, app, Map.put(job_index, key, app), thread_index}
                else
                  {:error, %Ecto.Changeset{} = cs} ->
                    {:error, cs, job_index, thread_index}
                end

              {:error, %Ecto.Changeset{} = cs} ->
                if duplicate_insert?(cs) do
                  {:duplicate, job_index, thread_index}
                else
                  {:error, cs, job_index, thread_index}
                end
            end
        end

      _ ->
        {:skipped_incomplete, job_index, thread_index}
    end
  end

  defp update_thread_application(%JobApplication{} = app, parsed, rep_email_id) do
    app
    |> JobApplication.changeset(%{
      email_id: rep_email_id,
      company: parsed.company,
      role: parsed.role,
      applied_date: parsed.applied_date,
      confidence_score: Map.get(parsed, :confidence_score),
      last_email_subject:
        Map.get(parsed, :last_email_subject) || Map.get(parsed.source_lines, :subject),
      last_email_snippet:
        Map.get(parsed, :last_email_snippet) || Map.get(parsed.source_lines, :snippet)
    })
    |> Repo.update()
  end

  defp update_application_status(%JobApplication{} = app, new_status) do
    app
    |> JobApplication.changeset(%{status: new_status})
    |> Repo.update()
  end

  defp insert_event_from_parsed(%JobApplication{} = app, parsed) do
    event_type = event_type_from_parsed(parsed)
    source = event_source_from_parsed(parsed)
    created_at = Map.get(parsed, :event_created_at) || DateTime.utc_now()

    %ApplicationEvent{}
    |> ApplicationEvent.changeset(%{
      application_id: app.id,
      event_type: event_type,
      source: source,
      created_at: created_at
    })
    |> Repo.insert(
      on_conflict: :nothing,
      conflict_target: [:application_id, :event_type, :source, :created_at]
    )
    |> case do
      {:ok, ev} -> {:ok, ev}
      {:error, %Ecto.Changeset{} = cs} -> {:error, cs}
    end
  end

  defp event_type_from_parsed(parsed) do
    case Map.get(parsed, :source) do
      "sent" ->
        "sent"

      _ ->
        Map.get(parsed, :status, "applied") |> to_string() |> String.downcase() |> String.trim()
    end
  end

  defp event_source_from_parsed(parsed) do
    # Requirements for events: source is gmail/manual. Treat "sent" as gmail.
    case Map.get(parsed, :source) do
      "manual" -> "manual"
      _ -> "gmail"
    end
  end

  defp status_from_event_type("sent"), do: "applied"
  defp status_from_event_type(other) when is_binary(other) and other != "", do: other
  defp status_from_event_type(_), do: "applied"

  defp refresh_status_from_events(%JobApplication{} = app) do
    events =
      from(e in ApplicationEvent,
        where: e.application_id == ^app.id,
        select: {e.event_type, e.created_at}
      )
      |> Repo.all()

    status =
      events
      |> Enum.max_by(
        fn {event_type, at} ->
          {sync_status_rank(status_from_event_type(to_string(event_type))),
           DateTime.to_unix(at, :microsecond)}
        end,
        fn -> {"applied", DateTime.utc_now()} end
      )
      |> elem(0)
      |> to_string()
      |> status_from_event_type()

    if app.status == status do
      {:ok, app}
    else
      update_application_status(app, status)
    end
  end

  defp duplicate_insert?(%Ecto.Changeset{errors: errors}) do
    Keyword.has_key?(errors, :email_id) or
      Keyword.has_key?(errors, :gmail_thread_id)
  end

  @doc """
  Inserts a manual application for `user_id` (binary id string).

  `attrs` are form-style string keys: `company`, `role`, `status`, `applied_date` (optional, ISO date).
  """
  def create_manual_application(user_id, attrs) when is_binary(user_id) do
    attrs =
      attrs
      |> Map.new(fn {k, v} -> {to_string(k), blank_to_nil(v)} end)
      |> Map.put("user_id", user_id)

    %JobApplication{}
    |> JobApplication.manual_changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, %JobApplication{} = app} ->
        # Create an initial manual event so status is event-derived going forward.
        event_type = Map.get(attrs, "status") || "applied"

        with {:ok, _} <-
               insert_manual_event(app, %{
                 "event_type" => event_type,
                 "created_at" => DateTime.utc_now()
               }),
             {:ok, app} <- refresh_status_from_events(app) do
          {:ok, app}
        end

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, cs}
    end
  end

  @doc """
  Inserts a manual event for an existing application owned by `user_id`.

  `attrs` supports string keys: `event_type`, optional `created_at` (DateTime).
  """
  def create_manual_event(user_id, application_id, attrs)
      when is_binary(user_id) and user_id != "" and is_binary(application_id) and
             application_id != "" and is_map(attrs) do
    with %JobApplication{} = app <-
           Repo.get_by(JobApplication, id: application_id, user_id: user_id),
         {:ok, ev} <- insert_manual_event(app, attrs),
         {:ok, _app} <- refresh_status_from_events(app) do
      {:ok, ev}
    else
      nil -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  def create_manual_event(_, _, _), do: {:error, :invalid}

  defp insert_manual_event(%JobApplication{} = app, attrs) do
    event_type =
      Map.get(attrs, "event_type") || Map.get(attrs, :event_type) || "applied"

    created_at =
      Map.get(attrs, "created_at") || Map.get(attrs, :created_at) || DateTime.utc_now()

    %ApplicationEvent{}
    |> ApplicationEvent.changeset(%{
      application_id: app.id,
      event_type: to_string(event_type) |> String.downcase() |> String.trim(),
      source: "manual",
      created_at: created_at
    })
    |> Repo.insert()
  end

  defp blank_to_nil(v) when v in [nil, ""], do: nil
  defp blank_to_nil(v), do: v

  @doc """
  Returns applications ordered by **highest confidence first** (when present),
  then **latest first** (`inserted_at` desc), then `applied_date` desc.

  Options:
  * `:user_id` — required for dashboard; when `nil`, returns `[]`.
  * `:status` — filter by exact status string, or `nil` for all.
  * `:min_confidence` — when set, keeps rows with `confidence_score >= min_confidence` **or** a
    `NULL` score (unknown confidence still passes the filter).
  * `:application_type` — defaults to `:seeker` (`real_application` + `maybe_application`, excludes
    `noise` / `job_alert` / `newsletter`). Pass `:all` for every type, or a string for one type.
  """
  def list_applications(opts \\ []) do
    user_id = Keyword.get(opts, :user_id)
    status = Keyword.get(opts, :status)
    min_confidence = Keyword.get(opts, :min_confidence)
    application_type = Keyword.get(opts, :application_type, :seeker)

    query =
      from(a in JobApplication,
        order_by: [
          desc_nulls_last: a.confidence_score,
          desc: a.inserted_at,
          desc_nulls_last: a.applied_date
        ]
      )

    query = scope_user_applications(query, user_id)

    query = scope_application_type(query, application_type)

    query =
      if is_binary(status) and status != "" do
        from(a in query, where: a.status == ^status)
      else
        query
      end

    query = scope_min_confidence(query, min_confidence)

    Repo.all(query)
  end

  @doc """
  Deduplicated **view** of raw rows: same rows as `list_applications/1`, grouped in memory.

  See `JobTracker.Applications.ApplicationGrouping.visible_groups/2`.
  """
  def visible_application_groups(apps, opts \\ []) when is_list(apps) do
    JobTracker.Applications.ApplicationGrouping.visible_groups(apps, opts)
  end

  @doc """
  Counts applications, optionally filtered by `:status` (same semantics as `list_applications/1`).

  `:user_id` — when `nil`, returns `0`.
  """
  def count_applications(opts \\ []) do
    user_id = Keyword.get(opts, :user_id)
    status = Keyword.get(opts, :status)
    min_confidence = Keyword.get(opts, :min_confidence)
    application_type = Keyword.get(opts, :application_type, :seeker)

    query = from(a in JobApplication, select: count(a.id))
    query = scope_user_applications(query, user_id)

    query = scope_application_type(query, application_type)

    query =
      if is_binary(status) and status != "" do
        from(a in query, where: a.status == ^status)
      else
        query
      end

    query = scope_min_confidence(query, min_confidence)

    Repo.one(query) || 0
  end

  @doc """
  Aggregate counts for the dashboard for the user (same `:application_type` filter as the table;
  status breakdowns are still per-status within that type).

  Returns `%{total: n, interviews: n, offers: n, rejections: n, assessments: n}`.

  Pass `:application_type` (default `:seeker`) or `:all` to match the table filter.
  """
  def dashboard_summary_counts(user_id, opts \\ []) do
    if is_binary(user_id) and user_id != "" do
      application_type = Keyword.get(opts, :application_type, :seeker)
      base = [user_id: user_id, application_type: application_type]

      %{
        total: count_applications(base),
        assessments: count_applications(base ++ [status: "assessment"]),
        interviews: count_applications(base ++ [status: "interview"]),
        offers: count_applications(base ++ [status: "offer"]),
        rejections: count_applications(base ++ [status: "rejected"])
      }
    else
      %{total: 0, assessments: 0, interviews: 0, offers: 0, rejections: 0}
    end
  end

  @doc """
  Coverage breakdown for the dashboard.

  Counts are scoped to the current dashboard view by accepting the same filter options as
  `list_applications/1` (e.g. `:status`, `:min_confidence`).

  Returns `%{gmail: x, manual: y}` where "gmail" includes both `source: "gmail"` and `source: "sent"`.
  """
  def dashboard_coverage_counts(user_id, opts \\ []) do
    if is_binary(user_id) and user_id != "" do
      status = Keyword.get(opts, :status)
      min_confidence = Keyword.get(opts, :min_confidence)
      application_type = Keyword.get(opts, :application_type, :seeker)

      base =
        from(a in JobApplication,
          where: a.user_id == ^user_id
        )

      base = scope_application_type(base, application_type)

      base =
        if is_binary(status) and status != "" do
          from(a in base, where: a.status == ^status)
        else
          base
        end

      base = scope_min_confidence(base, min_confidence)

      gmail =
        from(a in base, where: a.source in ["gmail", "sent"], select: count(a.id))
        |> Repo.one()
        |> case do
          nil -> 0
          n -> n
        end

      manual =
        from(a in base, where: a.source == "manual", select: count(a.id))
        |> Repo.one()
        |> case do
          nil -> 0
          n -> n
        end

      %{gmail: gmail, manual: manual}
    else
      %{gmail: 0, manual: 0}
    end
  end

  @doc """
  Promotes existing `noise` rows to `maybe_application` when the saved subject looks job-related.

  Intended as a **one-off backfill** after tightening the parser (matches common SQL ILIKE patterns).

  Returns `{:ok, count}` with the number of rows updated. Safe to run multiple times (only `noise`
  rows with a non-empty `last_email_subject` are considered).
  """
  def backfill_noise_to_maybe_from_subject(user_id)
      when is_binary(user_id) and user_id != "" do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    q =
      from(a in JobApplication,
        where: a.user_id == ^user_id,
        where: a.application_type == "noise",
        where: not is_nil(a.last_email_subject),
        where: a.last_email_subject != "",
        where:
          ilike(a.last_email_subject, "%apply%") or
            ilike(a.last_email_subject, "%application%") or
            ilike(a.last_email_subject, "%interview%") or
            ilike(a.last_email_subject, "%role%") or
            ilike(a.last_email_subject, "%position%")
      )

    {n, _} = Repo.update_all(q, set: [application_type: "maybe_application", updated_at: now])
    {:ok, n}
  end

  def backfill_noise_to_maybe_from_subject(_), do: {:ok, 0}

  @doc """
  Distinct non-nil status values for the given user, sorted alphabetically (for filters).
  """
  def distinct_statuses(opts \\ []) do
    user_id = Keyword.get(opts, :user_id)

    query =
      from(a in JobApplication,
        where: not is_nil(a.status) and a.status != "",
        select: a.status,
        distinct: true,
        order_by: [asc: a.status]
      )

    query = scope_user_applications(query, user_id)
    Repo.all(query)
  end

  defp scope_user_applications(query, user_id) when is_binary(user_id) and user_id != "" do
    from(a in query, where: a.user_id == ^user_id)
  end

  defp scope_user_applications(query, _) do
    from(a in query, where: false)
  end

  defp scope_min_confidence(query, min_confidence) when is_integer(min_confidence) do
    from(a in query,
      where: is_nil(a.confidence_score) or a.confidence_score >= ^min_confidence
    )
  end

  defp scope_min_confidence(query, _), do: query

  defp scope_application_type(query, :all), do: query

  defp scope_application_type(query, :seeker_debug) do
    from(a in query,
      where: a.application_type in ["real_application", "maybe_application", "noise"]
    )
  end

  defp scope_application_type(query, :seeker) do
    from(a in query, where: a.application_type in ["real_application", "maybe_application"])
  end

  defp scope_application_type(query, t) when is_binary(t) and t != "" do
    from(a in query, where: a.application_type == ^t)
  end

  defp scope_application_type(query, _) do
    from(a in query, where: a.application_type in ["real_application", "maybe_application"])
  end
end
