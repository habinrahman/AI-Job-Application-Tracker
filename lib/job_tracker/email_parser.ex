defmodule JobTracker.EmailParser do
  @moduledoc """
  Heuristic extraction of job-application fields from email headers and snippets.

  Accepts maps like those produced by `JobTracker.Gmail` (`:subject`, `:from`, `:snippet`)
  or string keys from JSON. Missing fields are treated as empty strings.

  ## Example

      iex> JobTracker.EmailParser.parse(%{
      ...>   from: "Acme Corp Careers <careers@acme.com>",
      ...>   subject: "Thank you for applying to Software Engineer",
      ...>   snippet: "We received your application on 03/15/2025. Reference #123."
      ...> })
      %{
        company: "Acme Corp Careers",
        role: "Software Engineer",
        applied_date: ~D[2025-03-15],
        status: "applied",
        source_lines: %{...}
      }

  """

  require Logger

  @type parsed :: %{
          company: String.t() | nil,
          role: String.t() | nil,
          applied_date: Date.t() | nil,
          status: String.t(),
          application_type: String.t(),
          source_lines: %{from: String.t(), subject: String.t(), snippet: String.t()}
        }

  @generic_from ~r/^(no[-_]?reply|notifications?|careers?|jobs?|talent|recruiting|hr|support|hello)(@|\s)/i

  @reject_subject_phrases [
    "job alert",
    "newsletter",
    "digest"
  ]

  # NOTE: We intentionally do NOT reject based on sender substrings like "linkedin".
  # Some real application updates arrive via linkedin mail.

  @accept_phrases [
    "thank you for applying",
    "thank you for your application",
    "we received your application",
    "application submitted",
    "your application for",
    "we regret to inform",
    "unfortunately",
    "shortlisted",
    "next round",
    "interview"
  ]

  @generic_negative_phrases [
    "opportunities",
    "recommended"
  ]

  @role_keywords [
    "role",
    "position",
    "opening",
    "opportunity"
  ]

  @interview_assessment_terms [
    "interview",
    "assessment",
    "assignment",
    "coding round",
    "online test",
    "technical evaluation",
    "test",
    "shortlisted",
    "next round"
  ]

  @strong_signals [
    "thank you for applying",
    "thank you for your application",
    "we received your application",
    "shortlisted",
    "interview",
    "assessment",
    "coding test",
    "assignment",
    "next round",
    "rejected",
    "unfortunately"
  ]

  @noise_phrases [
    "recommend",
    "connections",
    "people you may know",
    "digest",
    "community"
  ]

  # Strict interview: never treat as interview if body/subject matches (Task 2).
  # Avoid bare "news" — it appears inside "good news", "your application", etc.
  @interview_never_phrases [
    "review",
    "amazon",
    "newsletter",
    "weekly ai trends",
    "linkedin hiring pro",
    "people you may know",
    "recommendations",
    "copilot",
    "promo",
    "discount",
    "marketing",
    "chiku",
    "digest",
    "community",
    "breaking news",
    "daily news",
    "tech news",
    "industry news",
    "weekly news",
    "news update",
    "news digest"
  ]

  @interview_condition_a [
    "interview scheduled",
    "interview invitation",
    "schedule interview",
    "technical interview",
    "final interview",
    "invite you to interview",
    "next steps for your application",
    "assessment interview"
  ]

  @interview_condition_b [
    "recruiter",
    "hiring team",
    "talent acquisition",
    "we would like to",
    "your application"
  ]

  @interview_newsletter_host_suffixes ~w(
    mailchimp.com
    mailchimpapp.net
    list-manage.com
    beehiiv.com
    ck.page
    convertkit.com
    substack.com
    substack.email
    sendgrid.net
    customeriomail.com
  )

  # Subject-only cues that a message is about a concrete role / application flow, even when the
  # body looks like a listing digest (so we still prefer `maybe_application` over `job_alert` / `noise`).
  @strong_job_subject_substrings [
    "apply",
    "application",
    "role",
    "position",
    "interview",
    "assessment"
  ]

  # Force `noise` regardless of body text (transactional / social / job boards).
  @hard_block_domains [
    "linkedin.com",
    "quora.com",
    "substack.com",
    "groww.in",
    "amazon.in",
    "amazon.com",
    "glassdoor.com",
    "internshala.com",
    "naukri.com"
  ]

  @generic_mailbox_locals MapSet.new(~w(
    noreply no-reply donotreply mailer-daemon postmaster bounces bounce notifications
    alerts updates newsletter digest marketing sales support info help team
  ))

  @consumer_mail_domains [
    "gmail.com",
    "googlemail.com",
    "yahoo.com",
    "yahoo.co.uk",
    "hotmail.com",
    "outlook.com",
    "live.com",
    "msn.com",
    "icloud.com",
    "me.com",
    "proton.me",
    "protonmail.com",
    "pm.me",
    "aol.com",
    "zoho.com",
    "gmx.com",
    "yandex.com"
  ]

  @doc """
  Computes a confidence score (0-100) for "is this a job application email?".

  Scoring:

  - +40 strong application phrase
  - +20 contains role keyword
  - +20 sender domain looks like company
  - +10 contains interview/assessment terms
  - -30 contains "job alert" / "newsletter" / "digest"
  - -20 generic phrases like "opportunities", "recommended"

  For UI persistence, `parse/1` also stores `application_confidence/3` (structured boosts from
  extracted company/role plus this baseline).
  """
  def confidence_score(raw) when is_map(raw) do
    subject = norm(raw, :subject) |> String.downcase()
    snippet = norm(raw, :snippet) |> String.downcase()
    text = subject <> " " <> snippet

    score =
      0
      |> add_if(strong_application_phrase?(text), 40)
      |> add_if(Enum.any?(@role_keywords, &String.contains?(text, &1)), 20)
      |> add_if(sender_domain_looks_like_company?(raw), 20)
      |> add_if(Enum.any?(@interview_assessment_terms, &String.contains?(text, &1)), 10)
      |> add_if(Enum.any?(@reject_subject_phrases, &String.contains?(subject, &1)), -30)
      |> add_if(Enum.any?(@generic_negative_phrases, &String.contains?(text, &1)), -20)

    score
    |> max(0)
    |> min(100)
  end

  @doc false
  def application_confidence(raw, company, role) when is_map(raw) do
    legacy = confidence_score(raw)
    structured = structured_match_score(raw, company, role)
    floor = keyword_floor_score(raw)
    legacy |> max(structured) |> max(floor) |> min(100)
  end

  def application_confidence(_, _, _), do: 0

  @doc """
  True when the From line uses a generic notification local-part (`noreply@…`, `notifications@…`).

  Used to **skip** domain-derived company labels that would otherwise read as junk (`com`, …).
  """
  def generic_notification_from?(from_line) when is_binary(from_line),
    do: generic_mailbox_local_part?(from_line)

  def generic_notification_from?(_), do: false

  defp keyword_floor_score(raw) when is_map(raw) do
    subject = norm(raw, :subject) |> String.downcase()
    snippet = norm(raw, :snippet) |> String.downcase()
    text = subject <> " " <> snippet

    cond do
      apply_or_pipeline_cue?(text) -> 24
      strong_job_subject_signal?(subject) -> 20
      true -> 0
    end
  end

  defp generic_mailbox_local_part?(from_line) when is_binary(from_line) do
    case extract_local_part_from_from_line(from_line) do
      "" ->
        false

      loc ->
        loc = String.downcase(loc)

        MapSet.member?(@generic_mailbox_locals, loc) or
          String.starts_with?(loc, "noreply") or
          String.starts_with?(loc, "no-reply") or
          String.starts_with?(loc, "donotreply")
    end
  end

  defp generic_mailbox_local_part?(_), do: false

  defp extract_local_part_from_from_line(from_line) when is_binary(from_line) do
    cond do
      Regex.match?(~r/<[^>]+>/, from_line) ->
        case Regex.run(~r/<([^>@]+)@/i, from_line) do
          [_, local] -> String.trim(local)
          _ -> ""
        end

      true ->
        case Regex.run(~r/\b([A-Za-z0-9._+-]+)@/i, from_line) do
          [_, local] -> String.trim(local)
          _ -> ""
        end
    end
  end

  defp extract_local_part_from_from_line(_), do: ""

  defp structured_match_score(raw, company, role) when is_map(raw) do
    subject = norm(raw, :subject) |> String.downcase()
    snippet = norm(raw, :snippet) |> String.downcase()
    text = subject <> " " <> snippet
    sender = extract_sender_domain(raw)

    0
    |> add_if(usable_pick_company?(company, raw), 40)
    |> add_if(usable_pick_role?(role), 30)
    |> add_if(apply_or_pipeline_cue?(text), 20)
    |> add_if(company_like_sender?(sender), 10)
    |> max(0)
    |> min(100)
  end

  defp structured_match_score(_, _, _), do: 0

  defp usable_pick_company?(company, from) when is_binary(company) and is_binary(from) do
    present_min3?(company) and not bad_company?(company, from)
  end

  defp usable_pick_company?(_, _), do: false

  defp usable_pick_role?(role) when is_binary(role) do
    s = role |> String.trim()

    String.length(s) >= 4 and not Regex.match?(~r/^unknown(\s+role)?$/iu, s) and
      String.downcase(s) not in ["role", "position", "opening", "unknown", "unknown role"]
  end

  defp usable_pick_role?(_), do: false

  defp apply_or_pipeline_cue?(text) when is_binary(text) do
    String.contains?(text, "apply") or String.contains?(text, "application") or
      String.contains?(text, "interview") or String.contains?(text, "assessment") or
      String.contains?(text, "offer") or String.contains?(text, "shortlisted")
  end

  defp apply_or_pipeline_cue?(_), do: false

  defp junk_company_label?(company) when is_binary(company) do
    c = company |> String.trim() |> String.downcase()

    c in [
      "com",
      "org",
      "net",
      "io",
      "co",
      "candidates",
      "unknown",
      "unknown company",
      "glassdoor",
      "indeed",
      "linkedin",
      "workablemail",
      "workable"
    ] or String.contains?(c, "glassdoor") or String.contains?(c, "indeed") or
      String.contains?(c, "workablemail") or String.contains?(c, "workable")
  end

  defp junk_company_label?(_), do: true

  defp add_if(score, true, delta), do: score + delta
  defp add_if(score, false, _delta), do: score

  defp strong_application_phrase?(text) when is_binary(text) do
    Enum.any?(@accept_phrases, &String.contains?(text, &1))
  end

  @doc """
  Returns true if the email looks like a **real job application** (not alerts/newsletters).

  - subject
  - snippet
  - sender (`from`)
  """
  def job_related?(raw) when is_map(raw) do
    confidence_score(raw) >= 10
  end

  @doc """
  Returns true if the email contains a usable application identity.

  Requirements:
  - must extract **company OR role** (prefer both when possible)
  - reject if company looks like the user's name (personal gmail) or "gmail"
  """
  def has_company_or_role?(%{} = parsed, raw \\ %{}) do
    from = if is_map(raw), do: norm(raw, :from), else: ""

    company =
      parsed
      |> Map.get(:company)
      |> fill_company_from_domain(from)
      |> clean_company_value(from)

    role =
      parsed
      |> Map.get(:role)
      |> clean_role_value(from)

    has_company? = present_min3?(company) and not bad_company?(company, from)
    has_role? = present_min3?(role)

    has_company? or has_role?
  end

  @doc """
  Normalizes/cleans company+role and fills missing company from sender domain when possible.
  """
  def normalize_identity(%{} = parsed, raw \\ %{}) do
    from = if is_map(raw), do: norm(raw, :from), else: ""

    company =
      parsed
      |> Map.get(:company)
      |> fill_company_from_domain(from)
      |> clean_company_value(from)

    role =
      parsed
      |> Map.get(:role)
      |> clean_role_value(from)

    parsed
    |> Map.put(:company, company)
    |> Map.put(:role, role)
    |> Map.put(
      :confidence_score,
      if(is_map(raw), do: application_confidence(raw, company, role), else: nil)
    )
  end

  @doc """
  Returns `%{company:, role:, applied_date:, status:, source_lines:}`.

  `status` is inferred from subject and snippet (case-insensitive), first matching rule wins:

    * rejection phrases → `\"rejected\"`
    * interview scheduling cues → `\"interview\"`
    * contains \"assessment\" → `\"assessment\"`
    * otherwise → `\"applied\"`
  """
  # Intentionally no `@spec` here: RAW sync debug path needs to treat the return as
  # possibly `nil` / non-map without compiler "disjoint type" warnings.
  def parse(raw) when is_map(raw) do
    from = norm(raw, :from)
    subject = norm(raw, :subject)
    snippet = norm(raw, :snippet)

    company = pick_company(from, subject, snippet)
    role = pick_role(subject, snippet)

    parsed =
      %{
        company: company,
        role: role,
        applied_date: pick_applied_date(subject, snippet),
        status: pick_status(raw),
        source_lines: %{from: from, subject: subject, snippet: snippet},
        confidence_score: application_confidence(raw, company, role)
      }
      |> Map.put(:application_type, classify_email(raw))

    if System.get_env("JOB_TRACKER_PARSER_DEBUG") in ["1", "true"] do
      Logger.debug(
        "[parser] debug subject=#{String.slice(subject, 0, 120)} type=#{parsed.application_type} status=#{parsed.status}"
      )
    end

    parsed
  end

  def parse(_), do: nil

  @doc """
  Classifies a message map (`:subject`/`:snippet`/`:from` or string keys) into `application_type`.

  Uses `@hard_block_domains`, `@strong_signals`, `@noise_phrases`, `strong_job_subject_signal?/1`,
  `job_alert?` / `newsletter?`, then strict `real_application` / `maybe_application`.
  """
  def classify_email(msg) when is_map(msg) do
    subject_raw = norm(msg, :subject)
    snippet_raw = norm(msg, :snippet)
    subject = String.downcase(subject_raw)
    snippet = String.downcase(snippet_raw)
    text = subject <> " " <> snippet

    sender = extract_sender_domain(msg)

    type =
      cond do
        hard_blocked_sender?(sender) ->
          "noise"

        force_noise?(text) ->
          "noise"

        mass_market_recruiting_email?(sender, text) ->
          "job_alert"

        digest_promotional_listing?(subject, snippet) ->
          "job_alert"

        strong_job_subject_signal?(subject) ->
          "maybe_application"

        job_alert?(text) ->
          "job_alert"

        newsletter?(text) ->
          "newsletter"

        strict_real_application?(text, sender) ->
          "real_application"

        maybe_application?(text, sender) ->
          "maybe_application"

        true ->
          "noise"
      end

    Logger.info("[parser] classified=#{type} subject=#{String.slice(subject_raw, 0, 160)}")
    type
  end

  def classify_email(_), do: "noise"

  @doc false
  def classify_from_parsed(parsed) when is_map(parsed) do
    sl = Map.get(parsed, :source_lines) || %{}

    classify_email(%{
      "subject" => Map.get(sl, :subject) || Map.get(sl, "subject") || "",
      "snippet" => Map.get(sl, :snippet) || Map.get(sl, "snippet") || "",
      "from" => Map.get(sl, :from) || Map.get(sl, "from") || ""
    })
  end

  def classify_from_parsed(_), do: "noise"

  defp force_noise?(text) when is_binary(text) do
    t = String.downcase(text)

    Enum.any?(@noise_phrases, &String.contains?(t, &1)) or
      Enum.any?(@interview_never_phrases, &String.contains?(t, &1)) or
      bare_news_noise_token?(t)
  end

  defp force_noise?(_), do: false

  defp bare_news_noise_token?(t) when is_binary(t) do
    Regex.match?(~r/\bnews\b/i, t) and
      not String.contains?(t, "good news") and
      not String.contains?(t, "bad news") and
      not String.contains?(t, "your application")
  end

  defp bare_news_noise_token?(_), do: false

  defp strong_job_subject_signal?(subject) when is_binary(subject) and subject != "" do
    s = String.downcase(subject)
    Enum.any?(@strong_job_subject_substrings, &String.contains?(s, &1))
  end

  defp strong_job_subject_signal?(_), do: false

  defp hard_blocked_sender?(sender) when is_binary(sender) and sender != "" do
    s = String.downcase(sender)
    Enum.any?(@hard_block_domains, &String.contains?(s, &1))
  end

  defp hard_blocked_sender?(_), do: false

  defp strong_hiring_signal?(text) when is_binary(text) do
    Enum.any?(@strong_signals, &String.contains?(text, &1))
  end

  defp strong_hiring_signal?(_), do: false

  defp company_like_sender?(sender) when is_binary(sender) and sender != "" do
    s = String.downcase(String.trim(sender))

    cond do
      s == "" ->
        false

      not String.contains?(s, ".") ->
        false

      String.length(s) < 6 ->
        false

      Enum.any?(@consumer_mail_domains, &String.ends_with?(s, &1)) ->
        false

      Enum.any?(@hard_block_domains, &String.contains?(s, &1)) ->
        false

      true ->
        true
    end
  end

  defp company_like_sender?(_), do: false

  defp strict_real_application?(text, sender) when is_binary(text) and is_binary(sender) do
    strong_hiring_signal?(text) and company_like_sender?(sender)
  end

  defp strict_real_application?(_, _), do: false

  defp maybe_application?(text, sender) when is_binary(text) and is_binary(sender) do
    strong_hiring_signal?(text) and not company_like_sender?(sender)
  end

  defp maybe_application?(_, _), do: false

  defp job_alert?(text) when is_binary(text), do: career_digest_email?(text)
  defp job_alert?(_), do: false

  defp newsletter?(text) when is_binary(text), do: newsletter_like?(text)
  defp newsletter?(_), do: false

  # Job boards + obvious multi-listing copy (before strong single-role subject heuristics).
  defp mass_market_recruiting_email?(sender, text)
       when is_binary(sender) and is_binary(text) do
    s = String.downcase(sender)
    t = String.downcase(text)

    board_domain? =
      Enum.any?(
        ~w(
          glassdoor.com
          indeed.com
          indeed.net
          ziprecruiter.com
          simplyhired.com
          monster.com
          careerbuilder.com
          snagajob.com
          dice.com
        ),
        &String.contains?(s, &1)
      )

    bulk_copy? =
      Regex.match?(~r/\b\d{1,2}\s+jobs\b/, t) or
        Regex.match?(~r/\b\d{1,2}\s+new\s+jobs\b/, t) or
        String.contains?(t, "job digest") or
        String.contains?(t, "jobs for you") or
        String.contains?(t, "jobs you may be interested") or
        String.contains?(t, "more jobs") or
        String.contains?(t, "multiple roles") or
        String.contains?(t, "multiple openings") or
        String.contains?(t, "curated jobs") or
        (String.contains?(t, "apply now") and String.contains?(t, "roles") and
           String.contains?(t, " and "))

    board_domain? or bulk_copy? or
      (String.contains?(t, "glassdoor") and String.contains?(t, "job alert")) or
      (String.contains?(t, "indeed") and String.contains?(t, "job alert"))
  end

  defp mass_market_recruiting_email?(_, _), do: false

  # Multi-job / digest phrasing must beat `strong_job_subject_signal?` ("apply" in subject alone).
  defp digest_promotional_listing?(subject, snippet)
       when is_binary(subject) and is_binary(snippet) do
    t = String.downcase(subject) <> " " <> String.downcase(snippet)

    String.contains?(t, "and more jobs") or
      String.contains?(t, "more jobs for you") or
      String.contains?(t, "10 more jobs") or
      String.contains?(t, "jobs for you") or
      String.contains?(t, "job digest") or
      String.contains?(t, "weekly job") or
      String.contains?(t, "new jobs picked") or
      Regex.match?(~r/\b\d+\s+more\s+jobs\b/i, t)
  end

  defp digest_promotional_listing?(_, _), do: false

  @doc """
  True when strict interview rules pass (explicit phrases A+B, score ≥ 60, no sender/phrase blocks).

  Pass `from` when available so sender-domain blocks (Amazon, LinkedIn, Gmail, …) apply.
  """
  def detect_interview?(text, from \\ "") do
    t = text |> to_string() |> String.downcase()
    f = if is_binary(from), do: from, else: to_string(from || "")

    match?({:interview, _}, interview_verdict(t, f))
  end

  @doc """
  Normalizes a subject for collapsing duplicate interview rows (Re:/Fwd:, punctuation, case).
  """
  def interview_thread_dedupe_key(subject) when is_binary(subject) do
    subject
    |> strip_reply_prefix()
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}\s@-]+/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  def interview_thread_dedupe_key(_), do: ""

  @doc """
  True when subject/snippet matches a tight rejection template.
  """
  def detect_rejection?(text) when is_binary(text) do
    t = String.downcase(text)

    String.contains?(t, "unfortunately") or
      String.contains?(t, "not selected") or
      String.contains?(t, "regret to inform")
  end

  def detect_rejection?(_), do: false

  defp extract_sender_domain(msg) when is_map(msg) do
    from = norm(msg, :from)

    case Regex.run(~r/@([\w\.-]+)/, from) do
      [_, domain] -> String.downcase(domain)
      _ -> ""
    end
  end

  defp extract_sender_domain(_), do: ""

  @doc """
  Replaces generic sender labels (Gmail, LinkedIn, Quora, …) using domain / From patterns,
  otherwise returns `\"Unknown Company\"` — never skips persistence.
  """
  def refine_company_display(company, raw) when is_map(raw) do
    from = norm(raw, :from)
    subject = norm(raw, :subject)
    snippet = norm(raw, :snippet)

    base =
      case company do
        c when is_binary(c) -> c |> String.trim() |> String.slice(0, 200)
        _ -> ""
      end

    chosen =
      cond do
        base == "" or blocked_company_label?(base) ->
          company_from_domain(from) ||
            company_from_from_header(from) ||
            company_from_subject(subject) ||
            company_from_snippet(snippet) ||
            "Unknown Company"

        true ->
          base
      end

    chosen
    |> to_string()
    |> String.trim()
    |> String.slice(0, 200)
    |> then(fn c -> if blocked_company_label?(c), do: "Unknown Company", else: c end)
  end

  def refine_company_display(_, _), do: "Unknown Company"

  defp career_digest_email?(t) when is_binary(t) do
    Enum.any?(
      [
        "job alert",
        "jobs for you",
        "jobs you may be interested",
        "new jobs for",
        "recommended jobs",
        "positions you may like",
        "hiring now",
        "open roles at",
        "career opportunities at",
        "job digest",
        "weekly jobs",
        "jobs roundup",
        "jobs picked for you"
      ],
      &String.contains?(t, &1)
    )
  end

  defp newsletter_like?(t) when is_binary(t) do
    Enum.any?(
      [
        "unsubscribe",
        "email preferences",
        "view this email in your browser",
        "view in browser",
        "privacy policy",
        "you are receiving this email because"
      ],
      &String.contains?(t, &1)
    )
  end

  defp blocked_company_label?(c) when is_binary(c) do
    s = c |> String.trim() |> String.downcase()

    s == "info" or s == "accounts" or s == "com" or s == "candidates" or
      String.contains?(s, "gmail") or
      String.contains?(s, "linkedin") or
      String.contains?(s, "quora") or
      String.contains?(s, "google accounts") or
      String.contains?(s, "glassdoor") or
      String.contains?(s, "indeed") or
      String.contains?(s, "workablemail") or
      String.contains?(s, "workable")
  end

  defp blocked_company_label?(_), do: false

  # --- status (subject + snippet + from for interview gates) ---

  defp pick_status(raw) when is_map(raw) do
    subject_raw = norm(raw, :subject)
    snippet_raw = norm(raw, :snippet)
    from_raw = norm(raw, :from)
    text = String.downcase(subject_raw <> " " <> snippet_raw)
    subj_log = subject_raw |> String.replace("\n", " ") |> String.slice(0, 200)

    cond do
      detect_rejection?(text) ->
        Logger.info("[parser] interview_decision=rejected subject=#{subj_log}")
        "rejected"

      true ->
        case interview_verdict(text, from_raw) do
          {:interview, score} ->
            Logger.info(
              "[parser] interview_decision=interview score=#{score} subject=#{subj_log}"
            )

            "interview"

          {:not_interview, reason} ->
            {score, _} = interview_score_breakdown(text, from_raw)

            Logger.info(
              "[parser] interview_decision=#{reason} score=#{score} subject=#{subj_log}"
            )

            cond do
              String.contains?(text, "assessment") ->
                "assessment"

              true ->
                "applied"
            end
        end
    end
  end

  defp pick_status(_), do: "applied"

  @doc false
  def interview_verdict(text, from_line) when is_binary(text) and is_binary(from_line) do
    t = String.downcase(text)
    domain = sender_domain_from_from_line(from_line)
    blocked_sender? = interview_sender_blocked_for_interview?(domain, from_line)
    noise? = interview_hard_noise_phrase?(t)
    a? = interview_condition_a?(t)
    b? = interview_condition_b?(t)
    base = if(a?, do: 1, else: 0) * 50 + if(b?, do: 1, else: 0) * 30
    score = base - if(noise?, do: 70, else: 0)

    cond do
      blocked_sender? ->
        {:not_interview, :blocked_sender}

      noise? ->
        {:not_interview, :blocked_noise}

      a? and b? and score >= 60 ->
        {:interview, score}

      true ->
        {:not_interview, :insufficient}
    end
  end

  def interview_verdict(_, _), do: {:not_interview, :insufficient}

  defp interview_score_breakdown(text, from_line) when is_binary(text) and is_binary(from_line) do
    t = String.downcase(text)
    noise? = interview_hard_noise_phrase?(t)
    a? = interview_condition_a?(t)
    b? = interview_condition_b?(t)
    base = if(a?, do: 1, else: 0) * 50 + if(b?, do: 1, else: 0) * 30
    {base - if(noise?, do: 70, else: 0), {a?, b?, noise?}}
  end

  defp interview_score_breakdown(_, _), do: {0, {false, false, false}}

  defp interview_hard_noise_phrase?(text) when is_binary(text) do
    t = text
    Enum.any?(@interview_never_phrases, &String.contains?(t, &1)) or bare_news_noise_token?(t)
  end

  defp interview_hard_noise_phrase?(_), do: false

  defp interview_condition_a?(text) when is_binary(text) do
    Enum.any?(@interview_condition_a, &String.contains?(text, &1))
  end

  defp interview_condition_a?(_), do: false

  defp interview_condition_b?(text) when is_binary(text) do
    Enum.any?(@interview_condition_b, &String.contains?(text, &1))
  end

  defp interview_condition_b?(_), do: false

  defp interview_sender_blocked_for_interview?(domain, from_line)
       when is_binary(domain) and is_binary(from_line) do
    d = String.downcase(String.trim(domain))

    cond do
      d == "" ->
        false

      Regex.match?(~r/(^|\.)(amazon)\./i, d) or String.ends_with?(d, "amazon.com") or
        String.ends_with?(d, "amazon.co.uk") or String.ends_with?(d, "amazon.in") ->
        true

      String.contains?(d, "linkedin.") or String.ends_with?(d, "linkedin.com") ->
        true

      String.contains?(d, "quora.") or String.ends_with?(d, "quora.com") ->
        true

      String.contains?(d, "substack.") or String.ends_with?(d, "substack.com") ->
        true

      Enum.any?(@interview_newsletter_host_suffixes, &String.ends_with?(d, &1)) ->
        true

      gmail_interview_domain_blocked?(d, from_line) ->
        true

      true ->
        false
    end
  end

  defp interview_sender_blocked_for_interview?(_, _), do: false

  defp gmail_interview_domain_blocked?(d, from_line) when is_binary(d) and is_binary(from_line) do
    google? =
      String.ends_with?(d, "gmail.com") or String.ends_with?(d, "googlemail.com")

    if google? do
      not gmail_allowlisted_for_interview?(extract_full_email_from_from_line(from_line))
    else
      false
    end
  end

  defp gmail_interview_domain_blocked?(_, _), do: false

  defp gmail_allowlisted_for_interview?(addr) when is_binary(addr) do
    a = addr |> String.trim() |> String.downcase()
    a != "" and MapSet.member?(interview_gmail_allowlist_set(), a)
  end

  defp gmail_allowlisted_for_interview?(_), do: false

  defp interview_gmail_allowlist_set do
    case System.get_env("INTERVIEW_GMAIL_ALLOWLIST") do
      v when v in [nil, ""] ->
        MapSet.new()

      v ->
        v
        |> String.split(~r/[,\n;]+/, trim: true)
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
        |> Enum.reject(&(&1 == ""))
        |> MapSet.new()
    end
  end

  defp extract_full_email_from_from_line(from_line) when is_binary(from_line) do
    case Regex.run(~r/<\s*([^>\s]+@[^>\s]+)\s*>/i, from_line) do
      [_, e] ->
        e |> String.trim() |> String.downcase()

      _ ->
        case Regex.run(~r/\b([A-Za-z0-9._+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})\b/i, from_line) do
          [_, e] -> e |> String.trim() |> String.downcase()
          _ -> ""
        end
    end
  end

  defp extract_full_email_from_from_line(_), do: ""

  defp sender_domain_from_from_line(from_line) when is_binary(from_line) do
    case Regex.run(~r/@([\w.-]+)/, from_line) do
      [_, host] -> String.downcase(host)
      _ -> ""
    end
  end

  defp sender_domain_from_from_line(_), do: ""

  defp norm(m, key) when is_atom(key) do
    (Map.get(m, key) || Map.get(m, to_string(key)) || "")
    |> to_string()
    |> String.trim()
  end

  defp present_min3?(v) when is_binary(v), do: String.length(String.trim(v)) >= 3
  defp present_min3?(_), do: false

  defp clean_company_value(nil, _from), do: nil

  defp clean_company_value(company, from) when is_binary(company) do
    sender_name =
      from
      |> sender_display_name()
      |> String.trim()

    company
    |> scrub_common_words()
    |> scrub_user_name(sender_name)
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      s -> s
    end
  end

  defp clean_company_value(other, _from), do: other

  defp clean_role_value(nil, _from), do: nil

  defp clean_role_value(role, from) when is_binary(role) do
    sender_name =
      from
      |> sender_display_name()
      |> String.trim()

    role
    |> scrub_common_words()
    |> scrub_user_name(sender_name)
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      s -> s
    end
  end

  defp clean_role_value(other, _from), do: other

  defp scrub_common_words(s) when is_binary(s) do
    s
    |> String.replace(~r/\b(your|update|job)\b/iu, "")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp scrub_common_words(other), do: other

  defp scrub_user_name(s, ""), do: s

  defp scrub_user_name(s, user_name) when is_binary(s) and is_binary(user_name) do
    Regex.replace(~r/\b#{Regex.escape(user_name)}\b/iu, s, "")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp scrub_user_name(other, _), do: other

  defp fill_company_from_domain(nil, from) when is_binary(from) do
    company_from_domain(from)
  end

  defp fill_company_from_domain(company, _from), do: company

  defp sender_domain_looks_like_company?(raw) when is_map(raw) do
    from = norm(raw, :from)

    case company_from_domain(from) do
      nil ->
        false

      company ->
        c = company |> String.downcase() |> String.trim()

        # Don't accept generic/personal inboxes as "company"
        not String.contains?(c, "gmail") and
          not String.contains?(c, "google") and
          not String.contains?(c, "mail")
    end
  end

  defp sender_domain_looks_like_company?(_), do: false

  defp bad_company?(company, from) when is_binary(company) do
    c = company |> String.downcase() |> String.trim()
    from = to_string(from || "")
    from_lc = String.downcase(from)

    sender_name =
      from
      |> sender_display_name()
      |> String.downcase()
      |> String.trim()

    # common failure mode: personal gmail threads where "company" becomes the user's own name
    junk_company_label?(company) or
      c == "gmail" or
      String.contains?(c, "gmail") or
      (String.contains?(from_lc, "@gmail.com") and sender_name != "" and c == sender_name)
  end

  defp bad_company?(_, _), do: true

  defp sender_display_name(from) when is_binary(from) do
    cond do
      Regex.match?(~r/^"([^"]+)"\s*</, from) ->
        [_, name] = Regex.run(~r/^"([^"]+)"\s*</, from)
        name

      Regex.match?(~r/^([^<]+?)\s*</, from) ->
        [_, name] = Regex.run(~r/^([^<]+?)\s*</, from)
        String.trim(name)

      true ->
        ""
    end
  end

  defp sender_display_name(_), do: ""

  # --- company ---

  defp pick_company(from, subject, snippet) do
    # 1) subject ("at Citi", "Apply to Barclays") 2) sender display name 3) snippet 4) domain (trusted only)
    company_from_subject(subject) ||
      company_from_from_header(from) ||
      company_from_snippet(snippet) ||
      company_from_domain(from)
  end

  defp company_from_subject(subject) do
    subject = strip_reply_prefix(subject)

    patterns = [
      ~r/\bat\s+([A-Z][A-Za-z0-9&.''-]{1,50})\s*\.?\s*$/u,
      ~r/\bapply\s+now\s+to\s+([A-Z][A-Za-z0-9&.''-]{1,40})\b/u,
      ~r/\bapply\s+to\s+([A-Z][A-Za-z0-9&.''-]{1,40})\b/u,
      ~r/(?:application|applied)\s+for\s+.+?\bat\s+([\w&.'\s-]{2,80})\s*$/iu,
      ~r/thank you for (?:applying|your application).{0,80}?\bat\s+([\w&.'\s-]{2,60})\b/iu,
      ~r/your application (?:to|for)\s+(.+?)(?:\s+has been|\s+was|\s+is|\s*\.?\s*$)/iu,
      ~r/(?:application|applied)\s+to\s+(.+?)(?:\s+for\s+|\s*[-–]\s*|\s+position|\s*\.?\s*$)/iu,
      ~r/^(.+?)\s+(?:has received|received)\s+your\s+application/iu,
      ~r/^(.+?)\s*[-–|]\s*(?:application|applied|position)/iu
    ]

    Enum.find_value(patterns, fn re ->
      case Regex.run(re, subject, capture: :all_but_first) do
        [cap] -> cap |> clean_company_candidate()
        _ -> nil
      end
    end)
  end

  defp company_from_from_header(from) do
    case Regex.run(~r/^"([^"]+)"\s*</, from) do
      [_, name] ->
        maybe_company_name(name)

      _ ->
        case Regex.run(~r/^([^<]+?)\s*</, from) do
          [_, name] -> maybe_company_name(String.trim(name))
          _ -> nil
        end
    end
  end

  defp maybe_company_name(name) do
    n = String.trim(name)
    nl = String.downcase(n)

    cond do
      Regex.match?(@generic_from, nl) ->
        nil

      nl in ~w(candidates applicants job seeker jobseeker updates notifications alerts digest newsletter) ->
        nil

      String.contains?(nl, "candidate") and String.length(nl) <= 14 ->
        nil

      String.contains?(nl, "newsletter") or String.contains?(nl, "digest") ->
        nil

      true ->
        clean_company_candidate(n)
    end
  end

  defp company_from_domain(from) do
    if generic_mailbox_local_part?(from) do
      nil
    else
      host =
        case Regex.run(~r/@([a-z0-9.-]+)>/i, from) do
          [_, h] ->
            String.downcase(h)

          _ ->
            case Regex.run(~r/@([a-z0-9.-]+)\s*$/i, from) do
              [_, h] -> String.downcase(h)
              _ -> nil
            end
        end

      case host do
        nil ->
          nil

        h ->
          if Enum.any?(@consumer_mail_domains, &String.ends_with?(h, &1)) do
            nil
          else
            case domain_to_label(h) do
              nil -> nil
              l -> if junk_company_label?(l), do: nil, else: l
            end
          end
      end
    end
  end

  defp domain_to_label(host) when is_binary(host) and host != "" do
    parts =
      host
      |> String.downcase()
      |> String.split(".")
      |> Enum.reject(
        &(&1 in ~w(www mail email careers jobs apply greenhouse lever ashby icims myworkday))
      )

    label_part =
      cond do
        length(parts) >= 3 and Enum.take(parts, -2) == ["co", "uk"] ->
          Enum.at(parts, -3)

        length(parts) >= 2 and
            List.last(parts) in ~w(com org net io ai app dev edu gov in co uk us) ->
          Enum.at(parts, -2)

        length(parts) >= 1 ->
          List.last(parts)

        true ->
          nil
      end

    case label_part do
      nil ->
        nil

      part when part in ~w(com org net io co uk us in) ->
        nil

      part ->
        part |> String.replace(~r/[-_]/, " ") |> titleize_words()
    end
  end

  defp domain_to_label(_), do: nil

  defp company_from_snippet(snippet) do
    snippet
    |> String.slice(0, 400)
    |> then(fn s ->
      Enum.find_value(
        [
          ~r/(?:at|from|with)\s+([A-Z][A-Za-z0-9&.,'\s-]{2,40})\s+(?:for your|regarding your)/u,
          ~r/team at\s+([A-Z][A-Za-z0-9&.,'\s-]{2,40})\b/u
        ],
        fn re ->
          case Regex.run(re, s, capture: :all_but_first) do
            [cap] -> clean_company_candidate(cap)
            _ -> nil
          end
        end
      )
    end)
  end

  defp clean_company_candidate(str) do
    str
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.replace(~r/^(the|a|an)\s+/iu, "")
    |> String.slice(0, 120)
    |> case do
      "" -> nil
      s -> s
    end
  end

  defp titleize_words(s) do
    s
    |> String.split(~r/\s+/)
    |> Enum.map_join(" ", fn w ->
      if w == String.downcase(w) do
        w |> String.capitalize()
      else
        w
      end
    end)
  end

  # --- role ---

  defp pick_role(subject, snippet) do
    subject = strip_reply_prefix(subject)

    # "Apply to Barclays" style subjects are company-only; don't invent a role.
    if apply_to_company_only_subject?(subject) do
      nil
    else
      role_from_subject(subject) || role_from_snippet(snippet)
    end
  end

  defp apply_to_company_only_subject?(subject) when is_binary(subject) do
    s = subject |> String.trim()
    sl = String.downcase(s)

    (String.starts_with?(sl, "apply to ") or String.starts_with?(sl, "apply now to ")) and
      not Regex.match?(
        ~r/\\b(Software Engineer|Backend Engineer|Frontend Engineer|Full[\\s-]?Stack Engineer|DevOps Engineer|Data Analyst|Data Scientist|Product Manager|Business Analyst|Machine Learning Engineer|Site Reliability Engineer|QA Engineer|Cloud Engineer|Platform Engineer|Security Engineer|Software Developer|iOS Engineer|Android Engineer)\\b/i,
        s
      )
  end

  defp apply_to_company_only_subject?(_), do: false

  defp role_from_subject(subject) do
    patterns = [
      ~r/^((?:Senior|Staff|Principal|Lead|Junior|Associate)\s+)?(?:Software|Backend|Frontend|Full[\s-]?Stack|DevOps|Data|ML|Platform|Cloud|Mobile|iOS|Android|QA|Site\s+Reliability|Machine\s+Learning)\s+Engineer\b/iu,
      ~r/^((?:Senior|Staff|Principal|Lead|Junior)?\s*Data\s+Analyst|Product\s+Manager|Business\s+Analyst|Software\s+Developer)\b/iu,
      ~r/^(.{3,70}?)\s+at\s+[A-Z][A-Za-z0-9&.''-]{2,40}\s*$/u,
      ~r/for\s+the\s+role\s+of\s+(.+?)(?:\s+at\s+|\s*[-–]\s*|\s*\.?\s*$)/iu,
      ~r/(?:position|role)\s*(?:of|is|:)\s*(.+?)(?:\s+at\s+|\s*[-–]\s*|\s*\.?\s*$)/iu,
      ~r/\bposition\s*:\s*(.+?)(?:\s+at\s+|\s*[-–]\s*|\s*\.?\s*$)/iu,
      ~r/(?:application|applied)\s+for\s+(.+?)(?:\s+at\s+|\s*[-–]\s*|\s+position|\s*\.?\s*$)/iu,
      ~r/(?:applying|application)\s+to\s+(.+?)(?:\s+at\s+|\s*[-–]\s*|\s*\.?\s*$)/iu,
      ~r/thank you for (?:applying|your application)\s+to\s+(.+?)(?:\s*\.?\s*$)/iu,
      ~r/^(.+?)\s+application\b/iu,
      ~r/^Re:\s*(.+?)\s*[-–]\s*/iu
    ]

    Enum.find_value(patterns, fn re ->
      case Regex.run(re, subject, capture: :all_but_first) do
        [cap] -> cap |> clean_role()
        _ -> nil
      end
    end)
  end

  defp role_from_snippet(snippet) do
    snippet = String.slice(snippet, 0, 800)

    patterns = [
      ~r/for\s+the\s+role\s+of\s+([^\n.]{3,80})/iu,
      ~r/(?:position|role)\s*(?:of|is|:)\s*([^\n.]{3,80})/iu,
      ~r/\bposition\s*:\s*([^\n.]{3,80})/iu,
      ~r/(?:applied|application)\s+for\s+(?:the\s+)?([^\n.]{3,80})/iu,
      ~r/(?:opening|opportunity)\s+for\s+([^\n.]{3,80})/iu
    ]

    Enum.find_value(patterns, fn re ->
      case Regex.run(re, snippet, capture: :all_but_first) do
        [cap] -> clean_role(cap)
        _ -> nil
      end
    end)
  end

  @known_role_title_re ~r/\b(Software Engineer|Backend Engineer|Frontend Engineer|Full[\s-]?Stack Engineer|DevOps Engineer|Data Analyst|Data Scientist|Product Manager|Business Analyst|Machine Learning Engineer|Site Reliability Engineer|QA Engineer|Cloud Engineer|Platform Engineer|Security Engineer|Software Developer|iOS Engineer|Android Engineer)\b/i

  defp clean_role(str) do
    str
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.replace(~r/^(the|a|an)\s+/iu, "")
    |> extract_known_job_title_or_truncate()
  end

  defp extract_known_job_title_or_truncate(s) when is_binary(s) do
    case Regex.run(@known_role_title_re, s) do
      [match | _] ->
        String.trim(match)

      _ ->
        s
        |> String.slice(0, 72)
        |> String.trim()
        |> then(fn short ->
          cond do
            short == "" ->
              nil

            word_count(short) > 12 ->
              String.slice(short, 0, 48) |> String.trim()

            true ->
              short
          end
        end)
    end
  end

  defp extract_known_job_title_or_truncate(_), do: nil

  defp word_count(s) when is_binary(s),
    do: s |> String.split(~r/\s+/, trim: true) |> length()

  defp word_count(_), do: 0

  defp strip_reply_prefix(s) do
    s
    |> String.replace(~r/^\s*(re|fw|fwd)\s*:\s*/iu, "")
    |> String.trim()
  end

  # --- applied date ---

  defp pick_applied_date(subject, snippet) do
    text = subject <> " " <> snippet

    parse_iso_date(text) ||
      parse_us_slash(text) ||
      parse_month_name(text)
  end

  defp parse_iso_date(text) do
    case Regex.run(~r/\b(20\d{2})-(\d{2})-(\d{2})\b/, text) do
      [_, y, m, d] -> Date.from_iso8601!("#{y}-#{m}-#{d}")
      _ -> nil
    end
  end

  defp parse_us_slash(text) do
    case Regex.run(~r/\b(\d{1,2})\/(\d{1,2})\/((?:20|19)\d{2})\b/, text) do
      [_, mo, da, y] ->
        with {m, ""} <- Integer.parse(mo),
             {d, ""} <- Integer.parse(da),
             {yr, ""} <- Integer.parse(y),
             {:ok, date} <- Date.new(yr, m, d) do
          date
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @months %{
    "jan" => 1,
    "feb" => 2,
    "mar" => 3,
    "apr" => 4,
    "may" => 5,
    "jun" => 6,
    "jul" => 7,
    "aug" => 8,
    "sep" => 9,
    "oct" => 10,
    "nov" => 11,
    "dec" => 12
  }

  defp parse_month_name(text) do
    re =
      ~r/\b(january|february|march|april|may|june|july|august|september|october|november|december)\s+(\d{1,2}),?\s+(20\d{2}|19\d{2})\b/iu

    case Regex.run(re, text, capture: :all_but_first) do
      [mon, day, year] ->
        mon_key = mon |> String.downcase() |> String.slice(0, 3)

        case @months[mon_key] do
          nil ->
            nil

          month_num ->
            with {d, ""} <- Integer.parse(day),
                 {y, ""} <- Integer.parse(year),
                 {:ok, date} <- Date.new(y, month_num, d) do
              date
            else
              _ -> nil
            end
        end

      _ ->
        nil
    end
  end
end
