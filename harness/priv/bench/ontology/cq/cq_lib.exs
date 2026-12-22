defmodule Harness.Bench.Cq do
  @moduledoc """
  Competency-question (CQ) sets for the ontology bench: the template record, its
  acceptance lock, and the run record a report admits. Loaded with
  `Code.require_file/1` by `cq.exs` and the tests; nothing here is compiled into
  the harness, and nothing here names a resource of the app under test.

  * `Harness.Bench.Cq.Template` — one template (`cq.schema.json`), and the
    agent-run criterion it is locked as.
  * `Harness.Bench.Cq.Root` — an acceptance root: `root.json`, one
    `<split>.jsonl` per split it may hold, and its lock at
    `priv/acceptance/acceptance.lock.json`.
  * `Harness.Bench.Cq.Lock` — `AshAcceptance.Lock` over a root's templates.
  * `Harness.Bench.Cq.RunRecord` — what a draw pinned (`run_record.schema.json`),
    and the admission a report runs before it reads a record.

  See `README.md` beside this file.
  """

  @dir __DIR__

  @doc "This directory."
  @spec dir() :: Path.t()
  def dir, do: @dir

  @doc "The lowercase hex SHA-256 of `bytes`."
  @spec sha256(iodata()) :: String.t()
  def sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  @doc """
  The problems JSON Schema `name` (a file in this directory) finds in `data`, as
  messages; `[]` when none. A schema that does not build is itself a problem.
  """
  @spec schema_problems(String.t(), term()) :: [String.t()]
  def schema_problems(name, data) do
    with {:ok, root} <- schema(name),
         {:ok, _} <- JSV.validate(data, root) do
      []
    else
      {:error, %{__exception__: true} = e} -> errors(e)
      {:error, other} -> ["#{name}: #{inspect(other)}"]
    end
  end

  defp schema(name) do
    key = {__MODULE__, :schema, name}

    case :persistent_term.get(key, nil) do
      nil ->
        with {:ok, text} <- File.read(Path.join(@dir, name)),
             {:ok, raw} <- Jason.decode(text),
             {:ok, root} <- JSV.build(raw) do
          :persistent_term.put(key, root)
          {:ok, root}
        else
          {:error, reason} -> {:error, "schema #{name} does not build: #{inspect(reason)}"}
        end

      root ->
        {:ok, root}
    end
  end

  defp errors(e) do
    normalized = JSV.normalize_error(e)

    messages =
      for unit <- List.wrap(normalized[:details] || normalized["details"]),
          unit = Map.new(unit, fn {k, v} -> {to_string(k), v} end),
          unit["valid"] == false,
          err <- List.wrap(unit["errors"]),
          err = Map.new(err, fn {k, v} -> {to_string(k), v} end),
          do: "#{location(unit["instanceLocation"])}: #{err["message"]}"

    case Enum.uniq(messages) do
      [] -> [Exception.message(e)]
      list -> list
    end
  end

  defp location(nil), do: "/"
  defp location(""), do: "/"
  defp location(path), do: path
end

defmodule Harness.Bench.Cq.Template do
  @moduledoc """
  One CQ template (`cq.schema.json`) and the agent-run criterion it is locked as.

  The criterion is `AshAcceptance.AgentRun.Criterion` data: id `<item>/<cq id>`,
  the template's version, its text as the wording, one `probe` observation with
  check id `cq-<cq id>`, and every other field of the template under `"cq"`.
  `AshAcceptance.AgentRun.Criterion.hash/1` covers the whole map, so the lock
  protects the metadata (archetype, rule, tolerance, ...) as well as the
  wording. `retired` is kept out of the criterion: retiring needs no new
  version, as `AshAcceptance.Lock` says.
  """

  alias AshAcceptance.AgentRun.Criterion
  alias Harness.Bench.Cq

  @placeholder ~r/\{([a-z][a-z0-9_]*)\}/
  @outside_cq ~w(id version text retired)

  @doc "What is wrong with `record` as a template, as messages; `[]` when nothing."
  @spec problems(term()) :: [String.t()]
  def problems(%{} = record) do
    case Cq.schema_problems("cq.schema.json", record) do
      [] -> slot_problems(record)
      problems -> problems
    end
  end

  def problems(other), do: ["a CQ template must be a JSON object (got #{inspect(other)})"]

  defp slot_problems(%{"text" => text, "slots" => slots}) do
    named = @placeholder |> Regex.scan(text, capture: :all_but_first) |> List.flatten()
    declared = Map.keys(slots)
    stray = Regex.replace(@placeholder, text, "")

    [
      for(n <- Enum.uniq(named) -- declared, do: "/text: {#{n}} names no declared slot"),
      for(d <- declared -- named, do: "/slots: #{d} is declared but the text never names it"),
      if(String.contains?(stray, ["{", "}"]),
        do: ["/text: a brace that is not a {slot} placeholder"],
        else: []
      )
    ]
    |> List.flatten()
  end

  @doc "The criterion id of template `id` under `item`."
  @spec criterion_id(String.t(), String.t()) :: String.t()
  def criterion_id(item, id), do: "#{item}/#{id}"

  @doc "The probe check id a grader records for template `id`."
  @spec check_id(String.t()) :: String.t()
  def check_id(id), do: "cq-#{id}"

  @doc "The agent-run criterion `template` is locked as, under `item` (see the moduledoc)."
  @spec criterion(map(), String.t()) :: map()
  def criterion(%{"id" => id, "version" => version, "text" => text} = template, item) do
    %{
      "id" => criterion_id(item, id),
      "version" => version,
      "item" => item,
      "risk" => "medium",
      "wording" => text,
      "observe" => [%{"type" => "probe", "check" => check_id(id)}],
      "cq" => Map.drop(template, @outside_cq)
    }
  end

  @doc "The lock hash of `template` under `item`: `Criterion.hash/1` of its criterion."
  @spec hash(map(), String.t()) :: String.t()
  def hash(template, item), do: template |> criterion(item) |> Criterion.hash()

  @doc """
  The text of `template` with `slots` filled in. Every declared slot must be
  given and nothing else; a value is a string or an integer.
  """
  @spec realise(map(), map()) :: {:ok, String.t()} | {:error, [String.t()]}
  def realise(%{"text" => text, "slots" => declared}, %{} = slots) do
    given = Map.keys(slots)
    names = Map.keys(declared)

    problems =
      for(n <- names -- given, do: "slot #{n} was not drawn") ++
        for(g <- given -- names, do: "slot #{g} is not the template's") ++
        for(
          {k, v} <- slots,
          not (is_binary(v) or is_integer(v)),
          do: "slot #{k} must be a string or an integer"
        )

    case problems do
      [] ->
        {:ok,
         Regex.replace(@placeholder, text, fn _whole, name ->
           to_string(Map.fetch!(slots, name))
         end)}

      problems ->
        {:error, problems}
    end
  end
end

defmodule Harness.Bench.Cq.Root do
  @moduledoc """
  An acceptance root: a directory holding `root.json`, one `<split>.jsonl` per
  split it may hold, and its lock (`AshAcceptance.Lock.path/1`).

      {"format": 1, "task": "smoke", "item": "cq/smoke", "visibility": "public"}

  A `public` root holds `dev.jsonl` only; a `sealed` root holds `held_out.jsonl`
  and `canary.jsonl` only. Any other `.jsonl` file is refused rather than
  skipped, so a misnamed split file is never silently not graded. A record whose
  `split` is not its file's is refused too.

  `merge/1` joins the roots one task is graded from (the public root and a sealed
  root): one task and one item, and no criterion id declared twice.
  """

  alias Harness.Bench.Cq.Template

  @splits %{"public" => ["dev"], "sealed" => ["held_out", "canary"]}

  @doc "The root at `dir`, its templates validated, or every problem found."
  @spec load(Path.t()) :: {:ok, map()} | {:error, [String.t()]}
  def load(dir) do
    with {:ok, meta} <- meta(dir),
         {:ok, templates} <- templates(dir, meta) do
      {:ok, Map.merge(meta, %{dir: dir, templates: templates})}
    end
  end

  defp meta(dir) do
    path = Path.join(dir, "root.json")

    with {:ok, bytes} <- read(path),
         {:ok, %{} = m} <- decode(bytes, path) do
      problems =
        Enum.map(Map.keys(m) -- ~w(format task item visibility), &"#{path}: unknown key #{&1}") ++
          [
            m["format"] != 1 && "#{path}: format must be 1",
            not (is_binary(m["task"]) and m["task"] =~ ~r/^[a-z0-9]+(-[a-z0-9]+)*$/) &&
              "#{path}: task must be a lowercase slug",
            not (is_binary(m["item"]) and m["item"] != "") && "#{path}: item must be a string",
            not Map.has_key?(@splits, m["visibility"]) &&
              "#{path}: visibility must be public or sealed"
          ]

      case Enum.filter(problems, &is_binary/1) do
        [] -> {:ok, %{task: m["task"], item: m["item"], visibility: m["visibility"]}}
        problems -> {:error, problems}
      end
    else
      {:ok, _} -> {:error, ["#{path}: expected a JSON object"]}
      {:error, problems} -> {:error, problems}
    end
  end

  defp templates(dir, meta) do
    allowed = @splits[meta.visibility]
    present = dir |> Path.join("*.jsonl") |> Path.wildcard() |> Enum.sort()

    misplaced =
      for path <- present,
          split = Path.basename(path, ".jsonl"),
          split not in allowed,
          do:
            "#{path}: a #{meta.visibility} root holds only #{Enum.join(allowed, ", ")}; #{split}.jsonl is refused"

    {entries, problems} =
      for path <- present, Path.basename(path, ".jsonl") in allowed, reduce: {[], misplaced} do
        {entries, problems} ->
          {more, more_problems} = file(path, Path.basename(path, ".jsonl"), meta.item)
          {entries ++ more, problems ++ more_problems}
      end

    duplicates =
      for {id, [_, _ | _]} <- Enum.group_by(entries, & &1.template["id"]),
          do: "#{dir}: template id #{id} is declared more than once"

    case problems ++ duplicates do
      [] -> {:ok, entries}
      problems -> {:error, problems}
    end
  end

  defp file(path, split, item) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _} -> String.trim(line) == "" end)
    |> Enum.reduce({[], []}, fn {line, n}, {entries, problems} ->
      where = "#{path}:#{n}"

      case Jason.decode(line) do
        {:ok, record} ->
          case Template.problems(record) ++ split_problem(record, split) do
            [] -> {entries ++ [entry(record, item)], problems}
            found -> {entries, problems ++ Enum.map(found, &"#{where}#{&1}")}
          end

        {:error, error} ->
          {entries, problems ++ ["#{where}: not JSON (#{Exception.message(error)})"]}
      end
    end)
  end

  defp split_problem(%{"split" => split}, split), do: []

  defp split_problem(%{"split" => other}, split),
    do: ["/split: #{other} in #{split}.jsonl; a record sits in its own split's file"]

  defp entry(template, item) do
    %{
      template: template,
      criterion_id: Template.criterion_id(item, template["id"]),
      hash: Template.hash(template, item)
    }
  end

  @doc """
  The roots one task is graded from, joined: `{:ok, %{task, item, templates}}`
  with `templates` keyed by criterion id, or every problem found.
  """
  @spec merge([map()]) :: {:ok, map()} | {:error, [String.t()]}
  def merge([]), do: {:error, ["no acceptance root to grade from"]}

  def merge([first | _] = roots) do
    mismatched =
      for r <- roots,
          {r.task, r.item} != {first.task, first.item},
          do:
            "#{r.dir}: task #{r.task} (item #{r.item}) is not #{first.task} (item #{first.item})"

    all = Enum.flat_map(roots, fn r -> Enum.map(r.templates, &{&1, r.dir}) end)

    duplicates =
      for {id, [_, _ | _] = same} <- Enum.group_by(all, &elem(&1, 0).criterion_id, &elem(&1, 1)),
          do: "criterion #{id} is declared in #{Enum.join(same, " and ")}; an id is never reused"

    case mismatched ++ duplicates do
      [] ->
        {:ok,
         %{
           task: first.task,
           item: first.item,
           templates: Map.new(all, fn {e, _dir} -> {e.criterion_id, e} end)
         }}

      problems ->
        {:error, problems}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, ["#{path}: #{:file.format_error(reason)}"]}
    end
  end

  defp decode(bytes, path) do
    case Jason.decode(bytes) do
      {:ok, data} -> {:ok, data}
      {:error, e} -> {:error, ["#{path}: not JSON (#{Exception.message(e)})"]}
    end
  end
end

defmodule Harness.Bench.Cq.Lock do
  @moduledoc """
  `AshAcceptance.Lock` over a root's templates, at the root's own
  `priv/acceptance/acceptance.lock.json`. Each template is declared as its
  agent-run criterion, hashed with `AshAcceptance.AgentRun.Criterion.hash/1`
  (`Harness.Bench.Cq.Template`), so the package's rules apply unchanged: an
  edit at the same version is `changed` and refused, a lower version is
  refused, a deleted active template is refused, and a retired id is never
  reused.

  `mix ash_acceptance.lock` cannot do this: it reads spec modules only
  (`AshAcceptance.Specs`), and a CQ template is agent-run criterion data.
  """

  alias AshAcceptance.Lock
  alias Harness.Bench.Cq.Template

  @doc "The root's templates as `AshAcceptance.Lock.check/2` reads declared criteria."
  @spec declared(map()) :: map()
  def declared(root) do
    Map.new(root.templates, fn e ->
      {e.criterion_id,
       %{
         module: nil,
         criterion: Template.criterion(e.template, root.item),
         ir: %{"version" => e.template["version"]},
         hash: e.hash,
         retired: e.template["retired"]
       }}
    end)
  end

  @doc "The lock status of `root`, or why its lock does not read."
  @spec status(map()) :: {:ok, Lock.status()} | {:error, [String.t()]}
  def status(root) do
    with {:ok, lock} <- Lock.read(root.dir), do: {:ok, Lock.check(lock, declared(root))}
  end

  @doc "Whether `root`'s lock records exactly its templates, with nothing refused."
  @spec current?(map()) :: :ok | {:error, [String.t()]}
  def current?(root) do
    with {:ok, status} <- status(root) do
      refused = Lock.refused(status)

      cond do
        refused != [] ->
          {:error, Enum.map(refused, fn {id, why} -> "#{id}: #{why}" end)}

        not Lock.current?(status) ->
          pending = status.new ++ status.bumped ++ status.retiring
          {:error, ["#{root.dir}: the lock does not record #{Enum.join(pending, ", ")}"]}

        true ->
          :ok
      end
    end
  end

  @doc "Writes `root`'s lock, unless anything is refused (then nothing is written)."
  @spec write(map()) :: :ok | {:error, [String.t()]}
  def write(root) do
    with {:ok, lock} <- Lock.read(root.dir) do
      case Lock.update(lock, declared(root)) do
        {:ok, updated} -> Lock.write(root.dir, updated)
        {:error, refused} -> {:error, Enum.map(refused, fn {id, why} -> "#{id}: #{why}" end)}
      end
    end
  end
end

defmodule Harness.Bench.Cq.RunRecord do
  @moduledoc """
  What a draw pinned (`run_record.schema.json`), and the admission a report runs
  on every record before it reads one.

  The acceptance lock covers a template, not its keys (a `probe` criterion holds
  no expected answer). So a record pins, at draw time, the template's locked
  version and hash, the realised draw (seed, slot values, SHA-256 of the
  realised text), the key file's SHA-256 and the oracle version. `admit/2`
  refuses a record whose pins no longer hold, with why; `admit_all/2` keeps
  every refused record and its reasons, so a report shows it as refused and
  never drops it.

  The context comes from `context/2`, which refuses roots whose locks are not
  current: a report never reads records against an unlocked edit.
  """

  alias Harness.Bench.Cq
  alias Harness.Bench.Cq.{Lock, Root, Template}

  @doc """
  The context to admit records in: the roots at `dirs`, loaded, locked and
  merged, and `key_root`, the directory key files are relative to.
  """
  @spec context([Path.t()], Path.t()) :: {:ok, map()} | {:error, [String.t()]}
  def context(dirs, key_root) do
    loaded = Enum.map(dirs, &Root.load/1)

    load_problems = for {:error, problems} <- loaded, p <- problems, do: p
    roots = for {:ok, root} <- loaded, do: root

    lock_problems =
      for root <- roots, {:error, problems} <- [Lock.current?(root)], p <- problems, do: p

    with [] <- load_problems ++ lock_problems,
         {:ok, merged} <- Root.merge(roots) do
      {:ok, Map.put(merged, :key_root, Path.expand(key_root))}
    else
      problems when is_list(problems) -> {:error, problems}
      {:error, problems} -> {:error, problems}
    end
  end

  @doc """
  A record for asking `template` (an entry of a merged root) in run `run_id`:
  `draw` is `%{seed:, slots:}`, `key_file` is relative to `ctx.key_root`.
  """
  @spec build(map(), map(), String.t(), map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, [String.t()]}
  def build(ctx, entry, run_id, %{seed: seed, slots: slots}, key_file, oracle_version) do
    with {:ok, text} <- Template.realise(entry.template, slots),
         {:ok, path} <- key_path(ctx.key_root, key_file),
         {:ok, bytes} <- read_key(path, key_file) do
      {:ok,
       %{
         "format" => 1,
         "run_id" => run_id,
         "task" => ctx.task,
         "cq" => entry.template["id"],
         "criterion" => entry.criterion_id,
         "split" => entry.template["split"],
         "template" => %{"version" => entry.template["version"], "hash" => entry.hash},
         "draw" => %{"seed" => seed, "slots" => slots, "text_sha256" => Cq.sha256(text)},
         "key" => %{"file" => key_file, "sha256" => Cq.sha256(bytes)},
         "oracle" => %{"version" => oracle_version}
       }}
    end
  end

  @doc "`{:ok, record}` when every pin of `record` holds in `ctx`, else `{:refused, reasons}`."
  @spec admit(term(), map()) :: {:ok, map()} | {:refused, [String.t()]}
  def admit(%{} = record, ctx) do
    with [] <- Cq.schema_problems("run_record.schema.json", record),
         {:ok, entry} <- template(record, ctx),
         [] <- pins(record, entry, ctx) do
      {:ok, record}
    else
      {:error, reasons} -> {:refused, reasons}
      reasons when is_list(reasons) -> {:refused, reasons}
    end
  end

  def admit(other, _ctx),
    do: {:refused, ["a run record must be a JSON object (got #{inspect(other)})"]}

  @doc """
  Admits every record: `%{admitted: [record], refused: [{record, reasons}]}`.
  Every input is in exactly one of the two lists, in input order.
  """
  @spec admit_all([term()], map()) :: %{admitted: [map()], refused: [{term(), [String.t()]}]}
  def admit_all(records, ctx) do
    {admitted, refused} =
      Enum.reduce(records, {[], []}, fn record, {admitted, refused} ->
        case admit(record, ctx) do
          {:ok, r} -> {[r | admitted], refused}
          {:refused, reasons} -> {admitted, [{record, reasons} | refused]}
        end
      end)

    %{admitted: Enum.reverse(admitted), refused: Enum.reverse(refused)}
  end

  defp template(record, ctx) do
    id = record["criterion"]

    case ctx.templates[id] do
      nil ->
        {:error, ["#{id}: no template of task #{ctx.task} declares it"]}

      %{template: %{"retired" => why}} ->
        {:error, ["#{id}: retired (#{why}); a retired CQ is never graded"]}

      entry ->
        {:ok, entry}
    end
  end

  defp pins(record, entry, ctx) do
    t = entry.template
    id = entry.criterion_id

    [
      record["task"] != ctx.task && "#{id}: task #{record["task"]} is not #{ctx.task}",
      record["cq"] != t["id"] && "#{id}: cq #{record["cq"]} is not the template's id #{t["id"]}",
      record["split"] != t["split"] &&
        "#{id}: split #{record["split"]} is not the template's #{t["split"]}",
      record["template"]["version"] != t["version"] &&
        "#{id}: drawn at version #{record["template"]["version"]}, the template is at #{t["version"]}",
      record["template"]["hash"] != entry.hash &&
        "#{id}: the template changed since the draw (hash #{short(record["template"]["hash"])} -> #{short(entry.hash)})"
    ]
    |> Enum.filter(&is_binary/1)
    |> Kernel.++(draw_problems(record, t, id))
    |> Kernel.++(key_problems(record, ctx, id))
  end

  defp draw_problems(record, template, id) do
    case Template.realise(template, record["draw"]["slots"]) do
      {:ok, text} ->
        if Cq.sha256(text) == record["draw"]["text_sha256"],
          do: [],
          else: ["#{id}: the realised text does not hash to the recorded text_sha256"]

      {:error, problems} ->
        Enum.map(problems, &"#{id}: #{&1}")
    end
  end

  defp key_problems(record, ctx, id) do
    file = record["key"]["file"]

    with {:ok, path} <- key_path(ctx.key_root, file),
         {:ok, bytes} <- read_key(path, file) do
      actual = Cq.sha256(bytes)

      if actual == record["key"]["sha256"],
        do: [],
        else: [
          "#{id}: key file #{file} changed since the draw (sha256 #{short(record["key"]["sha256"])} -> #{short(actual)})"
        ]
    else
      {:error, problems} -> Enum.map(problems, &"#{id}: #{&1}")
    end
  end

  defp key_path(key_root, file) do
    root = Path.expand(key_root)

    cond do
      Path.type(file) != :relative ->
        {:error, ["key file #{file} must be relative to the key root"]}

      ".." in Path.split(file) ->
        {:error, ["key file #{file} leaves the key root"]}

      true ->
        {:ok, Path.join(root, file)}
    end
  end

  defp read_key(path, file) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, ["key file #{file}: #{:file.format_error(reason)}"]}
    end
  end

  defp short(hash) when is_binary(hash), do: String.slice(hash, 0, 12)
  defp short(other), do: inspect(other)
end
