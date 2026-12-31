# MoxaTerm

MobaXterm 스타일의 macOS용 SSH / SFTP 클라이언트. Linux Terminator 의 화면 분할·브로드캐스트를 더했습니다.

## 다운로드

**[최신 버전 받기](https://github.com/ypypk8jmg5-blip/MoxaTerm/releases/latest)** (macOS 14 이상, Apple 실리콘 전용)

1. 열린 페이지 아래쪽 Assets 에서 `MoxaTerm-<버전>.dmg` 를 받습니다. ‘Source code’ 는 앱이 아니라 소스 코드입니다.
2. DMG 를 열고 MoxaTerm 을 ‘응용 프로그램’ 폴더로 끌어 놓습니다.
3. Apple 공증을 받지 않은 배포본이라 처음 열 때 경고가 나옵니다. 시스템 설정 › 개인정보 보호 및 보안 › **‘그래도 열기’** 를 누르세요.

사용법은 [사용설명서](docs/MoxaTerm-사용설명서.pptx)와 [카탈로그](docs/MoxaTerm-카탈로그.pdf)에 있습니다.

## 소개

- UI: SwiftUI + AppKit, 한국어
- 터미널: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)
- SSH/SFTP: libssh2 1.11.1 + OpenSSL 3.5 LTS (정적 링크, `Vendor/CLibSSH2.xcframework`)
- 최소 macOS 14, 샌드박스 없음 (DMG 배포: 아래 ‘배포’)

만든 사람: [ypypk8jmg5-blip](https://github.com/ypypk8jmg5-blip) · 저장소: <https://github.com/ypypk8jmg5-blip/MoxaTerm> · [MIT 라이선스](LICENSE)
사용설명서와 카탈로그는 [`docs/`](docs) 에 있습니다. 버그나 제안은 [Issues](https://github.com/ypypk8jmg5-blip/MoxaTerm/issues) 에 남겨 주세요.

## 기능

**접속**
- 빠른 접속: ⌘L 창이나 툴바 칸에 `user@host:port`, `ssh -p 2222 -i ~/.ssh/key user@host` 처럼 입력
- 세션 저장: 폴더(`운영/DB` 처럼 중첩), 색 표시, 메모, 시작 폴더, 로그 저장
- 인증: 자동(에이전트 → 키 → 비밀번호), 비밀번호, 키 파일(패스프레이즈), SSH 에이전트, keyboard-interactive(OTP)
- 자동 로그인: 비밀번호·패스프레이즈는 macOS 키체인에만 저장, 선택적으로 Touch ID 확인. 모든 세션의 비밀값을 키체인 항목 하나에 모아 두어, 새 버전에서도 키체인 확인은 한 번만 뜹니다
- 서버 키 확인: 처음 접속 시 지문 확인, 키가 바뀌면 경고 (`~/.ssh/known_hosts` 도 읽음)
- LinkShare 연동: LinkShare의 기기 메뉴에서 ‘SSH 연결’을 누르면 `LinkShare` 탭 하나에 분할 창으로 모아 열림. 처음 보는 서버는 확인을 받고 세션 목록의 `LinkShare` 폴더에 저장하며, 다른 폴더에 저장된 서버는 접속할 때마다 확인을 받음. `LinkShare` 폴더의 세션은 묻지 않고 접속하고, 이 폴더에서 접속해도 같은 탭에 열림 (`moxaterm://connect?host=…&port=…&user=…&name=…`, 비밀번호·키·명령은 받지 않음)
- 가져오기: `~/.ssh/config`, MobaXterm `.mxtsessions`
- 끊기면 Enter 또는 ⌘R 로 다시 연결, keep-alive
- 접속 후 실행(스크립트): 설정 › 스크립트 보관함에 저장해 두고 세션마다 켜기 + 세션 전용 명령. 로그인 직후 차례로 입력하며, 패널 › 스크립트 실행 / 우클릭 메뉴로 언제든 다시 실행

**터미널**
- 선택하면 복사, 우클릭 붙여넣기 (MobaXterm 방식, ⌃+클릭은 메뉴)
- 글꼴·크기(⌘+/⌘-), 테마 4종(고대비 포함), 찾기(⌘F)
- **이동한 폴더**: 패널 제목을 누르면(⌘⇧H) 그 탭의 패널들이 다닌 폴더가 최근 것부터 뜨고, 고르면 그 패널이 그 폴더로 `cd`. 기록은 탭의 모든 패널이 함께 쓰고(최대 30개) 작업 공간에 같이 저장됨
  - 서버 패널은 ‘폴더 따라가기’ 연동이 있어야 기록됨. vim 등 프로그램이 떠 있으면 입력하지 않고 알려 줌
- **Finder 에서 열기**: 폴더(또는 파일)를 우클릭 › 서비스 › ‘MoxaTerm에서 새 탭 열기’ / ‘새 MoxaTerm 창 열기’ → 그 폴더에서 로컬 셸. 파일이면 든 폴더, 여러 개면 폴더마다 탭. 앱이 꺼져 있어도 켜면서 엶
  - 메뉴에 안 보이면 시스템 설정 › 키보드 › 키보드 단축키 › 서비스 › 파일 및 폴더에서 켜고, 단축키도 정할 수 있음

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

**패널 → 패널 파일 보내기 (서버 → 서버)**
- 파일 창에서 고른 것을 다른 SSH 패널의 서버로: 우클릭 › 다른 패널로 보내기, 도구 막대 ⇄ 단추, ⌘⌥T, 또는 다른 패널의 터미널·파일 창에 끌어 놓기 (다른 창의 패널도 됨)
- 보내기 전 확인 창: 받는 패널(여러 개 고르기 가능)·받을 폴더(기본은 받는 패널 터미널의 현재 폴더)·같은 이름 처리(이름 바꿔 둘 다 두기 / 덮어쓰기·폴더 합치기 / 건너뛰기)를 고르고, 받을 폴더가 있는지·같은 이름이 있는지를 서버마다 미리 보여 줌
- 보내는 길은 자동으로 고름 — 전송 목록에 `같은 서버` · `직접` · `중계` · `중계·병렬×4` · `중계·동시 ×4대` 로 표시
  - **같은 서버·같은 계정**: 서버 안에서 `cp -a` (네트워크로 옮기지 않음)
  - **Mac 중계 (기본)**: A 에서 읽은 조각을 메모리에서 바로 B 에 씀. Mac 디스크에 남기지 않고, 두 서버가 서로 접속할 수 없어도 됨
  - **병렬 중계**: 큰 파일(32MB 이상)을 구간으로 나눠 A·B 연결을 여러 쌍(기본 4) 열어 동시에 옮김. 둘 중 한 세션이 ‘고속 병렬 전송’이면 기본으로 켜짐
  - **브로드캐스트 그룹 전체로**: 원본을 한 번만 읽어 여러 서버에 동시에 씀. 한 대가 실패해도 나머지는 계속하고, ‘다시’는 실패한 서버에만 보냄
  - **서버끼리 직접 (선택)**: A 에서 `tar | ssh -o BatchMode=yes` 로 B 에 바로. A 가 이미 B 에 키로 접속할 수 있을 때만 되고, 안 되면 이유를 알리고 중계로 자동 전환. 주소는 ‘보내는 서버에서 본 주소’로 고칠 수 있음
- **보낸 뒤 내용 비교 (선택)**: 원본과 받은 것의 sha256 을 파일마다 비교 (서버의 `sha256sum`, 없으면 Mac 이 읽어 계산). 다르면 실패로 표시
- 폴더는 하위까지, 권한·수정 시각 유지, 심볼릭 링크는 링크 그대로. 받는 쪽은 `.moxapart` 로 쓰고 끝나면 제 이름으로 바꾸므로 취소·실패해도 반쯤 쓴 파일이 남지 않음
- 비밀번호와 키는 어느 서버로도 보내지 않음

**화면 분할 (Terminator)**
- **창 여러 개** (⌘N, Dock 아이콘 오른쪽 클릭 › 새 창): 창마다 탭·분할·파일 패널이 따로 있음
- 접속창은 **탭마다 최대 10개** (상태 표시줄에 `이 탭 접속창 n/10`). 탭과 창 수에는 제한이 없음. 꽉 찬 탭에서 분할하면 새 탭에 열지 묻고, 10개가 넘는 세션을 격자로 열면 10개씩 탭을 나눠 엶
- 메뉴 명령은 앞에 있는 창에, 비밀번호·서버 키 확인은 그 연결을 연 창에 뜸. 연결이 있는 창을 닫으면 확인
- **창 관리**: 창이 여러 개 흩어져도 한곳에서 관리
  - 사이드바 ‘열린 창’(⌘⌥4): 모든 창의 탭과 패널을 연결 상태와 함께 보여 줌. 누르면(또는 Return) 그 창·탭·패널로 이동
  - 모든 창을 이 창으로 합치기(⌃⌘M), 목록의 창 머리글 ‘합치기’로 창 하나만 합치기
  - 탭 우클릭 · 윈도우 메뉴: 탭을 새 창으로(⌘⌥N) · 다른 창으로 옮기기. 연결·스크롤백은 그대로, 비게 된 창은 닫힘(파일 전송 중이면 남김)
  - 탭 이름 바꾸기(⌘⇧I, 탭 우클릭), 분할된 패널을 새 탭으로 떼기(⌘⌥B)
  - 창을 macOS 탭으로 묶는 시스템 기능은 끔 (탭이 두 겹이 되지 않게)
- 오른쪽(⌘D)/아래(⌘⇧D) 분할, 경계 끌어서 크기 조절, 균등 분할(⌘⌥E)
- 패널 최대화(⌘⇧↩), 방향키로 패널 이동(⌘⌥←→↑↓), 제목 막대 끌어서 위치 바꾸기
- 브로드캐스트: 끔 / 같은 그룹 / 탭 전체 (⌘⌥O/G/A), 그룹 1~6 (⌃⌘1~6, 색 + 번호로 표시)
- 여러 세션 선택 또는 폴더 → 한 탭에 격자로 열기
- 작업 공간 저장(⌘⌥S)·열기: 탭, 분할 모양과 비율, 각 패널의 연결, 브로드캐스트 그룹, 포커스·최대화, 작업 폴더를 그대로 복원 (비밀번호는 저장하지 않고 키체인 사용)
- 설정 › 일반 › “시작할 때 마지막 작업 공간 다시 열기” — 창이 여러 개였으면 창마다 다시 연다

**포트 포워딩 (사이드바 ‘터널’)**
- 세션마다 `localhost:로컬포트 → 원격호스트:포트` 규칙, 스위치로 켜고 끄기

**X11 포워딩 (서버 프로그램의 창을 이 Mac 에)**
- 세션 편집 › X11 포워딩을 켜고 접속하면, 서버에서 실행한 `xclock`, `gedit` 같은 프로그램의 창이 Mac 에 뜸. 빠른 접속에서는 `ssh -Y user@host`, `~/.ssh/config` 가져오기는 `ForwardX11 yes` 를 읽음
- Mac 에 [XQuartz](https://www.xquartz.org) 가 필요 (꺼져 있으면 창을 띄울 때 자동으로 켬). 서버에는 `xauth` 와 `sshd_config` 의 `X11Forwarding yes` 가 필요하고, 없으면 터미널에 이유를 알림
- **믿을 수 있는 서버에서만 켜기**: `ssh -Y` 와 같은 신뢰 모드라 서버 프로그램이 XQuartz 의 다른 창과 키 입력을 볼 수 있음. `-X` 로 써도 같은 모드로 접속함
- XQuartz 의 인증 쿠키는 서버로 보내지 않고 연결마다 만든 임시 값만 줌. 터미널을 닫거나 `exit` 하면 그 연결의 창도 닫힘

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
  -derivedDataPath build.noindex -skipPackagePluginValidation build
open build.noindex/Build/Products/Debug/MoxaTerm.app
```

카탈로그는 `docs/catalog/catalog.html` 을 고친 뒤 `scripts/build-catalog.sh` 로 PDF 를 다시 만듭니다 (Google Chrome 필요).

`MoxaTerm.xcodeproj` 와 xcframework 는 생성물이라 git 에 넣지 않습니다. 설정은 `project.yml` 을 고칩니다.

## 배포

결과는 `dist/MoxaTerm-<버전>.dmg` 와 `.sha256` 입니다. Apple 실리콘 전용, macOS 14 이상, 약 5MB입니다.
DMG 안에는 앱, ‘응용 프로그램’ 바로 가기, 설치 안내문(`scripts/dmg/`)이 들어 있습니다.

```bash
scripts/release.sh --internal                    # 팀 내부 배포 (Apple 개발자 계정 없이, ad-hoc 서명)
TEAM_ID=ABCDE12345 scripts/release.sh --notarize # 정식 배포 (Developer ID 서명 + 공증 + 스테이플)
```

| | 내부 배포 (`--internal`) | 정식 배포 (`--notarize`) |
|---|---|---|
| 필요한 것 | 없음 | Apple Developer Program (연 99달러), Developer ID 인증서 |
| 처음 열 때 | 시스템 설정 › 개인정보 보호 및 보안 › **그래도 열기** 한 번 (또는 `xattr -dr com.apple.quarantine /Applications/MoxaTerm.app`) | 경고 없이 열림 |
| 새 버전 설치 후 | 키체인 접근 확인 한 번 (‘항상 허용’) | 묻지 않음 |

공증 전 한 번: `xcrun notarytool store-credentials moxaterm-notary --apple-id <애플ID> --team-id <TEAMID>`

## 자동 점검

실제 SSH 서버에 대고 셸·SFTP·포트 포워딩을 확인합니다.

```bash
# 키 인증
build.noindex/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest <host> <port> <user> <개인키경로>
# 비밀번호 인증 (비밀번호는 환경 변수로) + 전송 방식별 무결성·속도 점검
MOXATERM_TEST_PASSWORD=… MOXATERM_TEST_METHODS=scp,sftp,parallel MOXATERM_TEST_MB=256 \
MOXATERM_TEST_STREAMS=4 MOXATERM_TEST_FORWARD_PORT=22 \
  build.noindex/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest <host> <port> <user> -
```

X11 포워딩까지 보려면 서버에서 실행할 명령과 출력에 있어야 할 글자를 줍니다 (서버에 `xdpyinfo` 필요).

```bash
MOXATERM_TEST_X11='xdpyinfo | grep dimensions' MOXATERM_TEST_X11_EXPECT='pixels' \
  build.noindex/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest <host> <port> <user> <개인키경로>
```

측정 예 (M1 Pro, 1GB 무작위 파일, 같은 Mac 의 sshd — 네트워크 제약 없음):

| 방식 | 올리기 | 내려받기 |
|---|---|---|
| SFTP | 347 MB/s | 384 MB/s |
| SCP | 423 MB/s | 434 MB/s |
| 병렬 2연결 | 671 MB/s | 713 MB/s |
| 병렬 4연결 | 1,112 MB/s | 1,251 MB/s |

Docker Desktop 컨테이너로는 포트 포워딩 경로가 약 180 MB/s 에서 막혀(OpenSSH scp 4개 동시도 181 MB/s) 방식 차이가 드러나지 않습니다.

패널 → 패널 전송 점검 (비밀번호는 tsv 에서 읽음). 받는 세션을 여러 개 주면 동시 전송도, `MOXATERM_TEST_DIRECT` 를 주면 서버끼리 직접 보내기도 점검합니다.

```bash
MOXATERM_TEST_MB=256 MOXATERM_TEST_DIRECT=user02@172.17.0.3 \
  build.noindex/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest-relay testenv/.secrets/credentials.tsv test-01 test-02 test-03 test-04 test-05
```

측정 예 (Docker 테스트 서버, 256MB): 중계 약 100~110 MB/s, 4대 동시 7.3초(받은 합계 141 MB/s, 한 대씩 4번이면 약 9.5초), 서버끼리 직접 97 MB/s.
Docker Desktop 은 모든 서버가 같은 가상 머신의 네트워크(합계 약 200 MB/s)를 나눠 쓰므로 병렬 중계의 이득은 여기서 드러나지 않습니다 (실제 10G 망에서 연결당 CPU 한계를 넘기 위한 기능).

LinkShare 연동 주소 점검 (네트워크를 쓰지 않음): `… /MoxaTerm --selftest-link`

키체인 점검. 시험용 서비스 이름만 쓰므로 실제 비밀번호는 건드리지 않습니다.

```bash
# 보관함 쓰기·읽기, 예전 세션별 항목 옮기기, 지우기, 동시 읽기
MOXATERM_KEYCHAIN_NO_UI=1 build.noindex/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --selftest-keychain
# 빌드가 바뀌면 암호 창이 몇 번 뜨는지: A 로 쓰고 다른 빌드 B 로 읽는다. 셸에서 바로 실행하면 확인을 건너뛰므로 open 으로 띄운다
open -W -n --stdout /dev/stdout --env MOXATERM_KEYCHAIN_NO_UI=1 A.app --args --keychain-bench write-vault   # 또는 write-legacy
open -W -n --stdout /dev/stdout --env MOXATERM_KEYCHAIN_NO_UI=1 B.app --args --keychain-bench read          # 끝나면 … wipe
```

측정 (세션 10개, 다른 빌드에서 읽기): 예전 방식(세션마다 항목) 암호 창 9번 → 보관함 1번. 같은 빌드는 0번.
Apple 팀 ID 없이 서명하면(직접 만든 인증서 포함) macOS 가 항목을 빌드 지문(cdhash)에 묶기 때문에, 새 버전에서 한 번은 묻습니다.
아예 묻지 않게 하려면 Developer ID 로 서명해야 합니다 (`--notarize`).

### 테스트 서버 10대 (Docker)

`scripts/test-servers.sh up` 은 127.0.0.1:2201~2210 에 SSH 서버 10대를 띄웁니다. 계정은 user01~user10이고 비밀번호는 무작위로 만들어
`testenv/.secrets/credentials.tsv` (git 제외)에 적습니다. `status` / `down` / `purge` 로 관리합니다.
test-10 은 scp 를 뺀 서버라 SCP → SFTP 자동 전환을 시험할 수 있습니다.
`scripts/test-servers.sh trust 01 02` 는 test-01 이 test-02 에 키로 접속하게 만들어(컨테이너 안에서만) 서버끼리 직접 보내기를 시험할 수 있게 합니다.

```bash
# 10대를 앱의 세션 목록(test/docker 폴더)에 등록하고 비밀번호는 키체인에 넣기 (앱을 끈 상태에서)
build.noindex/Build/Products/Debug/MoxaTerm.app/Contents/MacOS/MoxaTerm --seed-sessions testenv/.secrets/credentials.tsv test/docker
```

## 구조

```
MoxaTerm/
  App/        앱 진입점, 메뉴 명령, 자동 점검
  SSH/        libssh2 래퍼: 세션·인증·서버 키, 셸 채널, SFTP, 포트 포워딩, X11 포워딩
  Model/      세션 저장소, 키체인, 가져오기, 설정·테마, 비밀번호 입력 창
  Workspace/  탭 · 분할 트리 · 패널(터미널) · 브로드캐스트
  Files/      SFTP 브라우저, 전송 대기열, 원격 편집
  Views/      화면
scripts/      의존성 빌드, 배포
```

데이터 위치: `~/Library/Application Support/MoxaTerm/` (세션 `sessions.json`·작업 공간 `workspaces.json`·스크립트 `scripts.json`·서버 키 `known_hosts.json`), 로그 `~/Library/Logs/MoxaTerm/`.

## 아직 없는 것

- Jump host(ProxyJump), 원격(-R)·동적(-D) 포워딩, 시리얼 연결
- 자동 업데이트(Sparkle)

## 만든 사람 · 라이선스

- 만든 사람: [ypypk8jmg5-blip](https://github.com/ypypk8jmg5-blip). 앱의 **MoxaTerm › MoxaTerm에 관하여** 와 **도움말 › GitHub 저장소 열기** 에도 표시됩니다.
- 라이선스: [MIT](LICENSE). 자유롭게 쓰고 고치고 배포할 수 있으며, 저작권 표시와 라이선스 문구는 남겨 주세요.

함께 배포되는 오픈 소스 (각각의 라이선스를 따릅니다):

| 이름 | 쓰는 곳 | 라이선스 |
|---|---|---|
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | 터미널 화면 | MIT |
| [libssh2](https://libssh2.org) | SSH · SFTP · SCP | BSD-3-Clause |
| [OpenSSL](https://openssl.org) | 암호화 (libssh2 가 사용) | Apache-2.0 |
