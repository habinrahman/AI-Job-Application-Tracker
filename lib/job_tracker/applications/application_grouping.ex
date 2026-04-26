defmodule JobTracker.Applications.ApplicationGrouping do
  @moduledoc """
  View-layer deduplication: groups raw `applications` rows by normalized company + role.

  Does not read or write the database — pass rows from `Applications.list_applications/1`.
  """

  @noise_role_fragments [
    "weekly",
    "digest",
    "newsletter",
    "news",
    "update",
    "cloud intelligence",
    "job alert",
    "opportunity for you",
    "builders program"
  ]

  @generic_company_tokens MapSet.new(~w(com eu us))

  @company_suffix_tokens MapSet.new(~w(
                            inc incorporated corp corporation co company ltd limited llc gmbh sarl ag sa bv nv oy
                            plc group holdings holding bank banking
                          ))

  @subdomain_prefixes MapSet.new(~w(
                          www mail m email mobile secure portal notifications noreply no-reply donotreply reply
                          careers jobs apply recruiting talent hr support help billing accounts team
                        ))

  @consumer_registrable_domains MapSet.new(~w(
                                    gmail.com googlemail.com yahoo.com yahoo.co.uk hotmail.com outlook.com live.com msn.com
                                    icloud.com me.com proton.me protonmail.com pm.me aol.com zoho.com gmx.com yandex.com
                                  ))

  # Longest / most specific first so e.g. "machine learning engineer" wins over "engineer".
  @job_title_regexes [
    ~r/\bmachine\s+learning\s+engineer\b/i,
    ~r/\bfull[\s-]?stack\s+developer\b/i,
    ~r/\bfull[\s-]?stack\s+engineer\b/i,
    ~r/\bsoftware\s+engineer\b/i,
    ~r/\bbackend\s+engineer\b/i,
    ~r/\bfrontend\s+engineer\b/i,
    ~r/\bbackend\s+developer\b/i,
    ~r/\bfrontend\s+developer\b/i,
    ~r/\bdevops\s+engineer\b/i,
    ~r/\bdata\s+analyst\b/i,
    ~r/\bcloud\s+engineer\b/i,
    ~r/\bdata\s+scientist\b/i,
    ~r/\bproduct\s+manager\b/i,
    ~r/\bprogram\s+manager\b/i,
    ~r/\bengineering\s+manager\b/i,
    ~r/\bsecurity\s+engineer\b/i,
    ~r/\bqa\s+engineer\b/i,
    ~r/\btech\s+lead\b/i,
    ~r/\bsite\s+reliability\s+engineer\b/i,
    ~r/\bplatform\s+engineer\b/i
  ]

  @fallback_subject_reject [
    "thank you",
    "your",
    "update",
    "newsletter",
    "program",
    "opportunity",
    "general",
    "weekly",
    "digest",
    "cloud intelligence",
    "job alert"
  ]

  @hay_marketing_fragments [
    "weekly",
    "digest",
    "newsletter",
    "job alert",
    "cloud intelligence"
  ]

  # If no **regex** job title matched, hide grouped rows whose text still looks like courses/news/community spam.
  @strict_non_job_role_fragments [
    "program",
    "course",
    "newsletter",
    "weekly",
    "mim",
    "training",
    "community",
    "cloud intelligence"
  ]

  # Dashboard display priority (higher wins for `latest_status`).
  @status_rank %{
    "offer" => 50,
    "accepted" => 50,
    "interview" => 40,
    "assessment" => 30,
    "take_home" => 30,
    "applied" => 20,
    "screening" => 20,
    "rejected" => 10,
    "withdrawn" => 10
  }

  @doc """
  Lowercase, strip punctuation, collapse whitespace.

  Used as a building block for grouping + display normalization.
  """
  def normalize_field(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^[:alnum:]]+/u, " ")
    |> String.split()
    |> Enum.join(" ")
    |> String.trim()
  end

  def normalize_field(value), do: value |> to_string() |> normalize_field()

  @doc """
  Cleaned company label for grouping. Returns `nil` for garbage.
  """
  def clean_company(value) do
    v =
      value
      |> to_display()
      |> normalize_field()

    cond do
      v in ["", "unknown company"] ->
        nil

      String.length(v) < 3 ->
        nil

      MapSet.member?(@generic_company_tokens, v) ->
        nil

      true ->
        cleaned =
          v
          |> String.split()
          |> Enum.reject(&MapSet.member?(@company_suffix_tokens, &1))
          |> Enum.join(" ")
          |> String.trim()

        cond do
          cleaned == "" -> nil
          String.length(cleaned) < 3 -> nil
          true -> cleaned
        end
    end
  end

  @doc """
  Derives a company token from an email domain host (e.g. `barclays.com` → `barclays`).

  - Ignores consumer mail hosts (`gmail.com`, …)
  - Handles common `co.uk` style registrable domains
  - Strips digits from the derived label (per product rules)
  """
  def company_from_domain_host(host) when is_binary(host) do
    host = host |> String.trim() |> String.downcase()

    parts =
      host
      |> String.split(".")
      |> Enum.reject(&(&1 == ""))

    parts = drop_leading_subdomains(parts)

    cond do
      parts == [] ->
        nil

      MapSet.member?(@consumer_registrable_domains, Enum.join(parts, ".")) ->
        nil

      true ->
        brand = registrable_label(parts)

        cond do
          is_nil(brand) or brand == "" ->
            nil

          MapSet.member?(@generic_company_tokens, brand) ->
            nil

          consumer_brand?(brand) ->
            nil

          true ->
            brand
            |> String.replace(~r/\d+/u, "")
            |> String.replace(~r/[-_]+/u, " ")
            |> String.replace(~r/\s+/u, " ")
            |> String.trim()
            |> then(fn s ->
              cond do
                s == "" -> nil
                String.length(s) < 3 -> nil
                true -> s
              end
            end)
        end
    end
  end

  defp consumer_brand?(brand) do
    brand in ~w(
      gmail googlemail yahoo hotmail outlook live msn icloud protonmail proton zoho aol gmx yandex google
    )
  end

  defp drop_leading_subdomains(parts) do
    Enum.drop_while(parts, &MapSet.member?(@subdomain_prefixes, &1))
  end

  defp registrable_label(parts) do
    cond do
      length(parts) >= 3 and Enum.take(parts, -2) == ["co", "uk"] ->
        Enum.at(parts, -3)

      length(parts) >= 3 and Enum.take(parts, -2) == ["co", "jp"] ->
        Enum.at(parts, -3)

      length(parts) >= 2 ->
        Enum.at(parts, -2)

      true ->
        List.last(parts)
    end
  end

  @doc """
  Extracts a canonical job title from **subject + snippet** (not the stored `role` column).

  Returns a normalized lowercase string (suitable for grouping keys), or `nil`.
  """
  def extract_job_role(subject, snippet) do
    subject
    |> extract_job_role_parts(snippet)
    |> elem(0)
  end

  @doc false
  def extract_job_role_parts(subject, snippet) do
    hay = hay_from_subject_snippet(subject, snippet)

    case first_job_title_match(hay) do
      nil ->
        case fallback_subject_role(subject) do
          nil -> {nil, :none}
          x -> {x, :fallback}
        end

      m ->
        case normalize_field(m) do
          "" ->
            case fallback_subject_role(subject) do
              nil -> {nil, :none}
              x -> {x, :fallback}
            end

          x ->
            {x, :regex}
        end
    end
  end

  @doc false
  def extract_job_role_from_app(%{} = app) do
    extract_job_role(
      Map.get(app, :last_email_subject) || Map.get(app, "last_email_subject"),
      Map.get(app, :last_email_snippet) || Map.get(app, "last_email_snippet")
    )
  end

  @doc false
  def extract_job_role_parts_from_app(%{} = app) do
    extract_job_role_parts(
      Map.get(app, :last_email_subject) || Map.get(app, "last_email_subject"),
      Map.get(app, :last_email_snippet) || Map.get(app, "last_email_snippet")
    )
  end

  defp hay_from_subject_snippet(subject, snippet) do
    [subject, snippet]
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  defp first_job_title_match(hay) when is_binary(hay) and hay != "" do
    matches =
      @job_title_regexes
      |> Enum.flat_map(fn re ->
        case Regex.run(re, hay) do
          [full | _] -> [full]
          _ -> []
        end
      end)

    case matches do
      [] -> nil
      ms -> Enum.max_by(ms, &String.length/1)
    end
  end

  defp first_job_title_match(_), do: nil

  defp fallback_subject_role(subject) do
    s =
      subject
      |> to_string()
      |> String.trim()
      |> String.slice(0, 120)
      |> String.replace(~r/^\s*(re|fwd|fw)\s*:\s*/iu, "")
      |> String.replace(~r/^\s*update\s*:\s*/iu, "")
      |> String.replace(~r/^\s*your\s+/iu, "")
      |> String.replace(~r/^[\p{L}\p{N}\s\.'’\-]{1,48},\s*/u, "")
      |> String.trim()

    cond do
      s == "" ->
        nil

      subject_contains_reject?(s) ->
        nil

      true ->
        case normalize_field(s) do
          "" -> nil
          x -> x
        end
    end
  end

  defp subject_contains_reject?(s) when is_binary(s) do
    t = String.downcase(s)
    Enum.any?(@fallback_subject_reject, &String.contains?(t, &1))
  end

  defp role_display_from_canonical(nil), do: "Unknown Role"

  defp role_display_from_canonical(role) when is_binary(role) do
    role
    |> String.split()
    |> Enum.map(&String.capitalize/1)
    |> Enum.join(" ")
  end

  @doc """
  Fallback: extract company from the first usable email domain in stored subject/snippet.

  Note: `applications` does not persist the raw `from` header, so this is best-effort.
  """
  def extract_from_email_domain(%{} = app) do
    hay =
      [
        Map.get(app, :last_email_subject),
        Map.get(app, :last_email_snippet)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)
      |> Enum.join(" ")

    hay
    |> extract_domains_from_text()
    |> Enum.uniq()
    |> Enum.find_value(fn host ->
      case company_from_domain_host(host) do
        nil -> nil
        label -> label
      end
    end)
  end

  defp extract_domains_from_text(hay) when is_binary(hay) do
    ~r/[\w.%+-]+@([\w.-]+\.[a-z]{2,})/iu
    |> Regex.scan(hay)
    |> Enum.map(fn [_full, domain] -> domain end)
  end

  @doc """
  Group key (view-layer dedupe):

  `clean_company(company) || extract_from_email_domain(app)` +
  `extract_job_role(subject, snippet) || "unknown role"`.
  """
  def group_key_for(%{} = app) do
    company =
      clean_company(Map.get(app, :company) || Map.get(app, "company")) ||
        extract_from_email_domain(app) ||
        ""

    role =
      extract_job_role_from_app(app) ||
        "unknown role"

    normalize_field(company) <> "::" <> normalize_field(role)
  end

  @doc """
  Deterministic short id for DOM / events (hex, URL-safe).
  """
  def group_dom_id(group_key) when is_binary(group_key) do
    :crypto.hash(:sha256, group_key)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  @doc """
  Insight-card counts derived from grouped rows (matches grouped dashboard semantics).
  """
  def dashboard_summary_counts(groups) when is_list(groups) do
    %{
      total: length(groups),
      assessments: Enum.count(groups, fn g -> g.latest_status == "assessment" end),
      interviews: Enum.count(groups, fn g -> g.latest_status == "interview" end),
      offers: Enum.count(groups, fn g -> g.latest_status in ["offer", "accepted"] end),
      rejections: Enum.count(groups, fn g -> g.latest_status == "rejected" end)
    }
  end

  @doc """
  Groups applications, drops view-level noise, optional `status` filter on `latest_status`.

  Each group is a map:

    * `:group_id`, `:group_key`
    * `:company`, `:role` — cleaned / inferred for display
    * `:emails_count`
    * `:latest_status` — max by `offer > interview > assessment > applied > rejected`
    * `:max_confidence` — max non-nil score in the group
    * `:primary_updated_at` — newest `updated_at` in the group (for sorting)
    * `:representative_id` — id of newest row (deep link)
    * `:timeline` — list of maps, newest first (all rows as “events”)
  """
  def visible_groups(apps, opts \\ []) when is_list(apps) do
    status = Keyword.get(opts, :status)

    apps
    |> Enum.reject(&(Map.get(&1, :application_type) == "noise"))
    |> Enum.group_by(&group_key_for/1)
    |> Enum.map(fn {key, members} -> build_group(key, members) end)
    |> Enum.reject(&noise_group?/1)
    |> then(fn groups ->
      if is_binary(status) and status != "" do
        Enum.filter(groups, fn g -> g.latest_status == status end)
      else
        groups
      end
    end)
    |> Enum.sort_by(& &1.primary_updated_at, {:desc, DateTime})
  end

  defp build_group(group_key, members) when is_list(members) and members != [] do
    latest_status = winning_status(members)
    newest = newest_member(members)
    rep_id = newest.id

    company =
      clean_company(newest.company) ||
        extract_from_email_domain(newest) ||
        nil

    {role_canon, job_title_match} = extract_job_role_parts_from_app(newest)
    role = role_display_from_canonical(role_canon)

    timeline =
      members
      |> Enum.sort_by(&member_sort_us/1, :desc)
      |> Enum.map(&timeline_entry/1)

    max_conf =
      members
      |> Enum.map(&Map.get(&1, :confidence_score))
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> nil
        xs -> Enum.max(xs)
      end

    %{
      group_id: group_dom_id(group_key),
      group_key: group_key,
      company: company,
      role: role,
      role_canonical: role_canon,
      job_title_match: job_title_match,
      noise_hay: hay_for_noise_scan(newest),
      emails_count: length(members),
      latest_status: latest_status,
      max_confidence: max_conf,
      primary_updated_at: primary_dt(newest),
      representative_id: rep_id,
      representative_source: to_string(newest.source || ""),
      representative_job_source:
        case Map.get(newest, :job_source) do
          nil -> ""
          x -> x |> to_string() |> String.trim()
        end,
      timeline: timeline
    }
  end

  defp to_display(nil), do: ""
  defp to_display(v), do: v |> to_string() |> String.trim()

  defp hay_for_noise_scan(%{} = app) do
    [Map.get(app, :last_email_subject), Map.get(app, :last_email_snippet)]
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  defp hay_marketing_noise?(hay) when is_binary(hay) do
    t = String.downcase(hay)
    Enum.any?(@hay_marketing_fragments, &String.contains?(t, &1))
  end

  defp hay_marketing_noise?(_), do: false

  defp timeline_entry(app) do
    %{
      id: app.id,
      status: app.status,
      source: app.source,
      job_source: Map.get(app, :job_source),
      application_type: Map.get(app, :application_type),
      inserted_at: app.inserted_at,
      updated_at: app.updated_at,
      subject: Map.get(app, :last_email_subject),
      snippet: Map.get(app, :last_email_snippet),
      confidence_score: Map.get(app, :confidence_score)
    }
  end

  defp newest_member(members) do
    Enum.max_by(members, &member_sort_us/1, fn -> hd(members) end)
  end

  defp member_sort_us(%{updated_at: %DateTime{} = dt}), do: DateTime.to_unix(dt, :microsecond)
  defp member_sort_us(%{inserted_at: %DateTime{} = dt}), do: DateTime.to_unix(dt, :microsecond)
  defp member_sort_us(_), do: 0

  defp primary_dt(%{updated_at: %DateTime{} = dt}), do: dt
  defp primary_dt(%{inserted_at: %DateTime{} = dt}), do: dt
  defp primary_dt(_), do: ~U[1970-01-01 00:00:00Z]

  defp winning_status(members) do
    Enum.reduce(members, "applied", fn app, acc ->
      s = status_string(app)
      if status_rank(s) > status_rank(acc), do: s, else: acc
    end)
  end

  defp status_string(app) do
    (Map.get(app, :status) || "applied")
    |> to_string()
    |> String.downcase()
    |> String.trim()
    |> case do
      "" -> "applied"
      s -> s
    end
  end

  defp status_rank(status) when is_binary(status) do
    Map.get(@status_rank, status, 15)
  end

  @doc false
  def noise_group?(%{company: company, role: role} = g) do
    c = company |> to_display() |> String.downcase()
    r = role |> to_display() |> String.downcase()

    cond do
      hay_marketing_noise?(Map.get(g, :noise_hay)) ->
        true

      strict_non_job_group?(g) ->
        true

      role_marketing_noise?(r) ->
        true

      company_missing?(c) and (r == "" or role_generic?(r)) ->
        true

      true ->
        false
    end
  end

  defp strict_non_job_group?(g) do
    match = Map.get(g, :job_title_match)

    if match == :regex do
      false
    else
      bucket =
        [Map.get(g, :noise_hay), Map.get(g, :role_canonical)]
        |> Enum.map(&to_string/1)
        |> Enum.join(" ")
        |> String.downcase()

      Enum.any?(@strict_non_job_role_fragments, &String.contains?(bucket, &1))
    end
  end

  defp company_missing?(c), do: c in ["", "unknown company"]

  defp role_marketing_noise?(r) do
    Enum.any?(@noise_role_fragments, &String.contains?(r, &1))
  end

  defp role_generic?(r) do
    r in [
      "update",
      "newsletter",
      "digest",
      "weekly",
      "jobs",
      "job alert",
      "applied",
      "role",
      "position",
      "unknown role"
    ] or
      String.length(r) < 3
  end
end
