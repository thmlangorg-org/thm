import ../ABI/thm_abi

import os
import std/unicode

{.emit: "void thmFsNimMain(void);".}
proc thmFsNimMain() {.cdecl, importc, nodecl.}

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
        thmError(m,"FileNotFoundError",msg)
        return nil
    
    try:
        let text = readFile(path)
        if '\0' in text:
            thmError(m, "ValueError",
                "read_file only supports text without embedded NUL bytes; use read_buffer for binary data")
            return nil
        if validateUtf8(text) >= 0:
            thmError(m, "ValueError",
                "read_file contents must be valid UTF-8; use read_buffer for binary data")
            return nil
        return thmString(m,cstring(text))
    except CatchableError as e :
        thmError(m,"OSError",cstring(e.msg))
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
        thmError(m,"OSError",cstring(e.msg))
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
        thmError(m,"OSError",cstring(e.msg))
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
        thmError(m,"FileNotFoundError",msg)
        return nil
    
    try:
        let size = getFileSize(path).int64
        return thmInt(m,clonglong(size))
    except CatchableError as e :
        thmError(m,"OSError",cstring(e.msg))
        return nil


proc read_buffer(m: ptr ThmModule,args: ptr ThmArgs): ptr ThmValue {.cdecl.}=
    let count = thmArgsCount(m,args)
    if count != 3 :
        var gived = cstring("read_buffer expected 3 argument but " & $count & " given")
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
        let msg = cstring(path & " is not found")
        thmError(m,"FileNotFoundError",msg)
        return nil

    let offset = thmArgInt(m,args,1, addr ok)

    if ok == 0:
        thmError(m, "TypeError", "offset must be an integer")
        return nil

    let length = thmArgInt(m,args,2, addr ok)

    if ok == 0:
        thmError(m, "TypeError", "length must be an integer")
        return nil

    if offset < 0 or length < -1:
        thmError(m, "ValueError",
            "offset must be non-negative and length must be -1 or non-negative")
        return nil
    if offset > clonglong(high(int)):
        thmError(m, "ValueError", "offset is too large")
        return nil
    if length > clonglong(high(int)):
        thmError(m, "ValueError", "length is too large")
        return nil

    try:
        let fileSize = getFileSize(path)
        if offset >= fileSize:
            return thmData(m, nil, 0)

        let bytesToRead =
            if length == -1: clonglong(fileSize - offset)
            else: min(length, clonglong(fileSize - offset))
        let file = open(path,fmRead)
        defer : file.close()

        file.setFilePos(offset)

        var buffer: seq[byte]
        buffer.setLen(int(bytesToRead))

        let bytesRead =
            if buffer.len == 0: 0
            else: file.readBytes(buffer, 0, buffer.len)

        if bytesRead < buffer.len:
            buffer.setLen(bytesRead)

        let data = if buffer.len == 0: nil else: addr buffer[0]
        return thmData(m, data, csize_t(buffer.len))
    except CatchableError as e :
        thmError(m,"OSError",cstring(e.msg))
        return nil


proc write_buffer(m: ptr ThmModule,args: ptr ThmArgs): ptr ThmValue {.cdecl.}=
    let count = thmArgsCount(m, args)
    if count != 3:
        thmError(m, "ValueError",
            cstring("write_buffer expected 3 arguments but " & $count & " given"))
        return nil

    var ok: cint = 0
    let filePath = thmArgString(m, args, 0, addr ok)
    if ok == 0:
        thmError(m, "TypeError", "path must be a string")
        return nil
    let path = $filePath
    if path.len == 0:
        thmError(m, "ValueError", "file path is empty")
        return nil

    let offset = thmArgInt(m, args, 1, addr ok)
    if ok == 0:
        thmError(m, "TypeError", "offset must be an integer")
        return nil

    var bufferLength: csize_t = 0
    let buffer = thmBytes(m, thmArgsAt(m, args, 2), addr bufferLength)
    if buffer == nil:
        thmError(m, "TypeError", "buffer must be a bytes object")
        return nil
    if offset < 0:
        thmError(m, "ValueError", "offset must be non-negative")
        return nil
    if bufferLength > csize_t(high(int)):
        thmError(m, "ValueError", "buffer is too large")
        return nil
    if offset > clonglong(high(int)):
        thmError(m, "ValueError", "offset is too large")
        return nil
    if bufferLength == 0:
        return thmNone(m)

    try:
        let file = open(path,
            if fileExists(path): fmReadWriteExisting else: fmWrite)
        defer: file.close()
        file.setFilePos(offset)
        let bytesWritten = file.writeBuffer(buffer, int(bufferLength))
        if bytesWritten != int(bufferLength):
            raise newException(IOError, "could not write the entire buffer")
        return thmNone(m)
    except CatchableError as e:
        thmError(m, "OSError", cstring(e.msg))
        return nil

proc append_buffer(m: ptr ThmModule,args: ptr ThmArgs): ptr ThmValue {.cdecl.}=
    let count = thmArgsCount(m,args)
    if count != 2 :
        var gived = cstring("append_buffer expected 2 argument but " & $count & " given")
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
    var bufferLength: csize_t = 0
    let buffer = thmBytes(m, thmArgsAt(m, args, 1), addr bufferLength)
    if buffer == nil:
        thmError(m, "TypeError", "buffer must be a bytes object")
        return nil
    if bufferLength > csize_t(high(int)):
        thmError(m, "ValueError", "buffer is too large")
        return nil

    try:
        let file = open(path,fmAppend)
        defer : file.close()

        if bufferLength > 0:
            let bytesWritten = file.writeBuffer(buffer, int(bufferLength))
            if bytesWritten != int(bufferLength):
                raise newException(IOError, "could not write the entire buffer")

        return thmNone(m)
    except CatchableError as e :
        thmError(m,"OSError",cstring(e.msg))
        return nil

proc thmModuleInit(module: ptr ThmModule): cint
    {.exportc: "thm_module_init", cdecl, dynlib.} =
    # This library was built with --noMain:on, so its runtime starts here.
    thmFsNimMain()
    thmFunction(module,"read_file",read_file,1,1)
    thmFunction(module,"write_file",write_file,2,2)
    thmFunction(module,"read_buffer",read_buffer,3,3)
    thmFunction(module,"write_buffer",write_buffer,3,3)
    thmFunction(module,"append_buffer",append_buffer,2,2)
    thmFunction(module,"append_text",append_text,2,2)
    thmFunction(module,"get_file_size",get_file_size,1,1)
    
