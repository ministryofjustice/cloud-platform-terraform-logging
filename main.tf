locals {
  alert_envs = ["live", "manager"]
}
###################
# K8S - Namespace #
###################

resource "kubernetes_namespace" "logging" {
  metadata {
    name = "logging"

    labels = {
      "component"                          = "logging"
      "pod-security.kubernetes.io/enforce" = "privileged"
    }

    annotations = {
      "cloud-platform.justice.gov.uk/application"                = "Logging"
      "cloud-platform.justice.gov.uk/business-unit"              = "Platforms"
      "cloud-platform.justice.gov.uk/owner"                      = "Cloud Platform: platforms@digital.justice.gov.uk"
      "cloud-platform.justice.gov.uk/source-code"                = "https://github.com/ministryofjustice/cloud-platform-infrastructure"
      "cloud-platform.justice.gov.uk/can-tolerate-master-taints" = "true"
      "cloud-platform.justice.gov.uk/slack-channel"              = "cloud-platform"
      "cloud-platform-out-of-hours-alert"                        = "true"
    }
  }
}

###############
# fluent-bit #
###############

resource "helm_release" "fluent_bit" {
  count = var.enable_fluent_bit ? 1 : 0

  name       = "fluent-bit"
  chart      = "fluent-bit"
  repository = "https://fluent.github.io/helm-charts"
  namespace  = kubernetes_namespace.logging.id
  version    = "0.54.0"
  timeout    = 1500

  values = [templatefile("${path.module}/templates/fluent-bit.yaml.tpl", {
    opensearch_app_host               = var.opensearch_app_host
    elasticsearch_host                = var.elasticsearch_host
    s3_bucket_application_logs        = module.s3_bucket_application_logs.bucket_name
    cluster                           = terraform.workspace
  })]

  depends_on = [kubernetes_service_account.this]
}

# Separate release for the AWS VPC CNI host logs, so it never restarts or shares buffers with the main fluent-bit
resource "helm_release" "fluent_bit_aws_routed_eni" {
  count = var.enable_fluent_bit ? 1 : 0

  name       = "fluent-bit-aws-routed-eni"
  chart      = "fluent-bit"
  repository = "https://fluent.github.io/helm-charts"
  namespace  = kubernetes_namespace.logging.id
  version    = "0.54.0"
  timeout    = 1500

  values = [templatefile("${path.module}/templates/fluent-bit-aws-routed-eni.yaml.tpl", {
    opensearch_app_host = var.opensearch_app_host
    cluster             = terraform.workspace
  })]

  depends_on = [kubernetes_service_account.this]
}


####################
# Network Policies #
####################

resource "kubernetes_network_policy" "default" {
  metadata {
    name      = "default"
    namespace = kubernetes_namespace.logging.id
  }

  spec {
    pod_selector {}
    ingress {
      from {
        pod_selector {}
      }
    }

    policy_types = ["Ingress"]
  }
}

resource "kubernetes_network_policy" "allow_prometheus_scraping" {
  metadata {
    name      = "allow-prometheus-scraping"
    namespace = kubernetes_namespace.logging.id
  }

  spec {
    pod_selector {}
    ingress {
      from {
        namespace_selector {
          match_labels = {
            component = "monitoring"
          }
        }
      }
    }

    policy_types = ["Ingress"]
  }
}

##################
# Resource Quota #
##################

resource "kubernetes_resource_quota" "namespace_quota" {
  metadata {
    name      = "namespace-quota"
    namespace = kubernetes_namespace.logging.id
  }
  spec {
    hard = {
      # Two fluent-bit DaemonSets (main + aws-routed-eni) run a pod per node
      pods = 340
    }
  }
}

##############
# LimitRange #
##############

resource "kubernetes_limit_range" "default" {
  metadata {
    name      = "limitrange"
    namespace = kubernetes_namespace.logging.id
  }
  spec {
    limit {
      type = "Container"
      default = {
        cpu    = "4"
        memory = "5500Mi"
      }
      default_request = {
        cpu    = "100m"
        memory = "300Mi"
      }
    }
  }
}

#########################
# prometheus rule alert #
#########################
resource "kubectl_manifest" "prometheus_rule_alert" {
  count      = contains(local.alert_envs, terraform.workspace) ? 1 : 0
  depends_on = [helm_release.fluent_bit]
  yaml_body  = file("${path.module}/resources/prometheusrule-alerts/alerts.yaml")
}

