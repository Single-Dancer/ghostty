# 校验指定配置文件

用户可以在启动图形界面前检查一个指定文件，按诊断修正后再次验证，原文件的内容不会被校验器改写。

## Sub-features

- `config-valid` 合法文件静默通过。
- `config-error` 无效字号指出文件、行、键和值。
- `config-fix` 同一路径修正后通过。

## How to get to it (user POV)

在终端运行 `ghostty +validate-config --config-file=/绝对路径/test.ghostty`。使用本轮应用包内的可执行文件。

## Driving it with Ghostty CLI

Preconditions: 已通过 Doctor，`$W` 可写。执行一次 `"$V/session" record cli "$V/cli-smoke" validate`，它依次完成以下三步。读取控制台打印的 `$E/validate-*/` 目录。

- **有效** 将 `font-size = 14` 写入临时文件，执行上述命令。`valid/exit.txt` 为 0，`stdout` 为空。
- **报错** 把同一行改成 `font-size = not-a-number` 并重跑。`invalid/exit.txt` 为 1，`stdout` 包含实际绝对路径和 `:1:font-size: invalid value "not-a-number"`。
- **修正** 改成 `font-size = 16` 后重跑。`fixed/exit.txt` 为 0，`stdout` 再次为空。每步 `command.txt` 的路径一致，各自的 `input.ghostty` 与 `after.ghostty` 逐字节相同。

## Gotchas

- Debug 构建可能把运行日志写入 `stderr`。分开保存两个流，按退出码和诊断判断，保留错误值原文。
- 省略 `--config-file` 会查找默认配置，macOS 还会读取 Application Support。此卡验证显式路径。涉及默认发现规则时另用空白测试账户在 `$XDG_CONFIG_HOME/ghostty/config.ghostty` 重放三种输入，执行 `ghostty +validate-config` 并单独记录。
