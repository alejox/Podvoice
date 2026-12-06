# Publicacion y actualizaciones automaticas

Cada vez que se sube algo a `podcam/` en la rama principal del repo (o en la rama de desarrollo),
GitHub Actions compila todo con un numero de version nuevo (`0.1.<numero de build>`) y:

| Plataforma | Como le llega la version nueva | Que hace falta |
|---|---|---|
| **Mac** | La app revisa cada 30 min (y al abrir) la Release `podcam-latest`, descarga el DMG, comprueba su huella SHA-256 y se reinstala sola cuando no hay un celular conectado. | Nada. La app debe estar en **Aplicaciones**. |
| **Windows** | Igual, con el ZIP. Si cambio la camara virtual, Windows pide permiso de administrador una vez para registrarla. | Nada. La carpeta de Podcam debe ser tuya (p. ej. Documentos\Podcam, no Archivos de programa). |
| **Android** | Se sube a **Google Play** (pista interna) y Play la actualiza en los celulares. | Configurar los secretos de abajo (una vez). |
| **iPhone** | Se sube a **TestFlight / App Store Connect**; TestFlight la actualiza en el iPhone. | Cuenta de Apple Developer de pago + secretos de abajo. |

Las descargas manuales y el manifiesto estan siempre en
https://github.com/alejox/Podvoice/releases/tag/podcam-latest (`latest.json`).

Los secretos se crean en GitHub: **repo › Settings › Secrets and variables › Actions › New repository secret**.
Mientras falten, esos pasos de CI se saltan sin fallar.

## Google Play (Android)

1. **Clave de subida** (una vez, en tu computador, guardala bien):
   `keytool -genkeypair -v -keystore podcam-upload.jks -alias podcam -keyalg RSA -keysize 2048 -validity 10000`
2. En **Play Console** crea la app con el paquete `com.podvoice.podcam` y sube a mano el primer
   `.aab` (Play exige que la primera subida sea manual). Para generarlo:
   `PODCAM_KEYSTORE=$PWD/podcam-upload.jks PODCAM_KEYSTORE_PASSWORD=... PODCAM_KEY_ALIAS=podcam PODCAM_KEY_PASSWORD=... ./gradlew bundleRelease`
   (en `podcam/android`; el archivo queda en `app/build/outputs/bundle/release/app-release.aab`).
3. **Cuenta de servicio**: Google Cloud Console › crea una cuenta de servicio con una clave JSON;
   en Play Console › Usuarios y permisos › invitala con permiso para publicar en la app.
4. Secretos en GitHub:
   - `PLAY_SERVICE_ACCOUNT_JSON`: el contenido del JSON.
   - `ANDROID_KEYSTORE_BASE64`: `base64 -i podcam-upload.jks` (Mac) o `base64 -w0 podcam-upload.jks` (Linux).
   - `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` (`podcam`), `ANDROID_KEY_PASSWORD`.
5. Opcional (Settings › Variables): `PLAY_TRACK` (`internal`, `alpha`, `beta`, `production`) y
   `PLAY_STATUS` (`completed`; usa `draft` mientras la app no haya pasado la primera revision de Google).

## App Store / TestFlight (iPhone)

1. Con la cuenta de Apple Developer activa, en **App Store Connect › Apps** crea la app con el
   Bundle ID `com.podvoice.podcam`.
2. **App Store Connect › Usuarios y acceso › Integraciones › Claves de API** › crea una clave con rol
   **Admin** (la firma la gestiona Xcode en la nube) y descarga el `.p8`.
3. Secretos en GitHub:
   - `APPLE_TEAM_ID`: tu Team ID (developer.apple.com › Cuenta › Membresia).
   - `ASC_KEY_ID` y `ASC_ISSUER_ID`: aparecen junto a la clave.
   - `ASC_KEY_P8`: el contenido completo del archivo `.p8`.
4. Cada build aparece en TestFlight al terminar el procesamiento de Apple (unos minutos). Instala la app
   **TestFlight** en el iPhone y activa las actualizaciones automaticas. Para la App Store, envia esa
   build a revision desde App Store Connect.

Con la misma cuenta se puede firmar y notarizar la app de Mac (Developer ID) para que la camara
virtual "Podcam" funcione; esa parte aun no esta en CI.
