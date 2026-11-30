variable "availability_zone" {
  type = string
}

variable "vpc_cidr" {
  type = string
  validation {
    condition     = can(cidrnetmask(var.vpc_cidr))
    error_message = "Use an IPv4 VPC CIDR."
  }
}

variable "subnet_cidr" {
  type = string
  validation {
    condition     = can(cidrnetmask(var.subnet_cidr))
    error_message = "Use an IPv4 subnet CIDR."
  }
}

variable "admin_cidr" {
  type     = string
  nullable = true
  default  = null
  validation {
    condition     = var.admin_cidr == null ? true : try(tonumber(split("/", var.admin_cidr)[1]) > 0 && cidrnetmask(var.admin_cidr) != "", false)
    error_message = "Set admin_cidr to null or to a restricted IPv4 CIDR."
  }
}

variable "master_type" {
  type = string
  validation {
    condition     = contains(["t3.medium", "t3a.medium"], var.master_type)
    error_message = "Master must use t3.medium or t3a.medium."
  }
}

locals {
  prefix          = "k3s-challenge"
  nodes           = toset(["master", "worker"])
  security_groups = local.nodes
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

resource "aws_vpc" "cluster" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.prefix, Stack = "base" }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.cluster.id
  cidr_block              = var.subnet_cidr
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = true
  tags                    = { Name = "${local.prefix}-public", Stack = "base" }

  lifecycle {
    precondition {
      condition     = can(regex("^${var.region}[a-z]$", var.availability_zone))
      error_message = "Use a standard AZ in the configured region."
    }
  }
}

resource "aws_internet_gateway" "public" {
  vpc_id = aws_vpc.cluster.id
  tags   = { Name = local.prefix, Stack = "base" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.cluster.id
  tags   = { Name = "${local.prefix}-public", Stack = "base" }
}

resource "aws_route" "internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.public.id
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "node" {
  for_each    = local.security_groups
  name        = "${local.prefix}-${each.key}"
  description = "K3s ${each.key}"
  vpc_id      = aws_vpc.cluster.id
  tags        = { Name = "${local.prefix}-${each.key}", Stack = "base" }
}

locals {
  all_nodes = local.nodes
  sg_pairs = {
    for pair in setproduct(local.all_nodes, local.all_nodes) :
    "${pair[0]}-${pair[1]}" => { from = pair[0], to = pair[1] }
  }
  internal = merge(
    { for key, pair in local.sg_pairs : "vxlan-${key}" => merge(pair, { protocol = "udp", port = 8472 }) },
    { for key, pair in local.sg_pairs : "kubelet-${key}" => merge(pair, { protocol = "tcp", port = 10250 }) },
    { api = { from = "worker", to = "master", protocol = "tcp", port = 6443 } }
  )
}

resource "aws_vpc_security_group_ingress_rule" "internal" {
  for_each                     = local.internal
  security_group_id            = aws_security_group.node[each.value.to].id
  referenced_security_group_id = aws_security_group.node[each.value.from].id
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.port
  to_port                      = each.value.port
  tags                         = { Stack = "base" }
}

resource "aws_vpc_security_group_egress_rule" "internal" {
  for_each                     = local.internal
  security_group_id            = aws_security_group.node[each.value.from].id
  referenced_security_group_id = aws_security_group.node[each.value.to].id
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.port
  to_port                      = each.value.port
  tags                         = { Stack = "base" }
}

resource "aws_vpc_security_group_egress_rule" "https" {
  for_each          = local.nodes
  security_group_id = aws_security_group.node[each.key].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS egress for required node services and downloads"
  tags              = { Stack = "base" }
}

resource "aws_vpc_security_group_egress_rule" "http01_self_check" {
  for_each          = local.nodes
  security_group_id = aws_security_group.node[each.key].id
  cidr_ipv4         = "${aws_instance.master.public_ip}/32"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  description       = "HTTP-01 self-check to the master public endpoint"
  tags              = { Stack = "base" }
}

resource "aws_vpc_security_group_ingress_rule" "admin" {
  count             = var.admin_cidr == null ? 0 : 1
  security_group_id = aws_security_group.node["master"].id
  cidr_ipv4         = var.admin_cidr
  ip_protocol       = "tcp"
  from_port         = 6443
  to_port           = 6443
  tags              = { Stack = "base" }
}

resource "aws_vpc_security_group_ingress_rule" "public_web" {
  for_each          = toset(["80", "443"])
  security_group_id = aws_security_group.node["master"].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
  description       = "Public HTTP(S) ingress to the Traefik controller on the master"
  tags              = { Stack = "base" }
}

resource "aws_iam_role" "node" {
  for_each             = local.nodes
  name                 = "${local.prefix}-${each.key}"
  path                 = "/k3s-challenge/runtime/"
  permissions_boundary = "arn:aws:iam::${var.account_id}:policy/k3s-challenge-admin/node-${each.key}"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ec2.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each   = local.nodes
  role       = aws_iam_role.node[each.key].name
  policy_arn = aws_iam_role.node[each.key].permissions_boundary
}

resource "aws_iam_instance_profile" "node" {
  for_each   = local.nodes
  name       = "${local.prefix}-${each.key}"
  path       = "/k3s-challenge/runtime/"
  role       = aws_iam_role.node[each.key].name
  depends_on = [aws_iam_role_policy_attachment.node]
}

resource "aws_instance" "master" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.master_type
  subnet_id                   = aws_subnet.public.id
  vpc_security_group_ids      = [aws_security_group.node["master"].id]
  associate_public_ip_address = true
  iam_instance_profile        = aws_iam_instance_profile.node["master"].name
  user_data                   = file("${path.module}/master-init.sh")
  user_data_replace_on_change = true
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_endpoint               = "enabled"
    instance_metadata_tags      = "disabled"
  }
  credit_specification {
    cpu_credits = "standard"
  }
  root_block_device {
    encrypted             = true
    volume_type           = "gp3"
    volume_size           = 30
    delete_on_termination = true
  }
  volume_tags = { Name = "${local.prefix}-master", Project = local.prefix, Stack = "base" }
  tags        = { Name = "${local.prefix}-master", Stack = "base", Node = "master" }
  depends_on  = [aws_route.internet, aws_route_table_association.public, aws_vpc_security_group_egress_rule.https]
  lifecycle {
    ignore_changes = [ami]
  }
}

output "master_id" {
  value = aws_instance.master.id
}

output "master_ip" {
  value = aws_instance.master.private_ip
}

output "master_public_ip" {
  value = aws_instance.master.public_ip
}

output "worker_subnet_id" {
  value = aws_subnet.public.id
}

output "worker_sg_id" {
  value = aws_security_group.node["worker"].id
}

output "worker_profile" {
  value = aws_iam_instance_profile.node["worker"].arn
}
