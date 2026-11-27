#!/usr/bin/env bash
# Crea los tópicos de DigitalFix con su configuración. Idempotente: si un
# tópico ya existe, solo se le vuelve a aplicar la configuración.
#
# Se usa desde el contenedor kafka-init del compose, o a mano:
#   docker exec -it kafka1 bash /crear-topicos.sh   (montándolo antes)
set -euo pipefail

BOOTSTRAP="${BOOTSTRAP:-kafka1:29092,kafka2:29092,kafka3:29092}"
PARTICIONES=3
REPLICAS=3

# crear <tópico> <clave=valor>... : cada configuración va como un argumento
# aparte, así un valor con comas (cleanup.policy=compact,delete) no se parte.
crear() {
  local nombre="$1"; shift
  local args=() alter=() par clave valor
  for par in "$@"; do
    args+=(--config "$par")
    clave="${par%%=*}"; valor="${par#*=}"
    # kafka-configs separa por comas: los valores-lista van entre corchetes.
    [[ "$valor" == *,* ]] && valor="[$valor]"
    alter+=("$clave=$valor")
  done
  echo ">> ${nombre}"
  kafka-topics --bootstrap-server "$BOOTSTRAP" --create --if-not-exists \
    --topic "$nombre" --partitions "$PARTICIONES" --replication-factor "$REPLICAS" "${args[@]}"
  # Si el tópico ya existía, deja su configuración como la declarada aquí.
  kafka-configs --bootstrap-server "$BOOTSTRAP" --alter --entity-type topics \
    --entity-name "$nombre" --add-config "$(IFS=,; echo "${alter[*]}")" >/dev/null
}

# 1) Actividad de las órdenes: cada creación, asignación y cambio de estado.
#    Es un registro de hechos que se re-lee para analítica: se conserva 7 días
#    y se borra por tiempo (cleanup.policy=delete). La clave es el ordenId, así
#    todos los eventos de una orden caen en la misma partición y en orden.
crear digitalfix.ordenes.actividad \
  cleanup.policy=delete retention.ms=604800000 min.insync.replicas=2 \
  compression.type=producer max.message.bytes=1048576

# 2) Alertas de SLA: una por orden atrasada. Con compactación (clave ordenId)
#    queda siempre la última alerta de cada orden; además se borran pasados
#    30 días para no crecer sin límite.
crear digitalfix.sla.alertas \
  cleanup.policy=compact,delete retention.ms=2592000000 segment.ms=86400000 \
  min.compaction.lag.ms=60000 min.insync.replicas=2

# Tópicos de errores (DLT): reciben lo que un consumidor no pudo procesar
# después de sus reintentos. Mismas particiones que el original (el
# DeadLetterPublishingRecoverer conserva la partición) y 14 días de retención
# para revisarlos con calma.
crear digitalfix.ordenes.actividad.DLT cleanup.policy=delete retention.ms=1209600000 min.insync.replicas=2
crear digitalfix.sla.alertas.DLT cleanup.policy=delete retention.ms=1209600000 min.insync.replicas=2

echo
kafka-topics --bootstrap-server "$BOOTSTRAP" --describe --topic 'digitalfix\..*' | grep -E '^Topic:' || true
echo "Tópicos listos."
