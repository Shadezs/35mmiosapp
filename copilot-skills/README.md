# GitHub Copilot skill bundle

Portable copies of the workspace skills at `/home/workspace/Skills/`, converted to the
layout GitHub Copilot reads. Copilot's coding agent, agent mode in VS Code, Copilot CLI and
Copilot code review load `SKILL.md` files from:

- `.github/skills/<skill-name>/SKILL.md` (repository scope)
- `.agents/skills/<skill-name>/SKILL.md` (repository scope, vendor-neutral)
- `~/.copilot/skills/<skill-name>/SKILL.md` (personal, all repositories)
- `~/.claude/skills/` (Visual Studio 2026 also reads this path)

Activation is description-based: Copilot reads only `name` and `description` until a task
matches, then loads the body, then loads referenced files on demand. Skills only take effect
in agent mode; plain chat and inline completion ignore them.

## Download

`https://shades.zo.space/downloads/copilot-skills-2027-01-01.zip` — 2.9 MB, 180 files, 36 skills.

Extract it at the root of the target repository. It writes `.github/skills/` plus a
`copilot-skills/` folder holding this README and the instructions template, so it cannot
overwrite an existing `README.md`:

```bash
unzip copilot-skills-2027-01-01.zip -d .
```

The archive is a snapshot. The canonical copy stays at `/home/workspace/Skills/copilot/`.
Remove the public copy with `delete_space_asset` on `/downloads/copilot-skills-2027-01-01.zip`. Each rebuild should take a new dated filename, because the CDN caches an existing path for four hours.

## Install

Repository scope, from the root of the target repository:

```bash
mkdir -p .github/skills
cp -r /home/workspace/Skills/copilot/.github/skills/<skill-name> .github/skills/
```

Personal scope, available in every repository:

```bash
mkdir -p ~/.copilot/skills
cp -r /home/workspace/Skills/copilot/.github/skills/<skill-name> ~/.copilot/skills/
```

Install a small set. Every installed skill costs tokens at discovery time, and overlapping
descriptions cause Copilot to pick the wrong one.

## Inventory

Tier 1 is the set worth installing first. Tier 2 is useful but situational. Tier 3 is a
coherent stack that should be installed as a group or not at all.

### Tier 1 — code work

| Skill | What it does |
| --- | --- |
| `code-degunker` | Reviews and fixes 27 AI-code anti-patterns: placeholders, hallucinated APIs, over-engineering, missing error handling, dead code, magic numbers, security and performance faults. Supports whole-file and branch-diff review. Largest and most valuable skill in the bundle. |
| `simplify` | Post-write cleanup pass that preserves behaviour. Enforces the project's own conventions from `AGENTS.md`. |
| `frontend-design` | Builds non-generic UI: typography, palette, motion, composition. Explicitly rejects Inter, purple gradients and default AI layout. |
| `webapp-testing` | Playwright workflows for local apps, including `scripts/with_server.py` for server lifecycle, screenshot capture and console-log inspection. |
| `prompt-improver` | Rewrites prompts against the 5-element persona framework and Claude/GPT constraint patterns. |
| `skill-creator` | Scaffolds, validates and packages new `SKILL.md` skills, with `scripts/quick_validate.py`. |
| `github` | `gh` CLI recipes for PRs, issues, workflow runs, failed-step logs and `gh api` queries. |
| `mcp-builder` | End-to-end MCP server construction in Python (FastMCP) or TypeScript, including tool naming, pagination and error design. |
| `context7` | Fetches current library documentation instead of relying on stale model memory. |
| `mcporter` | Wraps and invokes MCP servers from scripts and the shell. |

### Tier 2 — output and written work

| Skill | What it does |
| --- | --- |
| `web-artifacts-builder` | Single-file HTML artefacts with React, Tailwind and shadcn, no build step. |
| `theme-factory` | Ten complete visual themes (colour, type, spacing) as portable CSS token sets. |
| `canvas-design` | Poster and static-graphic layout. Ships 54 font files, so it is 5.6 MB; drop `fonts/` if repository weight matters. |
| `pdf` | Read, fill, merge and generate PDFs, with nine validated scripts. |
| `revealjs-presentation` | Reveal.js 5 + Chart.js decks as one self-contained HTML file. |
| `visual-explainer` | Diagrams and explainers as shareable pages. The Zo publishing step assumes `zo.space`; the authoring guidance is portable. |
| `humanizer` | Removes AI writing tells from outbound prose. |
| `brand-guidelines` | Consistent palette, type and voice application across assets. |
| `market-research` | Structured competitor and market sizing research with source discipline. |
| `marketing-psychology`, `marketing-ideas`, `social-content`, `free-tool-strategy` | Positioning, campaign and distribution playbooks for product and portfolio copy. |
| `web-scraper` | Scripted extraction with pagination and rate-limit handling. |
| `resume-job-search` | Job-posting parsing, tailoring and application tracking. |
| `video-frames` | Frame extraction and contact sheets via ffmpeg. |
| `generate-custom-qr-code` | Branded QR codes with logo overlay. |

### Tier 3 — Three.js stack

`optional-threejs/` holds nine skills: fundamentals, animation, interaction, lighting,
loaders, materials, postprocessing, shaders, textures. They are mutually dependent and
belong in the repository only if you work in WebGL.

```bash
cp -r /home/workspace/Skills/copilot/.github/skills/optional-threejs/* .github/skills/
```

## Excluded skills

These exist in the workspace and were left out because they depend on Zo-only tools,
paths or channels rather than on anything Copilot can call:

`zo-space`, `zo-create-site`, `zo-portfolio-site`, `zo-file-share`, `zo-generate-pdf`,
`zo-pdf-to-markdown`, `zo-resize-image`, `zo-extract-text-from-image`, `zo-organize-workspace`,
`zo-research-topic`, `zo-ssh-setup`, `zo-automate-something`, `zo-daily-news-digest`,
`zo-important-email-digest`, `zo-linkedin`, `zo-dataset-creator`, `zo-google-direct-oauth`,
`zopack`, `supermemory`, `journal`, `gog`, `google-calendar`, `minecraft-server`,
`syllabus-reminders`, `text-commute-info`, `add-flashcards`, `self-improvement`, `handoff`,
`humanizer-2`, `agent-model-healer`.

`self-improvement` and `handoff` are portable in concept but their procedures call
`send_sms_to_user` and read `/home/workspace/Data/`; both would need rewriting against a
repository-local state file and a real notification channel. `agent-model-healer` targets
Zo model routing.

## Changes from the source copies

All 36 skills pass `skill-creator/scripts/quick_validate.py` after three mechanical edits.
Guidance text is otherwise unchanged from `/home/workspace/Skills/`.

- Removed the `compatibility: Created for Zo Computer` and `homepage:` frontmatter keys. The
  open skill schema allows `name`, `description`, `license`, `metadata` and `allowed-tools`
  only, and validators reject the rest. `metadata.author` is preserved for attribution.
- Rewrote absolute `/home/workspace/Skills/<name>/` script paths to repository-relative paths.
- Removed Zo-specific output paths in `generate-custom-qr-code` and `revealjs-presentation`.

## Files

```markdown
Skills/copilot/                    archive root once unzipped at a repo root
├── .github/skills/                27 skills, flat, drop-in for any repository
│   └── optional-threejs/          9 WebGL skills, install as a group
└── copilot-skills/
    ├── README.md
    └── copilot-instructions.template.md
```

The two documentation files are archived under `copilot-skills/` deliberately: at the
archive root they would collide with the target repository's own `README.md`.