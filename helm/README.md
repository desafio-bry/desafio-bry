# Helm e manifests

O job `install-services` executa depois de `apply-workers` e da confirmação de pelo menos três workers Ready. Ele chama o master por SSM e instala os charts com versões fixas.

| Pasta | Conteúdo |
| --- | --- |
| `application/` | Deployment, Service e Ingress do `jwilder/whoami` |
| `traefik/` | Controller com host ports 80/443 no master e métricas Prometheus |
| `rancher/` | Valores do chart Rancher e Ingress |
| `monitoring/` | kube-prometheus-stack, Ingress Grafana e dashboard Four Golden Signals |
| `shared/` | Namespaces, ClusterIssuer e certificado SAN compartilhado |

Versões fixas: Traefik 42.4.3; cert-manager v1.21.3; Reflector 10.0.79; kube-prometheus-stack 92.10.0; Rancher 2.15.3.

O ClusterIssuer cria um único certificado Let's Encrypt para os três nomes. O Secret é refletido para os namespaces dos Ingresses. O certificado e a chave são armazenados no objeto privado `certificates/<environment>/desafio-bry-tls.json` do bucket do projeto com SSE-S3. O master consulta esse objeto antes de solicitar a emissão e um timer o atualiza a cada seis horas, incluindo após renovações do cert-manager.

Não remova o Secret `cert-manager/desafio-bry-tls`, o backup S3 nem o Secret de conta ACME durante uma reconvergência. O cert-manager reutiliza um certificado válido; as renovações normais são automáticas.
