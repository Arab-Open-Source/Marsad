defmodule Marsad.Fleet.Databases do
  @moduledoc """
  Database engine discovery and light operational controls (PostgreSQL,
  MySQL, MariaDB, SQLite) over the existing SSH session.

  Design choices worth knowing before changing anything:

    * **No stored database credentials.** Marsad already connects as root
      over SSH, so queries run over the local Unix socket: PostgreSQL via
      `su postgres -c "psql ..."`, MySQL/MariaDB via `mysql` as root
      (socket auth). If that fails, the engine comes back with a
      `detail_error` instead of invented data. Databases running inside
      Docker containers are discovered with `docker ps` and queried with
      `docker exec`; their credentials are read from the container's own
      environment (`POSTGRES_USER`/`POSTGRES_PASSWORD`,
      `MYSQL_ROOT_PASSWORD`) inside the container and never cross the wire.
    * **SQLite is a file engine.** There is no service to control and no
      connection count to report: discovery finds database files under the
      usual roots (`/var/lib`, `/srv`, `/opt`, `/var/www`, homes) and the
      sizes come from `find -printf`. Browsing opens the file with the
      `sqlite3` CLI in `-readonly` mode; without the CLI the files are
      still listed with their sizes, plus a `detail_error`.
    * **Discovery and queries are read-only.** Nothing here creates,
      drops or migrates databases. The only writes are service
      start/stop/restart and terminating *idle* sessions, both audited
      through `Marsad.Fleet.Services.audit/4` like every other action.
    * **One exec per engine for the overview.** psql runs three `-c`
      statements in a single invocation; MySQL returns tagged
      `ver|`, `db|`, `conn|`, `total|` rows from one statement. Sizes
      and per-database connection counts therefore cost one round trip.
  """

  alias Marsad.Fleet
  alias Marsad.Fleet.Services
  alias Marsad.Helpers.Text

  @actions ~w(start stop restart)

  @pg_query """
  SELECT 'db|' || datname || '|' || pg_database_size(datname) || '|' || (SELECT count(*) FROM pg_stat_activity a WHERE a.datname = d.datname) FROM pg_database d WHERE NOT datistemplate ORDER BY pg_database_size(datname) DESC;
  """

  @mysql_query """
  SELECT CONCAT('ver|', @@port)
  UNION ALL SELECT CONCAT('db|', TABLE_SCHEMA, '|', IFNULL(SUM(DATA_LENGTH + INDEX_LENGTH), 0)) FROM information_schema.TABLES WHERE TABLE_SCHEMA NOT IN ('information_schema', 'performance_schema', 'mysql', 'sys') GROUP BY TABLE_SCHEMA
  UNION ALL SELECT CONCAT('conn|', IFNULL(DB, '-'), '|', COUNT(*)) FROM information_schema.PROCESSLIST GROUP BY DB
  UNION ALL SELECT CONCAT('total|', COUNT(*)) FROM information_schema.PROCESSLIST;
  """

  # ---------------------------------------------------------------------------
  # Overview
  # ---------------------------------------------------------------------------

  @doc """
  Detects the database engines installed on `server_id` and, for each one,
  its databases with sizes and connection counts. Returns `{:ok, engines}`
  where each engine is a map with `:kind`, `:label`, `:version`, `:status`
  (`:running | :stopped | :unknown`), `:port`, `:unit`, `:source`
  (`:host | :docker`), `:container` (Docker container name or `nil`),
  `:databases`, `:total_connections`, `:detail_error` and `:clusters`
  (PostgreSQL only). For SQLite (a file engine on the host) each
  "database" is a file path with its size on disk and `connections: nil`.
  """
  def overview(server_id) do
    case Fleet.exec(server_id, detection_command()) do
      {:ok, %{stdout: out}} -> {:ok, build_engines(server_id, out)}
      {:error, _} = error -> error
      other -> other
    end
  end

  # ---------------------------------------------------------------------------
  # Controls
  # ---------------------------------------------------------------------------

  @doc """
  Runs `systemctl start|stop|restart <unit>` for a database service unit
  and audits it. Returns `{:ok, message}`, `{:error, :invalid_action}`,
  `{:error, :invalid_unit}` or `{:error, {:action_failed, message}}`.
  """
  def service_action(server_id, unit, action) when action in @actions do
    with :ok <- valid_unit(unit) do
      case Fleet.exec(server_id, "systemctl #{action} #{Text.shell_quote(unit)} 2>&1") do
        {:ok, %{status: 0}} ->
          Services.audit(server_id, "db_#{action}", unit)
          {:ok, "systemctl #{action} #{unit} completed"}

        {:ok, %{stdout: out, stderr: err}} ->
          {:error, {:action_failed, first_line(err) || first_line(out) || "systemctl failed"}}

        {:error, _} = error ->
          error
      end
    end
  end

  def service_action(_server_id, _unit, _action), do: {:error, :invalid_action}

  @doc """
  Runs `docker start|stop|restart <container>` for a database container
  and audits it like `service_action/3`. Execution and name validation
  delegate to `Services.docker_action/3` — the exact same path the Docker
  panel uses — so `remove` is never offered here.
  """
  @spec container_action(pos_integer(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, atom() | {:action_failed, String.t()} | tuple()}
  def container_action(server_id, container, action) when action in @actions do
    with :ok <- valid_container(container) do
      case Services.docker_action(server_id, action, container) do
        {:ok, _out} ->
          Services.audit(server_id, "db_#{action}", container, "docker")
          {:ok, "docker #{action} #{container} completed"}

        {:error, _} = error ->
          error
      end
    end
  end

  def container_action(_server_id, _container, _action), do: {:error, :invalid_action}

  @doc """
  Terminates idle sessions on the engine: PostgreSQL backends in `idle`
  state (server-side, one query), or MySQL/MariaDB processes in `Sleep`
  state (ids are fetched first, then killed). Returns `{:ok, count}`.

  The optional `container` selects a Docker engine (queries run via
  `docker exec`); `nil` targets the host engine. A non-nil name is
  validated with the same rules as systemd units before it ever reaches
  a shell command, and becomes the audit target.
  """
  @spec terminate_idle(pos_integer(), atom(), String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, atom()}
  def terminate_idle(server_id, kind, container \\ nil)

  def terminate_idle(server_id, kind, container)
      when kind in [:postgres, :mysql, :mariadb] do
    with :ok <- valid_container(container) do
      case kind do
        :postgres -> terminate_idle_postgres(server_id, container)
        family -> terminate_idle_mysql(server_id, family, container)
      end
    end
  end

  def terminate_idle(_server_id, _kind, _container), do: {:error, :invalid_kind}

  @doc """
  Lists the tables of one database on an engine, largest first. Each row
  is `%{schema:, name:, size_bytes:, row_estimate:}` (`row_estimate` is
  `nil` when the engine has never analyzed the table). Read-only.

  `container` selects a Docker engine (queries run via `docker exec`);
  `nil` targets the host engine. The database name is validated before
  it reaches a shell command; PostgreSQL passes it as the psql `-d`
  selector, MySQL/MariaDB as a quoted SQL literal after validation.
  For SQLite, `database` is the absolute file path (validated as such,
  host only — a container argument is rejected) and the schema of every
  table is `"main"`; per-table sizes are not reported (`nil`), unlike
  the file size shown in the overview.
  """
  @spec tables(pos_integer(), atom(), String.t(), String.t() | nil) ::
          {:ok, [map()]} | {:error, atom() | String.t()}
  def tables(server_id, kind, database, container \\ nil)

  def tables(server_id, :postgres, database, container) do
    with :ok <- valid_identifier(database, :invalid_database),
         :ok <- valid_container(container) do
      sql =
        "SELECT 'tbl|' || n.nspname || '|' || c.relname || '|' || " <>
          "pg_total_relation_size(c.oid) || '|' || COALESCE(c.reltuples::bigint, -1) " <>
          "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace " <>
          "WHERE c.relkind IN ('r', 'p') " <>
          "AND n.nspname NOT IN ('pg_catalog', 'information_schema') " <>
          "ORDER BY pg_total_relation_size(c.oid) DESC;"

      command = pg_command_for(container, database, sql)

      case run_query(server_id, command) do
        {:ok, out} -> {:ok, parse_tables(out)}
        {:error, _} = error -> error
      end
    end
  end

  def tables(server_id, kind, database, container) when kind in [:mysql, :mariadb] do
    with :ok <- valid_identifier(database, :invalid_database),
         :ok <- valid_container(container) do
      sql =
        "SELECT CONCAT('tbl|', TABLE_SCHEMA, '|', TABLE_NAME, '|', " <>
          "(DATA_LENGTH + INDEX_LENGTH), '|', IFNULL(TABLE_ROWS, -1)) " <>
          "FROM information_schema.TABLES " <>
          "WHERE TABLE_SCHEMA = '" <>
          database <>
          "' AND TABLE_TYPE = 'BASE TABLE' " <>
          "ORDER BY (DATA_LENGTH + INDEX_LENGTH) DESC;"

      case run_query(server_id, mysql_command_for(container, database, sql)) do
        {:ok, out} -> {:ok, parse_tables(out)}
        {:error, _} = error -> error
      end
    end
  end

  def tables(server_id, :sqlite, database, container) do
    with :ok <- valid_sqlite_path(database),
         :ok <- valid_sqlite_container(container) do
      sql =
        "SELECT 'tbl|main|' || name || '||-1' FROM sqlite_master " <>
          "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name;"

      case run_query(server_id, sqlite_command(database, sql)) do
        {:ok, out} -> {:ok, parse_tables(out)}
        {:error, _} = error -> error
      end
    end
  end

  def tables(_server_id, _kind, _database, _container), do: {:error, :invalid_kind}

  @doc """
  Describes one table: its columns (`%{name:, type:, nullable:,
  default:}`, plus `key:` on MySQL/MariaDB) and its indexes
  (`%{name:, unique:, primary:, columns:}`). Read-only.

  For PostgreSQL, `schema` defaults to `"public"` when `nil`/`""`.
  For MySQL/MariaDB there is a single schema per database, so
  `database` is used and `schema` is ignored. `container` selects a
  Docker engine; `nil` targets the host engine.
  """
  @spec describe_table(
          pos_integer(),
          atom(),
          String.t(),
          String.t() | nil,
          String.t(),
          String.t() | nil
        ) ::
          {:ok, %{columns: [map()], indexes: [map()]}} | {:error, atom() | String.t()}
  def describe_table(server_id, kind, database, schema, table, container \\ nil)

  def describe_table(server_id, :postgres, database, schema, table, container) do
    schema = if schema in [nil, ""], do: "public", else: schema

    with :ok <- valid_identifier(database, :invalid_database),
         :ok <- valid_identifier(schema, :invalid_schema),
         :ok <- valid_identifier(table, :invalid_table),
         :ok <- valid_container(container) do
      describe_postgres_table(server_id, database, schema, table, container)
    end
  end

  def describe_table(server_id, kind, database, _schema, table, container)
      when kind in [:mysql, :mariadb] do
    with :ok <- valid_identifier(database, :invalid_database),
         :ok <- valid_identifier(table, :invalid_table),
         :ok <- valid_container(container) do
      describe_mysql_table(server_id, database, table, container)
    end
  end

  def describe_table(server_id, :sqlite, database, _schema, table, container) do
    with :ok <- valid_sqlite_path(database),
         :ok <- valid_identifier(table, :invalid_table),
         :ok <- valid_sqlite_container(container) do
      describe_sqlite_table(server_id, database, table)
    end
  end

  def describe_table(_server_id, _kind, _database, _schema, _table, _container),
    do: {:error, :invalid_kind}

  # `schema`/`table` reach the SQL as literals only after
  # `valid_identifier/2` has rejected quotes and separators, so plain
  # interpolation into the single-quoted literal is safe here.
  defp describe_postgres_table(server_id, database, schema, table, container) do
    columns_sql =
      "SELECT 'col|' || a.attname || '|' || format_type(a.atttypid, a.atttypmod) || '|' || " <>
        "(CASE WHEN a.attnotnull THEN 'no' ELSE 'yes' END) || '|' || " <>
        "COALESCE(pg_get_expr(ad.adbin, ad.adrelid), '') " <>
        "FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid " <>
        "JOIN pg_namespace n ON n.oid = c.relnamespace " <>
        "LEFT JOIN pg_attrdef ad ON ad.adrelid = c.oid AND ad.adnum = a.attnum " <>
        "WHERE n.nspname = '" <>
        schema <>
        "' AND c.relname = '" <>
        table <>
        "' AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum;"

    indexes_sql =
      "SELECT 'idx|' || i.relname || '|' || (CASE WHEN ix.indisunique THEN '1' ELSE '0' END) || '|' || " <>
        "(CASE WHEN ix.indisprimary THEN '1' ELSE '0' END) || '|' || " <>
        "(SELECT string_agg(a.attname, ', ' ORDER BY k.ord) " <>
        "FROM unnest(string_to_array(btrim(ix.indkey::text), ' ')::int[]) WITH ORDINALITY AS k(attnum, ord) " <>
        "JOIN pg_attribute a ON a.attrelid = ix.indrelid AND a.attnum = k.attnum) " <>
        "FROM pg_index ix JOIN pg_class i ON i.oid = ix.indexrelid " <>
        "JOIN pg_class t ON t.oid = ix.indrelid JOIN pg_namespace n ON n.oid = t.relnamespace " <>
        "WHERE n.nspname = '" <>
        schema <>
        "' AND t.relname = '" <>
        table <>
        "' ORDER BY i.relname;"

    with {:ok, col_out} <-
           run_query(server_id, pg_command_for(container, database, columns_sql)),
         {:ok, idx_out} <- run_query(server_id, pg_command_for(container, database, indexes_sql)) do
      {:ok, %{columns: parse_pg_columns(col_out), indexes: parse_pg_indexes(idx_out)}}
    end
  end

  defp describe_mysql_table(server_id, database, table, container) do
    columns_sql =
      "SELECT CONCAT('col|', COLUMN_NAME, '|', COLUMN_TYPE, '|', " <>
        "IF(IS_NULLABLE = 'YES', 'yes', 'no'), '|', IFNULL(COLUMN_KEY, ''), '|', " <>
        "IFNULL(COLUMN_DEFAULT, '')) " <>
        "FROM information_schema.COLUMNS " <>
        "WHERE TABLE_SCHEMA = '" <>
        database <>
        "' AND TABLE_NAME = '" <>
        table <>
        "' ORDER BY ORDINAL_POSITION;"

    indexes_sql =
      "SELECT CONCAT('idx|', INDEX_NAME, '|', IF(NON_UNIQUE = 0, '1', '0'), '|', " <>
        "IF(INDEX_NAME = 'PRIMARY', '1', '0'), '|', " <>
        "GROUP_CONCAT(COLUMN_NAME ORDER BY SEQ_IN_INDEX SEPARATOR ', ')) " <>
        "FROM information_schema.STATISTICS " <>
        "WHERE TABLE_SCHEMA = '" <>
        database <>
        "' AND TABLE_NAME = '" <>
        table <>
        "' GROUP BY INDEX_NAME, NON_UNIQUE ORDER BY INDEX_NAME;"

    with {:ok, col_out} <-
           run_query(server_id, mysql_command_for(container, database, columns_sql)),
         {:ok, idx_out} <-
           run_query(server_id, mysql_command_for(container, database, indexes_sql)) do
      {:ok, %{columns: parse_mysql_columns(col_out), indexes: parse_mysql_indexes(idx_out)}}
    end
  end

  # SQLite has no information_schema: `pragma_table_info/1` and
  # `pragma_index_list/1` are the table-valued equivalents. Index
  # columns need one `pragma_index_info/1` round trip per index — the
  # index names come from the database itself, so they reach the SQL
  # only through `sql_literal/1` (quote-doubling), never raw.
  defp describe_sqlite_table(server_id, path, table) do
    literal = sql_literal(table)

    columns_sql =
      "SELECT 'col|' || name || '|' || type || '|' || " <>
        "CASE WHEN \"notnull\" THEN 'no' ELSE 'yes' END || '|' || " <>
        "CASE WHEN pk > 0 THEN 'PK' ELSE '' END || '|' || IFNULL(dflt_value, '') " <>
        "FROM pragma_table_info(" <> literal <> ") ORDER BY cid;"

    indexes_sql =
      "SELECT seq || '|' || name || '|' || \"unique\" || '|' || origin || '|' || partial " <>
        "FROM pragma_index_list(" <> literal <> ");"

    with {:ok, col_out} <- run_query(server_id, sqlite_command(path, columns_sql)),
         {:ok, idx_out} <- run_query(server_id, sqlite_command(path, indexes_sql)),
         {:ok, indexes} <-
           fill_sqlite_index_columns(server_id, path, parse_sqlite_index_list(idx_out)) do
      {:ok, %{columns: parse_mysql_columns(col_out), indexes: indexes}}
    end
  end

  defp fill_sqlite_index_columns(_server_id, _path, []), do: {:ok, []}

  defp fill_sqlite_index_columns(server_id, path, [index | rest]) do
    sql =
      "SELECT 'col|' || name FROM pragma_index_info(" <>
        sql_literal(index.name) <> ") ORDER BY seqno;"

    case run_query(server_id, sqlite_command(path, sql)) do
      {:ok, out} ->
        case fill_sqlite_index_columns(server_id, path, rest) do
          {:ok, indexes} -> {:ok, [%{index | columns: parse_col_lines(out)} | indexes]}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  defp terminate_idle_postgres(server_id, container) do
    sql =
      "SELECT count(*) FILTER (WHERE pg_terminate_backend(pid)) FROM pg_stat_activity " <>
        "WHERE state = 'idle' AND pid <> pg_backend_pid();"

    command =
      if container, do: docker_pg_command(container, sql), else: pg_command(sql)

    case run_query(server_id, command) do
      {:ok, out} ->
        count = out |> first_line() |> parse_int()

        Services.audit(
          server_id,
          "db_terminate_idle",
          container || "postgresql",
          "#{count} idle sessions terminated"
        )

        {:ok, count}

      {:error, _} = error ->
        error
    end
  end

  defp terminate_idle_mysql(server_id, kind, container) do
    ids_sql = "SELECT ID FROM information_schema.PROCESSLIST WHERE COMMAND = 'Sleep';"

    with {:ok, out} <- run_query(server_id, mysql_command_for(container, ids_sql)) do
      case parse_int_lines(out) do
        [] ->
          {:ok, 0}

        ids ->
          kill_sql = Enum.map_join(ids, "; ", &"KILL #{&1}") <> ";"

          case run_query(server_id, mysql_command_for(container, kill_sql)) do
            {:ok, _} ->
              Services.audit(
                server_id,
                "db_terminate_idle",
                container || Atom.to_string(kind),
                "#{length(ids)} idle sessions terminated"
              )

              {:ok, length(ids)}

            {:error, _} = error ->
              error
          end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Parsers (public for tests and reuse)
  # ---------------------------------------------------------------------------

  @doc "Parses `pg_lsclusters --no-header` output into cluster maps."
  def parse_pg_lsclusters(out) when is_binary(out) do
    out
    |> String.split(["\n", "\r\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn line ->
      case String.split(line) do
        [version, name, port, status, owner, datadir | _rest] ->
          case Integer.parse(port) do
            {port_int, ""} ->
              %{
                version: version,
                name: name,
                port: port_int,
                status: status,
                owner: owner,
                datadir: datadir
              }

            _ ->
              nil
          end

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Parses `--version` banners into `%{postgres:, mysql:, mariadb:}` with
  `nil` for engines whose client binary did not answer.
  """
  def parse_engine_versions(out) when is_binary(out) do
    lines = String.split(out, "\n")

    %{
      postgres: find_version(lines, ~r/\(PostgreSQL\)\s+([0-9][0-9A-Za-z._]*)/),
      mysql: find_version(lines, ~r/^\s*mysql\s+Ver\s+([0-9][0-9A-Za-z._]*)/i),
      mariadb: find_version(lines, ~r/^\s*mariadb\s+Ver\s+([0-9][0-9A-Za-z._]*)/i)
    }
  end

  @doc """
  Parses `tbl|<schema>|<name>|<size_bytes>|<row_estimate>` rows (shared
  by the PostgreSQL and MySQL table listings). A negative estimate
  (never analyzed) becomes `nil`.
  """
  def parse_tables(out) when is_binary(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn line ->
      case String.split(line, "|") do
        ["tbl", schema, name, size, rows] ->
          %{
            schema: schema,
            name: name,
            size_bytes: parse_int(size),
            row_estimate: normalize_estimate(parse_int(rows))
          }

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Parses PostgreSQL `col|<name>|<type>|<yes|no>|<default>` rows. The
  default is the rest of the line (it may contain `|`), and an empty
  nullable flag answer means the column accepts NULLs.
  """
  def parse_pg_columns(out) when is_binary(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn line ->
      case String.split(line, "|", parts: 5) do
        ["col", name, type, nullable, default] ->
          %{
            name: name,
            type: type,
            nullable: nullable == "yes",
            default: empty_to_nil(default)
          }

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Parses PostgreSQL `idx|<name>|<unique 0/1>|<primary 0/1>|<columns>`
  rows; the column list is comma-separated and kept in index order.
  """
  def parse_pg_indexes(out) when is_binary(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn line ->
      case String.split(line, "|", parts: 5) do
        ["idx", name, unique, primary, columns] ->
          %{
            name: name,
            unique: unique == "1",
            primary: primary == "1",
            columns: split_columns(columns)
          }

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Parses MySQL/MariaDB `col|<name>|<type>|<yes|no>|<key>|<default>`
  rows. `key` is `PRI`/`UNI`/`MUL` or empty (becomes `nil`); the
  default is the rest of the line and may contain `|`.
  """
  def parse_mysql_columns(out) when is_binary(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn line ->
      case String.split(line, "|", parts: 6) do
        ["col", name, type, nullable, key, default] ->
          %{
            name: name,
            type: type,
            nullable: nullable == "yes",
            key: empty_to_nil(key),
            default: empty_to_nil(default)
          }

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Parses MySQL/MariaDB `idx|...` rows — same wire format as the
  PostgreSQL index rows, so it shares `parse_pg_indexes/1`.
  """
  def parse_mysql_indexes(out) when is_binary(out), do: parse_pg_indexes(out)

  @doc """
  Parses the SQLite section of the detection output: a `sqlite3
  --version` banner line followed by `find -printf '%s|%p'` rows.
  Returns database maps (`%{name: path, size_bytes:, connections: nil}`)
  sorted by size descending; zero-sized files and garbage lines are
  dropped (an empty file is not a database).
  """
  def parse_sqlite_files(out) when is_binary(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn line ->
      case String.split(line, "|", parts: 2) do
        [size, path] ->
          case parse_int(size) do
            n when is_integer(n) and n > 0 and path != "" ->
              %{name: path, size_bytes: n, connections: nil}

            _ ->
              nil
          end

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.size_bytes, :desc)
  end

  @doc """
  Reads the version from a `sqlite3 --version` banner (`3.45.1 2024-…`)
  in the SQLite detection section. `nil` when the CLI did not answer.
  """
  def parse_sqlite_version(out) when is_binary(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find_value(fn line ->
      case String.split(line) do
        [version | _] ->
          if Regex.match?(~r/\A\d+\.\d+/, version), do: version, else: nil

        _ ->
          nil
      end
    end)
  end

  @doc """
  Parses SQLite `col|<name>|<type>|<yes|no>|<key>|<default>` rows —
  the exact wire format `pragma_table_info/1` is projected into, which
  matches the MySQL/MariaDB column rows, so it shares their parser.
  """
  def parse_sqlite_columns(out) when is_binary(out), do: parse_mysql_columns(out)

  # `pragma_index_list/1` rows: seq|name|unique|origin|partial. The
  # `pk` origin is the primary-key index (always unique); columns are
  # filled in afterwards by `fill_sqlite_index_columns/3`.
  defp parse_sqlite_index_list(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn line ->
      case String.split(line, "|") do
        [_seq, name, unique, origin, _partial] ->
          %{
            name: name,
            unique: unique == "1" or origin == "pk",
            primary: origin == "pk",
            columns: []
          }

        _ ->
          nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_col_lines(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&String.starts_with?(&1, "col|"))
    |> Enum.map(&String.trim_leading(&1, "col|"))
  end

  @doc """
  Parses the three-statement psql output: a `version|port` line, `db|`
  rows, and a trailing bare integer with the total connection count.
  """
  def parse_pg_query(out) when is_binary(out) do
    lines =
      out
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    {version, port} =
      case lines do
        [first | _] ->
          case String.split(first, "|") do
            [ver, port_str] -> {ver, parse_int(port_str)}
            _ -> {nil, nil}
          end

        [] ->
          {nil, nil}
      end

    databases =
      lines
      |> Enum.filter(&String.starts_with?(&1, "db|"))
      |> Enum.map(fn line ->
        parts = String.split(line, "|")
        reversed = Enum.reverse(parts)

        %{
          name: parts |> Enum.slice(1, max(length(parts) - 3, 0)) |> Enum.join("|"),
          size_bytes: parse_int(Enum.at(reversed, 1)),
          connections: parse_int(List.first(reversed))
        }
      end)

    total =
      lines
      |> List.last()
      |> parse_int()

    %{version: version, port: port, databases: databases, total_connections: total}
  end

  @doc """
  Parses the tagged single-statement MySQL output (`ver|`, `db|`, `conn|`,
  `total|` rows). Databases are sorted by size descending.
  """
  def parse_mysql_query(out) when is_binary(out) do
    rows =
      out
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    port =
      Enum.find_value(rows, fn
        "ver|" <> rest -> parse_int(rest)
        _ -> nil
      end) || parse_port_line(out)

    total =
      Enum.find_value(rows, fn
        "total|" <> rest -> parse_int(rest)
        _ -> nil
      end)

    conns =
      Enum.reduce(rows, %{}, fn
        "conn|" <> rest, acc ->
          case String.split(rest, "|") do
            [name, count] -> Map.put(acc, name, parse_int(count))
            _ -> acc
          end

        _, acc ->
          acc
      end)

    databases =
      rows
      |> Enum.filter(&String.starts_with?(&1, "db|"))
      |> Enum.map(fn line ->
        parts = String.split(line, "|")
        name = Enum.at(parts, 1)
        size = parts |> Enum.drop(2) |> List.first()

        %{name: name, size_bytes: parse_int(size), connections: Map.get(conns, name)}
      end)
      |> Enum.sort_by(&(&1.size_bytes || 0), :desc)

    %{port: port, databases: databases, total_connections: total}
  end

  @doc "Keeps only lines that are plain integers (e.g. MySQL process ids)."
  def parse_int_lines(out) when is_binary(out) do
    out
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.flat_map(fn line ->
      case Integer.parse(line) do
        {n, ""} -> [n]
        _ -> []
      end
    end)
  end

  @doc """
  Finds a published port in mysql client output (the Docker query path
  runs the client against the container's local socket, whose `@@port`
  is the container port, so `@mysql_query`'s `ver|` row already carries
  it; this regex is the fallback for banners that print one).
  """
  def parse_port_line(out) when is_binary(out) do
    case Regex.run(~r/port\s+(\d+)/i, out) do
      [_, port] -> parse_int(port)
      _ -> nil
    end
  end

  defp parse_docker_port(ports) do
    case Regex.run(~r/:(\d+)->/, ports) do
      [_, port] -> parse_int(port)
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Internals: engine assembly
  # ---------------------------------------------------------------------------

  defp build_engines(server_id, detection_out) do
    {clusters_out, rest} = split_section(detection_out, "__VERSIONS__")
    {versions_out, active_out} = split_section(rest, "__ACTIVE__")
    # Split from the tail backwards so a missing marker never swallows
    # the sections after it (e.g. no `__DOCKER__` but `__SQLITE__` present).
    {before_sqlite, sqlite_out} = split_section(active_out, "__SQLITE__")
    {active_out, docker_out} = split_section(before_sqlite, "__DOCKER__")

    clusters = parse_pg_lsclusters(clusters_out)
    versions = parse_engine_versions(versions_out)

    active_lines =
      active_out
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    pg_active = Enum.at(active_lines, 2)

    host_engines =
      if clusters != [] or versions.postgres do
        [postgres_engine(server_id, clusters, versions, pg_active)]
      else
        []
      end

    host_engines =
      case mysql_family(versions) do
        nil -> host_engines
        family -> host_engines ++ [mysql_engine(server_id, family, active_lines)]
      end

    host_engines ++ docker_engines(server_id, docker_out) ++ sqlite_engines(sqlite_out)
  end

  defp postgres_engine(server_id, clusters, versions, pg_active) do
    base = %{
      kind: :postgres,
      label: "PostgreSQL",
      version: versions.postgres || cluster_version(clusters),
      status: pg_status(clusters, pg_active),
      port: cluster_port(clusters),
      unit: pg_unit(clusters, pg_active),
      source: :host,
      container: nil,
      databases: [],
      total_connections: nil,
      detail_error: nil,
      clusters: clusters
    }

    case run_query(server_id, pg_command()) do
      {:ok, out} ->
        parsed = parse_pg_query(out)

        %{
          base
          | version: parsed.version || base.version,
            port: base.port || parsed.port,
            databases: parsed.databases,
            total_connections: parsed.total_connections
        }

      {:error, message} ->
        %{base | detail_error: message}
    end
  end

  defp mysql_family(%{mariadb: version}) when is_binary(version) do
    %{kind: :mariadb, label: "MariaDB", version: version, unit: "mariadb", active_index: 1}
  end

  defp mysql_family(%{mysql: version}) when is_binary(version) do
    %{kind: :mysql, label: "MySQL", version: version, unit: "mysql", active_index: 0}
  end

  defp mysql_family(_versions), do: nil

  defp mysql_engine(server_id, family, active_lines) do
    base = %{
      kind: family.kind,
      label: family.label,
      version: family.version,
      status: active_word(Enum.at(active_lines, family.active_index)),
      port: nil,
      unit: family.unit,
      source: :host,
      container: nil,
      databases: [],
      total_connections: nil,
      detail_error: nil,
      clusters: []
    }

    case run_query(server_id, mysql_command(@mysql_query)) do
      {:ok, out} ->
        parsed = parse_mysql_query(out)

        %{
          base
          | port: parsed.port,
            databases: parsed.databases,
            total_connections: parsed.total_connections
        }

      {:error, message} ->
        %{base | detail_error: message}
    end
  end

  # SQLite on the host: one file engine whose "databases" are the files
  # found during detection. No unit, no port, no connections — and no
  # extra SSH round trip, since detection already enumerated them. When
  # the `sqlite3` CLI is missing the banner is absent too, which is how
  # the detail_error below is decided.
  defp sqlite_engines(sqlite_out) do
    case parse_sqlite_files(sqlite_out) do
      [] ->
        []

      databases ->
        version = parse_sqlite_version(sqlite_out)

        [
          %{
            kind: :sqlite,
            label: "SQLite",
            version: version,
            status: :unknown,
            port: nil,
            unit: nil,
            source: :host,
            container: nil,
            databases: databases,
            total_connections: nil,
            detail_error:
              if(version,
                do: nil,
                else: "sqlite3 CLI not found on this server — table/schema browsing unavailable."
              ),
            clusters: []
          }
        ]
    end
  end

  # Docker engines: databases discovered inside containers share the very
  # same cards and tables as host engines. The container name is the
  # identity, so several containers of one engine can coexist on a server
  # (e.g. `pg-main` and `pg-analytics` side by side with host PostgreSQL).

  defp docker_engines(server_id, docker_out) do
    if String.contains?(docker_out, "__DOCKER_UNAVAILABLE__") do
      [docker_unavailable_engine()]
    else
      docker_out
      |> Services.parse_docker_ps()
      |> Enum.flat_map(fn container ->
        case docker_family(container) do
          nil ->
            []

          family ->
            [build_docker_engine(server_id, family, normalize_docker_container(container))]
        end
      end)
    end
  end

  # Containers from Services.parse_docker_ps/1 normalized to the shape
  # build_docker_engine/3 expects.
  defp normalize_docker_container(container) do
    %{
      name: container.name,
      running: container.state == "running",
      port: parse_docker_port(container.ports)
    }
  end

  # A failed `docker` invocation (not installed, not in PATH for the SSH
  # user, or no permission on the daemon socket) must not fail silently:
  # surface one diagnostic card instead of an empty Docker section.
  defp docker_unavailable_engine do
    %{
      kind: :docker,
      label: "Docker",
      version: nil,
      status: :unknown,
      port: nil,
      unit: nil,
      source: :host,
      container: nil,
      databases: [],
      total_connections: nil,
      detail_error:
        "Docker CLI unreachable over SSH (not installed, not in PATH, or no permission) — container databases cannot be listed.",
      clusters: []
    }
  end

  # Classify by image first, then by container name. The image rules cover
  # Postgres forks whose repo has no "postgres" substring (pgvector,
  # PostGIS, TimescaleDB); the name fallback covers custom-built images,
  # whose compose service is usually named after the engine it runs.
  defp docker_family(%{image: image, name: name}) do
    image = String.downcase(image)
    name = String.downcase(name)

    cond do
      String.contains?(image, "mariadb") -> %{kind: :mariadb, label: "MariaDB"}
      String.contains?(image, "mysql") -> %{kind: :mysql, label: "MySQL"}
      postgres_image?(image) -> %{kind: :postgres, label: "PostgreSQL"}
      String.contains?(name, "mariadb") -> %{kind: :mariadb, label: "MariaDB"}
      String.contains?(name, "mysql") -> %{kind: :mysql, label: "MySQL"}
      postgres_name?(name) -> %{kind: :postgres, label: "PostgreSQL"}
      true -> nil
    end
  end

  defp postgres_image?(image) do
    Enum.any?(["postgres", "postgis", "pgvector", "timescale"], &String.contains?(image, &1))
  end

  defp postgres_name?(name) do
    name
    |> String.split(["-", "_", "."])
    |> Enum.any?(&(&1 in ["pg", "postgres", "postgresql", "pgsql"]))
  end

  defp build_docker_engine(server_id, family, container) do
    base = %{
      kind: family.kind,
      label: family.label,
      version: nil,
      status: if(container.running, do: :running, else: :stopped),
      port: container.port,
      unit: nil,
      source: :docker,
      container: container.name,
      databases: [],
      total_connections: nil,
      detail_error: nil,
      clusters: []
    }

    if container.running do
      fill_docker_details(server_id, family, container, base)
    else
      base
    end
  end

  defp fill_docker_details(server_id, %{kind: :postgres}, container, base) do
    case run_query(server_id, docker_pg_command(container.name, @pg_query)) do
      {:ok, out} ->
        parsed = parse_pg_query(out)

        %{
          base
          | version: parsed.version,
            port: base.port || parsed.port,
            databases: parsed.databases,
            total_connections: parsed.total_connections
        }

      {:error, message} ->
        %{base | detail_error: message}
    end
  end

  defp fill_docker_details(server_id, _family, container, base) do
    case run_query(server_id, docker_mysql_command(container.name, @mysql_query)) do
      {:ok, out} ->
        parsed = parse_mysql_query(out)

        %{
          base
          | port: base.port || parsed.port,
            databases: parsed.databases,
            total_connections: parsed.total_connections
        }

      {:error, message} ->
        %{base | detail_error: message}
    end
  end

  defp pg_status(clusters, pg_active) do
    cond do
      Enum.any?(clusters, &(&1.status == "online")) -> :running
      clusters != [] -> :stopped
      true -> active_word(pg_active)
    end
  end

  defp pg_unit([cluster], _pg_active), do: "postgresql@#{cluster.version}-#{cluster.name}"
  defp pg_unit([], pg_active) when pg_active in ["active", "inactive", "failed"], do: "postgresql"
  defp pg_unit(_clusters, _pg_active), do: nil

  defp cluster_version([cluster | _]), do: cluster.version
  defp cluster_version([]), do: nil

  defp cluster_port([cluster | _]), do: cluster.port
  defp cluster_port([]), do: nil

  defp active_word(word) when word in ["active", "activating", "reloading"], do: :running
  defp active_word(word) when word in ["inactive", "failed", "deactivating"], do: :stopped
  defp active_word(_), do: :unknown

  # ---------------------------------------------------------------------------
  # Internals: commands
  # ---------------------------------------------------------------------------

  defp detection_command do
    "pg_lsclusters --no-header 2>/dev/null; echo __VERSIONS__; " <>
      "psql --version 2>/dev/null; mysql --version 2>/dev/null; mariadb --version 2>/dev/null; " <>
      "echo __ACTIVE__; systemctl is-active mysql mariadb 2>/dev/null; " <>
      "systemctl is-active postgresql 2>/dev/null; echo __DOCKER__; " <>
      "docker ps -a --format '{{json .}}' 2>/dev/null || echo __DOCKER_UNAVAILABLE__; " <>
      "echo __SQLITE__; sqlite3 --version 2>/dev/null; " <>
      "find /var/lib /srv /opt /var/www /home /root -maxdepth 6 -type f " <>
      "\\( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \\) " <>
      "-printf '%s|%p\\n' 2>/dev/null | head -50"
  end

  defp pg_command do
    ver_sql = "SELECT current_setting('server_version') || '|' || current_setting('port');"
    total_sql = "SELECT count(*) FROM pg_stat_activity;"

    inner =
      "psql -At -X -c #{Text.shell_quote(ver_sql)} " <>
        "-c #{Text.shell_quote(@pg_query)} -c #{Text.shell_quote(total_sql)}"

    "su postgres -c #{Text.shell_quote(inner)} 2>&1"
  end

  defp pg_command(sql) do
    inner = "psql -At -X -c #{Text.shell_quote(sql)}"
    "su postgres -c #{Text.shell_quote(inner)} 2>&1"
  end

  defp mysql_command(sql) do
    "mysql --batch --skip-column-names -e #{Text.shell_quote(sql)} 2>&1"
  end

  # Read-only against a database file: `-readonly` makes the CLI refuse
  # writes (and refuse to create the file when the path is wrong, which
  # would otherwise litter the server). The path is validated as an
  # absolute `*.db|*.sqlite|*.sqlite3` path before this is built.
  defp sqlite_command(path, sql) do
    "sqlite3 -readonly -batch -noheader -separator '|' " <>
      "#{Text.shell_quote(path)} #{Text.shell_quote(sql)} 2>&1"
  end

  # Same as `mysql_command/1` but with the database selected via a
  # quoted `--database` argument, never inside the SQL.
  defp mysql_command_db(database, sql) do
    "mysql --batch --skip-column-names --database=#{Text.shell_quote(database)} -e #{Text.shell_quote(sql)} 2>&1"
  end

  # Queries a PostgreSQL container in place: `docker exec` runs psql as
  # the postgres user; official images trust local connections, and when
  # a password is required it is read from the container's own
  # environment — it never travels in the command string.
  defp docker_pg_command(container, sql) do
    inner =
      ~s|u="${POSTGRES_USER:-postgres}"; PGPASSWORD="${POSTGRES_PASSWORD:-}" psql -X -A -t -U "$u" -d postgres -c #{Text.shell_quote(sql)}|

    "docker exec #{Text.shell_quote(container)} sh -c #{Text.shell_quote(inner)} 2>&1"
  end

  # Same as `pg_command/1` but connected to a specific database: the
  # name travels as a quoted `-d` argument, never inside the SQL.
  defp pg_command_db(database, sql) do
    inner =
      "psql -At -X -d #{Text.shell_quote(database)} -c #{Text.shell_quote(sql)}"

    "su postgres -c #{Text.shell_quote(inner)} 2>&1"
  end

  defp docker_pg_command_db(container, database, sql) do
    inner =
      ~s|u="${POSTGRES_USER:-postgres}"; PGPASSWORD="${POSTGRES_PASSWORD:-}" psql -X -A -t -U "$u" -d #{Text.shell_quote(database)} -c #{Text.shell_quote(sql)}|

    "docker exec #{Text.shell_quote(container)} sh -c #{Text.shell_quote(inner)} 2>&1"
  end

  # Same idea for MySQL/MariaDB containers: the root password comes from
  # the container's own MYSQL_*/MARIADB_* environment, falling back to
  # socket auth where the image allows it (e.g. MariaDB unix_socket).
  defp docker_mysql_command(container, sql) do
    inner =
      ~s|pw="${MYSQL_ROOT_PASSWORD:-${MARIADB_ROOT_PASSWORD:-}}"; if [ -n "$pw" ]; then mysql -uroot -p"$pw" -N -e #{Text.shell_quote(sql)}; else mysql -uroot -N -e #{Text.shell_quote(sql)}; fi|

    "docker exec #{Text.shell_quote(container)} sh -c #{Text.shell_quote(inner)} 2>&1"
  end

  defp docker_mysql_command_db(container, database, sql) do
    inner =
      ~s|pw="${MYSQL_ROOT_PASSWORD:-${MARIADB_ROOT_PASSWORD:-}}"; if [ -n "$pw" ]; then mysql -uroot -p"$pw" -N --database=#{Text.shell_quote(database)} -e #{Text.shell_quote(sql)}; else mysql -uroot -N --database=#{Text.shell_quote(database)} -e #{Text.shell_quote(sql)}; fi|

    "docker exec #{Text.shell_quote(container)} sh -c #{Text.shell_quote(inner)} 2>&1"
  end

  defp pg_command_for(nil, database, sql), do: pg_command_db(database, sql)

  defp pg_command_for(container, database, sql),
    do: docker_pg_command_db(container, database, sql)

  defp mysql_command_for(nil, sql), do: mysql_command(sql)
  defp mysql_command_for(container, sql), do: docker_mysql_command(container, sql)

  defp mysql_command_for(nil, database, sql), do: mysql_command_db(database, sql)

  defp mysql_command_for(container, database, sql),
    do: docker_mysql_command_db(container, database, sql)

  defp run_query(server_id, command) do
    case Fleet.exec(server_id, command) do
      {:ok, %{stdout: out, status: 0}} ->
        case error_line(out) do
          nil -> {:ok, out}
          message -> {:error, message}
        end

      {:ok, %{stdout: out, stderr: err}} ->
        {:error, first_line(err) || first_line(out) || error_line(out) || "query failed"}

      {:error, _} = error ->
        error
    end
  end

  # ---------------------------------------------------------------------------
  # Internals: small helpers
  # ---------------------------------------------------------------------------

  defp valid_identifier(value, error) when is_binary(value) and byte_size(value) <= 200 do
    case Services.validate_name(value) do
      :ok -> :ok
      {:error, _} -> {:error, error}
    end
  end

  defp valid_identifier(_value, error), do: {:error, error}

  defp normalize_estimate(n) when is_integer(n) and n >= 0, do: n
  defp normalize_estimate(_), do: nil

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value

  defp split_columns(""), do: []

  defp split_columns(columns) do
    columns
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp valid_unit(unit) when is_binary(unit) and byte_size(unit) <= 200 do
    case Services.validate_name(unit) do
      :ok -> :ok
      {:error, _} -> {:error, :invalid_unit}
    end
  end

  defp valid_unit(_unit), do: {:error, :invalid_unit}

  defp valid_container(nil), do: :ok

  defp valid_container(name) when is_binary(name) and byte_size(name) <= 200 do
    case Services.validate_name(name) do
      :ok -> :ok
      {:error, _} -> {:error, :invalid_container}
    end
  end

  defp valid_container(_name), do: {:error, :invalid_container}

  # SQLite databases are addressed by absolute file path, which the
  # `Services.validate_name/1` character set rejects (`/` is not in it),
  # so paths get their own strict shape: absolute, no empty or `..`
  # segments, no shell/SQL metacharacters, known extension.
  defp valid_sqlite_path(path) when is_binary(path) and byte_size(path) <= 500 do
    cond do
      String.contains?(path, "..") ->
        {:error, :invalid_database}

      not String.ends_with?(path, [".db", ".sqlite", ".sqlite3"]) ->
        {:error, :invalid_database}

      Regex.match?(~r{\A/[A-Za-z0-9_@:.+=,~-]+(?:/[A-Za-z0-9_@:.+=,~-]+)*\z}, path) ->
        :ok

      true ->
        {:error, :invalid_database}
    end
  end

  defp valid_sqlite_path(_path), do: {:error, :invalid_database}

  # SQLite browsing is host-only: a container argument is never valid.
  defp valid_sqlite_container(nil), do: :ok
  defp valid_sqlite_container(_container), do: {:error, :invalid_container}

  # Single-quoted SQL literal with quote-doubling — used for names that
  # come back from the database itself (index names), which cannot be
  # saved by identifier validation.
  defp sql_literal(value), do: "'" <> String.replace(value, "'", "''") <> "'"

  defp split_section(out, marker) do
    case String.split(out, marker, parts: 2) do
      [before, after_] -> {before, after_}
      [whole] -> {whole, ""}
    end
  end

  defp find_version(lines, regex) do
    Enum.find_value(lines, fn line ->
      case Regex.run(regex, line) do
        [_, version] -> version
        _ -> nil
      end
    end)
  end

  defp error_line(out) do
    case first_line(out) do
      nil -> nil
      line -> if Regex.match?(~r/(^|\b)(ERROR|FATAL)\b|su:/, line), do: line, else: nil
    end
  end

  defp first_line(nil), do: nil

  defp first_line(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != ""))
    |> slice_or_nil()
  end

  defp slice_or_nil(nil), do: nil
  defp slice_or_nil(line), do: String.slice(line, 0, 200)

  defp parse_int(nil), do: nil

  defp parse_int(value) when is_integer(value), do: value

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, _rest} -> n
      :error -> nil
    end
  end
end
