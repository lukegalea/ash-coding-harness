defmodule Harness.Promotion.Residual do
  @moduledoc """
  The route a slot's `:unknown` takes (`AshPromotion.Residual`, invariant I9 —
  an adapter's `:unknown` is never coerced; `config :ash_promotion, residual:`
  binds this module).

  The judge slot's route is `%{"kind" => "question", "target" =>
  "Harness.Mission.Judge"}` — the kind is a string because the route lives in
  jsonb and round-trips as strings. A question asks the judge through
  `Harness.Promotion.Question` (`Harness.Mission.Judge.verdict/3` unchanged):
  a real verdict is `{:answered, entry, ref}`, a declined judge
  (`insufficient`/`unjudged`) stays `{:unknown, ref}`. Any other route kind is
  `{:unknown, ref}`: the harness routes nothing else yet, and an unroutable
  unknown is never turned into a guess.
  """

  @behaviour AshPromotion.Residual

  @impl true
  def route(route, packet, _ctx) do
    ref = ref(route)

    case kind(route) do
      :question ->
        case Harness.Promotion.Question.ask(packet.payload) do
          {:ok, entry} -> {:answered, entry, ref}
          :unknown -> {:unknown, ref}
          {:error, reason} -> {:error, reason}
        end

      :other ->
        {:unknown, ref}
    end
  end

  defp kind(%{"kind" => kind}) when kind in ["question", :question], do: :question
  defp kind(_route), do: :other

  defp ref(%{"target" => target}) when is_binary(target) and target != "", do: target
  defp ref(_route), do: "Harness.Mission.Judge"
end
