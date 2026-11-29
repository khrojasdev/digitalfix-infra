#!/bin/sh
# Importa la topología centralizada (definitions.json) en el cluster de
# RabbitMQ por la API de administración. Es idempotente: declarar algo que ya
# existe con los mismos parámetros no cambia nada.
#
# definitions.json es la fuente única de exchanges, colas, DLQ, bindings y la
# política de espejado. Los microservicios declaran lo mismo al conectarse
# (para poder arrancar aunque este job no haya corrido), con los mismos
# nombres y argumentos.
set -eu

HOST="${RABBITMQ_MGMT_URL:-http://rabbitmq1:15672}"
echo "Esperando la API de administración en ${HOST}..."
i=0
until curl -sf -u "${RABBITMQ_USER}:${RABBITMQ_PASSWORD}" "${HOST}/api/overview" >/dev/null; do
  i=$((i + 1))
  [ "$i" -ge 60 ] && echo "RabbitMQ no respondió a tiempo" && exit 1
  sleep 2
done

curl -sf -u "${RABBITMQ_USER}:${RABBITMQ_PASSWORD}" \
  -H "content-type: application/json" \
  -X POST --data @/definitions.json \
  "${HOST}/api/definitions"

echo "Topología importada. Nodos del cluster:"
curl -sf -u "${RABBITMQ_USER}:${RABBITMQ_PASSWORD}" "${HOST}/api/nodes" | grep -o '"name":"rabbit@[^"]*"' || true
