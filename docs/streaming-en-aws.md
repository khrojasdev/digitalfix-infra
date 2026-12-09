# Panel en vivo (SSE) detrás de API Gateway

El panel en vivo recibe los eventos de Kafka por **Server-Sent Events**: el
navegador abre `GET /api/stream/panel` y el BFF va escribiendo cada evento en
esa misma respuesta, que no termina nunca.

## Por qué no pasa por el API Gateway de la aplicación

La aplicación se publica con un **API Gateway HTTP API**. Ese tipo de API:

- **guarda la respuesta completa** antes de mandarla al navegador. Una
  respuesta SSE no termina, así que nunca manda nada;
- **corta toda petición a los 30 segundos**. El navegador recibe un `503`.

No hay ajuste del HTTP API que lo cambie. El *response streaming* de API
Gateway existe solo en los **REST API**, con integraciones `HTTP_PROXY` o
`AWS_PROXY`, y deja una conexión abierta hasta 15 minutos (5 minutos sin
datos en un endpoint Regional; el BFF manda un latido cada 25 s).

## Cómo queda

```
Navegador ──► API Gateway HTTP API (6c25bmazsa) ──► nginx del frontend ──► BFF     todo lo demás
Navegador ──► API Gateway REST API (streaming)  ──► nginx del frontend ──► BFF     solo /api/stream/panel
```

- El resto de la aplicación no cambia: página, login y API siguen por el HTTP API.
- El REST API tiene **una sola ruta**, `GET /api/stream/panel` (más su
  `OPTIONS` para CORS), con *Response transfer mode = Stream*.
- Apunta al **mismo nginx del frontend** al que ya apunta el HTTP API. El
  nginx deja pasar el SSE sin almacenarlo (`proxy_buffering off`) y responde
  el CORS (ver `default.conf` en `digitalfix-frontend`).
- El frontend lee la dirección del canal de `/config/en-vivo.json`
  (`canalUrl`), que entrega el mismo nginx. Si está vacía, el canal va por la
  dirección de la página, como antes.
- Mientras el canal no está conectado, las pantallas se refrescan solas cada
  3 s. Al conectarse o reconectarse se ponen al día una vez y desde ahí viven
  de los eventos. El panel dice **En vivo** solo con el canal conectado.

## Paso a paso en la consola de AWS

**0. Anota el host del frontend.** En *API Gateway → (el HTTP API de la
aplicación) → Integrations*, abre la integración de la ruta `/{proxy+}` y
copia el host de su URL (por ejemplo `ec2-54-1-2-3.compute-1.amazonaws.com`).
Lo llamamos `HOST_FRONTEND`.

**1. Crear el REST API.** *API Gateway → Create API → REST API → Build*.

| Campo | Valor |
|---|---|
| API details | New API |
| API name | `digitalfix-canal-en-vivo` |
| API endpoint type | **Regional** |

**2. Crear la ruta `/api/stream/panel`.** Con `/` seleccionado: *Create
resource*, nombre `api`. Con `/api`: *Create resource*, nombre `stream`. Con
`/api/stream`: *Create resource*, nombre `panel`. No marques *CORS* en
ninguno: el CORS lo responde nginx.

**3. Método GET en modo streaming.** Con `/api/stream/panel`: *Create method*.

| Campo | Valor |
|---|---|
| Method type | `GET` |
| Integration type | `HTTP` |
| HTTP proxy integration | **activado** |
| HTTP method | `GET` |
| Endpoint URL | `http://HOST_FRONTEND/api/stream/panel` |
| Response transfer mode | **Stream** |
| Integration timeout | el máximo que permita (con Stream, hasta 900000 ms) |

**4. Método OPTIONS (CORS).** Con `/api/stream/panel`: *Create method*,
`OPTIONS`, integración `HTTP` con *HTTP proxy integration* activado, HTTP
method `OPTIONS` y la **misma Endpoint URL**. El transfer mode puede quedar
en *Buffered*.

**5. Desplegar.** *Deploy API → New stage*, nombre `prod`. Copia el
*Invoke URL*: `https://<id>.execute-api.us-east-1.amazonaws.com/prod`.

> Cada cambio en el REST API necesita **Deploy API** otra vez para valer.

**6. Decirle al frontend dónde está el canal.** En el EC2 del frontend, en
`default.conf`, pon el Invoke URL en `canalUrl` y recarga nginx:

```nginx
location = /config/en-vivo.json {
    ...
    return 200 '{"canalUrl":"https://<id>.execute-api.us-east-1.amazonaws.com/prod"}';
}
```

```bash
docker exec digitalfix-frontend nginx -t && docker exec digitalfix-frontend nginx -s reload
```

Si la página se abre desde otra dirección que
`https://6c25bmazsa.execute-api.us-east-1.amazonaws.com`, agrégala también al
`map $origen_canal` del mismo archivo.

### Sobre la autorización del REST API

El método queda sin autorizador en el gateway (*Authorization: NONE*). No
queda abierto: el BFF valida el token de Entra ID en cada conexión (firma,
emisor y audiencia) y sin token responde `401`. Los REST API no tienen el
autorizador JWT simple de los HTTP API; si se quiere validar también en el
gateway hay que agregar un *Lambda authorizer*.

## Cómo comprobarlo

**1. Desde cualquier terminal**, con un token copiado de DevTools (cabecera
`Authorization` de cualquier petición `/api/...`, sin la palabra `Bearer`):

```bash
curl -N -H "Accept: text/event-stream" -H "Authorization: Bearer TOKEN" \
  https://<id>.execute-api.us-east-1.amazonaws.com/prod/api/stream/panel
```

Tiene que aparecer **al instante** `event:conectado` y después `:latido`
cada 25 s. Con la conexión abierta, cambia una orden en la web: aparece un
`event:actividad` en menos de un segundo.

**2. En el navegador**, en el panel del ADMIN o SUPERVISOR:

- el indicador dice **En vivo** con el punto verde latiendo;
- en DevTools → Network, la petición `panel` va a `<id>.execute-api...`, con
  estado `200`, y queda abierta;
- en otra ventana, cambia una orden: el panel, el listado y *Mis órdenes*
  del técnico se actualizan solos, sin esperar los 3 s.

## Si algo falla

| Síntoma | Causa probable |
|---|---|
| `{"message":"Missing Authentication Token"}` | La URL no tiene `/prod`, la ruta está mal escrita o falta *Deploy API* |
| Error de CORS en la consola del navegador | El origen de la página no está en el `map $origen_canal` de `default.conf`, o falta el método `OPTIONS` |
| `504` o corte a los ~30 s | El GET no quedó en *Response transfer mode = Stream*, o no se volvió a desplegar |
| `401` | Token vencido o de otra aplicación |
| `403` | El rol no tiene canal (todos los roles de la aplicación lo tienen) |
| Conecta (`event:conectado`) pero no llegan eventos | Kafka → BFF: en Kafka UI el grupo `bff-panel-<host>` tiene que tener miembros, y `docker logs ms-bff \| grep "partitions assigned"` mostrar las particiones |
| Se corta cada 15 minutos | Es el máximo del streaming de API Gateway; el frontend reconecta solo y se pone al día |
