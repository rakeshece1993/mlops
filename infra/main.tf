resource "kind_cluster" "mlops" {
  name           = "${var.env_name}-${var.resource_name}"
  node_image     = var.node_image
  wait_for_ready = true

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"

    # lets containerd read /etc/containerd/certs.d/<registry>/hosts.toml
    containerd_config_patches = [<<-TOML
      [plugins."io.containerd.grpc.v1.cri".registry]
        config_path = "/etc/containerd/certs.d"
    TOML
    ]

    node {
      role = "control-plane"

      # HTTPS only: https://localhost:8443 -> NodePort 30443
      extra_port_mappings {
        container_port = 30443
        host_port      = 8443
      }
    }

    # worker node: workloads schedule here
    node {
      role = "worker"
    }
  }
}

# Maps localhost:9001 (inside the nodes) to the local-registry container
resource "null_resource" "registry_wiring" {
  depends_on = [kind_cluster.mlops]

  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -e
      # fail clearly if the registry container is missing (instead of hiding it)
      docker inspect local-registry >/dev/null 2>&1 || { echo "local-registry container not found" >&2; exit 1; }
      docker network connect kind local-registry 2>/dev/null || true
      nodes=$(docker ps --filter "label=io.x-k8s.kind.cluster=${kind_cluster.mlops.name}" --format '{{.Names}}')
      [ -n "$nodes" ] || { echo "no kind nodes found" >&2; exit 1; }
      for node in $nodes; do
        docker exec "$node" mkdir -p /etc/containerd/certs.d/localhost:9001
        printf '[host."http://local-registry:5000"]\n  capabilities = ["pull", "resolve"]\n' | \
          docker exec -i "$node" tee /etc/containerd/certs.d/localhost:9001/hosts.toml >/dev/null
      done
    EOT
  }
}

output "context" {
  value = "kind-${kind_cluster.mlops.name}"
}