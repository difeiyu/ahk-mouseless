; lib/Segment.ahk —— neru-segment-rs JSON C ABI wrapper
;
; ABI (from neru-segment-rs/src/lib.rs):
;   segment_version() -> char*
;   segment_detect_json(const char* utf8_json) -> char*
;   segment_free_string(char*) -> void
;
; Rust owns every returned string. This wrapper releases each one exactly once.

class Segment {
    static DllPath := A_ScriptDir "\segment.dll"
    static Module := 0
    static Ready := false
    static Version := ""

    static Init(path := "") {
        if (path != "") {
            if !RegExMatch(path, "i)^[A-Z]:\\|^\\\\")
                path := A_ScriptDir "\" path
            Segment.DllPath := path
        }

        if (Segment.Ready && Segment.Module && FileExist(Segment.DllPath))
            return true

        Segment.Ready := false
        if !FileExist(Segment.DllPath)
            return false

        try {
            Segment.Module := DllCall("kernel32\LoadLibraryW", "WStr", Segment.DllPath, "Ptr")
            if !Segment.Module
                throw Error("LoadLibraryW failed")

            versionPtr := DllCall(Segment.DllPath "\segment_version", "CDecl Ptr")
            if !versionPtr
                throw Error("segment_version returned null")
            try {
                Segment.Version := StrGet(versionPtr, "UTF-8")
            } finally {
                DllCall(Segment.DllPath "\segment_free_string", "Ptr", versionPtr, "CDecl")
            }

            Segment.Ready := true
            Util.Log("Segment DLL 已加载：" Segment.Version)
            return true
        } catch as e {
            Segment.Ready := false
            Util.Log("Segment DLL 初始化失败：" e.Message)
            return false
        }
    }

    static Detect(mode := "words", capture := "screen", hwnd := 0, monitor := 0, scale := 1.0) {
        if (!Segment.Ready && !Segment.Init())
            throw Error("segment.dll 不可用：" Segment.DllPath)

        cfg := Map(
            "mode", mode,
            "capture", capture,
            "hwnd", hwnd,
            "monitor", monitor,
            "scale", scale
        )
        jsonText := JSON.stringify(cfg, 0, "")
        input := Buffer(StrPut(jsonText, "UTF-8"))
        StrPut(jsonText, input, "UTF-8")

        responsePtr := DllCall(Segment.DllPath "\segment_detect_json", "Ptr", input, "CDecl Ptr")
        if !responsePtr
            throw Error("segment_detect_json returned null")

        try {
            responseText := StrGet(responsePtr, "UTF-8")
            result := JSON.parse(responseText)
        } finally {
            DllCall(Segment.DllPath "\segment_free_string", "Ptr", responsePtr, "CDecl")
        }

        if (result["status"] != "ok")
            throw Error("Segment error: " result.Get("error", "unknown error"))
        return result
    }
}

