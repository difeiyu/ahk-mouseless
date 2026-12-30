; ============================================================
; lib/Paths.ahk —— 运行期文件位置的唯一注册表
;
; 目录重构后，ini / dll / 素材 / 第三方库不再散落在脚本根目录，
; 一律从这里取路径；新增运行期文件先在这里登记，别再各写各的 A_ScriptDir。
;
;   config/  用户配置与状态 ini（config.ini / keys.ini / stats.ini ...）
;   bin/     编译产物 DLL（segment.dll / acc_model.dll / VirtualDesktopAccessor.dll）
;   assets/  光标与插入符皮肤（cursors/ carets/）
;   vendor/  第三方 AHK 库（UIA.ahk / JSON.ahk）
;   logs/    开发/调试期 trace、锁文件、调试开关（fire.log / drag-trace.log ...）
;   data/    运行期产生的用户数据（notes/ 等）
; ============================================================

class Paths {
    static Root := A_ScriptDir
    static ConfigDir := A_ScriptDir "\config"
    static BinDir := A_ScriptDir "\bin"
    static AssetDir := A_ScriptDir "\assets"
    static VendorDir := A_ScriptDir "\vendor"
    static LogsDir := A_ScriptDir "\logs"
    static DataDir := A_ScriptDir "\data"

    ; config/ 下的 ini（name 不含扩展名）
    static Ini(name) {
        Paths.EnsureConfig()
        return Paths.ConfigDir "\" name ".ini"
    }

    ; config/ 下的其它文本（如 hotstrings.txt）
    static ConfigFile(name) {
        Paths.EnsureConfig()
        return Paths.ConfigDir "\" name
    }

    static EnsureConfig() {
        DirCreate(Paths.ConfigDir)
    }

    ; 盘符（含正斜杠）或 UNC 绝对路径直接使用；其余名称按 bin/ 相对文件解析。
    static IsAbsolutePath(name) {
        return RegExMatch(name, '^[A-Za-z]:[\\/]') || RegExMatch(name, '^\\\\')
    }

    ; bin/ 下的 DLL；找不到时回退脚本根目录 / 上一级的 bin 与根目录（测试沙箱拷贝场景）。
    ; 调用方也可直接传 C:\path\to.dll 或 \\server\share\path.dll。
    static Bin(name) {
        if (Paths.IsAbsolutePath(name))
            return name

        p := Paths.BinDir "\" name
        if (FileExist(p))
            return p
        root := Paths.Root "\" name
        if (FileExist(root))
            return root
        upBin := Paths.Root "\..\bin\" name
        if (FileExist(upBin))
            return upBin
        upRoot := Paths.Root "\..\" name
        if (FileExist(upRoot))
            return upRoot
        return p
    }

    ; assets/<kind>/<name>
    static Asset(kind, name) {
        d := Paths.AssetDir "\" kind
        return (name = "") ? d : d "\" name
    }

    ; logs/ 下的 trace / 锁文件 / 调试开关（目录按需创建）
    static Log(name) {
        DirCreate(Paths.LogsDir)
        return Paths.LogsDir "\" name
    }

    ; data/ 下的运行期用户数据（目录按需创建）
    static Data(name) {
        DirCreate(Paths.DataDir)
        return Paths.DataDir "\" name
    }
}
