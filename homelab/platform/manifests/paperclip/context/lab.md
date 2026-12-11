# The lab, in short (non-secret facts)

Generated into the shared context by the PM's refresh routine; source: the CEO's lab notes.
No credentials are in this file. For logins ask the CEO.

- The lab is a three-node RKE2 Kubernetes cluster (one server, two agents) running as VMs on one
  Windows laptop on the home Wi-Fi. Argo CD (the CEO's) deploys the platform from the public
  GitHub repo; you work in GitLab (group larchwood-stays) and your namespaces are `lw-*`.
- You are cluster-admin. A guardrail admission policy is an accident fence, not a lock:
  it refuses changes to the CEO's namespaces (labelled `owner=ceo`), to priority classes
  `ceo-platform` and `system-*` in `lw-*` namespaces, and to the CEO's cluster objects.
  Your own pods get a priority below the CEO's, so under memory pressure yours are evicted first.
- Priority classes for your workloads: `lw-platform` (platform components) and `lw-ci` (CI runners).
- Names (home Wi-Fi only, plain http; a Mac needs the lab DNS setup for `*.lab.internal`; the same
  tools also answer on `<tool>.192.168.0.23.nip.io`):
  - http://home.lab.internal     start page
  - http://argocd.lab.internal   Argo CD
  - http://grafana.lab.internal  dashboards (start with the homelab-overview dashboard)
  - http://headlamp.lab.internal Kubernetes UI
  - http://paperclip.lab.internal  the AI teammates (this tool)
- Your own apps and tools live under `*.lw.lab.internal` (the lab DNS answers every `*.lab.internal`).
- Pods and nodes resolve `*.lab.internal`; the lab has its own CA for `lab.internal` which the nodes trust.
- The lab sleeps at night (01:00 to 07:30 Europe/Bucharest) and may be stopped on purpose by the CEO:
  "nothing answers" is often just that. Say so before debugging.
- Argo CD, Grafana, Harbor and the others use the shared admin login the CEO gave you; it is never
  written into a repository, an issue or a chat.
- Currently paused with data kept: Plane, Backstage, Jenkins. Removed: Artifactory (Harbor replaces it).
- Changes go through git: edit, review the diff for secrets, commit exact paths, push, let Argo CD sync.
