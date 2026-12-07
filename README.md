# Launch Board

[한국어](README.ko.md)

Launch Board is a native macOS app for monitoring and managing `launchd` jobs. See which services are running on this Mac and on Macs you connect to over SSH, along with when each service was last observed.

- Browse services by origin, then organize the ones you care about in My Services and custom groups.
- Enable the collector to see CPU and memory history for each job’s reported process. View its observed TCP listening ports.
- Start, restart, or stop a local user LaunchAgent after confirming the target.
- Monitor remote services over SSH. With a verified server identity and a supported collector, you can also edit server groups.
- On supported Macs, use on-device Apple Intelligence to explain what a service does.

## Requirements

Launch Board targets Apple Silicon Macs running macOS 26 or later. This preview's distribution checks were run on macOS 27. Fresh installation on macOS 26 remains unverified.

Download the ZIP from [Releases](https://github.com/duck-juice/launch-board/releases), open it in Finder, and move `Launch Board.app` to Applications before launching it.

The app interface is currently in Korean. Open **전체 서비스** (All Services) in the sidebar or choose **새 서비스 찾기…** (Find New Services) from the **내 서비스** (My Services) contextual menu. The collector and launch-at-login options can be enabled separately in **설정…** (Settings).

## Build from source

Use Xcode 26 or later. The app icon requires Xcode’s `actool`.

```sh
./scripts/test.sh
./scripts/build-app.sh
open "build/Launch Board.app"
```

The build script signs the app for local use. Direct distribution uses separate Developer ID signing and notarization.

## Contributing

Bug fixes and improvements are welcome as pull requests to this repository. [Contribution guide](CONTRIBUTING.md)

## License

Launch Board is available under the [MIT License](LICENSE).
