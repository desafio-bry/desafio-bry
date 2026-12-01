#!/bin/bash
set -euo pipefail
shopt -s inherit_errexit
umask 077
cd "$(dirname "$0")/../.."
operation=$1
phase=${2:-base}
case "$phase" in base|workers) ;; *) exit 2 ;; esac
[[ "$(git rev-parse HEAD)" == "$GITHUB_SHA" ]]
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
python3 workflows/scripts/config.py > "$work/config.json"
config() { jq -r "$1" "$work/config.json"; }
bucket=$(config .backend_bucket)
environment=$(config .environment)
prefix=$(config .prefix)
region=$(config .region)
destroy=$(config .destroy)
export AWS_PAGER="" TF_IN_AUTOMATION=true TF_INPUT=false TF_WORKSPACE=default
[[ "$(aws sts get-caller-identity --query Account --output text)" == "$(config .account_id)" ]]

tf() { terraform -chdir="terraform/environment/$phase" "$@"; }
message() { printf '%s\n' "$*" | tee -a "$GITHUB_STEP_SUMMARY"; }
init() {
  local key="state/$environment/$phase.tfstate" objects history work_empty
  objects=$(aws s3api list-objects-v2 --bucket "$bucket" --prefix "$key" --output json)
  if ! jq -e --arg key "$key" 'any(.Contents[]?; .Key == $key)' <<< "$objects" >/dev/null; then
    history=$(aws s3api list-object-versions --bucket "$bucket" --prefix "$key" --output json)
    if jq -e --arg key "$key" 'any((.Versions // []) + (.DeleteMarkers // [])[]; .Key == $key)' <<< "$history" >/dev/null; then
      message "State $key tem histórico. Recupere a versão anterior, não inicialize um state vazio."
      exit 1
    fi
    tf init -no-color -backend=false -lockfile=readonly
    tf validate -no-color
    work_empty="$work/empty-$phase.tfstate"
    jq -n --arg lineage "$(python3 -c 'import uuid; print(uuid.uuid4())')" \
      '{version:4, terraform_version:"1.13.5", serial:0, lineage:$lineage, outputs:{}, resources:[]}' > "$work_empty"
    python3 workflows/scripts/guard-state.py "$phase" "$work_empty"
    if ! aws s3api put-object --bucket "$bucket" --key "$key" --body "$work_empty" --if-none-match '*' >/dev/null 2>"$work/state-create-error"; then
      if ! grep -q '(PreconditionFailed)' "$work/state-create-error"; then
        cat "$work/state-create-error" >&2
        return 1
      fi
    fi
    message "State $key inicializado ou criado por execução concorrente."
  fi
  cat > "$work/backend-$phase.hcl" <<BACKEND
bucket              = "$bucket"
region              = "$region"
key                 = "$key"
encrypt             = true
use_lockfile        = true
allowed_account_ids = ["$(config .account_id)"]
BACKEND
  tf init -no-color -reconfigure -lockfile=readonly -backend-config="$work/backend-$phase.hcl"
  tf validate -no-color
}
base_outputs() {
  local phase=base
  init >&2
  tf output -json
}
autoscaling_group() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$prefix-workers" --output json
}
require_no_asg() {
  local groups active_workers
  groups=$(autoscaling_group)
  if ! jq -e '.AutoScalingGroups | length == 0' <<< "$groups" >/dev/null; then
    message "O ASG de workers ainda existe. Conclua a fase workers antes de destruir ou recriar o master."
    exit 1
  fi
  active_workers=$(aws ec2 describe-instances --filters "Name=tag:Project,Values=$prefix" \
    "Name=tag:Node,Values=worker" "Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped" \
    --query 'length(Reservations)' --output text)
  if [[ "$active_workers" != 0 ]]; then
    message "Ainda existem EC2 de workers. Aguarde a terminação ou investigue instâncias órfãs."
    exit 1
  fi
}
bundles() {
  python3 workflows/scripts/bundle.py "$work/config.json" "$work/bundle.tgz" all
  digest=$(sha256sum "$work/bundle.tgz" | cut -d ' ' -f 1)
  python3 workflows/scripts/bundle.py "$work/config.json" "$work/worker-bundle.tgz" worker
  worker_digest=$(sha256sum "$work/worker-bundle.tgz" | cut -d ' ' -f 1)
}
upload_bundle() {
  local bundle_file=$1 bundle_digest=$2 key="bundles/$environment/$2.tgz"
  if aws s3api put-object --bucket "$bucket" --key "$key" --body "$bundle_file" --if-none-match '*' \
    > /dev/null 2>"$work/upload-error"; then
    return
  fi
  if ! grep -q '(PreconditionFailed)' "$work/upload-error"; then
    cat "$work/upload-error" >&2
    return 1
  fi
  aws s3api get-object --bucket "$bucket" --key "$key" "$work/existing-$bundle_digest.tgz" >/dev/null
  printf '%s  %s\n' "$bundle_digest" "$work/existing-$bundle_digest.tgz" | sha256sum --check --status
}
check_inventory() {
  tf state pull > "$work/state.json"
  python3 workflows/scripts/guard-state.py "$phase" "$work/state.json"
}
review_saved_plan() {
  tf show -json "$work/approved.tfplan" | jq '
    [.resource_changes[]? | select(.change.actions != ["no-op"] and .mode == "managed") |
      {address, actions: .change.actions}]
  ' > "$work/changes.json"
  if [[ "$phase" == base && "$destroy" == false ]]; then
    if jq -e 'any(.[]; .address == "aws_instance.master" and (.actions | index("delete") != null))' "$work/changes.json" >/dev/null; then
      message "Substituição do master bloqueada. Siga o procedimento de recuperação no README."
      exit 1
    fi
    if jq -e 'any(.[]; .address == "aws_instance.master" and (.actions | index("create") != null))' "$work/changes.json" >/dev/null; then
      require_no_asg
    fi
  fi
}
plan() {
  init
  check_inventory
  local args=() exit_code=0 key plan_digest
  if [[ "$destroy" == true ]]; then
    args+=(-destroy)
    [[ "$phase" == workers ]] || require_no_asg
  fi
  if [[ "$phase" == base ]]; then
    jq '{region, account_id, bucket: .backend_bucket, availability_zone, master_type} + .network' \
      "$work/config.json" > "$work/variables.json"
  else
    if [[ "$destroy" == false ]]; then
      digest=${WORKER_BUNDLE_DIGEST:-${BUNDLE_DIGEST:-}}
      [[ "$digest" =~ ^[0-9a-f]{64}$ ]]
      base_outputs > "$work/base.json"
    else
      digest=$(printf "%064d" 0)
      # Destroy uses existing resource IDs in its own state. These inputs satisfy
      # the variable schema even when the base has already been removed.
      jq -n --arg account "$(config .account_id)" '{
        master_ip: {value: "192.0.2.1"}, worker_subnet_id: {value: "subnet-00000000000000000"},
        worker_sg_id: {value: "sg-00000000000000000"},
        worker_profile: {value: ("arn:aws:iam::" + $account + ":instance-profile/k3s-challenge/runtime/k3s-challenge-worker")}
      }' > "$work/base.json"
    fi
    jq --arg digest "$digest" --slurpfile base "$work/base.json" '
      {region, account_id, bucket: .backend_bucket, environment, bundle_sha: $digest} +
      ($base[0] | {master_ip: .master_ip.value, subnet_id: .worker_subnet_id.value,
        security_group_id: .worker_sg_id.value, instance_profile_arn: .worker_profile.value})
    ' "$work/config.json" > "$work/variables.json"
  fi
  cp "$work/variables.json" "$work/variables.tfvars.json"
  tf plan -no-color -lock-timeout=2m -detailed-exitcode -out="$work/approved.tfplan" \
    -var-file="$work/variables.tfvars.json" "${args[@]}" >"$work/plan-output" || exit_code=$?
  case "$exit_code" in
    0)
      message "### $phase — sem mudanças ($GITHUB_SHA)"
      echo 'changes=false' >> "$GITHUB_OUTPUT"
      return
      ;;
    2) ;;
    *) message "### $phase — falha no plan (exit $exit_code)"; exit 1 ;;
  esac
  review_saved_plan
  message "### $phase — mudanças para revisão ($GITHUB_SHA, destroy=$destroy)"
  jq -r '.[] | "- `\(.address)` — \(.actions | join(" + "))"' "$work/changes.json" >> "$GITHUB_STEP_SUMMARY"
  key="plans/$environment/$GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT/$GITHUB_SHA/$phase.tfplan"
  plan_digest=$(sha256sum "$work/approved.tfplan" | cut -d ' ' -f 1)
  aws s3api put-object --bucket "$bucket" --key "$key" --body "$work/approved.tfplan" --if-none-match '*' >/dev/null
  printf 'changes=true\nkey=%s\ndigest=%s\n' "$key" "$plan_digest" >> "$GITHUB_OUTPUT"
}
apply_saved() {
  [[ "$PLAN_CHANGED" == true ]] || return 0
  [[ "$PLAN_KEY" =~ ^plans/$environment/$GITHUB_RUN_ID/[0-9]+/$GITHUB_SHA/$phase\.tfplan$ ]]
  [[ "$PLAN_DIGEST" =~ ^[0-9a-f]{64}$ ]]
  aws s3api get-object --bucket "$bucket" --key "$PLAN_KEY" "$work/approved.tfplan" >/dev/null
  printf '%s  %s\n' "$PLAN_DIGEST" "$work/approved.tfplan" | sha256sum --check --status
  check_inventory
  review_saved_plan
  if ! tf apply -no-color -lock-timeout=2m "$work/approved.tfplan" 2>&1 | tee "$work/apply-output"; then
    message "Apply de $phase falhou. Se o plano expirou ou ficou obsoleto, gere um novo plan e aguarde nova aprovação."
    return 1
  fi
  message "Apply aprovado de $phase concluído."
}
wait_ssm() {
  local status agent attempt
  for ((attempt=1; attempt<=40; attempt++)); do
    status=$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$master" \
      --query 'InstanceInformationList[0]' --output json)
    if [[ "$(jq -r '.PingStatus' <<< "$status")" == Online ]]; then
      agent=$(jq -r '.AgentVersion' <<< "$status")
      if [[ ! "$agent" =~ ^[0-9]+(\.[0-9]+){3}$ || "$(printf '%s\n' 3.3.2746.0 "$agent" | sort -V | head -n 1)" != 3.3.2746.0 ]]; then
        message "SSM Agent $agent não atende à versão mínima 3.3.2746.0."
        return 1
      fi
      return 0
    fi
    sleep 15
  done
  message "Master $master fora do SSM após 10 min. Consulte cloud-init, IMDSv2, perfil IAM e saída HTTPS."
  return 1
}
run_command() {
  local action=$1 nodes=$2 id result status parameters poll started_at=$SECONDS elapsed_minutes
  parameters=$(jq -nc --arg digest "$digest" --arg op "$action" --arg nodes "$nodes" \
    '{digest:[$digest], operation:[$op], nodes:[$nodes]}')
  id=$(aws ssm send-command --document-name "$prefix-master" --instance-ids "$master" \
    --parameters "$parameters" --timeout-seconds 90 --query Command.CommandId --output text) || return 1
  echo "SSM $action — comando $id na instância $master" >&2
  for ((poll=1; poll<=400; poll++)); do
    if result=$(aws ssm get-command-invocation --command-id "$id" --instance-id "$master" \
      --query Status --output text 2>"$work/ssm-error"); then
      status=$result
      case "$status" in
        Success) return 0 ;;
        Pending|InProgress|Delayed|Cancelling)
          if (( poll % 6 == 0 )); then
            elapsed_minutes=$(((SECONDS - started_at) / 60))
            echo "SSM $action — $status após ${elapsed_minutes} min; aguardando o comando $id na instância $master." >&2
          fi
          ;;
        Failed)
          local invocation
          invocation=$(aws ssm get-command-invocation --command-id "$id" --instance-id "$master" --output json)
          echo "SSM $id — $(jq -r '.StatusDetails // .Status' <<< "$invocation")" >&2
          echo "SSM stdout (últimas 120 linhas):" >&2
          jq -r '.StandardOutputContent // ""' <<< "$invocation" | tail -n 120 >&2
          echo "SSM stderr (últimas 120 linhas):" >&2
          jq -r '.StandardErrorContent // ""' <<< "$invocation" | tail -n 120 >&2
          return 3
          ;;
        *) echo "SSM $id — $status" >&2; return 1 ;;
      esac
    elif ! grep -q '(InvocationDoesNotExist)' "$work/ssm-error"; then
      cat "$work/ssm-error" >&2
      return 1
    fi
    sleep 10
  done
  echo "Tempo limite aguardando o comando SSM $id" >&2
  return 1
}
delete_token() {
  if ! aws ssm delete-parameter --name "/$prefix/agent-token" 2>"$work/delete-error"; then
    if ! grep -q '(ParameterNotFound)' "$work/delete-error"; then
      cat "$work/delete-error" >&2
      return 1
    fi
  fi
  message "Parâmetro SecureString do projeto removido ou já ausente."
}
verify_workers() {
  local groups ids rc refresh attempt
  master=$(base_outputs | jq -er '.master_id.value')
  digest=$BUNDLE_DIGEST
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]]
  for ((attempt=1; attempt<=50; attempt++)); do
    groups=$(autoscaling_group)
    [[ "$(jq '.AutoScalingGroups | length' <<< "$groups")" == 1 ]]
    refresh=$(aws autoscaling describe-instance-refreshes --auto-scaling-group-name "$prefix-workers" \
      --no-paginate --max-records 1 --query 'InstanceRefreshes[0].Status' --output text)
    case "$refresh" in Failed|Cancelled|RollbackFailed|RollbackSuccessful)
      message "O último instance refresh terminou com status $refresh. Consulte o histórico do ASG $prefix-workers."
      return 1
    esac
    ids=$(jq -r '
      .AutoScalingGroups[0] | .MixedInstancesPolicy.LaunchTemplate.LaunchTemplateSpecification.Version as $version |
      [.Instances[] | select(.LifecycleState == "InService" and .HealthStatus == "Healthy" and
        .LaunchTemplate.Version == $version) | .InstanceId] | join(",")
    ' <<< "$groups")
    if [[ "$refresh" == None || "$refresh" == Successful ]]; then
      if [[ "${ids//[^,]/}" == *,*,* ]]; then
        rc=0
        run_command verify "$master,$ids" || rc=$?
        case "$rc" in
          0) message "Master saudável e pelo menos três workers da versão ativa estão Ready."; return ;;
          3) ;;
          *) return "$rc" ;;
        esac
      fi
    fi
    sleep 20
  done
  message "Três workers Ready não foram confirmados. Verifique capacidade Spot, instance refresh e k3s-bootstrap.service."
  aws autoscaling describe-scaling-activities --auto-scaling-group-name "$prefix-workers" \
    --no-paginate --max-records 5 --query 'Activities[].StatusCode' --output text
  return 1
}

case "$operation" in
  plan) plan ;;
  services)
    [[ "$destroy" == false ]]
    [[ "$(config .stages.rancher)" == true || "$(config .stages.monitoring)" == true || "$(config .stages.application)" == true ]]
    [[ -n "${DUCKDNS_TOKEN:-}" ]] || { message "Secret DUCKDNS_TOKEN ausente no Environment k3s-challenge-lab."; exit 1; }
    [[ "${BUNDLE_DIGEST:-}" =~ ^[0-9a-f]{64}$ ]]
    outputs=$(base_outputs)
    master=$(jq -er '.master_id.value' <<< "$outputs")
    public_ip=$(jq -er '.master_public_ip.value' <<< "$outputs")
    digest=$BUNDLE_DIGEST
    python3 workflows/scripts/update-duckdns.py "$public_ip"
    python3 - "$public_ip" <<'PY'
import socket
import sys
import time

expected = sys.argv[1]
domains = (
    "desafio-bry.duckdns.org",
    "desafio-bry-rancher.duckdns.org",
    "desafio-bry-grafana.duckdns.org",
)
for attempt in range(60):
    try:
        if all(expected in {item[4][0] for item in socket.getaddrinfo(name, 443, type=socket.SOCK_STREAM)} for name in domains):
            break
    except OSError:
        pass
    if attempt == 59:
        raise SystemExit("DuckDNS records did not resolve to the master public IP within five minutes")
    time.sleep(5)
PY
    wait_ssm
    run_command services none || { message "A instalação Helm falhou. Consulte a saída do comando SSM."; exit 1; }
    message "Aplicação: https://desafio-bry.duckdns.org"
    message "Rancher: https://desafio-bry-rancher.duckdns.org"
    message "Grafana: https://desafio-bry-grafana.duckdns.org"
    ;;
  deploy)
    init
    if [[ "$destroy" == true ]]; then
      if [[ "$phase" == base ]]; then require_no_asg; fi
      apply_saved
      if [[ "$phase" == base ]]; then delete_token; fi
    elif [[ "$phase" == base ]]; then
      apply_saved
      if [[ "$(config .stages.master)" == true ]]; then
        master=$(tf output -raw master_id)
        bundles
        upload_bundle "$work/bundle.tgz" "$digest"
        upload_bundle "$work/worker-bundle.tgz" "$worker_digest"
        wait_ssm
        if ! run_command master none; then
          message "Ansible do master falhou. Consulte o ID do comando SSM acima. Workers não serão ativados."
          exit 1
        fi
        printf 'bundle=%s\n' "$digest" >> "$GITHUB_OUTPUT"
        printf 'worker_bundle=%s\n' "$worker_digest" >> "$GITHUB_OUTPUT"
        message "Master saudável e publicação do token confirmada pela execução local."
      fi
    else
      apply_saved
      verify_workers
    fi
    ;;
  *) exit 2 ;;
esac
