## NinebotDash v1.7.3 (Build 36) 更新说明

### 特别感谢 · 主题市场上新与社区贡献

打开双端 App 内 **「主题库 → 主题市场」** 即可免发版一键热加载安装以下全部新增社区主题（内置国内镜像加速与启动自动更新提醒）：

- **[@Waynedotapk](https://github.com/Waynedotapk)（RideSafe Wayne · [`NinebotDash-Themes#18`](https://github.com/zyfzsi/NinebotDash-Themes/pull/18)、[`#19`](https://github.com/zyfzsi/NinebotDash-Themes/pull/19)、[`#20`](https://github.com/zyfzsi/NinebotDash-Themes/pull/20)）—— 三款机械与赛车风格热加载新作**：
  - **「LFA 机械滑环」（`hot.waynedotapk.lfa_cluster`）**：致敬 Lexus LFA 金属滑环的极核 AE5i 专属仪表，带起步觉醒展开、渐变功率光弧、外圈峰值记忆标、高德导航滑环右移与防遮挡专属氮气特效。
  - **「JDM 荧光数码管」（`hot.waynedotapk.vfd_digidash`）**：致敬 90 年代 S2000 / 300ZX / AE86 真空荧光数码管（VFD）风格，纯矢量斜切七段管配横贯荧光功率扫条与立体电池罐，全尺寸九号/极核、手机横屏与高德导航全面适配。
  - **「WRC 赛车数据台」（`hot.waynedotapk.motec_rally`）**：面向极核宽屏的 WRC / MoTeC 数据采集风仪表，顶部 14 颗换挡负荷灯带、左侧纵向分段负荷条、右侧 2×2 清晰数据矩阵与专属蓝光过载氮气特效。
- **[@alery315](https://github.com/alery315)（Trailblazer · [`NinebotDash-Themes#15`](https://github.com/zyfzsi/NinebotDash-Themes/pull/15)、[`#17`](https://github.com/zyfzsi/NinebotDash-Themes/pull/17)）—— 两款动态座舱热加载新作**：
  - **「EDGE STRIKE」（`hot.alery315.edge_strike`）**：重铸装甲风格动态仪表，E/D/S/X1 档对应不同机体涂装与定时面罩快门，驻车待机同样自带律动。
  - **「NIGHTLINE CRIMSON」（`hot.alery315.nightline_crimson`）**：四套座舱随档位联动切换，自带面罩与眼部动效、动能回收特效、纵向 G 响应与转向指引。
- **社区功能与修复 PR 贡献**：
  - 感谢 **[@taxiliu-sudo](https://github.com/taxiliu-sudo)**（#154）贡献 **里德（e管家 / `LDEMO*`）蓝牙计量器双端只读驱动**（含实车回归验证与双端全套单测）。
  - 感谢 **[@Nice-Ljn](https://github.com/Nice-Ljn)**（#156）跟进定位并修复 **Android 外接控制器 MTU 协商遗漏**，彻底解决蓝石控制器连接后无数据与反复重连问题。

### 新增功能与体验升级

- **蓝牙 BMS / 计量模块新增支持「里德（e管家 / `LDEMO*`）」只读直连（iOS / Android 双端，#154）**：
  - 设置页「电量设置 → 蓝牙 BMS / 计量模块」新增「里德」选项并接入自动识别（识别 `LDEMO*` / `LM2xxx` / `BPT*` 自动优先 `FF00 / FF01 / FF02` 通道），全程严格只读 5 条白名单查询帧，实时读取总电压、充放电电流、SOC、容量/剩余容量、温度与串数，适配极核 AE5 等车型。
- **补齐 Android 外接控制器 MTU 协商，修复蓝石控制器无数据与反复重连（#156）**：
  - Android 端控制器通道按驱动 `skipMtuRequest` 配置先请求 `MTU=247`、待回调后再发现服务（附 3.5 秒超时/拒绝/异常回退与断线清理，跳过 MTU 的驱动保持零延迟直连），彻底避免蓝石 56 字节实时帧被默认 20 字节截断导致无遥测与超时重连，同步惠及所有需大包协商的控制器驱动。

### 稳定性与问题修复

- 顺手补修了里德计量器正常充电状态位（`bit24`）误触发保护告警、元数据/单体请求超时可能饿死实时轮询以及校验偏移边界等若干细节与 bug（笑），蓝牙连表更稳更省心。

## 安装与使用指引

1. **iOS（`iOS 16.0+` arm64）**：下载 **`NinebotDash-1.7.3-build36-unsigned.ipa`**（Bundle ID：`com.zyfzsi.ninebotdash`），通过 **TrollStore** 直接安装，或使用 **Sideloadly / AltStore / SideStore / 爱思助手** 签名安装。
2. **Android / 鸿蒙（`Android 8.0+`）**：下载 **`NinebotDash-Android-1.7.3-build36-release.apk`** 直接安装（同签名支持无缝覆盖升级），授予位置（建议「始终允许」）、附近设备/蓝牙及通知权限即可。
3. **九号一键配对免开官方 App**：彻底关闭官方「九号出行」后台，车辆通电靠近车头，在首页进入「九号车辆蓝牙 → 扫描并一键配对」，待提示车机就绪后短按车上 P 键即可完成配对并自动开启投屏开屏联动；如已备好离线凭证也可手动导入（优先读取）。不配对蓝牙时同样支持手机 GPS + 惯导测速。
4. **极核仪表、主题市场与投屏提示**：九号连上仪表 Wi-Fi（Android 支持 Wi-Fi Direct 直连）后点击「开始投屏」即可；极核 6.2 寸与 AE3 5 寸用户在「设置 → 仪表尺寸」选择对应型号、连上仪表 Wi-Fi 即可投屏（支持已记忆仪表自动重连，极核 6.2 寸支持 `60 FPS`）。打开「主题库 → 主题市场 / 导入」可随时热加载新主题，不投屏时也可直接切换为 **手机全屏横屏仪表模式** 使用。
