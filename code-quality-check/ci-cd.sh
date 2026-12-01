#!/usr/bin/env bash
# ci.sh - local CI/CD for the mlops stack. Does not depend on any CI product.
#
#   bash ci.sh check     lint + static checks, unit tests, build, vulnerability scan, SBOM
#                     (run on every change)
#   bash ci.sh release   check, then push images and deploy with helm
#                     (only from the release branch or a tagged commit, clean tree)
#
# Settings are environment variables (defaults below), for example:
#   SEVERITY_THRESHOLD=CRITICAL ./ci.sh check
#   SERVICES="gateway catalog" ./ci.sh check
#
# Secrets: the registry password is read only from PASS_FILE, is passed on stdin
# (never on a command line) and is masked in the log if it is alphanumeric.
# This script never enables `set -x`.

set -Eeuo pipefail

# ----------------------------------------------------------------- settings
REGISTRY="${REGISTRY:-localhost:9001}"
REG_USER="${REG_USER:-lcr-admin}"
PASS_FILE="${PASS_FILE:-.auth/password}"



SERVICES="${SERVICES:-gateway catalog assistant llm}"
SCAN_SERVICES="${SCAN_SERVICES:-$SERVICES}"
DOCKERFILE_DIR="${DOCKERFILE_DIR:-Dockerfile}"          # expects <service>-dockerfile
CHART_DIR="${CHART_DIR:-deployments/mlops-app}"
VALUES_DIR="${VALUES_DIR:-$CHART_DIR/valuesDir}"        # expects <service>.yaml
TF_DIR="${TF_DIR:-infra}"

# Vulnerability gate: fail the run if any fixable finding is at or above this level.
SEVERITY_THRESHOLD="${SEVERITY_THRESHOLD:-HIGH}"        # CRITICAL | HIGH | MEDIUM
IGNORE_UNFIXED="${IGNORE_UNFIXED:-1}"                   # 1 = ignore findings with no fix yet

RELEASE_BRANCH="${RELEASE_BRANCH:-main}"
HELM_TIMEOUT="${HELM_TIMEOUT:-10m}"

UNIT_TEST_CMD="${UNIT_TEST_CMD:-}"                      # default: pytest if tests exist
REQUIRE_TESTS="${REQUIRE_TESTS:-0}"                     # 1 = fail when no tests are found
HADOLINT_THRESHOLD="${HADOLINT_THRESHOLD:-error}"       # error | warning | info

# Tool images are used only when the tool is not installed locally.
SHELLCHECK_IMAGE="${SHELLCHECK_IMAGE:-koalaman/shellcheck:v0.10.0}"
HADOLINT_IMAGE="${HADOLINT_IMAGE:-hadolint/hadolint:v2.12.0}"
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.58.1}"

ART_DIR="${ART_DIR:-artifacts}"

# ------------------------------------------------------------------ helpers
MODE="${1:-}"
STEP="start"
T0=$SECONDS
FAILED_ITEMS=()

step() { STEP="$*"; echo; echo "==> $STEP"; }
die()  { echo "FAIL: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }
need() { local t; for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "required tool '$t' is not installed or not in PATH"; done; }

on_err() {
  local rc=$?
  echo "FAIL: step '${STEP}' failed (exit ${rc}). Full log: ${LOG:-<none>}" >&2
  exit "$rc"
}
trap on_err ERR
trap 'sleep 0.3' EXIT   # lets the log pipe flush

usage() {
  cat <<EOF
Usage: $0 <mode>

  check     lint and static checks, unit tests, build, vulnerability scan, SBOM
  release   check, then push images and deploy
            (only from branch '${RELEASE_BRANCH}' or a tagged commit, with a clean working tree)

Environment: REGISTRY REG_USER PASS_FILE SERVICES SEVERITY_THRESHOLD IGNORE_UNFIXED
             RELEASE_BRANCH HELM_TIMEOUT UNIT_TEST_CMD REQUIRE_TESTS IMAGE_TAG
EOF
}

setup_logging() {
  mkdir -p "$ART_DIR/sbom"
  LOG="$ART_DIR/ci-${MODE}-$(date +%Y%m%d-%H%M%S).log"
  local pw=""
  [[ -r $PASS_FILE ]] && pw=$(<"$PASS_FILE")
  if [[ $pw =~ ^[A-Za-z0-9]{8,}$ ]]; then
    exec > >(sed -u "s/${pw}/***REDACTED***/g" | tee -a "$LOG") 2>&1
  else
    [[ -z $pw ]] || warn "registry password has special characters; log masking is off (nothing prints it)"
    exec > >(tee -a "$LOG") 2>&1
  fi
}

compute_tag() {
  if [[ -n ${IMAGE_TAG:-} ]]; then
    TAG="$IMAGE_TAG"
  else
    TAG=$(git describe --tags --always --dirty 2>/dev/null || echo "dev")
  fi
  TAG=${TAG//[^A-Za-z0-9_.-]/-}
}

severity_list() {
  case "$SEVERITY_THRESHOLD" in
    CRITICAL) echo "CRITICAL" ;;
    HIGH)     echo "HIGH,CRITICAL" ;;
    MEDIUM)   echo "MEDIUM,HIGH,CRITICAL" ;;
    *) die "SEVERITY_THRESHOLD must be CRITICAL, HIGH or MEDIUM (got '$SEVERITY_THRESHOLD')" ;;
  esac
}

# Run a tool locally if installed, otherwise from its container image.
trivy_cmd() {
  if command -v trivy >/dev/null 2>&1; then
    trivy "$@"
  else
    docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
      -v trivy-cache:/root/.cache \
      -v "$(git rev-parse --show-toplevel):/work:ro" -w /work \
      "$TRIVY_IMAGE" "$@"
  fi
}

# ------------------------------------------------------------ check: steps
lint_shell() {
  step "Lint: shell scripts"
  local files
  mapfile -t files < <(git ls-files '*.sh')
  [[ ${#files[@]} -gt 0 ]] || { echo "no shell scripts tracked"; return 0; }
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "${files[@]}"
  else
    docker run --rm -v "$PWD:/mnt" -w /mnt "$SHELLCHECK_IMAGE" "${files[@]}"
  fi
}

lint_dockerfiles() {
  step "Lint: Dockerfiles"
  local s df
  for s in $SERVICES; do
    df="$DOCKERFILE_DIR/$s-dockerfile"
    [[ -f $df ]] || die "missing Dockerfile: $df"
    echo "hadolint $df"
    if command -v hadolint >/dev/null 2>&1; then
      hadolint --failure-threshold "$HADOLINT_THRESHOLD" - < "$df"
    else
      docker run --rm -i "$HADOLINT_IMAGE" hadolint --failure-threshold "$HADOLINT_THRESHOLD" - < "$df"
    fi
  done
}

lint_terraform() {
  step "Static checks: terraform fmt and validate"
  terraform -chdir="$TF_DIR" fmt -check -recursive \
    || die "terraform files are not formatted. Run: terraform -chdir=$TF_DIR fmt -recursive"
  terraform -chdir="$TF_DIR" init -backend=false -input=false >/dev/null
  terraform -chdir="$TF_DIR" validate
}

lint_helm() {
  step "Static checks: helm lint and template, values files"
  local s f ns
  for s in $SERVICES; do
    f="$VALUES_DIR/$s.yaml"
    [[ -f $f ]] || die "missing values file: $f"
    ns=$(yq -r '.namespace // ""' "$f")
    [[ -n $ns && $ns != "null" ]] || die "$f has no 'namespace' key"
    helm lint "$CHART_DIR" -f "$f"
    helm template "$s" "$CHART_DIR" -f "$f" \
      --set-string image.repository="$REGISTRY/$s:$TAG" -n "$ns" >/dev/null
  done
}

unit_tests() {
  step "Unit tests"
  if [[ -n $UNIT_TEST_CMD ]]; then
    bash -c "$UNIT_TEST_CMD"
  elif [[ -d tests ]] || ls ./*test*.py >/dev/null 2>&1; then
    need python3
    python3 -m pytest -q
  elif [[ $REQUIRE_TESTS == 1 ]]; then
    die "no unit tests found and REQUIRE_TESTS=1 (set UNIT_TEST_CMD or add a tests/ directory)"
  else
    warn "no unit tests found, skipping (set REQUIRE_TESTS=1 to make this a failure)"
  fi
}

build_images() {
  step "Build images (tag: $TAG)"
  local s
  for s in $SERVICES; do
    docker build -t "$REGISTRY/$s:$TAG" -f "$DOCKERFILE_DIR/$s-dockerfile" .
  done
}

scan_images() {
  local sev unfixed=()
  sev=$(severity_list)
  [[ $IGNORE_UNFIXED == 1 ]] && unfixed=(--ignore-unfixed)
  step "Vulnerability scan (gate: $SEVERITY_THRESHOLD and above, unfixed ignored=$IGNORE_UNFIXED)"
  local s img
  for s in $SCAN_SERVICES; do
    img="$REGISTRY/$s:$TAG"
    echo "--- scanning $img"
    if ! trivy_cmd image --severity "$sev" "${unfixed[@]}" --exit-code 1 \
         --scanners vuln --no-progress "$img"; then
      FAILED_ITEMS+=("$s")
    fi
  done
  if [[ ${#FAILED_ITEMS[@]} -gt 0 ]]; then
    die "vulnerability gate failed: ${FAILED_ITEMS[*]} have findings at ${SEVERITY_THRESHOLD} or above. Fix them, or accept a specific CVE in .trivyignore with a comment."
  fi
}

make_sbom() {
  step "SBOM (CycloneDX) -> $ART_DIR/sbom/"
  local s
  for s in $SCAN_SERVICES; do
    trivy_cmd image --quiet --format cyclonedx "$REGISTRY/$s:$TAG" > "$ART_DIR/sbom/$s-$TAG.cdx.json"
    [[ -s "$ART_DIR/sbom/$s-$TAG.cdx.json" ]] || die "empty SBOM for $s"
    echo "wrote $ART_DIR/sbom/$s-$TAG.cdx.json"
  done
}

run_check() {
  need git docker terraform helm yq
  compute_tag
  lint_shell
  lint_dockerfiles
  lint_terraform
  lint_helm
  unit_tests
  build_images
  scan_images
  make_sbom
}

# ---------------------------------------------------------- release: steps
require_release_ref() {
  step "Release gate"
  local branch
  branch=$(git rev-parse --abbrev-ref HEAD)
  if [[ $branch != "$RELEASE_BRANCH" ]] && ! git describe --exact-match --tags HEAD >/dev/null 2>&1; then
    die "release is only allowed from branch '$RELEASE_BRANCH' or a tagged commit (current: '$branch', not tagged)"
  fi
  [[ -z $(git status --porcelain) ]] || die "working tree has uncommitted changes; commit or stash them before a release"
  [[ -r $PASS_FILE ]] || die "registry password file '$PASS_FILE' not found"
}

registry_login_push() {
  step "Registry login and push"
  docker login "$REGISTRY" -u "$REG_USER" --password-stdin < "$PASS_FILE"
  local s
  for s in $SERVICES; do
    docker push "$REGISTRY/$s:$TAG"
  done
}

ensure_pull_secret() {
  local ctx=$1 ns=$2 tmp auth
  tmp=$(mktemp)
  chmod 600 "$tmp"
  auth=$(printf '%s:%s' "$REG_USER" "$(<"$PASS_FILE")" | base64 | tr -d '\n')
  printf '{"auths":{"%s":{"auth":"%s"}}}' "$REGISTRY" "$auth" > "$tmp"
  kubectl --context "$ctx" -n "$ns" create secret generic lcr-cred \
    --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson="$tmp" \
    --dry-run=client -o yaml | kubectl --context "$ctx" apply -f - >/dev/null
  rm -f "$tmp"
  echo "pull secret lcr-cred is up to date in namespace $ns"
}
create_config_service_map() {
  local ctx=$1 ns=$2 s=$3
  local cm="service-map-urls-db"
  local key
  local value
  key="$(echo "$s" | tr '[:lower:]' '[:upper:]')_URL"
  value="http://${s}-mlops-service.platform.svc.cluster.local"

  echo "$ctx $ns $s -> $key"

  # 1. ConfigMap doesn't exist: create it with this entry
  if ! kubectl --context "$ctx" get cm "$cm" -n "$ns" >/dev/null 2>&1; then
    echo "configmap missing, creating with $key"
    kubectl --context "$ctx" create cm "$cm" -n "$ns" --from-literal="$key=$value"
    return
  fi

  # 2. ConfigMap exists: check whether the key is already there
  local existing
  existing=$(kubectl --context "$ctx" get cm "$cm" -n "$ns" \
    -o go-template="{{ index .data \"$key\" }}" 2>/dev/null)

  if [[ -n "$existing" && "$existing" != "<no value>" ]]; then
    echo "present: $key=$existing"
  else
    echo "adding $key"
    kubectl --context "$ctx" patch cm "$cm" -n "$ns" --type merge \
      -p "{\"data\":{\"$key\":\"$value\"}}"
  fi
}

deploy_services() {
  step "Deploy with helm"
  local ctx s ns
  ctx=$(terraform -chdir="$TF_DIR" output -raw context 2>/dev/null) \
    || die "no cluster found in terraform output. Create the infrastructure first (bash mlops.sh infra)."
  kubectl --context "$ctx" get nodes >/dev/null \
    || die "cluster '$ctx' is not reachable. Is the kind node container running?"
  kubectl --context "$ctx" apply -f deployments/serviceMap.yaml
  for s in $SERVICES; do
    ns=$(yq -r '.namespace' "$VALUES_DIR/$s.yaml")
    kubectl --context "$ctx" create namespace "$ns" --dry-run=client -o yaml \
      | kubectl --context "$ctx" apply -f - >/dev/null
    ensure_pull_secret "$ctx" "$ns"
    create_config_service_map "$ctx" "$ns" "$s"
    helm upgrade --install "$s" "$CHART_DIR" \
      -f "$VALUES_DIR/$s.yaml" \
      --set-string image.repository="$REGISTRY/$s:$TAG" \
      --kube-context "$ctx" -n "$ns" \
      --rollback-on-failure --wait --timeout "$HELM_TIMEOUT"
  done
}

run_release() {
  need git docker terraform helm yq kubectl
  require_release_ref
  run_check
  registry_login_push
  deploy_services
}

# --------------------------------------------------------------------- main
case "$MODE" in
  check|release) ;;
  *) usage; exit 1 ;;
esac

setup_logging
echo "ci.sh $MODE started $(date -Is) on $(git rev-parse --short HEAD 2>/dev/null || echo 'no-git')"

if [[ $MODE == check ]]; then run_check; else run_release; fi

step "Done"
echo "OK: '$MODE' passed in $((SECONDS - T0))s (tag: ${TAG:-n/a}). Log: $LOG"