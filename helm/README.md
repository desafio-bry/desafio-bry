# Helm e manifests

O job `install-services` executa depois de `apply-workers` e da confirmação de pelo menos três workers Ready. Ele chama o master por SSM e instala os charts com versões fixas.

| Pasta | Conteúdo |
| --- | --- |
| `application/` | Deployment, Service e Ingress do `jwilder/whoami` |
| `traefik/` | Controller com host ports 80/443 no master e métricas Prometheus |
| `rancher/` | Valores do chart Rancher e Ingress |
| `monitoring/` | kube-prometheus-stack, Ingress Grafana e dashboard Four Golden Signals |
| `termination-handler/` | Valores do AWS Node Termination Handler em modo IMDS para Spot |
| `shared/` | Namespaces, ClusterIssuer e certificado SAN compartilhado |

Versões fixas: AWS Node Termination Handler 0.27.6 (aplicação 1.25.6); Traefik 42.4.3; cert-manager v1.21.3; Reflector 10.0.79; kube-prometheus-stack 92.10.0; Rancher 2.15.3.

O handler usa IMDSv2 em cada nó para observar interrupção Spot, evento de manutenção e recomendação de rebalanceamento; ele cordona e drena quando esses avisos chegam. O ASG com Capacity Rebalancing repõe capacidade, mas uma falha sem aviso ainda depende da detecção de nó NotReady e não garante zero downtime. O master tem uma política IAM adicional só para autenticar o chart OCI público; execute `aws-node-termination-handler-iam.txt` antes da próxima instalação.

A versão 1.25.6 do handler é a mais recente fixada aqui; a matriz publicada pelo projeto testa até Kubernetes 1.32, enquanto este cluster usa K3s 1.34. O chart declara Kubernetes >=1.16, mas a compatibilidade com 1.34 deve ser confirmada acompanhando os pods e eventos do handler na primeira implantação.

O Prometheus é fixado ao master On-Demand para evitar que uma perda de worker deixe o pod StatefulSet antigo em `Terminating`. O armazenamento Prometheus continua efêmero.

O ClusterIssuer cria um único certificado Let's Encrypt para os três nomes. O Secret é refletido para os namespaces dos Ingresses. O certificado e a chave são armazenados no objeto privado `certificates/<environment>/desafio-bry-tls.json` do bucket do projeto com SSE-S3. O master consulta esse objeto antes de solicitar a emissão e um timer o atualiza a cada seis horas, incluindo após renovações do cert-manager.

Não remova o Secret `cert-manager/desafio-bry-tls`, o backup S3 nem o Secret de conta ACME durante uma reconvergência. O cert-manager reutiliza um certificado válido; as renovações normais são automáticas.
