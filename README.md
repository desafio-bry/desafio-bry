# AWS e K3s com Terraform, Ansible e GitHub Actions

Projeto para a conta `668721779305`, inicialmente em `us-east-1a`. O [pipeline.yaml](pipeline.yaml) é a fonte de configuração do ambiente. Os recursos gerenciados que aceitam tags recebem `Project=k3s-challenge`.

| Caminho | Responsabilidade |
| --- | --- |
| `terraform/bootstrap/` | Bucket, OIDC, roles da CI, policies fixas dos nós e documento SSM |
| `terraform/environment/base/` | Rede, security groups, IAM de runtime e master On-Demand |
| `terraform/environment/workers/` | Launch Template e ASG Spot |
| `ansible/` | Convergência local do K3s e publicação, leitura e verificação do token |
| `workflows/scripts/` | Validação, proteção de state, planos, bundles e Run Command |
| `.github/workflows/` | Entrypoint em push para main e orquestração reutilizável |
| `helm/` | Quatro etapas futuras, explicitamente desabilitadas |

## Preparação administrativa

Use uma sessão temporária de operador na conta indicada. As instruções desta seção criam recursos quando executadas como operador autorizado. Versões fixas iniciais: Terraform 1.13.5, provider AWS 6.27.0, PyYAML 6.0.3, Ansible Core 2.19.10 e K3s v1.34.13+k3s1. Use Python 3.12+, AWS CLI v2 com suporte a `s3api put-object --if-none-match` e `jq`.

1. Confira conta, região, AZ e nome globalmente único do bucket no manifesto. O projeto usa nomes fixos de ASG, roles e parâmetro e opera um ambiente por conta. Alterar ambiente, região ou bucket após o primeiro deploy exige migração coordenada.
2. Confira se já existe o OIDC provider para `https://token.actions.githubusercontent.com` com audience `sts.amazonaws.com`. Se existir, passe `-var=existing_oidc_provider=true` ao plano administrativo. Se faltar `AWSServiceRoleForAutoScaling`, passe `-var=create_autoscaling_service_role=true` e preserve esse valor nas futuras operações desse state. A service-linked role do Auto Scaling pode criar `AWSServiceRoleForEC2Spot` quando necessário. [Service-linked roles do Auto Scaling](https://docs.aws.amazon.com/autoscaling/ec2/userguide/autoscaling-service-linked-role.html)
3. O repositório `desafio-bry/desafio-bry` emite subjects imutáveis com owner ID `362324446` e repository ID `1475557344`. O Terraform usa esses IDs por padrão. Se o remoto mudar, confira o subject emitido e informe `-var=github_subject_repo=OWNER@OWNER-ID/REPO@REPO-ID`. Repositórios criados após 15 de julho de 2026 e os que optaram pelo formato imutável emitem IDs no subject. Guarde opções administrativas persistentes em arquivo privado. [Referência OIDC do GitHub](https://docs.github.com/en/actions/reference/security/oidc)

### Backend S3

Execute a partir da raiz. Os valores comuns são gerados do manifesto.

```bash
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install 'PyYAML==6.0.3'
bootstrap_work=$(mktemp -d)
chmod 700 "$bootstrap_work"
python3 workflows/scripts/config.py bootstrap > "$bootstrap_work/bootstrap.tfvars.json"
terraform -chdir=terraform/bootstrap init -lockfile=readonly
terraform -chdir=terraform/bootstrap validate
terraform -chdir=terraform/bootstrap plan \
  -var-file="$bootstrap_work/bootstrap.tfvars.json" \
  -out="$bootstrap_work/bootstrap.tfplan"
# Inclua as opções administrativas aplicáveis no plan.
# Após revisar o plano administrativo:
terraform -chdir=terraform/bootstrap apply "$bootstrap_work/bootstrap.tfplan"
terraform -chdir=terraform/bootstrap output -raw deploy_role_arn
```

Após habilitar o versionamento pela primeira vez, aguarde a propagação indicada pelo S3 antes de gravar. A inicialização dos states ocorre automaticamente no primeiro plan de cada fase. A role de plan consulta histórico de versões e inventário AWS, e só cria um state vazio com `PutObject If-None-Match: *` quando não existe state nem histórico e não encontra recursos órfãos. Histórico, inventário existente ou falha de permissão interrompem o job e exigem recuperação. Essa gravação inicial é limitada às duas chaves exatas do ambiente. O S3 pode devolver 403 para uma chave inexistente quando `ListBucket` sem prefixo é vedado, por isso a pipeline verifica cada chave sob o prefixo autorizado. As chaves estáveis iniciais são `state/lab/base.tfstate` e `state/lab/workers.tfstate`, com locks `.tflock` nativos e workspace Terraform `default`. O bucket tem acesso público bloqueado, versão, SSE-S3 e política TLS. [Backend S3 e locking](https://developer.hashicorp.com/terraform/language/backend/s3) · [HeadObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html) · [Versionamento S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/manage-versioning-examples.html)

O bootstrap começa com state local. Preserve uma cópia criptografada, de acesso administrativo, de `terraform/bootstrap/terraform.tfstate` e das opções administrativas. Para migrá-lo, adicione `backend "s3" {}` no bloco Terraform desse root em uma cópia operacional de bootstrap. Execute `terraform -chdir=terraform/bootstrap init -migrate-state -backend-config=/caminho/privado/backend.hcl` com `bucket`, `region`, `key = "admin/bootstrap.tfstate"`, `use_lockfile = true` e `encrypt = true` no arquivo. Credenciais temporárias ficam na sessão. Confira a migração e preserve a configuração do backend e o acesso administrativo a `admin/`. O bucket tem `prevent_destroy`. [Migração do backend](https://developer.hashicorp.com/terraform/cli/commands/init)

### GitHub Environment e OIDC

Crie o Environment **`k3s-challenge-lab`** antes do primeiro merge, configure **Required reviewers**, habilite **Prevent self-review**, desative bypass administrativo quando disponível e autorize somente a branch `main` nas deployment branches. Os ARNs das roles são montados pelo workflow a partir da conta e do Environment, portanto não é necessário cadastrar secrets ou access keys no GitHub. A declaração `environment` no YAML não cria a aprovação.

Required reviewers está disponível em repositórios públicos nos planos atuais. Em Free, Pro e Team essa regra é restrita a repositórios públicos. Para privados ou internos, confirme a disponibilidade na sua configuração Enterprise antes de habilitar o deploy. Use branch protection ou ruleset para exigir PR e revisão em `main` e impedir push direto e bypass. O workflow dispara em push para main e não provisiona em PR. [GitHub Environments e disponibilidade](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments)

A trust exige audience `sts.amazonaws.com` e subject exato. Subjects no formato baseado em nomes:

| Role | Subject OIDC |
| --- | --- |
| `k3s-challenge-lab-plan` | `repo:desafio-bry@362324446/desafio-bry@1475557344:ref:refs/heads/main` |
| `k3s-challenge-lab-apply` | `repo:desafio-bry@362324446/desafio-bry@1475557344:environment:k3s-challenge-lab` |

O contexto vinculado ao Environment depende da restrição de branch configurada no GitHub. Os jobs usam OIDC e checkout pelo SHA do evento. As actions externas estão fixadas por commits verificáveis. O job chamador apenas repassa a permissão OIDC ao workflow reutilizável. [OIDC na AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)

### Ajustes de IAM

O workspace inicial não continha inline policy nem README de permissões. As [policies independentes](terraform/bootstrap/permissions.tf) e os [boundaries de runtime](terraform/bootstrap/identity.tf) são gerados pelo bootstrap. A sessão administrativa precisa gerir o bucket e controles associados, o OIDC provider se novo, as roles/policies nomeadas, o documento SSM e a service-linked role opcional. O job de plan requer inventário de leitura, histórico de versões e gravação inicial condicional apenas nas duas chaves de state do ambiente.

| Identidade | Escopo |
| --- | --- |
| Plan | Descoberta regional EC2/ASG, leitura IAM dos dois perfis e roles, leitura dos dois states, locks e gravação de plano no prefixo dedicado |
| Apply | Escrita de state e locks, leitura de plano, leitura/publicação de bundle, gestão do EC2 por condições de tag, ASG nomeado, IAM dos dois nós com policies fixas, comando SSM do projeto no master e remoção do parâmetro exato |
| Master | SSM Agent via `ssmmessages`, leitura de bundles e `PutParameter` no parâmetro exato |
| Worker | Leitura de bundles e `GetParameter` no parâmetro exato |

As APIs sem escopo IAM por ARN usam `Resource: "*"` com região quando aplicável. IDs de recursos gerados exigem padrões por tipo, conta e região, com condições de tag onde a API oferece esse contexto. As EC2 só acessam o prefixo de bundles. A CI consulta status do Run Command e registra IDs para diagnóstico. [Autorização EC2](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonec2.html) · [Autorização SSM](https://docs.aws.amazon.com/service-authorization/latest/reference/list_ssm.html)

O token `/k3s-challenge/agent-token` é SecureString Standard com `aws/ssm`. O Parameter Store chama KMS Encrypt e Decrypt. Com a chave padrão não se adicionam grants IAM KMS separados. A autorização para obter o segredo depende do escopo das operações SSM, inclusive para outras roles da conta. Uma mudança futura para chave própria exigiria `kms:Encrypt` para master e `kms:Decrypt` para worker no ARN exato, além da key policy. O token fica fora de Terraform, logs e outputs. [SecureString e KMS](https://docs.aws.amazon.com/systems-manager/latest/userguide/secure-string-parameter-kms-encryption.html)

## Criação e convergência

1. Com `destroy: false`, faça merge em main. A pipeline valida manifesto, Terraform e Ansible. A concurrency por Environment abrange o workflow de deploy inteiro e não cancela a execução em andamento. O GitHub pode substituir uma execução pendente por outra.
2. O plano da base usa backend remoto, locking e `-detailed-exitcode`. Código 0 pula o apply, código 1 falha e código 2 apresenta endereços e ações para revisão. O apply precisa do Environment aprovado e executa o plano binário salvo, conferindo o SHA-256 e o vínculo com commit, execução, tentativa e fase. Os planos ficam no S3 privado em `plans/` com expiração diária e limpeza diária de versões anteriores. A expiração S3 é assíncrona. Se o plano expirar ou ficar obsoleto, gere outro plano e obtenha nova aprovação.
3. O job aprovado também converge o master quando o plano está vazio. Publica bundle imutável em `bundles/lab/<sha256>.tgz`. O cloud-init instala/habilita o SSM Agent quando necessário. O job exige Agent Online e versão mínima 3.3.2746.0 para parâmetros do documento via ambiente. O Ansible local verifica IMDSv2, instala o K3s com o checksum da release, mantém um segredo separado para agentes, confirma `/readyz` e publica o token. A reconvergência pode gravar nova versão do parâmetro com o mesmo token. [SSM no Ubuntu](https://docs.aws.amazon.com/systems-manager/latest/userguide/agent-install-ubuntu-64-snap.html) · [Parâmetros de documentos SSM](https://docs.aws.amazon.com/systems-manager/latest/userguide/documents-schemas-features.html) · [Tokens K3s](https://docs.k3s.io/cli/token)
4. Só então o workflow planeja workers, usando outputs da base e o digest publicado. Mudanças exigem aprovação própria. Min/desired são 3 e max é 4. O Launch Template usa versão numérica explícita. Seu user data ativa o bootstrap systemd com bundle fixo. Reposições Spot recuperam o token localmente, aguardam a API privada e tentam buscar um token atualizado se o start falhar. As tentativas são limitadas. O bootstrap local volta a convergir no reboot e pode ser reexecutado pelo operador via unidade `k3s-bootstrap.service` com o mesmo bundle. Alterações do template disparam instance refresh.
5. O job de workers verifica `/readyz`, master Ready e pelo menos três workers Ready do ASG na versão ativa. Nós antigos do Kubernetes ficam fora da contagem. Os jobs de runtime mantêm a aprovação mesmo quando o Terraform não tem mudanças.

## Destroy

Altere `destroy: true` por PR. A pipeline planeja a remoção de ASG e Launch Template e pede aprovação se houver mudanças. Após confirmar que o ASG e suas EC2 terminaram, planeja e remove a base em outro job aprovado. Esse último job apaga explicitamente o SecureString, inclusive quando o plano base está vazio. Só `ParameterNotFound` representa limpeza concluída. Falhas de acesso ou credenciais interrompem a execução. A flag permanece ativa nos merges seguintes até voltar a `false`.

Persistem bucket, histórico de states, bundles, OIDC, roles da CI, documento SSM e recursos administrativos. Os planos expiram. Os discos e dados locais são descartados com as EC2. Helm permanece desabilitado.

### Recuperação

- **State ausente ou inconsistente.** Suspenda os merges de entrega. Confira bucket, região, chaves e locks e compare a última versão íntegra do S3 com o inventário. Restaure essa versão administrativamente, com jobs parados, ou revise imports individuais com endereço e ID confirmados. Gere novo plano. O guard usa tags e nomes conhecidos. Recursos que perderam ambos podem exigir auditoria manual. Só use force-unlock após confirmar que o dono do lock não está operando.
- **Master.** A convergência bloqueia substituir o master e criar outro enquanto houver ASG ou EC2 de workers. A AMI do master fica estável após a primeira criação. Para reconstrução descartável, faça backup, finalize o destroy aprovado e depois restaure `destroy: false`. Para preservar dados, salve SQLite, o token do servidor e o segredo independente do agente sob acesso restrito. Remova workers em plano revisado, faça a recuperação administrativa do master em manutenção coordenada e valide API e publicação do token antes de reativar o ASG. [Backup e restauração K3s](https://docs.k3s.io/datastore/backup-restore)
- **SSM, Spot ou readiness.** Investigue versão do Agent, cloud-init, HTTPS, permissões, ID do comando, Scaling Activities e status de refresh. O health check do ASG é de EC2. Falhas persistentes de bootstrap podem exigir reposição após corrigir a causa. O log local do worker está em `journalctl -u k3s-bootstrap.service` quando houver acesso operacional.

## Rede, capacidade e custos

- Uma AZ reduz tráfego entre AZs e limita disponibilidade e pools Spot. O master é um ponto único de falha. O ASG usa `price-capacity-optimized`, Capacity Rebalancing e somente `t3.medium` ou `t3a.medium`. Pode haver um quarto worker e o Auto Scaling pode ultrapassar temporariamente o máximo durante rebalanceamento. A capacidade Spot pode cair. Standard evita excedentes de crédito T3 e limita CPU após esgotar os créditos. [Capacity Rebalancing](https://docs.aws.amazon.com/autoscaling/ec2/userguide/ec2-auto-scaling-capacity-rebalancing.html) · [Modo Standard](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/burstable-performance-instances-standard-mode.html)
- Ubuntu 24.04 LTS x86_64 oficial da Canonical, gp3 criptografado de 30 GiB, IMDSv2 e IPv4 público automático. K3s usa IP privado. SGs limitam TCP/6443 de workers para master, UDP/8472 entre nós para Flannel VXLAN e TCP/10250 entre nós para kubelet. CIDR administrativo opcional, vazio por padrão. Sem SSH, HTTP/HTTPS de entrada, NodePort, NAT Gateway, Elastic IP, Load Balancer ou EKS. O master tem taint e desativa Traefik e ServiceLB. [Portas do K3s](https://docs.k3s.io/installation/requirements)
- Saída HTTPS pública atende AWS, Snap, APT HTTPS, PyPI, GitHub e registries. Os SGs não têm entrada de `0.0.0.0/0`. A saída TCP/443 para `0.0.0.0/0` é usada pelos nós para SSM, S3, APT, Snap, PyPI, GitHub e registries de imagens. Isso permite conexão iniciada pelos nós e não abre portas de entrada. O destino é amplo porque esses serviços externos usam endereços variáveis e SG não filtra hostname. O DNS gerenciado da VPC usa a exceção do AmazonProvidedDNS. Pacotes de sistema e dependências transitivas podem variar. Se a conta usar chave EBS própria por padrão, revise o acesso a ela no bootstrap. [Regras de security groups](https://docs.aws.amazon.com/vpc/latest/userguide/security-group-rules.html)
- Há custos de EC2, EBS, IPv4 público, tráfego quando aplicável, requisições e armazenamento S3 e minutos do Actions quando faturáveis. Confirme as condições de cobrança de Parameter Store/KMS para o tier Standard e seu uso. Bundles e histórico de state acumulam armazenamento até uma retenção administrativa deliberada. [IPv4 público](https://aws.amazon.com/vpc/pricing/) · [S3](https://aws.amazon.com/s3/pricing/) · [Systems Manager](https://aws.amazon.com/systems-manager/pricing/)

## Validação local

```bash
terraform fmt -check -recursive terraform
for root in terraform/bootstrap terraform/environment/{base,workers}; do
  terraform -chdir="$root" init -backend=false -lockfile=readonly
  terraform -chdir="$root" validate
done
actionlint .github/workflows/*.yml
find workflows terraform ansible -name '*.sh' -exec bash -n {} \;
python3 workflows/scripts/config.py
export ANSIBLE_ROLES_PATH="$PWD/ansible/roles"
for playbook in ansible/playbooks/*.yml; do
  ansible-playbook -i ansible/inventory/local.ini --syntax-check "$playbook"
done
```

A primeira validação real deve exercitar IAM/SCP, proteções GitHub Environment, locking e planos salvos, registro SSM, publicação e leitura do SecureString, três workers Ready, reposição Spot e teardown em ordem.
