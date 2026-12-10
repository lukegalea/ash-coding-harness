defmodule Harness.Mission.Lock.Pin do
  @moduledoc "One pin in a mission lock: artifact key, version label, content sha256."
  defstruct [:key, :version, :sha256]

  # String keys: the JSON shape load/verify share.
  def to_json(%__MODULE__{key: key, version: version, sha256: sha256}) do
    %{"key" => to_string(key), "version" => version, "sha256" => sha256}
  end
end

defmodule Harness.Mission.Lock do
  @moduledoc """
  The mission lock (programme P6, ash_paper Snapshot discipline):
  keyed-hash pins that make a run *pure given its pins*.

  A lock file (`missions/<key>/lock.json`) names, for each pinned
  artifact, `key` / `version` / `sha256`. At mission start the runner
  verifies every pin against the live artifact; a mismatch fails the
  start (fail closed). After memory erasure (P4) a locked run's
  payloads stay brute-force-resistant in the same sense ash_paper
  describes: the hashes pin what was in scope, without the content
  itself needing to survive.

  Pinned artifacts:

  * `code` — the harness checkout SHA the mission runs on;
  * `model_profile` — the profile spec (JSON) actually configured;
  * `eval_suite` — the evaluator's check definitions;
  * `policy` — the mission policy file;
  * `catalog` — the a2ui catalog/theme snapshot (when one is in scope).

  Artifact shapes: a bare string is a *file path* (the file content is
  hashed); `{:value, string}` pins the string itself (used for the
  checkout SHA, which is not a file).
  """

  alias Harness.Mission.Lock.Pin

  @pins [:code, :model_profile, :eval_suite, :policy, :catalog]

  @doc """
  Generate the lock for a mission. `artifacts` maps pin keys to a file
  path or `{:value, string}`. Unknown keys and unreadable files are
  errors (fail closed at lock time, not at verify time).
  """
  def generate(mission_key, artifacts) when is_binary(mission_key) and is_map(artifacts) do
    unknown = Map.keys(artifacts) -- @pins

    cond do
      unknown != [] ->
        {:error, "unknown pin keys: #{inspect(unknown)}"}

      true ->
        with {:ok, pins} <- build_pins(artifacts) do
          {:ok,
           %{
             "mission" => mission_key,
             "locked_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
             "pins" => Map.new(pins, &{&1["key"], &1})
           }}
        end
    end
  end

  defp build_pins(artifacts) do
    results =
      artifacts
      |> Map.to_list()
      |> Enum.map(fn {key, value} ->
        case read(value) do
          {:ok, content} ->
            {:ok, %Pin{key: key, version: version_for(key, value), sha256: sha256(content)}}

          {:error, reason} ->
            {:error, "pin #{key}: #{reason}"}
        end
      end)

    case Enum.split_with(results, &match?({:ok, _}, &1)) do
      {oks, []} ->
        {:ok, Enum.map(oks, fn {:ok, pin} -> Pin.to_json(pin) end)}

      {_, errors} ->
        {:error, Enum.map(errors, fn {:error, reason} -> reason end) |> Enum.join("; ")}
    end
  end

  @doc "Read + parse a lock file."
  def load(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, json} <- Jason.decode(raw) do
      {:ok, json}
    end
  end

  @doc """
  Verify a parsed lock against live artifacts (same shapes as
  `generate/2`). Every pin must match. Returns `{:ok, pins}` or
  `{:mismatch, [pin keys]}` — a missing artifact is a mismatch.
  """
  def verify(%{"pins" => pins}, artifacts) when is_map(artifacts) and is_map(pins) do
    mismatches =
      pins
      |> Map.to_list()
      |> Enum.reject(fn {key, pin} ->
        verify_pin(artifacts[String.to_atom(key)], pin["sha256"])
      end)
      |> Enum.map(fn {key, _pin} -> key end)

    if mismatches == [], do: {:ok, pins}, else: {:mismatch, mismatches}
  end

  # A pin matches when the live artifact hashes to the locked sha256; a
  # missing artifact is a mismatch.
  defp verify_pin(artifact, sha256) do
    case read(artifact) do
      {:ok, content} -> sha256(content) == sha256
      {:error, _} -> false
    end
  end

  defp read(nil), do: {:error, "artifact missing"}

  defp read(path) when is_binary(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "unreadable #{path} (#{inspect(reason)})"}
    end
  end

  defp read({:value, string}) when is_binary(string), do: {:ok, string}

  defp sha256(content) do
    :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
  end

  defp version_for(:code, {:value, string}), do: String.slice(string, 0..11)
  defp version_for(:code, string), do: String.slice(string, 0..11)
  defp version_for(_key, path) when is_binary(path), do: Path.basename(path)
  defp version_for(_key, {:value, string}), do: String.slice(string, 0..11)
end
