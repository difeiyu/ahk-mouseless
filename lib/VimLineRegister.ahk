; ============================================================
; lib/VimLineRegister.ahk —— T4 D9B 会话私有 unnamed 寄存器模型
;
; Windows 剪贴板不携带 Vim 的 linewise/charwise 类型。这里保存由本进程内
; 明确的 y/d/c/x/V 等操作写入的文本；外部复制、系统剪贴板变化不能把普通
; 文本伪装成 Vim 寄存器类型。
;
; 本文件只做文本解析、重复和 p/P 插入位置计算，不发送按键、不访问剪贴板、
; 不直接修改控件；由 Vim/NativeSelection provider 应用插入。
; ============================================================

class VimLineRegister {
    ; none：尚无内部寄存器；line：最近一次内部操作为行级；
    ; char：最近一次内部操作为字符级。Text 保存字符级原文（可能含 CRLF）。
    static Kind := "none"
    static Lines := []
    static Text := ""
    static Eol := "`r`n"
    static Source := ""

    static Reset() {
        VimLineRegister.Kind := "none"
        VimLineRegister.Lines := []
        VimLineRegister.Text := ""
        VimLineRegister.Eol := "`r`n"
        VimLineRegister.Source := ""
    }

    static NormalizeEol(eol := "") {
        if (eol = "`r`n" || eol = "`n" || eol = "`r")
            return eol
        return "`r`n"
    }

    static DetectEol(text := "") {
        if (InStr(text, "`r`n"))
            return "`r`n"
        if (InStr(text, "`n"))
            return "`n"
        if (InStr(text, "`r"))
            return "`r"
        return "`r`n"
    }

    ; 把行级选区文本转成不含行尾分隔符的逻辑行数组。
    ; "a`r`nb`r`n" 与 EOF 末行 "a`r`nb" 都得到 ["a","b"]；
    ; 空行保留为 [""]，不能因数组长度为 0 而丢失。
    static SplitLines(text) {
        text := StrReplace(text, "`r`n", "`n")
        text := StrReplace(text, "`r", "`n")
        if (StrLen(text) > 0 && SubStr(text, StrLen(text), 1) = "`n")
            text := SubStr(text, 1, StrLen(text) - 1)
        if (text = "")
            return [""]
        return StrSplit(text, "`n")
    }

    static JoinLines(lines, eol := "`r`n") {
        eol := VimLineRegister.NormalizeEol(eol)
        result := ""
        for index, line in lines {
            if (index > 1)
                result .= eol
            result .= line
        }
        return result
    }

    static SetLines(lines, eol := "`r`n", source := "") {
        if (Type(lines) = "String")
            lines := VimLineRegister.SplitLines(lines)
        if (!IsObject(lines) || !lines.HasProp("Length") || lines.Length = 0)
            lines := [""]

        copied := []
        for line in lines
            copied.Push(String(line))

        VimLineRegister.Kind := "line"
        VimLineRegister.Lines := copied
        VimLineRegister.Text := ""
        VimLineRegister.Eol := VimLineRegister.NormalizeEol(eol)
        VimLineRegister.Source := source
        return true
    }

    static SetLineText(text, eol := "", source := "") {
        eol := VimLineRegister.NormalizeEol(eol != "" ? eol : VimLineRegister.DetectEol(text))
        return VimLineRegister.SetLines(VimLineRegister.SplitLines(text), eol, source)
    }

    ; 无法可靠取得被删文本的旧键盘路径先使旧寄存器失效；不能保留陈旧行块。
    static MarkCharacter(source := "char") {
        VimLineRegister.Kind := "char"
        VimLineRegister.Lines := []
        VimLineRegister.Text := ""
        VimLineRegister.Source := source
    }

    static SetCharacterText(text, source := "char") {
        VimLineRegister.Kind := "char"
        VimLineRegister.Lines := []
        VimLineRegister.Text := String(text)
        VimLineRegister.Eol := VimLineRegister.DetectEol(VimLineRegister.Text)
        VimLineRegister.Source := source
        return true
    }

    static HasLine() {
        return VimLineRegister.Kind = "line" && IsObject(VimLineRegister.Lines)
            && VimLineRegister.Lines.Length > 0
    }

    static HasCharacter() {
        return VimLineRegister.Kind = "char" && StrLen(VimLineRegister.Text) > 0
    }

    static HasPasteContent() {
        return VimLineRegister.HasLine() || VimLineRegister.HasCharacter()
    }

    static RepeatedText(count := 1) {
        count := Max(1, Integer(count))
        result := ""
        loop count
            result .= VimLineRegister.Text
        return result
    }

    static RepeatedLines(count := 1) {
        count := Max(1, Integer(count))
        result := []
        loop count {
            for line in VimLineRegister.Lines
                result.Push(line)
        }
        return result
    }

    static LeadingBlankCount(line) {
        count := 0
        while (count < StrLen(line)) {
            ch := SubStr(line, count + 1, 1)
            if (ch != " " && ch != "`t")
                break
            count += 1
        }
        return count
    }

    static EolLengthAt(text, contentEnd) {
        n := StrLen(text)
        if (contentEnd < 0 || contentEnd >= n)
            return 0
        if (SubStr(text, contentEnd + 1, 2) = "`r`n")
            return 2
        ch := SubStr(text, contentEnd + 1, 1)
        return (ch = "`r" || ch = "`n") ? 1 : 0
    }

    static FirstLineCaret(firstLineStart, firstLine) {
        return Integer(firstLineStart) + VimLineRegister.LeadingBlankCount(String(firstLine))
    }

    ; 计算 linewise p/P 的插入点、插入文本和插入后 caret。
    ;
    ; where="after" 对应 p：放在当前行下方；where="before" 对应 P：放在上方。
    ; 当当前行是没有 EOL 的 EOF 末行时，p 必须先补一个行分隔符，但不额外制造
    ; 末尾空行；其余情况直接在行边界插入“所有逻辑行 + 末尾 EOL”。
    ;
    ; ranges 可传入 NativeSelection.BuildLineRanges() 的结果，便于与生产行模型
    ; 共用；离线测试也可直接使用 NativeSelection 构造。
    static PastePlan(text, caret, where := "after", count := 1, eol := "", ranges := "") {
        if (VimLineRegister.HasLine())
            return VimLineRegister.LinePastePlan(text, caret, where, count, eol, ranges)
        if (VimLineRegister.HasCharacter())
            return VimLineRegister.CharacterPastePlan(text, caret, where, count)
        return 0
    }

    static CharacterPastePlan(text, caret, where := "after", count := 1) {
        if (!VimLineRegister.HasCharacter())
            return 0

        text := String(text)
        n := StrLen(text)
        pos := Integer(caret)
        if (pos < 0)
            pos := 0
        if (pos > n)
            pos := n

        block := VimLineRegister.RepeatedText(count)
        if (block = "")
            return 0

        ; charwise p 在光标字符之后插入，P 在光标 gap 之前插入。
        insertAt := (where = "before") ? pos : Min(n, pos + 1)
        caretAfter := insertAt + StrLen(block) - 1
        if (caretAfter < insertAt)
            caretAfter := insertAt

        return {
            kind: "char",
            insertAt: insertAt,
            block: block,
            text: SubStr(text, 1, insertAt) . block . SubStr(text, insertAt + 1),
            caret: caretAfter
        }
    }

    static LinePastePlan(text, caret, where := "after", count := 1, eol := "", ranges := "") {
        if (!VimLineRegister.HasLine())
            return 0

        text := String(text)
        n := StrLen(text)
        pos := Integer(caret)
        if (pos < 0)
            pos := 0
        if (pos > n)
            pos := n

        eol := VimLineRegister.NormalizeEol(eol != "" ? eol : VimLineRegister.DetectEol(text))
        if (!IsObject(ranges) || !ranges.HasProp("Length") || ranges.Length = 0)
            ranges := NativeSelection.BuildLineRanges(text, n)

        lineNo := NativeSelection.LineIndexAt(pos, ranges)
        current := ranges[lineNo]
        lines := VimLineRegister.RepeatedLines(count)
        joined := VimLineRegister.JoinLines(lines, eol)
        eolLen := VimLineRegister.EolLengthAt(text, current.end)

        if (where = "before") {
            insertAt := Integer(current.start)
            block := joined . eol
            firstLineStart := insertAt
        } else {
            insertAt := Integer(current.end) + eolLen
            if (eolLen > 0) {
                block := joined . eol
                firstLineStart := insertAt
            } else {
                ; EOF 无尾换行：先结束原末行，再放复制行；不追加最终 EOL。
                insertAt := Integer(current.end)
                block := eol . joined
                firstLineStart := insertAt + StrLen(eol)
            }
        }

        newText := SubStr(text, 1, insertAt) . block . SubStr(text, insertAt + 1)
        caretAfter := VimLineRegister.FirstLineCaret(firstLineStart, lines[1])

        return {
            kind: "line",
            insertAt: insertAt,
            block: block,
            text: newText,
            caret: caretAfter,
            firstLineStart: firstLineStart,
            eol: eol,
            lines: lines
        }
    }
}
