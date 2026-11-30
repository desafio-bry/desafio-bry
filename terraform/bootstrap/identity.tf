variable "environment" {
  type = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,23}$", var.environment))
    error_message = "Supply the environment slug from pipeline.yaml."
  }
}

variable "github_subject_repo" {
  type    = string
  default = "desafio-bry@362324446/desafio-bry@1475557344"
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+(@[0-9]+)?/[A-Za-z0-9_.-]+(@[0-9]+)?$", var.github_subject_repo)) && contains([0, 2], length(regexall("@", var.github_subject_repo)))
    error_message = "Use OWNER/REPO or OWNER@ID/REPO@ID as emitted by GitHub OIDC."
  }
}

variable "existing_oidc_provider" {
  type    = bool
  default = false
}

variable "create_autoscaling_service_role" {
  type    = bool
  default = false
}

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.existing_oidc_provider ? 0 : 1
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_iam_service_linked_role" "autoscaling" {
  count            = var.create_autoscaling_service_role ? 1 : 0
  aws_service_name = "autoscaling.amazonaws.com"
}

locals {
  prefix       = "k3s-challenge"
  iam          = "arn:aws:iam::${var.account_id}"
  ec2          = "arn:aws:ec2:${var.region}:${var.account_id}"
  ssm          = "arn:aws:ssm:${var.region}:${var.account_id}"
  asg          = "arn:aws:autoscaling:${var.region}:${var.account_id}:autoScalingGroup:*:autoScalingGroupName/${local.prefix}-workers"
  token        = "${local.ssm}:parameter/${local.prefix}/agent-token"
  document     = "${local.ssm}:document/${local.prefix}-master"
  oidc         = var.existing_oidc_provider ? "${local.iam}:oidc-provider/token.actions.githubusercontent.com" : aws_iam_openid_connect_provider.github[0].arn
  deploy_env   = "${local.prefix}-${var.environment}"
  state_keys   = [for phase in ["base", "workers"] : "state/${var.environment}/${phase}.tfstate"]
  state_arns   = [for key in local.state_keys : "${aws_s3_bucket.iac.arn}/${key}"]
  lock_arns    = [for arn in local.state_arns : "${arn}.tflock"]
  plan_arn     = "${aws_s3_bucket.iac.arn}/plans/${var.environment}/*"
  bundle_arn   = "${aws_s3_bucket.iac.arn}/bundles/${var.environment}/*"
  runtime_path = "${local.iam}:role/${local.prefix}/runtime"
  profile_path = "${local.iam}:instance-profile/${local.prefix}/runtime"
  policy_path  = "${local.iam}:policy/${local.prefix}-admin"
  nodes        = toset(["master", "worker"])
  subjects = {
    plan  = "repo:${var.github_subject_repo}:ref:refs/heads/main"
    apply = "repo:${var.github_subject_repo}:environment:${local.deploy_env}"
  }
}

resource "aws_iam_role" "github" {
  for_each = local.subjects
  name     = "${local.deploy_env}-${each.key}"
  path     = "/k3s-challenge/admin/"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow", Action = "sts:AssumeRoleWithWebIdentity", Principal = { Federated = local.oidc }
      Condition = { StringEquals = {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        "token.actions.githubusercontent.com:sub" = each.value
      } }
    }]
  })
}

resource "aws_iam_policy" "node" {
  for_each = local.nodes
  name     = "node-${each.key}"
  path     = "/k3s-challenge-admin/"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      { Effect = "Allow", Action = "s3:GetObject", Resource = local.bundle_arn },
      {
        Effect   = "Allow"
        Action   = each.key == "master" ? "ssm:PutParameter" : "ssm:GetParameter"
        Resource = local.token
      }
      ], each.key == "master" ? [{
        Effect    = "Allow", Resource = "*"
        Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
        Action = [
          "ssm:UpdateInstanceInformation",
          "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
          "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel"
        ]
    }] : [])
  })
}

output "deploy_role_arn" {
  value = aws_iam_role.github["apply"].arn
}

output "plan_role_arn" {
  value = aws_iam_role.github["plan"].arn
}
