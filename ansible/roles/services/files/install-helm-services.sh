#!/bin/bash
set -euo pipefail
umask 077
cd "$K3S_BOOTSTRAP_BUNDLE"
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

helm_version=3.17.3
helm_dir=$(mktemp -d)
trap 'rm -rf -- "$helm_dir"' EXIT
if ! command -v helm >/dev/null || [[ "$(helm version --template '{{.Version}}')" != "v$helm_version" ]]; then
  curl -fsSL "https://get.helm.sh/helm-v${helm_version}-linux-amd64.tar.gz" -o "$helm_dir/helm.tgz"
  curl -fsSL "https://get.helm.sh/helm-v${helm_version}-linux-amd64.tar.gz.sha256sum" -o "$helm_dir/helm.sha256"
  expected_checksum=$(awk '{print $1}' "$helm_dir/helm.sha256")
  printf '%s  %s\n' "$expected_checksum" "$helm_dir/helm.tgz" | sha256sum --check --status
  tar -xzf "$helm_dir/helm.tgz" -C "$helm_dir"
  install -m 0755 "$helm_dir/linux-amd64/helm" /usr/local/bin/helm
fi

aws ecr-public get-login-password --region us-east-1 | \
  helm registry login --username AWS --password-stdin public.ecr.aws
helm upgrade --install aws-node-termination-handler \
  oci://public.ecr.aws/aws-ec2/helm/aws-node-termination-handler \
  --version 0.27.6 --namespace kube-system \
  --values helm/termination-handler/values.yaml --wait --timeout 10m

kubectl_cmd=(/usr/local/bin/k3s kubectl)
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version v1.21.3 --namespace cert-manager --create-namespace \
  --set crds.enabled=true --wait --timeout 10m

certificate_key="certificates/$K3S_BOOTSTRAP_ENVIRONMENT/desafio-bry-tls.json"
certificate_restore=$(mktemp)
certificate_error=$(mktemp)
if ! "${kubectl_cmd[@]}" get secret desafio-bry-tls -n cert-manager >/dev/null 2>&1; then
  existing_certificate=$(aws s3api list-objects-v2 --bucket "$K3S_BOOTSTRAP_BUCKET" \
    --prefix "$certificate_key" --max-keys 1 --query 'Contents[0].Key' --output text)
  if [[ "$existing_certificate" == "$certificate_key" ]]; then
    if ! aws s3api get-object --bucket "$K3S_BOOTSTRAP_BUCKET" --key "$certificate_key" \
      "$certificate_restore" >/dev/null 2>"$certificate_error"; then
      cat "$certificate_error" >&2
      rm -f -- "$certificate_restore" "$certificate_error"
      exit 1
    fi
    "${kubectl_cmd[@]}" apply -f "$certificate_restore"
    echo "Restored the existing TLS certificate from the private S3 backup"
  else
    echo "No existing TLS backup; cert-manager will request the initial certificate"
  fi
fi
rm -f -- "$certificate_restore" "$certificate_error"

helm repo add traefik https://traefik.github.io/charts --force-update
helm upgrade --install traefik traefik/traefik --version 42.4.3 \
  --namespace traefik --create-namespace --values helm/traefik/values.yaml \
  --set metrics.prometheus.serviceMonitor.enabled=false --wait --timeout 10m
helm upgrade --install reflector oci://ghcr.io/emberstack/helm-charts/reflector \
  --version 10.0.79 --namespace reflector --create-namespace --wait --timeout 10m

"${kubectl_cmd[@]}" apply -f helm/shared/namespaces.yaml
"${kubectl_cmd[@]}" wait --for=condition=Available deployment/cert-manager -n cert-manager --timeout=5m
"${kubectl_cmd[@]}" wait --for=condition=Available deployment/reflector -n reflector --timeout=5m
"${kubectl_cmd[@]}" apply -f helm/shared/cluster-issuer-certificate.yaml
"${kubectl_cmd[@]}" wait --for=condition=Ready certificate/desafio-bry-public -n cert-manager --timeout=20m

backup_script=/usr/local/sbin/k3s-certificate-backup
cat > "$backup_script" <<BACKUP
#!/bin/bash
set -euo pipefail
umask 077
temporary=\$(mktemp)
existing=\$(mktemp)
error=\$(mktemp)
trap 'rm -f -- "\$temporary" "\$existing" "\$error"' EXIT
/usr/local/bin/k3s kubectl get secret desafio-bry-tls -n cert-manager -o json | \
  /usr/bin/python3 -c 'import json,sys; s=json.load(sys.stdin); print(json.dumps({"apiVersion":"v1","kind":"Secret","metadata":{"name":"desafio-bry-tls","namespace":"cert-manager","annotations":s.get("metadata",{}).get("annotations",{})},"type":"kubernetes.io/tls","data":s["data"]},sort_keys=True))' > "\$temporary"
if aws s3api get-object --bucket "$K3S_BOOTSTRAP_BUCKET" --key "$certificate_key" "\$existing" >/dev/null 2>"\$error"; then
  if cmp -s "\$temporary" "\$existing"; then exit 0; fi
elif ! grep -Eq 'NoSuchKey|Not Found|404' "\$error"; then
  cat "\$error" >&2
  exit 1
fi
aws s3api put-object --bucket "$K3S_BOOTSTRAP_BUCKET" \\
  --key "$certificate_key" --body "\$temporary" --server-side-encryption AES256 >/dev/null
BACKUP
chmod 0700 "$backup_script"
cat > /etc/systemd/system/k3s-certificate-backup.service <<UNIT
[Unit]
Description=Back up the cert-manager TLS secret to the private project S3 bucket
After=k3s-server.service

[Service]
Type=oneshot
Environment=AWS_DEFAULT_REGION=$K3S_BOOTSTRAP_REGION
ExecStart=/usr/local/sbin/k3s-certificate-backup
UNIT
cat > /etc/systemd/system/k3s-certificate-backup.timer <<'UNIT'
[Unit]
Description=Refresh the private TLS certificate backup

[Timer]
OnBootSec=15m
OnUnitActiveSec=6h
Persistent=true
Unit=k3s-certificate-backup.service

[Install]
WantedBy=timers.target
UNIT
chmod 0644 /etc/systemd/system/k3s-certificate-backup.service /etc/systemd/system/k3s-certificate-backup.timer
systemctl daemon-reload
systemctl enable --now k3s-certificate-backup.timer
"$backup_script"

for namespace in application cattle-system monitoring; do
  for attempt in $(seq 1 60); do
    if "${kubectl_cmd[@]}" get secret desafio-bry-tls -n "$namespace" >/dev/null 2>&1; then
      break
    fi
    if [[ "$attempt" -eq 60 ]]; then
      echo "TLS secret was not reflected into namespace $namespace" >&2
      exit 1
    fi
    sleep 5
  done
done

secret_dir=/etc/k3s-bootstrap/services
install -d -m 0700 "$secret_dir"
for secret in rancher-bootstrap-password grafana-admin-password; do
  if [[ ! -s "$secret_dir/$secret" ]]; then
    openssl rand -hex 24 > "$secret_dir/$secret"
    chmod 0600 "$secret_dir/$secret"
  fi
done
"${kubectl_cmd[@]}" create secret generic grafana-admin -n monitoring \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(cat "$secret_dir/grafana-admin-password")" \
  --dry-run=client -o yaml | "${kubectl_cmd[@]}" apply -f -

"${kubectl_cmd[@]}" apply -f helm/application/deployment.yaml
"${kubectl_cmd[@]}" apply -f helm/application/service.yaml
"${kubectl_cmd[@]}" rollout status deployment/whoami -n application --timeout=5m

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version 92.10.0 --namespace monitoring --create-namespace \
  --values helm/monitoring/values.yaml --wait --timeout 15m
helm upgrade --install traefik traefik/traefik --version 42.4.3 \
  --namespace traefik --create-namespace --values helm/traefik/values.yaml \
  --wait --timeout 10m
"${kubectl_cmd[@]}" apply -f helm/monitoring/whoami-golden-signals-dashboard.yaml

helm repo add rancher-stable https://releases.rancher.com/server-charts/stable --force-update
"${kubectl_cmd[@]}" create namespace cattle-system --dry-run=client -o yaml | "${kubectl_cmd[@]}" apply -f -
values_file=$(mktemp)
trap 'rm -rf -- "$helm_dir"; rm -f -- "$values_file"' EXIT
cat > "$values_file" <<VALUES
hostname: desafio-bry-rancher.duckdns.org
replicas: 1
bootstrapPassword: "$(cat "$secret_dir/rancher-bootstrap-password")"
ingress:
  enabled: false
VALUES
helm upgrade --install rancher rancher-stable/rancher \
  --version 2.15.3 --namespace cattle-system --create-namespace \
  --values helm/rancher/values.yaml --values "$values_file" --wait --timeout 20m

"${kubectl_cmd[@]}" apply -f helm/application/ingress.yaml
"${kubectl_cmd[@]}" apply -f helm/monitoring/ingress.yaml
"${kubectl_cmd[@]}" apply -f helm/rancher/ingress.yaml
"${kubectl_cmd[@]}" rollout status deployment/kube-prometheus-stack-grafana -n monitoring --timeout=10m
"${kubectl_cmd[@]}" rollout status deployment/rancher -n cattle-system --timeout=20m
echo SERVICES_APPLIED
