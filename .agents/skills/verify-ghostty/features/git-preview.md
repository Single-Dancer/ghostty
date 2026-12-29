# Git 改动与提交历史

用户在工作区里查看当前终端所在仓库的未暂存差异和历史提交，结束预览后回到同一终端。

## Sub-features

- `git-changes` 查看指定文件新增、删除的行。
- `git-history` 打开历史并返回当前改动。
- `git-readonly` 检查浏览前后的文件、索引和引用。

## How to get to it (user POV)

在工作区点击标题栏带 `View Git Changes and History` 提示的分支按钮，或从命令面板选择 `Workspace: View Git Changes and History`。

## Driving it with native controls and Git

Preconditions: [桌面测试](../references/macos.md)使用可丢弃的账户和启用目录追踪的 shell。每轮只在新的 `$W/sample` 初始化一个无远端仓库，不操作当前项目。以下在验证 shell 中执行，任何一步失败立即停止。

```sh
sample="$W/sample"
(
  set -e
  mkdir "$sample"
  cd "$sample"
  git init -q -b verify-sample
  printf 'first\n' > sample.txt
  git add sample.txt
  git -c user.name=Verifier -c user.email=verify@example.invalid -c core.hooksPath=/dev/null \
    commit -qm 'fixture baseline' --no-gpg-sign
  printf 'second\n' > sample.txt
  git remote -v
)
printf 'cd "%s"\n' "$sample"
```

- **基线** 在 Ghostty 中执行刚打印的 `cd` 命令，核对 `pwd` 和 `tty`。进入工作区，通过 `Workspace: Add Current Directory as Project` 添加这个目录。待分支名出现，在验证 shell 中运行下列只读检查。预期 HEAD 在 `verify-sample`、仅 `sample.txt` 未暂存、无远端。

```sh
sample_state() {
  git -C "$sample" rev-parse HEAD &&
  git -C "$sample" show-ref &&
  git -C "$sample" status --short &&
  git -C "$sample" ls-files -s &&
  git -C "$sample" diff --no-ext-diff &&
  git -C "$sample" diff --cached --no-ext-diff
}
sample_state > "$E/git-before.txt"
cat "$E/git-before.txt"
```

- **改动** 两个入口分别执行。确认仓库路径和分支，打开 `Git Changes` 中的 `sample.txt`，检查 `-first`、`+second` 与命令行一致，保存截图。
- **历史** 选择 `Commit History`，确认 `fixture baseline` 及对应的短哈希，进入该提交后返回，再切到 `Git Changes`。检查未暂存内容仍在。用 `Back to Terminal` 或 Escape 退回原终端，复查 `pwd` 和 `tty`。
- **复核** 每个入口后执行 `sample_state > "$E/git-after.txt" && diff -u "$E/git-before.txt" "$E/git-after.txt"`，差异必须为空，按入口分别保留结果。结束时从侧栏 `Remove Project…` 移除样例，退出临时 shell 后由 Cleanup 回收仓库。

## Gotchas

- `pwd` 未同步时先检查 shell 集成和当前分屏，禁止改用真实仓库。没有可用分支按钮时记录窗口样式与缺失入口。
- 仅验证浏览。不要点击暂存、还原、提交、推送或同步。预览加载中、仓库路径不对、只比对文件名均不充分。
