# Fase 4 — Observabilidade total e resposta ativa

> **Problema do enunciado:** o `evaluation-service` falhou em silêncio, o HPA escalou para compensar, a equipe levou 6 h para saber e mais 4 h para achar a causa nos logs espalhados.
>
> **O que esta fase entrega:** se um serviço fica lento, o **trace** mostra onde; se dá erro, os **logs** estão centralizados e ligados ao trace; se um limite é ultrapassado, o **PagerDuty** acorda o plantão, o **Slack** e/ou o **Discord** recebem o detalhe, e o próprio sistema **tenta se curar** antes de alguém abrir o notebook.

## 1. Arquitetura

```mermaid
flowchart LR
  subgraph svc[Microsserviços instrumentados com OpenTelemetry]
    E[evaluation-service<br/>Go]
    F[flag-service<br/>Python]
    T[targeting-service<br/>Python]
    A[auth-service<br/>Go]
    AN[analytics-service<br/>Python]
  end

  subgraph obs[namespace observability — ArgoCD]
    AG[OTel Collector agent<br/>DaemonSet: logs dos nós]
    GW[OTel Collector gateway<br/>roteamento + spanmetrics]
    P[(Prometheus)]
    L[(Loki)]
    G[Grafana<br/>dashboard + alertas]
  end

  NR[New Relic<br/>APM, traces, Service Map]
  PD[PagerDuty<br/>plantão: dono + escalonamento]
  SL[Slack / Discord<br/>canal do time]
  GH[GitHub Actions<br/>self-healing.yml]

  E & F & T & A & AN -- OTLP traces+métricas --> GW
  svc -. stdout .-> AG -- OTLP logs --> GW
  GW -- traces / métricas / logs --> NR
  GW -- spanmetrics + métricas --> P
  GW -- logs --> L
  P & L --> G
  G -- "critical: acorda o plantão" --> PD
  G -- "critical + warning: contexto para o time" --> SL
  G -- self_healing=enabled --> GH
  GH -- kubectl rollout restart --> A
```

| Sinal | Origem | Caminho | Onde ver |
|---|---|---|---|
| **Traces** | SDK OTel em cada serviço (Go: SDK + `otelhttp`; Python: `opentelemetry-instrument`) | serviço → gateway → New Relic | New Relic: Distributed Tracing, Service Map |
| **Métricas RED** | connector `spanmetrics` no gateway, a partir dos spans | gateway → Prometheus (remote write) | Grafana: dashboard *ToggleMaster — Saúde do Ecossistema* |
| **Métricas de infra** | kubelet/cAdvisor, kube-state-metrics, node-exporter | scrape do Prometheus | Grafana |
| **Métricas de runtime** | SDK (Go runtime, http.server.duration) | gateway → Prometheus e New Relic | New Relic / Grafana Explore |
| **Logs** | stdout de **todos** os contêineres | agent (filelog) → gateway → Loki e New Relic | Grafana (Loki), New Relic Logs (ligados ao trace) |

### Decisões que valem ponto (e por quê)

- **O Collector é o único ponto de saída.** Nenhum serviço conhece New Relic, Prometheus ou Loki: só `OTEL_EXPORTER_OTLP_ENDPOINT`. Trocar de APM é mudar um arquivo de values, sem rebuild.
- **Agent + gateway** (padrão recomendado pelo projeto OpenTelemetry): o agent precisa de `hostPath` em cada nó para ler logs; o gateway concentra roteamento, chaves e políticas num lugar só.
- **Métricas RED derivadas de traces (`spanmetrics`)**: mesma métrica, mesmos rótulos, para Go e Python, sem escrever contador à mão. É a fonte do painel de taxa de requisições e do alerta de 5xx.
- **Propagação W3C pela fila SQS:** o `traceparent` vai nos `MessageAttributes` (evaluation, `sqs.go`) e é extraído no consumidor (analytics, `app.py`). Sem isso, o analytics apareceria solto no Service Map.
- **Logs ligados a traces:** toda linha de log de requisição traz `trace_id=… span_id=…`; o gateway converte isso nos campos TraceId/SpanId do OTLP. Do trace no New Relic se chega ao log no Loki, e vice-versa.
- **Um único motor de alertas (Grafana)**, sem Alertmanager: regra, roteamento, PagerDuty, Slack, Discord e webhook num lugar, tudo como código.
- **Paging separado de notificação:** o alerta crítico vai para o PagerDuty **e** para o canal, mas cada um tem um papel. O PagerDuty garante **dono e tempo de resposta**: acorda **uma** pessoa (app, ligação, SMS), exige *acknowledge* e escala se ninguém responder. O Slack/Discord dá **visibilidade ao time**: o detalhe do alerta (taxa de erro, runbook, aviso do self-healing) e o lugar onde o time conversa durante o incidente. Sem o PagerDuty, o alerta das 3h fica no canal sem ninguém ver; sem o canal, só o plantonista sabe do incidente. Alternativa avaliada: o Grafana mandar só para o PagerDuty e o PagerDuty repassar ao canal pela integração dele (um ponto de envio só); ficamos com o envio direto do Grafana porque a mensagem sai mais detalhada e não depende de integração extra no plano gratuito.
- **Alert fatigue:** só sintoma que afeta cliente (`severity=critical`) vira página; latência é `warning` e vai só para o Slack/Discord; agrupamento por alerta+serviço e repetição a cada 4 h.
- **Self-healing com guarda-corpos:** só para regras marcadas `self_healing=enabled`; lista fechada de alvos; cooldown de 10 min (não entra em laço); RBAC que só permite `get/patch` no Deployment do serviço; credencial temporária via OIDC.

## 2. O que mudou em cada repositório

| Repositório | Mudança |
|---|---|
| `evaluation-service` | `telemetry.go` (SDK OTel), `otelhttp` no servidor e no cliente HTTP, spans do Redis (`redis.go`), `traceparent` nas mensagens SQS (`sqs.go`), contexto propagado até as chamadas, desligamento gracioso, logs com `trace_id` |
| `auth-service` | `telemetry.go`, `otelhttp`, `otelsql` (spans do PostgreSQL), **`/admin/chaos`** (`chaos.go`) para a demonstração, desligamento gracioso |
| `flag-service`, `targeting-service` | `opentelemetry-instrument` no Dockerfile + pacotes no `requirements.txt` (Flask, requests, psycopg2, logging). **Nenhuma linha de código** |
| `analytics-service` | o mesmo + extração do contexto W3C das mensagens SQS e span de consumo (`app.py`), `tests/test_tracing.py` |
| `toggle-master-gitops` | `observability/` (values dos charts, dashboard, alertas, ExternalSecrets), `clusters/<env>/observability.yaml` (AppProject + Applications), variáveis `OTEL_*` e limites de memória nos Deployments, `rbac-self-healing.yaml` em cada serviço |
| `toggle-master-infra` | `.github/workflows/self-healing.yml`, role IAM `togglemaster-gha-self-healing` (OIDC), Access Entry do EKS, 3º nó, segredos de observabilidade no `openbao-bootstrap.sh`, `scripts/demo-fase4.sh`, Collector + Jaeger no `docker-compose` |

## 3. Contas externas (uma vez, ~30 min)

### New Relic (APM)
1. Crie a conta gratuita em newrelic.com (100 GB/mês, sem cartão). Escolha a região **US**.
2. *API keys* → copie a chave do tipo **INGEST - LICENSE** → `NEW_RELIC_LICENSE_KEY`.
3. Nada a instalar: o Collector envia por OTLP para `https://otlp.nr-data.net`.

### PagerDuty (incidentes)
1. Crie a conta (plano Free ou trial).
2. *Services* → **New Service** `togglemaster` → em *Integrations*, adicione **Events API V2** → copie a *Integration Key* → `PAGERDUTY_INTEGRATION_KEY`.
3. Garanta que o seu usuário está na *escalation policy* do serviço (para o incidente aparecer como "Triggered" e chegar no app/e-mail).

### ChatOps: Slack, Discord ou os dois
O desafio aceita qualquer um dos dois. Os alertas vão para todos os que estiverem configurados; o que ficar vazio no `observability.env` é ignorado (só aquele envio falha, sem afetar PagerDuty nem self-healing).

**Slack**
1. Crie um canal, ex. `#togglemaster-alertas`.
2. Crie um app em api.slack.com/apps → *Incoming Webhooks* → **Activate** → *Add New Webhook to Workspace* → escolha o canal → copie a URL → `SLACK_WEBHOOK_URL`.

**Discord**
1. Num servidor do grupo, passe o mouse no canal → engrenagem → **Integrações** → **Webhooks** → **Novo webhook**.
2. **Copiar URL do webhook** (`https://discord.com/api/webhooks/...`) → `DISCORD_WEBHOOK_URL`.
3. Teste antes de subir o cluster: `curl -X POST -H 'Content-Type: application/json' -d '{"content":"teste"}' "$DISCORD_WEBHOOK_URL"` deve devolver vazio (HTTP 204) e a mensagem aparece no canal.

Trate as duas URLs como senha: quem tem a URL publica no canal. Elas ficam só no `observability.env` (fora do Git) e no OpenBao.

### GitHub (self-healing)
1. **Token para o Grafana disparar o workflow:** *Settings → Developer settings → Fine-grained tokens* → repositório **somente** `toggle-master-infra` → permissão **Contents: Read and write** (é o que o `repository_dispatch` exige) → `GITHUB_DISPATCH_TOKEN`. A organização pode exigir aprovação do token.
2. No `toggle-master-infra`: *Settings → Environments* → **New environment** `self-healing`, **sem** revisores obrigatórios. Dentro dele, opcionalmente, os secrets `SLACK_WEBHOOK_URL` e/ou `DISCORD_WEBHOOK_URL` (o workflow posta o resultado do restart no canal).

## 4. Subir tudo (ordem importa)

```bash
# 0. Dependências Go (o go.sum muda com o OpenTelemetry)
cd evaluation-service && go mod tidy && go test ./... && cd ..
cd auth-service       && go mod tidy && go test ./... && cd ..

# 1. Stack global: cria a role togglemaster-gha-self-healing (OIDC)
cd toggle-master-infra
terraform/tf.sh global apply

# 2. Ambiente (3 nós + Access Entry da role de self-healing)
terraform/tf.sh infra develop apply
terraform/tf.sh cluster-addons develop apply

# 3. Segredos (aplicação + observabilidade) no OpenBao
cp observability.env.example observability.env   # preencha as 4 chaves
set -a; source observability.env; set +a
./scripts/openbao-bootstrap.sh develop
```

4. **Imagens novas dos 5 serviços:** em cada repositório de serviço, *Actions → ci → Run workflow* na branch da Fase 4. A CI publica `dev-<branch>-<sha>` e atualiza o overlay `develop` no GitOps.
5. **GitOps:** merge da branch da Fase 4 no `toggle-master-gitops`. O ArgoCD cria o AppProject `observability` e as 5 Applications (`observability-config`, `kube-prometheus-stack`, `loki`, `otel-gateway`, `otel-agent`).

### Conferência

```bash
kubectl -n argocd get applications                     # tudo Synced/Healthy
kubectl -n observability get pods                      # prometheus, grafana, loki, otel-gateway, otel-agent (1 por nó)
kubectl -n observability get externalsecrets           # SecretSynced
kubectl -n observability logs deploy/otel-gateway | grep -iE "error|refused" | tail   # vazio = ok

# Grafana
kubectl -n observability port-forward svc/grafana 3000:80
kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
# http://localhost:3000 → Dashboards → ToggleMaster → "ToggleMaster — Saúde do Ecossistema"

# Tráfego para popular tudo
./scripts/demo-fase4.sh develop preparar
./scripts/demo-fase4.sh develop trafego 600
```

No New Relic: *APM & Services* deve listar os 5 serviços em 1–2 min; *Service Map* mostra as ligações (incluindo Redis, PostgreSQL e a fila SQS até o analytics).

**Teste do self-healing sem esperar alerta:** `toggle-master-infra` → *Actions → self-healing → Run workflow* (develop, auth-service). Confirma role, Access Entry e RBAC antes da gravação.

## 5. Roteiro do vídeo (até 25 min)

| Tempo | Bloco | O que mostrar |
|---|---|---|
| 0:00–2:00 | Contexto | Problema do enunciado e a arquitetura (diagrama da seção 1) |
| 2:00–5:00 | **Visão geral** | `kubectl get nodes` (3 nós do Terraform); ArgoCD com as Applications dos serviços **e** da observabilidade Synced/Healthy; `kubectl -n observability get pods` |
| 5:00–10:00 | **Métricas, logs e OTel** | Dashboard: recursos do cluster, req/s por serviço, 5xx, p95, logs ao vivo. Loki no Explore: `{k8s_namespace_name="evaluation-service"} \|= "trace_id="`. Mostrar `observability/values/otel-gateway.yaml`: pipelines traces → New Relic + spanmetrics; métricas → Prometheus; logs → Loki |
| 10:00–14:00 | **APM e tracing** | New Relic → Service Map com os 5 serviços. Fazer um `curl .../evaluate?...&flag_name=<flag nova>` e abrir o trace: evaluation → Redis → flag-service → auth → PostgreSQL, targeting → auth, envio SQS → processamento no analytics → DynamoDB. Copiar o `trace_id` e achar os logs dele no Loki |
| 14:00–22:00 | **Incidente e self-healing** | Terminal 1: `demo-fase4.sh develop trafego 900`. Terminal 2: `demo-fase4.sh develop acompanhar`. Terminal 3: `demo-fase4.sh develop chaos on`. Mostrar: painel de 5xx subindo → regra **Firing** em Alerting → incidente **Triggered** no PagerDuty → mensagem no Slack/Discord → run do **self-healing** no GitHub Actions (passo 6 e 7) → pod novo no terminal 2 → 5xx voltando a zero → alerta **Normal** → `chaos status` = `false` (estado limpo pelo restart) |
| 22:00–25:00 | Fechamento | Justificativas (seção 7), guarda-corpos do self-healing, o que faria em produção |

> Dica: ensaie o bloco do incidente uma vez antes de gravar. Do `chaos on` até o pod novo leva ~2–4 min (1 min de `for` da regra + avaliação de 30 s + agrupamento + runner do Actions).

## 6. Evidências para o relatório (PDF)

- [ ] Print do dashboard do Grafana com os três blocos (cluster, RED, logs)
- [ ] Print de um trace distribuído no New Relic (cascata com os 5 serviços)
- [ ] Print do Service Map do New Relic
- [ ] Print da mensagem no Slack ou no Discord (`[FIRING]` e `[RESOLVED]`) **e** do incidente no PagerDuty
- [ ] Print do run do workflow `self-healing` (resumo + passos 6 e 7) e do terminal com o pod reiniciando
- [ ] Print da regra em *Firing* no Grafana
- [ ] Nomes, RMs, usernames; links do repositório e do vídeo

## 7. Justificativa técnica (texto base para o relatório)

**Arquitetura do OpenTelemetry.** Adotamos o padrão agent + gateway do OpenTelemetry Collector. Os serviços exportam traces e métricas por OTLP/HTTP para o gateway (Deployment), que aplica enriquecimento (atributos do Kubernetes, ambiente), gera métricas RED a partir dos spans (connector `spanmetrics`) e roteia cada sinal para o backend: traces para o New Relic, métricas para o Prometheus e para o New Relic, logs para o Loki e para o New Relic. Os logs são coletados por um agent (DaemonSet) que lê os arquivos dos contêineres em cada nó, sem mudança nos serviços. Com isso, os serviços dependem só do protocolo aberto (OTLP), e trocar de fornecedor de APM é mudar a configuração do Collector, sem rebuild. A instrumentação Python é automática (`opentelemetry-instrument`); a Go usa o SDK com `otelhttp`, `otelsql` e spans manuais para Redis e SQS. O contexto de trace W3C é propagado por HTTP e pela fila SQS (MessageAttributes), o que mantém os 5 serviços no mesmo trace e no Service Map.

**New Relic × Datadog.** Escolhemos o New Relic porque (1) o plano gratuito é permanente, com 100 GB/mês de ingestão e um usuário completo, sem cartão, adequado a um projeto acadêmico de duração indefinida; (2) recebe OTLP nativamente em `otlp.nr-data.net`, então o Collector envia direto, sem instalar agente proprietário no cluster, o que preserva a padronização OpenTelemetry pedida no desafio; (3) relaciona logs a traces pelo `trace.id` sem configuração adicional. O Datadog também aceita OTLP, mas o caminho que ele recomenda passa pelo Datadog Agent. O plano gratuito dele cobre só monitoramento de infraestrutura (até 5 hosts, 1 dia de retenção), e o APM é cobrado à parte: para estudantes, depende do trial de 14 dias ou do Datadog Pro do GitHub Student Developer Pack, que exige verificação de cada integrante do grupo.

**PagerDuty × OpsGenie.** Escolhemos o PagerDuty porque a Atlassian encerrou a venda do OpsGenie em 4 de junho de 2025, inclusive novos cadastros, e encerra o suporte em 5 de abril de 2027, migrando os clientes para o Jira Service Management. Uma conta nova de OpsGenie já não é possível, e uma solução construída sobre ele teria vida útil de meses. O PagerDuty tem integração nativa com o Grafana (Events API v2) e plano gratuito suficiente para o fluxo de incidente.

## 8. Problemas comuns

| Sintoma | Causa provável | Correção |
|---|---|---|
| Pods da stack em `Pending` | Memória insuficiente | Confirme os 3 nós (`kubectl get nodes`); `kubectl describe pod` mostra o recurso faltante |
| `otel-gateway` em `CreateContainerConfigError` | Secret `newrelic-license` ainda não existe | `kubectl -n observability get externalsecrets`; rode o `openbao-bootstrap.sh` |
| New Relic vazio, log do gateway com `403` | Chave errada (precisa ser **INGEST - LICENSE**) ou conta EU | Corrija o `observability.env` e rode o bootstrap; conta EU: troque o endpoint em `otel-gateway.yaml` |
| Painel de req/s vazio | Sem tráfego ou imagens antigas (sem OTel) | `demo-fase4.sh trafego`; confira a tag das imagens nos overlays |
| analytics solto no Service Map | Imagem antiga do evaluation ou do analytics | As duas pontas precisam da versão da Fase 4 (inject e extract) |
| Alerta dispara, mas não chega mensagem no Slack/Discord | URL não configurada (marcador `https://nao-configurado.invalid/...` no OpenBao) ou errada | Grafana → *Alerting → Contact points*: o contact point mostra o último erro de envio. Corrija o `observability.env` e rode o `openbao-bootstrap.sh` de novo; o Secret é atualizado em até 1 min |
| Alerta dispara mas o workflow não roda | Token sem `Contents: write`, ou sem aprovação da org | Teste: `curl -X POST -H "Authorization: Bearer $TOKEN" https://api.github.com/repos/FIAP-PosTech-DevOps/toggle-master-infra/dispatches -d '{"event_type":"self-healing","client_payload":{"status":"firing","environment":"develop","namespace":"auth-service","deployment":"auth-service","action":"rollout-restart"}}'` deve devolver `204` |
| Workflow falha no passo 2 | Role inexistente ou Environment com outro nome | `terraform/tf.sh global apply`; Environment deve se chamar exatamente `self-healing` |
| Workflow falha no passo 6 com `forbidden` | Access Entry ou RBAC | `terraform/tf.sh infra develop apply` (Access Entry); confira `kubectl -n auth-service get role,rolebinding self-healing` |
