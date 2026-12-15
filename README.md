# remote-print

휴대폰에서 고른 PDF·사진을 집(또는 사무실) Mac 에 연결된 프린터로 인쇄합니다.
서버, 포트 포워딩, VPN, 유료 서비스가 필요 없습니다. GitHub 무료 계정만 있으면 됩니다.

**GitHub 를 믿지 않아도 안전하게** 만들었습니다.

- 문서는 휴대폰에서 암호화된 뒤 올라갑니다. GitHub 에는 암호문만 남고, 풀 수 있는 건 내 Mac 뿐입니다.
- 인쇄 요청마다 휴대폰 Face ID(패스키)로 서명합니다. 레포에 파일을 넣을 수 있는 사람이라도 등록된 휴대폰 없이는 한 장도 인쇄할 수 없습니다.
- Mac 은 우편함을 **읽기만** 합니다. 레포 내용을 실행하지 않으므로, 레포가 털려도 Mac 에서 코드가 돌지 않습니다.

```
[휴대폰 페이지]  PDF/사진 고르기 → age 로 암호화 → Face ID 서명 → 비공개 우편함 레포에 업로드
                                  │
                                  ▼
[Mac] rp-worker.sh (launchd, 60초마다)
      1. 우편함을 읽기 전용으로 fetch (작업 트리 없음, 파일을 실행하지 않음)
      2. 서명 검증: 등록된 기기? Face ID? 원래 페이지에서? 문서가 바뀌지 않았나? 오래된/재전송 요청 아닌가?
      3. age 로 복호화 → PDF/PNG/JPEG 인지 파일 내용으로 확인
      4. lp 로 인쇄
```

## 준비물

- macOS, 프린터(이미 등록돼 있거나 같은 Wi-Fi 의 AirPrint 프린터)
- [Homebrew](https://brew.sh) — `git`, `gh`, `age`, `qrencode` 는 설치 스크립트가 알아서 설치합니다
- GitHub 무료 계정
- 휴대폰: iOS 16 이상 Safari, 또는 최신 Android Chrome (패스키 지원)

## 설치 (Mac)

```bash
git clone https://github.com/jerrymakescheese/remote-print.git
cd remote-print
./install.sh
```

설치 스크립트가 하는 일:

1. **프린터** — 등록된 프린터 목록에서 고릅니다. 없으면 `n` 을 눌러 네트워크(AirPrint/USB)에서 찾아
   드라이버 없이(IPP Everywhere) 등록합니다. 그 프린터가 지원하는 용지 크기와 양면 인쇄만 물어봅니다.
2. **Mac 암호화 키** — `age` 키(양자 내성 ML-KEM-768 + X25519)를 만듭니다. Mac 밖으로 나가지 않습니다.
3. **GitHub 레포 두 개** (둘 다 무료)
   - `print-mailbox` **비공개**: 암호화된 인쇄 요청이 쌓이는 우편함
   - `print-page` 공개: 휴대폰 페이지 코드만 (GitHub Pages). 문서·비밀은 없습니다.
     페이지를 내 계정에 따로 두므로, 이 프로젝트 원작자 계정이 털려도 내 페이지는 바뀌지 않습니다.
4. **읽기 전용 배포 키** — Mac 이 키체인·암호 입력 없이 우편함을 읽습니다. GitHub 서버 키는
   `api.github.com/meta` 에서 받아 고정합니다.
5. **백그라운드 작업** — `~/Library/LaunchAgents/com.remote-print.worker.plist`, 60초마다 실행
6. **QR 코드** — 휴대폰 카메라로 찍습니다

설치 파일은 모두 `~/Library/Application Support/remote-print/` 에 있습니다 (권한 700).

## 휴대폰 연결

1. Mac 화면의 QR 을 휴대폰 카메라로 찍어 페이지를 엽니다. (홈 화면에 추가해 두면 앱처럼 쓸 수 있습니다)
2. **토큰 넣기** — 페이지의 버튼이 이름·권한이 채워진 GitHub 토큰 만들기 화면을 엽니다.
   *Repository access* 에서 **Only select repositories → `print-mailbox`** 하나만 고르고 만든 토큰을 붙여 넣습니다.
   페이지는 우편함의 Mac 공개키가 QR 에 담긴 해시와 같은지 확인합니다.
3. **Face ID 로 등록** — 이 휴대폰 전용 패스키를 만듭니다. Mac 이 1분 안에 등록합니다.

휴대폰을 더 연결하려면 Mac 에서 `./install.sh --pair` (QR 은 24시간 동안 한 번만 쓸 수 있습니다).

## 인쇄

페이지에서 PDF 나 사진을 고르고 **Face ID 로 보내기**. 1분 안에 인쇄됩니다.
iPhone 사진(HEIC)은 휴대폰에서 JPEG 로 바꿔 보냅니다. 20MB 까지 보낼 수 있습니다.

## AI 비서 연결 (Meta Muse 등, 선택)

```bash
./install.sh --muse
```

Cloudflare Workers 무료 요금제에 작은 MCP 서버(`muse/`)를 배포합니다. Cloudflare 무료 계정만 있으면 됩니다.

1. 설치가 끝나면 **주소 하나**(`https://remote-print-muse.<계정>.workers.dev/mcp/<비밀값>`)가 나옵니다.
   API 키를 따로 묻는 커넥터면 서버 주소는 `https://remote-print-muse.<계정>.workers.dev/mcp`, API 키는 비밀값입니다.
2. Muse 의 설정 → Connectors → 사용자 지정 커넥터에 넣습니다.
3. 휴대폰 페이지의 **AI 비서 자동 인쇄**를 Face ID 로 **한 번** 켭니다.
4. 그다음부터 Muse 에게 "이거 인쇄해줘" 라고 하면 맥북이 1분 안에 가져가 바로 인쇄합니다.

도구는 두 개입니다. `print_text`(글), `print_url`(공개 https 주소의 PDF·PNG·JPEG).

어떻게 동작하나:

- 서버는 맥북 공개키로 암호화한 요청을 7일 동안 들고 있을 뿐입니다. 인쇄도, GitHub 쓰기도 못 합니다.
- 맥북은 1분마다 서버에서 요청을 직접 가져와 인쇄하고, 처리한 요청은 서버에서 지웁니다.
- 단 **휴대폰이 Face ID 로 서명한 "켜기"**(`muse-allow/`)가 지금 서버 주소(`muse.txt`)를 가리킬 때만 그렇게 합니다. 서명은 맥북이 직접 검증합니다.
- 켜기 10분 전보다 오래된 요청은 인쇄하지 않습니다. 휴대폰에서 끄면 바로 멈춥니다(끌 때는 Face ID 가 필요 없습니다).

주의:

- **켜 두는 동안에는 주소(API 키)를 아는 쪽은 누구든 인쇄할 수 있습니다.** 맥북의 시간당 인쇄 한도와 형식 제한(PDF·PNG·JPEG·텍스트)은 그대로 적용됩니다.
- 주소가 샜다면 `rm ~/Library/Application\ Support/remote-print/muse_secret && ./install.sh --muse` 로 새 주소를 만드세요. 주소가 바뀌면 자동 인쇄가 멈추고, 휴대폰에서 다시 켜야 합니다.
- AI 에게 맡긴 문서는 AI 회사 서버와 Cloudflare 를 거칩니다. 민감한 서류는 휴대폰 페이지로 직접 보내세요.
- 서버를 없애려면 `cd ~/Library/Application\ Support/remote-print/muse && npx wrangler delete`. Cloudflare 계정이 여러 개면 첫 번째에 배포합니다. 다른 계정은 `MUSE_ACCOUNT=<계정 ID> ./install.sh --muse`.

## 보안 모델

| 무엇이 털리면 | 결과 |
| --- | --- |
| GitHub / 우편함 레포 | 암호문만 보입니다. 인쇄도, Mac 에서 코드 실행도 못 합니다. |
| 휴대폰의 GitHub 토큰 | 우편함에 파일을 넣을 수 있지만, Face ID 서명이 없어 인쇄되지 않습니다. |
| Mac 의 배포 키 | 읽기 전용이라 암호문을 읽을 수만 있습니다. |
| 공개 페이지 레포 (내 계정) | 페이지 코드를 바꾸면 그 뒤로 보내는 문서를 가로챌 수 있습니다. 내 GitHub 계정을 2단계 인증으로 지키세요. |
| 휴대폰 분실 | Face ID 없이는 서명할 수 없습니다. 그래도 Mac 에서 기기를 지우세요 (아래). |

Mac 이 확인하는 것: 등록된 기기의 서명인지, Face ID(사용자 확인)를 거쳤는지, 내 페이지 주소에서 서명했는지,
서명 뒤 문서가 바뀌지 않았는지, 7일 넘은 요청이 아닌지, 이미 처리한 요청이 아닌지, 시간당 20건을 넘지 않았는지,
파일 내용이 PDF/PNG/JPEG 인지(PostScript 등은 거부).

참고: `<사용자>.github.io` 아래의 다른 GitHub Pages 사이트는 같은 출처(origin)를 씁니다.
같은 계정에 믿지 못하는 코드를 Pages 로 올리지 마세요.

### 기기 지우기

```bash
ls ~/Library/Application\ Support/remote-print/devices/      # 등록된 기기 (패스키 ID.pem)
rm ~/Library/Application\ Support/remote-print/devices/<ID>.pem
```

## 설정

`~/Library/Application Support/remote-print/config` (KEY=VALUE, 셸 코드로 실행하지 않습니다)

| 키 | 기본값 | 설명 |
| --- | --- | --- |
| `PRINTER` | 설치 때 고른 프린터 | `lpstat -e` 의 이름 |
| `LP_OPTIONS` | `-o media=A4 -o fit-to-page` 등 | `lp` 에 넘길 옵션 |
| `MAX_BYTES` | `20000000` | 받는 문서 최대 크기 |
| `MAX_PER_HOUR` | `20` | 시간당 최대 인쇄 건수 |
| `MAX_AGE_DAYS` | `7` | 이보다 오래된 요청은 거부 |

프린터나 용지를 바꾸려면 `./install.sh` 를 다시 실행하면 됩니다 (키와 레포는 그대로 씁니다).

## 로그와 상태

```bash
tail -f ~/Library/Application\ Support/remote-print/logs/worker.log
launchctl print gui/$(id -u)/com.remote-print.worker | grep -E 'state|last exit'
```

`state/done` 에 처리한 요청(`<작업ID> <시각> printed|rejected|skipped`)이 남습니다. 거부 이유는 로그의 `REJECT` 줄에 있습니다.

## 제거

```bash
./uninstall.sh            # 백그라운드 작업만 멈춤 (키·설정 유지)
./uninstall.sh --purge    # Mac 의 키·설정·기록까지 삭제
```

GitHub 의 `print-mailbox`, `print-page` 레포와 배포 키는 GitHub 에서 직접 지우세요.

## 개발

```bash
bash tests/selftest.sh    # 네트워크·프린터 없이 워커 검증 로직 시험 (정상 2 + 공격 8 + 재전송·한도)
```

- `lib/rp-worker.sh` — Mac 워커 (bash 3.2, openssl, age, plutil 만 사용)
- `web/` — 휴대폰 페이지 (`app.js`, 빌드 도구 없음). `web/age.js` 는 [age-encryption](https://github.com/FiloSottile/typage) 0.3.1 번들이며 재생성 방법은 파일 머리말에 있습니다.
- `install.sh`, `uninstall.sh`

### 요청 형식 (`queue/<작업ID>/`)

| 파일 | 내용 |
| --- | --- |
| `doc.age` | age 로 암호화한 문서 |
| `meta.json` | `{"v":1,"job":"<작업ID>","created":<ms>,"sha256":"<doc.age 해시>","size":<바이트>}` |
| `assert.json` | WebAuthn 서명 `{"credId","authData","clientData","sig"}` (base64url). challenge = SHA-256(meta.json 원본 바이트) |

## 한계

- Mac 이 켜져 있고 로그인돼 있어야 인쇄됩니다.
- iPhone 의 공유 시트에서 바로 보낼 수는 없습니다 (iOS 가 웹페이지를 공유 대상으로 허용하지 않음). 페이지를 열고 파일을 고르세요.
- Mac 은 읽기만 하므로 처리한 요청이 우편함에 남습니다 (암호문). 필요하면 우편함 레포에서 `queue/` 를 지우세요.

## 라이선스

MIT. `web/age.js` 는 BSD-3-Clause(age-encryption) 및 MIT(@noble, @scure) 코드를 포함합니다.
