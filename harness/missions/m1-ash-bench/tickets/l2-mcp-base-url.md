# L2: MCP client base URL (copy of m0-locator t2)

prompt:
  The harness talks to per-worktree daemons over an MCP client. Which
  module implements that client, and what is the base URL pattern it
  builds for a registry port (including which application config key
  overrides the host)? Cite the module and function.

expect:
  - "Harness.Mcp.Client"
  - "base_url"
  - "mcp_base"
