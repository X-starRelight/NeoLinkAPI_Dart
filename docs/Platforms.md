# 宿主应用接入指南

`neolink_api` 是纯 Dart API 库，不是可独立运行的客户端软件。宿主应用负责界面、配置存储、
启动/关闭生命周期、系统权限、后台保活、网络变化处理和更新提示；本库只负责 NeoLink 协议、
安全连接、心跳和 TCP/UDP 转发。

## 跨平台实现边界

- 只使用 Dart 标准库 `dart:async`、`dart:convert`、`dart:io`、`dart:typed_data` 等；
- X25519（`cryptography`）与 SHA-256（`crypto`）均为纯 Dart 实现，不需要 FFI、JNI 或原生动态库；
- 不依赖 Java 运行时，不包含 Android AAR / iOS Framework / Windows DLL；
- 不包含 UI、托盘、开机自启、自动更新下载器或安装器；
- TCP/UDP 隧道不经过 HTTP/TLS 协议栈，但 `NodeFetcher` 拉取 NKM 使用 `HttpClient`；NKM 地址应尽量
  使用 HTTPS；
- 运行期调用 `start()` 返回 `Future`，它不会阻塞 Dart 事件循环，但会在整个隧道存活期间保持未完成；
  宿主必须从自己的后台任务、隔离区（如需）或服务生命周期中启动，并负责收集其错误。

## Windows

- 已在本地 Windows 上验证 105 项测试、Java 互操作 A/B 和 `dart compile kernel` 编译冒烟；
- 无额外运行时或原生组件，宿主可以是 Dart 控制台/服务程序、Flutter Windows 应用或其他 Dart 宿主；
- `Process`、托盘、窗口、开机自启等均由宿主实现；
- 版本不兼容协商时，Windows 上发送的客户端类型是 `exe`；这只影响协议字段，不代表本仓库提供
  可执行客户端或自动更新器；
- 若宿主作为 Windows 服务运行，请按宿主框架的生命周期管理 `NeoLinkAPI` 实例，并在停止时
  `await api.close()`。

## Android

当前代码路径基于 `dart:io`，可用于 Dart/Flutter Android 宿主。本次公开前仅在 Windows 本地执行过
测试与编译验证，**Android 真机尚未由本项目验证**。

宿主应用需要自行处理：

- 在 `AndroidManifest.xml` 声明网络权限：

  ```xml
  <uses-permission android:name="android.permission.INTERNET" />
  ```

- 长连接隧道建议放在**前台服务**中（Android 8.0+ 需要通知渠道与前台服务类型），否则应用切入后台
  后可能因 Doze、省电策略和后台限制被挂起或终止 socket；
- 监听网络切换/网络恢复，并在需要时重新创建或重连 `NeoLinkAPI`；本库不自动处理网络切换；
- Android 的明文流量策略（cleartext traffic）不会作用在原始 TCP/UDP 隧道和库自己的加密帧上，
  但会影响 `NodeFetcher` 的 HTTP NKM 请求，应使用 HTTPS；
- 不要在 `Activity`/`Fragment` 主线程或 UI 回调里阻塞等待；使用 `await api.start()` 的普通异步
  流程即可，不要用同步 sleep 阻塞主线程；
- 配置中的 `proxyIPToNeoServer` 等字段只接受字符串，不需要原生 VPN 权限；本库不创建系统 VPN。

## iOS

当前代码路径基于 `dart:io`，可用于 Dart/Flutter iOS 宿主。本次公开前仅在 Windows 本地验证过，
**iOS 真机尚未由本项目验证**。

宿主应用需要自行处理：

- 若需要在后台维持 socket，启用合适的 `UIBackgroundModes`（如 `audio`、`voip` 等应仅在符合
  App Store 审核要求的真实业务场景下使用）；否则应用进入后台后系统可能挂起 socket；
- 访问局域网地址（例如从 NKM 的局域网节点或本地调试服务）时，按 iOS 要求提供本地网络用途说明
  并请求本地网络权限；纯公网域名转发通常不需要该权限；
- 应用被系统终止时无法保证已建立连接继续存活；应在宿主恢复时重新创建 `NeoLinkAPI`；
- 版本不兼容协商中，非 Windows 平台发送客户端类型 `jar`；本库不提供 iOS 客户端下载或更新能力；
- 与 Android 一样，`start()` 返回的 `Future` 必须被持续错误处理，界面生命周期结束前应
  `await api.close()`。

## Flutter 宿主

- 直接在 Dart isolate 中 `await api.start()` 不会卡死 Flutter UI 线程；但 `start()` 只在隧道停止后
  完成，因此不要把它作为“启动完成”的信号；
- 用 `api.getTunAddr()` 等待地址就绪时，配合超时和 `start()` 的失败监听，避免界面一直 loading；
- 回调里只做轻量工作；涉及 `setState` 或其他 UI 操作时，按 Flutter 的异步/生命周期规则处理，
  并在页面销毁或服务停止时调用 `await api.close()`；
- 若宿主需要把连接隔离到单独 isolate，`NeoLinkAPI` 实例及回调都应留在该 isolate 内，不要跨
  isolate 直接共享；本库本身不依赖 platform channel；
- 宿主应用应自行处理 Android 前台服务/iOS 后台模式、权限、更新提示与设置持久化。

## 更新与生命周期约束

- `updateUrl` 是版本不兼容协商时服务端返回的字符串，库不会下载、校验或执行任何更新；
- 桌面平台发送 `exe`，其他平台发送 `jar`，仅为协议兼容；宿主不应把它解释为客户端软件类型；
- 宿主可调用 `await api.close()` 随时停止运行中的隧道；也可以再次对同一 `NeoLinkAPI` 实例调用
  `start()`，每次启动都会复制原始 `NeoLinkCfg` 并重置地址等待状态；
- 运行期修改原始 `NeoLinkCfg` 不会自动生效；TCP/UDP 切换用 `updateRuntimeProtocolFlags`，
  PPv2 切换用 `api.ppv2Enabled = ...` / `setPPV2Enabled(...)`。

## 验证状态说明

| 目标 | 本地验证 | 说明 |
| --- | --- | --- |
| Windows | ✅ | `dart analyze --fatal-infos`、105 项测试、`dart compile kernel`、Java 互操作 A/B |
| Android | 仅代码路径支持，待真机验证 | 纯 Dart `dart:io`；需宿主配置权限/前台服务 |
| iOS | 仅代码路径支持，待真机验证 | 纯 Dart `dart:io`；需宿主配置后台模式/生命周期 |
| Linux / macOS | 由 GitHub Actions 配置覆盖，待首次 CI 实际运行 | CI 仅在推送/PR 时运行单元测试和 kernel 编译 |
