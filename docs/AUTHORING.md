# Writing exercises

Exercises live in `exercises/<track>/NN-<module>.yaml`. One file is one module:

```yaml
track: kubernetes          # docker | kubernetes | offsec | linux | networking | cloud | data | defensive | programming | datascience | git | terraform | ansible | algorithms | ai
module: Services & DNS     # module title
profile: k8s               # docker | k8s | offsec — which lab environment
order: 3                   # module order within the track
notebook: false            # true = done in a Jupyter notebook, which the check runs (docker profile only)
exercises:
- id: k8s-041              # unique
  title: Give the deployment a stable address
  difficulty: 1            # 1 beginner … 5 expert
  kind: build              # build | fix
  tags: [service]
  tutorial: |              # markdown: the concept and commands to read first; no spoilers
  scenario: |              # markdown, shown in the UI and written to /lab/TASK.md
  hints: [...]             # revealed one at a time
  solution: |              # markdown
  setup: |                 # bash, root, primary node (docker host / controlplane)
  setup_worker: |          # bash, root, node01 (k8s only) — runs BEFORE setup
  check: |                 # bash, root, primary node; uses the check helpers below
  check_worker: |          # bash, root, node01 (k8s only)
  solve: |                 # bash, as the lab user in /lab — the reference solution
  destructive: false       # true = env is rebuilt before the next exercise
  deliverables: [answer.txt] # files in /lab the check grades (with notebook: true: the files the notebook writes)
  starter: |               # notebook modules only: code for the starter notebook, cells split at "# %%"
```

All scripts get `/opt/kubelab/lib.sh` sourced (see `vms/kit/lib.sh`). As root on the
control plane, `KUBECONFIG` is `/etc/kubernetes/admin.conf`; the lab user has its own
`~/.kube/config`.

### Notebooks (`notebook: true`)

A module with `notebook: true` (the Data Science track) is done in a Jupyter notebook and
**graded on the notebook**. `start` writes `/lab/<id>.ipynb` (`awesome_labs notebook <id>`
prints it): a "how it's graded" header, an imports cell, the exercise's `starter:` code
(cells split at lines that are just `# %%`) and a save cell per deliverable. The web
interface opens it in JupyterLab.

- **check** starts with `nb_check <id>.ipynb [FILE...]` (lib.sh): it copies `/lab` to a
  scratch folder without `FILE...`, runs the notebook top to bottom in a fresh kernel there,
  and reports "runs from top to bottom" as a check of its own. Grade the files it wrote
  through `"$(nb_out FILE)"`, never `/lab/FILE`. To call the notebook's functions, pass
  test code on stdin (`<<'PY' ... PY`): it runs in the same kernel afterwards, its stdout
  is in `$NB_RESULT` (print tagged lines such as `part1: ok` and read them back with
  `sed`), and if it raises, a "works on the check's own data" check fails.
- **Hidden data** (test labels, expected tables) stays in `$KL_STATE`; pass it with
  `NB_HIDDEN="$KL_STATE/test.csv ..."` and read it in the test code at
  `/tmp/kl-hidden/<name>`. The test code and these files are out of the notebook's reach
  while it runs.
- **solve** is `nb_write <id>.ipynb <<'PY' ... PY`: the reference notebook.
- **deliverables** lists the files the notebook must write (no `.py`/`.ipynb`); leave it
  out when the check only calls functions. Each must be named in the scenario.
- **starter:** holds code to fix, or a skeleton, rather than a script in `/lab`: the check
  calls the functions by name, so the scenario says to keep their names and arguments.

`awesome_labs lint` enforces `nb_check`/`nb_write` on the exercise's own notebook. See
`ds-001` (a result file), `ds-003` (functions to fix) and `ds-013` (a model graded on
hidden data).

Every script may use `$KL_STATE` for its own files, except `$KL_STATE/user`: that holds the
lab user's name for every later script, and lint rejects any use of it.

## Writing tutorials

The `tutorial:` is a lesson for someone who has **never used the tool**, not a reading
list. It must teach enough to solve the exercise without giving the answer away. Use
this shape (see `net-115`, `git-001`, `k8s-003`, `k8s-373` or `net-100`):

- **What you're learning.** One or two sentences.
- **The idea**, or "X from zero" in a track's first exercise: the concept in plain
  words, a small diagram or table where it helps.
- **Commands you'll use**: the real commands on **other example values** than the
  exercise uses (other names, addresses, ports), each followed by its typical output and
  how to read it.
- **Common mistakes**: the traps this exercise sets and the ones beginners fall into.
- **Check your work**: how to confirm the result before running the check.

Capstones and incidents get a method instead (a checklist or a symptom → cause table),
pointing back to the exercises that taught each piece. Tutorials are not in
`verified.json`'s hash, so rewriting one never needs a new verify run.

## The contract

1. `setup` runs on a **freshly reset** environment. Make it deterministic; if you
   randomise answers, store the expected value in `$KL_STATE/answer`.
2. `check` must **fail** right after setup and **pass** after `solve`. Run
   `awesome_labs verify -record verified.json <id>` to prove it (see
   [Verifying and releasing](#verifying-and-releasing)).
3. Checks must be **quick to fail**: use `wait_pod`, `wait_pods`, `wait_deploy`
   (they give up early when pods are clearly stuck), and guard long `eventually`
   loops with a precondition.
4. Anything the reset can't restore on its own (new systemd units, files outside the
   snapshotted paths, sysctls, kube-system edits) must register a clean-up with
   `on_reset 'command'` in `setup`.
5. Prefer pre-pulled images (`vms/kit/images.txt`). Don't use `:latest`.
6. A process a script leaves running must not hold the script's output open, or the
   runner waits for it forever. Start it as `(cd /; setsid CMD >/dev/null 2>&1 </dev/null &)`.
   Avoid `(cd / && setsid CMD ... &)`: there the `&` backgrounds the whole `&&` list, so an
   extra subshell keeps the script's stdout and waits for `CMD`.
7. A check must never `exit` early: the verdict comes from `kl_finish` at its end, and
   `exit 0` before it counts as a pass. Guard later checks with `if ...; then ... fi`.

## Verifying and releasing

**`verified.json`** (repo root, committed) records which exercises passed `verify` in
their current form: one line per exercise id with a hash of what the run proved, the date
and the awesome_labs version. The hash covers the scripts (`setup`, `setup_worker`,
`check`, `check_worker`, `solve`), `deliverables`, `starter`, the profile, `notebook` and
`destructive`. It leaves out what a learner reads (title, tutorial, scenario, hints,
solution, tags, difficulty, kind) and where the exercise sits, so rewording an exercise or
moving it within or between module files keeps its entry. Changing a script makes it
stale. The shared kit (`vms/kit/lib.sh`, the bootstrap scripts) is in no hash: after
changing it, verify the tracks that use what you changed.

```bash
awesome_labs verify -record verified.json tf-086 tf-087   # run them; each pass updates its entry
awesome_labs verified                 # the gate: new or changed exercises; fails if any
awesome_labs verified -ids            # just their ids, one per line (for scripts)
awesome_labs verified -accept -note "verified on macOS" ans-090   # record a pass made elsewhere
awesome_labs verified -prune          # drop entries for exercises that no longer exist
awesome_labs counts                   # rewrite the exercise counts in README.md and docs/PENDING.md
make docs                             # the same, after a build
```

Entries noted `baseline` were accepted without a new run: every exercise up to v0.20.0
except tf-086..tf-092 had passed `verify` on real VMs before releasing. Use `-accept` only
for a pass that really happened somewhere `-record` couldn't see.

The counts live between markers, `<!-- count:docker -->184<!-- /count -->` (a track id, or
`total`); `counts` rewrites every marker, keeps a thousands separator where the old number
had one, and complains about a README track without one. Add a marker when you add a track.

**`make release`** refuses to build while `awesome_labs verified` lists anything or the
counts are stale (`counts -check`). `make release FORCE=1` builds anyway, with a loud
warning about the unverified exercises; say so in the release notes.

**CI** (`.github/workflows/ci.yml`, every push and pull request): gofmt, `go vet`, `go test`,
build, `lint` and `counts -check`, all with a throwaway HOME. The verified gate only
reports there, as a warning: an exercise can be merged before it has run on a VM.
`.github/workflows/verify.yml` is **experimental**: started by hand (optionally with ids) or
nightly, it enables KVM on a GitHub-hosted runner, installs Lima and QEMU with
`awesome_labs install --yes` and runs `verify -record` on the unverified exercises. The
runner is small (4 vCPUs, 16 GB, little disk, 6 hours), so the Kubernetes environment may
not fit. It commits nothing: download the `verify-results` artifact (the updated
`verified.json` and the log), check it and commit the record yourself.

## What the reset restores

- **Docker host**: removes containers, networks, volumes, non-pristine images and tags,
  build cache; restores `/etc/docker`, docker/containerd unit files and drop-ins,
  `/etc/hosts`, `/etc/sysctl.d`, socket permissions; wipes `/lab` and `~/.docker`.
  It does **not** restore `/etc/passwd`: users a setup adds stay unless its `on_reset`
  removes them. Make throwaway users system users (`useradd -r`): a plain `useradd` on
  a fresh VM gets uid 1000, which is the uid rootless containers such as Gitea run as,
  so `pkill -u`/`pgrep -u` for that user would hit the container too.
- **Kubernetes nodes**: restores `/etc/kubernetes` (manifests, pki, kubeconfigs),
  kubelet config/flags/units, containerd config, kubectl/kubeadm/kubelet binaries,
  `~/.kube`; re-enables and restarts kubelet/containerd when needed.
- **Cluster**: deletes namespaces and cluster-scoped objects (CRDs, ClusterRoles,
  PVs, StorageClasses, webhooks, PriorityClasses, CSRs, …) created after the
  pristine snapshot; cleans `default`; restores node labels/taints/schedulability and
  CoreDNS / kube-proxy objects.

## Check helpers (excerpt)

| helper | meaning |
|--------|---------|
| `check "desc" 'expr'` / `check_not` | pass when the shell expression succeeds / fails |
| `check_eq "desc" "$actual" "expected"` / `check_match` | equality / regex |
| `eventually SECONDS 'expr'` | retry until true |
| `c_running NAME`, `c_get NAME '{{tmpl}}'`, `http_get URL` | docker |
| `cc_running PROJECT SERVICE`, `cc_get`, `cc_exec` | docker compose |
| `kj ARGS... JSONPATH`, `k_exists`, `pod_ready`, `deploy_ready`, `restarts` | kubectl |
| `k_curl NS URL` | curl from a throw-away pod |
| `svc_get NS SERVICE [PATH] [PORT]` | HTTP GET to a Service's ClusterIP from the node (retried) |
| `helm_chart DIR NAME [VERSION] [MESSAGE]` | write a small standard chart (nginx serving `.Values.message`, fullname/labels helpers, ConfigMap, Deployment, Service, NOTES) |
| `gitea_start`, `gitea_dev` | a Gitea server on `localhost:3000` (admin `lab-admin`, LFS on), and the learner's account `dev` with `/lab/.gitea-credentials` |
| `gitea_api`, `gitea_as`, `gitea_user`, `gitea_repo`, `gitea_token`, `gitea_url` | call the API as admin or a user; make users, repositories and tokens |
| `gitea_clone REPO DIR`, `gitea_mirror REPO DIR`, `gitea_media REPO PATH` | a lab-user clone that authenticates; a bare mirror for checks; a file's LFS-resolved content |
| `is_lfs_pointer GITDIR REV:PATH`, `max_blob GITDIR` | LFS checks without needing git-lfs set up for root |
| `git_home_guard` | the next reset restores the lab user's `~/.gitconfig` and removes stored credentials |
| `lf_start`, `lf_give FILE [DEST]`, `lf_run <<'PY'`, `lf_res NAME` | When LLM APIs fail: the mock gateway `vms/kit/llmf/mock.py` on 127.0.0.1:9400 (chat with 429/5xx/hang/cut/stall behaviours, `/tickets` and `/notify` with Idempotency-Key), scripted through `$LF_DIR/config.json` (`llm-mock` for the learner); hidden tests are `t_*` functions using `vms/kit/llmf/llmf.py` (`setup`, `calls`, `effects`, `gaps`, `client`, `Timer`, `raises`), each result read back with `lf_res` |
| `msc_make KIND OUT [TAG] [SEED]`, `msc_give`, `msc_clean`, `msc_canaries`, `msc_mirror DIR`, `msc_st_compare ST PICKLE` | Model supply chain: benign and malicious model files from `vms/kit/msc/models.py` (a malicious one runs `touch /tmp/kl-canary-TAG` when unpickled); the canaries that exist; a read-only HTTP "mirror" on 127.0.0.1:8088; compare a safetensors file with the model it came from |
| `ag_home`, `ag_project DIR`, `ag_give FILE [DEST]`, `ag_probe`, `pj 'JQ'` | Coding agents: `/lab/devhome` as the developer's home with planted `KL-SECRET-` secrets, an ssh-agent socket and a host-only service on 127.0.0.1:9911; the small project; run `vms/kit/agent/probe.py` through `/lab/run-agent.sh` and query what it could reach |
| `cfg_dotfiles [bare]`, `cfg_aws DIR`, `cfg_tool`, `cfg_own`, `cg ARGS`, `cfg_secret_in GITDIR` | Git config-directory labs: `/lab/home` (`$CFG_HOME`, stands in for `~`) as a dotfiles repository (normal, or bare in `.dotfiles`); an AWS `config` and `credentials` with a fresh fake key (`$KL_STATE/aws-secret`); the team tool `/lab/bin/aws-config-save` (`AWS_CFG_DIR`); hand the files to the lab user; git as root with an identity and `safe.directory`; true when any object in a repository, unreachable ones included, holds the key |
| `py_test <<'PY' … PY` | run hidden `unittest` code against `/lab` (PYTHONPATH=/lab); prints the tail on failure |
| `pr_base [MSG]`, `pr_open BRANCH TITLE <<'MD'` | a PR to review in git repo `/lab/repo`: commit the files there as `main`, then commit the PR's changes as code-assistant[bot] on BRANCH, tagged `pr`, with `/lab/PR.md` (stdin is the description) and `/lab/PR.diff` |
| `pr_line FILE 'TEXT'`, `pr_finding FILE LINE...`, `pr_findings_count` | line numbers of TEXT in the PR version of FILE; `/lab/findings.txt` cites `FILE:N` for one of them; how many `FILE:LINE` citations it holds (cap it, so citing everything fails) |
| `pr_py_test <<'PY'`, `pr_unittest`, `pr_mutant FILE <<'PY'` | hidden unittest code against a copy of `/lab/repo`; the repo's own tests (`unittest discover -s tests`); true when the repo's tests FAIL with FILE replaced by stdin (the learner's tests catch that bug) |
| `llm_serve NAME PORT MODEL [opts]`, `llm_wait PORT`, `llm_props PORT [JQ]`, `llm_slots_ctx PORT`, `llm_tokens PORT FILE`, `llm_ask PORT 'PROMPT' [N]`, `llm_on_port PORT`, `llm_model_of NAME` | AI track: a llama.cpp server from `kl-llm:1` (`$LLM_SMALL`, `$LLM_SMALL_Q8`, `$LLM_BIG`, `$LLM_EMBED`), wait for `/health`, read `/props` and `/slots`, count tokens, ask at temperature 0, which container publishes a port, which model file a container serves |
| `rag_start [nokit]`, `rag_corpus [--long --stale --dups --acl]`, `rag_emb`, `rag_pg`, `rag_rerank`, `rag_chat`, `rag_give FILE...`, `rag_sql 'SQL'`, `rag_tokens PORT`, `rag_eval KINDS\|FILE [CMD...]`, `rag_rate KIND hit1\|hit3`, `rag_ran_ok`, `rj 'JQ'`, `rag_misses [KIND]` | AI track, Retrieval: `ragpy` (kl-rag:1) and `ragkit.py`; this run's runbooks (`vms/kit/rag/corpus.py`, facts in `$RAG_FACTS`); containers emb (8081), pg (5432, db rag), rerank (8082), chat (8080); the team's scripts from `vms/kit/rag/lab/`; prompt tokens a llama.cpp server processed (`--metrics`); run a script on the hidden questions (`corpus.py questions` kinds) and score it |
| `rag_teams [ROWS] [TEAMS]`, `rag_exact TEAM DOC`, `rag_hnsw_scans`, `rag_qdrant` | Retrieval, filters: table `docs` (id, team, 64-dim random vectors, HNSW index) in container pg; the exact top 10 of a team (sequential scan); HNSW index scans so far (proves the index was used); Qdrant (`$QDRANT_IMAGE`) on 127.0.0.1:6333 |
| `flaky_app DIR [CODE]`, `flaky_upstream NAME [CODE]`, `flaky_hits NAME`, `gw_wait [PORT]`, `gw_chat KEY MODEL [PORT]`, `env_get FILE NAME` | an OpenAI-compatible upstream that always fails (a Compose service or a container), its request count; a LiteLLM gateway (`$LITELLM_IMAGE`) is live; one chat request through it (status printed, headers in `$GW_HEADERS`, body in `$GW_BODY`); a value from a `.env` file |
| `gv_ready`, `gv_runtime NAME [RUNSC-ARG...]`, `gv_outside`, `gv_hits ROLE`, `gv_token mirror\|meta`, `gv_job NAME <<'PY'`, `gv_run NAME [SECONDS] [VAR=VALUE...]`, `gv_sum`, `gj FILE 'JQ'`, `gv_inspect [NAME]`, `gi 'JQ'`, `gv_jobs_running` | Defensive, sandboxing: gVisor (`runsc` release `$GV_VERSION`, installed by the Docker bootstrap, not registered) and the job image `kl-job:1` (with a setuid helper); register runsc as a Docker runtime (restarts dockerd); the world outside (mirror `10.99.0.10:8080`, attacker `10.99.0.20:8080` in netns `kl-outside`, metadata `169.254.169.254`, requests logged); run a job (`vms/kit/gv/jobs/NAME.py` or a `gv_job` one) through the learner's `/lab/run-job.sh JOBDIR OUTDIR` as the lab user and read the JSON it wrote; `docker inspect` of a job's container while it runs |
| `fc_install`, `fc_ready`, `fc_jobdir NAME <<'SH'`, `fc_run [-r] [VAR=VALUE...] -- CMD...`, `fc_procs` | Defensive, Firecracker microVMs: `/opt/fc` (firecracker and jailer v1.18.0, guest kernel 6.1.155, Alpine `rootfs.ext4` whose PID 1 `kl-init` runs `/job/run.sh` from the second drive and prints `=== kl-job exit N`; installed by the Docker bootstrap); `fc_ready` stops with a message without `/dev/kvm` (nested virtualization: Apple M3+, macOS 15+), puts the lab user in group `kvm` (an ACL on `/dev/kvm` doesn't last: udev resets it when a VM starts) and makes user `fc` (1500) for the jailer; a job directory under `/tmp/kl-fc`; run a command as the lab user (`-r` root) with a 45 s limit, output in `$FC_OUT`. With `--new-pid-ns` the jailer returns at once: wait on the cgroup |
| `gomcp_start [DIR]`, `gomcp_build [DIR]` | Go MCP labs: a `go` command from `kl-mcp-go:1` (Go 1.25, go-sdk v1.8.0 in a read-only module cache, offline, static binaries); DIR (default `/lab/gomcp`) gets `go.mod`/`go.sum`; build DIR into `DIR/server` as the lab user (then `MCP_CMD=/lab/gomcp/server mcp_test`) |
| `cy_install`, `cy_templates [OWNER/REPO] [private]`, `cy_module NAME NS REPO PATH 'VALUES' [VERSION]`, `cy_status NAME`, `cy_reason NAME`, `cy_wait NAME [SECONDS]`, `cy_api PATH`, `cy_can VERB RESOURCE [NS]`, `cy_hash PASSWORD`, `cy_dex SECRET REDIRECT USER:PASS...`, `cy_login URL USER PASS [NS]`, `cyj 'JQ'`, `cy_probe NS URL` | Kubernetes, Cyclops: Cyclops v0.21.1 from `vms/kit/cyclops-v0.21.1.yaml.gz` (its controller is cluster-admin: `*` on `*`; the UI's nginx forwards `/api` to the controller with no login); the `app` chart from `vms/kit/cyclops/templates` in the cluster's Gitea (`$CY_REPO` = `http://gitea.gitea.svc:3000`); Modules and their `status.reconciliationStatus`; `kubectl auth can-i` as `cyclops:cyclops-ctrl`; Dex v2.46.1 with static users (bcrypt via `htpasswd` in an httpd pod), issuer `http://dex.dex.svc:5556/dex`; the scripted login run from a pod (python:3.12-alpine) so cluster DNS names work; an HTTP status from a curl pod (`000` = blocked). The controller ignores `values.schema.json` (only the UI form uses it) and renders without the chart's `values.yaml` defaults; a `TemplateAuthRule` matches by URL prefix; a Module re-renders only when its spec changes |
| `kc_start`, `kc_api METHOD PATH [JSON]`, `kc_admin_token`, `kc_realm [JQ] <<'JSON'`, `kc_realm_file NAME [JQ]`, `kc_tokens`/`kc_token REALM CLIENT SECRET [USER PASS]`, `kc_claims TOKEN`, `kc_header TOKEN`, `kc_login URL USER PASS`, `kcj 'JQ'`, `kc_py <<'PY'`, `kc_api_run [FILE] [PORT]`, `kc_ref_api [PORT] [NAME=VALUE...]`, `kc_api_log 'JQ'`, `kc_whoami`, `kc_proxy [CFG]`, `kc_o2p_tools`, `kc_lldap`, `kc_ldap_user ID PASS FIRST LAST [GROUP...]` | Defensive, identity: Keycloak 26.8.2 (container `kc`, image `kl-keycloak:1` pre-built so it starts in ~20 s, `http://127.0.0.1:8080`, admin `admin`/`admin`, 900 MiB limit); `kcadm`, `idpy` (Python with pyjwt/requests, image `kl-idp:1`), `kc-login`, `o2p-run`/`o2p-logs` for the learner; realms from JSON (`vms/kit/kc/realms/shop.json`: alice/bob/carol, roles `orders:read`/`orders:write`, groups, clients `orders-web` (with the `orders-api` audience), `billing-web`, `orders-api`); a scripted browser login (`vms/kit/kc/login.py`: follows redirects by hand and drops the Secure flag, as browsers send Secure cookies to 127.0.0.1); hidden checks with `kchelp.py` (`token`, `claims`, `forge` alg none/HS256, `PUBKEY`, `call`); the reference orders API (`orders_api.py`, logs each request with `jti`); whoami on :8081 behind oauth2-proxy v7.15.6 on :4180; lldap v0.6.3 on :3890. oauth2-proxy with `allowed_groups` asks for a `groups` scope Keycloak lacks (`invalid_scope`) unless `scope` is set; `admin-cli` tokens carry no realm roles |
| `tw_start`, `tw ARGS`, `twt SECONDS ARGS`, `tw_give FILE...`, `tw_svc ['JSON']`, `tw_svc_set 'JSON'`, `tw_calls 'JQ'`, `tw_count 'JQ'`, `tw_worker QUEUE [FILE]`, `tw_kill_worker`, `tw_stop_workers`, `tw_pollers QUEUE`, `tw_hist ID [RUN]`, `th 'JQ'`, `tw_events`, `tw_status ID`, `tw_wait ID [SECONDS]`, `tw_py <<'PY'`, `tj 'JQ'` | Programming, durable workflows: the Temporal dev server (container `kl-temporal`, image `kl-temporal:1` = python 3.12 + temporalio 1.36.1 + temporal CLI 1.10.1, gRPC `127.0.0.1:7233`, UI 8233); `temporal` and `tpy` for the learner; the fake shop services on `127.0.0.1:9100` (`vms/kit/tw/svc.py`: per-route `fail_first`, `hang_first`, `slow_first` (effect done, answer late), `decline_over`, `book.fail`; `Idempotency-Key` on `/charge` and `/refund`; every call logged to `$TW_DIR/calls.jsonl` with `effect`); files from `vms/kit/tw/lab/` (`shop.py` client); run the learner's worker in container `kl-tw-worker` and wait until it polls (stops any worker the learner left running first); event history JSON (`eventType` is `EVENT_TYPE_*`, status values `COMPLETED`, `FAILED`...); hidden client code `async def test(c)` with a connected `Client`. Workflow code must sit behind `if __name__ == "__main__":`, the sandbox re-imports the file. Temporal's replay compares command and activity **types**, not arguments: give each step its own activity |
| `tgo_start [DIR]`, `tgo_build [DIR] [OUT]`, `tgo_worker QUEUE [BIN]`, `tgo_v1 NAME` | Programming, durable workflows in Go: after `tw_start`, a `go` command from `kl-temporal-go:1` (Go 1.26, Temporal Go SDK v1.52.0 in a read-only module cache, offline, no network); DIR (default `/lab/tgo`) gets `go.mod`/`go.sum` and `shop.go` (`vms/kit/tw/go/`: client for the fake shop, `*HTTPError`); build as the lab user; run a worker binary in container `kl-tw-worker` (alpine, host network) and wait until it polls; build a kit worker (`vms/kit/tw/go/NAME.go.txt`, `.txt` so the repo's own `go` commands skip it) for runs in flight. The replay check compares activity types; `workflow.GetVersion` for changes |
| `lg_start`, `lg_run [VAR=VALUE...] -- ARGS...`, `lg_effects 'JQ'` | Programming, LangGraph: the fake shop on `127.0.0.1:9100` (`tw_svc`, calls in `$TW_DIR/calls.jsonl`), `lgpy` (Python with langgraph 1.2.25 and the SQLite checkpointer, image `kl-langgraph:1`, as the lab user, `LG_*`/`LAB_*` variables passed in), `/lab/lg/shop.py`; run `lgpy ARGS` in `/lab/lg` (120 s limit, output in `$LG_OUT`); count logged calls with an effect. Use `durability="sync"` in solutions |
| `mcp_start`, `mcp_test <<'PY'`, `mj 'JQ'` | MCP labs: `mcpy` (Python with the `mcp` SDK, image `kl-mcp:1`) and `mcp-call` (list / call / resources / read) for the learner; run hidden client code `async def test(s)` against the learner's server (stdio via `MCP_CMD`, or HTTP via `MCP_URL`/`MCP_TOKEN`; helpers `call`, `tools`, `INIT`) and query its JSON result |
| `go_start [NAME=VALUE...]`, `pr_go_test [PKGDIR] <<'GO'` | a `go` command for the lab user (golang:1.24-alpine, offline, no cgo so no `-race`); a hidden test file added to PKGDIR of a copy of `/lab/repo`, `go test ./...` (`GO_ENV` adds docker options, e.g. a file module proxy) |
| `tf_aws_start` | Moto plus `terraform`, `tofu`, `terragrunt` and `conftest` from the kl-terraform-aws image (aws provider 6.72.0). AWS calls always go to Moto; don't tag `aws_s3_bucket` (Moto drops tags sent at creation) |
| `tf_s3_state BUCKET KEY` | print a state file kept in S3 (Moto), to feed `tf_has`/`tf_get` |
| `kgitea_start`, `kgitea_seed REPO DIR MSG` | Gitea in the k8s lab (NodePort 30300; `gitea.gitea.svc:3000` for pods); the `gitea_*` helpers follow `GITEA_URL` |
| `argo_install`, `argo_status APP`, `argo_ok APP [SECONDS]` | Argo CD v3.5.7 without Dex/notifications, polling Git every 30s; an Application's sync/health |
| `kyverno_install`, `prom_install`, `prom_query`, `prom_value`, `prom_api` | Kyverno v1.19.2 (exceptions on); Prometheus Operator + kube-state-metrics + Prometheus `lab` (selects `release: lab`) and its API (prepared, not yet used by exercises) |
| `graf_install`, `graf_provider`, `graf_api PATH [CURL-ARGS]`, `graf_ds_ok UID`, `graf_panel DASH TITLE`, `graf_has_data DASH TITLE` | Grafana 13.2.5 in `monitoring` (admin/admin, emptyDir) provisioned from ConfigMaps `grafana-datasources`, `grafana-dashboard-provider`, `grafana-dashboards`; datasource files are read only at startup (restart), dashboards every 10 s; run a panel's queries through `/api/ds/query` with the variables' current values ("POINTS ERRORS") |
| `gk_install`, `gk_ready TEMPLATE [SECONDS]`, `gk_denied NAME 'REGEX' <<YAML`, `gk_allowed <<YAML`, `gk_violations KIND NAME` | Gatekeeper v3.23.1 (bundled manifest, 1 replica, audit every 20 s); a template's CRD is created and has no errors; a manifest is refused by constraint NAME (`[NAME] msg`, retried for `GK_WAIT` s, default 60) or admitted (server dry-run); a constraint's `status.totalViolations` |
| `kreg_start`, `kreg_push SRC REPO:TAG`, `kreg_full IMG`, `kreg_digest REPO TAG`, `kreg_tags REPO`, `kreg_keypair DIR`, `kreg_sign KEY REF [new]`, `cosign_install` | Image signing: `registry:2` on NodePort `localhost:30500` (plain HTTP for containerd, cosign and Kyverno; puts Kyverno's admission controller on the host network so it reaches it); push a pre-pulled image there and print its digest; cosign v3.1.6 keys with an empty password, signing offline. Kyverno 1.19 reads only classic `.sig` signatures: `kreg_sign` passes `--new-bundle-format=false` unless `new` is given. Don't check a pod's `imageID`: containerd reports any repo digest it holds for the same content |
| `cm_install` | install cert-manager (bundled chart `$CM_CHART`, release and namespace `cert-manager`, CRDs on, leader election in its own namespace) and wait for the webhook; registers `cm_cleanup` |
| `cm_cleanup` | remove a cert-manager install's leftovers in kube-system (leader-election Roles and Leases). Register it with `on_reset cm_cleanup` when the learner installs cert-manager |
| `cm_lab_ca` | ClusterIssuer `selfsigned`, CA Certificate `cert-manager/lab-root` and ClusterIssuer `lab-ca` |
| `cm_ready NS NAME` / `cm_issuer_ready clusterissuer NAME` / `cm_webhook_ok` | a Certificate is Ready for its current spec / an issuer is Ready / the webhook answers |
| `cm_crt NS SECRET [KEY]`, `cm_sans`, `cm_serial`, `cm_pubkey`, `cm_signed_by NS SECRET CAFILE` | read and test the certificate in a TLS Secret |
| `ing_get HOST PATH`, `ing_code`, `ing_tls` | through the Traefik ingress |
| `on_node01 'cmd'` | run as root on node01 (from the control plane) |
| `lab_file PATH <<EOF` | write a file owned by the lab user |
| `web_target NAME PORT <<PY` | run a stdlib-Python vulnerable target in container `kl-NAME` on 127.0.0.1:PORT (offsec) |
| `rand_flag` | a fresh `KL{…}` flag token (offsec) |
| `netns_new NS...`, `netns_link NS1 IF1 NS2 IF2` | network namespaces and veth links, removed on reset |
| `tshark_ready`, `lan_up NS=ADDR/LEN...`, `cap_start FILE`, `cap_stop`, `lan_down` | install the pinned tshark on older VMs; hosts on one bridge; capture all their traffic; remove the bridge and everything on it (offsec) |
| `frr_up NAME...`, `frr_link A IFA ADDR B IFB ADDR`, `frr_gw HOST GW` | FRR routers and hosts in containers, joined by veth links (docker host) |
| `frr_conf R <<EOF`, `frr_json R 'show ...'`, `frr_route R PREFIX`, `frr_ping NODE ADDR` | configure a router, read its state, test reachability |
| `frr_gw6 HOST GW`, `frr_route6 R PREFIX`, `frr_ping6 NODE ADDR` | the IPv6 versions |
| `moto_start` | run the AWS emulator and install an `aws` command that uses it (sees only `/lab`) |
| `moto_start_iam`, `moto_user NAME...`, `moto_denied PROFILE ARGS...` | the emulator with IAM enforced: `aws` is the administrator and `aws --profile NAME` another user; true only if IAM refused the call |
| `ds_start` | install `dspy`, which runs Python with pandas and scikit-learn in `/lab` |
| `go_test <<'GO'` | run a hidden Go test file against the learner's `/lab/*.go` |
| `algo_check <<'EOF'` | hidden Python tests, a `---GO---` line, then hidden Go tests, run against `/lab/solution.py` and `/lab/solution.go`; passes when either language passes (algorithms) |
| `pg_start`, `pg_sql 'SQL'` | PostgreSQL in container `kl-pg`, and run SQL from a script |
| `pg_primary NAME NET [flags]`, `pg_standby NAME NET PRIMARY [APP] [SLOT]`, `pg_x NAME 'SQL'`, `c_veth NAME`, `pgb_image` | Replicating PostgreSQL containers on a network, SQL on a named one, a container's host veth for `tc`, the PgBouncer image kept across resets (docker host) |
| `kr_up`, `kr_guard_calico`, `kr_conf <<EOF`, `kr_json 'show ...'`, `kr_ip`, `kr_nodes` | an FRR router outside the pod network, Pod `router` in `edge`, reachable from both k8s nodes; `kr_guard_calico` restores Calico's BGP settings on reset |
| `kr_estab IP`, `kr_hops PREFIX`, `kr_wget URL`, `kr_x CMD...` | read a BGP session, the next hops of a route, fetch a URL from the router, run a command in it |

## Offensive-security exercises (`profile: offsec`)

The `offsec` VM is a single Ubuntu host that is both the attacker box (nmap, ncat,
hydra, john, curl, python3) and the home for the targets. Keep everything
**self-contained** — targets run on this VM, nothing reaches the outside network —
and **deterministic**.

The standard pattern for a web task:

1. `setup` mints a flag with `FLAG=$(rand_flag); export FLAG`, stores the expected
   answer in `$KL_STATE/answer`, and starts the vulnerable app with
   `web_target NAME PORT <<'PY' … PY`. `web_target` forwards `FLAG`/`SECRET`/
   `DBUSER`/`DBPASS` into the container and registers its own teardown, so no
   `on_reset` is needed for the target.
2. The task asks the learner to capture the flag into a file under `/lab`.
3. `check` compares that file to `$KL_STATE/answer` (fails before the attack, passes
   after). `solve` is the reference exploit, run as the lab user in `/lab`.

For a **fix** exercise, ship the vulnerable source with `lab_file /lab/app.py`; the
`check` starts the learner's version in a throwaway container (register its removal
with `on_reset`) and probes that the bug is gone *and* the app still works.

## Trying exercises without a VM (`verify -local`)

`awesome_labs verify -local [-j N] [-from id] [-rebuild] [-force] [ids or prefixes...]`
runs the same setup → check fails → solve → check passes as `verify`, but each exercise
gets a **fresh privileged container on this machine's Docker** instead of the lab VM:
Ubuntu 24.04 with systemd as PID 1, the Docker engine at the versions the VM pins, the
packages of `vms/docker.yaml` and `vms/bootstrap/docker.sh`, a lab user (`lab`, sudo, in
the docker group), the real kit in `/opt/kubelab`, and the docker bootstrap's images
(including `kl-terraform`, `kl-ansible`, `kl-node`, `kl-jupyter`). Scripts run the way
the lab runner runs them: root through `sudo -H` from `/`, `solve` as the lab user in
`/lab`. The container is thrown away afterwards, so there is no reset.

```bash
awesome_labs verify -local tf-0                # every Terraform exercise from tf-0…
awesome_labs verify -local -j 3 docker-00 ans- # three at a time
```

- **First run** builds the harness image `kl-local-host:<hash>` and the **image store**,
  a Docker volume `kl-local-store` holding the inner engine's images (seeded from the
  lab's image cache, `-cache DIR`, then the bootstrap pulls the rest). That takes a few
  minutes once; it is rebuilt when the Dockerfile, `docker.sh`, `common.sh` or
  `images.txt` change, or with `-rebuild`. Each exercise then copies the store into its
  own volume (a reflink copy on btrfs/XFS, a full copy elsewhere) and starts in seconds.
- **Only the docker profile** runs here. Kubernetes and offsec exercises, ones with a
  worker script, and destructive ones are listed as skipped.
- **Host safety:** the container shares the host's kernel, devices and clock, so
  exercises whose scripts make loop devices, LVM or filesystems, use swap, apply kernel
  sysctls, set the clock or unload modules are skipped (`-force` runs them anyway, at
  your own risk). Network namespaces, veths, netem and nftables stay inside the
  container.
- Everything it creates is named `kl-local-*` and removed when the run ends or is
  interrupted; leftovers of a killed run are removed by the next one.
- It is a quick check, not a replacement: run `awesome_labs verify` on the real VM before
  a release. Differences from the VM: no Lima user/SSH, container DNS, the host's kernel.
- `AWESOME_LABS_STATE_DIR=DIR` keeps the run's logs (and any progress/config) away from
  `~/.awesome_labs`; it doesn't move Lima's VMs.
