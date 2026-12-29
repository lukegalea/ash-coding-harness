defmodule Harness.Work.Adapter do
  @moduledoc """
  What one source system looks like to the work-item sync.

  An adapter is the only code that knows a system's payload. It turns one
  notification into the fields `Harness.Work.Land.land/1` takes, and nothing
  else in the sync knows a Plane work item from a Linear issue.

  Two callbacks:

    * `verify/3` — is this body genuinely from the system? Every system signs
      its notifications; an adapter that cannot check the signature has no
      business landing anything.
    * `decode/2` — what does it say? `{:ok, landing}`, `{:ignore, reason}` for
      a notification about something the sync does not follow, or
      `{:error, reason}` for one it cannot read.

  ## What an adapter decides that nothing else can

    * **Who spoke.** A notification caused by a person is `origin: :human`
      with who in `actor`; one caused by the system itself, or by an
      automation there, is `origin: :import`.
    * **The echo.** A notification caused by the harness's own account in
      that system is the harness hearing its own write back: `echo: true`.
    * **State.** Both systems sort their states into a few workflow groups
      that are stable across projects even where names differ. An adapter
      decodes by group first, then lets a per-project table override by state
      name. A state it cannot place says nothing: an unknown state asserts
      nothing rather than a guessed one.

  ## Credentials

  An adapter never holds a secret. It is handed the signing secret at
  `verify/3` and reads it from nowhere else; `Harness.Work.Intake` resolves
  which environment variable names it.
  """

  @callback verify(
              raw_body :: binary(),
              headers :: %{optional(String.t()) => String.t()},
              secret :: binary()
            ) ::
              :ok | {:error, :bad_signature}

  @callback decode(payload :: map(), config :: map()) ::
              {:ok, keyword()} | {:ignore, term()} | {:error, term()}

  @doc """
  The check every adapter's `verify/3` comes down to: an HMAC-SHA256 hex
  digest of the raw body under the secret, compared in constant time.

  The signature is read from `header` (lower-cased). A missing header fails.
  """
  @spec signed?(raw_body :: binary(), headers :: map(), header :: String.t(), secret :: binary()) ::
          :ok | {:error, :bad_signature}
  def signed?(raw_body, headers, header, secret) do
    case Map.get(headers, header) do
      sig when is_binary(sig) and sig != "" ->
        expected =
          :crypto.mac(:hmac, :sha256, secret, raw_body)
          |> Base.encode16(case: :lower)

        if Plug.Crypto.secure_compare(sig, expected), do: :ok, else: {:error, :bad_signature}

      _ ->
        {:error, :bad_signature}
    end
  end

  @doc """
  One timestamp out of the forms the systems send: ISO 8601 with an offset,
  `Z`, or a bare date-time. `nil` or the string `\"None\"` (Plane serialises
  a null as that) give `nil`.
  """
  @spec time(term()) :: DateTime.t() | nil
  def time(nil), do: nil
  def time("None"), do: nil
  def time(""), do: nil

  def time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  def time(_), do: nil

  @doc """
  Decodes a state onto the canonical set: by the system's workflow group
  first, then by an override table keyed by the state's name.

  `groups` maps the system's workflow groups to canonical states. It is
  looked up strictly: a group the table does not name is a change in the
  system's vocabulary to notice, not a value to default through. `overrides`
  maps a state's name to a canonical state, for the states a project has
  that the groups do not (a review or a blocked column). A group the table
  does not name and a name no override names say nothing: the result is
  `nil`, and the caller asserts no state.
  """
  @spec state(
          group :: String.t() | nil,
          name :: String.t() | nil,
          groups :: map(),
          overrides :: map()
        ) ::
          atom() | nil
  def state(group, name, groups, overrides) do
    canonical =
      case overrides[name] do
        nil when is_binary(group) -> Map.get(groups, group)
        nil -> nil
        canonical -> canonical
      end

    if canonical in Harness.Work.States.all(), do: canonical, else: nil
  end
end
