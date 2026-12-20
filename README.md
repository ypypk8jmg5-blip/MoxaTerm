# MoxaTerm

MobaXterm 스타일의 macOS용 SSH / SFTP 클라이언트. Linux Terminator 의 화면 분할·브로드캐스트를 더했습니다.

- UI: SwiftUI + AppKit, 한국어
- 터미널: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)
- SSH/SFTP: libssh2 1.11.1 + OpenSSL 3.5 LTS (정적 링크, `Vendor/CLibSSH2.xcframework`)
- 최소 macOS 14, 샌드박스 없음 (DMG 배포: 아래 ‘배포’)

## 기능

**접속**
- 빠른 접속: ⌘L 창이나 툴바 칸에 `user@host:port`, `ssh -p 2222 -i ~/.ssh/key user@host` 처럼 입력
- 세션 저장: 폴더(`운영/DB` 처럼 중첩), 색 표시, 메모, 시작 폴더, 로그 저장
- 인증: 자동(에이전트 → 키 → 비밀번호), 비밀번호, 키 파일(패스프레이즈), SSH 에이전트, keyboard-interactive(OTP)
- 자동 로그인: 비밀번호·패스프레이즈는 macOS 키체인에만 저장, 선택적으로 Touch ID 확인
- 서버 키 확인: 처음 접속 시 지문 확인, 키가 바뀌면 경고 (`~/.ssh/known_hosts` 도 읽음)
- 가져오기: `~/.ssh/config`, MobaXterm `.mxtsessions`
- 끊기면 Enter 또는 ⌘R 로 다시 연결, keep-alive
- 접속 후 실행(스크립트): 설정 › 스크립트 보관함에 저장해 두고 세션마다 켜기 + 세션 전용 명령. 로그인 직후 차례로 입력하며, 패널 › 스크립트 실행 / 우클릭 메뉴로 언제든 다시 실행

**터미널**
- 선택하면 복사, 우클릭 붙여넣기 (MobaXterm 방식, ⌃+클릭은 메뉴)
- 글꼴·크기(⌘+/⌘-), 테마 4종(고대비 포함), 찾기(⌘F)

**파일 전송 (사이드바 ‘파일’)**
- 세션마다 전송 방식 선택 (세션 편집 › 파일 전송). 파일 목록·폴더 만들기·이름 바꾸기는 언제나 SFTP
  - **SCP (기본)**: 서버의 scp 로 주고받음. 서버에 scp 가 없으면 그 연결은 SFTP 로 자동 전환하고 전송 목록에 알림
  - **SFTP**: SFTP 전용 계정 등 scp 가 막힌 서버용
  - **고속 병렬 전송 (10G망)**: 32MB 이상 파일을 조각내어 SSH 연결 2~16개(기본 4)로 동시에 보냄. sshd 는 연결당 CPU 코어 하나만 쓰므로 연결을 늘려 10Gbps 를 채움
- 전송용 연결은 하드웨어 가속되는 AES-GCM 암호를 먼저 협상 (Apple Silicon 에서 ChaCha20 보다 약 2배 빠름)

- 선택한 SSH 패널의 서버 파일 목록. 이름·크기·수정일·권한 정렬
- 여러 개 선택해서 내려받기 / 올리기, Finder 와 드래그 앤 드롭(양방향), 폴더 통째 전송
- 전송 대기열: 진행률·속도·취소·다시 시도, 서버별 동시 전송
- 원격 파일 편집: 두 번 클릭 → 로컬 편집기로 열림 → 저장하면 자동 업로드
- 터미널 폴더 따라가기(OSC 7), 이름 바꾸기·권한(chmod)·삭제·새 폴더
- 터미널과 별도 연결이라 큰 전송 중에도 터미널이 느려지지 않음

**화면 분할 (Terminator)**
- **창 여러 개** (⌘N, Dock 아이콘 오른쪽 클릭 › 새 창): 창마다 탭·분할·파일 패널이 따로 있고 접속창은 창마다 **최대 10개** (상태 표시줄에 `접속창 n/10`)
- 메뉴 명령은 앞에 있는 창에, 비밀번호·서버 키 확인은 그 연결을 연 창에 뜸. 연결이 있는 창을 닫으면 확인
- 오른쪽(⌘D)/아래(⌘⇧D) 분할, 경계 끌어서 크기 조절, 균등 분할(⌘⌥E)
- 패널 최대화(⌘⇧↩), 방향키로 패널 이동(⌘⌥←→↑↓), 제목 막대 끌어서 위치 바꾸기
- 브로드캐스트: 끔 / 같은 그룹 / 탭 전체 (⌘⌥O/G/A), 그룹 1~6 (⌃⌘1~6, 색 + 번호로 표시)
- 여러 세션 선택 또는 폴더 → 한 탭에 격자로 열기
- 작업 공간 저장(⌘⌥S)·열기: 탭, 분할 모양과 비율, 각 패널의 연결, 브로드캐스트 그룹, 포커스·최대화, 작업 폴더를 그대로 복원 (비밀번호는 저장하지 않고 키체인 사용)
- 설정 › 일반 › “시작할 때 마지막 작업 공간 다시 열기” — 창이 여러 개였으면 창마다 다시 연다

**포트 포워딩 (사이드바 ‘터널’)**
- 세션마다 `localhost:로컬포트 → 원격호스트:포트` 규칙, 스위치로 켜고 끄기

**접근성**
- 시작 화면의 큰 버튼, 모든 아이콘 버튼에 이름·툴팁, 모든 기능을 메뉴 막대에서도 찾을 수 있음
- 단축키 모음(⌘/), 큰 컨트롤 모드, 고대비 테마
- VoiceOver: 연결·끊김·전송 완료·브로드캐스트 상태를 소리로 알림, 분할 경계를 조절 가능 항목으로 제공, VoiceOver 사용 중이면 터미널 화면 읽기 모드
- 색만으로 구분하지 않음 (그룹은 번호, 상태는 아이콘 + 글자)

## 빌드

```bash
brew install xcodegen cmake      # 최초 1회
scripts/build-libssh2.sh         # OpenSSL + libssh2 → Vendor/CLibSSH2.xcframework (몇 분 걸림)
xcodegen generate                # MoxaTerm.xcodeproj 생성
open MoxaTerm.xcodeproj
```

SwiftTerm 에는 빌드 플러그인(`SwiftTermBuildInfoPlugin`: git 정보·terminfo 표 생성)이 있어서, Xcode 에서 처음 빌드할 때 **Trust & Enable** 을 한 번 눌러야 합니다. 명령줄에서는 `-skipPackagePluginValidation` 으로 대신합니다.

명령줄 빌드:

```bash
xcodebuild -project MoxaTerm.xcodeproj -scheme MoxaTerm -configuration Debug \
  -derivedDataPath build -skipPackagePluginValidation build
open build/Build/Products/Debug/MoxaTerm.app
```

`MoxaTerm.xcodeproj` 와 xcframework 는 생성물이라 git 에 넣지 않습니다. 설정은 `project.yml` 을 고칩니다.

## 배포

결과는 `dist/MoxaTerm-<버전>.dmg` 와 `.sha256` 입니다. Apple 실리콘·Intel 겸용(유니버설), macOS 14 이상, 약 11MB입니다.
DMG 안에는 앱, ‘응용 프로그램’ 바로 가기, 설치 안내문(`scripts/dmg/`)이 들어 있습니다.

```bash
scripts/release.sh --internal                    # 팀 내부 배포 (Apple 개발자 계정 없이, ad-hoc 서명)
TEAM_ID=ABCDE12345 scripts/release.sh --notarize # 정식 배포 (Developer ID 서명 + 공증 + 스테이플)
```

| | 내부 배포 (`--internal`) | 정식 배포 (`--notarize`) |
|---|---|---|
| 필요한 것 | 없음 | Apple Developer Program (연 99달러), Developer ID 인증서 |
| 처음 열 때 | 시스템 설정 › 개인정보 보호 및 보안 › **그래도 열기** 한 번 (또는 `xattr -dr com.apple.quarantine /Applications/MoxaTerm.app`) | 경고 없이 열림 |
| 새 버전 설치 후 | 저장된 비밀번호마다 키체인 접근 확인 한 번 (‘항상 허용’) | 묻지 않음 |

공증 전 한 번: `xcrun notarytool store-credentials moxaterm-notary --apple-id <애플ID> --team-id <TEAMID>`

## 자동 점검

실제 SSH 서버에 대고 셸·SFTP·포트 포워딩을 확인합니다.

```bash
# 키 인증
build/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest <host> <port> <user> <개인키경로>
# 비밀번호 인증 (비밀번호는 환경 변수로) + 전송 방식별 무결성·속도 점검
MOXATERM_TEST_PASSWORD=… MOXATERM_TEST_METHODS=scp,sftp,parallel MOXATERM_TEST_MB=256 \
MOXATERM_TEST_STREAMS=4 MOXATERM_TEST_FORWARD_PORT=22 \
  build/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest <host> <port> <user> -
```

측정 예 (M1 Pro, 1GB 무작위 파일, 같은 Mac 의 sshd — 네트워크 제약 없음):

| 방식 | 올리기 | 내려받기 |
|---|---|---|
| SFTP | 347 MB/s | 384 MB/s |
| SCP | 423 MB/s | 434 MB/s |
| 병렬 2연결 | 671 MB/s | 713 MB/s |
| 병렬 4연결 | 1,112 MB/s | 1,251 MB/s |

Docker Desktop 컨테이너로는 포트 포워딩 경로가 약 180 MB/s 에서 막혀(OpenSSH scp 4개 동시도 181 MB/s) 방식 차이가 드러나지 않습니다.

### 테스트 서버 10대 (Docker)

`scripts/test-servers.sh up` 은 127.0.0.1:2201~2210 에 SSH 서버 10대를 띄웁니다. 계정은 user01~user10이고 비밀번호는 무작위로 만들어
`testenv/.secrets/credentials.tsv` (git 제외)에 적습니다. `status` / `down` / `purge` 로 관리합니다.
test-10 은 scp 를 뺀 서버라 SCP → SFTP 자동 전환을 시험할 수 있습니다.

```bash
# 10대를 앱의 세션 목록(test/docker 폴더)에 등록하고 비밀번호는 키체인에 넣기 (앱을 끈 상태에서)
build/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --seed-sessions testenv/.secrets/credentials.tsv test/docker
```

## 구조

```
MoxaTerm/
  App/        앱 진입점, 메뉴 명령, 자동 점검
  SSH/        libssh2 래퍼: 세션·인증·서버 키, 셸 채널, SFTP, 포트 포워딩
  Model/      세션 저장소, 키체인, 가져오기, 설정·테마, 비밀번호 입력 창
  Workspace/  탭 · 분할 트리 · 패널(터미널) · 브로드캐스트
  Files/      SFTP 브라우저, 전송 대기열, 원격 편집
  Views/      화면
scripts/      의존성 빌드, 배포
```

데이터 위치: `~/Library/Application Support/MoxaTerm/` (세션 `sessions.json`·작업 공간 `workspaces.json`·스크립트 `scripts.json`·서버 키 `known_hosts.json`), 로그 `~/Library/Logs/MoxaTerm/`.

## 아직 없는 것

- Jump host(ProxyJump), 원격(-R)·동적(-D) 포워딩, X11 포워딩, 시리얼 연결
- 자동 업데이트(Sparkle)
