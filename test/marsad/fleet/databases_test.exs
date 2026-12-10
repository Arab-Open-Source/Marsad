defmodule Marsad.Fleet.DatabasesTest do
  use Marsad.DataCase, async: false

  alias Marsad.Fleet
  alias Marsad.Fleet.Databases
  alias MarsadWeb.FileSessionStub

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

  describe "parsers" do
    test "parse_pg_lsclusters/1 extracts clusters and skips garbage" do
      out = @pg_clusters <> "garbage line\n15\tmain\textra\n"

      assert [
               %{
                 version: "15",
                 name: "main",
                 port: 5432,
                 status: "online",
                 owner: "postgres",
                 datadir: "/var/lib/postgresql/15/main"
               }
             ] = Databases.parse_pg_lsclusters(out)
    end

    test "parse_engine_versions/1 reads psql, mysql and mariadb lines" do
      out = """
      psql (PostgreSQL) 15.4 (Ubuntu 15.4-1.pgdg22.04+1)
      mysql  Ver 8.0.36-0ubuntu0.22.04.1 for Linux on x86_64 ((Ubuntu))
      """

      assert %{postgres: "15.4", mysql: "8.0.36", mariadb: nil} =
               Databases.parse_engine_versions(out)

      mariadb = "mariadb  Ver 10.11.6-MariaDB-0ubuntu0.22.04.1 for debian-linux-gnu on x86_64"

      assert %{postgres: nil, mysql: nil, mariadb: "10.11.6"} =
               Databases.parse_engine_versions(mariadb)
    end

    test "parse_pg_query/1 extracts version, port, databases and total" do
      result = Databases.parse_pg_query(@pg_query)

      assert result.version == "15.4"
      assert result.port == 5432
      assert result.total_connections == 7

      assert [
               %{name: "appdb", size_bytes: 52_428_800, connections: 3},
               %{name: "postgres", size_bytes: 7_340_032, connections: 1}
             ] = result.databases
    end

    test "parse_mysql_query/1 extracts tagged rows and sorts by size" do
      result = Databases.parse_mysql_query(@mysql_query)

      assert result.port == 3306
      assert result.total_connections == 3

      assert [
               %{name: "blog", size_bytes: 2_097_152, connections: nil},
               %{name: "shop", size_bytes: 1_048_576, connections: 2}
             ] = result.databases
    end

    test "parse_int_lines/1 keeps only integers" do
      assert Databases.parse_int_lines("101\n\nfoo\n102\n") == [101, 102]
    end
  end

  describe "overview/1" do
    test "detects postgres + mysql and fills databases from socket queries" do
      server = insert_server()
      stub = start_stub(server.id)

      enqueue(stub, [
        exec_reply(@detection),
        exec_reply(@pg_query),
        exec_reply(@mysql_query)
      ])

      assert {:ok, engines} = Databases.overview(server.id)
      assert [pg, mysql] = engines

      assert pg.kind == :postgres
      assert pg.version == "15.4"
      assert pg.status == :running
      assert pg.port == 5432
      assert pg.unit == "postgresql@15-main"
      assert pg.total_connections == 7
      assert pg.detail_error == nil
      assert [%{name: "appdb", size_bytes: 52_428_800, connections: 3} | _] = pg.databases

      assert mysql.kind == :mysql
      assert mysql.version == "8.0.36"
      assert mysql.status == :running
      assert mysql.port == 3306
      assert mysql.unit == "mysql"
      assert mysql.total_connections == 3
      assert [%{name: "blog"} | _] = mysql.databases
    end

    test "no engines detected returns an empty list" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply("__VERSIONS__\n__ACTIVE__\ninactive\ninactive\ninactive\n")])

      assert {:ok, []} = Databases.overview(server.id)
    end

    test "socket query failure keeps the engine with a detail_error" do
      server = insert_server()
      stub = start_stub(server.id)

      enqueue(stub, [
        exec_reply(@detection),
        {:ok, %{stdout: "su: user postgres does not exist", stderr: "", status: 1}},
        {:ok, %{stdout: "ERROR 1045 (28000): Access denied", stderr: "", status: 1}}
      ])

      assert {:ok, [pg, mysql]} = Databases.overview(server.id)
      assert pg.databases == []
      assert pg.detail_error =~ "does not exist"
      assert mysql.databases == []
      assert mysql.detail_error =~ "Access denied"
    end

    test "docker containers join the same overview as host engines" do
      server = insert_server()
      stub = start_stub(server.id)

      detection =
        @detection <>
          """
          __DOCKER__
          {"Names":"pg-main","Image":"postgres:16","Ports":"0.0.0.0:5433->5432/tcp","State":"running","Status":"Up 2 hours"}
          {"Names":"shop-db","Image":"mysql:8.0","Ports":"0.0.0.0:3307->3306/tcp","State":"exited","Status":"Exited (0) 3 days ago"}
          {"Names":"cache","Image":"redis:7","Ports":"0.0.0.0:6379->6379/tcp","State":"running","Status":"Up 5 days"}
          """

      enqueue(stub, [
        exec_reply(detection),
        exec_reply(@pg_query),
        exec_reply(@mysql_query),
        exec_reply(@pg_query)
      ])

      assert {:ok, engines} = Databases.overview(server.id)
      assert [pg, mysql, dpg, dmy] = engines

      assert pg.source == :host
      assert pg.container == nil
      assert mysql.source == :host

      assert dpg.kind == :postgres
      assert dpg.source == :docker
      assert dpg.container == "pg-main"
      assert dpg.status == :running
      assert dpg.port == 5433
      assert [%{name: "appdb"} | _] = dpg.databases

      assert dmy.kind == :mysql
      assert dmy.source == :docker
      assert dmy.container == "shop-db"
      assert dmy.status == :stopped
      assert dmy.databases == []
    end

    test "docker-unavailable sentinel yields a diagnostic card next to host engines" do
      server = insert_server()
      stub = start_stub(server.id)

      detection = @detection <> "__DOCKER__\n__DOCKER_UNAVAILABLE__\n"

      enqueue(stub, [
        exec_reply(detection),
        exec_reply(@pg_query),
        exec_reply(@mysql_query)
      ])

      assert {:ok, engines} = Databases.overview(server.id)
      assert [pg, _mysql, diag] = engines

      assert diag.kind == :docker
      assert diag.source == :host
      assert diag.container == nil
      assert diag.detail_error =~ "unreachable"
      assert pg.kind == :postgres
    end

    test "postgres forks and name-hinted containers classify as postgres" do
      server = insert_server()
      stub = start_stub(server.id)

      detection =
        @detection <>
          """
          __DOCKER__
          {"Names":"vecdb","Image":"pgvector/pgvector:pg16","Ports":"0.0.0.0:5434->5432/tcp","State":"exited","Status":"Exited (0) 1h ago"}
          {"Names":"app-pg-1","Image":"custom/local-db:latest","Ports":"","State":"exited","Status":"Exited (0) 1h ago"}
          """

      enqueue(stub, [
        exec_reply(detection),
        exec_reply(@pg_query),
        exec_reply(@mysql_query)
      ])

      assert {:ok, engines} = Databases.overview(server.id)
      assert [_, _, vec, named] = engines

      assert vec.kind == :postgres
      assert vec.container == "vecdb"
      assert vec.status == :stopped

      assert named.kind == :postgres
      assert named.container == "app-pg-1"
    end
  end

  describe "service_action/3" do
    test "runs systemctl, audits and returns ok" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply("")])

      assert {:ok, _msg} = Databases.service_action(server.id, "postgresql@15-main", "restart")

      assert [%{action: "db_restart", container: "postgresql@15-main"}] =
               Marsad.Fleet.Services.list_audit(server.id, 5)
    end

    test "rejects invalid actions and units without touching the server" do
      server = insert_server()

      assert {:error, :invalid_action} = Databases.service_action(server.id, "mysql", "rm")
      assert {:error, :invalid_unit} = Databases.service_action(server.id, "x; rm -rf /", "stop")
    end

    test "surfaces systemctl failures" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [{:ok, %{stdout: "", stderr: "Failed to restart mysql.service", status: 1}}])

      assert {:error, {:action_failed, msg}} =
               Databases.service_action(server.id, "mysql", "restart")

      assert msg =~ "Failed to restart"
    end
  end

  describe "terminate_idle/2" do
    test "postgres terminates idle backends server-side and audits" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply("2\n")])

      assert {:ok, 2} = Databases.terminate_idle(server.id, :postgres)

      assert [%{action: "db_terminate_idle", container: "postgresql"} | _] =
               Marsad.Fleet.Services.list_audit(server.id, 5)
    end

    test "mysql kills each idle process id it fetched" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply("101\n102\n"), exec_reply("")])

      assert {:ok, 2} = Databases.terminate_idle(server.id, :mysql)
    end

    test "mysql with no idle sessions kills nothing" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply("")])

      assert {:ok, 0} = Databases.terminate_idle(server.id, :mariadb)
    end

    test "rejects unknown kinds" do
      server = insert_server()
      assert {:error, :invalid_kind} = Databases.terminate_idle(server.id, :sqlite)
    end

    test "postgres in a container terminates idle backends via docker exec" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply("3\n")])

      assert {:ok, 3} = Databases.terminate_idle(server.id, :postgres, "pg-main")

      assert [%{action: "db_terminate_idle", container: "pg-main"} | _] =
               Marsad.Fleet.Services.list_audit(server.id, 5)
    end

    test "rejects invalid containers" do
      server = insert_server()

      assert {:error, :invalid_container} =
               Databases.terminate_idle(server.id, :postgres, "x; rm")
    end
  end

  describe "container_action/3" do
    test "runs the docker action, audits and returns ok" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply("")])

      assert {:ok, _msg} = Databases.container_action(server.id, "pg-main", "restart")

      assert [%{action: "db_restart", container: "pg-main"} | _] =
               Marsad.Fleet.Services.list_audit(server.id, 5)
    end

    test "rejects invalid containers and actions without touching the server" do
      server = insert_server()

      assert {:error, :invalid_container} =
               Databases.container_action(server.id, "x; rm -rf /", "stop")

      assert {:error, :invalid_action} = Databases.container_action(server.id, "pg-main", "rm")
    end
  end

  defp insert_server do
    {:ok, server} =
      Fleet.create_server(%{
        name: "db-#{System.unique_integer([:positive])}",
        host: "127.0.0.1",
        port: 22,
        username: "root",
        auth_type: "password",
        secret: "x"
      })

    server
  end

  defp enqueue(stub, replies), do: Enum.each(replies, &FileSessionStub.enqueue(stub, &1))

  defp exec_reply(stdout), do: {:ok, %{stdout: stdout, stderr: "", status: 0}}

  defp start_stub(server_id, attempts \\ 5) do
    kill_registry(server_id)
    wait_free(server_id)

    case FileSessionStub.start_link(server_id: server_id, owner: self()) do
      {:ok, pid} ->
        on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid, :normal, 1000) end)
        pid

      {:error, {:already_started, _}} when attempts > 1 ->
        Process.sleep(50)
        start_stub(server_id, attempts - 1)

      {:error, reason} ->
        flunk("could not start file session stub: #{inspect(reason)}")
    end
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
end
