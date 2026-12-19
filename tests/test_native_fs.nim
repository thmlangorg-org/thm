import std/unittest
import std/os
import std/osproc
import std/strutils
import std/times
import ../src/interpreter/interp
when defined(linux):
    import std/posix

var buildCounter = 0

proc freshRoot(): string =
    inc buildCounter
    result = parentDir(currentSourcePath()) / (
        ".native_fs_test_" & $int(epochTime() * 1_000_000) & "_" &
        $buildCounter)
    createDir(result)

proc thmLiteral(value: string): string =
    "\"" & value.replace("\\", "\\\\").replace("\"", "\\\"") & "\""

suite "Native filesystem module":
    test "text, binary, append, and offset I/O contracts":
        when defined(linux):
            let root = freshRoot()
            try:
                let compiler = findExe("nim")
                if compiler.len == 0:
                    skip()
                else:
                    let repository = parentDir(parentDir(currentSourcePath()))
                    let source = repository / "src" / "native" / "fs.nim"
                    let library = root / "_fs.so"
                    let command = quoteShell(compiler) &
                        " c --app:lib --noMain:on --nimMainPrefix:thmFs" &
                        " --nimcache:" & quoteShell(root / "nimcache") &
                        " --path:" & quoteShell(repository) &
                        " --passC:-I" & quoteShell(repository / "src" / "ABI") &
                        " --out:" & quoteShell(library) & " " &
                        quoteShell(source)
                    check execShellCmd(command) == 0

                    let textPath = root / "text.txt"
                    let binaryPath = root / "binary.dat"
                    let overwritePath = root / "overwrite.dat"
                    let appendPath = root / "append.txt"
                    let appendBinaryPath = root / "append.dat"
                    let emptyAppendPath = root / "empty_append.txt"
                    let emptyAppendBinaryPath = root / "empty_append.dat"
                    let emptyWritePath = root / "empty_write.dat"
                    let missingPath = root / "missing.txt"
                    let missingParentPath = root / "absent" / "file.dat"
                    let permissionPath = root / "restricted.dat"
                    let invalidUtf8Path = root / "invalid_utf8.dat"
                    writeFile(binaryPath, "A\0B")
                    writeFile(overwritePath, "abcdef")
                    writeFile(permissionPath, "restricted")
                    writeFile(invalidUtf8Path, "\xff")
                    setFilePermissions(permissionPath, {})

                    let main = root / "main.thm"
                    copyFile(repository / "lib" / "fs.thm", root / "fs.thm")
                    writeFile(main, """
import fs
""" & "text_path = " & thmLiteral(textPath) & "\n" &
                        "binary_path = " & thmLiteral(binaryPath) & "\n" &
                        "overwrite_path = " & thmLiteral(overwritePath) & "\n" &
                        "append_path = " & thmLiteral(appendPath) & "\n" &
                        "append_binary_path = " & thmLiteral(appendBinaryPath) & "\n" &
                        "empty_append_path = " & thmLiteral(emptyAppendPath) & "\n" &
                        "empty_append_binary_path = " &
                            thmLiteral(emptyAppendBinaryPath) & "\n" &
                        "empty_write_path = " & thmLiteral(emptyWritePath) & "\n" &
                        "missing_path = " & thmLiteral(missingPath) & "\n" &
                        "missing_parent_path = " & thmLiteral(missingParentPath) & "\n" &
                        "permission_path = " & thmLiteral(permissionPath) & "\n" &
                        "invalid_utf8_path = " & thmLiteral(invalidUtf8Path) & "\n" &
                        """
fs.write_file(text_path, "héllo বাংলা")
text_value = fs.read_file(text_path)
text_size = fs.get_file_size(text_path)
fs.append_text(text_path, "!")
text_appended = fs.read_file(text_path)

fs.append_text(append_path, "first")
fs.append_text(append_path, "")
append_text_value = fs.read_file(append_path)
fs.append_buffer(append_binary_path, bytes([1, 0, 2]))
fs.append_buffer(append_binary_path, bytes([]))
append_binary_value = fs.read_buffer(append_binary_path, 0, 10)
fs.append_text(empty_append_path, "")
empty_text_append = fs.read_file(empty_append_path)
fs.append_buffer(empty_append_binary_path, bytes([]))
empty_binary_append_size = fs.get_file_size(empty_append_binary_path)
empty_file_read = fs.read_buffer(empty_append_binary_path, 0, 10)

binary_nul_error = false
try do {
    fs.read_file(binary_path)
} except ValueError do {
    binary_nul_error = true
}
binary_original = fs.read_buffer(binary_path, 0, 3)
fs.append_buffer(binary_path, bytes([67, 0, 68]))
binary_appended = fs.read_buffer(binary_path, 0, 6)
default_read = fs.read_buffer(binary_path)
offset_default_read = fs.read_buffer(binary_path, 3)
partial_read = fs.read_buffer(binary_path, 3, 20)
past_eof = fs.read_buffer(binary_path, 100, 2)
large_length_error = false
large_length = bytes([])
try do {
    large_length = fs.read_buffer(binary_path, 0, 9223372036854775807)
} except ValueError do {
    large_length_error = true
}
large_offset_error = false
large_offset = bytes([])
try do {
    large_offset = fs.read_buffer(binary_path, 9223372036854775807, 1)
} except ValueError do {
    large_offset_error = true
}
zero_read = fs.read_buffer(binary_path, 0, 0)

negative_offset_error = false
try do {
    fs.read_buffer(binary_path, -1, 1)
} except ValueError do {
    negative_offset_error = true
}
negative_length_error = false
try do {
    fs.read_buffer(binary_path, 0, -2)
} except ValueError do {
    negative_length_error = true
}

fs.write_buffer(overwrite_path, bytes([88, 89]), 2)
fs.write_buffer(overwrite_path, bytes([90]), 6)
fs.write_buffer(overwrite_path, bytes([81]), 9)
fs.write_buffer(overwrite_path, bytes([]), 0)
overwrite_value = fs.read_buffer(overwrite_path, 0, 20)
overwrite_size = fs.get_file_size(overwrite_path)
fs.write_buffer(empty_write_path, bytes([]), 0)
empty_write_no_create = false
try do {
    fs.get_file_size(empty_write_path)
} except FileNotFoundError do {
    empty_write_no_create = true
}
fs.write_buffer(empty_write_path, bytes([1]), 0)
empty_write_created = fs.get_file_size(empty_write_path) == 1

missing_error = false
try do {
    fs.read_file(missing_path)
} except FileNotFoundError do {
    missing_error = true
}
write_os_error = false
try do {
    fs.write_file(missing_parent_path, "x")
} except OSError do {
    write_os_error = true
}
append_text_os_error = false
try do {
    fs.append_text(missing_parent_path, "x")
} except OSError do {
    append_text_os_error = true
}
append_buffer_os_error = false
try do {
    fs.append_buffer(missing_parent_path, bytes([1]))
} except OSError do {
    append_buffer_os_error = true
}
permission_read_error = false
try do {
    fs.read_file(permission_path)
} except OSError do {
    permission_read_error = true
}
permission_write_error = false
try do {
    fs.append_text(permission_path, "x")
} except OSError do {
    permission_write_error = true
}
invalid_utf8_error = false
try do {
    fs.read_file(invalid_utf8_path)
} except ValueError do {
    invalid_utf8_error = true
}
[
    text_value, text_size, text_appended, append_text_value,
    append_binary_value, empty_text_append, empty_binary_append_size,
    empty_file_read,
    binary_nul_error, binary_original, binary_appended, default_read,
    offset_default_read, partial_read, past_eof, large_length, zero_read,
    negative_offset_error, negative_length_error, overwrite_value, overwrite_size,
    empty_write_no_create, empty_write_created, missing_error, write_os_error,
    append_text_os_error, append_buffer_os_error, permission_read_error,
    permission_write_error, invalid_utf8_error, large_length_error,
    large_offset, large_offset_error
]
""")
                    let result = runFile(main, modulePaths = [root],
                        allowNative = true)[^1]
                    check result.listValue[0].stringValue == "héllo বাংলা"
                    check result.listValue[1].intValue == 22
                    check result.listValue[2].stringValue == "héllo বাংলা!"
                    check result.listValue[3].stringValue == "first"
                    check result.listValue[4].bytesValue == "\1\0\2"
                    check result.listValue[5].stringValue == ""
                    check result.listValue[6].intValue == 0
                    check result.listValue[7].bytesValue.len == 0
                    check result.listValue[8].boolValue
                    check result.listValue[9].bytesValue == "A\0B"
                    check result.listValue[10].bytesValue == "A\0BC\0D"
                    check result.listValue[11].bytesValue == "A\0BC\0D"
                    check result.listValue[12].bytesValue == "C\0D"
                    check result.listValue[13].bytesValue == "C\0D"
                    check result.listValue[14].bytesValue.len == 0
                    check result.listValue[16].bytesValue.len == 0
                    check result.listValue[17].boolValue
                    check result.listValue[18].boolValue
                    check result.listValue[19].bytesValue ==
                        "abXYefZ\0\0Q"
                    check result.listValue[20].intValue == 10
                    check result.listValue[21].boolValue
                    check result.listValue[22].boolValue
                    check result.listValue[23].boolValue
                    check result.listValue[24].boolValue
                    check result.listValue[25].boolValue
                    check result.listValue[26].boolValue
                    if geteuid() != Uid(0):
                        check result.listValue[27].boolValue
                        check result.listValue[28].boolValue
                    check result.listValue[29].boolValue
                    when sizeof(int) >= sizeof(clonglong):
                        check result.listValue[15].bytesValue == "A\0BC\0D"
                        check not result.listValue[30].boolValue
                        check result.listValue[31].bytesValue.len == 0
                        check not result.listValue[32].boolValue
                    else:
                        check result.listValue[15].bytesValue.len == 0
                        check result.listValue[30].boolValue
                        check result.listValue[32].boolValue
            finally:
                if fileExists(root / "restricted.dat"):
                    setFilePermissions(root / "restricted.dat",
                        {fpUserRead, fpUserWrite})
                if dirExists(root):
                    removeDir(root)
