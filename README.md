# Local MLOps Platform: Infra and CI/CD Guide

This guide describes how the local platform is built and how `runner.sh` (infrastructure) and `code-quality-check/ci-cd.sh` (CI/CD) work together. Nothing here depends on a hosted CI product. Everything runs on the VM with Docker, Terraform, kubectl, Helm and git.

## 1. What the platform is

| Part | What it is |
|---|---|
| Local registry | `registry:2` container `local-registry`, exposed on `localhost:9001`, htpasswd auth, data in the `registry-data` volume |
| Kubernetes | kind cluster `dev-kind`, created by Terraform (`infra/`) |
| Gateway | Envoy Gateway (Gateway API), HTTPS only, host port `8443` -> node port `30443` -> Envoy `10443` |
| Services | `gateway`, `catalog`, `assistant`, `llm` (ollama), deployed with one Helm chart (`deployments/mlops-app`) |
| CI/CD | `code-quality-check/ci-cd.sh` with two modes: `check` and `release` |
| Triggers | git hooks in `.githooks/` |

## 2. Project layout

```
mlops/
├── runner.sh                    # infrastructure: infra | deploy | destroy
├── code-quality-check/
│   └── ci-cd.sh                    # CI/CD: check | release
├── .githooks/
│   ├── pre-commit               # runs: ci-cd.sh check
│   ├── post-commit              # on main: ci-cd.sh release
│   └── post-merge               # on main: ci-cd.sh release
├── infra/                       # Terraform (kind cluster, registry wiring)
├── deployments/
│   ├── mlops-app/               # Helm chart
│   │   └── valuesDir/           # <service>.yaml per service
│   └── api-eg/eg.yaml           # EnvoyProxy, GatewayClass, Gateway, HTTPRoute
├── Dockerfile/                  # <service>-dockerfile
├── .auth/                       # htpasswd + password (never commit)
├── .trivyignore                 # accepted CVEs, each with a reason and expiry
└── artifacts/                   # CI logs and SBOMs (never commit)
```

`deployments/` is at the project root, not inside `infra/`.

## 3. How the pieces fit

```
 code change
     |
     v
 git commit ──pre-commit──> ci-cd.sh check ──fail──> commit cancelled
     |                           |pass
     v                           v
 commit created
     |
     |  branch is main?
     |--- no  ──> done (only check ran)
     |
     v yes
 post-commit / post-merge ──> ci-cd.sh release
                                 |
                                 v
                  guard -> check -> push images -> helm deploy
                                 |
                                 v
                        kind cluster (dev-kind)
                        pulls images from local-registry
```

## 4. runner.sh: infrastructure

`runner.sh` builds and removes the environment. CI (`ci-cd.sh release`) deploys applications into it but does not create it.

| Mode | What it does |
|---|---|
| `infra` | Starts or reuses the local registry, connects it to the `kind` network, runs Terraform to create the kind cluster, wires containerd to the registry (`hosts.toml`), installs Envoy Gateway with Helm, creates the TLS secret `api-gateway-tls` if missing, applies `deployments/api-eg/eg.yaml` |
| `destroy` | Runs `terraform destroy` and removes the environment |
| `check` | Run the CI and build and test|
| `release` | Run CI and CD and deploy |

Important rules the script follows:

- Use a `case` on the mode (a numeric `-eq` against a string made `destroy` unreachable).
- The registry must be on the **`kind` Docker network**, otherwise nodes cannot reach `local-registry:5000`.
- The TLS secret must exist **before** the Gateway is applied, and must be recreated after every cluster rebuild.
- The kind host port mapping is fixed at cluster creation. HTTPS needs `container_port = 30443`, `host_port = 8443`.
- Terraform `null_resource` uses a `timestamp()` trigger so the registry wiring reruns on every apply.
- Never run `docker volume prune` blindly. It can delete `registry-data` when the registry is stopped.

Typical use:

```bash
./runner.sh infra      # first time, or after a rebuild
./runner.sh destroy    # tear everything down
```

## 5. ci-cd.sh: CI/CD

One bash script, `set -Eeuo pipefail`. Any failing step stops the run with a clear message.

### 5.1 `check` (run on every change)

| Step | Tool | Fails when |
|---|---|---|
| Shell lint | shellcheck | shell scripts have warnings |
| Dockerfile lint | hadolint | findings at or above `HADOLINT_THRESHOLD` (default `error`) |
| Terraform | `terraform fmt -check`, `terraform validate` | bad format or invalid config |
| Helm | `helm lint`, `helm template` | chart or values are invalid |
| Unit tests | `UNIT_TEST_CMD` (for example pytest) | tests fail (or none exist and `REQUIRE_TESTS=1`) |
| Build images | `docker build` | build fails (for example no disk space) |
| Vulnerability scan | trivy | any HIGH or CRITICAL finding that has a fix and is not in `.trivyignore` |
| SBOM | trivy (CycloneDX) | never gates, writes `artifacts/sbom/<service>-<tag>.cdx.json` |

Image tag: `git describe --tags --always --dirty`. A `-dirty` suffix means there are uncommitted changes.

### 5.2 `release` (main branch or a tag only)

1. **Guard**: current branch is `main` (or HEAD is exactly a tag), the working tree is clean, `.auth/password` is readable.
2. **Run `check`**: a failure stops everything. Nothing is pushed or deployed.
3. **Login and push**: `docker login --password-stdin` using the password file, then push all service images to `localhost:9001`.
4. **Deploy**: read the kube context from the Terraform output, ensure the namespace and the `lcr-cred` pull secret exist, then `helm upgrade --install --wait` for each service with automatic rollback on failure.

### 5.3 Configuration

Every setting can be overridden through an environment variable.

| Variable | Default | Meaning |
|---|---|---|
| `REGISTRY` | `localhost:9001` | registry to push to |
| `REG_USER` | `lcr-admin` | registry user |
| `PASS_FILE` | `.auth/password` | password file (never printed) |
| `SERVICES` | `gateway catalog assistant llm` | services to build and deploy |
| `SCAN_SERVICES` | same as `SERVICES` | services to scan |
| `CHART_DIR` | `deployments/mlops-app` | Helm chart |
| `TF_DIR` | `infra` | Terraform directory |
| `SEVERITY_THRESHOLD` | `HIGH` | gate level: `CRITICAL`, `HIGH` or `MEDIUM` |
| `IGNORE_UNFIXED` | `1` | ignore vulnerabilities with no fix yet |
| `RELEASE_BRANCH` | `main` | branch allowed to release |
| `HELM_TIMEOUT` | `10m` | per-service deploy timeout |
| `UNIT_TEST_CMD` | auto | unit test command |
| `REQUIRE_TESTS` | `0` | fail when no tests exist |

Examples:

```bash
bash code-quality-check/ci.sh check
SERVICES="gateway catalog assistant" bash code-quality-check/ci.sh check
SEVERITY_THRESHOLD=CRITICAL bash code-quality-check/ci.sh check   # test only, loosens the gate
bash code-quality-check/ci.sh release
```

### 5.4 Secrets

- The registry password is read from a file and sent through stdin. It never appears on the command line.
- Logs are written to `artifacts/ci-<mode>-<time>.log` with the password redacted.
- The script never uses `set -x`.
- `.auth/` and `artifacts/` are in `.gitignore`.

## 6. Vulnerability gate

The gate fails the build when trivy finds a vulnerability at or above `SEVERITY_THRESHOLD` that has a published fix.

Fixing a finding, in order of preference:

1. **OS package with a fix**: upgrade it in the Dockerfile.

   ```dockerfile
   RUN apt-get update \
    && apt-get install -y --only-upgrade libzstd1 \
    && rm -rf /var/lib/apt/lists/*
   ```

2. **Library inside a binary** (for example ollama): use a newer base image if one has the fix.
3. **No fix available yet**: accept the CVE in `.trivyignore`, always with a reason and an expiry date.

   ```
   # ollama 0.40.17 bundles golang.org/x/net v0.61.0; fix is in 0.62.0, waiting for upstream. Local-only service.
   CVE-2026-78661 exp:2026-12-31
   ```

   When the date passes, the finding blocks the build again, which forces a review.

The scanner runs in a container, so `ci.sh` must mount the project root into it for `.trivyignore` to be seen:

```bash
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
  -v trivy-cache:/root/.cache \
  -v "$(git rev-parse --show-toplevel):/work:ro" -w /work \
  "$TRIVY_IMAGE" "$@"
```

Current accepted CVE: `CVE-2026-78661` (golang.org/x/net/html denial of service) in the ollama binary. Fixed upstream in x/net 0.62.0. Re-check the ollama releases before 2026-12-31, then bump the `FROM` line and delete the entry.

Pin base images (`FROM ollama/ollama:0.40.17`) so builds are repeatable.

## 7. SBOM

An SBOM (software bill of materials) is a machine-readable list of every package and library inside an image, in CycloneDX JSON. It is written to `artifacts/sbom/` for each image. It lets you answer "which images contain library X?" the next time a new CVE is announced, without rebuilding anything.

## 8. Git hooks

Enable once per clone:

```bash
git config core.hooksPath .githooks
chmod +x .githooks/*
```

| Action | What runs |
|---|---|
| `git commit` on any branch | `ci.sh check` (commit is cancelled if it fails) |
| `git commit` on `main` | `check`, then `release` |
| `git merge` into `main` | `release` (which includes `check`) |
| `git commit --no-verify` | skips `pre-commit` |

Notes:

- `post-*` hooks run after the commit exists, so a failure there does not undo it.
- Hooks are local only. They are a convenience, not enforcement.
- If a merge starts two releases, delete `.githooks/post-commit` and keep `post-merge`.
- No remote repository is needed. `pre-push` is not used because it needs a remote.

## 9. Daily workflow

```bash
# one-time setup
./runner.sh infra

# day to day, on a feature branch
git checkout workbranch
# edit, then
git add -A && git commit -m "change"     # check runs automatically

# release
git checkout main
git merge workbranch                      # release runs automatically
kubectl --context kind-dev-kind get pods -n platform
```

Test the endpoint (self-signed certificate, so `-k`):

```bash
curl -ik https://localhost:8443/api/v1/ask -X POST \
  -H "Content-Type: application/json" \
  -d '{"question":"Summarize this item", "item_id":3}'
```

The route accepts POST only.

## 10. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `no space left on device` while building or pulling | VM disk is full. Run `docker image prune -a -f`, `docker builder prune -a -f`, remove anonymous volumes (never `docker volume prune`), or resize the OS disk |
| `missing values file: ...valuesDir/<svc>.yaml` | wrong `CHART_DIR`. It must be `deployments/mlops-app` |
| `FAIL: vulnerability gate failed` | see section 6 |
| `.trivyignore` has no effect | the trivy container cannot see the file; mount the project root (section 6) |
| `FAIL: working tree has uncommitted changes` | commit, stash or `.gitignore` the files shown by `git status --short` |
| `FAIL` about branch | `release` only runs on `main` or an exact tag |
| Pod `ImagePullBackOff` (`localhost:9001 ... connection refused`) | registry is not on the `kind` network, or `hosts.toml` is missing on the node. Re-run `./runner.sh infra` |
| Gateway listener `InvalidCertificateRef` | secret `api-gateway-tls` is missing. Create it, then apply `eg.yaml` |
| `curl` shows `connection refused` on 8443 | the Service `targetPort` must be `10443`, and the kind mapping must be 30443 -> 8443 |
| `curl` shows `self-signed certificate` | expected. Use `-k` or `--cacert` |
| `Flag --atomic has been deprecated` | harmless on Helm 4. Use `--rollback-on-failure` |
| `kubectl apply` warns about `last-applied-configuration` | harmless, patched automatically |

## 11. Known limits

- Hooks only protect your own clone.
- A release deploys into the local kind cluster only. There is no remote environment.
- `llm` (ollama) is a very large image. Allow plenty of disk and several minutes for its scan and pull.
