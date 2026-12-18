import ../ABI/thm_abi

import os


proc read_file(m: ptr ThmModule,args: ptr ThmArgs): ptr ThmValue {.cdecl.}=

    if thmArgsCount(m,args) < 1  :
        thmError(m,"ValueError","read_file expected 1 argument but 0 given")
        return nil
    if thmArgsCount(m,args) > 1:
        thmError(m,"ValueError","read_file expected only 1 argument ")
        return nil
    
    var ok:cint = 0
    
    
    let filePath = thmArgString(m,args,0,addr ok)
    if ok == 0:
        thmError(m, "TypeError", "path must be a string")
        return nil
    let path = $filePath
    if path.len == 0:
        thmError(m,"ValueError","file path is empty")
        return nil
    if not fileExists(path):
        let msg = cstring(path & " is not found")
        thmError(m,"NotFoundError",msg)
        return nil
    
    try:
        let text = readFile(path)
        return thmString(m,cstring(text))
    except CatchableError as e :
        thmError(m,"OsError",cstring(e.msg))
        return nil



proc write_file(m: ptr ThmModule,args: ptr ThmArgs): ptr ThmValue {.cdecl.}=
    let count = thmArgsCount(m,args)
    if count != 2 :
        var gived = cstring("write_file expected 2 argument but " & $count & " given")
        thmError(m,"ValueError",gived)
        return nil
    
    
    var ok:cint = 0
    
    
    let filePath = thmArgString(m,args,0,addr ok)
    if ok == 0:
        thmError(m, "TypeError", "path must be a string")
        return nil
    ok = 0
    let path = $filePath
    if path.len == 0:
        thmError(m,"ValueError","file path is empty")
        return nil
    
    let content = thmArgString(m,args,1, addr ok)

    if ok == 0:
        thmError(m, "TypeError", "contents must be a string")
        return nil

    
    try:
        writeFile(path,$content)
        return thmNone(m)
    except CatchableError as e :
        thmError(m,"OsError",cstring(e.msg))
        return nil


proc append_text(m: ptr ThmModule,args: ptr ThmArgs): ptr ThmValue {.cdecl.}=
    let count = thmArgsCount(m,args)
    if count != 2 :
        var gived = cstring("append_text expected 2 argument but " & $count & " given")
        thmError(m,"ValueError",gived)
        return nil
    
    
    var ok:cint = 0
    
    
    let filePath = thmArgString(m,args,0,addr ok)
    if ok == 0:
        thmError(m, "TypeError", "path must be a string")
        return nil
    ok = 0
    let path = $filePath
    if path.len == 0:
        thmError(m,"ValueError","file path is empty")
        return nil
    if not fileExists(path):
        let msg = cstring(path & " not found")
        thmError(m,"NotFoundError",msg)
        return nil
    
    let content = thmArgString(m,args,1, addr ok)

    if ok == 0:
        thmError(m, "TypeError", "contents must be a string")
        return nil

    
    try:
        let file = open(path,fmAppend)
        defer : file.close()
        file.write(content)
        return thmNone(m)
    except CatchableError as e :
        thmError(m,"OsError",cstring(e.msg))
        return nil

proc get_file_size(m: ptr ThmModule,args: ptr ThmArgs): ptr ThmValue {.cdecl.}=

    if thmArgsCount(m,args) < 1  :
        thmError(m,"ValueError","get_file_size expected 1 argument but 0 given")
        return nil
    if thmArgsCount(m,args) > 1:
        thmError(m,"ValueError","get_file_size expected only 1 argument ")
        return nil
    
    var ok:cint = 0
    
    
    let filePath = thmArgString(m,args,0,addr ok)
    if ok == 0:
        thmError(m, "TypeError", "path must be a string")
        return nil
    let path = $filePath
    if path.len == 0:
        thmError(m,"ValueError","file path is empty")
        return nil
    if not fileExists(path):
        let msg = cstring(path & " is not found")
        thmError(m,"NotFoundError",msg)
        return nil
    
    try:
        let size = getFileSize(path).int64
        return thmInt(m,clonglong(size))
    except CatchableError as e :
        thmError(m,"OsError",cstring(e.msg))
        return nil





proc thmModuleInit(module: ptr ThmModule): cint
    {.exportc: "thm_module_init", cdecl, dynlib.} =
    thmFunction(module,"read_file",read_file,1,1)
    thmFunction(module,"write_file",write_file,2,2)
    thmFunction(module,"append_text",append_text,2,2)
    thmFunction(module,"get_file_size",get_file_size,1,1)


    
