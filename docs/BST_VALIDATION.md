# 蓝石驱动验证记录

双端回归验证（2026-12-12）覆盖蓝石实时数据解析、BLE 扫描注册、连接生命周期和设置入口。原始设备捕获回放测试验证 878 条实时帧，其中 53 条跨 ATT 通知边界；解析器重组分片后通过帧校验并解码已确认字段。

| 检查 | 结果 |
|---|---|
| `BSTControllerDriverTest`（Android） | 17 项通过 |
| `AccessoryScanTest`（Android） | 12 项通过 |
| `BSTControllerTests`（Swift / XCTest） | 6 项通过 |
| `NinebotDashPreview --self-test` | 通过（含 BST 黄金样本自检） |
| iOS Xcode 真机目标编译（`generic/platform=iOS`） | 通过 |
| Android Release/Debug Kotlin 编译 | 通过 |

测试覆盖握手、只读轮询、分片与合帧、校验失败、无效数值过滤、状态重置、重连及设备匹配。负电流检查使用合成样本，不能据此确认实车能量回收方向。iOS 实机、其他 BST 型号或密码模式仍需在实车环境分别验证。
