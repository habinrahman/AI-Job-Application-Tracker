defmodule JobTrackerWeb.HomeLiveTest do
  use JobTrackerWeb.ConnCase

  import Phoenix.LiveViewTest

  test "renders home at /", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ "Job Tracker"
  end
end
