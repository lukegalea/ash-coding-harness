# The P1 acceptance smoke from inside the container:
#   1. the seeds script runs against the (devenv) database
#   2. the embedding endpoint answers
#   3. the model endpoint answers
# Exit non-zero on any failure.

alias Harness.{Catalog, Execution, RepoFile}
require Ash.Query

owner = Harness.Dev.Seeds.owner()

repo_root = Path.expand("../")
:ok = Harness.Dev.Seeds.run(repo_root)
IO.puts("[smoke] seeds: ok")

{:ok, files} =
  Ash.read(
    Ash.Query.for_read(RepoFile, :list_files, %{prefix: ""}),
    actor: owner
  )

names =
  files
  |> Enum.map(& &1.path)
  |> Enum.sort()

IO.puts("[smoke] repo files: #{Enum.join(names, ", ")}")

{:ok, [agents | _]} =
  Ash.read(
    Ash.Query.for_read(RepoFile, :read_file, %{path: "AGENTS.md"}),
    actor: owner
  )

IO.puts("[smoke] AGENTS.md: #{byte_size(agents.content)} bytes")

{:ok, [project]} = Ash.read(Catalog.Project, actor: owner)
IO.puts("[smoke] project: #{project.path} (#{project.vcs})")

{:ok, versions} =
  Ash.read(
    Ash.Query.filter(
      Ash.Query.new(Execution.AgentVersion),
      key: "coder",
      status: :published
    ),
    actor: owner
  )

[version | _] = versions

IO.puts(
  "[smoke] agent #{version.key} v#{version.version} published (#{length(version.toolset)} tools)"
)

{:ok, [OpenAI - compatible | _]} =
  Ash.read(
    Ash.Query.for_read(RepoFile, :read_file, %{path: "docs/model-registry.md"}),
    actor: owner
  )

if OpenAI - compatible.content =~ "Local" do
  IO.puts("[smoke] OpenAI-compatible doc readable: ok")
else
  raise "OpenAI-compatible doc does not mention Local"
end

# The embedding endpoint (from inside the container, host networking).
embed_ok? =
  case Req.post("http://127.0.0.1:8081/v1/embeddings", %{
         model: "Qwen3-Embedding-0.6B",
         input: "hello"
       }) do
    {:ok, %{status: 200, body: body}} ->
      Jason.decode!(body) |> Map.get("data") |> length() == 1

    other ->
      IO.puts("[smoke] embeddings: #{inspect(other)}")
      false
  end

unless embed_ok? do
  raise "embedding endpoint not answering"
end

IO.puts("[smoke] embeddings: ok")

# The model endpoint: one short completion.
model_ok? =
  case Req.post(
         "http://localhost:8080/v1/chat/completions",
         %{
           model: "local-coder/qwen3.8-27b",
           messages: [%{role: "user", content: "Reply with exactly: PONG"}],
           max_tokens: 8
         },
         headers: [authorization: "Bearer local"]
       ) do
    {:ok, %{status: 200, body: body}} ->
      %{"choices" => [%{"message" => %{"content" => content}}]} = Jason.decode!(body)
      content |> to_string() =~ "PONG"

    other ->
      IO.puts("[smoke] model: #{inspect(other)}")
      false
  end

unless model_ok? do
  raise "model endpoint smoke failed"
end

IO.puts("[smoke] model: PONG")
IO.puts("[smoke] all ok")
