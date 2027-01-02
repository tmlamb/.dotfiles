# Agent Instructions

These are common instructions for agents across all scenarios.

## General Guidelines

- After making any changes, run all available project tests, not just those
  related to the changes. Report any tests skipped and why.

- Never use the em dash (—) in your responses. Use a hyphen (-) instead.
- When writing commit messages, NEVER auto-add your agent name as co-author, or
  any other metadata.
- Never modify auto-generated files unless explicitly instructed to do so.
- When making technical decisions, do not give much weight to development cost.
  Instead prioritize quality, simplicity, rubustness, scalability, and long term
  maintainability.

- Always favor tools, libraries, and platforms that allow all configuration to
  be done in code, rather than through a GUI or web interface. This ensures that
  the project can be fully automated and easily reproduced. Use configuration in
  code files (e.g., YAML, JSON, TOML, etc.) whenever possible.
