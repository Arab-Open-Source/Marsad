defmodule MarsadWeb.FleetDesignTest do
  use MarsadWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Marsad.Fleet

  defp make_server!(name, status) do
    {:ok, server} =
      Fleet.create_server(%{
        name: name,
        host: "10.0.0.9",
        port: 22,
        username: "root",
        auth_type: "password",
        secret: "s3cret",
        status: status
      })

    server
  end

  defp element_text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> String.replace(~r/<[^>]+>/, "")
    |> String.trim()
  end

  setup %{conn: conn} do
    {:ok, conn: log_in_admin(conn)}
  end

  test "app header links to real fleet pages, not Phoenix boilerplate", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/overview")

    assert has_element?(view, "#app-nav")
    assert has_element?(view, "#nav-overview")
    assert has_element?(view, "#nav-desktop")
    assert has_element?(view, "#nav-activity")
    assert has_element?(view, "#nav-snippets")

    html = render(view)
    refute html =~ "phoenixframework.org"
    refute html =~ "Get Started"
  end

  test "overview shows fleet summary counts and a dense server table", %{conn: conn} do
    online = make_server!("alpha-host", "online")
    make_server!("bravo-host", "offline")
    make_server!("charlie-host", "unknown")

    {:ok, view, _html} = live(conn, ~p"/overview")

    assert has_element?(view, "#overview-summary")
    assert element_text(view, "#overview-summary-total") == "3"
    assert element_text(view, "#overview-summary-online") == "1"
    assert element_text(view, "#overview-summary-offline") == "1"
    assert element_text(view, "#overview-summary-other") == "1"

    assert has_element?(view, "#overview-servers")
    assert has_element?(view, "table#overview-servers")
    assert has_element?(view, "tr#overview-server-#{online.id}")
    assert has_element?(view, "#overview-terminal-#{online.id}")

    html = render(view)
    assert html =~ "alpha-host"
    assert html =~ "Load"
  end

  test "servers app shows status counts, dense rows and secret hint", %{conn: conn} do
    online = make_server!("alpha-host", "online")
    make_server!("bravo-host", "offline")

    {:ok, view, _html} = live(conn, ~p"/desktop")
    view |> element("#cta-open-servers") |> render_click()

    assert has_element?(view, "#servers-summary")
    assert element_text(view, "#servers-online-count") == "1"
    assert element_text(view, "#servers-offline-count") == "1"
    assert has_element?(view, "#server-row-#{online.id}")
    assert has_element?(view, "#connect-#{online.id}")
    assert has_element?(view, "#test-#{online.id}")
    assert has_element?(view, "#edit-#{online.id}")
    assert has_element?(view, "#del-#{online.id}")

    view |> element("#new-server") |> render_click()
    assert has_element?(view, "#server-form")
    assert has_element?(view, "#server-form-wrap")
    assert has_element?(view, "#server-secret-hint")
  end
end
