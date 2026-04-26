defmodule JobTracker.EmailParserTest do
  use ExUnit.Case, async: true

  alias JobTracker.EmailParser

  test "parses thank-you style subject, from display name, and US date in snippet" do
    r =
      EmailParser.parse(%{
        from: "Acme Corp Careers <careers@acme.com>",
        subject: "Thank you for applying to Software Engineer",
        snippet: "We received your application on 03/15/2025. Reference #123."
      })

    assert r.company == "Acme Corp Careers"
    assert r.role == "Software Engineer"
    assert r.applied_date == ~D[2025-03-15]
    assert r.status == "applied"
    assert r.source_lines.subject == "Thank you for applying to Software Engineer"
    assert r.application_type == "real_application"
  end

  test "parses ISO date and company from application-for subject" do
    r =
      EmailParser.parse(%{
        from: "jobs@example.com",
        subject: "Application for Staff Engineer at ExampleCo",
        snippet: "Submitted 2025-01-02 via portal."
      })

    assert r.company == "ExampleCo"
    assert r.role == "Staff Engineer"
    assert r.applied_date == ~D[2025-01-02]
    assert r.status == "applied"
  end

  test "parses written month date" do
    r =
      EmailParser.parse(%{
        from: "Hiring <hiring@startup.io>",
        subject: "We received your application",
        snippet: "On January 9, 2026 our team will review your profile."
      })

    assert r.applied_date == ~D[2026-01-09]
    assert r.status == "applied"
  end

  test "status: interview requires strict positive signals (A and B + score >= 60)" do
    assert EmailParser.parse(%{
             from: "Talent Acquisition <ta@acme.com>",
             subject: "Interview invitation",
             snippet: "Our hiring team would like to schedule interview next week."
           }).status == "interview"

    assert EmailParser.parse(%{
             from: "Recruiting <recruiting@acme.com>",
             subject: "Technical interview",
             snippet: "Schedule interview using the link."
           }).status == "interview"
  end

  test "status: not interview when only one condition matches (A without B, or B without A)" do
    assert EmailParser.parse(%{
             from: "Updates <updates@acme.com>",
             subject: "Technical interview",
             snippet: "FYI. No recruiter/hiring signal."
           }).status == "applied"

    assert EmailParser.parse(%{
             from: "Talent <talent@acme.com>",
             subject: "Next steps",
             snippet: "Our hiring team would like to move forward with your application."
           }).status == "applied"
  end

  test "status: hard-block noise phrases prevent interview even if interview language exists" do
    assert EmailParser.parse(%{
             from: "Recruiter <recruiter@acme.com>",
             subject: "Interview invitation",
             snippet: "Weekly AI Trends newsletter — schedule interview"
           }).status == "applied"
  end

  test "status: hard-block sender domains prevent interview" do
    assert EmailParser.parse(%{
             from: "LinkedIn Hiring Pro <messages-noreply@linkedin.com>",
             subject: "Interview invitation",
             snippet: "Our hiring team would like to schedule interview."
           }).status == "applied"
  end

  test "status: rejected" do
    assert EmailParser.parse(%{subject: "Update", snippet: "Unfortunately rejected"}).status ==
             "rejected"

    assert EmailParser.parse(%{subject: "Role", snippet: "You were not selected for this role"}).status ==
             "rejected"

    assert EmailParser.parse(%{
             subject: "Update on your application",
             snippet: "We regret to inform you that we will not be moving forward."
           }).status == "rejected"

    assert EmailParser.parse(%{
             subject: "Thank you",
             snippet:
               "After careful consideration, we have decided to move forward with other candidates."
           }).status == "applied"

    assert EmailParser.parse(%{
             subject: "Role update",
             snippet: "The position has been filled."
           }).status == "applied"
  end

  test "status: offer wording maps to applied (no dedicated offer branch)" do
    assert EmailParser.parse(%{subject: "Offer letter", snippet: "Congratulations"}).status ==
             "applied"
  end

  test "status: assessment substring only" do
    assert EmailParser.parse(%{subject: "Online assessment", snippet: "Complete within 48h"}).status ==
             "assessment"

    assert EmailParser.parse(%{
             subject: "Engineer role",
             snippet: "Please complete the coding test"
           }).status ==
             "applied"

    assert EmailParser.parse(%{subject: "Assignment", snippet: "Take-home assignment attached"}).status ==
             "applied"

    assert EmailParser.parse(%{
             subject: "Technical evaluation",
             snippet: "Online test link inside"
           }).status == "applied"
  end

  test "status: next-step alone is not interview without call/meeting language" do
    assert EmailParser.parse(%{
             subject: "Next step",
             snippet: "We’d like to move forward with your application"
           }).status == "applied"

    assert EmailParser.parse(%{
             subject: "Next stage",
             snippet: "You have been shortlisted to proceed further"
           }).status == "applied"
  end

  test "status: interview phrase without strict cues stays applied" do
    assert EmailParser.parse(%{
             subject: "Interview and offer discussion",
             snippet: ""
           }).status == "applied"
  end

  test "classify_email: corporate domain + hiring signal => real_application" do
    assert EmailParser.classify_email(%{
             from: "Careers <careers@acme.com>",
             subject: "Thank you for applying",
             snippet: "We received your application"
           }) == "real_application"
  end

  test "classify_email: consumer mail + hiring signal => maybe_application" do
    assert EmailParser.classify_email(%{
             from: "Jobs <notify@gmail.com>",
             subject: "Thank you for applying",
             snippet: "We received your application"
           }) == "maybe_application"
  end

  test "classify_email: hard-blocked sender => noise" do
    assert EmailParser.classify_email(%{
             from: "LinkedIn <messages-noreply@linkedin.com>",
             subject: "Interview next week",
             snippet: "Schedule your time"
           }) == "noise"
  end

  test "classify_email: subject apply/role cues => maybe_application before job_alert" do
    assert EmailParser.classify_email(%{
             from: "Careers <careers@citi.com>",
             subject: "Apply now to Software Engineer",
             snippet: "Hiring now — see details."
           }) == "maybe_application"
  end

  test "classify_email: subject contains position => maybe even when digest phrases in snippet" do
    assert EmailParser.classify_email(%{
             from: "Talent <talent@startup.io>",
             subject: "Backend Engineer position (remote)",
             snippet: "Open roles at several companies. Unsubscribe any time."
           }) == "maybe_application"
  end

  test "classify_email: job board sender => job_alert (not seeker pipeline)" do
    assert EmailParser.classify_email(%{
             from: "Glassdoor <noreply@glassdoor.com>",
             subject: "Software Engineer — new matches",
             snippet: "Apply to jobs you may like."
           }) == "job_alert"
  end

  test "classify_email: digest / multi-job copy beats strong apply subject" do
    assert EmailParser.classify_email(%{
             from: "Careers <careers@acme.com>",
             subject: "Apply now to Data Scientist and 10 more jobs for you",
             snippet: "Curated picks."
           }) == "job_alert"
  end

  test "parse: extracts company from '… at Company' and sets confidence_score" do
    r =
      EmailParser.parse(%{
        from: "Careers <careers@citi.com>",
        subject: "Software Engineer at Citi",
        snippet: "We received your application."
      })

    assert r.company == "Citi"
    assert r.role =~ ~r/Software Engineer/i
    assert is_integer(r.confidence_score)
    assert r.confidence_score > 30
  end

  test "parse: Apply to Barclays subject picks company" do
    r =
      EmailParser.parse(%{
        from: "Updates <updates@example.com>",
        subject: "Apply to Barclays today",
        snippet: ""
      })

    assert r.company == "Barclays"
    assert is_nil(r.role)
  end
end
