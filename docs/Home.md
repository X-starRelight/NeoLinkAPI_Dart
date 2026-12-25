# NeoLinkAPI_Dart 开发指南

`neolink_api` 是 **NeoLinkAPI 7.2.4 的纯 Dart API 库**。它在宿主应用内建立 NeoLink 隧道，
把本地端口通过 NeoLink 节点转发到远端，不依赖 Java 运行时。

> 本仓库只发布/提供 API 库与测试、示例，**不是独立客户端软件**。客户端 UI、托盘、
> 自动更新器、安装包和可执行程序均不在本仓库范围内，由宿主应用自行实现。

## 入口

- [Dart 开发指南](Dart)
- [Dart API 参考](Dart-API-Reference)
- [宿主应用接入指南（Windows / Android / iOS / Flutter）](Platforms)

## 目录边界

| 路径 | 内容 |
| --- | --- |
| `lib/neolink_api.dart` | 库的公开导出入口 |
| `lib/src/` | 公开 API 与内部实现（隧道、转发、加解密、NKM 解析等） |
| `test/` | 105 项单元/集成测试，不依赖真实 NeoLink 节点 |
| `example/neolink_api_example.dart` | 宿主应用调用公开 API 的最小示例与 CI 编译冒烟目标 |
| `tool/` | 可选的 Java 互操作验证脚本 |
| `.github/workflows/ci.yml` | 三系统测试与内核编译冒烟（不发布、不产出可执行程序） |

## 包信息

| 项目 | 值 |
| --- | --- |
| 包名 | `neolink_api` |
| 包版本 | `0.1.0` |
| 对齐协议版本 | `7.2.4`（`NeoLinkAPI.version()` 返回该值） |
| SDK 约束 | Dart `^3.5.0`（CI 使用 `stable`，本地验证 3.11.1） |
| 运行时依赖 | `cryptography`、`crypto` |
| 许可证 | MIT（原始 NeoLinkAPI © 2025 Ceroxe；Dart 移植修改 © 2026 X-starRelight） |

## 构建与验证

在 `NLAPI_Dart` 目录执行：

```powershell
dart pub get
dart analyze --fatal-infos
dart test -r expanded
dart compile kernel example\neolink_api_example.dart -o build\neolink_api_example.dill
```

`dart compile kernel` 仅验证宿主调用 API 的示例可以编译，不生成可执行客户端。

## 非官方说明

本项目是 [CeroxeAnivie/NeoLinkAPI](https://github.com/CeroxeAnivie/NeoLinkAPI)（MIT）的第三方
Dart 移植/独立实现，不是 Ceroxe 或 NeoLink 官方项目。本包当前不发布到 pub.dev
（`publish_to: none`）。
