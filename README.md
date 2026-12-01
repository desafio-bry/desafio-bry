# Plataforma AWS e K3s — Desafio Bry

## 1. Sobre o projeto

Este projeto automatiza a criação e operação de uma plataforma Kubernetes leve na AWS. Terraform provisiona rede, master On-Demand e workers Spot; Ansible instala e configura K3s; Helm instala aplicação, ingress, certificados, monitoramento e Rancher. GitHub Actions coordena planos e deploys com OIDC, aprovações e execução via AWS Systems Manager, sem SSH nem access keys guardadas no repositório.

O objetivo foi combinar custo controlado, segurança por escopo e capacidade de reconstrução. Workers Spot reduzem custos; o AWS Node Termination Handler ajuda a drenar pods antes de interrupções avisadas. Um backup privado e versionado do certificado TLS permite reconstruir o master sem solicitar um certificado novo a cada criação.

| Camada | Implementação | Responsabilidade |
| --- | --- | --- |
| Infraestrutura | Terraform, AWS VPC, EC2 e ASG | Rede, master On-Demand e workers Spot |
| Configuração | Ansible | Instalação e convergência de K3s e serviços |
| Entrega | GitHub Actions, OIDC, Terraform plans e SSM | Deploy aprovado sem credenciais persistentes ou SSH |
| Kubernetes | K3s `v1.34.13+k3s1` | Orquestração dos workloads |
| Ingress e TLS | Traefik, DuckDNS e cert-manager | HTTPS para aplicação, Rancher e Grafana |
| Observabilidade | Prometheus e Grafana | Métricas de tráfego, latência, erros e saturação |
| Gestão | Rancher | Administração do cluster |
| Interrupções Spot | AWS Node Termination Handler | Avisos e drenagem dos nós |

O master é `t3.medium` On-Demand. O ASG tem `min=3`, `desired=3`, `max=4`, tipos `t3.medium`/`t3a.medium` Spot, `price-capacity-optimized` e Capacity Rebalancing. O cluster usa uma AZ, portanto é um laboratório, não um plano de controle de alta disponibilidade.

Rancher está funcionando, o dashboard do Grafana está funcional e o fluxo da flag `destroy` foi validado.

## 2. Preparação necessária antes do primeiro deploy

O bootstrap da conta AWS é administrativo e não é criado por Terraform neste repositório. Use uma sessão administrativa temporária, revise nomes e escopos e não armazene credenciais AWS no GitHub ou nos arquivos do projeto.

Os valores de conta, região, AZ, bucket, ambiente e estágios ficam em [pipeline.yaml](pipeline.yaml). Os padrões deste laboratório são `us-east-1`, AZ `us-east-1a`, prefixo `k3s-challenge`, ambiente `lab` e bucket `k3s-challenge-668721779305-iac`. Alterar esses valores exige atualizar conjuntamente AWS, policies, workflows e manifesto.

### AWS: bucket, state e artefatos

Crie o bucket S3 na região configurada com Block Public Access completo, Object Ownership `Bucket owner enforced`, versionamento, SSE-S3 padrão e política que negue transporte sem TLS. Configure retenção para plans e versões antigas de plans; não expire states nem o backup TLS.

O projeto usa `state/lab/base.tfstate`, `state/lab/workers.tfstate`, prefixos `plans/` e `bundles/` e o objeto `certificates/lab/desafio-bry-tls.json`. O backend usa locking. Inicialize states apenas se ainda não existirem; não crie states vazios nem sobrescreva histórico.

### AWS: OIDC e roles de CI

Configure o provedor OIDC do GitHub Actions com URL `https://token.actions.githubusercontent.com` e audience `sts.amazonaws.com`. Crie roles sob `/k3s-challenge/admin/`:

| Finalidade | Role ARN (forma) |
| --- | --- |
| Plan e geração do plano | `arn:aws:iam::<account_id>:role/k3s-challenge/admin/lab-plan` |
| Apply do plano aprovado | `arn:aws:iam::<account_id>:role/k3s-challenge/admin/lab-apply` |

A trust policy deve aceitar somente estes subjects, com audience `sts.amazonaws.com`:

| Role | Subject OIDC |
| --- | --- |
| `lab-plan` | `repo:desafio-bry@362324446/desafio-bry@1475557344:ref:refs/heads/main` |
| `lab-apply` | `repo:desafio-bry@362324446/desafio-bry@1475557344:environment:k3s-challenge-lab` |

Restrinja plan à descoberta/leitura necessária, leitura de states/locks e gravação de plans. Restrinja apply a state/locks, plans, bundles, recursos EC2/ASG do projeto, IAM runtime conforme policies fixas, parâmetro SSM exato e comandos ao documento/master. Use `Resource: "*"` só nas APIs que não oferecem escopo por ARN, com condições de região e tags quando suportadas.

Proteja `main` com PR e revisão. Crie o GitHub Environment **`k3s-challenge-lab`**, habilite Required reviewers e Prevent self-review, permita deploy somente a partir de `main` e cadastre nele o secret `DUCKDNS_TOKEN`. A aprovação é necessária para os jobs de apply. Confira se o plano GitHub oferece essas proteções. Não cadastre access keys.

### AWS: roles dos nós e documento SSM

Crie roles e instance profiles sob `/k3s-challenge/runtime/`: `k3s-challenge-master` e `k3s-challenge-worker`. Crie policies `node-master` e `node-worker` sob `/k3s-challenge-admin/`; use cada uma como permissions boundary e policy de identidade anexada.

- **Master:** SSM Agent/`ssmmessages`, leitura de bundles, publicação de `/k3s-challenge/agent-token`, acesso ao objeto TLS exato e autenticação ECR Public para o chart NTH.
- **Worker:** leitura dos bundles e de `/k3s-challenge/agent-token`; sem acesso ao certificado.

O master precisa de `ecr-public:GetAuthorizationToken` e `sts:GetServiceBearerToken`. Para STS use `Null` para permitir chamadas quando `sts:AWSServiceName` estiver ausente. O ECR Public atualmente não envia essa chave; `StringEquals` com `ecr-public.amazonaws.com` bloqueia o login. Essa configuração foi aplicada e validada nesta conta.

Limite `s3:ListBucket` ao prefixo `certificates/lab/desafio-bry-tls.json` e `s3:GetObject`/`s3:PutObject` ao objeto correspondente. O token de agentes é SecureString Standard com `aws/ssm`; não inclua o valor em Terraform, outputs ou logs.

Crie o SSM Command Document `k3s-challenge-master` com operações `master`, `verify` e `services`, parâmetros para operação/digest SHA-256/nós, timeout de 3600 segundos e versão default compatível com `services`. O launcher deve usar `workflows/scripts/fetch-bundle.sh` para buscar e validar o bundle antes de executar `support/on-node.sh`. Garanta também `AWSServiceRoleForAutoScaling` e, quando exigida, `AWSServiceRoleForEC2Spot`.

## 3. Como operar e acessar o cluster

### Fluxo da pipeline

O workflow [delivery.yml](.github/workflows/delivery.yml) roda em push para `main` e valida manifesto, Terraform, shell, Python e sintaxe Ansible. O booleano `destroy` em [pipeline.yaml](pipeline.yaml) seleciona o fluxo:

- `destroy: false`: cria/converge base e master, planeja/aplica workers, verifica os nós e instala serviços;
- `destroy: true`: planeja e remove workers primeiro, depois a base em outro apply aprovado. Bucket, state e recursos administrativos de bootstrap permanecem.

Confira a flag antes de cada merge. O comportamento de criação e destruição foi validado.

Os plans são salvos no S3 e o apply executa exatamente o plano aprovado, conferindo digest e vínculo à execução. O master recebe um bundle imutável completo; workers recebem bundle reduzido. A aprovação do Environment continua necessária mesmo sem mudanças Terraform, pois há convergência de configuração.

Após o master, a pipeline planeja workers. O ASG mantém três instâncias desejadas; o job verifica `/readyz`, master Ready e pelo menos três workers da versão ativa em Ready. Só depois `install-services` atualiza DuckDNS, confere o certificado e executa os charts via SSM. Não inicie outro `install-services` enquanto uma execução SSM anterior estiver ativa.

### O que roda no cluster

- **K3s:** Kubernetes leve; master On-Demand e workers Spot.
- **AWS Node Termination Handler:** DaemonSet em IMDS mode para avisos de interrupção/rebalanceamento e drenagem. O ASG repõe capacidade; interrupções sem aviso ainda podem causar indisponibilidade temporária.
- **Traefik:** Ingress para HTTP/HTTPS.
- **cert-manager:** certificado SAN por HTTP-01, com backup privado e versionado no S3 para sobreviver à reconstrução do master.
- **Whoami:** aplicação demonstrativa com Deployment e Service.
- **Prometheus/Grafana:** métricas Kubernetes e métricas de requests/latência do Traefik. O dashboard `Whoami · Four Golden Signals` mostra requests/s, p50/p95/p99, taxa 5xx e CPU/memória.
- **Rancher:** administração do cluster. A startup probe permite cerca de cinco minutos para o primeiro boot.

Prometheus tem uma réplica e armazenamento efêmero; métricas podem se perder na recriação do pod/master. Grafana também não tem persistência habilitada. O cluster é single-AZ e tem master único: adequado a laboratório/demonstração, não a alta disponibilidade de produção.

### Links dos serviços

- Aplicação: [https://desafio-bry.duckdns.org](https://desafio-bry.duckdns.org)
- Rancher: [https://desafio-bry-rancher.duckdns.org](https://desafio-bry-rancher.duckdns.org)
- Grafana: [https://desafio-bry-grafana.duckdns.org](https://desafio-bry-grafana.duckdns.org)

### Usuário e recuperação das senhas

O usuário inicial padrão é `admin` nos painéis. No master, consulte as senhas armazenadas em arquivos root-only:

```bash
echo "Senha inicial do Rancher:"
sudo tr -d '\r\n' < /etc/k3s-bootstrap/services/rancher-bootstrap-password
echo

echo "Senha do Grafana:"
sudo tr -d '\r\n' < /etc/k3s-bootstrap/services/grafana-admin-password
echo
```

O arquivo Rancher contém a senha de bootstrap; se a senha admin foi alterada pela interface, o arquivo não acompanha a alteração. A senha do Grafana é gerada no master e usada para montar o Secret Kubernetes. O instalador usa `--from-literal` para não incluir a quebra de linha final do arquivo.

Mantenha credenciais fora do Git e não as cole em logs/chats. Os arquivos ficam no disco local do master; se a instância for substituída, preserve as credenciais em armazenamento seguro ou use as novas credenciais da reconstrução.

## Custos e limites

Os principais componentes cobrados são EC2, EBS, IPv4 público, tráfego quando aplicável, requests/armazenamento S3 e minutos do GitHub Actions conforme o plano. Spot reduz custo, mas não garante capacidade. Master único, AZ única e métricas efêmeras são trade-offs conscientes do laboratório.

## Validação local

```bash
terraform fmt -check -recursive terraform
for root in terraform/environment/{base,workers}; do
  terraform -chdir="$root" init -backend=false -lockfile=readonly
  terraform -chdir="$root" validate
done
actionlint .github/workflows/*.yml
find workflows terraform ansible -name '*.sh' -exec bash -n {} \;
python3 workflows/scripts/config.py
```

Referências: [OIDC do GitHub com AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws), [K3s — requisitos de rede](https://docs.k3s.io/installation/requirements), [K3s — backup e restauração](https://docs.k3s.io/datastore/backup-restore), [AWS ECR Public — autenticação](https://docs.aws.amazon.com/AmazonECRPublic/latest/APIReference/API_GetAuthorizationToken.html).
