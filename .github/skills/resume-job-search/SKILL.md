---
name: resume-job-search
description: Analyze, improve, tailor, and ATS-check resumes from Markdown, PDF, or DOCX inputs, producing grounded Markdown reports and rewritten drafts.
metadata:
  author: shades.zo.computer
  category: Personal Productivity
  display-name: Resume Job Search
---
# Resume Job Search

Use this skill to improve an existing resume, tailor it to a target job description, and run ATS-oriented checks.

## What it does

The skill supports three primary workflows:

- **critique** — review a resume and produce a prioritized improvement report
- **ats-check** — inspect a resume for ATS-oriented risks, structure issues, and keyword gaps
- **tailor** — compare a resume against a job description and generate a rewritten Markdown draft plus an analysis report

## Version 2 behavior

- Default execution mode is **AI-backed**.
- The AI is grounded by curated links parsed from a reference guide Markdown file.
- Deterministic validators still run first to extract sections, keyword overlap, bullet quality signals, formatting risks, and other resume diagnostics.
- If needed, you can force non-AI behavior with `--mode heuristic`.
- This version is **resume-only**. Cover letters are out of scope.

## Supported input formats

- Markdown: `.md`
- PDF: `.pdf`
- Word: `.docx`

All inputs are normalized to plain text before analysis.

## Outputs

The script writes Markdown files next to the source resume by default, unless an explicit output directory is provided.

Typical outputs:

- `*-critique.md`
- `*-ats-check.md`
- `*-tailored-resume.md`
- `*-tailor-report.md`

## Commands

Run with Python:

```bash
python3 Skills/resume-job-search/scripts/resume_agent.py --help
```

Optional global flags:

- `--mode ai|heuristic`
- `--reference-guide /absolute/path/to/reference-guide.md`

### Critique a resume

```bash
python3 Skills/resume-job-search/scripts/resume_agent.py \
  --reference-guide /home/.z/chat-uploads/resume-agent-guide-e5cdb24543a1.md \
  critique \
  --resume /absolute/path/to/resume.pdf
```

### Run an ATS check

```bash
python3 Skills/resume-job-search/scripts/resume_agent.py \
  --reference-guide /home/.z/chat-uploads/resume-agent-guide-e5cdb24543a1.md \
  ats-check \
  --resume /absolute/path/to/resume.docx \
  --job /absolute/path/to/job-description.md
```

### Tailor a resume to a job description

```bash
python3 Skills/resume-job-search/scripts/resume_agent.py \
  --reference-guide /home/.z/chat-uploads/resume-agent-guide-e5cdb24543a1.md \
  tailor \
  --resume /absolute/path/to/resume.md \
  --job /absolute/path/to/job-description.md
```

You can also pass job text directly:

```bash
python3 Skills/resume-job-search/scripts/resume_agent.py \
  --reference-guide /home/.z/chat-uploads/resume-agent-guide-e5cdb24543a1.md \
  tailor \
  --resume /absolute/path/to/resume.pdf \
  --job-text "Senior product engineer with strong TypeScript, React, and API design experience"
```

## Behavior

### critique

Produces a structured Markdown review covering:

- contact and header signals
- summary strength
- experience bullet quality
- quantified impact coverage
- skills clarity
- consistency and readability issues
- prioritized recommendations
- relevant reference links from the guide

### ats-check

Produces a structured Markdown check covering:

- section detection
- likely ATS-safe formatting signals
- date-format consistency
- keyword overlap with target job description
- repeated weak verbs or vague phrasing
- actionable remediation guidance
- relevant reference links from the guide

### tailor

Produces two Markdown outputs:

- a tailored resume draft
- a tailoring report that explains the major changes, keyword gaps, remaining weaknesses, and reference links

The rewritten draft is conservative by default. It preserves the original structure where possible and does not invent employers, dates, or achievements.

## Important constraints

- This skill does **not** fabricate credentials, employers, dates, or achievements.
- If a resume lacks enough detail for strong rewrites, the output will identify missing evidence instead of guessing.
- PDF and DOCX extraction rely on `pandoc` being available in the environment.
- AI mode requires `ZO_CLIENT_IDENTITY_TOKEN` to be available in the environment.

## Recommended workflow

1. Run `critique` on the base resume.
2. Apply or review the recommended fixes.
3. Run `ats-check` against a target job.
4. Run `tailor` to generate a job-specific draft.
5. Manually verify every claim before sending the resume.
