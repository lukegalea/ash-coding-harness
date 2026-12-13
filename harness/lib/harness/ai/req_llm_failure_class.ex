defmodule Harness.AI.ReqLLMFailureClass do
  @moduledoc """
  `AshAgent.FailureClass` policy for ReqLLM provider errors.

  Without host implementations every ReqLLM error fell to the vendor's `Any`
  fallback (`:unclassified`), whose dispatch retries the failed step until
  the run's deadline: a 404 on a model id the serve does not know is
  `retryable: false`, while the old fallback re-asked it until the envelope
  ran out. The classes are the vendor's contract (see `AshAgent.FailureClass`):

    * `:permanent` — will not clear on retry (a hard 4xx, client-side
      validation, bad configuration): the run fails now;
    * `:indeterminate` — the call may have taken effect and its
      acknowledgement was lost (a dropped stream, a timeout, an unparseable
      response): never retried as transient, a non-idempotent effect would
      happen twice;
    * `:transient` — the provider said it may succeed later (429/5xx):
      bounded by the vendor's attempt machinery and the run's deadline.
  """

  # A completed HTTP request the provider rejected. The provider's own
  # `retryable` flag wins when set; otherwise 4xx is permanent (it will not
  # clear) and 5xx-class is transient.
  defimpl AshAgent.FailureClass, for: ReqLLM.Error.API.Request do
    def classify(%{retryable: true}), do: {:transient, "provider_retryable"}

    def classify(%{status: status}) when is_integer(status) do
      if status in 400..499 do
        {:permanent, "api_#{status}"}
      else
        {:transient, "api_#{status}"}
      end
    end

    def classify(_error), do: {:permanent, "api_request"}
  end

  # The request was sent and the stream died before its terminal: half an
  # answer, unknown effect.
  defimpl AshAgent.FailureClass, for: ReqLLM.Error.API.Stream do
    def classify(_error), do: {:indeterminate, "stream_dropped"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.API.Timeout do
    def classify(%{kind: kind}), do: {:indeterminate, "timeout_#{kind}"}
  end

  # The request completed and the response came back unparseable: the
  # provider did the work, the acknowledgement is unusable.
  defimpl AshAgent.FailureClass, for: ReqLLM.Error.API.Response do
    def classify(_error), do: {:indeterminate, "api_response"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.API.JSONDecode do
    def classify(_error), do: {:indeterminate, "json_decode"}
  end

  # A structured answer that does not match the schema asked for: the provider answered and the
  # answer is unusable, the same shape of failure as an unparseable one. (Found by
  # `Harness.Contracts.ReqLLMTest`: every leaf error of the pinned req_llm must have a class here, and
  # this one fell to the vendor's `Any` fallback, which retries until the deadline.)
  defimpl AshAgent.FailureClass, for: ReqLLM.Error.API.SchemaValidation do
    def classify(_error), do: {:indeterminate, "schema_validation"}
  end

  # Client-side: our own request was invalid; retrying cannot clear it.
  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Validation.Error do
    def classify(_error), do: {:permanent, "validation"}
  end

  # Invalid.* are client-side configuration/input errors: retrying cannot
  # clear them (a model lacking a required capability, a malformed request).
  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Parameter do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Capability do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Provider do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Provider.NotImplemented do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.ProviderFileReference do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.NotImplemented do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Schema do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Message do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.MessageList do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Content do
    def classify(_error), do: {:permanent, "invalid"}
  end

  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Invalid.Role do
    def classify(_error), do: {:permanent, "invalid"}
  end

  # Anything req_llm did not name: let the vendor's own fallback decide.
  defimpl AshAgent.FailureClass, for: ReqLLM.Error.Unknown.Unknown do
    def classify(_error), do: :unclassified
  end
end
