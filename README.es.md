<p align="center"><a href="README.md">English</a> · <b>Español</b></p>

<p align="center">
  <img src="docs/assets/demo.gif" alt="La ventana de chat de Friday respondiendo comandos reales: la hora en español, el 18 % de 2.450 = 441, abrir y cerrar Calculadora, convertir 26,2 millas en 42,16 km y una respuesta de ChatGPT en una frase" width="720">
</p>

<h1 align="center">Friday</h1>

<p align="center">
  <b>Un asistente de voz bilingüe (español / inglés) para macOS que de verdad hace cosas: dices “Jarvis”, pides algo y
  Friday controla tu Mac, sus apps y Chrome, y te responde en voz alta.</b>
</p>

<p align="center">
  <a href="https://github.com/Ale-Newport/Friday/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/Ale-Newport/Friday/actions/workflows/ci.yml/badge.svg"></a>
  <a href="https://github.com/Ale-Newport/Friday/actions/workflows/codeql.yml"><img alt="CodeQL" src="https://github.com/Ale-Newport/Friday/actions/workflows/codeql.yml/badge.svg"></a>
  <a href="https://github.com/Ale-Newport/Friday/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/Ale-Newport/Friday?sort=semver"></a>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/github/license/Ale-Newport/Friday"></a>
  <img alt="macOS 26+ on Apple Silicon" src="https://img.shields.io/badge/macOS-26%2B%20%C2%B7%20Apple%20Silicon-black?logo=apple">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <img alt="Python 3.12" src="https://img.shields.io/badge/Python-3.12-3776AB?logo=python&logoColor=white">
</p>

<p align="center">
  <a href="https://ale-newport.github.io/Friday/">Sitio web</a> ·
  <a href="#descarga">Descarga</a> ·
  <a href="#compilar-desde-el-código">Compilar desde el código</a> ·
  <a href="#qué-puede-hacer">Funciones</a> ·
  <a href="ARCHITECTURE.md">Arquitectura</a> ·
  <a href="docs/CAPABILITY_MATRIX.md">Qué está verificado</a> ·
  <a href="CONTRIBUTING.md">Cómo contribuir</a>
</p>

> Esta es una traducción del [README en inglés](README.md), que es el que manda si algo no coincide.

---

El GIF de arriba es una grabación real de la ventana de chat de Friday: cada línea se le envió a la app en marcha y
cada respuesta salió de ella. Los mismos comandos funcionan con la voz.

```
"Jarvis."  →  "¿Sí?"  →  "Abre Chrome, busca el vuelo directo más barato de Londres a Barcelona el viernes
                           y guarda la mejor opción en una nota."
```

## ¿Por qué Friday?

* **Actúa, además de conversar.** 136 herramientas tipadas y validadas para Música, Recordatorios, Notas, Calendario,
  Contactos, Mail, Mensajes, Reloj, archivos, clima, matemáticas y ajustes del sistema. Cada una revisa los permisos
  antes de correr y se **verifica** después, así que Friday dice lo que de verdad pasó.
* **Privado por defecto.** La palabra de activación, el reconocimiento de voz y los comandos comunes corren **en tu
  Mac**. Nada sale de ahí, a menos que conectes un modelo en la nube o uses una voz en línea.
* **Bilingüe de verdad.** Habla en español, en inglés o en los dos en la misma frase; Friday te responde en el idioma
  que usaste.
* **Cuidadoso con tus cosas.** Todo lo que envía, borra, compra, sube o publica te pregunta primero.
* **Pon el cerebro que quieras.** Tu cuenta de ChatGPT (con el *Iniciar sesión con ChatGPT* oficial), una clave de
  OpenAI, un modelo local con Ollama o LM Studio, o ningún modelo para los comandos integrados.

## Qué puede hacer

| | |
|---|---|
| 🎙️ **Voz** | Palabra de activación “Jarvis” local (sherpa-onnx, sin clave y sin red) · reconocimiento en el dispositivo (Apple `SpeechAnalyzer`) con los nombres de tus apps, listas de reproducción y contactos · preguntas de seguimiento sin repetir la palabra de activación · se le puede interrumpir mientras habla · “para” / “stop” termina todo en silencio |
| 🗣️ **Respuestas habladas** | Voces neuronales naturales que empiezan a hablar mientras la respuesta todavía se está escribiendo; Piper sin conexión (español), Kokoro y las voces de Apple como respaldo |
| 🧠 **Comprensión** | Camino rápido determinista para los comandos de todos los días (milisegundos, sin modelo), enrutamiento de intenciones con Laya y un planificador con LLM que descubre herramientas y hace preguntas para aclarar |
| 🖥️ **Tu Mac** | Apps, ventanas, control del computador basado en Accesibilidad, “¿qué hay en mi pantalla?”, archivos, controles del sistema |
| 🌐 **La web** | Un agente autónomo de Chrome (DevTools Protocol) que navega, compara, llena formularios y descarga, pidiendo tu aprobación |
| 🗂️ **Memoria** | Preferencias, datos y rutinas en una base SQLite local (“recuerda que…”, “todas las mañanas…”) |
| 🎯 **Entrena “Jarvis”** | Una lección corta que aprende cómo dices *tú* la palabra de activación y la prueba con ruido y con música |
| ⌨️ **Programable** | `fridayctl` envía cualquier comando, reproduce una grabación dentro del flujo de voz o sintetiza voz para las pruebas |

Mira la **[matriz de capacidades](docs/CAPABILITY_MATRIX.md)** para saber qué está verificado en vivo, qué tiene pruebas
unitarias y qué necesita un modelo, y las **[limitaciones conocidas](docs/KNOWN_LIMITATIONS.md)** para la lista honesta
de lo que todavía no funciona.

<p align="center">
  <img src="docs/assets/screenshot-chat.png" alt="La ventana de chat de Friday mostrando llamadas a herramientas con sus tiempos: system.open_app 142 ms, system.close_app 149 ms, utilities.convert 16 ms" width="640">
</p>

## Descarga

**[Descarga la última versión de Friday para Apple Silicon](https://github.com/Ale-Newport/Friday/releases/latest)**
(macOS 26 o posterior, M1 o más nuevo): descomprime, arrastra **Friday.app** a Aplicaciones y ábrela. La app tiene una
firma ad hoc pero **no está notarizada**, así que macOS te pide confirmarla una vez en
**Ajustes del Sistema ▸ Privacidad y seguridad ▸ Abrir igualmente**. **[docs/INSTALL.md](docs/INSTALL.md)** explica el
paso a paso, incluido cómo verificar la suma de comprobación de la descarga y su procedencia de compilación.

## Compilar desde el código

**Requisitos:** macOS 26 o posterior en Apple Silicon · Xcode 26.6 o posterior (se desarrolla en Xcode 27; la CI compila
con 26.6) · [Homebrew](https://brew.sh). Google Chrome es opcional (para el agente del navegador).

Un solo comando clona el repositorio, descarga los modelos de voz fijados y verificados con su suma de comprobación,
prepara el sidecar de Python, compila y abre Friday:

```bash
brew install xcodegen uv && git clone https://github.com/Ale-Newport/Friday.git && cd Friday && make bootstrap run
```

Después permite el acceso al **Micrófono**, di **“Jarvis”** y pregunta algo: *“¿qué hora es?”*, *“abre Notas”*,
*“¿cuánto es el 18 % de 2.450?”*. Para usar un modelo con preguntas abiertas y tareas de varios pasos, abre
**Settings ▸ Intelligence ▸ Continue with ChatGPT**, o simplemente ejecuta [Ollama](https://ollama.com): Friday lo
encuentra solo.

El primer `make bootstrap` descarga cerca de 1 GB (unos 150 MB de la biblioteca y los modelos de voz; el resto son los
paquetes de Python del sidecar). El modelo Laya del agente del navegador (unos 810 MB) se descarga la primera vez que se
usa. Guía completa: **[docs/SETUP.md](docs/SETUP.md)** · permisos explicados: **[docs/PERMISSIONS.md](docs/PERMISSIONS.md)**.

### Pruébalo sin hablar

```bash
CTL=build/DerivedData/Build/Products/Debug/Friday.app/Contents/Helpers/fridayctl
$CTL "what's 18% of 2,450?"                               # → 441
$CTL "convierte 3 tazas en mililitros"                     # → 709,76 mililitros
$CTL --say "pasa 2 hectáreas a metros cuadrados" --speak  # runs the voice pipeline and speaks the answer
$CTL --synthesize "Jarvis, what time is it?" --language en --output /tmp/a.wav
$CTL --voice /tmp/a.wav                                    # a full voice turn from a file: wake word, transcript, reply
$CTL --tools | head                                        # the typed tools Friday can call
```

## Cómo funciona

```mermaid
flowchart LR
    Mic[🎙️ Microphone] --> WW[Wake word<br/>sherpa-onnx, local]
    WW --> STT[Speech recognition<br/>Apple SpeechAnalyzer, ES + EN]
    Chat[⌨️ Chat / fridayctl] --> Norm
    STT --> Norm[Normaliser]
    Norm --> Fast{Fast path?}
    Fast -- yes --> Engine
    Fast -- no --> Planner[Planner<br/>Laya routing + LLM tools]
    Planner --> Engine[Action Engine<br/>validate · permission · approve · verify]
    Engine --> Tools[136 Mac tools]
    Engine --> Browser[Chrome agent<br/>Python sidecar, loopback + token]
    Engine --> Memory[(Memory<br/>SQLite)]
    Engine --> TTS[🔊 Spoken reply<br/>neural · Piper · Kokoro · Apple]
    Planner -.-> Providers[ChatGPT · OpenAI · Ollama / LM Studio · Apple on-device]
```

Friday es una app de barra de menús hecha en SwiftUI sobre un paquete de Swift (`FridayKit`, más de 20 módulos con
límites de importación obligatorios), más un sidecar de Python para el agente del navegador. Junta tres proyectos
anteriores: **Speech** (la palabra de activación), **Apple-Integrations** (el motor de acciones) y **Jarvis** (el agente
de Chrome). Detalles: **[ARCHITECTURE.md](ARCHITECTURE.md)**.

```
App/        SwiftUI app: menu bar, assistant panel, chat, settings, diagnostics (composition root in App/Composition)
Sources/    FridayKit — wake word, audio, speech, intelligence, action engine, integrations, browser, memory, IPC
Sidecar/    Python browser agent + Laya routing (FastAPI on 127.0.0.1, bearer token)
Tests/      Swift tests (Swift Testing + XCTest); Sidecar/tests for Python
Scripts/    pinned + checksum-verified fetchers, voice end-to-end tests, packaging
docs/       setup, permissions, capability matrix, test results, performance, limitations
```

## Desarrollo

```bash
make test           # Swift package tests — no microphone, key or network needed
make test-sidecar   # Python sidecar tests
make app            # Debug build (also builds the condition agent and fridayctl)
Scripts/voice-e2e.sh  # bilingual voice corpus end to end through the running app
```

La CI corre la compilación y las pruebas de Swift, ruff + pytest del sidecar, shellcheck, gitleaks y CodeQL en cada
push y cada pull request. Consulta **[CONTRIBUTING.md](CONTRIBUTING.md)**: los issues con la etiqueta
[`good first issue`](https://github.com/Ale-Newport/Friday/labels/good%20first%20issue) son un buen punto de partida, y
las preguntas son bienvenidas en [Discussions](https://github.com/Ale-Newport/Friday/discussions).

## Privacidad y seguridad

* Las credenciales se guardan en el **Llavero de macOS**; nada secreto se escribe en el disco ni en los registros.
* El sidecar escucha **solo en 127.0.0.1**, exige un **token bearer** distinto en cada arranque y rechaza las
  cabeceras `Host`/`Origin` ajenas.
* Las bibliotecas nativas y los modelos se **fijan y se verifican con SHA-256** antes de instalarse.
* ¿Encontraste una vulnerabilidad? Repórtala en privado: mira **[SECURITY.md](SECURITY.md)**.

## Licencia

El código propio de Friday se publica bajo la **[Licencia MIT](LICENSE)**. El trabajo reutilizado conserva su licencia y
su atribución: sherpa-onnx, ONNX Runtime, Kokoro, Silero, Laya / laya-mlx, jev-ultrafast / laya-ultrafast /
browser-harness, atticus-mac y Plip. Mira **[NOTICE.md](NOTICE.md)** y [NOTICE-ATTICUS.md](NOTICE-ATTICUS.md).
