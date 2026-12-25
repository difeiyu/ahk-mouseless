# ahk-mouseless

**用键盘控制 Windows：移动光标、导航文本、定位界面元素、管理窗口**

一个基于 AutoHotkey v2 的 Windows 键盘交互工具。通过模式化操作、窗口感知和可扩展模块，减少工作流中反复切换键盘与鼠标的成本

![Demo](docs/demo.gif)


### 我可以用它做什么

```text
键盘 → Mouse → 移动 / 点击 / 滚动 / 拖窗
键盘 → Vim   → 文本导航 / 编辑 / Visual
键盘 → Hint  → 识别界面目标 / 标签跳转
键盘 → Window → 资源管理器 / 托盘 / 虚拟桌面
```

- 不再为每次点击反复伸手找鼠标。
- 不同窗口可以有不同的操作规则和模式记忆。
- 功能以模块组织，应用专属行为可以独立扩展。

## 核心体验

### 1. 移动与点击

`Alt + Space` 进入 Mouse。

`WASD` 移动，`KJHL` 滚动，`I/O` 点击，`Shift` 慢速移动, `Space` 按住左键，`P` 抓取窗口。

### 2. 编辑文本

`Ctrl + [` 进入 Vim Normal。

使用 `hjkl`、`web`、`0$` 等移动，执行删除、复制、粘贴和编辑命令。`v/V` 进入 Visual。

### 3. 找到界面目标

`Ctrl + ]` 进入 Hint。

UIA 或 Segment 采集候选目标，Hint 分配标签; 跳转到标签后，默认由鼠标模式接管

### 4. jkhl移动在资源管理器，托盘里的支持

资源管理器使用 `j/k/h/l` 导航；`Ctrl+h` 聚焦目录导航, `Ctrl+l` 聚焦文件列表, `Ctrl+o` 返回上一级, `o` 打开从菜单[可继续使用`jkhl`]
`Win + B` 进入托盘溢出窗口导览, `jkhl` 移动, `io` 点击。

### 5. 管理桌面状态

使用 Desktop 模块切换虚拟桌面、移动窗口；WinState 记住窗口位置和上次模式。鼠标模式可抓取窗口拖动。PowerToys Peek 有独立模块适配。

## 三件事理解架构

### WindowIdentity：不只看 ahk_exe

项目记录窗口的 HWND、PID、进程名、完整路径、窗口类、标题和根窗口。AppMatcher 可组合这些字段匹配目标窗口。

例如：

```text
exe:example.exe&class:ExampleMainWindow&title:*Editor*
```

这比只按进程名区分窗口更精确。

### Events：由 Windows 事件驱动

`Events.On()` 和 `Events.Bind()` 订阅 focus、create、destroy、show、hide、minimize、restore、objectfocus 等事件。

不需要每个模块都自己写前台窗口轮询。

### KB：键位集中声明与检查

模块通过 `KB.Bind()` 声明动作，Core 统一验证和注册。`keys.ini` 可以覆盖键位，`none` 可以停用动作。启动时会检查冲突，不依赖模块加载顺序静默覆盖。

## 扩展一个 example.exe 模块

生成骨架：

```powershell
AutoHotkey64.exe .\AutoHotkey64.ahk --new-module ExampleApp
```

在模块文件中：

```ahk
class ExampleApp {
    static Declare() {
        ExampleApp.Binds := KB.Bind("example", {
            app: "exe:example.exe"
        }, {
            run: {
                key: "^!e",
                desc: "Example：执行操作",
                fn: (*) => ExampleApp.Run()
            }
        })
    }

    static Run() {
        ; 应用专属逻辑
    }
}

Modules.Register(ExampleApp)
```

然后在 `AutoHotkey64.ahk` 中加入：

```ahk
#Include modules\ExampleApp.ahk
```

模块由 Core 统一调用 `Declare()`；设置台可显示模块状态。骨架生成不会替你自动 Include。

## 快速开始

**依赖**

- Windows 10 / 11 x64

```powershell
git clone https://github.com/difeiyu/ahk-mouseless.git
cd ahk-mouseless
```

运行 `AutoHotkey64.ahk`。托盘菜单可以打开设置台、重载和退出。

主要调整：

- `config/config.ini`：功能行为。
- `config/keys.ini`：键位覆盖。
- `config/match.ini`：可选规则文件，仓库当前未提供默认文件。


