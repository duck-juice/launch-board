# Launch Board

[English](README.md)

Launch Board는 Mac에서 `launchd` 서비스를 조회하고 관리하는 SwiftUI 앱입니다. 이 Mac과 SSH로 연결한 Mac에서 서비스의 현재 상태와 마지막 관측 시각을 확인할 수 있습니다.

- 서비스 출처별로 탐색하고, 자주 확인하는 서비스를 ‘내 서비스’와 그룹에 모읍니다.
- 수집기를 켜면 대표 프로세스의 CPU·메모리 이력을 봅니다. 관측된 TCP 수신 포트도 확인할 수 있습니다.
- 이 Mac의 사용자 LaunchAgent는 대상 확인 후 시작·재시작·중지할 수 있습니다.
- 원격 서비스는 SSH로 조회합니다. 서버 신원을 확인했고 수집기가 지원하면 서버 그룹도 편집할 수 있습니다.
- Apple Intelligence를 사용할 수 있는 Mac에서는 기기 내 모델로 서비스를 설명할 수 있습니다.

## 실행 환경

Apple Silicon Mac과 macOS 26 이상을 대상으로 합니다. 이번 프리릴리스의 배포 검사는 macOS 27에서 진행했습니다. macOS 26 신규 설치는 아직 검증하지 않았습니다.

[Releases](https://github.com/duck-juice/launch-board/releases)에서 ZIP을 내려받아 Finder에서 풀고 `Launch Board.app`을 응용 프로그램 폴더에 옮긴 뒤 실행합니다. 사이드바의 **전체 서비스**를 열거나 **내 서비스**의 우클릭 메뉴에서 **새 서비스 찾기…**를 선택합니다. 수집기와 로그인 시 실행은 **설정…**에서 각각 켤 수 있습니다.

## 소스에서 빌드

Xcode 26 이상이 필요합니다. 앱 아이콘을 만들 때 Xcode의 `actool`을 사용합니다.

```sh
./scripts/test.sh
./scripts/build-app.sh
open "build/Launch Board.app"
```

빌드 스크립트는 로컬 실행용 서명을 적용합니다. 외부 배포용 Developer ID 서명과 공증은 별도 절차입니다.

## 기여

버그 수정과 개선은 원본 저장소에 PR로 보내 주세요. [한국어 기여 안내](CONTRIBUTING.md#한국어)

## 라이선스

런치보드는 [MIT 라이선스](LICENSE)로 배포합니다.
