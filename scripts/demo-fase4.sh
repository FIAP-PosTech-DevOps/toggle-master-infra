#!/usr/bin/env bash
#
# Apoio à demonstração da Fase 4 (observabilidade e self-healing).
#
# Uso:
#   ./scripts/demo-fase4.sh <ambiente> preparar        cria a flag e a regra da demo
#   ./scripts/demo-fase4.sh <ambiente> trafego [seg]   gera tráfego (padrão: 600 s)
#   ./scripts/demo-fase4.sh <ambiente> chaos on|off|status
#   ./scripts/demo-fase4.sh <ambiente> acompanhar      pods do auth-service ao vivo
#
# O tráfego passa pelo ingress público (o mesmo caminho de um cliente):
#   GET /evaluate    -> evaluation -> flag + targeting -> auth (/validate)
#   GET /flags/<f>   -> flag-service -> auth-service   (5xx do auth aparece aqui)
# Flags diferentes a cada chamada evitam que o cache de 30 s do Redis
# esconda o caminho completo: todo trace atravessa os 5 serviços.
#
# "chaos on" liga a falha proposital do auth-service (POST /admin/chaos com a
# MASTER_KEY): o /validate passa a devolver 500, o alerta de 5xx dispara em
# ~1-2 min, o PagerDuty abre o incidente, o Slack recebe a mensagem e o
# workflow self-healing reinicia o Deployment. O pod novo sobe sem a falha.
#
# Requer: aws, kubectl, curl, jq.
set -euo pipefail

ENVIRONMENT="${1:-}"
COMMAND="${2:-}"
shift 2 2>/dev/null || true

case "$ENVIRONMENT" in
  develop) REGION=us-east-2 ;;
  staging|production) REGION=us-east-1 ;;
  *) sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac

for cmd in aws kubectl curl jq; do
  command -v "$cmd" >/dev/null || { echo "'$cmd' não encontrado" >&2; exit 1; }
done

CONTEXT="togglemaster-${ENVIRONMENT}"
CLUSTER="togglemaster-${ENVIRONMENT}-cluster"
kubectl config get-contexts "$CONTEXT" >/dev/null 2>&1 \
  || aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" --alias "$CONTEXT" >/dev/null
K() { kubectl --context "$CONTEXT" "$@"; }

secret_value() {
  # uso: secret_value <namespace> <secret> <chave>
  K -n "$1" get secret "$2" -o jsonpath="{.data.$3}" | base64 -d
}

HOST="$(K -n ingress-nginx get svc ingress-nginx-controller \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
[[ -n "$HOST" ]] || { echo "ingress-nginx sem endereço público ainda" >&2; exit 1; }
BASE="http://$HOST"

DEMO_FLAGS=(demo-checkout demo-busca demo-frete demo-pix demo-cashback)

case "$COMMAND" in
  preparar)
    API_KEY="$(secret_value evaluation-service evaluation-service-secret SERVICE_API_KEY)"
    for flag in "${DEMO_FLAGS[@]}"; do
      code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/flags" \
        -H "Authorization: Bearer $API_KEY" -H 'Content-Type: application/json' \
        -d "$(jq -n --arg n "$flag" '{name: $n, description: "Demo Fase 4", is_enabled: true}')")
      echo "flag  $flag: HTTP $code (201 criada, 409 já existia)"
      code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/rules" \
        -H "Authorization: Bearer $API_KEY" -H 'Content-Type: application/json' \
        -d "$(jq -n --arg n "$flag" '{flag_name: $n, is_enabled: true, rules: {type: "PERCENTAGE", value: 50}}')")
      echo "regra $flag: HTTP $code (201 criada, 409 já existia)"
    done
    ;;

  trafego)
    DURATION="${1:-600}"
    API_KEY="$(secret_value evaluation-service evaluation-service-secret SERVICE_API_KEY)"
    echo "Tráfego em $BASE por ${DURATION}s (Ctrl+C para parar). Uma linha por segundo:"
    end=$(( $(date +%s) + DURATION ))
    i=0
    while (( $(date +%s) < end )); do
      ok=0; err=0
      for _ in 1 2 3 4 5; do
        i=$(( i + 1 ))
        flag="${DEMO_FLAGS[$(( i % ${#DEMO_FLAGS[@]} ))]}"
        for url in "$BASE/evaluate?user_id=user-$(( RANDOM % 1000 ))&flag_name=$flag" "$BASE/flags/$flag"; do
          code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Authorization: Bearer $API_KEY" "$url" || echo 000)
          if [[ "$code" =~ ^2 ]]; then ok=$(( ok + 1 )); else err=$(( err + 1 )); fi
        done
      done
      printf '%s  ok=%-3s erro=%-3s\n' "$(date +%H:%M:%S)" "$ok" "$err"
      sleep 1
    done
    ;;

  chaos)
    ACTION="${1:-status}"
    MASTER_KEY="$(secret_value auth-service auth-service-secret MASTER_KEY)"
    case "$ACTION" in
      on)     body='{"enabled": true}' ;;
      off)    body='{"enabled": false}' ;;
      status) body='' ;;
      *) echo "uso: chaos on|off|status" >&2; exit 1 ;;
    esac
    if [[ -z "$body" ]]; then
      curl -sS "$BASE/admin/chaos" -H "Authorization: Bearer $MASTER_KEY"; echo
    else
      curl -sS -X POST "$BASE/admin/chaos" -H "Authorization: Bearer $MASTER_KEY" \
        -H 'Content-Type: application/json' -d "$body"; echo
    fi
    ;;

  acompanhar)
    echo "Pods do auth-service (Ctrl+C para sair). O self-healing aparece como pod novo + antigo Terminating."
    K -n auth-service get pods -l app=auth-service -o wide --watch
    ;;

  *)
    sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
