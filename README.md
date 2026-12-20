# LunaTV — Amazon Luna para Apple TV

**Cliente nativo no oficial de Amazon Luna para tvOS**, basado en el proyecto de código abierto [LunaONE](https://github.com/kazar-root/LunaONE) de KazaR-RooT y su motor derivado de LunaNX.

[![Build](https://github.com/jarturo169/LunaTV/actions/workflows/build-tvos.yml/badge.svg)](https://github.com/jarturo169/LunaTV/actions/workflows/build-tvos.yml)
[![Version](https://img.shields.io/badge/version-1.0%20RC1-7c4dff)](https://github.com/jarturo169/LunaTV/actions/runs/49098555577)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

> **Estado: primera versión candidata probada en hardware real (13 de diciembre de 2026).** LunaTV no está afiliada a Amazon ni a Apple. Requiere una cuenta propia de Amazon y acceso a los juegos correspondientes. No es una aplicación oficial ni está publicada en la App Store.

Native, unofficial Amazon Luna client for Apple TV. The first release candidate has successfully streamed a game on a first-generation Apple TV 4K. Other Apple TV models and long gameplay sessions are not yet validated.

## Rama experimental 1.4 — baja latencia por Wi-Fi

- Decodificación en un hilo serie separado de WebRTC, con cola acotada por unidades, memoria y antigüedad.
- Solicitud inmediata de IDR al detectar una nueva discontinuidad; intervalos anteriores para repeticiones.
- Presentación con objetivo inicial de 2 imágenes, máximo 3, precarga de 33 ms y antigüedad máxima de 100 ms. Conserva capacidad de 8 para absorber ráfagas breves; usa PTS y el próximo tick de pantalla para presentar y ponerse al día.
- El mando usa notificaciones de cambios de GameController en la cola principal, independientemente de CADisplayLink.
- Estadísticas de retransmisiones, cola de decodificación, reinicios y tiempo máximo de reset. Conserva los límites de recuperación RTP para diagnosticar el Wi-Fi sin cambiar todas las variables.
- Artefacto: `LunaTV-v1.4-low-latency`. Las ramas anteriores permanecen intactas. Las pruebas unitarias no sustituyen las pruebas en el dispositivo.

## Rama experimental 1.3 — búfer adaptativo (20 de diciembre de 2026)

La 1.2 siguió mostrando unos 44 FPS tanto a 1080p como a 720p, con 60 recibidos/decodificados, 13–17 lecturas vacías por segundo y cerca de 15 reemplazos/s. El suavizado AUTO no produjo imágenes sintéticas. Estos datos son compatibles con ráfagas de fotogramas, pero aún no identifican la causa exacta de los reemplazos.

- Cola de hasta ocho imágenes a 60 FPS, con objetivo inicial de cuatro, adaptativo hasta seis tras episodios de vaciado; espera de precarga limitada a 95 ms y antigüedad máxima de 140 ms.
- Diagnóstico nuevo: descartes por cola llena, antigüedad y PTS; mayor ráfaga e intervalo observados entre callbacks decodificados (máximos acumulados).
- Mantiene la política de suavizado y el camino de 30 FPS existentes. Las imágenes se presentan según el ciclo de pantalla; no se reduce la frecuencia del mando.
- Pruebas sintéticas de llegadas en grupos de cuatro, seis y ocho. No equivalen a una validación de hardware. Un búfer mayor puede añadir latencia y memoria, y afectar la sincronización audiovisual.
- Artefacto: `LunaTV-v1.3-adaptive-buffer`. La rama 1.2 no se modifica.

## Rama experimental 1.2 — cadencia de vídeo (20 de diciembre de 2026)

La rama `experimental/v1.2` conserva la 1.1 y la estable `main` sin cambios. En hardware real, el registro de 1.1 mostró unos 60 FPS recibidos y decodificados, 38–43 presentados a 59,9 Hz y numerosos reemplazos aunque no había ciclos GPU ocupados. Con Metal a 720p persistió el problema.

- tvOS solicita el búfer acotado solo para perfiles de 60 FPS: hasta tres imágenes reales retenidas, sin esperas bloqueantes, con un objetivo de dos imágenes al empezar o tras dos ciclos vacíos. La precarga tiene un umbral de 20 ms y se comprueba cada ciclo.
- Las imágenes se extraen con CADisplayLink en orden de presentación cuando sus PTS son válidos; si se supera el límite de capacidad o de antigüedad (65 ms), se descartan para impedir que se acumule latencia. A 30 FPS se conserva el modo anterior de imagen más reciente.
- Estadísticas nuevas: profundidad del búfer, espera de la última imagen extraída, ciclos vacíos, ciclos de precarga e intervalos entre presentaciones confirmadas por Metal superiores a 25 ms (referencia de 60 FPS, no criterio de error a 30 FPS).
- No cambia el flujo de Amazon, el sonido, el muestreo del mando ni el identificador de aplicación. El suavizado experimental sigue siendo opcional.
- Artefacto: `LunaTV-v1.2-experimental-pacing`. Esta versión aún requiere validar en hardware la fluidez, latencia, memoria del decodificador y sincronización audiovisual. El pequeño búfer puede añadir hasta varios ciclos de retraso local.

Prueba: Apple TV en 1080p SDR a 59,94 Hz, perfil Fluidez 1080p60 / 10 Mb/s, máximo rendimiento Metal y suavizado desactivado. Comparar durante 30–60 segundos RX, DEC, Pantalla, reemplazos y los nuevos indicadores con 1.1 en el mismo juego. No confundir el tiempo de residencia en el búfer con la latencia total del mando.

## Rama experimental 1.1 — diagnóstico de fluidez (19 de diciembre de 2026)

Esta rama conserva la versión estable 1.0 RC1 en `main`. El IPA experimental se compila en [Actions](https://github.com/jarturo169/LunaTV/actions/workflows/build-tvos.yml) y se publica como `LunaTV-v1.1-experimental-fps`. Usa el mismo identificador de aplicación; guarda el IPA estable antes de reemplazarlo.

- Preferencia por decodificación acelerada (si no puede crearse la sesión requerida, se usa la selección automática). El indicador HW/SW solo se afirma si VideoToolbox lo confirma; de lo contrario muestra «Sin confirmar».
- Estadísticas cada dos segundos: RX (unidades de vídeo recibidas), DEC (imágenes decodificadas), Envío GPU (trabajos de dibujo enviados), Pantalla (presentaciones confirmadas por Metal), ciclo UI, resolución de renderizado y contadores de errores, reemplazos y pérdidas de red.
- Menú con foco contrastado, estado persistente de estadísticas, perfil solicitado y aviso cuando hay una calidad pendiente para la siguiente partida.
- Metal: Máximo rendimiento (dibujo local limitado a 720p), Rendimiento (1080p, por defecto), Resolución nativa y Nitidez (reescalado espacial y filtro de bordes). Se pueden cambiar en caliente sin modificar el flujo de Amazon.
- El renderizador de tvOS mantiene como máximo un trabajo GPU en curso y omite nuevos envíos si todavía está ocupado. El decodificador conserva la imagen más reciente, sin una cola adicional. El tercer drawable reduce la posibilidad de bloquear al hilo del mando durante la presentación.
- Suavizado FPS experimental, desactivado por defecto: mezcla temporal ligera de dos imágenes reales (no reconstrucción de movimiento), hasta un fotograma sintético entre originales si hay un ciclo de pantalla libre y el rendimiento lo permite. Se pausa automáticamente ante GPU ocupada, envío lento o ciclos UI lentos. Puede introducir hasta un ciclo de retraso programado y efecto fantasma; si se recibe una imagen más reciente tiene prioridad. El interruptor se puede cambiar en caliente y el efecto no modifica los FPS de Amazon.
- Nuevas estadísticas: FPS sintéticos realmente presentados (incluidos en Pantalla), estado del suavizado y ciclos de GPU ocupada. Los presets de streaming incluyen Fluidez a 1080p60 con prioridad estable de 10 Mb/s, y Máxima calidad con prioridad máxima de 25 Mb/s (se negocian con el servidor).
- El mando se muestrea antes de enviar vídeo a Metal, para no retrasar el informe de entrada por el renderizado de ese ciclo. También se mide el tiempo de envío a Metal (media y pico), que no es el tiempo total de respuesta del mando. El audio mantiene su implementación anterior; HomePods confirmado por el usuario posteriormente en v1.0 RC1.

### Prueba en Apple TV

Usa 1080p / 60 FPS y una partida jugable (no solo una cinemática). Activa estadísticas en el menú, deja que se estabilicen y compara Rendimiento frente a Resolución nativa y Nitidez. Captura los cuatro FPS y el ciclo UI en las mismas condiciones durante varios minutos. Primero deja Suavizado FPS desactivado y compara Rendimiento frente a Máximo rendimiento. Después actívalo y compara FPS de pantalla y sintéticos, ghosting y respuesta del mando; desactívalo si no te convence. El perfil solicitado no garantiza esa calidad ni fotogramas reales del servidor. La nitidez no genera fotogramas; el suavizado por mezcla sí genera dibujos intermedios, no simulaciones reales del juego. La calidad de streaming se aplica al iniciar otra partida.

## Funcionalidades de tvOS

- Vinculación de cuenta de Amazon mediante QR y almacenamiento de sesión en el llavero.
- Catálogo nativo, carátulas, búsqueda y fichas de juegos.
- Streaming WebRTC directo desde Amazon Luna, sin ordenador intermediario.
- Vídeo H.264 mediante VideoToolbox y renderizado Metal; audio Opus.
- Mandos compatibles con GameController (Xbox, PlayStation y otros mandos con perfil extendido).
- Menú local de partida (L3 + R3 + RB/R1), ajustes de calidad y estadísticas.
- Perfiles de 720p/1080p y 30/60 FPS, con límites de bitrate entre 5 y 25 Mb/s. La calidad efectiva depende del servicio y la red.

## Descarga e instalación

1. Accede a la [compilación #13 de LunaTV v1.0 RC1](https://github.com/jarturo169/LunaTV/actions/runs/49098555577).
2. Descarga el artefacto `LunaTV-v1.0-rc1` (requiere iniciar sesión en GitHub y que el artefacto siga disponible).
3. Extrae `LunaTV.ipa`.
4. Firma e instala el IPA con una herramienta compatible con tvOS, por ejemplo ATVLoadly. La compilación de GitHub no está firmada. Las limitaciones de firma de Apple siguen aplicándose.

Identificador: `com.jarturo169.lunatv`. Compilación ARM64, objetivo mínimo tvOS 17.0; este mínimo no implica que todas las versiones y modelos hayan sido probados.

Para compilar desde el código fuente, ejecuta [LunaTV Build](https://github.com/jarturo169/LunaTV/actions/workflows/build-tvos.yml) mediante **Run workflow** en la rama deseada. El workflow utiliza CMake, Xcode y un runner macOS, y genera el IPA sin firmar.

## Pruebas reales de v1.0 RC1

Dispositivo: Apple TV 4K de primera generación.

| Funcionalidad | Resultado |
| --- | --- |
| Instalación, acceso a Amazon, catálogo, carátulas y búsqueda | Verificados |
| Navegación con mando | Verificada |
| Inicio de videojuego y vídeo | Verificados |
| Sonido por el televisor | Verificado |
| Controles durante el juego | Funcionan en la primera prueba; validación exhaustiva pendiente |
| Indicador de estadísticas | Verificado |
| HomePod / AirPlay | El sonido sale por el televisor en la primera prueba; pendiente de diagnóstico |
| Rendimiento sostenido y cierre de partida | Pendiente de pruebas |

Una captura durante una cinemática mostró 1920 × 1080, 24,9 FPS, 3,8 Mb/s, RTT de 48 ms y 0 unidades de vídeo descartadas. Son mediciones puntuales, no un benchmark. El indicador SW no permite distinguir todavía entre decodificación por software y una consulta de aceleración no disponible.

## Próximas mejoras (v1.1)

- Diagnosticar y corregir, si procede, el enrutamiento hacia HomePod, comprobando también la latencia.
- Verificar aceleración de vídeo por hardware y mejorar su indicador de estado.
- Medir fluidez, FPS y latencia durante partidas reales prolongadas.
- Validar reconexiones, cierre de partidas y otros modelos de Apple TV.

## Créditos y licencia

LunaTV adapta LunaONE a tvOS. El motor y los componentes originales pertenecen a sus respectivos autores y conservan sus avisos y licencias. Consulta [LunaONE](https://github.com/kazar-root/LunaONE), [LunaNX](https://github.com/kazar-root/LunaNX) y [LICENSE](LICENSE). Las instrucciones, enlaces de descarga y capturas que aparecen a continuación pertenecen al proyecto original, no a LunaTV.

---

## Documentación original de LunaONE (upstream)

<p align="center">
  <img width="300" alt="LunaONE logo" src="https://github.com/user-attachments/assets/c54bcb07-319d-4e4b-92c6-7f68e4453d3c" />
</p>

<h1 align="center">LunaONE V1.6</h1>

<p align="center">
  <strong>Amazon Luna as a native app, on almost any device with an internet connection.</strong><br>
  macOS · Windows · Linux · FreeBSD · iPhone &amp; iPad · Android · Google TV · KNULLI handhelds
</p>

<p align="center">
  <a href="https://github.com/kazar-root/LunaONE/releases/latest"><img alt="Download V1.6" src="https://img.shields.io/badge/download-V1.6-7c4dff"></a>
  <a href="LICENSE"><img alt="License: GPL-3.0" src="https://img.shields.io/badge/license-GPL--3.0-5b3fd6"></a>
</p>

> [!IMPORTANT]
> **Unofficial project.** LunaONE is an independent, open-source client. It is not affiliated with, endorsed by or sponsored by Amazon. You sign in with your own Amazon account and play the games your Luna plan includes.

## What is LunaONE?

LunaONE plays your **Amazon Luna** games in a real app instead of a web browser. Sign in once by scanning a QR code, browse the catalog, press Play.

Play the way you like:
- **a controller**: Xbox, PlayStation, Nintendo or 8BitDo, over USB or Bluetooth;
- **a keyboard and a mouse**: real keys in the PC games that accept them, a controller in the others;
- **a touch screen**, with a virtual gamepad you can move, resize and hide.

<p align="center">
  <img src="docs/images/freebsd-indiana-jones.jpg" width="92%" alt="Indiana Jones and the Great Circle streaming in 1080p at 60 FPS in a LunaONE window, over the library">
</p>
<p align="center"><sub>Indiana Jones and the Great Circle in 1080p at 60 FPS, over the LunaONE library (FreeBSD desktop).</sub></p>

## Download

**[Get LunaONE V1.6](https://github.com/kazar-root/LunaONE/releases/latest)**. Each file of the release is for one device:

| Device | File |
| --- | --- |
| Mac (Apple Silicon and Intel, macOS 13+) | `LunaONE-V1.6-macOS-universal.zip` |
| Windows 10/11 | `…-Windows-x64.zip` or `…-Windows-arm64.zip` |
| Linux (ARM64) | `…-Linux-Alpine-arm64.tar.gz` |
| FreeBSD 14.4+ and 15 | `…-FreeBSD-amd64.tar.gz` or `…-FreeBSD-aarch64.tar.gz` |
| Android 8+, Google TV | `…-Android-GoogleTV.apk` |
| iPhone and iPad (iOS 17+) | `…-iOS.ipa`, installed with AltStore or Sideloadly |
| Anbernic handhelds with KNULLI | `…-KNULLI-aarch64.zip`, see [docs/KNULLI.md](docs/KNULLI.md) |

The release page explains how to install each one. Once installed, **Settings › About › Check for updates** keeps LunaONE up to date.

## New in V1.6

- **The on-screen keyboard can be resized, moved and made see-through.** The purple keyboard (**LB + LT + RB + RT** in game) now has, beside its line of text, **−** and **+** for its size (40 % to 100 %) and **−** and **+** for its opacity (20 % to 100 %): the game shows through it, and the letters of the keys stay readable. With the controller, **LB** / **RB** change its opacity and **LT** / **RT** its size (each pressed alone). Hold a finger, or the mouse button, for 3 seconds on its line of text or its edge, and it follows to wherever you want it on the screen. Its size, opacity and place are kept, and **Settings › Controller** offers them too (**On-screen keyboard position › Default** puts it back at the bottom).
- **Symbols, and more ways to close it.** **L3** or the **@#&** key shows two pages of symbols and accented letters (the digits stay); **ABC** brings the letters back. **View** closes the keyboard, **Menu** still sends Enter and closes it. Fingers type as soon as they land, the nearest key when one lands between two, with several fingers at once. On a computer, a click types too, and a game that captures the mouse lets it go while the keyboard is open.
- **A new editor for the virtual gamepad** (iPhone, iPad, Android, touch-screen PCs). Holding the gamepad button opens a clearer card: a slider with − and + for the size of the whole gamepad (or of the selected control), another for its opacity, Reset or Hide, and Done. The card itself can be made smaller or fainter (**This window**), and moved: hold it for 3 seconds. The selected control has a purple halo.

The same keyboard arrives on Nintendo Switch and Switch 2 in [LunaNX 4.2.0](https://github.com/kazar-root/LunaNX/releases/tag/v4.2.0), with a finger on the console's screen.

## Screenshots

<table>
  <tr>
    <td colspan="2"><img src="docs/images/iphone-fallout4-keyboard.jpg" alt="Fallout 4 on iPhone: the character's name typed with the on-screen keyboard over the game"></td>
  </tr>
  <tr>
    <td colspan="2" align="center"><sub><b>New in V1.3: the on-screen keyboard.</b> Type a name or any text in a game, so games like Fallout 4 can now be played from start to finish (Fallout 4 on iPhone).</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/iphone-library.jpg" alt="The library on iPhone: the Top 10 with large covers"></td>
    <td width="50%"><img src="docs/images/iphone-search.jpg" alt="Searching the Luna catalog on iPhone"></td>
  </tr>
  <tr>
    <td align="center"><sub><b>Library</b>: Top 10, Continue playing, All games, ten at a time.</sub></td>
    <td align="center"><sub><b>Search</b> through the whole Luna catalog.</sub></td>
  </tr>
  <tr>
    <td><img src="docs/images/iphone-landscape-gamepad.jpg" alt="A racing game on an iPhone held on its side, with the virtual gamepad"></td>
    <td><img src="docs/images/iphone-launch-gamepad.jpg" alt="A game launching on iPhone, with the virtual gamepad already in place"></td>
  </tr>
  <tr>
    <td align="center"><sub><b>Virtual gamepad</b> over a racing game on iPhone.</sub></td>
    <td align="center"><sub><b>Launch</b>: the virtual gamepad is ready before the picture.</sub></td>
  </tr>
  <tr>
    <td><img src="docs/images/android-auto-wrc.jpg" alt="WRC Generations launching on the screen of a car with Android Auto"></td>
    <td><img src="docs/images/sign-in.jpg" alt="The sign-in screen: account country and the three sign-in steps"></td>
  </tr>
  <tr>
    <td align="center"><sub><b>Android</b>, even on a car's screen.</sub></td>
    <td align="center"><sub><b>Sign-in</b> with a QR code, no password typed.</sub></td>
  </tr>
</table>

## Controls

| Action | Controller | Keyboard and mouse |
| --- | --- | --- |
| Move | Left stick, D-pad | Arrows, or ZQSD (WASD on a QWERTY keyboard) |
| Camera | Right stick | Mouse, after a click in the picture |
| A · B · X · Y | A · B · X · Y | Space · Esc or Backspace · X · Y |
| Menu · View | Menu · View | Enter · Tab |
| LB · RB · LT · RT | LB · RB · LT · RT | A · E (Q · E in QWERTY) · 1 · 3, or right click · left click |
| On-screen keyboard | LB + LT + RB + RT | — |
| Leave the game | L3 + R3 + RB | Space + Esc |

This table is the keyboard and mouse **as a controller**. **Settings › Controller › Keyboard in game** is on **Automatic**: games that accept a keyboard and mouse get real keys and the mouse instead, and the others get this table. **As a controller** or **Keyboard and mouse** forces one way for every game.

### On-screen keyboard in games

Press **LB + LT + RB + RT** together (L1 + L2 + R1 + R2 on PlayStation, L + ZL + R + ZR on Nintendo) during a game. A keyboard in your language (AZERTY in French, QWERTZ in German…) appears over the game, and what you type reaches the game as real key presses:

| Button | Action |
| --- | --- |
| D-pad or left stick | Move between the keys |
| A | Type the selected key |
| B | Delete |
| X | Space |
| Y | Shift (capital letters, and the second page of symbols) |
| L3 | Symbols and accented letters, then the letters again (or the **@#&** / **ABC** key) |
| LB / RB | Less / more opaque (pressed alone) |
| LT / RT | Smaller / larger (pressed alone) |
| Menu | Enter, and close the keyboard |
| View, or LB + LT + RB + RT | Close the keyboard |

With a finger or the mouse, tap the keys directly. Beside the line of text, **−** and **+** change the keyboard's size (left) and opacity (right). Hold the line of text or the edge of the keyboard for 3 seconds: a purple bar fills, then the keyboard follows your finger or the mouse. It stays where you leave it.

On a touch screen, tap the small **ABC** button next to the virtual gamepad's show/hide button to open or close the keyboard. In **Settings › Controller**:
- **On-screen keyboard size**, **On-screen keyboard opacity** and **On-screen keyboard position** are the ones you chose in game; **Default** puts the keyboard back at the bottom, centred;
- **On-screen keyboard button** hides ABC entirely: LB + LT + RB + RT still opens and closes the keyboard (ABC's own opacity is set in the virtual gamepad's editor);
- **On-screen keyboard** turns the keyboard off.

### Virtual gamepad on touch screens

On a phone, a tablet or a touch-screen PC, a virtual gamepad appears over the game.
- **Show or hide it:** tap the small gamepad button at the top of the screen. **Settings › Controller › Controller button opacity** fades that button, down to 0 % (out of sight, but a tap at its place still works).
- **Customize it:** hold that button for a moment to open the editor. Drag a control to move it (it gets a purple halo), pinch it or use the **Size** slider to resize it, and tap **Hide** on what you do not need (a stick, the D-pad…). A, B, X and Y move, resize and hide one by one. Holding ABC opens the editor too, and both buttons at the top can be moved and resized there; select one to set its opacity with the **Opacity** slider. With nothing selected, the sliders set the whole gamepad's size (20 % to 140 %) and opacity (5 % to 100 %). The editor's card has its own small − and + (**This window**) to make it smaller or fainter, and moves when held for 3 seconds. Tap **Done** to keep your layout, or **Reset** to bring the original back. Portrait and landscape keep their own layouts.
- **Settings › Controller** sets its size and opacity, or turns it off. A real controller takes over as soon as it is connected.

## Streaming resolution and FPS settings

I've added support for 60 FPS and the option to select 2K (1440p) and 4K (2160p) in anticipation of future developments on Amazon Luna's side, when these options become officially available.

Depending on your Luna subscription and the time of day you play, 60 FPS may work perfectly fine. However, if you want the most stable experience under all conditions and want to avoid frame skipping issues, switch to 30 FPS.

**Recommendation:**
- **30 FPS:** recommended for maximum stability and compatibility.
- **60 FPS:** available for users who want smoother gameplay. Performance may vary depending on your subscription and playing conditions.
- **1440p (2K) and 2160p (4K):** available as resolution options, anticipating future Amazon Luna support.

If you experience frame skipping, switching to 30 FPS is the recommended workaround. Change it in **Settings › Advanced settings › Frame rate** (and **Resolution**).

## Features

- **1080p at 60 FPS**, or 30 FPS for maximum stability, with quality profiles from *Low* (weak Wi-Fi) to *Ultra* (wired), or fully automatic. 1440p (2K) and 2160p (4K) can already be selected for when Luna offers them (see [Streaming resolution and FPS settings](#streaming-resolution-and-fps-settings)).
- **The whole Luna catalog**: Top 10, Continue playing, All games and search. Games outside your plan are clearly marked.
- **Sign-in without a password**: scan the QR code and confirm on Amazon's own page.
- **Your controller's button names**, with swap A/B, swap X/Y and invert Y.
- **One-click updates** checked against GitHub's SHA-256.
- **11 languages**: English, French, German, Spanish, Italian, Portuguese, Russian, Chinese, Polish, Dutch and Swedish.
- **Private**: no LunaONE server, no telemetry. Your sign-in stays on your device.

## FAQ

**Do I need a Luna subscription?** Yes. LunaONE only replaces the browser: you play the games your Amazon Luna plan includes.

**Does it work without a controller?** Yes: with the keyboard and mouse on a computer, or with the virtual gamepad on a phone, a tablet or a touch-screen PC.

**Is it safe?** LunaONE never sees your password: you confirm a code on Amazon's website. The source code is open; see [Privacy](#privacy).

**Where do I report a problem?** [Open an issue](https://github.com/kazar-root/LunaONE/issues) with your device and what happened. The `runtime.log` file in LunaONE's data folder helps; remove personal details first.

## Privacy

Your Amazon sign-in, settings and logs stay in LunaONE's private folder on your device; **Sign out** removes them. LunaONE talks only to Amazon, to Luna's streaming servers, and to GitHub for updates.

## For developers

How it works, the source layout and build instructions are in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md). Platform notes: [desktop](docs/DESKTOP.md) · [Android](docs/ANDROID.md) · [iPhone and iPad](docs/IPADOS.md) · [KNULLI](docs/KNULLI.md).

## License and credits

LunaONE is created by **KazaR-RooT** and released under the [GPL-3.0](LICENSE). It grew out of **[LunaNX](https://github.com/kazar-root/LunaNX)**, the Amazon Luna client for the Nintendo Switch.

Thanks to **Kronos256** for the idea of the **Video optimization** settings (deblocking filter and low latency mode), which greatly improve performance on some Anbernic handhelds, and for reporting the keyboard, mouse, Windows and bitrate issues fixed in V1.4. Third-party components keep their own licenses: see [NOTICE](NOTICE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Game artwork belongs to its rights holders.

<p align="center"><sub>LunaONE is not affiliated with, endorsed by or sponsored by Amazon or Amazon Luna.</sub></p>
