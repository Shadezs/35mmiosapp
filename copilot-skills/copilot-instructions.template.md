# Project instructions

## Non-negotiables

- Validate and sanitize all user input at the boundary before it reaches logic or storage.
- Never place secrets, credentials, tokens or personal data in source, logs, fixtures or test output. Read them from the environment.
- Handle every error explicitly with a meaningful message. No swallowed exceptions, no empty catch blocks.
- Do not perform destructive operations (delete, overwrite, drop, force-push) without confirmation.
- Do not add a dependency without approval. Use the stack already present.
- Preserve existing public URLs, domains, visibility settings and deployment configuration unless the task requires changing them.

## Before editing

- Read `README.md` and `AGENTS.md` if present.
- Match the existing structure, naming, error style and test layout. Consistency with this codebase outranks general best practice.
- For changes spanning more than one file or component, state the plan before writing code.

## Code standards

- Constructor-based dependency injection over field injection.
- Named constants instead of magic numbers and literal strings.
- Business logic separate from UI rendering and data access.
- Extract repeated logic into shared utilities rather than copying it.
- Prefer small, focused changes over rewrites.

## Tests

- Add or update unit tests when adding functions or changing core logic.
- Never delete or overwrite an existing test without explicit instruction.

## After editing

- Summarize what changed and why.
- Flag anything that could break existing behaviour before it is applied.
- If a large refactor is warranted, recommend committing the current working state first.
