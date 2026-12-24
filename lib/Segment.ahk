; lib/Segment.ahk —— segment.dll 绑定：抓屏 → 像素分割 → 候选矩形  
; 降级链的一环：UIA 失败时 Hint 用它兜底，再失败才退网格。  

class Segment {  
    static Path := ""  
    static Lib := 0  
    static Ready := false  
    static ModeWords := 0, ModePhrases := 1, ModeControls := 2  
  
    static Init(file := "segment.dll") {  
        Segment.Ready := false  
        p := A_ScriptDir "\" file  
        if (!FileExist(p) && FileExist(A_ScriptDir "\..\" file))  
            p := A_ScriptDir "\..\" file  
        Segment.Path := p  
        if (!FileExist(p))  
            return false  
        try {  
            Segment.Lib := DllCall("LoadLibrary", "Str", p, "Ptr")   ; 钉住，同 acc_model 的坑  
            if (!Segment.Lib)  
                return false  
            DllCall(p "\seg_version", "Cdecl Ptr")                   ; 探活  
            Segment.Ready := true  
        } catch {  
            Segment.Ready := false  
        }  
        return Segment.Ready  
    }  
  
    ; 抓 hwnd 客户区 → 分割 → 返回 [{x,y,w,h}]（屏幕坐标）  
    static Detect(hwnd, mode := 0, cap := 512) {  
        if (!Segment.Ready)  
            return []  
        if (!WinGetClientPos(&wx, &wy, &ww, &wh, "ahk_id " hwnd) || ww < 8 || wh < 8)  
            return []  
  
        ; GDI 抓客户区到内存位图  
        hdcWin := DllCall("GetDC", "Ptr", hwnd, "Ptr")  
        hdcMem := DllCall("gdi32\CreateCompatibleDC", "Ptr", hdcWin, "Ptr")  
        hbm := DllCall("gdi32\CreateCompatibleBitmap", "Ptr", hdcWin, "Int", ww, "Int", wh, "Ptr")  
        DllCall("gdi32\SelectObject", "Ptr", hdcMem, "Ptr", hbm)  
        DllCall("gdi32\BitBlt", "Ptr", hdcMem, "Int", 0, "Int", 0, "Int", ww, "Int", wh  
              , "Ptr", hdcWin, "Int", 0, "Int", 0, "UInt", 0x00CC0020)  ; SRCCOPY  
  
        ; 取像素到缓冲（BGRA，自顶向下）  
        stride := ww * 4  
        buf := Buffer(stride * wh)  
        bmi := Buffer(40, 0)  
        NumPut("UInt", 40, "Int", ww, "Int", -wh, "UShort", 1, "UShort", 32, bmi)  ; 负高=自顶向下  
        DllCall("gdi32\GetDIBits", "Ptr", hdcMem, "Ptr", hbm, "UInt", 0, "UInt", wh  
              , "Ptr", buf, "Ptr", bmi, "UInt", 0)  
  
        DllCall("gdi32\DeleteObject", "Ptr", hbm)  
        DllCall("gdi32\DeleteDC", "Ptr", hdcMem)  
        DllCall("ReleaseDC", "Ptr", hwnd, "Ptr", hdcWin)  
  
        ; 调 Rust 分割  
        out := Buffer(cap * 16)  
        n := DllCall(Segment.Path "\seg_detect"  
                   , "Ptr", buf, "Int", ww, "Int", wh, "Int", stride  
                   , "Int", mode, "Ptr", out, "Int", cap, "Cdecl Int")  
        if (n <= 0)  
            return []  
  
        rects := []  
        loop n {  
            o := (A_Index - 1) * 16  
            rects.Push({x: wx + NumGet(out, o, "Int")  
                      , y: wy + NumGet(out, o + 4, "Int")  
                      , w: NumGet(out, o + 8, "Int")  
                      , h: NumGet(out, o + 12, "Int")})  
        }  
        return rects  
    }  
}
