defmodule DeferBeginTest do
  use ExUnit.Case, async: true

  defp start_counting_proxy(target_port) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, proxy_port} = :inet.port(listen)
    counter = :counters.new(1, [:atomics])

    acceptor =
      spawn(fn ->
        case :gen_tcp.accept(listen, 5_000) do
          {:ok, client} ->
            {:ok, server} =
              :gen_tcp.connect({127, 0, 0, 1}, target_port, [:binary, active: false])

            relay_loop(client, server, counter)

          {:error, _} ->
            :ok
        end
      end)

    {proxy_port, counter, listen, acceptor}
  end

  defp relay_loop(client, server, counter) do
    :inet.setopts(client, active: true)
    :inet.setopts(server, active: true)
    relay_msgs(client, server, counter, :idle)
  end

  defp relay_msgs(client, server, counter, dir) do
    receive do
      {:tcp, ^client, data} ->
        if dir != :c2s, do: :counters.add(counter, 1, 1)
        :ok = :gen_tcp.send(server, data)
        relay_msgs(client, server, counter, :c2s)

      {:tcp, ^server, data} ->
        :ok = :gen_tcp.send(client, data)
        relay_msgs(client, server, counter, :s2c)

      {:tcp_closed, _} ->
        :gen_tcp.close(client)
        :gen_tcp.close(server)

      {:tcp_error, _, _} ->
        :gen_tcp.close(client)
        :gen_tcp.close(server)
    end
  end

  defp start_proxied_conn do
    target_port = String.to_integer(System.get_env("PGPORT", "5432"))
    {proxy_port, counter, listen, acceptor} = start_counting_proxy(target_port)

    {:ok, pid} =
      Postgrex.start_link(
        database: "postgrex_test",
        hostname: "127.0.0.1",
        port: proxy_port,
        backoff_type: :stop,
        max_restarts: 0
      )

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      :gen_tcp.close(listen)
      if Process.alive?(acceptor), do: Process.exit(acceptor, :kill)
    end)

    # Complete connection bootstrap before counting round trips
    Postgrex.query!(pid, "SELECT 1", [])
    {pid, counter}
  end

  defp count_trips(counter, fun) do
    before = :counters.get(counter, 1)
    result = fun.()
    {result, :counters.get(counter, 1) - before}
  end

  test "empty deferred transaction sends 0 round trips on commit and rollback" do
    {pid, counter} = start_proxied_conn()

    {{:ok, :empty}, trips_commit} =
      count_trips(counter, fn ->
        Postgrex.transaction(pid, fn _conn -> :empty end, defer_begin: true)
      end)

    assert trips_commit == 0

    {{:error, :abort}, trips_rollback} =
      count_trips(counter, fn ->
        Postgrex.transaction(pid, fn conn -> Postgrex.rollback(conn, :abort) end,
          defer_begin: true
        )
      end)

    assert trips_rollback == 0

    # Connection remains healthy and idle
    assert {:ok, %Postgrex.Result{rows: [[1]]}} = Postgrex.query(pid, "SELECT 1", [])
  end

  test "deferred transaction merges BEGIN + warm cached query into 1 RT (2 RTs total vs 3 RTs)" do
    {pid, counter} = start_proxied_conn()

    # Warm the named statement cache
    assert {:ok, %Postgrex.Result{rows: [[42]]}} =
             Postgrex.query(pid, "SELECT $1::int4", [42], cache_statement: "defer_cached_int4")

    # Baseline eager transaction: BEGIN (1) + query (1) + COMMIT (1) = 3 RTs
    {{:ok, %Postgrex.Result{rows: [[7]]}}, eager_trips} =
      count_trips(counter, fn ->
        Postgrex.transaction(pid, fn conn ->
          Postgrex.query!(conn, "SELECT $1::int4", [7], cache_statement: "defer_cached_int4")
        end)
      end)

    assert eager_trips == 3

    # Deferred transaction: BEGIN+query (1) + COMMIT (1) = 2 RTs
    {{:ok, %Postgrex.Result{rows: [[9]]}}, deferred_trips} =
      count_trips(counter, fn ->
        Postgrex.transaction(
          pid,
          fn conn ->
            Postgrex.query!(conn, "SELECT $1::int4", [9], cache_statement: "defer_cached_int4")
          end,
          defer_begin: true
        )
      end)

    assert deferred_trips == 2
  end

  test "deferred read_only + set_local transaction merges BEGIN + SET LOCAL + query (2 RTs total vs 5 RTs)" do
    {pid, counter} = start_proxied_conn()

    sql =
      "SELECT current_setting('transaction_read_only'), current_setting('statement_timeout'), current_setting('app.tenant_id', true), $1::int4"

    assert {:ok, _} = Postgrex.query(pid, sql, [1], cache_statement: "defer_rls_probe")

    {{:ok, %Postgrex.Result{rows: [["on", "5s", "tenant_42", 99]]}}, trips} =
      count_trips(counter, fn ->
        Postgrex.transaction(
          pid,
          fn conn ->
            Postgrex.query!(conn, sql, [99], cache_statement: "defer_rls_probe")
          end,
          defer_begin: true,
          read_only: true,
          set_local: [{"statement_timeout", "5000ms"}, {"app.tenant_id", "tenant_42"}]
        )
      end)

    assert trips == 2

    # Settings were transaction-local and do not leak after transaction ends
    assert {:ok, %Postgrex.Result{rows: [["off", nil]]}} =
             Postgrex.query(
               pid,
               "SELECT current_setting('transaction_read_only'), nullif(current_setting('app.tenant_id', true), '')",
               []
             )
  end

  test "read_only deferred transaction refuses writes and rolls back cleanly" do
    {pid, _counter} = start_proxied_conn()

    assert {:error, :rollback} =
             Postgrex.transaction(
               pid,
               fn conn ->
                 assert {:error, %Postgrex.Error{postgres: %{code: :read_only_sql_transaction}}} =
                          Postgrex.query(conn, "CREATE TEMP TABLE should_fail (id int)", [])
               end,
               defer_begin: true,
               read_only: true
             )

    # Connection is idle and reusable
    assert {:ok, %Postgrex.Result{rows: [[1]]}} = Postgrex.query(pid, "SELECT 1", [])
  end

  test "set_local error aborts transaction before pipelined query executes and leaves connection healthy" do
    {pid, _counter} = start_proxied_conn()
    assert {:ok, _} = Postgrex.query(pid, "SELECT $1::int4", [1], cache_statement: "defer_err_q")

    assert {:error, :rollback} =
             Postgrex.transaction(
               pid,
               fn conn ->
                 assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
                          Postgrex.query(conn, "SELECT $1::int4", [1],
                            cache_statement: "defer_err_q"
                          )
               end,
               defer_begin: true,
               read_only: true,
               set_local: [{"statement_timeout", "not_a_duration"}]
             )

    assert {:ok, %Postgrex.Result{rows: [[2]]}} = Postgrex.query(pid, "SELECT 2", [])
  end

  test "deferred transaction works with nested savepoints, text queries, and cold queries" do
    {pid, _counter} = start_proxied_conn()

    # TextQuery
    assert {:ok, %Postgrex.Result{rows: [["on"]]}} =
             Postgrex.transaction(
               pid,
               fn conn ->
                 Postgrex.query!(conn, "SHOW transaction_read_only", [], query_type: :text)
               end,
               defer_begin: true,
               read_only: true
             )

    # Nested savepoint inside deferred transaction
    assert {:ok, {:ok, %Postgrex.Result{rows: [[123]]}}} =
             Postgrex.transaction(
               pid,
               fn conn ->
                 Postgrex.transaction(
                   conn,
                   fn sp -> Postgrex.query!(sp, "SELECT 123", []) end,
                   mode: :savepoint
                 )
               end,
               defer_begin: true,
               read_only: true
             )
  end
end
