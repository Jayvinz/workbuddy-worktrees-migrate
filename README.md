# WorkBuddy Worktrees 目录迁移工具

WorkBuddy 把任务 worktree 固定放在 `%USERPROFILE%\WorkBuddy\Worktrees`（即 `C:\Users\<你>\WorkBuddy\Worktrees`），
代码里是硬编码，设置里没有入口，也没有对应的环境变量能改。

这个脚本用 **目录联接（Junction）** 解决：让程序继续按原路径读写，真实文件落在你选的盘上。
不需要管理员权限，不需要改任何配置文件。

## 用法

双击 `migrate-worktrees.cmd`，或在此目录打开 PowerShell：

```powershell
.\migrate-worktrees.ps1
```

脚本会做这些事：

1. 统计现有文件大小
2. **要求你先退出 WorkBuddy**（含托盘图标），并反复检测直到进程真的没了
3. 列出本机所有磁盘，让你输入序号选一个（或输入 `0` 手填路径）
4. 复制 → 逐项校验文件数与字节数
5. 原目录改名备份 → 建立目录联接 → 询问是否删除备份

## 常用参数

| 参数 | 作用 |
|---|---|
| `-DryRun` | 只体检，看能省多少空间，不改任何东西 |
| `-TargetRoot D:\xxx\Worktrees` | 跳过交互选盘，直接指定目标 |
| `-Restore` | 还原：把数据搬回系统盘，恢复成普通目录 |
| `-Repair` | 修复悬空联接（目标盘被删了的那种） |
| `-Force` | 跳过所有确认，适合脚本化调用 |

换盘的正确顺序：

```powershell
.\migrate-worktrees.ps1 -Restore    # 先还原
.\migrate-worktrees.ps1             # 再迁到新盘
```

## 关键设计

- **进程检测是强制的**：App 运行时文件被占用，复制出来的内容会不一致。
  脚本会一直卡在这一步，直到你退出 App（或显式选择强制结束）。
- **校验先于删除**：文件数和总字节完全一致才继续，否则立即中止，原数据一个字节都不动。
- **原目录改名而非直接删**：先 `Worktrees.old-<时间戳>`，建好联接并抽样验证 git 可用之后，
  才问你要不要删。
- **所有删除都带类型校验**：删除目录前会确认它不是重解析点，避免误删联接指向的真实数据。
- **悬空联接可修复**：如果目标盘被移除，联接会指向不存在的路径，App 会创建 worktree 失败。
  `-Repair` 只删联接本身，不碰任何真实文件。

## 注意事项

- 建议在**独立的 PowerShell / Windows Terminal 窗口**里运行。
  如果在 WorkBuddy 内置终端里跑，退出 App 会把终端一起关掉，脚本随之中断（脚本会提示并让你确认）。
- 日志写在 `%TEMP%\wb-worktrees-migrate-<时间戳>.log`，出问题先看这个。
- 迁移后在 worktree 内执行 `git rev-parse --show-toplevel` 会返回目标盘的真实路径，
  这是 Windows 联接的底层行为，不影响 WorkBuddy 自身读写。
