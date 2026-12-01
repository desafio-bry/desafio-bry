# AWS e K3s com Terraform, Ansible e GitHub Actions

Projeto para a conta `668721779305`, inicialmente em `us-east-1a`. O [pipeline.yaml](pipeline.yaml) é a fonte de configuração do ambiente. Os recursos gerenciados que aceitam tags recebem `Project=k3s-challenge`.

| Caminho | Responsabilidade |
| --- | --- |
| `terraform/environment/base/` | Rede, security groups, IAM de runtime e master On-Demand |
| `terraform/environment/workers/` | Launch Template e ASG Spot |
| `ansible/` | Convergência local do K3s e publicação, leitura e verificação do token |
| `workflows/scripts/` | Validação, proteção de state, planos, bundles e Run Command |
| `.github/workflows/` | Entrypoint em push para main e orquestração reutilizável |
| `helm/` | Declarações da aplicação, Traefik, Rancher, Grafana/Prometheus e certificado |

## Pré-requisitos antes do primeiro deploy

O provisionamento inicial da conta AWS é administrativo e fica fora deste repositório. Não há mais um root Terraform de bootstrap: crie e confira os recursos abaixo antes de executar a pipeline. O manifesto assume a conta `668721779305`, região `us-east-1`, AZ `us-east-1a` e bucket `k3s-challenge-668721779305-iac`; mudar esses valores exige migração coordenada.

### AWS

1. Crie o bucket S3 na região `us-east-1`, com Block Public Access completo, Bucket Owner Enforced, versionamento, SSE-S3 por padrão e política que negue transporte sem TLS. A pipeline usa as chaves `state/lab/base.tfstate`, `state/lab/workers.tfstate`, `plans/`, `bundles/` e `certificates/lab/desafio-bry-tls.json`. Configure expiração dos planos e das versões não atuais em `plans/`. O objeto de certificado deve permanecer versionado.
2. Configure o provider OIDC do GitHub Actions para `https://token.actions.githubusercontent.com`, audience `sts.amazonaws.com`.
3. Crie as roles de CI `k3s-challenge-lab-plan` e `k3s-challenge-lab-apply`, sob `/k3s-challenge/admin/`. A trust policy deve usar os subjects exatos listados na seção GitHub abaixo. Restrinja a role de plan à leitura/inicialização condicional dos states e planos; restrinja a role de apply ao EC2/ASG do projeto, SSM Document `k3s-challenge-master`, states, bundles e parâmetros descritos nas tabelas de IAM.
4. Crie as roles e instance profiles de runtime `k3s-challenge-master` e `k3s-challenge-worker`, sob `/k3s-challenge/runtime/`, e suas policies `node-master` e `node-worker` sob `/k3s-challenge-admin/`. Use essas policies também como permissions boundaries. O master precisa de SSM Agent, leitura de bundles, publicação do parâmetro `/k3s-challenge/agent-token` e acesso somente ao objeto `certificates/lab/desafio-bry-tls.json`; o worker precisa ler bundles e esse parâmetro. Não conceda ao worker acesso ao certificado. O master também precisa de `ecr-public:GetAuthorizationToken` e `sts:GetServiceBearerToken` para autenticar o chart público do AWS Node Termination Handler; [aws-node-termination-handler-iam.txt](aws-node-termination-handler-iam.txt) aplica essa alteração. O ECR Public atualmente omite `sts:AWSServiceName` nessa chamada. O comando usa a condição `Null=true` para permitir chamadas sem essa chave; a condição `StringEquals` com `ecr-public.amazonaws.com` bloqueia o login.
5. Crie o SSM Command Document `k3s-challenge-master` com parâmetros `operation` (`master`, `verify`, `services`), `digest` (SHA-256) e `nodes`; o launcher deve buscar e validar o bundle no S3 e executar `support/on-node.sh`. Configure timeout de execução de 3600 segundos. A versão default do documento deve aceitar `services` e conter o launcher atual em `workflows/scripts/fetch-bundle.sh`.
6. Garanta as service-linked roles `AWSServiceRoleForAutoScaling` e, quando exigida pela conta, `AWSServiceRoleForEC2Spot`. A role de apply precisa poder operar somente os recursos do projeto e enviar comandos ao documento e às instâncias master correspondentes.
7. Inicialize o backend S3 para os dois states, caso ainda não existam, sem sobrescrever histórico. Preserve os states e locks entre execuções. Não crie arquivos de state vazios se já houver recursos ou histórico no bucket.

A policy e o documento SSM usados na alteração dos serviços já foram atualizados. O arquivo [aws-bootstrap-update.txt](aws-bootstrap-update.txt) contém a permissão adicional de listagem do prefixo exato do certificado; execute-o na sessão administrativa AWS e guarde a saída e o backup em `k3s-bootstrap-update.*`.

Use uma sessão administrativa temporária e revise os nomes, trust policies, boundaries e escopos antes de criar ou alterar qualquer recurso. O projeto não armazena access keys.

### GitHub Environment e OIDC

Crie o Environment **`k3s-challenge-lab`** antes do primeiro merge, configure **Required reviewers**, habilite **Prevent self-review**, desative bypass administrativo quando disponível e autorize somente a branch `main` nas deployment branches. Os ARNs das roles são montados pelo workflow a partir da conta e do Environment, portanto não é necessário cadastrar secrets ou access keys no GitHub. A declaração `environment` no YAML não cria a aprovação.

Required reviewers está disponível em repositórios públicos nos planos atuais. Em Free, Pro e Team essa regra é restrita a repositórios públicos. Para privados ou internos, confirme a disponibilidade na sua configuração Enterprise antes de habilitar o deploy. Use branch protection ou ruleset para exigir PR e revisão em `main` e impedir push direto e bypass. O workflow dispara em push para main e não provisiona em PR. [GitHub Environments e disponibilidade](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments)

A trust exige audience `sts.amazonaws.com` e subject exato. Subjects no formato baseado em nomes:

| Role | Subject OIDC |
| --- | --- |
| `k3s-challenge-lab-plan` | `repo:desafio-bry@362324446/desafio-bry@1475557344:ref:refs/heads/main` |
| `k3s-challenge-lab-apply` | `repo:desafio-bry@362324446/desafio-bry@1475557344:environment:k3s-challenge-lab` |

O contexto vinculado ao Environment depende da restrição de branch configurada no GitHub. Os jobs usam OIDC e checkout pelo SHA do evento. As actions externas estão fixadas por commits verificáveis. O job chamador apenas repassa a permissão OIDC ao workflow reutilizável. [OIDC na AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)

### Escopos de IAM necessários

As roles, policies e o documento SSM são pré-requisitos administrados diretamente na conta AWS e não são mais gerados por Terraform neste repositório. Use esses escopos ao criar ou revisar as policies. O arquivo [aws-bootstrap-update.txt](aws-bootstrap-update.txt) adiciona à policy `node-master` a listagem do prefixo S3 específico usado para conferir se o certificado já existe.

| Identidade | Escopo |
| --- | --- |
| Plan | Descoberta regional EC2/ASG, leitura IAM dos dois perfis e roles, leitura dos dois states, locks e gravação de plano no prefixo dedicado |
| Apply | Escrita de state e locks, leitura de plano, leitura/publicação de bundle, gestão do EC2 por condições de tag, ASG nomeado, IAM dos dois nós com policies fixas, comando SSM do projeto no master e remoção do parâmetro exato |
| Master | SSM Agent via `ssmmessages`, leitura de bundles, acesso ao objeto S3 exato do certificado, `PutParameter` no parâmetro exato e autenticação de leitura ECR Public para o chart NTH |
| Worker | Leitura de bundles e `GetParameter` no parâmetro exato |

As APIs sem escopo IAM por ARN usam `Resource: "*"` com região quando aplicável. IDs de recursos gerados exigem padrões por tipo, conta e região, com condições de tag onde a API oferece esse contexto. Os workers acessam apenas os bundles; o master também acessa o objeto do certificado descrito abaixo. A CI consulta status do Run Command e registra IDs para diagnóstico. [Autorização EC2](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonec2.html) · [Autorização SSM](https://docs.aws.amazon.com/service-authorization/latest/reference/list_ssm.html)

O master precisa de `s3:ListBucket` limitado pelo `s3:prefix` exato `certificates/<environment>/desafio-bry-tls.json`, além de `s3:GetObject` e `s3:PutObject` limitados ao objeto. O instalador lista esse prefixo antes de tentar baixar o objeto ausente. O documento SSM precisa aceitar `services`, timeout de 3600 segundos e o launcher atual. As três flags `rancher`, `monitoring` e `application` são ativadas juntas porque representam um único job de serviços.

O token `/k3s-challenge/agent-token` é SecureString Standard com `aws/ssm`. O Parameter Store chama KMS Encrypt e Decrypt. Com a chave padrão não se adicionam grants IAM KMS separados. A autorização para obter o segredo depende do escopo das operações SSM, inclusive para outras roles da conta. Uma mudança futura para chave própria exigiria `kms:Encrypt` para master e `kms:Decrypt` para worker no ARN exato, além da key policy. O token fica fora de Terraform, logs e outputs. [SecureString e KMS](https://docs.aws.amazon.com/systems-manager/latest/userguide/secure-string-parameter-kms-encryption.html)

## Criação e convergência

1. Com `destroy: false`, faça merge em main. A pipeline valida manifesto, Terraform e Ansible. A concurrency por Environment abrange o workflow de deploy inteiro e não cancela a execução em andamento. O GitHub pode substituir uma execução pendente por outra.
2. O plano da base usa backend remoto, locking e `-detailed-exitcode`. Código 0 pula o apply, código 1 falha e código 2 apresenta endereços e ações para revisão. O apply precisa do Environment aprovado e executa o plano binário salvo, conferindo o SHA-256 e o vínculo com commit, execução, tentativa e fase. Os planos ficam no S3 privado em `plans/` com expiração diária e limpeza diária de versões anteriores. A expiração S3 é assíncrona. Se o plano expirar ou ficar obsoleto, gere outro plano e obtenha nova aprovação.
3. O job aprovado também converge o master quando o plano está vazio. Publica bundles imutáveis em `bundles/lab/<sha256>.tgz`: um completo para master/serviços e um reduzido para bootstrap dos workers. O cloud-init instala/habilita o SSM Agent quando necessário. O job exige Agent Online e versão mínima 3.3.2746.0 para parâmetros do documento via ambiente. O Ansible local verifica IMDSv2, instala o K3s com o checksum da release, mantém um segredo separado para agentes, confirma `/readyz` e publica o token. A reconvergência pode gravar nova versão do parâmetro com o mesmo token. [SSM no Ubuntu](https://docs.aws.amazon.com/systems-manager/latest/userguide/agent-install-ubuntu-64-snap.html) · [Parâmetros de documentos SSM](https://docs.aws.amazon.com/systems-manager/latest/userguide/documents-schemas-features.html) · [Tokens K3s](https://docs.k3s.io/cli/token)
4. Só então o workflow planeja workers, usando outputs da base e o digest do bundle exclusivo de bootstrap. Mudanças exigem aprovação própria. Min/desired são 3 e max é 4. O Launch Template usa versão numérica explícita. Seu user data ativa o bootstrap systemd com bundle fixo. Reposições Spot recuperam o token localmente, aguardam a API privada e tentam buscar um token atualizado se o start falhar. As tentativas são limitadas. O bootstrap local volta a convergir no reboot e pode ser reexecutado pelo operador via unidade `k3s-bootstrap.service` com o mesmo bundle. Mudanças no bootstrap de worker disparam instance refresh; alterações de Helm, dashboards ou serviços não mudam esse digest.
5. O job de workers verifica `/readyz`, master Ready e pelo menos três workers Ready do ASG na versão ativa. Nós antigos do Kubernetes ficam fora da contagem. Os jobs de runtime mantêm a aprovação mesmo quando o Terraform não tem mudanças.
6. O job separado `install-services` só começa após o job de workers terminar com sucesso. Ele atualiza os três registros DuckDNS para o IP público atual do master, aguarda a resolução, restaura o certificado do S3 se o Secret não existir e só então executa a instalação Helm. O secret `DUCKDNS_TOKEN` deve estar no Environment `k3s-challenge-lab`.

O TLS usa cert-manager com HTTP-01 e um único certificado SAN para os três hosts. O Secret Kubernetes é copiado para `application`, `cattle-system` e `monitoring`. O backup no bucket S3 privado preserva a chave privada através de reconstruções do master; o master só pode ler e gravar esse objeto específico. cert-manager reutiliza o Secret válido em reconvergências e renova antes do vencimento, sem solicitar um novo certificado a cada execução. O backup é atualizado a cada seis horas. Não apague o objeto S3 nem os Secrets TLS/ACME em operações normais.

O Ingress é Traefik, com portas 80/443 abertas no security group do master. Escolhi Traefik porque o Ingress NGINX comunitário foi aposentado em março de 2026, sem novas correções de segurança ([aviso oficial do Kubernetes](https://kubernetes.io/blog/2026/01/29/ingress-nginx-statement/)).

URLs entregues:

- Aplicação: https://desafio-bry.duckdns.org
- Rancher: https://desafio-bry-rancher.duckdns.org
- Grafana: https://desafio-bry-grafana.duckdns.org

As senhas iniciais de Rancher e Grafana são geradas no master e mantidas em arquivos root-only sob `/etc/k3s-bootstrap/services/`. O dashboard `Whoami · Four Golden Signals` mostra tráfego, latência, erros HTTP 5xx e saturação CPU/memória dos pods da aplicação.

## Destroy

Altere `destroy: true` por PR. A pipeline planeja a remoção de ASG e Launch Template e pede aprovação se houver mudanças. Após confirmar que o ASG e suas EC2 terminaram, planeja e remove a base em outro job aprovado. Esse último job apaga explicitamente o SecureString, inclusive quando o plano base está vazio. Só `ParameterNotFound` representa limpeza concluída. Falhas de acesso ou credenciais interrompem a execução. A flag permanece ativa nos merges seguintes até voltar a `false`.

Persistem bucket, histórico de states, bundles, backup TLS versionado do S3, OIDC, roles da CI, documento SSM e recursos administrativos. Os planos expiram. Os discos e dados locais são descartados com as EC2.

### Recuperação

- **State ausente ou inconsistente.** Suspenda os merges de entrega. Confira bucket, região, chaves e locks e compare a última versão íntegra do S3 com o inventário. Restaure essa versão administrativamente, com jobs parados, ou revise imports individuais com endereço e ID confirmados. Gere novo plano. O guard usa tags e nomes conhecidos. Recursos que perderam ambos podem exigir auditoria manual. Só use force-unlock após confirmar que o dono do lock não está operando.
- **Master.** A convergência bloqueia substituir o master e criar outro enquanto houver ASG ou EC2 de workers. A AMI do master fica estável após a primeira criação. Para reconstrução descartável, faça backup, finalize o destroy aprovado e depois restaure `destroy: false`. Para preservar dados, salve SQLite, o token do servidor e o segredo independente do agente sob acesso restrito. Remova workers em plano revisado, faça a recuperação administrativa do master em manutenção coordenada e valide API e publicação do token antes de reativar o ASG. [Backup e restauração K3s](https://docs.k3s.io/datastore/backup-restore)
- **SSM, Spot ou readiness.** Investigue versão do Agent, cloud-init, HTTPS, permissões, ID do comando, Scaling Activities e status de refresh. O health check do ASG é de EC2. Falhas persistentes de bootstrap podem exigir reposição após corrigir a causa. O log local do worker está em `journalctl -u k3s-bootstrap.service` quando houver acesso operacional.

## Rede, capacidade e custos

- Uma AZ reduz tráfego entre AZs e limita disponibilidade e pools Spot. O master é um ponto único de falha. O ASG usa `price-capacity-optimized`, Capacity Rebalancing e somente `t3.medium` ou `t3a.medium`. Pode haver um quarto worker e o Auto Scaling pode ultrapassar temporariamente o máximo durante rebalanceamento. A capacidade Spot pode cair. Standard evita excedentes de crédito T3 e limita CPU após esgotar os créditos. [Capacity Rebalancing](https://docs.aws.amazon.com/autoscaling/ec2/userguide/ec2-auto-scaling-capacity-rebalancing.html) · [Modo Standard](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/burstable-performance-instances-standard-mode.html)
- O AWS Node Termination Handler observa avisos IMDS em cada nó e drena workers em interrupção Spot, eventos de manutenção e recomendações de rebalanceamento. O ASG repõe a capacidade Spot perdida e os Deployments recriam pods nos workers saudáveis. Prometheus fica no master On-Demand para que a perda de um worker não deixe o StatefulSet preso em `Terminating`; os dados de métricas seguem efêmeros e reiniciam com a recriação do pod ou do master. Interrupções sem aviso ainda podem causar alguns minutos de indisponibilidade enquanto o Kubernetes detecta a perda e o ASG repõe a instância.
- Ubuntu 24.04 LTS x86_64 oficial da Canonical, gp3 criptografado de 30 GiB, IMDSv2 e IPv4 público automático. K3s usa IP privado. SGs limitam TCP/6443 de workers para master, UDP/8472 entre nós para Flannel VXLAN e TCP/10250 entre nós para kubelet. CIDR administrativo opcional, vazio por padrão. Sem SSH, NodePort, NAT Gateway, Elastic IP, Load Balancer ou EKS. O master tem taint, desativa o Traefik empacotado e o ServiceLB, e recebe HTTP/HTTPS público para o Traefik instalado via Helm. [Portas do K3s](https://docs.k3s.io/installation/requirements)
- Saída HTTPS pública atende AWS, Snap, APT HTTPS, PyPI, GitHub e registries. A saída TCP/443 para `0.0.0.0/0` é usada pelos nós para esses serviços externos, cujos endereços variam e não podem ser filtrados por hostname no SG. A saída TCP/80 é restrita ao IP público `/32` do master e permite o self-check HTTP-01 do cert-manager. Os SGs não têm entrada geral de `0.0.0.0/0`; as únicas entradas públicas são TCP/80 e TCP/443 no master. O DNS gerenciado da VPC usa a exceção do AmazonProvidedDNS. Pacotes de sistema e dependências transitivas podem variar. Se a conta usar uma chave EBS própria por padrão, conceda às roles de runtime o acesso necessário antes do primeiro deploy. [Regras de security groups](https://docs.aws.amazon.com/vpc/latest/userguide/security-group-rules.html)
- Há custos de EC2, EBS, IPv4 público, tráfego quando aplicável, requisições e armazenamento S3 e minutos do Actions quando faturáveis. Confirme as condições de cobrança de Parameter Store/KMS para o tier Standard e seu uso. Bundles e histórico de state acumulam armazenamento até uma retenção administrativa deliberada. [IPv4 público](https://aws.amazon.com/vpc/pricing/) · [S3](https://aws.amazon.com/s3/pricing/) · [Systems Manager](https://aws.amazon.com/systems-manager/pricing/)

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
export ANSIBLE_ROLES_PATH="$PWD/ansible/roles"
for playbook in ansible/playbooks/*.yml; do
  ansible-playbook -i ansible/inventory/local.ini --syntax-check "$playbook"
done
```

A primeira validação real deve exercitar IAM/SCP, proteções GitHub Environment, locking e planos salvos, registro SSM, publicação e leitura do SecureString, três workers Ready, reposição Spot e teardown em ordem.
