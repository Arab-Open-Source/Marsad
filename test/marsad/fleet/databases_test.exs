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

  @mysql_tables """
  tbl|shop|customers|2097152|42
  tbl|shop|orders|1048576|7
  """

  @mysql_columns """
  col|id|int unsigned|no|PRI|
  col|email|varchar(255)|no|UNI|
  col|note|text|yes||
  """

  @mysql_indexes """
  idx|PRIMARY|1|1|id
  idx|email|1|0|email
  idx|note_idx|0|0|note
  """

  @sqlite_files """
  3.45.1 2024-01-30 16:01:20 2b2f6d9e48a3da0e
  1048576|/srv/shop/orders.sqlite3
  52428800|/var/lib/myapp/data.db
  0|/var/lib/empty.db
  garbage line
  """

  @sqlite_tables """
  tbl|main|orders||-1
  tbl|main|users||-1
  """

  @sqlite_columns """
  col|id|INTEGER|no|PK|
  col|email|varchar(255)|no||
  col|bio|TEXT|yes||
  """

  @sqlite_index_list """
  0|users_pkey|1|pk|0
  1|users_email_idx|0|c|0
  """

  @sqlite_index_id "col|id\n"
  @sqlite_index_email "col|email\n"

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

    test "parse_sqlite_files/1 extracts sized files, drops empties and sorts by size" do
      assert [
               %{name: "/var/lib/myapp/data.db", size_bytes: 52_428_800, connections: nil},
               %{name: "/srv/shop/orders.sqlite3", size_bytes: 1_048_576, connections: nil}
             ] = Databases.parse_sqlite_files(@sqlite_files)
    end

    test "parse_sqlite_version/1 reads the sqlite3 --version banner" do
      assert Databases.parse_sqlite_version(@sqlite_files) == "3.45.1"
      assert Databases.parse_sqlite_version("1048576|/srv/x.db\n") == nil
      assert Databases.parse_sqlite_version("") == nil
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

    test "sqlite files on the host join the overview as a file engine" do
      server = insert_server()
      stub = start_stub(server.id)

      detection = @detection <> "__SQLITE__\n" <> @sqlite_files

      enqueue(stub, [
        exec_reply(detection),
        exec_reply(@pg_query),
        exec_reply(@mysql_query)
      ])

      assert {:ok, engines} = Databases.overview(server.id)
      assert [_pg, _mysql, sqlite] = engines

      assert sqlite.kind == :sqlite
      assert sqlite.label == "SQLite"
      assert sqlite.version == "3.45.1"
      assert sqlite.status == :unknown
      assert sqlite.unit == nil
      assert sqlite.source == :host
      assert sqlite.container == nil
      assert sqlite.detail_error == nil

      assert [
               %{name: "/var/lib/myapp/data.db", size_bytes: 52_428_800, connections: nil},
               %{name: "/srv/shop/orders.sqlite3", size_bytes: 1_048_576, connections: nil}
             ] = sqlite.databases
    end

    test "sqlite files without the sqlite3 CLI keep sizes but surface a detail_error" do
      server = insert_server()
      stub = start_stub(server.id)

      detection = @detection <> "__SQLITE__\n1048576|/srv/shop/orders.sqlite3\n"

      enqueue(stub, [
        exec_reply(detection),
        exec_reply(@pg_query),
        exec_reply(@mysql_query)
      ])

      assert {:ok, engines} = Databases.overview(server.id)
      assert [_pg, _mysql, sqlite] = engines

      assert sqlite.kind == :sqlite
      assert sqlite.version == nil
      assert sqlite.detail_error =~ "sqlite3"
      assert [%{name: "/srv/shop/orders.sqlite3", size_bytes: 1_048_576}] = sqlite.databases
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

  describe "tables/4" do
    test "lists postgres tables on the host engine" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@pg_tables)])

      assert {:ok,
              [
                %{
                  name: "users",
                  schema: "public",
                  size_bytes: 52_428_800,
                  row_estimate: 1234
                },
                %{name: "orders", schema: "public", size_bytes: 1_048_576, row_estimate: nil}
              ]} = Databases.tables(server.id, :postgres, "appdb")
    end

    test "lists mysql tables on the host engine" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@mysql_tables)])

      assert {:ok,
              [
                %{name: "customers", schema: "shop", size_bytes: 2_097_152, row_estimate: 42},
                %{name: "orders", schema: "shop", size_bytes: 1_048_576, row_estimate: 7}
              ]} = Databases.tables(server.id, :mysql, "shop")
    end

    test "lists postgres tables inside a docker container" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@pg_tables)])

      assert {:ok, [%{name: "users", schema: "public", size_bytes: 52_428_800} | _]} =
               Databases.tables(server.id, :postgres, "appdb", "pg-main")
    end

    test "lists mariadb tables inside a docker container" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@mysql_tables)])

      assert {:ok, [%{name: "customers", schema: "shop", row_estimate: 42} | _]} =
               Databases.tables(server.id, :mariadb, "shop", "my-db")
    end

    test "lists sqlite tables of a database file on the host" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@sqlite_tables)])

      assert {:ok,
              [
                %{name: "orders", schema: "main", size_bytes: nil, row_estimate: nil},
                %{name: "users", schema: "main", size_bytes: nil, row_estimate: nil}
              ]} = Databases.tables(server.id, :sqlite, "/var/lib/myapp/data.db")
    end
  end

  describe "describe_table/6" do
    test "describes a postgres table with columns and indexes" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@pg_columns), exec_reply(@pg_indexes)])

      assert {:ok,
              %{
                columns: [
                  %{
                    name: "id",
                    type: "integer",
                    nullable: false,
                    default: "nextval('users_id_seq'::regclass)"
                  },
                  %{name: "email", type: "character varying(255)", nullable: false, default: nil},
                  %{name: "bio", type: "text", nullable: true, default: nil}
                ],
                indexes: [
                  %{name: "users_pkey", unique: true, primary: true, columns: ["id"]},
                  %{name: "users_email_key", unique: true, primary: false, columns: ["email"]},
                  %{name: "users_bio_idx", unique: false, primary: false, columns: ["bio"]}
                ]
              }} =
               Databases.describe_table(server.id, :postgres, "appdb", "public", "users")
    end

    test "describes a mysql table with columns and indexes" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@mysql_columns), exec_reply(@mysql_indexes)])

      assert {:ok,
              %{
                columns: [
                  %{name: "id", type: "int unsigned", nullable: false, key: "PRI", default: nil},
                  %{
                    name: "email",
                    type: "varchar(255)",
                    nullable: false,
                    key: "UNI",
                    default: nil
                  },
                  %{name: "note", type: "text", nullable: true, key: nil, default: nil}
                ],
                indexes: [
                  %{name: "PRIMARY", unique: true, primary: true, columns: ["id"]},
                  %{name: "email", unique: true, primary: false, columns: ["email"]},
                  %{name: "note_idx", unique: false, primary: false, columns: ["note"]}
                ]
              }} =
               Databases.describe_table(server.id, :mysql, "shop", nil, "customers")
    end

    test "describes a postgres table inside a docker container" do
      server = insert_server()
      stub = start_stub(server.id)
      enqueue(stub, [exec_reply(@pg_columns), exec_reply(@pg_indexes)])

      assert {:ok, %{columns: [%{name: "id", type: "integer"} | _], indexes: [_ | _]}} =
               Databases.describe_table(
                 server.id,
                 :postgres,
                 "appdb",
                 "public",
                 "users",
                 "pg-main"
               )
    end

    test "describes a sqlite table with columns and indexes" do
      server = insert_server()
      stub = start_stub(server.id)

      enqueue(stub, [
        exec_reply(@sqlite_columns),
        exec_reply(@sqlite_index_list),
        exec_reply(@sqlite_index_id),
        exec_reply(@sqlite_index_email)
      ])

      assert {:ok,
              %{
                columns: [
                  %{name: "id", type: "INTEGER", nullable: false, key: "PK", default: nil},
                  %{name: "email", type: "varchar(255)", nullable: false, key: nil, default: nil},
                  %{name: "bio", type: "TEXT", nullable: true, key: nil, default: nil}
                ],
                indexes: [
                  %{name: "users_pkey", unique: true, primary: true, columns: ["id"]},
                  %{name: "users_email_idx", unique: false, primary: false, columns: ["email"]}
                ]
              }} =
               Databases.describe_table(
                 server.id,
                 :sqlite,
                 "/var/lib/myapp/data.db",
                 nil,
                 "users"
               )
    end
  end

  describe "tables/4 and describe_table/6 validation" do
    test "rejects invalid kind, database, schema, table and container without touching the server" do
      server = insert_server()

      assert {:error, :invalid_kind} = Databases.tables(server.id, :mongodb, "appdb")

      assert {:error, :invalid_database} =
               Databases.tables(server.id, :postgres, "app db; rm -rf /")

      assert {:error, :invalid_database} = Databases.tables(server.id, :postgres, "")

      assert {:error, :invalid_container} =
               Databases.tables(server.id, :postgres, "appdb", "x; rm -rf /")

      assert {:error, :invalid_schema} =
               Databases.describe_table(server.id, :postgres, "appdb", "bad schema", "users")

      assert {:error, :invalid_table} =
               Databases.describe_table(
                 server.id,
                 :postgres,
                 "appdb",
                 "public",
                 "users; DROP TABLE users"
               )

      assert {:error, :invalid_kind} =
               Databases.describe_table(server.id, :mongodb, "appdb", nil, "users")

      assert {:error, :invalid_database} = Databases.tables(server.id, :sqlite, "data.db")

      assert {:error, :invalid_database} =
               Databases.tables(server.id, :sqlite, "/var/lib/../data.db")

      assert {:error, :invalid_container} =
               Databases.tables(server.id, :sqlite, "/var/lib/myapp/data.db", "some-container")

      assert {:error, :invalid_table} =
               Databases.describe_table(
                 server.id,
                 :sqlite,
                 "/var/lib/myapp/data.db",
                 nil,
                 "users; DROP TABLE users"
               )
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
