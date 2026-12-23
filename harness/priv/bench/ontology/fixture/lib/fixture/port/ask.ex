defmodule Fixture.Port.Ask do
  @moduledoc """
  The `ask` verb of the procure-to-pay port (`docs/design/p2p-port-contract.md`, section 3), as
  pure functions: the call in, the question realised, the run record out, and the
  errors in the contract's closed set. No model is called and no row is read here;
  `Fixture.Ask` runs the question and `bin/p2p` prints what `output/1` returns.

      bin/p2p ask <cq-id> <params-json>

  **The call.** `request/1` takes the verb's arguments, the cq-id and then the JSON
  parameters as the last argument, and returns the cq-id and the decoded object.

  **The question.** The grader sends a cq-id and parameters, never the question text. The
  text comes from a wording table the candidate ships (cq-id to a template with `{slot}`
  holes, a dotted path into the parameters: `{item}`, `{window.from}`). `realise/3`
  fills every hole; a cq-id the table does not hold is `unknown_subject`, and a hole the
  parameters cannot fill is `invalid_params`: the question is never asked with a hole in
  it.

  **The output.** `output/1` is `{answer, evidence}` for a record that answered. A record
  that gave a gap is `{answer: null, evidence: [], gap: <kind>}`: a null answer is never
  `in`, so a failed run cannot be read as a right answer.

  **Errors.** `error/2` is the contract's `{"error": {"code", "message"}}` and the exit
  code: `invalid_params` is 2, `unknown_subject` is 4. An internal error is exit 1 with the
  code `internal`, which the contract's closed set does not list: the grader never expects
  exit 1, and any act or read that returns it fails that check.
  """

  @type failure :: {:invalid_params | :unknown_subject | :internal, String.t()}

  @exits %{invalid_params: 2, unknown_subject: 4, internal: 1}
  @slot ~r/\{([A-Za-z_][A-Za-z0-9_.]*)\}/

  @doc "The cq-id and parameters of the verb's arguments (`[cq_id, params_json]`)."
  @spec request([String.t()]) :: {:ok, {String.t(), map()}} | {:error, failure()}
  def request([cq_id, json]) when is_binary(cq_id) and cq_id != "" and is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = params} -> {:ok, {cq_id, params}}
      {:ok, _} -> {:error, {:invalid_params, "the parameters must be one JSON object"}}
      {:error, _} -> {:error, {:invalid_params, "the parameters are not JSON"}}
    end
  end

  def request(_argv),
    do: {:error, {:invalid_params, "usage: ask <cq-id> <params-json>"}}

  @doc "The text of the question `cq_id` asks, its wording filled from `params`."
  @spec realise(%{optional(String.t()) => String.t()}, String.t(), map()) ::
          {:ok, String.t()} | {:error, failure()}
  def realise(wording, cq_id, params) do
    case Map.fetch(wording, cq_id) do
      {:ok, template} -> fill(template, params, cq_id)
      :error -> {:error, {:unknown_subject, "no competency question #{inspect(cq_id)}"}}
    end
  end

  defp fill(template, params, cq_id) do
    template
    |> slots()
    |> Enum.reduce_while({:ok, template}, fn slot, {:ok, text} ->
      case value(params, slot) do
        {:ok, value} -> {:cont, {:ok, String.replace(text, "{#{slot}}", value)}}
        :error -> {:halt, {:error, {:invalid_params, "#{cq_id} needs the parameter #{slot}"}}}
      end
    end)
  end

  defp slots(template),
    do: @slot |> Regex.scan(template, capture: :all_but_first) |> List.flatten() |> Enum.uniq()

  defp value(params, slot) do
    case get_in_path(params, String.split(slot, ".")) do
      value when is_binary(value) and value != "" -> {:ok, value}
      value when is_integer(value) -> {:ok, Integer.to_string(value)}
      _ -> :error
    end
  end

  defp get_in_path(value, []), do: value
  defp get_in_path(%{} = map, [key | rest]), do: get_in_path(Map.get(map, key), rest)
  defp get_in_path(_other, _path), do: nil

  @doc """
  What the verb prints for `record`, an `AshAcceptance.AgentRun` as a map (string keys).
  An answer that cites gives `answer` and `evidence`; a gap, or a run that gave no
  answer, gives a null answer, no evidence and the gap's kind.
  """
  @spec output(map()) :: map()
  def output(%{"answer" => %{"answer" => nil} = said}),
    do: %{"answer" => nil, "evidence" => [], "gap" => gap(said)}

  def output(%{"answer" => %{"answer" => value} = said}),
    do: %{"answer" => value, "evidence" => refs(said)}

  def output(%{}), do: %{"answer" => nil, "evidence" => [], "gap" => "failed"}

  defp gap(%{"gap" => kind}) when is_binary(kind), do: kind
  defp gap(_said), do: "not_recorded"

  defp refs(%{"refs" => refs}) when is_list(refs),
    do: refs |> Enum.filter(&is_binary/1) |> Enum.uniq()

  defp refs(_said), do: []

  @doc "The exit code and the JSON text the verb prints for a failure."
  @spec error(atom(), String.t()) :: {0..4, String.t()}
  def error(code, message) when is_map_key(@exits, code),
    do:
      {Map.fetch!(@exits, code),
       Jason.encode!(%{"error" => %{"code" => to_string(code), "message" => message}})}
end
