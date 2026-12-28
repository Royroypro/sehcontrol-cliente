# ScreenCam en Android: estado y cómo continuar

Rama de trabajo: `feat/screencam-android`. Objetivo: que un DVR grabe la
pantalla de los teléfonos del negocio (solo pantalla, misma red WiFi).

## Estado

- Etapa 1 hecha: un POCO con Android 17 transmite a 1920x1080 y se ve en VLC,
  con usuario y contraseña obligatorios.
- El panel apaga y enciende ScreenCam mientras el servicio está iniciado.
- Programado, **sin probar en un teléfono**: arranque del servicio al encender
  el teléfono y con la orden del panel, mostrando la ventana de permiso.
- Programado, **sin probar en un teléfono**: la sección ScreenCam en los
  ajustes de la app, y la IP actualizada cada 5 segundos aunque no transmita.
- Sin probar: el DVR real.

## Decisiones

- Sin preparación por USB: Android pide el permiso de captura tras cada
  reinicio o parada del servicio, y alguien toca "Aceptar".
- El aviso de que la pantalla se transmite siempre queda visible.
- Sin credenciales el teléfono no transmite: "Quitar auth" lo detiene.
- Puertos 8554 (RTSP) y 8000 (ONVIF); Android no permite los menores de 1024.
- La vista previa del panel no se ofrece en teléfonos.
- La IP que se informa es la de la red local (WiFi o cable), nunca la de datos
  móviles o VPN: el grabador no llegaría a ella.

## Siguiente

1. Instalar el APK de la última compilación y probar, en este orden:
   encender desde el panel sin iniciar el servicio a mano; apagar y encender;
   rechazar el permiso; reiniciar el teléfono.
2. En VLC: girar el teléfono, 10 minutos con la pantalla quieta, y entrar y
   salir por control remoto mientras transmite.
3. DVR real: añadirlo por ONVIF y a mano, y grabar 8 horas.
4. Etapa 3, en el panel: puertos 8554/8000 para Android, rechazar los menores
   de 1024, ocultar la vista previa y borrar la IP cuando el teléfono no tiene
   red local (hoy conserva la última).
5. Firma permanente del APK **antes de repartirlo**: hoy cada compilación
   lleva otra firma y obliga a desinstalar, con lo que se pierden los ajustes.

El panel sale de su rama `feat/screencam-transmission-v2`. No publicarla hasta
recuperar el código de SEHCAMARAS que solo está en producción.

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
