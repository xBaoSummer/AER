# AER (Android Emergency Rescue) 架构规范 (v1.1.1)

- **模块 ID / 名称**：`AER`
- **版本**：`v1.1.1` (`versionCode=10101`)
- **官方仓库**：[https://github.com/xBaoSummer/AER](https://github.com/xBaoSummer/AER)

## 目录结构

```text
AER/
├── META-INF/com/google/android/   # 标准模块安装引导
├── module.prop                    # 模块元数据 (id=AER, name=AER, v1.1.1)
├── customize.sh                   # 安装脚本（保留安装器 $MODPATH、冲突检测、权限初始化）
├── post-fs-data.sh                # 开机早期入口（OTA识别 + 启动计数 + 看门狗 + 音量键监听）
├── service.sh                     # 开机完成入口（成功提交 + 预约应用解冻 + 快照同步 + 完整性守护）
├── watchdog.sh                    # 看门狗轮询与主动救援触发入口
├── integrity.sh                   # 周期性核心脚本完整性自检守护
├── action.sh                      # WebUI 拉起器与全功能 CLI 入口
├── uninstall.sh                   # 安全卸载脚本（自动保留已有分区镜像备份）
├── core/                          # 核心状态机、OTA 检测、可取消事务与四级安全编排层
├── plugins/                       # 三大独立救援插件（volume_key / app_unfreeze / part_rescue）
├── native/                        # 可选 C 语言 CLOCK_MONOTONIC 原生看门狗源码
└── webroot/                       # MIUIX 亮色/深色自适应可视化 WebUI 控制台
```
