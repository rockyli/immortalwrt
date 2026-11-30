# JZ02_V10 原厂 p22 二级引导验证

本候选适用于保留 27 个原厂分区的 JZ02_V10。板载按键进入 9008 后已实测可恢复原厂 p22 并启动 Android 4.4.4。实验镜像的目标分区为 p22 `boot`。镜像对应的 SHA-256 见同包 `SHA256SUMS`，此前裸 ARM64 镜像使用的是另一组哈希。

本候选由原厂引导程序作为 32 位 Android 启动镜像装载，上电后停在 lk2nd Fastboot。两份控制设备树分别声明 `JZ02_V10 MTP-000` 和 `JZ02_V10 MTP-100`，两者均使用 `thwc,jz02v10`。标签用于辨认原厂引导程序传入的匹配项。

在 Windows 的 platform-tools 目录执行以下命令进行首次验收。

```powershell
.\fastboot.exe getvar lk2nd:version
.\fastboot.exe getvar lk2nd:model
.\fastboot.exe getvar lk2nd:compatible
```

预期结果为 `23.1-jz02-p22-fb1`、上述两种板名之一，以及 `thwc,jz02v10`。这三项验证二级引导已启动。ARM64 内核交接需要后续单独实测。
