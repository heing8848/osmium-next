<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Remote Desktop, Tailscale Direct Connect, File Transfer &amp; Message Hub" width="100%" />
  </a>
  <br /><br />
  <img src="./assets/osmium_logo.png" alt="Osmium Next Logo" width="96" />
  <h1>Osmium Next</h1>
  <p>
    <strong>Удалённый рабочий стол 4K 240 FPS со сверхнизкой задержкой, игровой стриминг, консоль AI-агентов и кросс-девайсная работа</strong><br />
    <sub>Расширенный форк с открытым исходным кодом на базе оригинального проекта <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a></sub>
  </p>

  ![Version](https://img.shields.io/badge/Version-next--2.8-2563EB)
  ![Protocol](https://img.shields.io/badge/Protocol-1.3.0.0-0ea5e9)
  ![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20(x64)%20%7C%20Android%208%2B%20(arm64)-brightgreen)
  ![License](https://img.shields.io/badge/License-MIT-orange)

  <p>
    <a href="./README.md">English</a> |
    <a href="./README-CN.md">简体中文</a> |
    <a href="./README-TW.md">繁體中文</a> |
    <a href="./README-JA.md">日本語</a> |
    <a href="./README-KO.md">한국어</a> |
    <a href="./README-ES.md">Español</a> |
    <a href="./README-FR.md">Français</a> |
    <a href="./README-DE.md">Deutsch</a> |
    <a href="./README-PT.md">Português</a> |
    <strong>Русский</strong>
  </p>
</div>

---

## Благодарность оригинальному проекту и связь репозиториев

**Osmium Next** (`heing8848/osmium-next`) является форком и глубоким развитием открытого проекта **[Osmium](https://github.com/OsmiumRemote/Osmium)** (`OsmiumRemote/Osmium`), созданного **Dev. CodeCubist / Osmium Dev Team** под лицензией **MIT**.

Мы выражаем искреннюю благодарность авторам оригинального проекта за прочный фундамент потоковой передачи с низкой задержкой (DXGI / FFmpeg / Opus / SDL3, клиент WinUI 3, мобильное приложение Flutter Android, стек WebRTC / KCP / Relay, протокол `1.3.0.0` и экосистему [Osmium Web](https://web.osmiumremote.org) / [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb)).

**Osmium Next** сохраняет совместимость с протоколом сигнализации **`1.3.0.0`** и `api.osmiumremote.org`, существенно расширяя архитектуру для **игр (постоянная аппаратная HID-периферия уровня ядра USB/IP), высокоскоростной передачи файлов BBR+RACK, преодоления строгого NAT и самостоятельного развёртывания, бессерверного прямого подключения через Tailscale/LAN, виртуального основного экрана и удалённого USB/USB-IP, режима хоста на Android, фоновой синхронизации уведомлений и консоли управления AI-агентами**.

---

## Сравнение: Osmium Next vs. оригинальный Osmium (`OsmiumRemote/Osmium`)

| Направление | Оригинальный **Osmium** (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **Игровой ввод и HID-периферия** | В основном `SendInput`, 3 базовых режима курсора, подключение мыши по требованию (`1-1`) | **Постоянная двухколлекционная USB/IP HID-мышь (`1-1`: `Col01` отн. + `Col02` абс., 1000 Гц) + постоянная 6KRO HID-клавиатура (`1-4`, 1000 Гц, скан-коды PS/2 Set 1)**; исправлен баг сброса на `SendInput` после 600 мс простоя; деление рывков по Брезенхэму (`±64`); привязка `down → up` к одному бэкенду; **50 мс детектор захвата курсора в играх** (попиксельная проверка прозрачности `HCURSOR` + center-warp + жёсткий ClipCursor); **захват `>=300 Гц` без поломки прецизионных тачпадов** на Windows; на Android — **прямое касание аппаратной мышью**, **жест «нажать и перетащить» как на тачпаде/QQ** и **360° игровая камера** с автопереключением |
| **Передача файлов и контроль перегрузок** | Базовый файловый менеджер и очередь | **Движок KCP с BBR-оценкой скорости и RACK-восстановлением при переупорядочивании**; два независимых канала KCP без HoL-блокировок (`conv=1` для управления/ACK, `conv=2` для данных, окно `2048`, MTU `1080B` для Tailscale); мгновенные хвостовые ACK; **6 потоков** (`3` при одновременном управлении); **перетаскивание на карточки стены устройств**, **пункт ПКМ в Проводнике Windows** и **системное меню «Поделиться» в Android** |
| **Обход NAT и сетевая отказоустойчивость** | Стандартный ICE/P2P и официальный ретранслятор | **Движок пробития NAT P0+P1**: предсказание соседних портов с 1-го раунда (`+1/+2/+3/-1`), ступенчатый низкий TTL (`2→3→4→6→9`), **Birthday Attack на 32 сокетах** для NAT4↔NAT4; поддержка **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** с фильтрацией прокси-TUN и Fake-IP; **постоянный UDP-порт (`51200–59999`) + UPnP IGD**; **автонастройка в 1 клик** (Брандмауэр + UPnP + WoL + отключение быстрого запуска); **бессерверный `DirectPeerSignaling` (TCP/UDP 47991)** при недоступности облачного сигналинга |
| **Self-Hosting и обновления** | Только облачные серверы проекта | Автономные **`selfhost-signaling-server.mjs`** и **`coturn.conf.example`**; настройка своих STUN/TURN (шифрование DPAPI); обновление через зеркала CDN и **тихий авто-апдейт с принудительным перезапуском в активной удалённой сессии** |
| **Виртуальный экран и удалённый USB** | Базовый `osmium_vdd` и виртуальные мышь/аудио | **Самовосстанавливающийся `Root\MttVDD`** (сброс флага `CSConfigFlags=1`, привязка к GPU, журнал аварийного восстановления топологии до 5 мониторов) + **исходники собственного драйвера UMDF2 IddCx 1.4 (`native/drivers/osmium_idd`)**; **подключение флешек и папок без доп. драйверов** + **нативный туннель USB/IP** |
| **Двустороннее аудио и микрофон** | Аудио хоста + базовый проброс микрофона | Исправлены ошибка COM CLSID `MMDeviceEnumerator` и зависание `SET_INTERFACE` в `usbip2_ude.sys`; фильтрация сторонних виртуальных микрофонов; **защищённый микрофонный канал для WAN** (2x дублирование предыдущего кадра Opus, 10% Inband FEC, PLC, 50 мс джиттер-буфер с плавным затуханием 5 мс) |
| **AI-агенты и кросс-девайс функции** | Отсутствуют | **Консоль AI Agent Harness** (мониторинг, запуск и мобильное подтверждение действий **Claude Code, Codex, OpenCode, Hermes** через HTTP Hook); **постоянное зеркалирование уведомлений**; **живая стена устройств**; **режим хоста Android** (`MediaProjection` + `AccessibilityService`) |
| **Платформы** | Windows, Android, Web (`OsmiumWeb`), `mac/` | Фокус на **Windows 10/11 (x64)** и **Android 8+ (arm64-v8a)** при полной совместимости с протоколом `1.3.0.0` (`mac/` в данном форке отсутствует; веб-клиент развивается в `OsmiumWeb`) |

---

## Полный обзор возможностей

1. **Поток 4K 240 FPS и двустороннее аудио**: Аппаратное кодирование/декодирование H.264, HEVC, AV1 (NVENC, AMF, QSV, MediaFoundation, `MediaCodec`), HDR, YUV 4:4:4, выбор GPU, V-Sync, Frame Pacing, 3 уровня OSD, звук Opus 48 кГц (стерео / 5.1 / 7.1) и устойчивый к потерям виртуальный микрофон.
2. **Игровой HID-ввод (`next-2.0` / `next-2.1`)**: Постоянные виртуальная HID-мышь (`1-1`) и 6KRO-клавиатура (`1-4`) без флагов `LLMHF_INJECTED` / `LLKHF_INJECTED`; опрос `>=300 Гц` на Windows (`Ctrl+Alt+Shift+M`), проброс и маппер геймпадов SDL3; на Android — **прямое касание аппаратной мышью** (предпрогрев hover 14 мс, мгновенное перетаскивание, удержание ЛКМ, ПКМ двумя пальцами, скролл, зум, опционально Windows Touch), **режим трекпада с «тап + удержание-перетаскивание»**, **360° камера** и настраиваемый 8-позиционный WASD-оверлей.
3. **Супер-виртуальный экран и экран конфиденциальности**: Изолированный виртуальный главный монитор под разрешение и DPI (`100%–350%`) клиента с автоматическим восстановлением исходной конфигурации мониторов; переключение экранов и чёрный экран приватности с пользовательскими обоями.
4. **Файлообмен BBR+RACK, буфер обмена и удалённый USB**: 6-поточная передача без HoL-блокировок, отправка перетаскиванием на карточки устройств, из контекстного меню Windows и системного меню «Поделиться» на Android, мгновенный двусторонний буфер обмена (текст и изображения), монтирование USB-накопителей/папок и прямой проброс физических USB-устройств по USB/IP.
5. **AI Agent Harness, уведомления, режим хоста Android и автоматизация**: Удалённое управление сессиями **Claude Code, Codex, OpenCode, Hermes**, сквозные уведомления без активной трансляции рабочего стола, управление Android-устройствами с ПК или другого телефона, служба `OsmiumSvc` (UAC/Winlogon/WoL/Питание), тихое удалённое обновление и комплексные автотесты `node scripts/network-verify.mjs all`.

---

---

## Быстрый старт и Self-Hosting

1. **Скачивание и установка**: Загрузите `Osmium-next-*-Windows-Setup.exe` (Windows 10/11 x64) и `Osmium-next-*-Android.apk` (Android 8+ arm64) со страницы [Releases](https://github.com/heing8848/osmium-next/releases).
2. **Драйверы и служба**: Для установки виртуального экрана, USB/IP HID/аудио (`usbip2_ude.sys`, `Root\MttVDD`), отправки из контекстного меню и службы `OsmiumSvc` потребуются права администратора.
3. **Автонастройка сети в 1 клик**: Откройте **Главная → Готовность сети** или **Настройки → Сеть** в Windows, чтобы за одно подтверждение UAC настроить брандмауэр, UPnP, фиксированный UDP-порт и Wake-on-LAN.
4. **Собственный сервер (опционально)**:
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   Настройте `coturn` по шаблону [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) и укажите адреса в **Настройки → Сеть**.

## Сборка и автоматическая проверка

- **Нативный движок C++**: `MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Приложение Windows (.NET 8 WinUI 3)**: `dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Приложение Android (Flutter + NDK 28)**: `cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **Набор автотестов**: `node scripts/network-verify.mjs all`

## Стек технологий и лицензия

- **Windows Desktop**: .NET 8, WinUI 3, Windows App SDK
- **Нативный движок**: C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, BBR+RACK KCP, mbedTLS / BCrypt, `usbip2_ude.sys`, `MttVDD` / собственный драйвер UMDF2 IddCx 1.4 (`osmium_idd`)
- **Android Mobile**: Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`
- Проект распространяется под **[лицензией MIT](./LICENSE)** (авторские права оригинальной базы © 2026 Dev. CodeCubist). См. [SECURITY.md](./SECURITY.md) и [SUPPORT.md](./SUPPORT.md).
