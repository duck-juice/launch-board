# Contributing to Launch Board

[한국어](#한국어)

Please send bug fixes and improvements you’d like included in Launch Board as pull requests to the upstream repository. For larger changes, you can open an issue to discuss the intended behavior first. [Upstream repository](https://github.com/duck-juice/launch-board)

1. Fork the repository and make your change on a branch.
2. Run `./scripts/test.sh`. If the change affects the app bundle, also run `./scripts/build-app.sh`.
3. Open a pull request against upstream `main`. Describe what changed and how you verified it. For a bug fix, include reproducible steps and the macOS version. Use synthetic service data in logs and screenshots.

## 한국어

런치보드에 반영하고 싶은 버그 수정과 개선은 원본 저장소에 PR로 보내 주세요. 동작이 크게 바뀌는 제안은 이슈에서 먼저 변경 방향을 논의할 수 있습니다. [원본 저장소](https://github.com/duck-juice/launch-board)

1. 저장소를 포크하고 브랜치에서 수정합니다.
2. `./scripts/test.sh`를 실행합니다. 앱 번들에 영향을 주는 변경이면 `./scripts/build-app.sh`도 실행합니다.
3. 원본의 `main`으로 PR을 보냅니다. 변경 내용과 확인 방법을 적고, 버그 수정에는 재현 단계와 macOS 버전을 포함해 주세요. 로그와 스크린샷에는 합성 서비스 데이터를 사용해 주세요.
