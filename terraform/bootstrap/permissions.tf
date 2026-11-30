locals {
  ec2_reads = [for action in [
    "AccountAttributes", "AvailabilityZones", "Images", "InstanceAttribute", "InstanceCreditSpecifications",
    "Instances", "InstanceStatus", "InstanceTypes", "InternetGateways", "LaunchTemplates", "LaunchTemplateVersions",
    "NetworkInterfaces", "NetworkAcls", "RouteTables", "SecurityGroups", "SecurityGroupRules", "Subnets", "Tags",
    "Volumes", "VolumesModifications", "VolumeAttribute", "VpcAttribute", "Vpcs"
  ] : "ec2:Describe${action}"]
  discovery = [
    {
      Effect    = "Allow", Action = local.ec2_reads, Resource = "*"
      Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
    },
    {
      Effect = "Allow", Action = [
        "autoscaling:DescribeAutoScalingGroups", "autoscaling:DescribeScalingActivities",
        "autoscaling:DescribeInstanceRefreshes"
      ], Resource = "*"
      Condition   = { StringEquals = { "aws:RequestedRegion" = var.region } }
    },
    {
      Effect   = "Allow", Action = ["iam:GetRole", "iam:ListAttachedRolePolicies", "iam:ListRolePolicies", "iam:ListRoleTags"]
      Resource = concat([for node in local.nodes : "${local.runtime_path}/${local.prefix}-${node}"], [for node in local.nodes : "${local.iam}:role/${local.prefix}-${node}"])
    },
    {
      Effect   = "Allow", Action = ["iam:GetInstanceProfile", "iam:ListInstanceProfileTags"]
      Resource = concat([for node in local.nodes : "${local.profile_path}/${local.prefix}-${node}"], [for node in local.nodes : "${local.iam}:instance-profile/${local.prefix}-${node}"])
    },
    {
      Effect    = "Allow", Action = ["s3:ListBucket", "s3:ListBucketVersions"], Resource = aws_s3_bucket.iac.arn
      Condition = { StringEquals = { "s3:prefix" = concat(local.state_keys, [for key in local.state_keys : "${key}.tflock"], ["env:/"]) } }
    },
    { Effect = "Allow", Action = "s3:GetObject", Resource = local.state_arns },
    { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = local.lock_arns }
  ]
  tagged      = { StringEquals = { "aws:ResourceTag/Project" = local.prefix } }
  ec2_tagged  = { StringEquals = { "ec2:ResourceTag/Project" = local.prefix } }
  request_tag = { StringEquals = { "aws:RequestTag/Project" = local.prefix } }
  ec2_create = {
    vpc              = ["CreateVpc"]
    subnet           = ["CreateSubnet"]
    internet-gateway = ["CreateInternetGateway"]
    route-table      = ["CreateRouteTable"]
    security-group   = ["CreateSecurityGroup"]
    launch-template  = ["CreateLaunchTemplate"]
  }
  ec2_mutate = {
    vpc                 = ["DeleteVpc", "ModifyVpcAttribute"]
    subnet              = ["DeleteSubnet", "ModifySubnetAttribute", "AssociateRouteTable", "DisassociateRouteTable", "ReplaceRouteTableAssociation"]
    internet-gateway    = ["DeleteInternetGateway", "AttachInternetGateway", "DetachInternetGateway"]
    route-table         = ["DeleteRouteTable", "AssociateRouteTable", "DisassociateRouteTable", "ReplaceRouteTableAssociation", "CreateRoute", "ReplaceRoute", "DeleteRoute"]
    security-group      = ["DeleteSecurityGroup", "AuthorizeSecurityGroupIngress", "AuthorizeSecurityGroupEgress", "RevokeSecurityGroupIngress", "RevokeSecurityGroupEgress", "ModifySecurityGroupRules"]
    security-group-rule = ["ModifySecurityGroupRules"]
    launch-template     = ["CreateLaunchTemplateVersion", "DeleteLaunchTemplate", "ModifyLaunchTemplate"]
    instance            = ["TerminateInstances", "StartInstances", "StopInstances", "ModifyInstanceAttribute", "ModifyInstanceMetadataOptions", "ModifyInstanceCreditSpecification"]
    volume              = ["ModifyVolume"]
  }
  ec2_tag_types = concat(keys(local.ec2_create), ["security-group-rule", "instance", "volume"])
  apply_ec2 = concat(
    [for resource, actions in local.ec2_create : {
      Effect = "Allow", Action = formatlist("ec2:%s", actions), Resource = "${local.ec2}:${resource}/*", Condition = local.request_tag
    }],
    [for resource, actions in local.ec2_mutate : {
      Effect = "Allow", Action = formatlist("ec2:%s", actions), Resource = "${local.ec2}:${resource}/*", Condition = local.ec2_tagged
    }],
    [
      {
        Effect = "Allow", Resource = "${local.ec2}:vpc/*", Condition = local.ec2_tagged
        Action = ["ec2:CreateSubnet", "ec2:CreateRouteTable", "ec2:CreateSecurityGroup", "ec2:AttachInternetGateway", "ec2:DetachInternetGateway"]
      },
      {
        Effect    = "Allow", Action = ["ec2:AuthorizeSecurityGroupIngress", "ec2:AuthorizeSecurityGroupEgress"], Resource = "${local.ec2}:security-group-rule/*"
        Condition = local.request_tag
      },
      {
        Effect    = "Allow", Action = "ec2:CreateTags", Resource = [for resource in local.ec2_tag_types : "${local.ec2}:${resource}/*"]
        Condition = { StringEquals = { "ec2:CreateAction" = concat(flatten(values(local.ec2_create)), ["AuthorizeSecurityGroupIngress", "AuthorizeSecurityGroupEgress", "RunInstances"]) } }
      },
      {
        Effect    = "Allow", Action = ["ec2:CreateTags", "ec2:DeleteTags"], Resource = [for resource in local.ec2_tag_types : "${local.ec2}:${resource}/*"]
        Condition = merge(local.ec2_tagged, { "ForAllValues:StringNotEquals" = { "aws:TagKeys" = ["Project"] } })
      },
      {
        Effect = "Allow", Action = "ec2:RunInstances", Resource = "${local.ec2}:instance/*"
        Condition = { StringEquals = merge(local.request_tag.StringEquals, {
          "ec2:InstanceType" = ["t3.medium", "t3a.medium"], "ec2:MetadataHttpTokens" = "required"
        }) }
      },
      {
        Effect    = "Allow", Action = "ec2:RunInstances", Resource = "${local.ec2}:volume/*"
        Condition = { StringEquals = merge(local.request_tag.StringEquals, { "ec2:VolumeType" = "gp3" }), Bool = { "ec2:Encrypted" = "true" }, NumericEquals = { "ec2:VolumeSize" = 30 } }
      },
      {
        Effect    = "Allow", Action = "ec2:RunInstances", Resource = "arn:aws:ec2:${var.region}::image/ami-*"
        Condition = { StringEquals = { "aws:ResourceAccount" = "099720109477" } }
      },
      {
        Effect    = "Allow", Action = "ec2:RunInstances", Resource = [for type in ["subnet", "security-group", "launch-template"] : "${local.ec2}:${type}/*"]
        Condition = local.ec2_tagged
      },
      { Effect = "Allow", Action = "ec2:RunInstances", Resource = "${local.ec2}:network-interface/*" }
    ]
  )
  apply_iam = flatten([for node in local.nodes : [
    {
      Effect    = "Allow", Action = "iam:CreateRole", Resource = "${local.runtime_path}/${local.prefix}-${node}"
      Condition = { StringEquals = merge(local.request_tag.StringEquals, { "iam:PermissionsBoundary" = "${local.policy_path}/node-${node}" }) }
    },
    {
      Effect    = "Allow", Action = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"], Resource = "${local.runtime_path}/${local.prefix}-${node}"
      Condition = { ArnEquals = { "iam:PolicyARN" = "${local.policy_path}/node-${node}" } }
    },
    {
      Effect   = "Allow", Action = ["iam:DeleteRole", "iam:ListInstanceProfilesForRole", "iam:UpdateAssumeRolePolicy", "iam:TagRole", "iam:UntagRole"]
      Resource = "${local.runtime_path}/${local.prefix}-${node}"
    },
    {
      Effect    = "Allow", Action = "iam:PassRole", Resource = "${local.runtime_path}/${local.prefix}-${node}"
      Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
    },
    {
      Effect = "Allow", Action = [
        "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:TagInstanceProfile",
        "iam:UntagInstanceProfile", "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile"
      ], Resource = "${local.profile_path}/${local.prefix}-${node}"
    }
  ]])
  apply_services = [
    { Effect = "Allow", Action = "s3:PutObject", Resource = local.state_arns },
    { Effect = "Allow", Action = "s3:GetObject", Resource = local.plan_arn },
    { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = local.bundle_arn },
    { Effect = "Allow", Action = "autoscaling:CreateAutoScalingGroup", Resource = local.asg, Condition = local.request_tag },
    {
      Effect = "Allow", Resource = local.asg, Condition = local.tagged
      Action = ["autoscaling:UpdateAutoScalingGroup", "autoscaling:DeleteAutoScalingGroup",
        "autoscaling:StartInstanceRefresh", "autoscaling:CancelInstanceRefresh",
      "autoscaling:CreateOrUpdateTags", "autoscaling:DeleteTags"]
    },
    { Effect = "Allow", Action = "ssm:SendCommand", Resource = local.document },
    {
      Effect    = "Allow", Action = "ssm:SendCommand", Resource = "${local.ec2}:instance/*"
      Condition = { StringEquals = { "ssm:resourceTag/Project" = local.prefix, "ssm:resourceTag/Node" = "master" } }
    },
    {
      Effect    = "Allow", Action = ["ssm:DescribeInstanceInformation", "ssm:GetCommandInvocation"], Resource = "*"
      Condition = { StringEquals = { "aws:RequestedRegion" = var.region } }
    },
    { Effect = "Allow", Action = "ssm:DeleteParameter", Resource = local.token }
  ]
  github_permissions = {
    plan = concat(local.discovery, [
      { Effect = "Allow", Action = "s3:PutObject", Resource = local.plan_arn },
      { Effect = "Allow", Action = "s3:PutObject", Resource = local.state_arns }
    ])
    apply = concat(local.discovery, local.apply_ec2)
  }
}

resource "aws_iam_role_policy" "github" {
  for_each = local.github_permissions
  name     = "project-scope"
  role     = aws_iam_role.github[each.key].id
  policy   = jsonencode({ Version = "2012-10-17", Statement = each.value })
}

resource "aws_iam_policy" "deployment_operations" {
  name = "${local.deploy_env}-operations"
  path = "/k3s-challenge-admin/"
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = concat(local.apply_iam, local.apply_services)
  })
}

resource "aws_iam_role_policy_attachment" "deployment_operations" {
  role       = aws_iam_role.github["apply"].name
  policy_arn = aws_iam_policy.deployment_operations.arn
}
