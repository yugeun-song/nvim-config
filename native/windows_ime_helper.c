// windows_ime_helper: what Windows lacks for Neovim and Linux has elsewhere (fcitx5-remote, the Caps Lock LED, a
// compositor's window raise, symlinks). lua/features/util/windows/ime_helper.lua builds it on Windows only.
//
//   windows_ime_helper ime-english                foreground IME to its alphanumeric mode
//   windows_ime_helper input-state                <caps><ime> once, 1 = on / native script
//   windows_ime_helper watch-input-state PID [MS] <caps><ime> on each change until PID exits;
//                                                 stdin e, p, r = ime-english, pause, resume
//   windows_ime_helper wsl-watch-input-state (PID | self) [MS]
//                                                 same from WSL, bound to a same-user UI window or this WSL session
//   windows_ime_helper raise-window PID           raise the window of the Neovim PID: its terminal's, or that of its
//                                                 nearest ancestor that has one
//   windows_ime_helper version                    compiler and architecture; the build runs it to prove every
//                                                 import loads
//
// Copied to NAME.exe beside NAME.shim, it runs the program the .shim names instead
// (lua/features/util/tool_paths/init.lua).
// Runs only for Neovim: its parent must be nvim.exe (a shim's, an ancestor within a few levels, for :terminal),
// and watch serves only that parent. It ends with Neovim: watch waits on Neovim's process and its stdin pipe, and
// Neovim (libuv) keeps its children in a kill-on-close job.
// Exit codes: 0 done, 1 failed, 2 usage, 3 protocol violation on stdin, 4 not started by Neovim, 127 shim cannot
// run its program.
// It reads no keystrokes, only Caps Lock and the IME's mode, polled rather than hooked: any event source for them
// (a low-level keyboard hook, raw input) would see every key. Even that state is wiped once used.
// It takes nothing from the directory it is started in, which may be a repository: libraries load from System32
// only (it refuses to run where that cannot be set), and unless it is a shim (whose program works there) it leaves
// that directory at once.
// A failure says why on stderr, which Neovim shows; a shim's also goes to its log.
// Every function releases what it acquired and wipes what it filled on every path, through one Cleanup exit.
// Style: native/.clang-format. Tests: tests/windows_ime_helper/.

// Native x86_64 Windows only: stop before any Windows header is read.
#if defined(__APPLE__)
#error "windows_ime_helper is a Windows program; this is a macOS target."
#elif defined(__linux__)
#error "windows_ime_helper is a Windows program; this is a Linux target."
#elif defined(__CYGWIN__) || defined(__MSYS__)
#error "windows_ime_helper is a native Windows program; Cygwin and MSYS emulate Unix."
#elif !defined(_WIN32) || !defined(_WIN64)
#error "windows_ime_helper is a 64-bit Windows program; this target is not."
#endif

// ARM64EC defines _M_X64 too.
#if !(defined(_M_X64) || defined(__x86_64__)) || defined(_M_ARM64EC) || defined(_M_ARM64) || defined(__aarch64__)
#error "windows_ime_helper targets x86_64 Windows only."
#endif

// Visual Studio's cl (MSVC) builds it. clang targeting the MSVC ABI (clang-cl, clang --target=x86_64-pc-windows-msvc),
// which defines _MSC_VER too, reads it only for the tests' static checks. MinGW (gcc, its clang, zig cc) is refused:
// another C runtime and other headers than the ones tested.
#if defined(__MINGW32__) || defined(__MINGW64__)
#error "windows_ime_helper: MinGW is not supported; build with Visual Studio's cl."
#elif defined(_MSC_VER) && !defined(__clang__)
#define WINDOWS_IME_HELPER_COMPILER "msvc"
#elif defined(_MSC_VER) && defined(__clang__)
#define WINDOWS_IME_HELPER_COMPILER "clang"
#else
#error "windows_ime_helper: unknown compiler; build with Visual Studio's cl."
#endif

#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00
#include <windows.h>

#include <fcntl.h>
#include <imm.h>
#include <io.h>
#include <shlobj.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <tlhelp32.h>
#include <wchar.h>

// Last, so it retires the unbounded string functions for everything above.
#include <strsafe.h>

#ifdef _MSC_VER
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "imm32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "uuid.lib")
#endif

// Older MinGW-w64 headers lack it.
#ifndef WM_IME_CONTROL
#define WM_IME_CONTROL 0x0283
#endif

#define IMC_GETCONVERSIONMODE 0x0001
#define IMC_SETCONVERSIONMODE 0x0002
#define IMC_GETOPENSTATUS 0x0005

#define EXIT_DONE 0
#define EXIT_FAILED 1
#define EXIT_USAGE 2
#define EXIT_PROTOCOL 3
#define EXIT_NOT_NEOVIM 4
#define EXIT_SHIM 127

#define IME_TIMEOUT_MS 100
#define DEFAULT_INTERVAL_MS 100
#define MIN_INTERVAL_MS 20
#define MAX_INTERVAL_MS 60000
#define PAUSED_WAKE_MS 1000
#define READER_STOP_ATTEMPTS 20
#define READER_STOP_WAIT_MS 50
#define MAX_LINEAGE 16

// nvim.exe -> shell -> tool from :terminal, with a wrapper or two between.
#define SHIM_CALLER_DEPTH 6

#define MODE_NONE 0
#define MODE_PAUSE 1
#define MODE_RESUME 2

// A .shim this configuration writes is one short line; anything bigger is refused, never truncated.
#define SHIM_FILE_MAX_BYTES (4 * MAX_PATH)
#define SHIM_PATH_MAX_CHARS (2 * MAX_PATH)

// CreateProcess's limit, terminating null included.
#define COMMAND_LINE_MAX_CHARS 32767

#define SHIM_LOG_NAME L"windows_ime_helper_shims.log"
#define SHIM_LOG_MAX_BYTES (64 * 1024)

typedef struct PROCESS_LINK_RECORD
{
    DWORD processId;
    DWORD parentProcessId;
} PROCESS_LINK;

typedef struct WINDOW_QUERY_RECORD
{
    const DWORD *lineage;
    int length;
    int nearest;
    HWND found;
} WINDOW_QUERY;

typedef struct FOREGROUND_CACHE_RECORD
{
    HWND matchWindow;
    DWORD matchPid;
    ULONGLONG matchStartTime;
    HANDLE pinnedWslClient;
    HWND nonMatchWindow;
    DWORD nonMatchPid;
    ULONGLONG nonMatchStartTime;
} FOREGROUND_CACHE;

typedef enum PATH_KIND_VALUE
{
    PATH_ABSOLUTE = 0,
    PATH_RELATIVE,
    PATH_REFUSED
} PATH_KIND;

typedef enum SHIM_RESULT_VALUE
{
    SHIM_OK = 0,
    SHIM_NOT_A_SHIM,
    SHIM_NO_SELF,
    SHIM_CANNOT_OPEN,
    SHIM_NOT_A_DISK_FILE,
    SHIM_NO_SIZE,
    SHIM_BAD_SIZE,
    SHIM_CANNOT_READ,
    SHIM_SHORT_READ,
    SHIM_BAD_CHARACTER,
    SHIM_EMPTY,
    SHIM_NOT_UTF8,
    SHIM_PATH_REFUSED,
    SHIM_STREAM,
    SHIM_CANNOT_RESOLVE,
    SHIM_NOT_A_PROGRAM,
    SHIM_NOT_LOCAL,
    SHIM_TARGET_MISSING,
    SHIM_TARGET_IS_DIRECTORY,
    SHIM_TARGET_IS_SHIM,
    SHIM_TARGET_IS_SELF,
    SHIM_CANNOT_IDENTIFY,
    SHIM_DIRECTORY_SPLITS_PATH,
    SHIM_BAD_ARGUMENT
} SHIM_RESULT;

static volatile LONG gs_isEnglishWanted = 0;
static volatile LONG gs_requestedMode = MODE_NONE;
static volatile LONG gs_isInputClosed = 0;
static volatile LONG gs_isProtocolViolated = 0;
static volatile LONG gs_isReaderStopping = 0;
static HANDLE gs_commandEvent = NULL;

static HWND GetForegroundImeWindow(_Out_opt_ LANGID *language)
{
    HWND foreground = GetForegroundWindow();

    if (language != NULL)
    {
        *language = foreground ? LOWORD((DWORD_PTR)GetKeyboardLayout(GetWindowThreadProcessId(foreground, NULL))) : 0;
    }

    return foreground ? ImmGetDefaultIMEWnd(foreground) : NULL;
}

// With a timeout: a hung foreground program must not hang Neovim's helper.
_Success_(return != FALSE) static BOOL
    QueryIme(_In_opt_ HWND ime, _In_ WPARAM command, _In_ LPARAM argument, _Out_opt_ DWORD_PTR *result)
{
    DWORD_PTR answer = 0;
    BOOL wasSent = FALSE;

    if (result != NULL)
    {
        *result = 0;
    }

    wasSent = ime != NULL && IsWindow(ime) &&
              SendMessageTimeoutW(ime, WM_IME_CONTROL, command, argument, SMTO_ABORTIFHUNG, IME_TIMEOUT_MS, &answer);
    if (wasSent && result != NULL)
    {
        *result = answer;
    }

    SecureZeroMemory(&answer, sizeof(answer));
    return wasSent;
}

static BOOL IsImeNative(void)
{
    LANGID language = 0;
    HWND ime = GetForegroundImeWindow(&language);
    DWORD_PTR openStatus = 0;
    DWORD_PTR conversionMode = 0;
    BOOL isNative = FALSE;

    if (QueryIme(ime, IMC_GETCONVERSIONMODE, 0, &conversionMode) && (conversionMode & IME_CMODE_NATIVE))
    {
        // Microsoft's Korean IME reports itself closed even in Hangul mode.
        isNative = PRIMARYLANGID(language) == LANG_KOREAN ||
                   (QueryIme(ime, IMC_GETOPENSTATUS, 0, &openStatus) && openStatus != 0);
    }

    SecureZeroMemory(&language, sizeof(language));
    SecureZeroMemory(&openStatus, sizeof(openStatus));
    SecureZeroMemory(&conversionMode, sizeof(conversionMode));
    return isNative;
}

// Clears only the native bit, so the keyboard layout and the user's other IME modes survive. No IME window, or an
// IME already alphanumeric, is success: there is nothing to change. An IME window that does not answer is not.
static int SetImeEnglish(void)
{
    HWND ime = GetForegroundImeWindow(NULL);
    DWORD_PTR conversionMode = 0;
    LPARAM english = 0;
    int result = EXIT_DONE;

    if (ime != NULL && IsWindow(ime))
    {
        if (!QueryIme(ime, IMC_GETCONVERSIONMODE, 0, &conversionMode))
        {
            result = EXIT_FAILED;
        }
        else if (conversionMode & IME_CMODE_NATIVE)
        {
            english = (LPARAM)(conversionMode & ~(DWORD_PTR)IME_CMODE_NATIVE);
            result = QueryIme(ime, IMC_SETCONVERSIONMODE, english, NULL) ? EXIT_DONE : EXIT_FAILED;
        }
    }

    SecureZeroMemory(&english, sizeof(english));
    SecureZeroMemory(&conversionMode, sizeof(conversionMode));
    return result;
}

static int QueryIndicatorState(void)
{
    BOOL isCapsLockOn = (GetKeyState(VK_CAPITAL) & 1) != 0;
    int state = (isCapsLockOn ? 1 : 0) | (IsImeNative() ? 2 : 0);

    SecureZeroMemory(&isCapsLockOn, sizeof(isCapsLockOn));
    return state;
}

// One write of two digits and a newline: stdout is unbuffered, so nothing is kept to flush.
static int PrintIndicatorState(_In_ int state)
{
    char line[4] = { 0 };
    int result = -1;

    if (state < 0 || state > 3)
    {
        return -1;
    }

    line[0] = (char)('0' + (state & 1));
    line[1] = (char)('0' + ((state >> 1) & 1));
    line[2] = '\n';
    result = fwrite(line, 1, 3, stdout) == 3 ? 0 : -1;
    SecureZeroMemory(line, sizeof(line));
    return result;
}

// Commands come through stdin so Neovim starts no process per Insert leave or focus change. A byte outside the
// protocol means the two sides disagree; guessing could flip the user's IME at random, so the watcher stops.
static DWORD WINAPI ReadCommandsThread(_In_opt_ LPVOID parameter)
{
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    char buffer[64] = { 0 };
    DWORD bytesRead = 0;
    DWORD result = EXIT_DONE;

    UNREFERENCED_PARAMETER(parameter);

    if (input == NULL || input == INVALID_HANDLE_VALUE || gs_commandEvent == NULL)
    {
        InterlockedExchange(&gs_isInputClosed, 1);
        return EXIT_FAILED;
    }

    while (result == EXIT_DONE && InterlockedCompareExchange(&gs_isReaderStopping, 0, 0) == 0 &&
           ReadFile(input, buffer, sizeof(buffer), &bytesRead, NULL) && bytesRead > 0)
    {
        for (DWORD i = 0; i < bytesRead && i < sizeof(buffer); ++i)
        {
            if (buffer[i] == 'e')
            {
                InterlockedExchange(&gs_isEnglishWanted, 1);
            }
            else if (buffer[i] == 'p')
            {
                InterlockedExchange(&gs_requestedMode, MODE_PAUSE);
            }
            else if (buffer[i] == 'r')
            {
                InterlockedExchange(&gs_requestedMode, MODE_RESUME);
            }
            else if (buffer[i] != '\n' && buffer[i] != '\r')
            {
                InterlockedExchange(&gs_isProtocolViolated, 1);
                result = EXIT_PROTOCOL;
                break;
            }
        }

        SecureZeroMemory(buffer, sizeof(buffer));
        bytesRead = 0;
        SetEvent(gs_commandEvent);
    }

    SecureZeroMemory(buffer, sizeof(buffer));
    InterlockedExchange(&gs_isInputClosed, 1);
    SetEvent(gs_commandEvent);
    return result;
}

// The reader may sit in ReadFile on stdin: it is told to stop, its read cancelled until it ends, and only then is its
// event closed, since closing a handle a thread still uses could hand that number to another object.
static void StopCommandReader(_In_opt_ HANDLE reader)
{
    BOOL hasEnded = reader == NULL;

    InterlockedExchange(&gs_isReaderStopping, 1);
    for (int attempt = 0; attempt < READER_STOP_ATTEMPTS && !hasEnded; ++attempt)
    {
        CancelSynchronousIo(reader);
        hasEnded = WaitForSingleObject(reader, READER_STOP_WAIT_MS) == WAIT_OBJECT_0;
    }

    if (reader != NULL)
    {
        CloseHandle(reader);
        reader = NULL;
    }

    if (hasEnded && gs_commandEvent != NULL)
    {
        CloseHandle(gs_commandEvent);
        gs_commandEvent = NULL;
    }
}

_Success_(return != FALSE) static BOOL
    ReadTokenUser(_In_ HANDLE process, _Outptr_result_maybenull_ PTOKEN_USER *userOut, _Out_ DWORD *sizeOut)
{
    HANDLE token = NULL;
    DWORD needed = 0;
    PTOKEN_USER user = NULL;
    BOOL ok = FALSE;

    *userOut = NULL;
    *sizeOut = 0;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token))
    {
        return FALSE;
    }

    GetTokenInformation(token, TokenUser, NULL, 0, &needed);
    if (needed == 0)
    {
        goto Cleanup;
    }

    user = calloc(1, needed);
    if (user == NULL || !GetTokenInformation(token, TokenUser, user, needed, &needed) || user->User.Sid == NULL ||
        !IsValidSid(user->User.Sid))
    {
        goto Cleanup;
    }

    *userOut = user;
    *sizeOut = needed;
    user = NULL;
    ok = TRUE;

Cleanup:
    if (user != NULL)
    {
        SecureZeroMemory(user, needed);
        free(user);
        user = NULL;
    }

    CloseHandle(token);
    token = NULL;
    return ok;
}

_Success_(return != FALSE) static BOOL
    ReadTokenIntegrityAndAppContainer(_In_ HANDLE process, _Out_ DWORD *integrityRid, _Out_ BOOL *isAppContainer)
{
    HANDLE token = NULL;
    DWORD appContainer = 0;
    DWORD needed = 0;
    PTOKEN_MANDATORY_LABEL label = NULL;
    PUCHAR countPtr = NULL;
    PDWORD ridPtr = NULL;
    BOOL ok = FALSE;

    *integrityRid = 0;
    *isAppContainer = TRUE;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token))
    {
        return FALSE;
    }

    if (!GetTokenInformation(token, TokenIsAppContainer, &appContainer, sizeof(appContainer), &needed))
    {
        goto Cleanup;
    }

    GetTokenInformation(token, TokenIntegrityLevel, NULL, 0, &needed);
    if (needed == 0)
    {
        goto Cleanup;
    }

    label = calloc(1, needed);
    if (label == NULL || !GetTokenInformation(token, TokenIntegrityLevel, label, needed, &needed) ||
        label->Label.Sid == NULL || !IsValidSid(label->Label.Sid))
    {
        goto Cleanup;
    }

    countPtr = GetSidSubAuthorityCount(label->Label.Sid);
    if (countPtr == NULL || *countPtr == 0)
    {
        goto Cleanup;
    }

    ridPtr = GetSidSubAuthority(label->Label.Sid, (DWORD)(*countPtr - 1));
    if (ridPtr == NULL)
    {
        goto Cleanup;
    }

    *integrityRid = *ridPtr;
    *isAppContainer = appContainer != 0;
    ok = TRUE;

Cleanup:
    if (label != NULL)
    {
        SecureZeroMemory(label, needed);
        free(label);
        label = NULL;
    }

    CloseHandle(token);
    token = NULL;
    return ok;
}

static BOOL IsSameUserAndIntegrityProcess(_In_ HANDLE process)
{
    PTOKEN_USER selfUser = NULL;
    PTOKEN_USER otherUser = NULL;
    DWORD selfSize = 0;
    DWORD otherSize = 0;
    DWORD selfRid = 0;
    DWORD otherRid = 0;
    BOOL selfAppContainer = TRUE;
    BOOL otherAppContainer = TRUE;
    BOOL same = FALSE;

    if (process == NULL)
    {
        return FALSE;
    }

    if (ReadTokenUser(GetCurrentProcess(), &selfUser, &selfSize) && selfUser != NULL &&
        ReadTokenUser(process, &otherUser, &otherSize) && otherUser != NULL &&
        ReadTokenIntegrityAndAppContainer(GetCurrentProcess(), &selfRid, &selfAppContainer) &&
        ReadTokenIntegrityAndAppContainer(process, &otherRid, &otherAppContainer) && !selfAppContainer &&
        !otherAppContainer && selfRid >= SECURITY_MANDATORY_MEDIUM_RID && selfRid == otherRid &&
        EqualSid(selfUser->User.Sid, otherUser->User.Sid))
    {
        same = TRUE;
    }

    if (otherUser != NULL)
    {
        SecureZeroMemory(otherUser, otherSize);
        free(otherUser);
        otherUser = NULL;
    }

    if (selfUser != NULL)
    {
        SecureZeroMemory(selfUser, selfSize);
        free(selfUser);
        selfUser = NULL;
    }

    return same;
}

// Only a drive path (C:\...) or a plain relative one. Drive-relative (C:tool.exe) and rooted (\tool.exe) paths change
// meaning with the current drive and directory; device paths (\\.\, \\?\) never name a program here; shares
// (\\server\...) would fetch it from the network, handing the user's credentials to whoever answers.
static PATH_KIND ClassifyPath(_In_opt_z_ const wchar_t *path)
{
    BOOL isLetter = FALSE;

    if (path == NULL || path[0] == L'\0')
    {
        return PATH_REFUSED;
    }

    isLetter = (path[0] >= L'A' && path[0] <= L'Z') || (path[0] >= L'a' && path[0] <= L'z');
    if (isLetter && path[1] == L':')
    {
        return (path[2] == L'\\' || path[2] == L'/') ? PATH_ABSOLUTE : PATH_REFUSED;
    }

    return (path[0] == L'\\' || path[0] == L'/') ? PATH_REFUSED : PATH_RELATIVE;
}

static BOOL EndsWithInsensitive(_In_z_ const wchar_t *text, _In_z_ const wchar_t *suffix)
{
    size_t textLen = wcslen(text);
    size_t suffixLen = wcslen(suffix);

    if (textLen < suffixLen)
    {
        return FALSE;
    }

    return CompareStringOrdinal(text + textLen - suffixLen, -1, suffix, -1, TRUE) == CSTR_EQUAL;
}

_Success_(return != FALSE) static BOOL
    ReadKnownFolderPath(_In_ REFKNOWNFOLDERID folderId, _Out_writes_z_(capacity) wchar_t *out, _In_ DWORD capacity)
{
    PWSTR path = NULL;
    HRESULT hr = E_FAIL;
    BOOL ok = FALSE;

    if (out == NULL || capacity == 0)
    {
        return FALSE;
    }

    out[0] = L'\0';
    hr = SHGetKnownFolderPath(folderId, KF_FLAG_DONT_VERIFY | KF_FLAG_NO_ALIAS, NULL, &path);
    if (SUCCEEDED(hr) && path != NULL && path[0] != L'\0' && SUCCEEDED(StringCchCopyW(out, capacity, path)))
    {
        ok = TRUE;
    }

    if (path != NULL)
    {
        CoTaskMemFree(path);
        path = NULL;
    }

    if (!ok)
    {
        SecureZeroMemory(out, capacity * sizeof(*out));
    }

    return ok;
}

static BOOL IsLocalDrivePath(_In_opt_z_ const wchar_t *path)
{
    wchar_t root[4] = { 0 };
    UINT driveType = DRIVE_UNKNOWN;

    if (path == NULL || ClassifyPath(path) != PATH_ABSOLUTE)
    {
        return FALSE;
    }

    root[0] = path[0];
    root[1] = L':';
    root[2] = L'\\';
    driveType = GetDriveTypeW(root);
    return driveType == DRIVE_FIXED || driveType == DRIVE_REMOVABLE || driveType == DRIVE_RAMDISK;
}

_Success_(return != FALSE) static BOOL
    NormalizeDrivePath(_In_opt_z_ const wchar_t *path, _Out_writes_z_(capacity) wchar_t *out, _In_ DWORD capacity)
{
    size_t outLen = 0;

    if (out == NULL || capacity == 0)
    {
        return FALSE;
    }

    out[0] = L'\0';
    if (path == NULL || ClassifyPath(path) != PATH_ABSOLUTE || wcschr(path + 2, L':') != NULL)
    {
        return FALSE;
    }

    for (size_t i = 0; path[i] != L'\0'; ++i)
    {
        wchar_t ch = path[i];

        if (ch < 0x20 || ch == 0x7F)
        {
            SecureZeroMemory(out, capacity * sizeof(*out));
            return FALSE;
        }

        if (ch == L'/')
        {
            ch = L'\\';
        }

        if (ch == L'\\' && outLen > 0 && out[outLen - 1] == L'\\')
        {
            continue;
        }

        if (outLen + 1 >= capacity)
        {
            SecureZeroMemory(out, capacity * sizeof(*out));
            return FALSE;
        }

        out[outLen] = ch;
        ++outLen;
    }

    out[outLen] = L'\0';
    while (outLen > 3 && out[outLen - 1] == L'\\')
    {
        out[outLen - 1] = L'\0';
        --outLen;
    }

    if (outLen < 3 || wcsstr(out, L"\\..\\") != NULL || (outLen >= 3 && wcscmp(out + outLen - 3, L"\\..") == 0) ||
        wcsstr(out, L"\\.\\") != NULL || (outLen >= 2 && wcscmp(out + outLen - 2, L"\\.") == 0))
    {
        SecureZeroMemory(out, capacity * sizeof(*out));
        return FALSE;
    }

    return TRUE;
}

static BOOL MatchesExpectedPath(_In_z_ const wchar_t *actual, _In_opt_z_ const wchar_t *directory,
                                _In_opt_z_ const wchar_t *subDirectory, _In_z_ const wchar_t *fileName)
{
    wchar_t expected[SHIM_PATH_MAX_CHARS] = { 0 };
    HRESULT hr = S_OK;
    BOOL matched = FALSE;

    if (directory == NULL || directory[0] == L'\0')
    {
        return FALSE;
    }

    if (subDirectory != NULL)
    {
        hr = StringCchPrintfW(expected, ARRAYSIZE(expected), L"%ls\\%ls\\%ls", directory, subDirectory, fileName);
    }
    else
    {
        hr = StringCchPrintfW(expected, ARRAYSIZE(expected), L"%ls\\%ls", directory, fileName);
    }

    if (SUCCEEDED(hr))
    {
        matched = CompareStringOrdinal(actual, -1, expected, -1, TRUE) == CSTR_EQUAL;
    }

    SecureZeroMemory(expected, sizeof(expected));
    return matched;
}

static BOOL IsWslHostPathUnder(_In_opt_z_ const wchar_t *imagePath, _In_opt_z_ const wchar_t *systemDirectory,
                               _In_opt_z_ const wchar_t *programFilesDirectory)
{
    if (imagePath == NULL || imagePath[0] == L'\0')
    {
        return FALSE;
    }

    return MatchesExpectedPath(imagePath, systemDirectory, NULL, L"wsl.exe") ||
           MatchesExpectedPath(imagePath, systemDirectory, NULL, L"wslhost.exe") ||
           MatchesExpectedPath(imagePath, programFilesDirectory, L"WSL", L"wsl.exe") ||
           MatchesExpectedPath(imagePath, programFilesDirectory, L"WSL", L"wslhost.exe");
}

static BOOL IsWslHostPath(_In_opt_z_ const wchar_t *imagePath)
{
    wchar_t systemDirectory[MAX_PATH] = { 0 };
    wchar_t programFilesDirectory[SHIM_PATH_MAX_CHARS] = { 0 };
    UINT sysLen = GetSystemDirectoryW(systemDirectory, ARRAYSIZE(systemDirectory));
    BOOL hasProgramFiles =
        ReadKnownFolderPath(&FOLDERID_ProgramFiles, programFilesDirectory, ARRAYSIZE(programFilesDirectory));
    BOOL matched = FALSE;

    matched =
        IsWslHostPathUnder(imagePath, (sysLen > 0 && sysLen < ARRAYSIZE(systemDirectory)) ? systemDirectory : NULL,
                           (hasProgramFiles) ? programFilesDirectory : NULL);

    SecureZeroMemory(systemDirectory, sizeof(systemDirectory));
    SecureZeroMemory(programFilesDirectory, sizeof(programFilesDirectory));
    return matched;
}

static ULONGLONG GetProcessStartTime(_In_ DWORD processId)
{
    HANDLE process = NULL;
    FILETIME creation = { 0 };
    FILETIME unusedExit = { 0 };
    FILETIME unusedKernel = { 0 };
    FILETIME unusedUser = { 0 };
    ULONGLONG startTime = 0;

    if (processId == 0)
    {
        return 0;
    }

    process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (process == NULL)
    {
        return 0;
    }

    if (GetProcessTimes(process, &creation, &unusedExit, &unusedKernel, &unusedUser))
    {
        startTime = ((ULONGLONG)creation.dwHighDateTime << 32) | creation.dwLowDateTime;
    }

    CloseHandle(process);
    process = NULL;
    return startTime;
}

// The lineage's length, or -1 when the process list cannot be held: a partial list could raise a stranger.
_Success_(return >= 0) static int GetProcessLineage(_In_ DWORD processId,
                                                    _Out_writes_to_(capacity, return) DWORD *lineage, _In_ int capacity)
{
    HANDLE snapshot = INVALID_HANDLE_VALUE;
    PROCESSENTRY32W entry;
    PROCESS_LINK *links = NULL;
    size_t linkCount = 0;
    size_t linkCapacity = 0;
    int length = -1;

    if (lineage == NULL || capacity <= 0 || capacity > MAX_LINEAGE)
    {
        return -1;
    }

    ZeroMemory(lineage, (size_t)capacity * sizeof(*lineage));
    ZeroMemory(&entry, sizeof(entry));
    if (processId == 0)
    {
        return -1;
    }

    snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE)
    {
        return -1;
    }

    entry.dwSize = sizeof(entry);
    for (BOOL isFound = Process32FirstW(snapshot, &entry); isFound; isFound = Process32NextW(snapshot, &entry))
    {
        if (linkCount == linkCapacity)
        {
            size_t grown = (linkCapacity != 0) ? (linkCapacity * 2) : 512;
            PROCESS_LINK *next = (grown <= SIZE_MAX / sizeof(*links)) ? realloc(links, grown * sizeof(*links)) : NULL;

            if (next == NULL)
            {
                goto Cleanup;
            }

            links = next;
            linkCapacity = grown;
        }

        links[linkCount].processId = entry.th32ProcessID;
        links[linkCount].parentProcessId = entry.th32ParentProcessID;
        ++linkCount;
    }

    length = 0;

    // 0 is the idle process and 4 the kernel: neither is anyone's ancestor worth raising.
    while (processId > 4 && length < capacity)
    {
        DWORD parentId = 0;

        lineage[length] = processId;
        ++length;

        for (size_t i = 0; i < linkCount; ++i)
        {
            if (links[i].processId == processId)
            {
                parentId = links[i].parentProcessId;
                break;
            }
        }

        // Windows reuses pids: a "parent" started after its child is someone else, and one whose start time cannot
        // be read cannot be told apart from that. A pid that is its own parent would loop.
        if (parentId != 0)
        {
            ULONGLONG childStart = GetProcessStartTime(processId);
            ULONGLONG parentStart = GetProcessStartTime(parentId);

            if (parentId == processId || childStart == 0 || parentStart == 0 || parentStart > childStart)
            {
                break;
            }
        }

        processId = parentId;
    }

Cleanup:
    if (length < 0)
    {
        ZeroMemory(lineage, (size_t)capacity * sizeof(*lineage));
    }

    if (links != NULL)
    {
        SecureZeroMemory(links, linkCapacity * sizeof(*links));
        free(links);
        links = NULL;
    }

    SecureZeroMemory(&entry, sizeof(entry));
    CloseHandle(snapshot);
    snapshot = INVALID_HANDLE_VALUE;
    return length;
}

// The shim waits through Ctrl+C and Ctrl+Break, which reach every process of the console, and leaves them to the
// program. A handler, not SetConsoleCtrlHandler(NULL, TRUE): that "ignore" is inherited, and the program would
// ignore them too.
static BOOL WINAPI WaitThroughConsoleInterrupt(_In_ DWORD controlType)
{
    return controlType == CTRL_C_EVENT || controlType == CTRL_BREAK_EVENT;
}

// A process in a classic console owns no window; conhost does, and only AttachConsole reaches it.
static HWND FindConsoleWindow(_In_ DWORD processId)
{
    HWND window = NULL;
    HWND root = NULL;

    if (processId == 0)
    {
        return NULL;
    }

    FreeConsole();
    if (AttachConsole(processId))
    {
        window = GetConsoleWindow();
        FreeConsole();
    }

    if (window != NULL)
    {
        root = GetAncestor(window, GA_ROOTOWNER);
        if (root != NULL)
        {
            window = root;
        }
    }

    return (window != NULL && IsWindowVisible(window)) ? window : NULL;
}

// Only WSL interop itself (direct parent must be System32/Program Files WSL host of this user).
static DWORD FindWslInteropCaller(void)
{
    DWORD lineage[2] = { 0 };
    HANDLE parent = NULL;
    wchar_t image[SHIM_PATH_MAX_CHARS] = { 0 };
    DWORD length = ARRAYSIZE(image);
    ULONGLONG selfStart = 0;
    ULONGLONG parentStart = 0;
    DWORD caller = 0;

    if (GetProcessLineage(GetCurrentProcessId(), lineage, 2) < 2 || lineage[1] == 0)
    {
        goto Cleanup;
    }

    selfStart = GetProcessStartTime(GetCurrentProcessId());
    parentStart = GetProcessStartTime(lineage[1]);
    if (selfStart == 0 || parentStart == 0 || parentStart > selfStart)
    {
        goto Cleanup;
    }

    parent = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, lineage[1]);
    if (parent == NULL)
    {
        goto Cleanup;
    }

    if (IsSameUserAndIntegrityProcess(parent) && QueryFullProcessImageNameW(parent, 0, image, &length) && length > 0 &&
        length < ARRAYSIZE(image) && IsWslHostPath(image))
    {
        caller = lineage[1];
    }

Cleanup:
    if (parent != NULL)
    {
        CloseHandle(parent);
        parent = NULL;
    }

    SecureZeroMemory(image, sizeof(image));
    SecureZeroMemory(lineage, sizeof(lineage));
    return caller;
}

static BOOL IsAllowedWslInteropProcessHandle(_In_ HANDLE process, _In_ ULONGLONG startedBy,
                                             _Out_ BOOL *isDetachedWslHost)
{
    wchar_t image[SHIM_PATH_MAX_CHARS] = { 0 };
    DWORD length = ARRAYSIZE(image);
    FILETIME creation = { 0 };
    FILETIME unusedExit = { 0 };
    FILETIME unusedKernel = { 0 };
    FILETIME unusedUser = { 0 };
    ULONGLONG started = 0;
    BOOL allowed = FALSE;

    if (isDetachedWslHost != NULL)
    {
        *isDetachedWslHost = FALSE;
    }

    if (process == NULL)
    {
        return FALSE;
    }

    if (IsSameUserAndIntegrityProcess(process) &&
        GetProcessTimes(process, &creation, &unusedExit, &unusedKernel, &unusedUser))
    {
        started = ((ULONGLONG)creation.dwHighDateTime << 32) | creation.dwLowDateTime;
    }

    if (started != 0 && started <= startedBy && QueryFullProcessImageNameW(process, 0, image, &length) && length > 0 &&
        length < ARRAYSIZE(image) && IsWslHostPath(image))
    {
        allowed = TRUE;
        if (isDetachedWslHost != NULL)
        {
            *isDetachedWslHost = EndsWithInsensitive(image, L"\\wslhost.exe");
        }
    }

    SecureZeroMemory(image, sizeof(image));
    return allowed;
}

static BOOL IsAllowedWslUiProcessHandle(_In_ HANDLE process, _Out_opt_ BOOL *isNeovide)
{
    wchar_t image[SHIM_PATH_MAX_CHARS] = { 0 };
    DWORD length = ARRAYSIZE(image);
    const wchar_t *name = NULL;
    BOOL allowed = FALSE;

    if (isNeovide != NULL)
    {
        *isNeovide = FALSE;
    }

    if (process == NULL)
    {
        return FALSE;
    }

    if (IsSameUserAndIntegrityProcess(process) && QueryFullProcessImageNameW(process, 0, image, &length) &&
        length > 0 && length < ARRAYSIZE(image) && ClassifyPath(image) == PATH_ABSOLUTE && IsLocalDrivePath(image))
    {
        name = wcsrchr(image, L'\\');
        name = (name != NULL) ? name + 1 : image;
        if (CompareStringOrdinal(name, -1, L"neovide.exe", -1, TRUE) == CSTR_EQUAL)
        {
            allowed = TRUE;
            if (isNeovide != NULL)
            {
                *isNeovide = TRUE;
            }
        }
        else if (CompareStringOrdinal(name, -1, L"nvim.exe", -1, TRUE) == CSTR_EQUAL)
        {
            allowed = TRUE;
        }
    }

    SecureZeroMemory(image, sizeof(image));
    return allowed;
}

static BOOL IsHexWide(_In_ wchar_t ch)
{
    return (ch >= L'0' && ch <= L'9') || (ch >= L'a' && ch <= L'f') || (ch >= L'A' && ch <= L'F');
}

static BOOL IsBridgeExeName(_In_opt_z_ const wchar_t *name)
{
    const wchar_t *prefix = L"windows_wsl_bridge-";
    const size_t prefixLen = 19;
    const wchar_t *cursor = NULL;
    size_t part1 = 0;
    size_t part2 = 0;

    if (name == NULL || wcsncmp(name, prefix, prefixLen) != 0)
    {
        return FALSE;
    }

    cursor = name + prefixLen;
    while (IsHexWide(*cursor) && part1 < 64)
    {
        ++cursor;
        ++part1;
    }

    if (part1 == 0 || *cursor != L'-')
    {
        return FALSE;
    }

    ++cursor;
    while (IsHexWide(*cursor) && part2 < 64)
    {
        ++cursor;
        ++part2;
    }

    return part2 > 0 && CompareStringOrdinal(cursor, -1, L".exe", -1, TRUE) == CSTR_EQUAL;
}

static BOOL IsBridgeImagePathForSelf(_In_opt_z_ const wchar_t *bridgeImagePath,
                                     _In_opt_z_ const wchar_t *selfModulePath,
                                     _In_opt_z_ const wchar_t *localAppDataDir)
{
    static const wchar_t HELPER_DIR_SUFFIX[] = L"\\nvim-config\\windows_ime_helper";
    static const wchar_t HELPER_LEAF_NAME[] = L"windows_ime_helper";
    static const wchar_t BRIDGE_DIR_SUFFIX[] = L"\\nvim-config\\windows_wsl_bridge";
    wchar_t normBridge[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t normSelf[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t expectedDir[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t normLocal[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t *slash = NULL;
    BOOL matched = FALSE;

    if (!NormalizeDrivePath(bridgeImagePath, normBridge, ARRAYSIZE(normBridge)))
    {
        goto Cleanup;
    }

    slash = wcsrchr(normBridge, L'\\');
    if (slash == NULL || !IsBridgeExeName(slash + 1))
    {
        goto Cleanup;
    }

    *slash = L'\0';
    if (!EndsWithInsensitive(normBridge, BRIDGE_DIR_SUFFIX))
    {
        goto Cleanup;
    }

    if (NormalizeDrivePath(selfModulePath, normSelf, ARRAYSIZE(normSelf)))
    {
        wchar_t *selfSlash = wcsrchr(normSelf, L'\\');

        if (selfSlash != NULL)
        {
            *selfSlash = L'\0';
            if (EndsWithInsensitive(normSelf, HELPER_DIR_SUFFIX))
            {
                const size_t tailLen = ARRAYSIZE(HELPER_LEAF_NAME) - 1;
                size_t selfDirLen = wcslen(normSelf);

                if (selfDirLen > tailLen)
                {
                    normSelf[selfDirLen - tailLen] = L'\0';
                    if (SUCCEEDED(
                            StringCchPrintfW(expectedDir, ARRAYSIZE(expectedDir), L"%lswindows_wsl_bridge", normSelf)))
                    {
                        matched = CompareStringOrdinal(normBridge, -1, expectedDir, -1, TRUE) == CSTR_EQUAL;
                    }
                }

                goto Cleanup;
            }
        }
    }

    if (NormalizeDrivePath(localAppDataDir, normLocal, ARRAYSIZE(normLocal)))
    {
        const size_t suffixLen = ARRAYSIZE(BRIDGE_DIR_SUFFIX) - 1;
        size_t localLen = wcslen(normLocal);
        size_t bridgeLen = wcslen(normBridge);
        size_t appStart = 0;
        BOOL prefixMatches = FALSE;

        if (localLen == 3)
        {
            prefixMatches = bridgeLen > 3 && CompareStringOrdinal(normBridge, 3, normLocal, 3, TRUE) == CSTR_EQUAL;
            appStart = 3;
        }
        else if (bridgeLen > localLen + 1 && normBridge[localLen] == L'\\')
        {
            prefixMatches =
                CompareStringOrdinal(normBridge, (int)localLen, normLocal, (int)localLen, TRUE) == CSTR_EQUAL;
            appStart = localLen + 1;
        }

        if (prefixMatches && bridgeLen > appStart + suffixLen)
        {
            size_t appLen = bridgeLen - suffixLen - appStart;
            const wchar_t *appSeg = normBridge + appStart;

            if (appLen > 0 && wmemchr(appSeg, L'\\', appLen) == NULL &&
                !(appLen == 4 && CompareStringOrdinal(appSeg, 4, L"Temp", 4, TRUE) == CSTR_EQUAL))
            {
                matched = TRUE;
            }
        }
    }

Cleanup:
    SecureZeroMemory(normBridge, sizeof(normBridge));
    SecureZeroMemory(normSelf, sizeof(normSelf));
    SecureZeroMemory(expectedDir, sizeof(expectedDir));
    SecureZeroMemory(normLocal, sizeof(normLocal));
    return matched;
}

static BOOL IsBridgeProcess(_In_ DWORD processId)
{
    HANDLE process = NULL;
    wchar_t image[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t selfPath[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t localAppData[SHIM_PATH_MAX_CHARS] = { 0 };
    DWORD length = ARRAYSIZE(image);
    DWORD selfLen = 0;
    BOOL hasLocalAppData = FALSE;
    BOOL matched = FALSE;

    if (processId == 0)
    {
        return FALSE;
    }

    process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (process == NULL)
    {
        return FALSE;
    }

    if (IsSameUserAndIntegrityProcess(process) && QueryFullProcessImageNameW(process, 0, image, &length) &&
        length > 0 && length < ARRAYSIZE(image) && ClassifyPath(image) == PATH_ABSOLUTE && IsLocalDrivePath(image))
    {
        selfLen = GetModuleFileNameW(NULL, selfPath, ARRAYSIZE(selfPath));
        hasLocalAppData = ReadKnownFolderPath(&FOLDERID_LocalAppData, localAppData, ARRAYSIZE(localAppData));
        matched = IsBridgeImagePathForSelf(image, (selfLen > 0 && selfLen < ARRAYSIZE(selfPath)) ? selfPath : NULL,
                                           (hasLocalAppData) ? localAppData : NULL);
    }

    CloseHandle(process);
    process = NULL;
    SecureZeroMemory(image, sizeof(image));
    SecureZeroMemory(selfPath, sizeof(selfPath));
    SecureZeroMemory(localAppData, sizeof(localAppData));
    return matched;
}

// Binds wsl-watch-input-state to the exact host Neovide (ancestor) or bridge-spawned nvim.exe (sibling) session.
static BOOL IsBoundWslUiProcess(_In_ DWORD uiPid, _In_ BOOL isNeovide)
{
    DWORD selfLineage[MAX_LINEAGE] = { 0 };
    DWORD uiLineage[2] = { 0 };
    int selfLength = GetProcessLineage(GetCurrentProcessId(), selfLineage, MAX_LINEAGE);
    BOOL bound = FALSE;

    if (selfLength < 3 || uiPid == 0)
    {
        goto Cleanup;
    }

    if (isNeovide)
    {
        for (int i = 2; i < selfLength; ++i)
        {
            if (selfLineage[i] == uiPid)
            {
                bound = TRUE;
                break;
            }
        }
    }
    else if (GetProcessLineage(uiPid, uiLineage, 2) >= 2 && uiLineage[1] != 0)
    {
        for (int i = 2; i < selfLength; ++i)
        {
            if (selfLineage[i] == uiLineage[1] && IsBridgeProcess(uiLineage[1]))
            {
                bound = TRUE;
                break;
            }
        }
    }

Cleanup:
    SecureZeroMemory(selfLineage, sizeof(selfLineage));
    SecureZeroMemory(uiLineage, sizeof(uiLineage));
    return bound;
}

static BOOL IsProcessInForegroundWindow(_In_ DWORD targetPid, _In_ HWND foreground, _In_ DWORD fgPid,
                                        _In_ DWORD shellPid, _In_ BOOL checkConsole, _Inout_opt_ HWND *cachedConsole)
{
    DWORD lineage[MAX_LINEAGE] = { 0 };
    DWORD conLineage[MAX_LINEAGE] = { 0 };
    HWND rawConsole = NULL;
    HWND root = NULL;
    HWND visible = NULL;
    DWORD conOwnerPid = 0;
    int length = 0;
    int conLength = 0;
    BOOL matched = FALSE;

    if (targetPid == 0 || foreground == NULL || fgPid == 0)
    {
        return FALSE;
    }

    if (fgPid == targetPid)
    {
        return TRUE;
    }

    length = GetProcessLineage(targetPid, lineage, MAX_LINEAGE);
    if (shellPid != 0)
    {
        for (int i = 0; i < length; ++i)
        {
            if (lineage[i] == shellPid)
            {
                length = i;
                break;
            }
        }
    }

    for (int i = 0; i < length; ++i)
    {
        if (lineage[i] == fgPid)
        {
            if (cachedConsole != NULL)
            {
                *cachedConsole = foreground;
            }

            matched = TRUE;
            goto Cleanup;
        }
    }

    if (checkConsole)
    {
        FreeConsole();
        if (AttachConsole(targetPid))
        {
            rawConsole = GetConsoleWindow();
            FreeConsole();
        }

        if (rawConsole != NULL)
        {
            root = GetAncestor(rawConsole, GA_ROOTOWNER);
            visible = (root != NULL) ? root : rawConsole;
            if (IsWindowVisible(visible))
            {
                if (cachedConsole != NULL)
                {
                    *cachedConsole = visible;
                }

                if (visible == foreground)
                {
                    matched = TRUE;
                    goto Cleanup;
                }
            }
            else if (GetWindowThreadProcessId(rawConsole, &conOwnerPid) != 0 && conOwnerPid != 0 &&
                     conOwnerPid != targetPid)
            {
                // Under Windows Default Terminal (ConPTY), PseudoConsoleWindow is hidden and owned by OpenConsole.exe,
                // whose ancestor is the hosting terminal emulator (such as WindowsTerminal.exe).
                if (conOwnerPid == fgPid)
                {
                    if (cachedConsole != NULL)
                    {
                        *cachedConsole = foreground;
                    }

                    matched = TRUE;
                    goto Cleanup;
                }

                conLength = GetProcessLineage(conOwnerPid, conLineage, MAX_LINEAGE);
                if (shellPid != 0)
                {
                    for (int j = 0; j < conLength; ++j)
                    {
                        if (conLineage[j] == shellPid)
                        {
                            conLength = j;
                            break;
                        }
                    }
                }

                for (int j = 0; j < conLength; ++j)
                {
                    if (conLineage[j] == fgPid)
                    {
                        if (cachedConsole != NULL)
                        {
                            *cachedConsole = foreground;
                        }

                        matched = TRUE;
                        goto Cleanup;
                    }
                }
            }
        }
    }

Cleanup:
    SecureZeroMemory(lineage, sizeof(lineage));
    SecureZeroMemory(conLineage, sizeof(conLineage));
    return matched;
}

static void ResetForegroundCache(_Inout_opt_ FOREGROUND_CACHE *cache)
{
    if (cache == NULL)
    {
        return;
    }

    if (cache->pinnedWslClient != NULL)
    {
        CloseHandle(cache->pinnedWslClient);
        cache->pinnedWslClient = NULL;
    }

    SecureZeroMemory(cache, sizeof(*cache));
}

// A cached foreground match holds only while the process start time matches (preventing HWND + PID recycling reuse)
// and, for detached WSL hosts, while the pinned wsl.exe client in that terminal window is still alive.
static BOOL IsForegroundCacheHitValid(_In_opt_ const FOREGROUND_CACHE *cache, _In_opt_ HWND foreground,
                                      _In_ DWORD fgPid, _In_ ULONGLONG fgStartTime, _In_ BOOL isDetachedWslHost)
{
    if (cache == NULL || cache->matchWindow == NULL || foreground == NULL || fgPid == 0 || fgStartTime == 0)
    {
        return FALSE;
    }

    if (foreground != cache->matchWindow || fgPid != cache->matchPid || fgStartTime != cache->matchStartTime)
    {
        return FALSE;
    }

    if (isDetachedWslHost)
    {
        return cache->pinnedWslClient != NULL && WaitForSingleObject(cache->pinnedWslClient, 0) == WAIT_TIMEOUT;
    }

    return TRUE;
}

// Detached WSL processes (such as tmux or systemd services whose initial wsl.exe exited) spawn interop children under
// wslhost.exe -> wslservice.exe, so wslhost.exe itself has no console. Match only while a live same-user wsl.exe client
// belongs to the foreground terminal window, returning a SYNCHRONIZE handle that pins that client until it exits.
_Success_(return != FALSE) static BOOL
    IsAnyWslClientInForeground(_In_ HWND foreground, _In_ DWORD fgPid, _In_ DWORD shellPid,
                               _Outptr_result_maybenull_ HANDLE *matchedClientOut)
{
    HANDLE snapshot = INVALID_HANDLE_VALUE;
    PROCESSENTRY32W entry;
    wchar_t image[SHIM_PATH_MAX_CHARS] = { 0 };
    BOOL matched = FALSE;

    *matchedClientOut = NULL;
    ZeroMemory(&entry, sizeof(entry));
    if (foreground == NULL || fgPid == 0)
    {
        return FALSE;
    }

    snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE)
    {
        return FALSE;
    }

    entry.dwSize = sizeof(entry);
    for (BOOL isFound = Process32FirstW(snapshot, &entry); isFound && !matched;
         isFound = Process32NextW(snapshot, &entry))
    {
        HANDLE process = NULL;
        DWORD imgLen = ARRAYSIZE(image);
        BOOL isWslExe = FALSE;

        if (CompareStringOrdinal(entry.szExeFile, -1, L"wsl.exe", -1, TRUE) != CSTR_EQUAL)
        {
            continue;
        }

        process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, entry.th32ProcessID);
        if (process != NULL)
        {
            isWslExe = IsSameUserAndIntegrityProcess(process) &&
                       QueryFullProcessImageNameW(process, 0, image, &imgLen) && imgLen > 0 &&
                       imgLen < ARRAYSIZE(image) && IsWslHostPath(image) &&
                       WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
        }

        if (isWslExe && IsProcessInForegroundWindow(entry.th32ProcessID, foreground, fgPid, shellPid, TRUE, NULL))
        {
            *matchedClientOut = process;
            process = NULL;
            matched = TRUE;
        }

        if (process != NULL)
        {
            CloseHandle(process);
            process = NULL;
        }
    }

    CloseHandle(snapshot);
    snapshot = INVALID_HANDLE_VALUE;
    SecureZeroMemory(&entry, sizeof(entry));
    SecureZeroMemory(image, sizeof(image));
    return matched;
}

// WSL-bound watcher acts only while the bound Host Neovide/Neovim (or the WSL terminal window) owns the foreground.
static BOOL IsOwnerForeground(_In_ DWORD ownerPid, _In_ BOOL isNeovide, _In_ BOOL isDetachedWslHost,
                              _Inout_ FOREGROUND_CACHE *cache)
{
    HWND foreground = GetForegroundWindow();
    DWORD fgPid = 0;
    ULONGLONG fgStart = 0;
    HWND shell = NULL;
    DWORD shellPid = 0;
    HWND matchedWindow = NULL;
    DWORD matchedPid = 0;
    HANDLE matchedClient = NULL;
    BOOL checkConsole = FALSE;
    BOOL matched = FALSE;

    if (cache == NULL || foreground == NULL || !IsWindow(foreground) ||
        GetWindowThreadProcessId(foreground, &fgPid) == 0 || fgPid == 0)
    {
        return FALSE;
    }

    if (fgPid == ownerPid)
    {
        return TRUE;
    }

    if (isNeovide)
    {
        return FALSE;
    }

    fgStart = GetProcessStartTime(fgPid);
    if (cache->matchWindow != NULL)
    {
        if (!IsWindow(cache->matchWindow) ||
            (isDetachedWslHost &&
             (cache->pinnedWslClient == NULL || WaitForSingleObject(cache->pinnedWslClient, 0) != WAIT_TIMEOUT)))
        {
            if (cache->pinnedWslClient != NULL)
            {
                CloseHandle(cache->pinnedWslClient);
                cache->pinnedWslClient = NULL;
            }

            cache->matchWindow = NULL;
            cache->matchPid = 0;
            cache->matchStartTime = 0;
        }
        else if (IsForegroundCacheHitValid(cache, foreground, fgPid, fgStart, isDetachedWslHost))
        {
            return TRUE;
        }
    }

    shell = GetShellWindow();
    if (shell != NULL && GetWindowThreadProcessId(shell, &shellPid) == 0)
    {
        shellPid = 0;
    }

    checkConsole = !(foreground == cache->nonMatchWindow && fgPid == cache->nonMatchPid && fgStart != 0 &&
                     fgStart == cache->nonMatchStartTime);
    if (isDetachedWslHost)
    {
        if (checkConsole)
        {
            if (IsAnyWslClientInForeground(foreground, fgPid, shellPid, &matchedClient))
            {
                if (cache->pinnedWslClient != NULL)
                {
                    CloseHandle(cache->pinnedWslClient);
                }

                cache->pinnedWslClient = matchedClient;
                cache->matchWindow = foreground;
                cache->matchPid = fgPid;
                cache->matchStartTime = fgStart;
                matched = TRUE;
            }
            else
            {
                cache->nonMatchWindow = foreground;
                cache->nonMatchPid = fgPid;
                cache->nonMatchStartTime = fgStart;
            }
        }

        return matched;
    }

    if (IsProcessInForegroundWindow(ownerPid, foreground, fgPid, shellPid, checkConsole, &matchedWindow))
    {
        if (matchedWindow == foreground)
        {
            cache->matchWindow = foreground;
            cache->matchPid = fgPid;
            cache->matchStartTime = fgStart;
        }
        else if (matchedWindow != NULL && GetWindowThreadProcessId(matchedWindow, &matchedPid) != 0 && matchedPid != 0)
        {
            cache->matchWindow = matchedWindow;
            cache->matchPid = matchedPid;
            cache->matchStartTime = GetProcessStartTime(matchedPid);
        }

        matched = TRUE;
    }
    else if (checkConsole)
    {
        cache->nonMatchWindow = foreground;
        cache->nonMatchPid = fgPid;
        cache->nonMatchStartTime = fgStart;
    }

    return matched;
}

static int WatchIndicatorState(_In_ DWORD ownerPid, _In_opt_ HANDLE pinnedOwner, _In_ DWORD intervalMs,
                               _In_ BOOL isWslBound, _In_ BOOL isNeovide, _In_ BOOL isDetachedWslHost)
{
    HANDLE owner = pinnedOwner;
    BOOL ownsHandle = FALSE;
    HANDLE reader = NULL;
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    HANDLE waits[2] = { NULL, NULL };
    DWORD waitCount = 1;
    DWORD waitResult = WAIT_FAILED;
    LONG mode = MODE_NONE;
    FOREGROUND_CACHE fgCache = { 0 };
    int state = 0;
    int lastState = -1;
    int result = EXIT_DONE;
    BOOL isPaused = FALSE;

    if (ownerPid == 0 || intervalMs < MIN_INTERVAL_MS || intervalMs > MAX_INTERVAL_MS)
    {
        return EXIT_USAGE;
    }

    if (isWslBound && !isNeovide)
    {
        SetConsoleCtrlHandler(WaitThroughConsoleInterrupt, TRUE);
    }

    if (owner == NULL)
    {
        owner = OpenProcess(SYNCHRONIZE, FALSE, ownerPid);
        if (owner == NULL)
        {
            fwprintf(stderr, L"watch-input-state: process %lu not found (error %lu)\n", ownerPid, GetLastError());
            return EXIT_FAILED;
        }

        ownsHandle = TRUE;
    }

    // Waiting on the owner is the poll's sleep and its exit test in one; the handle also pins the process, so a
    // reused pid cannot stand in for it.
    waits[0] = owner;

    // Only a pipe: reading a console stdin would take the user's keystrokes. A pipe means the caller sends
    // commands, so a watcher that cannot receive them fails instead of silently ignoring them.
    if (input != NULL && input != INVALID_HANDLE_VALUE && GetFileType(input) == FILE_TYPE_PIPE)
    {
        gs_commandEvent = CreateEventW(NULL, FALSE, FALSE, NULL);
        if (gs_commandEvent != NULL)
        {
            reader = CreateThread(NULL, 0, ReadCommandsThread, NULL, 0, NULL);
        }

        if (reader == NULL)
        {
            fwprintf(stderr, L"watch-input-state: cannot read commands (error %lu)\n", GetLastError());
            result = EXIT_FAILED;
            goto Cleanup;
        }

        waits[waitCount] = gs_commandEvent;
        ++waitCount;
    }

    while (1)
    {
        if (!isPaused && (!isWslBound || IsOwnerForeground(ownerPid, isNeovide, isDetachedWslHost, &fgCache)))
        {
            state = QueryIndicatorState();
            if (state != lastState)
            {
                lastState = state;
                if (PrintIndicatorState(state) != 0)
                {
                    break;
                }
            }
        }

        waitResult = WaitForMultipleObjects(waitCount, waits, FALSE, isPaused ? PAUSED_WAKE_MS : intervalMs);
        if (waitResult == WAIT_OBJECT_0)
        {
            break;
        }

        if (waitResult == WAIT_FAILED)
        {
            fwprintf(stderr, L"watch-input-state: cannot wait for Neovim (error %lu)\n", GetLastError());
            result = EXIT_FAILED;
            break;
        }

        // Commands are taken at every wake, not only when signalled: a lost SetEvent then delays them instead
        // of losing them.
        mode = InterlockedExchange(&gs_requestedMode, MODE_NONE);
        if (InterlockedCompareExchange(&gs_isProtocolViolated, 0, 0) != 0)
        {
            fwprintf(stderr, L"watch-input-state: unknown command on stdin\n");
            result = EXIT_PROTOCOL;
            break;
        }

        // Said, and the watcher goes on: Neovim shows the line while it runs.
        if (InterlockedExchange(&gs_isEnglishWanted, 0) &&
            (!isWslBound || IsOwnerForeground(ownerPid, isNeovide, isDetachedWslHost, &fgCache)) &&
            SetImeEnglish() != EXIT_DONE)
        {
            fwprintf(stderr, L"watch-input-state: the foreground window's IME did not take the mode in %d ms\n",
                     IME_TIMEOUT_MS);
        }

        if (mode == MODE_PAUSE)
        {
            isPaused = TRUE;
        }
        else if (mode == MODE_RESUME)
        {
            isPaused = FALSE;
            lastState = -1;
            ResetForegroundCache(&fgCache);
        }

        if (InterlockedCompareExchange(&gs_isInputClosed, 0, 0) != 0)
        {
            break;
        }
    }

Cleanup:
    ResetForegroundCache(&fgCache);
    StopCommandReader(reader);
    reader = NULL;
    if (ownsHandle && owner != NULL)
    {
        CloseHandle(owner);
        owner = NULL;
    }
    SecureZeroMemory(&state, sizeof(state));
    SecureZeroMemory(&lastState, sizeof(lastState));
    SecureZeroMemory(&mode, sizeof(mode));
    return result;
}

// One pass over the top-level windows serves the whole lineage, keeping the window of the nearest ancestor.
static BOOL CALLBACK MatchLineageWindow(_In_ HWND window, _In_ LPARAM parameter)
{
    WINDOW_QUERY *query = (WINDOW_QUERY *)parameter;
    DWORD processId = 0;

    if (query == NULL || query->lineage == NULL || query->length <= 0 || query->length > MAX_LINEAGE)
    {
        return FALSE;
    }

    if (window == NULL || !IsWindowVisible(window) || GetWindow(window, GW_OWNER) != NULL ||
        GetWindowThreadProcessId(window, &processId) == 0 || processId == 0)
    {
        return TRUE;
    }

    for (int i = 0; i < query->nearest && i < query->length; ++i)
    {
        if (query->lineage[i] == processId)
        {
            query->nearest = i;
            query->found = window;
            break;
        }
    }

    // The process itself has a window: no ancestor can be nearer.
    return query->nearest != 0;
}

// The foreground lock refuses SetForegroundWindow to most background processes; joining the foreground
// thread's input, then making a zero-length mouse move the last input event, gets past it.
static BOOL BringToForeground(_In_opt_ HWND window)
{
    HWND foreground = NULL;
    DWORD foregroundThread = 0;
    DWORD currentThread = GetCurrentThreadId();
    BOOL isAttached = FALSE;
    BOOL isForeground = FALSE;
    MSG message;
    INPUT input;

    ZeroMemory(&message, sizeof(message));
    ZeroMemory(&input, sizeof(input));

    // The window may have closed since it was found.
    if (window == NULL || !IsWindow(window))
    {
        return FALSE;
    }

    PeekMessageW(&message, NULL, 0, 0, PM_NOREMOVE);
    if (IsIconic(window))
    {
        ShowWindow(window, SW_RESTORE);
    }

    if (SetForegroundWindow(window) && GetForegroundWindow() == window)
    {
        isForeground = TRUE;
        goto Cleanup;
    }

    foreground = GetForegroundWindow();
    foregroundThread = foreground ? GetWindowThreadProcessId(foreground, NULL) : 0;
    if (foregroundThread != 0 && foregroundThread != currentThread)
    {
        isAttached = AttachThreadInput(currentThread, foregroundThread, TRUE);
    }

    BringWindowToTop(window);
    SetForegroundWindow(window);
    if (isAttached)
    {
        AttachThreadInput(currentThread, foregroundThread, FALSE);
    }

    if (GetForegroundWindow() != window)
    {
        input.type = INPUT_MOUSE;
        input.mi.dwFlags = MOUSEEVENTF_MOVE;
        SendInput(1, &input, sizeof(input));
        SetForegroundWindow(window);
    }

    isForeground = GetForegroundWindow() == window;

Cleanup:
    SecureZeroMemory(&message, sizeof(message));
    SecureZeroMemory(&input, sizeof(input));
    return isForeground;
}

// The window of the nearest process of the lineage that has one. A console nearer than it is asked too: a terminal
// that is no ancestor (Windows Terminal taking over a console) is found only that way, and one whose process owns
// several windows is told apart only by it. The desktop shell's windows are nobody's: every program the user starts
// descends from it, so the lineage ends before it.
static int RaiseProcessLineage(_In_ DWORD processId)
{
    DWORD lineage[MAX_LINEAGE] = { 0 };
    WINDOW_QUERY query = { lineage, 0, 0, NULL };
    HWND shell = GetShellWindow();
    HWND console = NULL;
    HWND window = NULL;
    DWORD shellProcessId = 0;
    DWORD consoleProcessId = 0;
    int length = -1;
    int result = EXIT_FAILED;

    if (processId != 0)
    {
        length = GetProcessLineage(processId, lineage, MAX_LINEAGE);
    }

    if (length <= 0)
    {
        fwprintf(stderr, L"raise-window: cannot read the lineage of process %lu\n", processId);
        goto Cleanup;
    }

    if (shell != NULL && GetWindowThreadProcessId(shell, &shellProcessId) != 0 && shellProcessId != 0)
    {
        for (int i = 0; i < length; ++i)
        {
            if (lineage[i] == shellProcessId)
            {
                length = i;
                break;
            }
        }
    }

    query.length = length;
    query.nearest = length;
    SetLastError(ERROR_SUCCESS);
    if (length > 0 && !EnumWindows(MatchLineageWindow, (LPARAM)&query) && query.found == NULL &&
        GetLastError() != ERROR_SUCCESS)
    {
        fwprintf(stderr, L"raise-window: cannot list the windows (error %lu)\n", GetLastError());
        goto Cleanup;
    }

    // query.nearest is the level of query.found, or length when no process of the lineage owns a window.
    for (int i = 0; console == NULL && i < query.nearest && i < length; ++i)
    {
        console = FindConsoleWindow(lineage[i]);
    }

    // Beside a window of the lineage, a console counts only as that same process's: a program that shares its
    // terminal's console while its own window belongs to a nearer process (a GUI started from a shell) is raised
    // by that window.
    window = query.found;
    if (console != NULL && (window == NULL || (query.nearest >= 0 && query.nearest < length &&
                                               GetWindowThreadProcessId(console, &consoleProcessId) != 0 &&
                                               consoleProcessId == lineage[query.nearest])))
    {
        window = console;
    }

    if (window == NULL)
    {
        fwprintf(stderr, L"raise-window: no window belongs to process %lu or to an ancestor of it\n", processId);
        goto Cleanup;
    }

    if (BringToForeground(window))
    {
        result = EXIT_DONE;
    }
    else
    {
        fwprintf(stderr, L"raise-window: Windows kept another window in front\n");
    }

Cleanup:
    SecureZeroMemory(lineage, sizeof(lineage));
    SecureZeroMemory(&query, sizeof(query));
    return result;
}

static BOOL IsNeovimProcessHandle(_In_ HANDLE process, _In_ ULONGLONG startedBy)
{
    wchar_t image[SHIM_PATH_MAX_CHARS] = { 0 };
    DWORD length = ARRAYSIZE(image);
    const wchar_t *name = NULL;
    FILETIME creation = { 0 };
    FILETIME unusedExit = { 0 };
    FILETIME unusedKernel = { 0 };
    FILETIME unusedUser = { 0 };
    ULONGLONG started = 0;
    BOOL isNeovim = FALSE;

    if (process == NULL)
    {
        return FALSE;
    }

    if (IsSameUserAndIntegrityProcess(process) && QueryFullProcessImageNameW(process, 0, image, &length) &&
        length > 0 && length < ARRAYSIZE(image) && ClassifyPath(image) == PATH_ABSOLUTE && IsLocalDrivePath(image))
    {
        name = wcsrchr(image, L'\\');
        name = (name != NULL) ? name + 1 : image;
        isNeovim = CompareStringOrdinal(name, -1, L"nvim.exe", -1, TRUE) == CSTR_EQUAL;
    }

    if (isNeovim && GetProcessTimes(process, &creation, &unusedExit, &unusedKernel, &unusedUser))
    {
        started = ((ULONGLONG)creation.dwHighDateTime << 32) | creation.dwLowDateTime;
    }

    isNeovim = isNeovim && started != 0 && started <= startedBy;
    SecureZeroMemory(image, sizeof(image));
    return isNeovim;
}

// Whether processId is a Neovim that started no later than startedBy (its child's start). Both on one handle, which
// keeps the id from being reused meanwhile: a process that started after the child took a dead ancestor's id.
static BOOL IsNeovimProcess(_In_ DWORD processId, _In_ ULONGLONG startedBy)
{
    HANDLE process = NULL;
    BOOL isNeovim = FALSE;

    if (processId == 0)
    {
        return FALSE;
    }

    process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
    if (process == NULL)
    {
        return FALSE;
    }

    isNeovim = IsNeovimProcessHandle(process, startedBy);
    CloseHandle(process);
    process = NULL;
    return isNeovim;
}

// The Neovim among this process's nearest ancestors (depth 1 is the parent), or 0. The lineage stops at a reused
// pid, so a Neovim started after this process cannot pass for its caller.
static DWORD FindNeovimCaller(_In_ int depth)
{
    DWORD lineage[MAX_LINEAGE] = { 0 };
    DWORD caller = 0;
    int length = -1;

    if (depth <= 0 || depth >= MAX_LINEAGE)
    {
        return 0;
    }

    length = GetProcessLineage(GetCurrentProcessId(), lineage, MAX_LINEAGE);
    for (int i = 1; caller == 0 && i < length && i <= depth; ++i)
    {
        if (IsNeovimProcess(lineage[i], GetProcessStartTime(lineage[i - 1])))
        {
            caller = lineage[i];
        }
    }

    SecureZeroMemory(lineage, sizeof(lineage));
    return caller;
}

static int RefuseCaller(void)
{
    fwprintf(stderr, L"windows_ime_helper: runs only when Neovim starts it\n");
    return EXIT_NOT_NEOVIM;
}

static const wchar_t *DescribeShimResult(_In_ SHIM_RESULT result)
{
    switch (result)
    {
    case SHIM_OK:
        return L"ok";
    case SHIM_NOT_A_SHIM:
        return L"not a shim";
    case SHIM_NO_SELF:
        return L"cannot read this program's own path";
    case SHIM_CANNOT_OPEN:
        return L"cannot open the .shim";
    case SHIM_NOT_A_DISK_FILE:
        return L"the .shim is not a file on disk";
    case SHIM_NO_SIZE:
        return L"cannot read the .shim's size";
    case SHIM_BAD_SIZE:
        return L"the .shim is empty or too large";
    case SHIM_CANNOT_READ:
        return L"cannot read the .shim";
    case SHIM_SHORT_READ:
        return L"the .shim changed while being read";
    case SHIM_BAD_CHARACTER:
        return L"a control character in the .shim's path";
    case SHIM_EMPTY:
        return L"the .shim's first line is empty";
    case SHIM_NOT_UTF8:
        return L"the .shim is not UTF-8, or its path is too long";
    case SHIM_PATH_REFUSED:
        return L"drive-relative, rooted, device and network paths are refused";
    case SHIM_STREAM:
        return L"alternate data streams are refused";
    case SHIM_CANNOT_RESOLVE:
        return L"cannot resolve the path";
    case SHIM_NOT_A_PROGRAM:
        return L"only .exe and .com programs run";
    case SHIM_NOT_LOCAL:
        return L"only programs on a local disk run";
    case SHIM_TARGET_MISSING:
        return L"the program does not exist";
    case SHIM_TARGET_IS_DIRECTORY:
        return L"the path names a directory or a device";
    case SHIM_TARGET_IS_SHIM:
        return L"the program is another shim";
    case SHIM_TARGET_IS_SELF:
        return L"the program is this shim";
    case SHIM_CANNOT_IDENTIFY:
        return L"cannot identify the program's file";
    case SHIM_DIRECTORY_SPLITS_PATH:
        return L"the program's directory holds a ';', which would split it on PATH";
    case SHIM_BAD_ARGUMENT:
    default:
        return L"invalid argument";
    }
}

// SHIM_OK and both paths when this copy is a shim (NAME.exe beside NAME.shim), SHIM_NOT_A_SHIM when it is
// windows_ime_helper itself; anything else is a failure: without its own path it cannot tell which it is.
static SHIM_RESULT FindShimFile(_Out_writes_z_(capacity) wchar_t *self, _Out_writes_z_(capacity) wchar_t *shim,
                                _In_ DWORD capacity, _Out_ DWORD *lastError)
{
    DWORD length = 0;
    DWORD attributes = INVALID_FILE_ATTRIBUTES;
    wchar_t *extension = NULL;
    SHIM_RESULT result = SHIM_NO_SELF;

    if (lastError == NULL)
    {
        return SHIM_BAD_ARGUMENT;
    }

    *lastError = ERROR_SUCCESS;
    if (self == NULL || shim == NULL || capacity == 0)
    {
        return SHIM_BAD_ARGUMENT;
    }

    ZeroMemory(self, capacity * sizeof(*self));
    ZeroMemory(shim, capacity * sizeof(*shim));

    // length == capacity means the name was cut short.
    length = GetModuleFileNameW(NULL, self, capacity);
    if (length == 0 || length >= capacity)
    {
        *lastError = length == 0 ? GetLastError() : ERROR_INSUFFICIENT_BUFFER;
        goto Cleanup;
    }

    if (FAILED(StringCchCopyW(shim, capacity, self)))
    {
        goto Cleanup;
    }

    extension = wcsrchr(shim, L'.');
    if (extension == NULL || CompareStringOrdinal(extension, -1, L".exe", -1, TRUE) != CSTR_EQUAL ||
        FAILED(StringCchCopyW(extension, capacity - (size_t)(extension - shim), L".shim")))
    {
        goto Cleanup;
    }

    attributes = GetFileAttributesW(shim);
    if (attributes == INVALID_FILE_ATTRIBUTES)
    {
        // Missing is the plain windows_ime_helper case; anything else (access denied, ...) leaves it undecided.
        *lastError = GetLastError();
        result = *lastError == ERROR_FILE_NOT_FOUND || *lastError == ERROR_PATH_NOT_FOUND ? SHIM_NOT_A_SHIM
                                                                                          : SHIM_CANNOT_OPEN;
        goto Cleanup;
    }

    result = attributes & FILE_ATTRIBUTE_DIRECTORY ? SHIM_NOT_A_DISK_FILE : SHIM_OK;

Cleanup:
    if (result != SHIM_OK)
    {
        SecureZeroMemory(self, capacity * sizeof(*self));
        SecureZeroMemory(shim, capacity * sizeof(*shim));
        self[0] = L'\0';
        shim[0] = L'\0';
    }

    return result;
}

// The .shim's first line as a full path: UTF-8, no control characters, absolute or relative to the .shim's own
// directory (never the current one, which the caller controls), with "." and ".." resolved. No colon may follow
// the drive's: tool.exe:stream would run an alternate data stream.
static SHIM_RESULT ParseShimContent(_In_reads_bytes_opt_(size) const char *bytes, _In_ size_t size,
                                    _In_opt_z_ const wchar_t *shimDirectory, _Out_writes_z_(capacity) wchar_t *target,
                                    _In_ DWORD capacity)
{
    wchar_t line[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t joined[SHIM_PATH_MAX_CHARS] = { 0 };
    const wchar_t *source = NULL;
    size_t lineLength = 0;
    int converted = 0;
    DWORD fullLength = 0;
    PATH_KIND kind = PATH_REFUSED;
    SHIM_RESULT result = SHIM_OK;

    if (target == NULL || capacity == 0)
    {
        return SHIM_BAD_ARGUMENT;
    }

    target[0] = L'\0';
    if (bytes == NULL || shimDirectory == NULL || size == 0 || size > SHIM_FILE_MAX_BYTES ||
        ClassifyPath(shimDirectory) != PATH_ABSOLUTE)
    {
        return SHIM_BAD_ARGUMENT;
    }

    while (lineLength < size && bytes[lineLength] != '\n' && bytes[lineLength] != '\r')
    {
        if ((unsigned char)bytes[lineLength] < 0x20 || bytes[lineLength] == 0x7F)
        {
            result = SHIM_BAD_CHARACTER;
            goto Cleanup;
        }

        ++lineLength;
    }

    if (lineLength == 0)
    {
        result = SHIM_EMPTY;
        goto Cleanup;
    }

    // MB_ERR_INVALID_CHARS: malformed UTF-8 is refused rather than replaced; 0 also means the line is too long.
    converted = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes, (int)lineLength, line, ARRAYSIZE(line) - 1);
    if (converted <= 0 || converted >= (int)ARRAYSIZE(line))
    {
        result = SHIM_NOT_UTF8;
        goto Cleanup;
    }

    line[converted] = L'\0';
    kind = ClassifyPath(line);
    if (kind == PATH_ABSOLUTE)
    {
        source = line;
    }
    else if (kind != PATH_RELATIVE)
    {
        result = SHIM_PATH_REFUSED;
        goto Cleanup;
    }
    else if (FAILED(StringCchPrintfW(joined, ARRAYSIZE(joined), L"%ls\\%ls", shimDirectory, line)))
    {
        result = SHIM_NOT_UTF8;
        goto Cleanup;
    }
    else
    {
        source = joined;
    }

    if (wcschr(source + 2, L':') != NULL)
    {
        result = SHIM_STREAM;
        goto Cleanup;
    }

    fullLength = GetFullPathNameW(source, capacity, target, NULL);
    if (fullLength == 0 || fullLength >= capacity || ClassifyPath(target) != PATH_ABSOLUTE)
    {
        result = SHIM_CANNOT_RESOLVE;
    }

Cleanup:
    if (result != SHIM_OK)
    {
        SecureZeroMemory(target, capacity * sizeof(*target));
    }

    SecureZeroMemory(line, sizeof(line));
    SecureZeroMemory(joined, sizeof(joined));
    return result;
}

// Volume serial number and file index identify a file whatever its spelling: case, 8.3 name, hard link, link.
_Success_(return != FALSE) static BOOL GetFileId(_In_opt_z_ const wchar_t *path, _Out_ BY_HANDLE_FILE_INFORMATION *info)
{
    HANDLE file = INVALID_HANDLE_VALUE;
    BOOL wasRead = FALSE;

    if (info == NULL)
    {
        return FALSE;
    }

    ZeroMemory(info, sizeof(*info));
    if (path == NULL || path[0] == L'\0')
    {
        return FALSE;
    }

    file = CreateFileW(path, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                       FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE)
    {
        return FALSE;
    }

    wasRead = GetFileInformationByHandle(file, info);
    if (!wasRead)
    {
        SecureZeroMemory(info, sizeof(*info));
    }

    CloseHandle(file);
    file = INVALID_HANDLE_VALUE;
    return wasRead;
}

// An existing .exe or .com on a local disk that is neither this shim nor another one: shims naming each other
// would start one another forever, and a mapped network drive is a share by another name. Its directory goes first
// on its PATH, where a ';' would split it and leave the rest relative. What cannot be checked is refused.
static SHIM_RESULT CheckShimTarget(_In_opt_z_ const wchar_t *target, _In_opt_z_ const wchar_t *self,
                                   _Out_ DWORD *lastError)
{
    const wchar_t *extension = NULL;
    const wchar_t *separator = NULL;
    wchar_t root[4] = { 0 };
    wchar_t sibling[SHIM_PATH_MAX_CHARS] = { 0 };
    BY_HANDLE_FILE_INFORMATION targetId;
    BY_HANDLE_FILE_INFORMATION selfId;
    UINT driveType = DRIVE_UNKNOWN;
    DWORD attributes = INVALID_FILE_ATTRIBUTES;
    SHIM_RESULT result = SHIM_OK;

    ZeroMemory(&targetId, sizeof(targetId));
    ZeroMemory(&selfId, sizeof(selfId));
    if (lastError == NULL)
    {
        return SHIM_BAD_ARGUMENT;
    }

    *lastError = ERROR_SUCCESS;
    if (target == NULL || self == NULL || ClassifyPath(target) != PATH_ABSOLUTE || ClassifyPath(self) != PATH_ABSOLUTE)
    {
        return SHIM_BAD_ARGUMENT;
    }

    extension = wcsrchr(target, L'.');
    separator = wcsrchr(target, L'\\');
    if (extension == NULL || separator == NULL || extension < separator ||
        (CompareStringOrdinal(extension, -1, L".exe", -1, TRUE) != CSTR_EQUAL &&
         CompareStringOrdinal(extension, -1, L".com", -1, TRUE) != CSTR_EQUAL))
    {
        return SHIM_NOT_A_PROGRAM;
    }

    if (wmemchr(target, L';', (size_t)(separator - target)) != NULL)
    {
        return SHIM_DIRECTORY_SPLITS_PATH;
    }

    root[0] = target[0];
    root[1] = L':';
    root[2] = L'\\';
    driveType = GetDriveTypeW(root);
    if (driveType != DRIVE_FIXED && driveType != DRIVE_REMOVABLE && driveType != DRIVE_RAMDISK)
    {
        result = SHIM_NOT_LOCAL;
        goto Cleanup;
    }

    attributes = GetFileAttributesW(target);
    if (attributes == INVALID_FILE_ATTRIBUTES)
    {
        *lastError = GetLastError();
        result = SHIM_TARGET_MISSING;
        goto Cleanup;
    }

    if (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE))
    {
        result = SHIM_TARGET_IS_DIRECTORY;
        goto Cleanup;
    }

    if (FAILED(StringCchCopyNW(sibling, ARRAYSIZE(sibling), target, (size_t)(extension - target))) ||
        FAILED(StringCchCatW(sibling, ARRAYSIZE(sibling), L".shim")))
    {
        result = SHIM_CANNOT_RESOLVE;
        goto Cleanup;
    }

    if (GetFileAttributesW(sibling) != INVALID_FILE_ATTRIBUTES)
    {
        result = SHIM_TARGET_IS_SHIM;
        goto Cleanup;
    }
    else
    {
        DWORD siblingError = GetLastError();

        if (siblingError != ERROR_FILE_NOT_FOUND && siblingError != ERROR_PATH_NOT_FOUND)
        {
            *lastError = siblingError;
            result = SHIM_CANNOT_RESOLVE;
            goto Cleanup;
        }
    }

    if (!GetFileId(self, &selfId) || !GetFileId(target, &targetId))
    {
        *lastError = GetLastError();
        result = SHIM_CANNOT_IDENTIFY;
        goto Cleanup;
    }

    if (selfId.dwVolumeSerialNumber == targetId.dwVolumeSerialNumber &&
        selfId.nFileIndexHigh == targetId.nFileIndexHigh && selfId.nFileIndexLow == targetId.nFileIndexLow)
    {
        result = SHIM_TARGET_IS_SELF;
    }

Cleanup:
    SecureZeroMemory(root, sizeof(root));
    SecureZeroMemory(sibling, sizeof(sibling));
    SecureZeroMemory(&targetId, sizeof(targetId));
    SecureZeroMemory(&selfId, sizeof(selfId));
    return result;
}

// The checks that must hold for the file the shim holds open and runs, not only for its path: on no network share
// (a directory link to one passes the drive-letter check above), resolves to a local .exe/.com with no ';' in its
// directory and no sibling .shim, and is not this shim. Outputs the canonical resolved path.
static SHIM_RESULT CheckHeldTarget(_In_ HANDLE file, _In_opt_z_ const wchar_t *self,
                                   _Out_writes_z_(resolvedCapacity) wchar_t *resolvedOut, _In_ DWORD resolvedCapacity,
                                   _Out_ DWORD *lastError)
{
    FILE_REMOTE_PROTOCOL_INFO remote;
    BY_HANDLE_FILE_INFORMATION targetId;
    BY_HANDLE_FILE_INFORMATION selfId;
    wchar_t finalPath[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t sibling[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t root[4] = { 0 };
    const wchar_t *resolved = NULL;
    const wchar_t *extension = NULL;
    const wchar_t *separator = NULL;
    DWORD finalLen = 0;
    UINT driveType = DRIVE_UNKNOWN;
    SHIM_RESULT result = SHIM_OK;

    ZeroMemory(&remote, sizeof(remote));
    ZeroMemory(&targetId, sizeof(targetId));
    ZeroMemory(&selfId, sizeof(selfId));
    if (lastError == NULL)
    {
        return SHIM_BAD_ARGUMENT;
    }

    *lastError = ERROR_SUCCESS;
    if (resolvedOut != NULL && resolvedCapacity > 0)
    {
        resolvedOut[0] = L'\0';
    }

    if (file == NULL || file == INVALID_HANDLE_VALUE || self == NULL || resolvedOut == NULL || resolvedCapacity == 0)
    {
        return SHIM_BAD_ARGUMENT;
    }

    if (GetFileType(file) != FILE_TYPE_DISK)
    {
        result = SHIM_NOT_A_DISK_FILE;
        goto Cleanup;
    }

    // Only a file a network redirector serves has a remote protocol; a local one fails the query.
    if (GetFileInformationByHandleEx(file, FileRemoteProtocolInfo, &remote, sizeof(remote)))
    {
        result = SHIM_NOT_LOCAL;
        goto Cleanup;
    }

    finalLen = GetFinalPathNameByHandleW(file, finalPath, ARRAYSIZE(finalPath), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    if (finalLen == 0 || finalLen >= ARRAYSIZE(finalPath))
    {
        *lastError = GetLastError();
        result = SHIM_CANNOT_RESOLVE;
        goto Cleanup;
    }

    resolved = finalPath;
    if (wcsncmp(resolved, L"\\\\?\\", 4) == 0)
    {
        resolved += 4;
    }

    if (ClassifyPath(resolved) != PATH_ABSOLUTE)
    {
        result = SHIM_NOT_LOCAL;
        goto Cleanup;
    }

    root[0] = resolved[0];
    root[1] = L':';
    root[2] = L'\\';
    driveType = GetDriveTypeW(root);
    if (driveType != DRIVE_FIXED && driveType != DRIVE_REMOVABLE && driveType != DRIVE_RAMDISK)
    {
        result = SHIM_NOT_LOCAL;
        goto Cleanup;
    }

    extension = wcsrchr(resolved, L'.');
    separator = wcsrchr(resolved, L'\\');
    if (extension == NULL || separator == NULL || extension < separator ||
        (CompareStringOrdinal(extension, -1, L".exe", -1, TRUE) != CSTR_EQUAL &&
         CompareStringOrdinal(extension, -1, L".com", -1, TRUE) != CSTR_EQUAL))
    {
        result = SHIM_NOT_A_PROGRAM;
        goto Cleanup;
    }

    if (wmemchr(resolved, L';', (size_t)(separator - resolved)) != NULL)
    {
        result = SHIM_DIRECTORY_SPLITS_PATH;
        goto Cleanup;
    }

    if (FAILED(StringCchCopyNW(sibling, ARRAYSIZE(sibling), resolved, (size_t)(extension - resolved))) ||
        FAILED(StringCchCatW(sibling, ARRAYSIZE(sibling), L".shim")))
    {
        result = SHIM_CANNOT_RESOLVE;
        goto Cleanup;
    }

    if (GetFileAttributesW(sibling) != INVALID_FILE_ATTRIBUTES)
    {
        result = SHIM_TARGET_IS_SHIM;
        goto Cleanup;
    }
    else
    {
        DWORD siblingError = GetLastError();

        if (siblingError != ERROR_FILE_NOT_FOUND && siblingError != ERROR_PATH_NOT_FOUND)
        {
            *lastError = siblingError;
            result = SHIM_CANNOT_RESOLVE;
            goto Cleanup;
        }
    }

    if (!GetFileInformationByHandle(file, &targetId) || !GetFileId(self, &selfId))
    {
        *lastError = GetLastError();
        result = SHIM_CANNOT_IDENTIFY;
        goto Cleanup;
    }

    if (selfId.dwVolumeSerialNumber == targetId.dwVolumeSerialNumber &&
        selfId.nFileIndexHigh == targetId.nFileIndexHigh && selfId.nFileIndexLow == targetId.nFileIndexLow)
    {
        result = SHIM_TARGET_IS_SELF;
        goto Cleanup;
    }

    if (FAILED(StringCchCopyW(resolvedOut, resolvedCapacity, resolved)))
    {
        result = SHIM_CANNOT_RESOLVE;
    }

Cleanup:
    if (result != SHIM_OK && resolvedOut != NULL && resolvedCapacity > 0)
    {
        SecureZeroMemory(resolvedOut, resolvedCapacity * sizeof(*resolvedOut));
    }

    SecureZeroMemory(&remote, sizeof(remote));
    SecureZeroMemory(&targetId, sizeof(targetId));
    SecureZeroMemory(&selfId, sizeof(selfId));
    SecureZeroMemory(finalPath, sizeof(finalPath));
    SecureZeroMemory(sibling, sizeof(sibling));
    SecureZeroMemory(root, sizeof(root));
    return result;
}

// Each step's failure is its own result, with the system's error where there is one.
static SHIM_RESULT ReadShimTarget(_In_opt_z_ const wchar_t *shim, _In_opt_z_ const wchar_t *self,
                                  _Out_writes_z_(capacity) wchar_t *target, _In_ DWORD capacity, _Out_ DWORD *lastError)
{
    char buffer[SHIM_FILE_MAX_BYTES] = { 0 };
    wchar_t directory[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t *separator = NULL;
    LARGE_INTEGER fileSize = { 0 };
    DWORD bytesRead = 0;
    HANDLE file = INVALID_HANDLE_VALUE;
    SHIM_RESULT result = SHIM_BAD_ARGUMENT;

    if (lastError == NULL)
    {
        return SHIM_BAD_ARGUMENT;
    }

    *lastError = ERROR_SUCCESS;
    if (target == NULL || capacity == 0)
    {
        return SHIM_BAD_ARGUMENT;
    }

    target[0] = L'\0';
    if (shim == NULL || ClassifyPath(shim) != PATH_ABSOLUTE ||
        FAILED(StringCchCopyW(directory, ARRAYSIZE(directory), shim)))
    {
        goto Cleanup;
    }

    separator = wcsrchr(directory, L'\\');
    if (separator == NULL)
    {
        goto Cleanup;
    }

    *separator = L'\0';
    // Refuse symlinked .shim files so the shim configuration cannot be redirected outside its directory.
    file = CreateFileW(shim, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING,
                       FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (file == INVALID_HANDLE_VALUE)
    {
        *lastError = GetLastError();
        result = SHIM_CANNOT_OPEN;
        goto Cleanup;
    }

    {
        BY_HANDLE_FILE_INFORMATION shimInfo;

        ZeroMemory(&shimInfo, sizeof(shimInfo));
        if (GetFileType(file) != FILE_TYPE_DISK || !GetFileInformationByHandle(file, &shimInfo) ||
            (shimInfo.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)))
        {
            *lastError = GetLastError();
            result = SHIM_NOT_A_DISK_FILE;
            goto Cleanup;
        }
    }

    if (!GetFileSizeEx(file, &fileSize))
    {
        *lastError = GetLastError();
        result = SHIM_NO_SIZE;
        goto Cleanup;
    }

    if (fileSize.QuadPart <= 0 || fileSize.QuadPart > SHIM_FILE_MAX_BYTES)
    {
        result = SHIM_BAD_SIZE;
        goto Cleanup;
    }

    if (!ReadFile(file, buffer, (DWORD)fileSize.QuadPart, &bytesRead, NULL))
    {
        *lastError = GetLastError();
        result = SHIM_CANNOT_READ;
        goto Cleanup;
    }

    if (bytesRead != (DWORD)fileSize.QuadPart)
    {
        result = SHIM_SHORT_READ;
        goto Cleanup;
    }

    result = ParseShimContent(buffer, bytesRead, directory, target, capacity);
    if (result == SHIM_OK)
    {
        result = CheckShimTarget(target, self, lastError);
    }

Cleanup:
    if (file != INVALID_HANDLE_VALUE)
    {
        CloseHandle(file);
        file = INVALID_HANDLE_VALUE;
    }

    if (result != SHIM_OK)
    {
        SecureZeroMemory(target, capacity * sizeof(*target));
    }

    SecureZeroMemory(buffer, sizeof(buffer));
    SecureZeroMemory(directory, sizeof(directory));
    return result;
}

// The raw tail after argv[0]: re-quoting parsed arguments would change what the program sees.
static const wchar_t *SkipProgramName(_In_opt_z_ const wchar_t *commandLine)
{
    const wchar_t *cursor = commandLine;
    BOOL inQuotes = FALSE;

    if (cursor == NULL)
    {
        return L"";
    }

    while (*cursor == L' ' || *cursor == L'\t')
    {
        ++cursor;
    }

    while (*cursor != L'\0')
    {
        if (*cursor == L'"')
        {
            inQuotes = !inQuotes;
        }
        else if (!inQuotes && (*cursor == L' ' || *cursor == L'\t'))
        {
            break;
        }

        ++cursor;
    }

    return cursor;
}

// The program's own directory first on its PATH, as where it ships: MSYS2's cscope needs MSYS2's sort, not
// Windows'. Only as an absolute entry: a drive's root keeps its separator, since "C:" alone is drive C's current
// directory, and a directory holding a ';' is refused, since it would split into a relative entry. FALSE when it
// cannot be done whole; the caller does not run the program then.
static BOOL PrependOwnDirectory(_In_opt_z_ const wchar_t *target, _Out_ DWORD *lastError)
{
    const wchar_t *separator = NULL;
    DWORD oldLength = 0;
    DWORD copied = 0;
    size_t directoryLength = 0;
    size_t size = 0;
    wchar_t *path = NULL;
    BOOL isSet = FALSE;

    if (lastError == NULL)
    {
        return FALSE;
    }

    *lastError = ERROR_INVALID_PARAMETER;
    if (target == NULL || ClassifyPath(target) != PATH_ABSOLUTE)
    {
        return FALSE;
    }

    separator = wcsrchr(target, L'\\');
    if (separator == NULL || separator == target)
    {
        return FALSE;
    }

    // C:\tool.exe lives in C:\, never in C:.
    directoryLength = (size_t)(separator - target);
    if (directoryLength == 2)
    {
        directoryLength = 3;
    }

    if (wmemchr(target, L';', directoryLength) != NULL)
    {
        *lastError = ERROR_BAD_PATHNAME;
        return FALSE;
    }

    SetLastError(ERROR_SUCCESS);
    oldLength = GetEnvironmentVariableW(L"PATH", NULL, 0);
    if (oldLength == 0 && GetLastError() != ERROR_ENVVAR_NOT_FOUND && GetLastError() != ERROR_SUCCESS)
    {
        *lastError = GetLastError();
        return FALSE;
    }

    if (directoryLength > COMMAND_LINE_MAX_CHARS || oldLength > COMMAND_LINE_MAX_CHARS)
    {
        *lastError = ERROR_FILENAME_EXCED_RANGE;
        return FALSE;
    }

    size = directoryLength + 2 + oldLength;
    path = calloc(size, sizeof(*path));
    if (path == NULL)
    {
        *lastError = ERROR_NOT_ENOUGH_MEMORY;
        return FALSE;
    }

    wmemcpy(path, target, directoryLength);
    if (oldLength > 1)
    {
        path[directoryLength] = L';';
        copied = GetEnvironmentVariableW(L"PATH", path + directoryLength + 1, oldLength);

        // PATH changed between the two calls: what would be set is not what was read.
        if (copied == 0 || copied >= oldLength)
        {
            *lastError = (copied == 0) ? GetLastError() : ERROR_INSUFFICIENT_BUFFER;
            goto Cleanup;
        }
    }

    isSet = SetEnvironmentVariableW(L"PATH", path);
    *lastError = (isSet) ? ERROR_SUCCESS : GetLastError();

Cleanup:
    SecureZeroMemory(path, size * sizeof(*path));
    free(path);
    path = NULL;
    return isSet;
}

static HANDLE GetValidStdHandle(_In_ DWORD which)
{
    HANDLE handle = GetStdHandle(which);

    return (handle == INVALID_HANDLE_VALUE) ? NULL : handle;
}

// Neovim watches this file beside the shims (lua/features/util/tool_paths/init.lua) and shows each new
// line: a shim runs for other programs, whose stderr Neovim may never see. Past SHIM_LOG_MAX_BYTES it starts over, so
// it cannot grow without bound, and it is written only if it is a disk file.
static void LogShimFailure(_In_opt_z_ const wchar_t *shim, _In_opt_z_ const wchar_t *message)
{
    wchar_t path[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t line[SHIM_PATH_MAX_CHARS + 128] = { 0 };
    char utf8[(SHIM_PATH_MAX_CHARS + 128) * 3] = { 0 };
    const wchar_t *name = NULL;
    wchar_t *separator = NULL;
    SYSTEMTIME now;
    LARGE_INTEGER size = { 0 };
    HANDLE file = INVALID_HANDLE_VALUE;
    DWORD written = 0;
    int bytes = 0;

    ZeroMemory(&now, sizeof(now));
    if (shim == NULL || message == NULL || ClassifyPath(shim) != PATH_ABSOLUTE)
    {
        return;
    }

    name = wcsrchr(shim, L'\\');
    if (name == NULL || FAILED(StringCchCopyW(path, ARRAYSIZE(path), shim)))
    {
        goto Cleanup;
    }

    separator = wcsrchr(path, L'\\');
    if (separator == NULL)
    {
        goto Cleanup;
    }

    separator[1] = L'\0';
    GetLocalTime(&now);
    if (FAILED(StringCchCatW(path, ARRAYSIZE(path), SHIM_LOG_NAME)) ||
        FAILED(StringCchPrintfW(line, ARRAYSIZE(line), L"%04u-%02u-%02u %02u:%02u:%02u %ls: %ls\n", now.wYear,
                                now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond, name + 1, message)))
    {
        goto Cleanup;
    }

    bytes = WideCharToMultiByte(CP_UTF8, 0, line, -1, utf8, (int)sizeof(utf8), NULL, NULL);
    if (bytes <= 1)
    {
        goto Cleanup;
    }

    // Opened to append only without following symlinks, every write lands at the end.
    file = CreateFileW(path, FILE_APPEND_DATA | FILE_READ_ATTRIBUTES,
                       FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_ALWAYS,
                       FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (file == INVALID_HANDLE_VALUE || GetFileType(file) != FILE_TYPE_DISK || !GetFileSizeEx(file, &size))
    {
        goto Cleanup;
    }

    {
        BY_HANDLE_FILE_INFORMATION logInfo;

        ZeroMemory(&logInfo, sizeof(logInfo));
        if (!GetFileInformationByHandle(file, &logInfo) ||
            (logInfo.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)))
        {
            goto Cleanup;
        }

        // Past its limit the log starts over: reopen without following symlinks and verify the same file id.
        if (size.QuadPart > SHIM_LOG_MAX_BYTES)
        {
            HANDLE truncated =
                CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                            TRUNCATE_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
            BY_HANDLE_FILE_INFORMATION truncInfo;

            ZeroMemory(&truncInfo, sizeof(truncInfo));
            CloseHandle(file);
            file = truncated;
            if (file == INVALID_HANDLE_VALUE || GetFileType(file) != FILE_TYPE_DISK ||
                !GetFileInformationByHandle(file, &truncInfo) ||
                (truncInfo.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) ||
                truncInfo.dwVolumeSerialNumber != logInfo.dwVolumeSerialNumber ||
                truncInfo.nFileIndexHigh != logInfo.nFileIndexHigh || truncInfo.nFileIndexLow != logInfo.nFileIndexLow)
            {
                goto Cleanup;
            }
        }
    }

    WriteFile(file, utf8, (DWORD)(bytes - 1), &written, NULL);

Cleanup:
    if (file != INVALID_HANDLE_VALUE)
    {
        CloseHandle(file);
        file = INVALID_HANDLE_VALUE;
    }

    SecureZeroMemory(path, sizeof(path));
    SecureZeroMemory(line, sizeof(line));
    SecureZeroMemory(utf8, sizeof(utf8));
    SecureZeroMemory(&now, sizeof(now));
}

// To stderr for whoever started the program, and to the log for Neovim.
static int FailShim(_In_opt_z_ const wchar_t *shim, _In_opt_z_ const wchar_t *what, _In_ DWORD lastError)
{
    wchar_t message[256] = { 0 };
    HRESULT formatted = S_OK;

    if (lastError != ERROR_SUCCESS)
    {
        formatted = StringCchPrintfW(message, ARRAYSIZE(message), L"%ls (error %lu)", (what != NULL) ? what : L"failed",
                                     lastError);
    }
    else
    {
        formatted = StringCchPrintfW(message, ARRAYSIZE(message), L"%ls", (what != NULL) ? what : L"failed");
    }

    // Cut short is still worth reporting; StringCchPrintf leaves it terminated.
    if (FAILED(formatted) && formatted != STRSAFE_E_INSUFFICIENT_BUFFER)
    {
        StringCchCopyW(message, ARRAYSIZE(message), L"failed");
    }

    fwprintf(stderr, L"shim: %ls\n", message);
    LogShimFailure(shim, message);
    SecureZeroMemory(message, sizeof(message));
    return EXIT_SHIM;
}

// The program runs in a job that ends it with the shim; when that cannot be guaranteed, it does not run at all,
// since a killed shim would leave it orphaned.
static int RunShim(_In_opt_z_ const wchar_t *shim, _In_opt_z_ const wchar_t *self)
{
    wchar_t target[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t resolvedTarget[SHIM_PATH_MAX_CHARS] = { 0 };
    const wchar_t *arguments = SkipProgramName(GetCommandLineW());
    size_t targetLength = 0;
    size_t argumentsLength = 0;
    size_t size = 0;
    wchar_t *commandLine = NULL;
    HANDLE targetFile = INVALID_HANDLE_VALUE;
    HANDLE inherited[3] = { 0 };
    DWORD inheritedCount = 0;
    LPPROC_THREAD_ATTRIBUTE_LIST attributes = NULL;
    SIZE_T attributesSize = 0;
    BOOL isAttributeListReady = FALSE;
    STARTUPINFOEXW startup;
    PROCESS_INFORMATION process;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits;
    HANDLE job = NULL;
    DWORD exitCode = EXIT_SHIM;
    DWORD lastError = ERROR_SUCCESS;
    SHIM_RESULT result = SHIM_OK;
    BOOL wasStarted = FALSE;

    ZeroMemory(&startup, sizeof(startup));
    ZeroMemory(&process, sizeof(process));
    ZeroMemory(&limits, sizeof(limits));

    result = ReadShimTarget(shim, self, target, ARRAYSIZE(target), &lastError);
    if (result != SHIM_OK)
    {
        exitCode = (DWORD)FailShim(shim, DescribeShimResult(result), lastError);
        goto Cleanup;
    }

    // Held until the program is created, shared for reading only: the file checked cannot be written, replaced or
    // renamed before CreateProcessW opens it.
    targetFile = CreateFileW(target, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (targetFile == INVALID_HANDLE_VALUE)
    {
        exitCode = (DWORD)FailShim(shim, L"cannot open the program", GetLastError());
        goto Cleanup;
    }

    result = CheckHeldTarget(targetFile, self, resolvedTarget, ARRAYSIZE(resolvedTarget), &lastError);
    if (result != SHIM_OK)
    {
        exitCode = (DWORD)FailShim(shim, DescribeShimResult(result), lastError);
        goto Cleanup;
    }

    if (FAILED(StringCchLengthW(resolvedTarget, ARRAYSIZE(resolvedTarget), &targetLength)) ||
        FAILED(StringCchLengthW(arguments, COMMAND_LINE_MAX_CHARS, &argumentsLength)))
    {
        exitCode = (DWORD)FailShim(shim, L"command line too long", ERROR_SUCCESS);
        goto Cleanup;
    }

    // Quotes around the program, the arguments, the terminating null.
    size = targetLength + argumentsLength + 3;
    if (size > COMMAND_LINE_MAX_CHARS)
    {
        exitCode = (DWORD)FailShim(shim, L"command line too long", ERROR_SUCCESS);
        goto Cleanup;
    }

    commandLine = calloc(size, sizeof(*commandLine));
    if (commandLine == NULL)
    {
        exitCode = (DWORD)FailShim(shim, L"out of memory", ERROR_NOT_ENOUGH_MEMORY);
        goto Cleanup;
    }

    if (FAILED(StringCchPrintfW(commandLine, size, L"\"%ls\"%ls", resolvedTarget, arguments)))
    {
        exitCode = (DWORD)FailShim(shim, L"cannot build the command line", ERROR_SUCCESS);
        goto Cleanup;
    }

    job = CreateJobObjectW(NULL, NULL);
    if (job == NULL)
    {
        exitCode = (DWORD)FailShim(shim, L"cannot create the job that ends the program with the shim", GetLastError());
        goto Cleanup;
    }

    // The program ends with the shim; what the program starts breaks away, as from Neovim's own job (libuv).
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)))
    {
        exitCode = (DWORD)FailShim(shim, L"cannot make the job end the program with the shim", GetLastError());
        goto Cleanup;
    }

    if (!PrependOwnDirectory(resolvedTarget, &lastError))
    {
        exitCode = (DWORD)FailShim(shim, L"cannot put the program's directory on its PATH", lastError);
        goto Cleanup;
    }

    // The shim stays to pass on the exit code. Without a console there is no Ctrl+C to wait through, so a failure
    // here changes nothing.
    SetConsoleCtrlHandler(WaitThroughConsoleInterrupt, TRUE);

    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = GetValidStdHandle(STD_INPUT_HANDLE);
    startup.StartupInfo.hStdOutput = GetValidStdHandle(STD_OUTPUT_HANDLE);
    startup.StartupInfo.hStdError = GetValidStdHandle(STD_ERROR_HANDLE);

    // The program inherits the three standard handles and nothing else Neovim left inheritable to the shim. A handle
    // listed twice, or not inheritable, would fail CreateProcessW.
    {
        HANDLE standard[3] = { startup.StartupInfo.hStdInput, startup.StartupInfo.hStdOutput,
                               startup.StartupInfo.hStdError };

        for (DWORD i = 0; i < ARRAYSIZE(standard); ++i)
        {
            BOOL isListed = FALSE;
            DWORD flags = 0;

            for (DWORD j = 0; j < inheritedCount; ++j)
            {
                isListed = isListed || inherited[j] == standard[i];
            }

            if (standard[i] == NULL || isListed || !GetHandleInformation(standard[i], &flags))
            {
                continue;
            }

            if ((flags & HANDLE_FLAG_INHERIT) ||
                SetHandleInformation(standard[i], HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT))
            {
                inherited[inheritedCount] = standard[i];
                ++inheritedCount;
            }
        }
    }

    if (inheritedCount > 0)
    {
        InitializeProcThreadAttributeList(NULL, 1, 0, &attributesSize);
        attributes = calloc(1, attributesSize);
        if (attributes == NULL)
        {
            exitCode = (DWORD)FailShim(shim, L"out of memory", ERROR_NOT_ENOUGH_MEMORY);
            goto Cleanup;
        }

        isAttributeListReady = InitializeProcThreadAttributeList(attributes, 1, 0, &attributesSize);
        if (!isAttributeListReady || !UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                                                inherited, inheritedCount * sizeof(HANDLE), NULL, NULL))
        {
            exitCode = (DWORD)FailShim(shim, L"cannot limit what the program inherits", GetLastError());
            goto Cleanup;
        }

        startup.lpAttributeList = attributes;
    }

    // By canonical resolved path, never searched for; suspended so it cannot run before it is in the job; with the
    // default error mode, not the one this process set for itself.
    wasStarted = CreateProcessW(resolvedTarget, commandLine, NULL, NULL, inheritedCount > 0,
                                CREATE_SUSPENDED | CREATE_DEFAULT_ERROR_MODE | EXTENDED_STARTUPINFO_PRESENT, NULL, NULL,
                                &startup.StartupInfo, &process);
    if (!wasStarted)
    {
        exitCode = (DWORD)FailShim(shim, L"cannot start the program", GetLastError());
        goto Cleanup;
    }

    // Its image is mapped now. Held while it runs, the file could not be renamed by an updater.
    CloseHandle(targetFile);
    targetFile = INVALID_HANDLE_VALUE;

    if (!AssignProcessToJobObject(job, process.hProcess))
    {
        exitCode = (DWORD)FailShim(shim, L"cannot put the program in the job", GetLastError());
        goto Cleanup;
    }

    if (ResumeThread(process.hThread) == (DWORD)-1)
    {
        exitCode = (DWORD)FailShim(shim, L"cannot resume the program", GetLastError());
        goto Cleanup;
    }

    if (WaitForSingleObject(process.hProcess, INFINITE) != WAIT_OBJECT_0)
    {
        exitCode = (DWORD)FailShim(shim, L"cannot wait for the program", GetLastError());
        goto Cleanup;
    }

    if (!GetExitCodeProcess(process.hProcess, &exitCode))
    {
        exitCode = (DWORD)FailShim(shim, L"cannot read the program's exit code", GetLastError());
    }

Cleanup:
    // A program started but not seen to its end is ended here, never left running unattended.
    if (process.hProcess != NULL)
    {
        if (WaitForSingleObject(process.hProcess, 0) != WAIT_OBJECT_0)
        {
            TerminateProcess(process.hProcess, EXIT_SHIM);
            WaitForSingleObject(process.hProcess, INFINITE);
        }

        CloseHandle(process.hProcess);
        process.hProcess = NULL;
    }

    if (process.hThread != NULL)
    {
        CloseHandle(process.hThread);
        process.hThread = NULL;
    }

    if (job != NULL)
    {
        CloseHandle(job);
        job = NULL;
    }

    if (targetFile != INVALID_HANDLE_VALUE)
    {
        CloseHandle(targetFile);
        targetFile = INVALID_HANDLE_VALUE;
    }

    if (isAttributeListReady)
    {
        DeleteProcThreadAttributeList(attributes);
    }

    free(attributes);
    attributes = NULL;

    if (commandLine != NULL)
    {
        SecureZeroMemory(commandLine, size * sizeof(*commandLine));
        free(commandLine);
        commandLine = NULL;
    }

    SecureZeroMemory(inherited, sizeof(inherited));
    SecureZeroMemory(target, sizeof(target));
    SecureZeroMemory(resolvedTarget, sizeof(resolvedTarget));
    SecureZeroMemory(&startup, sizeof(startup));
    SecureZeroMemory(&process, sizeof(process));
    return (int)exitCode;
}

// Digits only, within 32 bits: strtoul would accept a sign and wrap or clamp into another process's id.
static DWORD ParseNumber(_In_opt_z_ const char *text)
{
    DWORD value = 0;
    DWORD next = 0;

    if (text == NULL || *text == '\0')
    {
        return 0;
    }

    for (const char *digit = text; *digit != '\0'; ++digit)
    {
        if (*digit < '0' || *digit > '9')
        {
            return 0;
        }

        next = (DWORD)(*digit - '0');
        if (value > (MAXDWORD - next) / 10)
        {
            return 0;
        }

        value = value * 10 + next;
    }

    return value;
}

// For the commands that print: lines end in "\n" for the reader (text mode would add "\r"), and stdout is
// unbuffered, so no copy of the state lingers in the C runtime's buffer and every line reaches Neovim when
// written: a buffered watcher would look stuck. ime-en and raise print nothing and may run without a stdout.
static BOOL PrepareStdout(void)
{
    if (_setmode(_fileno(stdout), _O_BINARY) == -1 || setvbuf(stdout, NULL, _IONBF, 0) != 0)
    {
        fwprintf(stderr, L"windows_ime_helper: cannot make stdout binary and unbuffered\n");
        return FALSE;
    }

    return TRUE;
}

static int PrintUsage(void)
{
    fputs("usage: windows_ime_helper ime-english | input-state | watch-input-state PID [MS] | "
          "wsl-watch-input-state (PID | self) [MS] | raise-window PID | version\n",
          stderr);
    return EXIT_USAGE;
}

static BOOL IsCommand(_In_ int argc, _In_reads_opt_(argc) char **argv, _In_opt_z_ const char *name, _In_ int expected)
{
    if (argv == NULL || name == NULL || argc != expected || argc < 2)
    {
        return FALSE;
    }

    for (int i = 0; i < argc; ++i)
    {
        if (argv[i] == NULL)
        {
            return FALSE;
        }
    }

    return strcmp(argv[1], name) == 0;
}

// The helper's own commands read nothing from the current directory. In System32 instead, the watcher, which lives
// as long as Neovim, does not hold the directory Neovim was started in: Windows refuses to delete or rename a
// directory that is some process's current one.
static void LeaveCallerDirectory(void)
{
    wchar_t systemDirectory[MAX_PATH] = { 0 };
    UINT length = GetSystemDirectoryW(systemDirectory, ARRAYSIZE(systemDirectory));

    if (length > 0 && length < ARRAYSIZE(systemDirectory))
    {
        SetCurrentDirectoryW(systemDirectory);
    }

    SecureZeroMemory(systemDirectory, sizeof(systemDirectory));
}

static void EnableProcessMitigations(void)
{
    PROCESS_MITIGATION_IMAGE_LOAD_POLICY imageLoad;
    PROCESS_MITIGATION_STRICT_HANDLE_CHECK_POLICY strictHandle;
    PROCESS_MITIGATION_EXTENSION_POINT_DISABLE_POLICY extPoint;

    ZeroMemory(&imageLoad, sizeof(imageLoad));
    imageLoad.NoRemoteImages = 1;
    imageLoad.NoLowMandatoryLabelImages = 1;
    imageLoad.PreferSystem32Images = 1;
    SetProcessMitigationPolicy(ProcessImageLoadPolicy, &imageLoad, sizeof(imageLoad));

    ZeroMemory(&strictHandle, sizeof(strictHandle));
    strictHandle.RaiseExceptionOnInvalidHandleReference = 1;
    strictHandle.HandleExceptionsPermanentlyEnabled = 1;
    SetProcessMitigationPolicy(ProcessStrictHandleCheckPolicy, &strictHandle, sizeof(strictHandle));

    ZeroMemory(&extPoint, sizeof(extPoint));
    extPoint.DisableExtensionPoints = 1;
    SetProcessMitigationPolicy(ProcessExtensionPointDisablePolicy, &extPoint, sizeof(extPoint));

#if !defined(__SANITIZE_ADDRESS__)
    {
        PROCESS_MITIGATION_DYNAMIC_CODE_POLICY dynamicCode;

        ZeroMemory(&dynamicCode, sizeof(dynamicCode));
        dynamicCode.ProhibitDynamicCode = 1;
        SetProcessMitigationPolicy(ProcessDynamicCodePolicy, &dynamicCode, sizeof(dynamicCode));
    }
#endif
}

// tests/windows_ime_helper/unit.c and fuzz.c include this file for its functions and bring their own entry point.
#ifndef WINDOWS_IME_HELPER_NO_MAIN
int main(int argc, char **argv)
{
    wchar_t self[SHIM_PATH_MAX_CHARS] = { 0 };
    wchar_t shim[SHIM_PATH_MAX_CHARS] = { 0 };
    DWORD caller = 0;
    DWORD lastError = ERROR_SUCCESS;
    DWORD ownerPid = 0;
    DWORD intervalMs = 0;
    DWORD processId = 0;
    DWORD loadingError = ERROR_SUCCESS;
    HANDLE pinnedProcess = NULL;
    SHIM_RESULT shimResult = SHIM_NOT_A_SHIM;
    int exitCode = EXIT_USAGE;

    // Corrupted heap ends the process at once instead of running on.
    HeapSetInformation(NULL, HeapEnableTerminationOnCorruption, NULL, 0);

    // No system error dialog may block a helper nobody looks at.
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOOPENFILEERRORBOX);
    EnableProcessMitigations();

    // Whatever Windows loads for this process from here on comes from System32: not from the current directory,
    // PATH or beside this program. Its own imports are bound there by the linker (/DEPENDENTLOADFLAG:0x800).
    if (!SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32))
    {
        loadingError = GetLastError();
    }

    shimResult = FindShimFile(self, shim, ARRAYSIZE(self), &lastError);
    if (shimResult == SHIM_OK)
    {
        // Unlimited, a library could come from the directory the shim was started in: nothing runs then.
        if (loadingError != ERROR_SUCCESS)
        {
            exitCode = FailShim(shim, L"cannot limit library loading to System32", loadingError);
            goto Cleanup;
        }

        exitCode = (FindNeovimCaller(SHIM_CALLER_DEPTH) != 0) ? RunShim(shim, self) : RefuseCaller();
        goto Cleanup;
    }

    if (shimResult != SHIM_NOT_A_SHIM)
    {
        exitCode = FailShim(shim, DescribeShimResult(shimResult), lastError);
        goto Cleanup;
    }

    if (loadingError != ERROR_SUCCESS)
    {
        fwprintf(stderr, L"windows_ime_helper: cannot limit library loading to System32 (error %lu)\n", loadingError);
        exitCode = EXIT_FAILED;
        goto Cleanup;
    }

    if (IsCommand(argc, argv, "wsl-watch-input-state", 3) || IsCommand(argc, argv, "wsl-watch-input-state", 4))
    {
        BOOL isNeovide = FALSE;
        BOOL isDetachedWslHost = FALSE;
        DWORD wslCaller = FindWslInteropCaller();

        if (wslCaller == 0)
        {
            fwprintf(stderr, L"windows_ime_helper: wsl-watch-input-state runs only from WSL\n");
            exitCode = EXIT_NOT_NEOVIM;
            goto Cleanup;
        }

        LeaveCallerDirectory();
        intervalMs = (argc == 4) ? ParseNumber(argv[3]) : DEFAULT_INTERVAL_MS;
        if (strcmp(argv[2], "self") == 0)
        {
            HANDLE stdIn = GetStdHandle(STD_INPUT_HANDLE);

            if (intervalMs < MIN_INTERVAL_MS || intervalMs > MAX_INTERVAL_MS)
            {
                exitCode = PrintUsage();
            }
            else if (stdIn == NULL || stdIn == INVALID_HANDLE_VALUE || GetFileType(stdIn) != FILE_TYPE_PIPE)
            {
                fwprintf(stderr, L"wsl-watch-input-state: self requires a command pipe on stdin\n");
                exitCode = EXIT_USAGE;
            }
            else
            {
                pinnedProcess = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, wslCaller);
                if (pinnedProcess == NULL ||
                    !IsAllowedWslInteropProcessHandle(pinnedProcess, GetProcessStartTime(GetCurrentProcessId()),
                                                      &isDetachedWslHost))
                {
                    fwprintf(stderr, L"wsl-watch-input-state: WSL caller %lu is no longer valid\n", wslCaller);
                    exitCode = EXIT_NOT_NEOVIM;
                }
                else
                {
                    exitCode = (PrepareStdout()) ? WatchIndicatorState(wslCaller, pinnedProcess, intervalMs, TRUE,
                                                                       FALSE, isDetachedWslHost)
                                                 : EXIT_FAILED;
                }
            }

            goto Cleanup;
        }

        ownerPid = ParseNumber(argv[2]);
        if (ownerPid == 0 || intervalMs < MIN_INTERVAL_MS || intervalMs > MAX_INTERVAL_MS)
        {
            exitCode = PrintUsage();
        }
        else
        {
            pinnedProcess = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, ownerPid);
            if (pinnedProcess == NULL || !IsAllowedWslUiProcessHandle(pinnedProcess, &isNeovide))
            {
                fwprintf(stderr,
                         L"wsl-watch-input-state: process %lu is not a running Neovide or Neovim of this user\n",
                         ownerPid);
                exitCode = EXIT_FAILED;
            }
            else if (!IsBoundWslUiProcess(ownerPid, isNeovide))
            {
                fwprintf(stderr, L"wsl-watch-input-state: process %lu does not belong to this WSL session\n", ownerPid);
                exitCode = EXIT_NOT_NEOVIM;
            }
            else
            {
                exitCode = (PrepareStdout())
                               ? WatchIndicatorState(ownerPid, pinnedProcess, intervalMs, TRUE, isNeovide, FALSE)
                               : EXIT_FAILED;
            }
        }

        goto Cleanup;
    }

    caller = FindNeovimCaller(1);
    if (caller == 0)
    {
        exitCode = RefuseCaller();
        goto Cleanup;
    }

    LeaveCallerDirectory();
    if (IsCommand(argc, argv, "version", 2))
    {
        exitCode = (PrepareStdout() && printf("windows_ime_helper %s x64\n", WINDOWS_IME_HELPER_COMPILER) >= 0)
                       ? EXIT_DONE
                       : EXIT_FAILED;
    }
    else if (IsCommand(argc, argv, "ime-english", 2))
    {
        exitCode = SetImeEnglish();
        if (exitCode != EXIT_DONE)
        {
            fwprintf(stderr, L"ime-english: the foreground window's IME did not take the mode in %d ms\n",
                     IME_TIMEOUT_MS);
        }
    }
    else if (IsCommand(argc, argv, "input-state", 2))
    {
        exitCode = (PrepareStdout() && PrintIndicatorState(QueryIndicatorState()) == 0) ? EXIT_DONE : EXIT_FAILED;
    }
    else if (IsCommand(argc, argv, "watch-input-state", 3) || IsCommand(argc, argv, "watch-input-state", 4))
    {
        ownerPid = ParseNumber(argv[2]);
        intervalMs = (argc == 4) ? ParseNumber(argv[3]) : DEFAULT_INTERVAL_MS;
        if (ownerPid == 0 || intervalMs < MIN_INTERVAL_MS || intervalMs > MAX_INTERVAL_MS)
        {
            exitCode = PrintUsage();
        }
        else if (ownerPid != caller)
        {
            // Only the Neovim that started it: watching another would outlive its caller.
            fwprintf(stderr, L"watch-input-state: PID must be the Neovim that started windows_ime_helper\n");
            exitCode = EXIT_USAGE;
        }
        else
        {
            exitCode =
                (PrepareStdout()) ? WatchIndicatorState(ownerPid, NULL, intervalMs, FALSE, FALSE, FALSE) : EXIT_FAILED;
        }
    }
    else if (IsCommand(argc, argv, "raise-window", 3))
    {
        processId = ParseNumber(argv[2]);
        if (processId == 0)
        {
            exitCode = PrintUsage();
        }
        else
        {
            pinnedProcess = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, processId);
            if (pinnedProcess == NULL || !IsNeovimProcessHandle(pinnedProcess, MAXULONGLONG))
            {
                // Neovim raises a Neovim (scripts/open-at.lua); for any other process this would be a way to put a
                // window of one's choosing in front of the user.
                fwprintf(stderr, L"raise-window: process %lu is not a running Neovim\n", processId);
                exitCode = EXIT_FAILED;
            }
            else
            {
                exitCode = RaiseProcessLineage(processId);
            }
        }
    }
    else
    {
        exitCode = PrintUsage();
    }

Cleanup:
    if (pinnedProcess != NULL)
    {
        CloseHandle(pinnedProcess);
        pinnedProcess = NULL;
    }

    SecureZeroMemory(self, sizeof(self));
    SecureZeroMemory(shim, sizeof(shim));
    return exitCode;
}
#endif
