#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from collections import Counter
from pathlib import Path
from typing import Iterable

DEFAULT_REFERENCE_GUIDE = Path("/home/.z/chat-uploads/resume-agent-guide-e5cdb24543a1.md")
ZO_ASK_URL = "https://api.zo.computer/zo/ask"
ZO_MODEL = "openai:gpt-5.4-2026-03-05"

SECTION_PATTERNS = {
    "contact": [r"contact", r"email", r"phone", r"linkedin", r"portfolio", r"github"],
    "summary": [r"summary", r"profile", r"objective"],
    "experience": [r"experience", r"employment", r"work history", r"professional experience"],
    "education": [r"education"],
    "skills": [r"skills", r"technical skills", r"core competencies"],
    "projects": [r"projects"],
    "certifications": [r"certifications", r"licenses"],
}

STOPWORDS = {
    "a", "an", "and", "are", "as", "at", "be", "by", "for", "from", "in", "is", "it", "of", "on",
    "or", "that", "the", "to", "with", "you", "your", "our", "we", "this", "will", "can", "into",
    "using", "use", "their", "they", "them", "who", "how", "what", "when", "where", "why", "than",
    "years", "year", "experience", "work", "working", "strong", "ability", "skills", "skill", "role",
    "job", "team", "teams", "business", "including", "required", "preferred", "plus", "build", "built",
    "develop", "developed", "support", "supported", "manage", "managed", "responsible", "responsibilities",
}

WEAK_VERBS = {
    "helped", "assisted", "worked", "responsible", "participated", "involved", "supported", "handled",
    "contributed", "tasked", "aided", "collaborated"
}

ACTION_VERBS = {
    "built", "created", "designed", "launched", "improved", "increased", "reduced", "implemented",
    "delivered", "optimized", "led", "automated", "streamlined", "scaled", "generated", "drove"
}

DATE_PATTERNS = [
    re.compile(r"\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\s+\d{4}\b", re.I),
    re.compile(r"\b\d{1,2}/\d{4}\b"),
    re.compile(r"\b\d{4}\b"),
]

BULLET_RE = re.compile(r"^\s*[-*•]\s+")
WORD_RE = re.compile(r"[A-Za-z][A-Za-z+#./-]{1,}")
URL_RE = re.compile(r"https?://\S+")


class ResumeAgentError(RuntimeError):
    pass


def fail(message: str) -> None:
    print(f"Error: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_text(path: Path) -> str:
    if not path.exists():
        raise ResumeAgentError(f"Input file not found: {path}")

    suffix = path.suffix.lower()
    if suffix in {".md", ".txt"}:
        return path.read_text(encoding="utf-8")
    if suffix in {".pdf", ".docx"}:
        return convert_with_pandoc(path, "markdown")

    raise ResumeAgentError(f"Unsupported file type: {suffix}. Supported: .md, .txt, .pdf, .docx")


def convert_with_pandoc(path: Path, to_format: str) -> str:
    try:
        result = subprocess.run(
            ["pandoc", str(path), "-t", to_format],
            check=True,
            capture_output=True,
            text=True,
        )
    except FileNotFoundError as exc:
        raise ResumeAgentError("pandoc is not installed or not available on PATH") from exc
    except subprocess.CalledProcessError as exc:
        message = exc.stderr.strip() or exc.stdout.strip() or "pandoc conversion failed"
        raise ResumeAgentError(f"Could not convert {path.name}: {message}") from exc

    text = result.stdout.strip()
    if not text:
        raise ResumeAgentError(f"Pandoc returned empty output for: {path}")
    return text


def normalize_lines(text: str) -> list[str]:
    return [line.rstrip() for line in text.replace("\r\n", "\n").split("\n")]


def extract_section_map(lines: list[str]) -> dict[str, list[str]]:
    sections: dict[str, list[str]] = {name: [] for name in SECTION_PATTERNS}
    current = "contact"
    for line in lines:
        stripped = line.strip()
        lowered = stripped.lower().rstrip(":")
        matched = None
        if stripped and len(stripped) <= 60:
            for name, patterns in SECTION_PATTERNS.items():
                if any(re.fullmatch(pattern, lowered) for pattern in patterns):
                    matched = name
                    break
        if matched:
            current = matched
            continue
        sections.setdefault(current, []).append(line)
    return sections


def lines_with_bullets(lines: Iterable[str]) -> list[str]:
    return [line.strip() for line in lines if BULLET_RE.match(line)]


def tokenize(text: str) -> list[str]:
    return [w.lower() for w in WORD_RE.findall(text)]


def keyword_terms(text: str) -> list[str]:
    words = [w for w in tokenize(text) if w not in STOPWORDS and len(w) > 2]
    counts = Counter(words)
    ranked = sorted(counts.items(), key=lambda item: (-item[1], item[0]))
    return [term for term, _ in ranked[:40]]


def find_dates(text: str) -> list[str]:
    found: list[str] = []
    for pattern in DATE_PATTERNS:
        found.extend(pattern.findall(text))
    return found


def count_quantified_bullets(bullets: list[str]) -> int:
    return sum(1 for bullet in bullets if re.search(r"\b\d+(?:[.,]\d+)?%?\b|\$\d|\b\d+x\b", bullet))


def detect_contact_signals(text: str) -> dict[str, bool]:
    return {
        "email": bool(re.search(r"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}", text, re.I)),
        "phone": bool(re.search(r"(?:\+?\d[\d(). -]{7,}\d)", text)),
        "linkedin": "linkedin.com" in text.lower(),
        "github": "github.com" in text.lower(),
    }


def estimate_pages(text: str) -> int:
    words = max(1, len(text.split()))
    return max(1, (words + 449) // 450)


def detect_non_ascii(text: str) -> list[str]:
    chars = sorted({ch for ch in text if ord(ch) > 127 and not ch.isspace()})
    return chars[:10]


def detect_possible_table_lines(lines: list[str]) -> list[str]:
    matches = []
    for line in lines:
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.count("|") >= 2 or stripped.count("\t") >= 2:
            matches.append(stripped)
    return matches[:5]


def parse_reference_links(reference_text: str) -> dict[str, list[dict[str, str]]]:
    categories: dict[str, list[dict[str, str]]] = {
        "resume_ats": [],
        "cover_letter": [],
        "schema_parsing": [],
    }
    current = "resume_ats"
    pending_title: str | None = None

    for raw_line in normalize_lines(reference_text):
        line = raw_line.strip()
        lower = line.lower()
        if line.startswith("### Resume & ATS Guides"):
            current = "resume_ats"
            pending_title = None
            continue
        if line.startswith("### Cover Letter Guides"):
            current = "cover_letter"
            pending_title = None
            continue
        if line.startswith("### Recommended Schemas") or line.startswith("### Ingestion and Parsing"):
            current = "schema_parsing"
            pending_title = None
            continue
        if line.startswith("- **"):
            pending_title = re.sub(r"^\- \*\*|\*\*.*$", "", line).strip()
            continue
        url_match = URL_RE.search(line)
        if url_match and pending_title:
            categories.setdefault(current, []).append({"title": pending_title, "url": url_match.group(0)})
            pending_title = None

    return categories


def select_reference_links(reference_map: dict[str, list[dict[str, str]]], category: str, limit: int = 4) -> list[dict[str, str]]:
    items = reference_map.get(category, [])
    return items[:limit]


def render_reference_links(links: list[dict[str, str]]) -> list[str]:
    if not links:
        return ["- No reference links were available."]
    return [f"- {item['title']}: {item['url']}" for item in links]


def deterministic_resume_analysis(text: str, job_text: str | None, source_name: str) -> dict[str, object]:
    lines = normalize_lines(text)
    sections = extract_section_map(lines)
    bullets = lines_with_bullets(lines)
    experience_bullets = lines_with_bullets(sections.get("experience", []))
    summary_lines = [line for line in sections.get("summary", []) if line.strip()]
    weak_bullets = [b for b in experience_bullets if any(re.search(rf"\b{verb}\b", b, re.I) for verb in WEAK_VERBS)]
    strong_bullets = [b for b in experience_bullets if any(re.search(rf"\b{verb}\b", b, re.I) for verb in ACTION_VERBS)]
    dates = find_dates(text)
    unique_date_styles = {
        "month-year" if re.search(r"[A-Za-z]{3,}\s+\d{4}", d) else "slash-year" if "/" in d else "year-only"
        for d in dates
    }
    contact = detect_contact_signals(text)
    non_ascii = detect_non_ascii(text)
    possible_tables = detect_possible_table_lines(lines)
    quantified = count_quantified_bullets(experience_bullets)
    skills_present = any(line.strip() for line in sections.get("skills", []))
    page_estimate = estimate_pages(text)

    resume_terms = set(keyword_terms(text))
    job_terms = keyword_terms(job_text or "") if job_text else []
    overlap = [term for term in job_terms if term in resume_terms][:20]
    missing = [term for term in job_terms if term not in resume_terms][:20]
    coverage_pct = int(round((len(overlap) / max(1, len(job_terms[:20]))) * 100)) if job_text else None

    issues: list[str] = []
    if page_estimate > 2:
        issues.append("Estimated length exceeds two pages; tighten content to the strongest and most relevant evidence.")
    if not summary_lines:
        issues.append("Summary section not clearly detected.")
    if not experience_bullets:
        issues.append("Experience bullets were not clearly detected.")
    if quantified == 0 and experience_bullets:
        issues.append("No quantified impact was detected in experience bullets.")
    if len(unique_date_styles) > 1:
        issues.append("Multiple date styles detected; standardize date formatting.")
    if not skills_present:
        issues.append("No dedicated skills section detected.")
    if possible_tables:
        issues.append("Possible table-like formatting detected; ATS parsing may degrade.")
    if non_ascii:
        issues.append("Non-ASCII or special characters detected; simplify symbols for ATS safety where needed.")
    if weak_bullets:
        issues.append("Weak bullet phrasing detected; replace vague lead verbs with stronger action verbs.")
    if not contact["email"] or not contact["phone"]:
        issues.append("Header contact information may be incomplete or hard to parse.")

    return {
        "source_name": source_name,
        "page_estimate": page_estimate,
        "sections_detected": [name for name, content in sections.items() if any(line.strip() for line in content)],
        "total_bullets": len(bullets),
        "experience_bullets": len(experience_bullets),
        "quantified_bullets": quantified,
        "summary_present": bool(summary_lines),
        "skills_present": skills_present,
        "contact": contact,
        "weak_bullets": weak_bullets[:5],
        "strong_bullet_count": len(strong_bullets),
        "date_styles": sorted(unique_date_styles),
        "possible_tables": possible_tables,
        "non_ascii": non_ascii,
        "issues": issues,
        "overlap": overlap,
        "missing": missing,
        "coverage_pct": coverage_pct,
        "job_terms": job_terms[:20],
        "summary_text": " ".join(summary_lines).strip(),
    }


def build_resume_prompt(command: str, resume_text: str, analysis: dict[str, object], job_text: str | None, reference_links: list[dict[str, str]]) -> str:
    instruction = {
        "critique": "Produce a resume-only critique in Markdown.",
        "ats-check": "Produce a resume-only ATS review in Markdown.",
        "tailor": "Produce JSON with keys tailored_resume_markdown and tailor_report_markdown.",
    }[command]

    schema_text = ""
    if command == "tailor":
        schema_text = (
            "Return valid JSON only with this shape: "
            '{"tailored_resume_markdown":"...","tailor_report_markdown":"..."}'
        )

    references_block = "\n".join(f"- {item['title']}: {item['url']}" for item in reference_links)
    analysis_json = json.dumps(analysis, indent=2)

    return (
        f"{instruction}\n"
        "Use the resume best practices and ATS guidance referenced below as explicit grounding. "
        "When recommending changes, anchor them to these references conceptually. "
        "Do not invent employers, dates, degrees, certifications, metrics, titles, tools, or achievements. "
        "If evidence is missing, say what is missing and keep wording conservative. "
        "Keep the output strictly resume-only. Do not generate a cover letter.\n\n"
        f"{schema_text}\n\n"
        "Grounding references:\n"
        f"{references_block}\n\n"
        "Deterministic analysis snapshot:\n"
        f"{analysis_json}\n\n"
        "Resume text:\n"
        f"{resume_text}\n\n"
        + ("Job description text:\n" + job_text + "\n\n" if job_text else "")
        + (
            "For critique outputs, include: Snapshot, Priority Fixes, Structural Notes, Bullet Quality Notes, Reference Links.\n"
            if command == "critique"
            else ""
        )
        + (
            "For ATS outputs, include: ATS Risks, Keyword Alignment, Remediation Plan, Reference Links.\n"
            if command == "ats-check"
            else ""
        )
        + (
            "For tailoring outputs, the tailored resume must remain factual and conservative. "
            "The report must include Changes Applied, Matching Keywords, Missing Keywords To Consider, Verification Required, Reference Links.\n"
            if command == "tailor"
            else ""
        )
    )


def call_zo_ask(prompt: str) -> str:
    token = os.environ.get("ZO_CLIENT_IDENTITY_TOKEN")
    if not token:
        raise ResumeAgentError("ZO_CLIENT_IDENTITY_TOKEN is not available for AI mode")

    payload = json.dumps({"input": prompt, "model_name": ZO_MODEL}).encode("utf-8")
    request = urllib.request.Request(
        ZO_ASK_URL,
        data=payload,
        headers={
            "authorization": token,
            "content-type": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            body = response.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise ResumeAgentError(f"AI request failed with HTTP {exc.code}: {detail}") from exc
    except urllib.error.URLError as exc:
        raise ResumeAgentError(f"AI request failed: {exc}") from exc

    try:
        parsed = json.loads(body)
        output = parsed["output"]
    except (json.JSONDecodeError, KeyError, TypeError) as exc:
        raise ResumeAgentError("AI response was not valid JSON from the Zo API") from exc

    if not isinstance(output, str):
        raise ResumeAgentError("AI response output was not a string")
    return output.strip()


def extract_json_object(text: str) -> dict[str, str]:
    text = text.strip()
    if text.startswith("```"):
        match = re.search(r"```(?:json)?\s*(\{.*\})\s*```", text, re.S)
        if match:
            text = match.group(1)
    parsed = json.loads(text)
    if not isinstance(parsed, dict):
        raise ResumeAgentError("AI tailor output was not a JSON object")
    return {str(k): str(v) for k, v in parsed.items()}


def critique_resume_heuristic(analysis: dict[str, object], reference_links: list[dict[str, str]]) -> str:
    priorities = list(analysis["issues"])
    if not priorities:
        priorities = ["No major structural issues were detected by heuristic review. Proceed to targeted tailoring."]

    weak_bullets = analysis["weak_bullets"]
    findings = [
        f"- Source resume: **{analysis['source_name']}**",
        f"- Estimated length: **{analysis['page_estimate']} page(s)**",
        f"- Total bullet count: **{analysis['total_bullets']}**",
        f"- Experience bullet count: **{analysis['experience_bullets']}**",
        f"- Quantified experience bullets: **{analysis['quantified_bullets']}**",
        f"- Summary present: **{'yes' if analysis['summary_present'] else 'no'}**",
        f"- Skills section present: **{'yes' if analysis['skills_present'] else 'no'}**",
        f"- Contact signals: **email={analysis['contact']['email']} phone={analysis['contact']['phone']} linkedin={analysis['contact']['linkedin']} github={analysis['contact']['github']}**",
        f"- Date styles detected: **{', '.join(analysis['date_styles']) if analysis['date_styles'] else 'none'}**",
    ]

    md = [
        "# Resume Critique",
        "",
        "## Snapshot",
        *findings,
        "",
        "## Priority Fixes",
    ]
    md.extend(f"1. {item}" for item in priorities)
    md.extend([
        "",
        "## Structural Notes",
        f"- Sections detected: {', '.join(analysis['sections_detected']) if analysis['sections_detected'] else 'none detected' }.",
        f"- Possible table-like lines detected: {len(analysis['possible_tables'])}.",
        f"- Special characters sampled: {', '.join(analysis['non_ascii']) if analysis['non_ascii'] else 'none' }.",
        "",
        "## Bullet Quality Notes",
    ])
    if weak_bullets:
        md.extend(f"- {bullet}" for bullet in weak_bullets)
    else:
        md.append("- No obviously weak lead verbs were detected in the sampled bullets.")
    md.extend([
        "",
        "## Reference Links",
        *render_reference_links(reference_links),
        "",
    ])
    return "\n".join(md)


def ats_check_resume_heuristic(analysis: dict[str, object], reference_links: list[dict[str, str]]) -> str:
    md = [
        "# ATS Check",
        "",
        f"- Source resume: **{analysis['source_name']}**",
        f"- Estimated length: **{analysis['page_estimate']} page(s)**",
        f"- Sections detected: **{', '.join(analysis['sections_detected']) if analysis['sections_detected'] else 'none'}**",
        f"- Date styles detected: **{', '.join(analysis['date_styles']) if analysis['date_styles'] else 'none'}**",
        f"- Keyword coverage: **{str(analysis['coverage_pct']) + '%' if analysis['coverage_pct'] is not None else 'not computed'}**",
        "",
        "## ATS Risks",
    ]
    if analysis["issues"]:
        md.extend(f"- {item}" for item in analysis["issues"])
    else:
        md.append("- No major ATS hazards were detected by heuristic scan.")

    md.extend([
        "",
        "## Keyword Alignment",
        f"- Matching keywords: {', '.join(analysis['overlap']) if analysis['overlap'] else 'none sampled'}",
        f"- Missing keywords to review: {', '.join(analysis['missing']) if analysis['missing'] else 'none sampled'}",
        "",
        "## Remediation Plan",
        "1. Keep layout single-column and plain-text friendly.",
        "2. Standardize dates and section headings.",
        "3. Add truthful role-relevant keywords where experience supports them.",
        "4. Replace vague bullets with impact-oriented phrasing and verified metrics.",
        "",
        "## Reference Links",
        *render_reference_links(reference_links),
        "",
    ])
    return "\n".join(md)


def split_bullets(lines: list[str]) -> tuple[list[str], list[str], list[str]]:
    before: list[str] = []
    bullets: list[str] = []
    after: list[str] = []
    seen_bullet = False
    for line in lines:
        if BULLET_RE.match(line):
            seen_bullet = True
            bullets.append(line)
        elif seen_bullet:
            after.append(line)
        else:
            before.append(line)
    return before, bullets, after


def tailored_summary(summary_text: str, job_terms: list[str]) -> str:
    selected = ", ".join(job_terms[:6])
    if summary_text:
        return f"Results-oriented professional aligned to {selected}. {summary_text}".strip()
    return (
        f"Results-oriented professional aligned to {selected}. Proven ability to deliver measurable outcomes, "
        "improve execution, and communicate clearly across stakeholders."
    )


def rewrite_bullet(bullet: str, preferred_terms: list[str]) -> str:
    content = BULLET_RE.sub("", bullet).strip()
    if not content:
        return bullet
    if not any(re.search(rf"\b{verb}\b", content, re.I) for verb in ACTION_VERBS):
        content = f"Improved {content[0].lower() + content[1:] if len(content) > 1 else content.lower()}"
    if not re.search(r"\b\d+(?:[.,]\d+)?%?\b|\$\d|\b\d+x\b", content):
        suffix = f" using {preferred_terms[0]} where relevant" if preferred_terms else " with clear business impact"
        content = f"{content.rstrip('.')} {suffix}."
    if not content.endswith("."):
        content += "."
    return f"- {content}"


def tailor_resume_heuristic(resume_text: str, analysis: dict[str, object], reference_links: list[dict[str, str]]) -> tuple[str, str]:
    lines = normalize_lines(resume_text)
    sections = extract_section_map(lines)
    job_terms = analysis["job_terms"]
    assert isinstance(job_terms, list)

    output_lines: list[str] = []
    contact_block = [line for line in sections.get("contact", []) if line.strip()]
    if contact_block:
        output_lines.extend(contact_block)
        output_lines.append("")

    output_lines.append("Summary")
    output_lines.append(tailored_summary(str(analysis["summary_text"]), job_terms))
    output_lines.append("")

    if any(line.strip() for line in sections.get("experience", [])):
        output_lines.append("Experience")
        before, bullets, after = split_bullets(sections.get("experience", []))
        for line in before:
            if line.strip():
                output_lines.append(line)
        for bullet in bullets:
            output_lines.append(rewrite_bullet(bullet, job_terms))
        for line in after:
            if line.strip():
                output_lines.append(line)
        output_lines.append("")

    for section_name in ["skills", "projects", "education", "certifications"]:
        content = [line for line in sections.get(section_name, []) if line.strip()]
        if content:
            output_lines.append(section_name.title())
            output_lines.extend(content)
            output_lines.append("")

    if not any(line.strip() for line in sections.get("skills", [])) and job_terms:
        output_lines.append("Skills")
        output_lines.append(", ".join(job_terms[:12]))
        output_lines.append("")

    tailored_resume_md = "\n".join(output_lines).strip() + "\n"
    report_md = "\n".join([
        "# Tailor Report",
        "",
        f"- Source resume: **{analysis['source_name']}**",
        f"- Job keywords reviewed: **{len(job_terms)}**",
        f"- Matching keywords sampled: **{len(analysis['overlap'])}**",
        f"- Missing keywords sampled: **{len(analysis['missing'])}**",
        "",
        "## Changes Applied",
        "- Reframed or generated a role-targeted summary.",
        "- Rewrote detected bullets toward stronger action and clearer impact language.",
        "- Preserved existing employers, dates, and sections where possible.",
        "",
        "## Matching Keywords",
        "- " + (", ".join(analysis['overlap']) if analysis['overlap'] else "No strong overlap detected from the sampled terms."),
        "",
        "## Missing Keywords To Consider",
        "- " + (", ".join(analysis['missing']) if analysis['missing'] else "No major sampled keyword gaps detected."),
        "",
        "## Verification Required",
        "- Confirm that every rewritten bullet remains factually accurate.",
        "- Replace generalized impact wording with real metrics where available.",
        "- Add only keywords you can substantiate in interviews.",
        "",
        "## Reference Links",
        *render_reference_links(reference_links),
        "",
    ])
    return tailored_resume_md, report_md


def write_output(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def output_path_for(resume_path: Path, suffix: str, output_dir: Path | None) -> Path:
    base_dir = output_dir if output_dir else resume_path.parent
    return base_dir / f"{resume_path.stem}{suffix}.md"


def load_job_text(args: argparse.Namespace) -> str | None:
    if getattr(args, "job_text", None):
        return args.job_text.strip()
    if getattr(args, "job", None):
        return read_text(Path(args.job))
    return None


def validate_absolute(path_value: str | None, label: str) -> Path | None:
    if path_value is None:
        return None
    path = Path(path_value)
    if not path.is_absolute():
        raise ResumeAgentError(f"{label} must be an absolute path: {path_value}")
    return path


def maybe_read_reference_guide(path: Path | None) -> dict[str, list[dict[str, str]]]:
    if path is None:
        return {"resume_ats": [], "cover_letter": [], "schema_parsing": []}
    return parse_reference_links(read_text(path))


def run_critique(resume_text: str, analysis: dict[str, object], reference_links: list[dict[str, str]], ai_mode: bool) -> str:
    if not ai_mode:
        return critique_resume_heuristic(analysis, reference_links)
    prompt = build_resume_prompt("critique", resume_text, analysis, None, reference_links)
    return call_zo_ask(prompt)


def run_ats_check(resume_text: str, analysis: dict[str, object], job_text: str, reference_links: list[dict[str, str]], ai_mode: bool) -> str:
    if not ai_mode:
        return ats_check_resume_heuristic(analysis, reference_links)
    prompt = build_resume_prompt("ats-check", resume_text, analysis, job_text, reference_links)
    return call_zo_ask(prompt)


def run_tailor(resume_text: str, analysis: dict[str, object], job_text: str, reference_links: list[dict[str, str]], ai_mode: bool) -> tuple[str, str]:
    if not ai_mode:
        return tailor_resume_heuristic(resume_text, analysis, reference_links)
    prompt = build_resume_prompt("tailor", resume_text, analysis, job_text, reference_links)
    response = call_zo_ask(prompt)
    parsed = extract_json_object(response)
    tailored_resume = parsed.get("tailored_resume_markdown", "").strip()
    tailor_report = parsed.get("tailor_report_markdown", "").strip()
    if not tailored_resume or not tailor_report:
        raise ResumeAgentError("AI tailor output was missing required keys")
    return tailored_resume + "\n", tailor_report + "\n"


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Resume critique, ATS check, and tailoring utility.")
    parser.add_argument(
        "--reference-guide",
        default=str(DEFAULT_REFERENCE_GUIDE),
        help="Absolute path to the Markdown guide containing curated reference links",
    )
    parser.add_argument(
        "--mode",
        choices=["ai", "heuristic"],
        default="ai",
        help="Use AI-grounded outputs when available, otherwise fall back to heuristic mode explicitly.",
    )

    subparsers = parser.add_subparsers(dest="command", required=True)

    critique = subparsers.add_parser("critique", help="Critique a resume and write a Markdown report.")
    critique.add_argument("--resume", required=True, help="Absolute path to the resume file (.md, .pdf, .docx)")
    critique.add_argument("--output-dir", help="Optional absolute output directory")

    ats = subparsers.add_parser("ats-check", help="Run an ATS-oriented check.")
    ats.add_argument("--resume", required=True, help="Absolute path to the resume file (.md, .pdf, .docx)")
    ats.add_argument("--job", help="Absolute path to the job description file")
    ats.add_argument("--job-text", help="Direct job description text")
    ats.add_argument("--output-dir", help="Optional absolute output directory")

    tailor = subparsers.add_parser("tailor", help="Tailor a resume to a job description.")
    tailor.add_argument("--resume", required=True, help="Absolute path to the resume file (.md, .pdf, .docx)")
    tailor.add_argument("--job", help="Absolute path to the job description file")
    tailor.add_argument("--job-text", help="Direct job description text")
    tailor.add_argument("--output-dir", help="Optional absolute output directory")

    return parser


def main() -> None:
    try:
        parser = build_parser()
        args = parser.parse_args()

        resume_path = validate_absolute(args.resume, "resume")
        output_dir = validate_absolute(getattr(args, "output_dir", None), "output-dir")
        reference_guide = validate_absolute(getattr(args, "reference_guide", None), "reference-guide")
        if output_dir and output_dir.exists() and not output_dir.is_dir():
            raise ResumeAgentError(f"output-dir exists but is not a directory: {output_dir}")

        assert resume_path is not None
        resume_text = read_text(resume_path)
        reference_map = maybe_read_reference_guide(reference_guide)
        reference_links = select_reference_links(reference_map, "resume_ats")

        job_text = load_job_text(args)
        analysis = deterministic_resume_analysis(resume_text, job_text, resume_path.name)
        ai_mode = args.mode == "ai"

        if args.command == "critique":
            report = run_critique(resume_text, analysis, reference_links, ai_mode)
            out_path = output_path_for(resume_path, "-critique", output_dir)
            write_output(out_path, report)
            print(out_path)
            return

        if args.command in {"ats-check", "tailor"} and not job_text:
            raise ResumeAgentError("Provide either --job or --job-text for this command")

        if args.command == "ats-check":
            assert job_text is not None
            report = run_ats_check(resume_text, analysis, job_text, reference_links, ai_mode)
            out_path = output_path_for(resume_path, "-ats-check", output_dir)
            write_output(out_path, report)
            print(out_path)
            return

        if args.command == "tailor":
            assert job_text is not None
            tailored_resume, report = run_tailor(resume_text, analysis, job_text, reference_links, ai_mode)
            tailored_path = output_path_for(resume_path, "-tailored-resume", output_dir)
            report_path = output_path_for(resume_path, "-tailor-report", output_dir)
            write_output(tailored_path, tailored_resume)
            write_output(report_path, report)
            print(tailored_path)
            print(report_path)
            return

        raise ResumeAgentError(f"Unsupported command: {args.command}")
    except ResumeAgentError as exc:
        fail(str(exc))


if __name__ == "__main__":
    main()
