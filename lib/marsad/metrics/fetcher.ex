defmodule Marsad.Metrics.Fetcher do
  @moduledoc """
  Singleflight + short-TTL cache in front of SSH metric fetches.

  Before this module every connected DesktopLive tab ran its own
  `SysInfo.fetch/1` and `top_processes/2` per tick and persisted its own
  snapshot row — N tabs meant N SSH round-trips and N duplicate rows.
  Now concurrent callers for the same server share ONE in-flight fetch,
  results younger than the caller's TTL are served from cache, and this
  process is the single writer of snapshots (plus the occasional
  rollup fold that used to live in the LiveView).

  Errors are never cached (the next caller retries immediately), and a
  `force: true` call always bypasses the cache (manual refresh button).
  """

  use GenServer

  alias Marsad.Fleet.SysInfo
  alias Marsad.Metrics

  # --- client API -----------------------------------------------------------

  def start_link(opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__, opts: opts)
  end

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Snapshot for `server_id`: cached when younger than `ttl_ms`, otherwise
  fetched over SSH (deduplicated across concurrent callers). Blocks the
  caller until the fetch completes; SSH execs carry their own timeouts.
  """
  def fetch_snapshot(server_id, ttl_ms, force \\ false) do
    GenServer.call(__MODULE__, {:fetch, server_id, :snapshot, ttl_ms, force}, :infinity)
  end

  @doc "Top-process list for `server_id`, same singleflight/cache semantics."
  def fetch_procs(server_id, ttl_ms, force \\ false) do
    GenServer.call(__MODULE__, {:fetch, server_id, :procs, ttl_ms, force}, :infinity)
  end

  # --- server ----------------------------------------------------------------

  @impl true
  def init(_opts), do: {:ok, %{cache: %{}, pending: %{}}}

  @impl true
  def handle_call({:fetch, server_id, kind, ttl_ms, force}, from, state) do
    key = {kind, server_id}
    now = System.monotonic_time(:millisecond)

    cond do
      not force and fresh?(state.cache[key], now, ttl_ms) ->
        {:reply, elem(state.cache[key], 0), state}

      Map.has_key?(state.pending, key) ->
        {:noreply, update_in(state.pending[key], &[from | &1])}

      true ->
        fetcher = self()

        Task.start_link(fn ->
          send(fetcher, {:fetch_done, key, fetch_remote(kind, server_id)})
        end)

        {:noreply, put_in(state.pending[key], [from])}
    end
  end

  @impl true
  def handle_info({:fetch_done, {:snapshot, sid} = key, result}, state) do
    persist_snapshot(sid, result)
    finish(key, result, state)
  end

  def handle_info({:fetch_done, key, result}, state) do
    finish(key, result, state)
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- internals --------------------------------------------------------------

  defp fresh?({_result, fetched_at_ms}, now, ttl_ms), do: now - fetched_at_ms < ttl_ms
  defp fresh?(_, _, _), do: false

  defp finish(key, result, state) do
    waiters = Map.get(state.pending, key, [])

    # Errors are not cached: the next caller retries the SSH fetch at once.
    cache =
      case result do
        {:ok, _} -> Map.put(state.cache, key, {result, System.monotonic_time(:millisecond)})
        _ -> state.cache
      end

    state = %{state | pending: Map.delete(state.pending, key), cache: cache}

    Enum.each(waiters, &GenServer.reply(&1, result))
    {:noreply, state}
  end

  defp fetch_remote(:snapshot, server_id) do
    try do
      SysInfo.fetch(server_id)
    rescue
      e -> {:error, e}
    catch
      :exit, reason -> {:error, reason}
    end
  end

  defp fetch_remote(:procs, server_id) do
    try do
      SysInfo.top_processes(server_id)
    rescue
      e -> {:error, e}
    catch
      :exit, reason -> {:error, reason}
    end
  end

  # Single writer: moved from DesktopLive's metrics_result handler.
  defp persist_snapshot(_sid, {:error, _}), do: :ok

  defp persist_snapshot(sid, {:ok, snap}) do
    try do
      Metrics.create_snapshot(%{
        server_id: sid,
        load1: snap.load1,
        load5: snap.load5,
        load15: snap.load15,
        cores: snap.cores,
        mem_total_mb: snap.mem_total_mb,
        mem_used_mb: snap.mem_used_mb,
        disk_total_mb: snap.disk_total_mb,
        disk_used_mb: snap.disk_used_mb,
        disk_pct: snap.disk_pct,
        disks: Jason.encode!(Map.get(snap, :disks, [])),
        cpu_per_core: Jason.encode!(Map.get(snap, :cpu_per_core, [])),
        net_rx_mb: Map.get(snap, :net_rx_mb),
        net_tx_mb: Map.get(snap, :net_tx_mb),
        swap_total_mb: Map.get(snap, :swap_total_mb),
        swap_used_mb: Map.get(snap, :swap_used_mb),
        disk_read_mb: Map.get(snap, :disk_read_mb),
        disk_write_mb: Map.get(snap, :disk_write_mb)
      })
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    # Fold aged snapshots into hourly rollups occasionally (1% chance)
    if :rand.uniform(100) == 1 do
      Task.start(fn -> Metrics.rollup_and_prune() end)
    end

    :ok
  end
end
