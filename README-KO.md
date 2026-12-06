<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Remote Desktop, Tailscale Direct Connect, File Transfer &amp; Message Hub" width="100%" />
  </a>
  <br /><br />
  <img src="./assets/osmium_logo.png" alt="Osmium Next Logo" width="96" />
  <h1>Osmium Next</h1>
  <p>
    <strong>4K 240FPS 초저지연 원격 데스크톱 · 게임 스트리밍 · AI Agent 원격 콘솔 · 크로스 디바이스 협업 스위트</strong><br />
    <sub>오픈소스 원본 프로젝트 <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> 기반의 심층 확장 포크</sub>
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
    <strong>한국어</strong> |
    <a href="./README-ES.md">Español</a> |
    <a href="./README-FR.md">Français</a> |
    <a href="./README-DE.md">Deutsch</a> |
    <a href="./README-PT.md">Português</a> |
    <a href="./README-RU.md">Русский</a>
  </p>
</div>

---

## 원본 프로젝트 크레딧 및 관계

**Osmium Next**(`heing8848/osmium-next`)는 **Dev. CodeCubist / Osmium Dev Team**이 **MIT 라이선스**로 공개한 오픈소스 프로젝트 **[Osmium](https://github.com/OsmiumRemote/Osmium)**(`OsmiumRemote/Osmium`)에서 포크되어 이를 기반으로 발전시킨 프로젝트입니다.

크로스 플랫폼 초저지연 스트리밍 엔진(DXGI / FFmpeg / Opus / SDL3, WinUI 3 데스크톱 UI, Flutter Android 앱, WebRTC / KCP / 릴레이 계층, `1.3.0.0` 프로토콜 및 [Osmium Web](https://web.osmiumremote.org) / [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb))을 구축해 준 원본 프로젝트 팀에 깊은 감사를 표합니다.

**Osmium Next**는 원본의 **`1.3.0.0` 시그널링 프로토콜** 및 `api.osmiumremote.org` 생태계와의 호환성을 유지하면서, **3D/PC 게임용 커널 하드웨어 HID 마우스·키보드, BBR+RACK 고속 파일 전송, 극한 NAT 통과 및 셀프 호스팅, 무서버 Tailscale/LAN 직접 연결, 가상 메인 디스플레이 및 원격 USB 패스스루, Android 피제어(호스트) 모드, 상시 알림 미러링, AI Agent 원격 콘솔**을 대대적으로 확장·개선했습니다.

---

## 원본 Osmium (`OsmiumRemote/Osmium`) 대비 주요 개선 비교

| 영역 | 원본 **Osmium** (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **게임 입력 및 마우스/키보드** | 호스트 `SendInput` 중심, 기본 3모드 커서, 필요 시 가상 마우스 착탈 (`1-1`) | **상주 듀얼 컬렉션 USB/IP 하드웨어 HID 마우스(`1-1` `Col01` 상대 + `Col02` 절대, 1000Hz) + 상주 6KRO HID 키보드(`1-4`, 1000Hz, PS/2 Set 1 레이아웃 무관 스캔코드)**; 600ms 유휴 폴백 버그 수정; Bresenham `±64` 분할; `down → up` 동일 백엔드 고정; **50ms 게임 커서 잠금 감지**(`HCURSOR` 완전 투명 비트맵 검사 + 센터 워프 + 타이트 클립, 일반 커서 게임 오작동 방지); Windows `>=300Hz` 정밀 터치패드 호환 잠금; Android **하드웨어 마우스 직접 터치** · **탭 후 누르고 드래그** · **자동 연동 360° 게임 카메라 모드** |
| **파일 전송 및 혼잡 제어** | 기본 파일 탐색기 및 전송 큐 | **BBR 전송 속도 기반 제어 + RACK 역순 방지 고속 재전송 KCP 엔진**; 제어 채널(`conv=1`)과 데이터 채널(`conv=2`, `2048` 윈도우, Tailscale 안전 `1080B` MTU) 분리로 HoL 블로킹 제거; 수신 측 무지연 말단 ACK; **최대 6 병렬** 전송(원격 제어 중 3 병렬 양보); **홈 디바이스 월 드래그 앤 드롭 전송**, **탐색기 우클릭 전송**, **Android 공유 시트 바로 보내기** |
| **NAT 통과 및 네트워크 복원력** | 표준 ICE / P2P 및 공식 시그널링/릴레이 | **P0+P1 NAT 펀치 엔진**: 1라운드 인접 포트 예측(`+1/+2/+3/-1`), 점진적 저 TTL 프리펀치(`2→3→4→6→9`), NAT4↔NAT4 **32-소켓 벌스데이 어택** 및 승리 소켓 승격; **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** 자동 인식 및 프록시 TUN / Fake-IP(`198.18.0.0/15`) 제외; **고정 UDP 포트(`51200–59999`) + UPnP IGD 자동 매핑**; **원클릭 네트워크 자동 최적화**(방화벽 + UPnP + 유선 NIC WoL + 빠른 시작 끄기); 클라우드 시그널링 장애 시 **무서버 `DirectPeerSignaling`(TCP/UDP 47991)** 직접 연결 |
| **셀프 호스팅 및 원격 업데이트** | 공식 클라우드 서버 중심 | 무의존 **`selfhost-signaling-server.mjs`**(WebSocket 시그널링 + `/relay`·`/relay-audio`) 및 **`coturn.conf.example`** 제공; 사용자 지정 시그널링/STUN/TURN(DPAPI 암호화); CDN 미러(`ghfast.top`) 지원 및 **원격 제어 중 무인 팝업 없는 강제 업데이트 후 자동 재실행 인스톨러** |
| **가상 디스플레이 및 원격 USB** | 기본 `osmium_vdd` 및 가상 오디오/마우스 | **자가 복구 `Root\MttVDD`**(`CSConfigFlags=1` 자동 해제, GPU 바인딩, 비정상 종료 시 토폴로지 복구 저널), 5모니터 무중첩 가상 주 모니터 배치 및 **커스텀 UMDF2 IddCx 1.4 드라이버 소스(`native/drivers/osmium_idd`)** 포함; **무드라이버 USB 드라이브/폴더 원격 마운트** + **네이티브 USB/IP 하드웨어 패스스루** |
| **양방향 오디오 및 마이크 업링크** | 호스트 사운드 + 기본 마이크 전달 | `MMDeviceEnumerator` CLSID 오류 및 `usbip2_ude.sys` `SET_INTERFACE` 정체 해결; 타사 가상 마이크 회피; **WAN 패킷 손실 대응 마이크 업링크**(이전 프레임 2x 중복 전송, 10% Inband FEC, PLC, 시퀀스 중복 제거, 50ms 지터 쿠션 및 5ms 페이드 스무딩) |
| **AI Agent 및 크로스 디바이스 기능** | 없음 | **AI Agent Harness 원격 콘솔**(**Claude Code / Codex / OpenCode / Hermes** 실시간 모니터링, 프롬프트 실행 및 HTTP Hook 기반 모바일 즉시 승인); **상시 크로스 디바이스 알림 미러링**; **멀티 PC 실시간 디바이스 월**; **Android 호스트(피제어) 모드** |
| **지원 플랫폼** | Windows, Android, Web (`OsmiumWeb`), `mac/` | **Windows 10/11 (x64)** 및 **Android 8+ (arm64-v8a)** 집중 지원, 프로토콜 `1.3.0.0` 상호 호환(본 포크에는 `mac/` 미포함, 웹은 원본 `OsmiumWeb` 관리) |

---

## 주요 기능 및 상세 아키텍처

### 1. 4K 240FPS 초저지연 영상 및 양방향 오디오
- **H.264 / HEVC / AV1** 하드웨어 인코딩·디코딩(NVENC, AMD AMF, Intel QSV, MediaFoundation, Android `MediaCodec`), **HDR**, **YUV 4:4:4**, 인코드/디코드 GPU 개별 지정, V-Sync/프레임 페이싱, 3단계 OSD 정보 오버레이 지원.
- **Opus 48kHz 양방향 오디오**: 호스트 시스템 사운드(스테레오 / 5.1 / 7.1) 및 2배 중복 보호 + FEC/PLC 기반의 고품질 가상 마이크 업링크.

### 2. 게임급 가상 HID 입력 및 멀티 플랫폼 컨트롤 (`next-2.0` / `next-2.1`)
- **상주 USB/IP 커널 HID 마우스(`1-1`) 및 키보드(`1-4`)**: 기본 데스크톱에서 `LLMHF_INJECTED` / `LLKHF_INJECTED` 플래그 없이 실제 하드웨어 입력으로 인식되어 3D 게임·안티치트·보호된 창에서도 안정적으로 동작합니다. (UAC/보안 데스크톱은 SYSTEM 에이전트 및 `SendInput` 자동 전환)
- **Windows 클라이언트**: 정밀 터치패드(예: Surface Book)를 망가뜨리던 1×1 `ClipCursor` 대신 중앙 안전 클립 영역 + 자동 리센터링 적용, 잠금 시 `>=300Hz` 폴링, 상단 바 원클릭 전환 및 `Ctrl+Alt+Shift+M` 단축키 지원.
- **Android 클라이언트**:
  - **하드웨어 마우스 직접 터치(기본값)**: `>=14ms` 호버 워밍업 클릭, 6dp 이동 시 즉각 좌클릭 드래그, 제자리 꾹 누르기로 좌버튼 홀드, 두 손가락 탭 우클릭, 두 손가락 스크롤, 핀치 줌(1~4배), 인접 버튼 오클릭 방지 `14dp` 더블탭 스냅 (필요 시 **Windows 네이티브 터치** 스위치 제공).
  - **정밀 마우스 포인터**: 확대경 커서 + **「한 번 가볍게 탭한 뒤 누르고 드래그」**(첫 클릭 오인 더블탭 방지) 및 320ms 길게 눌러 드래그 지원.
  - **360° 게임 상대 카메라**: 호스트 3D 커서 잠금 시 자동 전환 지원, 무제한 360° 시점 회전, 멀티터치 사격, 상황별 플로팅 버블, 8방향 WASD 조이스틱 및 커스텀 가상 키 오버레이, PC 풀 키보드 및 직접 IME 입력 지원.

### 3. 슈퍼 가상 디스플레이 · 멀티 모니터 · 프라이버시 스크린
- 클라이언트 해상도와 비율(DPI 100%~350%, 자동 가로/세로 회전)에 맞춘 격리형 가상 주 모니터를 즉시 생성하며, 기존 물리 모니터 구성을 유지하고 종료 시 자동 복원합니다. 다중 모니터 전환과 커스텀 배경화면 프라이버시 모드를 지원합니다.

### 4. BBR+RACK 고속 파일 전송 · 클립보드 · 원격 USB
- 제어/데이터 이중 KCP 채널과 6병렬 전송, 디바이스 월 카드 드래그 전송, Windows 우클릭 전송, Android 공유 시트 전송, 양방향 텍스트/이미지 클립보드 동기화 지원.
- 별도 드라이버 없이 USB 메모리/로컬 폴더를 원격 PC 드라이브 문자로 마운트하거나 `usbip2_ude.sys` USB/IP로 동글·게임패드·시리얼 장치를 패스스루합니다.

### 5. NAT 펀치 · 무서버 직통 연결 · AI Agent 콘솔 · Android 호스트 모드
- 32-소켓 벌스데이 어택 + Tailscale/ZeroTier 등 VPN 자동 감지 + 원클릭 방화벽/UPnP/WoL 설정 + TCP/UDP `47991` 무서버 직접 시그널링 + 자체 호스팅 스크립트 제공.
- **Claude Code / Codex / OpenCode / Hermes** 원격 세션 모니터링 및 모바일 즉시 승인, 상시 양방향 알림 미러링, 멀티 PC 라이브 디바이스 월, Android 피제어 모드 및 무인 자동 재실행 업데이터를 제공합니다.

---

---

## 빠른 시작 및 셀프 호스팅

1. **다운로드 및 설치**: [Releases](https://github.com/heing8848/osmium-next/releases)에서 Windows x64 설치 파일(`Osmium-next-*-Windows-Setup.exe`)과 Android ARM64 APK(`Osmium-next-*-Android.apk`)를 내려받습니다.
2. **드라이버 및 시스템 서비스**: Windows 설치 시 가상 디스플레이·가상 오디오/USB 드라이버, 탐색기 우클릭 보내기, `OsmiumSvc` 부팅 서비스를 선택할 수 있습니다(관리자 권한 필요).
3. **원클릭 네트워크 최적화**: Windows 홈 상단 또는 **설정 → 네트워크**에서 단 한 번의 UAC 승인으로 방화벽, UPnP 포트 매핑, 유선 NIC WoL을 자동 설정합니다.
4. **자체 시그널링 및 TURN 서버(선택)**:
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   [`scripts/coturn.conf.example`](./scripts/coturn.conf.example)을 참고해 `coturn`을 구축한 뒤 양쪽 **설정 → 네트워크**에 주소를 입력합니다.

## 빌드 및 자동 검증

- **네이티브 C++ 엔진**: `MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Windows 앱 (.NET 8 WinUI 3)**: `dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Android 앱 (Flutter + NDK 28)**: `cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **통합 검증 스크립트**: `node scripts/network-verify.mjs all`

## 기술 스택 및 라이선스

- **Windows 데스크톱**: .NET 8, WinUI 3, Windows App SDK
- **네이티브 코어 엔진**: C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, BBR+RACK KCP, mbedTLS / BCrypt, `usbip2_ude.sys`, `MttVDD` / 커스텀 UMDF2 IddCx 1.4 (`osmium_idd`)
- **Android 모바일**: Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`
- **[MIT License](./LICENSE)**에 따라 배포됩니다(원본 저작권 © 2026 Dev. CodeCubist). 보안 취약점 제보는 [SECURITY.md](./SECURITY.md), 사용 지원은 [SUPPORT.md](./SUPPORT.md)를 참고해 주세요.
