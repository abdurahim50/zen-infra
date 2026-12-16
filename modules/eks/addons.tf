# -----------------------------------------------------------------------------
# Managed EKS add-ons with pinned versions (ADR-004 decision 8)
#
# bootstrap_self_managed_addons = false (main.tf), so nothing is installed
# by default: these resources are the only source of the cluster add-ons.
#
# Order matters:
# - vpc-cni, kube-proxy and eks-pod-identity-agent are DaemonSets; they are
#   created before the nodes so a node is Ready as soon as it joins.
# - coredns is a Deployment; it needs nodes to run on, so it comes after.
#
# vpc-cni enforces Kubernetes NetworkPolicies (ADR-008, ZPP-39): its network
# policy agent runs in the aws-node DaemonSet. network_policy_enforcing_mode:
# "standard" (a new pod is allowed all traffic until its policies apply) or
# "strict" (a new pod starts denied). Strict also denies CoreDNS until its
# policies exist, so a cluster is created in standard and switched to strict
# once the platform policies are in place (ADR-008 amendment, ZPP-91).
# -----------------------------------------------------------------------------

locals {
  addons_before_nodes = toset(["vpc-cni", "kube-proxy", "eks-pod-identity-agent"])

  # Add-on configuration values (JSON); only vpc-cni has any.
  addon_configuration = {
    vpc-cni = jsonencode({
      enableNetworkPolicy = "true"
      env                 = { NETWORK_POLICY_ENFORCING_MODE = var.network_policy_enforcing_mode }
    })
  }
}

resource "aws_eks_addon" "before_nodes" {
  for_each = local.addons_before_nodes

  cluster_name  = aws_eks_cluster.this.name
  addon_name    = each.key
  addon_version = var.addon_versions[each.key]

  configuration_values = lookup(local.addon_configuration, each.key, null)

  # Terraform owns the configuration; no manual edits survive an apply.
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
}

resource "aws_eks_addon" "coredns" {
  cluster_name  = aws_eks_cluster.this.name
  addon_name    = "coredns"
  addon_version = var.addon_versions["coredns"]

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.default]
}
