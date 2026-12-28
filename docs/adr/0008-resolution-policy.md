# ADR-0008　将「不调整」作为可记忆的设备选择

## 状态

已采用

## 背景

初版对电脑组一律不切屏。现在同一控制端可以有静态配置、上次选择和本次手动操作，用户还可以明确选择使用本机屏幕。

## 决策

按会话选择、已启用的设备记忆、静态配置依次匹配。「不调整」会终止匹配。只有读不到名称且允许回退时才可借用最近的自定义规格。采用这一优先顺序的原因未知（rationale unknown）。

## 后果

上次选择可以覆盖后来修改的静态尺寸。已经读到名称、但没有配置和记忆的设备不会套用其他设备的规格。

## 依据

- 文件　[Config.swift](../../Sources/UUDisplay/Config.swift)、[Coordinator.swift](../../Sources/UUDisplay/Coordinator.swift)、[config-main.swift](../../tests/config-main.swift)
- 提交　[00e103f](https://github.com/oldwinter/UUyc-companion/commit/00e103f5b02013b2985fc6b18bb3287dd1468bd3) 初版按设备组处理、[9ba47dc](https://github.com/oldwinter/UUyc-companion/commit/9ba47dc10d0835ad437e31c447c8cd2521664c41) 引入按设备记忆与优先级解析
