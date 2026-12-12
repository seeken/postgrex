defmodule GeneralPipelineTest do
  use ExUnit.Case, async: true

  defp start_counting_proxy(target_port) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, proxy_port} = :inet.port(listen)
    counter = :counters.new(1, [:atomics])

    acceptor = spawn(fn -> accept_loop(listen, target_port, counter) end)

    {proxy_port, counter, listen, acceptor}
  end

  defp accept_loop(listen, target_port, counter) do
    case :gen_tcp.accept(listen, 5_000) do
      {:ok, client} ->
        relay =
          spawn(fn ->
            receive do
              :ready ->
                {:ok, server} =
                  :gen_tcp.connect({127, 0, 0, 1}, target_port, [:binary, active: false])

                :inet.setopts(client, active: true)
                :inet.setopts(server, active: true)
                relay_msgs(client, server, counter, :idle)
            end
          end)

        :ok = :gen_tcp.controlling_process(client, relay)
        send(relay, :ready)
        accept_loop(listen, target_port, counter)

      {:error, _} ->
        :ok
    end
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

  defp start_proxied_conn(extra_opts \\ []) do
    target_port = String.to_integer(System.get_env("PGPORT", "5432"))
    {proxy_port, counter, listen, acceptor} = start_counting_proxy(target_port)

    {:ok, pid} =
      Postgrex.start_link(
        Keyword.merge(
          [
            database: "postgrex_test",
            hostname: "127.0.0.1",
            port: proxy_port,
            backoff_type: :stop,
            max_restarts: 0
          ],
          extra_opts
        )
      )

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      :gen_tcp.close(listen)
      if Process.alive?(acceptor), do: Process.exit(acceptor, :kill)
    end)

    Postgrex.query!(pid, "SELECT 1", [])
    {pid, counter}
  end

  defp count_trips(counter, fun) do
    before = :counters.get(counter, 1)
    result = fun.()
    {result, :counters.get(counter, 1) - before}
  end

  test "batches multiple prepared queries with rich binary types in 1 RT" do
    {pid, counter} = start_proxied_conn()

    q_types =
      Postgrex.prepare!(
        pid,
        "pipe_types",
        "SELECT $1::int4, $2::numeric, $3::uuid, $4::jsonb, $5::int4[]"
      )

    q_count = Postgrex.prepare!(pid, "pipe_count", "SELECT $1::text, length($1::text)")

    uuid = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16>>
    dec = Decimal.new("1234.50")

    {{:ok, [{:ok, res1}, {:ok, res2}]}, trips} =
      count_trips(counter, fn ->
        Postgrex.pipeline(pid, [
          {q_types, [42, dec, uuid, %{"k" => "v"}, [10, 20, 30]]},
          {q_count, ["selecto"]}
        ])
      end)

    assert trips == 1
    assert res1.rows == [[42, dec, uuid, %{"k" => "v"}, [10, 20, 30]]]
    assert res2.rows == [["selecto", 7]]
  end

  test "guarded READ ONLY + set_local + prepared query + ROLLBACK runs in 1 RT" do
    {pid, counter} = start_proxied_conn()

    q_read =
      Postgrex.prepare!(
        pid,
        "pipe_guarded_read",
        "SELECT current_setting('transaction_read_only'), current_setting('statement_timeout'), current_setting('app.tenant_id', true), $1::int8"
      )

    {{:ok, [{:ok, r_open}, {:ok, r_data}, {:ok, r_close}]}, trips} =
      count_trips(counter, fn ->
        Postgrex.pipeline(pid, [
          {:simple,
           "BEGIN READ ONLY; SELECT pg_catalog.set_config('statement_timeout', '5000ms', true), pg_catalog.set_config('app.tenant_id', 't_99', true)"},
          {q_read, [123_456]},
          :sync,
          {:simple, "ROLLBACK"}
        ])
      end)

    assert trips == 1
    assert r_open.command == :select
    assert r_data.rows == [["on", "5s", "t_99", 123_456]]
    assert r_close.command == :rollback

    # Connection is back to idle and local settings did not leak
    assert {:ok, %Postgrex.Result{rows: [["off", nil]]}} =
             Postgrex.query(
               pid,
               "SELECT current_setting('transaction_read_only'), nullif(current_setting('app.tenant_id', true), '')",
               []
             )
  end

  test "error inside guarded pipeline skips remaining segment queries, executes ROLLBACK after :sync, and keeps connection healthy" do
    {pid, counter} = start_proxied_conn()

    q_div = Postgrex.prepare!(pid, "pipe_div", "SELECT 10 / $1::int4")
    q_after = Postgrex.prepare!(pid, "pipe_after", "SELECT $1::int4")

    {{:ok,
      [
        {:ok, _begin},
        {:error, %Postgrex.Error{postgres: %{code: :division_by_zero}}},
        {:error, :skipped},
        {:ok, r_rb}
      ]}, trips} =
      count_trips(counter, fn ->
        Postgrex.pipeline(pid, [
          {:simple, "BEGIN READ ONLY"},
          {q_div, [0]},
          {q_after, [99]},
          :sync,
          {:simple, "ROLLBACK"}
        ])
      end)

    assert trips == 1
    assert r_rb.command == :rollback

    # Subsequent query succeeds on the exact same connection
    assert {:ok, _q, %Postgrex.Result{rows: [[5]]}} = Postgrex.execute(pid, q_div, [2])
  end

  test "works inside an existing Postgrex.transaction without breaking transaction state" do
    {pid, counter} = start_proxied_conn()
    q = Postgrex.prepare!(pid, "pipe_in_tx", "SELECT $1::int4 * 2")

    assert {:ok, [{:ok, r1}, {:ok, r2}]} =
             Postgrex.transaction(pid, fn conn ->
               {res, trips} =
                 count_trips(counter, fn ->
                   Postgrex.pipeline!(conn, [{q, [3]}, {q, [4]}])
                 end)

               assert trips == 1
               res
             end)

    assert r1.rows == [[6]]
    assert r2.rows == [[8]]
  end

  test "auto-parses prepared query on a different connection in 1 RT" do
    {pid1, _} = start_proxied_conn()
    {pid2, counter2} = start_proxied_conn()

    q = Postgrex.prepare!(pid1, "pipe_cross_conn", "SELECT $1::int4 + 1")

    # pid2 has never seen q before; pipeline auto-parses it in the same 1 RT!
    {{:ok, [{:ok, res1}]}, trips1} =
      count_trips(counter2, fn ->
        Postgrex.pipeline(pid2, [{q, [10]}])
      end)

    assert trips1 == 1
    assert res1.rows == [[11]]

    # Second call on pid2 succeeds in 1 RT without duplicate_prepared_statement
    {{:ok, [{:ok, res2}]}, trips2} =
      count_trips(counter2, fn ->
        Postgrex.pipeline(pid2, [{q, [20]}])
      end)

    assert trips2 == 1
    assert res2.rows == [[21]]
  end

  test "works with prepare: :unnamed and duplicate queries in one batch in 1 RT" do
    {pid, counter} = start_proxied_conn(prepare: :unnamed)
    q = Postgrex.prepare!(pid, "pipe_unnamed", "SELECT $1::int4 + 10")

    {{:ok, [{:ok, r1}, {:ok, r2}]}, trips1} =
      count_trips(counter, fn ->
        Postgrex.pipeline(pid, [{q, [1]}, {q, [2]}])
      end)

    assert trips1 == 1
    assert r1.rows == [[11]]
    assert r2.rows == [[12]]

    {{:ok, [{:ok, r3}]}, trips2} =
      count_trips(counter, fn ->
        Postgrex.pipeline(pid, [{q, [3]}])
      end)

    assert trips2 == 1
    assert r3.rows == [[13]]
  end

  test "works across pool workers in pool_size: 2 in 1 RT" do
    {pool, counter} = start_proxied_conn(pool_size: 2)
    # Warm up both workers
    Enum.each(1..4, fn _ -> Postgrex.query!(pool, "SELECT 1", []) end)

    q = Postgrex.prepare!(pool, "pipe_pooled", "SELECT $1::int4 * 3")

    for i <- 1..4 do
      {{:ok, [{:ok, r1}, {:ok, r2}]}, trips} =
        count_trips(counter, fn ->
          Postgrex.pipeline(pool, [{q, [i]}, {q, [i + 10]}])
        end)

      assert trips == 1
      assert r1.rows == [[i * 3]]
      assert r2.rows == [[(i + 10) * 3]]
    end
  end

  test "re-preparing a query with the same name replaces it in 1 RT" do
    {pid, counter} = start_proxied_conn()

    q1 = Postgrex.prepare!(pid, "pipe_reprep", "SELECT $1::int4 + 1")

    {{:ok, [{:ok, r1}]}, trips1} =
      count_trips(counter, fn -> Postgrex.pipeline(pid, [{q1, [5]}]) end)

    assert trips1 == 1
    assert r1.rows == [[6]]

    # Prepare a different statement under the same name (new ref), then execute on a second worker
    # or directly via pipeline — Close + Parse + Bind + Execute + Sync in 1 RT
    q2 = Postgrex.prepare!(pid, "pipe_reprep", "SELECT $1::int4 + 100")

    {{:ok, [{:ok, r2}]}, trips2} =
      count_trips(counter, fn -> Postgrex.pipeline(pid, [{q2, [5]}]) end)

    assert trips2 == 1
    assert r2.rows == [[105]]
  end

  test "raises ArgumentError when given an unprepared Postgrex.Query" do
    {pid, _counter} = start_proxied_conn()
    unprepared = %Postgrex.Query{name: "nope", statement: "SELECT 1"}

    assert_raise ArgumentError, ~r/requires prepared/, fn ->
      Postgrex.pipeline(pid, [{unprepared, []}])
    end
  end
end
