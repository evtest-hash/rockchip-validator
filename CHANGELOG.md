# 更新日志

## v3.0.0

### 新增

- 支持 Debian 13 ARM64，提供 DEB 安装包。验证服务随系统启动，无需桌面环境。
- 可在局域网内访问 [http://rockchip-validator.local](http://rockchip-validator.local/)，通过浏览器发起 DDR 和 eMMC 验证。
- 支持在网页中查看多板进度、测试详情和以往批次。浏览器标签页会显示验证进度和结果。
- 验证任务在 Linux 主机后台运行，关闭网页后仍会继续。重新打开网页或换一台电脑即可查看进度。
- 支持在线预览报告、下载 Markdown 报告和包含原始记录及板端日志的归档。

### 改进

- macOS 和 Linux 共用验证流程、判定逻辑及报告生成逻辑。
- 改进多板并行验证时的设备识别和 USB 复位后的设备匹配。
- 改进 Linux 上的镜像下载和 ADB 连接稳定性。
- Linux 服务升级或卸载重装后保留历史验证记录和镜像缓存。

### 工具更新

- RockchipDDRTestUtilityCLI 更新至 v3.2。
- rockchip-flash-tool-cli 更新至 v0.4.0。
