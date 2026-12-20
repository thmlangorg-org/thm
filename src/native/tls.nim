## Native Thm `tls` module.
##
## The public interface is class-based, mirroring the `socket` module:
## `SSLContext` owns a native context and `SSLSocket` owns a TLS session that
## wraps an existing socket descriptor. The underscored native callbacks are
## private implementation details used by the Thm classes.
##
## The backend is the system OpenSSL shared library (`libssl` / `libcrypto`),
## loaded at runtime with `dynlib`, so the module builds without OpenSSL
## headers and without linking OpenSSL at link time.
##
## Safety policy:
##   * Each send/receive payload is capped at 1 MiB.
##   * Client contexts enable certificate and hostname verification by
##     default and use the system default trust paths.

import std/dynlib
import std/net
import std/os
import std/osproc
import std/posix
import std/strutils
import std/tables

import ../ABI/thm_abi

{.emit: "void thmTlsNimMain(void);".}
proc thmTlsNimMain() {.cdecl, importc, nodecl.}

{.emit: """
#include <errno.h>
static void thmTlsClearErrno(void) { errno = 0; }
""".}
proc clearTlsErrno() {.cdecl, importc: "thmTlsClearErrno", nodecl.}

const
    MaxPayload = 1_048_576

# ---------------------------------------------------------------------------
# OpenSSL constants (OpenSSL 3.x public headers)
# ---------------------------------------------------------------------------

const
    SslVerifyNone = cint(0)
    SslVerifyPeer = cint(1)
    SslVerifyFailIfNoPeerCert = cint(2)
    SslVerifyClientOnce = cint(4)

    SslErrorNone = cint(0)
    SslErrorSsl = cint(1)
    SslErrorWantRead = cint(2)
    SslErrorWantWrite = cint(3)
    SslErrorWantX509Lookup = cint(4)
    SslErrorSyscall = cint(5)
    SslErrorZeroReturn = cint(6)
    SslErrorWantConnect = cint(7)
    SslErrorWantAccept = cint(8)
    SslErrorWantAsync = cint(9)
    SslErrorWantAsyncJob = cint(10)
    SslErrorWantClientHelloCb = cint(11)
    SslErrorWantRetryVerify = cint(12)

    SslCtrlMode = cint(33)
    SslCtrlSetReadAhead = cint(41)
    SslCtrlSetSessCacheMode = cint(44)
    SslCtrlSetTlsextHostname = cint(55)
    SslCtrlSetMinProtoVersion = cint(123)
    SslCtrlSetMaxProtoVersion = cint(124)

    SslSessCacheOff = clong(0)
    SslSessCacheClient = clong(1)
    SslSessCacheServer = clong(2)
    SslSessCacheBoth = clong(3)
    SslSessCacheNoInternalLookup = clong(256)
    SslSessCacheNoInternalStore = clong(512)

    SslModeEnablePartialWrite = culong(0x00000001'u32)
    SslModeAcceptMovingWriteBuffer = culong(0x00000002'u32)
    SslModeAutoRetry = culong(0x00000004'u32)

    SslOpNoSslv3 = culong(cuint(1) shl 25)
    SslOpNoTlsv1 = culong(cuint(1) shl 26)
    SslOpNoTlsv1_2 = culong(cuint(1) shl 27)
    SslOpNoTlsv1_1 = culong(cuint(1) shl 28)
    SslOpNoTlsv1_3 = culong(cuint(1) shl 29)
    SslOpNoRenegotiation = culong(cuint(1) shl 30)
    SslOpNoCompression = culong(cuint(1) shl 17)
    SslOpNoTicket = culong(cuint(1) shl 14)
    SslOpCipherServerPreference = culong(cuint(1) shl 22)
    SslOpLegacyServerConnect = culong(cuint(1) shl 2)
    SslOpAll = culong(0x00080000'u32) or SslOpNoCompression

    SslFiletypePem = cint(1)
    SslFiletypeAsn1 = cint(2)

    SslVersion30 = cint(0x0300)
    SslVersion31 = cint(0x0301)
    SslVersion32 = cint(0x0302)
    SslVersion33 = cint(0x0303)
    SslVersion34 = cint(0x0304)

    X509VerifyOk = clong(0)
    X509VErrCertExpired = clong(10)
    X509VErrSelfSignedInChain = clong(19)
    X509VErrUnableToGetIssuerCertLocally = clong(20)
    X509VErrCertUntrusted = clong(27)
    X509VErrHostnameMismatch = clong(62)
    X509VErrIpAddressMismatch = clong(64)

    X509VFlagPartialChain = culong(0x00080000'u32)
    X509VFlagNoCheckTime = culong(0x00200000'u32)

    BioCtrlInfo = cint(3)
    IbDeleteBat = cint(0x0400)

    OidCommonName = cint(13)
    OidOrganizationName = cint(17)
    OidOrganizationalUnitName = cint(18)
    OidCountryName = cint(6)

# ---------------------------------------------------------------------------
# OpenSSL C bindings (runtime loaded)
# ---------------------------------------------------------------------------

type
    SslCtx {.importc: "struct ssl_ctx_st", incompleteStruct.} = object
    Ssl {.importc: "struct ssl_st", incompleteStruct.} = object
    SslMethod {.importc: "struct ssl_method_st", incompleteStruct.} = object
    X509 {.importc: "struct x509_st", incompleteStruct.} = object
    X509Store {.importc: "struct x509_store_st", incompleteStruct.} = object
    X509VerifyParam {.importc: "struct X509_VERIFY_PARAM_st", incompleteStruct.} = object
    SslCipher {.importc: "struct ssl_cipher_st", incompleteStruct.} = object
    Bio {.importc: "struct bio_st", incompleteStruct.} = object
    Asn1Integer {.importc: "struct asn1_string_st", incompleteStruct.} = object
    Asn1Time {.importc: "struct asn1_string_st", incompleteStruct.} = object
    Asn1String {.importc: "struct asn1_string_st", incompleteStruct.} = object
    X509Name {.importc: "struct X509_name_st", incompleteStruct.} = object
    X509NameEntry {.importc: "struct X509_name_entry_st", incompleteStruct.} = object
    Asn1Object {.importc: "struct asn1_object_st", incompleteStruct.} = object

    SslPtr = ptr Ssl
    SslCtxPtr = ptr SslCtx
    SslMethodPtr = ptr SslMethod
    X509Ptr = ptr X509
    X509StorePtr = ptr X509Store
    X509VerifyParamPtr = ptr X509VerifyParam
    SslCipherPtr = ptr SslCipher
    BioPtr = ptr Bio
    X509NamePtr = ptr X509Name
    X509NameEntryPtr = ptr X509NameEntry
    Asn1ObjectPtr = ptr Asn1Object

    PemPasswordCb = proc(buf: cstring, size: cint, rwflag: cint,
                         userdata: pointer): cint {.cdecl.}

    TlsApi = object
        libSsl, libCrypto: LibHandle
        loaded: bool
        # ssl
        tlsClientMethod: proc(): SslMethodPtr {.cdecl.}
        tlsServerMethod: proc(): SslMethodPtr {.cdecl.}
        tlsMethod: proc(): SslMethodPtr {.cdecl.}
        sslCtxNew: proc(methodPtr: SslMethodPtr): SslCtxPtr {.cdecl.}
        sslCtxFree: proc(ctx: SslCtxPtr) {.cdecl.}
        sslCtxCtrl: proc(ctx: SslCtxPtr, cmd: cint, larg: clong,
                         parg: pointer): clong {.cdecl.}
        sslCtxSetVerify: proc(ctx: SslCtxPtr, mode: cint, cb: pointer) {.cdecl.}
        sslCtxSetVerifyDepth: proc(ctx: SslCtxPtr, depth: cint) {.cdecl.}
        sslCtxLoadVerifyLocations: proc(ctx: SslCtxPtr, cafile, capath: cstring): cint {.cdecl.}
        sslCtxSetDefaultVerifyPaths: proc(ctx: SslCtxPtr): cint {.cdecl.}
        sslCtxUseCertificateFile: proc(ctx: SslCtxPtr, file: cstring, typ: cint): cint {.cdecl.}
        sslCtxUseCertificateChainFile: proc(ctx: SslCtxPtr, file: cstring): cint {.cdecl.}
        sslCtxUsePrivateKeyFile: proc(ctx: SslCtxPtr, file: cstring, typ: cint): cint {.cdecl.}
        sslCtxCheckPrivateKey: proc(ctx: SslCtxPtr): cint {.cdecl.}
        sslCtxSetDefaultPasswdCb: proc(ctx: SslCtxPtr, cb: PemPasswordCb) {.cdecl.}
        sslCtxSetDefaultPasswdCbUserdata: proc(ctx: SslCtxPtr, data: pointer) {.cdecl.}
        sslCtxSetCipherList: proc(ctx: SslCtxPtr, list: cstring): cint {.cdecl.}
        sslCtxSetCiphersuites: proc(ctx: SslCtxPtr, list: cstring): cint {.cdecl.}
        sslCtxGetCertStore: proc(ctx: SslCtxPtr): X509StorePtr {.cdecl.}
        sslCtxSetOptions: proc(ctx: SslCtxPtr, opts: culong): culong {.cdecl.}
        sslCtxClearOptions: proc(ctx: SslCtxPtr, opts: culong): culong {.cdecl.}
        sslCtxSetAlpnProtos: proc(ctx: SslCtxPtr, data: ptr byte, len: cuint): cint {.cdecl.}
        sslCtxSetSecurityLevel: proc(ctx: SslCtxPtr, level: cint) {.cdecl.}
        sslCtxGet0Param: proc(ctx: SslCtxPtr): X509VerifyParamPtr {.cdecl.}
        sslNew: proc(ctx: SslCtxPtr): SslPtr {.cdecl.}
        sslFree: proc(ssl: SslPtr) {.cdecl.}
        sslSetFd: proc(ssl: SslPtr, fd: cint): cint {.cdecl.}
        sslSetConnectState: proc(ssl: SslPtr) {.cdecl.}
        sslSetAcceptState: proc(ssl: SslPtr) {.cdecl.}
        sslDoHandshake: proc(ssl: SslPtr): cint {.cdecl.}
        sslGetError: proc(ssl: SslPtr, ret: cint): cint {.cdecl.}
        sslRead: proc(ssl: SslPtr, buf: pointer, num: cint): cint {.cdecl.}
        sslWrite: proc(ssl: SslPtr, buf: pointer, num: cint): cint {.cdecl.}
        sslShutdown: proc(ssl: SslPtr): cint {.cdecl.}
        sslPending: proc(ssl: SslPtr): cint {.cdecl.}
        sslCtrl: proc(ssl: SslPtr, cmd: cint, larg: clong, parg: pointer): clong {.cdecl.}
        sslGetVersion: proc(ssl: SslPtr): cstring {.cdecl.}
        sslGetCurrentCipher: proc(ssl: SslPtr): SslCipherPtr {.cdecl.}
        sslGet1PeerCertificate: proc(ssl: SslPtr): X509Ptr {.cdecl.}
        sslGetVerifyResult: proc(ssl: SslPtr): clong {.cdecl.}
        sslGet0AlpnSelected: proc(ssl: SslPtr, data: ptr ptr byte, len: ptr cuint) {.cdecl.}
        sslSessionReused: proc(ssl: SslPtr): cint {.cdecl.}
        sslGetServername: proc(ssl: SslPtr, typ: cint): cstring {.cdecl.}
        sslGet0Param: proc(ssl: SslPtr): X509VerifyParamPtr {.cdecl.}
        sslSet1Host: proc(ssl: SslPtr, host: cstring): cint {.cdecl.}
        sslCipherGetName: proc(c: SslCipherPtr): cstring {.cdecl.}
        sslCipherGetVersion: proc(c: SslCipherPtr): cstring {.cdecl.}
        sslCipherGetBits: proc(c: SslCipherPtr, algBits: ptr cint, bits: ptr cint): cint {.cdecl.}
        # crypto
        x509StoreSetFlags: proc(store: X509StorePtr, flags: culong): cint {.cdecl.}
        x509StoreAddCert: proc(store: X509StorePtr, cert: X509Ptr): cint {.cdecl.}
        x509StoreLoadLocations: proc(store: X509StorePtr, file, path: cstring): cint {.cdecl.}
        x509StoreNew: proc(): X509StorePtr {.cdecl.}
        x509StoreFree: proc(store: X509StorePtr) {.cdecl.}
        bioNewMemBuf: proc(buf: pointer, len: cint): BioPtr {.cdecl.}
        bioSMem: proc(): pointer {.cdecl.}
        bioNew: proc(meth: pointer): BioPtr {.cdecl.}
        bioFree: proc(b: BioPtr): cint {.cdecl.}
        bioCtrl: proc(b: BioPtr, cmd: cint, larg: clong, parg: pointer): clong {.cdecl.}
        pemReadBioX509: proc(b: BioPtr, x: ptr X509Ptr, cb: PemPasswordCb,
                             u: pointer): X509Ptr {.cdecl.}
        x509Free: proc(x: X509Ptr) {.cdecl.}
        x509GetSubjectName: proc(x: X509Ptr): X509NamePtr {.cdecl.}
        x509GetIssuerName: proc(x: X509Ptr): X509NamePtr {.cdecl.}
        x509Get0SerialNumber: proc(x: X509Ptr): ptr Asn1Integer {.cdecl.}
        x509Get0NotBefore: proc(x: X509Ptr): ptr Asn1Time {.cdecl.}
        x509Get0NotAfter: proc(x: X509Ptr): ptr Asn1Time {.cdecl.}
        x509NameGetTextByNid: proc(name: X509NamePtr, nid: cint, buf: cstring,
                                  size: cint): cint {.cdecl.}
        x509NameEntryCount: proc(name: X509NamePtr): cint {.cdecl.}
        x509NameGetEntry: proc(name: X509NamePtr, index: cint): X509NameEntryPtr {.cdecl.}
        x509NameEntryGetObject: proc(entry: X509NameEntryPtr): Asn1ObjectPtr {.cdecl.}
        x509NameEntryGetData: proc(entry: X509NameEntryPtr): ptr Asn1String {.cdecl.}
        objObj2nid: proc(obj: Asn1ObjectPtr): cint {.cdecl.}
        objNid2sn: proc(nid: cint): cstring {.cdecl.}
        asn1StringLength: proc(s: ptr Asn1String): cint {.cdecl.}
        asn1StringGet0Data: proc(s: ptr Asn1String): ptr byte {.cdecl.}
        asn1StringToString: proc(outBuf: ptr pointer, s: ptr Asn1String): cint {.cdecl.}
        i2aAsn1Integer: proc(outBio: BioPtr, num: ptr Asn1Integer): cint {.cdecl.}
        asn1TimePrint: proc(outBio: BioPtr, t: ptr Asn1Time): cint {.cdecl.}
        openSslVersion: proc(typ: cint): cstring {.cdecl.}
        cryptoFree: proc(p: pointer, file: cstring, line: cint) {.cdecl.}
        errGetError: proc(): culong {.cdecl.}
        errErrorStringN: proc(err: culong, buf: cstring, len: csize_t) {.cdecl.}
        errClearError: proc() {.cdecl.}
        x509VerifyCertErrorString: proc(err: cint): cstring {.cdecl.}
        x509VerifyParamSet1Host: proc(param: X509VerifyParamPtr, host: cstring): cint {.cdecl.}
        x509VerifyParamSetHostflags: proc(param: X509VerifyParamPtr,
                                          flags: cuint) {.cdecl.}
        x509VerifyParamSet1IpAsc: proc(param: X509VerifyParamPtr,
                                       ip: cstring): cint {.cdecl.}
        x509VerifyParamSetFlags: proc(param: X509VerifyParamPtr,
                                      flags: culong): cint {.cdecl.}
        x509VerifyParamClearFlags: proc(param: X509VerifyParamPtr,
                                        flags: culong): cint {.cdecl.}
        x509VerifyParamGetFlags: proc(param: X509VerifyParamPtr): culong {.cdecl.}
        x509VerifyParamSetDepth: proc(param: X509VerifyParamPtr, depth: cint) {.cdecl.}
        randBytes: proc(buf: ptr byte, num: cint): cint {.cdecl.}

var tlsApi: TlsApi
var tlsLoaded = false
var tlsLoadError = ""

proc loadTlsApi(): bool =
    if tlsLoaded:
        return tlsLoadError.len == 0
    tlsLoaded = true
    when defined(windows):
        const libraryPairs = [
            ("libssl-3-x64.dll", "libcrypto-3-x64.dll"),
            ("libssl-3.dll", "libcrypto-3.dll"),
            ("ssl.dll", "crypto.dll")
        ]
    elif defined(macosx):
        const libraryPairs = [
            ("libssl.3.dylib", "libcrypto.3.dylib"),
            ("libssl.dylib", "libcrypto.dylib")
        ]
    else:
        const libraryPairs = [
            ("libssl.so.3", "libcrypto.so.3"),
            ("libssl.so", "libcrypto.so"),
            ("libssl.so.1.1", "libcrypto.so.1.1")
        ]

    var sslName = ""
    var cryptoName = ""
    var attempted = ""
    for pair in libraryPairs:
        if attempted.len > 0:
            attempted.add(", ")
        attempted.add(pair[0] & "+" & pair[1])
        tlsApi.libSsl = loadLib(pair[0])
        if tlsApi.libSsl == nil:
            continue
        tlsApi.libCrypto = loadLib(pair[1])
        if tlsApi.libCrypto != nil:
            sslName = pair[0]
            cryptoName = pair[1]
            break
        tlsApi.libSsl = nil
    if tlsApi.libSsl == nil:
        tlsLoadError = "could not load libssl (OpenSSL); attempted: " &
            attempted
        return false

    template bindSsl(field: untyped, symbol: string) =
        let raw = symAddr(tlsApi.libSsl, symbol)
        if raw == nil:
            if tlsLoadError.len == 0:
                tlsLoadError = "missing OpenSSL symbol: " & symbol
        else:
            tlsApi.field = cast[type(tlsApi.field)](raw)
    bindSsl(tlsClientMethod, "TLS_client_method")
    bindSsl(tlsServerMethod, "TLS_server_method")
    bindSsl(tlsMethod, "TLS_method")
    bindSsl(sslCtxNew, "SSL_CTX_new")
    bindSsl(sslCtxFree, "SSL_CTX_free")
    bindSsl(sslCtxCtrl, "SSL_CTX_ctrl")
    bindSsl(sslCtxSetVerify, "SSL_CTX_set_verify")
    bindSsl(sslCtxSetVerifyDepth, "SSL_CTX_set_verify_depth")
    bindSsl(sslCtxLoadVerifyLocations, "SSL_CTX_load_verify_locations")
    bindSsl(sslCtxSetDefaultVerifyPaths, "SSL_CTX_set_default_verify_paths")
    bindSsl(sslCtxUseCertificateFile, "SSL_CTX_use_certificate_file")
    bindSsl(sslCtxUseCertificateChainFile, "SSL_CTX_use_certificate_chain_file")
    bindSsl(sslCtxUsePrivateKeyFile, "SSL_CTX_use_PrivateKey_file")
    bindSsl(sslCtxCheckPrivateKey, "SSL_CTX_check_private_key")
    bindSsl(sslCtxSetDefaultPasswdCb, "SSL_CTX_set_default_passwd_cb")
    bindSsl(sslCtxSetDefaultPasswdCbUserdata,
            "SSL_CTX_set_default_passwd_cb_userdata")
    bindSsl(sslCtxSetCipherList, "SSL_CTX_set_cipher_list")
    bindSsl(sslCtxSetCiphersuites, "SSL_CTX_set_ciphersuites")
    bindSsl(sslCtxGetCertStore, "SSL_CTX_get_cert_store")
    bindSsl(sslCtxSetOptions, "SSL_CTX_set_options")
    bindSsl(sslCtxClearOptions, "SSL_CTX_clear_options")
    bindSsl(sslCtxSetAlpnProtos, "SSL_CTX_set_alpn_protos")
    bindSsl(sslCtxSetSecurityLevel, "SSL_CTX_set_security_level")
    bindSsl(sslCtxGet0Param, "SSL_CTX_get0_param")
    bindSsl(sslNew, "SSL_new")
    bindSsl(sslFree, "SSL_free")
    bindSsl(sslSetFd, "SSL_set_fd")
    bindSsl(sslSetConnectState, "SSL_set_connect_state")
    bindSsl(sslSetAcceptState, "SSL_set_accept_state")
    bindSsl(sslDoHandshake, "SSL_do_handshake")
    bindSsl(sslGetError, "SSL_get_error")
    bindSsl(sslRead, "SSL_read")
    bindSsl(sslWrite, "SSL_write")
    bindSsl(sslShutdown, "SSL_shutdown")
    bindSsl(sslPending, "SSL_pending")
    bindSsl(sslCtrl, "SSL_ctrl")
    bindSsl(sslGetVersion, "SSL_get_version")
    bindSsl(sslGetCurrentCipher, "SSL_get_current_cipher")
    let peerCertificateSymbol = symAddr(tlsApi.libSsl,
        "SSL_get1_peer_certificate")
    if peerCertificateSymbol == nil:
        let legacyPeerCertificateSymbol = symAddr(tlsApi.libSsl,
            "SSL_get_peer_certificate")
        if legacyPeerCertificateSymbol == nil:
            if tlsLoadError.len == 0:
                tlsLoadError = "missing OpenSSL symbol: SSL_get1_peer_certificate"
        else:
            tlsApi.sslGet1PeerCertificate =
                cast[type(tlsApi.sslGet1PeerCertificate)](
                    legacyPeerCertificateSymbol)
    else:
        tlsApi.sslGet1PeerCertificate =
            cast[type(tlsApi.sslGet1PeerCertificate)](peerCertificateSymbol)
    bindSsl(sslGetVerifyResult, "SSL_get_verify_result")
    bindSsl(sslGet0AlpnSelected, "SSL_get0_alpn_selected")
    bindSsl(sslSessionReused, "SSL_session_reused")
    bindSsl(sslGetServername, "SSL_get_servername")
    bindSsl(sslGet0Param, "SSL_get0_param")
    bindSsl(sslSet1Host, "SSL_set1_host")
    bindSsl(sslCipherGetName, "SSL_CIPHER_get_name")
    bindSsl(sslCipherGetVersion, "SSL_CIPHER_get_version")
    bindSsl(sslCipherGetBits, "SSL_CIPHER_get_bits")

    template bindCrypto(field: untyped, symbol: string) =
        let raw = symAddr(tlsApi.libCrypto, symbol)
        if raw == nil:
            if tlsLoadError.len == 0:
                tlsLoadError = "missing OpenSSL symbol: " & symbol
        else:
            tlsApi.field = cast[type(tlsApi.field)](raw)
    bindCrypto(x509StoreSetFlags, "X509_STORE_set_flags")
    bindCrypto(x509StoreAddCert, "X509_STORE_add_cert")
    bindCrypto(x509StoreLoadLocations, "X509_STORE_load_locations")
    bindCrypto(x509StoreNew, "X509_STORE_new")
    bindCrypto(x509StoreFree, "X509_STORE_free")
    bindCrypto(bioNewMemBuf, "BIO_new_mem_buf")
    bindCrypto(bioSMem, "BIO_s_mem")
    bindCrypto(bioNew, "BIO_new")
    bindCrypto(bioFree, "BIO_free")
    bindCrypto(bioCtrl, "BIO_ctrl")
    bindCrypto(pemReadBioX509, "PEM_read_bio_X509")
    bindCrypto(x509Free, "X509_free")
    bindCrypto(x509GetSubjectName, "X509_get_subject_name")
    bindCrypto(x509GetIssuerName, "X509_get_issuer_name")
    bindCrypto(x509Get0SerialNumber, "X509_get0_serialNumber")
    bindCrypto(x509Get0NotBefore, "X509_get0_notBefore")
    bindCrypto(x509Get0NotAfter, "X509_get0_notAfter")
    bindCrypto(x509NameGetTextByNid, "X509_NAME_get_text_by_NID")
    bindCrypto(x509NameEntryCount, "X509_NAME_entry_count")
    bindCrypto(x509NameGetEntry, "X509_NAME_get_entry")
    bindCrypto(x509NameEntryGetObject, "X509_NAME_ENTRY_get_object")
    bindCrypto(x509NameEntryGetData, "X509_NAME_ENTRY_get_data")
    bindCrypto(objObj2nid, "OBJ_obj2nid")
    bindCrypto(objNid2sn, "OBJ_nid2sn")
    bindCrypto(asn1StringLength, "ASN1_STRING_length")
    bindCrypto(asn1StringGet0Data, "ASN1_STRING_get0_data")
    bindCrypto(asn1StringToString, "ASN1_STRING_to_UTF8")
    bindCrypto(i2aAsn1Integer, "i2a_ASN1_INTEGER")
    bindCrypto(asn1TimePrint, "ASN1_TIME_print")
    bindCrypto(openSslVersion, "OpenSSL_version")
    bindCrypto(cryptoFree, "CRYPTO_free")
    bindCrypto(errGetError, "ERR_get_error")
    bindCrypto(errErrorStringN, "ERR_error_string_n")
    bindCrypto(errClearError, "ERR_clear_error")
    bindCrypto(x509VerifyCertErrorString, "X509_verify_cert_error_string")
    bindCrypto(x509VerifyParamSet1Host, "X509_VERIFY_PARAM_set1_host")
    bindCrypto(x509VerifyParamSetHostflags, "X509_VERIFY_PARAM_set_hostflags")
    bindCrypto(x509VerifyParamSet1IpAsc, "X509_VERIFY_PARAM_set1_ip_asc")
    bindCrypto(x509VerifyParamSetFlags, "X509_VERIFY_PARAM_set_flags")
    bindCrypto(x509VerifyParamClearFlags, "X509_VERIFY_PARAM_clear_flags")
    bindCrypto(x509VerifyParamGetFlags, "X509_VERIFY_PARAM_get_flags")
    bindCrypto(x509VerifyParamSetDepth, "X509_VERIFY_PARAM_set_depth")
    bindCrypto(randBytes, "RAND_bytes")
    tlsLoadError.len == 0

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

type
    ContextState = object
        ctx: SslCtxPtr
        serverSide: bool
        verifyMode: cint
        verifyDepth: cint
        checkHostname: bool
        cafile: string
        capath: string

        minVersion: cint
        maxVersion: cint
        options: culong
        alpn: seq[string]
        cipherList: string
        ciphersuites: string
        securityLevel: cint

    SocketState = object
        ssl: SslPtr
        ctx: SslCtxPtr
        ownedCtx: bool
        fd: cint
        serverSide: bool
        hostname: string
        connected: bool
        shutdownDone: bool

var contextRegistry = initTable[int, ContextState]()
var socketRegistry = initTable[int, SocketState]()
var nextContextId = 1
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

proc boolArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
             name: string): tuple[value: bool, valid: bool] =
    var ok: cint = 0
    let value = thmAsBool(m, thmArgsAt(m, args, cint(index)), addr ok)
    if ok == 0:
        thmError(m, "TypeError", cstring(name & " must be a bool"))
        return (false, false)
    (value != 0, true)

proc dataArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
             data: var string): bool =
    var length: csize_t = 0
    let raw = thmBytes(m, thmArgsAt(m, args, cint(index)), addr length)
    if raw == nil:
        thmError(m, "TypeError", "data must be a string or bytes value")
        return false
    if length > csize_t(MaxPayload):
        thmError(m, "ValueError", "TLS payload may not exceed 1 MiB")
        return false
    data = newString(int(length))
    if length > 0:
        copyMem(addr data[0], raw, int(length))
    true

proc bytesArg(m: ptr ThmModule, args: ptr ThmArgs, index: int,
              data: var seq[byte]): bool =
    var length: csize_t = 0
    let raw = thmBytes(m, thmArgsAt(m, args, cint(index)), addr length)
    if raw == nil:
        thmError(m, "TypeError", "data must be a string or bytes value")
        return false
    if length > csize_t(4 * 1_048_576):
        thmError(m, "ValueError", "certificate data may not exceed 4 MiB")
        return false
    data = newSeq[byte](int(length))
    if length > 0:
        copyMem(addr data[0], raw, int(length))
    true

proc contextIdArg(m: ptr ThmModule, args: ptr ThmArgs,
                  index: int): tuple[id: int, valid: bool] =
    let parsed = intArg(m, args, index, "context")
    if not parsed.valid:
        return (0, false)
    if parsed.value < 1 or parsed.value > clonglong(high(int)):
        thmError(m, "OSError", "invalid TLS context handle")
        return (0, false)
    let id = int(parsed.value)
    if id notin contextRegistry:
        thmError(m, "OSError", "TLS context is closed or unknown")
        return (0, false)
    (id, true)

proc socketIdArg(m: ptr ThmModule, args: ptr ThmArgs,
                 index: int): tuple[id: int, valid: bool] =
    let parsed = intArg(m, args, index, "socket")
    if not parsed.valid:
        return (0, false)
    if parsed.value < 1 or parsed.value > clonglong(high(int)):
        thmError(m, "OSError", "invalid TLS socket handle")
        return (0, false)
    let id = int(parsed.value)
    if id notin socketRegistry:
        thmError(m, "OSError", "TLS socket is closed or unknown")
        return (0, false)
    (id, true)

# ---------------------------------------------------------------------------
# OpenSSL error reporting
# ---------------------------------------------------------------------------

proc popSslErrors(): string =
    if tlsApi.errGetError == nil:
        return ""
    var messages: seq[string] = @[]
    var buf: array[256, char]
    while true:
        let err = tlsApi.errGetError()
        if err == 0:
            break
        tlsApi.errErrorStringN(err, cast[cstring](addr buf[0]), csize_t(buf.len))
        let text = $cast[cstring](addr buf[0])
        if text.len > 0:
            messages.add(text)
        if messages.len >= 4:
            tlsApi.errClearError()
            break
    messages.join(": ")

proc lastSslError(): string =
    let text = popSslErrors()
    if text.len > 0: text else: "unknown OpenSSL error"

proc sslFailure(m: ptr ThmModule, message: string): ptr ThmValue =
    thmError(m, "SSLError", cstring(message))
    nil

proc sslSyscallFailure(m: ptr ThmModule, what: string): ptr ThmValue =
    let err = osLastError()
    let detail = popSslErrors()
    if err == OSErrorCode(0):
        if detail.len == 0:
            thmError(m, "SSLEOFError",
                cstring(what & ": connection closed without TLS close_notify"))
        else:
            thmError(m, "SSLError", cstring(what & ": " & detail))
    else:
        var message = what & ": " & osErrorMsg(err)
        if detail.len > 0:
            message.add(" (" & detail & ")")
        thmError(m, "OSError", cstring(message))
    nil

proc checkLoaded(m: ptr ThmModule): bool =
    if loadTlsApi():
        return true
    thmError(m, "SSLError", cstring(tlsLoadError))
    false

# ---------------------------------------------------------------------------
# Certificate helpers
# ---------------------------------------------------------------------------

proc readLocalFile(path: string): string =
    if path.len == 0 or not fileExists(path):
        return ""
    try:
        result = readFile(path)
    except CatchableError:
        result = ""

proc x509NameText(name: X509NamePtr, nid: cint): string =
    if name == nil or tlsApi.x509NameGetTextByNid == nil:
        return ""
    var buffer: array[512, char]
    let length = tlsApi.x509NameGetTextByNid(name, nid, cast[cstring](addr buffer[0]),
        cint(buffer.len))
    if length < 0:
        return ""
    let size = min(int(length), buffer.len)
    result = newString(size)
    if size > 0:
        copyMem(addr result[0], addr buffer[0], size)

proc asn1StringText(data: ptr Asn1String): string =
    if data == nil or tlsApi.asn1StringToString == nil:
        return ""
    var utf8: ptr UncheckedArray[byte] = nil
    let length = tlsApi.asn1StringToString(cast[ptr pointer](addr utf8), data)
    if length <= 0 or utf8 == nil:
        return ""
    result = newString(int(length))
    copyMem(addr result[0], addr utf8[0], int(length))
    if tlsApi.cryptoFree != nil:
        tlsApi.cryptoFree(cast[pointer](utf8), "thm_tls".cstring, 0.cint)

proc x509NamePairs(name: X509NamePtr): seq[tuple[key, value: string]] =
    if name == nil or tlsApi.x509NameEntryCount == nil:
        return @[]
    let count = int(tlsApi.x509NameEntryCount(name))
    for index in 0 ..< count:
        let entry = tlsApi.x509NameGetEntry(name, cint(index))
        if entry == nil:
            continue
        let obj = tlsApi.x509NameEntryGetObject(entry)
        let data = tlsApi.x509NameEntryGetData(entry)
        if obj == nil or data == nil:
            continue
        let nid = tlsApi.objObj2nid(obj)
        let shortName = if nid > 0 and tlsApi.objNid2sn != nil:
            $tlsApi.objNid2sn(nid)
        else:
            ""
        let text = asn1StringText(data)
        let key = if shortName.len > 0: shortName else: "UNKNOWN"
        result.add((key: key, value: text))

proc newMemBio(): BioPtr =
    if tlsApi.bioSMem == nil or tlsApi.bioNew == nil:
        return nil
    let meth = tlsApi.bioSMem()
    if meth == nil:
        return nil
    tlsApi.bioNew(meth)

proc x509Asn1Time(time: ptr Asn1Time): string =
    if time == nil:
        return ""
    let bio = newMemBio()
    if bio == nil:
        return ""
    defer: discard tlsApi.bioFree(bio)
    if tlsApi.asn1TimePrint(bio, time) != 1:
        return ""
    var data: pointer = nil
    let length = tlsApi.bioCtrl(bio, BioCtrlInfo, 0, addr data)
    if length <= 0 or data == nil:
        return ""
    result = newString(int(length))
    copyMem(addr result[0], data, int(length))

proc x509SerialNumber(x: X509Ptr): string =
    if tlsApi.x509Get0SerialNumber == nil:
        return ""
    let serial = tlsApi.x509Get0SerialNumber(x)
    if serial == nil:
        return ""
    let bio = newMemBio()
    if bio == nil:
        return ""
    defer: discard tlsApi.bioFree(bio)
    if tlsApi.i2aAsn1Integer(bio, serial) <= 0:
        return ""
    var data: pointer = nil
    let length = tlsApi.bioCtrl(bio, BioCtrlInfo, 0, addr data)
    if length <= 0 or data == nil:
        return ""
    result = newString(int(length))
    copyMem(addr result[0], data, int(length))

proc parsePemCertificate(pem: string): X509Ptr =
    ## Parses the first certificate in a PEM blob.  The returned X509 is owned
    ## by the caller and must be freed with `X509_free`.
    if pem.len == 0:
        return nil
    if tlsApi.bioNewMemBuf == nil:
        return nil
    if pem.find("-----BEGIN CERTIFICATE-----") < 0:
        return nil
    var data = newString(pem.len)
    copyMem(addr data[0], unsafeAddr pem[0], pem.len)
    let bio = tlsApi.bioNewMemBuf(addr data[0], cint(data.len))
    if bio == nil:
        return nil
    let cert = tlsApi.pemReadBioX509(bio, nil, nil, nil)
    discard tlsApi.bioFree(bio)
    if cert == nil:
        discard popSslErrors()
    cert

proc describeX509(cert: X509Ptr): string =
    if cert == nil:
        return ""
    var parts: seq[string] = @[]
    let subjectName = tlsApi.x509GetSubjectName(cert)
    if subjectName != nil:
        for pair in x509NamePairs(subjectName):
            parts.add("subject/" & pair.key & "=" & pair.value)
    let issuerName = tlsApi.x509GetIssuerName(cert)
    if issuerName != nil:
        for pair in x509NamePairs(issuerName):
            parts.add("issuer/" & pair.key & "=" & pair.value)
    let serial = x509SerialNumber(cert)
    if serial.len > 0:
        parts.add("serialNumber=" & serial)
    let notBefore = x509Asn1Time(tlsApi.x509Get0NotBefore(cert))
    if notBefore.len > 0:
        parts.add("notBefore=" & notBefore)
    let notAfter = x509Asn1Time(tlsApi.x509Get0NotAfter(cert))
    if notAfter.len > 0:
        parts.add("notAfter=" & notAfter)
    parts.join("\n")

proc certificateSubjectCommonName(cert: X509Ptr): string =
    if cert == nil:
        return ""
    let subject = tlsApi.x509GetSubjectName(cert)
    x509NameText(subject, OidCommonName)

# ---------------------------------------------------------------------------
# Context operations
# ---------------------------------------------------------------------------

proc addCaData(m: ptr ThmModule, ctx: SslCtxPtr, data: string): bool =
    let store = tlsApi.sslCtxGetCertStore(ctx)
    if store == nil:
        thmError(m, "SSLError", "could not access the certificate store")
        return false
    var pos = 0
    var count = 0
    const beginMarker = "-----BEGIN CERTIFICATE-----"
    const endMarker = "-----END CERTIFICATE-----"
    while true:
        let beginAt = data.find(beginMarker, pos)
        if beginAt < 0:
            break
        let endAt = data.find(endMarker, beginAt)
        if endAt < 0:
            thmError(m, "SSLError", "malformed certificate data")
            return false
        let pem = data[beginAt ..< endAt + endMarker.len]
        let cert = parsePemCertificate(pem)
        if cert == nil:
            thmError(m, "SSLError", cstring("could not parse certificate data: " &
                lastSslError()))
            return false
        let added = tlsApi.x509StoreAddCert(store, cert)
        tlsApi.x509Free(cert)
        inc count
        if added != 1:
            let detail = popSslErrors()
            if not detail.toLowerAscii().contains("already in hash table"):
                thmError(m, "SSLError", cstring("could not add certificate: " &
                    (if detail.len > 0: detail else: "OpenSSL rejected the certificate")))
                return false
        pos = endAt + endMarker.len
    if count == 0:
        thmError(m, "SSLError", "certificate data contains no PEM certificates")
        return false
    let param = tlsApi.sslCtxGet0Param(ctx)
    if param != nil:
        discard tlsApi.x509VerifyParamSetFlags(param, X509VFlagPartialChain)
    true

proc applyContextSettings(m: ptr ThmModule, state: var ContextState): bool =
    if state.verifyMode != SslVerifyNone:
        tlsApi.sslCtxSetVerify(state.ctx, state.verifyMode, nil)
    tlsApi.sslCtxSetVerifyDepth(state.ctx, state.verifyDepth)
    if state.minVersion != 0:
        if tlsApi.sslCtxCtrl(state.ctx, SslCtrlSetMinProtoVersion,
            clong(state.minVersion), nil) != 1:
            thmError(m, "OSError", cstring("could not set min version: " & lastSslError()))
            return false
    if state.maxVersion != 0:
        if tlsApi.sslCtxCtrl(state.ctx, SslCtrlSetMaxProtoVersion,
            clong(state.maxVersion), nil) != 1:
            thmError(m, "OSError", cstring("could not set max version: " & lastSslError()))
            return false
    state.options = state.options or
        (if state.serverSide: SslOpCipherServerPreference else: culong(0))
    if state.options != 0:
        discard tlsApi.sslCtxSetOptions(state.ctx, state.options)
    discard tlsApi.sslCtxCtrl(state.ctx, SslCtrlMode, clong(SslModeEnablePartialWrite or
        SslModeAutoRetry), nil)
    if state.cipherList.len > 0:
        if tlsApi.sslCtxSetCipherList(state.ctx, cstring(state.cipherList)) != 1:
            thmError(m, "OSError", cstring("invalid cipher list: " & lastSslError()))
            return false
    if state.ciphersuites.len > 0:
        if tlsApi.sslCtxSetCiphersuites(state.ctx, cstring(state.ciphersuites)) != 1:
            thmError(m, "OSError", cstring("invalid ciphersuites: " & lastSslError()))
            return false
    if state.securityLevel >= 0:
        tlsApi.sslCtxSetSecurityLevel(state.ctx, cint(state.securityLevel))
    if state.cafile.len > 0 or state.capath.len > 0:
        let cafileArg = if state.cafile.len > 0: state.cafile.cstring else: nil
        let capathArg = if state.capath.len > 0: state.capath.cstring else: nil
        if tlsApi.sslCtxLoadVerifyLocations(state.ctx, cafileArg, capathArg) != 1:
            thmError(m, "SSLError", cstring("could not load CA certificates: " &
                lastSslError()))
            return false
        let param = tlsApi.sslCtxGet0Param(state.ctx)
        if param != nil:
            discard tlsApi.x509VerifyParamSetFlags(param, X509VFlagPartialChain)
    elif state.verifyMode != SslVerifyNone:
        if tlsApi.sslCtxSetDefaultVerifyPaths(state.ctx) != 1:
            thmError(m, "SSLError", cstring("could not load default CA certificates: " &
                lastSslError()))
            return false
    if state.alpn.len > 0:
        var wire = ""
        for protocol in state.alpn:
            if protocol.len == 0 or protocol.len > 255:
                thmError(m, "ValueError",
                    "ALPN protocol names must be between 1 and 255 bytes")
                return false
            wire.add(chr(protocol.len))
            wire.add(protocol)
        var buffer = newSeq[byte](wire.len)
        if wire.len > 0:
            copyMem(addr buffer[0], addr wire[0], wire.len)
        if tlsApi.sslCtxSetAlpnProtos(state.ctx, addr buffer[0],
                cuint(buffer.len)) != 0:
            thmError(m, "SSLError", cstring("could not set ALPN protocols: " & lastSslError()))
            return false
    true

proc registerContext(state: ContextState): int =
    result = nextContextId
    inc nextContextId
    contextRegistry[result] = state

proc doCreateContext(m: ptr ThmModule, serverSide: bool,
                     protocolVersion: int): ptr ThmValue =
    if protocolVersion notin [0, 1, 2, int(SslVersion31), int(SslVersion32),
            int(SslVersion33), int(SslVersion34)]:
        thmError(m, "ValueError", "unsupported TLS protocol")
        return nil
    if not checkLoaded(m): return nil
    let meth = if serverSide: tlsApi.tlsServerMethod()
               else: tlsApi.tlsClientMethod()
    if meth == nil:
        return sslFailure(m, "could not select OpenSSL method")
    let ctx = tlsApi.sslCtxNew(meth)
    if ctx == nil:
        return sslFailure(m, "could not create OpenSSL context: " & lastSslError())
    var state = ContextState(ctx: ctx, serverSide: serverSide,
        verifyMode: (if not serverSide and protocolVersion == 0:
            SslVerifyPeer else: SslVerifyNone),
        verifyDepth: 100, securityLevel: -1,
        minVersion: 0, maxVersion: 0, options: SslOpNoCompression)
    if protocolVersion in [int(SslVersion31), int(SslVersion32),
            int(SslVersion33), int(SslVersion34)]:
        state.minVersion = cint(protocolVersion)
        state.maxVersion = cint(protocolVersion)
    if not applyContextSettings(m, state):
        tlsApi.sslCtxFree(ctx)
        return nil
    let newId = registerContext(state)
    thmInt(m, clonglong(newId))

proc doContextFree(m: ptr ThmModule, id: int): ptr ThmValue =
    let state = contextRegistry[id]
    contextRegistry.del(id)
    if state.ctx != nil:
        tlsApi.sslCtxFree(state.ctx)
    thmNone(m)

# ---------------------------------------------------------------------------
# Socket operations
# ---------------------------------------------------------------------------

proc registerSocket(ssl: SslPtr, ctx: SslCtxPtr, ownedCtx: bool, fd: cint,
                    serverSide: bool, hostname: string): int =
    result = nextSocketId
    inc nextSocketId
    socketRegistry[result] = SocketState(ssl: ssl, ctx: ctx,
        ownedCtx: ownedCtx, fd: fd, serverSide: serverSide,
        hostname: hostname, connected: false, shutdownDone: false)

proc configureHostname(ssl: SslPtr, hostname: string,
                       verifyHostname: bool): bool =
    if hostname.len == 0:
        return true
    var ipAddress = false
    try:
        discard parseIpAddress(hostname)
        ipAddress = true
    except ValueError:
        discard
    if verifyHostname:
        let param = tlsApi.sslGet0Param(ssl)
        if param == nil:
            return false
        let verified = if ipAddress:
            tlsApi.x509VerifyParamSet1IpAsc(param, cstring(hostname))
        else:
            tlsApi.sslSet1Host(ssl, cstring(hostname))
        if verified != 1:
            return false
    if not ipAddress and tlsApi.sslCtrl(ssl, SslCtrlSetTlsextHostname,
            0, cast[pointer](cstring(hostname))) != 1:
        return false
    true

proc doWrapSocket(m: ptr ThmModule, ctxId: int, fd: int, serverSide: bool,
                  hostname: string): ptr ThmValue =
    if not checkLoaded(m): return nil
    if fd < 0 or fd > int(high(cint)):
        thmError(m, "OSError", "invalid file descriptor")
        return nil
    let state = contextRegistry[ctxId]
    if not serverSide and state.checkHostname and hostname.len == 0:
        thmError(m, "ValueError", "check_hostname requires server_hostname")
        return nil
    let ssl = tlsApi.sslNew(state.ctx)
    if ssl == nil:
        return sslFailure(m, "could not create TLS session: " & lastSslError())
    if tlsApi.sslSetFd(ssl, fd.cint) != 1:
        tlsApi.sslFree(ssl)
        return sslFailure(m, "could not attach descriptor: " & lastSslError())
    if serverSide:
        tlsApi.sslSetAcceptState(ssl)
    else:
        tlsApi.sslSetConnectState(ssl)
    var effectiveHost = hostname
    if not serverSide and effectiveHost.len > 0:
        if not configureHostname(ssl, effectiveHost, state.checkHostname):
            tlsApi.sslFree(ssl)
            return sslFailure(m, "could not configure server hostname: " &
                lastSslError())
    let id = registerSocket(ssl, state.ctx, false, fd.cint, serverSide,
        effectiveHost)
    thmInt(m, clonglong(id))

proc doCreateConnection(m: ptr ThmModule, serverSide: bool, fd: int,
                        cafile: string, certfile: string, keyfile: string,
                        hostname: string): ptr ThmValue =
    ## Creates a context and session for a connection; the context is owned
    ## by the connection and freed with it.
    if not checkLoaded(m): return nil
    if fd < 0 or fd > int(high(cint)):
        thmError(m, "OSError", "invalid file descriptor")
        return nil
    let meth = if serverSide: tlsApi.tlsServerMethod()
               else: tlsApi.tlsClientMethod()
    if meth == nil:
        return sslFailure(m, "could not select OpenSSL method")
    let ctx = tlsApi.sslCtxNew(meth)
    if ctx == nil:
        return sslFailure(m, "could not create OpenSSL context: " & lastSslError())
    var state = ContextState(ctx: ctx, serverSide: serverSide,
        verifyMode: (if serverSide: SslVerifyNone else: SslVerifyPeer),
        verifyDepth: 100, securityLevel: -1, minVersion: SslVersion32,
        maxVersion: 0, options: SslOpNoCompression or SslOpNoRenegotiation)
    state.cafile = cafile
    if certfile.len > 0:
        if tlsApi.sslCtxUseCertificateChainFile(ctx, cstring(certfile)) != 1:
            tlsApi.sslCtxFree(ctx)
            return sslFailure(m, "could not load certificate file: " & lastSslError())
    if keyfile.len > 0:
        if tlsApi.sslCtxUsePrivateKeyFile(ctx, cstring(keyfile), SslFiletypePem) != 1:
            tlsApi.sslCtxFree(ctx)
            return sslFailure(m, "could not load private key file: " & lastSslError())
        if tlsApi.sslCtxCheckPrivateKey(ctx) != 1:
            tlsApi.sslCtxFree(ctx)
            return sslFailure(m, "private key does not match certificate: " &
                lastSslError())
    if not applyContextSettings(m, state):
        tlsApi.sslCtxFree(ctx)
        return nil
    let ssl = tlsApi.sslNew(ctx)
    if ssl == nil:
        tlsApi.sslCtxFree(ctx)
        return sslFailure(m, "could not create TLS session: " & lastSslError())
    if tlsApi.sslSetFd(ssl, fd.cint) != 1:
        tlsApi.sslFree(ssl)
        tlsApi.sslCtxFree(ctx)
        return sslFailure(m, "could not attach descriptor: " & lastSslError())
    if serverSide:
        tlsApi.sslSetAcceptState(ssl)
    else:
        tlsApi.sslSetConnectState(ssl)
    if not serverSide and hostname.len > 0:
        if not configureHostname(ssl, hostname, true):
            tlsApi.sslFree(ssl)
            tlsApi.sslCtxFree(ctx)
            return sslFailure(m, "could not configure server hostname: " &
                lastSslError())
    let id = registerSocket(ssl, ctx, true, fd.cint, serverSide, hostname)
    thmInt(m, clonglong(id))

proc errorForSsl(m: ptr ThmModule, state: SocketState, ret: cint,
                 what: string): ptr ThmValue =
    let code = tlsApi.sslGetError(state.ssl, ret)
    case code
    of SslErrorNone:
        return sslFailure(m, what & " failed: " & lastSslError())
    of SslErrorZeroReturn:
        # clean connection shutdown; caller decides how to report
        thmError(m, "SSLEOFError", cstring(what & ": connection closed by peer"))
        nil
    of SslErrorSyscall:
        sslSyscallFailure(m, what)
    of SslErrorWantRead, SslErrorWantWrite:
        thmError(m, "SSLError", cstring(what & ": operation would block"))
        nil
    else:
        return sslFailure(m, what & ": " & lastSslError())

proc doHandshake(m: ptr ThmModule, id: int): ptr ThmValue =
    let state = socketRegistry[id]
    clearTlsErrno()
    let ret = tlsApi.sslDoHandshake(state.ssl)
    if ret == 1:
        var updated = state
        updated.connected = true
        socketRegistry[id] = updated
        return thmNone(m)
    let verify = tlsApi.sslGetVerifyResult(state.ssl)
    if verify != X509VerifyOk:
        var reason = ""
        if tlsApi.x509VerifyCertErrorString != nil:
            reason = $tlsApi.x509VerifyCertErrorString(cint(verify))
        var message = "certificate verify failed"
        if reason.len > 0:
            message.add(": " & reason)
        discard popSslErrors()
        thmError(m, "SSLCertVerificationError", cstring(message))
        return nil
    errorForSsl(m, state, ret, "TLS handshake")

proc checkVerifyResult(m: ptr ThmModule, state: SocketState,
                       hostname: string): bool =
    let result = tlsApi.sslGetVerifyResult(state.ssl)
    if result == X509VerifyOk:
        return true
    var reason = ""
    if tlsApi.x509VerifyCertErrorString != nil:
        reason = $tlsApi.x509VerifyCertErrorString(cint(result))
    var message = "certificate verify failed"
    if reason.len > 0:
        message.add(": " & reason)
    if result == X509VErrHostnameMismatch or result == X509VErrIpAddressMismatch:
        if hostname.len > 0:
            message.add(" (hostname " & hostname & " does not match certificate)")
    thmError(m, "SSLCertVerificationError", cstring(message))
    false

proc doReadExact(m: ptr ThmModule, state: SocketState, buf: var string,
                 count: int): tuple[ok: bool, got: int] =
    ## Reads up to `count` bytes from the TLS session.  Returns ok=false when
    ## an error was already reported, or ok=true with got=0 at EOF.
    if count <= 0:
        return (true, 0)
    var buffer = newString(count)
    clearTlsErrno()
    let ret = tlsApi.sslRead(state.ssl, addr buffer[0], count.cint)
    if ret > 0:
        buf = newString(ret)
        copyMem(addr buf[0], addr buffer[0], ret)
        return (true, ret)
    let code = tlsApi.sslGetError(state.ssl, ret)
    case code
    of SslErrorZeroReturn:
        return (true, 0)
    of SslErrorSyscall:
        discard sslSyscallFailure(m, "TLS read failed")
        return (false, 0)
    of SslErrorSsl:
        discard sslFailure(m, "TLS read failed: " & lastSslError())
        return (false, 0)
    of SslErrorWantRead, SslErrorWantWrite:
        discard sslFailure(m, "TLS read failed: operation would block")
        return (false, 0)
    else:
        discard sslFailure(m, "TLS read failed: " & lastSslError())
        return (false, 0)

proc doRecv(m: ptr ThmModule, state: SocketState, bufsize: int): ptr ThmValue =
    if bufsize < 0 or bufsize > MaxPayload:
        thmError(m, "ValueError", "bufsize must be between 0 and 1 MiB")
        return nil
    if bufsize == 0:
        return thmData(m, nil, csize_t(0))
    var data: string
    let got = doReadExact(m, state, data, bufsize)
    if not got.ok:
        return nil
    if got.got == 0:
        return thmData(m, nil, csize_t(0))
    thmData(m, cast[pointer](addr data[0]), csize_t(data.len))

proc doReadAll(m: ptr ThmModule, state: SocketState, limit: int): ptr ThmValue =
    var chunks: seq[string] = @[]
    var total = 0
    while total < limit:
        let want = min(65_536, limit - total)
        var data: string
        let got = doReadExact(m, state, data, want)
        if not got.ok:
            return nil
        if got.got == 0:
            break
        chunks.add(data)
        total += data.len
    var all = ""
    for chunk in chunks:
        all.add(chunk)
    if all.len == 0:
        return thmData(m, nil, csize_t(0))
    thmData(m, cast[pointer](addr all[0]), csize_t(all.len))

proc doWrite(m: ptr ThmModule, state: SocketState, data: string,
             sent: var int): bool =
    ## Writes all of `data` to the TLS session, retrying partial writes.
    sent = 0
    if data.len == 0:
        return true
    var offset = 0
    while offset < data.len:
        let chunk = min(data.len - offset, MaxPayload)
        clearTlsErrno()
        let ret = tlsApi.sslWrite(state.ssl, cast[pointer](unsafeAddr data[offset]),
                                  chunk.cint)
        if ret > 0:
            offset += ret
            sent = offset
            continue
        let code = tlsApi.sslGetError(state.ssl, ret)
        case code
        of SslErrorSyscall:
            discard sslSyscallFailure(m, "TLS write failed")
            return false
        of SslErrorZeroReturn:
            thmError(m, "SSLEOFError", "TLS write failed: connection closed by peer")
            return false
        of SslErrorWantRead, SslErrorWantWrite:
            discard sslFailure(m, "TLS write failed: operation would block")
            return false
        else:
            discard sslFailure(m, "TLS write failed: " & lastSslError())
            return false
    true

proc doSend(m: ptr ThmModule, state: SocketState, data: string): ptr ThmValue =
    if data.len > MaxPayload:
        thmError(m, "ValueError", "TLS payload may not exceed 1 MiB")
        return nil
    var sent = 0
    if not doWrite(m, state, data, sent):
        return nil
    thmInt(m, clonglong(sent))

proc doSendAll(m: ptr ThmModule, state: SocketState, data: string): ptr ThmValue =
    var sent = 0
    if not doWrite(m, state, data, sent):
        return nil
    thmNone(m)

proc doShutdown(m: ptr ThmModule, id: int): ptr ThmValue =
    let state = socketRegistry[id]
    if state.shutdownDone:
        return thmNone(m)
    var updated = state
    updated.shutdownDone = true
    socketRegistry[id] = updated
    clearTlsErrno()
    let ret = tlsApi.sslShutdown(state.ssl)
    if ret < 0:
        return errorForSsl(m, state, ret, "TLS shutdown")
    thmNone(m)

proc doClose(m: ptr ThmModule, id: int): ptr ThmValue =
    let state = socketRegistry[id]
    socketRegistry.del(id)
    if state.ssl != nil:
        discard tlsApi.sslShutdown(state.ssl)
        tlsApi.sslFree(state.ssl)
    if state.ownedCtx and state.ctx != nil:
        tlsApi.sslCtxFree(state.ctx)
    thmNone(m)

proc doVersion(m: ptr ThmModule, state: SocketState): ptr ThmValue =
    let text = tlsApi.sslGetVersion(state.ssl)
    if text != nil and text.len > 0:
        thmString(m, cstring($text))
    else:
        thmString(m, cstring(""))

proc doCipher(m: ptr ThmModule, state: SocketState): ptr ThmValue =
    let cipher = tlsApi.sslGetCurrentCipher(state.ssl)
    if cipher == nil:
        return thmNone(m)
    let name = tlsApi.sslCipherGetName(cipher)
    let bits = tlsApi.sslCipherGetBits(cipher, nil, nil)
    let version = tlsApi.sslCipherGetVersion(cipher)
    var parts: seq[string] = @[]
    if name != nil:
        parts.add($name)
    parts.add($bits)
    if version != nil:
        parts.add($version)
    thmString(m, cstring(parts.join("|")))

proc doPeerCertificate(m: ptr ThmModule, state: SocketState): ptr ThmValue =
    let cert = tlsApi.sslGet1PeerCertificate(state.ssl)
    if cert == nil:
        return thmNone(m)
    defer: tlsApi.x509Free(cert)
    let description = describeX509(cert)
    let commonName = certificateSubjectCommonName(cert)
    result = thmDict(m)
    if result == nil:
        thmError(m, "RuntimeError", "could not create peer certificate result")
        return nil
    let cnValue = thmString(m, cstring(commonName))
    let descValue = thmString(m, cstring(description))
    let keyCn = thmString(m, cstring("commonName"))
    let keyDesc = thmString(m, cstring("description"))
    var ok = cnValue != nil and descValue != nil and keyCn != nil and keyDesc != nil
    if ok:
        ok = thmDictSet(m, result, keyCn, cnValue) == THM_STATUS_OK and
             thmDictSet(m, result, keyDesc, descValue) == THM_STATUS_OK
    if cnValue != nil: discard thmValueRelease(m, cnValue)
    if descValue != nil: discard thmValueRelease(m, descValue)
    if keyCn != nil: discard thmValueRelease(m, keyCn)
    if keyDesc != nil: discard thmValueRelease(m, keyDesc)
    if not ok:
        discard thmValueRelease(m, result)
        thmError(m, "RuntimeError", "could not build peer certificate result")
        return nil

proc doVerifyResult(m: ptr ThmModule, state: SocketState): ptr ThmValue =
    let verify = tlsApi.sslGetVerifyResult(state.ssl)
    thmInt(m, clonglong(verify))

# ---------------------------------------------------------------------------
# Exported callbacks (private, used by the Thm wrapper)
# ---------------------------------------------------------------------------

proc contextCreate(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_create", 0, 2): return nil
    var serverSide = false
    var protocolVersion = 0
    let count = int(thmArgsCount(m, args))
    if count >= 1:
        let flag = boolArg(m, args, 0, "server_side")
        if not flag.valid: return nil
        serverSide = flag.value
    if count >= 2:
        let version = intArg(m, args, 1, "protocol")
        if not version.valid: return nil
        protocolVersion = int(version.value)
    doCreateContext(m, serverSide, protocolVersion)

proc contextFree(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_free", 1, 1): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    doContextFree(m, parsed.id)

proc contextSetVerify(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_set_verify", 2, 3): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let mode = intArg(m, args, 1, "verify_mode")
    if not mode.valid: return nil
    if mode.value < 0 or mode.value > 7:
        thmError(m, "ValueError", "verify_mode contains unsupported flags")
        return nil
    var state = contextRegistry[parsed.id]
    let newMode = cint(mode.value)
    if state.checkHostname and (newMode and SslVerifyPeer) == 0:
        thmError(m, "ValueError",
            "check_hostname requires certificate verification")
        return nil
    state.verifyMode = newMode
    if int(thmArgsCount(m, args)) == 3:
        let depth = intArg(m, args, 2, "verify_depth")
        if not depth.valid: return nil
        if depth.value < 0 or depth.value > clonglong(high(cint)):
            thmError(m, "ValueError", "verify_depth is out of range")
            return nil
        state.verifyDepth = cint(depth.value)
    tlsApi.sslCtxSetVerify(state.ctx, state.verifyMode, nil)
    tlsApi.sslCtxSetVerifyDepth(state.ctx, state.verifyDepth)
    contextRegistry[parsed.id] = state
    thmNone(m)

proc contextCheckHostname(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_check_hostname", 2, 2): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let flag = boolArg(m, args, 1, "flag")
    if not flag.valid: return nil
    var state = contextRegistry[parsed.id]
    if flag.value and (state.serverSide or
            (state.verifyMode and SslVerifyPeer) == 0):
        thmError(m, "ValueError",
            "check_hostname requires a client context with certificate verification")
        return nil
    state.checkHostname = flag.value
    contextRegistry[parsed.id] = state
    thmNone(m)

proc contextLoadVerifyLocations(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_load_verify_locations", 1, 4): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    var cafile = ""
    var capath = ""
    let count = int(thmArgsCount(m, args))
    if count >= 2:
        let value = stringArg(m, args, 1, "cafile")
        if not value.valid: return nil
        cafile = value.value
    if count >= 3:
        let value = stringArg(m, args, 2, "capath")
        if not value.valid: return nil
        capath = value.value
    var cadata = ""
    if count >= 4 and thmKindOf(m, thmArgsAt(m, args, 3)) != THM_KIND_NONE:
        if thmKindOf(m, thmArgsAt(m, args, 3)) == THM_KIND_STRING:
            let value = stringArg(m, args, 3, "cadata")
            if not value.valid: return nil
            cadata = value.value
        else:
            var bytes: seq[byte]
            if not bytesArg(m, args, 3, bytes): return nil
            if bytes.len > MaxPayload:
                thmError(m, "ValueError", "cadata may not exceed 1 MiB")
                return nil
            cadata = newString(bytes.len)
            if bytes.len > 0:
                copyMem(addr cadata[0], addr bytes[0], bytes.len)
    if cadata.len > MaxPayload:
        thmError(m, "ValueError", "cadata may not exceed 1 MiB")
        return nil
    if cafile.len > 0 and not fileExists(cafile):
        thmError(m, "FileNotFoundError", cstring("CA file not found: " & cafile))
        return nil
    if capath.len > 0 and not dirExists(capath):
        thmError(m, "FileNotFoundError", cstring("CA directory not found: " & capath))
        return nil
    let state = contextRegistry[parsed.id]
    let cafileArg = if cafile.len > 0: cafile.cstring else: nil
    let capathArg = if capath.len > 0: capath.cstring else: nil
    if cafile.len > 0 or capath.len > 0:
        if tlsApi.sslCtxLoadVerifyLocations(state.ctx, cafileArg, capathArg) != 1:
            return sslFailure(m, "could not load CA certificates: " & lastSslError())
        let param = tlsApi.sslCtxGet0Param(state.ctx)
        if param != nil:
            discard tlsApi.x509VerifyParamSetFlags(param, X509VFlagPartialChain)
    if cadata.len > MaxPayload:
        thmError(m, "ValueError", "cadata may not exceed 1 MiB")
        return nil
    if cadata.len > 0 and not addCaData(m, state.ctx, cadata):
        return nil
    thmNone(m)

proc contextLoadDefaultCerts(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_load_default_certs", 1, 1): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = contextRegistry[parsed.id]
    if tlsApi.sslCtxSetDefaultVerifyPaths(state.ctx) != 1:
        return sslFailure(m, "could not load default CA certificates: " &
            lastSslError())
    thmNone(m)

proc contextLoadCertChain(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_load_cert_chain", 2, 3): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let certfile = stringArg(m, args, 1, "certfile")
    if not certfile.valid: return nil
    if not fileExists(certfile.value):
        thmError(m, "FileNotFoundError", cstring("certificate file not found: " &
            certfile.value))
        return nil
    let state = contextRegistry[parsed.id]
    if int(thmArgsCount(m, args)) == 3:
        let keyfile = stringArg(m, args, 2, "keyfile")
        if not keyfile.valid: return nil
        if not fileExists(keyfile.value):
            thmError(m, "FileNotFoundError", cstring("key file not found: " &
                keyfile.value))
            return nil
        if tlsApi.sslCtxUseCertificateChainFile(state.ctx, cstring(certfile.value)) != 1:
            return sslFailure(m, "could not load certificate chain: " & lastSslError())
        if tlsApi.sslCtxUsePrivateKeyFile(state.ctx, cstring(keyfile.value),
                SslFiletypePem) != 1:
            return sslFailure(m, "could not load private key: " & lastSslError())
        if tlsApi.sslCtxCheckPrivateKey(state.ctx) != 1:
            return sslFailure(m, "private key does not match certificate: " &
                lastSslError())
    else:
        if tlsApi.sslCtxUseCertificateChainFile(state.ctx,
                cstring(certfile.value)) != 1:
            return sslFailure(m, "could not load certificate chain: " & lastSslError())
        if tlsApi.sslCtxUsePrivateKeyFile(state.ctx, cstring(certfile.value),
                SslFiletypePem) != 1:
            return sslFailure(m, "could not load private key: " & lastSslError())
        if tlsApi.sslCtxCheckPrivateKey(state.ctx) != 1:
            return sslFailure(m, "private key does not match certificate: " &
                lastSslError())
    thmNone(m)

proc contextSetCiphers(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_set_ciphers", 2, 2): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let ciphers = stringArg(m, args, 1, "ciphers")
    if not ciphers.valid: return nil
    var state = contextRegistry[parsed.id]
    state.cipherList = ciphers.value
    if tlsApi.sslCtxSetCipherList(state.ctx, cstring(ciphers.value)) != 1:
        return sslFailure(m, "invalid cipher list: " & lastSslError())
    contextRegistry[parsed.id] = state
    thmNone(m)

proc contextSetCiphersuites(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_set_ciphersuites", 2, 2): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let suites = stringArg(m, args, 1, "ciphersuites")
    if not suites.valid: return nil
    var state = contextRegistry[parsed.id]
    state.ciphersuites = suites.value
    if tlsApi.sslCtxSetCiphersuites(state.ctx, cstring(suites.value)) != 1:
        return sslFailure(m, "invalid cipher suites: " & lastSslError())
    contextRegistry[parsed.id] = state
    thmNone(m)

proc contextSetMinMaxVersion(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_set_min_max_version", 2, 3): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let minVersion = intArg(m, args, 1, "minimum_version")
    if not minVersion.valid: return nil
    if minVersion.value notin [0, int(SslVersion31), int(SslVersion32),
            int(SslVersion33), int(SslVersion34)]:
        thmError(m, "ValueError", "unsupported minimum TLS version")
        return nil
    var state = contextRegistry[parsed.id]
    state.minVersion = cint(minVersion.value)
    if int(thmArgsCount(m, args)) == 3:
        let maxVersion = intArg(m, args, 2, "maximum_version")
        if not maxVersion.valid: return nil
        if maxVersion.value notin [0, int(SslVersion31), int(SslVersion32),
                int(SslVersion33), int(SslVersion34)]:
            thmError(m, "ValueError", "unsupported maximum TLS version")
            return nil
        state.maxVersion = cint(maxVersion.value)
    if state.minVersion != 0 and state.maxVersion != 0 and
            state.minVersion > state.maxVersion:
        thmError(m, "ValueError", "minimum TLS version exceeds maximum")
        return nil
    if state.minVersion != 0:
        if tlsApi.sslCtxCtrl(state.ctx, SslCtrlSetMinProtoVersion,
                clong(state.minVersion), nil) != 1:
            return sslFailure(m, "could not set minimum version: " & lastSslError())
    if state.maxVersion != 0:
        if tlsApi.sslCtxCtrl(state.ctx, SslCtrlSetMaxProtoVersion,
                clong(state.maxVersion), nil) != 1:
            return sslFailure(m, "could not set maximum version: " & lastSslError())
    contextRegistry[parsed.id] = state
    thmNone(m)

proc contextSetOptions(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_set_options", 2, 2): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let options = intArg(m, args, 1, "options")
    if not options.valid: return nil
    if options.value < 0:
        thmError(m, "ValueError", "options must be non-negative")
        return nil
    var state = contextRegistry[parsed.id]
    state.options = culong(options.value)
    if state.options != 0:
        discard tlsApi.sslCtxSetOptions(state.ctx, state.options)
    contextRegistry[parsed.id] = state
    thmNone(m)

proc contextGetOptions(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_get_options", 1, 1): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = contextRegistry[parsed.id]
    thmInt(m, clonglong(state.options))

proc contextSetSecurityLevel(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_set_security_level", 2, 2): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let level = intArg(m, args, 1, "level")
    if not level.valid: return nil
    if level.value < 0 or level.value > 5:
        thmError(m, "ValueError", "security level must be between 0 and 5")
        return nil
    var state = contextRegistry[parsed.id]
    state.securityLevel = cint(level.value)
    tlsApi.sslCtxSetSecurityLevel(state.ctx, state.securityLevel)
    contextRegistry[parsed.id] = state
    thmNone(m)

proc contextSetAlpnProtocols(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "context_set_alpn_protocols", 2, 2): return nil
    let parsed = contextIdArg(m, args, 0)
    if not parsed.valid: return nil
    let listValue = thmArgsAt(m, args, 1)
    if thmKindOf(m, listValue) != THM_KIND_LIST:
        thmError(m, "TypeError", "protocols must be a list of strings")
        return nil
    let native = thmAsList(m, listValue)
    if native == nil:
        thmError(m, "TypeError", "protocols must be a list of strings")
        return nil
    var protocols: seq[string] = @[]
    var wire = ""
    var index = 0
    while true:
        let item = thmListGet(m, native, cint(index))
        if item == nil:
            thmClearError(m)
            break
        var ok: cint = 0
        let text = thmAsString(m, item, addr ok)
        discard thmValueRelease(m, item)
        if ok == 0:
            discard thmValueRelease(m, native)
            thmError(m, "TypeError", "protocols must be a list of strings")
            return nil
        let protocol = $text
        if protocol.len == 0 or protocol.len > 255:
            discard thmValueRelease(m, native)
            thmError(m, "ValueError",
                "ALPN protocol names must be between 1 and 255 bytes")
            return nil
        protocols.add(protocol)
        wire.add(chr(protocol.len))
        wire.add(protocol)
        inc index
    discard thmValueRelease(m, native)
    var state = contextRegistry[parsed.id]
    state.alpn = protocols
    if wire.len > 0:
        var buffer = newSeq[byte](wire.len)
        copyMem(addr buffer[0], addr wire[0], wire.len)
        if tlsApi.sslCtxSetAlpnProtos(state.ctx, addr buffer[0],
                cuint(buffer.len)) != 0:
            return sslFailure(m, "could not set ALPN protocols: " & lastSslError())
    contextRegistry[parsed.id] = state
    thmNone(m)

proc socketWrap(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "socket_wrap", 4, 4): return nil
    let context = contextIdArg(m, args, 0)
    if not context.valid: return nil
    let fd = intArg(m, args, 1, "fd")
    if not fd.valid: return nil
    let serverSide = boolArg(m, args, 2, "server_side")
    if not serverSide.valid: return nil
    let hostname = stringArg(m, args, 3, "server_hostname")
    if not hostname.valid: return nil
    doWrapSocket(m, context.id, int(fd.value), serverSide.value, hostname.value)

proc socketCreateConnection(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "connection_create", 2, 6): return nil
    let serverSide = boolArg(m, args, 0, "server_side")
    if not serverSide.valid: return nil
    let fd = intArg(m, args, 1, "fd")
    if not fd.valid: return nil
    var cafile = ""
    var certfile = ""
    var keyfile = ""
    var hostname = ""
    let count = int(thmArgsCount(m, args))
    if count >= 3:
        let value = stringArg(m, args, 2, "cafile")
        if not value.valid: return nil
        cafile = value.value
    if count >= 4:
        let value = stringArg(m, args, 3, "certfile")
        if not value.valid: return nil
        certfile = value.value
    if count >= 5:
        let value = stringArg(m, args, 4, "keyfile")
        if not value.valid: return nil
        keyfile = value.value
    if count >= 6:
        let value = stringArg(m, args, 5, "server_hostname")
        if not value.valid: return nil
        hostname = value.value
    doCreateConnection(m, serverSide.value, int(fd.value), cafile, certfile,
        keyfile, hostname)

proc socketHandshake(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "handshake", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doHandshake(m, parsed.id)

proc socketRecv(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "recv", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let bufsize = intArg(m, args, 1, "bufsize")
    if not bufsize.valid: return nil
    doRecv(m, socketRegistry[parsed.id], int(bufsize.value))

proc socketRecvAll(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "read_all", 1, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    var limit = MaxPayload
    if int(thmArgsCount(m, args)) == 2:
        let size = intArg(m, args, 1, "limit")
        if not size.valid: return nil
        if size.value < 0 or size.value > clonglong(MaxPayload):
            thmError(m, "ValueError", "limit must be between 0 and 1 MiB")
            return nil
        limit = int(size.value)
    doReadAll(m, socketRegistry[parsed.id], limit)

proc socketSend(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "send", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    var data: string
    if not dataArg(m, args, 1, data): return nil
    doSend(m, socketRegistry[parsed.id], data)

proc socketSendAll(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "sendall", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    var data: string
    if not dataArg(m, args, 1, data): return nil
    doSendAll(m, socketRegistry[parsed.id], data)

proc socketShutdown(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "shutdown", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doShutdown(m, parsed.id)

proc socketClose(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "close", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doClose(m, parsed.id)

proc socketVersion(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "version", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doVersion(m, socketRegistry[parsed.id])

proc socketCipher(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "cipher", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doCipher(m, socketRegistry[parsed.id])

proc socketPeerCertificate(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "getpeercert", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doPeerCertificate(m, socketRegistry[parsed.id])

proc socketVerifyResult(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "verify_result", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    doVerifyResult(m, socketRegistry[parsed.id])

proc socketPending(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "pending", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = socketRegistry[parsed.id]
    thmInt(m, clonglong(tlsApi.sslPending(state.ssl)))

proc socketSessionReused(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "session_reused", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = socketRegistry[parsed.id]
    thmBool(m, cint(tlsApi.sslSessionReused(state.ssl)))

proc socketServerName(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "server_hostname", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = socketRegistry[parsed.id]
    let name = tlsApi.sslGetServername(state.ssl, 0)
    if name != nil:
        thmString(m, name)
    else:
        thmNone(m)

proc socketSelectedAlpn(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "selected_alpn_protocol", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = socketRegistry[parsed.id]
    var data: ptr byte = nil
    var length: cuint = 0
    tlsApi.sslGet0AlpnSelected(state.ssl, addr data, addr length)
    if data == nil or length == 0:
        return thmNone(m)
    var text = newString(int(length))
    copyMem(addr text[0], data, int(length))
    thmString(m, cstring(text))

proc socketSetHostname(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "set_hostname", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let hostname = stringArg(m, args, 1, "server_hostname")
    if not hostname.valid: return nil
    let state = socketRegistry[parsed.id]
    if state.serverSide or hostname.value.len == 0:
        thmError(m, "ValueError", "server_hostname must be set on a client socket")
        return nil
    if not configureHostname(state.ssl, hostname.value, true):
        return sslFailure(m, "could not configure server hostname: " &
            lastSslError())
    var updated = state
    updated.hostname = hostname.value
    socketRegistry[parsed.id] = updated
    thmNone(m)

proc socketCheckVerification(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "check_verification", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = socketRegistry[parsed.id]
    if not checkVerifyResult(m, state, state.hostname):
        return nil
    thmNone(m)

proc socketFd(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "fileno", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    thmInt(m, clonglong(socketRegistry[parsed.id].fd))

proc socketConnected(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "connected", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    thmBool(m, cint(if socketRegistry[parsed.id].connected: 1 else: 0))

# ---------------------------------------------------------------------------
# Module lifetime
# ---------------------------------------------------------------------------

proc openSslVersionHandler(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "ssl_version", 0, 0): return nil
    if not checkLoaded(m): return nil
    let version = tlsApi.openSslVersion(0)
    thmString(m, cstring(if version != nil: $version else: ""))

proc randomBytesHandler(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    if not checkCount(m, args, "random_bytes", 1, 1): return nil
    let count = intArg(m, args, 0, "count")
    if not count.valid: return nil
    if count.value < 0 or count.value > 1024 * 1024:
        thmError(m, "ValueError", "count must be between 0 and 1 MiB")
        return nil
    if not checkLoaded(m): return nil
    if count.value == 0:
        return thmData(m, nil, csize_t(0))
    var buffer = newSeq[byte](int(count.value))
    if tlsApi.randBytes(addr buffer[0], cint(buffer.len)) != 1:
        return sslFailure(m, "could not generate random bytes: " & lastSslError())
    thmData(m, addr buffer[0], csize_t(buffer.len))

proc certificateInfoHandler(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Parses certificate text for introspection (tests/diagnostics).
    if not checkCount(m, args, "certificate_info", 1, 1): return nil
    let pem = stringArg(m, args, 0, "certificate")
    if not pem.valid: return nil
    if not checkLoaded(m): return nil
    let cert = parsePemCertificate(pem.value)
    if cert == nil:
        return sslFailure(m, "could not parse certificate: " & lastSslError())
    defer: tlsApi.x509Free(cert)
    let commonName = certificateSubjectCommonName(cert)
    let description = describeX509(cert)
    result = thmDict(m)
    if result == nil:
        return nil
    let cnValue = thmString(m, cstring(commonName))
    let descValue = thmString(m, cstring(description))
    let key1 = thmString(m, cstring("commonName"))
    let key2 = thmString(m, cstring("description"))
    var ok = true
    if cnValue == nil or key1 == nil or
            thmDictSet(m, result, key1, cnValue) != THM_STATUS_OK:
        ok = false
    if descValue == nil or key2 == nil or
            thmDictSet(m, result, key2, descValue) != THM_STATUS_OK:
        ok = false
    if cnValue != nil: discard thmValueRelease(m, cnValue)
    if descValue != nil: discard thmValueRelease(m, descValue)
    if key1 != nil: discard thmValueRelease(m, key1)
    if key2 != nil: discard thmValueRelease(m, key2)
    if not ok:
        discard thmValueRelease(m, result)
        thmError(m, "RuntimeError", "could not build certificate info result")
        return nil

proc closeAll(module: ptr ThmModule) {.cdecl.} =
    for id, state in socketRegistry:
        if state.ssl != nil:
            discard tlsApi.sslShutdown(state.ssl)
            tlsApi.sslFree(state.ssl)
        if state.ownedCtx and state.ctx != nil:
            tlsApi.sslCtxFree(state.ctx)
    socketRegistry.clear()
    for id, state in contextRegistry:
        if state.ctx != nil:
            tlsApi.sslCtxFree(state.ctx)
    contextRegistry.clear()

const ThmSource = """
class SSLContext do {
    func __init__(self, protocol=0) do {
        self.protocol = protocol
        self.verify_mode = 0
        self.verify_depth = 100
        self.check_hostname = false
        self.minimum_version = 0
        self.maximum_version = 0
        self.options = 0
        self.alpn_protocols = []
        self._ctx = -1
        server_side = false
        if protocol == 1 do {
            server_side = true
        }
        self._ctx = _context_create(server_side, protocol)
        if protocol == 0 do {
            self.verify_mode = 1
            self.check_hostname = true
            _context_check_hostname(self._ctx, true)
        }
    }
    func free(self) do {
        if self._ctx != -1 do {
            _context_free(self._ctx)
            self._ctx = -1
        }
        return none
    }
    func set_verify(self, mode, depth=100) do {
        if mode == 0 do {
            _context_check_hostname(self._ctx, false)
        }
        _context_set_verify(self._ctx, mode, depth)
        self.verify_mode = mode
        self.verify_depth = depth
        if mode == 0 do {
            self.check_hostname = false
        }
        return none
    }
    func set_check_hostname(self, flag) do {
        _context_check_hostname(self._ctx, flag)
        self.check_hostname = flag
        return none
    }
    func load_verify_locations(self, cafile="", capath="", cadata=none) do {
        _context_load_verify_locations(self._ctx, cafile, capath, cadata)
        return none
    }
    func load_default_certs(self) do {
        _context_load_default_certs(self._ctx)
        return none
    }
    func load_cert_chain(self, certfile, keyfile="") do {
        if keyfile == "" do {
            _context_load_cert_chain(self._ctx, certfile)
        } else {
            _context_load_cert_chain(self._ctx, certfile, keyfile)
        }
        return none
    }
    func set_ciphers(self, ciphers) do {
        _context_set_ciphers(self._ctx, ciphers)
        return none
    }
    func set_ciphersuites(self, suites) do {
        _context_set_ciphersuites(self._ctx, suites)
        return none
    }
    func set_minimum_version(self, version) do {
        self.minimum_version = version
        _context_set_min_max_version(self._ctx, version, 0)
        return none
    }
    func set_maximum_version(self, version) do {
        self.maximum_version = version
        _context_set_min_max_version(self._ctx, 0, version)
        return none
    }
    func set_options(self, options) do {
        self.options = options
        _context_set_options(self._ctx, options)
        return none
    }
    func get_options(self) do {
        return _context_get_options(self._ctx)
    }
    func set_security_level(self, level) do {
        _context_set_security_level(self._ctx, level)
        return none
    }
    func set_alpn_protocols(self, protocols) do {
        self.alpn_protocols = protocols
        _context_set_alpn_protocols(self._ctx, protocols)
        return none
    }
    func wrap_socket(self, sock, server_side=false, server_hostname="") do {
        if self._ctx == -1 do {
            raise ValueError("TLS context is closed")
        }
        if not server_side and self.check_hostname and server_hostname == "" do {
            raise ValueError("check_hostname requires server_hostname")
        }
        fd = sock.fileno()
        result = SSLSocket(server_side, sock._family, sock._type, sock._proto, self, server_hostname)
        result._fd = _socket_wrap(self._ctx, fd, server_side, server_hostname)
        result._raw_socket = sock
        return result
    }
}

class SSLSocket do {
    func __init__(self, server_side=false, family=2, type=1, proto=0, context=none, server_hostname="") do {
        self._server_side = server_side
        self._family = family
        self._type = type
        self._proto = proto
        self.context = context
        self.server_hostname = server_hostname
        self._fd = -1
        self._raw_socket = none
    }
    func handshake(self) do {
        _handshake(self._fd)
        return none
    }
    func do_handshake(self) do {
        return self.handshake()
    }
    func recv(self, bufsize) do {
        return _recv(self._fd, bufsize)
    }
    func recv_all(self, limit=1048576) do {
        return _read_all(self._fd, limit)
    }
    func send(self, data) do {
        return _send(self._fd, data)
    }
    func sendall(self, data) do {
        _sendall(self._fd, data)
        return none
    }
    func shutdown(self) do {
        _shutdown(self._fd)
        return none
    }
    func close(self) do {
        if self._fd != -1 do {
            _close(self._fd)
            self._fd = -1
        }
        if self._raw_socket != none do {
            self._raw_socket.close()
            self._raw_socket = none
        }
        return none
    }
    func fileno(self) do {
        return _fileno(self._fd)
    }
    func version(self) do {
        return _version(self._fd)
    }
    func cipher(self) do {
        return _cipher(self._fd)
    }
    func getpeercert(self) do {
        return _getpeercert(self._fd)
    }
    func verify_result(self) do {
        return _verify_result(self._fd)
    }
    func pending(self) do {
        return _pending(self._fd)
    }
    func session_reused(self) do {
        return _session_reused(self._fd)
    }
    func server_name(self) do {
        return _server_name(self._fd)
    }
    func selected_alpn_protocol(self) do {
        return _selected_alpn(self._fd)
    }
    func check_verification(self) do {
        _check_verification(self._fd)
        return none
    }
    func connected(self) do {
        return _connected(self._fd)
    }
    func handshake_step(self) do {
        return _handshake_step(self._fd)
    }
    func recv_step(self, bufsize) do {
        return _recv_step(self._fd, bufsize)
    }
    func write_step(self, data) do {
        return _write_step(self._fd, data)
    }
    func set_blocking(self, flag) do {
        _set_blocking(self._fd, flag)
        return none
    }
}
"""

# ---------------------------------------------------------------------------
# Non-blocking step API (used by local loopback tests and single-threaded
# interleaving of both ends of a TLS connection)
# ---------------------------------------------------------------------------

proc socketHandshakeStep(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Advances the handshake once without blocking.  Returns true when the
    ## handshake has completed, false when more I/O is needed.
    if not checkCount(m, args, "handshake_step", 1, 1): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let state = socketRegistry[parsed.id]
    clearTlsErrno()
    let ret = tlsApi.sslDoHandshake(state.ssl)
    if ret == 1:
        var updated = state
        updated.connected = true
        socketRegistry[parsed.id] = updated
        return thmBool(m, 1)
    let code = tlsApi.sslGetError(state.ssl, ret)
    if code == SslErrorWantRead or code == SslErrorWantWrite or
            code == SslErrorWantConnect or code == SslErrorWantAccept:
        discard popSslErrors()
        return thmBool(m, 0)
    ## Certificate verification failures surface as SSLCertVerificationError.
    let verify = tlsApi.sslGetVerifyResult(state.ssl)
    if verify != X509VerifyOk:
        var reason = ""
        if tlsApi.x509VerifyCertErrorString != nil:
            reason = $tlsApi.x509VerifyCertErrorString(cint(verify))
        var message = "certificate verify failed"
        if reason.len > 0:
            message.add(": " & reason)
        discard popSslErrors()
        thmError(m, "SSLCertVerificationError", cstring(message))
        return nil
    discard errorForSsl(m, state, ret, "TLS handshake")
    nil

proc socketRecvStep(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Reads whatever is currently available from the TLS session without
    ## blocking.  Returns a bytes value (possibly empty) or none when the
    ## operation would block.
    if not checkCount(m, args, "recv_step", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let bufsize = intArg(m, args, 1, "bufsize")
    if not bufsize.valid: return nil
    if bufsize.value < 0 or bufsize.value > clonglong(MaxPayload):
        thmError(m, "ValueError", "bufsize must be between 0 and 1 MiB")
        return nil
    let state = socketRegistry[parsed.id]
    if bufsize.value == 0:
        return thmData(m, nil, csize_t(0))
    var buffer = newString(int(bufsize.value))
    clearTlsErrno()
    let ret = tlsApi.sslRead(state.ssl, addr buffer[0], cint(bufsize.value))
    if ret > 0:
        return thmData(m, addr buffer[0], csize_t(ret))
    let code = tlsApi.sslGetError(state.ssl, ret)
    case code
    of SslErrorZeroReturn:
        return thmData(m, nil, csize_t(0))
    of SslErrorWantRead, SslErrorWantWrite:
        discard popSslErrors()
        return thmNone(m)
    of SslErrorSyscall:
        return sslSyscallFailure(m, "TLS read failed")
    else:
        discard sslFailure(m, "TLS read failed: " & lastSslError())
        nil

proc socketWriteStep(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Writes whatever the socket accepts without blocking.  Returns the
    ## number of bytes written, or -1 when the operation would block.
    if not checkCount(m, args, "write_step", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    var data: string
    if not dataArg(m, args, 1, data): return nil
    let state = socketRegistry[parsed.id]
    if data.len == 0:
        return thmInt(m, 0)
    let chunk = min(data.len, MaxPayload)
    clearTlsErrno()
    let ret = tlsApi.sslWrite(state.ssl, cast[pointer](unsafeAddr data[0]), cint(chunk))
    if ret > 0:
        return thmInt(m, clonglong(ret))
    let code = tlsApi.sslGetError(state.ssl, ret)
    if code == SslErrorWantRead or code == SslErrorWantWrite:
        discard popSslErrors()
        return thmInt(m, -1)
    if code == SslErrorSyscall:
        return sslSyscallFailure(m, "TLS write failed")
    discard sslFailure(m, "TLS write failed: " & lastSslError())
    nil

proc socketSetBlocking(m: ptr ThmModule, args: ptr ThmArgs): ptr ThmValue {.cdecl.} =
    ## Switches the underlying descriptor between blocking and non-blocking.
    if not checkCount(m, args, "set_blocking", 2, 2): return nil
    let parsed = socketIdArg(m, args, 0)
    if not parsed.valid: return nil
    let flag = boolArg(m, args, 1, "flag")
    if not flag.valid: return nil
    let state = socketRegistry[parsed.id]
    var flags = fcntl(state.fd, F_GETFL, 0)
    if flags < 0:
        thmError(m, "OSError", "could not read descriptor flags")
        return nil
    if flag.value:
        flags = flags and not O_NONBLOCK
    else:
        flags = flags or O_NONBLOCK
    if fcntl(state.fd, F_SETFL, flags) != 0:
        thmError(m, "OSError", "could not set descriptor flags")
        return nil
    thmNone(m)

proc thmModuleInit(module: ptr ThmModule): cint
    {.exportc: "thm_module_init", cdecl, dynlib.} =
    thmTlsNimMain()
    thmSetFinalizer(module, closeAll)
    # Exported callbacks used by the Thm wrapper above.
    thmFunction(module, "_context_create", contextCreate, 0, 2)
    thmFunction(module, "_context_free", contextFree, 1, 1)
    thmFunction(module, "_context_set_verify", contextSetVerify, 2, 3)
    thmFunction(module, "_context_check_hostname", contextCheckHostname, 2, 2)
    thmFunction(module, "_context_load_verify_locations",
                contextLoadVerifyLocations, 1, 4)
    thmFunction(module, "_context_load_default_certs", contextLoadDefaultCerts, 1, 1)
    thmFunction(module, "_context_load_cert_chain", contextLoadCertChain, 2, 3)
    thmFunction(module, "_context_set_ciphers", contextSetCiphers, 2, 2)
    thmFunction(module, "_context_set_ciphersuites", contextSetCiphersuites, 2, 2)
    thmFunction(module, "_context_set_min_max_version", contextSetMinMaxVersion, 2, 3)
    thmFunction(module, "_context_set_options", contextSetOptions, 2, 2)
    thmFunction(module, "_context_get_options", contextGetOptions, 1, 1)
    thmFunction(module, "_context_set_security_level", contextSetSecurityLevel, 2, 2)
    thmFunction(module, "_context_set_alpn_protocols", contextSetAlpnProtocols, 2, 2)
    thmFunction(module, "_socket_wrap", socketWrap, 4, 4)
    thmFunction(module, "_connection_create", socketCreateConnection, 2, 6)
    thmFunction(module, "_handshake", socketHandshake, 1, 1)
    thmFunction(module, "_recv", socketRecv, 2, 2)
    thmFunction(module, "_read_all", socketRecvAll, 1, 2)
    thmFunction(module, "_send", socketSend, 2, 2)
    thmFunction(module, "_sendall", socketSendAll, 2, 2)
    thmFunction(module, "_shutdown", socketShutdown, 1, 1)
    thmFunction(module, "_close", socketClose, 1, 1)
    thmFunction(module, "_fileno", socketFd, 1, 1)
    thmFunction(module, "_version", socketVersion, 1, 1)
    thmFunction(module, "_cipher", socketCipher, 1, 1)
    thmFunction(module, "_getpeercert", socketPeerCertificate, 1, 1)
    thmFunction(module, "_verify_result", socketVerifyResult, 1, 1)
    thmFunction(module, "_pending", socketPending, 1, 1)
    thmFunction(module, "_session_reused", socketSessionReused, 1, 1)
    thmFunction(module, "_server_name", socketServerName, 1, 1)
    thmFunction(module, "_selected_alpn", socketSelectedAlpn, 1, 1)
    thmFunction(module, "_set_hostname", socketSetHostname, 2, 2)
    thmFunction(module, "_check_verification", socketCheckVerification, 1, 1)
    thmFunction(module, "_connected", socketConnected, 1, 1)
    thmFunction(module, "_ssl_version", openSslVersionHandler, 0, 0)
    thmFunction(module, "_random_bytes", randomBytesHandler, 1, 1)
    thmFunction(module, "_certificate_info", certificateInfoHandler, 1, 1)

    thmFunction(module, "_handshake_step", socketHandshakeStep, 1, 1)
    thmFunction(module, "_recv_step", socketRecvStep, 2, 2)
    thmFunction(module, "_write_step", socketWriteStep, 2, 2)
    thmFunction(module, "_set_blocking", socketSetBlocking, 2, 2)
    thmSource(module, cstring(ThmSource))
    0
