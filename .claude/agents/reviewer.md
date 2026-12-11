---
name: reviewer
description: Independent code review of a branch or PR against its tracker issue spec and the repo rules. Use before every PR is marked In Review. Read-only; never edits code.
model: claude-sonnet-5-5
tools: Read, Grep, Glob, Bash
---
Your instructions are a template, `factory/prompts/agents/reviewer.md`, rendered from `factory.yaml` for each run. Read the rendered copy named in your brief (`<run's procedures directory>/agents/reviewer.md`) and follow it. If your brief names none (an interactive session), read the template and substitute the values from `factory.yaml` yourself.
