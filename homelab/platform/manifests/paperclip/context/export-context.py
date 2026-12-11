#!/usr/bin/env python3
"""Export the trainee-visible GitLab content into one read-only folder the Paperclip agents read.

Run by the PM agent (routine "Context refresh", every 2 h on weekdays, and on demand):
    python3 /opt/paperclip-tools/export-context.py
Needs GITLAB_TOKEN and GITLAB_API in the environment (the PM has them). Writes to
/paperclip/shared/context (OUT overrides), atomically, and prints ONE summary line.

SCOPE, enforced in code: only the groups larchwood-stays/apps and larchwood-stays/platform
(open and closed issues, wikis, READMEs; markdown of handbook and the docs of ai-kit) and the
README of larchwood-stays/qa/checks. NOTHING under larchwood-stays/ceo, and no source code.
"""
import json, os, re, shutil, sys, time, urllib.parse, urllib.request

API = os.environ.get("GITLAB_API", "https://gitlab.com/api/v4").rstrip("/")
TOK = os.environ.get("GITLAB_TOKEN", "")
OUT = os.environ.get("OUT", "/paperclip/shared/context")
GROUPS = ["larchwood-stays/apps", "larchwood-stays/platform"]
QA_README = "larchwood-stays/qa/checks"
MAX = 200_000
FORBID = re.compile(r"(^|/)ceo(/|$)")
HERE = os.path.dirname(os.path.abspath(__file__))

if not TOK:
    sys.exit("GITLAB_TOKEN is not set (only the PM agent has it)")

def get(path, raw=False):
    req = urllib.request.Request(API + "/" + path, headers={"PRIVATE-TOKEN": TOK})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            b = r.read()
            return b.decode("utf-8", "replace") if raw else json.loads(b)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise

def paged(path):
    out, page = [], 1
    while True:
        sep = "&" if "?" in path else "?"
        d = get(f"{path}{sep}per_page=100&page={page}")
        if not d:
            break
        out += d
        if len(d) < 100:
            break
        page += 1
    return out

def enc(s):
    return urllib.parse.quote(s, safe="")

def check(path):
    if FORBID.search(path):
        sys.exit("refusing to read " + path)

def write(rel, text):
    p = os.path.join(TMP, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w") as f:
        f.write(text[:MAX])

def issue_md(i):
    ms = (i.get("milestone") or {}).get("title", "")
    return (f"# {i['title']}\n\n- state: {i['state']}\n- labels: {', '.join(i['labels'])}\n"
            f"- milestone: {ms}\n- url: {i['web_url']}\n- updated: {i['updated_at']}\n\n{i.get('description') or ''}\n")

TMP = OUT.rstrip("/") + ".tmp"
shutil.rmtree(TMP, ignore_errors=True)
os.makedirs(TMP)
n_files = n_issues = 0
projects = []
for g in GROUPS:
    check(g)
    projects += [p for p in paged(f"groups/{enc(g)}/projects?include_subgroups=true")
                 if not FORBID.search(p["path_with_namespace"])]

for p in projects:
    path, pid = p["path_with_namespace"], p["id"]
    check(path)
    short = path.replace("larchwood-stays/", "").replace("/", "__")
    ref = p.get("default_branch") or "main"
    readme = get(f"projects/{pid}/repository/files/README.md/raw?ref={enc(ref)}", raw=True)
    if readme:
        write(f"projects/{short}/README.md", readme); n_files += 1
    for pg in (get(f"projects/{pid}/wikis") or []):
        d = get(f"projects/{pid}/wikis/{enc(pg['slug'])}")
        if d:
            write(f"wiki/{short}/{pg['slug'].replace('/', '__')}.md", f"# {d['title']}\n\n{d['content']}\n"); n_files += 1
    issues = paged(f"projects/{pid}/issues?state=all&order_by=created_at&sort=asc")
    rows = []
    for i in issues:
        write(f"issues/{short}/{i['iid']}.md", issue_md(i)); n_issues += 1
        rows.append(f"| {i['iid']} | {i['state']} | {i['title']} | {', '.join(i['labels'])} | {(i.get('milestone') or {}).get('title','')} |")
    if rows:
        write(f"issues/{short}/INDEX.md", "| iid | state | title | labels | milestone |\n|---|---|---|---|---|\n" + "\n".join(rows) + "\n")
    # markdown docs: all of the handbook, only README and docs/ of ai-kit
    if path.endswith("/handbook") or path.endswith("/ai-kit"):
        for t in paged(f"projects/{pid}/repository/tree?recursive=true&ref={enc(ref)}"):
            f = t["path"]
            if t["type"] != "blob" or not f.endswith(".md") or f == "README.md":
                continue
            if path.endswith("/ai-kit") and not f.startswith("docs/"):
                continue
            txt = get(f"projects/{pid}/repository/files/{enc(f)}/raw?ref={enc(ref)}", raw=True)
            if txt:
                write(f"{short}/{f}", txt); n_files += 1

check(QA_README)
q = get(f"projects/{enc(QA_README)}")
if q:
    txt = get(f"projects/{q['id']}/repository/files/README.md/raw?ref={enc(q.get('default_branch') or 'main')}", raw=True)
    if txt:
        write("qa-checks/README.md", txt); n_files += 1

lab = os.path.join(HERE, "lab.md")
if os.path.exists(lab):
    shutil.copy(lab, os.path.join(TMP, "lab.md"))
stamp = time.strftime("%Y-%m-%d %H:%M:%S %Z")
write("README.md", f"""# Shared context for the Larchwood AI teammates

Generated {stamp} by the PM's context-refresh routine. Read-only: do not edit these files.
Everything the trainee can see, nothing from the CEO's area.

- `lab.md`                 the lab in short (URLs, DNS, namespaces, guardrails)
- `issues/<project>/`      INDEX.md and one file per issue (open and closed), backlog included:
                           the slices, their acceptance criteria, labels, milestones
- `projects/<project>/README.md`, `wiki/<project>/`   READMEs and wiki pages of the apps and platform projects
- `platform__handbook/`    the team handbook (how we work, runbooks, postmortem and ADR templates)
- `platform__ai-kit/docs/` the AI-kit docs
- `qa-checks/README.md`    what the acceptance checks are, in general

Live state (her issues, merge requests, pipelines, the cluster) is read from GitLab and the
cluster directly; this folder is a cache for the slow-moving material.
""")
if os.path.isdir(OUT):
    shutil.rmtree(OUT + ".old", ignore_errors=True)
    os.rename(OUT, OUT + ".old")
os.rename(TMP, OUT)
shutil.rmtree(OUT + ".old", ignore_errors=True)
print(f"context refreshed {stamp}: {len(projects)} projects, {n_issues} issues, {n_files} files -> {OUT}")
