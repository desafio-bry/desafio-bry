resource "aws_ssm_document" "master" {
  name            = "${local.prefix}-master"
  document_type   = "Command"
  document_format = "JSON"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Configure or verify the K3s master using a verified project bundle."
    parameters = {
      operation = { type = "String", allowedValues = ["master", "verify"], interpolationType = "ENV_VAR" }
      digest    = { type = "String", allowedPattern = "^[a-f0-9]{64}$", interpolationType = "ENV_VAR" }
      nodes     = { type = "String", default = "none", allowedPattern = "^(none|i-[0-9a-f]{8,17}(,i-[0-9a-f]{8,17}){0,8})$", interpolationType = "ENV_VAR" }
    }
    mainSteps = [{
      name   = "RunPinnedBundle"
      action = "aws:runShellScript"
      inputs = {
        timeoutSeconds = "1200"
        runCommand = [
          "set -eu",
          "umask 077",
          "launcher=$(mktemp)",
          "trap 'rm -f -- \"$launcher\"' EXIT",
          "base64 -d > \"$launcher\" <<'K3S_LAUNCHER'\n${filebase64("${path.module}/../../workflows/scripts/fetch-bundle.sh")}\nK3S_LAUNCHER",
          "bash \"$launcher\" \"$SSM_operation\" '${var.bucket}' '${var.region}' \"$SSM_digest\" \"$SSM_nodes\" '${var.environment}'"
        ]
      }
    }]
  })
  depends_on = [aws_iam_policy.node]
}
