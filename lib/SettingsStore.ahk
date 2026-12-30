; ============================================================
; lib/SettingsStore.ahk —— 设置台关键配置的原子写与事务回滚
;
; 只处理本地文本/INI 文件的持久化机制，不理解键位、热字串或 Stats 业务。
; 多文件事务采用“保存前字节备份 → 执行写入 → 成功清理/失败回滚”；
; 单文件文本替换采用同目录临时文件 + MoveFileExW 覆盖，避免写一半留下正式文件。
; ============================================================

class SettingsStore {
    static MoveFileReplaceExisting := 0x1
    static MoveFileWriteThrough := 0x8

    ; 备份一组已存在或可能新建的文件。返回事务对象供 Commit/Rollback 使用。
    static Begin(files, backupDir := "") {
        ; 仅清理本次调用新建的备份目录；调用方预先提供的目录可能含其他材料。
        dirExisted := (backupDir != "" && DirExist(backupDir))
        try {
            items := []
            for f in files {
                if (f = "")
                    continue
                existed := FileExist(f) ? true : false
                attrs := ""
                if (existed)
                    try attrs := FileGetAttrib(f)
                item := {Original: f, Existed: existed, Backup: "", Attrs: attrs}
                if (existed) {
                    if (backupDir = "")
                        backupDir := SettingsStore.DefaultBackupDir()
                    DirCreate(backupDir)
                    item.Backup := backupDir "\file-" items.Length + 1 ".bak"
                    FileCopy(f, item.Backup, true)
                }
                items.Push(item)
            }

            if (!items.Length)
                throw Error("SettingsStore.Begin：没有需要保护的文件")

            if (backupDir = "")
                backupDir := SettingsStore.DefaultBackupDir()
            DirCreate(backupDir)

            tx := {Dir: backupDir, Items: items, Committed: false}
            try SettingsStore.WriteManifest(tx)
            return tx
        } catch as beginError {
            if (!dirExisted && backupDir != "")
                try SettingsStore.DeleteBackupDir(backupDir)
            throw beginError
        }
    }

    static DefaultBackupDir() {
        stamp := FormatTime(A_Now, "yyyyMMdd-HHmmss") "-" A_TickCount
        return Paths.Data("settings-backups") "\" stamp
    }

    static ManifestFile(tx) {
        return tx.Dir "\manifest.ini"
    }

    static ManifestText(tx) {
        eol := "`r`n"
        text := "[Transaction]" eol
            . "Created=" FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss") eol
            . "BackupDir=" tx.Dir eol
        for index, item in tx.Items {
            text .= eol "[file-" index "]" eol
                . "Original=" item.Original eol
                . "Backup=" item.Backup eol
                . "Existed=" (item.Existed ? "1" : "0") eol
        }
        return text
    }

    ; 进程退出后仍可按 manifest 把 file-N.bak 对应回原始配置路径。
    ; 一次性原子替换，避免逐键 IniWrite 在磁盘满/杀软占用时留下半份映射。
    static WriteManifest(tx) {
        manifest := SettingsStore.ManifestFile(tx)
        SettingsStore.WriteTextAtomic(manifest, SettingsStore.ManifestText(tx), "UTF-8")
        return manifest
    }

    ; 自动回滚失败时在保留目录中留下人工恢复说明；调用方仍负责弹窗/日志。
    static WriteRecoveryNotice(tx, originalError, rollbackError) {
        path := tx.Dir "\RECOVERY.txt"
        text := "设置台保存失败，且自动回滚未完成。`r`n"
            . "时间：" FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss") "`r`n"
            . "原始写入错误：" originalError "`r`n"
            . "回滚错误：" rollbackError "`r`n`r`n"
            . "文件映射见同目录 manifest.ini；下列 Backup 为保存前字节副本。`r`n`r`n"
        for index, item in tx.Items {
            text .= "[" index "] " item.Original "`r`n"
            if (item.Existed)
                text .= "    备份：" item.Backup "`r`n"
            else
                text .= "    该文件为本次保存新建，事务前不存在。`r`n"
        }
        SettingsStore.WriteTextAtomic(path, text, "UTF-8")
        return path
    }

    ; UTF-8 默认带 BOM，保持设置台旧 FileAppend(path, "UTF-8") 行为；
    ; 需要无 BOM 时显式传 "UTF-8-RAW"。
    static WriteTextAtomic(path, text, encoding := "UTF-8") {
        parent := SettingsStore.ParentDir(path)
        if (parent != "")
            DirCreate(parent)

        pid := DllCall("GetCurrentProcessId", "UInt")
        tmp := path ".tmp-" pid "-" A_TickCount
        file := 0
        try {
            file := FileOpen(tmp, "w", encoding)
            file.Write(text)
            file.Close()
            file := 0
        } catch as e {
            if (file)
                try file.Close()
            try FileDelete(tmp)
            throw Error("写入临时文件失败：" path "；" e.Message)
        }

        ok := DllCall("MoveFileExW"
            , "WStr", tmp
            , "WStr", path
            , "UInt", SettingsStore.MoveFileReplaceExisting
                     | SettingsStore.MoveFileWriteThrough
            , "Int")
        if (!ok) {
            winErr := A_LastError
            try FileDelete(tmp)
            throw Error("原子替换正式文件失败：" path "（Win32 错误 " winErr "）")
        }
        return true
    }

    static ParentDir(path) {
        p := RegExReplace(path, "[\\/][^\\/]*$", "")
        return (p = path) ? "" : p
    }

    static ClearProtectedAttribs(path) {
        if (!FileExist(path))
            return
        for letter in ["R", "H", "S"]
            try FileSetAttrib("-" letter, path)
    }

    static RestoreProtectedAttribs(path, attrs) {
        if (attrs = "")
            return
        for letter in ["R", "H", "S"] {
            if (InStr(attrs, letter))
                try FileSetAttrib("+" letter, path)
        }
    }

    ; FileCopy 可能把源文件的只读属性带到 .bak；递归删除前先解除保护属性。
    static DeleteBackupDir(dir) {
        if (dir = "" || !DirExist(dir))
            return true
        try {
            Loop Files, dir "\*", "FR" {
                for letter in ["R", "H", "S"]
                    try FileSetAttrib("-" letter, A_LoopFileFullPath)
            }
        }
        DirDelete(dir, true)
        return true
    }

    static Rollback(tx) {
        ; 多文件事务中单项失败不能中断后续恢复：尽量把所有文件都带回事务前状态，
        ; 最后聚合错误，由 Run() 保留备份目录并写 RECOVERY.txt。
        errors := []
        for index, item in tx.Items {
            try {
                oldAttrs := item.HasProp("Attrs") ? item.Attrs : ""
                if (item.Existed) {
                    if (!item.Backup || !FileExist(item.Backup))
                        throw Error("回滚备份缺失：" item.Original)
                    SettingsStore.ClearProtectedAttribs(item.Original)
                    try {
                        FileCopy(item.Backup, item.Original, true)
                    } finally {
                        SettingsStore.RestoreProtectedAttribs(item.Original, oldAttrs)
                    }
                } else if (FileExist(item.Original)) {
                    SettingsStore.ClearProtectedAttribs(item.Original)
                    try {
                        FileDelete(item.Original)
                    } catch as deleteError {
                        SettingsStore.RestoreProtectedAttribs(item.Original, oldAttrs)
                        throw deleteError
                    }
                }
            } catch as e {
                errors.Push("[" index "] " item.Original "：" e.Message)
            }
        }

        if (errors.Length) {
            detail := ""
            for i, message in errors
                detail .= (i = 1 ? "" : "`n") message
            throw Error("部分配置回滚失败：`n" detail)
        }
        return true
    }

    ; 写入全部成功后清理本次备份。清理失败不影响已提交配置。
    static Commit(tx) {
        tx.Committed := true
        try SettingsStore.DeleteBackupDir(tx.Dir)
        return true
    }

    ; 执行一组关键写入。writeFn 抛错时尽量恢复 Begin 前的文件字节。
    ; 返回 {Ok, Error, RollbackError, BackupDir}，不弹 GUI、不 Reload。
    static Run(files, writeFn, backupDir := "") {
        tx := ""
        try {
            tx := SettingsStore.Begin(files, backupDir)
            writeFn()
            SettingsStore.Commit(tx)
            return {Ok: true, Error: "", RollbackError: "", BackupDir: ""}
        } catch as e {
            originalError := e.Message
            rollbackError := ""
            backupDir := ""

            if (tx != "") {
                backupDir := tx.Dir
                rollbackSucceeded := false
                try {
                    SettingsStore.Rollback(tx)
                    rollbackSucceeded := true
                } catch as re {
                    rollbackError := re.Message
                }

                if (rollbackSucceeded) {
                    ; 备份目录清理失败不等于文件回滚失败；保留目录供人工清理，
                    ; 但不要把它误报成 RollbackError。
                    try SettingsStore.DeleteBackupDir(tx.Dir)
                    if (!DirExist(tx.Dir))
                        backupDir := ""
                } else {
                    try SettingsStore.WriteRecoveryNotice(tx, originalError, rollbackError)
                }
            }

            return {
                Ok: false
                , Error: originalError
                , RollbackError: rollbackError
                , BackupDir: backupDir
            }
        }
    }
}
