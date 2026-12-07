# 2026-12-06 多目标并发转发（fanout / roundrobin）

## 需求
一份导出 JSON 同时发往多个目标群组/频道，两种语义：
1. **fanout**（每个目标都发全部）：各目标内容相同、消息重复；
2. **roundrobin**（轮询分发）：按下标对目标数取模，目标之间不重复、条数相差 ≤1。

## 实现（app/run-gui.ps1）
- 新增 `New-MultiTargetForwardJobScript`（与单目标 `New-BatchForwardJobScript` 并列）：读一次导出 JSON，构造 `plans`（每目标一份 `storage-NN` 会话副本 + 批次文件），调度循环按 `MaxParallel` 并行、同目标串行。
- 历史键改为 `"<来源id>|<目标>"`，`跳过已转发` 按目标独立生效；`active-tdl.pid` 按行记录全部并发 PID，`停止转发` 逐行清理。
- 单批超时：先原地重试 1 次（`$plan.NextIndex--` 回退游标），仍超时 → `[目标N xxx] [跳过] 第 a/b 批…` 并继续；有跳过时 `[Environment]::Exit(2)` 标记部分完成。
- GUI：`多目标转发` 按钮 + `Show-MultiTargetDialog`（目标多行框、分发方式单选、并发上限、运行模式）。

## 本轮实际修掉的三个真 bug
1. **调度循环静默死循环**（最严重）：`foreach ($entry in @($running))` 中 `$running` 是 `List[object]`，
   PowerShell 5.1/7.6 对 `@(List[object])` 会抛「参数类型不匹配/OperationStopped」，
   且异常在 Start-Job 里被吞掉 —— 现象是台账停在「第 1/2 批开始」、CPU 为 0、任务永不结束。
   **修法**：一律 `$running.ToArray()`（`foreach`、`Where-Object`、`ForEach-Object` 三处）。
   **教训**：`@()` 包 `List<T>` 不安全；`foreach` 直接枚举 List 也不安全（同样的 ArgumentException）。用 `.ToArray()`。
2. **跳过行识别用了前缀匹配**：`$lineText.StartsWith('[跳过]')` 漏掉多目标的 `[目标N x] [跳过]` 前缀形态 → 改 `Contains`。
3. **测试替身自身 bug**：`test/fake-tdl` 用 `strings.Contains(joined, " forward")` 分派子命令，
   多目标用例的临时目录名 `multi-target-...` 命中，导致 `chat export` 被误派到 forward、导出/多目标用例长期假失败。
   **修法**：新增 `resolveCommand()`，只从命令头与首个非 `-` 开头单词判定子命令，跳过带值选项的取值。

## 测试
- 新增 `test/test-multi-target.ps1`：**32 项 0 失败**。静态约定 14 项 + 行为 18 项（轮询分配/扇出全量/真并发/每目标会话副本/按目标历史/超时重试跳过/非零收尾）。
- 顺带修掉多处因本轮改写而失配的断言：`test-batch-admin.ps1`（SetAdminsTo 增 logf）、`test-forward-skip-batch.ps1`（跳过行前缀→包含）、`test-multi-target.ps1`（数字排序用 `Sort-Object -Property { [int]$_ }`，默认按字符串排会得到 `1,10,4,7`）。
- 回归：chat-link 21、input-split 16、admin-rights 20、batch-admin 47、timeout-settings 35、combo-dropdown 16、timeout-layout 19、process-streaming 5、create-interval 27、forward-skip-batch 23、forward-json-id 12、forward-mode-default 6 全部 0 失败；`check-syntax` PARSE OK。

## 坑
- `Receive-Job` 不带 `-Wait` 时也会等任务结束；任务卡死时要用 `-Keep` 才能取到当前缓冲区（测试里已封进 `Invoke-MultiJob`，并加 90s 上限兜底）。
- `Write-Output` 的调试输出在多目标脚本里会被后续语句的管道输出挤掉，定位死循环时应直接读变量/属性，不要依赖输出流。

**仍未 commit**。
