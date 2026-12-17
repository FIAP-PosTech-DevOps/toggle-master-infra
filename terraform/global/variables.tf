# --- Geral -------------------------------------------------------------------

variable "aws_region" {
  description = "Região dos recursos compartilhados (ECR, KMS do ECR). Os ambientes puxam imagem daqui, mesmo rodando em outras regiões."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Prefixo usado no nome de todos os recursos."
  type        = string
  default     = "togglemaster"
}

variable "services" {
  description = "Os 5 microsserviços — um repositório ECR e um repositório GitHub para cada."
  type        = list(string)
  default = [
    "auth-service",
    "flag-service",
    "targeting-service",
    "evaluation-service",
    "analytics-service",
  ]
}

# --- ECR ---------------------------------------------------------------------

variable "mirror_repositories" {
  description = <<-EOT
    Repositórios de espelho para imagens de terceiros cujo upstream exigiria
    credencial no pull-through cache (ghcr.io e Docker Hub). São populados por
    k8s/mirror-images.sh; aqui eles só passam a existir "no código".
  EOT
  type        = list(string)
  default = [
    "mirror/kedacore/keda",
    "mirror/kedacore/keda-metrics-apiserver",
    "mirror/kedacore/keda-admission-webhooks",
    "mirror/library/golang",
    "mirror/library/python",
    "mirror/library/postgres",
    "mirror/library/redis",
  ]
}

variable "ecr_keep_tagged_images" {
  description = "Quantas imagens com tag cada repositório mantém. As mais antigas expiram."
  type        = number
  default     = 50
}

# --- GitHub Actions (OIDC) ---------------------------------------------------

variable "github_org" {
  description = "Organização (ou usuário) dono dos repositórios no GitHub."
  type        = string
  default     = "FIAP-PosTech-DevOps"
}

variable "github_owner_id" {
  description = "ID numérico da organização no GitHub. Entra no `sub` imutável do token OIDC. Consulta: curl -s https://api.github.com/orgs/<org> | jq .id"
  type        = number
  default     = 286820110
}

variable "github_repository_ids" {
  description = "ID numérico de cada repositório que assume role na AWS (5 serviços + infra). Consulta: curl -s https://api.github.com/repos/<org>/<repo> | jq .id"
  type        = map(number)
  default = {
    "toggle-master-infra" = 1318967721
    "auth-service"        = 1312425511
    "flag-service"        = 1312425607
    "targeting-service"   = 1312426103
    "evaluation-service"  = 1312430026
    "analytics-service"   = 1312446703
  }
}

variable "infra_repository" {
  description = "Repositório que contém este Terraform. Só ele pode assumir as roles de plan/apply."
  type        = string
  default     = "toggle-master-infra"
}

variable "ci_push_environments" {
  description = <<-EOT
    GitHub Environments dos repositórios de serviço que podem assumir a role
    de publicação no ECR. Só os jobs de deploy declaram `environment:`:
    develop (botão com qualquer branch), staging (push em release/*) e
    production (merge release -> main, que só confere e re-escaneia a imagem).
    PRs e qualquer outro job rodam sem credencial da AWS.
  EOT
  type        = list(string)
  default     = ["develop", "staging", "production"]
}

variable "deploy_environments" {
  description = <<-EOT
    GitHub Environments do repositório de infra que podem assumir a role de
    apply. Cada um deve ter regra de proteção configurada no GitHub.
    "tooling" é o laboratório do Backstage (stack terraform/tooling, workflow
    tooling.yml), separado dos três ambientes da aplicação.
  EOT
  type        = list(string)
  default     = ["develop", "staging", "production", "tooling"]
}

# --- Backstage (laboratório) -------------------------------------------------

variable "self_healing_environment" {
  description = <<-EOT
    GitHub Environment do repositório de infra cujo job assume a role de
    self-healing (Fase 4). SEM regra de aprovação: a remediação precisa rodar
    sozinha, de madrugada, sem ninguém clicar. O que a protege é o escopo
    mínimo da role e do RBAC no cluster.
  EOT
  type        = string
  default     = "self-healing"
}

variable "backstage_repository" {
  description = "Repositório do app Backstage. A esteira dele publica a imagem em togglemaster/backstage."
  type        = string
  default     = "toggle-master-backstage"
}

variable "backstage_repository_id" {
  description = <<-EOT
    ID numérico do repositório do Backstage (entra no `sub` imutável do OIDC).
    Enquanto for null, a esteira do Backstage não recebe credencial da AWS.
    Consulta: curl -s https://api.github.com/repos/<org>/toggle-master-backstage | jq .id
  EOT
  type        = number
  default     = null
}

# --- Orçamento ---------------------------------------------------------------

variable "alert_email" {
  description = "E-mail que recebe os alertas de orçamento (50%, 80% e previsão de 100%)."
  type        = string
}

variable "budget_limit_usd" {
  description = <<-EOT
    Teto mensal de USO REAL em USD da CONTA inteira (ambientes + laboratório,
    sem descontar créditos). Com 30: aviso em US$15 (50%), alerta em US$24
    (80%) e previsão de passar de US$30 no mês. Parado, a conta gasta ~US$1,20/mês;
    uma sessão com staging + production + Backstage, ~US$1/hora.
  EOT
  type        = string
  default     = "30"
}
