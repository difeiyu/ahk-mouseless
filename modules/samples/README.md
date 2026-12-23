# modules\samples —— 用 lib 公开接口写的 5 个示例模块

这一组文件的用途不是给日常使用，而是**验收架构**：它们存在，就说明"只用 `lib` 暴露的接口"
足以写出真实的、有独立模式、有窗口事件、有 GUI 的功能模块，而不需要改 Core。

日常入口 `AutoHotkey64.ahk` **不加载**这些文件；它们由 `test\demo-app.ahk` 单独拉起，
供 `test\samples-scenarios.ps1` 做真按键场景测试。

| 文件 | 演示的接口面 | 快捷键 | 覆盖场景 |
|---|---|---|---|
| `Scroll.ahk` | `Modes.Allow` / `OnLeave` / `SetResume`、自定义模式名、`ModeBar.Show(state,color)`、`KB.Bind`、`KB.SwallowRest`、`Util.Send` + 指针控制 | `^!s` 进 `scroll`，`j/k/d/u/f/b/g/G` 滚，`Esc` 出 | S1 自定义模式 + 权威滚动 |
| `AppSwitch.ahk` | `Events.Bind("focus","*",fn)`、`Events.Field`、config 读取、日志 | `^!b` 回上个窗口，`^!t` 跳到终端，`^!F9` 打印历史 | S2 窗口历史 |
| `ClipStash.ahk` | `ClipWait` + 剪贴板栈、`Util.Log` | `^!c` 压栈、`^!v` 弹栈、`^!F10` 清空 | S3 剪贴板栈 |
| `FocusLog.ahk` | focus 事件做计时统计、`IniWrite` 抗强杀落盘 | `^!F11` 手动落盘 | S4 停留计时 |
| `QuickNote.ahk` | `Gui` 新建窗口 + 局部热键 + 文件落盘 | `^!n` 弹窗，`Enter` 保存，`Esc` 关 | S5 速记窗 |

## 三个可以直接抄的写法

**1. 加一个自己的模式**（不需要改 Core 的模式表）

```ahk
Modes.Allow("scroll")                      ; 幂等，登记后 Modes.To("scroll") 才合法
ModeBar.Show("scroll", "0A84FF")           ; 第三参数是提示条颜色，省略则用默认
KB.Bind("scroll", "j", (*) => Wheel(1))
Modes.OnLeave("scroll", (*) => ModeBar.Hide())
```

**2. 按进程名订阅窗口事件**

```ahk
Events.Bind("focus", "WindowsTerminal.exe", (e) => Util.Log("WT 聚焦了 hwnd=" Events.Field(e, "hwnd")))
Events.Bind("destroy", "*", (e) => Cleanup(Events.Field(e, "hwnd")))
```

事件是**系统消息驱动**的（`SetWinEventHook`），没有定时器；本进程自己的窗口会被跳过。

**3. 只在某个窗口里生效的局部热键**

```ahk
HotIfWinActive("ahk_id " MyGui.Hwnd)
Hotkey("Enter", (*) => Save())
HotIf()
```

> 这是项目"一个键只经 `KB.Bind` 声明一次"规范的**唯一例外**：Gui 内部键不经过 KB，
> 因为它的作用域是那个 Gui，而不是全局模式。

## 自己跑一遍

```powershell
D:\AutoHotkey_2.0.26\AutoHotkey64.exe "<live>\test\demo-app.ahk"
pwsh -NoProfile -File "<live>\test\samples-scenarios.ps1" -Live "<live>"
```

产物：`test\ahk.log`（demo-app 独立日志）、`test\focuslog.ini`、`test\notes\`,
截图在 `test\shots\sc-*.png`，断言结果在 `test\samples-scenarios.out`。
