# remote-print

Git 저장소를 인쇄 대기열로 쓰는 macOS 원격 인쇄 도구입니다.
휴대폰·태블릿·다른 PC 어디서든 PDF나 이미지를 `queue/` 에 올리기만 하면,
집(또는 사무실)에 켜져 있는 Mac이 60초 안에 자동으로 인쇄합니다.

프린터 제조사 앱, 클라우드 인쇄 서비스, 포트 포워딩, VPN 이 필요 없습니다.
GitHub(또는 아무 Git 원격 저장소)만 있으면 됩니다.

```
[휴대폰/웹]  queue/에 파일 추가 → git push
                    │
                    ▼
[Mac] print-worker.sh (launchd, 60초마다)
      1. git pull
      2. queue/ 스캔 (*.pdf *.png *.jpg *.jpeg *.txt *.ps)
      3. lp 로 인쇄 (기본 프린터 또는 지정 프린터)
      4. 성공한 파일을 printed/ 로 이동
      5. 변경 사항을 "chore: printed N file(s)" 로 커밋·푸시
                    │
                    ▼
[어디서든]  printed/ 를 보면 인쇄된 이력 확인
```

`queue/` 는 "아직 인쇄되지 않은 것", `printed/` 는 "인쇄된 것" 입니다.
인쇄에 실패한 파일은 `queue/` 에 그대로 남아 다음 주기에 다시 시도합니다.

---

## 요구 사항

- macOS (CUPS `lp` 사용)
- 프린터가 Mac에 설정되어 있을 것 (시스템 설정 → 프린터 및 스캐너)
- `git`, `lpstat`, `launchctl` (macOS 기본 포함)
- 원격 저장소 접근 권한. **HTTPS 보다 SSH 키를 권장합니다** — launchd 는 백그라운드에서
  실행되므로 키체인 암호 입력창을 띄울 수 없습니다. 아래 "자격 증명" 항목을 참고하세요.

## 빠른 시작

```bash
git clone git@github.com:<사용자>/remote-print.git
cd remote-print
./install.sh
```

`install.sh` 가 하는 일:

1. `lpstat -p`, `lpstat -d` 로 사용 가능한 프린터와 기본 프린터를 보여줍니다.
2. 프린터 이름을 물어봅니다 (Enter = macOS 기본 프린터 사용). 답을 `config.env` 에 저장합니다.
3. `~/Library/LaunchAgents/com.remote-print.worker.plist` 를 만들고 등록합니다.
   60초마다 `print-worker.sh` 를 실행하며, 표준 출력/에러는 `logs/launchd.log` 로 갑니다.

설치 직후 한 번 바로 실행하려면:

```bash
bash ./print-worker.sh
```

## 사용법

인쇄하고 싶은 파일을 `queue/` 에 넣고 커밋·푸시하면 끝입니다.

```bash
cp ~/Documents/보고서.pdf queue/
git add queue/보고서.pdf
git commit -m "print: 보고서"
git push
```

GitHub 웹에서도 됩니다. 저장소의 `queue/` 폴더로 들어가 **Add file → Upload files** 로
PDF나 사진을 올리면, Mac이 다음 주기에 받아서 인쇄합니다.
(휴대폰에서는 GitHub 앱이나 모바일 브라우저로 같은 방식으로 올릴 수 있습니다.)

인쇄 가능한 확장자: `.pdf .png .jpg .jpeg .txt .ps` (대소문자 구분 없음)
`.` 으로 시작하는 숨김 파일과 `.gitkeep` 은 무시합니다.

## 설정 (`config.env`)

`install.sh` 가 만들어 주며, 직접 수정해도 됩니다. 이 파일은 `.gitignore` 에 있어 커밋되지 않습니다.

| 변수 | 기본값 | 설명 |
| --- | --- | --- |
| `PRINTER_NAME` | `""` | 프린터 큐 이름 (`lpstat -p` 의 이름). 비우면 macOS 기본 프린터를 사용합니다. |
| `AUTO_PUSH` | `true` | 인쇄 후 `queue/`, `printed/` 변경을 자동 커밋·푸시할지 여부. `false` 면 커밋하지 않습니다. |
| `LP_OPTIONS` | `""` | `lp` 에 그대로 넘길 추가 옵션. 예: `"-o media=A4 -o fit-to-page"` |

예시는 `config.env.example` 에 있습니다.

프린터 이름 찾기:

```bash
lpstat -p            # 등록된 프린터 목록
lpstat -d            # 기본 프린터
lpoptions -p <이름> -l   # 그 프린터가 지원하는 옵션 (양면, 컬러 등)
```

양면 인쇄 예시: `LP_OPTIONS="-o sides=two-sided-long-edge"`

## 로그

| 파일 | 내용 |
| --- | --- |
| `logs/print-worker.log` | worker 실행 기록 (pull, 인쇄 성공/실패, 커밋·푸시 결과) |
| `logs/launchd.log` | launchd 가 받은 표준 출력/에러 |

`logs/*.log` 는 커밋되지 않습니다. 실시간으로 보려면:

```bash
tail -f logs/print-worker.log
```

## 제거

```bash
./uninstall.sh
```

launchd 에이전트를 내리고 plist 파일을 지웁니다.
`config.env`, `queue/`, `printed/`, `logs/` 는 남겨 두므로 필요하면 직접 삭제하세요.

## 자격 증명

launchd 작업은 로그인 세션 밖에서 돌기 때문에, `git push` 가 키체인 접근을 요구하면
조용히 실패합니다. 다음 중 하나를 권장합니다.

- **SSH 키 사용** (권장): `git remote set-url origin git@github.com:<사용자>/remote-print.git`
  처럼 SSH 주소로 바꾸고, 키에 암호가 없다면 `ssh-add --apple-use-keychain` 으로 등록해 둡니다.
- **Personal Access Token 을 키체인에 저장**: `git config --global credential.helper osxkeychain`
  후 한 번 직접 `git push` 해서 자격 증명을 저장합니다.

푸시가 실패해도 인쇄 자체는 정상 동작하며, 다음 주기에 다시 시도합니다.
`logs/print-worker.log` 의 `ERROR 푸시에 실패했습니다` 를 확인하세요.

## 보안 팁 — 개인 문서를 인쇄한다면 Private 저장소를 쓰세요

이 저장소를 **Public** 으로 두면 `queue/` 에 올린 PDF와 사진을 **인터넷의 누구나**
볼 수 있고, `printed/` 에는 인쇄한 문서가 계속 쌓입니다.
주민등록등본, 계약서, 병원 서류, 신분증 사진처럼 개인적인 문서를 인쇄할 계획이라면:

1. 이 저장소를 **Fork** 하거나 새 **Private** 저장소로 복사한 뒤,
2. 그 저장소를 `git clone` 해서 `./install.sh` 로 설치하세요.

```bash
# Private 저장소로 복사하는 예시
git clone git@github.com:<사용자>/remote-print.git
cd remote-print
git remote set-url origin git@github.com:<사용자>/my-print-queue.git   # Private 저장소
git push -u origin main
```

추가로:

- `printed/` 는 인쇄 이력이므로 주기적으로 비우세요 (`git rm -r --cached printed/* && ...`).
- 저장소에 올린 파일은 Git 기록에 남습니다. 민감한 문서는 인쇄 후 `printed/` 에서도 지우고
  기록까지 정리하는 것을 권합니다.
- 공용 컴퓨터의 Git 자격 증명은 따로 관리하세요.

## 동작 세부 사항

- **중복 실행 방지**: `logs/.print-worker.lock` 디렉터리로 잠급니다. launchd 실행과 수동 실행이
  겹치면 한쪽은 건너뜁니다. 10분 넘게 남은 잠금은 자동으로 회수합니다.
- **안전한 pull**: `git pull --rebase --autostash` 를 사용하고, 실패하면 rebase 를 되돌린 뒤
  로컬 파일로 계속 인쇄합니다.
- **이름 충돌**: `printed/` 에 같은 이름이 있으면 `이름-YYYYMMDD-HHMMSS.pdf` 로 저장합니다.
- **실패 처리**: `lp` 가 실패한 파일은 `queue/` 에 남겨 다음 주기에 재시도합니다.
- **커밋**: 인쇄된 파일이 있을 때만 `queue/`, `printed/` 를 스테이징하고
  `chore: printed N file(s)` 로 커밋합니다.

## 파일 구조

```
remote-print/
├── print-worker.sh        # 인쇄 작업자 (launchd 가 60초마다 실행)
├── install.sh             # 설치: config.env 생성 + launchd 등록
├── uninstall.sh           # 제거: launchd 해제 + plist 삭제
├── config.env.example     # 설정 예시 (config.env 는 커밋되지 않음)
├── queue/                 # 인쇄 대기 파일을 여기에 올립니다
├── printed/               # 인쇄가 끝난 파일 보관
├── logs/                  # 실행 로그
├── LICENSE
└── README.md
```

## 문제 해결

| 증상 | 확인 |
| --- | --- |
| 아무것도 인쇄되지 않음 | `lpstat -p` 로 프린터 상태, `logs/print-worker.log` 확인. `bash ./print-worker.sh` 로 수동 실행해 보세요. |
| `lp: Error - unable to access ...` | 파일 경로/권한 문제입니다. `queue/` 파일이 실제로 받아졌는지 확인하세요. |
| 인쇄는 되는데 `printed/` 로 안 옮겨짐 | `printed/` 쓰기 권한과 디스크 공간을 확인하세요. |
| 푸시만 실패 | 위 "자격 증명" 항목. `git push` 를 직접 한 번 실행해 보세요. |
| launchd 작업이 안 도는데 수동 실행은 됨 | `launchctl print gui/$(id -u)/com.remote-print.worker` 로 상태 확인, `logs/launchd.log` 확인. |
| 등록 해제 후 다시 등록 | `./uninstall.sh && ./install.sh` |

## 라이선스

MIT License. 자세한 내용은 [LICENSE](LICENSE) 를 참고하세요.
