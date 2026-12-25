# NeoLinkAPI_Dart（`neolink_api`）

`neolink_api` 是 **NeoLinkAPI 7.2.4 的纯 Dart API 库**，供 Dart/Flutter 宿主应用调用，
在应用内建立 NeoLink 隧道，把本地端口通过 NeoLink 节点转发到远端，不依赖 Java 运行时。

本仓库只提供 API 库（`lib/`）、测试、示例和文档，**不是独立客户端软件**：不包含客户端 UI、
托盘、自动更新器、安装包或可直接运行的桌面/移动应用。宿主应用需要自行处理权限、生命周期、
前台服务/后台模式、网络切换和更新提示。

- 包版本：`0.1.0`
- 对齐协议/API 版本：代码与行为对齐 Java `neolinkapi-desktop-7.2.4`，`NeoLinkAPI.version()` 返回 `7.2.4`
- SDK 约束：Dart `^3.5.0`（CI 使用 `stable`，本地验证 3.11.1）
- 运行时依赖：`cryptography`（X25519）、`crypto`（SHA-256），均为纯 Dart 实现
- 许可证：MIT（原始 NeoLinkAPI © 2025 Ceroxe；Dart 移植修改 © 2026 X-starRelight）

> **非官方说明**：本项目是 [CeroxeAnivie/NeoLinkAPI](https://github.com/CeroxeAnivie/NeoLinkAPI)
> （MIT）的第三方 Dart 移植/独立实现，不是 Ceroxe 或 NeoLink 官方项目。本包当前不发布到
> pub.dev（`publish_to: none`），以 Git 仓库或本地路径方式引用。

## 文档

`docs/` 仿照 `NeoLinkAPI/docs` 组织：

- [开发文档首页](docs/Home.md)
- [Dart 开发指南](docs/Dart.md)
- [Dart API 参考](docs/Dart-API-Reference.md)
- [宿主应用接入指南（Windows / Android / iOS / Flutter）](docs/Platforms.md)

## 目录结构

```text
lib/neolink_api.dart              公开导出入口
lib/src/                          API 与隧道实现（配置、状态、转发、加解密、NKM 解析等）
test/                             105 项单元/集成测试
example/neolink_api_example.dart  API 调用示例与 CI kernel 编译冒烟目标
tool/                             可选的 Java 互操作验证脚本
docs/                             开发指南、API 参考、宿主接入指南
.github/workflows/ci.yml          三系统测试与编译冒烟
```

## 安装与引用

本包当前不发布到 pub.dev，在宿主工程的 `pubspec.yaml` 中使用 Git 依赖：

```yaml
dependencies:
  neolink_api:
    git:
      url: https://github.com/X-starRelight/NeoLinkAPI_Dart.git
```

如果宿主工程与 `NLAPI_Dart` 位于同一父目录，也可以用本地路径依赖：

```yaml
dependencies:
  neolink_api:
    path: ../NLAPI_Dart
```

## 快速使用

`NeoLinkAPI.start()` 返回的 `Future` **要等到隧道停止才会完成**，不能当作“启动完成信号”。
启动后若还要读取服务端分配的公网地址，应在后台启动 `start()`，再并发等待 `getTunAddr()`：

```dart
import 'dart:async';
import 'dart:io';

import 'package:neolink_api/neolink_api.dart';

Future<void> main() async {
  final cfg = NeoLinkCfg(
    'nps.example.com', // remoteDomainName：节点/服务端地址
    44801,             // hookPort：控制端口
    44802,             // hostConnectPort：数据转发端口
    'your-access-key', // key：访问密钥
    25565,             // localPort：本地要暴露给隧道的下游服务端口
  )
    ..tcpEnabled = true
    ..udpEnabled = false
    ..ppv2Enabled = false
    ..heartBeatPacketDelay = 1000
    ..debugMsg = false;

  final api = NeoLinkAPI(cfg)
    ..setOnStateChanged((state) => stdout.writeln('state=$state'))
    ..setOnError((message, cause) => stderr.writeln('error=$message cause=$cause'))
    ..setOnServerMessage((message) => stdout.writeln('server=$message'));

  final startFuture = api.start();
  // start() 的 Future 必须持续处理错误，否则启动/运行失败会成为未处理异步异常。
  unawaited(startFuture.catchError((Object error, StackTrace stack) {
    stderr.writeln('tunnel stopped with error: $error');
  }));

  try {
    final tunAddr = await Future.any<String>(<Future<String>>[
      api.getTunAddr(),
      startFuture.then<String>((_) {
        throw StateError('隧道在公布地址前已停止。');
      }),
    ]).timeout(const Duration(seconds: 30));
    stdout.writeln('tunAddr = $tunAddr');
  } finally {
    await api.close(); // 可从其他异步任务提前关闭
    try {
      await startFuture;
    } catch (_) {
      // 已由上面的错误处理报告
    }
  }
}
```

说明：

- `NeoLinkCfg` 的五个构造参数没有通用默认值，必须显式传入；其余配置默认
  `localDomainName = "localhost"`、TCP/UDP 均启用、PPv2 关闭、心跳 1000 毫秒、代理直连。
- `start()` 启动时会复制配置，启动后修改原始 `cfg` 不会影响当前运行；运行中切换 TCP/UDP 用
  `await api.updateRuntimeProtocolFlags(tcpEnabled, udpEnabled)`，切换 PPv2 用
  `api.ppv2Enabled = true` 或 `api.setPPV2Enabled(true)`。
- `getTunAddr()` 没有内置超时；它只等待服务端普通消息公布地址。示例用 30 秒超时并在关闭时
  退出；实际宿主应由自己的业务生命周期决定何时 `close()`。
- 更多回调、日志、代理和版本协商说明见 [Dart 开发指南](docs/Dart.md) 与
  [Dart API 参考](docs/Dart-API-Reference.md)。

## 从 NKM 节点启动

```dart
import 'package:neolink_api/neolink_api.dart';

final Map<String, NeoNode> nodes =
    await NodeFetcher.getFromNKM('https://example.com/nkm.json');
if (nodes.isEmpty) {
  throw StateError('NKM 没有返回节点。');
}

final NeoNode node = nodes.values.first;
final NeoLinkCfg cfg = node.toCfg('your-access-key', 25565);
final api = NeoLinkAPI(cfg);
```

`NodeFetcher.getFromNKM(url)` 默认 1000 毫秒超时，也可传第二个参数自定义超时；
`NodeFetcher.parseNodeMap(json)` 离线解析节点数组。节点字段、别名、默认端口和异常说明见
[Dart API 参考](docs/Dart-API-Reference.md#nodefetcher)。

## 平台与验证状态

| 目标 | 状态 | 说明 |
| --- | --- | --- |
| Windows | 本地已验证 | 105 项测试、Java 互操作 A/B、`dart analyze --fatal-infos`、`dart compile kernel` |
| Android | 仅代码路径支持，待真机验证 | 纯 Dart `dart:io`，无 FFI/JNI；宿主需声明 `INTERNET`，常驻隧道建议前台服务；明文流量策略不影响原始 TCP/UDP 隧道 |
| iOS | 仅代码路径支持，待真机验证 | 纯 Dart `dart:io`；宿主需自行配置后台模式和生命周期，后台挂起可能中断 socket |
| Linux / macOS | 已配置 CI，待首次运行 | `.github/workflows/ci.yml` 包含 `ubuntu-latest` / `macos-latest` 测试与 kernel 编译 |

- `example/neolink_api_example.dart` 只是宿主调用公开 API 的示例与编译冒烟目标，不是独立软件入口；
  不包含真实节点凭据，替换占位参数后才能实际运行。
- 版本不兼容协商中，Windows 发送客户端类型 `exe`，其他平台发送 `jar`；`updateUrl` 只是服务端
  返回的字符串，本库不下载、不执行更新，也不提供自动更新器。

完整平台接入事项见 [宿主应用接入指南](docs/Platforms.md)。

## 已实现范围（与 Java `NeoLinkAPIBase` 行为对齐）

- 配置校验、`copy()`、语言别名归一化、`protocolFlags`（`""` / `T` / `U` / `TU`）
- 生命周期状态：`stopped → starting → running → stopping → stopped`，失败先 `failed` 再清理为
  `stopped`；每次 `start()` 使用独立运行代，旧代回调/心跳/清理不会污染新代
- 握手 `{language};{clientVersion};{key};{flags}`，成功文案中英文兼容
- 服务端指令：`sendSocketTCP`、`sendSocketUDP`、`exit`、`exitNoFlow`、`checkAlive`
- 数据通道：`TCP;{id}` / `UDP;{id}`，通过 X25519 + AES-256-GCM 的 `SecureSocket`
- 本地 TCP/UDP 双向转发、逐地址解析与连接重试、流量统计
- PPv2：TCP NEO→LOCAL 剥离并透传，LOCAL→NEO 不处理
- 心跳：按 `heartBeatPacketDelay` 检查，空闲超过 2000 毫秒才发 `PING`，连续失败上报并关闭
- 运行期协议切换：发送新 flags、3000 毫秒旧协议宽限窗口、端口占用响应回滚
- 代理：`socks->host:port[@user;password]`、`http->host:port[@user;password]`、
  `direct->host:port`（空字符串为直连）；支持 SOCKS5 无认证/用户名密码和 HTTP CONNECT Basic
- 版本不兼容协商：发送 `true` / `false`，必要时读取更新地址，最终抛
  `UnSupportHostVersionException`
- 异常映射：`NeoLinkIOException` 及其超时/EOF 子类、`PortOccupiedException`、
  `NoMorePortException`、`NoSuchKeyException` 子类、`NoMoreNetworkFlowException` 等
- 回调异常隔离到诊断输出，不影响隧道

有意不同/未包含：

- 不提供 Java 的 `ExecutorService` 注入，使用 Dart `Future`/微任务调度；
- `start()` 是异步长运行 `Future`，不是同步阻塞线程；
- 不含 Java 的桌面 UI、托盘、自动更新下载器；不含服务端/NPS 实现；
- 不自动处理 Android/iOS 后台保活、系统网络切换和权限申请，由宿主应用负责。

## 测试与编译验证

```powershell
cd NLAPI_Dart
dart pub get
dart analyze --fatal-infos
dart test -r expanded
dart compile kernel example\neolink_api_example.dart -o build\neolink_api_example.dill
```

当前本地结果：`dart analyze --fatal-infos` 无问题；105 项测试全部通过；kernel 编译冒烟通过。
测试覆盖配置、节点拉取/解析、协议文本、安全 socket、TCP/UDP 转发、代理、心跳、生命周期、
运行期协议切换、端到端 TCP/UDP 和异常映射等。

### GitHub Actions

`.github/workflows/ci.yml` 在 `push`、`pull_request` 和 `workflow_dispatch` 时运行：

- 系统矩阵：Ubuntu、Windows、macOS；
- Dart：`stable`；
- 步骤：`dart pub get` → `dart analyze --fatal-infos` → `dart test -r expanded` →
  `dart compile kernel` 编译 API 示例为 `build/neolink_api_example.dill`；
- 顶层权限 `contents: read`。

CI 只做测试与编译验证：不发布包、不创建 Release、不构建或分发客户端软件、不上传构建产物。
当前尚未实际触发 GitHub Actions，首次推送后需确认三系统运行结果。

> 依赖说明：`pubspec.yaml` 声明 `sdk: ^3.5.0`，但 `lints: ^6.1.0` 自身要求 Dart `^3.8.0`，
> 所以 CI 使用 `stable`，未在 Dart 3.5 上运行。如需验证最低 SDK 版本，应调整 lints 约束或
> SDK 约束。

## Java 互操作验证（可选）

需要本机有 Java、自行准备的 3 个 Maven jar 和本地辅助类（`FakeNps` / `JavaClient`，
不随仓库分发）。将 jar 与辅助类放在同一目录；默认目录是 `<系统临时目录>/nlinterop`，也可用
环境变量 `NEOLINK_INTEROP_DIR` 或脚本第一个命令行参数指定：

- `ceroxe-core-shared-2.0.2.jar`
- `neolinkapi-desktop-7.2.4.jar`
- `neolinkapi-shared-7.2.4.jar`

### A：Java fake NPS ↔ Dart API 验证脚本

`tool/interop_a.dart` 拉起 `FakeNps`、解析端口，通过本库建立隧道并校验双向 echo。

```powershell
$env:NEOLINK_INTEROP_DIR = Join-Path $env:TEMP 'nlinterop'
cd NLAPI_Dart
dart run tool\interop_a.dart
```

成功标志：`INTEROP_A_RESULT=OK`。

### B：Dart mock NPS ↔ Java 验证脚本

```powershell
# 1. 启动 Dart mock NPS（基于本库的 SecureServerSocket，打印三个端口）
cd NLAPI_Dart
dart run tool\interop_b.dart
# 输出：PORTS <hook> <transfer> <local>

# 2. 用这三个端口运行 Java 验证脚本
$nl = if ($env:NEOLINK_INTEROP_DIR) { $env:NEOLINK_INTEROP_DIR } else { Join-Path $env:TEMP 'nlinterop' }
java -cp "$nl\ceroxe-core-shared-2.0.2.jar;$nl\neolinkapi-desktop-7.2.4.jar;$nl\neolinkapi-shared-7.2.4.jar;$nl" JavaClient <hook> <transfer> <local>
```

成功标志：

- Java：`JAVA_TRAFFIC_OK true connect=true`、`JAVA_CLOSED state=STOPPED active=false`
- Dart：`INTEROP_B_SERVER_RESULT=OK`

本地已验证 A/B 两条链路（握手 `zh;7.2.4;key;T`、`TCP;interop-tcp` / `TCP;interop-java`、
双向 24 字节 echo、连接/流量/断开回调全链路）。

## 许可证

本项目采用 [MIT License](LICENSE)：

- NeoLinkAPI（原始 Java 项目，https://github.com/CeroxeAnivie/NeoLinkAPI）：Copyright (c) 2025 Ceroxe；
- NeoLinkAPI_Dart（Dart 移植与修改）：Copyright (c) 2026 X-starRelight。

MIT 许可证允许使用、复制、修改、合并、发布、分发、再许可和/或销售软件副本，但必须在所有副本
或重要部分中保留上述版权声明和许可声明。
