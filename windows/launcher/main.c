// Build as a Unicode GUI application. Do not dispatch arguments through a shell.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <wchar.h>

static wchar_t runtime[32768], python[32768], command[32768], absolute[32768];

static int fail(const wchar_t *message) {
    MessageBoxW(NULL, message, L"轻松解压 · Windows 11", MB_ICONERROR | MB_OK);
    return 1;
}

static BOOL build_command(void) {
    int count = 0;
    LPWSTR *argv = CommandLineToArgvW(GetCommandLineW(), &count);
    if (!argv) return FALSE;
    wcscpy(command, L"\"");
    wcscat(command, python);
    wcscat(command, L"\" -I -B -X utf8 -m jieya");
    size_t used = wcslen(command);
    BOOL ok = TRUE;
    for (int i = 1; i < count; ++i) {
        // Resolve relative input using the caller's directory before switching
        // Python's working directory to the bundled runtime. Quotes cannot
        // be characters in Windows file names.
        DWORD n = GetFullPathNameW(argv[i], ARRAYSIZE(absolute), absolute, NULL);
        if (!n || n >= ARRAYSIZE(absolute) || wcschr(absolute, L'"')) {
            ok = FALSE;
            break;
        }
        // Double all trailing backslashes before closing the quoted argument.
        size_t slashes = 0;
        while (slashes < n && absolute[n - slashes - 1] == L'\\') ++slashes;
        if (used + n + slashes + 4 > ARRAYSIZE(command)) {
            ok = FALSE;
            break;
        }
        command[used++] = L' ';
        command[used++] = L'"';
        wmemcpy(command + used, absolute, n);
        used += n;
        wmemset(command + used, L'\\', slashes);
        used += slashes;
        command[used++] = L'"';
        command[used] = 0;
    }
    LocalFree(argv);
    return ok;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE prior, PWSTR args, int show) {
    DWORD length = GetModuleFileNameW(NULL, runtime, ARRAYSIZE(runtime));
    if (!length || length >= ARRAYSIZE(runtime) - 64 || !wcsrchr(runtime, L'\\'))
        return fail(L"无法定位程序。请将整个文件夹解压到较短的本地路径。");

    wcscpy(wcsrchr(runtime, L'\\') + 1, L"runtime");
    wcscpy(python, runtime);
    wcscat(python, L"\\pythonw.exe");
    if (!build_command())
        return fail(L"文件路径无效或总长度过长。请先打开应用，再分批拖入文件。");

    // An unrelated Qt installation must not redirect our platform plugins.
    SetEnvironmentVariableW(L"QT_PLUGIN_PATH", NULL);
    SetEnvironmentVariableW(L"QT_QPA_PLATFORM_PLUGIN_PATH", NULL);
    SetEnvironmentVariableW(L"QT_QPA_PLATFORM", NULL);
    STARTUPINFOW startup = {0};
    PROCESS_INFORMATION process = {0};
    startup.cb = sizeof(startup);
    if (!CreateProcessW(python, command, NULL, NULL, FALSE, 0, NULL, runtime, &startup, &process))
        return fail(L"无法启动。请先完整解压 ZIP，保留与“轻松解压.exe”同级的 runtime 文件夹。");
    CloseHandle(process.hThread);
    WaitForSingleObject(process.hProcess, INFINITE);
    DWORD result = 1;
    GetExitCodeProcess(process.hProcess, &result);
    CloseHandle(process.hProcess);
    if (result != 0)
        return fail(L"应用未能正常运行。请核对 Windows x64 版本并重新完整解压软件包。");
    return 0;
}
