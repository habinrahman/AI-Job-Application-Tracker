defmodule JobTracker.ApplicationGroupingTest do
  use ExUnit.Case, async: true

  alias JobTracker.Applications.Application
  alias JobTracker.Applications.ApplicationGrouping

  defp app(attrs) do
    now = ~U[2026-04-01 12:00:00Z]

    defaults = %{
      id: attrs[:id] || Ecto.UUID.generate(),
      company: "Acme",
      role: "Engineer",
      status: "applied",
      source: "gmail",
      job_source: nil,
      application_type: "real_application",
      confidence_score: 50,
      last_email_subject: "Software Engineer opening",
      last_email_snippet: "Apply today",
      inserted_at: now,
      updated_at: now
    }

    struct!(Application, Map.merge(defaults, attrs))
  end

  test "normalize_field collapses punctuation and case" do
    assert ApplicationGrouping.normalize_field("  Acme,  Corp!!!  ") == "acme corp"
  end

  test "group_key_for uses subject/snippet job title, not stored role" do
    a =
      app(%{
        company: "Acme!",
        role: "IGNORED_SUBJECT_JUNK",
        last_email_subject: "Re: Backend Engineer — next steps",
        last_email_snippet: "Thanks"
      })

    assert ApplicationGrouping.group_key_for(a) == "acme::backend engineer"
  end

  test "visible_groups merges duplicate company+role and counts emails" do
    a1 =
      app(%{
        id: "11111111-1111-1111-1111-111111111111",
        updated_at: ~U[2026-04-02 12:00:00Z],
        last_email_subject: "Data Analyst role",
        last_email_snippet: "A"
      })

    a2 =
      app(%{
        id: "22222222-2222-2222-2222-222222222222",
        updated_at: ~U[2026-04-03 12:00:00Z],
        last_email_subject: "Re: Data Analyst role",
        last_email_snippet: "B"
      })

    [g] = ApplicationGrouping.visible_groups([a1, a2])
    assert g.emails_count == 2
    assert g.representative_id == a2.id
    assert g.role == "Data Analyst"
  end

  test "latest_status picks offer over rejected" do
    a1 =
      app(%{
        status: "rejected",
        updated_at: ~U[2026-04-01 12:00:00Z],
        last_email_subject: "DevOps Engineer",
        last_email_snippet: "x"
      })

    a2 =
      app(%{
        status: "offer",
        updated_at: ~U[2026-04-02 12:00:00Z],
        last_email_subject: "DevOps Engineer",
        last_email_snippet: "y"
      })

    [g] = ApplicationGrouping.visible_groups([a1, a2])
    assert g.latest_status == "offer"
  end

  test "latest_status picks interview over applied" do
    a1 =
      app(%{
        status: "applied",
        last_email_subject: "Cloud Engineer",
        last_email_snippet: "x"
      })

    a2 =
      app(%{
        status: "interview",
        last_email_subject: "Cloud Engineer",
        last_email_snippet: "y"
      })

    [g] = ApplicationGrouping.visible_groups([a1, a2])
    assert g.latest_status == "interview"
  end

  test "hides unknown company groups with marketing hay" do
    a =
      app(%{
        company: "Unknown Company",
        role: "x",
        last_email_subject: "Weekly digest",
        last_email_snippet: "Unsubscribe"
      })

    assert ApplicationGrouping.visible_groups([a]) == []
  end

  test "hides digest-like subject/snippet" do
    a =
      app(%{
        company: "Acme",
        role: "ignored",
        last_email_subject: "Weekly digest picks",
        last_email_snippet: "Top stories"
      })

    assert ApplicationGrouping.visible_groups([a]) == []
  end

  test "optional status filter on latest_status" do
    a1 =
      app(%{
        company: "Beta",
        status: "interview",
        last_email_subject: "Product Manager interview",
        last_email_snippet: "See you soon"
      })

    a2 =
      app(%{
        company: "Gamma",
        status: "applied",
        last_email_subject: "Machine Learning Engineer role",
        last_email_snippet: "Hello"
      })

    all = ApplicationGrouping.visible_groups([a1, a2], status: nil)
    assert length(all) == 2

    int = ApplicationGrouping.visible_groups([a1, a2], status: "interview")
    assert length(int) == 1
    assert String.downcase(hd(int).company) == "beta"
  end

  test "company_from_domain_host extracts registrable label (not TLD)" do
    assert ApplicationGrouping.company_from_domain_host("barclays.com") == "barclays"
    assert ApplicationGrouping.company_from_domain_host("noreply.barclays.com") == "barclays"
    assert ApplicationGrouping.company_from_domain_host("gmail.com") == nil
  end

  test "extract_from_email_domain prefers real corporate domains in subject/snippet" do
    a =
      app(%{
        company: "Unknown Company",
        role: "Update",
        last_email_subject: "Hello",
        last_email_snippet: "Please reply to careers@barclays.com for next steps."
      })

    assert ApplicationGrouping.extract_from_email_domain(a) == "barclays"
  end

  test "extract_job_role prefers regex title in subject+snippet" do
    assert ApplicationGrouping.extract_job_role(
             "Re: Your Software Engineer application",
             "We received your note"
           ) == "software engineer"
  end

  test "extract_job_role rejects thank-you style subjects on fallback" do
    assert ApplicationGrouping.extract_job_role(
             "Thank you for applying at Teciem",
             "snippet"
           ) == nil
  end

  test "hides grouped row when hay looks non-job and no regex title matched" do
    a =
      app(%{
        company: "Acme",
        last_email_subject: "Join our community training",
        last_email_snippet: "Next cohort opens soon"
      })

    assert ApplicationGrouping.visible_groups([a]) == []
  end

  test "keeps row when regex title matches even if hay mentions community" do
    a =
      app(%{
        company: "Acme",
        last_email_subject: "Software Engineer — community onboarding",
        last_email_snippet: "Welcome"
      })

    assert length(ApplicationGrouping.visible_groups([a])) == 1
  end

  test "dashboard_summary_counts uses grouped latest_status" do
    g1 = %{latest_status: "interview"}
    g2 = %{latest_status: "offer"}
    g3 = %{latest_status: "rejected"}

    assert ApplicationGrouping.dashboard_summary_counts([g1, g2, g3]) == %{
             total: 3,
             interviews: 1,
             offers: 1,
             rejections: 1,
             assessments: 0
           }
  end
end
