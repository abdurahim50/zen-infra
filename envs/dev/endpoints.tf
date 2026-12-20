# -----------------------------------------------------------------------------
# ECR interface endpoints (ADR-011)
#
# Kyverno's admission controller reads image signatures and SBOM attestations
# from ECR. Strict network policy gives pods no internet path, so ECR is
# reached through interface endpoints inside the VPC; image layers come from
# S3 through the existing gateway endpoint (ADR-001).
#
# With private DNS on, every ECR call in the VPC uses these endpoints, node
# image pulls included, also those of EKS add-ons from AWS-owned registries.
# So the endpoint policy allows read-only actions on any repository: no push
# or delete can go through the endpoints, and per-repository limits stay on
# the IAM roles. Only the EKS cluster security group may connect, on 443.
# They exist only while dev is up (apply, test, destroy).
# -----------------------------------------------------------------------------

resource "aws_security_group" "ecr_endpoints" {
  name_prefix = "${var.project}-${var.environment}-ecr-endpoints-"
  description = "ECR interface endpoints: HTTPS from the EKS cluster security group only"
  vpc_id      = module.vpc.vpc_id

  tags = { Name = "${var.project}-${var.environment}-ecr-endpoints" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "ecr_endpoints_from_cluster" {
  security_group_id            = aws_security_group.ecr_endpoints.id
  description                  = "HTTPS from nodes and pods (EKS cluster security group)"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = module.eks.cluster_security_group_id
}

data "aws_iam_policy_document" "ecr_endpoint" {
  statement {
    sid    = "ReadOnlyPulls"
    effect = "Allow"
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    actions = [
      "ecr:GetAuthorizationToken",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchCheckLayerAvailability",
    ]
    resources = ["*"]
  }
}

resource "aws_vpc_endpoint" "ecr" {
  for_each = toset(["ecr.api", "ecr.dkr"])

  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${var.aws_region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnet_ids
  security_group_ids  = [aws_security_group.ecr_endpoints.id]
  private_dns_enabled = true
  policy              = data.aws_iam_policy_document.ecr_endpoint.json

  tags = { Name = "${var.project}-${var.environment}-${replace(each.key, ".", "-")}" }
}
