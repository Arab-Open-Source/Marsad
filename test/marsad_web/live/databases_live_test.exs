defmodule MarsadWeb.DatabasesLiveTest do
  use MarsadWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Marsad.Fleet
  alias Marsad.Fleet.Services
  alias MarsadWeb.FileSessionStub

  # Same canned SSH output the context tests use: one detection round trip
  # followed by one query per engine (PostgreSQL, then MySQL).
  @pg_clusters """
  15  main    5432 online postgres /var/lib/postgresql/15/main /var/log/postgresql/postgresql-15-main.log
  """

  @detection @pg_clusters <>
               """
               __VERSIONS__
               psql (PostgreSQL) 15.4 (Ubuntu 15.4-1.pgdg22.04+1)
               mysql  Ver 8.0.36-0ubuntu0.22.04.1 for Linux on x86_64 ((Ubuntu))
               __ACTIVE__
               active
               inactive
               active
               """

  @pg_query """
  15.4|5432
  db|appdb|52428800|3
  db|postgres|7340032|1
  7
  """

  @mysql_query """
  ver|3306
  db|shop|1048576
  db|blog|2097152
  conn|shop|2
  conn|-|1
  total|3
  """

  @pg_tables """
  tbl|public|users|52428800|1234
  tbl|public|orders|1048576|-1
  """

  @pg_columns """
  col|id|integer|no|nextval('users_id_seq'::regclass)
  col|email|character varying(255)|no|
  col|bio|text|yes|
  """

  @pg_indexes """
  idx|users_pkey|1|1|id
  idx|users_email_key|1|0|email
  idx|users_bio_idx|0|0|bio
  """

  @sqlite_files """
  3.45.1 2024-01-30 16:01:20 2b2f6d9e48a3da0e
  52428800|/var/lib/myapp/data.db
  """

  @sqlite_tables """
  tbl|main|users||-1
  tbl|main|orders||-1
  """

  @sqlite_columns """
  col|id|INTEGER|no|PK|
  col|email|varchar(255)|no||
  """

  @sqlite_index_list """
  0|users_pkey|1|pk|0
  1|users_email_idx|0|c|0
  """

  @sqlite_index_id "col|id\n"
  @sqlite_index_email "col|email\n"

  setup %{conn: conn} do
    {:ok, server} =
      Fleet.create_server(%{
        name: "db-#{System.unique_integer([:positive])}",
        host: "127.0.0.1",
        port: 22,
        username: "root",
        auth_type: "password",
        secret: "x"
      })

    kill_registry(server.id)
    stub = start_stub(server.id)
    on_exit(fn -> if Process.alive?(stub), do: GenServer.stop(stub, :normal, 1000) end)

    {:ok, conn: log_in_admin(conn), server: server, stub: stub}
  end

  defp kill_registry(server_id) do
    case Registry.lookup(Marsad.Fleet.Registry, server_id) do
      [{pid, _}] ->
        DynamicSupervisor.terminate_child(Marsad.Fleet.DynamicSupervisor, pid)

        try do
          if Process.alive?(pid), do: GenServer.stop(pid, :normal, 1000)
        catch
          :exit, _ -> :ok
        end

      [] ->
        :ok
    end

    wait_free(server_id)
  end

  defp start_stub(server_id, attempts \\ 5) do
    kill_registry(server_id)
    wait_free(server_id)

    case FileSessionStub.start_link(server_id: server_id, owner: self()) do
      {:ok, pid} ->
        pid

      {:error, {:already_started, _}} when attempts > 1 ->
        Process.sleep(50)
        start_stub(server_id, attempts - 1)

      {:error, reason} ->
        flunk("could not start file session stub: #{inspect(reason)}")
    end
  end

  defp wait_free(id, deadline \\ System.monotonic_time(:millisecond) + 2000) do
    case Registry.lookup(Marsad.Fleet.Registry, id) do
      [] ->
        :ok

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          :ok
        else
          Process.sleep(20)
          wait_free(id, deadline)
        end
    end
  end

  defp enqueue(stub, replies), do: Enum.each(replies, &FileSessionStub.enqueue(stub, &1))
  defp exec_reply(stdout), do: {:ok, %{stdout: stdout, stderr: "", status: 0}}

  defp overview_replies,
    do: [exec_reply(@detection), exec_reply(@pg_query), exec_reply(@mysql_query)]

  defp wait_until(fun, timeout \\ 8_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("condition not met in time")
      true -> Process.sleep(50) && do_wait(fun, deadline)
    end
  end

  defp open_databases(view, stub) do
    enqueue(stub, overview_replies())
    view |> element("#icon-databases") |> render_click()
    wait_until(fn -> has_element?(view, "#db-engine-postgres-host") end)
    wait_until(fn -> has_element?(view, "#db-engine-mysql-host") end)
  end

  test "overview renders engines and their databases", %{conn: conn, stub: stub} do
    {:ok, view, _} = live(conn, ~p"/desktop")
    open_databases(view, stub)

    html = render(view)
    assert html =~ "appdb"
    assert html =~ "shop"
    assert html =~ "2 engines"
  end

  test "restart toasts once, audits once and reloads the overview", %{
    conn: conn,
    stub: stub,
    server: server
  } do
    {:ok, view, _} = live(conn, ~p"/desktop")
    open_databases(view, stub)

    # systemctl reply, then the reload round trip.
    enqueue(stub, [exec_reply("")] ++ overview_replies())
    view |> element("#db-restart-postgres-host") |> render_click()

    assert_push_event(view, "show-toast", %{type: "success", message: message}, 2000)
    assert message =~ "restarted successfully"

    wait_until(fn -> has_element?(view, "#db-engine-postgres-host") end)

    # The context audits successes; the LiveView must not add a second row.
    assert [%{action: "db_restart", container: "postgresql@15-main"}] =
             Services.list_audit(server.id, 5)
  end

  test "terminate idle reports the count and reloads", %{conn: conn, stub: stub} do
    {:ok, view, _} = live(conn, ~p"/desktop")
    open_databases(view, stub)

    enqueue(stub, [exec_reply("2\n")] ++ overview_replies())
    view |> element("#db-terminate-postgres-host") |> render_click()

    assert_push_event(view, "show-toast", %{type: "success", message: message}, 2000)
    assert message =~ "Terminated 2 idle session(s)"

    wait_until(fn -> has_element?(view, "#db-engine-postgres-host") end)
  end

  test "forged actions never crash the panel", %{conn: conn, stub: stub} do
    {:ok, view, _} = live(conn, ~p"/desktop")
    open_databases(view, stub)

    view |> render_click("db-action", %{"action" => "rm", "unit" => "mysql"})
    view |> render_click("db-terminate-idle", %{"kind" => "sqlite"})
    view |> render_click("db-tables", %{"kind" => "sqlite", "database" => "appdb"})
    view |> render_click("db-describe", %{"kind" => "postgres"})

    assert has_element?(view, "#db-engine-postgres-host")
    assert has_element?(view, "#db-engine-mysql-host")
  end

  test "a docker container renders beside the host engine with its own actions", %{
    conn: conn,
    stub: stub
  } do
    {:ok, view, _} = live(conn, ~p"/desktop")

    detection =
      @detection <>
        """
        __DOCKER__
        {"Names":"pg-main","Image":"postgres:16","Ports":"0.0.0.0:5433->5432/tcp","State":"running","Status":"Up 2 hours"}
        """

    enqueue(stub, [
      exec_reply(detection),
      exec_reply(@pg_query),
      exec_reply(@mysql_query),
      exec_reply(@pg_query)
    ])

    view |> element("#icon-databases") |> render_click()
    wait_until(fn -> has_element?(view, "#db-engine-postgres-pg-main") end)

    html = render(view)
    assert html =~ "Docker · pg-main"
    assert has_element?(view, "#db-engine-postgres-host")
    assert has_element?(view, "#db-docker-restart-postgres-pg-main")
    assert has_element?(view, "#db-docker-stop-postgres-pg-main")
    assert has_element?(view, "#db-terminate-postgres-pg-main")
  end

  test "browsing a database lists its tables and describes one", %{conn: conn, stub: stub} do
    {:ok, view, _} = live(conn, ~p"/desktop")
    open_databases(view, stub)

    enqueue(stub, [exec_reply(@pg_tables)])
    view |> element("#db-open-postgres-host-appdb") |> render_click()
    wait_until(fn -> has_element?(view, "#db-table-postgres-host-appdb-users") end)

    enqueue(stub, [exec_reply(@pg_columns), exec_reply(@pg_indexes)])
    view |> element("#db-table-postgres-host-appdb-users") |> render_click()
    wait_until(fn -> has_element?(view, "#db-schema-postgres-host-appdb-public-users") end)

    html = render(view)
    assert html =~ "character varying(255)"
    assert html =~ "users_pkey"
  end

  test "a sqlite file engine renders and browses read-only", %{conn: conn, stub: stub} do
    {:ok, view, _} = live(conn, ~p"/desktop")

    detection = @detection <> "__SQLITE__\n" <> @sqlite_files

    enqueue(stub, [
      exec_reply(detection),
      exec_reply(@pg_query),
      exec_reply(@mysql_query)
    ])

    view |> element("#icon-databases") |> render_click()
    wait_until(fn -> has_element?(view, "#db-engine-sqlite-host") end)

    html = render(view)
    assert html =~ "/var/lib/myapp/data.db"
    assert html =~ "3 engines"
    refute has_element?(view, "#db-terminate-sqlite-host")
    refute has_element?(view, "#db-start-sqlite-host")

    enqueue(stub, [exec_reply(@sqlite_tables)])

    view
    |> element("#db-open-sqlite-host--var-lib-myapp-data-db")
    |> render_click()

    wait_until(fn ->
      has_element?(view, "#db-table-sqlite-host--var-lib-myapp-data-db-users")
    end)

    enqueue(stub, [
      exec_reply(@sqlite_columns),
      exec_reply(@sqlite_index_list),
      exec_reply(@sqlite_index_id),
      exec_reply(@sqlite_index_email)
    ])

    view
    |> element("#db-table-sqlite-host--var-lib-myapp-data-db-users")
    |> render_click()

    wait_until(fn ->
      has_element?(view, "#db-schema-sqlite-host--var-lib-myapp-data-db-main-users")
    end)

    html = render(view)
    assert html =~ "varchar(255)"
    assert html =~ "users_pkey"
  end
end
