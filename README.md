# MoxaTerm

MobaXterm 스타일의 macOS용 SSH / SFTP 클라이언트. Linux Terminator 의 화면 분할·브로드캐스트를 더했습니다.

- UI: SwiftUI + AppKit, 한국어
- 터미널: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)
- SSH/SFTP: libssh2 1.11.1 + OpenSSL 3.5 LTS (정적 링크, `Vendor/CLibSSH2.xcframework`)
- 최소 macOS 14, 샌드박스 없음 (Developer ID 배포)

## 기능

**접속**
- 빠른 접속: ⌘L 창이나 툴바 칸에 `user@host:port`, `ssh -p 2222 -i ~/.ssh/key user@host` 처럼 입력
- 세션 저장: 폴더(`운영/DB` 처럼 중첩), 색 표시, 메모, 시작 폴더, 로그 저장
- 인증: 자동(에이전트 → 키 → 비밀번호), 비밀번호, 키 파일(패스프레이즈), SSH 에이전트, keyboard-interactive(OTP)
- 자동 로그인: 비밀번호·패스프레이즈는 macOS 키체인에만 저장, 선택적으로 Touch ID 확인
- 서버 키 확인: 처음 접속 시 지문 확인, 키가 바뀌면 경고 (`~/.ssh/known_hosts` 도 읽음)
- 가져오기: `~/.ssh/config`, MobaXterm `.mxtsessions`
- 끊기면 Enter 또는 ⌘R 로 다시 연결, keep-alive

**터미널**
- 선택하면 복사, 우클릭 붙여넣기 (MobaXterm 방식, ⌃+클릭은 메뉴)
- 글꼴·크기(⌘+/⌘-), 테마 4종(고대비 포함), 찾기(⌘F)

**SFTP (사이드바 ‘파일’)**
- 선택한 SSH 패널의 서버 파일 목록. 이름·크기·수정일·권한 정렬
- 여러 개 선택해서 내려받기 / 올리기, Finder 와 드래그 앤 드롭(양방향), 폴더 통째 전송
- 전송 대기열: 진행률·속도·취소·다시 시도, 서버별 동시 전송
- 원격 파일 편집: 두 번 클릭 → 로컬 편집기로 열림 → 저장하면 자동 업로드
- 터미널 폴더 따라가기(OSC 7), 이름 바꾸기·권한(chmod)·삭제·새 폴더
- 터미널과 별도 연결이라 큰 전송 중에도 터미널이 느려지지 않음

**화면 분할 (Terminator)**
- 접속창 **최대 10개** (상태 표시줄에 `접속창 n/10`)
- 오른쪽(⌘D)/아래(⌘⇧D) 분할, 경계 끌어서 크기 조절, 균등 분할(⌘⌥E)
- 패널 최대화(⌘⇧↩), 방향키로 패널 이동(⌘⌥←→↑↓), 제목 막대 끌어서 위치 바꾸기
- 브로드캐스트: 끔 / 같은 그룹 / 탭 전체 (⌘⌥O/G/A), 그룹 1~6 (⌃⌘1~6, 색 + 번호로 표시)
- 여러 세션 선택 또는 폴더 → 한 탭에 격자로 열기
- 레이아웃 저장(⌘⌥S)·불러오기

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

```bash
scripts/release.sh --unsigned                 # 서명 없이 build/release/MoxaTerm-<버전>.dmg
TEAM_ID=ABCDE12345 scripts/release.sh         # Developer ID 서명 + 공증 + 스테이플 + DMG
```

공증 전 한 번: `xcrun notarytool store-credentials moxaterm-notary --apple-id <애플ID> --team-id <TEAMID>`

## 자동 점검

실제 SSH 서버에 대고 셸·SFTP·포트 포워딩을 확인합니다 (키 인증).

```bash
build/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest <host> <port> <user> <개인키경로>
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

데이터 위치: `~/Library/Application Support/MoxaTerm/` (세션·레이아웃·서버 키), 로그 `~/Library/Logs/MoxaTerm/`.

## 아직 없는 것

- Jump host(ProxyJump), 원격(-R)·동적(-D) 포워딩, X11 포워딩, 시리얼 연결
- 자동 업데이트(Sparkle)
