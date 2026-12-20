#Requires AutoHotkey v2.0
#SingleInstance Force

; Alt + Shift + T -> warm DevWS coordinator launch (local IPC)
; Registered with the OS via RegisterHotKey so the hotkey is still delivered
; when an elevated window (for example an elevated Windows Terminal/OpenCode
; session) is foreground; a low-level AHK hook is blocked by UIPI there.

; --- DevWS warm coordinator client (managed; do not edit) ------------------
global DevWSCoordinatorPipe := "DevWS.Coordinator.v1"
global DevWSCoordinatorProtocol := 2
global DevWSCoordinatorScript := EnvGet("LOCALAPPDATA") "\DevWS\app\coordinator.ps1"
global DevWSAppScript := EnvGet("LOCALAPPDATA") '\DevWS\app\ws.ps1'
global DevWSHotkeyDiagnosticPath := EnvGet("LOCALAPPDATA") "\DevWS\state\hotkey-diagnostics.log"
global DevWSMaxDiagnosticBytes := 16384
global DevWSAdmissionTimeoutMs := 5000
global DevWSFinalTimeoutMs := 30000
global DevWSRecoveryWindowMs := 6000
global DevWSHotkeyEntries := Map()
global DevWSNextHotkeyId := 100
global DevWSDefaultHotkeyId := 0

DevWSLaunchWorkspace(setId := "") {
    started := A_TickCount
    requestId := "unavailable"

    try {
        requestId := DevWSNewRequestId()
        result := DevWSLaunchWithRecovery(requestId, setId)
        elapsed := A_TickCount - started

        DevWSWriteDiagnostic(result.Outcome, requestId, result.SetId, elapsed, result.Detail)

        if (result.Outcome != "completed" && result.Outcome != "fallback-cli-completed")
            DevWSNotifyFailure(result.Outcome, result.Detail)
    } catch as e {
        ; No hotkey failure may be silent, even if the client itself faults.
        elapsed := A_TickCount - started
        detail := "Hotkey client error: " . e.Message
        DevWSWriteDiagnostic("hotkey-error", requestId, setId, elapsed, detail)
        DevWSNotifyFailure("hotkey-error", detail)
    }
}

DevWSLaunchWithRecovery(requestId, setId := "") {
    result := DevWSRequestCoordinatorLaunch(requestId, setId)

    if (result.Outcome = "incompatible" && result.LegacyV1) {
        ; A pre-protocol-v2 coordinator rejected the request before any side
        ; effect. Stop only that known v1 host, then retry the same requestId
        ; against fresh code after its pipe disappears.
        DevWSLegacyV1Shutdown()
        if (!DevWSWaitCoordinatorUnavailable(2000))
            return DevWSRunCliFallback(requestId, setId, result.Detail)
        result := {Outcome: "restart-required", SetId: setId, Detail: result.Detail, LegacyV1: true}
    }

    if (result.Outcome = "incompatible")
        return DevWSRunCliFallback(requestId, setId, result.Detail)

    if (result.Outcome != "unavailable" && result.Outcome != "restart-required")
        return result

    if (result.Outcome = "restart-required") {
        if (!DevWSWaitCoordinatorUnavailable(2000)) {
            ; Old host did not exit; do not retry against it. The canonical
            ; CLI execution path is safe because this request was not admitted.
            return DevWSRunCliFallback(requestId, setId, result.Detail)
        }
        Sleep 100
    }

    if (!DevWSStartCoordinatorOnce())
        return DevWSRunCliFallback(requestId, setId, result.Detail)

    deadline := A_TickCount + DevWSRecoveryWindowMs

    while (A_TickCount < deadline) {
        Sleep 100
        attempt := DevWSRequestCoordinatorLaunch(requestId, setId)

        if (attempt.Outcome != "unavailable" && attempt.Outcome != "restart-required")
            return attempt

        if (attempt.Outcome = "restart-required") {
            if (DevWSWaitCoordinatorUnavailable(2000)) {
                Sleep 100
                DevWSStartCoordinatorOnce()
            }
        }
    }

    return DevWSRunCliFallback(requestId, setId, result.Detail)
}

DevWSRunCliFallback(requestId, setId, reason) {
    command := 'pwsh.exe -NoLogo -NoProfile -WindowStyle Hidden -File "' . DevWSAppScript . '" launch'
    if (setId != "")
        command .= " " . setId

    try
        exitCode := RunWait(command, , "Hide")
    catch as e
        return {Outcome: "fallback-cli-failed", SetId: setId, Detail: "Coordinator unavailable (" . reason . "); CLI fallback could not start: " . e.Message}

    if (exitCode = 0)
        return {Outcome: "fallback-cli-completed", SetId: setId, Detail: "Coordinator unavailable (" . reason . "); restored through the canonical CLI fallback."}

    return {Outcome: "fallback-cli-failed", SetId: setId, Detail: "Coordinator unavailable (" . reason . "); CLI fallback exited with code " . exitCode . ". Run 'ws launch' for details."}
}

DevWSRequestCoordinatorLaunch(requestId, setId := "") {
    h := DevWSOpenPipe(600)

    if (!h) {
        err := A_LastError
        if (err = 231)
            return {Outcome: "busy", SetId: setId, Detail: "The DevWS coordinator is busy with another launch; this request was not sent and was not retried.", LegacyV1: false}
        return {Outcome: "unavailable", SetId: setId, Detail: "The DevWS coordinator pipe is unavailable (win32 " . err . ").", LegacyV1: false}
    }

    request := '{"version":' . DevWSCoordinatorProtocol . ',"command":"launch","requestId":"' . DevWSJsonEscape(requestId) . '"'
    if (setId != "")
        request .= ',"setId":"' . DevWSJsonEscape(setId) . '"'
    request .= "}`n"

    written := DevWSPipeWrite(h, request)

    if (!written.Ok || written.Written != written.Total) {
        DllCall("CloseHandle", "Ptr", h)
        if (written.Written > 0)
            return {Outcome: "uncertain", SetId: setId, Detail: "The launch request may have been partially transmitted; the outcome is unknown and it was not retried.", LegacyV1: false}
        return {Outcome: "unavailable", SetId: setId, Detail: "The launch request could not be written to the coordinator pipe.", LegacyV1: false}
    }

    pending := ""
    deadline := A_TickCount + DevWSAdmissionTimeoutMs
    admitted := false
    lastLine := ""

    while (true) {
        frame := DevWSPipeReadFrame(h, deadline, &pending)

        if (frame.Kind = "timeout") {
            DllCall("CloseHandle", "Ptr", h)
            if (admitted)
                return {Outcome: "accepted-uncertain", SetId: setId, Detail: "The coordinator accepted the launch but did not report completion within " . DevWSFinalTimeoutMs . " ms; the launch may still be running and was not retried.", LegacyV1: false}
            return {Outcome: "uncertain", SetId: setId, Detail: "The coordinator did not answer within " . DevWSAdmissionTimeoutMs . " ms; the outcome is unknown and the request was not retried.", LegacyV1: false}
        }

        if (frame.Kind = "closed") {
            DllCall("CloseHandle", "Ptr", h)
            if (admitted)
                return {Outcome: "accepted-uncertain", SetId: setId, Detail: "The coordinator connection closed after admission before completion; the launch may have taken effect and was not retried.", LegacyV1: false}
            return {Outcome: "uncertain", SetId: setId, Detail: "The coordinator connection closed before admission (win32 " . frame.Error . "); the outcome is unknown and the request was not retried.", LegacyV1: false}
        }

        line := frame.Line
        if (line = "")
            continue
        lastLine := line

        okVal := DevWSJsonBool(line, "ok")
        versionVal := DevWSJsonInt(line, "version")
        status := DevWSJsonStringValue(line, "status")
        errorText := DevWSJsonStringValue(line, "error")
        messageText := DevWSJsonStringValue(line, "message")
        responseSet := DevWSJsonStringValue(line, "setId")

        if (responseSet != "")
            setId := responseSet

        if (status = "accepted" && okVal = 1) {
            if (!admitted) {
                admitted := true
                deadline := A_TickCount + DevWSFinalTimeoutMs
            }
            continue
        }

        if (status = "completed" && okVal = 1) {
            DllCall("CloseHandle", "Ptr", h)
            return {Outcome: "completed", SetId: setId, Detail: "", LegacyV1: false}
        }

        if (status = "failed") {
            DllCall("CloseHandle", "Ptr", h)
            detail := messageText != "" ? messageText : "workspace launch failed"
            return {Outcome: "failed", SetId: setId, Detail: detail, LegacyV1: false}
        }

        if (status = "partial") {
            DllCall("CloseHandle", "Ptr", h)
            detail := messageText != "" ? messageText : "workspace launch partially restored"
            return {Outcome: "partial", SetId: setId, Detail: detail, LegacyV1: false}
        }

        if (status = "rejected") {
            DllCall("CloseHandle", "Ptr", h)
            detail := errorText != "" ? errorText : (messageText != "" ? messageText : "workspace launch was rejected")
            return {Outcome: "rejected", SetId: setId, Detail: detail, LegacyV1: false}
        }

        if (status = "restart-required" || errorText = "restart-required") {
            DllCall("CloseHandle", "Ptr", h)
            if (admitted)
                return {Outcome: "accepted-uncertain", SetId: setId, Detail: "The coordinator requested a restart after admission; the outcome is unknown and the request was not retried.", LegacyV1: false}
            return {Outcome: "restart-required", SetId: setId, Detail: "The installed coordinator code changed; restarting the coordinator.", LegacyV1: false}
        }

        if (okVal = 0) {
            DllCall("CloseHandle", "Ptr", h)
            if (admitted) {
                detail := messageText != "" ? messageText : (errorText != "" ? errorText : line)
                return {Outcome: "accepted-uncertain", SetId: setId, Detail: "The coordinator reported an error after admission: " . detail, LegacyV1: false}
            }
            if (versionVal = 1 || InStr(line, '"version":1') || InStr(errorText, "protocol"))
                return {Outcome: "incompatible", SetId: setId, Detail: errorText != "" ? errorText : line, LegacyV1: true}
            return {Outcome: "rejected", SetId: setId, Detail: errorText != "" ? errorText : line, LegacyV1: false}
        }

        DllCall("CloseHandle", "Ptr", h)
        if (admitted)
            return {Outcome: "accepted-uncertain", SetId: setId, Detail: "The coordinator sent an unrecognized completion frame: " . lastLine, LegacyV1: false}
        return {Outcome: "uncertain", SetId: setId, Detail: "The coordinator sent an unrecognized response: " . lastLine, LegacyV1: false}
    }
}

DevWSStartCoordinatorOnce() {
    global DevWSCoordinatorScript

    if (!FileExist(DevWSCoordinatorScript))
        return false

    if (DevWSCoordinatorProbe())
        return true

    try
        Run('pwsh.exe -NoLogo -NoProfile -WindowStyle Hidden -File "' . DevWSCoordinatorScript . '"', , "Hide")
    catch
        return false

    return true
}

DevWSLegacyV1Shutdown() {
    h := DevWSOpenPipe(300)
    if (!h)
        return false

    try {
        DevWSPipeWrite(h, '{"version":1,"command":"shutdown"}' . "`n")
        pending := ""
        DevWSPipeReadFrame(h, A_TickCount + 1500, &pending)
    } catch {
    }

    DllCall("CloseHandle", "Ptr", h)
    return true
}

DevWSWaitCoordinatorUnavailable(timeoutMs) {
    deadline := A_TickCount + timeoutMs
    while (A_TickCount < deadline) {
        if (!DevWSCoordinatorProbe())
            return true
        Sleep 50
    }
    return !DevWSCoordinatorProbe()
}

DevWSCoordinatorProbe() {
    global DevWSCoordinatorPipe

    h := DllCall("CreateFile", "Str", "\\.\pipe\" . DevWSCoordinatorPipe, "UInt", 0xC0000000, "UInt", 3, "Ptr", 0, "UInt", 3, "UInt", 0, "Ptr", 0, "Ptr")
    if (h != -1 && h != 0) {
        DllCall("CloseHandle", "Ptr", h)
        return true
    }
    return (A_LastError = 231)
}

DevWSOpenPipe(timeoutMs) {
    global DevWSCoordinatorPipe

    deadline := A_TickCount + timeoutMs
    loop {
        h := DllCall("CreateFile", "Str", "\\.\pipe\" . DevWSCoordinatorPipe, "UInt", 0xC0000000, "UInt", 3, "Ptr", 0, "UInt", 3, "UInt", 0, "Ptr", 0, "Ptr")
        if (h != -1 && h != 0)
            return h

        err := A_LastError
        if (err != 231 || A_TickCount >= deadline)
            return 0

        Sleep 50
    }
}

DevWSPipeWrite(h, text) {
    size := StrPut(text, "UTF-8")
    buf := Buffer(size, 0)
    StrPut(text, buf, "UTF-8")
    written := 0
    ok := DllCall("WriteFile", "Ptr", h, "Ptr", buf, "UInt", size - 1, "UInt*", &written, "Ptr", 0)
    return {Ok: ok, Written: written, Total: size - 1}
}

DevWSPipeReadFrame(h, deadline, &pending) {
    loop {
        if (pending != "") {
            nl := InStr(pending, "`n")
            if (nl) {
                line := SubStr(pending, 1, nl - 1)
                pending := SubStr(pending, nl + 1)
                return {Kind: "line", Line: Trim(line, "`r"), Error: 0}
            }
        }

        if (A_TickCount >= deadline)
            return {Kind: "timeout", Line: "", Error: 0}

        avail := 0
        if !DllCall("PeekNamedPipe", "Ptr", h, "Ptr", 0, "UInt", 0, "Ptr", 0, "UInt*", &avail, "Ptr", 0)
            return {Kind: "closed", Line: "", Error: A_LastError}

        if (avail > 0) {
            rbuf := Buffer(4096, 0)
            read := 0
            if !DllCall("ReadFile", "Ptr", h, "Ptr", rbuf, "UInt", rbuf.Size, "UInt*", &read, "Ptr", 0)
                return {Kind: "closed", Line: "", Error: A_LastError}
            if (read <= 0)
                return {Kind: "closed", Line: "", Error: 0}
            pending .= StrGet(rbuf, read, "UTF-8")
            continue
        }

        Sleep 10
    }
}

DevWSNewRequestId() {
    static sequence := 0
    sequence += 1
    return A_NowUTC . "-" . DllCall("GetCurrentProcessId", "UInt") . "-" . sequence . "-" . Random(100000, 999999)
}

DevWSJsonBool(text, name) {
    if RegExMatch(text, '"' . name . '"\s*:\s*(true|false)', &m)
        return m[1] = "true" ? 1 : 0
    return -1
}

DevWSJsonInt(text, name) {
    if RegExMatch(text, '"' . name . '"\s*:\s*(-?\d+)', &m)
        return Integer(m[1])
    return ""
}

DevWSJsonStringValue(text, name) {
    if RegExMatch(text, '"' . name . '"\s*:\s*"((?:[^"\\]|\\.)*)"', &m)
        return DevWSJsonUnescape(m[1])
    return ""
}

DevWSJsonEscape(value) {
    s := StrReplace(value, '\', '\\')
    s := StrReplace(s, '"', '\"')
    s := StrReplace(s, "`n", '\n')
    s := StrReplace(s, "`r", '\r')
    return s
}

DevWSJsonUnescape(value) {
    out := ""
    i := 1
    len := StrLen(value)
    while (i <= len) {
        ch := SubStr(value, i, 1)
        if (ch = "\" && i < len) {
            next := SubStr(value, i + 1, 1)
            if (next = "n") {
                out .= "`n"
                i += 2
                continue
            }
            if (next = "r") {
                out .= "`r"
                i += 2
                continue
            }
            if (next = "t") {
                out .= "`t"
                i += 2
                continue
            }
            out .= next
            i += 2
            continue
        }
        out .= ch
        i += 1
    }
    return out
}

DevWSSanitize(value, limit := 400) {
    text := StrReplace(StrReplace(StrReplace(value, "`r", " "), "`n", " "), "`t", " ")
    if (StrLen(text) > limit)
        text := SubStr(text, 1, limit) . "..."
    return text
}

DevWSWriteDiagnostic(outcome, requestId, setId, elapsedMs, detail) {
    global DevWSHotkeyDiagnosticPath, DevWSMaxDiagnosticBytes

    try {
        stateDir := RegExReplace(DevWSHotkeyDiagnosticPath, "\\[^\\]+$", "")
        if (stateDir != "" && !DirExist(stateDir))
            DirCreate(stateDir)

        line := FormatTime(, "yyyy-MM-ddTHH:mm:ss") . " source=hotkey request=" . DevWSSanitize(requestId, 80) . " outcome=" . outcome
        if (setId != "")
            line .= " set=" . DevWSSanitize(setId, 80)
        if (elapsedMs >= 0)
            line .= " elapsedMs=" . elapsedMs
        if (detail != "")
            line .= " detail=" . DevWSSanitize(detail, 400)
        line .= "`r`n"

        if FileExist(DevWSHotkeyDiagnosticPath) {
            f := FileOpen(DevWSHotkeyDiagnosticPath, "r")
            size := f.Length
            f.Close()
            if (size + StrPut(line, "UTF-8") > DevWSMaxDiagnosticBytes) {
                content := FileRead(DevWSHotkeyDiagnosticPath, "UTF-8")
                keep := DevWSMaxDiagnosticBytes - StrPut(line, "UTF-8") - 64
                if (keep < 1)
                    keep := 1
                tail := SubStr(content, Max(1, StrLen(content) - keep + 1))
                nl := InStr(tail, "`n")
                if (nl)
                    tail := SubStr(tail, nl + 1)
                fw := FileOpen(DevWSHotkeyDiagnosticPath, "w", "UTF-8-RAW")
                fw.Write(tail)
                fw.Close()
            }
        }

        FileAppend(line, DevWSHotkeyDiagnosticPath, "UTF-8-RAW")
    } catch {
    }
}

DevWSNotifyFailure(outcome, detail) {
    text := (outcome = "partial") ? "DevWS hotkey launch partially restored" : "DevWS hotkey launch " . outcome
    if (detail != "")
        text .= ": " . DevWSSanitize(detail, 240)
    try TrayTip(text, "DevWS")
    catch {
    }
}

DevWSRegisterSystemHotkey(ahkKey, kind, value := "") {
    global DevWSHotkeyEntries, DevWSNextHotkeyId, DevWSDefaultHotkeyId

    mods := 0
    key := ""
    i := 1

    while (i <= StrLen(ahkKey)) {
        ch := SubStr(ahkKey, i, 1)
        if (ch = "^")
            mods := mods | 2
        else if (ch = "!")
            mods := mods | 1
        else if (ch = "+")
            mods := mods | 4
        else if (ch = "#")
            mods := mods | 8
        else
            key .= ch
        i += 1
    }

    if (key = "" || mods = 0)
        return false

    vk := GetKeyVK(key)
    if (vk = 0)
        return false

    id := DevWSNextHotkeyId
    DevWSNextHotkeyId += 1

    if !DllCall("RegisterHotKey", "Ptr", 0, "Int", id, "UInt", (mods | 0x4000), "UInt", vk, "Int")
        return false

    DevWSHotkeyEntries[id] := {kind: kind, value: value}
    if (kind = "default")
        DevWSDefaultHotkeyId := id
    return true
}

DevWSSetDefaultHotkey(ahkKey) {
    global DevWSDefaultHotkeyId, DevWSHotkeyEntries

    oldId := DevWSDefaultHotkeyId
    if (oldId != 0) {
        DllCall("UnregisterHotKey", "Ptr", 0, "Int", oldId)
        if DevWSHotkeyEntries.Has(oldId)
            DevWSHotkeyEntries.Delete(oldId)
        DevWSDefaultHotkeyId := 0
    }

    if (!DevWSRegisterSystemHotkey(ahkKey, "default", "")) {
        DevWSWriteDiagnostic("hotkey-register-failed", "", "", -1, "Default hotkey '" . ahkKey . "' could not be registered")
        DevWSNotifyFailure("hotkey-register-failed", "Default hotkey '" . ahkKey . "' could not be registered")
        DevWSRegisterSystemHotkey("!+t", "default", "")
    }
}

DevWSRegisterSetHotkey(ahkKey, setId) {
    if (!DevWSRegisterSystemHotkey(ahkKey, "set", setId)) {
        DevWSWriteDiagnostic("hotkey-register-failed", "", setId, -1, "Hotkey '" . ahkKey . "' could not be registered")
        DevWSNotifyFailure("hotkey-register-failed", "Hotkey '" . ahkKey . "' could not be registered")
    }
}

DevWSOnHotkey(wParam, lParam, msg, hwnd) {
    global DevWSHotkeyEntries

    if !DevWSHotkeyEntries.Has(wParam)
        return

    entry := DevWSHotkeyEntries[wParam]

    if (entry.kind = "default")
        DevWSLaunchWorkspace()
    else if (entry.kind = "set")
        DevWSLaunchWorkspace(entry.value)
}

DevWSInitializeHotkeys() {
    Persistent()
    OnMessage(0x0312, DevWSOnHotkey, 4)

    if (!DevWSRegisterSystemHotkey("!+t", "default", "")) {
        DevWSWriteDiagnostic("hotkey-register-failed", "", "", -1, "Alt+Shift+T could not be registered (win32 " . A_LastError . ")")
        DevWSNotifyFailure("hotkey-register-failed", "Alt+Shift+T could not be registered")
    }

    ; Ensure the warm coordinator is running once at login (idempotent; hidden).
    if (!DevWSCoordinatorProbe())
        DevWSStartCoordinatorOnce()
}

DevWSInitializeHotkeys()

; Additional set launch hotkeys (generated derived state; safe to be absent)
#Include "*i %LOCALAPPDATA%\DevWS\state\hotkeys\bindings.ahk"
