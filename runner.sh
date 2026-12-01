#!/bin/bash
set -uo pipefail

dev_lcr="localhost:9001"
tags="0.1"
lcr_user="lcr-admin"
gw_ns="envoy-gateway-system"
services="gateway catalog assistant llm"

usage() {
  echo "
1.) bash $0 infra     create local registry, kubernetes cluster and gateway
2.) bash $0 deploy    build, push and deploy the services
3.) bash $0 destroy   remove the cluster and clean up docker (add --all to also remove unused images)
"
}

infra() {
  echo "Setting up local container repository"
  docker network create kind 2>/dev/null || true

  if docker ps -a --format '{{.Names}}' | grep -qx "local-registry"; then
    docker start local-registry
    docker network connect kind local-registry 2>/dev/null || true
  else
    lcr_pass=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24)
    mkdir -p .auth
    htpasswd -Bbn "${lcr_user}" "${lcr_pass}" > .auth/htpasswd
    echo "${lcr_pass}" > .auth/password && chmod 600 .auth/password
    sleep 3
    docker run -d --restart=always --name local-registry \
      -v "$(pwd)/.auth:/auth" \
      -e REGISTRY_AUTH=htpasswd \
      -e REGISTRY_AUTH_HTPASSWD_REALM="Registry" \
      -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd \
      --network kind -p 9001:5000 \
      -v registry-data:/var/lib/registry \
      registry:2
  fi

  docker login "${dev_lcr}" -u "${lcr_user}" --password-stdin < .auth/password

  SRC_IMAGE="docker.io/kindest/node:v1.37.0"
  DEST_IMAGE="${dev_lcr}/kindest/node:default"
  if docker manifest inspect "${DEST_IMAGE}" >/dev/null 2>&1; then
    echo "kind image already in registry"
  else
    docker pull "${SRC_IMAGE}"
    docker tag "${SRC_IMAGE}" "${DEST_IMAGE}"
    docker push "${DEST_IMAGE}"
  fi

  echo "Provisioning the infra"
  select env in dev stage prod; do
    case "${env}" in
      dev|prod)
        terraform -chdir=infra workspace select "${env}" || terraform -chdir=infra workspace new "${env}"
        terraform -chdir=infra init
        terraform -chdir=infra plan -var-file="${env}.tfvars" -out="${env}.tfplan"
        terraform -chdir=infra apply "${env}.tfplan"
        break ;;
      stage) echo "Work in progress"; exit 0 ;;
    esac
  done

  echo "Deploying envoy gateway"
  kube_ctx=$(terraform -chdir=infra output -raw context)

  if helm status eg -n "$gw_ns" --kube-context "$kube_ctx" >/dev/null 2>&1; then
    echo "Envoy gateway is already installed"
  else
    helm install eg oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 \
      -n "$gw_ns" --create-namespace --kube-context "$kube_ctx"
  fi
  kubectl --context "$kube_ctx" wait --timeout=5m -n "$gw_ns" \
    deployment/envoy-gateway --for=condition=Available

  mkdir -p deployments/api-eg
  if [ ! -f deployments/api-eg/tls.crt ]; then
    openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
      -keyout deployments/api-eg/tls.key -out deployments/api-eg/tls.crt \
      -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
  fi
  kubectl --context "$kube_ctx" -n "$gw_ns" get secret api-gateway-tls >/dev/null 2>&1 || \
    kubectl --context "$kube_ctx" -n "$gw_ns" create secret tls api-gateway-tls \
      --cert=deployments/api-eg/tls.crt --key=deployments/api-eg/tls.key
  kubectl --context "$kube_ctx" apply -f deployments/api-eg/eg.yaml
}

deploy() {
  docker login "${dev_lcr}" -u "${lcr_user}" --password-stdin < .auth/password

  for s in $services; do
    docker build -t "${dev_lcr}/$s:${tags}" -f "Dockerfile/$s-dockerfile" .
  done
  for s in $services; do
    echo "Pushing to local repo: ${dev_lcr}/$s:${tags}"
    docker push "${dev_lcr}/$s:${tags}"
  done

  echo "List all pushed images"
  curl -s -u "${lcr_user}:$(cat .auth/password)" "http://localhost:9001/v2/_catalog" | jq -r .

  kube_ctx=$(terraform -chdir=infra output -raw context)
  lcr_pass=$(cat .auth/password)

  for s in $services; do
    ns=$(yq -r '.namespace' "deployments/mlops-app/valuesDir/${s}.yaml")

    kubectl --context "${kube_ctx}" create namespace "${ns}" --dry-run=client -o yaml \
      | kubectl --context "${kube_ctx}" apply -f -
    kubectl --context "${kube_ctx}" -n "${ns}" get cm service-map-urls >/dev/null 2>&1 || \
      kubectl apply --context "${kube_ctx}" -f deployments/serviceMap.yaml -n "${ns}"

    kubectl --context "${kube_ctx}" -n "${ns}" get secret lcr-cred >/dev/null 2>&1 || \
      kubectl --context "${kube_ctx}" -n "${ns}" create secret docker-registry lcr-cred \
        --docker-server="${dev_lcr}" --docker-username="${lcr_user}" --docker-password="${lcr_pass}"

    helm upgrade --install "${s}" ./deployments/mlops-app \
      -f "deployments/mlops-app/valuesDir/${s}.yaml" \
      --set-string image.repository="${dev_lcr}/$s:${tags}" \
      --kube-context "${kube_ctx}" -n "${ns}"
  done
}

destroy() {
  read -r -p "Do you want to destroy everything? Yes/no: " ans
  [[ "${ans}" == "Yes" ]] || exit 0

  terraform -chdir=infra workspace select dev
  kube_ctx=$(terraform -chdir=infra output -raw context 2>/dev/null || true)
  terraform -chdir=infra destroy -var-file=dev.tfvars -auto-approve

  if [ -n "${kube_ctx}" ]; then
    kubectl config delete-context "${kube_ctx}" 2>/dev/null || true
    kubectl config delete-cluster "${kube_ctx}" 2>/dev/null || true
    kubectl config unset "users.${kube_ctx}" 2>/dev/null || true
  fi
  rm -f infra/dev.tfplan infra/prod.tfplan

  echo "=== Before ==="; df -h / /var/lib/docker 2>/dev/null; docker system df
  docker container prune -f
  docker volume ls -q -f dangling=true | grep -E '^[0-9a-f]{64}$' | xargs -r docker volume rm
  docker builder prune -a -f
  docker ps -aq | xargs -r docker rm -f
  if [ "${2:-}" = "--all" ]; then docker image prune -a -f; else docker image prune -f; fi
  echo "=== After ==="; df -h / /var/lib/docker 2>/dev/null; docker system df
}

case "${1:-}" in
  infra)   infra ;;
  deploy)  deploy ;;
  destroy) destroy "$@" ;;
  *)       usage; exit 1 ;;
esac