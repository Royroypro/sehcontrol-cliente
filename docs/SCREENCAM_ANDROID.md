# ScreenCam en Android: estado y cómo continuar

Rama de trabajo: `feat/screencam-android`. Objetivo: que un DVR grabe la
pantalla de los teléfonos del negocio (solo pantalla, misma red WiFi).

## Estado

- Etapa 1 hecha: un POCO con Android 17 transmite a 1920x1080 y se ve en VLC,
  con usuario y contraseña obligatorios.
- El panel apaga y enciende ScreenCam con la app cerrada, sin iniciar el
  servicio de compartir pantalla.
- Probado en el POCO con la captura concedida por USB: sigue al apagar la
  pantalla, y al reabrir la app Android la aprueba sin mostrar la ventana.
- Probado con la app ScreenCam: tras reiniciar vuelve a capturar sola, segundos
  después del primer desbloqueo.
- Programado, **sin probar**: que la alarma levante el servicio si el teléfono
  lo cierra.
- Programado, **sin probar en un teléfono**: el sonido, la imagen mínima con la
  pantalla apagada, y la IP actualizada cada 5 segundos aunque no transmita.
- Sin probar: el DVR real.

## Decisiones

- En Android, ScreenCam es una aplicación aparte y Sehcontrol no la tiene. Las
  dos salen del mismo código: ver más abajo.
- `ScreenCamService` arranca al abrir la app, al
  encender el teléfono y al actualizar; solo escucha al panel hasta la primera
  orden, y hasta entonces no abre ningún puerto.
- Android no ejecuta nada de una app recién instalada: hay que abrirla una vez
  e iniciar sesión.
- Android admite una sola captura a la vez. Si las dos aplicaciones están en el
  mismo teléfono, compartir pantalla en Sehcontrol corta la de ScreenCam.
- Con la pantalla apagada se envía una imagen por segundo que dice "Pantalla
  apagada", y nada de sonido. Cortar del todo haría que el grabador diera la
  cámara por perdida cada vez. En modo "movimiento" se envía una sola.
- La primera vez que se abre, la app pide todos los permisos seguidos, también
  el de captura. Android lo retira al apagar la pantalla, al cerrarse la app y
  al reiniciar. Para que no vuelva a preguntar, una vez por teléfono y por USB:
  `adb shell appops set com.carriez.sehcontrol.screencam PROJECT_MEDIA allow` (se quita
  con `default`, y se pierde al desinstalar).
- El aviso de que la pantalla se transmite siempre queda visible, en una línea.
  Android 14 deja deslizarlo: el servicio lo vuelve a mostrar.
- Quien tiene el teléfono puede detener ScreenCam en la app, con la contraseña.
  Detenido no escucha al panel ni vuelve solo; se inicia en el mismo sitio.
- Sin credenciales el teléfono no transmite: "Quitar auth" lo detiene.
- Puertos 8554 (RTSP) y 8000 (ONVIF); Android no permite los menores de 1024.
- La vista previa del panel no se ofrece en teléfonos.
- La IP que se informa es la de la red local (WiFi o cable), nunca la de datos
  móviles o VPN: el grabador no llegaría a ella.

## Siguiente

1. Instalar el APK de la última compilación y probar, en este orden:
   abrir la app, iniciar sesión, cerrarla y encender desde el panel; apagar y
   encender; rechazar el permiso; bloquear la pantalla; reiniciar el teléfono.
2. En VLC: girar el teléfono, 10 minutos con la pantalla quieta, conectarse con
   la pantalla apagada, y el sonido.
3. DVR real: añadirlo por ONVIF y a mano, y grabar 8 horas.
4. Etapa 3, en el panel: puertos 8554/8000 para Android, rechazar los menores
   de 1024, ocultar la vista previa y borrar la IP cuando el teléfono no tiene
   red local (hoy conserva la última).
5. Firma permanente del APK **antes de repartirlo**: hoy cada compilación
   lleva otra firma y obliga a desinstalar, con lo que se pierden los ajustes.

El panel sale de su rama `feat/screencam-transmission-v2`. No publicarla hasta
recuperar el código de SEHCAMARAS que solo está en producción.

## ScreenCam como aplicación aparte

Mismo código y misma cuenta que Sehcontrol, con otro identificador
(`com.carriez.sehcontrol.screencam`), una sola pantalla
(`lib/main_screencam.dart`) y sin accesibilidad, cámara ni archivos
(`android/app/src/screencam`). Se compila con `flutter/build_screencam.sh`;
GitHub solo compila Sehcontrol.

En Sehcontrol para Android, `R.bool.is_screencam_app` e `isScreenCamApp` son
falsos: no declara el servicio, no obedece esa parte de la política del panel y
borra lo que guardó una versión anterior. Informa "stopped" si alguna vez la
tuvo. Windows no cambia.

- Empieza inhabilitada. Habilitar, inhabilitar y cerrar sesión piden la
  contraseña de la cuenta, que comprueba el panel: hace falta conexión.
- Para el panel es un equipo distinto de Sehcontrol, también en el mismo
  teléfono: tiene su propio ID y su propio `machine_id`. Cuenta para el cupo.

## Sonido del teléfono

Opcional y apagado por defecto. Se activa en la app con la contraseña de la
cuenta, y la notificación lo dice ("Transmitiendo pantalla y sonido").

- Es lo que reproducen las apps, nunca el micrófono, aunque Android exija el
  mismo permiso. Desde Android 10. Cada app decide si se deja grabar; las
  llamadas no se pueden.
- Va como segunda pista (`trackID=1`) en G.711 A-law, 8 kHz mono, que es lo que
  aceptan los grabadores. Con el sonido apagado la transmisión es la de siempre.
- Activarlo o quitarlo corta la conexión un momento: el grabador solo conoce las
  pistas al conectarse.
- ONVIF todavía no lo anuncia. Un grabador que solo pida lo que diga ONVIF no
  tendrá sonido; por URL RTSP, sí.
- Sin probar en un teléfono.

## Cómo compilar

El APK se compila en GitHub (`android-apk.yml`) al subir a una rama
`build/android-*`; subir a `feat/*` no compila nada:

```bash
git push origin feat/screencam-android:refs/heads/build/android-screencam
```

Los archivos Kotlin nuevos están ignorados por `.gitignore`: `git add -f`.

## Ajustes en Xiaomi

Inicio automático, batería sin restricciones y ventanas emergentes en segundo
plano. Para instalar por cable, "Instalar vía USB".

## Diagnóstico

- URL: `rtsp://<ip-del-telefono>:8554/live/main`. Un 401 son credenciales; un
  503, que la captura no está activa.
- El registro de Rust está en el teléfono:
  `adb pull /sdcard/Sehcontrol/Logs/rs_rCURRENT.log`. Buscar `[screencam]`.
- `adb logcat` puede ocultar los mensajes de Kotlin de nivel `Log.d`.
- Errores en el panel: `screen_permission_required` (falta aceptar la captura),
  `missing_credentials`, `screen_capture_not_started`, `no_h264_encoder`.
