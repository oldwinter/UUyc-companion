# ADR-0001　用多个信号判断本机是否被控

## 状态

已采用

## 背景

部分手机连入时，UU 不创建覆盖窗口。仅搜索「远程控制」文字又可能读到同账号另一台 Mac 的详情页。

## 决策

把 UURemoteServer 的覆盖窗口、防止显示器休眠的电源断言，以及辅助功能（AX）读到的本机控制端合并为在线信号。任一信号即可建立会话，控制端名称可以稍后补齐。

## 后果

没有 AX 授权仍能检测部分连接，但无法从表格识别设备。AX 在后台按会话状态调整读取频率，并丢弃过时的读取结果。所有在线信号消失超过 1.5 秒才判定断开，以减少切屏时的误断。

## 依据

- 文件　[UUMonitor.swift](../../Sources/UUDisplay/UUMonitor.swift)、[UUReader.swift](../../Sources/UUDisplay/UUReader.swift)、[UUConnectionState.swift](../../Sources/UUDisplay/UUConnectionState.swift)、[PowerAssertion.swift](../../Sources/UUDisplay/PowerAssertion.swift)、[monitor-main.swift](../../tests/monitor-main.swift)
- 提交　[25d240a](https://github.com/oldwinter/UUyc-companion/commit/25d240a9698d718343a5a0113a095b0d290a166f) 补充表格信号、[f840ad5](https://github.com/oldwinter/UUyc-companion/commit/f840ad5512ec3262466db575c357363cb87e15c4) 引入电源断言、[ed2994d](https://github.com/oldwinter/UUyc-companion/commit/ed2994dec1dd35add0335558fb2d8cd7b0260eae) 限定表格归属并调整轮询
