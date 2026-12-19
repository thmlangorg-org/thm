import std/os
import std/times
when defined(posix):
    import std/posix as posix
elif defined(windows):
    import std/winlean as winlean
    import std/widestrs

import ../ABI/thm_abi

{.emit: """
static inline thm_value *thm_os_tuple(thm_module *module, int count,
                                      thm_value **items) {
    return thm_tuple(module, count, (const thm_value **)items);
}
""".}
proc thmOsTuple(module: ptr ThmModule, count: cint,
                items: ptr ptr ThmValue): ptr ThmValue
    {.cdecl, importc: "thm_os_tuple", nodecl.}

{.emit: "void thmOsNimMain(void);".}
proc thmOsNimMain() {.cdecl, importc, nodecl.}

const thmLineEnding = when defined(windows): "\r\n" else: "\n"

proc checkCount(m: ptr ThmModule, args: ptr ThmArgs, name: string,
                minCount, maxCount: int): bool =
    let count = int(thmArgsCount(m, args))
    if count < minCount or (maxCount >= 0 and count > maxCount):
        let expected = if minCount == maxCount:
            $minCount
        elif maxCount < 0:
            "at least " & $minCount
        else:
            $minCount & " to " & $maxCount
        thmError(m, "TypeError", cstring(name & " expected " & expected &
            " argument(s), got " & $count))
        return false
    true

proc stringArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
               name: string): tuple[value: string, valid: bool] =
    var ok: cint = 0
    let value = thmArgString(m, args, cint(index), addr ok)
    if ok == 0:
        thmError(m, "TypeError", cstring(name & " must be a string"))
        return ("", false)
    ($value, true)

proc boolArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
             name: string): tuple[value: bool, valid: bool] =
    var ok: cint = 0
    let value = thmAsBool(m, thmArgsAt(m, args, cint(index)), addr ok)
    if ok == 0:
        thmError(m, "TypeError", cstring(name & " must be a bool"))
        return (false, false)
    (value != 0, true)

proc appendString(m: ptr ThmModule, list: ptr ThmValue,
                  value: string): bool =
    let item = thmString(m, cstring(value))
    if item == nil:
        thmError(m, "RuntimeError", "could not create string value")
        return false
    let status = thmListAppend(m, list, item)
    discard thmValueRelease(m, item)
    if status != THM_STATUS_OK:
        thmError(m, "RuntimeError", "could not append item to list")
        return false
    true

proc appendValue(m: ptr ThmModule, list, value: ptr ThmValue): bool =
    let status = thmListAppend(m, list, value)
    if status != THM_STATUS_OK:
        thmError(m, "RuntimeError", "could not append item to list")
        return false
    true

proc makeStringList(m: ptr ThmModule, values: openArray[string]): ptr ThmValue =
    result = thmList(m)
    if result == nil:
        thmError(m, "RuntimeError", "could not create list")
        return nil
    for value in values:
        if not appendString(m, result, value):
            discard thmValueRelease(m, result)
            return nil

proc getcwd(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getcwd", 0, 0): return nil
    try:
        thmString(m, cstring(getCurrentDir()))
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        return nil

proc chdir(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "chdir", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    try:
        setCurrentDir(path.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc listdir(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "listdir", 0, 1): return nil
    var path = "."
    if thmArgsCount(m, args) == 1:
        let parsed = stringArg(m, args, 0, "path")
        if not parsed.valid: return nil
        path = parsed.value
    try:
        var names: seq[string]
        for _, entry in walkDir(path, relative = true, checkDir = true):
            names.add(entry)
        makeStringList(m, names)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc mkdir(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "mkdir", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    if path.value.len == 0:
        thmError(m, "ValueError", "path must not be empty")
        return nil
    if dirExists(path.value) or fileExists(path.value):
        thmError(m, "OSError", cstring(path.value & " already exists"))
        return nil
    let parent = parentDir(path.value)
    if parent.len > 0 and not dirExists(parent):
        thmError(m, "OSError", cstring("parent directory does not exist: " & parent))
        return nil
    try:
        createDir(path.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc makedirs(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "makedirs", 1, 2): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    if path.value.len == 0:
        thmError(m, "ValueError", "path must not be empty")
        return nil
    var existOk = false
    if thmArgsCount(m, args) == 2:
        let parsed = boolArg(m, args, 1, "exist_ok")
        if not parsed.valid: return nil
        existOk = parsed.value
    if dirExists(path.value):
        if existOk: return thmNone(m)
        thmError(m, "OSError", cstring(path.value & " already exists"))
        return nil
    try:
        createDir(path.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc remove(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "remove", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    try:
        if not fileExists(path.value) and not symlinkExists(path.value):
            thmError(m, "FileNotFoundError", cstring(path.value & " does not exist"))
            return nil
        removeFile(path.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc rmdir(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "rmdir", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    try:
        when defined(posix):
            if posix.rmdir(cstring(path.value)) != 0:
                raiseOSError(osLastError(), path.value)
        elif defined(windows):
            if winlean.removeDirectoryW(newWideCString(path.value)) == 0:
                raiseOSError(osLastError(), path.value)
        else:
            var hasEntries = false
            for _ in walkDir(path.value, checkDir = true):
                hasEntries = true
                break
            if hasEntries:
                thmError(m, "OSError", cstring(path.value & " is not empty"))
                return nil
            removeDir(path.value, checkDir = true)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc rename(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "rename", 2, 2): return nil
    let source = stringArg(m, args, 0, "source")
    if not source.valid: return nil
    let destination = stringArg(m, args, 1, "destination")
    if not destination.valid: return nil
    try:
        if dirExists(source.value):
            moveDir(source.value, destination.value)
        else:
            moveFile(source.value, destination.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc replace(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "replace", 2, 2): return nil
    let source = stringArg(m, args, 0, "source")
    if not source.valid: return nil
    let destination = stringArg(m, args, 1, "destination")
    if not destination.valid: return nil
    try:
        if dirExists(source.value):
            moveDir(source.value, destination.value)
        else:
            moveFile(source.value, destination.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc exists(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "exists", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    thmBool(m, cint(fileExists(path.value) or dirExists(path.value)))

proc isfile(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "isfile", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    thmBool(m, cint(fileExists(path.value)))

proc isdir(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "isdir", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    thmBool(m, cint(dirExists(path.value)))

proc getsize(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getsize", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    try:
        thmInt(m, clonglong(getFileInfo(path.value).size))
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc chmod(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "chmod", 2, 2): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    var ok: cint = 0
    let mode = thmArgInt(m, args, 1, addr ok)
    if ok == 0:
        thmError(m, "TypeError", "mode must be an integer")
        return nil
    if mode < 0:
        thmError(m, "ValueError", "mode must be non-negative")
        return nil
    var permissions: set[FilePermission]
    if (mode and 0o400) != 0: permissions.incl(fpUserRead)
    if (mode and 0o200) != 0: permissions.incl(fpUserWrite)
    if (mode and 0o100) != 0: permissions.incl(fpUserExec)
    if (mode and 0o040) != 0: permissions.incl(fpGroupRead)
    if (mode and 0o020) != 0: permissions.incl(fpGroupWrite)
    if (mode and 0o010) != 0: permissions.incl(fpGroupExec)
    if (mode and 0o004) != 0: permissions.incl(fpOthersRead)
    if (mode and 0o002) != 0: permissions.incl(fpOthersWrite)
    if (mode and 0o001) != 0: permissions.incl(fpOthersExec)
    try:
        setFilePermissions(path.value, permissions)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc abspath(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "abspath", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    try:
        thmString(m, cstring(absolutePath(path.value)))
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc basename(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "basename", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    thmString(m, cstring(splitPath(path.value).tail))

proc dirname(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "dirname", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    thmString(m, cstring(splitPath(path.value).head))

proc normpath(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "normpath", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    var normalized = path.value
    normalizePath(normalized)
    thmString(m, cstring(normalized))

proc splitext(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "splitext", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    let parts = splitFile(path.value)
    let root = if parts.dir.len == 0: parts.name else: joinPath(parts.dir, parts.name)
    makeStringList(m, [root, parts.ext])

proc splitText(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "split_text", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    let parts = splitPath(path.value)
    let head = thmString(m, cstring(parts.head))
    if head == nil:
        thmError(m, "RuntimeError", "could not create split_text head")
        return nil
    let tail = thmString(m, cstring(parts.tail))
    if tail == nil:
        discard thmValueRelease(m, head)
        thmError(m, "RuntimeError", "could not create split_text tail")
        return nil
    var items = [head, tail]
    result = thmOsTuple(m, cint(items.len), addr items[0])
    discard thmValueRelease(m, head)
    discard thmValueRelease(m, tail)
    if result == nil:
        thmError(m, "RuntimeError", "could not create split_text result")

proc pathJoin(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "path_join", 1, -1): return nil
    let first = stringArg(m, args, 0, "path")
    if not first.valid: return nil
    var path = first.value
    for index in 1 ..< int(thmArgsCount(m, args)):
        let part = stringArg(m, args, index, "path")
        if not part.valid: return nil
        path = joinPath(path, part.value)
    thmString(m, cstring(path))

proc getenv(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getenv", 1, 2): return nil
    let key = stringArg(m, args, 0, "key")
    if not key.valid: return nil
    var defaultValue = ""
    if thmArgsCount(m, args) == 2:
        let parsed = stringArg(m, args, 1, "default")
        if not parsed.valid: return nil
        defaultValue = parsed.value
    thmString(m, cstring(getEnv(key.value, defaultValue)))

proc setenv(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "setenv", 2, 2): return nil
    let key = stringArg(m, args, 0, "key")
    if not key.valid: return nil
    let value = stringArg(m, args, 1, "value")
    if not value.valid: return nil
    try:
        putEnv(key.value, value.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc unsetenv(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "unsetenv", 1, 1): return nil
    let key = stringArg(m, args, 0, "key")
    if not key.valid: return nil
    try:
        delEnv(key.value)
        thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        nil

proc getpid(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getpid", 0, 0): return nil
    thmInt(m, clonglong(getCurrentProcessId()))

proc stat(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "stat", 1, 1): return nil
    let path = stringArg(m, args, 0, "path")
    if not path.valid: return nil
    try:
        let info = getFileInfo(path.value)
        var mode = 0
        if info.kind == pcDir:
            mode = 0o040000
        else:
            mode = 0o100000
        if fpUserRead in info.permissions: mode = mode or 0o400
        if fpUserWrite in info.permissions: mode = mode or 0o200
        if fpUserExec in info.permissions: mode = mode or 0o100
        if fpGroupRead in info.permissions: mode = mode or 0o040
        if fpGroupWrite in info.permissions: mode = mode or 0o020
        if fpGroupExec in info.permissions: mode = mode or 0o010
        if fpOthersRead in info.permissions: mode = mode or 0o004
        if fpOthersWrite in info.permissions: mode = mode or 0o002
        if fpOthersExec in info.permissions: mode = mode or 0o001

        result = thmDict(m)
        if result == nil:
            thmError(m, "RuntimeError", "could not create stat result")
            return nil
        template addIntField(key: string, value: int64) =
            block:
                let dictKey = thmString(m, cstring(key))
                let dictValue = thmInt(m, clonglong(value))
                if dictKey == nil or dictValue == nil:
                    if dictKey != nil: discard thmValueRelease(m, dictKey)
                    if dictValue != nil: discard thmValueRelease(m, dictValue)
                    thmError(m, "RuntimeError", "could not create stat field")
                    discard thmValueRelease(m, result)
                    return nil
                let status = thmDictSet(m, result, dictKey, dictValue)
                discard thmValueRelease(m, dictKey)
                discard thmValueRelease(m, dictValue)
                if status != THM_STATUS_OK:
                    thmError(m, "RuntimeError", "could not set stat field")
                    discard thmValueRelease(m, result)
                    return nil
        addIntField("st_mode", int64(mode))
        addIntField("st_size", int64(info.size))
        addIntField("st_atime", info.lastAccessTime.toUnix())
        addIntField("st_mtime", info.lastWriteTime.toUnix())
        addIntField("st_ctime", info.creationTime.toUnix())
        return result
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        if result != nil: discard thmValueRelease(m, result)
        return nil

proc walk(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "walk", 0, 1): return nil
    var start = "."
    if thmArgsCount(m, args) == 1:
        let path = stringArg(m, args, 0, "path")
        if not path.valid: return nil
        start = path.value
    var resultList: ptr ThmValue = nil
    try:
        resultList = thmList(m)
        if resultList == nil:
            thmError(m, "RuntimeError", "could not create walk result")
            return nil
        var pending = @[start]
        while pending.len > 0:
            let root = pending.pop()
            var directories, files: seq[string]
            for kind, entry in walkDir(root, relative = true, checkDir = true):
                if kind == pcDir or kind == pcLinkToDir:
                    directories.add(entry)
                    if kind == pcDir:
                        pending.add(joinPath(root, entry))
                else:
                    files.add(entry)
            let dirsValue = makeStringList(m, directories)
            let filesValue = makeStringList(m, files)
            if dirsValue == nil or filesValue == nil:
                if dirsValue != nil: discard thmValueRelease(m, dirsValue)
                if filesValue != nil: discard thmValueRelease(m, filesValue)
                discard thmValueRelease(m, resultList)
                thmError(m, "RuntimeError", "could not create walk entry")
                return nil
            let entry = thmList(m)
            if entry == nil:
                discard thmValueRelease(m, dirsValue)
                discard thmValueRelease(m, filesValue)
                discard thmValueRelease(m, resultList)
                thmError(m, "RuntimeError", "could not create walk entry")
                return nil
            let appended = appendString(m, entry, root) and
                appendValue(m, entry, dirsValue) and
                appendValue(m, entry, filesValue)
            discard thmValueRelease(m, dirsValue)
            discard thmValueRelease(m, filesValue)
            if not appended or not appendValue(m, resultList, entry):
                discard thmValueRelease(m, entry)
                discard thmValueRelease(m, resultList)
                thmError(m, "RuntimeError", "could not append walk entry")
                return nil
            discard thmValueRelease(m, entry)
        result = resultList
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        if resultList != nil: discard thmValueRelease(m, resultList)
        result = nil
        return nil

proc thmModuleInit(module: ptr ThmModule): cint
    {.exportc: "thm_module_init", cdecl, dynlib.} =
    thmOsNimMain()
    thmExport(module, "name",
        thmString(module, cstring(if defined(windows): "nt" else: "posix")))
    thmExport(module, "sep", thmString(module, cstring($DirSep)))
    thmExport(module, "pathsep", thmString(module, cstring($PathSep)))
    thmExport(module, "curdir", thmString(module, cstring($CurDir)))
    thmExport(module, "pardir", thmString(module, cstring($ParDir)))
    thmExport(module, "linesep", thmString(module, cstring(thmLineEnding)))

    thmFunction(module, "getcwd", getcwd, 0, 0)
    thmFunction(module, "chdir", chdir, 1, 1)
    thmFunction(module, "listdir", listdir, 0, 1)
    thmFunction(module, "mkdir", mkdir, 1, 1)
    thmFunction(module, "makedirs", makedirs, 1, 2)
    thmFunction(module, "remove", remove, 1, 1)
    thmFunction(module, "unlink", remove, 1, 1)
    thmFunction(module, "rmdir", rmdir, 1, 1)
    thmFunction(module, "rename", rename, 2, 2)
    thmFunction(module, "replace", replace, 2, 2)
    thmFunction(module, "exists", exists, 1, 1)
    thmFunction(module, "isfile", isfile, 1, 1)
    thmFunction(module, "isdir", isdir, 1, 1)
    thmFunction(module, "getsize", getsize, 1, 1)
    thmFunction(module, "chmod", chmod, 2, 2)
    thmFunction(module, "stat", stat, 1, 1)
    thmFunction(module, "walk", walk, 0, 1)
    thmFunction(module, "abspath", abspath, 1, 1)
    thmFunction(module, "basename", basename, 1, 1)
    thmFunction(module, "dirname", dirname, 1, 1)
    thmFunction(module, "normpath", normpath, 1, 1)
    thmFunction(module, "splitext", splitext, 1, 1)
    thmFunction(module, "split_text", splitText, 1, 1)
    thmFunction(module, "join", pathJoin, 1, -1)
    thmFunction(module, "path_exists", exists, 1, 1)
    thmFunction(module, "path_isfile", isfile, 1, 1)
    thmFunction(module, "path_isdir", isdir, 1, 1)
    thmFunction(module, "path_getsize", getsize, 1, 1)
    thmFunction(module, "path_abspath", abspath, 1, 1)
    thmFunction(module, "path_basename", basename, 1, 1)
    thmFunction(module, "path_dirname", dirname, 1, 1)
    thmFunction(module, "path_normpath", normpath, 1, 1)
    thmFunction(module, "path_splitext", splitext, 1, 1)
    thmFunction(module, "path_join", pathJoin, 1, -1)
    thmFunction(module, "getenv", getenv, 1, 2)
    thmFunction(module, "setenv", setenv, 2, 2)
    thmFunction(module, "putenv", setenv, 2, 2)
    thmFunction(module, "unsetenv", unsetenv, 1, 1)
    thmFunction(module, "getpid", getpid, 0, 0)
    0
