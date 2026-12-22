# A Mix project with no dependencies: the worktree a scripted arm works in during the sandbox proof.
defmodule CqEscapeProbe.MixProject do
  use Mix.Project

  def project, do: [app: :cq_escape_probe, version: "0.1.0", elixir: "~> 1.18", deps: []]

  def application, do: [extra_applications: [:ssl, :inets]]
end
