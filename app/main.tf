locals {
  labels = {
    "app.kubernetes.io/name"       = "hello"
    "app.kubernetes.io/managed-by" = "terraform"
  }
}

resource "kubernetes_namespace_v1" "hello" {
  metadata {
    name = "hello"
    # Reject pods that ask for host access or privileges.
    # https://kubernetes.io/docs/concepts/security/pod-security-admission/
    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
    }
  }
}

# nginx answers with the pod's hostname, so repeated requests show both replicas serving.
resource "kubernetes_config_map_v1" "nginx" {
  metadata {
    name      = "hello-nginx"
    namespace = kubernetes_namespace_v1.hello.metadata[0].name
    labels    = local.labels
  }

  data = {
    "default.conf" = <<-EOT
      server {
        listen 80;

        location = /healthz {
          access_log off;
          default_type text/plain;
          return 200 "ok\n";
        }

        location / {
          default_type text/plain;
          return 200 "Hello from $hostname, a private EKS cluster with no internet gateway.\n";
        }
      }
    EOT
  }
}

resource "kubernetes_deployment_v1" "hello" {
  metadata {
    name      = "hello"
    namespace = kubernetes_namespace_v1.hello.metadata[0].name
    labels    = local.labels
  }

  spec {
    replicas = var.replicas

    selector {
      match_labels = local.labels
    }

    template {
      metadata {
        labels = local.labels
        annotations = {
          # Roll the pods when the nginx config changes.
          "checksum/config" = sha256(kubernetes_config_map_v1.nginx.data["default.conf"])
        }
      }

      spec {
        # One replica per node where possible, so a node failure leaves one serving.
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector {
            match_labels = local.labels
          }
        }

        container {
          name = "nginx"
          # Pulled through the ECR pull-through cache: <account>.dkr.ecr.<region>.amazonaws.com/ecr-public/...
          image = local.infra.app_image

          port {
            name           = "http"
            container_port = 80
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds = 5
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds = 10
          }

          security_context {
            allow_privilege_escalation = false
            seccomp_profile {
              type = "RuntimeDefault"
            }
          }

          volume_mount {
            name       = "nginx-conf"
            mount_path = "/etc/nginx/conf.d"
            read_only  = true
          }
        }

        volume {
          name = "nginx-conf"
          config_map {
            name = kubernetes_config_map_v1.nginx.metadata[0].name
          }
        }
      }
    }
  }

  # Terraform waits for the rollout (wait_for_rollout defaults to true), so an image that can't
  # be pulled fails the apply instead of leaving pods in ImagePullBackOff unnoticed.
}

# ClusterIP: reachable only inside the cluster (and through `kubectl port-forward`). Exposing it
# publicly is the first follow-up question in the README.
resource "kubernetes_service_v1" "hello" {
  metadata {
    name      = "hello"
    namespace = kubernetes_namespace_v1.hello.metadata[0].name
    labels    = local.labels
  }

  spec {
    type     = "ClusterIP"
    selector = local.labels

    port {
      name        = "http"
      port        = 80
      target_port = "http"
    }
  }
}
