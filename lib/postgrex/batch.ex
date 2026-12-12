defmodule Postgrex.Batch do
  @moduledoc false

  defstruct [:operations]

  @type operation ::
          {Postgrex.Query.t(), list()}
          | {:simple, iodata()}
          | :sync

  @type t :: %__MODULE__{operations: [operation()]}
end

defimpl DBConnection.Query, for: Postgrex.Batch do
  def parse(batch, _opts), do: batch

  def describe(batch, _opts), do: batch

  def encode(%Postgrex.Batch{}, operations, opts) when is_list(operations) do
    Enum.map(operations, fn
      {%Postgrex.Query{ref: ref} = query, params} when is_reference(ref) and is_list(params) ->
        encoded = DBConnection.Query.encode(query, params, opts)
        {:query, query, encoded}

      {%Postgrex.Query{}, _params} ->
        raise ArgumentError, "Postgrex.pipeline/3 requires prepared %Postgrex.Query{} structs"

      {:simple, statement} when is_binary(statement) or is_list(statement) ->
        {:simple, statement}

      :sync ->
        :sync

      other ->
        raise ArgumentError,
              "invalid pipeline operation #{inspect(other)}; expected {%Postgrex.Query{}, params}, {:simple, sql}, or :sync"
    end)
  end

  def decode(%Postgrex.Batch{}, results, opts) when is_list(results) do
    Enum.map(results, fn
      {:ok, %Postgrex.Query{} = query, %Postgrex.Result{} = result} ->
        {:ok, DBConnection.Query.decode(query, result, opts)}

      {:ok, :simple, %Postgrex.Result{} = result} ->
        {:ok, result}

      {:error, _} = error ->
        error
    end)
  end
end
