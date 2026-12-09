# Streaming con Kafka y mensajería con RabbitMQ

Cómo se reparte el trabajo entre los dos brokers, cómo está armado cada cluster
y cómo se revisa en vivo. Sirve de guion para la presentación (EP6).

## Cuándo RabbitMQ y cuándo Kafka

RabbitMQ reparte **tareas que se hacen una vez**: auditar un cambio, descontar o
devolver stock, avisar al cliente. Cada cola tiene un dueño, un mensaje se
confirma (ACK) y desaparece, y si falla va a su DLQ.

Kafka guarda el **flujo de hechos**: cada cambio de una orden queda en un log
ordenado y retenido 7 días. Varios consumidores lo leen a su ritmo, cada uno
con su propio offset, y cualquiera puede volver a leerlo desde el inicio (así
report rearma su panel al arrancar).

| | RabbitMQ | Kafka |
|---|---|---|
| Para qué | Tareas obligatorias, una vez | Analítica y reacción en tiempo real |
| Qué pasa con el mensaje | Se confirma y se borra | Queda en el log (retención) |
| Reparto | Una cola por consumidor | Consumer groups sobre particiones |
| Orden | Por cola | Por partición (clave = orden) |
| Errores | DLQ por cola | Reintentos + dead letter topic (`.DLT`) |
| Si el broker cae | workorders no confirma la transacción (el usuario reintenta) | La orden se guarda igual; el streaming es analítica |

## Cluster de Kafka (`docker-compose-kafka.yml`)

- **3 Zookeeper** (`zookeeper1..3`): mantienen los metadatos del cluster y eligen
  el controlador. Con 3 nodos hay quórum con uno caído (2 de 3).
- **3 brokers** (`kafka1..3`), cada uno en un rack distinto (`zona-a/b/c`): Kafka
  reparte las réplicas de una partición en racks distintos.
- Dos listeners: `INTERNO` (`kafkaN:29092`) para los contenedores y `EXTERNO`
  (`${KAFKA_PUBLIC_HOST}:9092-9094`) para clientes fuera de Docker.
- `default.replication.factor=3`, `min.insync.replicas=2`,
  `unclean.leader.election.enable=false`, `auto.create.topics.enable=false`:
  los tópicos se crean a propósito, con 3 réplicas, y con `acks=all` una
  escritura se confirma cuando 2 de las 3 réplicas la tienen. El cluster sigue
  aceptando escrituras con un broker caído y no pierde datos.
- `kafka-init` crea los tópicos con `compose/kafka/crear-topicos.sh` (idempotente).
- **Kafka UI** en `http://<host>:8090` (usuario y clave en `.env`): brokers,
  tópicos, particiones, mensajes, consumer groups y su lag.

## Tópicos

| Tópico | Part. | Réplicas | cleanup.policy | Retención | Clave | Productor | Consumidores (grupo) |
|---|---|---|---|---|---|---|---|
| `digitalfix.ordenes.actividad` | 3 | 3 | delete | 7 días | `ordenId` | workorders | report (`report-tiempo-real`), BFF (`bff-panel-<host>`) |
| `digitalfix.sla.alertas` | 3 | 3 | compact,delete | 30 días | `ordenId:tipo` | report | notify (`notify-avisos-sla`), BFF (`bff-panel-<host>`) |
| `digitalfix.ordenes.actividad.DLT` | 3 | 3 | delete | 14 días | la original | report (errores) | revisión en Kafka UI |
| `digitalfix.sla.alertas.DLT` | 3 | 3 | delete | 14 días | la original | notify (errores) | revisión en Kafka UI |

- **Particiones y clave.** Todos los eventos de una orden llevan la misma clave
  y caen en la misma partición: se leen en el orden en que ocurrieron. Con 3
  particiones, hasta 3 consumidores de un grupo trabajan en paralelo.
- **compact,delete en las alertas.** Kafka conserva el último mensaje de cada
  clave: quien lee el tópico desde el inicio ve el estado actual de cada alerta
  (activa o resuelta) sin recorrer toda la historia; lo de más de 30 días se borra.

## Diseño del evento

`ActividadOrdenEvento` (JSON, sin cabeceras de tipo: cada consumidor tiene su DTO):

```json
{"version": 1, "eventoId": "…", "tipo": "POR_REASIGNAR", "ordenId": 42, "empresaId": 7,
 "servicioId": 3, "estadoAnterior": "EN_DESPLAZAMIENTO", "estadoNuevo": "POR_REASIGNAR",
 "tecnicoId": 5, "tecnicoNombre": "Ana", "autorId": "…", "autorNombre": "Ana",
 "nota": "Pinchazo en la ruta", "ordenCreadaEn": "…", "ocurridoEn": "…",
 "correlacionId": "…", "creadorId": "…"}
```

- `version`: el consumidor rechaza (al .DLT) una versión que no conoce.
- `eventoId`: idempotencia; Kafka entrega "al menos una vez".
- `estadoAnterior`: distingue una asignación de una reasignación.
- `empresaId`: aislamiento por empresa en report y en el BFF.
- `correlacionId`: el mismo id que viaja por HTTP y RabbitMQ.

## Flujo de punta a punta

1. El técnico libera la orden en el frontend → BFF (JWT, rol) → workorders.
2. workorders guarda (POR_REASIGNAR, sin técnico), publica en RabbitMQ dentro de
   la transacción y, **después del commit**, en `digitalfix.ordenes.actividad`
   (`acks=all`, idempotente).
3. RabbitMQ: audit registra quién y por qué, notify avisa al cliente que tendrá
   otro técnico.
4. Kafka: report (grupo `report-tiempo-real`, 3 consumidores) actualiza el panel
   en memoria y el detector de SLA publica `SIN_TECNICO` en `digitalfix.sla.alertas`
   en el mismo segundo.
5. notify (grupo `notify-avisos-sla`) avisa al supervisor; el BFF (un grupo por
   instancia) reenvía actividad y alerta por SSE a los navegadores de la empresa.
6. El supervisor ve la alerta en el panel en vivo y reasigna; la alerta se
   publica como resuelta (misma clave, `activa=false`).

## Consumer groups: reparto y difusión

- **Reparto** (report, notify): todas las instancias comparten el grupo y Kafka les
  reparte las particiones. Cada evento lo procesa una sola instancia. Al entrar o
  salir una, el grupo se rebalancea (`CooperativeStickyAssignor`: solo se mueven
  las particiones necesarias).
- **Difusión** (BFF): cada instancia tiene su propio grupo porque cada una tiene
  sus propias conexiones SSE abiertas; todas reciben todos los eventos.

## Manejo de errores en los consumidores

| Situación | report | notify | BFF |
|---|---|---|---|
| JSON ilegible | `ErrorHandlingDeserializer` → .DLT con los bytes originales | `MensajeInvalido` → .DLT | se registra y se salta |
| Evento que no cumple el contrato | `EventoInvalido` → .DLT sin reintentos | `MensajeInvalido` → .DLT | se salta |
| Falla pasajera | 3 reintentos (1, 2, 4 s) → .DLT | 3 reintentos → .DLT | — |

Cada mensaje en un .DLT lleva en cabeceras el tópico, la partición, el offset de
origen y la excepción. Los offsets se confirman por registro, después de
procesar (`enable-auto-commit=false`, `ack-mode=record`).

## Administración y métricas

`ms-digitalfix-kafkaadmin` (por el BFF en `/api/admin/kafka/**`, solo ADMIN, y en
la pantalla *Mensajería* del frontend):

- Tópicos: crear, listar, describir (líder, réplicas, ISR, offsets, mensajes),
  cambiar configuración, aumentar particiones y borrar con confirmación. Los de
  la solución están protegidos.
- Consumer groups: miembros y sus particiones, **offset confirmado, offset final
  y lag** por partición y total; mover offsets al inicio (reprocesar) o al fin.
- Cluster: brokers, racks y controlador.

Qué mirar en la demo:

- **Lag**: detener ms-report, crear y mover órdenes, ver crecer el lag de
  `report-tiempo-real` en Kafka UI o en *Mensajería*; levantar report y ver que
  baja a 0 y el panel se pone al día.
- **Réplicas**: `docker stop kafka2`; los tópicos quedan sub-replicados (ISR 2 de 3)
  y la aplicación sigue funcionando; `docker start kafka2` y el ISR vuelve a 3.
- **DLT**: publicar un JSON roto en `digitalfix.ordenes.actividad` desde Kafka UI y
  verlo en `.DLT` con la excepción en las cabeceras, sin que report se detenga.

## Casos de uso en tiempo real

- Panel del supervisor: abiertas por estado, lo de la última hora, eventos por
  minuto, tiempo medio hasta asignar y feed de movimientos.
- Alertas de SLA: sin asignar más de 30 min, técnico que libera la orden
  (inmediata), más de 90 min en camino, más de 240 min en ejecución.
- Cliente: ve en vivo cuando el técnico va en camino o cuando cambia de técnico.
- Listados y detalle de órdenes que se actualizan solos.

## RabbitMQ en cluster (`docker-compose-datos.yml`)

- Dos nodos (`rabbitmq1`, `rabbitmq2`) con la misma cookie Erlang, hostname fijo
  y volumen propio (las colas durables y sus mensajes sobreviven a reinicios).
- La topología completa (exchanges, colas, DLQ y bindings) está centralizada en
  `compose/rabbitmq/definitions.json`, que `rabbitmq-topologia` importa al
  arrancar por la API de administración, más la política de espejado `digitalfix-espejo` (ha-mode all).
- Exchanges: `ordenes.negocio.exchange` y `usuarios.negocio.exchange` (topic),
  `catalogo.stock.exchange` (direct). Cada cola tiene su `.dlq` por el exchange
  por defecto.
- Los clientes reciben los dos nodos (`SPRING_RABBITMQ_ADDRESSES`): si uno cae se
  reconectan al otro.
- Detalle del panel en vivo detrás de API Gateway (REST API con streaming): [streaming-en-aws.md](streaming-en-aws.md).
