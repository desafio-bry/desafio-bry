variable "environment" {
  type = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,23}$", var.environment))
    error_message = "Supply the environment slug from pipeline.yaml."
  }
}

variable "master_ip" {
  type = string
  validation {
    condition     = can(cidrnetmask("${var.master_ip}/32"))
    error_message = "Specify the private IPv4 of the master."
  }
}

variable "subnet_id" {
  type = string
  validation {
    condition     = can(regex("^subnet-[a-f0-9]+$", var.subnet_id))
    error_message = "Specify the subnet ID from the base state."
  }
}

variable "security_group_id" {
  type = string
  validation {
    condition     = can(regex("^sg-[a-f0-9]+$", var.security_group_id))
    error_message = "Specify the worker security group ID from the base state."
  }
}

variable "instance_profile_arn" {
  type = string
  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:instance-profile/k3s-challenge/runtime/k3s-challenge-worker$", var.instance_profile_arn))
    error_message = "Specify the worker instance profile ARN from the base state."
  }
}

variable "bundle_sha" {
  type = string
  validation {
    condition     = can(regex("^[a-f0-9]{64}$", var.bundle_sha))
    error_message = "Specify the SHA-256 of the immutable bundle."
  }
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

resource "aws_launch_template" "workers" {
  name                   = "k3s-challenge-workers"
  image_id               = data.aws_ami.ubuntu.id
  instance_type          = "t3.medium"
  update_default_version = false
  tags                   = { Stack = "workers" }
  user_data = base64encode(templatefile("${path.module}/worker-init.sh.tftpl", {
    launcher    = file("${path.module}/../../../workflows/scripts/fetch-bundle.sh")
    bucket      = var.bucket
    region      = var.region
    sha         = var.bundle_sha
    master      = var.master_ip
    environment = var.environment
  }))

  iam_instance_profile {
    arn = var.instance_profile_arn
  }

  network_interfaces {
    device_index                = 0
    associate_public_ip_address = true
    delete_on_termination       = true
    security_groups             = [var.security_group_id]
  }

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_endpoint               = "enabled"
    instance_metadata_tags      = "disabled"
  }

  credit_specification {
    cpu_credits = "standard"
  }

  block_device_mappings {
    device_name = data.aws_ami.ubuntu.root_device_name
    ebs {
      encrypted             = true
      volume_type           = "gp3"
      volume_size           = 30
      delete_on_termination = true
    }
  }

  dynamic "tag_specifications" {
    for_each = toset(["instance", "volume"])
    content {
      resource_type = tag_specifications.key
      tags = {
        Project = "k3s-challenge"
        Name    = "k3s-challenge-worker"
        Stack   = "workers"
        Node    = "worker"
      }
    }
  }
}

resource "aws_autoscaling_group" "workers" {
  name                      = "k3s-challenge-workers"
  min_size                  = 3
  max_size                  = 4
  desired_capacity          = 3
  capacity_rebalance        = true
  vpc_zone_identifier       = [var.subnet_id]
  wait_for_capacity_timeout = "0"
  health_check_type         = "EC2"

  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "price-capacity-optimized"
    }
    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.workers.id
        version            = tostring(aws_launch_template.workers.latest_version)
      }
      dynamic "override" {
        for_each = ["t3.medium", "t3a.medium"]
        content {
          instance_type = override.value
        }
      }
    }
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 66
      max_healthy_percentage = 134
      instance_warmup        = 180
      skip_matching          = true
    }
  }

  dynamic "tag" {
    for_each = { Project = "k3s-challenge", Name = "k3s-challenge-worker", Stack = "workers", Node = "worker" }
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }
  }

  timeouts {
    delete = "25m"
  }
}
