# Dart API 参考

> 导入入口：`package:neolink_api/neolink_api.dart`
>
> 本文档列出常规宿主集成需要直接使用的稳定核心 API。`lib/neolink_api.dart` 也会导出
> `SecureSocket`、`RawConnection`、`TCPTransformer`、`UDPTransformer`、`ProxyOperator`、
> `NeoLinkProtocolSupport`、`Debugger`、`CheckAliveThread` 和 `AsyncMutex` 等底层组件供测试和
> 高级用法使用，它们不是常规接入入口，不对其签名作稳定承诺。

---

## 目录

- [NeoLinkAPI](#neolinkapi)
- [NeoLinkCfg](#neolinkcfg)
- [NeoNode](#neonode)
- [NodeFetcher](#nodefetcher)
- [状态与枚举](#状态与枚举)
- [回调类型](#回调类型)
- [异常](#异常)

---

## NeoLinkAPI

```dart
class NeoLinkAPI
```

隧道控制入口。管理控制连接、心跳检测、服务端指令监听以及 TCP/UDP 转发连接的生命周期。

### 构造函数

| 签名 | 说明 |
| --- | --- |
| `NeoLinkAPI(NeoLinkCfg cfg)` | 绑定启动配置。`start()` 会调用 `copy()` 创建本次运行的配置副本。 |

### 静态方法

| 签名 | 返回 | 说明 |
| --- | --- | --- |
| `version()` | `String` | 返回对齐的协议/API 版本 `'7.2.4'`（不是 pub 包版本 `0.1.0`）。 |
| `parseTunAddrMessage(String message)` | `String?` | 从服务端普通消息中提取中英文“使用地址/Use the address”格式的公网地址；未匹配时返回 `null`。 |

### 属性与 Getter

| 成员 | 类型 | 说明 |
| --- | --- | --- |
| `isActive` | `bool` | 隧道控制循环是否仍在运行。 |
| `state` | `NeoLinkState` | 当前生命周期状态。 |
| `hookSocket` | `SecureSocket?` | 当前控制链路使用的安全 socket；未建立或已关闭时为 `null`。 |
| `updateUrl` | `String?` | 版本不兼容协商后服务端给出的更新地址；没有可用地址时为 `null`。 |
| `ppv2Enabled` | `bool` | 当前 PPv2 透传开关；运行中读取运行期配置，未运行时读取原始配置。 |
| `ppv2Enabled = bool` | setter | 切换 PPv2 透传，同时更新原始配置和当前运行期配置；只影响之后新建的 TCP 连接。 |

### 生命周期控制

| 签名 | 返回 | 说明 |
| --- | --- | --- |
| `start([int connectToNpsTimeoutMillis = 1000])` | `Future<void>` | 启动隧道并等待到隧道停止。`connectToNpsTimeoutMillis` 必须大于 0，否则以 `ArgumentError` 失败。若实例已处于活动状态，直接返回。 |
| `close()` | `Future<void>` | 请求关闭并等待清理完成：停止心跳、关闭控制 socket 和所有转发连接。可在启动/运行期间从其他异步任务调用。 |
| `getTunAddr()` | `Future<String>` | 等待并返回服务端公布的最新公网访问地址；没有内置超时。 |

`start()` 是异步长运行方法：它的 `Future` 在以下情况完成/失败：

- 调用方运行期调用 `close()`，清理完成；
- 服务端断开、版本不兼容、密钥无效、流量耗尽、端口错误或转发控制链路 I/O 失败；
- 启动握手期间被 `close()` 取消（启动以 `NeoLinkIOException` 失败）。

启动或运行失败会写入 `onError` 回调，同时通过 `start()` 返回的 `Future` 传播。首次成功启动后，
`getTunAddr()` 会在收到匹配的服务端消息时完成，之后的调用返回缓存的地址；重启后等待新一次启动
的地址。

### 运行期控制

| 签名 | 返回 | 说明 |
| --- | --- | --- |
| `updateRuntimeProtocolFlags(bool tcpEnabled, bool udpEnabled)` | `Future<void>` | 运行中通过控制连接发送新的协议 flags（`""`、`T`、`U` 或 `TU`）。只影响当前运行期，不修改传给 `start()` 的原始配置。 |
| `setPPV2Enabled(bool ppv2Enabled)` | `void` | `ppv2Enabled` setter 的 Java 兼容别名。 |

`updateRuntimeProtocolFlags` 的细节：

- 控制链路未激活或已关闭时抛出 `NeoLinkIOException`；
- 请求与当前运行期 flags 相同则忽略；
- 新 flags 发送成功后，3000 毫秒宽限窗口内新旧协议的服务端调度都仍被接受；
- 如果服务端随后返回端口被占用类响应，本地运行期 flags 回滚到切换前；
- 本次运行结束后标志不会写回原始配置，下一轮 `start()` 仍从原始配置复制。

### 回调注册

所有注册方法都返回 `NeoLinkAPI` 自身，支持链式调用。回调字段也可以直接赋值。

| 签名 | 说明 |
| --- | --- |
| `setOnStateChanged(StateChangedHandler handler)` | 生命周期状态变化回调。 |
| `setOnError(ErrorEventHandler handler)` | 运行期/启动错误回调，参数为错误摘要和原始异常（可为 `null`）。 |
| `setOnServerMessage(ServerMessageHandler handler)` | 服务端普通消息回调。 |
| `setUnsupportedVersionDecision(UnsupportedVersionDecision decision)` | 版本不兼容时决定是否请求更新地址；未注册时默认请求（`true`）。 |
| `setDebugSink(TransformerDebugSink sink)` | 实例级诊断接收器；未注册时使用全局 `Debugger`。 |
| `setOnConnect(ConnectionEventHandler handler)` | 单条转发连接建立时触发。 |
| `setOnDisconnect(ConnectionEventHandler handler)` | 单条转发连接关闭时触发。 |
| `setOnTraffic(TrafficEventHandler handler)` | 成功转发业务负载后触发。 |
| `setOnConnectNeoFailure(void Function() callback)` | 连接 NeoLink 服务端数据端口失败时触发。 |
| `setOnConnectLocalFailure(void Function() callback)` | TCP 转发连接本地下游服务失败时触发。 |

`onTraffic` 的 `bytes` 只统计成功转发的业务负载，不包含 UDP 内部序列化头，也不包含从 PPv2
下游剥离的头部。所有回调中抛出的异常会被隔离到诊断输出，不会破坏隧道。

版本不兼容流程：收到不兼容响应后，若决策返回 `true`，库向服务端发送 `true` 和客户端类型
（Windows 上为 `exe`，其他平台为 `jar`），最多等待 15000 毫秒读取更新地址；随后以
`UnSupportHostVersionException` 使 `start()` 失败。返回 `false` 时发送 `false`，`updateUrl`
保持 `null`。库不会下载或执行更新。

---

## NeoLinkCfg

```dart
class NeoLinkCfg
```

对外暴露的可变配置对象。构造函数五个参数没有安全的通用默认值，必须显式提供。

### 常量

| 常量 | 类型 | 值 | 说明 |
| --- | --- | --- | --- |
| `NeoLinkCfg.EN_US` | `String` | `'en'` | 英文协议语言标识。 |
| `NeoLinkCfg.ZH_CH` | `String` | `'zh'` | 中文协议语言标识。 |
| `NeoLinkCfg.DEFAULT_PROXY_IP` | `String` | `''` | 代理默认空值（直连）。 |
| `NeoLinkCfg.DEFAULT_LOCAL_DOMAIN_NAME` | `String` | `'localhost'` | 本地下游默认地址。 |
| `NeoLinkCfg.DEFAULT_HEARTBEAT_PACKET_DELAY` | `int` | `1000` | 默认心跳间隔，毫秒。 |
| `NeoLinkCfg.apiVersion` | `String` | `'7.2.4'` | 对齐的协议/API 版本。 |

### 构造函数

| 签名 | 说明 |
| --- | --- |
| `NeoLinkCfg(String remoteDomainName, int hookPort, int hostConnectPort, String key, int localPort)` | 创建最小配置。字符串必须非空白，端口必须在 1–65535；否则抛 `ArgumentError`。 |

### 属性一览

Dart 使用 getter/setter 而非 Java 的 `getXxx`/`setXxx` 方法。所有属性都可以直接赋值，也支持级联。

| 配置项 | Getter / Setter | 默认值 | 校验与说明 |
| --- | --- | --- | --- |
| 远端域名/IP | `remoteDomainName` | 构造参数 | setter 拒绝空白，自动 `trim()`。 |
| 控制端口 | `hookPort` | 构造参数 | 1–65535。 |
| 数据转发端口 | `hostConnectPort` | 构造参数 | 1–65535。 |
| 本地下游地址 | `localDomainName` | `'localhost'` | setter 拒绝空白，自动 `trim()`。 |
| 本地下游端口 | `localPort` | 构造参数 | 1–65535。 |
| 访问密钥 | `key` | 构造参数 | setter 拒绝空白，自动 `trim()`。 |
| 到本地服务的代理 | `proxyIPToLocalServer` | `''` | setter 接受 `String?`，`null` 归一化为 `''`。 |
| 到 Neo 服务端的代理 | `proxyIPToNeoServer` | `''` | setter 接受 `String?`，`null` 归一化为 `''`。 |
| 心跳间隔（毫秒） | `heartBeatPacketDelay` | `1000` | 必须大于 0。 |
| TCP 转发 | `tcpEnabled` | `true` | 启动前配置；运行中通过 API 切换。 |
| UDP 转发 | `udpEnabled` | `true` | 启动前配置；运行中通过 API 切换。 |
| PPv2 透传 | `ppv2Enabled` | `false` | 仅对之后新建的 TCP 连接生效。 |
| 握手语言 | `language` | `NeoLinkCfg.ZH_CH` | 接受 `en` / `en_us` / `english` 和 `zh` / `zh_ch` / `zh_cn` / `chinese`（大小写不敏感，`-` 可代替 `_`）；归一化为 `en` 或 `zh`。 |
| 客户端版本 | `clientVersion` | `'7.2.4'` | setter 拒绝空白。 |
| 调试输出 | `debugMsg` | `false` | 是否采集诊断消息；输出目的地由 `NeoLinkAPI.setDebugSink` 或全局 `Debugger` 决定。 |
| 协议 flags | `protocolFlags`（只读） | `'TU'` | 按当前 TCP/UDP 开关返回 `''`、`'T'`、`'U'` 或 `'TU'`。 |

### 方法

| 签名 | 返回 | 说明 |
| --- | --- | --- |
| `copy()` | `NeoLinkCfg` | 返回独立副本；之后修改任一副本不会影响另一个。`start()` 启动时内部使用它。 |
| `requireStartReady()` | `void` | 检查 `key` 非空白、`localPort` 在 1–65535；不满足时抛 `StateError`。通常不需要手动调用。 |

普通集成流程中，直接通过构造函数和属性 setter 给出合法的 `key` / `localPort` 即可。

---

## NeoNode

```dart
class NeoNode
```

不可变的 NKM 公共节点元数据。

### 构造函数

| 签名 | 说明 |
| --- | --- |
| `NeoNode(String name, String realId, String address, String? iconSvg, int hookPort, int connectPort)` | `name`、`address` 必须非空白；端口 1–65535；`realId` 和 `iconSvg` 允许为 `null`。空白字符串的 `realId` / `iconSvg` 会归一化为 `null`。 |

### 字段与方法

| 成员 | 类型 / 返回 | 说明 |
| --- | --- | --- |
| `name` | `String` | 节点展示名称，已 `trim()`。 |
| `realId` | `String?` | 稳定节点 ID，可能为 `null`。 |
| `address` | `String` | 服务端域名或 IP。 |
| `iconSvg` | `String?` | 可选 SVG 图标内容。 |
| `hookPort` | `int` | 控制端口。 |
| `connectPort` | `int` | 数据传输端口。 |
| `toCfg(String key, int localPort)` | `NeoLinkCfg` | 用节点地址和端口，加调用方提供的密钥和本地端口生成完整配置。 |
| `==` / `hashCode` | — | 基于全部字段判断相等性。 |
| `toString()` | `String` | 结构化描述；`iconSvg` 内容不会完整打印。 |

---

## NodeFetcher

```dart
class NodeFetcher
```

从 NKM 拉取和解析公开 NeoLink 节点定义的工具类，不可实例化（私有构造函数）。

### 常量

| 常量 | 类型 | 值 | 说明 |
| --- | --- | --- | --- |
| `NodeFetcher.DEFAULT_TIMEOUT_MILLIS` | `int` | `1000` | 默认 HTTP 超时，毫秒。 |
| `NodeFetcher.DEFAULT_HOST_HOOK_PORT` | `int` | `44801` | 节点缺省控制端口。 |
| `NodeFetcher.DEFAULT_HOST_CONNECT_PORT` | `int` | `44802` | 节点缺省传输端口。 |

### 静态方法

| 签名 | 返回 | 说明 |
| --- | --- | --- |
| `getFromNKM(String url, [int timeoutMillis = 1000])` | `Future<Map<String, NeoNode>>` | 通过 HTTP/HTTPS 拉取 NKM JSON 数组并解析。`url` 必须是非空白 `http`/`https` 地址，超时必须大于 0，否则以 `ArgumentError` 失败。 |
| `parseNodeMap(String json)` | `Map<String, NeoNode>` | 离线解析 JSON 数组；返回按输入顺序插入、以 `realId` 为 key 的映射。 |

`getFromNKM` 使用 `HttpClient`。请求超时、非 200 状态、JSON 非法/结构不合法、字段缺失或重复
`realId` 会以 `NeoLinkIOException` 失败；底层连接/读取 I/O 错误也可能直接以 `SocketException`
等 `IOException` 传播。`timeoutMillis` 应用于连接、响应和读取阶段的超时控制。

节点字段和别名：

| 规范字段 | 兼容别名 | 缺省/规则 |
| --- | --- | --- |
| `realId` | `realid` | 必填且不能重复。 |
| `name` | — | 必填。 |
| `address` | — | 必填。 |
| `icon` / `iconSvg` | 两者互为别名，优先读取 `icon` | 可省略。 |
| `HOST_HOOK_PORT` / `hookPort` | 优先读取 `HOST_HOOK_PORT` | 缺省 `44801`；可接受数字或整数字符串，范围 1–65535。 |
| `HOST_CONNECT_PORT` / `connectPort` | 优先读取 `HOST_CONNECT_PORT` | 缺省 `44802`；可接受数字或整数字符串，范围 1–65535。 |

---

## 状态与枚举

### NeoLinkState

```dart
enum NeoLinkState { stopped, starting, running, stopping, failed }
```

| 值 | 含义 |
| --- | --- |
| `stopped` | 无隧道活动，API 持有的资源已释放。 |
| `starting` | 正在建立控制连接/启动握手。 |
| `running` | 启动握手完成，隧道正在监听服务端指令。 |
| `stopping` | 调用方请求关闭，正在释放 socket、心跳和转发工作。 |
| `failed` | 遇到终止性错误；随后清理并进入 `stopped`。 |

正常关闭状态序列为 `starting → running → stopping → stopped`；失败路径会先进入 `failed`，
清理完成后再发出 `stopped`。

### TransportProtocol

```dart
enum TransportProtocol { tcp, udp }
```

### TrafficDirection

```dart
enum TrafficDirection { neoToLocal, localToNeo }
```

`neoToLocal` 表示服务端到本地下游，`localToNeo` 表示本地下游到服务端。

### NeoLinkAddress

```dart
class NeoLinkAddress {
  final String host;
  final int port;
  const NeoLinkAddress(this.host, this.port);
}
```

未解析的 host/port 对，用于替代 Java 的 `InetSocketAddress`。实现了基于 `host`、`port` 的
`==` / `hashCode`，`toString()` 返回 `host:port`。

---

## 回调类型

| Typedef | 签名 | 用途 |
| --- | --- | --- |
| `ErrorEventHandler` | `void Function(String message, Object? cause)` | 错误摘要和原始异常。 |
| `ServerMessageHandler` | `void Function(String message)` | 服务端普通文本消息。 |
| `StateChangedHandler` | `void Function(NeoLinkState state)` | 状态变化。 |
| `UnsupportedVersionDecision` | `bool Function(String serverResponse)` | 是否请求更新地址；返回 `true` 继续协商。 |
| `ConnectionEventHandler` | `void Function(TransportProtocol protocol, NeoLinkAddress source, NeoLinkAddress target)` | 转发连接建立/关闭。 |
| `TrafficEventHandler` | `void Function(TransportProtocol protocol, TrafficDirection direction, int bytes)` | 成功转发的业务负载字节数。 |
| `TransformerDebugSink` | `void Function(String? message, Object? cause)` | 诊断消息和异常。 |

`ConnectionEventHandler` 的 `source` 是远端来源地址，`target` 是本地下游地址
`localDomainName:localPort`。服务端未提供可解析来源时，源地址使用 `unknown:0`。

---

## 异常

Dart 的 `IOException` 不能像 Java 那样被任意类继承，因此基础异常实现 `IOException` 接口，
其余网络异常按需实现 `IOException` 或继承基础类。

### 层级

```text
NeoLinkIOException implements IOException
├── NeoLinkTimeoutException
└── NeoLinkEOFException

UnsupportedVersionException implements Exception
└── UnSupportHostVersionException

NoSuchKeyException implements Exception
├── OutDatedKeyException
└── UnRecognizedKeyException

NoMoreNetworkFlowException implements Exception

NoMorePortException implements IOException
PortOccupiedException implements IOException
```

### 异常列表

| 异常 | 父类/实现 | 字段与说明 |
| --- | --- | --- |
| `NeoLinkIOException` | `implements IOException` | `final String message`、`final Object? cause`；构造 `NeoLinkIOException(message, [cause])`。一般 I/O、握手、连接或关闭错误。 |
| `NeoLinkTimeoutException` | `extends NeoLinkIOException` | 额外 `final int partialBytes`；构造 `NeoLinkTimeoutException(message, [partialBytes = 0, cause])`。读取/写入超时。 |
| `NeoLinkEOFException` | `extends NeoLinkIOException` | 额外 `final int partialBytes`；构造 `NeoLinkEOFException(message, [partialBytes = 0])`。对端在预期字节到达前关闭。 |
| `UnsupportedVersionException` | `implements Exception` | `final String serverResponse`；`message` 为版本不兼容说明。 |
| `UnSupportHostVersionException` | `extends UnsupportedVersionException` | 服务端版本不兼容的 API 侧别名；启动握手最终以它失败。 |
| `NoSuchKeyException` | `implements Exception` | `final String serverResponse`；`message` 为密钥被拒绝说明。 |
| `OutDatedKeyException` | `extends NoSuchKeyException` | 密钥过期。 |
| `UnRecognizedKeyException` | `extends NoSuchKeyException` | 密钥无法识别。 |
| `NoMoreNetworkFlowException` | `implements Exception` | `final String serverResponse`；可选构造参数，默认 `'NeoProxyServer reported that no network flow remains.'`；流量耗尽或服务端返回 `exitNoFlow`。 |
| `NoMorePortException` | `implements IOException` | `final String serverResponse`；服务端无法分配请求的端口。 |
| `PortOccupiedException` | `implements IOException` | `final String serverResponse`；节点远程端口配额被占用。 |

对应 Dart 的 `IllegalArgumentException` / `IllegalStateException`：

- 参数非法：`ArgumentError`（构造参数、setter、超时、NKM URL、代理格式）；
- 状态不允许：`StateError`（例如用没有 `key`/`localPort` 的配置启动）。

异常的具体行为以 `lib/src/exceptions.dart` 和测试为准。
