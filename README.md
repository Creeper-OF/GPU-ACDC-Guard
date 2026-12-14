# GPU AC/DC Guard · 笔记本显卡应急调频工具

在 Windows 笔记本上，根据插电和电池供电状态切换 NVIDIA 独显的频率范围。适合拔掉电源后出现 CPU 降频、游戏卡顿，想验证降低独显功耗能否改善体验的用户。

[下载最新发布包](https://github.com/Creeper-OF/GPU-ACDC-Guard/releases/latest) · [使用说明](使用说明.txt) · [反馈兼容性](https://github.com/Creeper-OF/GPU-ACDC-Guard/issues)

| 电源 | 默认核心频率 | 默认显存频率 |
| --- | --- | --- |
| AC · 插电 | 驱动默认 | 驱动默认 |
| DC · 电池 | 405–997 MHz | 驱动默认 |

997 MHz 是预设上限。工具会参考驱动报告的档位，实际频率受硬件和负载影响。降低上限也可能降低 GPU 密集型游戏的帧率。

## 先确认兼容性

面向 Windows 10/11、Windows PowerShell 5.1、单 NVIDIA 独显笔记本，重点面向 RTX 20 系及后续型号。需要 NVIDIA 驱动和 `nvidia-smi.exe`。是否支持锁频取决于机型、固件和驱动。多张 NVIDIA 显卡的机器请勿直接应用，当前脚本没有指定 GPU 编号。

**作者实测**　已在 RTX 3060 Laptop GPU 上连续测试数天，电池供电时锁频稳定生效，插拔电源时可自动切换配置。欢迎在 [Issues](https://github.com/Creeper-OF/GPU-ACDC-Guard/issues) 反馈其他机型和固件版本的测试结果。

## 第一次使用

1. 下载 Release 中的 `GPU-ACDC-Guard.zip`，完整解压到固定目录。双击 `启动-显卡ACDC应急工具.cmd`，确认管理员权限。
2. 按 **1** 检查显卡和可用档位。按 **2** 调整插电配置，按 **3** 调整电池配置。首次使用建议保留默认显存设置。
3. 按 **4** 立即应用当前电源模式。先在相同负载下比较调整前后的 CPU 频率、帧率和稳定性。若驱动报不支持，请停止测试。
4. 手动测试正常后，可选按 **5** 注册计划任务，在开机、供电变化及唤醒时应用策略，无需保持工具窗口打开。

> 计划任务 `GpuAcDcGuard_System` 以 SYSTEM 身份运行。启用前请将工具放在仅管理员可修改的目录，例如 `C:\Program Files\GPU-ACDC-Guard`，避免其他用户修改脚本。移动目录前先关闭任务。
>
> 放在 `Program Files` 下时，建议通过启动菜单的 **2** 或 **3** 修改配置。若要手动编辑 `config.json`，请以管理员身份打开编辑器后再保存。

### 仅读取信息

在工具目录中打开 Windows PowerShell，分别运行以下命令。两条命令均不会应用调频策略。

```powershell
.\gpu-acdc-guard.ps1 -Scan
.\gpu-acdc-guard.ps1 -Status
```

## 恢复与卸载

按 **6** 请求驱动恢复默认频率并停用策略。若已启用计划任务，按 **5** 关闭它，确认任务已移除后再删除目录。若有异常，检查同目录的 `guard.log` 和驱动返回信息。脚本的恢复提示未逐项检查驱动退出码，请核实实际状态。

反馈时请附上笔记本型号、GPU、驱动版本、供电模式及错误信息，隐去个人路径和设备标识。

## 许可证

Copyright © 2026 Creeper-OF

本项目采用 [Apache License 2.0](LICENSE)。[![License: Apache 2.0](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
