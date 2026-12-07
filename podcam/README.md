# Podcam

Usa la camara y el microfono del celular como webcam del PC (estilo DroidCam), por **WiFi o USB**.

| Pieza | Carpeta | Estado |
|---|---|---|
| App **Android** (Google Play) | `android/` | compila, APK en `dist/` |
| App **iPhone** (App Store) | `apple/iOS` | compila en CI; falta firmar con tu cuenta de Apple Developer |
| Cliente **Mac** con camara virtual propia | `apple/Mac` + `apple/CameraExtension` | compila en CI; la extension de camara exige firma Developer ID |
| Cliente **Windows** con camara virtual propia | `windows/` | compila en CI; camara virtual integrada en Windows 11 |
| Pagina web + `podcam.py` (alternativa sin instalar nada) | `static/`, `podcam.py` | funciona en Windows, Mac y Linux con OBS |

Todas las apps del celular hablan el mismo protocolo: **MPEG-TS (H.264 + AAC) por TCP en el puerto 4747**
y se anuncian en la red como `_podcam._tcp` (Bonjour/mDNS). Los clientes de PC encuentran solos los
celulares de la red y los conectados por cable:

- **Android por USB:** `adb forward tcp:4747 tcp:4747` (el cliente lo hace solo si encuentra `adb`;
  necesita *Depuracion USB*). **Sin depuracion:** activa el *Anclaje USB* del celular (la app lo sugiere al
  detectar el cable); crea una red por el cable y el PC encuentra el celular como si fuera WiFi. Funciona
  en Windows; en Mac depende del modelo (los que usan NCM). El PC podria usar los datos moviles para internet.
- **iPhone por USB:** a traves de usbmuxd (en Mac viene con el sistema; en Windows lo instala la app
  *Dispositivos Apple* o iTunes). No hace falta WiFi.

## Clientes de PC

### Windows (`windows/`)

App WPF (.NET 8) + `podcam_native.dll` (decodifica H.264/AAC con Media Foundation) +
`podcam_vcam.dll` (camara virtual "Podcam" de Windows 11 via `MFCreateVirtualCamera`, sin drivers).

- Elige el celular en la lista (o escribe su IP), marca **Camara virtual "Podcam"** y eligela en Zoom,
  Teams, Meet, OBS... La camara existe mientras la app esta abierta.
- El instalador debe registrar la camara una vez como administrador:
  `regsvr32 C:\ProgramData\Podcam\podcam_vcam.dll` (la DLL tiene que estar en una carpeta que pueda leer
  el servicio *Windows Camera Frame Server*, no en la carpeta del usuario).
- Windows 10 no tiene camara virtual integrada: ahi usa OBS (Fuente multimedia `tcp://IP:4747`).
- Compilar: `cmake -S native -B native/build -A x64 && cmake --build native/build --config Release`
  y `dotnet publish Podcam.App -c Release`. El CI publica el artefacto `Podcam-windows`.

### Mac (`apple/Mac`)

App SwiftUI + extension de camara CoreMediaIO ("Podcam" aparece como camara en FaceTime, Zoom, Meet, OBS...).

- Generar el proyecto: `cd apple && xcodegen`, poner tu `DEVELOPMENT_TEAM` en `project.yml`.
- macOS solo carga extensiones de camara firmadas: hace falta la cuenta de Apple Developer
  (firma *Developer ID* + notarizacion para repartirla fuera de la App Store). La app debe estar en
  `/Applications` y la primera vez hay que aprobar la extension en *Ajustes del Sistema › General › Elementos de inicio y extensiones*.
- Sin cuenta, para pruebas: `systemextensionsctl developer on` con SIP desactivado.

### OBS (Mac y Windows): plugin Podcam

El plugin (`obs-plugin/`) agrega a OBS una fuente nativa **Podcam** (video y audio del celular, en su
resolucion original hasta 4K, sin recomprimir) y un dock **Podcam** para controlar la camara: trasera/frontal,
zoom, linterna, microfono, pausa, enfoque (automatico, fijo o manual con deslizador) y bloqueo de exposicion.

1. Descarga `Podcam-obs-plugin-mac.zip` o `Podcam-obs-plugin-windows.zip`, descomprime y ejecuta
   **Instalar en OBS** (en Mac, la primera vez: clic derecho › Abrir). Reinicia OBS.
   Tambien se instala desde la app Podcam del computador: pestana **Salida › Instalar plugin de OBS**.
2. Abre Podcam en el celular y pulsa **Iniciar**. En OBS › **Fuentes › + › Podcam**: se conecta solo,
   **sin abrir la app Podcam del computador**. Busca en este orden: iPhone por cable (usbmuxd), Android por
   cable (depuracion USB con el servidor adb en marcha), WiFi (Bonjour, solo en Mac por ahora) y la app
   Podcam del computador si esta abierta. Tambien se puede escribir la IP del celular.
3. OBS › **Docks › Podcam** para los controles de la camara.

La fuente solo se conecta y decodifica mientras se muestra en OBS (opcion para dejarla siempre conectada).

El dock tambien trae:
- **Resolucion y calidad** del celular (las opciones que ofrece su camara), que se cambian en vivo sin
  tocar el telefono. Necesita la app del celular al dia.
- **Imagen**: exposicion, contraste, saturacion, temperatura, tinte, vineta, zoom digital, espejo y giro,
  con los ajustes rapidos Natural, Calido, Estudio y B/N. Los aplica el plugin sobre la fuente y se guardan
  con ella (tambien estan en las propiedades de la fuente). Con todo en neutro no cuestan nada.
- **Actualizaciones**: al abrir OBS (y cada 6 horas) consulta `latest.json` de la Release; si hay version
  nueva avisa con la lista de novedades y la instala desde el dock (descarga, verifica el SHA-256 y reemplaza
  el plugin; hay que reiniciar OBS). Las novedades salen de `NOVEDADES.txt`: una linea por cambio, se
  edita antes de publicar.

Requiere OBS 31 o posterior. Los efectos de fondo (desenfoque, etc.) de la app de Mac no estan en el plugin.

Sin plugin sigue funcionando la **Fuente multimedia**: desmarca *Archivo local*, entrada
`tcp://127.0.0.1:4748`, formato de entrada `mpegts`.

Si el celular se desconecta (por ejemplo al bloquear el iPhone), la app del PC reintenta cada 2 s y vuelve sola.

## App iPhone (`apple/iOS`)

Camara → H.264 (VideoToolbox) hasta 4K, microfono → AAC, servidor en el puerto 4747 con Bonjour.
iOS no permite usar la camara con el iPhone bloqueado ni en segundo plano: la app tiene un modo
"Pantalla negra" para dejarlo transmitiendo sin gastar pantalla, y al volver a la app todo se reconecta solo. Funciona por WiFi
y por cable con el cliente de Mac o Windows. Para la App Store: pon tu Team ID en `apple/project.yml`,
`xcodegen`, abre `Podcam.xcodeproj`, *Product › Archive* y sube con Xcode Organizer.

## App Android nativa

Camara → H.264 por hardware, microfono → AAC 48 kHz, empaquetado en MPEG-TS y servido por TCP
en el puerto **4747** del celular. OBS, VLC y ffmpeg lo leen sin nada extra.

**Instalar:** copia `dist/Podcam-0.1.0-debug.apk` al celular y abrelo (permite *Instalar apps desconocidas*),
o `adb install dist/Podcam-0.1.0-debug.apk`. Acepta los permisos de camara, microfono y notificaciones.
Requiere Android 8.0 o superior. La app se usa en horizontal.

**Conectar por USB (sin WiFi):**
1. Activa *Opciones de desarrollador › Depuracion USB* y conecta el cable (acepta el aviso del celular).
2. Instala [Platform-Tools](https://developer.android.com/tools/releases/platform-tools) (trae `adb`).
3. En la app pulsa **Iniciar**. En el PC: `python3 podcam.py usb`
   (equivale a `adb forward tcp:4747 tcp:4747`; con `--play` lo abre en ffplay).
4. En OBS: **Fuente › Fuente multimedia**, desmarca *Archivo local*, entrada `tcp://127.0.0.1:4747`,
   formato de entrada `mpegts`. Luego **Iniciar camara virtual**.

**Conectar por WiFi:** misma red; en OBS usa la URL `tcp://<IP-del-celular>:4747` que muestra la app
(o `python3 podcam.py wifi <IP> --play`).

En la app eliges camara trasera/frontal, 1080p/720p/480p, 4-16 Mbps y microfono si/no; los cambios se aplican
sin desconectar el PC. Sigue transmitiendo con la pantalla apagada (notificacion con boton *Detener*).

**Compilar:** `cd android && ./gradlew assembleDebug` (necesita el Android SDK con `sdk.dir` en `local.properties`
o `ANDROID_HOME`). Para publicar en Google Play: crea tu propia clave de firma y genera `bundleRelease`.

## Pagina web + OBS (sin instalar app, tambien Linux)

1. Instala Python 3.8+ y [OBS Studio](https://obsproject.com) en el PC.
2. Ejecuta `python3 podcam.py` (en Windows: `py podcam.py`).
3. Conecta el celular:
   - **WiFi:** abre en el celular la URL `https://<IP-del-PC>:8443` que muestra el script y acepta
     el aviso del certificado (es un certificado local autofirmado; HTTPS es obligatorio para usar la camara).
   - **USB (Android):** activa *Depuracion USB* y ejecuta `adb reverse tcp:8080 tcp:8080`,
     luego abre `http://localhost:8080` en el celular. Ver la nota sobre USB abajo.
4. En el celular pulsa **Iniciar** (elige camara trasera/frontal y resolucion).
5. En OBS: **Fuente › Navegador**, URL `http://localhost:8080/viewer?hud=0`, 1920×1080,
   marca *Controlar audio a traves de OBS*. Luego **Iniciar camara virtual**.
   Zoom, Meet, Resolve, etc. veran "OBS Virtual Camera".

Para solo mirar o grabar, basta abrir `http://localhost:8080/viewer` en el navegador del PC.

## Permisos en macOS (sin pagar Apple Developer)

- `podcam.py` es un script, no una app: no pasa por Gatekeeper ni necesita firma.
- La primera vez macOS puede pedir permiso para aceptar conexiones de red entrantes: **Permitir**.
- OBS pide permiso de *Grabacion de pantalla* y la camara virtual se activa desde OBS
  (la extension de camara de OBS ya va firmada y notarizada por OBS).
- El modo pagina web no instala extensiones del sistema (el cliente Mac nativo si, ver arriba).

## Nota sobre USB (solo pagina web)

`adb reverse` lleva por el cable la pagina y la senalizacion (TCP). El video WebRTC va por UDP, asi que el
celular y el PC necesitan una red en comun:
- celular y PC en el mismo WiFi (el cable solo da estabilidad a la senalizacion), o
- **Anclaje USB** activado en el celular (crea una red por el cable; funciona sin WiFi).
  En Windows y Linux suele funcionar directo; en macOS depende del modelo de Android.
  En iPhone el equivalente es *Compartir Internet* por cable, que macOS soporta de serie.

## Limitaciones

- Pagina web: un celular y un visor a la vez; mantener la pantalla encendida y el navegador en primer plano.
- En Windows, `openssl` viene con Git for Windows; sin `openssl` no hay HTTPS y solo funciona el modo USB.
- Pagina web: probada de extremo a extremo con Chromium y camara simulada en Linux.
- App nativa: compila y pasa lint; el empaquetado MPEG-TS y el servidor TCP se probaron con ffmpeg
  (video y audio decodifican sin errores, un cliente que entra a mitad arranca en un keyframe).
  Camara, microfono y servicio no se pudieron probar aqui: falta probar en un celular real y con OBS.
- La imagen sale en horizontal segun el sensor; si en algun modelo sale girada, avisa.
