# Dart 开发指南

`neolink_api` 是 NeoLinkAPI 7.2.4 的纯 Dart API 库，适合嵌入 Dart/Flutter 宿主应用。
接入前先明确一条硬约束：`NeoLinkAPI.start()` 返回的 `Future` **要等到隧道停止才会完成**，
它不是“启动后立即返回”的方法。

本仓库只维护 API 库、测试和示例，不提供独立客户端软件、UI、托盘或自动更新器。

## 安装与引用

本包当前不发布到 pub.dev（`publish_to: none`），在宿主工程的 `pubspec.yaml` 中使用 Git 依赖：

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

运行时依赖只有 `cryptography`（X25519）和 `crypto`（SHA-256），两者会由 pub 自动解析。

## 最小调用

`NeoLinkCfg` 的构造函数包含五个没有通用默认值的必填参数：

| 参数 | 示例 | 从哪里来 | 用途 |
| --- | --- | --- | --- |
| `remoteDomainName` | `"nps.example.com"` | NeoProxy/NeoLink 服务端地址，或 NKM 节点的 `address` | API 连接该主机的控制端口和转发端口 |
| `hookPort` | `44801` | 服务端控制端口，或 NKM 节点的 `HOST_HOOK_PORT` / `hookPort` | 启动时建立控制连接、握手、接收服务端指令 |
| `hostConnectPort` | `44802` | 服务端数据转发端口，或 NKM 节点的 `HOST_CONNECT_PORT` / `connectPort` | 每次 TCP/UDP 转发会连接该端口创建数据通道 |
| `key` | `"your-access-key"` | 在服务端创建隧道/端口时获得的访问密钥 | 握手鉴权和流量配额 |
| `localPort` | `25565` | 本地要暴露给隧道的下游服务端口 | 收到公网连接后转发到 `localDomainName:localPort` |

如果节点不是从 NKM 获取的，前三个值从自己的 NeoProxy/NeoLink 服务端配置中读取；使用 NKM 时，
节点对象提供地址和端口，访问密钥与本地端口仍需调用方提供。

构造时有默认值的配置项，最小调用不需要重复写：

| 配置 | 默认值 | 说明 |
| --- | --- | --- |
| `localDomainName` | `"localhost"` | 本地下游服务地址 |
| `tcpEnabled` | `true` | 允许 TCP 转发 |
| `udpEnabled` | `true` | 允许 UDP 转发 |
| `ppv2Enabled` | `false` | 是否向本地 TCP 下游服务透传 Proxy Protocol v2 头 |
| `heartBeatPacketDelay` | `1000` | 心跳检测间隔，毫秒 |
| `proxyIPToNeoServer` / `proxyIPToLocalServer` | `""` | 默认直连 |
| `language` | `NeoLinkCfg.ZH_CH` | 握手协议提示语言 |
| `clientVersion` | `"7.2.4"` | 握手声明的协议版本 |
| `debugMsg` | `false` | 是否启用诊断输出 |

### 只等待隧道结束

```dart
import 'package:neolink_api/neolink_api.dart';

final api = NeoLinkAPI(
  NeoLinkCfg('nps.example.com', 44801, 44802, 'your-access-key', 25565),
);

try {
  await api.start(); // 直到服务端断开、运行期失败或别处调用 close()
} finally {
  await api.close();
}
```

### 启动后读取隧道地址

`getTunAddr()` 同样会等待，直到服务端普通消息中首次出现公网访问地址：

```dart
import 'dart:async';
import 'dart:io';

import 'package:neolink_api/neolink_api.dart';

Future<void> main() async {
  final api = NeoLinkAPI(
    NeoLinkCfg('nps.example.com', 44801, 44802, 'your-access-key', 25565),
  ).setOnStateChanged((state) => stdout.writeln('state=$state'));

  final startFuture = api.start(); // 不要立即 await：它要等隧道结束才完成
  unawaited(startFuture.catchError((Object error, StackTrace stack) {
    stderr.writeln('tunnel error: $error');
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
    await api.close(); // 可以从其他异步任务提前关闭
    try {
      await startFuture;
    } catch (_) {
      // 已在上面报告
    }
  }
}
```

`getTunAddr()` 没有内置超时；需要超时控制时由调用方使用 `Future.timeout`。`start()` 返回的
`Future` 会以启动/握手或运行期异常完成，应同时处理它的 `onError`/`catchError`，否则会出现
未处理的异步错误。

## 需要时才覆盖默认值

`NeoLinkCfg` 是可变对象，使用级联设置：

```dart
final cfg = NeoLinkCfg('nps.example.com', 44801, 44802, 'your-access-key', 25565)
  ..localDomainName = '127.0.0.1'
  ..tcpEnabled = true
  ..udpEnabled = false
  ..ppv2Enabled = false
  ..heartBeatPacketDelay = 1000
  ..debugMsg = false;
```

常用配置项：

| 配置项（Dart） | 默认值 | 什么时候改 | 注意 |
| --- | --- | --- | --- |
| `localDomainName` | `localhost` | 本地服务只监听 `127.0.0.1`、`::1` 或固定内网地址 | 这是本地服务地址，不是 NeoLink 服务端地址 |
| `tcpEnabled` | `true` | 确定不需要 TCP 转发时设为 `false` | 启动前设置；运行中切换见下文 |
| `udpEnabled` | `true` | 确定不需要 UDP 转发时设为 `false` | 启动前设置；运行中切换见下文 |
| `proxyIPToNeoServer` | `""` | 连接 NeoLink 服务端必须走代理时 | `socks->host:port[@user;password]` 或 `http->host:port[@user;password]` |
| `proxyIPToLocalServer` | `""` | 连接本地下游服务必须走代理时 | 普通本机服务保持为空 |
| `heartBeatPacketDelay` | `1000` ms | 调整心跳检测间隔 | 必须大于 0 |
| `ppv2Enabled` | `false` | 本地下游是能解析 Proxy Protocol v2 的服务（如 Nginx/HAProxy） | Minecraft、SSH、普通 HTTP 应保持关闭 |
| `language` | `zh` | 需要英文握手提示时 | 支持 `NeoLinkCfg.ZH_CH`、`NeoLinkCfg.EN_US` 及常见别名 |
| `clientVersion` | `7.2.4` | 测试兼容性时 | 普通集成不要修改 |
| `debugMsg` | `false` | 排查连接、握手、转发问题 | 诊断输出可接到 `setDebugSink` |

`start()` 执行时会复制一份配置作为本次运行的配置；原 `NeoLinkCfg` 在启动后再次修改不会影响
正在运行的隧道。需要修改运行时行为时，使用 `NeoLinkAPI` 的方法（见下文）。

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

`NodeFetcher.getFromNKM(url)` 默认超时 1000 毫秒，可传第二个参数自定义：

```dart
final nodes = await NodeFetcher.getFromNKM('https://example.com/nkm.json', 1500);
```

NKM 节点 JSON 字段：

| 字段 | 含义 |
| --- | --- |
| `realId`（别名 `realid`） | 节点稳定 ID，返回的 `Map` 以它作为 key |
| `name` | 节点展示名称，用于 UI/日志选择 |
| `address` | 服务端地址，变成 `NeoLinkCfg.remoteDomainName` |
| `HOST_HOOK_PORT` / `hookPort` | 控制端口，缺省为 `44801` |
| `HOST_CONNECT_PORT` / `connectPort` | 数据转发端口，缺省为 `44802` |
| `icon` / `iconSvg` | 可选 SVG 图标，隧道启动不依赖它 |

`NodeFetcher.parseNodeMap(json)` 可离线把 JSON 字符串解析为 `Map<String, NeoNode>`，并保持
节点顺序。`toCfg(key, localPort)` 会使用节点地址和端口加上调用方提供的密钥与本地端口。

## 常用回调

所有注册方法都返回 `NeoLinkAPI` 自身，支持链式调用；也可以直接赋值同名公开字段
（如 `api.onError = ...`）。

```dart
final api = NeoLinkAPI(cfg)
  ..setOnStateChanged((state) => print('state=$state'))
  ..setOnError((message, cause) {
    print('error=$message');
    if (cause != null) print('cause=$cause');
  })
  ..setOnServerMessage((message) => print('server=$message'))
  ..setOnConnect((protocol, source, target) =>
      print('connect $protocol $source -> $target'))
  ..setOnDisconnect((protocol, source, target) =>
      print('disconnect $protocol $source -> $target'))
  ..setOnTraffic((protocol, direction, bytes) =>
      print('traffic $protocol $direction +$bytes'));
```

| 回调 | 参数 | 触发时机 |
| --- | --- | --- |
| `setOnStateChanged` | `NeoLinkState state` | 生命周期状态变化时 |
| `setOnError` | `String message, Object? cause` | 启动、握手、运行期或转发连接失败时 |
| `setOnServerMessage` | `String message` | 收到服务端普通文本消息时（包括可能携带公网地址的消息） |
| `setOnConnect` | `TransportProtocol, NeoLinkAddress source, NeoLinkAddress target` | 单条 TCP/UDP 转发连接建立时 |
| `setOnDisconnect` | 同上 | 单条 TCP/UDP 转发连接结束时 |
| `setOnTraffic` | `TransportProtocol, TrafficDirection, int bytes` | 业务负载成功转发后；`bytes` 只统计业务负载 |
| `setOnConnectNeoFailure` | 无参数 | 数据通道连接 NeoLink 服务端失败时 |
| `setOnConnectLocalFailure` | 无参数 | TCP 转发连接本地下游服务失败时 |
| `setUnsupportedVersionDecision` | `bool Function(String serverResponse)` | 服务端提示版本不兼容时决定是否请求更新地址；未设置时默认请求 |
| `setDebugSink` | `void Function(String? message, Object? cause)` | 启用 `debugMsg` 后接收诊断细节；未设置时走全局 `Debugger` |

回调内抛出的异常会被隔离并写入诊断输出，不会直接破坏隧道；但回调本身应尽量快速返回。
回调可能在异步事件循环的微任务/后续事件中执行，宿主 UI 更新前应自行切回 UI 线程/框架调度。

## 运行期控制

### 查询状态与地址

| 成员 | 说明 |
| --- | --- |
| `api.state` | 当前 `NeoLinkState` |
| `api.isActive` | 隧道控制循环是否仍处于运行中 |
| `api.hookSocket` | 当前控制链路的 `SecureSocket?`，未连接时为 `null` |
| `api.getTunAddr()` | 等待并返回服务端公布的最新公网访问地址 |
| `api.updateUrl` | 版本不兼容协商后拿到的更新地址，没有则为 `null` |
| `api.ppv2Enabled` | 当前 PPv2 透传开关；运行中读取运行期配置 |

### 运行期切换 TCP/UDP

启动前直接设置 `cfg.tcpEnabled` / `cfg.udpEnabled`。运行中调用：

```dart
await api.updateRuntimeProtocolFlags(false, true); // 关闭 TCP，保留 UDP
```

该方法只影响当前这次运行：

- 只有控制链路已激活时才能调用，否则抛 `NeoLinkIOException`；
- 如果请求的 flags 与当前运行期相同，直接忽略；
- 否则通过控制连接发送新 flags（`""`、`T`、`U` 或 `TU`）；
- 切换后 3000 毫秒宽限窗口内，新旧协议的服务端调度都仍被接受；
- 如果服务端返回端口被占用类文本，本地运行期 flags 会回滚到切换前。

### 运行期切换 PPv2

```dart
api.ppv2Enabled = true;
// 或 Java 兼容写法：
api.setPPV2Enabled(true);
```

PPv2 只影响之后新建的 TCP 连接，已经建立的连接保持创建时的行为。它不会通知服务端，
也不会修改 UDP 行为。

## 代理配置

`proxyIPToNeoServer` 和 `proxyIPToLocalServer` 支持以下字符串格式：

```text
socks->host:port
socks->host:port@user;password
http->host:port
http->host:port@user;password
direct->host:port
```

- `socks`：SOCKS5，支持无认证和用户名/密码认证；
- `http`：HTTP `CONNECT`，支持 Basic 认证；407 视为认证/连接失败；
- 空字符串等同于直连；`direct->host:port` 也会校验地址格式但不会建立代理连接；
- 格式错误会让 `start()` 返回的 `Future` 以 `ArgumentError` 失败。

代理会分别用于连接 NeoLink 服务端的 hook/transfer 端口和连接本地下游服务，按实际需要设置。

## 版本不兼容与更新地址

如果握手收到“不受支持的版本”响应，库会：

1. 调用 `unsupportedVersionDecision(serverResponse)`；未设置该回调时默认请求更新地址；
2. 向服务端发送 `true` 或 `false`；
3. 选择 `true` 时发送客户端类型（Windows 上为 `exe`，其他平台为 `jar`），并最多等待
   15000 毫秒读取更新地址；空响应或 `false` 会被归一化为 `null`；
4. 最终以 `UnSupportHostVersionException` 结束启动。

`updateUrl` 只是服务端下发的地址字符串；**本库不下载或执行更新**，是否提示用户或下载更新由宿主
应用自行决定。非 Windows 平台发送 `jar` 是为了保持协议兼容，不代表本库是 Java 客户端或桌面程序。

## 常见错误

- 不要把 `await api.start()` 当成启动完成信号：它完成时隧道已经停止。
- `await api.getTunAddr()` 可能一直等待；请配合超时或并发等待 `start()` 的失败信号。
- `start()` 返回的 `Future` 必须挂错误处理；仅在 `onError` 回调里打印并不会替代对 `Future` 错误
  的处理。
- 运行中切换协议用 `updateRuntimeProtocolFlags(...)`，不要直接改原始 `cfg` 并期待生效。
- 运行中切换 PPv2 用 `api.ppv2Enabled = ...` / `setPPV2Enabled(...)`。
- 配置项缺失或越界会在构造/`start()` 时以 `ArgumentError` 或 `StateError` 报告；网络和协议失败
  通常以 `NeoLinkIOException` 或具体子类报告。
- 不要在回调里执行长时间同步阻塞；需要重活时投递到宿主自己的任务队列/Executor。

## 测试与编译验证

在 `NLAPI_Dart` 目录执行：

```powershell
dart pub get
dart analyze --fatal-infos
dart test -r expanded
dart compile kernel example\neolink_api_example.dart -o build\neolink_api_example.dill
```

测试不依赖真实 NeoLink 节点；`example/neolink_api_example.dart` 只是宿主调用 API 的示例与
CI 编译冒烟目标，不是可独立分发的客户端软件。GitHub Actions 使用 Ubuntu、Windows、macOS
三个系统与 Dart `stable` 运行同样的检查，不发布包、不发布 Release、不上传构建产物。

### Java 互操作验证（可选）

本仓库的 `tool/` 可在本机有 Java 和下列 3 个 Maven jar 时验证与 Java 实现的互操作；jar 与
辅助类 `FakeNps` / `JavaClient` 不随仓库分发：

- `ceroxe-core-shared-2.0.2.jar`
- `neolinkapi-desktop-7.2.4.jar`
- `neolinkapi-shared-7.2.4.jar`

默认目录为 `<系统临时目录>/nlinterop`，可用环境变量 `NEOLINK_INTEROP_DIR` 或脚本第一个
命令行参数覆盖。运行方式见仓库根目录 `README.md` 的“Java 互操作验证”章节。

## 平台接入

Windows、Android、iOS 与 Flutter 的宿主应用职责、权限和后台限制详见
[宿主应用接入指南](Platforms)。
