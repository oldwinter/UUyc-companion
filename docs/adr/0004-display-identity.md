# ADR-0004　为重复创建的虚拟屏分配稳定序列号

## 状态

已采用

## 背景

初版每次建屏都生成随机序列号，ColorSync 会为新的显示器身份不断生成 ICC 文件。

## 决策

建屏时按设备名、像素宽高和 HiDPI 标记计算确定性序列号。遇到占用或创建失败，优先尝试带不同盐值的稳定候选，保留随机兜底。

## 后果

反复创建相同规格通常能复用显示器身份。不同规格和随机兜底仍可能产生新配置文件，因此不能保证每台设备只对应一份 ICC。

## 依据

- 文件　[Config.swift](../../Sources/UUDisplay/Config.swift)、[DisplayManager.swift](../../Sources/UUDisplay/DisplayManager.swift)、[config-main.swift](../../tests/config-main.swift)
- 提交　[00e103f](https://github.com/oldwinter/UUyc-companion/commit/00e103f5b02013b2985fc6b18bb3287dd1468bd3) 初版随机序列号、[f840ad5](https://github.com/oldwinter/UUyc-companion/commit/f840ad5512ec3262466db575c357363cb87e15c4) 引入稳定序列号、[1166bcc](https://github.com/oldwinter/UUyc-companion/commit/1166bcc18faee1b7cb93f01e69fd55da4c28104d) 增加确定性备用序列号
