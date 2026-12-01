# Contexto para retomada — 30/11/2026

## Infraestrutura AWS

- Conta: `668721779305`, região `us-east-1`.
- Master K3s: `i-09635a7d750c231c3`.
- Os workers são Spot, em ASG com `min=3`, `desired=3`, `max=4`, `price-capacity-optimized` e Capacity Rebalancing.
- O master usa role `k3s-challenge-master` e policy/boundary `arn:aws:iam::668721779305:policy/k3s-challenge-admin/node-master`.
- Certificado SAN Let's Encrypt dos três domínios já foi emitido e está Ready; existe backup em S3. Evitar apagar o Secret, a conta ACME e o backup. Não se espera nova emissão nas reconvergências normais.

## Última falha e ação já feita

O job `install-services` falhou antes de instalar o chart do AWS Node Termination Handler, porque a role master não tinha `ecr-public:GetAuthorizationToken`. A saída foi:

```text
AccessDeniedException ... not authorized to perform: ecr-public:GetAuthorizationToken
```

O usuário executou no CloudShell o conteúdo de `aws-node-termination-handler-iam.txt`. A policy foi atualizada com sucesso para a versão `v4`; backup local do CloudShell: `/home/cloudshell-user/k3s-nth-policy.oYmFrX`.

Próxima ação: repetir `workflows/scripts/deploy.sh services` para confirmar autenticação OCI e prosseguir a instalação. O job anterior parou na autenticação do ECR Public; não chegou às etapas de cert-manager nem solicitou novo certificado.

## Alterações locais preparadas, ainda não confirmadas pelo usuário nem aplicadas na AWS

- `workflows/scripts/bundle.py`: suporte a bundles `all` e `worker`.
- `workflows/scripts/deploy.sh`: gera e publica ambos; worker Terraform recebe digest reduzido e verificação/serviços continuam recebendo bundle completo.
- `.github/workflows/create.yml`: passa os dois digests aos jobs corretos.
- `helm/termination-handler/values.yaml` e `ansible/roles/services/files/install-helm-services.sh`: adiciona AWS Node Termination Handler por Helm OCI, versão de chart `0.27.6` / app `1.25.6`, modo IMDS, interrupção Spot e draining em rebalanceamento.
- `aws-node-termination-handler-iam.txt`: comando CloudShell já executado com sucesso pelo usuário.
- `helm/monitoring/values.yaml`: neste momento fixa Prometheus no master On-Demand com toleration para o taint control-plane. O usuário questionou se isso sobrecarrega o master; reconhecemos que pode. Antes do merge, decidir se reverter essa fixação e manter Prometheus nos workers, apoiado por NTH, encerramento curto e procedimento para pods órfãos.
- README raiz e `helm/README.md` atualizados.
- `destravar-prometheus.txt`: comando SSM para remoção forçada do antigo Prometheus pod preso em worker EC2 terminado. Usar somente se ele continuar bloqueando o StatefulSet.
- `diagnostico-install-services.txt`: diagnósticos CloudShell preparados/atualizados durante investigação.

## Observações importantes para amanhã

- A troca para o digest separado de worker pode causar um refresh único do ASG na primeira aplicação, porque muda o `user_data` do Launch Template. Depois disso, mudanças só em Helm/dashboard/serviços não devem mudar esse digest nem refreshar os workers.
- Resolver/encerrar uma execução SSM antiga antes de lançar outro `install-services`; não executar comandos de instalação em paralelo.
- NTH usa chart OCI do ECR Public; a permissão IAM recém-atualizada precisa estar propagada antes do retry. O script usa `set -euo pipefail`, portanto erro de AWS CLI na pipeline de login deve encerrar a instalação mesmo se Helm imprimir `Login Succeeded` por credencial em cache.
- O projeto K3s está em versão `1.34`. A matriz upstream do NTH `1.25.6` consultada durante a preparação lista testes até K8s `1.32`; observar eventos/logs no primeiro deploy e confirmar compatibilidade efetiva.
- Em Spot, NTH trata avisos prévios e Capacity Rebalancing repõe capacidade. Falhas sem aviso continuam podendo produzir indisponibilidade temporária. A aplicação whoami usa Deployment com réplicas; Prometheus é StatefulSet de uma réplica e seu armazenamento atual é efêmero.
- Não foram executados testes de implementação. `git diff --check` foi executado sem erros.

## Arquivos alterados na sessão

Modificados: `.github/workflows/create.yml`, `README.md`, `ansible/roles/services/files/install-helm-services.sh`, `helm/README.md`, `helm/monitoring/values.yaml`, `workflows/scripts/bundle.py`, `workflows/scripts/deploy.sh`, `diagnostico-install-services.txt`.

Novos: `aws-node-termination-handler-iam.txt`, `destravar-prometheus.txt`, `helm/termination-handler/values.yaml`, este arquivo.
