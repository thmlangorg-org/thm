## Native Thm `socket` module.
##
## The public interface is class-based: `Socket` owns the native handle and
## provides instance methods plus class-level socket utilities. Underscored
## native callbacks are private implementation details used by the class.
##
## Safety policy:
##   * TCP bind/connect and accepted peers are restricted to literal loopback
##     addresses (`127.0.0.1`, `::1`).
##   * Unix-domain sockets are POSIX-only, must live under the working or
##     temporary directory, and may only connect to a path bound by this
##     module instance.
##   * Each send/receive payload is capped at 1 MiB.

import std/net as net
import std/os
import std/sets
import std/strutils
import std/tables
import std/nativesockets
when defined(posix):
    import std/posix as posix

import ../ABI/thm_abi

{.emit: "void thmSocketNimMain(void);".}
proc thmSocketNimMain() {.cdecl, importc, nodecl.}

const
    MaxPayload = 1_048_576
    MaxBacklog = 128

# Python-compatible constants. Values are OS-level where the platform exposes
# them, with portable fallbacks matching the common Linux/BSD values.
when defined(posix):
    const
        PyAF_UNSPEC = posix.AF_UNSPEC
        PyAF_UNIX = posix.AF_UNIX
        PyAF_INET = posix.AF_INET
        PyAF_INET6 = posix.AF_INET6
        PySOCK_STREAM = posix.SOCK_STREAM
        PySOCK_DGRAM = posix.SOCK_DGRAM
        PySOCK_RAW = posix.SOCK_RAW
        PyIPPROTO_IP = posix.IPPROTO_IP
        PyIPPROTO_TCP = posix.IPPROTO_TCP
        PyIPPROTO_UDP = posix.IPPROTO_UDP
        PySOL_SOCKET = posix.SOL_SOCKET
        PySO_DEBUG = posix.SO_DEBUG
        PySO_REUSEADDR = posix.SO_REUSEADDR
        PySO_TYPE = posix.SO_TYPE
        PySO_ERROR = posix.SO_ERROR
        PySO_DONTROUTE = posix.SO_DONTROUTE
        PySO_BROADCAST = posix.SO_BROADCAST
        PySO_SNDBUF = posix.SO_SNDBUF
        PySO_RCVBUF = posix.SO_RCVBUF
        PySO_KEEPALIVE = posix.SO_KEEPALIVE
        PySO_OOBINLINE = posix.SO_OOBINLINE
        PySO_REUSEPORT = posix.SO_REUSEPORT
        PySO_LINGER = posix.SO_LINGER
        PySO_RCVTIMEO = posix.SO_RCVTIMEO
        PySO_SNDTIMEO = posix.SO_SNDTIMEO
        PySO_ACCEPTCONN = posix.SO_ACCEPTCONN
        PyTCP_NODELAY = posix.TCP_NODELAY
        PyIPV6_V6ONLY = posix.IPV6_V6ONLY
        PySHUT_RD = posix.SHUT_RD
        PySHUT_WR = posix.SHUT_WR
        PySHUT_RDWR = posix.SHUT_RDWR
        PyMSG_PEEK = posix.MSG_PEEK
        PyMSG_NOSIGNAL = posix.MSG_NOSIGNAL
        PyMSG_DONTWAIT = 0x40  # MSG_DONTWAIT on Linux
else:
    const
        PyAF_UNSPEC = 0
        PyAF_UNIX = 1
        PyAF_INET = 2
        PyAF_INET6 = when defined(windows): 23 else: 10
        PySOCK_STREAM = 1
        PySOCK_DGRAM = 2
        PySOCK_RAW = 3
        PyIPPROTO_IP = 0
        PyIPPROTO_TCP = 6
        PyIPPROTO_UDP = 17
        PySHUT_RD = 0
        PySHUT_WR = 1
        PySHUT_RDWR = 2
        PyMSG_PEEK = 2
        PyMSG_NOSIGNAL = 0
        PyMSG_DONTWAIT = 0
    when defined(windows):
        const
            PySOL_SOCKET = 0xffff
            PySO_DEBUG = 0x0001
            PySO_REUSEADDR = 0x0004
            PySO_TYPE = 0x1008
            PySO_ERROR = 0x1007
            PySO_DONTROUTE = 0x0010
            PySO_BROADCAST = 0x0020
            PySO_SNDBUF = 0x1001
            PySO_RCVBUF = 0x1002
            PySO_KEEPALIVE = 0x0008
            PySO_OOBINLINE = 0x0100
            PySO_LINGER = 0x0080
            PySO_REUSEPORT = 0x0004
            PySO_RCVTIMEO = 0x1006
            PySO_SNDTIMEO = 0x1005
            PySO_ACCEPTCONN = 0x0002
            PyTCP_NODELAY = 0x0001
            PyIPV6_V6ONLY = 27
    else:
        const
            PySOL_SOCKET = 1
            PySO_DEBUG = 1
            PySO_REUSEADDR = 2
            PySO_TYPE = 3
            PySO_ERROR = 4
            PySO_DONTROUTE = 5
            PySO_BROADCAST = 6
            PySO_SNDBUF = 7
            PySO_RCVBUF = 8
            PySO_KEEPALIVE = 9
            PySO_OOBINLINE = 10
            PySO_LINGER = 13
            PySO_REUSEPORT = 15
            PySO_RCVTIMEO = 20
            PySO_SNDTIMEO = 21
            PySO_ACCEPTCONN = 30
            PyTCP_NODELAY = 1
            PyIPV6_V6ONLY = 26


type
    SocketState = object
        socket: net.Socket
        family: net.Domain
        socketType: net.SockType
        protocol: int
        nimProtocol: net.Protocol
        unixPath: string
        peerPath: string
        ownsUnixPath: bool
        timeout: float
        hasTimeout: bool
        blocking: bool

var socketRegistry = initTable[int, SocketState]()
var boundUnixPaths = initHashSet[string]()
var nextSocketId = 1

# ---------------------------------------------------------------------------
# Argument helpers
# ---------------------------------------------------------------------------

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

proc intArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
            name: string): tuple[value: clonglong, valid: bool] =
    var ok: cint = 0
    let value = thmArgInt(m, args, cint(index), addr ok)
    if ok == 0:
        thmError(m, "TypeError", cstring(name & " must be an integer"))
        return (0, false)
    (value, true)

proc stringArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
               name: string): tuple[value: string, valid: bool] =
    var ok: cint = 0
    let value = thmArgString(m, args, cint(index), addr ok)
    if ok == 0:
        thmError(m, "TypeError", cstring(name & " must be a string"))
        return ("", false)
    ($value, true)

proc floatArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
              name: string): tuple[value: float, valid: bool] =
    var ok: cint = 0
    let value = thmArgFloat(m, args, cint(index), addr ok)
    if ok == 0:
        thmError(m, "TypeError", cstring(name & " must be a number"))
        return (0.0, false)
    (float(value), true)

proc boolArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
             name: string): tuple[value: bool, valid: bool] =
    var ok: cint = 0
    let value = thmAsBool(m, thmArgsAt(m, args, cint(index)), addr ok)
    if ok == 0:
        thmError(m, "TypeError", cstring(name & " must be a bool"))
        return (false, false)
    (value != 0, true)

proc listAppend(m: ptr ThmModule, list, value: ptr ThmValue): bool =
    let status = thmListAppend(m, list, value)
    if status != THM_STATUS_OK:
        thmError(m, "RuntimeError", "could not append socket result")
        return false
    true

proc addressList(m: ptr ThmModule, address: string, port: int): ptr ThmValue =
    result = thmList(m)
    if result == nil:
        thmError(m, "RuntimeError", "could not create address result")
        return nil
    let hostValue = thmString(m, cstring(address))
    let portValue = thmInt(m, clonglong(port))
    if hostValue == nil or portValue == nil:
        if hostValue != nil: discard thmValueRelease(m, hostValue)
        if portValue != nil: discard thmValueRelease(m, portValue)
        discard thmValueRelease(m, result)
        thmError(m, "RuntimeError", "could not create address result values")
        return nil
    let hostAppended = listAppend(m, result, hostValue)
    let portAppended = if hostAppended: listAppend(m, result, portValue) else: false
    discard thmValueRelease(m, hostValue)
    discard thmValueRelease(m, portValue)
    if not hostAppended or not portAppended:
        discard thmValueRelease(m, result)
        return nil

# ---------------------------------------------------------------------------
# Family / type / protocol translation (Python-style constants -> Nim enums)
# ---------------------------------------------------------------------------

proc pythonFamilyToNim(value: clonglong,
                       family: var net.Domain): bool =
    if value == clonglong(PyAF_INET):
        family = net.AF_INET
        return true
    if value == clonglong(PyAF_INET6):
        family = net.AF_INET6
        return true
    when defined(posix):
        if value == clonglong(PyAF_UNIX):
            family = net.AF_UNIX
            return true
    false

proc pythonTypeToNim(value: clonglong,
                     socketType: var net.SockType): bool =
    if value == clonglong(ord(net.SOCK_STREAM)):
        socketType = net.SOCK_STREAM
        return true
    false

proc pythonProtocolToNim(value: clonglong, family: net.Domain,
                         protocol: var int): bool =
    if family == net.AF_UNIX:
        if value == 0:
            protocol = int(PyIPPROTO_IP)
            return true
        return false
    if value == 0 or value == clonglong(PyIPPROTO_TCP):
        protocol = int(PyIPPROTO_TCP)
        return true
    false

proc isLoopbackHost(host: string, family: net.Domain): bool =
    let normalized = host.toLowerAscii()
    if family == net.AF_INET:
        return normalized == "127.0.0.1"
    if family == net.AF_INET6:
        return normalized == "::1"
    false

proc isAllowedUnixPath(path: string): bool =
    let normalized = absolutePath(path)
    let tempRoot = absolutePath(getTempDir())
    let workRoot = absolutePath(getCurrentDir())
    proc inside(root: string): bool =
        let prefix = if root.endsWith($DirSep): root else: root & $DirSep
        normalized == root or normalized.startsWith(prefix)
    inside(tempRoot) or inside(workRoot)

proc portFromArg(m: ptr ThmModule, value: clonglong, minPort: int,
                 name = "port"): tuple[value: int, valid: bool] =
    if value < clonglong(minPort) or value > 65535:
        thmError(m, "ValueError", cstring(name & " must be between " &
            $minPort & " and 65535"))
        return (0, false)
    (int(value), true)

proc socketIdArg(m: ptr ThmModule, args: ptr ThmArgs,
                 index: int): tuple[id: int, state: SocketState, valid: bool] =
    let parsed = intArg(m, args, index, "socket")
    if not parsed.valid:
        return (0, default(SocketState), false)
    if parsed.value < 1 or parsed.value > clonglong(high(int)):
        thmError(m, "OSError", "invalid socket handle")
        return (0, default(SocketState), false)
    let id = int(parsed.value)
    if id notin socketRegistry:
        thmError(m, "OSError", "socket is closed or unknown")
        return (0, default(SocketState), false)
    (id, socketRegistry[id], true)

proc registerSocket(socket: net.Socket, family: net.Domain,
                    socketType: net.SockType, protocol: int,
                    nimProtocol = net.IPPROTO_TCP,
                    unixPath = ""): int =
    if nextSocketId == high(int):
        raise newException(ValueError, "socket handle space is exhausted")
    result = nextSocketId
    inc nextSocketId
    socketRegistry[result] = SocketState(socket: socket, family: family,
        socketType: socketType, protocol: protocol, nimProtocol: nimProtocol,
        unixPath: unixPath, blocking: true)

proc raiseOS(m: ptr ThmModule, message: string) =
    thmError(m, "OSError", cstring(message))

proc socketFailure(m: ptr ThmModule, e: ref CatchableError): ptr ThmValue =
    raiseOS(m, e.msg)
    nil

# ---------------------------------------------------------------------------
# Shared native operations
# ---------------------------------------------------------------------------

proc protocolEnum(family: net.Domain, protocol: int): net.Protocol =
    if family == net.AF_UNIX:
        net.IPPROTO_IP
    elif protocol == PyIPPROTO_IP:
        net.IPPROTO_IP
    else:
        net.IPPROTO_TCP

proc doCreateSocket(m: ptr ThmModule, family: net.Domain,
                    socketType: net.SockType, protocol: int): ptr ThmValue =
    try:
        let nimProtocol = protocolEnum(family, protocol)
        let nativeSocket = net.newSocket(family, socketType, nimProtocol,
            buffered = false)
        let id = registerSocket(nativeSocket, family, socketType, protocol,
            nimProtocol)
        thmInt(m, clonglong(id))
    except CatchableError as e:
        socketFailure(m, e)

proc doBind(m: ptr ThmModule, id: int, state: SocketState,
            address: string, hasPort: bool, portValue: int): ptr ThmValue =
    try:
        if state.family == net.AF_UNIX:
            when defined(posix):
                if hasPort:
                    thmError(m, "TypeError", "Unix bind expects a socket path")
                    return nil
                if address.len == 0 or not isAllowedUnixPath(address):
                    thmError(m, "ValueError",
                        "Unix socket path must be under the working or temporary directory")
                    return nil
                let path = absolutePath(address)
                state.socket.bindUnix(path)
                var updated = state
                updated.unixPath = path
                updated.ownsUnixPath = true
                socketRegistry[id] = updated
                boundUnixPaths.incl(path)
            else:
                thmError(m, "OSError",
                    "Unix-domain sockets are not supported on this platform")
                return nil
        else:
            if not hasPort:
                thmError(m, "TypeError", "TCP bind expects an address and port")
                return nil
            if not isLoopbackHost(address, state.family):
                thmError(m, "OSError", "only loopback addresses may be bound")
                return nil
            state.socket.bindAddr(Port(portValue), address)
        thmNone(m)
    except CatchableError as e:
        socketFailure(m, e)

proc doListen(m: ptr ThmModule, state: SocketState, backlog: int): ptr ThmValue =
    try:
        net.listen(state.socket, backlog.cint)
        thmNone(m)
    except CatchableError as e:
        socketFailure(m, e)

proc doAccept(m: ptr ThmModule, state: SocketState): ptr ThmValue =
    var client: net.Socket = nil
    try:
        net.accept(state.socket, client)
        var host = ""
        var port = 0
        if state.family != net.AF_UNIX:
            let peer = client.getPeerAddr()
            host = peer[0]
            port = int(peer[1])
            if not isLoopbackHost(host, state.family):
                net.close(client)
                thmError(m, "OSError",
                    "non-loopback client connections are not allowed")
                return nil
        let id = registerSocket(client, state.family, state.socketType,
            state.protocol, state.nimProtocol)
        let idValue = thmInt(m, clonglong(id))
        let hostValue = thmString(m, cstring(host))
        let portValue = thmInt(m, clonglong(port))
        if idValue == nil or hostValue == nil or portValue == nil:
            if idValue != nil: discard thmValueRelease(m, idValue)
            if hostValue != nil: discard thmValueRelease(m, hostValue)
            if portValue != nil: discard thmValueRelease(m, portValue)
            net.close(socketRegistry[id].socket)
            socketRegistry.del(id)
            thmError(m, "RuntimeError", "could not create accepted socket values")
            return nil
        let resultValue = thmList(m)
        if resultValue == nil:
            discard thmValueRelease(m, idValue)
            discard thmValueRelease(m, hostValue)
            discard thmValueRelease(m, portValue)
            net.close(socketRegistry[id].socket)
            socketRegistry.del(id)
            thmError(m, "RuntimeError", "could not create accepted socket result")
            return nil
        let idAppended = listAppend(m, resultValue, idValue)
        let hostAppended = idAppended and listAppend(m, resultValue, hostValue)
        let portAppended = hostAppended and listAppend(m, resultValue, portValue)
        discard thmValueRelease(m, idValue)
        discard thmValueRelease(m, hostValue)
        discard thmValueRelease(m, portValue)
        if not (idAppended and hostAppended and portAppended):
            discard thmValueRelease(m, resultValue)
            net.close(socketRegistry[id].socket)
            socketRegistry.del(id)
            return nil
        return resultValue
    except CatchableError as e:
        if client != nil: net.close(client)
        socketFailure(m, e)

proc doConnect(m: ptr ThmModule, id: int, state: SocketState,
               address: string, hasPort: bool, portValue: int): ptr ThmValue =
    try:
        if state.family == net.AF_UNIX:
            when defined(posix):
                if hasPort:
                    thmError(m, "TypeError", "Unix connect expects a socket path")
                    return nil
                let path = absolutePath(address)
                if path notin boundUnixPaths:
                    thmError(m, "OSError",
                        "Unix sockets may connect only to paths bound by this module")
                    return nil
                state.socket.connectUnix(path)
                var updated = state
                updated.peerPath = path
                socketRegistry[id] = updated
            else:
                thmError(m, "OSError",
                    "Unix-domain sockets are not supported on this platform")
                return nil
        else:
            if not hasPort:
                thmError(m, "TypeError", "TCP connect expects an address and port")
                return nil
            if not isLoopbackHost(address, state.family):
                thmError(m, "OSError",
                    "connections are restricted to loopback addresses")
                return nil
            net.connect(state.socket, address, Port(portValue))
        thmNone(m)
    except CatchableError as e:
        socketFailure(m, e)

proc dataArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
             data: var string): bool =
    var length: csize_t = 0
    let raw = thmBytes(m, thmArgsAt(m, args, cint(index)), addr length)
    if raw == nil:
        thmError(m, "TypeError", "data must be a string or bytes value")
        return false
    if length > csize_t(MaxPayload):
        thmError(m, "ValueError", "socket payload may not exceed 1 MiB")
        return false
    data = newString(int(length))
    if length > 0:
        copyMem(addr data[0], raw, int(length))
    true

proc doSend(m: ptr ThmModule, state: SocketState, data: string,
            flags: int): ptr ThmValue =
    try:
        if flags == 0:
            var sent = 0
            if data.len > 0:
                sent = net.send(state.socket, unsafeAddr data[0], data.len)
            return thmInt(m, clonglong(sent))
        when defined(posix):
            let fd = state.socket.getFd()
            var sent: int = 0
            if data.len > 0:
                sent = posix.send(fd, cast[pointer](unsafeAddr data[0]),
                                  data.len, flags.cint)
            if sent < 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
            thmInt(m, clonglong(sent))
        else:
            var sent = 0
            if data.len > 0:
                sent = net.send(state.socket, unsafeAddr data[0], data.len)
            thmInt(m, clonglong(sent))
    except CatchableError as e:
        socketFailure(m, e)

proc doSendAll(m: ptr ThmModule, state: SocketState,
               data: string): ptr ThmValue =
    try:
        if data.len > 0:
            net.send(state.socket, data)
        thmNone(m)
    except CatchableError as e:
        socketFailure(m, e)

proc doRecv(m: ptr ThmModule, state: SocketState, bufsize: int,
            flags: int): ptr ThmValue =
    try:
        if flags == 0:
            var data = ""
            if bufsize > 0:
                data = net.recv(state.socket, bufsize)
            let payload = if data.len == 0: nil else: unsafeAddr data[0]
            return thmData(m, cast[pointer](payload), csize_t(data.len))
        when defined(posix):
            var buffer = newString(bufsize)
            let fd = state.socket.getFd()
            var got = 0
            if bufsize > 0:
                got = posix.recv(fd, cast[pointer](addr buffer[0]), bufsize,
                                 flags.cint)
            if got < 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
            let payload = if got == 0: nil else: addr buffer[0]
            thmData(m, cast[pointer](payload), csize_t(got))
        else:
            var data = ""
            if bufsize > 0:
                data = net.recv(state.socket, bufsize)
            let payload = if data.len == 0: nil else: unsafeAddr data[0]
            thmData(m, cast[pointer](payload), csize_t(data.len))
    except CatchableError as e:
        socketFailure(m, e)

proc doClose(m: ptr ThmModule, id: int, state: SocketState): ptr ThmValue =
    try:
        net.close(state.socket)
        if state.ownsUnixPath:
            boundUnixPaths.excl(state.unixPath)
        socketRegistry.del(id)
        thmNone(m)
    except CatchableError as e:
        socketRegistry.del(id)
        socketFailure(m, e)

# ---------------------------------------------------------------------------
# Module-level functions (Python names)
# ---------------------------------------------------------------------------

proc socket(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "socket", 0, 3): return nil
    var family = net.AF_INET
    var socketType = net.SOCK_STREAM
    var protocol = int(PyIPPROTO_TCP)
    let count = int(thmArgsCount(m, args))
    if count >= 1:
        let value = intArg(m, args, 0, "family")
        if not value.valid: return nil
        if not pythonFamilyToNim(value.value, family):
            thmError(m, "ValueError", "unsupported socket family")
            return nil
        if family == net.AF_UNIX:
            protocol = int(PyIPPROTO_IP)
    if count >= 2:
        let value = intArg(m, args, 1, "type")
        if not value.valid: return nil
        if not pythonTypeToNim(value.value, socketType):
            thmError(m, "ValueError", "only SOCK_STREAM is supported")
            return nil
    if count >= 3:
        let value = intArg(m, args, 2, "proto")
        if not value.valid: return nil
        if not pythonProtocolToNim(value.value, family, protocol):
            thmError(m, "ValueError", "unsupported socket protocol")
            return nil
    doCreateSocket(m, family, socketType, protocol)

proc bindSocket(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "bind", 2, 3): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let address = stringArg(m, args, 1, "address")
    if not address.valid: return nil
    var hasPort = false
    var portValue = 0
    if int(thmArgsCount(m, args)) == 3:
        let port = intArg(m, args, 2, "port")
        if not port.valid: return nil
        let checked = portFromArg(m, port.value, 0)
        if not checked.valid: return nil
        hasPort = true
        portValue = checked.value
    doBind(m, parsed.id, parsed.state, address.value, hasPort, portValue)

proc listen(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "listen", 1, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    var backlog = 5
    if int(thmArgsCount(m, args)) == 2:
        let value = intArg(m, args, 1, "backlog")
        if not value.valid: return nil
        if value.value < 1 or value.value > clonglong(MaxBacklog):
            thmError(m, "ValueError",
                cstring("backlog must be between 1 and " & $MaxBacklog))
            return nil
        backlog = int(value.value)
    doListen(m, parsed.state, backlog)

proc accept(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "accept", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doAccept(m, parsed.state)

proc connect(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "connect", 2, 3): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let address = stringArg(m, args, 1, "address")
    if not address.valid: return nil
    var hasPort = false
    var portValue = 0
    if int(thmArgsCount(m, args)) == 3:
        let port = intArg(m, args, 2, "port")
        if not port.valid: return nil
        let checked = portFromArg(m, port.value, 1)
        if not checked.valid: return nil
        hasPort = true
        portValue = checked.value
    doConnect(m, parsed.id, parsed.state, address.value, hasPort, portValue)

proc send(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "send", 2, 3): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    var data: string
    if not dataArg(m, args, 1, data): return nil
    var flags = 0
    if int(thmArgsCount(m, args)) == 3:
        let parsedFlags = intArg(m, args, 2, "flags")
        if not parsedFlags.valid: return nil
        flags = int(parsedFlags.value)
    doSend(m, parsed.state, data, flags)

proc sendall(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "sendall", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    var data: string
    if not dataArg(m, args, 1, data): return nil
    doSendAll(m, parsed.state, data)

proc recv(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "recv", 2, 3): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let size = intArg(m, args, 1, "bufsize")
    if not size.valid: return nil
    if size.value < 0 or size.value > clonglong(MaxPayload):
        thmError(m, "ValueError", "bufsize must be between 0 and 1 MiB")
        return nil
    var flags = 0
    if int(thmArgsCount(m, args)) == 3:
        let parsedFlags = intArg(m, args, 2, "flags")
        if not parsedFlags.valid: return nil
        flags = int(parsedFlags.value)
    doRecv(m, parsed.state, int(size.value), flags)

proc close(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "close", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doClose(m, parsed.id, parsed.state)

proc getsockname(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getsockname", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    try:
        if parsed.state.family == net.AF_UNIX:
            return addressList(m, parsed.state.unixPath, 0)
        let address = parsed.state.socket.getLocalAddr()
        addressList(m, address[0], int(address[1]))
    except CatchableError as e:
        socketFailure(m, e)

proc getpeername(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getpeername", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    if parsed.state.family == net.AF_UNIX:
        return addressList(m, parsed.state.peerPath, 0)
    try:
        let address = parsed.state.socket.getPeerAddr()
        if not isLoopbackHost(address[0], parsed.state.family):
            thmError(m, "OSError",
                "non-loopback peer addresses are not allowed")
            return nil
        addressList(m, address[0], int(address[1]))
    except CatchableError as e:
        socketFailure(m, e)

proc shutdown(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "shutdown", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let how = intArg(m, args, 1, "how")
    if not how.valid: return nil
    when defined(posix):
        if how.value < clonglong(PySHUT_RD) or how.value > clonglong(PySHUT_RDWR):
            thmError(m, "ValueError", "invalid shutdown mode")
            return nil
        try:
            let fd = parsed.state.socket.getFd()
            let rc = posix.shutdown(fd, how.value.cint)
            if rc != 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
            thmNone(m)
        except CatchableError as e:
            socketFailure(m, e)
    else:
        discard how
        socketFailure(m, newException(IOError, "shutdown is not supported here"))

proc setblocking(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "setblocking", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let flag = boolArg(m, args, 1, "flag")
    if not flag.valid: return nil
    try:
        nativesockets.setBlocking(parsed.state.socket.getFd(), flag.value)
        var updated = parsed.state
        updated.blocking = flag.value
        socketRegistry[parsed.id] = updated
        thmNone(m)
    except CatchableError as e:
        socketFailure(m, e)

proc getblocking(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getblocking", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    thmBool(m, cint(if parsed.state.blocking: 1 else: 0))

proc settimeout(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "settimeout", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let timeout = floatArg(m, args, 1, "timeout")
    if not timeout.valid: return nil
    if timeout.value < 0.0:
        thmError(m, "ValueError", "timeout must be non-negative")
        return nil
    when defined(posix):
        try:
            let fd = parsed.state.socket.getFd()
            let whole = posix.Time(timeout.value)
            let frac = posix.Suseconds(int(
                (timeout.value - float(whole)) * 1_000_000.0))
            var tv = posix.Timeval(tv_sec: whole, tv_usec: frac)
            let rc = posix.setsockopt(fd, PySOL_SOCKET.cint,
                PySO_RCVTIMEO.cint, addr tv, SockLen(sizeof(tv)))
            if rc != 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
        except CatchableError as e:
            return socketFailure(m, e)
    else:
        discard
    var updated = parsed.state
    updated.hasTimeout = true
    updated.timeout = timeout.value
    socketRegistry[parsed.id] = updated
    thmNone(m)

proc gettimeout(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "gettimeout", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    if not parsed.state.hasTimeout:
        return thmNone(m)
    thmFloat(m, cdouble(parsed.state.timeout))

proc fileno(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "fileno", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    try:
        when defined(posix):
            thmInt(m, clonglong(parsed.state.socket.getFd()))
        else:
            thmInt(m, -1)
    except CatchableError as e:
        socketFailure(m, e)

proc getpeeraddr(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Alias for `getpeername` with the newer Python spelling.
    getpeername(m, args)

proc getlocaladdr(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Python-style `getlocaladdr` alias (same as `getsockname`).
    getsockname(m, args)

proc setsockopt(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Minimal `setsockopt(level, optname, value)` for integer options.
    if not checkCount(m, args, "setsockopt", 4, 4): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let level = intArg(m, args, 1, "level")
    if not level.valid: return nil
    let optname = intArg(m, args, 2, "optname")
    if not optname.valid: return nil
    let value = intArg(m, args, 3, "value")
    if not value.valid: return nil
    when defined(posix):
        try:
            let fd = parsed.state.socket.getFd()
            var intValue = value.value.cint
            let rc = posix.setsockopt(fd, level.value.cint, optname.value.cint,
                addr intValue, SockLen(sizeof(intValue)))
            if rc != 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
            thmNone(m)
        except CatchableError as e:
            socketFailure(m, e)
    else:
        socketFailure(m, newException(IOError, "setsockopt is not supported here"))

proc getsockopt(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getsockopt", 3, 3): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let level = intArg(m, args, 1, "level")
    if not level.valid: return nil
    let optname = intArg(m, args, 2, "optname")
    if not optname.valid: return nil
    when defined(posix):
        try:
            let fd = parsed.state.socket.getFd()
            var intValue: cint = 0
            var length = SockLen(sizeof(intValue))
            let rc = posix.getsockopt(fd, level.value.cint, optname.value.cint,
                addr intValue, addr length)
            if rc != 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
            thmInt(m, clonglong(intValue))
        except CatchableError as e:
            socketFailure(m, e)
    else:
        socketFailure(m, newException(IOError, "getsockopt is not supported here"))

proc htons(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "htons", 1, 1): return nil
    let value = intArg(m, args, 0, "value")
    if not value.valid: return nil
    if value.value < 0 or value.value > 65535:
        thmError(m, "OverflowError", "port must fit in 16 bits")
        return nil
    when defined(posix):
        thmInt(m, clonglong(int(posix.htons(uint16(value.value)))))
    else:
        thmInt(m, value.value)

proc ntohs(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "ntohs", 1, 1): return nil
    let value = intArg(m, args, 0, "value")
    if not value.valid: return nil
    if value.value < 0 or value.value > 65535:
        thmError(m, "OverflowError", "value must fit in 16 bits")
        return nil
    when defined(posix):
        thmInt(m, clonglong(int(posix.ntohs(uint16(value.value)))))
    else:
        thmInt(m, value.value)

proc gethostname(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "gethostname", 0, 0): return nil
    thmString(m, cstring(getHostname()))

proc getservbyname(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getservbyname", 1, 2): return nil
    let name = stringArg(m, args, 0, "servicename")
    if not name.valid: return nil
    let proto = if int(thmArgsCount(m, args)) == 2:
        let parsed = stringArg(m, args, 1, "protocol")
        if not parsed.valid: return nil
        parsed.value
    else:
        "tcp"
    let lower = name.value.toLowerAscii()
    let p = proto.toLowerAscii()
    if p notin ["tcp", "udp"]:
        thmError(m, "OSError", "unknown service protocol")
        return nil
    let table = if p == "tcp":
        {"http": 80, "https": 443, "ssh": 22, "ftp": 21, "smtp": 25,
         "domain": 53, "telnet": 23}.toTable
    else:
        {"domain": 53, "ntp": 123, "snmp": 161}.toTable
    if lower in table:
        thmInt(m, clonglong(table[lower]))
    else:
        thmError(m, "OSError", cstring("service not found: " & name.value))
        nil

proc getservbyport(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getservbyport", 1, 2): return nil
    let port = intArg(m, args, 0, "port")
    if not port.valid: return nil
    let proto = if int(thmArgsCount(m, args)) == 2:
        let parsed = stringArg(m, args, 1, "protocol")
        if not parsed.valid: return nil
        parsed.value
    else:
        "tcp"
    let p = proto.toLowerAscii()
    let table = if p == "tcp":
        {80: "http", 443: "https", 22: "ssh", 21: "ftp", 25: "smtp",
         53: "domain", 23: "telnet"}.toTable
    else:
        {53: "domain", 123: "ntp", 161: "snmp"}.toTable
    let key = int(port.value)
    if key in table:
        thmString(m, cstring(table[key]))
    else:
        thmError(m, "OSError", "port/service not found")
        nil

proc inet_aton(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "inet_aton", 1, 1): return nil
    let address = stringArg(m, args, 0, "ip_address")
    if not address.valid: return nil
    let parts = address.value.split('.')
    if parts.len != 4:
        thmError(m, "OSError", cstring("invalid IPv4 address: " & address.value))
        return nil
    var packed = ""
    for part in parts:
        var num: int
        try:
            num = parseInt(part)
        except ValueError:
            thmError(m, "OSError", cstring("invalid IPv4 address: " & address.value))
            return nil
        if num < 0 or num > 255:
            thmError(m, "OSError", cstring("invalid IPv4 address: " & address.value))
            return nil
        packed.add(char(num))
    let payload = if packed.len == 0: nil else: unsafeAddr packed[0]
    thmData(m, cast[pointer](payload), csize_t(packed.len))

proc inet_ntoa(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "inet_ntoa", 1, 1): return nil
    var length: csize_t = 0
    let raw = thmBytes(m, thmArgsAt(m, args, 0), addr length)
    if raw == nil:
        thmError(m, "TypeError", "packed_ip must be bytes")
        return nil
    if length != 4:
        thmError(m, "ValueError", "packed_ip must be 4 bytes")
        return nil
    let bytes = cast[ptr UncheckedArray[char]](raw)
    let text = $int(uint8(bytes[0])) & "." & $int(uint8(bytes[1])) & "." &
        $int(uint8(bytes[2])) & "." & $int(uint8(bytes[3]))
    thmString(m, cstring(text))

proc inet_pton(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "inet_pton", 2, 2): return nil
    let family = intArg(m, args, 0, "address_family")
    if not family.valid: return nil
    let address = stringArg(m, args, 1, "ip_string")
    if not address.valid: return nil
    if family.value == clonglong(PyAF_INET):
        let parts = address.value.split('.')
        if parts.len != 4:
            thmError(m, "OSError", cstring("invalid IPv4 address: " & address.value))
            return nil
        var packed = ""
        for part in parts:
            var num: int
            try:
                num = parseInt(part)
            except ValueError:
                thmError(m, "OSError", cstring("invalid IPv4 address: " & address.value))
                return nil
            if num < 0 or num > 255:
                thmError(m, "OSError", cstring("invalid IPv4 address: " & address.value))
                return nil
            packed.add(char(num))
        let payload = if packed.len == 0: nil else: unsafeAddr packed[0]
        thmData(m, cast[pointer](payload), csize_t(packed.len))
    elif family.value == clonglong(PyAF_INET6):
        thmError(m, "OSError", "inet_pton(AF_INET6) is not implemented")
        nil
    else:
        thmError(m, "OSError", "unknown address family")
        nil

proc inet_ntop(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "inet_ntop", 2, 2): return nil
    let family = intArg(m, args, 0, "address_family")
    if not family.valid: return nil
    if family.value == clonglong(PyAF_INET):
        var length: csize_t = 0
        let raw = thmBytes(m, thmArgsAt(m, args, 1), addr length)
        if raw == nil:
            thmError(m, "TypeError", "packed_ip must be bytes")
            return nil
        if length != 4:
            thmError(m, "ValueError", "packed_ip must be 4 bytes")
            return nil
        let bytes = cast[ptr UncheckedArray[char]](raw)
        let text = $int(uint8(bytes[0])) & "." & $int(uint8(bytes[1])) & "." &
            $int(uint8(bytes[2])) & "." & $int(uint8(bytes[3]))
        thmString(m, cstring(text))
    else:
        thmError(m, "OSError", "inet_ntop is not implemented for this family")
        nil

proc create_connection(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## `create_connection(address, port[, timeout])` - opens a TCP socket,
    ## connects to the loopback address and returns the new socket handle.
    if not checkCount(m, args, "create_connection", 2, 3): return nil
    let address = stringArg(m, args, 0, "address")
    if not address.valid: return nil
    let port = intArg(m, args, 1, "port")
    if not port.valid: return nil
    let checked = portFromArg(m, port.value, 1)
    if not checked.valid: return nil
    var timeout = -1.0
    var hasTimeout = false
    if int(thmArgsCount(m, args)) == 3:
        let parsedTimeout = floatArg(m, args, 2, "timeout")
        if not parsedTimeout.valid: return nil
        if parsedTimeout.value < 0.0:
            thmError(m, "ValueError", "timeout must be non-negative")
            return nil
        timeout = parsedTimeout.value
        hasTimeout = true
    try:
        if not isLoopbackHost(address.value, net.AF_INET):
            thmError(m, "OSError",
                "connections are restricted to loopback addresses")
            return nil
        let nativeSocket = net.newSocket(net.AF_INET, net.SOCK_STREAM,
            net.IPPROTO_TCP, buffered = false)
        let id = registerSocket(nativeSocket, net.AF_INET, net.SOCK_STREAM,
            PyIPPROTO_TCP, net.IPPROTO_TCP)
        if hasTimeout:
            when defined(posix):
                let fd = nativeSocket.getFd()
                let whole = posix.Time(timeout)
                let frac = posix.Suseconds(int(
                    (timeout - float(whole)) * 1_000_000.0))
                var tv = posix.Timeval(tv_sec: whole, tv_usec: frac)
                discard posix.setsockopt(fd, PySOL_SOCKET.cint,
                    PySO_SNDTIMEO.cint, addr tv, SockLen(sizeof(tv)))
                var updated = socketRegistry[id]
                updated.hasTimeout = true
                updated.timeout = timeout
                socketRegistry[id] = updated
        net.connect(nativeSocket, address.value, Port(checked.value))
        thmInt(m, clonglong(id))
    except CatchableError as e:
        socketFailure(m, e)


proc protocolNumber(protocol: net.Protocol): int =
    if protocol == net.IPPROTO_TCP: PyIPPROTO_TCP
    elif protocol == net.IPPROTO_UDP: PyIPPROTO_UDP
    else: PyIPPROTO_IP

proc wrapDescriptor(fd: int, family: net.Domain, socketType: net.SockType,
                    protocol: net.Protocol): int =
    let wrapped = net.newSocket(SocketHandle(fd), family, socketType,
        protocol, buffered = false)
    registerSocket(wrapped, family, socketType, protocolNumber(protocol),
        protocol)

proc socketpair(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## `socketpair([family[, type[, proto]]]) -> [handle, handle]`
    if not checkCount(m, args, "socketpair", 0, 3): return nil
    var family = net.AF_UNIX
    var socketType = net.SOCK_STREAM
    var protocol = int(PyIPPROTO_IP)
    let count = int(thmArgsCount(m, args))
    if count >= 1:
        let value = intArg(m, args, 0, "family")
        if not value.valid: return nil
        if not pythonFamilyToNim(value.value, family):
            thmError(m, "ValueError", "unsupported socket family")
            return nil
    if count >= 2:
        let value = intArg(m, args, 1, "type")
        if not value.valid: return nil
        if not pythonTypeToNim(value.value, socketType):
            thmError(m, "ValueError", "only SOCK_STREAM is supported")
            return nil
    if count >= 3:
        let value = intArg(m, args, 2, "proto")
        if not value.valid: return nil
        if not pythonProtocolToNim(value.value, family, protocol):
            thmError(m, "ValueError", "unsupported socket protocol")
            return nil
    when defined(posix):
        try:
            var fds: array[2, cint]
            let domain = case family
                of net.AF_UNIX: PyAF_UNIX
                of net.AF_INET: PyAF_INET
                else: PyAF_INET6
            let rc = posix.socketpair(domain.cint, int(ord(socketType)).cint,
                protocol.cint, fds)
            if rc != 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
            let nimProtocol = protocolEnum(family, protocol)
            let first = wrapDescriptor(int(fds[0]), family, socketType, nimProtocol)
            let second = wrapDescriptor(int(fds[1]), family, socketType, nimProtocol)
            result = thmList(m)
            if result == nil:
                thmError(m, "RuntimeError", "could not create socketpair result")
                return nil
            let firstValue = thmInt(m, clonglong(first))
            let secondValue = thmInt(m, clonglong(second))
            let firstOk = listAppend(m, result, firstValue)
            let secondOk = if firstOk: listAppend(m, result, secondValue) else: false
            discard thmValueRelease(m, firstValue)
            discard thmValueRelease(m, secondValue)
            if not (firstOk and secondOk):
                discard thmValueRelease(m, result)
                return nil
            return result
        except CatchableError as e:
            socketFailure(m, e)
    else:
        socketFailure(m, newException(IOError, "socketpair is not supported here"))

proc dup(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Duplicate the underlying descriptor of a socket handle.
    if not checkCount(m, args, "dup", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    when defined(posix):
        try:
            let newFd = posix.dup(cint(parsed.state.socket.getFd()))
            if newFd < 0:
                let err = osLastError()
                thmError(m, "OSError", cstring(osErrorMsg(err)))
                return nil
            let id = wrapDescriptor(int(newFd), parsed.state.family,
                parsed.state.socketType, parsed.state.nimProtocol)
            if parsed.state.hasTimeout:
                var updated = socketRegistry[id]
                updated.hasTimeout = true
                updated.timeout = parsed.state.timeout
                socketRegistry[id] = updated
            thmInt(m, clonglong(id))
        except CatchableError as e:
            socketFailure(m, e)
    else:
        socketFailure(m, newException(IOError, "dup is not supported here"))

proc fromfd(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## `fromfd(fd, family, type[, proto]) -> handle`
    if not checkCount(m, args, "fromfd", 3, 4): return nil
    let fdArg = intArg(m, args, 0, "fd")
    if not fdArg.valid: return nil
    if fdArg.value < 0 or fdArg.value > clonglong(high(int)):
        thmError(m, "OverflowError", "invalid file descriptor")
        return nil
    let familyArg = intArg(m, args, 1, "family")
    if not familyArg.valid: return nil
    var family: net.Domain
    if not pythonFamilyToNim(familyArg.value, family):
        thmError(m, "ValueError", "unsupported socket family")
        return nil
    let typeArg = intArg(m, args, 2, "type")
    if not typeArg.valid: return nil
    var socketType: net.SockType
    if not pythonTypeToNim(typeArg.value, socketType):
        thmError(m, "ValueError", "only SOCK_STREAM is supported")
        return nil
    var protocol = 0
    if int(thmArgsCount(m, args)) == 4:
        let protoArg = intArg(m, args, 3, "proto")
        if not protoArg.valid: return nil
        if not pythonProtocolToNim(protoArg.value, family, protocol):
            thmError(m, "ValueError", "unsupported socket protocol")
            return nil
    elif family != net.AF_UNIX:
        protocol = int(PyIPPROTO_TCP)
    try:
        let id = wrapDescriptor(int(fdArg.value), family, socketType,
            protocolEnum(family, protocol))
        thmInt(m, clonglong(id))
    except CatchableError as e:
        socketFailure(m, e)

proc getaddrinfo(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Literal/loopback-only resolver: returns a list of
    ## `[family, socktype, proto, canonname, [host, port]]` entries.
    if not checkCount(m, args, "getaddrinfo", 2, 4): return nil
    let host = stringArg(m, args, 0, "host")
    if not host.valid: return nil
    let portArg = intArg(m, args, 1, "port")
    if not portArg.valid: return nil
    let checkedPort = portFromArg(m, portArg.value, 0)
    if not checkedPort.valid: return nil
    var family = net.AF_INET
    let normalized = host.value.toLowerAscii()
    if normalized == "::1" or normalized == "::":
        family = net.AF_INET6
    elif normalized == "127.0.0.1" or normalized == "localhost" or
            normalized.len == 0:
        family = net.AF_INET
    else:
        thmError(m, "OSError",
            cstring("host not allowed (literal loopback only): " & host.value))
        return nil
    let resolvedHost = if normalized == "localhost" or normalized.len == 0:
        "127.0.0.1"
    else:
        host.value
    if int(thmArgsCount(m, args)) >= 3:
        let value = intArg(m, args, 2, "family")
        if not value.valid: return nil
        if value.value != 0:
            var requested: net.Domain
            if not pythonFamilyToNim(value.value, requested):
                thmError(m, "ValueError", "unsupported socket family")
                return nil
            family = requested

    result = thmList(m)
    if result == nil:
        thmError(m, "RuntimeError", "could not create getaddrinfo result")
        return nil
    let entry = thmList(m)
    if entry == nil:
        discard thmValueRelease(m, result)
        thmError(m, "RuntimeError", "could not create getaddrinfo entry")
        return nil
    let familyValue = thmInt(m, clonglong(
        if family == net.AF_INET6: PyAF_INET6 else: PyAF_INET))
    let typeValue = thmInt(m, clonglong(PySOCK_STREAM))
    let protoValue = thmInt(m, clonglong(PyIPPROTO_TCP))
    let canonValue = thmString(m, cstring(""))
    let finalSockaddr = addressList(m, resolvedHost, checkedPort.value)
    let values = [familyValue, typeValue, protoValue, canonValue, finalSockaddr]
    var ok = true
    for value in values:
        if value == nil or not listAppend(m, entry, value):
            ok = false
        if value != nil:
            discard thmValueRelease(m, value)
    if not ok or not listAppend(m, result, entry):
        discard thmValueRelease(m, entry)
        discard thmValueRelease(m, result)
        thmError(m, "RuntimeError", "could not build getaddrinfo entry")
        return nil
    discard thmValueRelease(m, entry)

proc getdefaulttimeout(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getdefaulttimeout", 0, 0): return nil
    thmNone(m)

proc setdefaulttimeout(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "setdefaulttimeout", 1, 1): return nil
    let value = floatArg(m, args, 0, "timeout")
    if not value.valid: return nil
    if value.value < 0.0:
        thmError(m, "ValueError", "timeout must be non-negative")
        return nil
    thmNone(m)

proc has_ipv6(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "has_ipv6", 0, 0): return nil
    thmBool(m, 1)

proc closeSockets(module: ptr ThmModule) {.cdecl.} =
    for id, state in socketRegistry:
        try:
            net.close(state.socket)
        except CatchableError:
            discard
        if state.ownsUnixPath:
            boundUnixPaths.excl(state.unixPath)
    socketRegistry.clear()
    boundUnixPaths.clear()


const ThmSource = """
error = OSError
gaierror = OSError
herror = OSError
timeout = OSError

class Socket do {
    func __init__(self, family=2, type=1, proto=0) do {
        self._family = family
        self._type = type
        self._proto = proto
        self._fd = _create_socket(family, type, proto)
    }
    func bind(self, address) do {
        if self._family == AF_UNIX do {
            _bind_socket(self._fd, address)
        } else {
            _bind_socket(self._fd, address[0], address[1])
        }
        return none
    }
    func listen(self, backlog=5) do {
        _listen_socket(self._fd, backlog)
        return none
    }
    func accept(self) do {
        result = _accept_connection(self._fd)
        return [_wrap_socket(result[0], self._family, self._type, self._proto), [result[1], result[2]]]
    }
    func connect(self, address) do {
        if self._family == AF_UNIX do {
            _connect_socket(self._fd, address)
        } else {
            _connect_socket(self._fd, address[0], address[1])
        }
        return none
    }
    func send(self, data, flags=0) do {
        return _send_data(self._fd, data, flags)
    }
    func sendall(self, data) do {
        _send_all(self._fd, data)
        return none
    }
    func recv(self, bufsize, flags=0) do {
        return _recv_data(self._fd, bufsize, flags)
    }
    func close(self) do {
        if self._fd != -1 do {
            _close_socket(self._fd)
            self._fd = -1
        }
        return none
    }
    func shutdown(self, how) do {
        _shutdown_socket(self._fd, how)
        return none
    }
    func settimeout(self, timeout) do {
        _set_timeout(self._fd, timeout)
        return none
    }
    func gettimeout(self) do {
        return _get_timeout(self._fd)
    }
    func setblocking(self, flag) do {
        _set_blocking(self._fd, flag)
        return none
    }
    func getblocking(self) do {
        return _get_blocking(self._fd)
    }
    func fileno(self) do {
        return _file_no(self._fd)
    }
    func getsockname(self) do {
        return _get_sock_name(self._fd)
    }
    func getpeername(self) do {
        return _get_peer_name(self._fd)
    }
    func setsockopt(self, level, optname, value) do {
        _set_sock_opt(self._fd, level, optname, value)
        return none
    }
    func getsockopt(self, level, optname) do {
        return _get_sock_opt(self._fd, level, optname)
    }
    func getlocaladdr(self) do {
        return _get_local_addr(self._fd)
    }
    func getpeeraddr(self) do {
        return _get_peer_addr(self._fd)
    }
    func dup(self) do {
        return _wrap_socket(_dup(self._fd), self._family, self._type, self._proto)
    }
    @staticmethod
    func htons(value) do { return _htons(value) }
    @staticmethod
    func ntohs(value) do { return _ntohs(value) }
    @staticmethod
    func gethostname() do { return _get_host_name() }
    @staticmethod
    func getservbyname(name, protocol="tcp") do {
        return _get_serv_by_name(name, protocol)
    }
    @staticmethod
    func getservbyport(port, protocol="tcp") do {
        return _get_serv_by_port(port, protocol)
    }
    @staticmethod
    func inet_aton(address) do { return _inet_a_to_n(address) }
    @staticmethod
    func inet_ntoa(packed) do { return _inet_n_to_a(packed) }
    @staticmethod
    func inet_pton(family, address) do { return _inet_p_to_n(family, address) }
    @staticmethod
    func inet_ntop(family, packed) do { return _inet_n_to_p(family, packed) }
    @staticmethod
    func create_connection(address, port, timeout=none) do {
        if timeout == none do {
            fd = _create_connection(address, port)
        } else {
            fd = _create_connection(address, port, timeout)
        }
        return _wrap_socket(fd, AF_INET, SOCK_STREAM, IPPROTO_TCP)
    }
    @staticmethod
    func setdefaulttimeout(timeout) do {
        return _set_default_timeout(timeout)
    }
    @staticmethod
    func getdefaulttimeout() do { return _get_default_timeout() }
    @staticmethod
    func has_ipv6() do { return _has_i_pv_6() }
    @staticmethod
    func socketpair(family=AF_UNIX, type=SOCK_STREAM, proto=IPPROTO_IP) do {
        fds = _socket_pair(family, type, proto)
        return [
            _wrap_socket(fds[0], family, type, proto),
            _wrap_socket(fds[1], family, type, proto)
        ]
    }
    @staticmethod
    func fromfd(fd, family, type, proto=none) do {
        if proto == none do {
            fd = _from_fd(fd, family, type)
            proto = if family == AF_UNIX do { IPPROTO_IP } else { IPPROTO_TCP }
        } else {
            fd = _from_fd(fd, family, type, proto)
        }
        return _wrap_socket(fd, family, type, proto)
    }
    @staticmethod
    func getaddrinfo(host, port, family=0, type=0) do {
        return _get_addr_info(host, port, family, type)
    }
}

func _wrap_socket(fd, family, type, proto) do {
    s = Socket(family, type, proto)
    _close_socket(s._fd)
    s._fd = fd
    return s
}
"""

proc exportInt(module: ptr ThmModule, name: string, value: int) =
    let item = thmInt(module, clonglong(value))
    if item != nil:
        thmExport(module, cstring(name), item)
        discard thmValueRelease(module, item)

proc thmModuleInit(module: ptr ThmModule): cint
    {.exportc: "thm_module_init", cdecl, dynlib.} =
    thmSocketNimMain()
    thmSetFinalizer(module, closeSockets)

    exportInt(module, "AF_UNSPEC", PyAF_UNSPEC)
    exportInt(module, "AF_UNIX", PyAF_UNIX)
    exportInt(module, "AF_INET", PyAF_INET)
    exportInt(module, "AF_INET6", PyAF_INET6)
    exportInt(module, "SOCK_STREAM", PySOCK_STREAM)
    exportInt(module, "SOCK_DGRAM", PySOCK_DGRAM)
    exportInt(module, "SOCK_RAW", PySOCK_RAW)
    exportInt(module, "IPPROTO_IP", PyIPPROTO_IP)
    exportInt(module, "IPPROTO_TCP", PyIPPROTO_TCP)
    exportInt(module, "IPPROTO_UDP", PyIPPROTO_UDP)
    exportInt(module, "SOL_SOCKET", PySOL_SOCKET)
    exportInt(module, "SO_DEBUG", PySO_DEBUG)
    exportInt(module, "SO_REUSEADDR", PySO_REUSEADDR)
    exportInt(module, "SO_TYPE", PySO_TYPE)
    exportInt(module, "SO_ERROR", PySO_ERROR)
    exportInt(module, "SO_DONTROUTE", PySO_DONTROUTE)
    exportInt(module, "SO_BROADCAST", PySO_BROADCAST)
    exportInt(module, "SO_SNDBUF", PySO_SNDBUF)
    exportInt(module, "SO_RCVBUF", PySO_RCVBUF)
    exportInt(module, "SO_KEEPALIVE", PySO_KEEPALIVE)
    exportInt(module, "SO_OOBINLINE", PySO_OOBINLINE)
    exportInt(module, "SO_REUSEPORT", PySO_REUSEPORT)
    exportInt(module, "SO_LINGER", PySO_LINGER)
    exportInt(module, "SO_RCVTIMEO", PySO_RCVTIMEO)
    exportInt(module, "SO_SNDTIMEO", PySO_SNDTIMEO)
    exportInt(module, "SO_ACCEPTCONN", PySO_ACCEPTCONN)
    exportInt(module, "TCP_NODELAY", PyTCP_NODELAY)
    exportInt(module, "IPV6_V6ONLY", PyIPV6_V6ONLY)
    exportInt(module, "SHUT_RD", PySHUT_RD)
    exportInt(module, "SHUT_WR", PySHUT_WR)
    exportInt(module, "SHUT_RDWR", PySHUT_RDWR)
    exportInt(module, "MSG_PEEK", PyMSG_PEEK)
    exportInt(module, "MSG_NOSIGNAL", PyMSG_NOSIGNAL)
    exportInt(module, "MSG_DONTWAIT", PyMSG_DONTWAIT)

    # Private callbacks used by the Socket class implementation.
    thmFunction(module, "_create_socket", socket, 0, 3)
    thmFunction(module, "_bind_socket", bindSocket, 2, 3)
    thmFunction(module, "_listen_socket", listen, 1, 2)
    thmFunction(module, "_accept_connection", accept, 1, 1)
    thmFunction(module, "_connect_socket", connect, 2, 3)
    thmFunction(module, "_send_data", send, 2, 3)
    thmFunction(module, "_send_all", sendall, 2, 2)
    thmFunction(module, "_recv_data", recv, 2, 3)
    thmFunction(module, "_close_socket", close, 1, 1)
    thmFunction(module, "_get_sock_name", getsockname, 1, 1)
    thmFunction(module, "_get_peer_name", getpeername, 1, 1)
    thmFunction(module, "_get_local_addr", getlocaladdr, 1, 1)
    thmFunction(module, "_get_peer_addr", getpeeraddr, 1, 1)
    thmFunction(module, "_shutdown_socket", shutdown, 2, 2)
    thmFunction(module, "_set_timeout", settimeout, 2, 2)
    thmFunction(module, "_get_timeout", gettimeout, 1, 1)
    thmFunction(module, "_set_blocking", setblocking, 2, 2)
    thmFunction(module, "_get_blocking", getblocking, 1, 1)
    thmFunction(module, "_file_no", fileno, 1, 1)
    thmFunction(module, "_set_sock_opt", setsockopt, 4, 4)
    thmFunction(module, "_get_sock_opt", getsockopt, 3, 3)
    thmFunction(module, "_htons", htons, 1, 1)
    thmFunction(module, "_ntohs", ntohs, 1, 1)
    thmFunction(module, "_get_host_name", gethostname, 0, 0)
    thmFunction(module, "_get_serv_by_name", getservbyname, 1, 2)
    thmFunction(module, "_get_serv_by_port", getservbyport, 1, 2)
    thmFunction(module, "_inet_a_to_n", inet_aton, 1, 1)
    thmFunction(module, "_inet_n_to_a", inet_ntoa, 1, 1)
    thmFunction(module, "_inet_p_to_n", inet_pton, 2, 2)
    thmFunction(module, "_inet_n_to_p", inet_ntop, 2, 2)
    thmFunction(module, "_create_connection", create_connection, 2, 3)
    thmFunction(module, "_set_default_timeout", setdefaulttimeout, 1, 1)
    thmFunction(module, "_get_default_timeout", getdefaulttimeout, 0, 0)
    thmFunction(module, "_has_i_pv_6", has_ipv6, 0, 0)
    thmFunction(module, "_socket_pair", socketpair, 0, 3)
    thmFunction(module, "_dup", dup, 1, 1)
    thmFunction(module, "_from_fd", fromfd, 3, 4)
    thmFunction(module, "_get_addr_info", getaddrinfo, 2, 4)

    thmSource(module, cstring(ThmSource))
    0
