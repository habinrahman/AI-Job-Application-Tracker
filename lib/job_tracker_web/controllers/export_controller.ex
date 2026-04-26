defmodule JobTrackerWeb.ExportController do
  use JobTrackerWeb, :controller

  alias JobTracker.Applications

  def applications(conn, _params) do
    case get_session(conn, :user_id) do
      id when is_binary(id) and id != "" ->
        body = Applications.export_applications_csv(id)

        conn
        |> put_resp_content_type("text/csv", "utf-8")
        |> put_resp_header(
          "content-disposition",
          ~s(attachment; filename="job-tracker-applications.csv")
        )
        |> send_resp(200, body)

      _ ->
        conn
        |> put_flash(:error, "Sign in to export.")
        |> redirect(to: ~p"/")
    end
  end
end
